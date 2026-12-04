//! Single-page DMA control slot packing and batched/single cubin submission for `gv11b_bridge`.

use core::num::NonZeroU32;
use std::time::{Duration, Instant};

use nv_rs_core::channels::{GpEntry, HostFormat};

use crate::cubin::{pack_cb0, CubinKernel};
use crate::gpu_ctx::{self, cpu_dsb_sy, GpuSession};
use crate::qmd::{encode_qmd_22, write_compute_pushbuffer, Qmd22Params, PUSH_WORDS};

// Single 4 KiB write-combined control page layout:
// - QMDs must be 256-byte aligned (512 B reserved per slot).
// - Pushbuffers must be 4-byte aligned (64 B reserved per slot).
// - Completion semaphores must be 16-byte aligned (16 B per slot).
const CTRL_PAGE_BYTES: usize = 4096;
const CTRL_END_OFF: usize = 0x2a0;

#[derive(Clone, Copy)]
struct ControlSlot {
    qmd_off: usize,
    push_off: usize,
    comp_off: usize,
}

const SLOT_MID: ControlSlot = ControlSlot {
    qmd_off: 0x000,
    push_off: 0x200,
    comp_off: 0x280,
};

const SLOT_LAST: ControlSlot = ControlSlot {
    qmd_off: 0x100,
    push_off: 0x240,
    comp_off: 0x290,
};

const _: () = {
    assert!(SLOT_MID.qmd_off.is_multiple_of(256));
    assert!(SLOT_LAST.qmd_off.is_multiple_of(256));
    assert!(SLOT_MID.push_off.is_multiple_of(64));
    assert!(SLOT_LAST.push_off.is_multiple_of(64));
    assert!(SLOT_MID.comp_off.is_multiple_of(16));
    assert!(SLOT_LAST.comp_off.is_multiple_of(16));
    assert!(SLOT_MID.qmd_off + 256 <= SLOT_LAST.qmd_off);
    assert!(SLOT_LAST.qmd_off + 256 <= SLOT_MID.push_off);
    assert!(SLOT_MID.push_off + PUSH_WORDS * 4 <= SLOT_LAST.push_off);
    assert!(SLOT_LAST.push_off + PUSH_WORDS * 4 <= SLOT_MID.comp_off);
    assert!(SLOT_MID.comp_off + 16 <= SLOT_LAST.comp_off);
    assert!(SLOT_LAST.comp_off + 16 <= CTRL_END_OFF);
    assert!(CTRL_END_OFF <= CTRL_PAGE_BYTES);
};

pub(crate) struct CubinLaunch {
    pub(crate) path: String,
    pub(crate) kernel: Option<String>,
    pub(crate) grid: Option<[u32; 3]>,
    pub(crate) block: Option<[u16; 3]>,
}

struct LaunchConfig<'a> {
    kernel: &'a CubinKernel,
    grid: [u32; 3],
    block: [u16; 3],
    cb0_bytes: u32,
    code_va: u64,
    const0_va: u64,
}

fn stage_control_slot(
    sess: &mut GpuSession,
    idx_ctrl: usize,
    slot: ControlSlot,
    cfg: &LaunchConfig<'_>,
    payload: NonZeroU32,
) -> Result<GpEntry, String> {
    let ctrl_va = sess.bufs[idx_ctrl].gpu_va.unwrap();
    let barrier_count = if cfg.kernel.shared_mem_bytes > 0 || cfg.kernel.uses_wmma {
        1
    } else {
        0
    };
    let qmd_words = encode_qmd_22(&Qmd22Params {
        grid: cfg.grid,
        block: cfg.block,
        register_count: cfg.kernel.register_count,
        shared_mem_bytes: cfg.kernel.shared_mem_bytes,
        barrier_count,
        cb0_bytes: cfg.cb0_bytes,
        code_va: cfg.code_va,
        const0_va: cfg.const0_va,
        completion_va: ctrl_va + slot.comp_off as u64,
        payload,
    })?;
    sess.bufs[idx_ctrl].write_u32_words(slot.qmd_off, &qmd_words);

    let mut push_words = [0u32; PUSH_WORDS];
    write_compute_pushbuffer(&mut push_words, ctrl_va + slot.qmd_off as u64, 1).map_err(|e| {
        format!(
            "write_compute_pushbuffer(off=0x{:x}) failed: {e:?}",
            slot.qmd_off
        )
    })?;
    sess.bufs[idx_ctrl].write_u32_words(slot.push_off, &push_words);

    GpEntry::encode(
        HostFormat::Turing,
        ctrl_va + slot.push_off as u64,
        (PUSH_WORDS * 4) as u32,
        false,
    )
    .map_err(|e| format!("GpEntry::encode(off=0x{:x}) failed: {e:?}", slot.push_off))
}

pub(crate) struct LaunchDims {
    pub(crate) grid: [u32; 3],
    pub(crate) block: [u16; 3],
}

pub(crate) fn dispatch_cubin_kernel(
    sess: &mut GpuSession,
    ch: &mut gpu_ctx::GpuChannel,
    kernel: &CubinKernel,
    grid: [u32; 3],
    block: [u16; 3],
    args: &[&[u8]],
    payload: NonZeroU32,
) -> Result<(), String> {
    let _ = dispatch_cubin_batched(
        sess,
        ch,
        kernel,
        LaunchDims { grid, block },
        args,
        1,
        payload,
    )?;
    Ok(())
}

/// Dispatch `iters` back-to-back launches of `kernel` using shared code/const
/// buffers and a single 4 KiB DMA control page + ring batch submit.
pub(crate) fn dispatch_cubin_batched(
    sess: &mut GpuSession,
    ch: &mut gpu_ctx::GpuChannel,
    kernel: &CubinKernel,
    dims: LaunchDims,
    args: &[&[u8]],
    iters: usize,
    final_payload: NonZeroU32,
) -> Result<Duration, String> {
    let n_iters = iters.max(1);
    let cb0_bytes = pack_cb0(kernel, dims.grid, dims.block, args)?;
    let idx_code = sess.alloc_mapped(kernel.code.len().next_multiple_of(256))?;
    let idx_const = sess.alloc_mapped(cb0_bytes.len())?;
    let idx_ctrl = sess.alloc_mapped(CTRL_PAGE_BYTES)?;

    sess.bufs[idx_code].write_bytes(0, &kernel.code);
    sess.bufs[idx_const].write_bytes(0, &cb0_bytes);
    sess.bufs[idx_ctrl].write_u32(SLOT_MID.comp_off, 0);
    sess.bufs[idx_ctrl].write_u32(SLOT_LAST.comp_off, 0);

    let cfg = LaunchConfig {
        kernel,
        grid: dims.grid,
        block: dims.block,
        cb0_bytes: cb0_bytes.len() as u32,
        code_va: sess.bufs[idx_code].gpu_va.unwrap(),
        const0_va: sess.bufs[idx_const].gpu_va.unwrap(),
    };

    let gp_last = stage_control_slot(sess, idx_ctrl, SLOT_LAST, &cfg, final_payload)?;

    let entries = if n_iters == 1 {
        vec![gp_last]
    } else {
        let gp_mid =
            stage_control_slot(sess, idx_ctrl, SLOT_MID, &cfg, NonZeroU32::new(1).unwrap())?;
        let mut v = Vec::with_capacity(n_iters);
        v.resize(n_iters - 1, gp_mid);
        v.push(gp_last);
        v
    };
    cpu_dsb_sy();

    let timeout = if n_iters > 1 {
        Duration::from_secs(10)
    } else {
        Duration::from_secs(2)
    };
    let label = if n_iters > 1 {
        format!("cubin kernel '{}' batch={n_iters}", kernel.name)
    } else {
        format!("cubin kernel '{}'", kernel.name)
    };

    let t0 = Instant::now();
    ch.submit_many(sess, &entries)?;
    ch.wait_completion(
        sess,
        idx_ctrl,
        SLOT_LAST.comp_off,
        final_payload.get(),
        timeout,
        &label,
    )?;
    Ok(t0.elapsed())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn slots_have_distinct_control_offsets() {
        let slots = core::hint::black_box([SLOT_MID, SLOT_LAST]);
        assert_ne!(slots[0].qmd_off, slots[1].qmd_off);
        assert_ne!(slots[0].push_off, slots[1].push_off);
        assert_ne!(slots[0].comp_off, slots[1].comp_off);
        assert!(slots[1].comp_off + 16 <= CTRL_END_OFF);
    }
}
