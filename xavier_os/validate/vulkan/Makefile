CC ?= gcc
CFLAGS ?= -O2 -Wall -Wextra -Werror
LDLIBS ?= -lvulkan -lm

all: vk_compute_smoke vk_feature_check

vk_compute_smoke: vk_compute_smoke.c
	$(CC) $(CFLAGS) $< -o $@ $(LDLIBS)

vk_feature_check: vk_feature_check.c
	$(CC) $(CFLAGS) $< -o $@ $(LDLIBS)

clean:
	rm -f vk_compute_smoke vk_feature_check
