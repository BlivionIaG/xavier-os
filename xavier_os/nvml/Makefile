# SPDX-License-Identifier: Apache-2.0
CUDA_INC ?= /usr/local/cuda-12.6/targets/aarch64-linux/include
CC       ?= gcc
COMMON_FLAGS := -ffile-prefix-map=$(CURDIR)=. -Wl,--build-id=none
CFLAGS   ?= -std=c11 -O2 -Wall -Wextra -Werror -pthread
LDFLAGS  ?= -ldl -pthread
ALL_CFLAGS  := $(CFLAGS) $(COMMON_FLAGS)
ALL_LDFLAGS := $(LDFLAGS) $(COMMON_FLAGS)

SONAME   := libnvidia-ml.so.1
TARGET   := build/$(SONAME)
TEST_BIN := build/test_nvml
SMI_BIN  := build/nvidia-smi

.PHONY: all clean test install

all: $(TARGET) $(TEST_BIN) $(SMI_BIN)

build:
	mkdir -p build

$(TARGET): nvml_xavier.c | build
	$(CC) $(ALL_CFLAGS) -fPIC -shared -Wl,-soname,$(SONAME) -I"$(CUDA_INC)" $< -o $@ $(ALL_LDFLAGS)
	ln -sf $(SONAME) build/libnvidia-ml.so

$(TEST_BIN): test_nvml.c $(TARGET) | build
	$(CC) $(ALL_CFLAGS) -I"$(CUDA_INC)" $< -Lbuild -lnvidia-ml -Wl,-rpath,'$$ORIGIN' $(COMMON_FLAGS) -o $@

$(SMI_BIN): nvidia_smi.c $(TARGET) | build
	$(CC) $(ALL_CFLAGS) -I"$(CUDA_INC)" $< -Lbuild -lnvidia-ml -Wl,-rpath,'$$ORIGIN' $(COMMON_FLAGS) -o $@

test: all
	LD_LIBRARY_PATH="$$PWD/build:$${LD_LIBRARY_PATH:-}" ./$(TEST_BIN)
	LD_LIBRARY_PATH="$$PWD/build:$${LD_LIBRARY_PATH:-}" ./$(SMI_BIN) -L
	LD_LIBRARY_PATH="$$PWD/build:$${LD_LIBRARY_PATH:-}" ./$(SMI_BIN) --query-gpu=name,driver_version,memory.total --format=csv,noheader,nounits
	LD_LIBRARY_PATH="$$PWD/build:$${LD_LIBRARY_PATH:-}" python3 ./test_nvml_py.py

install: $(TARGET) $(SMI_BIN)
	install -D -m 0755 $(TARGET) /usr/local/lib/$(SONAME)
	ln -sf $(SONAME) /usr/local/lib/libnvidia-ml.so
	install -D -m 0755 $(SMI_BIN) /usr/local/bin/nvidia-smi
	printf '/usr/local/lib\n' > /etc/ld.so.conf.d/90-xavier-nvml.conf
	ldconfig

clean:
	rm -rf build
