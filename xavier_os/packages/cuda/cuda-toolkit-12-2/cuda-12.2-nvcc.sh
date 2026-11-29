# nvcc 12.2 only accepts host compilers up to gcc 12; Arch/ALARM gcc is 16.x. The `gcc12` package
# installs /usr/bin/{gcc,g++,cpp}-12. nvcc does NOT read NVCC_CCBIN (measured on the board: it ran plain `gcc`); the documented
# way to force the host compiler for every invocation, including CMake/make builds, is NVCC_APPEND_FLAGS.
# CUDAHOSTCXX is read by CMake.
export NVCC_APPEND_FLAGS="-ccbin /usr/bin/g++-12${NVCC_APPEND_FLAGS:+ $NVCC_APPEND_FLAGS}"
export CUDAHOSTCXX=/usr/bin/g++-12
export CUDAARCHS=${CUDAARCHS:-72}
