mod cubin;
mod gpu_ctx;
mod nvgpu_abi;
mod qmd;

use core::num::NonZeroU32;
use std::env;
use std::fs;
use std::mem::size_of;
use std::process::ExitCode;
use std::time::{Duration, Instant};

use nv_rs_abi::{CardInfo, NvStatus, PciInfo, RmControl, Wire};
use nv_rs_core::channels::{method_header, GpEntry, HostFormat, MethodMode};
use nv_rs_core::compute::gv100;
use nv_rs_core::gpu::chip_arch::{self, ArchFamily, MmuFormat, TegraSocId};
use nv_rs_core::gpu::gr_golden::method_class_kind;
use nv_rs_core::gpu::gv11b_fw;
use nv_rs_core::mmu;
use nv_rs_core::mmu::ramin::Aperture;
use nv_rs_core::rmapi::channel::{
    self as rm_channel, ContextBuffer, Engine as RmEngine, GrObject, Instance, KernelIds, PageDir,
    Phase, RamfcPolicy, RUNQUEUES,
};
use nv_rs_core::rmapi::client::{self as rm_client, UserWrites};
use nv_rs_core::rmapi::escape;
use nv_rs_core::rmapi::gpu::{
    self as rm_gpu, GpuFacts, GrFloorsweeping, CLASS_BINARY_API, CLASS_DEVICE, CLASS_SUBDEVICE,
    CMD_ARCH_INFO, CMD_MC_GET_MANUFACTURER, CMD_NUM_SUBDEVICES,
};
use nv_rs_core::rmapi::memory::{self as rm_memory, MappingContext, OsMemory, OsToken};
use nv_rs_core::rmapi::status as rm_status;
use nv_rs_core::rmapi::vaspace::{CLASS_VASPACE, CMD_VA_CAPS, PARAMS_BYTES, VA_CAPS_BYTES};
use nv_rs_core::rmapi::node::{Call, ControlNode, Step};
use nv_rs_core::rmapi::server::Caller;
use nv_rs_core::rmapi::slab::{RmAlloc, SlotStorage, VecStorage};
use nv_rs_core::rmapi::system::{self, Gpu};

use cubin::{pack_cb0, parse_cubin, CubinKernel};
use gpu_ctx::{cpu_dmb_ld, cpu_dsb_sy, open_dev, GpuSession, SubmitMode};
use nvgpu_abi::*;
use qmd::{encode_qmd_22, write_compute_pushbuffer, Qmd22Params, PUSH_WORDS};

fn run_gate1(ctrl_fd: i32) -> Result<GpuCharsSummary, String> {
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

fn run_gate2() -> Result<(), String> {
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

fn run_gate3(chars: &GpuCharsSummary, mode: SubmitMode) -> Result<(), String> {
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
            if ch.active_usermode { "usermode" } else { "ioctl" }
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

fn run_gate4(chars: &GpuCharsSummary, mode: SubmitMode) -> Result<(), String> {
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
    println!("GATE 4: ALLOC_OBJ_CTX(0x{VOLTA_DMA_COPY_A:04x}) obj_id=0x{obj_id:x}, subch={CE_SUBCH}");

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
        return Err(format!("Gate 4 4MiB DMA copy had {mismatches} word mismatches"));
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

#[inline]
fn f32_to_f16(val: f32) -> u16 {
    let bits = val.to_bits();
    let sign = ((bits >> 16) & 0x8000) as u16;
    let exp = ((bits >> 23) & 0xff) as i32;
    let mant = bits & 0x7f_ffff;
    if exp == 0xff {
        if mant != 0 {
            return sign | 0x7e00;
        }
        return sign | 0x7c00;
    }
    let new_exp = exp - 127 + 15;
    if new_exp >= 31 {
        return sign | 0x7c00;
    }
    if new_exp <= 0 {
        if new_exp < -10 {
            return sign;
        }
        let m = (mant | 0x80_0000) >> (1 - new_exp);
        return sign | (((m + 0x1000) >> 13) as u16);
    }
    let round_mant = mant + 0x1000;
    if round_mant >= 0x80_0000 {
        return sign | (((new_exp as u16 + 1) << 10) & 0x7c00);
    }
    sign | ((new_exp as u16) << 10) | ((round_mant >> 13) as u16)
}

#[inline]
fn f16_to_f32(h: u16) -> f32 {
    let sign = u32::from(h & 0x8000) << 16;
    let exp = u32::from((h >> 10) & 0x1f);
    let mant = u32::from(h & 0x3ff);
    let bits = if exp == 0 {
        if mant == 0 {
            sign
        } else {
            let mut m = mant;
            let mut e = 127u32 - 15 + 1;
            while (m & 0x400) == 0 {
                m <<= 1;
                e -= 1;
            }
            m &= 0x3ff;
            sign | (e << 23) | (m << 13)
        }
    } else if exp == 31 {
        sign | 0x7f80_0000 | (mant << 13)
    } else {
        sign | ((exp + (127 - 15)) << 23) | (mant << 13)
    };
    f32::from_bits(bits)
}

struct CubinLaunch {
    path: String,
    kernel: Option<String>,
    grid: Option<[u32; 3]>,
    block: Option<[u16; 3]>,
}

fn dispatch_cubin_kernel(
    sess: &mut GpuSession,
    ch: &mut gpu_ctx::GpuChannel,
    kernel: &CubinKernel,
    grid: [u32; 3],
    block: [u16; 3],
    args: &[&[u8]],
    payload: NonZeroU32,
) -> Result<(), String> {
    let cb0_bytes = pack_cb0(kernel, grid, block, args)?;
    let idx_code = sess.alloc_mapped(kernel.code.len().next_multiple_of(256))?;
    let idx_const = sess.alloc_mapped(cb0_bytes.len())?;
    let idx_qmd = sess.alloc_mapped(4096)?;
    let idx_comp = sess.alloc_mapped(4096)?;
    let idx_push = sess.alloc_mapped(4096)?;

    sess.bufs[idx_code].write_bytes(0, &kernel.code);
    sess.bufs[idx_const].write_bytes(0, &cb0_bytes);
    sess.bufs[idx_comp].write_u32(0, 0);

    let qmd_words = encode_qmd_22(&Qmd22Params {
        grid,
        block,
        register_count: kernel.register_count,
        shared_mem_bytes: kernel.shared_mem_bytes,
        barrier_count: if kernel.shared_mem_bytes > 0 || kernel.uses_wmma {
            1
        } else {
            0
        },
        cb0_bytes: cb0_bytes.len() as u32,
        code_va: sess.bufs[idx_code].gpu_va.unwrap(),
        const0_va: sess.bufs[idx_const].gpu_va.unwrap(),
        completion_va: sess.bufs[idx_comp].gpu_va.unwrap(),
        payload,
    })?;
    sess.bufs[idx_qmd].write_u32_words(0, &qmd_words);

    let mut push_words = [0u32; PUSH_WORDS];
    write_compute_pushbuffer(&mut push_words, sess.bufs[idx_qmd].gpu_va.unwrap(), 1)
        .map_err(|e| format!("write_compute_pushbuffer failed: {e:?}"))?;
    sess.bufs[idx_push].write_u32_words(0, &push_words);
    cpu_dsb_sy();

    let gp_entry = GpEntry::encode(
        HostFormat::Turing,
        sess.bufs[idx_push].gpu_va.unwrap(),
        (PUSH_WORDS * 4) as u32,
        false,
    )
    .map_err(|e| format!("GpEntry::encode failed: {e:?}"))?;

    ch.submit(sess, gp_entry)?;
    ch.wait_completion(
        sess,
        idx_comp,
        0,
        payload.get(),
        Duration::from_secs(2),
        &format!("cubin kernel '{}'", kernel.name),
    )?;
    Ok(())
}

fn run_gate5_cubin(
    chars: &GpuCharsSummary,
    mode: SubmitMode,
    launch: &CubinLaunch,
) -> Result<(), String> {
    let elf_bytes = fs::read(&launch.path)
        .map_err(|e| format!("read cubin '{}': {e}", launch.path))?;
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
        return Err(format!(
            "cubin sm_arch={} (expected sm_72)",
            kernel.sm_arch
        ));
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
        let mut expected = Vec::with_capacity(n_elems);
        for i in 0..n_elems {
            let x_val = ((i % 97) as f32) * 0.125 + 1.0;
            let y_val = ((i % 53) as f32) * 0.25 - 2.0;
            sess.bufs[idx_x].write_u32(i * 4, x_val.to_bits());
            sess.bufs[idx_y].write_u32(i * 4, y_val.to_bits());
            expected.push(a * x_val + y_val);
        }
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
        let is_opt_1024 = kname_lower.contains("opt_1024");
        let is_smem_1024 = !is_opt_1024 && kname_lower.contains("smem_1024");
        let is_smem_512 = !is_opt_1024
            && (kname_lower.contains("smem_512") || (!is_smem_1024 && kname_lower.contains("smem")));
        let is_smem = is_smem_1024 || is_smem_512;
        let n_dim: usize = if is_opt_1024 || is_smem_1024 {
            1024
        } else if is_smem_512 {
            512
        } else {
            256
        };
        let grid = launch.grid.unwrap_or(if is_opt_1024 {
            [(n_dim / 64) as u32, (n_dim / 64) as u32, 1]
        } else if is_smem {
            [(n_dim / 32) as u32, (n_dim / 32) as u32, 1]
        } else {
            [(n_dim / 16) as u32, (n_dim / 16) as u32, 1]
        });
        let block = launch
            .block
            .unwrap_or(if is_opt_1024 || is_smem { [128, 1, 1] } else { [32, 1, 1] });
        let timed_iters: usize = if is_opt_1024 || is_smem { 5 } else { 1 };
        let label = if is_opt_1024 {
            "Double-buffered 4-WMMA/warp 64x64 CTA 1024x1024x1024"
        } else if is_smem_1024 {
            "Bank-free SMEM HMMA FP16 Tensor Core 1024x1024x1024"
        } else if is_smem_512 {
            "SMEM-tiled HMMA FP16 Tensor Core 512x512x512"
        } else {
            "HMMA FP16 Tensor Core 256x256x256"
        };

        let idx_a = sess.alloc_mapped(n_dim * n_dim * 2)?;
        let idx_b = sess.alloc_mapped(n_dim * n_dim * 2)?;
        let idx_c = sess.alloc_mapped(n_dim * n_dim * 4)?;

        let mut a_f32 = vec![0.0f32; n_dim * n_dim];
        let mut b_f32 = vec![0.0f32; n_dim * n_dim];
        for r in 0..n_dim {
            for k in 0..n_dim {
                // Exact binary fractions [-1.5..+1.5] so FP16->FP32 accumulation stays exact over K<=512.
                let raw = ((((r * 3 + k * 5) % 7) as f32) - 3.0) * 0.5;
                let h = f32_to_f16(raw);
                sess.bufs[idx_a].write_u16((r * n_dim + k) * 2, h);
                a_f32[r * n_dim + k] = f16_to_f32(h);
            }
        }
        for k in 0..n_dim {
            for c in 0..n_dim {
                let raw = ((((k * 7 + c * 3) % 5) as f32) - 2.0) * 0.25;
                let h = f32_to_f16(raw);
                sess.bufs[idx_b].write_u16((k * n_dim + c) * 2, h);
                b_f32[k * n_dim + c] = f16_to_f32(h);
            }
        }
        for i in 0..(n_dim * n_dim) {
            sess.bufs[idx_c].write_u32(i * 4, 0x7fc0_0000);
        }
        cpu_dsb_sy();

        let a_va_bytes = sess.bufs[idx_a].gpu_va.unwrap().to_le_bytes();
        let b_va_bytes = sess.bufs[idx_b].gpu_va.unwrap().to_le_bytes();
        let c_va_bytes = sess.bufs[idx_c].gpu_va.unwrap().to_le_bytes();
        let n_bytes = (n_dim as i32).to_le_bytes();
        let args_slice: [&[u8]; 4] = [&a_va_bytes, &b_va_bytes, &c_va_bytes, &n_bytes];

        // Warmup run, then timed HMMA Tensor Core GEMM run(s).
        dispatch_cubin_kernel(
            &mut sess,
            &mut ch,
            &kernel,
            grid,
            block,
            &args_slice,
            NonZeroU32::new(0x5000_0010).unwrap(),
        )?;
        let mut total_s = 0.0f64;
        for it in 0..timed_iters {
            for i in 0..(n_dim * n_dim) {
                sess.bufs[idx_c].write_u32(i * 4, 0x7fc0_0000);
            }
            cpu_dsb_sy();
            let t0 = Instant::now();
            dispatch_cubin_kernel(
                &mut sess,
                &mut ch,
                &kernel,
                grid,
                block,
                &args_slice,
                NonZeroU32::new(0x5000_0011 + (it as u32)).unwrap(),
            )?;
            total_s += t0.elapsed().as_secs_f64();
        }
        let elapsed_s = total_s / (timed_iters as f64);
        let flops = 2.0 * (n_dim as f64) * (n_dim as f64) * (n_dim as f64);
        let tflops = flops / elapsed_s / 1e12;

        let mut max_abs_diff = 0.0f32;
        for r in 0..n_dim {
            for c in 0..n_dim {
                let mut acc = 0.0f32;
                for k in 0..n_dim {
                    acc += a_f32[r * n_dim + k] * b_f32[k * n_dim + c];
                }
                let got = sess.bufs[idx_c].read_f32((r * n_dim + c) * 4);
                let diff = (got - acc).abs();
                if diff.is_nan() || diff > max_abs_diff {
                    max_abs_diff = diff;
                }
            }
        }
        if max_abs_diff.is_nan() || max_abs_diff >= 1e-2 {
            return Err(format!(
                "WMMA {n_dim}x{n_dim}x{n_dim} HMMA GEMM verification failed: max_abs_diff={max_abs_diff} (expected < 1e-2)"
            ));
        }
        println!(
            "PASS  nvdriver-gv11b-runner cubin execution PASS ({}: {label}, max_abs_diff={:.6} across {} elements, avg {:.1} us, {:.3} TFLOPS, zero libcuda)",
            kernel.name,
            max_abs_diff,
            n_dim * n_dim,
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

        let mut a_f32 = [0.0f32; M * K];
        let mut b_f32 = [0.0f32; K * N];
        for r in 0..M {
            for k in 0..K {
                let raw = (((r * 7 + k * 3) % 13) as f32) * 0.125 - 0.5;
                let h = f32_to_f16(raw);
                sess.bufs[idx_a].write_u16((r * K + k) * 2, h);
                a_f32[r * K + k] = f16_to_f32(h);
            }
        }
        for k in 0..K {
            for c in 0..N {
                let raw = (((k * 5 + c * 11) % 15) as f32) * 0.125 - 0.75;
                let h = f32_to_f16(raw);
                sess.bufs[idx_b].write_u16((k * N + c) * 2, h);
                b_f32[k * N + c] = f16_to_f32(h);
            }
        }
        for i in 0..(M * N) {
            sess.bufs[idx_c].write_u32(i * 4, 0x7fc0_0000); // NaN poison
        }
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

fn run_swiglu_pipeline(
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

                sess.bufs[idx_x].write_u16(idx * 2, vx);
                sess.bufs[idx_w_gate].write_u16(idx * 2, vg);
                sess.bufs[idx_w_up].write_u16(idx * 2, vu);
                sess.bufs[idx_w_down].write_u16(idx * 2, vd);

                x_host[idx] = f64::from(f16_to_f32(vx));
                wg_host[idx] = f64::from(f16_to_f32(vg));
                wu_host[idx] = f64::from(f16_to_f32(vu));
                wd_host[idx] = f64::from(f16_to_f32(vd));
            }
        }
        for i in 0..N_ELEMS {
            sess.bufs[idx_y].write_u32(i * 4, 0x7fc0_0000);
        }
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
        return Err(format!("SwiGLU pipeline FD leak: {fd_before} -> {fd_after}"));
    }
    let cma_str = match (cma_before, cma_after) {
        (Some(b), Some(a)) => {
            let delta = a as i64 - b as i64;
            if delta.abs() > 16 * 1024 {
                return Err(format!("SwiGLU pipeline CMA drift {delta} KiB ({b}->{a})"));
            }
            format!("CmaFree delta={delta} KiB ({b}->{a} KiB)")
        }
        _ => "CmaFree=unknown".to_string(),
    };
    println!(
        "PASS  nvdriver-gv11b-runner SwiGLU 4-kernel MLP PASS (256x256 Gate/Up/SiLU/Down chained on 1 GpuChannel via USERMODE_SUBMIT, 65536 elems max_abs_diff={:.6}, total {:.1} us, fd_delta=0, {cma_str}, zero libcuda)",
        max_abs_diff, elapsed_us
    );
    Ok(())
}

fn run_attention_pipeline(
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
                    sess.bufs[idx_q].write_u32(idx * 4, vq.to_bits());
                    sess.bufs[idx_k].write_u32(idx * 4, vk.to_bits());
                    sess.bufs[idx_v].write_u32(idx * 4, vv.to_bits());
                    q_host[idx] = f64::from(vq);
                    k_host[idx] = f64::from(vk);
                    v_host[idx] = f64::from(vv);
                    sess.bufs[idx_out].write_u32(idx * 4, 0x7fc0_0000);
                }
            }
        }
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
                for j in 0..=i {
                    row_probs[j] /= denom;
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
    let cma_str = match (cma_before, cma_after) {
        (Some(b), Some(a)) => {
            let delta = a as i64 - b as i64;
            if delta.abs() > 16 * 1024 {
                return Err(format!(
                    "Causal Attention pipeline CMA drift {delta} KiB ({b}->{a})"
                ));
            }
            format!("CmaFree delta={delta} KiB ({b}->{a} KiB)")
        }
        _ => "CmaFree=unknown".to_string(),
    };
    println!(
        "PASS  nvdriver-gv11b-runner Causal Attention 3-kernel pipeline PASS (H={H} S={S} D={D} QK->CausalSoftmax->PV on 1 GpuChannel via USERMODE_SUBMIT, {QKV_ELEMS} elems max_abs_diff={:.6}, total {:.1} us, fd_delta=0, {cma_str}, zero libcuda)",
        max_abs_diff, elapsed_us
    );
    Ok(())
}

fn count_open_fds() -> Result<usize, String> {
    let entries = fs::read_dir("/proc/self/fd")
        .map_err(|e| format!("read_dir(/proc/self/fd) failed: {e}"))?;
    Ok(entries.count())
}

fn read_cma_free_kb() -> Option<u64> {
    let content = fs::read_to_string("/proc/meminfo").ok()?;
    for line in content.lines() {
        if let Some(rest) = line.strip_prefix("CmaFree:") {
            let num = rest.split_whitespace().next()?;
            return num.parse::<u64>().ok();
        }
    }
    None
}

fn run_gate6(chars: &GpuCharsSummary) -> Result<(), String> {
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

            let gp_entry =
                GpEntry::encode(HostFormat::Turing, push_va_i, (PUSH_WORDS * 4) as u32, false)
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
            return Err(format!("Gate 6 had {mismatches} output mismatches across {LAUNCHES} launches"));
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
            (Some(b), Some(a)) => format!("CmaFree delta={} KiB ({b}->{a} KiB)", (a as i64) - (b as i64)),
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

struct StdRmAlloc;
struct StdSlots<T>(Vec<Option<T>>);
struct StdVec<T>(Vec<T>);

impl<T> SlotStorage<T> for StdSlots<T> {
    const EMPTY: Self = Self(Vec::new());
    #[inline]
    fn as_slice(&self) -> &[Option<T>] {
        self.0.as_slice()
    }
    #[inline]
    fn as_mut_slice(&mut self) -> &mut [Option<T>] {
        self.0.as_mut_slice()
    }
    #[inline]
    fn push_none(&mut self) -> Option<usize> {
        self.0.try_reserve(1).ok()?;
        let idx = self.0.len();
        self.0.push(None);
        Some(idx)
    }
}

impl<T> VecStorage<T> for StdVec<T> {
    const EMPTY: Self = Self(Vec::new());
    #[inline]
    fn as_slice(&self) -> &[T] {
        self.0.as_slice()
    }
    #[inline]
    fn as_mut_slice(&mut self) -> &mut [T] {
        self.0.as_mut_slice()
    }
    #[inline]
    fn clear(&mut self) {
        self.0.clear();
    }
    #[inline]
    fn try_push(&mut self, value: T) -> bool {
        if self.0.try_reserve(1).is_err() {
            return false;
        }
        self.0.push(value);
        true
    }
}

impl RmAlloc for StdRmAlloc {
    type Slots<T> = StdSlots<T>;
    type Vec<T> = StdVec<T>;
}

fn rmapi_escape_call(
    node: &mut ControlNode<8, 64, StdRmAlloc>,
    call: &Call,
    top: &mut [u8],
    params: &mut Vec<u8>,
) -> i32 {
    let mut writes = UserWrites::default();
    match node.prepare(call, top) {
        Step::Finish(rc) => rc,
        Step::Copy { len, .. } => {
            params.resize(params.len().max(len), 0);
            node.execute(call, top, &mut params[..len], &mut writes)
        }
    }
}

fn rmapi_word(bytes: &[u8], off: usize) -> u32 {
    u32::from_le_bytes(bytes[off..off + 4].try_into().unwrap())
}

fn rmapi_escape_full_call(
    node: &mut ControlNode<8, 64, StdRmAlloc>,
    os: &mut dyn OsMemory,
    engine: &mut dyn RmEngine,
    call: &Call,
    top: &mut [u8],
    params: &mut Vec<u8>,
) -> i32 {
    let mut writes = UserWrites::default();
    match node.prepare(call, top) {
        Step::Finish(rc) => rc,
        Step::Copy { len, .. } => {
            params.resize(params.len().max(len), 0);
            node.execute_full(os, engine, call, top, &mut params[..len], &mut [], &mut writes)
        }
    }
}

struct BridgeOs {
    next_token: u64,
    next_addr: u64,
}

impl Default for BridgeOs {
    fn default() -> Self {
        Self {
            next_token: 1,
            next_addr: 0xec00_0000,
        }
    }
}

impl OsMemory for BridgeOs {
    fn alloc_pages(
        &mut self,
        _gpu: u32,
        _pages: u64,
        _align: u64,
        _contiguous: bool,
        _cache: u32,
        _node: i32,
    ) -> Result<OsToken, NvStatus> {
        let tok = self.next_token;
        self.next_token += 1;
        Ok(tok)
    }
    fn free_pages(&mut self, _: u32, _: OsToken, _: u64, _: bool, _: u32) {}
    fn kernel_map(&mut self, _: u32, _: OsToken, _: u64) -> Result<(), NvStatus> {
        Ok(())
    }
    fn kernel_unmap(&mut self, _: u32, _: OsToken) {}
    fn user_map(&mut self, _: OsToken, _: u64, _: u32, size: u64, _: u32) -> Result<u64, NvStatus> {
        let addr = self.next_addr;
        self.next_addr += size.max(0x1000).next_multiple_of(0x1000);
        Ok(addr)
    }
    fn user_unmap(&mut self, _: OsToken, _: u64) {}
    fn match_offset(&mut self, _: OsToken, _: u64) -> Option<u64> {
        Some(0)
    }
    fn add_context(&mut self, _: &MappingContext) -> NvStatus {
        NvStatus::OK
    }
    fn lock_user_pages(&mut self, _: u64, _: u64, _: bool) -> Result<OsToken, NvStatus> {
        let tok = self.next_token;
        self.next_token += 1;
        Ok(tok)
    }
    fn unlock_user_pages(&mut self, _: OsToken, _: u64, _: bool) {}
    fn lookup_user_io(&mut self, _: u64, _: u64) -> NvStatus {
        rm_status::INVALID_ADDRESS
    }
    fn register_user_pages(&mut self, _: u32, _: OsToken, _: u64, _: bool) -> Result<OsToken, NvStatus> {
        let tok = self.next_token;
        self.next_token += 1;
        Ok(tok)
    }
    fn unregister_user_pages(&mut self, _: u32, _: OsToken, _: u64) {}
    fn reserve_page_tables(&mut self, _: u32, _: u64, _: u64) -> NvStatus {
        NvStatus::OK
    }
    fn flush_gpu_cache(&mut self, _: u32) {}
    fn map_video(&mut self, _: u32, _: u64, _: u64, _: i32) -> Result<u64, NvStatus> {
        Err(NvStatus(0x56))
    }
    fn unmap_video(&mut self, _: u32, _: u64) {}
    fn map_register(
        &mut self,
        _: u32,
        offset: u64,
        _size: u64,
        _write_only: bool,
        _descriptor: i32,
    ) -> Result<u64, NvStatus> {
        Ok(0xec00_0000 + offset)
    }
    fn kernel_write(&mut self, _: u32, _: OsToken, _: u64, _: &[u8]) -> NvStatus {
        NvStatus::OK
    }
}

struct BridgeEngine {
    next_phys: u64,
    next_method_buf: u64,
}

impl Default for BridgeEngine {
    fn default() -> Self {
        Self {
            next_phys: 0x10_0000,
            next_method_buf: 0x20_0000,
        }
    }
}

impl RmEngine for BridgeEngine {
    fn present(&self, _: u32) -> bool {
        true
    }
    fn kernel_ids(&mut self, _: u32) -> KernelIds {
        KernelIds {
            channel_blocks: 0b11,
            groups: 0,
            channels: 0x1000,
        }
    }
    fn engine_runlist(&mut self, _: u32, engine: u32) -> Option<u32> {
        if engine == rm_channel::ENGINE_GR0
            || (rm_channel::ENGINE_COPY0..rm_channel::ENGINE_COPY0 + 20).contains(&engine)
        {
            Some(0)
        } else {
            None
        }
    }
    fn ramfc_policy(&mut self, _: u32) -> RamfcPolicy {
        RamfcPolicy {
            flag_3f9: false,
            engine_mode_84c: None,
            subdevice: 0,
        }
    }
    fn timestamp(&mut self, _: u32) -> [u32; 2] {
        [0x1122_3344, 0x5566_7788]
    }
    fn dummy_page(&mut self, _: u32) -> Option<u64> {
        Some(0x8_0000)
    }
    fn method_buffers_alloc(&mut self, _: u32, _: u32) -> Result<[u64; RUNQUEUES], NvStatus> {
        let a = self.next_method_buf;
        self.next_method_buf += 0x2_0000;
        Ok([a, a + 0x1_0000])
    }
    fn method_buffers_free(&mut self, _: u32, _: u32) {}
    fn instance_alloc(&mut self, _: u32, _: u32) -> Result<Instance, NvStatus> {
        let addr = self.next_phys;
        self.next_phys += 0x4000;
        Ok(Instance {
            address: addr,
            aperture: Aperture::SystemCoherent,
        })
    }
    fn instance_free(&mut self, _: u32, _: u32, _: Instance) {}
    fn instance_begin(&mut self, _: u32, _: Instance, _: Phase) -> NvStatus {
        NvStatus::OK
    }
    fn instance_end(&mut self, _: u32, _: Instance, _: Phase) {}
    fn instance_zero(&mut self, _: u32, _: Instance, _: u32, _: u32) -> NvStatus {
        NvStatus::OK
    }
    fn instance_write(&mut self, _: u32, _: Instance, _: &[(u32, u32)]) -> NvStatus {
        NvStatus::OK
    }
    fn instance_write64(&mut self, _: u32, _: Instance, _: u32, _: u64) -> NvStatus {
        NvStatus::OK
    }
    fn instance_flush(&mut self, _: u32, _: Instance) {}
    fn instance_modify(&mut self, _: u32, _: Instance, _: u32, _: u32, _: u32) -> NvStatus {
        NvStatus::OK
    }
    fn userd_clear(&mut self, _: u32, _: u64, _: u32) -> NvStatus {
        NvStatus::OK
    }
    fn bind(&mut self, _: u32, _: u32, _: u32) -> NvStatus {
        NvStatus::OK
    }
    fn enable(&mut self, _: u32, _: u32) -> NvStatus {
        NvStatus::OK
    }
    fn disable(&mut self, _: u32, _: u32) -> NvStatus {
        NvStatus::OK
    }
    fn channel_idle(&mut self, _: u32, _: u32) {}
    fn unbind(&mut self, _: u32, _: u32) -> NvStatus {
        NvStatus::OK
    }
    fn channel_status(&mut self, _: u32, _: u32) -> u32 {
        0
    }
    fn bus_flush(&mut self, _: u32) {}
    fn runlist_flush(&mut self, _: u32) {}
    fn runlist_begin(&mut self, _: u32, _: u32) -> NvStatus {
        NvStatus::OK
    }
    fn runlist_group(&mut self, _: u32, _: [u32; 4]) -> NvStatus {
        NvStatus::OK
    }
    fn runlist_channel(&mut self, _: u32, _: [u32; 4]) -> NvStatus {
        NvStatus::OK
    }
    fn runlist_submit(&mut self, _: u32, _: u32) -> NvStatus {
        NvStatus::OK
    }
    fn timeslice_fields(&mut self, _: u32, _: u64) -> Result<(u8, u8), NvStatus> {
        Ok((rm_channel::DEFAULT_TIMESLICE_TIMEOUT, rm_channel::DEFAULT_TIMESLICE_SCALE))
    }
    fn set_timeslice(&mut self, _: u32, _: Option<u32>, _: u32, _: u64) -> NvStatus {
        NvStatus::OK
    }
    fn preempt_group(&mut self, _: u32, _: u32, _: bool, _: Option<u32>) -> NvStatus {
        NvStatus::OK
    }
    fn gr_object_alloc(&mut self, _: u32, _: &GrObject) -> NvStatus {
        NvStatus::OK
    }
    fn gr_object_free(&mut self, _: u32, _: &GrObject) {}
    fn gr_context_buffers(&mut self, _: u32, _: u32, _: &mut [ContextBuffer; 16]) -> Result<usize, NvStatus> {
        Ok(0)
    }
}

fn rmapi_rm_control(
    node: &mut ControlNode<8, 64, StdRmAlloc>,
    who: &Caller,
    client: u32,
    object: u32,
    cmd: u32,
    params: &mut Vec<u8>,
) -> Result<NvStatus, String> {
    let ctl = RmControl {
        h_client: client,
        h_object: object,
        cmd,
        flags: 0,
        params: 0x1000,
        params_size: params.len() as u32,
        status: 0,
    };
    let mut top = [0u8; RmControl::SIZE];
    ctl.encode(&mut top)
        .map_err(|e| format!("RmControl::encode failed: {e:?}"))?;
    let call = Call {
        caller: *who,
        escape: escape::RM_CONTROL,
        control_node: true,
    };
    let rc = rmapi_escape_call(node, &call, &mut top, params);
    if rc != 0 {
        return Err(format!("RM_CONTROL(0x{cmd:08x}) ioctl rc={rc}"));
    }
    let out = RmControl::decode(&top)
        .map_err(|e| format!("RmControl::decode failed: {e:?}"))?;
    Ok(NvStatus(out.status))
}

fn run_gate7(chars: &GpuCharsSummary) -> Result<(), String> {
    let mut node = Box::new(ControlNode::<8, 64, StdRmAlloc>::new());
    let boot0 = ((chars.arch >> 4) << 24) | ((chars.impl_ & 0xf) << 20) | (chars.rev & 0xff);
    let mut facts = GpuFacts::new(boot0, 0x15b0_10de, 0x15b0_10de, (chars.rev & 0xff) as u8);
    let tpc_mask = if chars.num_tpc_per_gpc == 0 || chars.num_tpc_per_gpc >= 32 {
        0xf
    } else {
        (1u32 << chars.num_tpc_per_gpc) - 1
    };
    facts.gr_fs = Some(GrFloorsweeping {
        gpc_mask: chars.gpc_mask,
        tpc_masks: [tpc_mask, 0, 0, 0, 0, 0, 0, 0],
    });

    let gpu = Gpu {
        card: CardInfo {
            valid: 0,
            pci_info: PciInfo {
                domain: 0,
                bus: 0,
                slot: 0,
                function: 0,
                vendor_id: 0x10de,
                device_id: 0x15b0,
            },
            gpu_id: GV11B_CHIP_ID,
            interrupt_line: 0,
            reg_address: 0x1700_0000,
            reg_size: 0x0100_0000,
            fb_address: 0,
            fb_size: 0,
            minor_number: 0,
            dev_name: [0; 10],
        },
        extra: 0,
        excluded: false,
        attached: None,
        facts: Some(facts),
        opens: 0,
    };
    node.gpus
        .add(gpu)
        .map_err(|e| format!("GpuTable::add failed: {e}"))?;

    // 1. NV_ESC_CARD_INFO on control node
    let who = Caller {
        owner: 0x1000,
        pid: 1,
        admin: false,
        gpu_access: 1,
        pinned: false,
    };
    let mut card_buf = [0u8; CardInfo::SIZE];
    let rc = rmapi_escape_call(
        &mut node,
        &Call {
            caller: who,
            escape: system::ESC_CARD_INFO,
            control_node: true,
        },
        &mut card_buf,
        &mut Vec::new(),
    );
    if rc != 0 {
        return Err(format!("NV_ESC_CARD_INFO failed: rc={rc}"));
    }
    let card = CardInfo::decode(&card_buf)
        .map_err(|e| format!("CardInfo::decode failed: {e:?}"))?;
    if card.valid != 1 || card.gpu_id != GV11B_CHIP_ID || card.pci_info.vendor_id != 0x10de {
        return Err(format!("unexpected CardInfo: {card:?}"));
    }

    // 2. Open device node and allocate client -> device (0x80) -> subdevice (0x2080)
    node.gpu_open(0)
        .map_err(|e| format!("ControlNode::gpu_open(0) failed: {e}"))?;

    let mut root_req = [0u8; 0x30];
    let rc = rmapi_escape_call(
        &mut node,
        &Call {
            caller: who,
            escape: escape::RM_ALLOC,
            control_node: true,
        },
        &mut root_req,
        &mut Vec::new(),
    );
    if rc != 0 || rmapi_word(&root_req, 40) != NvStatus::OK.0 {
        return Err(format!(
            "RM_ALLOC root client failed: rc={rc} status=0x{:x}",
            rmapi_word(&root_req, 40)
        ));
    }
    let client = rmapi_word(&root_req, 8);

    let mut dev_params = vec![0u8; 56];
    dev_params[4..8].copy_from_slice(&client.to_le_bytes());
    dev_params[48] = 2;
    let mut dev_req = [0u8; 0x30];
    dev_req[0..4].copy_from_slice(&client.to_le_bytes());
    dev_req[4..8].copy_from_slice(&client.to_le_bytes());
    dev_req[12..16].copy_from_slice(&CLASS_DEVICE.to_le_bytes());
    dev_req[16..24].copy_from_slice(&0x1000u64.to_le_bytes());
    let rc = rmapi_escape_call(
        &mut node,
        &Call {
            caller: who,
            escape: escape::RM_ALLOC,
            control_node: true,
        },
        &mut dev_req,
        &mut dev_params,
    );
    if rc != 0 || rmapi_word(&dev_req, 40) != NvStatus::OK.0 {
        return Err(format!(
            "RM_ALLOC CLASS_DEVICE failed: rc={rc} status=0x{:x}",
            rmapi_word(&dev_req, 40)
        ));
    }
    let device = rmapi_word(&dev_req, 8);

    let mut sub_params = vec![0u8; 4];
    let mut sub_req = [0u8; 0x30];
    sub_req[0..4].copy_from_slice(&client.to_le_bytes());
    sub_req[4..8].copy_from_slice(&device.to_le_bytes());
    sub_req[12..16].copy_from_slice(&CLASS_SUBDEVICE.to_le_bytes());
    sub_req[16..24].copy_from_slice(&0x1000u64.to_le_bytes());
    let rc = rmapi_escape_call(
        &mut node,
        &Call {
            caller: who,
            escape: escape::RM_ALLOC,
            control_node: true,
        },
        &mut sub_req,
        &mut sub_params,
    );
    if rc != 0 || rmapi_word(&sub_req, 40) != NvStatus::OK.0 {
        return Err(format!(
            "RM_ALLOC CLASS_SUBDEVICE failed: rc={rc} status=0x{:x}",
            rmapi_word(&sub_req, 40)
        ));
    }
    let subdevice = rmapi_word(&sub_req, 8);

    let mut bin_params = vec![0u8; 4];
    let mut bin_req = [0u8; 0x30];
    bin_req[0..4].copy_from_slice(&client.to_le_bytes());
    bin_req[4..8].copy_from_slice(&subdevice.to_le_bytes());
    bin_req[12..16].copy_from_slice(&CLASS_BINARY_API.to_le_bytes());
    bin_req[16..24].copy_from_slice(&0x1000u64.to_le_bytes());
    let rc = rmapi_escape_call(
        &mut node,
        &Call {
            caller: who,
            escape: escape::RM_ALLOC,
            control_node: true,
        },
        &mut bin_req,
        &mut bin_params,
    );
    if rc != 0 || rmapi_word(&bin_req, 40) != NvStatus::OK.0 {
        return Err(format!(
            "RM_ALLOC CLASS_BINARY_API failed: rc={rc} status=0x{:x}",
            rmapi_word(&bin_req, 40)
        ));
    }

    // 3. Client-level RM_CONTROL queries via ControlNode
    let mut p_probed = vec![0u8; 384];
    let st = rmapi_rm_control(
        &mut node,
        &who,
        client,
        client,
        rm_client::CMD_PROBED_IDS,
        &mut p_probed,
    )?;
    if st != NvStatus::OK || rmapi_word(&p_probed, 0) != GV11B_CHIP_ID {
        return Err(format!(
            "CMD_PROBED_IDS failed: {st:?} id0=0x{:x}",
            rmapi_word(&p_probed, 0)
        ));
    }

    let mut p_attached = vec![0u8; 128];
    let st = rmapi_rm_control(
        &mut node,
        &who,
        client,
        client,
        rm_client::CMD_ATTACHED_IDS,
        &mut p_attached,
    )?;
    if st != NvStatus::OK || rmapi_word(&p_attached, 0) != GV11B_CHIP_ID {
        return Err(format!(
            "CMD_ATTACHED_IDS failed: {st:?} id0=0x{:x}",
            rmapi_word(&p_attached, 0)
        ));
    }

    let mut p_id_info = vec![0u8; 32];
    p_id_info[0..4].copy_from_slice(&GV11B_CHIP_ID.to_le_bytes());
    let st = rmapi_rm_control(
        &mut node,
        &who,
        client,
        client,
        rm_client::CMD_ID_INFO_V2,
        &mut p_id_info,
    )?;
    if st != NvStatus::OK {
        return Err(format!("CMD_ID_INFO_V2 failed: {st:?}"));
    }

    // 4. Direct GV11B GpuFacts chip/floorsweeping queries via nv_rs_core::rmapi::gpu
    let gv11b_facts = node
        .gpus
        .facts_mut(GV11B_CHIP_ID)
        .ok_or_else(|| "facts_mut(GV11B) returned None".to_string())?;
    let mut p_arch = [0u8; 16];
    let st = rm_gpu::arch_info(gv11b_facts, &mut p_arch);
    let arch_out = rmapi_word(&p_arch, 0);
    let impl_out = rmapi_word(&p_arch, 4);
    let rev_out = rmapi_word(&p_arch, 8);
    if st != NvStatus::OK
        || arch_out != chars.arch
        || impl_out != chars.impl_
        || rev_out != (chars.rev & 0xff)
    {
        return Err(format!(
            "rm_gpu::arch_info mismatch: {st:?} arch=0x{arch_out:x} impl=0x{impl_out:x} rev=0x{rev_out:x}"
        ));
    }

    let gr_fs = gv11b_facts.gr_fs.expect("gr_fs populated");
    let mut p_grmgr = [0u8; 32];
    p_grmgr[0..2].copy_from_slice(&1u16.to_le_bytes()); // numQueries = 1
    p_grmgr[8..10].copy_from_slice(&1u16.to_le_bytes()); // queryType = 1 (GPC_MASK)
    let st = rm_gpu::grmgr_fs_info(&gr_fs, &mut p_grmgr);
    let gpc_mask_out = rmapi_word(&p_grmgr, 16);
    if st != NvStatus::OK || gpc_mask_out != chars.gpc_mask {
        return Err(format!(
            "rm_gpu::grmgr_fs_info mismatch: {st:?} gpc_mask=0x{gpc_mask_out:x}"
        ));
    }

    // Verify unlocked ControlNode device & subdevice RM_CONTROL handlers on 0x15b (GV11B Volta).
    let mut p_num_sub = vec![0u8; 4];
    let st_sub = rmapi_rm_control(&mut node, &who, client, device, CMD_NUM_SUBDEVICES, &mut p_num_sub)?;
    let num_sub = rmapi_word(&p_num_sub, 0);
    if st_sub != NvStatus::OK || num_sub != 1 {
        return Err(format!(
            "CMD_NUM_SUBDEVICES on 0x15b failed: {st_sub:?} count={num_sub} (expected OK, 1)"
        ));
    }

    let mut p_mfg = vec![0u8; 4];
    let st_mfg = rmapi_rm_control(
        &mut node,
        &who,
        client,
        subdevice,
        CMD_MC_GET_MANUFACTURER,
        &mut p_mfg,
    )?;
    let mfg = rmapi_word(&p_mfg, 0);
    if st_mfg != NvStatus::OK || mfg != 0x10de {
        return Err(format!(
            "CMD_MC_GET_MANUFACTURER on 0x15b failed: {st_mfg:?} mfg=0x{mfg:x} (expected OK, 0x10de)"
        ));
    }

    let mut p_sub_arch = vec![0u8; 16];
    let st_sub_arch = rmapi_rm_control(
        &mut node,
        &who,
        client,
        subdevice,
        CMD_ARCH_INFO,
        &mut p_sub_arch,
    )?;
    if st_sub_arch != NvStatus::OK
        || rmapi_word(&p_sub_arch, 0) != chars.arch
        || rmapi_word(&p_sub_arch, 4) != chars.impl_
        || rmapi_word(&p_sub_arch, 8) != (chars.rev & 0xff)
    {
        return Err(format!(
            "subdevice CMD_ARCH_INFO on 0x15b failed: {st_sub_arch:?}"
        ));
    }

    let mut va_params = vec![0u8; PARAMS_BYTES];
    va_params[4..8].copy_from_slice(&0x48u32.to_le_bytes()); // FLAG_EXTERNALLY_OWNED | FLAG_PAGE_FAULTING
    let mut va_req = [0u8; 0x30];
    va_req[0..4].copy_from_slice(&client.to_le_bytes());
    va_req[4..8].copy_from_slice(&device.to_le_bytes());
    va_req[12..16].copy_from_slice(&CLASS_VASPACE.to_le_bytes());
    va_req[16..24].copy_from_slice(&0x1000u64.to_le_bytes());
    let rc = rmapi_escape_call(
        &mut node,
        &Call {
            caller: who,
            escape: escape::RM_ALLOC,
            control_node: true,
        },
        &mut va_req,
        &mut va_params,
    );
    if rc != 0 || rmapi_word(&va_req, 40) != NvStatus::OK.0 {
        return Err(format!(
            "RM_ALLOC CLASS_VASPACE (0x90f1) on 0x15b failed: rc={rc} status=0x{:x}",
            rmapi_word(&va_req, 40)
        ));
    }
    let vaspace = rmapi_word(&va_req, 8);

    let mut p_va_caps = vec![0u8; VA_CAPS_BYTES];
    p_va_caps[164..168].copy_from_slice(&vaspace.to_le_bytes());
    let st_va_caps = rmapi_rm_control(&mut node, &who, client, device, CMD_VA_CAPS, &mut p_va_caps)?;
    let va_bits_rm = rmapi_word(&p_va_caps, 0);
    if st_va_caps != NvStatus::OK || va_bits_rm != 49 {
        return Err(format!(
            "CMD_VA_CAPS on 0x15b failed: {st_va_caps:?} vaBitCount={va_bits_rm}"
        ));
    }

    // 5. Full GV11B channel & engine RMAPI lifecycle (0xa06c -> 0x9067 -> 0xc36f -> 0xc3c0/0xc3b5/0xc361).
    let st_pdb = node.classes.set_page_directory(
        client,
        vaspace,
        Some(PageDir {
            address: 0x7_fdf6_4000,
            entries: 4,
            sysmem: true,
        }),
    );
    if st_pdb != NvStatus::OK {
        return Err(format!("set_page_directory(GV11B) failed: {st_pdb:?}"));
    }

    let mut bridge_os = BridgeOs::default();
    let mut bridge_engine = BridgeEngine::default();
    let rm_call = Call {
        caller: who,
        escape: escape::RM_ALLOC,
        control_node: true,
    };

    let mut userd_params = vec![0u8; rm_memory::PARAMS];
    userd_params[0..4].copy_from_slice(&device.to_le_bytes());
    userd_params[4..8].copy_from_slice(&0xdu32.to_le_bytes());
    userd_params[8..12].copy_from_slice(&0xc001u32.to_le_bytes());
    userd_params[24..28].copy_from_slice(&0x3a00_0000u32.to_le_bytes());
    userd_params[64..72].copy_from_slice(&0x20_0000u64.to_le_bytes());
    let mut userd_req = [0u8; 0x30];
    userd_req[0..4].copy_from_slice(&client.to_le_bytes());
    userd_req[4..8].copy_from_slice(&device.to_le_bytes());
    userd_req[12..16].copy_from_slice(&rm_memory::CLASS_SYSTEM.to_le_bytes());
    userd_req[16..24].copy_from_slice(&0x1000u64.to_le_bytes());
    let rc = rmapi_escape_full_call(
        &mut node,
        &mut bridge_os,
        &mut bridge_engine,
        &rm_call,
        &mut userd_req,
        &mut userd_params,
    );
    if rc != 0 || rmapi_word(&userd_req, 40) != NvStatus::OK.0 {
        return Err(format!(
            "RM_ALLOC CLASS_SYSTEM USERD on 0x15b failed: rc={rc} status=0x{:x}",
            rmapi_word(&userd_req, 40)
        ));
    }
    let userd_mem = rmapi_word(&userd_req, 8);

    let mut sys_params = vec![0u8; rm_memory::PARAMS];
    sys_params[0..4].copy_from_slice(&device.to_le_bytes());
    sys_params[4..8].copy_from_slice(&0xdu32.to_le_bytes());
    sys_params[8..12].copy_from_slice(&0xc001u32.to_le_bytes());
    sys_params[24..28].copy_from_slice(&0x3a00_0000u32.to_le_bytes());
    sys_params[64..72].copy_from_slice(&0x1000u64.to_le_bytes());
    let mut notif_req = [0u8; 0x30];
    notif_req[0..4].copy_from_slice(&client.to_le_bytes());
    notif_req[4..8].copy_from_slice(&device.to_le_bytes());
    notif_req[12..16].copy_from_slice(&rm_memory::CLASS_SYSTEM.to_le_bytes());
    notif_req[16..24].copy_from_slice(&0x1000u64.to_le_bytes());
    let rc = rmapi_escape_full_call(
        &mut node,
        &mut bridge_os,
        &mut bridge_engine,
        &rm_call,
        &mut notif_req,
        &mut sys_params,
    );
    if rc != 0 || rmapi_word(&notif_req, 40) != NvStatus::OK.0 {
        return Err(format!(
            "RM_ALLOC CLASS_SYSTEM notifier on 0x15b failed: rc={rc} status=0x{:x}",
            rmapi_word(&notif_req, 40)
        ));
    }
    let notifier = rmapi_word(&notif_req, 8);

    let mut grp_params = vec![0u8; rm_channel::GROUP_PARAMS];
    grp_params[12..16].copy_from_slice(&rm_channel::ENGINE_GR0.to_le_bytes());
    let mut grp_req = [0u8; 0x30];
    grp_req[0..4].copy_from_slice(&client.to_le_bytes());
    grp_req[4..8].copy_from_slice(&device.to_le_bytes());
    grp_req[12..16].copy_from_slice(&rm_channel::CLASS_GROUP.to_le_bytes());
    grp_req[16..24].copy_from_slice(&0x1000u64.to_le_bytes());
    let rc = rmapi_escape_full_call(
        &mut node,
        &mut bridge_os,
        &mut bridge_engine,
        &rm_call,
        &mut grp_req,
        &mut grp_params,
    );
    if rc != 0 || rmapi_word(&grp_req, 40) != NvStatus::OK.0 {
        return Err(format!(
            "RM_ALLOC CLASS_GROUP (0xa06c) failed: rc={rc} status=0x{:x}",
            rmapi_word(&grp_req, 40)
        ));
    }
    let tsg = rmapi_word(&grp_req, 8);

    let mut share_params = vec![0u8; rm_channel::SHARE_PARAMS];
    share_params[0..4].copy_from_slice(&vaspace.to_le_bytes());
    share_params[4..8].copy_from_slice(&rm_channel::SHARE_ASYNC.to_le_bytes());
    let mut share_req = [0u8; 0x30];
    share_req[0..4].copy_from_slice(&client.to_le_bytes());
    share_req[4..8].copy_from_slice(&tsg.to_le_bytes());
    share_req[12..16].copy_from_slice(&rm_channel::CLASS_SHARE.to_le_bytes());
    share_req[16..24].copy_from_slice(&0x1000u64.to_le_bytes());
    let rc = rmapi_escape_full_call(
        &mut node,
        &mut bridge_os,
        &mut bridge_engine,
        &rm_call,
        &mut share_req,
        &mut share_params,
    );
    if rc != 0 || rmapi_word(&share_req, 40) != NvStatus::OK.0 {
        return Err(format!(
            "RM_ALLOC CLASS_SHARE (0x9067) failed: rc={rc} status=0x{:x}",
            rmapi_word(&share_req, 40)
        ));
    }
    let share = rmapi_word(&share_req, 8);

    let mut ch_params = vec![0u8; rm_channel::CHANNEL_PARAMS];
    ch_params[0..4].copy_from_slice(&notifier.to_le_bytes());
    ch_params[4..8].copy_from_slice(&userd_mem.to_le_bytes());
    ch_params[8..16].copy_from_slice(&0x2_0040_0000u64.to_le_bytes());
    ch_params[16..20].copy_from_slice(&0x400u32.to_le_bytes());
    ch_params[24..28].copy_from_slice(&share.to_le_bytes());
    ch_params[32..36].copy_from_slice(&userd_mem.to_le_bytes());
    ch_params[64..72].copy_from_slice(&0x2000u64.to_le_bytes());
    let mut ch_req = [0u8; 0x30];
    ch_req[0..4].copy_from_slice(&client.to_le_bytes());
    ch_req[4..8].copy_from_slice(&tsg.to_le_bytes());
    ch_req[12..16].copy_from_slice(&rm_channel::CLASS_CHANNEL.to_le_bytes());
    ch_req[16..24].copy_from_slice(&0x1000u64.to_le_bytes());
    let rc = rmapi_escape_full_call(
        &mut node,
        &mut bridge_os,
        &mut bridge_engine,
        &rm_call,
        &mut ch_req,
        &mut ch_params,
    );
    if rc != 0 || rmapi_word(&ch_req, 40) != NvStatus::OK.0 {
        return Err(format!(
            "RM_ALLOC CLASS_CHANNEL (0xc36f) failed: rc={rc} status=0x{:x}",
            rmapi_word(&ch_req, 40)
        ));
    }
    let rm_ch = rmapi_word(&ch_req, 8);

    let mut comp_params = vec![0u8; 16];
    let mut comp_req = [0u8; 0x30];
    comp_req[0..4].copy_from_slice(&client.to_le_bytes());
    comp_req[4..8].copy_from_slice(&rm_ch.to_le_bytes());
    comp_req[12..16].copy_from_slice(&rm_channel::CLASS_COMPUTE.to_le_bytes());
    comp_req[16..24].copy_from_slice(&0x1000u64.to_le_bytes());
    let rc = rmapi_escape_full_call(
        &mut node,
        &mut bridge_os,
        &mut bridge_engine,
        &rm_call,
        &mut comp_req,
        &mut comp_params,
    );
    if rc != 0 || rmapi_word(&comp_req, 40) != NvStatus::OK.0 {
        return Err(format!(
            "RM_ALLOC CLASS_COMPUTE (0xc3c0) failed: rc={rc} status=0x{:x}",
            rmapi_word(&comp_req, 40)
        ));
    }
    let rm_comp = rmapi_word(&comp_req, 8);

    let mut copy_params = vec![0u8; 8];
    copy_params[4..8].copy_from_slice(&1u32.to_le_bytes());
    let mut copy_req = [0u8; 0x30];
    copy_req[0..4].copy_from_slice(&client.to_le_bytes());
    copy_req[4..8].copy_from_slice(&rm_ch.to_le_bytes());
    copy_req[12..16].copy_from_slice(&rm_channel::CLASS_COPY.to_le_bytes());
    copy_req[16..24].copy_from_slice(&0x1000u64.to_le_bytes());
    let rc = rmapi_escape_full_call(
        &mut node,
        &mut bridge_os,
        &mut bridge_engine,
        &rm_call,
        &mut copy_req,
        &mut copy_params,
    );
    if rc != 0 || rmapi_word(&copy_req, 40) != NvStatus::OK.0 {
        return Err(format!(
            "RM_ALLOC CLASS_COPY (0xc3b5) failed: rc={rc} status=0x{:x}",
            rmapi_word(&copy_req, 40)
        ));
    }
    let rm_copy = rmapi_word(&copy_req, 8);

    let mut um_req = [0u8; 0x30];
    um_req[0..4].copy_from_slice(&client.to_le_bytes());
    um_req[4..8].copy_from_slice(&subdevice.to_le_bytes());
    um_req[12..16].copy_from_slice(&rm_memory::CLASS_USERMODE.to_le_bytes());
    let rc = rmapi_escape_full_call(
        &mut node,
        &mut bridge_os,
        &mut bridge_engine,
        &rm_call,
        &mut um_req,
        &mut Vec::new(),
    );
    if rc != 0 || rmapi_word(&um_req, 40) != NvStatus::OK.0 {
        return Err(format!(
            "RM_ALLOC CLASS_USERMODE (0xc361) failed: rc={rc} status=0x{:x}",
            rmapi_word(&um_req, 40)
        ));
    }
    let rm_um = rmapi_word(&um_req, 8);

    let mut ceid_params = vec![0u8; 16];
    ceid_params[0..4].copy_from_slice(&rm_comp.to_le_bytes());
    let ctl_call = Call {
        caller: who,
        escape: escape::RM_CONTROL,
        control_node: true,
    };
    let mut ctl_top = [0u8; RmControl::SIZE];
    RmControl {
        h_client: client,
        h_object: rm_ch,
        cmd: rm_channel::CMD_CLASS_ENGINE_ID,
        flags: 0,
        params: 0x1000,
        params_size: 16,
        status: 0,
    }
    .encode(&mut ctl_top)
    .map_err(|e| format!("RmControl encode: {e:?}"))?;
    let rc = rmapi_escape_full_call(
        &mut node,
        &mut bridge_os,
        &mut bridge_engine,
        &ctl_call,
        &mut ctl_top,
        &mut ceid_params,
    );
    let ctl_out = RmControl::decode(&ctl_top).map_err(|e| format!("RmControl decode: {e:?}"))?;
    if rc != 0
        || ctl_out.status != NvStatus::OK.0
        || rmapi_word(&ceid_params, 4) != rm_channel::CLASS_COMPUTE
    {
        return Err(format!(
            "CMD_CLASS_ENGINE_ID on 0x15b failed: rc={rc} st=0x{:x} class=0x{:x}",
            ctl_out.status,
            rmapi_word(&ceid_params, 4)
        ));
    }

    let mut tok_params = vec![0u8; 4];
    RmControl {
        h_client: client,
        h_object: rm_ch,
        cmd: rm_channel::CMD_WORK_SUBMIT_TOKEN,
        flags: 0,
        params: 0x1000,
        params_size: 4,
        status: 0,
    }
    .encode(&mut ctl_top)
    .map_err(|e| format!("RmControl encode: {e:?}"))?;
    let rc = rmapi_escape_full_call(
        &mut node,
        &mut bridge_os,
        &mut bridge_engine,
        &ctl_call,
        &mut ctl_top,
        &mut tok_params,
    );
    let tok_out = RmControl::decode(&ctl_top).map_err(|e| format!("RmControl decode: {e:?}"))?;
    let work_token = rmapi_word(&tok_params, 0);
    if rc != 0 || tok_out.status != NvStatus::OK.0 || work_token != 0x10 {
        return Err(format!(
            "CMD_WORK_SUBMIT_TOKEN on 0x15b failed: rc={rc} st=0x{:x} tok=0x{work_token:x}",
            tok_out.status
        ));
    }

    node.classes.channels.set_context_bound(client, rm_ch, true);
    let mut sched_params = vec![1u8, 0u8, 0u8];
    RmControl {
        h_client: client,
        h_object: tsg,
        cmd: rm_channel::CMD_SCHEDULE,
        flags: 0,
        params: 0x1000,
        params_size: 3,
        status: 0,
    }
    .encode(&mut ctl_top)
    .map_err(|e| format!("RmControl encode: {e:?}"))?;
    let rc = rmapi_escape_full_call(
        &mut node,
        &mut bridge_os,
        &mut bridge_engine,
        &ctl_call,
        &mut ctl_top,
        &mut sched_params,
    );
    let sched_out = RmControl::decode(&ctl_top).map_err(|e| format!("RmControl decode: {e:?}"))?;
    if rc != 0 || sched_out.status != NvStatus::OK.0 {
        return Err(format!(
            "CMD_SCHEDULE (0xa06c0101) on 0x15b failed: rc={rc} st=0x{:x}",
            sched_out.status
        ));
    }

    for obj in [rm_um, rm_copy, rm_comp, rm_ch, share, tsg, notifier, userd_mem] {
        let mut free_top = [0u8; 0x10];
        free_top[0..4].copy_from_slice(&client.to_le_bytes());
        free_top[8..12].copy_from_slice(&obj.to_le_bytes());
        let free_call = Call {
            caller: who,
            escape: escape::RM_FREE,
            control_node: true,
        };
        let mut empty = Vec::new();
        let frc = rmapi_escape_full_call(
            &mut node,
            &mut bridge_os,
            &mut bridge_engine,
            &free_call,
            &mut free_top,
            &mut empty,
        );
        if frc != 0 || rmapi_word(&free_top, 12) != NvStatus::OK.0 {
            return Err(format!(
                "RM_FREE(0x{obj:x}) failed: rc={frc} st=0x{:x}",
                rmapi_word(&free_top, 12)
            ));
        }
    }

    let _ = node.close(who.owner);
    let _ = node.gpu_release(0);

    println!(
        "PASS  Gate 7: nv_rs_core::rmapi self-test NvStatus::OK (ESC_CARD_INFO gpu_id=0x{:x}, \
         RM_ALLOC 0x41/0x80/0x2080/0x2081/0x90f1/0x3e/0xa06c/0x9067/0xc36f/0xc3c0/0xc3b5/0xc361, \
         PROBED/ATTACHED_IDS=0x{:x}, device NUM_SUBDEVICES={num_sub} VA_BITS={va_bits_rm}, \
         subdevice MFG=0x{mfg:04x}, ARCH_INFO=0x{arch_out:x}/0x{impl_out:x}/0x{rev_out:x}, \
         GPC_MASK=0x{gpc_mask_out:x}, work_token=0x{work_token:x}, sysmem_userd CMD_SCHEDULE=OK, sm_72)",
        card.gpu_id,
        rmapi_word(&p_probed, 0),
    );
    Ok(())
}

fn run_gate8(chars: &GpuCharsSummary, mode: SubmitMode) -> Result<(), String> {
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
                let pat = (w as u32).wrapping_mul(0x45d9_f3b) ^ ce_tag;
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
                let expected = (w as u32).wrapping_mul(0x45d9_f3b) ^ ce_tag;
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
        (Some(b), Some(a)) => format!("CmaFree delta={} KiB ({b}->{a} KiB)", (a as i64) - (b as i64)),
        _ => "CmaFree n/a".to_string(),
    };
    println!(
        "PASS  Gate 8: concurrent VOLTA_DMA_COPY_A (0xc3b5) + VOLTA_COMPUTE_A (0xc3c0) dual-channel overlap verified ({ROUNDS}/{ROUNDS} rounds, 0 mismatches, fd_delta={fd_delta}, {cma_msg})"
    );
    Ok(())
}

struct CliConfig {
    g1: bool,
    g2: bool,
    g3: bool,
    g4: bool,
    g5: bool,
    g6: bool,
    g7: bool,
    g8: bool,
    mode: SubmitMode,
    cubins: Vec<CubinLaunch>,
    swiglu_pipeline: Option<(String, String)>,
    attention_pipeline: Option<String>,
}

fn parse_dim3(s: &str) -> Result<[u32; 3], String> {
    let parts: Vec<&str> = s.split('x').collect();
    if parts.len() != 3 {
        return Err(format!("expected XxYxZ dimension, got '{s}'"));
    }
    let x = parts[0].parse::<u32>().map_err(|_| format!("bad dim '{s}'"))?;
    let y = parts[1].parse::<u32>().map_err(|_| format!("bad dim '{s}'"))?;
    let z = parts[2].parse::<u32>().map_err(|_| format!("bad dim '{s}'"))?;
    Ok([x, y, z])
}

fn parse_args() -> Result<CliConfig, String> {
    let mut cfg = CliConfig {
        g1: false,
        g2: false,
        g3: false,
        g4: false,
        g5: false,
        g6: false,
        g7: false,
        g8: false,
        mode: SubmitMode::Auto,
        cubins: Vec::new(),
        swiglu_pipeline: None,
        attention_pipeline: None,
    };

    let args: Vec<String> = env::args().skip(1).collect();
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--gate1" => cfg.g1 = true,
            "--gate2" => cfg.g2 = true,
            "--gate3" => cfg.g3 = true,
            "--gate4" => cfg.g4 = true,
            "--gate5" => cfg.g5 = true,
            "--gate6" => cfg.g6 = true,
            "--gate7" => cfg.g7 = true,
            "--gate8" => cfg.g8 = true,
            "--usermode" => cfg.mode = SubmitMode::Usermode,
            "--submit-ioctl" => cfg.mode = SubmitMode::Ioctl,
            "--cubin" => {
                i += 1;
                let path = args
                    .get(i)
                    .ok_or_else(|| "--cubin requires a file path".to_string())?
                    .clone();
                cfg.cubins.push(CubinLaunch {
                    path,
                    kernel: None,
                    grid: None,
                    block: None,
                });
                cfg.g5 = true;
            }
            "--kernel" => {
                i += 1;
                let name = args
                    .get(i)
                    .ok_or_else(|| "--kernel requires a kernel name".to_string())?
                    .clone();
                let last = cfg
                    .cubins
                    .last_mut()
                    .ok_or_else(|| "--kernel must follow --cubin".to_string())?;
                last.kernel = Some(name);
            }
            "--grid" => {
                i += 1;
                let s = args
                    .get(i)
                    .ok_or_else(|| "--grid requires XxYxZ".to_string())?;
                let d = parse_dim3(s)?;
                let last = cfg
                    .cubins
                    .last_mut()
                    .ok_or_else(|| "--grid must follow --cubin".to_string())?;
                last.grid = Some(d);
            }
            "--block" => {
                i += 1;
                let s = args
                    .get(i)
                    .ok_or_else(|| "--block requires XxYxZ".to_string())?;
                let d = parse_dim3(s)?;
                let b = [
                    u16::try_from(d[0]).map_err(|_| "block_x > u16")?,
                    u16::try_from(d[1]).map_err(|_| "block_y > u16")?,
                    u16::try_from(d[2]).map_err(|_| "block_z > u16")?,
                ];
                let last = cfg
                    .cubins
                    .last_mut()
                    .ok_or_else(|| "--block must follow --cubin".to_string())?;
                last.block = Some(b);
            }
            "--swiglu-pipeline" => {
                i += 1;
                let gemm = args
                    .get(i)
                    .ok_or_else(|| "--swiglu-pipeline requires <gemm_cubin> <swiglu_cubin>".to_string())?
                    .clone();
                i += 1;
                let act = args
                    .get(i)
                    .ok_or_else(|| "--swiglu-pipeline requires <gemm_cubin> <swiglu_cubin>".to_string())?
                    .clone();
                cfg.swiglu_pipeline = Some((gemm, act));
            }
            "--attention-pipeline" => {
                i += 1;
                let dir = args
                    .get(i)
                    .ok_or_else(|| "--attention-pipeline requires <cubin_dir>".to_string())?
                    .clone();
                cfg.attention_pipeline = Some(dir);
            }
            "--help" | "-h" => {
                println!(
                    "Usage: nvdriver-gv11b-runner [--gate1..--gate8] [--usermode|--submit-ioctl] [--cubin <file> [--kernel <name>] [--grid XxYxZ] [--block XxYxZ]] [--swiglu-pipeline <gemm_cubin> <swiglu_cubin>] [--attention-pipeline <cubin_dir>]"
                );
                std::process::exit(0);
            }
            other => return Err(format!("unknown argument: {other}")),
        }
        i += 1;
    }

    if !cfg.g1
        && !cfg.g2
        && !cfg.g3
        && !cfg.g4
        && !cfg.g5
        && !cfg.g6
        && !cfg.g7
        && !cfg.g8
        && cfg.swiglu_pipeline.is_none()
        && cfg.attention_pipeline.is_none()
    {
        cfg.g1 = true;
        cfg.g2 = true;
        cfg.g3 = true;
        cfg.g4 = true;
        cfg.g6 = true;
        cfg.g7 = true;
        cfg.g8 = true;
    }
    Ok(cfg)
}

fn main() -> ExitCode {
    let cfg = match parse_args() {
        Ok(v) => v,
        Err(e) => {
            eprintln!("FAIL: {e}");
            return ExitCode::from(2);
        }
    };

    let need_chars = cfg.g1
        || cfg.g3
        || cfg.g4
        || cfg.g5
        || cfg.g6
        || cfg.g7
        || cfg.g8
        || cfg.swiglu_pipeline.is_some()
        || cfg.attention_pipeline.is_some();
    let chars = if need_chars {
        let ctrl_fd = match open_dev(NVGPU_DEV_CTRL_PATH, O_RDWR | O_CLOEXEC) {
            Ok(fd) => fd,
            Err(e) => {
                eprintln!("FAIL Gate 1: {e}");
                return ExitCode::from(1);
            }
        };
        let res = run_gate1(ctrl_fd);
        unsafe { close(ctrl_fd) };
        match res {
            Ok(c) => Some(c),
            Err(e) => {
                eprintln!("FAIL Gate 1: {e}");
                return ExitCode::from(1);
            }
        }
    } else {
        None
    };

    if cfg.g2 {
        if let Err(e) = run_gate2() {
            eprintln!("FAIL Gate 2: {e}");
            return ExitCode::from(1);
        }
    }

    if cfg.g3 {
        let c = chars.as_ref().expect("characteristics loaded for gate 3");
        if let Err(e) = run_gate3(c, cfg.mode) {
            eprintln!("FAIL Gate 3: {e}");
            return ExitCode::from(1);
        }
    }

    if cfg.g4 {
        let c = chars.as_ref().expect("characteristics loaded for gate 4");
        if let Err(e) = run_gate4(c, cfg.mode) {
            eprintln!("FAIL Gate 4: {e}");
            return ExitCode::from(1);
        }
    }

    if cfg.g5 {
        if cfg.cubins.is_empty() {
            eprintln!("FAIL Gate 5: --gate5 requires --cubin <file>");
            return ExitCode::from(2);
        }
        let c = chars.as_ref().expect("characteristics loaded for gate 5");
        for launch in &cfg.cubins {
            if let Err(e) = run_gate5_cubin(c, cfg.mode, launch) {
                eprintln!("FAIL Gate 5: {e}");
                return ExitCode::from(1);
            }
        }
    }

    if let Some((ref gemm_path, ref swiglu_path)) = cfg.swiglu_pipeline {
        let c = chars
            .as_ref()
            .expect("characteristics loaded for SwiGLU pipeline");
        if let Err(e) = run_swiglu_pipeline(c, cfg.mode, gemm_path, swiglu_path) {
            eprintln!("FAIL Gate 5 SwiGLU pipeline: {e}");
            return ExitCode::from(1);
        }
    }

    if let Some(ref attn_dir) = cfg.attention_pipeline {
        let c = chars
            .as_ref()
            .expect("characteristics loaded for Causal Attention pipeline");
        if let Err(e) = run_attention_pipeline(c, cfg.mode, attn_dir) {
            eprintln!("FAIL Gate 5 Causal Attention pipeline: {e}");
            return ExitCode::from(1);
        }
    }

    if cfg.g6 {
        let c = chars.as_ref().expect("characteristics loaded for gate 6");
        if let Err(e) = run_gate6(c) {
            eprintln!("FAIL Gate 6: {e}");
            return ExitCode::from(1);
        }
    }

    if cfg.g7 {
        let c = chars.as_ref().expect("characteristics loaded for gate 7");
        if let Err(e) = run_gate7(c) {
            eprintln!("FAIL Gate 7: {e}");
            return ExitCode::from(1);
        }
    }

    if cfg.g8 {
        let c = chars.as_ref().expect("characteristics loaded for gate 8");
        if let Err(e) = run_gate8(c, cfg.mode) {
            eprintln!("FAIL Gate 8: {e}");
            return ExitCode::from(1);
        }
    }

    println!("RESULT PASS: all requested GV11B bridge gates succeeded");
    ExitCode::SUCCESS
}
