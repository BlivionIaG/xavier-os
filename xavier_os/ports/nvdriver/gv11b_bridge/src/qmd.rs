//! Parameterized NVIDIA Volta Compute QMD 2.2 (`NVC3C0_QMDV02_02`) and
//! compute pushbuffer encoder, matching `nv_rs_core::compute::gv100` and
//! `clc3c0qmd.h`.

use core::num::NonZeroU32;
use nv_rs_core::channels::{method_header, EncodeError, MethodMode};

use crate::nvgpu_abi::{
    NVC3C0_SEND_PCAS_A, NVC3C0_SEND_SIGNALING_PCAS_B, NVC3C0_SET_OBJECT,
    NVC3C0_SET_SHADER_LOCAL_MEMORY_WINDOW_A, NVC3C0_SET_SHADER_SHARED_MEMORY_WINDOW_A,
    VOLTA_COMPUTE_A,
};

pub const QMD_WORDS: usize = 64;
pub const PUSH_WORDS: usize = 12;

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

fn pick_smem_config(shared_mem_bytes: u32) -> (u32, u32, u32) {
    let needed_kb = shared_mem_bytes.div_ceil(1024);
    let min_kb = [8u32, 16, 32, 64, 96]
        .into_iter()
        .find(|&cap| cap >= needed_kb)
        .unwrap_or(96);
    let min_code = sm_config_shared_mem_code(min_kb);
    let max_code = sm_config_shared_mem_code(96);
    (min_code, max_code, min_code)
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
    let (min_smem, max_smem, target_smem) = pick_smem_config(smem_aligned);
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
}
