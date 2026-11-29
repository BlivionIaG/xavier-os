#!/usr/bin/env bash
# Purpose: check forward/backward dropout masks against Philox vectors and the selftest CPU oracle against finite differences.
# Why: make basic RNG and oracle validation repeatable without a GPU build; this does not validate CUDA attention kernels.
# Usage: bash scripts/llm/xavier_flash/test_philox_host.sh
# Owner: Xavier OS.
set -euo pipefail
[[ $# == 0 ]] || { echo "usage: $0" >&2; exit 2; }
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/xavier-philox.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
for src in "$here/forward.cu" "$here/backward.cu"; do
  out=$work/test.cc
  cat >"$out" <<'CPP'
#include <cmath>
#include <cstdint>
#include <cstdio>
#define __device__
#define __forceinline__ inline
static unsigned __umulhi(unsigned a, unsigned b) { return static_cast<unsigned>((uint64_t(a)*b)>>32); }
static float __uint2float_rn(unsigned a) { return static_cast<float>(a); }
static float __fmaf_rn(float a, float b, float c) { return std::fma(a,b,c); }
CPP
  awk '/^struct DropoutArgs \{/ {on=1} on {print} on && /^};/ {exit}' "$src" >>"$out"
  awk '/^__device__ __forceinline__ bool dropout_keep\(/ {on=1} on {print} on && /^}/ {exit}' "$src" >>"$out"
  # Clone the function in the temporary harness and return its pre-conversion word for exact-bit checks.
  awk '
    /^__device__ __forceinline__ bool dropout_keep\(/ {on=1; sub(/bool dropout_keep/, "unsigned philox_word")}
    on && /return u > d.p;/ {sub(/return u > d.p;/, "return w;")}
    on {print}
    on && /^}/ {exit}
  ' "$src" >>"$out"
  cat >>"$out" <<'CPP'
int main() {
  struct Vector { unsigned long long seed, index; uint32_t word; };
  // Random123 Philox4x32-10 zero-key vector and independent nonzero-seed stream vectors.
  const Vector vectors[] = {
    {0,0,0x6627e8d5u}, {0,1,0xe169c58du}, {0,2,0xbc57ac4cu}, {0,3,0x9b00dbd8u},
    {0x123456789abcdef0ULL,0,0x092c9b44u}, {0x123456789abcdef0ULL,7,0x99b16edcu},
    {0xdeadbeefcafef00dULL,(1ULL<<34)+3,0xd8caa338u}
  };
  for (auto v : vectors) {
    DropoutArgs raw{v.seed, 0, 0, 1};
    if (philox_word(raw, v.index) != v.word) return 4;
    const float u = std::fma(static_cast<float>(v.word), 0x1p-32f, 0x1p-33f);
    DropoutArgs d{v.seed, 0, std::nextafter(u, -INFINITY), 1};
    if (!dropout_keep(d, v.index)) return 1;
    d.p = u; if (dropout_keep(d, v.index)) return 2;
    d.p = std::nextafter(u, INFINITY); if (dropout_keep(d, v.index)) return 3;
  }
  std::puts("PASS: exact words and threshold decisions for seven Philox reference vectors");
}
CPP
  "${CXX:-c++}" -std=c++17 -O2 "$out" -o "$work/test"
  printf '%s: ' "${src##*/}"
  "$work/test"
done

# Compile the selftest's CPU oracle unchanged and run its numerical finite-difference checks.
out=$work/oracle.cc
cat >"$out" <<'CPP'
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <vector>
CPP
awk '/^struct Rng \{/ {on=1} on {print} on && /^};/ {exit}' "$here/selftest.cu" >>"$out"
awk '/^static const double FWD_COEF / || /^static const double BWD_COEF / || /^static const double LSE_EPS / {print}' "$here/selftest.cu" >>"$out"
awk '/^static inline long long key_limit\(/ {on=1} /^\/\/ Validates the oracle itself/ {exit} on {print}' "$here/selftest.cu" >>"$out"
cat >>"$out" <<'CPP'
int main() {
  if (!oracle_dropout_selfcheck()) return 1;
  std::puts("PASS: dropout CPU oracle finite differences and masked-row checks");
}
CPP
"${CXX:-c++}" -std=c++17 -O2 "$out" -o "$work/oracle"
"$work/oracle"
