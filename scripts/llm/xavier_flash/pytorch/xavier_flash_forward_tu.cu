// Xavier sm_72 experimental attention: translation unit wrapping kernels/forward.cu for the PyTorch build.
// PyTorch compiles CUDA with -D__CUDA_NO_HALF_OPERATORS__ / -D__CUDA_NO_HALF_CONVERSIONS__ / -D__CUDA_NO_HALF2_OPERATORS__
// (cmake/Dependencies.cmake); the standalone kernels were written for the default CUDA headers, so those switches are
// undefined here before the verbatim kernel source is included. kernels/ is staged byte-for-byte by apply_pytorch_integration.sh.
#undef __CUDA_NO_HALF_OPERATORS__
#undef __CUDA_NO_HALF_CONVERSIONS__
#undef __CUDA_NO_HALF2_OPERATORS__
#undef __CUDA_NO_BFLOAT16_CONVERSIONS__
#include "kernels/forward.cu"
