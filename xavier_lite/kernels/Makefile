# SPDX-License-Identifier: Apache-2.0
CUDA_HOME ?= /usr/local/cuda-12.6
NVCC      ?= $(shell if [ -x "$(CUDA_HOME)/bin/nvcc" ]; then echo "$(CUDA_HOME)/bin/nvcc"; else command -v nvcc 2>/dev/null; fi)
CCBIN     ?= $(shell if [ -x /usr/bin/g++-12 ]; then echo "-ccbin /usr/bin/g++-12"; fi)
HDR235    ?= $(shell if [ -d /usr/local/cuda-host-headers-2.35/usr/include ]; then echo "-isystem /usr/local/cuda-host-headers-2.35/usr/include"; fi)
TARGET    := libxavier_lite_kernels.so

.PHONY: all clean

all: $(TARGET)

$(TARGET): xavier_kernels.cu
	@test -n "$(NVCC)" || { echo "nvcc not found (set CUDA_HOME or NVCC)" >&2; exit 2; }
	$(NVCC) -std=c++17 -O3 $(CCBIN) $(HDR235) -gencode arch=compute_72,code=sm_72 --shared -Xcompiler -fPIC $< -o $@

clean:
	rm -f $(TARGET)
