#!/usr/bin/env bash
# Purpose: install locally built CUDA 12.6, host headers and optional libraries, profilers and debugger.
# Why: keep CUDA 12.2 and the native R36 driver as the unchanged defaults (ADR 0018).
# Usage: XAVIER_HOST=xavier ./scripts/post-install/install_cuda126.sh /board/headers.pkg.tar.zst /board/toolkit.pkg.tar.zst [/board/optional.pkg.tar.zst ...]
# Paths are on the board. Owner: Xavier OS.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$HERE/../../xavier_os/ship/lib/xos-env.sh"
HOST=$(xos_need_cfg "the board's ssh alias or user@host" XAVIER_HOST XOS_BOARD_HOST)
[[ $# -ge 2 && $# -le 7 ]] || { echo "usage: $0 BOARD_HEADERS BOARD_TOOLKIT [BOARD_OPTIONAL_PACKAGE ...]" >&2; exit 2; }
for p in "$@"; do
  [[ $p == /* && $p =~ ^/[A-Za-z0-9_./+-]+$ ]] || { echo "invalid board package path: $p" >&2; exit 2; }
done
check="set -eu; a=\$(pacman -Qp '$1'); b=\$(pacman -Qp '$2'); if [ \"\${a%% *}\" != cuda-host-headers-2-35 ] || [ \"\${b%% *}\" != cuda-toolkit-12-6 ]; then echo 'expected cuda-host-headers-2-35 followed by cuda-toolkit-12-6' >&2; exit 2; fi;"
packages="'$1' '$2'"
shift 2
for p in "$@"; do
  check="$check c=\$(pacman -Qp '$p'); case \"\${c%% *}\" in cudnn-9-cuda-12-6|cuda-toolkit-12-6-extra|nsight-compute-12-6|nsight-systems-12-6|cuda-debugger-12-6) ;; *) exit 1;; esac;"
  packages="$packages '$p'"
done
ssh -o BatchMode=yes "$HOST" "$check sudo -n pacman -U --needed --noconfirm $packages"
# glibc >= 2.41 declares the C23 sinpi/cospi/rsqrt family with `noexcept(true)`; CUDA 12.6's crt/math_functions.h
# declares them without a spec, so every .cu that includes both fails to compile. Apply the idempotent fix.
scp -q "$HERE/../../xavier_os/validate/opencv/fix_cuda_glibc_mathhdr.sh" "$HOST:/var/tmp/fix_cuda_glibc_mathhdr.sh"
ssh -o BatchMode=yes "$HOST" "sudo -n bash /var/tmp/fix_cuda_glibc_mathhdr.sh /usr/local/cuda-12.6/include"
