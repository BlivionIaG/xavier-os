#!/usr/bin/env bash
# fix_cuda_glibc_mathhdr.sh - make CUDA 12.6 headers compile against glibc >= 2.41.
#
# Why: CUDA 12.6's crt/math_functions.h declares rsqrt, rsqrtf, sinpi, sinpif, cospi and cospif without an
# exception specification, while current glibc declares the C23 versions with `noexcept(true)`. Every .cu file
# that includes both therefore fails with
#   "error: exception specification is incompatible with that of previous function \"sinpi\"".
# NVIDIA fixed this in later toolkits. Here all declarations of those six names in the header (the host
# `extern` declarations and the `__func__` inline declarations; the C++ `__MATH_FUNCTIONS_DECL__` overloads
# are left alone because their bodies live in math_functions.hpp)
# get `__THROW`, which is `noexcept(true)` in C++11 and later. Idempotent.
#
# Usage: sudo ./fix_cuda_glibc_mathhdr.sh [CUDA_INCLUDE_DIR]      (default /usr/local/cuda-12.6/include)
#        ./fix_cuda_glibc_mathhdr.sh --check
# Owner: OrtCuda / OpenCV CUDA build.
set -euo pipefail

CHECK=0
if [[ "${1:-}" == "--check" ]]; then
  CHECK=1
  shift
fi
INC="${1:-/usr/local/cuda-12.6/include}"
HDR="$INC/crt/math_functions.h"
HPP="$INC/crt/math_functions.hpp"
[[ -f "$HDR" ]] || { echo "no $HDR" >&2; exit 2; }
[[ -f "$HPP" ]] || { echo "no $HPP" >&2; exit 2; }

pending=$(python3 - "$HDR" "$HPP" --count <<'PY'
import re, sys
src = open(sys.argv[1]).read().split('\n')
defs = open(sys.argv[2]).read().split('\n')
names = ("rsqrt", "rsqrtf", "sinpi", "sinpif", "cospi", "cospif")
pat = re.compile(r'^(?:extern __DEVICE_FUNCTIONS_DECL__ __device_builtin__ [A-Za-z0-9_ *]+?\b(?:'
                 + "|".join(names) + r')\([^();]*\)|__func__\([A-Za-z0-9_ *]+?\b(?:'
                 + "|".join(names) + r')\([^();]*\)\));$')
n = 0
dp = re.compile(r'^__func__\([A-Za-z0-9_ *]+?\b(?:' + "|".join(names) + r')\([^();]*\)\)$')
for line in src:
    if line.startswith("__func__(") and "__THROW; /* xavier-glibc-c23-throw */" in line:
        n += 1
    elif pat.match(line) and "xavier-glibc-c23-throw" not in line:
        n += 1
for line in defs:
    if dp.match(line) and "xavier-glibc-c23-throw" not in line:
        n += 1
    elif "__THROW /* xavier-glibc-c23-throw */" in line:
        n += 1  # migration from the first (broken) .hpp patch
print(n)
PY
)

if [[ "$pending" == "0" ]]; then
  echo "already patched: $HDR"
  exit 0
fi
[[ $CHECK -eq 0 ]] || { echo "patch needed: $HDR ($pending declaration(s))"; exit 1; }
[[ -w "$HDR" ]] || { echo "need write access to $HDR (run with sudo)" >&2; exit 2; }

python3 - "$HDR" "$HPP" <<'PY'
import re, sys
path = sys.argv[1]
src = open(path).read().split('\n')
hpp_path = sys.argv[2]
hpp = open(hpp_path).read().split('\n')
names = ("rsqrt", "rsqrtf", "sinpi", "sinpif", "cospi", "cospif")
pat = re.compile(r'^(?:extern __DEVICE_FUNCTIONS_DECL__ __device_builtin__ [A-Za-z0-9_ *]+?\b(?:'
                 + "|".join(names) + r')\([^();]*\)|__func__\([A-Za-z0-9_ *]+?\b(?:'
                 + "|".join(names) + r')\([^();]*\)\));$')
changed = 0
out = []
for line in src:
    if line.startswith("__func__(") and "__THROW; /* xavier-glibc-c23-throw */" in line:
        # __THROW is not defined this late in the header; noexcept(true) is the C++ spelling
        line = line.replace(" __THROW; /* xavier-glibc-c23-throw */", " noexcept(true); /* xavier-glibc-c23-throw */")
        changed += 1
    elif pat.match(line) and "xavier-glibc-c23-throw" not in line:
        spec = " noexcept(true)" if line.startswith("__func__(") else " __THROW"
        line = line[:-1] + spec + "; /* xavier-glibc-c23-throw */"
        changed += 1
    out.append(line)
open(path, "w").write("\n".join(out))
dp = re.compile(r'^__func__\([A-Za-z0-9_ *]+?\b(?:' + "|".join(names) + r')\([^();]*\)\)$')
outd = []
for line in hpp:
    if "__THROW /* xavier-glibc-c23-throw */" in line:
        # __THROW is not defined inside math_functions.hpp; noexcept(true) is the C++ spelling
        line = line.replace(" __THROW /* xavier-glibc-c23-throw */", " noexcept(true) /* xavier-glibc-c23-throw */")
        changed += 1
    elif dp.match(line) and "xavier-glibc-c23-throw" not in line:
        line = line + " noexcept(true) /* xavier-glibc-c23-throw */"
        changed += 1
    outd.append(line)
open(hpp_path, "w").write("\n".join(outd))
print(f"patched {changed} declaration(s)/definition(s) in {path} and {hpp_path}")
PY
