//! Parameterized NVIDIA Volta Compute QMD 2.2 (`NVC3C0_QMDV02_02`) and
//! compute pushbuffer encoder, matching `nv_rs_core::compute::gv100` and
//! `clc3c0qmd.h`.

use core::num::NonZeroU32;
use core::ptr::write_volatile;
use std::sync::OnceLock;
use nv_rs_core::channels::{method_header, EncodeError, MethodMode};

use crate::nvgpu_abi::{
    NVC3B5_LAUNCH_DMA, NVC3B5_LAUNCH_DMA_DATA_TRANSFER_TYPE_NON_PIPELINED,
    NVC3B5_LAUNCH_DMA_DST_MEMORY_LAYOUT_PITCH, NVC3B5_LAUNCH_DMA_FLUSH_ENABLE_TRUE,
    NVC3B5_LAUNCH_DMA_SEMAPHORE_TYPE_RELEASE_ONE_WORD, NVC3B5_LAUNCH_DMA_SRC_MEMORY_LAYOUT_PITCH,
    NVC3B5_OFFSET_IN_UPPER, NVC3B5_SET_OBJECT, NVC3B5_SET_SEMAPHORE_A, NVC3C0_SEND_PCAS_A,
    NVC3C0_SEND_SIGNALING_PCAS_B, NVC3C0_SET_OBJECT, NVC3C0_SET_SHADER_LOCAL_MEMORY_A,
    NVC3C0_SET_SHADER_LOCAL_MEMORY_NON_THROTTLED_A, NVC3C0_SET_SHADER_LOCAL_MEMORY_WINDOW_A,
    NVC3C0_SET_SHADER_SHARED_MEMORY_WINDOW_A, NVC3C0_SET_SKEDCHECK, NVC3C0_WAIT_FOR_IDLE,
    VOLTA_COMPUTE_A, VOLTA_DMA_COPY_A,
};

pub const QMD_WORDS: usize = 64;
pub const PUSH_WORDS: usize = 12;
pub const CHANNEL_INIT_WORDS: usize = 19;
pub const FAST_LAUNCH_WORDS: usize = 6;

#[derive(Clone, Copy, Debug)]
pub struct Qmd22Params {
    pub grid: [u32; 3],
    pub block: [u16; 3],
    pub register_count: u16,
    pub shared_mem_bytes: u32,
    pub barrier_count: u8,
    pub cb0_bytes: u32,
    pub code_va: u64,
    pub const0_va: u64,
    pub completion_va: u64,
    pub payload: NonZeroU32,
}

#[inline]
fn set_field(words: &mut [u32; QMD_WORDS], low: u16, width: u8, value: u32) {
    let index = usize::from(low / 32);
    let shift = u32::from(low % 32);
    let mask = if width == 32 {
        u32::MAX
    } else {
        (1u32 << u32::from(width)) - 1
    };
    debug_assert!(shift + u32::from(width) <= 32 && (value & !mask) == 0);
    words[index] = (words[index] & !(mask << shift)) | (value << shift);
}

#[inline]
fn sm_config_shared_mem_code(kb: u32) -> u32 {
    // Volta SM shared memory sizes: 8K->3, 16K->5, 32K->9, 64K->17, 96K->25.
    (kb / 4) + 1
}

#[inline]
fn l1_membar_enabled() -> bool {
    static L1_MEMBAR: OnceLock<bool> = OnceLock::new();
    *L1_MEMBAR.get_or_init(|| std::env::var("NVDRIVER_L1_MEMBAR").ok().as_deref() != Some("0"))
}

fn pick_smem_config(
    shared_mem_bytes: u32,
    block_threads: u32,
    register_count: u16,
) -> (u32, u32, u32) {
    if shared_mem_bytes == 0 {
        return (
            sm_config_shared_mem_code(8),
            sm_config_shared_mem_code(96),
            sm_config_shared_mem_code(8),
        );
    }
    let min_kb = [8u32, 16, 32, 64, 96]
        .into_iter()
        .find(|&cap| cap * 1024 >= shared_mem_bytes)
        .unwrap_or(96);
    let warps_per_cta = block_threads.div_ceil(32).max(1);
    let ctas_by_warps = (64 / warps_per_cta).clamp(1, 32);
    let regs_per_warp = (u32::from(register_count).max(1) * 32).next_multiple_of(256);
    let warps_per_sm_regs = 65536 / regs_per_warp;
    let ctas_by_regs = (warps_per_sm_regs / warps_per_cta).clamp(1, 32);
    let max_ctas = ctas_by_warps.min(ctas_by_regs);
    let desired_bytes = shared_mem_bytes.saturating_mul(max_ctas).min(96 * 1024);
    let target_kb = [8u32, 16, 32, 64, 96]
        .into_iter()
        .find(|&cap| cap * 1024 >= desired_bytes)
        .unwrap_or(96)
        .max(min_kb);
    (
        sm_config_shared_mem_code(min_kb),
        sm_config_shared_mem_code(96),
        sm_config_shared_mem_code(target_kb),
    )
}

pub fn encode_qmd_22(p: &Qmd22Params) -> Result<[u32; QMD_WORDS], String> {
    if p.grid[0] == 0 || p.grid[1] == 0 || p.grid[2] == 0 {
        return Err("QMD grid dimensions must be non-zero".to_string());
    }
    if p.block[0] == 0 || p.block[1] == 0 || p.block[2] == 0 {
        return Err("QMD block dimensions must be non-zero".to_string());
    }
    if p.grid[1] > u16::MAX as u32 || p.grid[2] > u16::MAX as u32 {
        return Err("QMD grid_y / grid_z exceed u16".to_string());
    }
    if p.code_va == 0 || p.code_va >= (1u64 << 49) || (p.code_va & 0xff) != 0 {
        return Err(format!("invalid code_va 0x{:x}", p.code_va));
    }
    if p.const0_va == 0 || p.const0_va >= (1u64 << 49) || (p.const0_va & 0xff) != 0 {
        return Err(format!("invalid const0_va 0x{:x}", p.const0_va));
    }
    if p.completion_va == 0 || p.completion_va >= (1u64 << 40) || (p.completion_va & 0x3) != 0 {
        return Err(format!("invalid completion_va 0x{:x}", p.completion_va));
    }
    if p.shared_mem_bytes > 96 * 1024 {
        return Err(format!(
            "shared_mem_bytes {} exceeds 96 KiB Volta SM limit",
            p.shared_mem_bytes
        ));
    }
    let cb0_aligned = p.cb0_bytes.next_multiple_of(16);
    if cb0_aligned == 0 || (cb0_aligned >> 4) >= (1 << 13) {
        return Err(format!("invalid cb0_bytes {}", p.cb0_bytes));
    }
    if p.register_count > 255 {
        return Err(format!("register_count {} > 255", p.register_count));
    }
    if p.barrier_count > 31 {
        return Err(format!("barrier_count {} > 31", p.barrier_count));
    }

    let mut words = [0u32; QMD_WORDS];

    // SM_GLOBAL_CACHING_ENABLE (134), SEMAPHORE_RELEASE_ENABLE0 (138),
    // INVALIDATE_* caches (186..=191), RELEASE_MEMBAR_TYPE_FE_SYSMEMBAR (366),
    // API_VISIBLE_CALL_LIMIT_NO_CHECK (378)
    for bit in [134u16, 138, 186, 187, 188, 189, 190, 191, 366, 378] {
        set_field(&mut words, bit, 1, 1);
    }
    set_field(&mut words, 368, 2, 1); // CWD_MEMBAR_TYPE = L1_SYSMEMBAR

    // Grid dimensions
    set_field(&mut words, 384, 32, p.grid[0]);
    set_field(&mut words, 416, 16, p.grid[1]);
    set_field(&mut words, 448, 16, p.grid[2]);

    // Shared memory size (bytes aligned to 256) and SM shared mem partition config
    let smem_aligned = p.shared_mem_bytes.next_multiple_of(256);
    let block_threads =
        u32::from(p.block[0]) * u32::from(p.block[1]) * u32::from(p.block[2]);
    let (min_smem, max_smem, target_smem) =
        pick_smem_config(smem_aligned, block_threads, p.register_count);
    set_field(&mut words, 544, 18, smem_aligned);
    set_field(&mut words, 562, 7, min_smem);
    set_field(&mut words, 569, 7, max_smem);
    set_field(&mut words, 657, 7, target_smem);

    // QMD version 2.2
    set_field(&mut words, 576, 4, 2);
    set_field(&mut words, 580, 4, 2);

    // Block (CTA) dimensions
    set_field(&mut words, 592, 16, u32::from(p.block[0]));
    set_field(&mut words, 608, 16, u32::from(p.block[1]));
    set_field(&mut words, 624, 16, u32::from(p.block[2]));

    // CB0 valid + register count
    set_field(&mut words, 640, 1, 1);
    set_field(&mut words, 648, 9, u32::from(p.register_count.max(1)));

    // Release0 one-word completion semaphore
    set_field(&mut words, 736, 32, p.completion_va as u32);
    set_field(&mut words, 768, 8, (p.completion_va >> 32) as u32);
    set_field(&mut words, 799, 1, 1); // ONE_WORD
    set_field(&mut words, 800, 32, p.payload.get());

    // Barrier count
    set_field(&mut words, 955, 5, u32::from(p.barrier_count));

    // CB0 base VA + invalidate + shifted size
    set_field(&mut words, 1024, 32, p.const0_va as u32);
    set_field(&mut words, 1056, 17, (p.const0_va >> 32) as u32);
    set_field(&mut words, 1074, 1, 1);
    set_field(&mut words, 1075, 13, cb0_aligned >> 4);

    // Program VA
    set_field(&mut words, 1536, 32, p.code_va as u32);
    set_field(&mut words, 1568, 17, (p.code_va >> 32) as u32);

    Ok(words)
}

pub fn write_compute_pushbuffer(
    words: &mut [u32; PUSH_WORDS],
    qmd_va: u64,
    subchannel: u8,
) -> Result<(), EncodeError> {
    let object = method_header(MethodMode::Increment, NVC3C0_SET_OBJECT, subchannel, 1)?;
    let shared = method_header(
        MethodMode::Increment,
        NVC3C0_SET_SHADER_SHARED_MEMORY_WINDOW_A,
        subchannel,
        2,
    )?;
    let local = method_header(
        MethodMode::Increment,
        NVC3C0_SET_SHADER_LOCAL_MEMORY_WINDOW_A,
        subchannel,
        2,
    )?;
    let qmd = method_header(MethodMode::Increment, NVC3C0_SEND_PCAS_A, subchannel, 1)?;
    let signal = method_header(
        MethodMode::Increment,
        NVC3C0_SEND_SIGNALING_PCAS_B,
        subchannel,
        1,
    )?;

    words[0] = object;
    words[1] = VOLTA_COMPUTE_A;
    words[2] = shared;
    words[3] = 0;
    words[4] = 0xfe00_0000;
    words[5] = local;
    words[6] = 0;
    words[7] = 0xff00_0000;
    words[8] = qmd;
    words[9] = (qmd_va >> 8) as u32;
    words[10] = signal;
    words[11] = 3; // invalidate + schedule
    Ok(())
}

#[derive(Clone, Copy, Debug)]
pub struct ExtraConstBuf {
    pub index: u8,
    pub va: u64,
    pub size_bytes: u32,
}

#[derive(Clone, Copy, Debug)]
pub struct Qmd22ExtParams {
    pub grid: [u32; 3],
    pub block: [u16; 3],
    pub register_count: u16,
    pub shared_mem_bytes: u32,
    pub local_mem_bytes: u32,
    pub crs_stack_bytes: u32,
    pub barrier_count: u8,
    pub cb0_va: u64,
    pub cb0_bytes: u32,
    pub code_va: u64,
    pub extra_cbs: [Option<ExtraConstBuf>; 4],
    pub completion: Option<(u64, NonZeroU32)>,
}

pub fn encode_qmd_22_ext(p: &Qmd22ExtParams) -> Result<[u32; QMD_WORDS], String> {
    if p.grid[0] == 0 || p.grid[1] == 0 || p.grid[2] == 0 {
        return Err("QMD grid dimensions must be non-zero".to_string());
    }
    if p.block[0] == 0 || p.block[1] == 0 || p.block[2] == 0 {
        return Err("QMD block dimensions must be non-zero".to_string());
    }
    if p.grid[1] > u16::MAX as u32 || p.grid[2] > u16::MAX as u32 {
        return Err("QMD grid_y / grid_z exceed u16".to_string());
    }
    if p.code_va == 0 || p.code_va >= (1u64 << 49) || (p.code_va & 0xff) != 0 {
        return Err(format!("invalid code_va 0x{:x}", p.code_va));
    }
    if p.cb0_va == 0 || p.cb0_va >= (1u64 << 49) || (p.cb0_va & 0xff) != 0 {
        return Err(format!("invalid cb0_va 0x{:x}", p.cb0_va));
    }
    if p.shared_mem_bytes > 96 * 1024 {
        return Err(format!(
            "shared_mem_bytes {} exceeds 96 KiB Volta SM limit",
            p.shared_mem_bytes
        ));
    }
    let cb0_aligned = p.cb0_bytes.next_multiple_of(16);
    if cb0_aligned == 0 || (cb0_aligned >> 4) >= (1 << 13) {
        return Err(format!("invalid cb0_bytes {}", p.cb0_bytes));
    }
    if p.register_count > 255 {
        return Err(format!("register_count {} > 255", p.register_count));
    }

    let mut words = [0u32; QMD_WORDS];

    // SM_GLOBAL_CACHING_ENABLE (134), INVALIDATE_SHADER_CONSTANT_CACHE (189),
    // API_VISIBLE_CALL_LIMIT_NO_CHECK (378)
    for bit in [134u16, 189, 378] {
        set_field(&mut words, bit, 1, 1);
    }
    let cwd_membar = if p.completion.is_none() && l1_membar_enabled() {
        2 // L1_MEMBAR
    } else {
        1 // L1_SYSMEMBAR
    };
    set_field(&mut words, 368, 2, cwd_membar);

    // Grid dimensions
    set_field(&mut words, 384, 32, p.grid[0]);
    set_field(&mut words, 416, 16, p.grid[1]);
    set_field(&mut words, 448, 16, p.grid[2]);

    // Shared memory size (bytes aligned to 256) and SM shared mem partition config
    let smem_aligned = p.shared_mem_bytes.next_multiple_of(256);
    let block_threads =
        u32::from(p.block[0]) * u32::from(p.block[1]) * u32::from(p.block[2]);
    let (min_smem, max_smem, target_smem) =
        pick_smem_config(smem_aligned, block_threads, p.register_count);
    set_field(&mut words, 544, 18, smem_aligned);
    set_field(&mut words, 562, 7, min_smem);
    set_field(&mut words, 569, 7, max_smem);
    set_field(&mut words, 657, 7, target_smem);

    // QMD version 2.2
    set_field(&mut words, 576, 4, 2);
    set_field(&mut words, 580, 4, 2);

    // Block (CTA) dimensions
    set_field(&mut words, 592, 16, u32::from(p.block[0]));
    set_field(&mut words, 608, 16, u32::from(p.block[1]));
    set_field(&mut words, 624, 16, u32::from(p.block[2]));

    // CB0 valid + register count
    set_field(&mut words, 640, 1, 1);
    set_field(&mut words, 648, 9, u32::from(p.register_count.max(1)));

    // Optional completion semaphore
    if let Some((comp_va, payload)) = p.completion {
        if comp_va == 0 || comp_va >= (1u64 << 40) || (comp_va & 0x3) != 0 {
            return Err(format!("invalid completion_va 0x{comp_va:x}"));
        }
        set_field(&mut words, 138, 1, 1); // SEMAPHORE_RELEASE_ENABLE0
        set_field(&mut words, 366, 1, 1); // RELEASE_MEMBAR_TYPE_FE_SYSMEMBAR
        set_field(&mut words, 736, 32, comp_va as u32);
        set_field(&mut words, 768, 8, (comp_va >> 32) as u32);
        set_field(&mut words, 799, 1, 1); // ONE_WORD
        set_field(&mut words, 800, 32, payload.get());
    }

    // Local memory (stack) & barrier count: NVCC starts R1 at 0xfffdc0 = 0x100_0000 - 0x240
    // so HIGH_SIZE must cover (local_mem_bytes + 0x240) rounded up.
    if p.local_mem_bytes > 0 {
        let slm = (p.local_mem_bytes + 0x240).next_multiple_of(256);
        set_field(&mut words, 960, 24, slm); // SHADER_LOCAL_MEMORY_HIGH_SIZE
    }
    set_field(&mut words, 955, 5, u32::from(p.barrier_count.min(31)));
    if p.crs_stack_bytes > 0 {
        set_field(&mut words, 992, 24, p.crs_stack_bytes.next_multiple_of(16));
    }

    // CB0 base VA + invalidate + shifted size
    set_field(&mut words, 1024, 32, p.cb0_va as u32);
    set_field(&mut words, 1056, 17, (p.cb0_va >> 32) as u32);
    set_field(&mut words, 1074, 1, 1);
    set_field(&mut words, 1075, 13, cb0_aligned >> 4);

    // Extra constant buffers (CB1..CB7, e.g. CB2 kernel const2, CB3/CB4 module consts)
    for cb in p.extra_cbs.iter().flatten() {
        let idx = usize::from(cb.index);
        if !(1..=7).contains(&idx) {
            return Err(format!("invalid constant buffer index {idx}"));
        }
        if cb.va == 0 || cb.va >= (1u64 << 49) || (cb.va & 0xff) != 0 {
            return Err(format!("invalid CB{idx} va 0x{:x}", cb.va));
        }
        let sz_aligned = cb.size_bytes.next_multiple_of(16).max(16);
        let shift4 = sz_aligned >> 4;
        if shift4 >= (1 << 13) {
            return Err(format!("CB{idx} size {} exceeds QMD limit", cb.size_bytes));
        }
        set_field(&mut words, 640 + idx as u16, 1, 1);
        set_field(&mut words, (1024 + idx * 64) as u16, 32, cb.va as u32);
        set_field(&mut words, (1056 + idx * 64) as u16, 17, (cb.va >> 32) as u32);
        set_field(&mut words, (1074 + idx * 64) as u16, 1, 1);
        set_field(&mut words, (1075 + idx * 64) as u16, 13, shift4);
    }

    // Program VA
    set_field(&mut words, 1536, 32, p.code_va as u32);
    set_field(&mut words, 1568, 17, (p.code_va >> 32) as u32);

    Ok(words)
}

/// One-time compute channel setup pushbuffer: binds `VOLTA_COMPUTE_A` on subchannel 1,
/// sets shared/local memory windows, and binds the backing local-memory scratch buffer.
pub fn write_channel_init_pushbuffer(
    words: &mut [u32; CHANNEL_INIT_WORDS],
    shared_window: u64,
    local_window: u64,
    lmem_va: u64,
    lmem_per_tpc: u64,
    max_sm_count: u32,
) -> Result<(), EncodeError> {
    words[0] = method_header(MethodMode::Increment, NVC3C0_SET_OBJECT, 1, 1)?;
    words[1] = VOLTA_COMPUTE_A;
    words[2] = method_header(
        MethodMode::Increment,
        NVC3C0_SET_SHADER_SHARED_MEMORY_WINDOW_A,
        1,
        2,
    )?;
    words[3] = (shared_window >> 32) as u32;
    words[4] = shared_window as u32;
    words[5] = method_header(
        MethodMode::Increment,
        NVC3C0_SET_SHADER_LOCAL_MEMORY_WINDOW_A,
        1,
        2,
    )?;
    words[6] = (local_window >> 32) as u32;
    words[7] = local_window as u32;
    words[8] = method_header(MethodMode::Increment, NVC3C0_SET_SHADER_LOCAL_MEMORY_A, 1, 2)?;
    words[9] = (lmem_va >> 32) as u32;
    words[10] = lmem_va as u32;
    words[11] = method_header(
        MethodMode::Increment,
        NVC3C0_SET_SHADER_LOCAL_MEMORY_NON_THROTTLED_A,
        1,
        3,
    )?;
    words[12] = (lmem_per_tpc >> 32) as u32;
    words[13] = lmem_per_tpc as u32;
    words[14] = max_sm_count;
    words[15] = method_header(MethodMode::Increment, NVC3C0_SET_SKEDCHECK, 1, 1)?;
    words[16] = 1;
    words[17] = method_header(MethodMode::Increment, NVC3C0_WAIT_FOR_IDLE, 1, 1)?;
    words[18] = 0;
    Ok(())
}

/// Bind `VOLTA_DMA_COPY_A` (`0xc3b5`) once onto `subch` during channel setup.
pub fn write_ce_init_pushbuffer(words: &mut [u32; 2], subch: u8) -> Result<(), EncodeError> {
    words[0] = method_header(MethodMode::Increment, NVC3B5_SET_OBJECT, subch, 1)?;
    words[1] = VOLTA_DMA_COPY_A;
    Ok(())
}

/// Encode an in-place QMD 2.2 completion patch (`comp_va`, `payload`) using precomputed
/// QMD words `[4]` and `[11]` (no uncached WC reads).
///
/// # Safety
/// `qmd_cpu` must point to 64 contiguous writable `u32` QMD words.
#[inline]
pub unsafe fn patch_qmd_completion(
    qmd_cpu: *mut u32,
    w4_base: u32,
    w11_base: u32,
    comp_va: u64,
    payload: NonZeroU32,
) {
    let w4 = w4_base | (1u32 << 10); // bit 138: SEMAPHORE_RELEASE_ENABLE0
    let w11 = (w11_base & !(0x3u32 << 16)) | (1u32 << 16) | (1u32 << 14); // L1_SYSMEMBAR + FE_SYSMEMBAR
    let w23 = comp_va as u32;
    let w24 = (((comp_va >> 32) as u32) & 0xff) | (1u32 << 31); // ONE_WORD
    write_volatile(qmd_cpu.add(4), w4);
    write_volatile(qmd_cpu.add(11), w11);
    write_volatile(qmd_cpu.add(23), w23);
    write_volatile(qmd_cpu.add(24), w24);
    write_volatile(qmd_cpu.add(25), payload.get());
}

/// Update only the 32-bit release semaphore payload on an already-completion-armed QMD.
///
/// # Safety
/// `qmd_cpu` must point to 64 contiguous writable `u32` QMD words.
#[inline]
pub unsafe fn patch_qmd_seq(qmd_cpu: *mut u32, payload: NonZeroU32) {
    write_volatile(qmd_cpu.add(25), payload.get());
}

/// Encode a coherent `VOLTA_DMA_COPY_A` 1D linear pitch copy pushbuffer (assuming
/// `VOLTA_DMA_COPY_A` was already bound on `subch`). Returns words written (11 or 15).
pub fn write_ce_copy_1d(
    words: &mut [u32; 16],
    subch: u8,
    src_va: u64,
    dst_va: u64,
    bytes: u32,
    comp: Option<(u64, u32)>,
) -> Result<usize, EncodeError> {
    write_ce_copy_2d_raw(
        words,
        subch,
        src_va,
        bytes,
        dst_va,
        bytes,
        bytes,
        1,
        comp,
    )
}

/// Encode a coherent `VOLTA_DMA_COPY_A` 2D pitch copy pushbuffer (assuming
/// `VOLTA_DMA_COPY_A` was already bound on `subch`). Returns words written (11 or 15).
#[allow(clippy::too_many_arguments)]
pub fn write_ce_copy_2d(
    words: &mut [u32; 16],
    subch: u8,
    src_va: u64,
    src_pitch: u32,
    dst_va: u64,
    dst_pitch: u32,
    width: u32,
    height: u32,
    comp: Option<(u64, u32)>,
) -> Result<usize, EncodeError> {
    write_ce_copy_2d_raw(
        words,
        subch,
        src_va,
        src_pitch,
        dst_va,
        dst_pitch,
        width,
        height,
        comp,
    )
}

#[allow(clippy::too_many_arguments)]
#[inline]
fn write_ce_copy_2d_raw(
    words: &mut [u32; 16],
    subch: u8,
    src_va: u64,
    src_pitch: u32,
    dst_va: u64,
    dst_pitch: u32,
    width: u32,
    height: u32,
    comp: Option<(u64, u32)>,
) -> Result<usize, EncodeError> {
    let mut n = 0usize;
    let mut launch_flags = NVC3B5_LAUNCH_DMA_DATA_TRANSFER_TYPE_NON_PIPELINED
        | NVC3B5_LAUNCH_DMA_FLUSH_ENABLE_TRUE
        | NVC3B5_LAUNCH_DMA_SRC_MEMORY_LAYOUT_PITCH
        | NVC3B5_LAUNCH_DMA_DST_MEMORY_LAYOUT_PITCH;
    if let Some((comp_va, payload)) = comp {
        words[n] = method_header(MethodMode::Increment, NVC3B5_SET_SEMAPHORE_A, subch, 3)?;
        words[n + 1] = (comp_va >> 32) as u32;
        words[n + 2] = comp_va as u32;
        words[n + 3] = payload;
        n += 4;
        launch_flags |= NVC3B5_LAUNCH_DMA_SEMAPHORE_TYPE_RELEASE_ONE_WORD;
    }
    words[n] = method_header(MethodMode::Increment, NVC3B5_OFFSET_IN_UPPER, subch, 8)?;
    words[n + 1] = (src_va >> 32) as u32;
    words[n + 2] = src_va as u32;
    words[n + 3] = (dst_va >> 32) as u32;
    words[n + 4] = dst_va as u32;
    words[n + 5] = src_pitch;
    words[n + 6] = dst_pitch;
    words[n + 7] = width;
    words[n + 8] = height;
    n += 9;
    words[n] = method_header(MethodMode::Increment, NVC3B5_LAUNCH_DMA, subch, 1)?;
    words[n + 1] = launch_flags;
    n += 2;
    Ok(n)
}

/// Compact per-launch pushbuffer assuming `SET_OBJECT` and memory windows were
/// initialized once via `write_channel_init_pushbuffer`. Appends `WAIT_FOR_IDLE`
/// so consecutive stream kernels cannot overlap unsafely.
#[inline]
pub fn write_fast_launch_pushbuffer(
    words: &mut [u32; FAST_LAUNCH_WORDS],
    qmd_va: u64,
    subchannel: u8,
) -> Result<(), EncodeError> {
    words[0] = method_header(MethodMode::Increment, NVC3C0_SEND_PCAS_A, subchannel, 1)?;
    words[1] = (qmd_va >> 8) as u32;
    words[2] = method_header(
        MethodMode::Increment,
        NVC3C0_SEND_SIGNALING_PCAS_B,
        subchannel,
        1,
    )?;
    words[3] = 3; // invalidate + schedule
    words[4] = method_header(MethodMode::Increment, NVC3C0_WAIT_FOR_IDLE, subchannel, 1)?;
    words[5] = 0;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use nv_rs_core::compute::gv100;

    #[test]
    fn qmd_22_matches_gv100_baseline() {
        let bindings = gv100::Bindings {
            code: 0x1_0010_0000,
            constants: 0x1_0010_1000,
            output: 0x1_0010_2000,
            qmd: 0x1_0010_3000,
            completion: 0x1_0010_4000,
        };
        let validated = bindings.validate().unwrap();
        let payload = NonZeroU32::new(0x1111_0001).unwrap();

        let mut expected = [0u32; 64];
        gv100::write_qmd(&mut expected, validated, payload);

        let actual = encode_qmd_22(&Qmd22Params {
            grid: [1, 1, 1],
            block: [64, 1, 1],
            register_count: 8,
            shared_mem_bytes: 0,
            barrier_count: 0,
            cb0_bytes: (gv100::CONSTANT_WORDS * 4) as u32,
            code_va: bindings.code,
            const0_va: bindings.constants,
            completion_va: bindings.completion,
            payload,
        })
        .unwrap();

        assert_eq!(actual, expected);
    }

    #[test]
    fn qmd_22_ext_sets_local_mem_barriers_and_extra_cbs() {
        let qmd = encode_qmd_22_ext(&Qmd22ExtParams {
            grid: [2, 1, 1],
            block: [128, 1, 1],
            register_count: 64,
            shared_mem_bytes: 16384,
            local_mem_bytes: 736,
            crs_stack_bytes: 64,
            barrier_count: 2,
            cb0_va: 0x1_0020_0000,
            cb0_bytes: 0x180,
            code_va: 0x1_0010_0000,
            extra_cbs: [
                Some(ExtraConstBuf {
                    index: 2,
                    va: 0x1_0030_0000,
                    size_bytes: 0x80,
                }),
                Some(ExtraConstBuf {
                    index: 4,
                    va: 0x1_0040_0000,
                    size_bytes: 0x10,
                }),
                None,
                None,
            ],
            completion: Some((0x1_0050_0000, NonZeroU32::new(7).unwrap())),
        })
        .unwrap();

        // CONSTANT_BUFFER_VALID(0), (2), (4) = bits 640, 642, 644 -> word 20 bits 0, 2, 4
        assert_eq!(qmd[20] & 0x15, 0x15);
        // BARRIER_COUNT = 2 at bits 959:955 -> word 29 bits 31:27
        assert_eq!((qmd[29] >> 27) & 0x1f, 2);
        // SHADER_LOCAL_MEMORY_HIGH_SIZE = (736 + 0x240) rounded to 256 -> 1536
        assert_eq!(qmd[30] & 0x00ff_ffff, 1536);
        // CB2 lower addr at word 32 + 2*2 = 36
        assert_eq!(qmd[36], 0x0030_0000);
        // CB4 lower addr at word 32 + 4*2 = 40
        assert_eq!(qmd[40], 0x0040_0000);
    }

    #[test]
    fn patch_qmd_completion_matches_full_encode() {
        let mut p = Qmd22ExtParams {
            grid: [4, 2, 1],
            block: [256, 1, 1],
            register_count: 48,
            shared_mem_bytes: 8192,
            local_mem_bytes: 0,
            crs_stack_bytes: 0,
            barrier_count: 1,
            cb0_va: 0x1_0020_0000,
            cb0_bytes: 0x100,
            code_va: 0x1_0010_0000,
            extra_cbs: [None; 4],
            completion: None,
        };
        let mut patched = encode_qmd_22_ext(&p).unwrap();
        let comp_va = 0x1_0050_0000u64;
        let payload = NonZeroU32::new(0x1234_5678).unwrap();
        unsafe {
            patch_qmd_completion(patched.as_mut_ptr(), patched[4], patched[11], comp_va, payload);
        }
        p.completion = Some((comp_va, payload));
        let expected = encode_qmd_22_ext(&p).unwrap();
        assert_eq!(patched, expected);
    }

    #[test]
    fn smem_config_maximizes_volta_occupancy() {
        assert_eq!(pick_smem_config(8192, 256, 32), (3, 25, 17));
        assert_eq!(pick_smem_config(0, 256, 32), (3, 25, 3));
    }

    #[test]
    fn channel_init_sets_skedcheck() {
        let mut words = [0u32; CHANNEL_INIT_WORDS];
        write_channel_init_pushbuffer(&mut words, 0x1_0000_0000, 0x2_0000_0000, 0x3_0000_0000, 4096, 8)
            .unwrap();
        assert_eq!(
            words[15],
            method_header(MethodMode::Increment, NVC3C0_SET_SKEDCHECK, 1, 1).unwrap()
        );
        assert_eq!(words[16], 1);
        assert_eq!(
            words[17],
            method_header(MethodMode::Increment, NVC3C0_WAIT_FOR_IDLE, 1, 1).unwrap()
        );
        assert_eq!(words[18], 0);
    }
}
