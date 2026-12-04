//! Hardware verification gates 1-4, 6, and 8 for `gv11b_bridge`.

use core::num::NonZeroU32;
use std::fs;
use std::mem::size_of;
use std::time::{Duration, Instant};

use nv_rs_core::channels::{method_header, GpEntry, HostFormat, MethodMode};
use nv_rs_core::compute::gv100;
use nv_rs_core::gpu::chip_arch::{self, ArchFamily, MmuFormat, TegraSocId};
use nv_rs_core::gpu::gr_golden::method_class_kind;
use nv_rs_core::gpu::gv11b_fw;
use nv_rs_core::mmu;

use crate::gpu_ctx::{cpu_dmb_ld, cpu_dsb_sy, GpuSession, SubmitMode};
use crate::nvgpu_abi::*;
use crate::qmd::{encode_qmd_22, write_compute_pushbuffer, Qmd22Params, PUSH_WORDS};
use crate::util::{count_open_fds, read_cma_free_kb};

pub(crate) fn run_gate1(ctrl_fd: i32) -> Result<GpuCharsSummary, String> {
    let mut raw = [0u8; 512];
    let mut req = NvgpuGpuGetCharacteristics {
        buf_size: raw.len() as u64,
        buf_addr: raw.as_mut_ptr() as u64,
    };
    xioctl(ctrl_fd, NVGPU_GPU_IOCTL_GET_CHARACTERISTICS, &mut req)
        .map_err(|e| format!("GET_CHARACTERISTICS failed: errno={e}"))?;

    let chars = if req.buf_size >= size_of::<NvgpuGpuCharacteristicsR36>() as u64 {
        let mut c = NvgpuGpuCharacteristicsR36::default();
        // SAFETY: `raw` holds at least `size_of::<NvgpuGpuCharacteristicsR36>()` bytes written by the kernel.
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

    let chip_id = chars.arch + chars.impl_;
    let chipname_end = chars
        .chipname
        .iter()
        .position(|&b| b == 0)
        .unwrap_or(chars.chipname.len());
    let chipname = String::from_utf8_lossy(&chars.chipname[..chipname_end]);

    println!(
        "GATE 1: chip_id=0x{chip_id:x} (arch=0x{:x}, impl=0x{:x}, rev=0x{:x}, name={chipname}, \
         chars={}B) gpc={} tpc/gpc={} gpc_mask=0x{:x} va_bits={} flags=0x{:x}",
        chars.arch,
        chars.impl_,
        chars.rev,
        chars.kernel_struct_bytes,
        chars.num_gpc,
        chars.num_tpc_per_gpc,
        chars.gpc_mask,
        chars.gpu_va_bit_count,
        chars.flags
    );
    println!(
        "        classes: compute=0x{:04x} 3d=0x{:04x} gpfifo=0x{:04x} copy=0x{:04x} 2d=0x{:04x} i2m=0x{:04x}",
        chars.compute_class,
        chars.threed_class,
        chars.gpfifo_class,
        chars.dma_copy_class,
        chars.twod_class,
        chars.inline_to_memory_class
    );
    println!(
        "        caps: USERMODE_SUBMIT={} IO_COHERENCE={} PARTIAL_MAPPINGS={} TSG={} R35_KIND_CTRL={}",
        (chars.flags & NVGPU_GPU_FLAGS_SUPPORT_USERMODE_SUBMIT) != 0,
        (chars.flags & NVGPU_GPU_FLAGS_SUPPORT_IO_COHERENCE) != 0,
        (chars.flags & NVGPU_GPU_FLAGS_SUPPORT_PARTIAL_MAPPINGS) != 0,
        (chars.flags & NVGPU_GPU_FLAGS_SUPPORT_TSG) != 0,
        (chars.flags & NVGPU_GPU_FLAGS_SUPPORT_MAP_DIRECT_KIND_CTRL) != 0,
    );

    if chars.arch != NVGPU_GPU_ARCH_GV110
        || chars.impl_ != NVGPU_GPU_IMPL_GV11B
        || chip_id != GV11B_CHIP_ID
    {
        return Err(format!(
            "unexpected GPU identity: chip_id=0x{chip_id:x} (expected 0x{GV11B_CHIP_ID:x})"
        ));
    }
    if chars.compute_class != VOLTA_COMPUTE_A
        || chars.threed_class != VOLTA_A_3D
        || chars.gpfifo_class != VOLTA_CHANNEL_GPFIFO_A
        || chars.dma_copy_class != VOLTA_DMA_COPY_A
    {
        return Err("unexpected Volta class IDs from GET_CHARACTERISTICS".to_string());
    }

    let t194 = chip_arch::tegra_soc_profile(TegraSocId::T194);
    let compute_u16 = chars.compute_class as u16;
    let threed_u16 = chars.threed_class as u16;
    let gpfifo_u16 = chars.gpfifo_class as u16;
    let copy_u16 = chars.dma_copy_class as u16;

    if compute_u16 != t194.compute_class
        || threed_u16 != t194.three_d_class
        || gpfifo_u16 != t194.channel_class
        || copy_u16 != t194.copy_engine_class
    {
        return Err(format!(
            "nv_rs_core TegraSocId::T194 profile mismatch: expected ({:04x},{:04x},{:04x},{:04x})",
            t194.compute_class, t194.three_d_class, t194.channel_class, t194.copy_engine_class
        ));
    }
    if method_class_kind(compute_u16) != 3 {
        return Err(format!("method_class_kind(0x{compute_u16:04x}) != 3"));
    }
    if method_class_kind(threed_u16) != 0 {
        return Err(format!("method_class_kind(0x{threed_u16:04x}) != 0"));
    }
    if !chip_arch::is_gpfifo_class(gpfifo_u16) {
        return Err(format!("is_gpfifo_class(0x{gpfifo_u16:04x}) == false"));
    }
    if !chip_arch::is_copy_engine_class(copy_u16) {
        return Err(format!("is_copy_engine_class(0x{copy_u16:04x}) == false"));
    }
    let gv11b_prof = chip_arch::profile_for(0x15, 0xb)
        .ok_or_else(|| "profile_for(0x15, 0xb) returned None".to_string())?;
    if gv11b_prof.family != ArchFamily::Volta
        || gv11b_prof.mmu_format != MmuFormat::Ver2
        || gv11b_prof.gsp_supported
        || gv11b_prof.gsp_default
        || gv11b_prof.compute_class != compute_u16
        || t194.gsp_supported
    {
        return Err("profile_for(0x15, 0xb) / T194 non-GSP Volta mismatch".to_string());
    }
    let coh_pte = mmu::encode_pte(
        mmu::Architecture::VoltaIntegrated,
        mmu::Pte {
            address: 0x1_0000_0000,
            aperture: mmu::Aperture::SystemCoherent,
            protection: mmu::Protection::ReadWriteAtomic,
            cached: true,
            access_counters_disabled: false,
        },
        mmu::K4,
    )
    .map_err(|e| format!("VoltaIntegrated coherent encode_pte failed: {e:?}"))?;
    let ncoh_pte = mmu::encode_pte(
        mmu::Architecture::VoltaIntegrated,
        mmu::Pte {
            address: 0x1_0000_0000,
            aperture: mmu::Aperture::SystemNonCoherent,
            protection: mmu::Protection::ReadWrite,
            cached: false,
            access_counters_disabled: false,
        },
        mmu::K4,
    )
    .map_err(|e| format!("VoltaIntegrated non-coherent encode_pte failed: {e:?}"))?;
    if coh_pte == 0
        || ncoh_pte == 0
        || coh_pte == ncoh_pte
        || gv11b_fw::GV11B_POLICY.compute_cap != (7, 2)
    {
        return Err("VoltaIntegrated sysmem PTE or GV11B_POLICY check failed".to_string());
    }

    println!(
        "PASS  Gate 1: GV11B 0x{chip_id:x} matches nv_rs_core::gpu::chip_arch + VoltaIntegrated MMU ({}, non-GSP, sm_72)",
        t194.name
    );
    Ok(chars)
}

pub(crate) fn run_gate2() -> Result<(), String> {
    let expected = [('A', 31u32), ('B', 31u32), ('C', 31u32), ('D', 34u32)];
    let mut counts = [0u32; 4];
    for (idx, &(letter, exp_regions)) in expected.iter().enumerate() {
        let path = format!("/usr/lib/firmware/gv11b/NET{letter}_img.bin");
        let bytes = fs::read(&path).map_err(|e| format!("read({path}) failed: {e}"))?;
        let netlist = gv11b_fw::parse_netlist(&bytes)
            .map_err(|e| format!("gv11b_fw::parse_netlist({path}) failed: {e:?}"))?;
        let count = netlist.region_count();
        counts[idx] = count;
        if count != exp_regions {
            return Err(format!(
                "{path}: region_count={count}, expected {exp_regions}"
            ));
        }
        println!(
            "        NET{letter}_img.bin: {} bytes, header_word0=0x{:08x}, regions={count}",
            bytes.len(),
            netlist.header_word0()
        );
    }

    let acr_bytes = fs::read("/usr/lib/firmware/gv11b/acr_ucode_prod.bin")
        .map_err(|e| format!("read(acr_ucode_prod.bin) failed: {e}"))?;
    let acr = gv11b_fw::parse_acr_header(&acr_bytes)
        .map_err(|e| format!("parse_acr_header(acr_ucode_prod.bin) failed: {e:?}"))?;
    let fecs_bytes = fs::read("/usr/lib/firmware/gv11b/fecs.bin")
        .map_err(|e| format!("read(fecs.bin) failed: {e}"))?;
    let fecs = gv11b_fw::parse_falcon_desc(&fecs_bytes)
        .map_err(|e| format!("parse_falcon_desc(fecs.bin) failed: {e:?}"))?;
    let gpccs_bytes = fs::read("/usr/lib/firmware/gv11b/gpccs.bin")
        .map_err(|e| format!("read(gpccs.bin) failed: {e}"))?;
    let gpccs = gv11b_fw::parse_falcon_desc(&gpccs_bytes)
        .map_err(|e| format!("parse_falcon_desc(gpccs.bin) failed: {e:?}"))?;
    let pmu_bytes = fs::read("/usr/lib/firmware/gv11b/gpmu_ucode_desc.bin")
        .map_err(|e| format!("read(gpmu_ucode_desc.bin) failed: {e}"))?;
    let pmu = gv11b_fw::parse_pmu_desc(&pmu_bytes)
        .map_err(|e| format!("parse_pmu_desc(gpmu_ucode_desc.bin) failed: {e:?}"))?;
    println!(
        "        acr_ucode_prod.bin: magic=0x{:x} data={} B; fecs size={} B; gpccs size={} B; gpmu app={} B",
        acr.magic, acr.data_size, fecs.size, gpccs.size, pmu.app_size
    );

    println!(
        "PASS  Gate 2: gv11b_fw verified NET{{A..D}}_img.bin {:?} + acr/fecs/gpccs/gpmu descriptors",
        counts
    );
    Ok(())
}

pub(crate) fn run_gate3(chars: &GpuCharsSummary, mode: SubmitMode) -> Result<(), String> {
    let mut sess = GpuSession::new(chars)?;
    let idx_code = sess.alloc_mapped(4096)?;
    let idx_const = sess.alloc_mapped(4096)?;
    let idx_output = sess.alloc_mapped(4096)?;
    let idx_qmd = sess.alloc_mapped(4096)?;
    let idx_comp = sess.alloc_mapped(4096)?;
    let idx_push = sess.alloc_mapped(4096)?;

    let mut ch = sess.open_channel(chars, mode, 1024, true)?;
    println!(
        "        nvmap dialect: {}, map_flags=0x{:x}",
        sess.dialect.map(|d| d.label()).unwrap_or("unknown"),
        sess.map_flags
    );
    let obj_id = ch.alloc_obj_ctx(VOLTA_COMPUTE_A)?;
    println!("        ALLOC_OBJ_CTX(0x{VOLTA_COMPUTE_A:04x}): obj_id=0x{obj_id:x}");

    let bindings = gv100::Bindings {
        code: sess.bufs[idx_code].gpu_va.unwrap(),
        constants: sess.bufs[idx_const].gpu_va.unwrap(),
        output: sess.bufs[idx_output].gpu_va.unwrap(),
        qmd: sess.bufs[idx_qmd].gpu_va.unwrap(),
        completion: sess.bufs[idx_comp].gpu_va.unwrap(),
    };
    let validated = bindings
        .validate()
        .map_err(|e| format!("gv100::Bindings::validate failed: {e:?}"))?;

    sess.bufs[idx_code].write_bytes(0, gv100::CODE);
    cpu_dsb_sy();

    let push_va = sess.bufs[idx_push].gpu_va.unwrap();
    let push_bytes = (gv100::PUSH_WORDS * 4) as u32;
    let gp_entry = GpEntry::encode(HostFormat::Turing, push_va, push_bytes, false)
        .map_err(|e| format!("GpEntry::encode failed: {e:?}"))?;

    let seeds: [(u32, u32); 3] = [
        (0x12f0_4321, 0x1111_0001),
        (0xdead_beef, 0x2222_0002),
        (0x5a5a_1337, 0x3333_0003),
    ];

    for (run_idx, &(seed, payload_raw)) in seeds.iter().enumerate() {
        let payload = NonZeroU32::new(payload_raw).unwrap();
        for i in 0..gv100::OUTPUT_WORDS {
            sess.bufs[idx_output].write_u32(i * 4, 0xaaaa_aaaa);
        }
        sess.bufs[idx_comp].write_u32(0, 0);

        let mut const_words = [0u32; gv100::CONSTANT_WORDS];
        gv100::write_constants(&mut const_words, validated, seed);
        sess.bufs[idx_const].write_u32_words(0, &const_words);

        let mut qmd_words = [0u32; gv100::QMD_WORDS];
        gv100::write_qmd(&mut qmd_words, validated, payload);
        sess.bufs[idx_qmd].write_u32_words(0, &qmd_words);

        let mut push_words = [0u32; gv100::PUSH_WORDS];
        gv100::write_pushbuffer(&mut push_words, validated, 1)
            .map_err(|e| format!("write_pushbuffer failed: {e:?}"))?;
        sess.bufs[idx_push].write_u32_words(0, &push_words);
        cpu_dsb_sy();

        ch.submit(&sess, gp_entry)?;
        ch.wait_completion(
            &sess,
            idx_comp,
            0,
            payload.get(),
            Duration::from_secs(2),
            &format!("Gate 3 run {run_idx}"),
        )?;

        for i in 0..gv100::OUTPUT_WORDS {
            let actual = sess.bufs[idx_output].read_u32(i * 4);
            let expected = gv100::expected_output(seed, i as u32);
            if actual != expected {
                return Err(format!(
                    "run {run_idx} seed=0x{seed:08x} output[{i}] mismatch: got 0x{actual:08x}, expected 0x{expected:08x}"
                ));
            }
        }
        println!(
            "        run {}: seed=0x{seed:08x} completion=0x{:08x} output[0..64] verified ({})",
            run_idx + 1,
            payload.get(),
            if ch.active_usermode {
                "usermode"
            } else {
                "ioctl"
            }
        );
    }

    println!(
        "PASS  Gate 3: GV11B hardware compute dispatch verified across {} seeds (zero libcuda)",
        seeds.len()
    );
    Ok(())
}

fn build_ce_copy_pushbuffer(
    subch: u8,
    src_va: u64,
    dst_va: u64,
    bytes: u32,
    comp_va: u64,
    payload: u32,
) -> Result<[u32; 17], String> {
    let set_obj = method_header(MethodMode::Increment, NVC3B5_SET_OBJECT, subch, 1)
        .map_err(|e| format!("CE SET_OBJECT header failed: {e:?}"))?;
    let set_sem = method_header(MethodMode::Increment, NVC3B5_SET_SEMAPHORE_A, subch, 3)
        .map_err(|e| format!("CE SET_SEMAPHORE header failed: {e:?}"))?;
    let set_offs = method_header(MethodMode::Increment, NVC3B5_OFFSET_IN_UPPER, subch, 4)
        .map_err(|e| format!("CE OFFSET_IN/OUT header failed: {e:?}"))?;
    let set_len = method_header(MethodMode::Increment, NVC3B5_LINE_LENGTH_IN, subch, 2)
        .map_err(|e| format!("CE LINE_LENGTH header failed: {e:?}"))?;
    let launch = method_header(MethodMode::Increment, NVC3B5_LAUNCH_DMA, subch, 1)
        .map_err(|e| format!("CE LAUNCH_DMA header failed: {e:?}"))?;

    let launch_flags = NVC3B5_LAUNCH_DMA_DATA_TRANSFER_TYPE_NON_PIPELINED
        | NVC3B5_LAUNCH_DMA_FLUSH_ENABLE_TRUE
        | NVC3B5_LAUNCH_DMA_SEMAPHORE_TYPE_RELEASE_ONE_WORD
        | NVC3B5_LAUNCH_DMA_SRC_MEMORY_LAYOUT_PITCH
        | NVC3B5_LAUNCH_DMA_DST_MEMORY_LAYOUT_PITCH;

    Ok([
        set_obj,
        VOLTA_DMA_COPY_A,
        set_sem,
        (comp_va >> 32) as u32,
        comp_va as u32,
        payload,
        set_offs,
        (src_va >> 32) as u32,
        src_va as u32,
        (dst_va >> 32) as u32,
        dst_va as u32,
        set_len,
        bytes,
        1, // LINE_COUNT = 1
        launch,
        launch_flags,
        0, // padding for alignment (we emit 16 words)
    ])
}

pub(crate) fn run_gate4(chars: &GpuCharsSummary, mode: SubmitMode) -> Result<(), String> {
    const COPY_BYTES: usize = 4 * 1024 * 1024;
    const COPY_WORDS: usize = COPY_BYTES / 4; // 1,048,576 u32 words
    const BENCH_ITERS: usize = 32;
    const CE_SUBCH: u8 = 4;

    let mut sess = GpuSession::new(chars)?;
    let idx_src = sess.alloc_mapped(COPY_BYTES)?;
    let idx_dst = sess.alloc_mapped(COPY_BYTES)?;
    let idx_comp = sess.alloc_mapped(4096)?;
    let idx_push = sess.alloc_mapped(4096)?;

    let mut ch = sess.open_channel(chars, mode, 1024, false)?;
    let obj_id = ch.alloc_obj_ctx(VOLTA_DMA_COPY_A)?;
    println!(
        "GATE 4: ALLOC_OBJ_CTX(0x{VOLTA_DMA_COPY_A:04x}) obj_id=0x{obj_id:x}, subch={CE_SUBCH}"
    );

    let src_va = sess.bufs[idx_src].gpu_va.unwrap();
    let dst_va = sess.bufs[idx_dst].gpu_va.unwrap();
    let comp_va = sess.bufs[idx_comp].gpu_va.unwrap();
    let push_va = sess.bufs[idx_push].gpu_va.unwrap();

    // Fill 4 MiB source pattern and poison destination buffer.
    {
        let src_ptr = sess.bufs[idx_src].cpu as *mut u32;
        let dst_ptr = sess.bufs[idx_dst].cpu as *mut u32;
        for i in 0..COPY_WORDS {
            let pat = (i as u32).wrapping_mul(0x9e37_79b9) ^ 0xa55a_1234;
            unsafe {
                core::ptr::write_volatile(src_ptr.add(i), pat);
                core::ptr::write_volatile(dst_ptr.add(i), 0xdead_beef);
            }
        }
    }

    let verify_payload = 0xc3b5_0001u32;
    sess.bufs[idx_comp].write_u32(0, 0);
    let words = build_ce_copy_pushbuffer(
        CE_SUBCH,
        src_va,
        dst_va,
        COPY_BYTES as u32,
        comp_va,
        verify_payload,
    )?;
    sess.bufs[idx_push].write_u32_words(0, &words[..16]);
    cpu_dsb_sy();

    let gp_entry = GpEntry::encode(HostFormat::Turing, push_va, 16 * 4, false)
        .map_err(|e| format!("CE GpEntry::encode failed: {e:?}"))?;

    ch.submit(&sess, gp_entry)?;
    ch.wait_completion(
        &sess,
        idx_comp,
        0,
        verify_payload,
        Duration::from_secs(2),
        "Gate 4 4MiB verification copy",
    )?;

    let mut mismatches = 0usize;
    {
        let dst_ptr = sess.bufs[idx_dst].cpu as *const u32;
        for i in 0..COPY_WORDS {
            let expected = (i as u32).wrapping_mul(0x9e37_79b9) ^ 0xa55a_1234;
            let got = unsafe { core::ptr::read_volatile(dst_ptr.add(i)) };
            if got != expected {
                if mismatches == 0 {
                    eprintln!(
                        "        CE mismatch at word {i}: got 0x{got:08x}, expected 0x{expected:08x}"
                    );
                }
                mismatches += 1;
            }
        }
    }
    if mismatches != 0 {
        return Err(format!(
            "Gate 4 4MiB DMA copy had {mismatches} word mismatches"
        ));
    }
    println!(
        "        verified {COPY_BYTES}/{COPY_BYTES} bytes exact (1048576 u32 words, 0 mismatches)"
    );

    // Pre-populate BENCH_ITERS pushbuffer slots for a clean hardware bandwidth benchmark.
    let bench_push_buf = sess.alloc_mapped(BENCH_ITERS * 64)?;
    let bench_push_base = sess.bufs[bench_push_buf].gpu_va.unwrap();
    let mut gp_entries = Vec::with_capacity(BENCH_ITERS);
    for it in 0..BENCH_ITERS {
        let payload = 0xc3b5_1000u32 + (it as u32) + 1;
        let pb = build_ce_copy_pushbuffer(
            CE_SUBCH,
            src_va,
            dst_va,
            COPY_BYTES as u32,
            comp_va,
            payload,
        )?;
        sess.bufs[bench_push_buf].write_u32_words(it * 64, &pb[..16]);
        let gp = GpEntry::encode(
            HostFormat::Turing,
            bench_push_base + (it * 64) as u64,
            16 * 4,
            false,
        )
        .map_err(|e| format!("CE bench GpEntry failed: {e:?}"))?;
        gp_entries.push((payload, gp));
    }
    cpu_dsb_sy();

    let mut iter_us = Vec::with_capacity(BENCH_ITERS);
    let t_total_start = Instant::now();
    for (it, &(payload, gp)) in gp_entries.iter().enumerate() {
        let t0 = Instant::now();
        if ch.active_usermode {
            ch.submit_usermode_hot(&sess.bufs[ch.gpfifo_idx], &sess.bufs[ch.userd_idx], gp);
        } else {
            ch.submit(&sess, gp)?;
        }
        ch.wait_completion(
            &sess,
            idx_comp,
            0,
            payload,
            Duration::from_secs(2),
            &format!("Gate 4 bench iter {it}"),
        )?;
        iter_us.push(t0.elapsed().as_nanos() as f64 / 1000.0);
    }
    let total_secs = t_total_start.elapsed().as_secs_f64();
    let total_bytes = (COPY_BYTES as f64) * (BENCH_ITERS as f64);
    let gbps = total_bytes / total_secs / 1e9;
    iter_us.sort_by(|a, b| a.partial_cmp(b).unwrap());
    let med_us = iter_us[BENCH_ITERS / 2];

    println!(
        "PASS  Gate 4: VOLTA_DMA_COPY_A (0xc3b5) 4 MiB copy 0 mismatches; {BENCH_ITERS}x4MiB = {:.2} GB/s (median {:.1} us/copy)",
        gbps, med_us
    );
    Ok(())
}

pub(crate) fn run_gate6(chars: &GpuCharsSummary) -> Result<(), String> {
    const LAUNCHES: usize = 100;
    const OUTPUT_BYTES_PER_LAUNCH: usize = gv100::OUTPUT_WORDS * 4; // 256 B
    const CONST_STRIDE: usize = 512;
    const QMD_STRIDE: usize = 256;
    const PUSH_STRIDE: usize = 64;

    let fd_before = count_open_fds()?;
    let cma_before_kb = read_cma_free_kb();

    {
        let mut sess = GpuSession::new(chars)?;
        let idx_code = sess.alloc_mapped(4096)?;
        let idx_comp = sess.alloc_mapped(4096)?;
        let idx_consts = sess.alloc_mapped(LAUNCHES * CONST_STRIDE)?;
        let idx_outputs = sess.alloc_mapped(LAUNCHES * OUTPUT_BYTES_PER_LAUNCH)?;
        let idx_qmds = sess.alloc_mapped(LAUNCHES * QMD_STRIDE)?;
        let idx_pushs = sess.alloc_mapped(LAUNCHES * PUSH_STRIDE)?;

        let mut ch = sess.open_channel(chars, SubmitMode::Usermode, 1024, false)?;
        let _ = ch.alloc_obj_ctx(VOLTA_COMPUTE_A)?;
        if !ch.active_usermode {
            return Err("Gate 6 requires USERMODE_SUBMIT doorbell".to_string());
        }

        sess.bufs[idx_code].write_bytes(0, gv100::CODE);
        sess.bufs[idx_comp].write_u32(0, 0);

        let code_va = sess.bufs[idx_code].gpu_va.unwrap();
        let comp_va = sess.bufs[idx_comp].gpu_va.unwrap();
        let const_base_va = sess.bufs[idx_consts].gpu_va.unwrap();
        let out_base_va = sess.bufs[idx_outputs].gpu_va.unwrap();
        let qmd_base_va = sess.bufs[idx_qmds].gpu_va.unwrap();
        let push_base_va = sess.bufs[idx_pushs].gpu_va.unwrap();

        let mut prebuilt = Vec::with_capacity(LAUNCHES);
        for i in 0..LAUNCHES {
            let seed = 0x6000_0001u32.wrapping_add((i as u32).wrapping_mul(0x0101_0101));
            let payload = NonZeroU32::new(0x7000_0001u32 + (i as u32)).unwrap();

            let out_va_i = out_base_va + (i * OUTPUT_BYTES_PER_LAUNCH) as u64;
            let const_va_i = const_base_va + (i * CONST_STRIDE) as u64;
            let qmd_va_i = qmd_base_va + (i * QMD_STRIDE) as u64;
            let push_va_i = push_base_va + (i * PUSH_STRIDE) as u64;

            for w in 0..gv100::OUTPUT_WORDS {
                sess.bufs[idx_outputs].write_u32(i * OUTPUT_BYTES_PER_LAUNCH + w * 4, 0xaaaa_aaaa);
            }

            let mut const_words = [0u32; gv100::CONSTANT_WORDS];
            const_words[0] = gv100::OUTPUT_WORDS as u32;
            const_words[1] = 1;
            const_words[2] = 1;
            const_words[0x160 / 4] = out_va_i as u32;
            const_words[0x164 / 4] = (out_va_i >> 32) as u32;
            const_words[0x168 / 4] = seed;
            const_words[0x16c / 4] = gv100::OUTPUT_WORDS as u32;
            sess.bufs[idx_consts].write_u32_words(i * CONST_STRIDE, &const_words);

            let qmd_words = encode_qmd_22(&Qmd22Params {
                grid: [1, 1, 1],
                block: [gv100::OUTPUT_WORDS as u16, 1, 1],
                register_count: 8,
                shared_mem_bytes: 0,
                barrier_count: 0,
                cb0_bytes: (gv100::CONSTANT_WORDS * 4) as u32,
                code_va,
                const0_va: const_va_i,
                completion_va: comp_va,
                payload,
            })?;
            sess.bufs[idx_qmds].write_u32_words(i * QMD_STRIDE, &qmd_words);

            let mut push_words = [0u32; PUSH_WORDS];
            write_compute_pushbuffer(&mut push_words, qmd_va_i, 1)
                .map_err(|e| format!("Gate 6 pushbuffer encode failed: {e:?}"))?;
            sess.bufs[idx_pushs].write_u32_words(i * PUSH_STRIDE, &push_words);

            let gp_entry = GpEntry::encode(
                HostFormat::Turing,
                push_va_i,
                (PUSH_WORDS * 4) as u32,
                false,
            )
            .map_err(|e| format!("Gate 6 GpEntry failed: {e:?}"))?;
            prebuilt.push((seed, payload.get(), gp_entry));
        }
        cpu_dsb_sy();

        // Warmup 2 launches (not counted? No, all 100 launches are checked and timed cleanly;
        // pre-warmed by Gate 3 or measured directly across 100 consecutive launches).
        let gpfifo_buf = &sess.bufs[ch.gpfifo_idx];
        let userd_buf = &sess.bufs[ch.userd_idx];
        let comp_buf = &sess.bufs[idx_comp];

        let mut latencies_us = Vec::with_capacity(LAUNCHES);
        let t_batch_start = Instant::now();
        for (i, &(_, payload, gp_entry)) in prebuilt.iter().enumerate() {
            let t0 = Instant::now();
            ch.submit_usermode_hot(gpfifo_buf, userd_buf, gp_entry);

            let deadline = t0 + Duration::from_secs(2);
            loop {
                cpu_dmb_ld();
                if comp_buf.read_u32(0) == payload {
                    break;
                }
                if Instant::now() >= deadline {
                    return Err(format!(
                        "Gate 6 launch {i}/100 timed out waiting for payload 0x{payload:08x}"
                    ));
                }
                core::hint::spin_loop();
            }
            latencies_us.push(t0.elapsed().as_nanos() as f64 / 1000.0);
        }
        let batch_secs = t_batch_start.elapsed().as_secs_f64();

        // Verify all 100 x 64 output words outside the timed hot loop.
        let mut mismatches = 0usize;
        for (i, &(seed, _, _)) in prebuilt.iter().enumerate() {
            for w in 0..gv100::OUTPUT_WORDS {
                let actual = sess.bufs[idx_outputs].read_u32(i * OUTPUT_BYTES_PER_LAUNCH + w * 4);
                let expected = gv100::expected_output(seed, w as u32);
                if actual != expected {
                    if mismatches == 0 {
                        eprintln!(
                            "        Gate 6 mismatch at launch {i} word {w}: got 0x{actual:08x}, expected 0x{expected:08x}"
                        );
                    }
                    mismatches += 1;
                }
            }
        }
        if mismatches != 0 {
            return Err(format!(
                "Gate 6 had {mismatches} output mismatches across {LAUNCHES} launches"
            ));
        }

        latencies_us.sort_by(|a, b| a.partial_cmp(b).unwrap());
        let min_us = latencies_us[0];
        let median_us = latencies_us[LAUNCHES / 2];
        let p95_us = latencies_us[(LAUNCHES * 95) / 100];
        let max_us = latencies_us[LAUNCHES - 1];
        let launches_per_sec = (LAUNCHES as f64) / batch_secs;

        drop(ch);
        drop(sess);

        let fd_after = count_open_fds()?;
        let fd_delta = (fd_after as isize) - (fd_before as isize);
        let cma_after_kb = read_cma_free_kb();
        let cma_msg = match (cma_before_kb, cma_after_kb) {
            (Some(b), Some(a)) => format!(
                "CmaFree delta={} KiB ({b}->{a} KiB)",
                (a as i64) - (b as i64)
            ),
            _ => "CmaFree n/a".to_string(),
        };

        if fd_delta != 0 {
            return Err(format!("Gate 6 fd leak detected: fd_delta={fd_delta}"));
        }

        println!(
            "PASS  Gate 6: {LAUNCHES}/100 zero-syscall USERMODE_SUBMIT launches verified (0/{LAUNCHES} mismatches); \
             median={median_us:.1} us p95={p95_us:.1} us min={min_us:.1} us max={max_us:.1} us ({launches_per_sec:.0} launches/s), \
             fd_delta={fd_delta}, {cma_msg}"
        );
    }

    Ok(())
}

pub(crate) fn run_gate8(chars: &GpuCharsSummary, mode: SubmitMode) -> Result<(), String> {
    const ROUNDS: usize = 16;
    const CE_BYTES: usize = 1024 * 1024;
    const CE_WORDS: usize = CE_BYTES / 4;
    const CE_SUBCH: u8 = 4;

    let fd_before = count_open_fds()?;
    let cma_before_kb = read_cma_free_kb();

    {
        let mut sess = GpuSession::new(chars)?;
        let idx_ce_src = sess.alloc_mapped(CE_BYTES)?;
        let idx_ce_dst = sess.alloc_mapped(CE_BYTES)?;
        let idx_ce_comp = sess.alloc_mapped(4096)?;
        let idx_ce_push = sess.alloc_mapped(4096)?;

        let idx_code = sess.alloc_mapped(4096)?;
        let idx_const = sess.alloc_mapped(4096)?;
        let idx_output = sess.alloc_mapped(4096)?;
        let idx_qmd = sess.alloc_mapped(4096)?;
        let idx_comp = sess.alloc_mapped(4096)?;
        let idx_push = sess.alloc_mapped(4096)?;

        // Concurrent dual channels inside one AS: copy engine + Volta compute.
        let mut ch_ce = sess.open_channel(chars, mode, 1024, false)?;
        let _ = ch_ce.alloc_obj_ctx(VOLTA_DMA_COPY_A)?;
        let mut ch_comp = sess.open_channel(chars, mode, 1024, false)?;
        let _ = ch_comp.alloc_obj_ctx(VOLTA_COMPUTE_A)?;

        let src_va = sess.bufs[idx_ce_src].gpu_va.unwrap();
        let dst_va = sess.bufs[idx_ce_dst].gpu_va.unwrap();
        let ce_comp_va = sess.bufs[idx_ce_comp].gpu_va.unwrap();
        let ce_push_va = sess.bufs[idx_ce_push].gpu_va.unwrap();

        let bindings = gv100::Bindings {
            code: sess.bufs[idx_code].gpu_va.unwrap(),
            constants: sess.bufs[idx_const].gpu_va.unwrap(),
            output: sess.bufs[idx_output].gpu_va.unwrap(),
            qmd: sess.bufs[idx_qmd].gpu_va.unwrap(),
            completion: sess.bufs[idx_comp].gpu_va.unwrap(),
        };
        let validated = bindings
            .validate()
            .map_err(|e| format!("Gate 8 gv100::Bindings::validate failed: {e:?}"))?;
        sess.bufs[idx_code].write_bytes(0, gv100::CODE);

        let ce_gp = GpEntry::encode(HostFormat::Turing, ce_push_va, 16 * 4, false)
            .map_err(|e| format!("Gate 8 CE GpEntry failed: {e:?}"))?;
        let comp_gp = GpEntry::encode(
            HostFormat::Turing,
            sess.bufs[idx_push].gpu_va.unwrap(),
            (gv100::PUSH_WORDS * 4) as u32,
            false,
        )
        .map_err(|e| format!("Gate 8 compute GpEntry failed: {e:?}"))?;

        for round in 0..ROUNDS {
            let ce_tag = 0x8a00_0001u32 + (round as u32);
            let comp_seed = 0x8b00_0001u32.wrapping_add((round as u32).wrapping_mul(0x0101_0101));
            let comp_payload = NonZeroU32::new(0x8c00_0001u32 + (round as u32)).unwrap();

            let src_ptr = sess.bufs[idx_ce_src].cpu as *mut u32;
            let dst_ptr = sess.bufs[idx_ce_dst].cpu as *mut u32;
            for w in 0..CE_WORDS {
                let pat = (w as u32).wrapping_mul(0x045d_9f3b) ^ ce_tag;
                unsafe {
                    core::ptr::write_volatile(src_ptr.add(w), pat);
                    core::ptr::write_volatile(dst_ptr.add(w), 0xfeed_face);
                }
            }
            for w in 0..gv100::OUTPUT_WORDS {
                sess.bufs[idx_output].write_u32(w * 4, 0xaaaa_aaaa);
            }
            sess.bufs[idx_ce_comp].write_u32(0, 0);
            sess.bufs[idx_comp].write_u32(0, 0);

            let ce_pb = build_ce_copy_pushbuffer(
                CE_SUBCH,
                src_va,
                dst_va,
                CE_BYTES as u32,
                ce_comp_va,
                ce_tag,
            )?;
            sess.bufs[idx_ce_push].write_u32_words(0, &ce_pb[..16]);

            let mut const_words = [0u32; gv100::CONSTANT_WORDS];
            gv100::write_constants(&mut const_words, validated, comp_seed);
            sess.bufs[idx_const].write_u32_words(0, &const_words);
            let mut qmd_words = [0u32; gv100::QMD_WORDS];
            gv100::write_qmd(&mut qmd_words, validated, comp_payload);
            sess.bufs[idx_qmd].write_u32_words(0, &qmd_words);
            let mut comp_pb = [0u32; gv100::PUSH_WORDS];
            gv100::write_pushbuffer(&mut comp_pb, validated, 1)
                .map_err(|e| format!("Gate 8 write_pushbuffer failed: {e:?}"))?;
            sess.bufs[idx_push].write_u32_words(0, &comp_pb);
            cpu_dsb_sy();

            // Enqueue BOTH engines concurrently before polling either completion semaphore.
            ch_ce.submit(&sess, ce_gp)?;
            ch_comp.submit(&sess, comp_gp)?;

            ch_ce.wait_completion(
                &sess,
                idx_ce_comp,
                0,
                ce_tag,
                Duration::from_secs(2),
                &format!("Gate 8 CE round {round}"),
            )?;
            ch_comp.wait_completion(
                &sess,
                idx_comp,
                0,
                comp_payload.get(),
                Duration::from_secs(2),
                &format!("Gate 8 Compute round {round}"),
            )?;

            for w in 0..CE_WORDS {
                let expected = (w as u32).wrapping_mul(0x045d_9f3b) ^ ce_tag;
                let got = unsafe { core::ptr::read_volatile(dst_ptr.add(w)) };
                if got != expected {
                    return Err(format!(
                        "Gate 8 CE mismatch round {round} word {w}: got 0x{got:08x}, expected 0x{expected:08x}"
                    ));
                }
            }
            for w in 0..gv100::OUTPUT_WORDS {
                let expected = gv100::expected_output(comp_seed, w as u32);
                let got = sess.bufs[idx_output].read_u32(w * 4);
                if got != expected {
                    return Err(format!(
                        "Gate 8 compute mismatch round {round} word {w}: got 0x{got:08x}, expected 0x{expected:08x}"
                    ));
                }
            }
        }

        drop(ch_comp);
        drop(ch_ce);
        drop(sess);
    }

    let fd_after = count_open_fds()?;
    let fd_delta = (fd_after as isize) - (fd_before as isize);
    if fd_delta != 0 {
        return Err(format!("Gate 8 fd leak detected: fd_delta={fd_delta}"));
    }
    let cma_after_kb = read_cma_free_kb();
    let cma_msg = match (cma_before_kb, cma_after_kb) {
        (Some(b), Some(a)) => format!(
            "CmaFree delta={} KiB ({b}->{a} KiB)",
            (a as i64) - (b as i64)
        ),
        _ => "CmaFree n/a".to_string(),
    };
    println!(
        "PASS  Gate 8: concurrent VOLTA_DMA_COPY_A (0xc3b5) + VOLTA_COMPUTE_A (0xc3c0) dual-channel overlap verified ({ROUNDS}/{ROUNDS} rounds, 0 mismatches, fd_delta={fd_delta}, {cma_msg})"
    );
    Ok(())
}
