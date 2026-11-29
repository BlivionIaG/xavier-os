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

pub fn open_dev(path: &str, flags: i32) -> Result<i32, String> {
    let cpath = CString::new(path).map_err(|e| format!("invalid path {path}: {e}"))?;
    // SAFETY: `cpath` is NUL-terminated and valid for the duration of `open`.
    let fd = unsafe { open(cpath.as_ptr() as *const u8, flags) };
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
        let dst = unsafe { self.cpu.add(byte_offset) };
        for (i, &b) in bytes.iter().enumerate() {
            unsafe { write_volatile(dst.add(i), b) };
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
    pub fn write_u16(&self, byte_offset: usize, val: u16) {
        assert!(byte_offset + 2 <= self.size);
        unsafe { write_volatile(self.cpu.add(byte_offset) as *mut u16, val) };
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
                return Err(format!("NVMAP_IOC_ALLOC({}) failed: errno={e}", cand.label()));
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
        NVGPU_CHANNEL_SETUP_BIND_FLAGS_DETERMINISTIC | NVGPU_CHANNEL_SETUP_BIND_FLAGS_USERMODE_SUPPORT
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
    pub map_flags: u32,
    pub wc_flags: u32,
    pub dialect: Option<NvmapAllocDialect>,
    pub next_va: u64,
    pub bufs: Vec<NvmapBuffer>,
}

impl GpuSession {
    pub fn new(chars: &GpuCharsSummary) -> Result<Self, String> {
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

        let mut sp_args = NvgpuAsAllocSpaceArgs {
            pages: space_pages,
            page_size: 4096,
            flags: NVGPU_AS_ALLOC_SPACE_FLAGS_FIXED_OFFSET,
            offset_or_align: space_base,
            padding: [0; 2],
        };
        xioctl(sess.as_fd, NVGPU_AS_IOCTL_ALLOC_SPACE, &mut sp_args)
            .map_err(|e| format!("ALLOC_SPACE failed: errno={e}"))?;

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
        let mut buf =
            NvmapBuffer::alloc(self.nvmap_fd, aligned_size, self.wc_flags, &mut self.dialect)?;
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
        let buf =
            NvmapBuffer::alloc(self.nvmap_fd, aligned_size, self.wc_flags, &mut self.dialect)?;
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

        let mut open_ch = NvgpuGpuOpenChannelArgs { runlist_id_or_fd: -1 };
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
                    return Err("USERMODE_SUBMIT not supported by nvgpu characteristics".to_string());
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
                return Err(format!("mmap(ctrl_fd) for usermode doorbell failed: errno={err}"));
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
            let mut fs = NvgpuAsFreeSpaceArgs {
                offset: self.space_base,
                pages: self.space_pages,
                page_size: 4096,
                padding: [0; 3],
            };
            let _ = xioctl(self.as_fd, NVGPU_AS_IOCTL_FREE_SPACE, &mut fs);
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
        if self.active_usermode {
            self.submit_usermode_hot(
                &sess.bufs[self.gpfifo_idx],
                &sess.bufs[self.userd_idx],
                gp_entry,
            );
            Ok(())
        } else {
            let mut raw_entry = gp_entry.0;
            let mut submit = NvgpuSubmitGpfifoArgs {
                gpfifo: (&mut raw_entry as *mut u64) as u64,
                num_entries: 1,
                flags: NVGPU_SUBMIT_GPFIFO_FLAGS_FENCE_GET,
                fence_out: NvgpuFence::default(),
            };
            xioctl(self.channel_fd, NVGPU_IOCTL_CHANNEL_SUBMIT_GPFIFO, &mut submit)
                .map_err(|e| format!("SUBMIT_GPFIFO failed: errno={e}"))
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
        let slot = (self.gp_put % self.gpfifo_entries) as usize;
        gpfifo_buf.write_u64(slot * 8, gp_entry.0);
        cpu_dsb_sy();

        self.gp_put = self.gp_put.wrapping_add(1);
        userd_buf.write_u32(0x8c, self.gp_put);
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
