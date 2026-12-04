//! High-level SM_72 cubin, GEMM, SwiGLU MLP, and Causal Self-Attention pipelines for `gv11b_bridge`.

use core::num::NonZeroU32;
use std::fs;
use std::time::Instant;

use crate::cubin::parse_cubin;
use crate::dispatch::{dispatch_cubin_batched, dispatch_cubin_kernel, CubinLaunch, LaunchDims};
use crate::gpu_ctx::{cpu_dsb_sy, GpuSession, SubmitMode};
use crate::nvgpu_abi::*;
use crate::util::{check_cma_drift, count_open_fds, f16_to_f32, f32_to_f16, read_cma_free_kb};

const NAN_POISON_U32: u32 = 0x7fc0_0000;

pub(crate) fn run_gate5_cubin(
    chars: &GpuCharsSummary,
    mode: SubmitMode,
    launch: &CubinLaunch,
) -> Result<(), String> {
    let elf_bytes =
        fs::read(&launch.path).map_err(|e| format!("read cubin '{}': {e}", launch.path))?;
    let kernel = parse_cubin(&elf_bytes, launch.kernel.as_deref())?;
    println!(
        "GATE 5: loaded cubin '{}' kernel='{}' sm_{} code={}B regs={} smem={}B params={} (wmma={})",
        launch.path,
        kernel.name,
        kernel.sm_arch,
        kernel.code.len(),
        kernel.register_count,
        kernel.shared_mem_bytes,
        kernel.params.len(),
        kernel.uses_wmma
    );
    if kernel.sm_arch != 72 {
        return Err(format!("cubin sm_arch={} (expected sm_72)", kernel.sm_arch));
    }

    let mut sess = GpuSession::new(chars)?;
    let mut ch = sess.open_channel(chars, mode, 1024, false)?;
    let _ = ch.alloc_obj_ctx(VOLTA_COMPUTE_A)?;

    let kname_lower = kernel.name.to_ascii_lowercase();
    let param_sizes: Vec<u16> = kernel.params.iter().map(|p| p.size).collect();

    if kname_lower.contains("axpy") || param_sizes == [4, 8, 8, 4] {
        let grid = launch.grid.unwrap_or([64, 1, 1]);
        let block = launch.block.unwrap_or([256, 1, 1]);
        let n_elems = (grid[0] as usize)
            * (grid[1] as usize)
            * (grid[2] as usize)
            * usize::from(block[0])
            * usize::from(block[1])
            * usize::from(block[2]);
        let buf_bytes = n_elems * 4;
        let idx_x = sess.alloc_mapped(buf_bytes)?;
        let idx_y = sess.alloc_mapped(buf_bytes)?;

        let a: f32 = 2.25;
        let mut x_bits = Vec::with_capacity(n_elems);
        let mut y_bits = Vec::with_capacity(n_elems);
        let mut expected = Vec::with_capacity(n_elems);
        for i in 0..n_elems {
            let x_val = ((i % 97) as f32) * 0.125 + 1.0;
            let y_val = ((i % 53) as f32) * 0.25 - 2.0;
            x_bits.push(x_val.to_bits());
            y_bits.push(y_val.to_bits());
            expected.push(a * x_val + y_val);
        }
        sess.bufs[idx_x].write_u32_words(0, &x_bits);
        sess.bufs[idx_y].write_u32_words(0, &y_bits);
        cpu_dsb_sy();

        let a_bytes = a.to_bits().to_le_bytes();
        let x_va_bytes = sess.bufs[idx_x].gpu_va.unwrap().to_le_bytes();
        let y_va_bytes = sess.bufs[idx_y].gpu_va.unwrap().to_le_bytes();
        let n_bytes = (n_elems as i32).to_le_bytes();

        dispatch_cubin_kernel(
            &mut sess,
            &mut ch,
            &kernel,
            grid,
            block,
            &[&a_bytes, &x_va_bytes, &y_va_bytes, &n_bytes],
            NonZeroU32::new(0x5000_0001).unwrap(),
        )?;

        let mut mismatches = 0usize;
        for (i, &exp) in expected.iter().enumerate() {
            let got = sess.bufs[idx_y].read_f32(i * 4);
            if (got - exp).abs() > 1e-6 {
                if mismatches == 0 {
                    eprintln!("        AXPY mismatch at [{i}]: got {got}, expected {exp}");
                }
                mismatches += 1;
            }
        }
        if mismatches != 0 {
            return Err(format!(
                "AXPY cubin verification failed: {mismatches}/{n_elems} mismatches"
            ));
        }
        println!(
            "PASS  nvdriver-gv11b-runner cubin execution PASS ({}: {}x{}={} FP32 elements, 0/{} mismatches, zero libcuda)",
            kernel.name, grid[0], block[0], n_elems, n_elems
        );
    } else if kname_lower.contains("wmma_gemm") || param_sizes == [8, 8, 8, 4] {
        let is_128_2048 = kname_lower.contains("128x128_2048");
        let is_opt_1024 = !is_128_2048 && kname_lower.contains("opt_1024");
        let is_smem_1024 = !is_128_2048 && !is_opt_1024 && kname_lower.contains("smem_1024");
        let is_smem_512 = !is_128_2048
            && !is_opt_1024
            && (kname_lower.contains("smem_512")
                || (!is_smem_1024 && kname_lower.contains("smem")));
        let is_smem = is_smem_1024 || is_smem_512;
        let n_dim: usize = if is_128_2048 {
            2048
        } else if is_opt_1024 || is_smem_1024 {
            1024
        } else if is_smem_512 {
            512
        } else {
            256
        };
        let grid = launch.grid.unwrap_or(if is_128_2048 {
            [(n_dim / 128) as u32, (n_dim / 128) as u32, 1]
        } else if is_opt_1024 {
            [(n_dim / 64) as u32, (n_dim / 64) as u32, 1]
        } else if is_smem {
            [(n_dim / 32) as u32, (n_dim / 32) as u32, 1]
        } else {
            [(n_dim / 16) as u32, (n_dim / 16) as u32, 1]
        });
        let block = launch.block.unwrap_or(if is_128_2048 {
            [256, 1, 1]
        } else if is_opt_1024 || is_smem {
            [128, 1, 1]
        } else {
            [32, 1, 1]
        });
        let timed_iters: usize = if is_128_2048 {
            10
        } else if is_opt_1024 {
            20
        } else if is_smem {
            5
        } else {
            1
        };
        let label = if is_128_2048 {
            "Double-buffered 8-warp 128x128 CTA 2048x2048x2048 (batched)"
        } else if is_opt_1024 {
            "Double-buffered 4-WMMA/warp 64x64 CTA 1024x1024x1024 (batched)"
        } else if is_smem_1024 {
            "Bank-free SMEM HMMA FP16 Tensor Core 1024x1024x1024"
        } else if is_smem_512 {
            "SMEM-tiled HMMA FP16 Tensor Core 512x512x512"
        } else {
            "HMMA FP16 Tensor Core 256x256x256"
        };

        let n_elems = n_dim * n_dim;
        let idx_a = sess.alloc_mapped(n_elems * 2)?;
        let idx_b = sess.alloc_mapped(n_elems * 2)?;
        let idx_c = sess.alloc_mapped(n_elems * 4)?;

        let mut a_f16 = Vec::with_capacity(n_elems);
        let mut b_f16 = Vec::with_capacity(n_elems);
        let mut a_f32 = Vec::with_capacity(n_elems);
        let mut b_f32 = Vec::with_capacity(n_elems);
        for r in 0..n_dim {
            for k in 0..n_dim {
                // Exact binary fractions [-1.5..+1.5] so FP16->FP32 accumulation stays exact over K<=2048.
                let raw = ((((r * 3 + k * 5) % 7) as f32) - 3.0) * 0.5;
                let h = f32_to_f16(raw);
                a_f16.push(h);
                a_f32.push(f16_to_f32(h));
            }
        }
        for k in 0..n_dim {
            for c in 0..n_dim {
                let raw = ((((k * 7 + c * 3) % 5) as f32) - 2.0) * 0.25;
                let h = f32_to_f16(raw);
                b_f16.push(h);
                b_f32.push(f16_to_f32(h));
            }
        }
        sess.bufs[idx_a].write_u16_slice(0, &a_f16);
        sess.bufs[idx_b].write_u16_slice(0, &b_f16);
        sess.bufs[idx_c].fill_u32(0, n_elems, NAN_POISON_U32);
        cpu_dsb_sy();

        let a_va_bytes = sess.bufs[idx_a].gpu_va.unwrap().to_le_bytes();
        let b_va_bytes = sess.bufs[idx_b].gpu_va.unwrap().to_le_bytes();
        let c_va_bytes = sess.bufs[idx_c].gpu_va.unwrap().to_le_bytes();
        let n_bytes = (n_dim as i32).to_le_bytes();
        let args_slice: [&[u8]; 4] = [&a_va_bytes, &b_va_bytes, &c_va_bytes, &n_bytes];

        // Warmup + single-dispatch correctness pass on NaN-poisoned output buffer.
        dispatch_cubin_kernel(
            &mut sess,
            &mut ch,
            &kernel,
            grid,
            block,
            &args_slice,
            NonZeroU32::new(0x5000_0010).unwrap(),
        )?;

        let mut max_abs_diff = 0.0f32;
        let verify_step = if n_dim >= 2048 { 17usize } else { 1usize };
        let mut verified_elems = 0usize;
        for r in (0..n_dim).step_by(verify_step) {
            for c in (0..n_dim).step_by(verify_step) {
                let mut acc = 0.0f32;
                for k in 0..n_dim {
                    acc += a_f32[r * n_dim + k] * b_f32[k * n_dim + c];
                }
                let got = sess.bufs[idx_c].read_f32((r * n_dim + c) * 4);
                let diff = (got - acc).abs();
                if diff.is_nan() || diff > max_abs_diff {
                    max_abs_diff = diff;
                }
                verified_elems += 1;
            }
        }
        if max_abs_diff.is_nan() || max_abs_diff >= 1e-2 {
            return Err(format!(
                "WMMA {n_dim}x{n_dim}x{n_dim} HMMA GEMM verification failed: max_abs_diff={max_abs_diff} (expected < 1e-2)"
            ));
        }

        // Timed execution: batched back-to-back submission avoids CPU fill stalls between launches.
        let total_dur = dispatch_cubin_batched(
            &mut sess,
            &mut ch,
            &kernel,
            LaunchDims { grid, block },
            &args_slice,
            timed_iters,
            NonZeroU32::new(0x5000_0099).unwrap(),
        )?;
        let elapsed_s = total_dur.as_secs_f64() / (timed_iters as f64);
        let flops = 2.0 * (n_dim as f64) * (n_dim as f64) * (n_dim as f64);
        let tflops = flops / elapsed_s / 1e12;
        println!(
            "PASS  nvdriver-gv11b-runner cubin execution PASS ({}: {label}, max_abs_diff={:.6} across {}/{} elements, avg {:.1} us, {:.3} TFLOPS, zero libcuda)",
            kernel.name,
            max_abs_diff,
            verified_elems,
            n_elems,
            elapsed_s * 1e6,
            tflops
        );
    } else if kname_lower.contains("wmma") || kernel.uses_wmma || param_sizes == [8, 8, 8] {
        let grid = launch.grid.unwrap_or([1, 1, 1]);
        let block = launch.block.unwrap_or([32, 1, 1]);
        const M: usize = 16;
        const N: usize = 16;
        const K: usize = 16;

        let idx_a = sess.alloc_mapped(M * K * 2)?;
        let idx_b = sess.alloc_mapped(K * N * 2)?;
        let idx_c = sess.alloc_mapped(M * N * 4)?;

        let mut a_f16 = [0u16; M * K];
        let mut b_f16 = [0u16; K * N];
        let mut a_f32 = [0.0f32; M * K];
        let mut b_f32 = [0.0f32; K * N];
        for r in 0..M {
            for k in 0..K {
                let raw = (((r * 7 + k * 3) % 13) as f32) * 0.125 - 0.5;
                let h = f32_to_f16(raw);
                a_f16[r * K + k] = h;
                a_f32[r * K + k] = f16_to_f32(h);
            }
        }
        for k in 0..K {
            for c in 0..N {
                let raw = (((k * 5 + c * 11) % 15) as f32) * 0.125 - 0.75;
                let h = f32_to_f16(raw);
                b_f16[k * N + c] = h;
                b_f32[k * N + c] = f16_to_f32(h);
            }
        }
        sess.bufs[idx_a].write_u16_slice(0, &a_f16);
        sess.bufs[idx_b].write_u16_slice(0, &b_f16);
        sess.bufs[idx_c].fill_u32(0, M * N, NAN_POISON_U32);
        cpu_dsb_sy();

        let a_va_bytes = sess.bufs[idx_a].gpu_va.unwrap().to_le_bytes();
        let b_va_bytes = sess.bufs[idx_b].gpu_va.unwrap().to_le_bytes();
        let c_va_bytes = sess.bufs[idx_c].gpu_va.unwrap().to_le_bytes();

        dispatch_cubin_kernel(
            &mut sess,
            &mut ch,
            &kernel,
            grid,
            block,
            &[&a_va_bytes, &b_va_bytes, &c_va_bytes],
            NonZeroU32::new(0x5000_0002).unwrap(),
        )?;

        let mut max_abs_diff = 0.0f32;
        for r in 0..M {
            for c in 0..N {
                let mut acc = 0.0f32;
                for k in 0..K {
                    acc += a_f32[r * K + k] * b_f32[k * N + c];
                }
                let got = sess.bufs[idx_c].read_f32((r * N + c) * 4);
                let diff = (got - acc).abs();
                if diff.is_nan() || diff > max_abs_diff {
                    max_abs_diff = diff;
                }
            }
        }
        if max_abs_diff.is_nan() || max_abs_diff >= 1e-2 {
            return Err(format!(
                "WMMA 16x16x16 HMMA verification failed: max_abs_diff={max_abs_diff} (expected < 1e-2)"
            ));
        }
        println!(
            "PASS  nvdriver-gv11b-runner cubin execution PASS ({}: HMMA FP16 Tensor Core 16x16x16, max_abs_diff={:.6} < 1e-2 across 256 elements, zero libcuda)",
            kernel.name, max_abs_diff
        );
    } else if param_sizes == [8] {
        let grid = launch.grid.unwrap_or([1, 1, 1]);
        let block = launch.block.unwrap_or([32, 1, 1]);
        let idx_out = sess.alloc_mapped(4096)?;
        let out_va_bytes = sess.bufs[idx_out].gpu_va.unwrap().to_le_bytes();
        dispatch_cubin_kernel(
            &mut sess,
            &mut ch,
            &kernel,
            grid,
            block,
            &[&out_va_bytes],
            NonZeroU32::new(0x5000_0003).unwrap(),
        )?;
        println!(
            "PASS  nvdriver-gv11b-runner cubin execution PASS ({}: generic 1-ptr dispatch, out[0]=0x{:08x}, zero libcuda)",
            kernel.name,
            sess.bufs[idx_out].read_u32(0)
        );
    } else {
        return Err(format!(
            "unsupported cubin signature for '{}' (param sizes {:?}); supported: axpy (4,8,8,4), wmma (8,8,8), or 1-ptr (8)",
            kernel.name, param_sizes
        ));
    }

    Ok(())
}

pub(crate) fn run_swiglu_pipeline(
    chars: &GpuCharsSummary,
    mode: SubmitMode,
    gemm_path: &str,
    swiglu_path: &str,
) -> Result<(), String> {
    const N_DIM: usize = 256;
    const N_ELEMS: usize = N_DIM * N_DIM;

    let gemm_elf = fs::read(gemm_path).map_err(|e| format!("read cubin '{gemm_path}': {e}"))?;
    let swiglu_elf =
        fs::read(swiglu_path).map_err(|e| format!("read cubin '{swiglu_path}': {e}"))?;
    let gemm_k = parse_cubin(&gemm_elf, Some("wmma_gemm_256"))?;
    let swiglu_k = parse_cubin(&swiglu_elf, Some("swiglu_f32"))?;
    if gemm_k.sm_arch != 72 || swiglu_k.sm_arch != 72 {
        return Err("SwiGLU pipeline cubins must target sm_72".to_string());
    }

    let fd_before = count_open_fds()?;
    let cma_before = read_cma_free_kb();

    let (max_abs_diff, elapsed_us) = {
        let mut sess = GpuSession::new(chars)?;
        let mut ch = sess.open_channel(chars, mode, 1024, false)?;
        let _ = ch.alloc_obj_ctx(VOLTA_COMPUTE_A)?;

        let idx_x = sess.alloc_mapped(N_ELEMS * 2)?;
        let idx_w_gate = sess.alloc_mapped(N_ELEMS * 2)?;
        let idx_w_up = sess.alloc_mapped(N_ELEMS * 2)?;
        let idx_w_down = sess.alloc_mapped(N_ELEMS * 2)?;
        let idx_h_gate = sess.alloc_mapped(N_ELEMS * 4)?;
        let idx_h_up = sess.alloc_mapped(N_ELEMS * 4)?;
        let idx_h_act = sess.alloc_mapped(N_ELEMS * 2)?;
        let idx_y = sess.alloc_mapped(N_ELEMS * 4)?;

        let mut x_f16 = vec![0u16; N_ELEMS];
        let mut wg_f16 = vec![0u16; N_ELEMS];
        let mut wu_f16 = vec![0u16; N_ELEMS];
        let mut wd_f16 = vec![0u16; N_ELEMS];
        let mut x_host = vec![0.0f64; N_ELEMS];
        let mut wg_host = vec![0.0f64; N_ELEMS];
        let mut wu_host = vec![0.0f64; N_ELEMS];
        let mut wd_host = vec![0.0f64; N_ELEMS];

        for r in 0..N_DIM {
            for c in 0..N_DIM {
                let idx = r * N_DIM + c;
                let vx = f32_to_f16(((((r * 5 + c * 3) % 9) as f32) - 4.0) * 0.0625);
                let vg = f32_to_f16(((((r * 3 + c * 7) % 7) as f32) - 3.0) * 0.0625);
                let vu = f32_to_f16(((((r * 7 + c * 5) % 11) as f32) - 5.0) * 0.0625);
                let vd = f32_to_f16(((((r * 11 + c * 3) % 5) as f32) - 2.0) * 0.0625);

                x_f16[idx] = vx;
                wg_f16[idx] = vg;
                wu_f16[idx] = vu;
                wd_f16[idx] = vd;

                x_host[idx] = f64::from(f16_to_f32(vx));
                wg_host[idx] = f64::from(f16_to_f32(vg));
                wu_host[idx] = f64::from(f16_to_f32(vu));
                wd_host[idx] = f64::from(f16_to_f32(vd));
            }
        }
        sess.bufs[idx_x].write_u16_slice(0, &x_f16);
        sess.bufs[idx_w_gate].write_u16_slice(0, &wg_f16);
        sess.bufs[idx_w_up].write_u16_slice(0, &wu_f16);
        sess.bufs[idx_w_down].write_u16_slice(0, &wd_f16);
        sess.bufs[idx_y].fill_u32(0, N_ELEMS, NAN_POISON_U32);
        cpu_dsb_sy();

        let va_x = sess.bufs[idx_x].gpu_va.unwrap().to_le_bytes();
        let va_wg = sess.bufs[idx_w_gate].gpu_va.unwrap().to_le_bytes();
        let va_wu = sess.bufs[idx_w_up].gpu_va.unwrap().to_le_bytes();
        let va_wd = sess.bufs[idx_w_down].gpu_va.unwrap().to_le_bytes();
        let va_hg = sess.bufs[idx_h_gate].gpu_va.unwrap().to_le_bytes();
        let va_hu = sess.bufs[idx_h_up].gpu_va.unwrap().to_le_bytes();
        let va_ha = sess.bufs[idx_h_act].gpu_va.unwrap().to_le_bytes();
        let va_y = sess.bufs[idx_y].gpu_va.unwrap().to_le_bytes();
        let n_dim_bytes = (N_DIM as i32).to_le_bytes();
        let n_elems_bytes = (N_ELEMS as i32).to_le_bytes();

        let gemm_grid = [(N_DIM / 16) as u32, (N_DIM / 16) as u32, 1];
        let gemm_block = [32, 1, 1];
        let act_grid = [(N_ELEMS / 256) as u32, 1, 1];
        let act_block = [256, 1, 1];

        let t0 = Instant::now();
        // Stage 1: H_gate = X * W_gate
        dispatch_cubin_kernel(
            &mut sess,
            &mut ch,
            &gemm_k,
            gemm_grid,
            gemm_block,
            &[&va_x, &va_wg, &va_hg, &n_dim_bytes],
            NonZeroU32::new(0x5200_0001).unwrap(),
        )?;
        // Stage 2: H_up = X * W_up
        dispatch_cubin_kernel(
            &mut sess,
            &mut ch,
            &gemm_k,
            gemm_grid,
            gemm_block,
            &[&va_x, &va_wu, &va_hu, &n_dim_bytes],
            NonZeroU32::new(0x5200_0002).unwrap(),
        )?;
        // Stage 3: H_act (FP16) = SiLU(H_gate) * H_up
        dispatch_cubin_kernel(
            &mut sess,
            &mut ch,
            &swiglu_k,
            act_grid,
            act_block,
            &[&va_hg, &va_hu, &va_ha, &n_elems_bytes],
            NonZeroU32::new(0x5200_0003).unwrap(),
        )?;
        // Stage 4: Y = H_act * W_down
        dispatch_cubin_kernel(
            &mut sess,
            &mut ch,
            &gemm_k,
            gemm_grid,
            gemm_block,
            &[&va_ha, &va_wd, &va_y, &n_dim_bytes],
            NonZeroU32::new(0x5200_0004).unwrap(),
        )?;
        let elapsed_us = t0.elapsed().as_secs_f64() * 1e6;

        let mut h_act_ref = vec![0.0f64; N_ELEMS];
        for r in 0..N_DIM {
            for c in 0..N_DIM {
                let mut g = 0.0f64;
                let mut u = 0.0f64;
                for k in 0..N_DIM {
                    let xv = x_host[r * N_DIM + k];
                    g += xv * wg_host[k * N_DIM + c];
                    u += xv * wu_host[k * N_DIM + c];
                }
                let silu = g / (1.0 + (-g).exp());
                let q = f16_to_f32(f32_to_f16((silu * u) as f32));
                h_act_ref[r * N_DIM + c] = f64::from(q);
            }
        }

        let mut max_abs_diff = 0.0f64;
        for r in 0..N_DIM {
            for c in 0..N_DIM {
                let mut acc = 0.0f64;
                for k in 0..N_DIM {
                    acc += h_act_ref[r * N_DIM + k] * wd_host[k * N_DIM + c];
                }
                let got = f64::from(sess.bufs[idx_y].read_f32((r * N_DIM + c) * 4));
                let diff = (got - acc).abs();
                if diff.is_nan() || diff > max_abs_diff {
                    max_abs_diff = diff;
                }
            }
        }
        if max_abs_diff.is_nan() || max_abs_diff >= 1e-2 {
            return Err(format!(
                "SwiGLU 4-kernel MLP verification failed: max_abs_diff={max_abs_diff} (expected < 1e-2)"
            ));
        }
        (max_abs_diff, elapsed_us)
    };

    let fd_after = count_open_fds()?;
    let cma_after = read_cma_free_kb();
    if fd_after != fd_before {
        return Err(format!(
            "SwiGLU pipeline FD leak: {fd_before} -> {fd_after}"
        ));
    }
    let cma_str = check_cma_drift(cma_before, cma_after, "SwiGLU pipeline")?;
    println!(
        "PASS  nvdriver-gv11b-runner SwiGLU 4-kernel MLP PASS (256x256 Gate/Up/SiLU/Down chained on 1 GpuChannel via USERMODE_SUBMIT, 65536 elems max_abs_diff={:.6}, total {:.1} us, fd_delta=0, {cma_str}, zero libcuda)",
        max_abs_diff, elapsed_us
    );
    Ok(())
}

pub(crate) fn run_attention_pipeline(
    chars: &GpuCharsSummary,
    mode: SubmitMode,
    cubin_dir: &str,
) -> Result<(), String> {
    const H: usize = 4;
    const S: usize = 128;
    const D: usize = 64;
    const QKV_ELEMS: usize = H * S * D;
    const ATTN_ELEMS: usize = H * S * S;

    let qk_path = format!("{cubin_dir}/attn_qk_scores.cubin");
    let sm_path = format!("{cubin_dir}/attn_causal_softmax.cubin");
    let pv_path = format!("{cubin_dir}/attn_pv_matmul.cubin");
    let qk_elf = fs::read(&qk_path).map_err(|e| format!("read cubin '{qk_path}': {e}"))?;
    let sm_elf = fs::read(&sm_path).map_err(|e| format!("read cubin '{sm_path}': {e}"))?;
    let pv_elf = fs::read(&pv_path).map_err(|e| format!("read cubin '{pv_path}': {e}"))?;
    let qk_k = parse_cubin(&qk_elf, Some("attn_qk_scores"))?;
    let sm_k = parse_cubin(&sm_elf, Some("attn_causal_softmax"))?;
    let pv_k = parse_cubin(&pv_elf, Some("attn_pv_matmul"))?;
    if qk_k.sm_arch != 72 || sm_k.sm_arch != 72 || pv_k.sm_arch != 72 {
        return Err("Attention pipeline cubins must target sm_72".to_string());
    }

    let fd_before = count_open_fds()?;
    let cma_before = read_cma_free_kb();

    let (max_abs_diff, elapsed_us) = {
        let mut sess = GpuSession::new(chars)?;
        let mut ch = sess.open_channel(chars, mode, 1024, false)?;
        let _ = ch.alloc_obj_ctx(VOLTA_COMPUTE_A)?;

        let idx_q = sess.alloc_mapped(QKV_ELEMS * 4)?;
        let idx_k = sess.alloc_mapped(QKV_ELEMS * 4)?;
        let idx_v = sess.alloc_mapped(QKV_ELEMS * 4)?;
        let idx_scores = sess.alloc_mapped(ATTN_ELEMS * 4)?;
        let idx_probs = sess.alloc_mapped(ATTN_ELEMS * 4)?;
        let idx_out = sess.alloc_mapped(QKV_ELEMS * 4)?;

        let mut q_bits = vec![0u32; QKV_ELEMS];
        let mut k_bits = vec![0u32; QKV_ELEMS];
        let mut v_bits = vec![0u32; QKV_ELEMS];
        let mut q_host = vec![0.0f64; QKV_ELEMS];
        let mut k_host = vec![0.0f64; QKV_ELEMS];
        let mut v_host = vec![0.0f64; QKV_ELEMS];
        for h in 0..H {
            for s in 0..S {
                for d in 0..D {
                    let idx = (h * S + s) * D + d;
                    let vq = ((((h * 7 + s * 5 + d * 3) % 13) as f32) - 6.0) * 0.125;
                    let vk = ((((h * 11 + s * 3 + d * 7) % 11) as f32) - 5.0) * 0.125;
                    let vv = ((((h * 5 + s * 11 + d * 13) % 9) as f32) - 4.0) * 0.125;
                    q_bits[idx] = vq.to_bits();
                    k_bits[idx] = vk.to_bits();
                    v_bits[idx] = vv.to_bits();
                    q_host[idx] = f64::from(vq);
                    k_host[idx] = f64::from(vk);
                    v_host[idx] = f64::from(vv);
                }
            }
        }
        sess.bufs[idx_q].write_u32_words(0, &q_bits);
        sess.bufs[idx_k].write_u32_words(0, &k_bits);
        sess.bufs[idx_v].write_u32_words(0, &v_bits);
        sess.bufs[idx_out].fill_u32(0, QKV_ELEMS, NAN_POISON_U32);
        cpu_dsb_sy();

        let va_q = sess.bufs[idx_q].gpu_va.unwrap().to_le_bytes();
        let va_k = sess.bufs[idx_k].gpu_va.unwrap().to_le_bytes();
        let va_v = sess.bufs[idx_v].gpu_va.unwrap().to_le_bytes();
        let va_scores = sess.bufs[idx_scores].gpu_va.unwrap().to_le_bytes();
        let va_probs = sess.bufs[idx_probs].gpu_va.unwrap().to_le_bytes();
        let va_out = sess.bufs[idx_out].gpu_va.unwrap().to_le_bytes();
        let s_bytes = (S as i32).to_le_bytes();
        let d_bytes = (D as i32).to_le_bytes();
        let scale_f32: f32 = 1.0 / (D as f32).sqrt();
        let scale_bytes = scale_f32.to_le_bytes();

        let t0 = Instant::now();
        // Stage 1: Scores = mask(Q * K^T * scale)
        dispatch_cubin_kernel(
            &mut sess,
            &mut ch,
            &qk_k,
            [(S / 16) as u32, (S / 16) as u32, H as u32],
            [16, 16, 1],
            &[&va_q, &va_k, &va_scores, &s_bytes, &d_bytes, &scale_bytes],
            NonZeroU32::new(0x5300_0001).unwrap(),
        )?;
        // Stage 2: Probs = causal_softmax(Scores)
        dispatch_cubin_kernel(
            &mut sess,
            &mut ch,
            &sm_k,
            [S as u32, H as u32, 1],
            [S as u16, 1, 1],
            &[&va_scores, &va_probs, &s_bytes],
            NonZeroU32::new(0x5300_0002).unwrap(),
        )?;
        // Stage 3: Out = Probs * V
        dispatch_cubin_kernel(
            &mut sess,
            &mut ch,
            &pv_k,
            [(D / 16) as u32, (S / 16) as u32, H as u32],
            [16, 16, 1],
            &[&va_probs, &va_v, &va_out, &s_bytes, &d_bytes],
            NonZeroU32::new(0x5300_0003).unwrap(),
        )?;
        let elapsed_us = t0.elapsed().as_secs_f64() * 1e6;

        let scale_f64 = f64::from(scale_f32);
        let mut max_abs_diff = 0.0f64;
        let mut row_scores = vec![0.0f64; S];
        let mut row_probs = vec![0.0f64; S];
        for h in 0..H {
            for i in 0..S {
                let mut row_max = f64::NEG_INFINITY;
                for j in 0..=i {
                    let mut dot = 0.0f64;
                    for d in 0..D {
                        dot += q_host[(h * S + i) * D + d] * k_host[(h * S + j) * D + d];
                    }
                    let s = dot * scale_f64;
                    row_scores[j] = s;
                    if s > row_max {
                        row_max = s;
                    }
                }
                let mut denom = 0.0f64;
                for j in 0..=i {
                    let e = (row_scores[j] - row_max).exp();
                    row_probs[j] = e;
                    denom += e;
                }
                for p in row_probs.iter_mut().take(i + 1) {
                    *p /= denom;
                }
                for d in 0..D {
                    let mut ref_out = 0.0f64;
                    for j in 0..=i {
                        ref_out += row_probs[j] * v_host[(h * S + j) * D + d];
                    }
                    let got = f64::from(sess.bufs[idx_out].read_f32(((h * S + i) * D + d) * 4));
                    let diff = (got - ref_out).abs();
                    if diff.is_nan() || diff > max_abs_diff {
                        max_abs_diff = diff;
                    }
                }
            }
        }
        if max_abs_diff.is_nan() || max_abs_diff >= 1e-2 {
            return Err(format!(
                "Causal Attention 3-kernel verification failed: max_abs_diff={max_abs_diff} (expected < 1e-2)"
            ));
        }
        (max_abs_diff, elapsed_us)
    };

    let fd_after = count_open_fds()?;
    let cma_after = read_cma_free_kb();
    if fd_after != fd_before {
        return Err(format!(
            "Causal Attention pipeline FD leak: {fd_before} -> {fd_after}"
        ));
    }
    let cma_str = check_cma_drift(cma_before, cma_after, "Causal Attention pipeline")?;
    println!(
        "PASS  nvdriver-gv11b-runner Causal Attention 3-kernel pipeline PASS (H={H} S={S} D={D} QK->CausalSoftmax->PV on 1 GpuChannel via USERMODE_SUBMIT, {QKV_ELEMS} elems max_abs_diff={:.6}, total {:.1} us, fd_delta=0, {cma_str}, zero libcuda)",
        max_abs_diff, elapsed_us
    );
    Ok(())
}
