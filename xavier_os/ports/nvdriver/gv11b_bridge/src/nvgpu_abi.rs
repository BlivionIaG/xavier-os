//! Hand-written MIT ABI description of NVIDIA downstream `nvgpu` and `nvmap`
//! ioctl numbers, argument layouts, and flags for Tegra194 (GV11B).
//!
//! Cross-checked at compile time against the L4T R35/R36/R39 ABI invariants in
//! `xavier_os/gpu-open/nvk-nvgpu/test/abi-check.c`.

#![allow(dead_code)]

use std::ffi::{c_int, c_ulong, c_void};
use std::mem::size_of;

pub const NVGPU_DEV_CTRL_PATH: &str = "/dev/nvgpu/igpu0/ctrl";
pub const NVMAP_DEV_PATH: &str = "/dev/nvmap";

pub const NVGPU_GPU_ARCH_GV110: u32 = 0x0000_0150;
pub const NVGPU_GPU_IMPL_GV11B: u32 = 0x0000_000b;
pub const GV11B_CHIP_ID: u32 = 0x15b;

pub const VOLTA_COMPUTE_A: u32 = 0xc3c0;
pub const VOLTA_A_3D: u32 = 0xc397;
pub const VOLTA_CHANNEL_GPFIFO_A: u32 = 0xc36f;
pub const VOLTA_DMA_COPY_A: u32 = 0xc3b5;

// Volta Copy Engine (NVC3B5) pushbuffer methods and LAUNCH_DMA bitfields (clc3b5.h)
pub const NVC3B5_SET_OBJECT: u32 = 0x0000;
pub const NVC3B5_SET_SEMAPHORE_A: u32 = 0x0240;
pub const NVC3B5_SET_SEMAPHORE_B: u32 = 0x0244;
pub const NVC3B5_SET_SEMAPHORE_PAYLOAD: u32 = 0x0248;
pub const NVC3B5_LAUNCH_DMA: u32 = 0x0300;
pub const NVC3B5_OFFSET_IN_UPPER: u32 = 0x0400;
pub const NVC3B5_OFFSET_IN_LOWER: u32 = 0x0404;
pub const NVC3B5_OFFSET_OUT_UPPER: u32 = 0x0408;
pub const NVC3B5_OFFSET_OUT_LOWER: u32 = 0x040c;
pub const NVC3B5_PITCH_IN: u32 = 0x0410;
pub const NVC3B5_PITCH_OUT: u32 = 0x0414;
pub const NVC3B5_LINE_LENGTH_IN: u32 = 0x0418;
pub const NVC3B5_LINE_COUNT: u32 = 0x041c;

pub const NVC3B5_LAUNCH_DMA_DATA_TRANSFER_TYPE_PIPELINED: u32 = 0x1;
pub const NVC3B5_LAUNCH_DMA_DATA_TRANSFER_TYPE_NON_PIPELINED: u32 = 0x2;
pub const NVC3B5_LAUNCH_DMA_FLUSH_ENABLE_TRUE: u32 = 1 << 2;
pub const NVC3B5_LAUNCH_DMA_SEMAPHORE_TYPE_RELEASE_ONE_WORD: u32 = 1 << 3;
pub const NVC3B5_LAUNCH_DMA_SRC_MEMORY_LAYOUT_PITCH: u32 = 1 << 7;
pub const NVC3B5_LAUNCH_DMA_DST_MEMORY_LAYOUT_PITCH: u32 = 1 << 8;

// Volta Compute A (NVC3C0) pushbuffer methods (clc3c0.h)
pub const NVC3C0_SET_OBJECT: u32 = 0x0000;
pub const NVC3C0_WAIT_FOR_IDLE: u32 = 0x0110;
pub const NVC3C0_SET_SKEDCHECK: u32 = 0x023c;
pub const NVC3C0_SET_SHADER_SHARED_MEMORY_WINDOW_A: u32 = 0x02a0;
pub const NVC3C0_SEND_PCAS_A: u32 = 0x02b4;
pub const NVC3C0_SEND_SIGNALING_PCAS_B: u32 = 0x02bc;
pub const NVC3C0_SET_SHADER_LOCAL_MEMORY_NON_THROTTLED_A: u32 = 0x02e4;
pub const NVC3C0_SET_SPA_VERSION: u32 = 0x0310;
pub const NVC3C0_SET_SHADER_LOCAL_MEMORY_A: u32 = 0x0790;
pub const NVC3C0_SET_SHADER_LOCAL_MEMORY_WINDOW_A: u32 = 0x07b0;

// nvgpu_gpu_characteristics::flags
pub const NVGPU_GPU_FLAGS_SUPPORT_PARTIAL_MAPPINGS: u64 = 1 << 1;
pub const NVGPU_GPU_FLAGS_SUPPORT_SPARSE_ALLOCS: u64 = 1 << 2;
pub const NVGPU_GPU_FLAGS_SUPPORT_SYNC_FENCE_FDS: u64 = 1 << 3;
pub const NVGPU_GPU_FLAGS_SUPPORT_USERSPACE_MANAGED_AS: u64 = 1 << 7;
pub const NVGPU_GPU_FLAGS_SUPPORT_TSG: u64 = 1 << 8;
pub const NVGPU_GPU_FLAGS_SUPPORT_IO_COHERENCE: u64 = 1 << 20;
pub const NVGPU_GPU_FLAGS_SUPPORT_MAP_DIRECT_KIND_CTRL: u64 = 1 << 23;
pub const NVGPU_GPU_FLAGS_SUPPORT_USER_SYNCPOINT: u64 = 1 << 28;
pub const NVGPU_GPU_FLAGS_SUPPORT_USERMODE_SUBMIT: u64 = 1 << 30;
pub const NVGPU_GPU_FLAGS_SUPPORT_REMAP: u64 = 1 << 35;

// nvgpu_gpu_alloc_as_args::flags
pub const NVGPU_GPU_ALLOC_AS_FLAGS_USERSPACE_MANAGED: u32 = 1 << 0;
pub const NVGPU_GPU_ALLOC_AS_FLAGS_UNIFIED_VA: u32 = 1 << 1;

// nvgpu_as_alloc_space_args::flags
pub const NVGPU_AS_ALLOC_SPACE_FLAGS_FIXED_OFFSET: u32 = 0x1;

// nvgpu_as_map_buffer_ex_args::flags
pub const NVGPU_AS_MAP_FLAGS_FIXED_OFFSET: u32 = 1 << 0;
pub const NVGPU_AS_MAP_FLAGS_CACHEABLE: u32 = 1 << 2;
pub const NVGPU_AS_MAP_FLAGS_IO_COHERENT: u32 = 1 << 4;
pub const NVGPU_AS_MAP_FLAGS_DIRECT_KIND_CTRL: u32 = 1 << 8;
pub const NVGPU_AS_MAP_FLAGS_PLATFORM_ATOMIC: u32 = 1 << 9;
pub const NVGPU_AS_MAP_FLAGS_SYSTEM_COHERENT: u32 = 1 << 9;
pub const NVGPU_AS_MAP_FLAGS_ACCESS_SHIFT: u32 = 10;
pub const NVGPU_AS_MAP_ACCESS_READ_WRITE: u32 = 2;
pub const NVGPU_KIND_INVALID: i16 = -1;

// nvgpu_channel_setup_bind_args::flags
pub const NVGPU_CHANNEL_SETUP_BIND_FLAGS_DETERMINISTIC: u32 = 1 << 1;
pub const NVGPU_CHANNEL_SETUP_BIND_FLAGS_USERMODE_SUPPORT: u32 = 1 << 3;

// nvgpu_channel_wdt_args::wdt_status
pub const NVGPU_CHANNEL_DISABLE_WDT: u32 = 1 << 0;

// nvgpu_submit_gpfifo_args::flags
pub const NVGPU_SUBMIT_GPFIFO_FLAGS_FENCE_GET: u32 = 1 << 1;
pub const NVGPU_SUBMIT_GPFIFO_FLAGS_HW_FORMAT: u32 = 1 << 2;

// nvmap flags
pub const NVMAP_HEAP_IOVMM: u32 = 1 << 30;
pub const NVMAP_HANDLE_WRITE_COMBINE: u32 = 0x1;
pub const NVMAP_HANDLE_INNER_CACHEABLE: u32 = 0x2;
pub const NVMAP_HANDLE_CACHEABLE: u32 = 0x3;
pub const NVMAP_HANDLE_ZEROED_PAGES: u32 = 1 << 5;

const IOC_NONE: u32 = 0;
const IOC_WRITE: u32 = 1;
const IOC_READ: u32 = 2;
const IOC_RW: u32 = IOC_READ | IOC_WRITE;

const fn ioc(dir: u32, ty: u8, nr: u8, size: usize) -> c_ulong {
    (((dir as u64) << 30) | (((size as u64) & 0x3fff) << 16) | ((ty as u64) << 8) | (nr as u64))
        as c_ulong
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct NvgpuGpuCharacteristics {
    pub arch: u32,
    pub impl_: u32,
    pub rev: u32,
    pub num_gpc: u32,

    pub l2_cache_size: u64,
    pub on_board_video_memory_size: u64,

    pub num_tpc_per_gpc: u32,
    pub bus_type: u32,

    pub big_page_size: u32,
    pub compression_page_size: u32,

    pub pde_coverage_bit_count: u32,
    pub available_big_page_sizes: u32,

    pub flags: u64,

    pub twod_class: u32,
    pub threed_class: u32,
    pub compute_class: u32,
    pub gpfifo_class: u32,
    pub inline_to_memory_class: u32,
    pub dma_copy_class: u32,

    pub gpc_mask: u32,

    pub sm_arch_sm_version: u32,
    pub sm_arch_spa_version: u32,
    pub sm_arch_warp_count: u32,

    pub gpu_ioctl_nr_last: i16,
    pub tsg_ioctl_nr_last: i16,
    pub dbg_gpu_ioctl_nr_last: i16,
    pub ioctl_channel_nr_last: i16,
    pub as_ioctl_nr_last: i16,

    pub gpu_va_bit_count: u8,
    pub reserved: u8,

    pub max_fbps_count: u32,
    pub fbp_en_mask: u32,
    pub emc_en_mask: u32,
    pub max_ltc_per_fbp: u32,
    pub max_lts_per_ltc: u32,
    pub max_tex_per_tpc: u32,
    pub max_gpc_count: u32,
    pub rop_l2_en_mask_deprecated: [u32; 2],

    pub chipname: [u8; 8],

    pub gr_compbit_store_base_hw: u64,
    pub gr_gobs_per_comptagline_per_slice: u32,
    pub num_ltc: u32,
    pub lts_per_ltc: u32,
    pub cbc_cache_line_size: u32,
    pub cbc_comptags_per_line: u32,

    pub map_buffer_batch_limit: u32,

    pub max_freq: u64,

    pub graphics_preemption_mode_flags: u32,
    pub compute_preemption_mode_flags: u32,
    pub default_graphics_preempt_mode: u32,
    pub default_compute_preempt_mode: u32,

    pub local_video_memory_size: u64,

    pub pci_vendor_id: u16,
    pub pci_device_id: u16,
    pub pci_subsystem_vendor_id: u16,
    pub pci_subsystem_device_id: u16,
    pub pci_class: u16,
    pub pci_revision: u8,
    pub vbios_oem_version: u8,
    pub vbios_version: u32,

    pub reg_ops_limit: u32,
    pub reserved1: u32,

    pub event_ioctl_nr_last: i16,
    pub pad: u16,

    pub max_css_buffer_size: u32,

    pub ctxsw_ioctl_nr_last: i16,
    pub prof_ioctl_nr_last: i16,
    pub nvs_ioctl_nr_last: i16,
    pub reserved2: [u8; 2],

    pub max_ctxsw_ring_buffer_size: u32,
    pub reserved3: u32,

    pub per_device_identifier: u64,

    pub num_ppc_per_gpc: u32,
    pub max_veid_count_per_tsg: u32,

    pub num_sub_partition_per_fbpa: u32,
    pub gpu_instance_id: u32,

    pub gr_instance_id: u32,
    pub max_gpfifo_entries: u32,

    pub max_dbg_tsg_timeslice: u32,
    pub reserved5: u32,
}

/// R36.5+ characteristics layout (328 bytes): inserts `numa_domain_id` + pad
/// before `l2_cache_size` and appends 8 bytes at the tail.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct NvgpuGpuCharacteristicsR36 {
    pub arch: u32,
    pub impl_: u32,
    pub rev: u32,
    pub num_gpc: u32,

    pub numa_domain_id: i32,
    pub numa_pad: u32,

    pub l2_cache_size: u64,
    pub on_board_video_memory_size: u64,

    pub num_tpc_per_gpc: u32,
    pub bus_type: u32,

    pub big_page_size: u32,
    pub compression_page_size: u32,

    pub pde_coverage_bit_count: u32,
    pub available_big_page_sizes: u32,

    pub flags: u64,

    pub twod_class: u32,
    pub threed_class: u32,
    pub compute_class: u32,
    pub gpfifo_class: u32,
    pub inline_to_memory_class: u32,
    pub dma_copy_class: u32,

    pub gpc_mask: u32,

    pub sm_arch_sm_version: u32,
    pub sm_arch_spa_version: u32,
    pub sm_arch_warp_count: u32,

    pub gpu_ioctl_nr_last: i16,
    pub tsg_ioctl_nr_last: i16,
    pub dbg_gpu_ioctl_nr_last: i16,
    pub ioctl_channel_nr_last: i16,
    pub as_ioctl_nr_last: i16,

    pub gpu_va_bit_count: u8,
    pub reserved: u8,

    pub max_fbps_count: u32,
    pub fbp_en_mask: u32,
    pub emc_en_mask: u32,
    pub max_ltc_per_fbp: u32,
    pub max_lts_per_ltc: u32,
    pub max_tex_per_tpc: u32,
    pub max_gpc_count: u32,
    pub rop_l2_en_mask_deprecated: [u32; 2],

    pub chipname: [u8; 8],

    pub gr_compbit_store_base_hw: u64,
    pub gr_gobs_per_comptagline_per_slice: u32,
    pub num_ltc: u32,
    pub lts_per_ltc: u32,
    pub cbc_cache_line_size: u32,
    pub cbc_comptags_per_line: u32,

    pub map_buffer_batch_limit: u32,

    pub max_freq: u64,

    pub graphics_preemption_mode_flags: u32,
    pub compute_preemption_mode_flags: u32,
    pub default_graphics_preempt_mode: u32,
    pub default_compute_preempt_mode: u32,

    pub local_video_memory_size: u64,

    pub pci_vendor_id: u16,
    pub pci_device_id: u16,
    pub pci_subsystem_vendor_id: u16,
    pub pci_subsystem_device_id: u16,
    pub pci_class: u16,
    pub pci_revision: u8,
    pub vbios_oem_version: u8,
    pub vbios_version: u32,

    pub reg_ops_limit: u32,
    pub reserved1: u32,

    pub event_ioctl_nr_last: i16,
    pub pad: u16,

    pub max_css_buffer_size: u32,

    pub ctxsw_ioctl_nr_last: i16,
    pub prof_ioctl_nr_last: i16,
    pub nvs_ioctl_nr_last: i16,
    pub reserved2: [u8; 2],

    pub max_ctxsw_ring_buffer_size: u32,
    pub reserved3: u32,

    pub per_device_identifier: u64,

    pub num_ppc_per_gpc: u32,
    pub max_veid_count_per_tsg: u32,

    pub num_sub_partition_per_fbpa: u32,
    pub gpu_instance_id: u32,

    pub gr_instance_id: u32,
    pub max_gpfifo_entries: u32,

    pub max_dbg_tsg_timeslice: u32,
    pub reserved5: u32,

    pub tail_ext: [u32; 2],
}

impl Default for NvgpuGpuCharacteristicsR36 {
    fn default() -> Self {
        // SAFETY: Zero-initialized POD C struct.
        unsafe { core::mem::zeroed() }
    }
}

/// Normalized characteristics extracted from either R35 (312 B) or R36+ (328 B).
#[derive(Clone, Copy, Debug)]
pub struct GpuCharsSummary {
    pub kernel_struct_bytes: u64,
    pub arch: u32,
    pub impl_: u32,
    pub rev: u32,
    pub num_gpc: u32,
    pub num_tpc_per_gpc: u32,
    pub flags: u64,
    pub twod_class: u32,
    pub threed_class: u32,
    pub compute_class: u32,
    pub gpfifo_class: u32,
    pub inline_to_memory_class: u32,
    pub dma_copy_class: u32,
    pub gpc_mask: u32,
    pub gpu_va_bit_count: u8,
    pub chipname: [u8; 8],
}

impl Default for NvgpuGpuCharacteristics {
    fn default() -> Self {
        // SAFETY: Zero-initialized POD C struct.
        unsafe { core::mem::zeroed() }
    }
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct NvgpuGpuGetCharacteristics {
    pub buf_size: u64,
    pub buf_addr: u64,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct NvgpuGpuAllocAsArgs {
    pub big_page_size: u32,
    pub as_fd: i32,
    pub flags: u32,
    pub reserved: u32,
    pub va_range_start: u64,
    pub va_range_end: u64,
    pub va_range_split: u64,
    pub padding: [u32; 6],
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct NvgpuGpuOpenTsgArgsR35 {
    pub tsg_fd: u32,
    pub reserved: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct NvgpuGpuOpenTsgArgs {
    pub tsg_fd: u32,
    pub flags: u32,
    pub source_device_instance_id: u64,
    pub share_token: u64,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct NvgpuGpuOpenChannelArgs {
    pub runlist_id_or_fd: i32,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct NvgpuAsBindChannelArgs {
    pub channel_fd: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct NvgpuAsAllocSpaceArgs {
    pub pages: u64,
    pub page_size: u32,
    pub flags: u32,
    pub offset_or_align: u64,
    pub padding: [u32; 2],
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct NvgpuAsFreeSpaceArgs {
    pub offset: u64,
    pub pages: u64,
    pub page_size: u32,
    pub padding: [u32; 3],
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct NvgpuAsMapBufferExArgs {
    pub flags: u32,
    pub compr_kind: i16,
    pub incompr_kind: i16,
    pub dmabuf_fd: u32,
    pub page_size: u32,
    pub buffer_offset: u64,
    pub mapping_size: u64,
    pub offset: u64,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct NvgpuAsUnmapBufferArgs {
    pub offset: u64,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct NvgpuTsgBindChannelExArgs {
    pub channel_fd: i32,
    pub subcontext_id: u32,
    pub reserved: [u8; 16],
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct NvgpuAllocObjCtxArgs {
    pub class_num: u32,
    pub flags: u32,
    pub obj_id: u64,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct NvgpuChannelWdtArgs {
    pub wdt_status: u32,
    pub timeout_ms: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct NvgpuSetErrorNotifierArgs {
    pub offset: u64,
    pub size: u64,
    pub mem: u32,
    pub padding: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct NvgpuChannelSetupBindArgsR35 {
    pub num_gpfifo_entries: u32,
    pub num_inflight_jobs: u32,
    pub flags: u32,
    pub userd_dmabuf_fd: i32,
    pub gpfifo_dmabuf_fd: i32,
    pub work_submit_token: u32,
    pub userd_dmabuf_offset: u64,
    pub gpfifo_dmabuf_offset: u64,
    pub reserved: [u32; 9],
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct NvgpuChannelSetupBindArgs {
    pub num_gpfifo_entries: u32,
    pub num_inflight_jobs: u32,
    pub flags: u32,
    pub userd_dmabuf_fd: i32,
    pub gpfifo_dmabuf_fd: i32,
    pub work_submit_token: u32,
    pub userd_dmabuf_offset: u64,
    pub gpfifo_dmabuf_offset: u64,
    pub gpfifo_gpu_va: u64,
    pub userd_gpu_va: u64,
    pub usermode_mmio_gpu_va: u64,
    pub reserved: [u32; 9],
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct NvgpuFence {
    pub id: u32,
    pub value: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct NvgpuSubmitGpfifoArgs {
    pub gpfifo: u64,
    pub num_entries: u32,
    pub flags: u32,
    pub fence_out: NvgpuFence,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct NvmapCreateHandle {
    pub size_or_fd: u32,
    pub handle: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct NvmapAllocHandleR35 {
    pub handle: u32,
    pub heap_mask: u32,
    pub flags: u32,
    pub align: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct NvmapAllocHandleR36 {
    pub handle: u32,
    pub heap_mask: u32,
    pub flags: u32,
    pub align: u32,
    pub numa_nid: i32,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct NvmapAllocHandleR39 {
    pub handle: u32,
    pub heap_mask: u32,
    pub flags: u32,
    pub align: u32,
    pub numa_nid: i32,
    pub pad: u32,
    pub va: u64,
}

// ioctl request numbers
pub const NVGPU_GPU_IOCTL_GET_CHARACTERISTICS: c_ulong =
    ioc(IOC_RW, b'G', 5, size_of::<NvgpuGpuGetCharacteristics>());
pub const NVGPU_GPU_IOCTL_ALLOC_AS: c_ulong =
    ioc(IOC_RW, b'G', 8, size_of::<NvgpuGpuAllocAsArgs>());
pub const NVGPU_GPU_IOCTL_OPEN_TSG_R35: c_ulong =
    ioc(IOC_RW, b'G', 9, size_of::<NvgpuGpuOpenTsgArgsR35>());
pub const NVGPU_GPU_IOCTL_OPEN_TSG: c_ulong =
    ioc(IOC_RW, b'G', 9, size_of::<NvgpuGpuOpenTsgArgs>());
pub const NVGPU_GPU_IOCTL_OPEN_CHANNEL: c_ulong =
    ioc(IOC_RW, b'G', 11, size_of::<NvgpuGpuOpenChannelArgs>());

pub const NVGPU_AS_IOCTL_BIND_CHANNEL: c_ulong =
    ioc(IOC_RW, b'A', 1, size_of::<NvgpuAsBindChannelArgs>());
pub const NVGPU_AS_IOCTL_FREE_SPACE: c_ulong =
    ioc(IOC_RW, b'A', 3, size_of::<NvgpuAsFreeSpaceArgs>());
pub const NVGPU_AS_IOCTL_UNMAP_BUFFER: c_ulong =
    ioc(IOC_RW, b'A', 5, size_of::<NvgpuAsUnmapBufferArgs>());
pub const NVGPU_AS_IOCTL_ALLOC_SPACE: c_ulong =
    ioc(IOC_RW, b'A', 6, size_of::<NvgpuAsAllocSpaceArgs>());
pub const NVGPU_AS_IOCTL_MAP_BUFFER_EX: c_ulong =
    ioc(IOC_RW, b'A', 7, size_of::<NvgpuAsMapBufferExArgs>());

pub const NVGPU_TSG_IOCTL_BIND_CHANNEL_EX: c_ulong =
    ioc(IOC_RW, b'T', 11, size_of::<NvgpuTsgBindChannelExArgs>());

pub const NVGPU_IOCTL_CHANNEL_SUBMIT_GPFIFO: c_ulong =
    ioc(IOC_RW, b'H', 107, size_of::<NvgpuSubmitGpfifoArgs>());
pub const NVGPU_IOCTL_CHANNEL_ALLOC_OBJ_CTX: c_ulong =
    ioc(IOC_RW, b'H', 108, size_of::<NvgpuAllocObjCtxArgs>());
pub const NVGPU_IOCTL_CHANNEL_SET_ERROR_NOTIFIER: c_ulong =
    ioc(IOC_RW, b'H', 111, size_of::<NvgpuSetErrorNotifierArgs>());
pub const NVGPU_IOCTL_CHANNEL_WDT: c_ulong =
    ioc(IOC_WRITE, b'H', 119, size_of::<NvgpuChannelWdtArgs>());
pub const NVGPU_IOCTL_CHANNEL_SETUP_BIND_R35: c_ulong =
    ioc(IOC_RW, b'H', 128, size_of::<NvgpuChannelSetupBindArgsR35>());
pub const NVGPU_IOCTL_CHANNEL_SETUP_BIND: c_ulong =
    ioc(IOC_RW, b'H', 128, size_of::<NvgpuChannelSetupBindArgs>());

pub const NVMAP_IOC_CREATE: c_ulong = ioc(IOC_RW, b'N', 0, size_of::<NvmapCreateHandle>());
pub const NVMAP_IOC_ALLOC_R35: c_ulong = ioc(IOC_WRITE, b'N', 3, size_of::<NvmapAllocHandleR35>());
pub const NVMAP_IOC_ALLOC_R36: c_ulong = ioc(IOC_WRITE, b'N', 3, size_of::<NvmapAllocHandleR36>());
pub const NVMAP_IOC_ALLOC_R39: c_ulong = ioc(IOC_WRITE, b'N', 3, size_of::<NvmapAllocHandleR39>());
pub const NVMAP_IOC_FREE: c_ulong = ioc(IOC_NONE, b'N', 4, 0);
pub const NVMAP_IOC_GET_FD: c_ulong = ioc(IOC_RW, b'N', 15, size_of::<NvmapCreateHandle>());

// Compile-time ABI assertions matching abi-check.c
const _: () = {
    assert!(size_of::<NvgpuGpuCharacteristics>() == 312);
    assert!(size_of::<NvgpuGpuCharacteristicsR36>() == 328);
    assert!(size_of::<NvgpuGpuGetCharacteristics>() == 16);
    assert!(size_of::<NvgpuGpuAllocAsArgs>() == 64);
    assert!(size_of::<NvgpuGpuOpenTsgArgsR35>() == 8);
    assert!(size_of::<NvgpuGpuOpenTsgArgs>() == 24);
    assert!(size_of::<NvgpuAsFreeSpaceArgs>() == 32);
    assert!(size_of::<NvgpuAsAllocSpaceArgs>() == 32);
    assert!(size_of::<NvgpuAsMapBufferExArgs>() == 40);
    assert!(size_of::<NvgpuChannelSetupBindArgsR35>() == 80);
    assert!(size_of::<NvgpuChannelSetupBindArgs>() == 104);
    assert!(size_of::<NvgpuSubmitGpfifoArgs>() == 24);
    assert!(size_of::<NvmapAllocHandleR35>() == 16);
    assert!(size_of::<NvmapAllocHandleR36>() == 20);
    assert!(size_of::<NvmapAllocHandleR39>() == 32);

    assert!(NVMAP_IOC_CREATE == 0xc008_4e00);
    assert!(NVMAP_IOC_ALLOC_R35 == 0x4010_4e03);
    assert!(NVMAP_IOC_ALLOC_R36 == 0x4014_4e03);
    assert!(NVMAP_IOC_ALLOC_R39 == 0x4020_4e03);
    assert!(NVMAP_IOC_FREE == 0x0000_4e04);
    assert!(NVMAP_IOC_GET_FD == 0xc008_4e0f);
    assert!(NVGPU_GPU_IOCTL_GET_CHARACTERISTICS == 0xc010_4705);
    assert!(NVGPU_GPU_IOCTL_ALLOC_AS == 0xc040_4708);
    assert!(NVGPU_GPU_IOCTL_OPEN_TSG_R35 == 0xc008_4709);
    assert!(NVGPU_GPU_IOCTL_OPEN_TSG == 0xc018_4709);
    assert!(NVGPU_GPU_IOCTL_OPEN_CHANNEL == 0xc004_470b);
    assert!(NVGPU_AS_IOCTL_BIND_CHANNEL == 0xc004_4101);
    assert!(NVGPU_AS_IOCTL_FREE_SPACE == 0xc020_4103);
    assert!(NVGPU_AS_IOCTL_UNMAP_BUFFER == 0xc008_4105);
    assert!(NVGPU_AS_IOCTL_ALLOC_SPACE == 0xc020_4106);
    assert!(NVGPU_AS_IOCTL_MAP_BUFFER_EX == 0xc028_4107);
    assert!(NVGPU_TSG_IOCTL_BIND_CHANNEL_EX == 0xc018_540b);
    assert!(NVGPU_IOCTL_CHANNEL_SUBMIT_GPFIFO == 0xc018_486b);
    assert!(NVGPU_IOCTL_CHANNEL_ALLOC_OBJ_CTX == 0xc010_486c);
    assert!(NVGPU_IOCTL_CHANNEL_SET_ERROR_NOTIFIER == 0xc018_486f);
    assert!(NVGPU_IOCTL_CHANNEL_WDT == 0x4008_4877);
    assert!(NVGPU_IOCTL_CHANNEL_SETUP_BIND_R35 == 0xc050_4880);
    assert!(NVGPU_IOCTL_CHANNEL_SETUP_BIND == 0xc068_4880);
};

// Minimal libc bindings so the crate stays pure Rust with zero crates.io dependencies.
pub const O_RDWR: c_int = 2;
pub const O_CLOEXEC: c_int = 0o2000000;
pub const O_SYNC: c_int = 0o4010000;

pub const PROT_NONE: c_int = 0;
pub const PROT_READ: c_int = 1;
pub const PROT_WRITE: c_int = 2;
pub const MAP_SHARED: c_int = 1;
pub const MAP_PRIVATE: c_int = 2;
pub const MAP_FIXED: c_int = 0x10;
pub const MAP_ANONYMOUS: c_int = 0x20;
pub const MAP_FAILED: *mut c_void = !0usize as *mut c_void;

pub const EINTR: c_int = 4;
pub const EAGAIN: c_int = 11;
pub const ENOTTY: c_int = 25;

extern "C" {
    pub fn open(pathname: *const core::ffi::c_char, flags: c_int, ...) -> c_int;
    pub fn close(fd: c_int) -> c_int;
    pub fn ioctl(fd: c_int, request: c_ulong, ...) -> c_int;
    pub fn mmap(
        addr: *mut c_void,
        length: usize,
        prot: c_int,
        flags: c_int,
        fd: c_int,
        offset: i64,
    ) -> *mut c_void;
    pub fn munmap(addr: *mut c_void, length: usize) -> c_int;
    fn __errno_location() -> *mut c_int;
}

#[inline]
pub fn last_errno() -> c_int {
    // SAFETY: Standard glibc thread-local errno pointer.
    unsafe { *__errno_location() }
}

pub fn xioctl<T>(fd: c_int, req: c_ulong, arg: &mut T) -> Result<(), c_int> {
    loop {
        // SAFETY: Caller provides matching ioctl struct for `req`.
        let rc = unsafe { ioctl(fd, req, arg as *mut T) };
        if rc == 0 {
            return Ok(());
        }
        let err = last_errno();
        if err != EINTR && err != EAGAIN {
            return Err(err);
        }
    }
}

pub fn xioctl_val(fd: c_int, req: c_ulong, val: c_ulong) -> Result<(), c_int> {
    loop {
        // SAFETY: `val` is passed by value for _IO ioctls such as NVMAP_IOC_FREE.
        let rc = unsafe { ioctl(fd, req, val) };
        if rc == 0 {
            return Ok(());
        }
        let err = last_errno();
        if err != EINTR && err != EAGAIN {
            return Err(err);
        }
    }
}
