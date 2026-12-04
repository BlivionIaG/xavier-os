//! Shared library crate (`libnvdriver_cuda.so`) exporting a zero-`libcuda`
//! CUDA Driver API implementation directly over GV11B `nvgpu` + `nvmap`.

pub mod cubin;
pub mod cuda_shim;
pub mod gpu_ctx;
pub mod nvgpu_abi;
pub mod qmd;

pub use cuda_shim::*;
