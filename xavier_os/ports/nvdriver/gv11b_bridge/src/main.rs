//! CLI entry point for `nvdriver-gv11b-runner` (Gates 1-8, sm_72 cubins, SwiGLU & Attention pipelines).

mod cubin;
mod dispatch;
mod gates;
mod gpu_ctx;
mod nvgpu_abi;
mod pipelines;
mod qmd;
mod rmapi_gate;
mod util;

use std::env;
use std::process::ExitCode;

use dispatch::CubinLaunch;
use gates::{run_gate1, run_gate2, run_gate3, run_gate4, run_gate6, run_gate8};
use gpu_ctx::{open_dev, SubmitMode};
use nvgpu_abi::{close, NVGPU_DEV_CTRL_PATH, O_CLOEXEC, O_RDWR};
use pipelines::{run_attention_pipeline, run_gate5_cubin, run_swiglu_pipeline};
use rmapi_gate::run_gate7;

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
    let x = parts[0]
        .parse::<u32>()
        .map_err(|_| format!("bad dim '{s}'"))?;
    let y = parts[1]
        .parse::<u32>()
        .map_err(|_| format!("bad dim '{s}'"))?;
    let z = parts[2]
        .parse::<u32>()
        .map_err(|_| format!("bad dim '{s}'"))?;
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
                    .ok_or_else(|| {
                        "--swiglu-pipeline requires <gemm_cubin> <swiglu_cubin>".to_string()
                    })?
                    .clone();
                i += 1;
                let act = args
                    .get(i)
                    .ok_or_else(|| {
                        "--swiglu-pipeline requires <gemm_cubin> <swiglu_cubin>".to_string()
                    })?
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
