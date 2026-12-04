use core::ptr::{read_volatile, write_volatile};
use core::sync::atomic::{fence, Ordering};
use std::ffi::{c_void, CString};
use std::time::{Duration, Instant};

use nv_rs_core::channels::GpEntry;

use crate::nvgpu_abi::*;

#[inline]
pub fn cpu_dsb_sy() {
    fence(Ordering::SeqCst);
    #[cfg(target_arch = "aarch64")]
    unsafe {
        core::arch::asm!("dsb sy", options(nostack, preserves_flags));
    }
}

#[inline]
pub fn cpu_dmb_ld() {
    fence(Ordering::Acquire);
    #[cfg(target_arch = "aarch64")]
    unsafe {
        core::arch::asm!("dmb ld", options(nostack, preserves_flags));
    }
}

/// Clean and invalidate ARM64 D-cache lines covering `[ptr, ptr + len)` to Point of Coherency.
#[inline]
pub fn cpu_dc_civac_range(ptr: *const u8, len: usize) {
    if len == 0 || ptr.is_null() {
        return;
    }
    fence(Ordering::SeqCst);
    #[cfg(target_arch = "aarch64")]
    unsafe {
        let mut cur = (ptr as usize) & !63usize;
        let end = (ptr as usize).saturating_add(len);
        while cur < end {
            core::arch::asm!("dc civac, {0}", in(reg) cur, options(nostack, preserves_flags));
            cur += 64;
        }
        core::arch::asm!("dsb sy", options(nostack, preserves_flags));
    }
}

pub fn open_dev(path: &str, flags: i32) -> Result<i32, String> {
    let cpath = CString::new(path).map_err(|e| format!("invalid path {path}: {e}"))?;
    // SAFETY: `cpath` is NUL-terminated and valid for the duration of `open`.
    let fd = unsafe { open(cpath.as_ptr(), flags) };
    if fd < 0 {
        let err = last_errno();
        return Err(format!("open({path}) failed: errno={err}"));
    }
    Ok(fd)
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum NvmapAllocDialect {
    R35,
    R36,
    R39,
}

impl NvmapAllocDialect {
    pub fn label(self) -> &'static str {
        match self {
            Self::R35 => "R35 (16 B)",
            Self::R36 => "R36 (20 B)",
            Self::R39 => "R39 (32 B)",
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum SubmitMode {
    Auto,
    Usermode,
    Ioctl,
}

pub struct NvmapBuffer {
    pub handle: u32,
    pub dmabuf_fd: i32,
    pub size: usize,
    pub cpu: *mut u8,
    pub gpu_va: Option<u64>,
}

impl NvmapBuffer {
    pub fn alloc(
        nvmap_fd: i32,
        size: usize,
        nvmap_flags: u32,
        dialect: &mut Option<NvmapAllocDialect>,
    ) -> Result<Self, String> {
        let mut create = NvmapCreateHandle {
            size_or_fd: size as u32,
            handle: 0,
        };
        xioctl(nvmap_fd, NVMAP_IOC_CREATE, &mut create)
            .map_err(|e| format!("NVMAP_IOC_CREATE({size}) failed: errno={e}"))?;
        let handle = create.handle;

        if let Err(e) = alloc_handle_with_probe(nvmap_fd, handle, nvmap_flags, dialect) {
            let _ = xioctl_val(nvmap_fd, NVMAP_IOC_FREE, handle as u64);
            return Err(e);
        }

        let mut get_fd = NvmapCreateHandle {
            size_or_fd: 0,
            handle,
        };
        if let Err(e) = xioctl(nvmap_fd, NVMAP_IOC_GET_FD, &mut get_fd) {
            let _ = xioctl_val(nvmap_fd, NVMAP_IOC_FREE, handle as u64);
            return Err(format!("NVMAP_IOC_GET_FD failed: errno={e}"));
        }
        let dmabuf_fd = get_fd.size_or_fd as i32;

        // SAFETY: Mapping the exported dma-buf fd with validated size.
        let mapped = unsafe {
            mmap(
                core::ptr::null_mut(),
                size,
                PROT_READ | PROT_WRITE,
                MAP_SHARED,
                dmabuf_fd,
                0,
            )
        };
        if mapped == MAP_FAILED {
            let err = last_errno();
            unsafe { close(dmabuf_fd) };
            let _ = xioctl_val(nvmap_fd, NVMAP_IOC_FREE, handle as u64);
            return Err(format!("mmap(dmabuf_fd={dmabuf_fd}) failed: errno={err}"));
        }

        Ok(Self {
            handle,
            dmabuf_fd,
            size,
            cpu: mapped as *mut u8,
            gpu_va: None,
        })
    }

    pub fn map_gpu(&mut self, as_fd: i32, map_flags: u32, va: u64) -> Result<(), String> {
        let mut args = NvgpuAsMapBufferExArgs {
            flags: map_flags,
            compr_kind: NVGPU_KIND_INVALID,
            incompr_kind: 0,
            dmabuf_fd: self.dmabuf_fd as u32,
            page_size: 4096,
            buffer_offset: 0,
            mapping_size: self.size as u64,
            offset: va,
        };
        xioctl(as_fd, NVGPU_AS_IOCTL_MAP_BUFFER_EX, &mut args).map_err(|e| {
            format!("MAP_BUFFER_EX(va=0x{va:x}, flags=0x{map_flags:x}) failed: errno={e}")
        })?;
        self.gpu_va = Some(va);
        Ok(())
    }

    pub fn write_u32_words(&self, byte_offset: usize, words: &[u32]) {
        assert!(byte_offset + words.len() * 4 <= self.size);
        let dst = unsafe { self.cpu.add(byte_offset) as *mut u32 };
        for (i, &w) in words.iter().enumerate() {
            unsafe { write_volatile(dst.add(i), w) };
        }
    }

    pub fn write_bytes(&self, byte_offset: usize, bytes: &[u8]) {
        assert!(byte_offset + bytes.len() <= self.size);
        // SAFETY: Bounds asserted above; destination is mapped write-combined nvmap memory.
        unsafe {
            core::ptr::copy_nonoverlapping(bytes.as_ptr(), self.cpu.add(byte_offset), bytes.len());
        }
    }

    pub fn write_u16_slice(&self, byte_offset: usize, vals: &[u16]) {
        let byte_len = vals.len() * 2;
        assert!(byte_offset + byte_len <= self.size);
        // SAFETY: Bounds asserted above; source and non-overlapping WC buffer are valid.
        unsafe {
            core::ptr::copy_nonoverlapping(
                vals.as_ptr() as *const u8,
                self.cpu.add(byte_offset),
                byte_len,
            );
        }
    }

    pub fn fill_u32(&self, byte_offset: usize, count: usize, val: u32) {
        assert!(byte_offset + count * 4 <= self.size);
        let dst = unsafe { self.cpu.add(byte_offset) as *mut u32 };
        for i in 0..count {
            // SAFETY: Bounds asserted above; stride matches u32 elements.
            unsafe { dst.add(i).write(val) };
        }
    }

    #[inline]
    pub fn read_u32(&self, byte_offset: usize) -> u32 {
        assert!(byte_offset + 4 <= self.size);
        unsafe { read_volatile(self.cpu.add(byte_offset) as *const u32) }
    }

    pub fn read_f32(&self, byte_offset: usize) -> f32 {
        f32::from_bits(self.read_u32(byte_offset))
    }

    #[inline]
    pub fn write_u32(&self, byte_offset: usize, val: u32) {
        assert!(byte_offset + 4 <= self.size);
        unsafe { write_volatile(self.cpu.add(byte_offset) as *mut u32, val) };
    }

    #[inline]
    pub fn write_u64(&self, byte_offset: usize, val: u64) {
        assert!(byte_offset + 8 <= self.size);
        unsafe { write_volatile(self.cpu.add(byte_offset) as *mut u64, val) };
    }

    pub fn teardown(&mut self, nvmap_fd: i32, as_fd: i32) {
        if let Some(va) = self.gpu_va.take() {
            let mut unmap = NvgpuAsUnmapBufferArgs { offset: va };
            let _ = xioctl(as_fd, NVGPU_AS_IOCTL_UNMAP_BUFFER, &mut unmap);
        }
        if !self.cpu.is_null() {
            unsafe { munmap(self.cpu as *mut c_void, self.size) };
            self.cpu = core::ptr::null_mut();
        }
        if self.dmabuf_fd >= 0 {
            unsafe { close(self.dmabuf_fd) };
            self.dmabuf_fd = -1;
        }
        if self.handle != 0 {
            let _ = xioctl_val(nvmap_fd, NVMAP_IOC_FREE, self.handle as u64);
            self.handle = 0;
        }
    }
}

fn alloc_handle_with_probe(
    nvmap_fd: i32,
    handle: u32,
    flags: u32,
    dialect: &mut Option<NvmapAllocDialect>,
) -> Result<(), String> {
    let candidates = match *dialect {
        Some(d) => vec![d],
        None => vec![
            NvmapAllocDialect::R36,
            NvmapAllocDialect::R35,
            NvmapAllocDialect::R39,
        ],
    };

    let mut last_err = ENOTTY;
    for cand in candidates {
        let rc = match cand {
            NvmapAllocDialect::R36 => {
                let mut a = NvmapAllocHandleR36 {
                    handle,
                    heap_mask: NVMAP_HEAP_IOVMM,
                    flags,
                    align: 4096,
                    numa_nid: -1,
                };
                xioctl(nvmap_fd, NVMAP_IOC_ALLOC_R36, &mut a)
            }
            NvmapAllocDialect::R35 => {
                let mut a = NvmapAllocHandleR35 {
                    handle,
                    heap_mask: NVMAP_HEAP_IOVMM,
                    flags,
                    align: 4096,
                };
                xioctl(nvmap_fd, NVMAP_IOC_ALLOC_R35, &mut a)
            }
            NvmapAllocDialect::R39 => {
                let mut a = NvmapAllocHandleR39 {
                    handle,
                    heap_mask: NVMAP_HEAP_IOVMM,
                    flags,
                    align: 4096,
                    numa_nid: -1,
                    pad: 0,
                    va: 0,
                };
                xioctl(nvmap_fd, NVMAP_IOC_ALLOC_R39, &mut a)
            }
        };
        match rc {
            Ok(()) => {
                *dialect = Some(cand);
                return Ok(());
            }
            Err(ENOTTY) => {
                last_err = ENOTTY;
                continue;
            }
            Err(e) => {
                return Err(format!(
                    "NVMAP_IOC_ALLOC({}) failed: errno={e}",
                    cand.label()
                ));
            }
        }
    }
    Err(format!(
        "NVMAP_IOC_ALLOC failed on all dialects: errno={last_err}"
    ))
}

pub fn open_tsg(ctrl_fd: i32) -> Result<i32, String> {
    let mut args = NvgpuGpuOpenTsgArgs::default();
    match xioctl(ctrl_fd, NVGPU_GPU_IOCTL_OPEN_TSG, &mut args) {
        Ok(()) => Ok(args.tsg_fd as i32),
        Err(ENOTTY) => {
            let mut r35 = NvgpuGpuOpenTsgArgsR35::default();
            xioctl(ctrl_fd, NVGPU_GPU_IOCTL_OPEN_TSG_R35, &mut r35)
                .map_err(|e| format!("OPEN_TSG(R35) failed: errno={e}"))?;
            Ok(r35.tsg_fd as i32)
        }
        Err(e) => Err(format!("OPEN_TSG failed: errno={e}")),
    }
}

pub fn setup_bind_channel(
    channel_fd: i32,
    userd_fd: i32,
    gpfifo_fd: i32,
    num_entries: u32,
    usermode: bool,
    verbose: bool,
) -> Result<u32, String> {
    let flags = if usermode {
        NVGPU_CHANNEL_SETUP_BIND_FLAGS_DETERMINISTIC
            | NVGPU_CHANNEL_SETUP_BIND_FLAGS_USERMODE_SUPPORT
    } else {
        0
    };
    let mut args = NvgpuChannelSetupBindArgs {
        num_gpfifo_entries: num_entries,
        num_inflight_jobs: 0,
        flags,
        userd_dmabuf_fd: if usermode { userd_fd } else { 0 },
        gpfifo_dmabuf_fd: gpfifo_fd,
        ..Default::default()
    };
    match xioctl(channel_fd, NVGPU_IOCTL_CHANNEL_SETUP_BIND, &mut args) {
        Ok(()) => {
            if verbose {
                println!(
                    "        SETUP_BIND(R36, usermode={usermode}): token=0x{:x} gpfifo_va=0x{:x} userd_va=0x{:x} mmio_va=0x{:x}",
                    args.work_submit_token,
                    args.gpfifo_gpu_va,
                    args.userd_gpu_va,
                    args.usermode_mmio_gpu_va
                );
            }
            Ok(args.work_submit_token)
        }
        Err(ENOTTY) => {
            let mut r35 = NvgpuChannelSetupBindArgsR35 {
                num_gpfifo_entries: num_entries,
                num_inflight_jobs: 0,
                flags,
                userd_dmabuf_fd: if usermode { userd_fd } else { 0 },
                gpfifo_dmabuf_fd: gpfifo_fd,
                ..Default::default()
            };
            xioctl(channel_fd, NVGPU_IOCTL_CHANNEL_SETUP_BIND_R35, &mut r35)
                .map_err(|e| format!("SETUP_BIND(R35) failed: errno={e}"))?;
            if verbose {
                println!(
                    "        SETUP_BIND(R35, usermode={usermode}): token=0x{:x}",
                    r35.work_submit_token
                );
            }
            Ok(r35.work_submit_token)
        }
        Err(e) => Err(format!("SETUP_BIND(usermode={usermode}) failed: errno={e}")),
    }
}

pub struct GpuSession {
    pub ctrl_fd: i32,
    pub nvmap_fd: i32,
    pub as_fd: i32,
    pub doorbell: *mut u8,
    pub doorbell_len: usize,
    pub space_base: u64,
    pub space_pages: u64,
    pub owns_static_space: bool,
    pub map_flags: u32,
    pub wc_flags: u32,
    pub dialect: Option<NvmapAllocDialect>,
    pub next_va: u64,
    pub bufs: Vec<NvmapBuffer>,
}

impl GpuSession {
    pub fn new(chars: &GpuCharsSummary) -> Result<Self, String> {
        Self::new_inner(chars, true)
    }

    pub fn new_dynamic(chars: &GpuCharsSummary) -> Result<Self, String> {
        Self::new_inner(chars, false)
    }

    fn new_inner(chars: &GpuCharsSummary, reserve_static_space: bool) -> Result<Self, String> {
        let ctrl_fd = open_dev(NVGPU_DEV_CTRL_PATH, O_RDWR | O_CLOEXEC)?;
        let nvmap_fd = match open_dev(NVMAP_DEV_PATH, O_RDWR | O_SYNC | O_CLOEXEC) {
            Ok(fd) => fd,
            Err(e) => {
                unsafe { close(ctrl_fd) };
                return Err(e);
            }
        };

        let r35_dialect = (chars.flags & NVGPU_GPU_FLAGS_SUPPORT_MAP_DIRECT_KIND_CTRL) != 0;
        let io_coherence = (chars.flags & NVGPU_GPU_FLAGS_SUPPORT_IO_COHERENCE) != 0;
        let mut map_flags = NVGPU_AS_MAP_FLAGS_FIXED_OFFSET
            | (NVGPU_AS_MAP_ACCESS_READ_WRITE << NVGPU_AS_MAP_FLAGS_ACCESS_SHIFT);
        if r35_dialect {
            map_flags |= NVGPU_AS_MAP_FLAGS_DIRECT_KIND_CTRL
                | NVGPU_AS_MAP_FLAGS_IO_COHERENT
                | NVGPU_AS_MAP_FLAGS_PLATFORM_ATOMIC;
        } else if io_coherence {
            map_flags |= NVGPU_AS_MAP_FLAGS_SYSTEM_COHERENT;
        }

        let space_base = 0x1_0000_0000u64;
        let space_pages = 0x1_0000u64; // 256 MiB window [4 GiB, 4 GiB + 256 MiB)

        let mut sess = Self {
            ctrl_fd,
            nvmap_fd,
            as_fd: -1,
            doorbell: core::ptr::null_mut(),
            doorbell_len: 0,
            space_base,
            space_pages,
            owns_static_space: reserve_static_space,
            map_flags,
            wc_flags: NVMAP_HANDLE_WRITE_COMBINE | NVMAP_HANDLE_ZEROED_PAGES,
            dialect: None,
            next_va: space_base + 0x0010_0000,
            bufs: Vec::new(),
        };

        // Unified GPU AS [0x4000000, 0x2000000000)
        let mut as_args = NvgpuGpuAllocAsArgs {
            big_page_size: 0,
            as_fd: -1,
            flags: NVGPU_GPU_ALLOC_AS_FLAGS_UNIFIED_VA,
            reserved: 0,
            va_range_start: 0x0400_0000,
            va_range_end: 0x20_0000_0000,
            va_range_split: 0,
            padding: [0; 6],
        };
        xioctl(sess.ctrl_fd, NVGPU_GPU_IOCTL_ALLOC_AS, &mut as_args)
            .map_err(|e| format!("ALLOC_AS failed: errno={e}"))?;
        sess.as_fd = as_args.as_fd;

        if reserve_static_space {
            let mut sp_args = NvgpuAsAllocSpaceArgs {
                pages: space_pages,
                page_size: 4096,
                flags: NVGPU_AS_ALLOC_SPACE_FLAGS_FIXED_OFFSET,
                offset_or_align: space_base,
                padding: [0; 2],
            };
            xioctl(sess.as_fd, NVGPU_AS_IOCTL_ALLOC_SPACE, &mut sp_args)
                .map_err(|e| format!("ALLOC_SPACE failed: errno={e}"))?;
        }

        Ok(sess)
    }

    pub fn alloc_mapped(&mut self, size: usize) -> Result<usize, String> {
        let aligned_size = size.max(4096).next_multiple_of(4096);
        let va = self.next_va;
        let limit = self.space_base + self.space_pages * 4096;
        if va + (aligned_size as u64) > limit {
            return Err(format!(
                "GPU AS window exhausted allocating {aligned_size} bytes at 0x{va:x}"
            ));
        }
        let mut buf = NvmapBuffer::alloc(
            self.nvmap_fd,
            aligned_size,
            self.wc_flags,
            &mut self.dialect,
        )?;
        if let Err(e) = buf.map_gpu(self.as_fd, self.map_flags, va) {
            buf.teardown(self.nvmap_fd, self.as_fd);
            return Err(e);
        }
        self.next_va = va + (aligned_size as u64);
        let idx = self.bufs.len();
        self.bufs.push(buf);
        Ok(idx)
    }

    pub fn alloc_host_only(&mut self, size: usize) -> Result<usize, String> {
        let aligned_size = size.max(4096).next_multiple_of(4096);
        let buf = NvmapBuffer::alloc(
            self.nvmap_fd,
            aligned_size,
            self.wc_flags,
            &mut self.dialect,
        )?;
        let idx = self.bufs.len();
        self.bufs.push(buf);
        Ok(idx)
    }

    pub fn open_channel(
        &mut self,
        chars: &GpuCharsSummary,
        mode: SubmitMode,
        gpfifo_entries: u32,
        verbose: bool,
    ) -> Result<GpuChannel, String> {
        let gpfifo_idx = self.alloc_host_only((gpfifo_entries as usize) * 8)?;
        let userd_idx = self.alloc_host_only(4096)?;
        let err_idx = self.alloc_host_only(4096)?;

        let tsg_fd = open_tsg(self.ctrl_fd)?;

        let mut open_ch = NvgpuGpuOpenChannelArgs {
            runlist_id_or_fd: -1,
        };
        if let Err(e) = xioctl(self.ctrl_fd, NVGPU_GPU_IOCTL_OPEN_CHANNEL, &mut open_ch) {
            unsafe { close(tsg_fd) };
            return Err(format!("OPEN_CHANNEL failed: errno={e}"));
        }
        let channel_fd = open_ch.runlist_id_or_fd;

        let mut ch = GpuChannel {
            tsg_fd,
            channel_fd,
            doorbell: core::ptr::null_mut(),
            doorbell_len: 0,
            active_usermode: false,
            work_submit_token: 0,
            gpfifo_idx,
            userd_idx,
            err_idx,
            gpfifo_entries,
            gp_put: 0,
        };

        let mut bind_as = NvgpuAsBindChannelArgs {
            channel_fd: ch.channel_fd as u32,
        };
        xioctl(self.as_fd, NVGPU_AS_IOCTL_BIND_CHANNEL, &mut bind_as)
            .map_err(|e| format!("AS_IOCTL_BIND_CHANNEL failed: errno={e}"))?;

        let mut bind_tsg = NvgpuTsgBindChannelExArgs {
            channel_fd: ch.channel_fd,
            subcontext_id: 0,
            reserved: [0; 16],
        };
        xioctl(ch.tsg_fd, NVGPU_TSG_IOCTL_BIND_CHANNEL_EX, &mut bind_tsg)
            .map_err(|e| format!("TSG_IOCTL_BIND_CHANNEL_EX failed: errno={e}"))?;

        let mut wdt = NvgpuChannelWdtArgs {
            wdt_status: NVGPU_CHANNEL_DISABLE_WDT,
            timeout_ms: 0,
        };
        let _ = xioctl(ch.channel_fd, NVGPU_IOCTL_CHANNEL_WDT, &mut wdt);

        let mut err_not = NvgpuSetErrorNotifierArgs {
            offset: 0,
            size: 4096,
            mem: self.bufs[err_idx].dmabuf_fd as u32,
            padding: 0,
        };
        let _ = xioctl(
            ch.channel_fd,
            NVGPU_IOCTL_CHANNEL_SET_ERROR_NOTIFIER,
            &mut err_not,
        );

        let supports_usermode = (chars.flags & NVGPU_GPU_FLAGS_SUPPORT_USERMODE_SUBMIT) != 0;
        let use_usermode = match mode {
            SubmitMode::Auto => supports_usermode,
            SubmitMode::Usermode => {
                if !supports_usermode {
                    return Err(
                        "USERMODE_SUBMIT not supported by nvgpu characteristics".to_string()
                    );
                }
                true
            }
            SubmitMode::Ioctl => false,
        };

        if use_usermode {
            ch.work_submit_token = setup_bind_channel(
                ch.channel_fd,
                self.bufs[userd_idx].dmabuf_fd,
                self.bufs[gpfifo_idx].dmabuf_fd,
                gpfifo_entries,
                true,
                verbose,
            )?;
            if self.doorbell.is_null() {
                for len in [65536usize, 4096usize] {
                    let p = unsafe {
                        mmap(
                            core::ptr::null_mut(),
                            len,
                            PROT_READ | PROT_WRITE,
                            MAP_SHARED,
                            self.ctrl_fd,
                            0,
                        )
                    };
                    if p != MAP_FAILED {
                        self.doorbell = p as *mut u8;
                        self.doorbell_len = len;
                        if verbose {
                            println!("        doorbell mapped from ctrl_fd ({len} bytes)");
                        }
                        break;
                    }
                }
            }
            if self.doorbell.is_null() {
                let err = last_errno();
                return Err(format!(
                    "mmap(ctrl_fd) for usermode doorbell failed: errno={err}"
                ));
            }
            ch.doorbell = self.doorbell;
            ch.doorbell_len = self.doorbell_len;
            ch.active_usermode = true;
        } else {
            let _ = setup_bind_channel(
                ch.channel_fd,
                0,
                self.bufs[gpfifo_idx].dmabuf_fd,
                gpfifo_entries,
                false,
                verbose,
            )?;
        }

        Ok(ch)
    }
}

unsafe impl Send for GpuSession {}

impl Drop for GpuSession {
    fn drop(&mut self) {
        if !self.doorbell.is_null() {
            unsafe { munmap(self.doorbell as *mut c_void, self.doorbell_len) };
            self.doorbell = core::ptr::null_mut();
            self.doorbell_len = 0;
        }
        for b in self.bufs.iter_mut().rev() {
            b.teardown(self.nvmap_fd, self.as_fd);
        }
        if self.as_fd >= 0 {
            if self.owns_static_space {
                let mut fs = NvgpuAsFreeSpaceArgs {
                    offset: self.space_base,
                    pages: self.space_pages,
                    page_size: 4096,
                    padding: [0; 3],
                };
                let _ = xioctl(self.as_fd, NVGPU_AS_IOCTL_FREE_SPACE, &mut fs);
            }
            unsafe { close(self.as_fd) };
            self.as_fd = -1;
        }
        if self.nvmap_fd >= 0 {
            unsafe { close(self.nvmap_fd) };
            self.nvmap_fd = -1;
        }
        if self.ctrl_fd >= 0 {
            unsafe { close(self.ctrl_fd) };
            self.ctrl_fd = -1;
        }
    }
}

pub struct GpuChannel {
    pub tsg_fd: i32,
    pub channel_fd: i32,
    pub doorbell: *mut u8,
    pub doorbell_len: usize,
    pub active_usermode: bool,
    pub work_submit_token: u32,
    pub gpfifo_idx: usize,
    pub userd_idx: usize,
    pub err_idx: usize,
    pub gpfifo_entries: u32,
    pub gp_put: u32,
}

impl GpuChannel {
    pub fn alloc_obj_ctx(&self, class_num: u32) -> Result<u64, String> {
        let mut obj = NvgpuAllocObjCtxArgs {
            class_num,
            flags: 0,
            obj_id: 0,
        };
        xioctl(self.channel_fd, NVGPU_IOCTL_CHANNEL_ALLOC_OBJ_CTX, &mut obj)
            .map_err(|e| format!("ALLOC_OBJ_CTX(0x{class_num:04x}) failed: errno={e}"))?;
        Ok(obj.obj_id)
    }

    pub fn submit(&mut self, sess: &GpuSession, gp_entry: GpEntry) -> Result<(), String> {
        self.submit_many(sess, &[gp_entry])
    }

    pub fn submit_many(&mut self, sess: &GpuSession, entries: &[GpEntry]) -> Result<(), String> {
        if entries.is_empty() {
            return Ok(());
        }
        if entries.len() >= self.gpfifo_entries as usize {
            return Err(format!(
                "submit_many(batch={}) exceeds GPFIFO ring capacity ({})",
                entries.len(),
                self.gpfifo_entries
            ));
        }
        if self.active_usermode {
            self.submit_usermode_batch(
                &sess.bufs[self.gpfifo_idx],
                &sess.bufs[self.userd_idx],
                entries,
            );
            Ok(())
        } else {
            let mut raw_entries: Vec<u64> = entries.iter().map(|e| e.0).collect();
            let mut submit = NvgpuSubmitGpfifoArgs {
                gpfifo: raw_entries.as_mut_ptr() as u64,
                num_entries: raw_entries.len() as u32,
                flags: NVGPU_SUBMIT_GPFIFO_FLAGS_FENCE_GET,
                fence_out: NvgpuFence::default(),
            };
            xioctl(
                self.channel_fd,
                NVGPU_IOCTL_CHANNEL_SUBMIT_GPFIFO,
                &mut submit,
            )
            .map_err(|e| format!("SUBMIT_GPFIFO(batch={}) failed: errno={e}", entries.len()))
        }
    }

    /// Zero-syscall usermode submission path.
    #[inline]
    pub fn submit_usermode_hot(
        &mut self,
        gpfifo_buf: &NvmapBuffer,
        userd_buf: &NvmapBuffer,
        gp_entry: GpEntry,
    ) {
        self.submit_usermode_batch(gpfifo_buf, userd_buf, &[gp_entry]);
    }

    /// Zero-syscall batched usermode submission path (one doorbell for N entries).
    #[inline]
    pub fn submit_usermode_batch(
        &mut self,
        gpfifo_buf: &NvmapBuffer,
        userd_buf: &NvmapBuffer,
        entries: &[GpEntry],
    ) {
        for gp_entry in entries {
            let slot = (self.gp_put % self.gpfifo_entries) as usize;
            gpfifo_buf.write_u64(slot * 8, gp_entry.0);
            self.gp_put = (self.gp_put.wrapping_add(1)) % self.gpfifo_entries;
        }
        cpu_dsb_sy();

        userd_buf.write_u32(0x8c, self.gp_put % self.gpfifo_entries);
        cpu_dsb_sy();

        unsafe {
            write_volatile(self.doorbell.add(0x90) as *mut u32, self.work_submit_token);
        }
        cpu_dsb_sy();
    }

    pub fn wait_completion(
        &self,
        sess: &GpuSession,
        comp_idx: usize,
        comp_offset: usize,
        expected: u32,
        timeout: Duration,
        label: &str,
    ) -> Result<(), String> {
        let deadline = Instant::now() + timeout;
        let comp_buf = &sess.bufs[comp_idx];
        let mut spins = 0u32;
        loop {
            cpu_dmb_ld();
            let observed = comp_buf.read_u32(comp_offset);
            if observed == expected {
                return Ok(());
            }
            if Instant::now() >= deadline {
                let gp_get = if self.active_usermode {
                    sess.bufs[self.userd_idx].read_u32(0x88)
                } else {
                    0
                };
                let err_buf = &sess.bufs[self.err_idx];
                let err_ts_lo = err_buf.read_u32(0);
                let err_ts_hi = err_buf.read_u32(4);
                let err_info32 = err_buf.read_u32(8);
                let err_status = err_buf.read_u32(12);
                return Err(format!(
                    "{label} timed out after {:?}: completion=0x{observed:08x} \
                     (expected 0x{expected:08x}), gp_get={gp_get}, gp_put={}, \
                     err_notifier=({err_ts_lo:#x},{err_ts_hi:#x},info={err_info32:#x},status={err_status:#x})",
                    timeout, self.gp_put
                ));
            }
            spins += 1;
            if spins > 1000 {
                std::thread::sleep(Duration::from_micros(50));
            } else {
                core::hint::spin_loop();
            }
        }
    }
}

unsafe impl Send for GpuChannel {}

impl Drop for GpuChannel {
    fn drop(&mut self) {
        // Session owns the shared usermode doorbell mmap and unmaps it on GpuSession::drop.
        self.doorbell = core::ptr::null_mut();
        self.doorbell_len = 0;
        if self.channel_fd >= 0 {
            unsafe { close(self.channel_fd) };
            self.channel_fd = -1;
        }
        if self.tsg_fd >= 0 {
            unsafe { close(self.tsg_fd) };
            self.tsg_fd = -1;
        }
    }
}

pub const MANAGED_VA_BASE: u64 = 0x1_0000_0000;
pub const MANAGED_VA_END: u64 = 0x1e_0000_0000; // 116 GiB inside [0x0400_0000, 0x20_0000_0000)
const MAX_NVMAP_CHUNK_BYTES: usize = 512 * 1024 * 1024;

/// Quiet characteristics probe for library/shim initialization.
pub fn probe_gpu_characteristics(ctrl_fd: i32) -> Result<GpuCharsSummary, String> {
    use core::mem::size_of;
    let mut raw = [0u8; 512];
    let mut req = NvgpuGpuGetCharacteristics {
        buf_size: raw.len() as u64,
        buf_addr: raw.as_mut_ptr() as u64,
    };
    xioctl(ctrl_fd, NVGPU_GPU_IOCTL_GET_CHARACTERISTICS, &mut req)
        .map_err(|e| format!("GET_CHARACTERISTICS failed: errno={e}"))?;

    let chars = if req.buf_size >= size_of::<NvgpuGpuCharacteristicsR36>() as u64 {
        let mut c = NvgpuGpuCharacteristicsR36::default();
        // SAFETY: `raw` holds at least `size_of::<NvgpuGpuCharacteristicsR36>()` bytes.
        unsafe {
            core::ptr::copy_nonoverlapping(
                raw.as_ptr(),
                (&mut c as *mut NvgpuGpuCharacteristicsR36) as *mut u8,
                size_of::<NvgpuGpuCharacteristicsR36>(),
            );
        }
        GpuCharsSummary {
            kernel_struct_bytes: req.buf_size,
            arch: c.arch,
            impl_: c.impl_,
            rev: c.rev,
            num_gpc: c.num_gpc,
            num_tpc_per_gpc: c.num_tpc_per_gpc,
            flags: c.flags,
            twod_class: c.twod_class,
            threed_class: c.threed_class,
            compute_class: c.compute_class,
            gpfifo_class: c.gpfifo_class,
            inline_to_memory_class: c.inline_to_memory_class,
            dma_copy_class: c.dma_copy_class,
            gpc_mask: c.gpc_mask,
            gpu_va_bit_count: c.gpu_va_bit_count,
            chipname: c.chipname,
        }
    } else {
        let mut c = NvgpuGpuCharacteristics::default();
        let copy_len = (req.buf_size as usize).min(size_of::<NvgpuGpuCharacteristics>());
        unsafe {
            core::ptr::copy_nonoverlapping(
                raw.as_ptr(),
                (&mut c as *mut NvgpuGpuCharacteristics) as *mut u8,
                copy_len,
            );
        }
        GpuCharsSummary {
            kernel_struct_bytes: req.buf_size,
            arch: c.arch,
            impl_: c.impl_,
            rev: c.rev,
            num_gpc: c.num_gpc,
            num_tpc_per_gpc: c.num_tpc_per_gpc,
            flags: c.flags,
            twod_class: c.twod_class,
            threed_class: c.threed_class,
            compute_class: c.compute_class,
            gpfifo_class: c.gpfifo_class,
            inline_to_memory_class: c.inline_to_memory_class,
            dma_copy_class: c.dma_copy_class,
            gpc_mask: c.gpc_mask,
            gpu_va_bit_count: c.gpu_va_bit_count,
            chipname: c.chipname,
        }
    };
    Ok(chars)
}

/// First-fit coalescing GPU VA interval allocator inside `[MANAGED_VA_BASE, MANAGED_VA_END)`.
pub struct VaAllocator {
    free: Vec<(u64, u64)>, // sorted disjoint [start, end) intervals
}

impl VaAllocator {
    pub fn new(base: u64, end: u64) -> Self {
        Self {
            free: vec![(base, end)],
        }
    }

    pub fn alloc(&mut self, size: u64) -> Option<u64> {
        self.alloc_aligned(size, 4096)
    }

    pub fn alloc_aligned(&mut self, size: u64, align: u64) -> Option<u64> {
        let align = align.max(4096);
        let aligned = size.max(align).next_multiple_of(align);
        for idx in 0..self.free.len() {
            let (s, e) = self.free[idx];
            let cand = s.next_multiple_of(align);
            if cand <= e && (e - cand) >= aligned {
                let end = cand + aligned;
                if cand == s && end == e {
                    self.free.remove(idx);
                } else if cand == s {
                    self.free[idx].0 = end;
                } else if end == e {
                    self.free[idx].1 = cand;
                } else {
                    self.free[idx].1 = cand;
                    self.free.insert(idx + 1, (end, e));
                }
                return Some(cand);
            }
        }
        None
    }

    pub fn free(&mut self, va: u64, size: u64) {
        let aligned = size.max(4096).next_multiple_of(4096);
        let end = va + aligned;
        let pos = self
            .free
            .binary_search_by_key(&va, |&(s, _)| s)
            .unwrap_or_else(|p| p);
        self.free.insert(pos, (va, end));
        // Coalesce with next
        if pos + 1 < self.free.len() && self.free[pos].1 == self.free[pos + 1].0 {
            self.free[pos].1 = self.free[pos + 1].1;
            self.free.remove(pos + 1);
        }
        // Coalesce with prev
        if pos > 0 && self.free[pos - 1].1 == self.free[pos].0 {
            self.free[pos - 1].1 = self.free[pos].1;
            self.free.remove(pos);
        }
    }
}

struct ManagedChunk {
    handle: u32,
    dmabuf_fd: i32,
    _size: usize,
    gpu_va: Option<u64>,
}

/// Arbitrarily large (multi-GiB capable) unified-memory `nvmap` + `nvgpu` AS buffer
/// mapped contiguously into both CPU and GPU virtual address spaces.
pub struct ManagedBuffer {
    pub gpu_va: u64,
    pub requested_size: usize,
    pub aligned_size: usize,
    pub page_size: u32,
    pub cpu: *mut u8,
    chunks: Vec<ManagedChunk>,
    allocated_space: bool,
}

// SAFETY: ManagedBuffer holds mmap'd DMA buffers owned exclusively behind runtime mutex/sync rules.
unsafe impl Send for ManagedBuffer {}
unsafe impl Sync for ManagedBuffer {}

impl ManagedBuffer {
    pub fn alloc(
        sess: &mut GpuSession,
        va_alloc: &mut VaAllocator,
        size: usize,
        nvmap_flags: u32,
    ) -> Result<Self, String> {
        Self::alloc_with_cache(sess, va_alloc, size, nvmap_flags, false)
    }

    pub fn alloc_with_cache(
        sess: &mut GpuSession,
        va_alloc: &mut VaAllocator,
        size: usize,
        nvmap_flags: u32,
        gpu_cacheable: bool,
    ) -> Result<Self, String> {
        let map_flags = if gpu_cacheable {
            // Matches proprietary libcuda 0x805 for CPU-cached + GPU-L2-cached device allocations.
            NVGPU_AS_MAP_FLAGS_FIXED_OFFSET
                | (NVGPU_AS_MAP_ACCESS_READ_WRITE << NVGPU_AS_MAP_FLAGS_ACCESS_SHIFT)
                | NVGPU_AS_MAP_FLAGS_CACHEABLE
        } else {
            sess.map_flags
        };
        Self::alloc_inner(sess, va_alloc, size, nvmap_flags, map_flags, 4096)
    }

    fn alloc_inner(
        sess: &mut GpuSession,
        va_alloc: &mut VaAllocator,
        size: usize,
        nvmap_flags: u32,
        map_flags: u32,
        page_size: u32,
    ) -> Result<Self, String> {
        let ps = usize::try_from(page_size).unwrap().max(4096);
        let aligned_size = size.max(ps).next_multiple_of(ps);
        let gpu_va = va_alloc.alloc_aligned(aligned_size as u64, ps as u64).ok_or_else(|| {
            format!("GPU VA allocator exhausted allocating {aligned_size} bytes")
        })?;

        let mut sp_args = NvgpuAsAllocSpaceArgs {
            pages: (aligned_size / ps) as u64,
            page_size,
            flags: NVGPU_AS_ALLOC_SPACE_FLAGS_FIXED_OFFSET,
            offset_or_align: gpu_va,
            padding: [0; 2],
        };
        if let Err(e) = xioctl(sess.as_fd, NVGPU_AS_IOCTL_ALLOC_SPACE, &mut sp_args) {
            va_alloc.free(gpu_va, aligned_size as u64);
            return Err(format!(
                "ALLOC_SPACE(va=0x{gpu_va:x}, size={aligned_size}, page_size={page_size}) failed: errno={e}"
            ));
        }

        // Reserve one contiguous virtual span on CPU so chunks overlay contiguously via MAP_FIXED.
        let cpu_base = unsafe {
            mmap(
                core::ptr::null_mut(),
                aligned_size,
                PROT_NONE,
                MAP_PRIVATE | MAP_ANONYMOUS,
                -1,
                0,
            )
        };
        if cpu_base == MAP_FAILED {
            let err = last_errno();
            let mut fs = NvgpuAsFreeSpaceArgs {
                offset: gpu_va,
                pages: (aligned_size / ps) as u64,
                page_size,
                padding: [0; 3],
            };
            let _ = xioctl(sess.as_fd, NVGPU_AS_IOCTL_FREE_SPACE, &mut fs);
            va_alloc.free(gpu_va, aligned_size as u64);
            return Err(format!(
                "mmap(PROT_NONE, size={aligned_size}) failed: errno={err}"
            ));
        }

        let mut mb = Self {
            gpu_va,
            requested_size: size,
            aligned_size,
            page_size,
            cpu: cpu_base as *mut u8,
            chunks: Vec::new(),
            allocated_space: true,
        };

        let mut off = 0usize;
        while off < aligned_size {
            let chunk_len = (aligned_size - off).min(MAX_NVMAP_CHUNK_BYTES);
            let mut create = NvmapCreateHandle {
                size_or_fd: chunk_len as u32,
                handle: 0,
            };
            if let Err(e) = xioctl(sess.nvmap_fd, NVMAP_IOC_CREATE, &mut create) {
                mb.teardown(sess.nvmap_fd, sess.as_fd, va_alloc);
                return Err(format!(
                    "NVMAP_IOC_CREATE({chunk_len}) failed: errno={e}"
                ));
            }
            let handle = create.handle;

            if let Err(e) =
                alloc_handle_with_probe(sess.nvmap_fd, handle, nvmap_flags, &mut sess.dialect)
            {
                let _ = xioctl_val(sess.nvmap_fd, NVMAP_IOC_FREE, handle as u64);
                mb.teardown(sess.nvmap_fd, sess.as_fd, va_alloc);
                return Err(e);
            }

            let mut get_fd = NvmapCreateHandle {
                size_or_fd: 0,
                handle,
            };
            if let Err(e) = xioctl(sess.nvmap_fd, NVMAP_IOC_GET_FD, &mut get_fd) {
                let _ = xioctl_val(sess.nvmap_fd, NVMAP_IOC_FREE, handle as u64);
                mb.teardown(sess.nvmap_fd, sess.as_fd, va_alloc);
                return Err(format!("NVMAP_IOC_GET_FD failed: errno={e}"));
            }
            let dmabuf_fd = get_fd.size_or_fd as i32;

            let chunk_va = gpu_va + (off as u64);
            let mut map_args = NvgpuAsMapBufferExArgs {
                flags: map_flags,
                compr_kind: NVGPU_KIND_INVALID,
                incompr_kind: 0,
                dmabuf_fd: dmabuf_fd as u32,
                page_size,
                buffer_offset: 0,
                mapping_size: chunk_len as u64,
                offset: chunk_va,
            };
            if let Err(e) = xioctl(sess.as_fd, NVGPU_AS_IOCTL_MAP_BUFFER_EX, &mut map_args) {
                unsafe { close(dmabuf_fd) };
                let _ = xioctl_val(sess.nvmap_fd, NVMAP_IOC_FREE, handle as u64);
                mb.teardown(sess.nvmap_fd, sess.as_fd, va_alloc);
                return Err(format!(
                    "MAP_BUFFER_EX(va=0x{chunk_va:x}, size={chunk_len}, ps={page_size}) failed: errno={e}"
                ));
            }

            let mapped = unsafe {
                mmap(
                    mb.cpu.add(off) as *mut c_void,
                    chunk_len,
                    PROT_READ | PROT_WRITE,
                    MAP_SHARED | MAP_FIXED,
                    dmabuf_fd,
                    0,
                )
            };
            if mapped == MAP_FAILED {
                let err = last_errno();
                let mut unmap = NvgpuAsUnmapBufferArgs { offset: chunk_va };
                let _ = xioctl(sess.as_fd, NVGPU_AS_IOCTL_UNMAP_BUFFER, &mut unmap);
                unsafe { close(dmabuf_fd) };
                let _ = xioctl_val(sess.nvmap_fd, NVMAP_IOC_FREE, handle as u64);
                mb.teardown(sess.nvmap_fd, sess.as_fd, va_alloc);
                return Err(format!(
                    "mmap(MAP_FIXED, dmabuf_fd={dmabuf_fd}, len={chunk_len}) failed: errno={err}"
                ));
            }

            mb.chunks.push(ManagedChunk {
                handle,
                dmabuf_fd,
                _size: chunk_len,
                gpu_va: Some(chunk_va),
            });
            off += chunk_len;
        }

        Ok(mb)
    }

    pub fn teardown(&mut self, nvmap_fd: i32, as_fd: i32, va_alloc: &mut VaAllocator) {
        for c in self.chunks.iter_mut().rev() {
            if let Some(va) = c.gpu_va.take() {
                let mut unmap = NvgpuAsUnmapBufferArgs { offset: va };
                let _ = xioctl(as_fd, NVGPU_AS_IOCTL_UNMAP_BUFFER, &mut unmap);
            }
            if c.dmabuf_fd >= 0 {
                unsafe { close(c.dmabuf_fd) };
                c.dmabuf_fd = -1;
            }
            if c.handle != 0 {
                let _ = xioctl_val(nvmap_fd, NVMAP_IOC_FREE, c.handle as u64);
                c.handle = 0;
            }
        }
        self.chunks.clear();
        if !self.cpu.is_null() {
            unsafe { munmap(self.cpu as *mut c_void, self.aligned_size) };
            self.cpu = core::ptr::null_mut();
        }
        if self.allocated_space {
            let ps = self.page_size.max(4096);
            let mut fs = NvgpuAsFreeSpaceArgs {
                offset: self.gpu_va,
                pages: (self.aligned_size / ps as usize) as u64,
                page_size: ps,
                padding: [0; 3],
            };
            let _ = xioctl(as_fd, NVGPU_AS_IOCTL_FREE_SPACE, &mut fs);
            va_alloc.free(self.gpu_va, self.aligned_size as u64);
            self.allocated_space = false;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn va_allocator_allocates_and_coalesces() {
        let mut a = VaAllocator::new(0x1_0000_0000, 0x1_0010_0000);
        let p1 = a.alloc(4096).unwrap();
        let p2 = a.alloc(8192).unwrap();
        let p3 = a.alloc(4096).unwrap();
        assert_eq!(p1, 0x1_0000_0000);
        assert_eq!(p2, 0x1_0000_1000);
        assert_eq!(p3, 0x1_0000_3000);

        a.free(p2, 8192);
        a.free(p1, 4096);
        a.free(p3, 4096);
        assert_eq!(a.free.len(), 1);
        assert_eq!(a.free[0], (0x1_0000_0000, 0x1_0010_0000));
    }

    #[test]
    fn va_allocator_aligns_64k_and_coalesces() {
        let mut a = VaAllocator::new(0x1_0000_0000, 0x1_0010_0000);
        let p1 = a.alloc(4096).unwrap();
        let p2 = a.alloc_aligned(65536, 65536).unwrap();
        assert_eq!(p1, 0x1_0000_0000);
        assert_eq!(p2, 0x1_0001_0000);
        let p3 = a.alloc(4096).unwrap();
        assert_eq!(p3, 0x1_0000_1000);

        a.free(p1, 4096);
        a.free(p2, 65536);
        a.free(p3, 4096);
        assert_eq!(a.free, vec![(0x1_0000_0000, 0x1_0010_0000)]);
    }
}
