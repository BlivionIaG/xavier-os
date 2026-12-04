//! Zero-`libcuda.so.1` CUDA Driver API shim backed directly by GV11B `nvgpu` +
//! `nvmap` hardware queues, Volta QMD 2.2 descriptors, and `USERMODE_SUBMIT`.
//!
//! Exports the CUDA 12.x Driver API symbols imported by `TensorFold` (see
//! `zig/src/cuda/abi.zig`) so binaries running with
//! `LD_LIBRARY_PATH=/opt/nvdriver-gv11b/cuda-shim` execute entirely through
//! `nvdriver` userspace with zero proprietary `libcuda.so.1` loaded.

#![allow(non_snake_case, non_camel_case_types)]

use core::ffi::{c_char, c_int, c_uint, c_void, CStr};
use core::num::NonZeroU32;
use core::ptr::{read_volatile, write_volatile};
use std::collections::{BTreeMap, HashMap};
use std::fs;
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use nv_rs_core::channels::{GpEntry, HostFormat};

use crate::cubin::{
    extract_elf_from_image, pack_cb0_params_into, parse_cubin_module, CubinKernel,
    CUDA_LOCAL_MEM_WINDOW, CUDA_SHARED_MEM_WINDOW,
};
use crate::gpu_ctx::{
    cpu_dmb_ld, cpu_dsb_sy, open_dev, probe_gpu_characteristics, GpuChannel, GpuSession,
    ManagedBuffer, SubmitMode, VaAllocator, MANAGED_VA_BASE, MANAGED_VA_END,
};
use crate::nvgpu_abi::{
    close, GpuCharsSummary, NVGPU_DEV_CTRL_PATH, NVMAP_HANDLE_CACHEABLE,
    NVMAP_HANDLE_WRITE_COMBINE, NVMAP_HANDLE_ZEROED_PAGES, O_CLOEXEC, O_RDWR, VOLTA_DMA_COPY_A,
};
use crate::qmd::{
    encode_qmd_22_ext, patch_qmd_completion, patch_qmd_seq, write_ce_copy_1d, write_ce_copy_2d,
    write_ce_init_pushbuffer, write_channel_init_pushbuffer, write_fast_launch_pushbuffer,
    ExtraConstBuf, Qmd22ExtParams, CHANNEL_INIT_WORDS, FAST_LAUNCH_WORDS, QMD_WORDS,
};

pub type CUresult = c_int;
pub type CUdevice = c_int;
pub type CUdeviceptr = u64;
pub type CUcontext = *mut c_void;
pub type CUmodule = *mut c_void;
pub type CUfunction = *mut c_void;
pub type CUstream = *mut c_void;
pub type CUevent = *mut c_void;
pub type CUgraph = *mut c_void;
pub type CUgraphNode = *mut c_void;
pub type CUgraphExec = *mut c_void;

pub const CUDA_SUCCESS: CUresult = 0;
pub const CUDA_ERROR_INVALID_VALUE: CUresult = 1;
pub const CUDA_ERROR_OUT_OF_MEMORY: CUresult = 2;
pub const CUDA_ERROR_NOT_INITIALIZED: CUresult = 3;
pub const CUDA_ERROR_INVALID_CONTEXT: CUresult = 201;
pub const CUDA_ERROR_INVALID_IMAGE: CUresult = 200;
pub const CUDA_ERROR_INVALID_HANDLE: CUresult = 400;
pub const CUDA_ERROR_NOT_FOUND: CUresult = 500;
pub const CUDA_ERROR_NOT_READY: CUresult = 600;
pub const CUDA_ERROR_LAUNCH_FAILED: CUresult = 719;
pub const CUDA_ERROR_NOT_PERMITTED: CUresult = 800;
pub const CUDA_ERROR_UNKNOWN: CUresult = 999;

const CU_MEMORYTYPE_HOST: c_int = 1;
const CU_MEMORYTYPE_DEVICE: c_int = 2;

const PRIMARY_CTX_HANDLE: usize = 0x1001;
const RING_SLOTS: usize = 4096;
const RING_SLOT_BYTES: usize = 4096;
const RING_QMD_OFF: usize = 0x000;
const RING_PUSH_OFF: usize = 0x100;
const RING_CB0_OFF: usize = 0x200;
const RING_CB0_CAP: usize = RING_SLOT_BYTES - RING_CB0_OFF; // 3584 B
const GPFIFO_ENTRIES: u32 = 8192;
const CE_SUBCH: u8 = 4;
const STAGING_BYTES: usize = 16 * 1024 * 1024;
const GP_BATCH_LIMIT: usize = 32;
const LMEM_PER_TPC_BYTES: usize = 8 * 1024 * 1024;
const NUM_TPCS_GV11B: usize = 4;
const TOTAL_LMEM_BYTES: usize = LMEM_PER_TPC_BYTES * NUM_TPCS_GV11B;

#[repr(C)]
#[derive(Clone, Copy)]
pub struct CUDA_MEMCPY2D {
    pub srcXInBytes: usize,
    pub srcY: usize,
    pub srcMemoryType: c_int,
    pub srcHost: *const c_void,
    pub srcDevice: CUdeviceptr,
    pub srcArray: *mut c_void,
    pub srcPitch: usize,
    pub dstXInBytes: usize,
    pub dstY: usize,
    pub dstMemoryType: c_int,
    pub dstHost: *mut c_void,
    pub dstDevice: CUdeviceptr,
    pub dstArray: *mut c_void,
    pub dstPitch: usize,
    pub WidthInBytes: usize,
    pub Height: usize,
}

unsafe impl Send for CUDA_MEMCPY2D {}

#[repr(C)]
#[derive(Clone, Copy)]
pub union CUlaunchAttributeValue {
    pub pad: [u8; 64],
    pub align8: *mut c_void,
    pub int_val: c_int,
    pub cluster_dim: [c_uint; 3],
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct CUlaunchAttribute {
    pub id: c_uint,
    pub pad: [u8; 4],
    pub value: CUlaunchAttributeValue,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct CUlaunchConfig {
    pub gridDimX: c_uint,
    pub gridDimY: c_uint,
    pub gridDimZ: c_uint,
    pub blockDimX: c_uint,
    pub blockDimY: c_uint,
    pub blockDimZ: c_uint,
    pub sharedMemBytes: c_uint,
    pub hStream: CUstream,
    pub attrs: *mut CUlaunchAttribute,
    pub numAttrs: c_uint,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct CUDA_KERNEL_NODE_PARAMS_v2 {
    pub func: CUfunction,
    pub gridDimX: c_uint,
    pub gridDimY: c_uint,
    pub gridDimZ: c_uint,
    pub blockDimX: c_uint,
    pub blockDimY: c_uint,
    pub blockDimZ: c_uint,
    pub sharedMemBytes: c_uint,
    pub kernelParams: *mut *mut c_void,
    pub extra: *mut *mut c_void,
    pub kern: *mut c_void,
    pub ctx: CUcontext,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct CUexecUpdateResultInfo {
    pub result: c_uint,
    pub errorNode: CUgraphNode,
    pub errorFromNode: CUgraphNode,
}

struct LoadedFunction {
    _module_id: usize,
    kernel: CubinKernel,
    code_va: u64,
    const2_va: Option<(u64, u32)>,
    const3_va: Option<(u64, u32)>,
    const4_va: Option<(u64, u32)>,
    name_cstr: Vec<u8>,
    max_dyn_shared: u32,
}

struct LoadedModule {
    backing_bufs: Vec<u64>, // gpu_vas to tear down on cuModuleUnload
    func_ids: Vec<usize>,
    globals: HashMap<String, (u64, usize)>,
}

struct StreamState {
    capturing: Option<usize>, // graph_id when active
}

struct EventState {
    recorded_seq: u32,
    recorded_at: Option<Instant>,
}

#[derive(Clone)]
enum GraphOp {
    Kernel {
        func_id: usize,
        grid: [u32; 3],
        block: [u16; 3],
        shared_bytes: u32,
        cb0: Vec<u8>,
    },
    MemcpyDtoD {
        dst: u64,
        src: u64,
        bytes: usize,
    },
    MemcpyHtoD {
        dst: u64,
        src_host: usize,
        bytes: usize,
    },
    MemcpyDtoH {
        dst_host: usize,
        src: u64,
        bytes: usize,
    },
    Memcpy2D {
        params: CUDA_MEMCPY2D,
    },
    MemsetD8 {
        dst: u64,
        val: u8,
        count: usize,
    },
    MemsetD32 {
        dst: u64,
        val: u32,
        count: usize,
    },
}

struct GraphState {
    ops: Vec<GraphOp>,
}

#[derive(Clone, Copy)]
struct PendingLaunch {
    gp: GpEntry,
    qmd_cpu: *mut u32,
    w4_base: u32,
    w11_base: u32,
    seq: u32,
}

#[derive(Clone)]
struct CompiledKernelMeta {
    slot_va: u64,
    slot_cpu: *mut u8,
    cb0_cap: usize,
    func_id: usize,
    grid: [u32; 3],
    block: [u16; 3],
    shared_bytes: u32,
    has_completion: bool,
}

enum ExecSegment {
    Kernels {
        gps: Vec<GpEntry>,
        last_qmd_cpu: *mut u32,
    },
    Op(GraphOp),
}

struct ExecGraphState {
    ops: Vec<GraphOp>,
    buf_va: Option<u64>,
    segments: Vec<ExecSegment>,
    kernel_meta: HashMap<usize, CompiledKernelMeta>,
    last_seq: u32,
}

struct HostReg {
    _len: usize,
}

#[derive(Clone, Copy)]
struct LaunchTrace {
    seq: u32,
    gp_slot: u32,
    func_id: usize,
    code_va: u64,
    code_len: usize,
    grid: [u32; 3],
    block: [u16; 3],
    smem: u32,
    local_mem: u32,
}

struct GpuBackend {
    _chars: GpuCharsSummary,
    sess: GpuSession,
    ch: GpuChannel,
    ce_ch: Option<GpuChannel>,
    va_alloc: VaAllocator,
    allocs: BTreeMap<u64, ManagedBuffer>,
    ring_va: u64,
    sem_va: u64,
    staging_va: u64,
    _lmem_va: u64,
    slot_seq: Vec<u32>,
    next_slot: usize,
    next_seq: u32,
    ce_seq: u32,
    completed_seq: u32,
    pending_sync: bool,
    pending_gp: Vec<PendingLaunch>,
    use_wc: bool,
    faulted: bool,
    trace_ring: Vec<LaunchTrace>,
    trace_pos: usize,
    host_allocs: BTreeMap<usize, (u64, usize)>, // cpu_base -> (gpu_va, size)
    host_regs: HashMap<usize, HostReg>,
    modules: HashMap<usize, LoadedModule>,
    functions: HashMap<usize, LoadedFunction>,
    streams: HashMap<usize, StreamState>,
    events: HashMap<usize, EventState>,
    graphs: HashMap<usize, GraphState>,
    exec_graphs: HashMap<usize, ExecGraphState>,
    graph_node_index: HashMap<usize, (usize, usize)>, // node_handle -> (graph_id, op_idx)
    next_handle: usize,
    retain_count: usize,
    current_ctx: CUcontext,
}

unsafe impl Send for GpuBackend {}

struct ShimRuntime {
    initialized: bool,
    gpu: Option<GpuBackend>,
    data_nvmap_flags: u32,
    use_wc: bool,
}

static RUNTIME: OnceLock<Mutex<ShimRuntime>> = OnceLock::new();

fn runtime_lock() -> std::sync::MutexGuard<'static, ShimRuntime> {
    let m = RUNTIME.get_or_init(|| {
        let use_wc = std::env::var("NVDRIVER_CUDA_WC").ok().as_deref() == Some("1");
        let data_nvmap_flags = if use_wc {
            NVMAP_HANDLE_WRITE_COMBINE | NVMAP_HANDLE_ZEROED_PAGES
        } else {
            NVMAP_HANDLE_CACHEABLE | NVMAP_HANDLE_ZEROED_PAGES
        };
        Mutex::new(ShimRuntime {
            initialized: false,
            gpu: None,
            data_nvmap_flags,
            use_wc,
        })
    });
    match m.lock() {
        Ok(g) => g,
        Err(poisoned) => poisoned.into_inner(),
    }
}

impl GpuBackend {
    fn new(use_wc: bool) -> Result<Self, String> {
        let ctrl_fd = open_dev(NVGPU_DEV_CTRL_PATH, O_RDWR | O_CLOEXEC)?;
        let chars_res = probe_gpu_characteristics(ctrl_fd);
        unsafe { close(ctrl_fd) };
        let chars = chars_res?;

        let mut sess = GpuSession::new_dynamic(&chars)?;
        let mut va_alloc = VaAllocator::new(MANAGED_VA_BASE, MANAGED_VA_END);
        let wc_flags = NVMAP_HANDLE_WRITE_COMBINE | NVMAP_HANDLE_ZEROED_PAGES;

        let mut ch = sess.open_channel(&chars, SubmitMode::Auto, GPFIFO_ENTRIES, false)?;
        let _ = ch.alloc_obj_ctx(crate::nvgpu_abi::VOLTA_COMPUTE_A)?;
        let same_ch_ce = ch.alloc_obj_ctx(VOLTA_DMA_COPY_A).is_ok();
        let mut ce_ch = if same_ch_ce {
            None
        } else {
            let ce = sess.open_channel(&chars, SubmitMode::Auto, 1024, false)?;
            let _ = ce.alloc_obj_ctx(VOLTA_DMA_COPY_A)?;
            Some(ce)
        };

        let mut allocs = BTreeMap::new();
        let ring_mb =
            ManagedBuffer::alloc(&mut sess, &mut va_alloc, RING_SLOTS * RING_SLOT_BYTES, wc_flags)?;
        let ring_va = ring_mb.gpu_va;
        allocs.insert(ring_va, ring_mb);

        let sem_mb = ManagedBuffer::alloc(&mut sess, &mut va_alloc, 4096, wc_flags)?;
        let sem_va = sem_mb.gpu_va;
        unsafe {
            write_volatile(sem_mb.cpu as *mut u32, 0);
            write_volatile((sem_mb.cpu as *mut u32).add(16), 0); // +64 B CE fallback sem
        }
        allocs.insert(sem_va, sem_mb);

        let staging_mb = ManagedBuffer::alloc(&mut sess, &mut va_alloc, STAGING_BYTES, wc_flags)?;
        let staging_va = staging_mb.gpu_va;
        allocs.insert(staging_va, staging_mb);

        let lmem_mb = ManagedBuffer::alloc_with_cache(
            &mut sess,
            &mut va_alloc,
            TOTAL_LMEM_BYTES,
            NVMAP_HANDLE_CACHEABLE | NVMAP_HANDLE_ZEROED_PAGES,
            !use_wc,
        )?;
        let lmem_va = lmem_mb.gpu_va;
        allocs.insert(lmem_va, lmem_mb);

        let mut init_words = [0u32; CHANNEL_INIT_WORDS];
        write_channel_init_pushbuffer(
            &mut init_words,
            CUDA_SHARED_MEM_WINDOW,
            CUDA_LOCAL_MEM_WINDOW,
            lmem_va,
            LMEM_PER_TPC_BYTES as u64,
            8,
        )
        .map_err(|e| format!("channel_init pushbuffer failed: {e:?}"))?;

        let init_slot_off = 0usize;
        let mut init_len_words = CHANNEL_INIT_WORDS;
        unsafe {
            let init_cpu = allocs.get(&ring_va).unwrap().cpu.add(init_slot_off) as *mut u32;
            for (i, &w) in init_words.iter().enumerate() {
                write_volatile(init_cpu.add(i), w);
            }
            if same_ch_ce {
                let mut ce_init = [0u32; 2];
                write_ce_init_pushbuffer(&mut ce_init, CE_SUBCH)
                    .map_err(|e| format!("ce_init pushbuffer failed: {e:?}"))?;
                for (i, &w) in ce_init.iter().enumerate() {
                    write_volatile(init_cpu.add(CHANNEL_INIT_WORDS + i), w);
                }
                init_len_words += 2;
            }
        }
        cpu_dsb_sy();
        let gp = GpEntry::encode(
            HostFormat::Turing,
            ring_va + init_slot_off as u64,
            (init_len_words * 4) as u32,
            false,
        )
        .map_err(|e| format!("init GpEntry failed: {e:?}"))?;
        ch.submit(&sess, gp)?;

        let mut start_slot = 1usize;
        if let Some(ref mut ce) = ce_ch {
            let ce_slot_off = RING_SLOT_BYTES;
            let mut ce_init = [0u32; 2];
            write_ce_init_pushbuffer(&mut ce_init, CE_SUBCH)
                .map_err(|e| format!("ce_init pushbuffer failed: {e:?}"))?;
            unsafe {
                let ce_cpu = allocs.get(&ring_va).unwrap().cpu.add(ce_slot_off) as *mut u32;
                for (i, &w) in ce_init.iter().enumerate() {
                    write_volatile(ce_cpu.add(i), w);
                }
            }
            cpu_dsb_sy();
            let ce_gp = GpEntry::encode(
                HostFormat::Turing,
                ring_va + ce_slot_off as u64,
                8,
                false,
            )
            .map_err(|e| format!("ce init GpEntry failed: {e:?}"))?;
            ce.submit(&sess, ce_gp)?;
            start_slot = 2;
        }

        let mut streams = HashMap::new();
        streams.insert(0, StreamState { capturing: None });

        Ok(Self {
            _chars: chars,
            sess,
            ch,
            ce_ch,
            va_alloc,
            allocs,
            ring_va,
            sem_va,
            staging_va,
            _lmem_va: lmem_va,
            slot_seq: vec![0u32; RING_SLOTS],
            next_slot: start_slot,
            next_seq: 1,
            ce_seq: 1,
            completed_seq: 0,
            pending_sync: false,
            pending_gp: Vec::with_capacity(GP_BATCH_LIMIT),
            use_wc,
            faulted: false,
            trace_ring: Vec::with_capacity(64),
            trace_pos: 0,
            host_allocs: BTreeMap::new(),
            host_regs: HashMap::new(),
            modules: HashMap::new(),
            functions: HashMap::new(),
            streams,
            events: HashMap::new(),
            graphs: HashMap::new(),
            exec_graphs: HashMap::new(),
            graph_node_index: HashMap::new(),
            next_handle: 0x2000,
            retain_count: 1,
            current_ctx: PRIMARY_CTX_HANDLE as CUcontext,
        })
    }

    #[inline]
    fn alloc_handle(&mut self) -> usize {
        let h = self.next_handle;
        self.next_handle += 1;
        h
    }

    fn alloc_managed(&mut self, bytes: usize, nvmap_flags: u32) -> Result<u64, String> {
        let gpu_cacheable = (nvmap_flags & 0x3) != NVMAP_HANDLE_WRITE_COMBINE;
        let mb = ManagedBuffer::alloc_with_cache(
            &mut self.sess,
            &mut self.va_alloc,
            bytes,
            nvmap_flags,
            gpu_cacheable,
        )?;
        let va = mb.gpu_va;
        self.allocs.insert(va, mb);
        Ok(va)
    }

    fn alloc_host_coherent(&mut self, bytes: usize) -> Result<u64, String> {
        let wc_flags = NVMAP_HANDLE_WRITE_COMBINE | NVMAP_HANDLE_ZEROED_PAGES;
        let mb = ManagedBuffer::alloc_with_cache(
            &mut self.sess,
            &mut self.va_alloc,
            bytes,
            wc_flags,
            false,
        )?;
        let va = mb.gpu_va;
        self.allocs.insert(va, mb);
        Ok(va)
    }

    fn free_managed(&mut self, va: u64) -> Result<(), String> {
        if self.pending_sync {
            self.wait_all()?;
        }
        let mut mb = self
            .allocs
            .remove(&va)
            .ok_or_else(|| format!("unknown GPU allocation 0x{va:x}"))?;
        mb.teardown(self.sess.nvmap_fd, self.sess.as_fd, &mut self.va_alloc);
        Ok(())
    }

    #[inline]
    fn resolve_va(&self, va: u64, len: usize) -> Result<*mut u8, String> {
        let (&base, mb) = self
            .allocs
            .range(..=va)
            .next_back()
            .ok_or_else(|| format!("GPU ptr 0x{va:x} not mapped"))?;
        let off = usize::try_from(va - base).map_err(|_| "VA offset overflow")?;
        if off.saturating_add(len) > mb.aligned_size {
            return Err(format!(
                "GPU access [0x{va:x}..+0x{len:x}) exceeds allocation [0x{base:x}..+0x{:x})",
                mb.aligned_size
            ));
        }
        Ok(unsafe { mb.cpu.add(off) })
    }

    #[inline]
    fn resolve_va_only(&self, va: u64, len: usize) -> Result<(), String> {
        let (&base, mb) = self
            .allocs
            .range(..=va)
            .next_back()
            .ok_or_else(|| format!("GPU ptr 0x{va:x} not mapped"))?;
        let off = usize::try_from(va - base).map_err(|_| "VA offset overflow")?;
        if off.saturating_add(len) > mb.aligned_size {
            return Err(format!(
                "GPU access [0x{va:x}..+0x{len:x}) exceeds allocation [0x{base:x}..+0x{:x})",
                mb.aligned_size
            ));
        }
        Ok(())
    }

    #[inline]
    fn resolve_host_va(&self, ptr: usize, len: usize) -> Option<u64> {
        let (&base, &(va, alloc_len)) = self.host_allocs.range(..=ptr).next_back()?;
        let off = ptr - base;
        if off.saturating_add(len) <= alloc_len {
            Some(va + off as u64)
        } else {
            None
        }
    }

    #[inline]
    fn alloc_seq(&mut self) -> NonZeroU32 {
        let mut s = self.next_seq;
        if s == 0 {
            s = 1;
        }
        self.next_seq = s.wrapping_add(1);
        if self.next_seq == 0 {
            self.next_seq = 1;
        }
        NonZeroU32::new(s).unwrap()
    }

    #[inline]
    fn sem_read(&self) -> u32 {
        cpu_dmb_ld();
        let cpu = self.allocs.get(&self.sem_va).unwrap().cpu as *const u32;
        unsafe { read_volatile(cpu) }
    }

    #[inline]
    fn seq_reached(observed: u32, target: u32) -> bool {
        if target == 0 {
            return true;
        }
        observed != 0 && observed.wrapping_sub(target) < 0x8000_0000
    }

    fn flush_gp(&mut self) -> Result<(), String> {
        if self.pending_gp.is_empty() {
            return Ok(());
        }
        let n = self.pending_gp.len();
        let last = self.pending_gp[n - 1];
        let seq = NonZeroU32::new(last.seq).ok_or_else(|| "zero seq in pending_gp".to_string())?;
        unsafe {
            patch_qmd_completion(
                last.qmd_cpu,
                last.w4_base,
                last.w11_base,
                self.sem_va,
                seq,
            );
        }
        cpu_dsb_sy();
        let mut gp_buf = [GpEntry(0); GP_BATCH_LIMIT];
        for (i, p) in self.pending_gp.iter().enumerate() {
            gp_buf[i] = p.gp;
        }
        self.pending_gp.clear();
        self.ch.submit_many(&self.sess, &gp_buf[..n])
    }

    fn wait_seq(&mut self, target: u32) -> Result<(), String> {
        if self.faulted {
            return Err("GPU channel already faulted".to_string());
        }
        self.flush_gp()?;
        if target == 0 || Self::seq_reached(self.completed_seq, target) {
            cpu_dmb_ld();
            return Ok(());
        }
        let hard_deadline = Instant::now() + Duration::from_secs(180);
        let mut stall_deadline = Instant::now() + Duration::from_secs(10);
        let mut last_obs = self.sem_read();
        let mut last_gp_get = if self.ch.active_usermode {
            self.sess.bufs[self.ch.userd_idx].read_u32(0x88)
        } else {
            0
        };
        let mut spins = 0u32;
        loop {
            let obs = self.sem_read();
            if obs != 0 {
                self.completed_seq = obs;
            }
            if Self::seq_reached(obs, target) {
                if !self.pending_sync || Self::seq_reached(obs, self.last_submitted_seq()) {
                    self.pending_sync = false;
                }
                return Ok(());
            }
            if obs != last_obs {
                last_obs = obs;
                stall_deadline = Instant::now() + Duration::from_secs(10);
            }
            let now = Instant::now();
            if now >= stall_deadline {
                let gp_get = if self.ch.active_usermode {
                    self.sess.bufs[self.ch.userd_idx].read_u32(0x88)
                } else {
                    0
                };
                if gp_get != last_gp_get && now < hard_deadline {
                    last_gp_get = gp_get;
                    stall_deadline = now + Duration::from_secs(10);
                } else {
                    self.faulted = true;
                    self.pending_sync = false;
                    let mut recent = String::new();
                    for t in &self.trace_ring {
                        if t.seq > obs.saturating_sub(3) && t.seq <= obs + 16 {
                            use core::fmt::Write;
                            let name = self
                                .functions
                                .get(&t.func_id)
                                .map(|f| f.kernel.name.as_str())
                                .unwrap_or("?");
                            let _ = write!(
                                recent,
                                "\n  seq={} gp={} name={} code=[0x{:x}..0x{:x}) grid={:?} block={:?} smem={} lmem={}",
                                t.seq, t.gp_slot, name, t.code_va, t.code_va + t.code_len as u64,
                                t.grid, t.block, t.smem, t.local_mem
                            );
                        }
                    }
                    return Err(format!(
                        "GPU timeout waiting for seq={target} (observed={obs}, gp_get={gp_get}, gp_put={}){recent}",
                        self.ch.gp_put
                    ));
                }
            }
            spins += 1;
            if spins > 2000 {
                std::thread::sleep(Duration::from_micros(25));
            } else {
                core::hint::spin_loop();
            }
        }
    }

    #[inline]
    fn last_submitted_seq(&self) -> u32 {
        let prev = self.next_seq.wrapping_sub(1);
        if prev == 0 {
            u32::MAX
        } else {
            prev
        }
    }

    fn wait_all(&mut self) -> Result<(), String> {
        if !self.pending_sync {
            return Ok(());
        }
        let target = self.last_submitted_seq();
        self.wait_seq(target)?;
        self.pending_sync = false;
        Ok(())
    }

    #[inline]
    fn reserve_ring_slot(&mut self) -> Result<(usize, u64, *mut u8), String> {
        let slot = self.next_slot % RING_SLOTS;
        let prev_seq = self.slot_seq[slot];
        if prev_seq != 0 {
            self.wait_seq(prev_seq)?;
        }
        let slot_off = slot * RING_SLOT_BYTES;
        let slot_va = self.ring_va + slot_off as u64;
        let slot_cpu = unsafe { self.allocs.get(&self.ring_va).unwrap().cpu.add(slot_off) };
        self.next_slot = self.next_slot.wrapping_add(1);
        Ok((slot, slot_va, slot_cpu))
    }

    fn submit_ce_copy_1d(
        &mut self,
        src_va: u64,
        dst_va: u64,
        bytes: usize,
        wait: bool,
    ) -> Result<(), String> {
        if bytes == 0 {
            return Ok(());
        }
        const MAX_CE_CHUNK: usize = 256 * 1024 * 1024;
        self.flush_gp()?;
        let mut off = 0usize;
        while off < bytes {
            let chunk = (bytes - off).min(MAX_CE_CHUNK);
            let is_last = off + chunk == bytes;
            let s_va = src_va + off as u64;
            let d_va = dst_va + off as u64;
            if self.ce_ch.is_some() {
                self.wait_all()?;
                let (slot, slot_va, slot_cpu) = self.reserve_ring_slot()?;
                self.ce_seq = self.ce_seq.wrapping_add(1).max(1);
                let cseq = self.ce_seq;
                let ce_sem_va = self.sem_va + 64;
                let mut words = [0u32; 16];
                let nw = write_ce_copy_1d(
                    &mut words,
                    CE_SUBCH,
                    s_va,
                    d_va,
                    chunk as u32,
                    Some((ce_sem_va, cseq)),
                )
                .map_err(|e| format!("write_ce_copy_1d failed: {e:?}"))?;
                unsafe {
                    let push_dst = slot_cpu.add(RING_PUSH_OFF) as *mut u32;
                    for (i, &w) in words[..nw].iter().enumerate() {
                        write_volatile(push_dst.add(i), w);
                    }
                }
                let gp = GpEntry::encode(
                    HostFormat::Turing,
                    slot_va + RING_PUSH_OFF as u64,
                    (nw * 4) as u32,
                    false,
                )
                .map_err(|e| format!("CE GpEntry::encode failed: {e:?}"))?;
                cpu_dsb_sy();
                let sem_cpu = unsafe { (self.allocs.get(&self.sem_va).unwrap().cpu as *const u32).add(16) };
                if let Some(ref mut ce) = self.ce_ch {
                    ce.submit(&self.sess, gp)?;
                }
                let deadline = Instant::now() + Duration::from_secs(5);
                loop {
                    cpu_dmb_ld();
                    let obs = unsafe { read_volatile(sem_cpu) };
                    if obs == cseq {
                        break;
                    }
                    if Instant::now() >= deadline {
                        self.faulted = true;
                        return Err(format!("CE fallback copy timeout (expected={cseq}, obs={obs})"));
                    }
                    core::hint::spin_loop();
                }
                self.slot_seq[slot] = self.completed_seq;
            } else {
                let (slot, slot_va, slot_cpu) = self.reserve_ring_slot()?;
                let seq = self.alloc_seq();
                let mut words = [0u32; 16];
                let nw = write_ce_copy_1d(
                    &mut words,
                    CE_SUBCH,
                    s_va,
                    d_va,
                    chunk as u32,
                    Some((self.sem_va, seq.get())),
                )
                .map_err(|e| format!("write_ce_copy_1d failed: {e:?}"))?;
                unsafe {
                    let push_dst = slot_cpu.add(RING_PUSH_OFF) as *mut u32;
                    for (i, &w) in words[..nw].iter().enumerate() {
                        write_volatile(push_dst.add(i), w);
                    }
                }
                self.slot_seq[slot] = seq.get();
                let gp = GpEntry::encode(
                    HostFormat::Turing,
                    slot_va + RING_PUSH_OFF as u64,
                    (nw * 4) as u32,
                    false,
                )
                .map_err(|e| format!("CE GpEntry::encode failed: {e:?}"))?;
                cpu_dsb_sy();
                self.ch.submit(&self.sess, gp)?;
                self.pending_sync = true;
                if wait && is_last {
                    self.wait_seq(seq.get())?;
                }
            }
            off += chunk;
        }
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    fn submit_ce_copy_2d(
        &mut self,
        src_va: u64,
        src_pitch: u32,
        dst_va: u64,
        dst_pitch: u32,
        width: u32,
        height: u32,
        wait: bool,
    ) -> Result<(), String> {
        if width == 0 || height == 0 {
            return Ok(());
        }
        self.flush_gp()?;
        if self.ce_ch.is_some() {
            self.wait_all()?;
            let (slot, slot_va, slot_cpu) = self.reserve_ring_slot()?;
            self.ce_seq = self.ce_seq.wrapping_add(1).max(1);
            let cseq = self.ce_seq;
            let ce_sem_va = self.sem_va + 64;
            let mut words = [0u32; 16];
            let nw = write_ce_copy_2d(
                &mut words,
                CE_SUBCH,
                src_va,
                src_pitch,
                dst_va,
                dst_pitch,
                width,
                height,
                Some((ce_sem_va, cseq)),
            )
            .map_err(|e| format!("write_ce_copy_2d failed: {e:?}"))?;
            unsafe {
                let push_dst = slot_cpu.add(RING_PUSH_OFF) as *mut u32;
                for (i, &w) in words[..nw].iter().enumerate() {
                    write_volatile(push_dst.add(i), w);
                }
            }
            let gp = GpEntry::encode(
                HostFormat::Turing,
                slot_va + RING_PUSH_OFF as u64,
                (nw * 4) as u32,
                false,
            )
            .map_err(|e| format!("CE 2D GpEntry::encode failed: {e:?}"))?;
            cpu_dsb_sy();
            let sem_cpu = unsafe { (self.allocs.get(&self.sem_va).unwrap().cpu as *const u32).add(16) };
            if let Some(ref mut ce) = self.ce_ch {
                ce.submit(&self.sess, gp)?;
            }
            let deadline = Instant::now() + Duration::from_secs(5);
            loop {
                cpu_dmb_ld();
                let obs = unsafe { read_volatile(sem_cpu) };
                if obs == cseq {
                    break;
                }
                if Instant::now() >= deadline {
                    self.faulted = true;
                    return Err(format!("CE 2D fallback timeout (expected={cseq}, obs={obs})"));
                }
                core::hint::spin_loop();
            }
            self.slot_seq[slot] = self.completed_seq;
            return Ok(());
        }

        let (slot, slot_va, slot_cpu) = self.reserve_ring_slot()?;
        let seq = self.alloc_seq();
        let mut words = [0u32; 16];
        let nw = write_ce_copy_2d(
            &mut words,
            CE_SUBCH,
            src_va,
            src_pitch,
            dst_va,
            dst_pitch,
            width,
            height,
            Some((self.sem_va, seq.get())),
        )
        .map_err(|e| format!("write_ce_copy_2d failed: {e:?}"))?;
        unsafe {
            let push_dst = slot_cpu.add(RING_PUSH_OFF) as *mut u32;
            for (i, &w) in words[..nw].iter().enumerate() {
                write_volatile(push_dst.add(i), w);
            }
        }
        self.slot_seq[slot] = seq.get();
        let gp = GpEntry::encode(
            HostFormat::Turing,
            slot_va + RING_PUSH_OFF as u64,
            (nw * 4) as u32,
            false,
        )
        .map_err(|e| format!("CE 2D GpEntry::encode failed: {e:?}"))?;
        cpu_dsb_sy();
        self.ch.submit(&self.sess, gp)?;
        self.pending_sync = true;
        if wait {
            self.wait_seq(seq.get())?;
        }
        Ok(())
    }

    fn copy_htod_bytes(
        &mut self,
        dst_va: u64,
        src: *const u8,
        bytes: usize,
        sync: bool,
    ) -> Result<(), String> {
        if bytes == 0 {
            return Ok(());
        }
        if self.use_wc {
            if self.pending_sync {
                self.wait_all()?;
            }
            let dst = self.resolve_va(dst_va, bytes)?;
            unsafe { core::ptr::copy_nonoverlapping(src, dst, bytes) };
            cpu_dsb_sy();
            return Ok(());
        }
        self.resolve_va_only(dst_va, bytes)?;
        if let Some(src_va) = self.resolve_host_va(src as usize, bytes) {
            cpu_dsb_sy();
            return self.submit_ce_copy_1d(src_va, dst_va, bytes, sync);
        }
        let stg_va = self.staging_va;
        let stg_cpu = self.allocs.get(&stg_va).unwrap().cpu;
        let mut off = 0usize;
        while off < bytes {
            let chunk = (bytes - off).min(STAGING_BYTES);
            self.wait_all()?;
            unsafe { core::ptr::copy_nonoverlapping(src.add(off), stg_cpu, chunk) };
            cpu_dsb_sy();
            let need_wait = sync || (off + chunk < bytes);
            self.submit_ce_copy_1d(stg_va, dst_va + off as u64, chunk, need_wait)?;
            off += chunk;
        }
        Ok(())
    }

    fn copy_dtoh_bytes(
        &mut self,
        dst_host: *mut u8,
        src_va: u64,
        bytes: usize,
        sync: bool,
    ) -> Result<(), String> {
        if bytes == 0 {
            return Ok(());
        }
        if self.use_wc {
            if self.pending_sync {
                self.wait_all()?;
            }
            let src = self.resolve_va(src_va, bytes)?;
            unsafe { core::ptr::copy_nonoverlapping(src, dst_host, bytes) };
            return Ok(());
        }
        self.resolve_va_only(src_va, bytes)?;
        if let Some(dst_va) = self.resolve_host_va(dst_host as usize, bytes) {
            return self.submit_ce_copy_1d(src_va, dst_va, bytes, sync);
        }
        let stg_va = self.staging_va;
        let stg_cpu = self.allocs.get(&stg_va).unwrap().cpu;
        let mut off = 0usize;
        while off < bytes {
            let chunk = (bytes - off).min(STAGING_BYTES);
            self.wait_all()?;
            self.submit_ce_copy_1d(src_va + off as u64, stg_va, chunk, true)?;
            cpu_dmb_ld();
            unsafe { core::ptr::copy_nonoverlapping(stg_cpu, dst_host.add(off), chunk) };
            off += chunk;
        }
        Ok(())
    }

    fn copy_dtod_bytes(&mut self, dst_va: u64, src_va: u64, bytes: usize) -> Result<(), String> {
        if bytes == 0 {
            return Ok(());
        }
        if self.use_wc {
            if self.pending_sync {
                self.wait_all()?;
            }
            let d = self.resolve_va(dst_va, bytes)?;
            let s = self.resolve_va(src_va, bytes)?;
            unsafe { core::ptr::copy(s, d, bytes) };
            cpu_dsb_sy();
            return Ok(());
        }
        self.resolve_va_only(dst_va, bytes)?;
        self.resolve_va_only(src_va, bytes)?;
        self.submit_ce_copy_1d(src_va, dst_va, bytes, false)
    }

    fn memset_d8_bytes(
        &mut self,
        dst_va: u64,
        val: u8,
        count: usize,
        sync: bool,
    ) -> Result<(), String> {
        if count == 0 {
            return Ok(());
        }
        if self.use_wc {
            if self.pending_sync {
                self.wait_all()?;
            }
            let dst = self.resolve_va(dst_va, count)?;
            unsafe { core::ptr::write_bytes(dst, val, count) };
            cpu_dsb_sy();
            return Ok(());
        }
        self.resolve_va_only(dst_va, count)?;
        let stg_va = self.staging_va;
        let stg_cpu = self.allocs.get(&stg_va).unwrap().cpu;
        let fill_len = count.min(STAGING_BYTES);
        self.wait_all()?;
        unsafe { core::ptr::write_bytes(stg_cpu, val, fill_len) };
        cpu_dsb_sy();
        let mut off = 0usize;
        while off < count {
            let chunk = (count - off).min(fill_len);
            let need_wait = sync || (off + chunk < count);
            self.submit_ce_copy_1d(stg_va, dst_va + off as u64, chunk, need_wait)?;
            off += chunk;
        }
        Ok(())
    }

    fn memset_d32_bytes(
        &mut self,
        dst_va: u64,
        val: u32,
        count: usize,
        sync: bool,
    ) -> Result<(), String> {
        if count == 0 {
            return Ok(());
        }
        let total = count * 4;
        if self.use_wc {
            if self.pending_sync {
                self.wait_all()?;
            }
            let dst = self.resolve_va(dst_va, total)? as *mut u32;
            for i in 0..count {
                unsafe { write_volatile(dst.add(i), val) };
            }
            cpu_dsb_sy();
            return Ok(());
        }
        self.resolve_va_only(dst_va, total)?;
        let stg_va = self.staging_va;
        let stg_cpu = self.allocs.get(&stg_va).unwrap().cpu as *mut u32;
        let fill_words = count.min(STAGING_BYTES / 4);
        self.wait_all()?;
        for i in 0..fill_words {
            unsafe { write_volatile(stg_cpu.add(i), val) };
        }
        cpu_dsb_sy();
        let mut off_words = 0usize;
        while off_words < count {
            let chunk_words = (count - off_words).min(fill_words);
            let need_wait = sync || (off_words + chunk_words < count);
            self.submit_ce_copy_1d(
                stg_va,
                dst_va + (off_words * 4) as u64,
                chunk_words * 4,
                need_wait,
            )?;
            off_words += chunk_words;
        }
        Ok(())
    }

    fn build_kernel_slot(
        func: &LoadedFunction,
        grid: [u32; 3],
        block: [u16; 3],
        shared_bytes: u32,
        cb0_bytes: usize,
        cb0_data: Option<&[u8]>,
        slot_va: u64,
        slot_cpu: *mut u8,
        completion: Option<(u64, NonZeroU32)>,
    ) -> Result<(GpEntry, [u32; QMD_WORDS]), String> {
        let barrier_count = if func.kernel.barrier_count > 0 {
            func.kernel.barrier_count
        } else if func.kernel.shared_mem_bytes + shared_bytes > 0 || func.kernel.uses_wmma {
            1
        } else {
            0
        };
        let mut extra_cbs = [None; 4];
        let mut n = 0;
        if let Some((va, sz)) = func.const2_va {
            extra_cbs[n] = Some(ExtraConstBuf {
                index: 2,
                va,
                size_bytes: sz,
            });
            n += 1;
        }
        if let Some((va, sz)) = func.const3_va {
            extra_cbs[n] = Some(ExtraConstBuf {
                index: 3,
                va,
                size_bytes: sz,
            });
            n += 1;
        }
        if let Some((va, sz)) = func.const4_va {
            extra_cbs[n] = Some(ExtraConstBuf {
                index: 4,
                va,
                size_bytes: sz,
            });
        }

        let cb0_va = slot_va + RING_CB0_OFF as u64;
        let qmd_va = slot_va + RING_QMD_OFF as u64;
        let push_va = slot_va + RING_PUSH_OFF as u64;

        let qmd_words = encode_qmd_22_ext(&Qmd22ExtParams {
            grid,
            block,
            register_count: func.kernel.register_count,
            shared_mem_bytes: func.kernel.shared_mem_bytes + shared_bytes,
            local_mem_bytes: func.kernel.local_mem_bytes,
            crs_stack_bytes: func.kernel.crs_stack_bytes,
            barrier_count,
            cb0_va,
            cb0_bytes: cb0_bytes as u32,
            code_va: func.code_va,
            extra_cbs,
            completion,
        })?;

        let mut push_words = [0u32; FAST_LAUNCH_WORDS];
        write_fast_launch_pushbuffer(&mut push_words, qmd_va, 1)
            .map_err(|e| format!("write_fast_launch_pushbuffer failed: {e:?}"))?;

        unsafe {
            if let Some(cb0) = cb0_data {
                core::ptr::copy_nonoverlapping(cb0.as_ptr(), slot_cpu.add(RING_CB0_OFF), cb0.len());
            }
            let qmd_dst = slot_cpu.add(RING_QMD_OFF) as *mut u32;
            for (i, &w) in qmd_words.iter().enumerate() {
                write_volatile(qmd_dst.add(i), w);
            }
            let push_dst = slot_cpu.add(RING_PUSH_OFF) as *mut u32;
            for (i, &w) in push_words.iter().enumerate() {
                write_volatile(push_dst.add(i), w);
            }
        }

        let gp = GpEntry::encode(
            HostFormat::Turing,
            push_va,
            (FAST_LAUNCH_WORDS * 4) as u32,
            false,
        )
        .map_err(|e| format!("GpEntry::encode failed: {e:?}"))?;
        Ok((gp, qmd_words))
    }

    fn launch_kernel_direct(
        &mut self,
        func_id: usize,
        grid: [u32; 3],
        block: [u16; 3],
        shared_bytes: u32,
        kernel_params: *mut *mut c_void,
    ) -> Result<(), String> {
        let (slot, slot_va, slot_cpu) = self.reserve_ring_slot()?;
        let seq = self.alloc_seq();

        let (gp, qmd_words, trace_code_va, trace_code_len, trace_smem, trace_lmem) = {
            let func = self
                .functions
                .get(&func_id)
                .ok_or_else(|| format!("invalid CUfunction 0x{func_id:x}"))?;
            let cb0_slice = unsafe {
                core::slice::from_raw_parts_mut(slot_cpu.add(RING_CB0_OFF), RING_CB0_CAP)
            };
            let cb0_len =
                unsafe { pack_cb0_params_into(&func.kernel, grid, block, kernel_params, cb0_slice)? };
            let (gp, qmd_words) = Self::build_kernel_slot(
                func,
                grid,
                block,
                shared_bytes,
                cb0_len,
                None,
                slot_va,
                slot_cpu,
                None,
            )?;
            (
                gp,
                qmd_words,
                func.code_va,
                func.kernel.code.len(),
                func.kernel.shared_mem_bytes + shared_bytes,
                func.kernel.local_mem_bytes,
            )
        };

        self.slot_seq[slot] = seq.get();
        let entry = LaunchTrace {
            seq: seq.get(),
            gp_slot: self.ch.gp_put,
            func_id,
            code_va: trace_code_va,
            code_len: trace_code_len,
            grid,
            block,
            smem: trace_smem,
            local_mem: trace_lmem,
        };
        if self.trace_ring.len() < 64 {
            self.trace_ring.push(entry);
        } else {
            let p = self.trace_pos % 64;
            self.trace_ring[p] = entry;
            self.trace_pos = p + 1;
        }
        let qmd_cpu = unsafe { slot_cpu.add(RING_QMD_OFF) as *mut u32 };
        self.pending_gp.push(PendingLaunch {
            gp,
            qmd_cpu,
            w4_base: qmd_words[4],
            w11_base: qmd_words[11],
            seq: seq.get(),
        });
        self.pending_sync = true;
        if self.pending_gp.len() >= GP_BATCH_LIMIT {
            self.flush_gp()?;
        }
        Ok(())
    }

    fn exec_memcpy_2d(&mut self, c: &CUDA_MEMCPY2D) -> Result<(), String> {
        if c.WidthInBytes == 0 || c.Height == 0 {
            return Ok(());
        }
        let sp = if c.srcPitch == 0 {
            c.WidthInBytes
        } else {
            c.srcPitch
        };
        let dp = if c.dstPitch == 0 {
            c.WidthInBytes
        } else {
            c.dstPitch
        };
        if !self.use_wc
            && c.srcMemoryType == CU_MEMORYTYPE_DEVICE
            && c.dstMemoryType == CU_MEMORYTYPE_DEVICE
        {
            let src_off = c.srcY * sp + c.srcXInBytes;
            let dst_off = c.dstY * dp + c.dstXInBytes;
            let src_tot = (c.Height - 1) * sp + c.WidthInBytes;
            let dst_tot = (c.Height - 1) * dp + c.WidthInBytes;
            let src_va = c.srcDevice + src_off as u64;
            let dst_va = c.dstDevice + dst_off as u64;
            self.resolve_va_only(src_va, src_tot)?;
            self.resolve_va_only(dst_va, dst_tot)?;
            return self.submit_ce_copy_2d(
                src_va,
                u32::try_from(sp).map_err(|_| "srcPitch overflow")?,
                dst_va,
                u32::try_from(dp).map_err(|_| "dstPitch overflow")?,
                u32::try_from(c.WidthInBytes).map_err(|_| "width overflow")?,
                u32::try_from(c.Height).map_err(|_| "height overflow")?,
                false,
            );
        }

        if !self.use_wc {
            // Host<->Device 2D: handle pinned fast path or row-wise CE staging.
            if c.srcMemoryType == CU_MEMORYTYPE_HOST && c.dstMemoryType == CU_MEMORYTYPE_DEVICE {
                if c.srcHost.is_null() {
                    return Err("Memcpy2D null srcHost".to_string());
                }
                let src_base = (c.srcHost as usize) + c.srcY * sp + c.srcXInBytes;
                let src_tot = (c.Height - 1) * sp + c.WidthInBytes;
                let dst_va = c.dstDevice + (c.dstY * dp + c.dstXInBytes) as u64;
                let dst_tot = (c.Height - 1) * dp + c.WidthInBytes;
                self.resolve_va_only(dst_va, dst_tot)?;
                if let Some(src_va) = self.resolve_host_va(src_base, src_tot) {
                    cpu_dsb_sy();
                    return self.submit_ce_copy_2d(
                        src_va,
                        u32::try_from(sp).map_err(|_| "srcPitch overflow")?,
                        dst_va,
                        u32::try_from(dp).map_err(|_| "dstPitch overflow")?,
                        u32::try_from(c.WidthInBytes).map_err(|_| "width overflow")?,
                        u32::try_from(c.Height).map_err(|_| "height overflow")?,
                        false,
                    );
                }
                for row in 0..c.Height {
                    self.copy_htod_bytes(
                        dst_va + (row * dp) as u64,
                        unsafe { (src_base as *const u8).add(row * sp) },
                        c.WidthInBytes,
                        row + 1 == c.Height,
                    )?;
                }
                return Ok(());
            }
            if c.srcMemoryType == CU_MEMORYTYPE_DEVICE && c.dstMemoryType == CU_MEMORYTYPE_HOST {
                if c.dstHost.is_null() {
                    return Err("Memcpy2D null dstHost".to_string());
                }
                let src_va = c.srcDevice + (c.srcY * sp + c.srcXInBytes) as u64;
                let src_tot = (c.Height - 1) * sp + c.WidthInBytes;
                self.resolve_va_only(src_va, src_tot)?;
                let dst_base = (c.dstHost as usize) + c.dstY * dp + c.dstXInBytes;
                let dst_tot = (c.Height - 1) * dp + c.WidthInBytes;
                if let Some(dst_va) = self.resolve_host_va(dst_base, dst_tot) {
                    return self.submit_ce_copy_2d(
                        src_va,
                        u32::try_from(sp).map_err(|_| "srcPitch overflow")?,
                        dst_va,
                        u32::try_from(dp).map_err(|_| "dstPitch overflow")?,
                        u32::try_from(c.WidthInBytes).map_err(|_| "width overflow")?,
                        u32::try_from(c.Height).map_err(|_| "height overflow")?,
                        false,
                    );
                }
                for row in 0..c.Height {
                    self.copy_dtoh_bytes(
                        unsafe { (dst_base as *mut u8).add(row * dp) },
                        src_va + (row * sp) as u64,
                        c.WidthInBytes,
                        true,
                    )?;
                }
                return Ok(());
            }
        }

        if self.pending_sync {
            self.wait_all()?;
        }
        let src_ptr = match c.srcMemoryType {
            CU_MEMORYTYPE_HOST => {
                if c.srcHost.is_null() {
                    return Err("Memcpy2D null srcHost".to_string());
                }
                unsafe { (c.srcHost as *const u8).add(c.srcY * sp + c.srcXInBytes) }
            }
            CU_MEMORYTYPE_DEVICE => {
                let off = c.srcY * sp + c.srcXInBytes;
                let total = (c.Height - 1) * sp + c.WidthInBytes;
                self.resolve_va(c.srcDevice + off as u64, total)? as *const u8
            }
            other => return Err(format!("unsupported srcMemoryType={other}")),
        };
        let dst_ptr = match c.dstMemoryType {
            CU_MEMORYTYPE_HOST => {
                if c.dstHost.is_null() {
                    return Err("Memcpy2D null dstHost".to_string());
                }
                unsafe { (c.dstHost as *mut u8).add(c.dstY * dp + c.dstXInBytes) }
            }
            CU_MEMORYTYPE_DEVICE => {
                let off = c.dstY * dp + c.dstXInBytes;
                let total = (c.Height - 1) * dp + c.WidthInBytes;
                self.resolve_va(c.dstDevice + off as u64, total)?
            }
            other => return Err(format!("unsupported dstMemoryType={other}")),
        };
        if sp == c.WidthInBytes && dp == c.WidthInBytes {
            unsafe {
                core::ptr::copy(src_ptr, dst_ptr, c.WidthInBytes * c.Height);
            }
        } else {
            for row in 0..c.Height {
                unsafe {
                    core::ptr::copy(
                        src_ptr.add(row * sp),
                        dst_ptr.add(row * dp),
                        c.WidthInBytes,
                    );
                }
            }
        }
        cpu_dsb_sy();
        Ok(())
    }

    fn exec_graph_op(&mut self, op: &GraphOp) -> Result<(), String> {
        match op {
            GraphOp::MemcpyDtoD { dst, src, bytes } => self.copy_dtod_bytes(*dst, *src, *bytes),
            GraphOp::MemcpyHtoD {
                dst,
                src_host,
                bytes,
            } => self.copy_htod_bytes(*dst, *src_host as *const u8, *bytes, false),
            GraphOp::MemcpyDtoH {
                dst_host,
                src,
                bytes,
            } => self.copy_dtoh_bytes(*dst_host as *mut u8, *src, *bytes, false),
            GraphOp::Memcpy2D { params } => self.exec_memcpy_2d(params),
            GraphOp::MemsetD8 { dst, val, count } => self.memset_d8_bytes(*dst, *val, *count, false),
            GraphOp::MemsetD32 { dst, val, count } => {
                self.memset_d32_bytes(*dst, *val, *count, false)
            }
            GraphOp::Kernel { .. } => Ok(()),
        }
    }

    fn compile_exec_graph(&mut self, ops: Vec<GraphOp>) -> Result<ExecGraphState, String> {
        let mut kernel_offsets = Vec::with_capacity(ops.len());
        let mut total_bytes = 0usize;
        for (idx, op) in ops.iter().enumerate() {
            if let GraphOp::Kernel { cb0, .. } = op {
                let cb0_cap = cb0.len().max(256).next_multiple_of(256);
                let slot_bytes = RING_CB0_OFF + cb0_cap;
                kernel_offsets.push((idx, total_bytes, cb0_cap));
                total_bytes += slot_bytes;
            }
        }

        let (buf_va, buf_cpu) = if total_bytes > 0 {
            let wc_flags = NVMAP_HANDLE_WRITE_COMBINE | NVMAP_HANDLE_ZEROED_PAGES;
            let mb = ManagedBuffer::alloc(&mut self.sess, &mut self.va_alloc, total_bytes, wc_flags)?;
            let va = mb.gpu_va;
            let cpu = mb.cpu;
            self.allocs.insert(va, mb);
            (Some(va), cpu)
        } else {
            (None, core::ptr::null_mut())
        };

        let mut offset_by_op: HashMap<usize, (usize, usize)> =
            HashMap::with_capacity(kernel_offsets.len());
        for (idx, off, cap) in kernel_offsets {
            offset_by_op.insert(idx, (off, cap));
        }

        let mut segments = Vec::new();
        let mut kernel_meta = HashMap::with_capacity(offset_by_op.len());
        let placeholder_seq = NonZeroU32::new(1).unwrap();
        let mut i = 0usize;
        while i < ops.len() {
            if matches!(ops[i], GraphOp::Kernel { .. }) {
                let mut run_end = i;
                while run_end < ops.len()
                    && (run_end - i) < 1024
                    && matches!(ops[run_end], GraphOp::Kernel { .. })
                {
                    run_end += 1;
                }
                let mut gps = Vec::with_capacity(run_end - i);
                let mut last_qmd_cpu = core::ptr::null_mut();
                for k_idx in i..run_end {
                    let GraphOp::Kernel {
                        func_id,
                        grid,
                        block,
                        shared_bytes,
                        ref cb0,
                    } = ops[k_idx]
                    else {
                        unreachable!();
                    };
                    let (off, cb0_cap) = offset_by_op[&k_idx];
                    let slot_va = buf_va.unwrap() + off as u64;
                    let slot_cpu = unsafe { buf_cpu.add(off) };
                    let is_last = k_idx + 1 == run_end;
                    let comp = if is_last {
                        Some((self.sem_va, placeholder_seq))
                    } else {
                        None
                    };
                    let func = self
                        .functions
                        .get(&func_id)
                        .ok_or_else(|| format!("invalid CUfunction 0x{func_id:x}"))?;
                    let (gp, _) = match Self::build_kernel_slot(
                        func,
                        grid,
                        block,
                        shared_bytes,
                        cb0.len(),
                        Some(cb0),
                        slot_va,
                        slot_cpu,
                        comp,
                    ) {
                        Ok(r) => r,
                        Err(e) => {
                            if let Some(va) = buf_va {
                                let _ = self.free_managed(va);
                            }
                            return Err(e);
                        }
                    };
                    if is_last {
                        last_qmd_cpu = unsafe { slot_cpu.add(RING_QMD_OFF) as *mut u32 };
                    }
                    gps.push(gp);
                    kernel_meta.insert(
                        k_idx,
                        CompiledKernelMeta {
                            slot_va,
                            slot_cpu,
                            cb0_cap,
                            func_id,
                            grid,
                            block,
                            shared_bytes,
                            has_completion: is_last,
                        },
                    );
                }
                segments.push(ExecSegment::Kernels { gps, last_qmd_cpu });
                i = run_end;
            } else {
                segments.push(ExecSegment::Op(ops[i].clone()));
                i += 1;
            }
        }
        cpu_dsb_sy();

        Ok(ExecGraphState {
            ops,
            buf_va,
            segments,
            kernel_meta,
            last_seq: 0,
        })
    }

    fn free_exec_graph(&mut self, mut eg: ExecGraphState) {
        if eg.last_seq != 0 {
            let _ = self.wait_seq(eg.last_seq);
        }
        if let Some(va) = eg.buf_va.take() {
            let _ = self.free_managed(va);
        }
    }

    fn run_exec_graph(&mut self, eid: usize) -> Result<(), String> {
        let Some(mut eg) = self.exec_graphs.remove(&eid) else {
            return Err("invalid CUgraphExec".to_string());
        };
        let res = (|| -> Result<(), String> {
            self.flush_gp()?;
            if eg.last_seq != 0 {
                self.wait_seq(eg.last_seq)?;
            }
            for seg in &eg.segments {
                match seg {
                    ExecSegment::Kernels { gps, last_qmd_cpu } => {
                        let seq = self.alloc_seq();
                        unsafe { patch_qmd_seq(*last_qmd_cpu, seq) };
                        cpu_dsb_sy();
                        self.ch.submit_many(&self.sess, gps)?;
                        self.pending_sync = true;
                        eg.last_seq = seq.get();
                    }
                    ExecSegment::Op(op) => {
                        self.exec_graph_op(op)?;
                        if self.pending_sync {
                            eg.last_seq = self.last_submitted_seq();
                        }
                    }
                }
            }
            Ok(())
        })();
        self.exec_graphs.insert(eid, eg);
        res
    }
}

impl Drop for GpuBackend {
    fn drop(&mut self) {
        let _ = self.flush_gp();
        let _ = self.wait_all();
        let vas: Vec<u64> = self.allocs.keys().copied().collect();
        for va in vas {
            if let Some(mut mb) = self.allocs.remove(&va) {
                mb.teardown(self.sess.nvmap_fd, self.sess.as_fd, &mut self.va_alloc);
            }
        }
    }
}

unsafe fn image_slice_from_raw(image: *const c_void) -> Result<&'static [u8], String> {
    if image.is_null() {
        return Err("null image pointer".to_string());
    }
    let ptr = image as *const u8;
    let magic_bytes = core::slice::from_raw_parts(ptr, 16);
    let magic = u32::from_le_bytes([
        magic_bytes[0],
        magic_bytes[1],
        magic_bytes[2],
        magic_bytes[3],
    ]);
    if magic == 0xba55_ed50 {
        let hdr_sz = usize::from(u16::from_le_bytes([magic_bytes[6], magic_bytes[7]]));
        let fat_sz = usize::try_from(u64::from_le_bytes(
            magic_bytes[8..16].try_into().unwrap(),
        ))
        .map_err(|_| "fatbin size overflow")?;
        return Ok(core::slice::from_raw_parts(ptr, hdr_sz + fat_sz));
    }
    if magic == 0x4662_43b1 {
        let hdr = core::slice::from_raw_parts(ptr, 24);
        return Ok(hdr);
    }
    if magic_bytes[0..4] == [0x7f, b'E', b'L', b'F'] {
        let ehdr = core::slice::from_raw_parts(ptr, 64);
        let e_shoff = usize::try_from(u64::from_le_bytes(ehdr[40..48].try_into().unwrap()))
            .map_err(|_| "ELF shoff overflow")?;
        let e_shentsize = usize::from(u16::from_le_bytes([ehdr[58], ehdr[59]]));
        let mut e_shnum = usize::from(u16::from_le_bytes([ehdr[60], ehdr[61]]));
        if e_shnum == 0 && e_shoff > 0 {
            let sh0 = core::slice::from_raw_parts(ptr.add(e_shoff), 64);
            e_shnum = u64::from_le_bytes(sh0[32..40].try_into().unwrap()) as usize;
        }
        let mut max_end = e_shoff + e_shnum * e_shentsize;
        for i in 0..e_shnum {
            let sh = core::slice::from_raw_parts(ptr.add(e_shoff + i * e_shentsize), 64);
            let sh_type = u32::from_le_bytes(sh[4..8].try_into().unwrap());
            if sh_type != 8 {
                let off = u64::from_le_bytes(sh[24..32].try_into().unwrap()) as usize;
                let sz = u64::from_le_bytes(sh[32..40].try_into().unwrap()) as usize;
                max_end = max_end.max(off.saturating_add(sz));
            }
        }
        return Ok(core::slice::from_raw_parts(ptr, max_end));
    }
    Err(format!("unsupported module image magic 0x{magic:08x}"))
}

fn read_meminfo_kb(key: &str) -> Option<usize> {
    let text = fs::read_to_string("/proc/meminfo").ok()?;
    for line in text.lines() {
        if let Some(rest) = line.strip_prefix(key) {
            let val = rest.trim().split_whitespace().next()?;
            return val.parse::<usize>().ok();
        }
    }
    None
}

fn read_gpu_clock_khz() -> c_int {
    for p in [
        "/sys/class/devfreq/17000000.gpu/cur_freq",
        "/sys/class/devfreq/17000000.gpu/max_freq",
    ] {
        if let Ok(s) = fs::read_to_string(p) {
            if let Ok(hz) = s.trim().parse::<u64>() {
                return (hz / 1000) as c_int;
            }
        }
    }
    828_750
}

fn ensure_gpu_ready<'a>(rt: &'a mut ShimRuntime) -> Result<&'a mut GpuBackend, CUresult> {
    if !rt.initialized {
        return Err(CUDA_ERROR_NOT_INITIALIZED);
    }
    if rt.gpu.is_none() {
        match GpuBackend::new(rt.use_wc) {
            Ok(b) => rt.gpu = Some(b),
            Err(e) => {
                eprintln!("[nvdriver_cuda] GPU init failed: {e}");
                return Err(CUDA_ERROR_LAUNCH_FAILED);
            }
        }
    }
    Ok(rt.gpu.as_mut().unwrap())
}

#[no_mangle]
pub unsafe extern "C" fn cuInit(_flags: c_uint) -> CUresult {
    let mut rt = runtime_lock();
    rt.initialized = true;
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuDriverGetVersion(driverVersion: *mut c_int) -> CUresult {
    if driverVersion.is_null() {
        return CUDA_ERROR_INVALID_VALUE;
    }
    *driverVersion = 12060;
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuDeviceGet(device: *mut CUdevice, ordinal: c_int) -> CUresult {
    if device.is_null() || ordinal != 0 {
        return CUDA_ERROR_INVALID_VALUE;
    }
    *device = 0;
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuDeviceGetCount(count: *mut c_int) -> CUresult {
    if count.is_null() {
        return CUDA_ERROR_INVALID_VALUE;
    }
    *count = 1;
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuDeviceGetUuid_v2(uuid: *mut [u8; 16], dev: CUdevice) -> CUresult {
    if uuid.is_null() || dev != 0 {
        return CUDA_ERROR_INVALID_VALUE;
    }
    *uuid = *b"NVDRV-GV11B-SM72";
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuDeviceGetName(
    name: *mut c_char,
    len: c_int,
    dev: CUdevice,
) -> CUresult {
    if name.is_null() || len <= 0 || dev != 0 {
        return CUDA_ERROR_INVALID_VALUE;
    }
    let s = b"NVIDIA Jetson AGX Xavier (nvdriver GV11B)\0";
    let cap = (len as usize).min(s.len());
    core::ptr::copy_nonoverlapping(s.as_ptr(), name as *mut u8, cap);
    *(name as *mut u8).add(cap - 1) = 0;
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuDeviceGetAttribute(
    pi: *mut c_int,
    attrib: c_int,
    dev: CUdevice,
) -> CUresult {
    if pi.is_null() || dev != 0 {
        return CUDA_ERROR_INVALID_VALUE;
    }
    *pi = match attrib {
        1 => 1024,          // MAX_THREADS_PER_BLOCK
        2 => 1024,          // MAX_BLOCK_DIM_X
        3 => 1024,          // MAX_BLOCK_DIM_Y
        4 => 64,            // MAX_BLOCK_DIM_Z
        5 => 2_147_483_647, // MAX_GRID_DIM_X
        6 => 65535,         // MAX_GRID_DIM_Y
        7 => 65535,         // MAX_GRID_DIM_Z
        8 => 49152,         // MAX_SHARED_MEMORY_PER_BLOCK
        10 => 32,           // WARP_SIZE
        12 => 65536,        // MAX_REGISTERS_PER_BLOCK
        13 => read_gpu_clock_khz(),
        16 => 8,     // MULTIPROCESSOR_COUNT
        17 => 1,     // ASYNC_ENGINE_COUNT
        18 => 1,     // INTEGRATED
        38 => 524288, // L2_CACHE_SIZE
        75 => 7,     // COMPUTE_CAPABILITY_MAJOR
        76 => 2,     // COMPUTE_CAPABILITY_MINOR
        78 => 1,     // MANAGED_MEMORY
        79 => 0,     // CONCURRENT_MANAGED_ACCESS
        81 => 98304, // MAX_SHARED_MEMORY_PER_MULTIPROCESSOR
        90 => 1,     // COMPUTE_PREEMPTION_SUPPORTED
        95 => 0,     // COOPERATIVE_LAUNCH
        97 => 98304, // MAX_SHARED_MEMORY_PER_BLOCK_OPTIN
        102 => 0,    // VIRTUAL_MEMORY_MANAGEMENT_SUPPORTED
        110 => 0,    // GPU_DIRECT_RDMA_WITH_CUDA_VMM_SUPPORTED
        126 => 1,    // MEM_SYNC_DOMAIN_COUNT
        _ => 0,
    };
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuDeviceTotalMem_v2(bytes: *mut usize, dev: CUdevice) -> CUresult {
    if bytes.is_null() || dev != 0 {
        return CUDA_ERROR_INVALID_VALUE;
    }
    *bytes = read_meminfo_kb("MemTotal:").unwrap_or(31_000_000) * 1024;
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuDevicePrimaryCtxRetain(
    pctx: *mut CUcontext,
    dev: CUdevice,
) -> CUresult {
    if pctx.is_null() || dev != 0 {
        return CUDA_ERROR_INVALID_VALUE;
    }
    let mut rt = runtime_lock();
    let gpu = match ensure_gpu_ready(&mut rt) {
        Ok(g) => g,
        Err(e) => return e,
    };
    gpu.retain_count += 1;
    *pctx = PRIMARY_CTX_HANDLE as CUcontext;
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuDevicePrimaryCtxSetFlags_v2(dev: CUdevice, _flags: c_uint) -> CUresult {
    if dev != 0 {
        return CUDA_ERROR_INVALID_VALUE;
    }
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuDevicePrimaryCtxRelease_v2(dev: CUdevice) -> CUresult {
    if dev != 0 {
        return CUDA_ERROR_INVALID_VALUE;
    }
    let mut rt = runtime_lock();
    if let Some(gpu) = rt.gpu.as_mut() {
        let _ = gpu.wait_all();
        gpu.retain_count = gpu.retain_count.saturating_sub(1);
        if gpu.retain_count == 0 {
            rt.gpu = None;
        }
    }
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuCtxSetCurrent(ctx: CUcontext) -> CUresult {
    let mut rt = runtime_lock();
    if let Some(gpu) = rt.gpu.as_mut() {
        gpu.current_ctx = ctx;
    }
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuCtxGetCurrent(pctx: *mut CUcontext) -> CUresult {
    if pctx.is_null() {
        return CUDA_ERROR_INVALID_VALUE;
    }
    let rt = runtime_lock();
    *pctx = rt
        .gpu
        .as_ref()
        .map_or(core::ptr::null_mut(), |g| g.current_ctx);
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuCtxGetDevice(device: *mut CUdevice) -> CUresult {
    if device.is_null() {
        return CUDA_ERROR_INVALID_VALUE;
    }
    *device = 0;
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuCtxSynchronize() -> CUresult {
    let mut rt = runtime_lock();
    let Some(gpu) = rt.gpu.as_mut() else {
        return CUDA_ERROR_INVALID_CONTEXT;
    };
    match gpu.wait_all() {
        Ok(()) => CUDA_SUCCESS,
        Err(e) => {
            eprintln!("[nvdriver_cuda] cuCtxSynchronize: {e}");
            CUDA_ERROR_LAUNCH_FAILED
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn cuMemGetInfo_v2(free: *mut usize, total: *mut usize) -> CUresult {
    let f = read_meminfo_kb("MemAvailable:").unwrap_or(24_000_000) * 1024;
    let t = read_meminfo_kb("MemTotal:").unwrap_or(31_000_000) * 1024;
    if !free.is_null() {
        *free = f;
    }
    if !total.is_null() {
        *total = t;
    }
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuMemAlloc_v2(dptr: *mut CUdeviceptr, bytesize: usize) -> CUresult {
    if dptr.is_null() || bytesize == 0 {
        return CUDA_ERROR_INVALID_VALUE;
    }
    let mut rt = runtime_lock();
    let flags = rt.data_nvmap_flags;
    let gpu = match ensure_gpu_ready(&mut rt) {
        Ok(g) => g,
        Err(e) => return e,
    };
    match gpu.alloc_managed(bytesize, flags) {
        Ok(va) => {
            *dptr = va;
            CUDA_SUCCESS
        }
        Err(e) => {
            eprintln!("[nvdriver_cuda] cuMemAlloc_v2({bytesize}): {e}");
            CUDA_ERROR_OUT_OF_MEMORY
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn cuMemFree_v2(dptr: CUdeviceptr) -> CUresult {
    if dptr == 0 {
        return CUDA_SUCCESS;
    }
    let mut rt = runtime_lock();
    let Some(gpu) = rt.gpu.as_mut() else {
        return CUDA_ERROR_INVALID_CONTEXT;
    };
    match gpu.free_managed(dptr) {
        Ok(()) => CUDA_SUCCESS,
        Err(e) => {
            eprintln!("[nvdriver_cuda] cuMemFree_v2(0x{dptr:x}): {e}");
            CUDA_ERROR_INVALID_VALUE
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn cuMemHostAlloc(
    pp: *mut *mut c_void,
    bytesize: usize,
    _flags: c_uint,
) -> CUresult {
    if pp.is_null() || bytesize == 0 {
        return CUDA_ERROR_INVALID_VALUE;
    }
    let mut rt = runtime_lock();
    let gpu = match ensure_gpu_ready(&mut rt) {
        Ok(g) => g,
        Err(e) => return e,
    };
    match gpu.alloc_host_coherent(bytesize) {
        Ok(va) => {
            let mb = gpu.allocs.get(&va).unwrap();
            let cpu = mb.cpu;
            let sz = mb.aligned_size;
            gpu.host_allocs.insert(cpu as usize, (va, sz));
            *pp = cpu as *mut c_void;
            CUDA_SUCCESS
        }
        Err(e) => {
            eprintln!("[nvdriver_cuda] cuMemHostAlloc({bytesize}): {e}");
            CUDA_ERROR_OUT_OF_MEMORY
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn cuMemHostGetDevicePointer_v2(
    pdptr: *mut CUdeviceptr,
    p: *mut c_void,
    _flags: c_uint,
) -> CUresult {
    if pdptr.is_null() || p.is_null() {
        return CUDA_ERROR_INVALID_VALUE;
    }
    let rt = runtime_lock();
    let Some(gpu) = rt.gpu.as_ref() else {
        return CUDA_ERROR_INVALID_CONTEXT;
    };
    if let Some(va) = gpu.resolve_host_va(p as usize, 1) {
        *pdptr = va;
        return CUDA_SUCCESS;
    }
    CUDA_ERROR_INVALID_VALUE
}

#[no_mangle]
pub unsafe extern "C" fn cuMemFreeHost(p: *mut c_void) -> CUresult {
    if p.is_null() {
        return CUDA_SUCCESS;
    }
    let mut rt = runtime_lock();
    let Some(gpu) = rt.gpu.as_mut() else {
        return CUDA_ERROR_INVALID_CONTEXT;
    };
    if let Some((va, _)) = gpu.host_allocs.remove(&(p as usize)) {
        let _ = gpu.free_managed(va);
        return CUDA_SUCCESS;
    }
    CUDA_ERROR_INVALID_VALUE
}

#[no_mangle]
pub unsafe extern "C" fn cuMemHostRegister_v2(
    p: *mut c_void,
    bytesize: usize,
    _flags: c_uint,
) -> CUresult {
    if p.is_null() || bytesize == 0 {
        return CUDA_ERROR_INVALID_VALUE;
    }
    let mut rt = runtime_lock();
    if let Ok(gpu) = ensure_gpu_ready(&mut rt) {
        gpu.host_regs.insert(p as usize, HostReg { _len: bytesize });
    }
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuMemHostUnregister(p: *mut c_void) -> CUresult {
    let mut rt = runtime_lock();
    if let Some(gpu) = rt.gpu.as_mut() {
        let _ = gpu.host_regs.remove(&(p as usize));
    }
    CUDA_SUCCESS
}

fn check_capture_stream(gpu: &GpuBackend, stream: CUstream) -> Option<usize> {
    gpu.streams.get(&(stream as usize)).and_then(|s| s.capturing)
}

unsafe fn cu_memcpy_htod_impl(
    dstDevice: CUdeviceptr,
    srcHost: *const c_void,
    ByteCount: usize,
    hStream: CUstream,
    sync_host: bool,
) -> CUresult {
    if ByteCount == 0 {
        return CUDA_SUCCESS;
    }
    if srcHost.is_null() {
        return CUDA_ERROR_INVALID_VALUE;
    }
    let mut rt = runtime_lock();
    let Some(gpu) = rt.gpu.as_mut() else {
        return CUDA_ERROR_INVALID_CONTEXT;
    };
    if let Some(gid) = check_capture_stream(gpu, hStream) {
        if let Some(g) = gpu.graphs.get_mut(&gid) {
            g.ops.push(GraphOp::MemcpyHtoD {
                dst: dstDevice,
                src_host: srcHost as usize,
                bytes: ByteCount,
            });
            return CUDA_SUCCESS;
        }
    }
    match gpu.copy_htod_bytes(dstDevice, srcHost as *const u8, ByteCount, sync_host) {
        Ok(()) => CUDA_SUCCESS,
        Err(e) => {
            eprintln!("[nvdriver_cuda] cuMemcpyHtoD({ByteCount}): {e}");
            CUDA_ERROR_LAUNCH_FAILED
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn cuMemcpyHtoDAsync_v2(
    dstDevice: CUdeviceptr,
    srcHost: *const c_void,
    ByteCount: usize,
    hStream: CUstream,
) -> CUresult {
    cu_memcpy_htod_impl(dstDevice, srcHost, ByteCount, hStream, false)
}

#[no_mangle]
pub unsafe extern "C" fn cuMemcpyHtoD_v2(
    dstDevice: CUdeviceptr,
    srcHost: *const c_void,
    ByteCount: usize,
) -> CUresult {
    cu_memcpy_htod_impl(dstDevice, srcHost, ByteCount, core::ptr::null_mut(), true)
}

unsafe fn cu_memcpy_dtoh_impl(
    dstHost: *mut c_void,
    srcDevice: CUdeviceptr,
    ByteCount: usize,
    hStream: CUstream,
    sync_host: bool,
) -> CUresult {
    if ByteCount == 0 {
        return CUDA_SUCCESS;
    }
    if dstHost.is_null() {
        return CUDA_ERROR_INVALID_VALUE;
    }
    let mut rt = runtime_lock();
    let Some(gpu) = rt.gpu.as_mut() else {
        return CUDA_ERROR_INVALID_CONTEXT;
    };
    if let Some(gid) = check_capture_stream(gpu, hStream) {
        if let Some(g) = gpu.graphs.get_mut(&gid) {
            g.ops.push(GraphOp::MemcpyDtoH {
                dst_host: dstHost as usize,
                src: srcDevice,
                bytes: ByteCount,
            });
            return CUDA_SUCCESS;
        }
    }
    match gpu.copy_dtoh_bytes(dstHost as *mut u8, srcDevice, ByteCount, sync_host) {
        Ok(()) => CUDA_SUCCESS,
        Err(e) => {
            eprintln!("[nvdriver_cuda] cuMemcpyDtoH({ByteCount}): {e}");
            CUDA_ERROR_LAUNCH_FAILED
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn cuMemcpyDtoHAsync_v2(
    dstHost: *mut c_void,
    srcDevice: CUdeviceptr,
    ByteCount: usize,
    hStream: CUstream,
) -> CUresult {
    cu_memcpy_dtoh_impl(dstHost, srcDevice, ByteCount, hStream, false)
}

#[no_mangle]
pub unsafe extern "C" fn cuMemcpyDtoH_v2(
    dstHost: *mut c_void,
    srcDevice: CUdeviceptr,
    ByteCount: usize,
) -> CUresult {
    cu_memcpy_dtoh_impl(dstHost, srcDevice, ByteCount, core::ptr::null_mut(), true)
}

#[no_mangle]
pub unsafe extern "C" fn cuMemcpyDtoDAsync_v2(
    dstDevice: CUdeviceptr,
    srcDevice: CUdeviceptr,
    ByteCount: usize,
    hStream: CUstream,
) -> CUresult {
    if ByteCount == 0 {
        return CUDA_SUCCESS;
    }
    let mut rt = runtime_lock();
    let Some(gpu) = rt.gpu.as_mut() else {
        return CUDA_ERROR_INVALID_CONTEXT;
    };
    if let Some(gid) = check_capture_stream(gpu, hStream) {
        if let Some(g) = gpu.graphs.get_mut(&gid) {
            g.ops.push(GraphOp::MemcpyDtoD {
                dst: dstDevice,
                src: srcDevice,
                bytes: ByteCount,
            });
            return CUDA_SUCCESS;
        }
    }
    match gpu.copy_dtod_bytes(dstDevice, srcDevice, ByteCount) {
        Ok(()) => CUDA_SUCCESS,
        Err(e) => {
            eprintln!("[nvdriver_cuda] cuMemcpyDtoD({ByteCount}): {e}");
            CUDA_ERROR_LAUNCH_FAILED
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn cuMemcpyDtoD_v2(
    dstDevice: CUdeviceptr,
    srcDevice: CUdeviceptr,
    ByteCount: usize,
) -> CUresult {
    cuMemcpyDtoDAsync_v2(dstDevice, srcDevice, ByteCount, core::ptr::null_mut())
}

#[no_mangle]
pub unsafe extern "C" fn cuMemcpy2DAsync_v2(
    pCopy: *const CUDA_MEMCPY2D,
    hStream: CUstream,
) -> CUresult {
    if pCopy.is_null() {
        return CUDA_ERROR_INVALID_VALUE;
    }
    let copy = *pCopy;
    let mut rt = runtime_lock();
    let Some(gpu) = rt.gpu.as_mut() else {
        return CUDA_ERROR_INVALID_CONTEXT;
    };
    if let Some(gid) = check_capture_stream(gpu, hStream) {
        if let Some(g) = gpu.graphs.get_mut(&gid) {
            g.ops.push(GraphOp::Memcpy2D { params: copy });
            return CUDA_SUCCESS;
        }
    }
    match gpu.exec_memcpy_2d(&copy) {
        Ok(()) => CUDA_SUCCESS,
        Err(e) => {
            eprintln!("[nvdriver_cuda] cuMemcpy2DAsync_v2: {e}");
            CUDA_ERROR_INVALID_VALUE
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn cuMemsetD8Async(
    dstDevice: CUdeviceptr,
    uc: u8,
    N: usize,
    hStream: CUstream,
) -> CUresult {
    if N == 0 {
        return CUDA_SUCCESS;
    }
    let mut rt = runtime_lock();
    let Some(gpu) = rt.gpu.as_mut() else {
        return CUDA_ERROR_INVALID_CONTEXT;
    };
    if let Some(gid) = check_capture_stream(gpu, hStream) {
        if let Some(g) = gpu.graphs.get_mut(&gid) {
            g.ops.push(GraphOp::MemsetD8 {
                dst: dstDevice,
                val: uc,
                count: N,
            });
            return CUDA_SUCCESS;
        }
    }
    match gpu.memset_d8_bytes(dstDevice, uc, N, false) {
        Ok(()) => CUDA_SUCCESS,
        Err(e) => {
            eprintln!("[nvdriver_cuda] cuMemsetD8Async({N}): {e}");
            CUDA_ERROR_LAUNCH_FAILED
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn cuMemsetD8_v2(dstDevice: CUdeviceptr, uc: u8, N: usize) -> CUresult {
    cuMemsetD8Async(dstDevice, uc, N, core::ptr::null_mut())
}

#[no_mangle]
pub unsafe extern "C" fn cuMemsetD32Async(
    dstDevice: CUdeviceptr,
    ui: c_uint,
    N: usize,
    hStream: CUstream,
) -> CUresult {
    if N == 0 {
        return CUDA_SUCCESS;
    }
    let mut rt = runtime_lock();
    let Some(gpu) = rt.gpu.as_mut() else {
        return CUDA_ERROR_INVALID_CONTEXT;
    };
    if let Some(gid) = check_capture_stream(gpu, hStream) {
        if let Some(g) = gpu.graphs.get_mut(&gid) {
            g.ops.push(GraphOp::MemsetD32 {
                dst: dstDevice,
                val: ui,
                count: N,
            });
            return CUDA_SUCCESS;
        }
    }
    match gpu.memset_d32_bytes(dstDevice, ui, N, false) {
        Ok(()) => CUDA_SUCCESS,
        Err(e) => {
            eprintln!("[nvdriver_cuda] cuMemsetD32Async({N}): {e}");
            CUDA_ERROR_LAUNCH_FAILED
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn cuMemsetD32_v2(dstDevice: CUdeviceptr, ui: c_uint, N: usize) -> CUresult {
    cuMemsetD32Async(dstDevice, ui, N, core::ptr::null_mut())
}

#[no_mangle]
pub unsafe extern "C" fn cuStreamCreate(phStream: *mut CUstream, _Flags: c_uint) -> CUresult {
    if phStream.is_null() {
        return CUDA_ERROR_INVALID_VALUE;
    }
    let mut rt = runtime_lock();
    let gpu = match ensure_gpu_ready(&mut rt) {
        Ok(g) => g,
        Err(e) => return e,
    };
    let h = gpu.alloc_handle();
    gpu.streams.insert(h, StreamState { capturing: None });
    *phStream = h as CUstream;
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuStreamCreateWithPriority(
    phStream: *mut CUstream,
    flags: c_uint,
    _priority: c_int,
) -> CUresult {
    cuStreamCreate(phStream, flags)
}

#[no_mangle]
pub unsafe extern "C" fn cuCtxGetStreamPriorityRange(
    leastPriority: *mut c_int,
    greatestPriority: *mut c_int,
) -> CUresult {
    if !leastPriority.is_null() {
        *leastPriority = 0;
    }
    if !greatestPriority.is_null() {
        *greatestPriority = -1;
    }
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuStreamDestroy_v2(hStream: CUstream) -> CUresult {
    if hStream.is_null() {
        return CUDA_SUCCESS;
    }
    let mut rt = runtime_lock();
    if let Some(gpu) = rt.gpu.as_mut() {
        let _ = gpu.wait_all();
        gpu.streams.remove(&(hStream as usize));
    }
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuStreamSynchronize(_hStream: CUstream) -> CUresult {
    cuCtxSynchronize()
}

#[no_mangle]
pub unsafe extern "C" fn cuStreamWaitEvent(
    _hStream: CUstream,
    _hEvent: CUevent,
    _Flags: c_uint,
) -> CUresult {
    // All streams serialize cleanly onto the single ordered GV11B channel.
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuStreamQuery(_hStream: CUstream) -> CUresult {
    let mut rt = runtime_lock();
    let Some(gpu) = rt.gpu.as_mut() else {
        return CUDA_ERROR_INVALID_CONTEXT;
    };
    if !gpu.pending_sync {
        return CUDA_SUCCESS;
    }
    if gpu.flush_gp().is_err() {
        return CUDA_ERROR_LAUNCH_FAILED;
    }
    let target = gpu.last_submitted_seq();
    let obs = gpu.sem_read();
    if obs != 0 {
        gpu.completed_seq = obs;
    }
    if GpuBackend::seq_reached(obs, target) {
        gpu.pending_sync = false;
        CUDA_SUCCESS
    } else {
        CUDA_ERROR_NOT_READY
    }
}

#[no_mangle]
pub unsafe extern "C" fn cuEventCreate(phEvent: *mut CUevent, _Flags: c_uint) -> CUresult {
    if phEvent.is_null() {
        return CUDA_ERROR_INVALID_VALUE;
    }
    let mut rt = runtime_lock();
    let gpu = match ensure_gpu_ready(&mut rt) {
        Ok(g) => g,
        Err(e) => return e,
    };
    let h = gpu.alloc_handle();
    gpu.events.insert(
        h,
        EventState {
            recorded_seq: 0,
            recorded_at: None,
        },
    );
    *phEvent = h as CUevent;
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuEventDestroy_v2(hEvent: CUevent) -> CUresult {
    if hEvent.is_null() {
        return CUDA_SUCCESS;
    }
    let mut rt = runtime_lock();
    if let Some(gpu) = rt.gpu.as_mut() {
        gpu.events.remove(&(hEvent as usize));
    }
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuEventRecord(hEvent: CUevent, _hStream: CUstream) -> CUresult {
    if hEvent.is_null() {
        return CUDA_ERROR_INVALID_HANDLE;
    }
    let mut rt = runtime_lock();
    let Some(gpu) = rt.gpu.as_mut() else {
        return CUDA_ERROR_INVALID_CONTEXT;
    };
    if gpu.flush_gp().is_err() {
        return CUDA_ERROR_LAUNCH_FAILED;
    }
    let seq = if gpu.pending_sync {
        gpu.last_submitted_seq()
    } else {
        0
    };
    let Some(ev) = gpu.events.get_mut(&(hEvent as usize)) else {
        return CUDA_ERROR_INVALID_HANDLE;
    };
    ev.recorded_seq = seq;
    ev.recorded_at = Some(Instant::now());
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuEventRecordWithFlags(
    hEvent: CUevent,
    hStream: CUstream,
    _flags: c_uint,
) -> CUresult {
    cuEventRecord(hEvent, hStream)
}

#[no_mangle]
pub unsafe extern "C" fn cuEventSynchronize(hEvent: CUevent) -> CUresult {
    if hEvent.is_null() {
        return CUDA_ERROR_INVALID_HANDLE;
    }
    let mut rt = runtime_lock();
    let Some(gpu) = rt.gpu.as_mut() else {
        return CUDA_ERROR_INVALID_CONTEXT;
    };
    let Some(seq) = gpu.events.get(&(hEvent as usize)).map(|e| e.recorded_seq) else {
        return CUDA_ERROR_INVALID_HANDLE;
    };
    if let Err(e) = gpu.wait_seq(seq) {
        eprintln!("[nvdriver_cuda] cuEventSynchronize: {e}");
        return CUDA_ERROR_LAUNCH_FAILED;
    }
    if let Some(ev) = gpu.events.get_mut(&(hEvent as usize)) {
        ev.recorded_at = Some(Instant::now());
    }
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuEventQuery(hEvent: CUevent) -> CUresult {
    if hEvent.is_null() {
        return CUDA_ERROR_INVALID_HANDLE;
    }
    let mut rt = runtime_lock();
    let Some(gpu) = rt.gpu.as_mut() else {
        return CUDA_ERROR_INVALID_CONTEXT;
    };
    let Some(seq) = gpu.events.get(&(hEvent as usize)).map(|e| e.recorded_seq) else {
        return CUDA_ERROR_INVALID_HANDLE;
    };
    if seq == 0 || GpuBackend::seq_reached(gpu.completed_seq, seq) {
        return CUDA_SUCCESS;
    }
    if gpu.flush_gp().is_err() {
        return CUDA_ERROR_LAUNCH_FAILED;
    }
    let obs = gpu.sem_read();
    if obs != 0 {
        gpu.completed_seq = obs;
    }
    if GpuBackend::seq_reached(obs, seq) {
        CUDA_SUCCESS
    } else {
        CUDA_ERROR_NOT_READY
    }
}

#[no_mangle]
pub unsafe extern "C" fn cuEventElapsedTime(
    pMilliseconds: *mut f32,
    hStart: CUevent,
    hEnd: CUevent,
) -> CUresult {
    if pMilliseconds.is_null() || hStart.is_null() || hEnd.is_null() {
        return CUDA_ERROR_INVALID_HANDLE;
    }
    let rt = runtime_lock();
    let Some(gpu) = rt.gpu.as_ref() else {
        return CUDA_ERROR_INVALID_CONTEXT;
    };
    let (Some(s), Some(e)) = (
        gpu.events.get(&(hStart as usize)),
        gpu.events.get(&(hEnd as usize)),
    ) else {
        return CUDA_ERROR_INVALID_HANDLE;
    };
    let (Some(t0), Some(t1)) = (s.recorded_at, e.recorded_at) else {
        return CUDA_ERROR_NOT_READY;
    };
    let dt = t1.saturating_duration_since(t0);
    *pMilliseconds = (dt.as_secs_f64() * 1000.0) as f32;
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuModuleLoadData(
    module: *mut CUmodule,
    image: *const c_void,
) -> CUresult {
    if module.is_null() || image.is_null() {
        return CUDA_ERROR_INVALID_VALUE;
    }
    let raw = match image_slice_from_raw(image) {
        Ok(s) => s,
        Err(e) => {
            eprintln!("[nvdriver_cuda] cuModuleLoadData slice: {e}");
            return CUDA_ERROR_INVALID_IMAGE;
        }
    };
    let elf = match extract_elf_from_image(raw) {
        Ok(v) => v,
        Err(e) => {
            eprintln!("[nvdriver_cuda] cuModuleLoadData extract ELF: {e}");
            return CUDA_ERROR_INVALID_IMAGE;
        }
    };
    let parsed = match parse_cubin_module(&elf) {
        Ok(m) => m,
        Err(e) => {
            eprintln!("[nvdriver_cuda] cuModuleLoadData parse ELF: {e}");
            return CUDA_ERROR_INVALID_IMAGE;
        }
    };

    let mut rt = runtime_lock();
    let flags = rt.data_nvmap_flags;
    let gpu = match ensure_gpu_ready(&mut rt) {
        Ok(g) => g,
        Err(e) => return e,
    };

    let mod_id = gpu.alloc_handle();
    let mut backing_bufs = Vec::new();
    let mut sec_va_map: HashMap<usize, u64> = HashMap::new();
    let mut globals_map: HashMap<String, (u64, usize)> = HashMap::new();

    // Allocate & upload module globals first so R_CUDA_64 relocations can resolve them.
    fn alloc_mod_buf(
        gpu: &mut GpuBackend,
        backing_bufs: &mut Vec<u64>,
        flags: u32,
        size: usize,
    ) -> Result<u64, CUresult> {
        let va = gpu
            .alloc_managed(size.max(256), flags)
            .map_err(|_| CUDA_ERROR_OUT_OF_MEMORY)?;
        backing_bufs.push(va);
        Ok(va)
    }

    let mut global_init_data = parsed.global_init.clone();
    let global_init_va = if let Some(sec) = parsed.global_init_sec {
        let va = match alloc_mod_buf(gpu, &mut backing_bufs, flags, global_init_data.len()) {
            Ok(v) => v,
            Err(e) => {
                for b in backing_bufs {
                    let _ = gpu.free_managed(b);
                }
                return e;
            }
        };
        sec_va_map.insert(sec, va);
        Some((va, sec))
    } else {
        None
    };

    let global_nobits_va = if let Some(sec) = parsed.global_nobits_sec {
        let sz = parsed.global_nobits_size.max(256);
        let Ok(va) = alloc_mod_buf(gpu, &mut backing_bufs, flags, sz) else {
            for b in backing_bufs {
                let _ = gpu.free_managed(b);
            }
            return CUDA_ERROR_OUT_OF_MEMORY;
        };
        sec_va_map.insert(sec, va);
        Some((va, sz))
    } else {
        None
    };

    for g in &parsed.globals {
        if let Some(&sec_va) = sec_va_map.get(&g.sec_index) {
            globals_map.insert(g.name.clone(), (sec_va + g.offset, g.size as usize));
        }
    }

    // Prepare mutable copies of const3 / const4 and patch R_CUDA_64 relocations.
    let mut const3_data = parsed.const3_init.clone();
    let mut const4_data = parsed.const4_init.clone();
    for rel in &parsed.relocs {
        let Some(&target_base_va) = sec_va_map.get(&rel.sym_sec) else {
            eprintln!(
                "[nvdriver_cuda] unresolved reloc symbol '{}' (sec={})",
                rel.sym_name, rel.sym_sec
            );
            for b in backing_bufs {
                let _ = gpu.free_managed(b);
            }
            return CUDA_ERROR_INVALID_IMAGE;
        };
        let resolved_addr = target_base_va + rel.sym_value;
        let off = rel.r_offset as usize;
        let target_buf: Option<&mut Vec<u8>> = if Some(rel.target_sec) == parsed.const3_sec {
            Some(&mut const3_data)
        } else if Some(rel.target_sec) == parsed.const4_sec {
            Some(&mut const4_data)
        } else if Some(rel.target_sec) == parsed.global_init_sec {
            Some(&mut global_init_data)
        } else {
            None
        };
        let Some(buf) = target_buf else {
            eprintln!(
                "[nvdriver_cuda] reloc target section {} unsupported",
                rel.target_sec
            );
            for b in backing_bufs {
                let _ = gpu.free_managed(b);
            }
            return CUDA_ERROR_INVALID_IMAGE;
        };
        if off + 8 <= buf.len() {
            let addend = u64::from_le_bytes(buf[off..off + 8].try_into().unwrap());
            let val = resolved_addr.wrapping_add(addend);
            buf[off..off + 8].copy_from_slice(&val.to_le_bytes());
        }
    }

    let upload_err = |gpu: &mut GpuBackend, bufs: Vec<u64>, msg: String| -> CUresult {
        eprintln!("[nvdriver_cuda] cuModuleLoadData upload: {msg}");
        for b in bufs {
            let _ = gpu.free_managed(b);
        }
        CUDA_ERROR_LAUNCH_FAILED
    };

    if let Some((va, _)) = global_init_va {
        if !global_init_data.is_empty() {
            if let Err(e) = gpu.copy_htod_bytes(va, global_init_data.as_ptr(), global_init_data.len(), true) {
                return upload_err(gpu, backing_bufs, e);
            }
        }
    }
    if let Some((va, sz)) = global_nobits_va {
        if let Err(e) = gpu.memset_d8_bytes(va, 0, sz, true) {
            return upload_err(gpu, backing_bufs, e);
        }
    }

    let const3_va = if !const3_data.is_empty() {
        match alloc_mod_buf(gpu, &mut backing_bufs, flags, const3_data.len()) {
            Ok(va) => {
                if let Err(e) = gpu.copy_htod_bytes(va, const3_data.as_ptr(), const3_data.len(), true) {
                    return upload_err(gpu, backing_bufs, e);
                }
                Some((va, const3_data.len() as u32))
            }
            Err(e) => {
                for b in backing_bufs {
                    let _ = gpu.free_managed(b);
                }
                return e;
            }
        }
    } else {
        None
    };

    let const4_va = if !const4_data.is_empty() {
        match alloc_mod_buf(gpu, &mut backing_bufs, flags, const4_data.len()) {
            Ok(va) => {
                if let Err(e) = gpu.copy_htod_bytes(va, const4_data.as_ptr(), const4_data.len(), true) {
                    return upload_err(gpu, backing_bufs, e);
                }
                Some((va, const4_data.len() as u32))
            }
            Err(e) => {
                for b in backing_bufs {
                    let _ = gpu.free_managed(b);
                }
                return e;
            }
        }
    } else {
        None
    };

    // Pack all kernel .text (+4096 trailing zero pad to avoid prefetch fault) & .nv.constant2
    // into one contiguous module code/const buffer so we minimize nvmap handle count.
    let mut total_bytes = 0usize;
    struct PlannedKernel {
        kernel: CubinKernel,
        code_off: usize,
        const2_off: Option<usize>,
    }
    let mut planned = Vec::with_capacity(parsed.kernels.len());
    for k in parsed.kernels {
        let code_off = total_bytes;
        total_bytes += (k.code.len() + 4096).next_multiple_of(256);
        let const2_off = if !k.const2_init.is_empty() {
            let off = total_bytes;
            total_bytes += k.const2_init.len().max(256).next_multiple_of(256);
            Some(off)
        } else {
            None
        };
        planned.push(PlannedKernel {
            kernel: k,
            code_off,
            const2_off,
        });
    }

    let code_pool_va = if total_bytes > 0 {
        match alloc_mod_buf(gpu, &mut backing_bufs, flags, total_bytes) {
            Ok(va) => {
                let mut host_img = vec![0u8; total_bytes];
                for pk in &planned {
                    host_img[pk.code_off..pk.code_off + pk.kernel.code.len()]
                        .copy_from_slice(&pk.kernel.code);
                    if let Some(c2_off) = pk.const2_off {
                        host_img[c2_off..c2_off + pk.kernel.const2_init.len()]
                            .copy_from_slice(&pk.kernel.const2_init);
                    }
                }
                if let Err(e) = gpu.copy_htod_bytes(va, host_img.as_ptr(), total_bytes, true) {
                    return upload_err(gpu, backing_bufs, e);
                }
                va
            }
            Err(e) => {
                for b in backing_bufs {
                    let _ = gpu.free_managed(b);
                }
                return e;
            }
        }
    } else {
        0
    };

    let mut func_ids = Vec::with_capacity(planned.len());
    for pk in planned {
        let fid = gpu.alloc_handle();
        let mut name_cstr = pk.kernel.name.as_bytes().to_vec();
        name_cstr.push(0);
        let c2 = pk
            .const2_off
            .map(|off| (code_pool_va + off as u64, pk.kernel.const2_init.len() as u32));
        gpu.functions.insert(
            fid,
            LoadedFunction {
                _module_id: mod_id,
                code_va: code_pool_va + pk.code_off as u64,
                const2_va: c2,
                const3_va,
                const4_va,
                kernel: pk.kernel,
                name_cstr,
                max_dyn_shared: 98304,
            },
        );
        func_ids.push(fid);
    }

    gpu.modules.insert(
        mod_id,
        LoadedModule {
            backing_bufs,
            func_ids,
            globals: globals_map,
        },
    );
    *module = mod_id as CUmodule;
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuModuleLoadDataEx(
    module: *mut CUmodule,
    image: *const c_void,
    _numOptions: c_uint,
    _options: *mut c_int,
    _optionValues: *mut *mut c_void,
) -> CUresult {
    cuModuleLoadData(module, image)
}

#[no_mangle]
pub unsafe extern "C" fn cuModuleUnload(hmod: CUmodule) -> CUresult {
    if hmod.is_null() {
        return CUDA_ERROR_INVALID_HANDLE;
    }
    let mut rt = runtime_lock();
    let Some(gpu) = rt.gpu.as_mut() else {
        return CUDA_ERROR_INVALID_CONTEXT;
    };
    let _ = gpu.wait_all();
    let Some(m) = gpu.modules.remove(&(hmod as usize)) else {
        return CUDA_ERROR_INVALID_HANDLE;
    };
    for fid in m.func_ids {
        gpu.functions.remove(&fid);
    }
    for b in m.backing_bufs {
        let _ = gpu.free_managed(b);
    }
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuModuleGetFunction(
    hfunc: *mut CUfunction,
    hmod: CUmodule,
    name: *const c_char,
) -> CUresult {
    if hfunc.is_null() || hmod.is_null() || name.is_null() {
        return CUDA_ERROR_INVALID_VALUE;
    }
    let Ok(req) = CStr::from_ptr(name).to_str() else {
        return CUDA_ERROR_INVALID_VALUE;
    };
    let rt = runtime_lock();
    let Some(gpu) = rt.gpu.as_ref() else {
        return CUDA_ERROR_INVALID_CONTEXT;
    };
    let Some(m) = gpu.modules.get(&(hmod as usize)) else {
        return CUDA_ERROR_INVALID_HANDLE;
    };
    for &fid in &m.func_ids {
        if let Some(f) = gpu.functions.get(&fid) {
            if f.kernel.name == req {
                *hfunc = fid as CUfunction;
                return CUDA_SUCCESS;
            }
        }
    }
    CUDA_ERROR_NOT_FOUND
}

#[no_mangle]
pub unsafe extern "C" fn cuModuleGetGlobal_v2(
    dptr: *mut CUdeviceptr,
    bytes: *mut usize,
    hmod: CUmodule,
    name: *const c_char,
) -> CUresult {
    if hmod.is_null() || name.is_null() {
        return CUDA_ERROR_INVALID_VALUE;
    }
    let Ok(req) = CStr::from_ptr(name).to_str() else {
        return CUDA_ERROR_INVALID_VALUE;
    };
    let rt = runtime_lock();
    let Some(gpu) = rt.gpu.as_ref() else {
        return CUDA_ERROR_INVALID_CONTEXT;
    };
    let Some(m) = gpu.modules.get(&(hmod as usize)) else {
        return CUDA_ERROR_INVALID_HANDLE;
    };
    let Some(&(va, sz)) = m.globals.get(req) else {
        return CUDA_ERROR_NOT_FOUND;
    };
    if !dptr.is_null() {
        *dptr = va;
    }
    if !bytes.is_null() {
        *bytes = sz;
    }
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuFuncGetAttribute(
    pi: *mut c_int,
    attrib: c_int,
    hfunc: CUfunction,
) -> CUresult {
    if pi.is_null() || hfunc.is_null() {
        return CUDA_ERROR_INVALID_VALUE;
    }
    let rt = runtime_lock();
    let Some(gpu) = rt.gpu.as_ref() else {
        return CUDA_ERROR_INVALID_CONTEXT;
    };
    let Some(f) = gpu.functions.get(&(hfunc as usize)) else {
        return CUDA_ERROR_INVALID_HANDLE;
    };
    *pi = match attrib {
        0 => f.kernel.max_threads_per_block as c_int, // MAX_THREADS_PER_BLOCK
        1 => f.kernel.shared_mem_bytes as c_int,      // SHARED_SIZE_BYTES
        2 => f.kernel.const0_init.len() as c_int,     // CONST_SIZE_BYTES
        3 => f.kernel.local_mem_bytes as c_int,       // LOCAL_SIZE_BYTES
        4 => f.kernel.register_count as c_int,        // NUM_REGS
        5 => 85,                                      // PTX_VERSION
        6 => 72,                                      // BINARY_VERSION (sm_72)
        8 => f.max_dyn_shared as c_int,               // MAX_DYNAMIC_SHARED_SIZE_BYTES
        9 => 100,                                     // PREFERRED_SHARED_MEMORY_CARVEOUT
        14 => 0,                                      // NON_PORTABLE_CLUSTER_SIZE_ALLOWED
        _ => 0,
    };
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuFuncSetAttribute(
    hfunc: CUfunction,
    attrib: c_int,
    value: c_int,
) -> CUresult {
    if hfunc.is_null() {
        return CUDA_ERROR_INVALID_HANDLE;
    }
    let mut rt = runtime_lock();
    let Some(gpu) = rt.gpu.as_mut() else {
        return CUDA_ERROR_INVALID_CONTEXT;
    };
    let Some(f) = gpu.functions.get_mut(&(hfunc as usize)) else {
        return CUDA_ERROR_INVALID_HANDLE;
    };
    if attrib == 8 && value >= 0 {
        f.max_dyn_shared = (value as u32).min(98304);
    }
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuFuncSetCacheConfig(_hfunc: CUfunction, _config: c_int) -> CUresult {
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuFuncGetName(name: *mut *const c_char, hfunc: CUfunction) -> CUresult {
    if name.is_null() || hfunc.is_null() {
        return CUDA_ERROR_INVALID_VALUE;
    }
    let rt = runtime_lock();
    let Some(gpu) = rt.gpu.as_ref() else {
        return CUDA_ERROR_INVALID_CONTEXT;
    };
    let Some(f) = gpu.functions.get(&(hfunc as usize)) else {
        return CUDA_ERROR_INVALID_HANDLE;
    };
    *name = f.name_cstr.as_ptr() as *const c_char;
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuOccupancyMaxActiveBlocksPerMultiprocessor(
    numBlocks: *mut c_int,
    func: CUfunction,
    blockSize: c_int,
    dynamicSMemSize: usize,
) -> CUresult {
    if numBlocks.is_null() || func.is_null() || blockSize <= 0 {
        return CUDA_ERROR_INVALID_VALUE;
    }
    let rt = runtime_lock();
    let Some(gpu) = rt.gpu.as_ref() else {
        return CUDA_ERROR_INVALID_CONTEXT;
    };
    let Some(f) = gpu.functions.get(&(func as usize)) else {
        return CUDA_ERROR_INVALID_HANDLE;
    };
    let warps = (blockSize as usize).div_ceil(32);
    let regs_per_warp = (usize::from(f.kernel.register_count.max(1)) * 32).next_multiple_of(256);
    let max_warps_reg = 65536 / regs_per_warp;
    let blocks_by_warps = (64 / warps).min(max_warps_reg / warps).min(32);
    let smem = usize::try_from(f.kernel.shared_mem_bytes).unwrap_or(0) + dynamicSMemSize;
    let blocks_by_smem = if smem > 0 { 98304 / smem } else { 32 };
    *numBlocks = blocks_by_warps.min(blocks_by_smem).max(1) as c_int;
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuLaunchKernel(
    f: CUfunction,
    gridDimX: c_uint,
    gridDimY: c_uint,
    gridDimZ: c_uint,
    blockDimX: c_uint,
    blockDimY: c_uint,
    blockDimZ: c_uint,
    sharedMemBytes: c_uint,
    hStream: CUstream,
    kernelParams: *mut *mut c_void,
    _extra: *mut *mut c_void,
) -> CUresult {
    if f.is_null() {
        return CUDA_ERROR_INVALID_HANDLE;
    }
    let (Ok(bx), Ok(by), Ok(bz)) = (
        u16::try_from(blockDimX),
        u16::try_from(blockDimY),
        u16::try_from(blockDimZ),
    ) else {
        return CUDA_ERROR_INVALID_VALUE;
    };
    let grid = [gridDimX, gridDimY, gridDimZ];
    let block = [bx, by, bz];
    let fid = f as usize;

    let mut rt = runtime_lock();
    let Some(gpu) = rt.gpu.as_mut() else {
        return CUDA_ERROR_INVALID_CONTEXT;
    };

    if let Some(gid) = check_capture_stream(gpu, hStream) {
        let Some(func) = gpu.functions.get(&fid) else {
            return CUDA_ERROR_INVALID_HANDLE;
        };
        let mut cb0 = vec![0u8; RING_CB0_CAP];
        let used = match pack_cb0_params_into(&func.kernel, grid, block, kernelParams, &mut cb0) {
            Ok(n) => n,
            Err(e) => {
                eprintln!("[nvdriver_cuda] capture pack_cb0: {e}");
                return CUDA_ERROR_INVALID_VALUE;
            }
        };
        cb0.truncate(used);
        if let Some(g) = gpu.graphs.get_mut(&gid) {
            g.ops.push(GraphOp::Kernel {
                func_id: fid,
                grid,
                block,
                shared_bytes: sharedMemBytes,
                cb0,
            });
            return CUDA_SUCCESS;
        }
        return CUDA_ERROR_INVALID_HANDLE;
    }

    match gpu.launch_kernel_direct(fid, grid, block, sharedMemBytes, kernelParams) {
        Ok(()) => CUDA_SUCCESS,
        Err(e) => {
            eprintln!("[nvdriver_cuda] cuLaunchKernel: {e}");
            CUDA_ERROR_LAUNCH_FAILED
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn cuLaunchKernelEx(
    config: *const CUlaunchConfig,
    f: CUfunction,
    kernelParams: *mut *mut c_void,
    extra: *mut *mut c_void,
) -> CUresult {
    if config.is_null() {
        return CUDA_ERROR_INVALID_VALUE;
    }
    let cfg = *config;
    cuLaunchKernel(
        f,
        cfg.gridDimX,
        cfg.gridDimY,
        cfg.gridDimZ,
        cfg.blockDimX,
        cfg.blockDimY,
        cfg.blockDimZ,
        cfg.sharedMemBytes,
        cfg.hStream,
        kernelParams,
        extra,
    )
}

#[no_mangle]
pub unsafe extern "C" fn cuStreamBeginCapture_v2(hStream: CUstream, _mode: c_int) -> CUresult {
    let mut rt = runtime_lock();
    let Some(gpu) = rt.gpu.as_mut() else {
        return CUDA_ERROR_INVALID_CONTEXT;
    };
    let gid = gpu.alloc_handle();
    gpu.graphs.insert(gid, GraphState { ops: Vec::new() });
    let s = gpu
        .streams
        .entry(hStream as usize)
        .or_insert(StreamState { capturing: None });
    if s.capturing.is_some() {
        gpu.graphs.remove(&gid);
        return CUDA_ERROR_NOT_PERMITTED;
    }
    s.capturing = Some(gid);
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuStreamEndCapture(
    hStream: CUstream,
    phGraph: *mut CUgraph,
) -> CUresult {
    if phGraph.is_null() {
        return CUDA_ERROR_INVALID_VALUE;
    }
    let mut rt = runtime_lock();
    let Some(gpu) = rt.gpu.as_mut() else {
        return CUDA_ERROR_INVALID_CONTEXT;
    };
    let Some(s) = gpu.streams.get_mut(&(hStream as usize)) else {
        return CUDA_ERROR_INVALID_HANDLE;
    };
    let Some(gid) = s.capturing.take() else {
        return CUDA_ERROR_NOT_PERMITTED;
    };
    *phGraph = gid as CUgraph;
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuStreamIsCapturing(
    hStream: CUstream,
    captureStatus: *mut c_int,
) -> CUresult {
    if captureStatus.is_null() {
        return CUDA_ERROR_INVALID_VALUE;
    }
    let rt = runtime_lock();
    let active = rt
        .gpu
        .as_ref()
        .and_then(|g| g.streams.get(&(hStream as usize)))
        .and_then(|s| s.capturing)
        .is_some();
    *captureStatus = if active { 1 } else { 0 };
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuGraphCreate(phGraph: *mut CUgraph, _flags: c_uint) -> CUresult {
    if phGraph.is_null() {
        return CUDA_ERROR_INVALID_VALUE;
    }
    let mut rt = runtime_lock();
    let gpu = match ensure_gpu_ready(&mut rt) {
        Ok(g) => g,
        Err(e) => return e,
    };
    let gid = gpu.alloc_handle();
    gpu.graphs.insert(gid, GraphState { ops: Vec::new() });
    *phGraph = gid as CUgraph;
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuGraphDestroy(hGraph: CUgraph) -> CUresult {
    if hGraph.is_null() {
        return CUDA_SUCCESS;
    }
    let mut rt = runtime_lock();
    if let Some(gpu) = rt.gpu.as_mut() {
        let gid = hGraph as usize;
        gpu.graphs.remove(&gid);
        gpu.graph_node_index.retain(|_, &mut (g, _)| g != gid);
    }
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuGraphAddKernelNode_v2(
    phGraphNode: *mut CUgraphNode,
    hGraph: CUgraph,
    _dependencies: *const CUgraphNode,
    _numDependencies: usize,
    nodeParams: *const CUDA_KERNEL_NODE_PARAMS_v2,
) -> CUresult {
    if phGraphNode.is_null() || hGraph.is_null() || nodeParams.is_null() {
        return CUDA_ERROR_INVALID_VALUE;
    }
    let np = *nodeParams;
    let (Ok(bx), Ok(by), Ok(bz)) = (
        u16::try_from(np.blockDimX),
        u16::try_from(np.blockDimY),
        u16::try_from(np.blockDimZ),
    ) else {
        return CUDA_ERROR_INVALID_VALUE;
    };
    let grid = [np.gridDimX, np.gridDimY, np.gridDimZ];
    let block = [bx, by, bz];
    let fid = np.func as usize;

    let mut rt = runtime_lock();
    let Some(gpu) = rt.gpu.as_mut() else {
        return CUDA_ERROR_INVALID_CONTEXT;
    };
    let Some(func) = gpu.functions.get(&fid) else {
        return CUDA_ERROR_INVALID_HANDLE;
    };
    let mut cb0 = vec![0u8; RING_CB0_CAP];
    let Ok(used) = pack_cb0_params_into(&func.kernel, grid, block, np.kernelParams, &mut cb0)
    else {
        return CUDA_ERROR_INVALID_VALUE;
    };
    cb0.truncate(used);
    let nid = gpu.alloc_handle();
    let gid = hGraph as usize;
    let Some(g) = gpu.graphs.get_mut(&gid) else {
        return CUDA_ERROR_INVALID_HANDLE;
    };
    let op_idx = g.ops.len();
    g.ops.push(GraphOp::Kernel {
        func_id: fid,
        grid,
        block,
        shared_bytes: np.sharedMemBytes,
        cb0,
    });
    gpu.graph_node_index.insert(nid, (gid, op_idx));
    *phGraphNode = nid as CUgraphNode;
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuGraphKernelNodeGetParams_v2(
    hNode: CUgraphNode,
    nodeParams: *mut CUDA_KERNEL_NODE_PARAMS_v2,
) -> CUresult {
    if hNode.is_null() || nodeParams.is_null() {
        return CUDA_ERROR_INVALID_VALUE;
    }
    let rt = runtime_lock();
    let Some(gpu) = rt.gpu.as_ref() else {
        return CUDA_ERROR_INVALID_CONTEXT;
    };
    let Some(&(gid, op_idx)) = gpu.graph_node_index.get(&(hNode as usize)) else {
        return CUDA_ERROR_INVALID_HANDLE;
    };
    let Some(g) = gpu.graphs.get(&gid) else {
        return CUDA_ERROR_INVALID_HANDLE;
    };
    if let Some(GraphOp::Kernel {
        func_id,
        grid,
        block,
        shared_bytes,
        ..
    }) = g.ops.get(op_idx)
    {
        *nodeParams = CUDA_KERNEL_NODE_PARAMS_v2 {
            func: *func_id as CUfunction,
            gridDimX: grid[0],
            gridDimY: grid[1],
            gridDimZ: grid[2],
            blockDimX: u32::from(block[0]),
            blockDimY: u32::from(block[1]),
            blockDimZ: u32::from(block[2]),
            sharedMemBytes: *shared_bytes,
            kernelParams: core::ptr::null_mut(),
            extra: core::ptr::null_mut(),
            kern: core::ptr::null_mut(),
            ctx: PRIMARY_CTX_HANDLE as CUcontext,
        };
        return CUDA_SUCCESS;
    }
    CUDA_ERROR_INVALID_HANDLE
}

#[no_mangle]
pub unsafe extern "C" fn cuGraphKernelNodeSetParams_v2(
    hNode: CUgraphNode,
    nodeParams: *const CUDA_KERNEL_NODE_PARAMS_v2,
) -> CUresult {
    if hNode.is_null() || nodeParams.is_null() {
        return CUDA_ERROR_INVALID_VALUE;
    }
    let np = *nodeParams;
    let (Ok(bx), Ok(by), Ok(bz)) = (
        u16::try_from(np.blockDimX),
        u16::try_from(np.blockDimY),
        u16::try_from(np.blockDimZ),
    ) else {
        return CUDA_ERROR_INVALID_VALUE;
    };
    let grid = [np.gridDimX, np.gridDimY, np.gridDimZ];
    let block = [bx, by, bz];
    let fid = np.func as usize;

    let mut rt = runtime_lock();
    let Some(gpu) = rt.gpu.as_mut() else {
        return CUDA_ERROR_INVALID_CONTEXT;
    };
    let Some(&(gid, op_idx)) = gpu.graph_node_index.get(&(hNode as usize)) else {
        return CUDA_ERROR_INVALID_HANDLE;
    };
    let Some(func) = gpu.functions.get(&fid) else {
        return CUDA_ERROR_INVALID_HANDLE;
    };
    let mut cb0 = vec![0u8; RING_CB0_CAP];
    let Ok(used) = pack_cb0_params_into(&func.kernel, grid, block, np.kernelParams, &mut cb0)
    else {
        return CUDA_ERROR_INVALID_VALUE;
    };
    cb0.truncate(used);
    if let Some(g) = gpu.graphs.get_mut(&gid) {
        if let Some(op) = g.ops.get_mut(op_idx) {
            *op = GraphOp::Kernel {
                func_id: fid,
                grid,
                block,
                shared_bytes: np.sharedMemBytes,
                cb0,
            };
            return CUDA_SUCCESS;
        }
    }
    CUDA_ERROR_INVALID_HANDLE
}

#[no_mangle]
pub unsafe extern "C" fn cuGraphAddDependencies(
    _hGraph: CUgraph,
    _from: *const CUgraphNode,
    _to: *const CUgraphNode,
    _numDependencies: usize,
) -> CUresult {
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuGraphGetNodes(
    hGraph: CUgraph,
    nodes: *mut CUgraphNode,
    numNodes: *mut usize,
) -> CUresult {
    if hGraph.is_null() || numNodes.is_null() {
        return CUDA_ERROR_INVALID_VALUE;
    }
    let mut rt = runtime_lock();
    let Some(gpu) = rt.gpu.as_mut() else {
        return CUDA_ERROR_INVALID_CONTEXT;
    };
    let gid = hGraph as usize;
    let Some(len) = gpu.graphs.get(&gid).map(|g| g.ops.len()) else {
        return CUDA_ERROR_INVALID_HANDLE;
    };
    if nodes.is_null() {
        *numNodes = len;
        return CUDA_SUCCESS;
    }
    let cap = (*numNodes).min(len);
    for op_idx in 0..cap {
        let existing = gpu
            .graph_node_index
            .iter()
            .find_map(|(&nid, &(g, oi))| if g == gid && oi == op_idx { Some(nid) } else { None });
        let nid = match existing {
            Some(n) => n,
            None => {
                let n = gpu.alloc_handle();
                gpu.graph_node_index.insert(n, (gid, op_idx));
                n
            }
        };
        *nodes.add(op_idx) = nid as CUgraphNode;
    }
    *numNodes = cap;
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuGraphInstantiateWithFlags(
    phGraphExec: *mut CUgraphExec,
    hGraph: CUgraph,
    _flags: u64,
) -> CUresult {
    if phGraphExec.is_null() || hGraph.is_null() {
        return CUDA_ERROR_INVALID_VALUE;
    }
    let mut rt = runtime_lock();
    let Some(gpu) = rt.gpu.as_mut() else {
        return CUDA_ERROR_INVALID_CONTEXT;
    };
    let Some(ops) = gpu.graphs.get(&(hGraph as usize)).map(|g| g.ops.clone()) else {
        return CUDA_ERROR_INVALID_HANDLE;
    };
    let compiled = match gpu.compile_exec_graph(ops) {
        Ok(c) => c,
        Err(e) => {
            eprintln!("[nvdriver_cuda] cuGraphInstantiateWithFlags: {e}");
            return CUDA_ERROR_LAUNCH_FAILED;
        }
    };
    let eid = gpu.alloc_handle();
    gpu.exec_graphs.insert(eid, compiled);
    *phGraphExec = eid as CUgraphExec;
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuGraphUpload(_hGraphExec: CUgraphExec, _hStream: CUstream) -> CUresult {
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuGraphLaunch(hGraphExec: CUgraphExec, _hStream: CUstream) -> CUresult {
    if hGraphExec.is_null() {
        return CUDA_ERROR_INVALID_HANDLE;
    }
    let mut rt = runtime_lock();
    let Some(gpu) = rt.gpu.as_mut() else {
        return CUDA_ERROR_INVALID_CONTEXT;
    };
    match gpu.run_exec_graph(hGraphExec as usize) {
        Ok(()) => CUDA_SUCCESS,
        Err(e) => {
            eprintln!("[nvdriver_cuda] cuGraphLaunch: {e}");
            CUDA_ERROR_LAUNCH_FAILED
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn cuGraphExecDestroy(hGraphExec: CUgraphExec) -> CUresult {
    if hGraphExec.is_null() {
        return CUDA_SUCCESS;
    }
    let mut rt = runtime_lock();
    if let Some(gpu) = rt.gpu.as_mut() {
        if let Some(eg) = gpu.exec_graphs.remove(&(hGraphExec as usize)) {
            gpu.free_exec_graph(eg);
        }
    }
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuGraphExecUpdate_v2(
    hGraphExec: CUgraphExec,
    hGraph: CUgraph,
    resultInfo: *mut CUexecUpdateResultInfo,
) -> CUresult {
    if hGraphExec.is_null() || hGraph.is_null() {
        return CUDA_ERROR_INVALID_HANDLE;
    }
    let mut rt = runtime_lock();
    let Some(gpu) = rt.gpu.as_mut() else {
        return CUDA_ERROR_INVALID_CONTEXT;
    };
    let Some(new_ops) = gpu.graphs.get(&(hGraph as usize)).map(|g| g.ops.clone()) else {
        return CUDA_ERROR_INVALID_HANDLE;
    };
    let eid = hGraphExec as usize;
    let Some(old_len) = gpu.exec_graphs.get(&eid).map(|eg| eg.ops.len()) else {
        return CUDA_ERROR_INVALID_HANDLE;
    };
    let same_len = old_len == new_ops.len();
    if !resultInfo.is_null() {
        *resultInfo = CUexecUpdateResultInfo {
            result: if same_len { 0 } else { 2 }, // 0=SUCCESS, 2=TOPOLOGY_CHANGED
            errorNode: core::ptr::null_mut(),
            errorFromNode: core::ptr::null_mut(),
        };
    }
    if same_len {
        let compiled = match gpu.compile_exec_graph(new_ops) {
            Ok(c) => c,
            Err(_) => return 1,
        };
        if let Some(old_eg) = gpu.exec_graphs.insert(eid, compiled) {
            gpu.free_exec_graph(old_eg);
        }
        CUDA_SUCCESS
    } else {
        1 // CUDA_ERROR_INVALID_VALUE triggers caller rebuild if topology changed
    }
}

#[no_mangle]
pub unsafe extern "C" fn cuGraphExecKernelNodeSetParams_v2(
    hGraphExec: CUgraphExec,
    hNode: CUgraphNode,
    nodeParams: *const CUDA_KERNEL_NODE_PARAMS_v2,
) -> CUresult {
    if hGraphExec.is_null() || hNode.is_null() || nodeParams.is_null() {
        return CUDA_ERROR_INVALID_VALUE;
    }
    let np = *nodeParams;
    let (Ok(bx), Ok(by), Ok(bz)) = (
        u16::try_from(np.blockDimX),
        u16::try_from(np.blockDimY),
        u16::try_from(np.blockDimZ),
    ) else {
        return CUDA_ERROR_INVALID_VALUE;
    };
    let grid = [np.gridDimX, np.gridDimY, np.gridDimZ];
    let block = [bx, by, bz];
    let fid = np.func as usize;

    let mut rt = runtime_lock();
    let Some(gpu) = rt.gpu.as_mut() else {
        return CUDA_ERROR_INVALID_CONTEXT;
    };
    let Some(&(_gid, op_idx)) = gpu.graph_node_index.get(&(hNode as usize)) else {
        return CUDA_ERROR_INVALID_HANDLE;
    };
    let Some(func) = gpu.functions.get(&fid) else {
        return CUDA_ERROR_INVALID_HANDLE;
    };
    let mut cb0 = vec![0u8; RING_CB0_CAP];
    let Ok(used) = pack_cb0_params_into(&func.kernel, grid, block, np.kernelParams, &mut cb0)
    else {
        return CUDA_ERROR_INVALID_VALUE;
    };
    cb0.truncate(used);

    let eid = hGraphExec as usize;
    let Some(mut eg) = gpu.exec_graphs.remove(&eid) else {
        return CUDA_ERROR_INVALID_HANDLE;
    };
    if eg.last_seq != 0 && gpu.wait_seq(eg.last_seq).is_err() {
        gpu.exec_graphs.insert(eid, eg);
        return CUDA_ERROR_LAUNCH_FAILED;
    }
    if let Some(op) = eg.ops.get_mut(op_idx) {
        *op = GraphOp::Kernel {
            func_id: fid,
            grid,
            block,
            shared_bytes: np.sharedMemBytes,
            cb0: cb0.clone(),
        };
    } else {
        gpu.exec_graphs.insert(eid, eg);
        return CUDA_ERROR_INVALID_HANDLE;
    }

    let in_place_ok = if let Some(meta) = eg.kernel_meta.get_mut(&op_idx) {
        if cb0.len() <= meta.cb0_cap {
            let func = gpu.functions.get(&fid).unwrap();
            let comp = if meta.has_completion {
                Some((gpu.sem_va, NonZeroU32::new(1).unwrap()))
            } else {
                None
            };
            if GpuBackend::build_kernel_slot(
                func,
                grid,
                block,
                np.sharedMemBytes,
                cb0.len(),
                Some(&cb0),
                meta.slot_va,
                meta.slot_cpu,
                comp,
            )
            .is_ok()
            {
                meta.func_id = fid;
                meta.grid = grid;
                meta.block = block;
                meta.shared_bytes = np.sharedMemBytes;
                cpu_dsb_sy();
                true
            } else {
                false
            }
        } else {
            false
        }
    } else {
        false
    };

    if in_place_ok {
        gpu.exec_graphs.insert(eid, eg);
        return CUDA_SUCCESS;
    }

    let ops = eg.ops.clone();
    gpu.free_exec_graph(eg);
    match gpu.compile_exec_graph(ops) {
        Ok(recompiled) => {
            gpu.exec_graphs.insert(eid, recompiled);
            CUDA_SUCCESS
        }
        Err(_) => CUDA_ERROR_LAUNCH_FAILED,
    }
}

#[no_mangle]
pub unsafe extern "C" fn cuGetErrorName(error: CUresult, pStr: *mut *const c_char) -> CUresult {
    if pStr.is_null() {
        return CUDA_ERROR_INVALID_VALUE;
    }
    let s: &'static [u8] = match error {
        0 => b"CUDA_SUCCESS\0",
        1 => b"CUDA_ERROR_INVALID_VALUE\0",
        2 => b"CUDA_ERROR_OUT_OF_MEMORY\0",
        3 => b"CUDA_ERROR_NOT_INITIALIZED\0",
        200 => b"CUDA_ERROR_INVALID_IMAGE\0",
        201 => b"CUDA_ERROR_INVALID_CONTEXT\0",
        400 => b"CUDA_ERROR_INVALID_HANDLE\0",
        500 => b"CUDA_ERROR_NOT_FOUND\0",
        600 => b"CUDA_ERROR_NOT_READY\0",
        719 => b"CUDA_ERROR_LAUNCH_FAILED\0",
        800 => b"CUDA_ERROR_NOT_PERMITTED\0",
        _ => b"CUDA_ERROR_UNKNOWN\0",
    };
    *pStr = s.as_ptr() as *const c_char;
    CUDA_SUCCESS
}

#[no_mangle]
pub unsafe extern "C" fn cuGetErrorString(error: CUresult, pStr: *mut *const c_char) -> CUresult {
    cuGetErrorName(error, pStr)
}
