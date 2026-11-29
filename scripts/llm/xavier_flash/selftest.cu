// xavier_flash selftest: consumer-visible GPU correctness / gradient / safety / performance
// checks for the shared C ABI
//
//   extern "C" cudaError_t xavier_fa_forward (...);
//   extern "C" cudaError_t xavier_fa_backward(...);
//
// Tensors are FP16, contiguous [batch, heads, seq, dim]; LSE is FP32 [batch, heads, seq_q];
// causal mask permits key j <= query i + seq_k - seq_q; fully masked rows give O = 0, LSE = -inf.
// GQA/MQA (xavier_fa_forward_gqa / xavier_fa_backward_gqa, heads_k | heads_q) is covered by oracle cases gqa_* / mqa_*,
// finite differences and a bitwise comparison against the plain MHA entry points on explicitly expanded K/V.
// Attention dropout (xavier_fa_{forward,backward}_dropout_gqa) is covered by the "dropout" section: Philox known answers,
// cuRAND-reference mask equivalence, kernel mask probes, a CPU oracle, determinism properties and argument validation.
// The device-resident-state variants (xavier_fa_{forward,backward}_dropout_gqa_device) are covered by the same section: the
// mask probes and the CPU oracle through the device words, bitwise equality with the by-value calls, words rewritten on the
// stream (also between forward and backward), a spin-kernel test that the calls return while the stream is blocked (no host
// synchronisation), CUDA graph capture + replay with the words changed between and inside replays, and argument validation.
// NOT covered: offset + count overflow of a device-resident offset (caller contract, deliberately not asserted), device
// pointers the GPU cannot access, concurrent mutation of the words while kernels run, framework generator glue.
// Other dtypes / framework integration are NOT covered here.
//
// Build: scripts/llm/xavier_flash/build_and_test.sh (or: nvcc -std=c++17 -O2 -gencode=arch=compute_72,code=sm_72
//   -I. selftest.cu forward.cu backward.cu -o xavier_fa_selftest). Runs with no arguments (bounded default workload).
// Run: ./xavier_fa_selftest            (full default run, no arguments needed)
//      ./xavier_fa_selftest --quick    (no performance, smaller dim sweep; for compute-sanitizer)
//      ./xavier_fa_selftest [--device N]; debugging aids: --seed --verbose --filter --no-perf --perf-shape
//      --perf-iters --strict --tol-scale
//
// Method (nothing here calls the code under test to produce its own oracle):
//  * Oracle: straightforward CPU double-precision attention + analytic backward (own code in this file).
//    The oracle itself is validated first by double-precision central finite differences, closed forms
//    (zero queries -> mean of V, LSE = log(count)) and masked-row semantics. A failing oracle aborts (exit 3).
//  * Tolerances are condition aware: every output element carries an absolute-sum bound
//    (sum of |terms| of its defining reduction, e.g. sum_j P_j |V_j| for O) so that fp16 rounding of P / dS /
//    O and fp32 logit resolution are allowed for but real errors are not. Worst (error / tolerance) is printed
//    per tensor for every case, so margin is visible; > 1 fails.
//  * Every device buffer is surrounded by 128 KiB NaN-pattern guards and filled with NaN sentinels:
//    out-of-bounds writes, unwritten outputs and modified inputs are detected; out-of-bounds reads past an
//    input tensor end/start pull NaNs into the result.
//  * Backward is run twice per case: with the GPU forward's out/lse (the real autograd path) and with
//    out/lse derived from the CPU oracle (isolates backward errors from forward errors).
//  * Everything is enqueued on an explicit non-blocking stream with pinned host staging; the host only reads
//    results after cudaStreamSynchronize. Concurrent streams (and the legacy default stream) are tested together.
//  * Gradients are additionally verified end to end on the GPU by directional central finite differences of
//    L = sum(dOut * O_gpu) along the analytic gradient direction.
//  * Performance: cudaEvent timings of forward/backward, effective TFLOP/s over unmasked pairs, a naive FP32
//    scalar GPU forward baseline (also used as full-tensor cross check), plus a full CPU-oracle check of one
//    (batch, head) slice including backward.
//
// Exit code: 0 all verified; 1 at least one failure (or pending with --strict); 2 fatal CUDA/environment
// error; 3 oracle self-check failed. The listed dimensions up to 256 must execute and pass; a rejection fails.

#include <cuda_runtime.h>
#include <cuda_fp16.h>
#include <curand_kernel.h>  // device API only (curand_init / skipahead / curand_uniform4): no libcurand linkage needed

#include <algorithm>
#include <chrono>
#include <cfloat>
#include <cmath>
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <dirent.h>
#include <exception>
#include <functional>
#include <memory>
#include <stdexcept>
#include <string>
#include <vector>

#include "xavier_flash.h"

// ---------------------------------------------------------------------------------------------------------
// basic utilities
// ---------------------------------------------------------------------------------------------------------

static std::string fmt(const char* f, ...) {
  char buf[2048];
  va_list a;
  va_start(a, f);
  vsnprintf(buf, sizeof(buf), f, a);
  va_end(a);
  return std::string(buf);
}

struct CudaFail : std::runtime_error {
  cudaError_t code;
  CudaFail(const std::string& m, cudaError_t c) : std::runtime_error(m), code(c) {}
};

#define CK(call)                                                                                    \
  do {                                                                                              \
    cudaError_t e_ck_ = (call);                                                                     \
    if (e_ck_ != cudaSuccess)                                                                       \
      throw CudaFail(std::string(#call) + " (line " + std::to_string(__LINE__) + "): " +            \
                         cudaGetErrorName(e_ck_) + ": " + cudaGetErrorString(e_ck_),                \
                     e_ck_);                                                                        \
  } while (0)

struct Rng {
  uint64_t s;
  explicit Rng(uint64_t seed) : s(seed) {}
  uint64_t next() {
    uint64_t z = (s += 0x9E3779B97F4A7C15ULL);
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ULL;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBULL;
    return z ^ (z >> 31);
  }
  double uni() { return (double)(next() >> 11) * (1.0 / 9007199254740992.0); }  // [0,1)
  double sym() { return 2.0 * uni() - 1.0; }                                    // [-1,1)
};

static uint64_t fnv1a(const std::string& s) {
  uint64_t h = 1469598103934665603ULL;
  for (size_t i = 0; i < s.size(); ++i) {
    h ^= (unsigned char)s[i];
    h *= 1099511628211ULL;
  }
  return h;
}

// Pinned host buffer (so cudaMemcpyAsync is genuinely asynchronous and ordered by the stream).
template <class T>
class Pinned {
 public:
  explicit Pinned(size_t n) : n_(n), p_(nullptr) {
    size_t bytes = (n ? n : 1) * sizeof(T);
    CK(cudaHostAlloc((void**)&p_, bytes, cudaHostAllocDefault));
    std::memset(p_, 0, bytes);
  }
  ~Pinned() {
    if (p_) cudaFreeHost(p_);
  }
  Pinned(const Pinned&) = delete;
  Pinned& operator=(const Pinned&) = delete;
  T* data() { return p_; }
  const T* data() const { return p_; }
  size_t size() const { return n_; }
  size_t bytes() const { return n_ * sizeof(T); }
  T& operator[](size_t i) { return p_[i]; }
  const T& operator[](size_t i) const { return p_[i]; }

 private:
  size_t n_;
  T* p_;
};

static const size_t kGuard = 128 * 1024;  // bytes of guard before and after every device buffer

// Device buffer with NaN-pattern guard regions. All fills / copies are stream ordered.
class DevMem {
 public:
  explicit DevMem(size_t used_bytes)
      : used_(used_bytes), alloc_(((used_bytes + 255) / 256) * 256 + 2 * kGuard), base_(nullptr) {
    CK(cudaMalloc((void**)&base_, alloc_));
  }
  ~DevMem() {
    if (base_) {
      cudaError_t e = cudaFree(base_);
      if (e != cudaSuccess) fprintf(stderr, "warning: cudaFree failed: %s\n", cudaGetErrorString(e));
    }
  }
  DevMem(const DevMem&) = delete;
  DevMem& operator=(const DevMem&) = delete;

  void* ptr() const { return base_ + kGuard; }
  template <class T>
  T* p() const {
    return reinterpret_cast<T*>(base_ + kGuard);
  }
  size_t used() const { return used_; }

  void fill_sentinel(cudaStream_t s) { CK(cudaMemsetAsync(base_, 0xFF, alloc_, s)); }  // half/float NaN
  void upload(const void* h, cudaStream_t s) {
    if (used_) CK(cudaMemcpyAsync(ptr(), h, used_, cudaMemcpyHostToDevice, s));
  }
  void download(void* h, cudaStream_t s) const {
    if (used_) CK(cudaMemcpyAsync(h, ptr(), used_, cudaMemcpyDeviceToHost, s));
  }

  bool guards_intact(cudaStream_t s, std::string& why) const {
    size_t tail_off = kGuard + used_;
    size_t tail = alloc_ - tail_off;
    std::vector<unsigned char> buf(std::max(kGuard, tail));
    CK(cudaMemcpyAsync(buf.data(), base_, kGuard, cudaMemcpyDeviceToHost, s));
    CK(cudaStreamSynchronize(s));
    for (size_t i = 0; i < kGuard; ++i)
      if (buf[i] != 0xFF) {
        why = fmt("write %zu bytes BEFORE start of buffer (%zu-byte buffer)", kGuard - i, used_);
        return false;
      }
    CK(cudaMemcpyAsync(buf.data(), base_ + tail_off, tail, cudaMemcpyDeviceToHost, s));
    CK(cudaStreamSynchronize(s));
    for (size_t i = 0; i < tail; ++i)
      if (buf[i] != 0xFF) {
        why = fmt("write at byte offset +%zu of a %zu-byte buffer (past the end)", used_ + i, used_);
        return false;
      }
    return true;
  }
  bool equals_host(const void* h, cudaStream_t s, std::string& why) const {
    if (!used_) return true;
    std::vector<unsigned char> buf(used_);
    CK(cudaMemcpyAsync(buf.data(), ptr(), used_, cudaMemcpyDeviceToHost, s));
    CK(cudaStreamSynchronize(s));
    const unsigned char* hp = (const unsigned char*)h;
    for (size_t i = 0; i < used_; ++i)
      if (buf[i] != hp[i]) {
        why = fmt("modified at byte %zu (of %zu)", i, used_);
        return false;
      }
    return true;
  }
  bool body_is_sentinel(cudaStream_t s, std::string& why) const {
    if (!used_) return true;
    std::vector<unsigned char> buf(used_);
    CK(cudaMemcpyAsync(buf.data(), ptr(), used_, cudaMemcpyDeviceToHost, s));
    CK(cudaStreamSynchronize(s));
    for (size_t i = 0; i < used_; ++i)
      if (buf[i] != 0xFF) {
        why = fmt("written at byte %zu (of %zu) although the call did not succeed", i, used_);
        return false;
      }
    return true;
  }

 private:
  size_t used_;
  size_t alloc_;
  char* base_;
};

// ---------------------------------------------------------------------------------------------------------
// global configuration / result bookkeeping
// ---------------------------------------------------------------------------------------------------------

static bool g_verbose = false;
static bool g_strict = false;
static double g_tol_scale = 1.0;
static int g_print_left = 0;

enum Status { PASS = 0, FAIL = 1, UNSUP = 2 };

struct Counters {
  int pass = 0, fail = 0, unsup = 0;
  std::vector<std::string> failed, unsupported;
};
static Counters g_cnt;

static void record(Status s, const std::string& name) {
  if (s == PASS) {
    ++g_cnt.pass;
  } else if (s == FAIL) {
    ++g_cnt.fail;
    g_cnt.failed.push_back(name);
  } else {
    ++g_cnt.unsup;
    g_cnt.unsupported.push_back(name);
  }
}

static bool is_unsupported(cudaError_t e) { return e == cudaErrorInvalidValue || e == cudaErrorNotSupported; }

// ---------------------------------------------------------------------------------------------------------
// tolerances
// ---------------------------------------------------------------------------------------------------------
// error <= REL_FP16*|ref| + COEF * absbound, absbound = sum of |terms| of the reduction (including a term
// accounting for fp32 logit/LSE resolution, LSE_EPS*|lse| per row). COEF is ~3x the worst-case fp16 rounding
// of P (forward) respectively P, dS, O (backward). Real bugs are O(1) relative errors.
static const double REL_FP16 = 2.0e-3;    // fp16 output rounding (half ulp = 4.9e-4 relative)
static const double FWD_COEF = 3.0e-3;
static const double BWD_COEF = 8.0e-3;
static const double LSE_EPS = 5.0e-7;     // fp32 resolution of logits relative to |lse|
static const double LSE_ABS = 1.0e-3;     // LSE tolerance: LSE_ABS + 5e-6*|lse|
static const double LSE_REL = 5.0e-6;
static const double TOL_FLOOR = 6.0e-8;   // smallest fp16 subnormal

// ---------------------------------------------------------------------------------------------------------
// CPU double-precision oracle (single (batch, head) slice)
// ---------------------------------------------------------------------------------------------------------

static inline long long key_limit(int i, int Sq, int Sk, bool causal) {
  // number of visible keys for query i: keys j < limit (limit <= 0 => fully masked row)
  return causal ? std::min<long long>((long long)Sk, (long long)i + (long long)Sk - (long long)Sq + 1)
                : (long long)Sk;
}

static void ref_forward_slice(const double* q, const double* k, const double* v, int Sq, int Sk, int D,
                              double scale, bool causal, double* o, double* oabs, double* lse,
                              std::vector<double>& s, const unsigned char* keep = nullptr, double dscale = 1.0) {
  s.resize(Sk > 0 ? (size_t)Sk : 1);
  for (int i = 0; i < Sq; ++i) {
    long long lim = key_limit(i, Sq, Sk, causal);
    double* oi = o + (size_t)i * D;
    double* ai = oabs + (size_t)i * D;
    if (lim <= 0) {
      for (int d = 0; d < D; ++d) {
        oi[d] = 0.0;
        ai[d] = 0.0;
      }
      lse[i] = -INFINITY;
      continue;
    }
    const double* qi = q + (size_t)i * D;
    double m = -INFINITY;
    for (long long j = 0; j < lim; ++j) {
      const double* kj = k + (size_t)j * D;
      double a = 0.0;
      for (int d = 0; d < D; ++d) a += qi[d] * kj[d];
      a *= scale;
      s[(size_t)j] = a;
      if (a > m) m = a;
    }
    double l = 0.0;
    for (long long j = 0; j < lim; ++j) {
      s[(size_t)j] = std::exp(s[(size_t)j] - m);
      l += s[(size_t)j];
    }
    for (int d = 0; d < D; ++d) {
      oi[d] = 0.0;
      ai[d] = 0.0;
    }
    for (long long j = 0; j < lim; ++j) {
      double p = s[(size_t)j] / l;  // softmax probability, always the undropped one (also for LSE)
      if (keep) p = keep[(size_t)i * (size_t)Sk + (size_t)j] ? p * dscale : 0.0;  // dropout: M * P / (1 - p_drop)
      const double* vj = v + (size_t)j * D;
      for (int d = 0; d < D; ++d) {
        oi[d] += p * vj[d];
        ai[d] += p * std::fabs(vj[d]);
      }
    }
    double ls = m + std::log(l);
    lse[i] = ls;
    double w = 1.0 + LSE_EPS * std::fabs(ls) / FWD_COEF;
    for (int d = 0; d < D; ++d) ai[d] *= w;
  }
}

// Analytic backward using the oracle's own O and LSE (double). Also returns absolute-sum bounds.
static void ref_backward_slice(const double* q, const double* k, const double* v, const double* dO,
                               const double* o, const double* lse, int Sq, int Sk, int D, double scale,
                               bool causal, double* dq, double* dk, double* dv, double* dqa, double* dka,
                               double* dva, const unsigned char* keep = nullptr, double dscale = 1.0) {
  const size_t nq = (size_t)Sq * D, nk = (size_t)Sk * D;
  std::fill(dq, dq + nq, 0.0);
  std::fill(dqa, dqa + nq, 0.0);
  std::fill(dk, dk + nk, 0.0);
  std::fill(dka, dka + nk, 0.0);
  std::fill(dv, dv + nk, 0.0);
  std::fill(dva, dva + nk, 0.0);
  const double as = std::fabs(scale);
  for (int i = 0; i < Sq; ++i) {
    long long lim = key_limit(i, Sq, Sk, causal);
    if (lim <= 0) continue;
    const double* qi = q + (size_t)i * D;
    const double* doi = dO + (size_t)i * D;
    const double* oi = o + (size_t)i * D;
    double* dqi = dq + (size_t)i * D;
    double* dqai = dqa + (size_t)i * D;
    double Di = 0.0, Dabs = 0.0;
    for (int d = 0; d < D; ++d) {
      Di += doi[d] * oi[d];
      Dabs += std::fabs(doi[d] * oi[d]);
    }
    const double w = 1.0 + LSE_EPS * std::fabs(lse[i]) / BWD_COEF;
    for (long long j = 0; j < lim; ++j) {
      const double* kj = k + (size_t)j * D;
      const double* vj = v + (size_t)j * D;
      double sdot = 0.0, dp = 0.0;
      for (int d = 0; d < D; ++d) {
        sdot += qi[d] * kj[d];
        dp += doi[d] * vj[d];
      }
      double p = std::exp(sdot * scale - lse[i]);
      if (p == 0.0) continue;
      // Dropout: dP' = M s dP, P' = M s P (s = dscale); dS = P * (dP' - D) with the UNDROPPED P; D = dO . O (dropped O).
      const double mk = keep ? (keep[(size_t)i * (size_t)Sk + (size_t)j] ? dscale : 0.0) : 1.0;
      double ds = p * (dp * mk - Di);
      double dsa = p * (std::fabs(dp) * mk + Dabs) * w;
      double* dkj = dk + (size_t)j * D;
      double* dvj = dv + (size_t)j * D;
      double* dkaj = dka + (size_t)j * D;
      double* dvaj = dva + (size_t)j * D;
      for (int d = 0; d < D; ++d) {
        dqi[d] += scale * ds * kj[d];
        dqai[d] += as * dsa * std::fabs(kj[d]);
        dkj[d] += scale * ds * qi[d];
        dkaj[d] += as * dsa * std::fabs(qi[d]);
        dvj[d] += p * mk * doi[d];
        dvaj[d] += p * mk * std::fabs(doi[d]) * w;
      }
    }
  }
}

// Validates the dropout extension of the oracle (CPU only): an all-keep mask with scale 1 reproduces the plain outputs
// exactly, the LSE never depends on the mask, and the analytic gradients match double-precision central finite
// differences of L = sum(dO * O) for a fixed random mask (dropout is linear in P for a fixed mask).
static bool oracle_dropout_selfcheck() {
  struct Cfg {
    int Sq, Sk, D;
    bool causal;
    double scale;
    double keep_prob;
  };
  const Cfg cfgs[] = {{7, 11, 5, false, 0.7, 0.6}, {9, 9, 4, true, 0.8, 0.5}, {6, 4, 3, true, -0.9, 0.7}, {3, 8, 4, false, 1.1, 0.9}};
  Rng rng(0xD20D0ULL);
  bool ok = true;
  std::vector<double> tmp;
  for (size_t ci = 0; ci < sizeof(cfgs) / sizeof(cfgs[0]); ++ci) {
    const Cfg& c = cfgs[ci];
    const size_t nq = (size_t)c.Sq * c.D, nk = (size_t)c.Sk * c.D;
    std::vector<double> q(nq), k(nk), v(nk), dO(nq);
    for (size_t i = 0; i < nq; ++i) q[i] = rng.sym();
    for (size_t i = 0; i < nk; ++i) k[i] = rng.sym();
    for (size_t i = 0; i < nk; ++i) v[i] = rng.sym();
    for (size_t i = 0; i < nq; ++i) dO[i] = rng.sym();
    std::vector<unsigned char> keep((size_t)c.Sq * c.Sk), all((size_t)c.Sq * c.Sk, 1);
    for (size_t i = 0; i < keep.size(); ++i) keep[i] = rng.uni() < c.keep_prob ? 1 : 0;
    const double dscale = 1.0 / c.keep_prob;
    std::vector<double> o0(nq), oa0(nq), l0(c.Sq), o1(nq), oa1(nq), l1(c.Sq), o2(nq), oa2(nq), l2(c.Sq);
    ref_forward_slice(q.data(), k.data(), v.data(), c.Sq, c.Sk, c.D, c.scale, c.causal, o0.data(), oa0.data(), l0.data(), tmp);
    ref_forward_slice(q.data(), k.data(), v.data(), c.Sq, c.Sk, c.D, c.scale, c.causal, o1.data(), oa1.data(), l1.data(), tmp,
                      all.data(), 1.0);
    ref_forward_slice(q.data(), k.data(), v.data(), c.Sq, c.Sk, c.D, c.scale, c.causal, o2.data(), oa2.data(), l2.data(), tmp,
                      keep.data(), dscale);
    for (size_t i = 0; i < nq; ++i)
      if (o0[i] != o1[i] || oa0[i] != oa1[i]) {
        printf("  oracle: all-keep dropout differs from plain forward (cfg %zu)\n", ci);
        ok = false;
        break;
      }
    for (int i = 0; i < c.Sq; ++i)
      if (!(l0[i] == l2[i] || (std::isinf(l0[i]) && std::isinf(l2[i])))) {
        printf("  oracle: dropout changed LSE row %d (cfg %zu)\n", i, ci);
        ok = false;
      }
    std::vector<double> gq(nq), gk(nk), gv(nk), aq(nq), ak(nk), av(nk);
    ref_backward_slice(q.data(), k.data(), v.data(), dO.data(), o2.data(), l2.data(), c.Sq, c.Sk, c.D, c.scale, c.causal,
                       gq.data(), gk.data(), gv.data(), aq.data(), ak.data(), av.data(), keep.data(), dscale);
    for (size_t i = 0; i < nq; ++i)
      if (oa2[i] + 1e-12 < std::fabs(o2[i]) || aq[i] + 1e-12 < std::fabs(gq[i])) {
        printf("  oracle: dropout abs bound smaller than value (cfg %zu)\n", ci);
        ok = false;
        break;
      }
    struct Dir {
      const char* name;
      std::vector<double>* x;
      const std::vector<double>* g;
    };
    Dir dirs[3] = {{"dQ", &q, &gq}, {"dK", &k, &gk}, {"dV", &v, &gv}};
    for (int t = 0; t < 3; ++t) {
      std::vector<double>& x = *dirs[t].x;
      const std::vector<double>& g = *dirs[t].g;
      double nrm = 0.0;
      for (size_t i = 0; i < g.size(); ++i) nrm += g[i] * g[i];
      nrm = std::sqrt(nrm);
      if (nrm < 1e-12) continue;
      const double eps = 1e-5;
      std::vector<double> save = x;
      double L[2];
      for (int sgn = 0; sgn < 2; ++sgn) {
        for (size_t i = 0; i < x.size(); ++i) x[i] = save[i] + (sgn ? -eps : eps) * g[i] / nrm;
        std::vector<double> o3(nq), oa3(nq), l3(c.Sq);
        ref_forward_slice(q.data(), k.data(), v.data(), c.Sq, c.Sk, c.D, c.scale, c.causal, o3.data(), oa3.data(), l3.data(),
                          tmp, keep.data(), dscale);
        double s = 0.0;
        for (size_t i = 0; i < nq; ++i) s += dO[i] * o3[i];
        L[sgn] = s;
      }
      x = save;
      const double fd = (L[0] - L[1]) / (2.0 * eps);
      if (std::fabs(fd - nrm) > 1e-6 * (1.0 + nrm)) {
        printf("  oracle: dropout %s finite difference mismatch cfg %zu: fd=%.10g analytic=%.10g\n", dirs[t].name, ci, fd, nrm);
        ok = false;
      }
    }
  }
  return ok;
}

// Validates the oracle itself (CPU only): finite differences in double, closed forms, masked-row semantics,
// absolute-bound consistency.
static bool oracle_selfcheck() {
  struct Cfg {
    int Sq, Sk, D;
    bool causal;
    double scale;
  };
  const Cfg cfgs[] = {{7, 11, 5, false, 0.7}, {7, 11, 5, true, 0.7}, {9, 4, 5, true, -0.9},
                      {5, 5, 3, true, 1.3},   {1, 6, 4, true, 0.5},  {6, 1, 4, true, 0.8},
                      {4, 9, 6, false, 0.0}};
  Rng rng(0xC0FFEEULL);
  bool ok = true;
  std::vector<double> tmp;
  for (size_t ci = 0; ci < sizeof(cfgs) / sizeof(cfgs[0]); ++ci) {
    const Cfg& c = cfgs[ci];
    const size_t nq = (size_t)c.Sq * c.D, nk = (size_t)c.Sk * c.D;
    std::vector<double> q(nq), k(nk), v(nk), dO(nq);
    for (size_t i = 0; i < nq; ++i) q[i] = rng.sym();
    for (size_t i = 0; i < nk; ++i) k[i] = rng.sym();
    for (size_t i = 0; i < nk; ++i) v[i] = rng.sym();
    for (size_t i = 0; i < nq; ++i) dO[i] = rng.sym();
    std::vector<double> o(nq), oa(nq), lse(c.Sq);
    ref_forward_slice(q.data(), k.data(), v.data(), c.Sq, c.Sk, c.D, c.scale, c.causal, o.data(), oa.data(),
                      lse.data(), tmp);
    std::vector<double> gq(nq), gk(nk), gv(nk), aq(nq), ak(nk), av(nk);
    ref_backward_slice(q.data(), k.data(), v.data(), dO.data(), o.data(), lse.data(), c.Sq, c.Sk, c.D,
                       c.scale, c.causal, gq.data(), gk.data(), gv.data(), aq.data(), ak.data(), av.data());
    // masked rows
    for (int i = 0; i < c.Sq; ++i) {
      if (key_limit(i, c.Sq, c.Sk, c.causal) <= 0) {
        bool zero = std::isinf(lse[i]) && lse[i] < 0;
        for (int d = 0; d < c.D; ++d) zero = zero && o[(size_t)i * c.D + d] == 0.0 && gq[(size_t)i * c.D + d] == 0.0;
        if (!zero) {
          printf("  oracle: masked row %d semantics wrong (cfg %zu)\n", i, ci);
          ok = false;
        }
      }
    }
    // abs bounds dominate values
    for (size_t i = 0; i < nq; ++i) {
      if (oa[i] + 1e-12 < std::fabs(o[i]) || aq[i] + 1e-12 < std::fabs(gq[i])) {
        printf("  oracle: abs bound smaller than value (cfg %zu)\n", ci);
        ok = false;
        break;
      }
    }
    for (size_t i = 0; i < nk; ++i) {
      if (ak[i] + 1e-12 < std::fabs(gk[i]) || av[i] + 1e-12 < std::fabs(gv[i])) {
        printf("  oracle: dK/dV abs bound smaller than value (cfg %zu)\n", ci);
        ok = false;
        break;
      }
    }
    // directional central finite differences of L = sum(dO * O)
    struct Dir {
      const char* name;
      std::vector<double>* x;
      const std::vector<double>* g;
    };
    Dir dirs[3] = {{"dQ", &q, &gq}, {"dK", &k, &gk}, {"dV", &v, &gv}};
    for (int t = 0; t < 3; ++t) {
      std::vector<double>& x = *dirs[t].x;
      const std::vector<double>& g = *dirs[t].g;
      double nrm = 0.0;
      for (size_t i = 0; i < g.size(); ++i) nrm += g[i] * g[i];
      nrm = std::sqrt(nrm);
      if (nrm < 1e-12) continue;
      const double eps = 1e-5;
      std::vector<double> save = x;
      double L[2];
      for (int sgn = 0; sgn < 2; ++sgn) {
        for (size_t i = 0; i < x.size(); ++i) x[i] = save[i] + (sgn ? -eps : eps) * g[i] / nrm;
        std::vector<double> o2(nq), oa2(nq), l2(c.Sq);
        ref_forward_slice(q.data(), k.data(), v.data(), c.Sq, c.Sk, c.D, c.scale, c.causal, o2.data(),
                          oa2.data(), l2.data(), tmp);
        double s = 0.0;
        for (size_t i = 0; i < nq; ++i) s += dO[i] * o2[i];
        L[sgn] = s;
      }
      x = save;
      double fd = (L[0] - L[1]) / (2.0 * eps);
      if (std::fabs(fd - nrm) > 1e-6 * (1.0 + nrm)) {
        printf("  oracle: %s finite difference mismatch cfg %zu: fd=%.10g analytic=%.10g\n", dirs[t].name, ci,
               fd, nrm);
        ok = false;
      }
    }
  }
  // closed form: zero queries -> uniform weights
  {
    const int Sq = 5, Sk = 9, D = 4;
    std::vector<double> q((size_t)Sq * D, 0.0), k((size_t)Sk * D), v((size_t)Sk * D), o((size_t)Sq * D),
        oa((size_t)Sq * D), lse(Sq);
    for (size_t i = 0; i < k.size(); ++i) k[i] = rng.sym();
    for (size_t i = 0; i < v.size(); ++i) v[i] = rng.sym();
    ref_forward_slice(q.data(), k.data(), v.data(), Sq, Sk, D, 0.37, true, o.data(), oa.data(), lse.data(), tmp);
    for (int i = 0; i < Sq; ++i) {
      long long lim = key_limit(i, Sq, Sk, true);
      if (lim <= 0) continue;
      if (std::fabs(lse[i] - std::log((double)lim)) > 1e-12) {
        printf("  oracle: zero-Q lse closed form mismatch row %d\n", i);
        ok = false;
      }
      for (int d = 0; d < D; ++d) {
        double mean = 0.0;
        for (long long j = 0; j < lim; ++j) mean += v[(size_t)j * D + d];
        mean /= (double)lim;
        if (std::fabs(o[(size_t)i * D + d] - mean) > 1e-12) {
          printf("  oracle: zero-Q O closed form mismatch row %d\n", i);
          ok = false;
        }
      }
    }
  }
  return oracle_dropout_selfcheck() && ok;
}

// ---------------------------------------------------------------------------------------------------------
// comparison helpers
// ---------------------------------------------------------------------------------------------------------

struct Stats {
  std::string name;
  size_t n, bad;
  double max_abs, worst, sse, ssr;
  explicit Stats(const char* nm) : name(nm), n(0), bad(0), max_abs(0), worst(0), sse(0), ssr(0) {}
  std::string brief() const {
    if (n == 0) return name + "=-";
    if (bad) return fmt("%s=FAIL(%zu/%zu bad, max|err|=%.3g)", name.c_str(), bad, n, max_abs);
    if (g_verbose)
      return fmt("%s=%.3fx[max|err| %.2e, relL2 %.2e]", name.c_str(), worst, max_abs,
                 ssr > 0 ? std::sqrt(sse / ssr) : 0.0);
    return fmt("%s=%.3fx", name.c_str(), worst);
  }
};

static void report_mismatch(const Stats& st, const std::string& tag, size_t i, int D, double g, double r,
                            double err, double tol) {
  if (g_print_left <= 0) return;
  --g_print_left;
  printf("    MISMATCH %s[%s] row=%zu col=%zu: gpu=%.9g ref=%.9g err=%.3g tol=%.3g\n", st.name.c_str(),
         tag.c_str(), i / (size_t)D, i % (size_t)D, g, r, err, tol);
}

static void cmp_half(Stats& st, const __half* g, const double* ref, const double* absb, size_t n, int D,
                     double coef, const std::string& tag) {
  for (size_t i = 0; i < n; ++i) {
    st.n++;
    float gv = __half2float(g[i]);
    double r = ref[i];
    if (!std::isfinite(gv)) {
      st.bad++;
      st.worst = INFINITY;
      report_mismatch(st, tag, i, D, (double)gv, r, INFINITY, 0.0);
      continue;
    }
    double err = std::fabs((double)gv - r);
    double tol = REL_FP16 * std::fabs(r) + coef * g_tol_scale * absb[i];
    double ratio;
    if (tol == 0.0) {
      ratio = (err == 0.0) ? 0.0 : INFINITY;  // exactly-zero expectation (fully masked rows etc.)
    } else {
      tol = std::max(tol, TOL_FLOOR);
      ratio = err / tol;
    }
    st.sse += err * err;
    st.ssr += r * r;
    st.max_abs = std::max(st.max_abs, err);
    st.worst = std::max(st.worst, ratio);
    if (ratio > 1.0) {
      st.bad++;
      report_mismatch(st, tag, i, D, (double)gv, r, err, tol);
    }
  }
}

static void cmp_lse(Stats& st, const float* g, const double* ref, size_t n, const std::string& tag) {
  for (size_t i = 0; i < n; ++i) {
    st.n++;
    float gv = g[i];
    double r = ref[i];
    if (std::isinf(r) && r < 0) {  // fully masked row: LSE must be exactly -inf
      if (!(std::isinf(gv) && gv < 0)) {
        st.bad++;
        st.worst = INFINITY;
        report_mismatch(st, tag, i, 1, (double)gv, r, INFINITY, 0.0);
      }
      continue;
    }
    if (!std::isfinite(gv)) {
      st.bad++;
      st.worst = INFINITY;
      report_mismatch(st, tag, i, 1, (double)gv, r, INFINITY, 0.0);
      continue;
    }
    double err = std::fabs((double)gv - r);
    double tol = (LSE_ABS + LSE_REL * std::fabs(r)) * g_tol_scale;
    double ratio = err / tol;
    st.sse += err * err;
    st.ssr += r * r;
    st.max_abs = std::max(st.max_abs, err);
    st.worst = std::max(st.worst, ratio);
    if (ratio > 1.0) {
      st.bad++;
      report_mismatch(st, tag, i, 1, (double)gv, r, err, tol);
    }
  }
}

// ---------------------------------------------------------------------------------------------------------
// ABI call wrappers (surface asynchronous launch errors as well)
// ---------------------------------------------------------------------------------------------------------

static cudaError_t call_fwd(const __half* q, const __half* k, const __half* v, __half* o, float* lse, int B,
                            int H, int Sq, int Sk, int D, float scale, int causal, cudaStream_t st) {
  (void)cudaGetLastError();
  cudaError_t e = xavier_fa_forward(q, k, v, o, lse, B, H, Sq, Sk, D, scale, causal, st);
  cudaError_t l = cudaGetLastError();
  return e != cudaSuccess ? e : l;
}

static cudaError_t call_bwd(const __half* q, const __half* k, const __half* v, const __half* o, const float* lse,
                            const __half* dO, __half* dq, __half* dk, __half* dv, int B, int H, int Sq, int Sk,
                            int D, float scale, int causal, cudaStream_t st) {
  (void)cudaGetLastError();
  cudaError_t e = xavier_fa_backward(q, k, v, o, lse, dO, dq, dk, dv, B, H, Sq, Sk, D, scale, causal, st);
  cudaError_t l = cudaGetLastError();
  return e != cudaSuccess ? e : l;
}

static cudaError_t call_fwd_gqa(const __half* q, const __half* k, const __half* v, __half* o, float* lse, int B,
                                int H, int Hk, int Sq, int Sk, int D, float scale, int causal, cudaStream_t st) {
  (void)cudaGetLastError();
  cudaError_t e = xavier_fa_forward_gqa(q, k, v, o, lse, B, H, Hk, Sq, Sk, D, scale, causal, st);
  cudaError_t l = cudaGetLastError();
  return e != cudaSuccess ? e : l;
}

static cudaError_t call_bwd_gqa(const __half* q, const __half* k, const __half* v, const __half* o, const float* lse,
                                const __half* dO, __half* dq, __half* dk, __half* dv, int B, int H, int Hk, int Sq,
                                int Sk, int D, float scale, int causal, cudaStream_t st) {
  (void)cudaGetLastError();
  cudaError_t e = xavier_fa_backward_gqa(q, k, v, o, lse, dO, dq, dk, dv, B, H, Hk, Sq, Sk, D, scale, causal, st);
  cudaError_t l = cudaGetLastError();
  return e != cudaSuccess ? e : l;
}

// Plain multi-head cases (Hk == H) keep exercising the original entry points; grouped cases use the GQA ones.
static cudaError_t call_fwd_hk(const __half* q, const __half* k, const __half* v, __half* o, float* lse, int B, int H,
                               int Hk, int Sq, int Sk, int D, float scale, int causal, cudaStream_t st) {
  return Hk == H ? call_fwd(q, k, v, o, lse, B, H, Sq, Sk, D, scale, causal, st)
                 : call_fwd_gqa(q, k, v, o, lse, B, H, Hk, Sq, Sk, D, scale, causal, st);
}

static cudaError_t call_bwd_hk(const __half* q, const __half* k, const __half* v, const __half* o, const float* lse,
                               const __half* dO, __half* dq, __half* dk, __half* dv, int B, int H, int Hk, int Sq,
                               int Sk, int D, float scale, int causal, cudaStream_t st) {
  return Hk == H ? call_bwd(q, k, v, o, lse, dO, dq, dk, dv, B, H, Sq, Sk, D, scale, causal, st)
                 : call_bwd_gqa(q, k, v, o, lse, dO, dq, dk, dv, B, H, Hk, Sq, Sk, D, scale, causal, st);
}

// ---------------------------------------------------------------------------------------------------------
// cases
// ---------------------------------------------------------------------------------------------------------

enum class Kind { Random, Huge, ConstUniform, ConstPeaked, ZeroQ };

struct Case {
  std::string name;
  int B, H, Sq, Sk, D;
  int Hk = 0;  // K/V heads (must divide H); 0 means Hk == H (plain multi-head attention)
  int kvh() const { return Hk ? Hk : H; }
  // (batch, K/V head) slice read by (batch, query head) slice bh; only meaningful for H > 0
  size_t kv_slice(size_t bh) const {
    const size_t g = (size_t)(H / kvh());
    return (bh / (size_t)H) * (size_t)kvh() + (bh % (size_t)H) / g;
  }
  int causal;
  float scale;
  Kind kind;
  double amp_qk, amp_v, amp_do;
  bool soft;  // rejection with cudaErrorInvalidValue/NotSupported tolerated, reported PENDING (dim > 128) unless --strict
};

static void gen_inputs(const Case& c, Rng& rng, Pinned<__half>& q, Pinned<__half>& k, Pinned<__half>& v,
                       Pinned<__half>& dO) {
  const size_t HS = (size_t)c.B * c.H;
  for (size_t i = 0; i < q.size(); ++i) {
    double x;
    switch (c.kind) {
      case Kind::ZeroQ: x = 0.0; break;
      case Kind::ConstUniform:
      case Kind::ConstPeaked: x = 60.0; break;  // exactly representable; logits 3600*D, far beyond exp overflow
      default: x = c.amp_qk * rng.sym(); break;
    }
    q[i] = __float2half_rn((float)x);
  }
  for (size_t i = 0; i < k.size(); ++i) {
    double x;
    if (c.kind == Kind::ConstUniform || c.kind == Kind::ConstPeaked) {
      size_t row = (i / (size_t)c.D) % (size_t)c.Sk;
      size_t bh = (i / ((size_t)c.D * (size_t)c.Sk));
      size_t jstar = (bh * 7 + 5) % (size_t)c.Sk;
      x = (c.kind == Kind::ConstPeaked && row == jstar) ? 61.0 : 60.0;
    } else {
      x = c.amp_qk * rng.sym();
    }
    k[i] = __float2half_rn((float)x);
  }
  (void)HS;
  for (size_t i = 0; i < v.size(); ++i) v[i] = __float2half_rn((float)(c.amp_v * rng.sym()));
  for (size_t i = 0; i < dO.size(); ++i) dO[i] = __float2half_rn((float)(c.amp_do * rng.sym()));
}

enum OpState { OP_SKIPPED, OP_OK, OP_UNSUP, OP_ERR };
static OpState op_state(cudaError_t e, bool ran) {
  if (!ran) return OP_SKIPPED;
  if (e == cudaSuccess) return OP_OK;
  return is_unsupported(e) ? OP_UNSUP : OP_ERR;
}

static void to_double(const __half* src, size_t n, std::vector<double>& dst) {
  dst.resize(n);
  for (size_t i = 0; i < n; ++i) dst[i] = (double)__half2float(src[i]);
}

struct Problem {
  Case c;
  cudaStream_t st;
  uint64_t seed;
  size_t nq, nk, nl;
  Pinned<__half> h_q, h_k, h_v, h_do, h_out, h_dq, h_dk, h_dv, h_out_r, h_dq2, h_dk2, h_dv2;
  Pinned<float> h_lse, h_lse_r;
  DevMem d_q, d_k, d_v, d_do, d_out, d_dq, d_dk, d_dv, d_out_r, d_dq2, d_dk2, d_dv2, d_lse, d_lse_r;
  std::vector<double> rq, rk, rv, rdo, ref_o, ref_oabs, ref_lse;
  cudaError_t s_fwd, s_b1, s_b2;
  bool ran_b1;

  static size_t sz_q(const Case& k) { return (size_t)k.B * k.H * k.Sq * k.D; }
  static size_t sz_k(const Case& k) { return (size_t)k.B * k.kvh() * k.Sk * k.D; }
  static size_t sz_l(const Case& k) { return (size_t)k.B * k.H * k.Sq; }

  Problem(const Case& cc, cudaStream_t stream, uint64_t sd)
      : c(cc), st(stream), seed(sd), nq(sz_q(cc)), nk(sz_k(cc)), nl(sz_l(cc)),
        h_q(nq), h_k(nk), h_v(nk), h_do(nq), h_out(nq), h_dq(nq), h_dk(nk), h_dv(nk), h_out_r(nq), h_dq2(nq),
        h_dk2(nk), h_dv2(nk), h_lse(nl), h_lse_r(nl),
        d_q(nq * 2), d_k(nk * 2), d_v(nk * 2), d_do(nq * 2), d_out(nq * 2), d_dq(nq * 2), d_dk(nk * 2),
        d_dv(nk * 2), d_out_r(nq * 2), d_dq2(nq * 2), d_dk2(nk * 2), d_dv2(nk * 2), d_lse(nl * 4),
        d_lse_r(nl * 4), s_fwd(cudaSuccess), s_b1(cudaSuccess), s_b2(cudaSuccess), ran_b1(false) {}

  // Generate inputs and the oracle forward (CPU, no GPU involvement).
  void prepare() {
    Rng rng(seed);
    gen_inputs(c, rng, h_q, h_k, h_v, h_do);
    to_double(h_q.data(), nq, rq);
    to_double(h_k.data(), nk, rk);
    to_double(h_v.data(), nk, rv);
    to_double(h_do.data(), nq, rdo);
    ref_o.assign(nq, 0.0);
    ref_oabs.assign(nq, 0.0);
    ref_lse.assign(nl, 0.0);
    std::vector<double> tmp;
    const size_t sqd = (size_t)c.Sq * c.D, skd = (size_t)c.Sk * c.D;
    for (size_t bh = 0; bh < (size_t)c.B * c.H; ++bh) {
      const size_t kv = c.kv_slice(bh);
      ref_forward_slice(rq.data() + bh * sqd, rk.data() + kv * skd, rv.data() + kv * skd, c.Sq, c.Sk, c.D,
                        (double)c.scale, c.causal != 0, ref_o.data() + bh * sqd, ref_oabs.data() + bh * sqd,
                        ref_lse.data() + bh * c.Sq, tmp);
    }
    for (size_t i = 0; i < nq; ++i) h_out_r[i] = __float2half_rn((float)ref_o[i]);
    for (size_t i = 0; i < nl; ++i) h_lse_r[i] = (float)ref_lse[i];
  }

  DevMem* all_dev(size_t i) {
    DevMem* a[] = {&d_q, &d_k, &d_v, &d_do, &d_out, &d_lse, &d_dq, &d_dk, &d_dv, &d_out_r, &d_lse_r, &d_dq2,
                   &d_dk2, &d_dv2};
    return a[i];
  }
  static const char* dev_name(size_t i) {
    static const char* n[] = {"q", "k", "v", "dout", "out", "lse", "dq", "dk", "dv", "out_ref", "lse_ref",
                              "dq(ref-in)", "dk(ref-in)", "dv(ref-in)"};
    return n[i];
  }
  static const size_t kNumDev = 14;

  // Enqueue everything (uploads, forward, backward x2, downloads) without synchronizing.
  void enqueue() {
    for (size_t i = 0; i < kNumDev; ++i) all_dev(i)->fill_sentinel(st);
    d_q.upload(h_q.data(), st);
    d_k.upload(h_k.data(), st);
    d_v.upload(h_v.data(), st);
    d_do.upload(h_do.data(), st);
    d_out_r.upload(h_out_r.data(), st);
    d_lse_r.upload(h_lse_r.data(), st);
    const __half *q = d_q.p<__half>(), *k = d_k.p<__half>(), *v = d_v.p<__half>(), *dO = d_do.p<__half>();
    s_fwd = call_fwd_hk(q, k, v, d_out.p<__half>(), d_lse.p<float>(), c.B, c.H, c.kvh(), c.Sq, c.Sk, c.D, c.scale,
                        c.causal, st);
    d_out.download(h_out.data(), st);
    d_lse.download(h_lse.data(), st);
    ran_b1 = (s_fwd == cudaSuccess);
    if (ran_b1) {
      s_b1 = call_bwd_hk(q, k, v, d_out.p<__half>(), d_lse.p<float>(), dO, d_dq.p<__half>(), d_dk.p<__half>(),
                         d_dv.p<__half>(), c.B, c.H, c.kvh(), c.Sq, c.Sk, c.D, c.scale, c.causal, st);
      d_dq.download(h_dq.data(), st);
      d_dk.download(h_dk.data(), st);
      d_dv.download(h_dv.data(), st);
    }
    s_b2 = call_bwd_hk(q, k, v, d_out_r.p<__half>(), d_lse_r.p<float>(), dO, d_dq2.p<__half>(), d_dk2.p<__half>(),
                       d_dv2.p<__half>(), c.B, c.H, c.kvh(), c.Sq, c.Sk, c.D, c.scale, c.causal, st);
    d_dq2.download(h_dq2.data(), st);
    d_dk2.download(h_dk2.data(), st);
    d_dv2.download(h_dv2.data(), st);
  }

  Status finish() {
    CK(cudaStreamSynchronize(st));  // async faults of any enqueued kernel surface here
    g_print_left = 8;
    std::vector<std::string> fails;
    const OpState sts[3] = {op_state(s_fwd, true), op_state(s_b1, ran_b1), op_state(s_b2, true)};
    const cudaError_t errs[3] = {s_fwd, s_b1, s_b2};
    const char* opn[3] = {"forward", "backward(gpu out/lse)", "backward(ref out/lse)"};
    bool any_unsup = false;
    std::string unsup_msg;
    for (int i = 0; i < 3; ++i) {
      if (sts[i] == OP_ERR)
        fails.push_back(fmt("%s returned %s: %s", opn[i], cudaGetErrorName(errs[i]), cudaGetErrorString(errs[i])));
      if (sts[i] == OP_UNSUP) {
        any_unsup = true;
        unsup_msg += fmt("%s%s -> %s", unsup_msg.empty() ? "" : "; ", opn[i], cudaGetErrorName(errs[i]));
      }
    }
    std::string why;
    // memory hygiene: guards of every buffer
    for (size_t i = 0; i < kNumDev; ++i)
      if (!all_dev(i)->guards_intact(st, why)) fails.push_back(fmt("buffer %s: %s", dev_name(i), why.c_str()));
    // inputs must not be modified by either call
    if (!d_q.equals_host(h_q.data(), st, why)) fails.push_back("input q " + why);
    if (!d_k.equals_host(h_k.data(), st, why)) fails.push_back("input k " + why);
    if (!d_v.equals_host(h_v.data(), st, why)) fails.push_back("input v " + why);
    if (!d_do.equals_host(h_do.data(), st, why)) fails.push_back("input dout " + why);
    if (!d_out.equals_host(h_out.data(), st, why)) fails.push_back("out modified by backward: " + why);
    if (!d_lse.equals_host(h_lse.data(), st, why)) fails.push_back("lse modified by backward: " + why);
    if (!d_out_r.equals_host(h_out_r.data(), st, why)) fails.push_back("input out(ref) " + why);
    if (!d_lse_r.equals_host(h_lse_r.data(), st, why)) fails.push_back("input lse(ref) " + why);
    // outputs of calls that did not succeed must be untouched
    if (sts[0] != OP_OK) {
      if (!d_out.body_is_sentinel(st, why)) fails.push_back("out " + why);
      if (!d_lse.body_is_sentinel(st, why)) fails.push_back("lse " + why);
    }
    if (sts[1] != OP_OK) {
      DevMem* m[3] = {&d_dq, &d_dk, &d_dv};
      for (int i = 0; i < 3; ++i)
        if (!m[i]->body_is_sentinel(st, why)) fails.push_back("backward(1) output " + why);
    }
    if (sts[2] != OP_OK) {
      DevMem* m[3] = {&d_dq2, &d_dk2, &d_dv2};
      for (int i = 0; i < 3; ++i)
        if (!m[i]->body_is_sentinel(st, why)) fails.push_back("backward(2) output " + why);
    }

    Stats sO("O"), sL("lse"), q1("dQ"), k1("dK"), v1("dV"), q2("dQ"), k2("dK"), v2("dV");
    const bool causal = c.causal != 0;
    const size_t sqd = (size_t)c.Sq * c.D, skd = (size_t)c.Sk * c.D;
    const int Hk = c.kvh();
    const size_t G = c.H > 0 ? (size_t)(c.H / Hk) : 1;  // query heads per K/V head
    std::vector<double> gdq(sqd), gdk(skd), gdv(skd), adq(sqd), adk(skd), adv(skd);
    std::vector<double> sdk(skd), sdv(skd), sak(skd), sav(skd);  // group sums of dK / dV and their absolute bounds
    for (size_t bh = 0; bh < (size_t)c.B * c.H; ++bh) {  // forward: one slice per query head
      if (sts[0] != OP_OK) break;
      const size_t oq = bh * sqd, ol = bh * (size_t)c.Sq;
      const std::string tag = fmt("b%d,h%d", (int)(bh / c.H), (int)(bh % c.H));
      cmp_half(sO, h_out.data() + oq, ref_o.data() + oq, ref_oabs.data() + oq, sqd, c.D, FWD_COEF, tag);
      cmp_lse(sL, h_lse.data() + ol, ref_lse.data() + ol, (size_t)c.Sq, tag);
    }
    for (size_t kv = 0; kv < (size_t)c.B * Hk; ++kv) {  // backward: one group of G query heads per K/V head
      if (sts[1] != OP_OK && sts[2] != OP_OK) break;
      const size_t ok = kv * skd;
      std::fill(sdk.begin(), sdk.end(), 0.0);
      std::fill(sdv.begin(), sdv.end(), 0.0);
      std::fill(sak.begin(), sak.end(), 0.0);
      std::fill(sav.begin(), sav.end(), 0.0);
      for (size_t g = 0; g < G; ++g) {
        const size_t bh = (kv / (size_t)Hk) * (size_t)c.H + (kv % (size_t)Hk) * G + g;
        const size_t oq = bh * sqd, ol = bh * (size_t)c.Sq;
        const std::string tag = fmt("b%d,h%d", (int)(bh / c.H), (int)(bh % c.H));
        ref_backward_slice(rq.data() + oq, rk.data() + ok, rv.data() + ok, rdo.data() + oq, ref_o.data() + oq,
                           ref_lse.data() + ol, c.Sq, c.Sk, c.D, (double)c.scale, causal, gdq.data(), gdk.data(),
                           gdv.data(), adq.data(), adk.data(), adv.data());
        if (sts[1] == OP_OK) cmp_half(q1, h_dq.data() + oq, gdq.data(), adq.data(), sqd, c.D, BWD_COEF, tag);
        if (sts[2] == OP_OK) cmp_half(q2, h_dq2.data() + oq, gdq.data(), adq.data(), sqd, c.D, BWD_COEF, tag);
        for (size_t i = 0; i < skd; ++i) {
          sdk[i] += gdk[i];
          sdv[i] += gdv[i];
          sak[i] += adk[i];
          sav[i] += adv[i];
        }
      }
      // dK / dV are the group sums (error bounds add over the heads of the group)
      const std::string tag = fmt("b%d,hk%d", (int)(kv / (size_t)Hk), (int)(kv % (size_t)Hk));
      if (sts[1] == OP_OK) {
        cmp_half(k1, h_dk.data() + ok, sdk.data(), sak.data(), skd, c.D, BWD_COEF, tag);
        cmp_half(v1, h_dv.data() + ok, sdv.data(), sav.data(), skd, c.D, BWD_COEF, tag);
      }
      if (sts[2] == OP_OK) {
        cmp_half(k2, h_dk2.data() + ok, sdk.data(), sak.data(), skd, c.D, BWD_COEF, tag);
        cmp_half(v2, h_dv2.data() + ok, sdv.data(), sav.data(), skd, c.D, BWD_COEF, tag);
      }
    }
    Stats* all[8] = {&sO, &sL, &q1, &k1, &v1, &q2, &k2, &v2};
    const char* grp[8] = {"fwd O", "fwd lse", "bwd dQ", "bwd dK", "bwd dV", "bwd(ref-in) dQ", "bwd(ref-in) dK",
                          "bwd(ref-in) dV"};
    for (int i = 0; i < 8; ++i)
      if (all[i]->bad) fails.push_back(fmt("%s: %zu of %zu elements out of tolerance", grp[i], all[i]->bad, all[i]->n));

    Status result = PASS;
    if (!fails.empty()) {
      result = FAIL;
    } else if (any_unsup) {
      if (c.soft && !g_strict) {
        result = UNSUP;
      } else {
        result = FAIL;
        fails.push_back("implementation rejected a required configuration: " + unsup_msg);
      }
    }
    const char* tagstr = result == PASS ? "PASS" : (result == UNSUP ? "PENDING" : "FAIL");
    printf("[%s] %-34s B=%d H=%d Sq=%d Sk=%d D=%d %s scale=%.4g\n", tagstr, c.name.c_str(), c.B, c.H, c.Sq, c.Sk,
           c.D, causal ? "causal" : "full", (double)c.scale);
    if (result != UNSUP) {
      printf("        fwd: %s %s | bwd: %s %s %s | bwd(ref out/lse): %s %s %s   [worst err/tol, <1 passes]\n",
             sO.brief().c_str(), sL.brief().c_str(), q1.brief().c_str(), k1.brief().c_str(), v1.brief().c_str(),
             q2.brief().c_str(), k2.brief().c_str(), v2.brief().c_str());
    } else {
      printf("        NOT VERIFIED (%s)\n", unsup_msg.c_str());
    }
    for (size_t i = 0; i < fails.size(); ++i) printf("        ! %s\n", fails[i].c_str());
    return result;
  }
};

static Status run_case(const Case& c, cudaStream_t st, uint64_t base_seed) {
  Status r = FAIL;
  try {
    Problem p(c, st, base_seed ^ fnv1a(c.name));
    p.prepare();
    p.enqueue();
    r = p.finish();
  } catch (const CudaFail& e) {
    printf("[FAIL] %-34s CUDA error: %s\n", c.name.c_str(), e.what());
    r = FAIL;
  } catch (const std::exception& e) {
    printf("[FAIL] %-34s exception: %s\n", c.name.c_str(), e.what());
    r = FAIL;
  }
  record(r, c.name);
  return r;
}

static void add_pair(std::vector<Case>& v, const std::string& base, int B, int H, int Sq, int Sk, int D, bool soft,
                     Kind kind = Kind::Random, double scale = NAN, double aqk = 1.0, double av = 1.0,
                     double ado = 1.0) {
  for (int causal = 0; causal < 2; ++causal) {
    Case c;
    c.name = base + (causal ? "/causal" : "/full");
    c.B = B;
    c.H = H;
    c.Sq = Sq;
    c.Sk = Sk;
    c.D = D;
    c.causal = causal;
    c.scale = std::isnan(scale) ? (float)(1.0 / std::sqrt((double)D)) : (float)scale;
    c.kind = kind;
    c.amp_qk = aqk;
    c.amp_v = av;
    c.amp_do = ado;
    c.soft = soft;
    v.push_back(c);
  }
}

// Grouped-query / multi-query pair: same as add_pair with Hk K/V heads (Hk divides H; Hk == 1 is MQA).
static void add_gqa_pair(std::vector<Case>& v, const std::string& base, int B, int H, int Hk, int Sq, int Sk, int D,
                         bool soft, Kind kind = Kind::Random, double scale = NAN, double aqk = 1.0, double av = 1.0,
                         double ado = 1.0) {
  const size_t first = v.size();
  add_pair(v, base, B, H, Sq, Sk, D, soft, kind, scale, aqk, av, ado);
  for (size_t i = first; i < v.size(); ++i) v[i].Hk = Hk;
}

static std::vector<Case> build_cases(bool quick) {
  std::vector<Case> v;
  // required head dimensions 32/64/128; shapes cover tile tails and distinct Q/K lengths
  add_pair(v, "tiny_1x1", 1, 1, 1, 1, 64, false);
  add_pair(v, "small16", 1, 1, 16, 16, 64, false);
  add_pair(v, "tail33", 1, 2, 33, 33, 64, false);
  add_pair(v, "tail65_multihead", 2, 3, 65, 65, 64, false);
  add_pair(v, "sq_lt_sk", 1, 2, 127, 129, 64, false);
  add_pair(v, "sq_gt_sk", 1, 2, 129, 127, 64, false);
  add_pair(v, "sk_3x_sq", 2, 2, 64, 192, 64, false);
  add_pair(v, "decode_sq1", 1, 2, 1, 200, 64, false);
  add_pair(v, "single_key", 1, 2, 200, 1, 64, false);
  add_pair(v, "masked_prefix_160x40", 1, 2, 160, 40, 64, false);
  add_pair(v, "multitile_300", 1, 1, 300, 300, 64, false);
  add_pair(v, "d32_77x100", 2, 2, 77, 100, 32, false);
  add_pair(v, "d32_100x77", 1, 2, 100, 77, 32, false);
  add_pair(v, "d32_48x17", 1, 2, 48, 17, 32, false);
  add_pair(v, "d128_63x191", 1, 2, 63, 191, 128, false);
  add_pair(v, "d128_130x65", 2, 1, 130, 65, 128, false);
  add_pair(v, "d128_256", 1, 1, 256, 256, 128, false);
  // degenerate sizes (must succeed, write only what is defined)
  add_pair(v, "sk_zero_all_masked", 1, 2, 17, 0, 64, false);
  add_pair(v, "sq_zero", 1, 2, 0, 17, 64, false);
  add_pair(v, "batch_zero", 0, 2, 8, 8, 64, false);
  add_pair(v, "heads_zero", 2, 0, 8, 8, 64, false);
  // scale values
  add_pair(v, "scale_1", 1, 2, 50, 70, 64, false, Kind::Random, 1.0);
  add_pair(v, "scale_0", 1, 2, 50, 70, 64, false, Kind::Random, 0.0);
  add_pair(v, "scale_negative", 1, 2, 50, 70, 64, false, Kind::Random, -0.3);
  // magnitudes / stability
  add_pair(v, "sharp_softmax", 2, 2, 70, 90, 64, false, Kind::Random, 1.0, 4.0);
  add_pair(v, "huge_logits_d64", 2, 2, 100, 130, 64, false, Kind::Huge, 1.0, 6.0);
  add_pair(v, "huge_logits_d128", 1, 2, 70, 70, 128, false, Kind::Huge, 1.0, 6.0);
  add_pair(v, "overflow_uniform_logits", 1, 2, 50, 70, 64, false, Kind::ConstUniform, 1.0);
  add_pair(v, "overflow_peaked_logits", 2, 2, 60, 90, 64, false, Kind::ConstPeaked, 1.0);
  add_pair(v, "zero_queries", 1, 2, 40, 56, 64, false, Kind::ZeroQ, 0.37);
  add_pair(v, "large_values", 1, 2, 64, 64, 64, false, Kind::Random, NAN, 1.0, 50.0, 20.0);
  add_pair(v, "tiny_values", 1, 2, 64, 64, 64, false, Kind::Random, NAN, 1e-3, 1e-3, 1.0);
  // head dimensions 1..128 are implemented and required
  const int dims_full[] = {8, 16, 40, 48, 80, 96, 112};
  const int dims_quick[] = {16, 80};
  const int* dims = quick ? dims_quick : dims_full;
  const size_t ndims = quick ? sizeof(dims_quick) / sizeof(dims_quick[0]) : sizeof(dims_full) / sizeof(dims_full[0]);
  for (size_t i = 0; i < ndims; ++i) {
    add_pair(v, fmt("dim%d", dims[i]), 1, 2, 70, 90, dims[i], false);
    add_pair(v, fmt("dim%d_square_tail", dims[i]), 1, 1, 45, 45, dims[i], false);
  }
  const int odd_full[] = {1, 2, 7, 12, 33, 100, 127};
  const int odd_quick[] = {7, 33};
  const int* odd = quick ? odd_quick : odd_full;
  const size_t nodd = quick ? sizeof(odd_quick) / sizeof(odd_quick[0]) : sizeof(odd_full) / sizeof(odd_full[0]);
  for (size_t i = 0; i < nodd; ++i) add_pair(v, fmt("dim%d_odd", odd[i]), 1, 2, 37, 53, odd[i], false);
  // Wider tiles must execute and match the oracle; include boundaries and unaligned tails.
  const int wide_full[] = {129, 130, 136, 160, 191, 192, 193, 224, 255, 256};
  const int wide_quick[] = {129, 256};
  const int* wide = quick ? wide_quick : wide_full;
  const size_t nwide = quick ? sizeof(wide_quick) / sizeof(wide_quick[0]) : sizeof(wide_full) / sizeof(wide_full[0]);
  for (size_t i = 0; i < nwide; ++i) add_pair(v, fmt("dim%d_wide", wide[i]), 1, 2, 37, 53, wide[i], false);
  // Grouped-query / multi-query attention: K/V carry Hk < H heads; dK/dV must equal the sums over each query-head group.
  add_gqa_pair(v, "gqa_g2", 2, 4, 2, 70, 90, 64, false);
  add_gqa_pair(v, "gqa_g3_d128", 1, 6, 2, 63, 191, 128, false);
  add_gqa_pair(v, "mqa_d32_100x77", 1, 4, 1, 100, 77, 32, false);
  add_gqa_pair(v, "mqa_batched_tail65", 2, 5, 1, 65, 65, 64, false);
  add_gqa_pair(v, "gqa_multitile_300", 1, 4, 2, 300, 300, 64, false);
  add_gqa_pair(v, "gqa_sq_gt_sk", 1, 4, 2, 129, 127, 64, false);
  add_gqa_pair(v, "gqa_masked_prefix_160x40", 1, 4, 2, 160, 40, 64, false);
  add_gqa_pair(v, "gqa_decode_sq1", 1, 6, 3, 1, 200, 64, false);
  add_gqa_pair(v, "gqa_single_key", 1, 4, 2, 200, 1, 64, false);
  add_gqa_pair(v, "gqa_sk_zero", 1, 4, 2, 17, 0, 64, false);
  add_gqa_pair(v, "gqa_sq_zero", 1, 4, 2, 0, 17, 64, false);
  add_gqa_pair(v, "gqa_batch_zero", 0, 4, 2, 8, 8, 64, false);
  add_gqa_pair(v, "gqa_sharp_softmax", 2, 4, 2, 70, 90, 64, false, Kind::Random, 1.0, 4.0);
  add_gqa_pair(v, "gqa_huge_logits_d64", 1, 4, 2, 100, 130, 64, false, Kind::Huge, 1.0, 6.0);
  add_gqa_pair(v, "gqa_overflow_peaked_logits", 1, 4, 2, 60, 90, 64, false, Kind::ConstPeaked, 1.0);
  add_gqa_pair(v, "gqa_zero_queries", 1, 4, 2, 40, 56, 64, false, Kind::ZeroQ, 0.37);
  add_gqa_pair(v, "gqa_odd_dim33", 1, 4, 2, 37, 53, 33, false);
  add_gqa_pair(v, "gqa_wide160", 1, 4, 2, 37, 53, 160, false);
  add_gqa_pair(v, "gqa_wide256", 1, 4, 2, 37, 53, 256, false);
  return v;
}

// ---------------------------------------------------------------------------------------------------------
// multi-stream test: concurrent problems on different streams (+ legacy default stream), same-data runs must
// agree bitwise in forward.
// ---------------------------------------------------------------------------------------------------------

static void test_streams(uint64_t base_seed) {
  Case A;
  A.name = "streams/A";
  A.B = 2; A.H = 3; A.Sq = 130; A.Sk = 190; A.D = 64; A.causal = 1;
  A.scale = 0.125f; A.kind = Kind::Random; A.amp_qk = 1.0; A.amp_v = 1.0; A.amp_do = 1.0; A.soft = false;
  Case Bc = A;
  Bc.name = "streams/B";
  Bc.B = 1; Bc.H = 2; Bc.Sq = 77; Bc.Sk = 100; Bc.D = 32; Bc.causal = 0; Bc.scale = 0.17f;
  const uint64_t seedA = base_seed ^ 0xA11CE5ULL, seedB = base_seed ^ 0xB0B5ULL;
  cudaStream_t s1 = nullptr, s2 = nullptr, s3 = nullptr;
  try {
    CK(cudaStreamCreateWithFlags(&s1, cudaStreamNonBlocking));
    CK(cudaStreamCreateWithFlags(&s2, cudaStreamNonBlocking));
    CK(cudaStreamCreateWithFlags(&s3, cudaStreamNonBlocking));
    Case A1 = A, A3 = A, A0 = A;
    A1.name = "streams/A@s1";
    A3.name = "streams/A@s3(concurrent copy)";
    A0.name = "streams/A@legacy-default-stream";
    Case B2 = Bc;
    B2.name = "streams/B@s2";
    Problem p1(A1, s1, seedA), p2(B2, s2, seedB), p3(A3, s3, seedA), p0(A0, (cudaStream_t)0, seedA);
    p1.prepare();
    p2.prepare();
    p3.prepare();
    p0.prepare();
    p1.enqueue();  // all four are in flight at the same time before the host synchronizes anything
    p2.enqueue();
    p3.enqueue();
    p0.enqueue();
    Status r1 = p1.finish();
    record(r1, A1.name);
    record(p2.finish(), B2.name);
    record(p3.finish(), A3.name);
    record(p0.finish(), A0.name);
    // identical inputs on different streams: forward must be bitwise identical
    bool same = std::memcmp(p1.h_out.data(), p3.h_out.data(), p1.h_out.bytes()) == 0 &&
                std::memcmp(p1.h_out.data(), p0.h_out.data(), p1.h_out.bytes()) == 0 &&
                std::memcmp(p1.h_lse.data(), p3.h_lse.data(), p1.h_lse.bytes()) == 0 &&
                std::memcmp(p1.h_lse.data(), p0.h_lse.data(), p1.h_lse.bytes()) == 0;
    printf("[%s] streams: forward bitwise identical across 3 streams (same data)\n", same ? "PASS" : "FAIL");
    record(same ? PASS : FAIL, "streams/forward-bitwise-identical");
    // backward repeatability: informational (atomics based implementations may be non-deterministic)
    double md = 0.0;
    for (size_t i = 0; i < p1.nq; ++i)
      md = std::max(md, (double)std::fabs(__half2float(p1.h_dq[i]) - __half2float(p3.h_dq[i])));
    for (size_t i = 0; i < p1.nk; ++i) {
      md = std::max(md, (double)std::fabs(__half2float(p1.h_dk[i]) - __half2float(p3.h_dk[i])));
      md = std::max(md, (double)std::fabs(__half2float(p1.h_dv[i]) - __half2float(p3.h_dv[i])));
    }
    printf("[INFO] streams: backward max |difference| between two identical-data runs on different streams: %.3g (%s)\n",
           md, md == 0.0 ? "bitwise deterministic" : "non-deterministic accumulation order");
  } catch (const CudaFail& e) {
    printf("[FAIL] streams test CUDA error: %s\n", e.what());
    record(FAIL, "streams");
  } catch (const std::exception& e) {
    printf("[FAIL] streams test exception: %s\n", e.what());
    record(FAIL, "streams");
  }
  if (s1) cudaStreamDestroy(s1);
  if (s2) cudaStreamDestroy(s2);
  if (s3) cudaStreamDestroy(s3);
}

// ---------------------------------------------------------------------------------------------------------
// GPU attention holder for finite differences / performance
// ---------------------------------------------------------------------------------------------------------

struct GpuAttn {
  int B, H, Hk, Sq, Sk, D, causal;
  float scale;
  cudaStream_t st;
  size_t nq, nk, nl;
  DevMem q, k, v, o, dO, dq, dk, dv, lse;
  GpuAttn(int B_, int H_, int Sq_, int Sk_, int D_, int causal_, float scale_, cudaStream_t st_, int Hk_ = 0)
      : B(B_), H(H_), Hk(Hk_ ? Hk_ : H_), Sq(Sq_), Sk(Sk_), D(D_), causal(causal_), scale(scale_), st(st_),
        nq((size_t)B_ * H_ * Sq_ * D_), nk((size_t)B_ * Hk * Sk_ * D_), nl((size_t)B_ * H_ * Sq_), q(nq * 2),
        k(nk * 2), v(nk * 2), o(nq * 2), dO(nq * 2), dq(nq * 2), dk(nk * 2), dv(nk * 2), lse(nl * 4) {
    DevMem* all[] = {&q, &k, &v, &o, &dO, &dq, &dk, &dv, &lse};
    for (size_t i = 0; i < sizeof(all) / sizeof(all[0]); ++i) all[i]->fill_sentinel(st);
    CK(cudaStreamSynchronize(st));
  }
  cudaError_t fwd() {
    return call_fwd_hk(q.p<__half>(), k.p<__half>(), v.p<__half>(), o.p<__half>(), lse.p<float>(), B, H, Hk, Sq, Sk,
                       D, scale, causal, st);
  }
  cudaError_t bwd() {
    return call_bwd_hk(q.p<__half>(), k.p<__half>(), v.p<__half>(), o.p<__half>(), lse.p<float>(), dO.p<__half>(),
                       dq.p<__half>(), dk.p<__half>(), dv.p<__half>(), B, H, Hk, Sq, Sk, D, scale, causal, st);
  }
};

static void throw_if(cudaError_t e, const char* what) {
  if (e != cudaSuccess) throw CudaFail(std::string(what) + " returned " + cudaGetErrorName(e) + ": " + cudaGetErrorString(e), e);
}

// forward with the given host inputs, results to host (synchronizes the stream)
static void run_fwd_host(GpuAttn& g, const Pinned<__half>& hq, const Pinned<__half>& hk, const Pinned<__half>& hv,
                         Pinned<__half>& hout) {
  g.q.upload(hq.data(), g.st);
  g.k.upload(hk.data(), g.st);
  g.v.upload(hv.data(), g.st);
  g.o.fill_sentinel(g.st);
  g.lse.fill_sentinel(g.st);
  throw_if(g.fwd(), "xavier_fa_forward");
  g.o.download(hout.data(), g.st);
  CK(cudaStreamSynchronize(g.st));
}

// ---------------------------------------------------------------------------------------------------------
// finite-difference gradient test on the GPU implementation (end to end, independent of the CPU backward)
// ---------------------------------------------------------------------------------------------------------

static double fd_loss(const Pinned<__half>& out, const Pinned<__half>& dout, double& noise2) {
  double L = 0.0;
  for (size_t i = 0; i < out.size(); ++i) {
    double o = (double)__half2float(out[i]), d = (double)__half2float(dout[i]);
    L += d * o;
    double e = d * std::fabs(o) * (1.0 / 2048.0);  // worst-case fp16 rounding of O times dOut
    noise2 += e * e;
  }
  return L;
}

static void test_fd(uint64_t base_seed, cudaStream_t st) {
  struct Cfg {
    int B, H, Sq, Sk, D, causal;
    float scale;
    int Hk;  // K/V heads, 0 = H
  };
  const Cfg cfgs[] = {{1, 2, 12, 20, 32, 0, 0.5f}, {1, 2, 12, 20, 32, 1, 0.5f}, {1, 2, 20, 12, 32, 1, 0.5f},
                      {1, 1, 24, 24, 64, 1, 0.25f}, {1, 4, 12, 20, 32, 0, 0.5f, 2}, {1, 4, 20, 12, 32, 1, 0.5f, 1}};
  for (size_t ci = 0; ci < sizeof(cfgs) / sizeof(cfgs[0]); ++ci) {
    const Cfg& c = cfgs[ci];
    std::string base = fmt("fd/B%d_H%d_Sq%d_Sk%d_D%d_%s", c.B, c.H, c.Sq, c.Sk, c.D, c.causal ? "causal" : "full");
    if (c.Hk) base += fmt("_Hk%d", c.Hk);
    try {
      GpuAttn g(c.B, c.H, c.Sq, c.Sk, c.D, c.causal, c.scale, st, c.Hk);
      Rng rng(base_seed ^ fnv1a(base));
      Pinned<__half> hq(g.nq), hk(g.nk), hv(g.nk), hdo(g.nq), hout(g.nq), hdq(g.nq), hdk(g.nk), hdv(g.nk);
      for (size_t i = 0; i < g.nq; ++i) hq[i] = __float2half_rn((float)rng.sym());
      for (size_t i = 0; i < g.nk; ++i) hk[i] = __float2half_rn((float)rng.sym());
      for (size_t i = 0; i < g.nk; ++i) hv[i] = __float2half_rn((float)rng.sym());
      for (size_t i = 0; i < g.nq; ++i) hdo[i] = __float2half_rn((float)rng.sym());
      // analytic gradients from the GPU backward
      run_fwd_host(g, hq, hk, hv, hout);
      g.dO.upload(hdo.data(), st);
      g.dq.fill_sentinel(st);
      g.dk.fill_sentinel(st);
      g.dv.fill_sentinel(st);
      throw_if(g.bwd(), "xavier_fa_backward");
      g.dq.download(hdq.data(), st);
      g.dk.download(hdk.data(), st);
      g.dv.download(hdv.data(), st);
      CK(cudaStreamSynchronize(st));

      Pinned<__half>* xs[3] = {&hq, &hk, &hv};
      Pinned<__half>* gs[3] = {&hdq, &hdk, &hdv};
      const char* nm[3] = {"dQ", "dK", "dV"};
      const double radius = 0.1;  // L2 norm of the half-perturbation of the tensor (|delta x| ~ 2*radius)
      for (int t = 0; t < 3; ++t) {
        const size_t n = xs[t]->size();
        double nrm = 0.0;
        bool finite = true;
        for (size_t i = 0; i < n; ++i) {
          double gv = (double)__half2float((*gs[t])[i]);
          if (!std::isfinite(gv)) finite = false;
          nrm += gv * gv;
        }
        nrm = std::sqrt(nrm);
        std::string name = base + "/" + nm[t];
        if (!finite || nrm == 0.0) {
          printf("[FAIL] %s: gradient %s\n", name.c_str(), finite ? "is identically zero" : "contains non-finite values");
          record(FAIL, name);
          continue;
        }
        Pinned<__half> xp(n), xm(n);
        double pred = 0.0;
        for (size_t i = 0; i < n; ++i) {
          double gv = (double)__half2float((*gs[t])[i]);
          double x = (double)__half2float((*xs[t])[i]);
          xp[i] = __float2half_rn((float)(x + radius * gv / nrm));
          xm[i] = __float2half_rn((float)(x - radius * gv / nrm));
          pred += gv * ((double)__half2float(xp[i]) - (double)__half2float(xm[i]));
        }
        Pinned<__half> op(g.nq), om(g.nq);
        double n2p = 0.0, n2m = 0.0, Lp, Lm;
        const Pinned<__half>* a[3] = {&hq, &hk, &hv};
        const Pinned<__half>* b[3] = {&hq, &hk, &hv};
        a[t] = &xp;
        b[t] = &xm;
        run_fwd_host(g, *a[0], *a[1], *a[2], op);
        Lp = fd_loss(op, hdo, n2p);
        run_fwd_host(g, *b[0], *b[1], *b[2], om);
        Lm = fd_loss(om, hdo, n2m);
        double meas = Lp - Lm;
        double noise = 3.0 * std::sqrt(n2p + n2m);
        double tol = 0.10 * std::fabs(pred) + noise + 1e-4;
        double err = std::fabs(meas - pred);
        bool conclusive = std::fabs(pred) >= 5.0 * noise;
        bool ok = err <= tol && conclusive;
        printf("[%s] %-48s directional dL: finite-difference=%.6g gradient.dx=%.6g err/tol=%.3f signal/noise=%.1f\n",
               ok ? "PASS" : "FAIL", name.c_str(), meas, pred, err / tol, noise > 0 ? std::fabs(pred) / noise : INFINITY);
        if (!conclusive) printf("        ! finite-difference signal too weak relative to fp16 output noise\n");
        record(ok ? PASS : FAIL, name);
      }
    } catch (const CudaFail& e) {
      printf("[FAIL] %s CUDA error: %s\n", base.c_str(), e.what());
      record(FAIL, base);
    } catch (const std::exception& e) {
      printf("[FAIL] %s exception: %s\n", base.c_str(), e.what());
      record(FAIL, base);
    }
  }
}

// ---------------------------------------------------------------------------------------------------------
// naive FP32 scalar GPU forward (independent baseline: one thread per query row, no tensor cores, no tiling)
// ---------------------------------------------------------------------------------------------------------

#define NAIVE_MAXD 256

__global__ void naive_fwd_kernel(const __half* __restrict__ q, const __half* __restrict__ k,
                                 const __half* __restrict__ v, float* __restrict__ o, float* __restrict__ lse,
                                 int B, int H, int Sq, int Sk, int D, float scale, int causal) {
  long long r = (long long)blockIdx.x * blockDim.x + threadIdx.x;
  long long total = (long long)B * H * Sq;
  if (r >= total) return;
  int i = (int)(r % Sq);
  long long bh = r / Sq;
  const __half* qr = q + r * D;
  const __half* kb = k + bh * (long long)Sk * D;
  const __half* vb = v + bh * (long long)Sk * D;
  long long lim = causal ? min((long long)Sk, (long long)i + Sk - Sq + 1) : (long long)Sk;
  float* orow = o + r * D;
  if (lim <= 0) {
    for (int d = 0; d < D; ++d) orow[d] = 0.f;
    lse[r] = -INFINITY;
    return;
  }
  float acc[NAIVE_MAXD];
  for (int d = 0; d < D; ++d) acc[d] = 0.f;
  float m = -INFINITY, l = 0.f;
  for (long long j = 0; j < lim; ++j) {
    const __half* kj = kb + j * D;
    float s = 0.f;
    for (int d = 0; d < D; ++d) s = fmaf(__half2float(qr[d]), __half2float(kj[d]), s);
    s *= scale;
    if (s > m) {
      float corr = expf(m - s);  // m = -inf initially -> 0
      for (int d = 0; d < D; ++d) acc[d] *= corr;
      l *= corr;
      m = s;
    }
    float p = expf(s - m);
    l += p;
    const __half* vj = vb + j * D;
    for (int d = 0; d < D; ++d) acc[d] = fmaf(p, __half2float(vj[d]), acc[d]);
  }
  float inv = 1.f / l;
  for (int d = 0; d < D; ++d) orow[d] = acc[d] * inv;
  lse[r] = m + logf(l);
}

// ---------------------------------------------------------------------------------------------------------
// performance (+ verification at the benchmarked size)
// ---------------------------------------------------------------------------------------------------------

struct PerfCfg {
  int B, H, Sq, Sk, D, causal;
};

// The nvhost_podgov starts at the minimum GPU OPP (318.75 MHz) and only ramps under sustained load, so a cold
// first measurement is biased by up to ~2x. Burn the SMs until the GPU devfreq reaches its top OPP (or a time
// budget expires) before timing. Reads sysfs only; nothing is set.
static long read_sysfs_long(const char* path) {
  FILE* f = fopen(path, "r");
  if (!f) return -1;
  long v = -1;
  if (fscanf(f, "%ld", &v) != 1) v = -1;
  fclose(f);
  return v;
}

static long gpu_devfreq(const char* attr) {
  DIR* d = opendir("/sys/class/devfreq");
  if (!d) return -1;
  long v = -1;
  while (struct dirent* e = readdir(d)) {
    if (strstr(e->d_name, "gpu") == nullptr) continue;
    const std::string p = std::string("/sys/class/devfreq/") + e->d_name + "/" + attr;
    v = read_sysfs_long(p.c_str());
    if (v >= 0) break;
  }
  closedir(d);
  return v;
}

__global__ void clock_burn_kernel(float* sink, int iters) {
  float a = threadIdx.x * 1e-6f + 1.0f, b = 1.0000001f, c = 0.9999999f, d = 1.0000002f;
  for (int i = 0; i < iters; ++i) {
    a = fmaf(a, b, 0.5f);
    b = fmaf(b, c, 0.25f);
    c = fmaf(c, d, 0.125f);
    d = fmaf(d, a, 0.0625f);
  }
  if (a + b + c + d == 123456.0f) sink[0] = a;  // never true; keeps the chains alive
}

// Returns the observed clock in Hz. burn_ms > 0 enables the ramp; the caller prints the result.
static long warm_gpu_clock(cudaStream_t st, double budget_s = 10.0, int burn_ms = 25) {
  const long top = gpu_devfreq("max_freq");
  long cur = gpu_devfreq("cur_freq");
  if (top <= 0 || cur < 0 || cur >= top) return cur;
  float* sink = nullptr;
  if (cudaMalloc(&sink, sizeof(float)) != cudaSuccess) return cur;
  const int iters = burn_ms * 1000 * 40;  // ~25 ms per launch at ~1 FMA/cycle/thread, 2048 threads
  const auto t0 = std::chrono::steady_clock::now();
  while (std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count() < budget_s) {
    clock_burn_kernel<<<8, 256, 0, st>>>(sink, iters);
    cudaStreamSynchronize(st);
    cur = gpu_devfreq("cur_freq");
    if (cur >= top) break;
  }
  cudaFree(sink);
  return cur;
}

template <class F>
static void time_calls(cudaStream_t st, int iters, F f, double& med_ms, double& min_ms) {
  std::vector<cudaEvent_t> ev((size_t)iters + 1, nullptr);
  try {
    for (size_t i = 0; i < ev.size(); ++i) CK(cudaEventCreate(&ev[i]));
    CK(cudaEventRecord(ev[0], st));
    for (int i = 0; i < iters; ++i) {
      throw_if(f(), "call");
      CK(cudaEventRecord(ev[(size_t)i + 1], st));
    }
    CK(cudaEventSynchronize(ev[(size_t)iters]));
    std::vector<double> t;
    for (int i = 0; i < iters; ++i) {
      float ms = 0.f;
      CK(cudaEventElapsedTime(&ms, ev[(size_t)i], ev[(size_t)i + 1]));
      t.push_back((double)ms);
    }
    std::sort(t.begin(), t.end());
    min_ms = t.front();
    med_ms = t[t.size() / 2];
  } catch (...) {
    for (size_t i = 0; i < ev.size(); ++i)
      if (ev[i]) cudaEventDestroy(ev[i]);
    throw;
  }
  for (size_t i = 0; i < ev.size(); ++i)
    if (ev[i]) cudaEventDestroy(ev[i]);
}

static size_t count_nonfinite(const Pinned<__half>& x) {
  size_t bad = 0;
  for (size_t i = 0; i < x.size(); ++i)
    if (!std::isfinite(__half2float(x[i]))) ++bad;
  return bad;
}

static Status run_perf(const PerfCfg& p, int iters, uint64_t base_seed, cudaStream_t st) {
  const std::string name = fmt("perf/B%d_H%d_Sq%d_Sk%d_D%d_%s", p.B, p.H, p.Sq, p.Sk, p.D, p.causal ? "causal" : "full");
  try {
    const float scale = (float)(1.0 / std::sqrt((double)p.D));
    GpuAttn g(p.B, p.H, p.Sq, p.Sk, p.D, p.causal, scale, st);
    Rng rng(base_seed ^ fnv1a(name));
    Pinned<__half> hq(g.nq), hk(g.nk), hv(g.nk), hdo(g.nq), hout(g.nq), hdq(g.nq), hdk(g.nk), hdv(g.nk);
    Pinned<float> hlse(g.nl);
    for (size_t i = 0; i < g.nq; ++i) hq[i] = __float2half_rn((float)rng.sym());
    for (size_t i = 0; i < g.nk; ++i) hk[i] = __float2half_rn((float)rng.sym());
    for (size_t i = 0; i < g.nk; ++i) hv[i] = __float2half_rn((float)rng.sym());
    for (size_t i = 0; i < g.nq; ++i) hdo[i] = __float2half_rn((float)rng.sym());
    g.q.upload(hq.data(), st);
    g.k.upload(hk.data(), st);
    g.v.upload(hv.data(), st);
    g.dO.upload(hdo.data(), st);

    const long clk_hz = warm_gpu_clock(st);
    printf("  gpu clock %ld MHz (top %ld MHz)\n", clk_hz / 1000000, gpu_devfreq("max_freq") / 1000000);

    cudaError_t e = g.fwd();  // warm-up / support probe
    if (e != cudaSuccess) {
      if (is_unsupported(e) && p.D > 128 && !g_strict) {
        printf("[PENDING] %s forward returned %s -- NOT VERIFIED\n", name.c_str(), cudaGetErrorName(e));
        record(UNSUP, name);
        return UNSUP;
      }
      throw_if(e, "xavier_fa_forward");
    }
    CK(cudaStreamSynchronize(st));
    double f_med, f_min, b_med, b_min, n_med = 0, n_min = 0;
    time_calls(st, iters, [&]() { return g.fwd(); }, f_med, f_min);
    e = g.bwd();  // warm-up / support probe
    if (e != cudaSuccess) {
      if (is_unsupported(e) && p.D > 128 && !g_strict) {
        printf("[PENDING] %s backward returned %s -- NOT VERIFIED\n", name.c_str(), cudaGetErrorName(e));
        record(UNSUP, name);
        return UNSUP;
      }
      throw_if(e, "xavier_fa_backward");
    }
    CK(cudaStreamSynchronize(st));
    time_calls(st, iters, [&]() { return g.bwd(); }, b_med, b_min);

    // naive baseline + full-tensor cross check
    bool have_naive = p.D <= NAIVE_MAXD;
    DevMem n_o(g.nq * 4), n_l(g.nl * 4);
    Pinned<float> hn_o(g.nq), hn_l(g.nl);
    if (have_naive) {
      n_o.fill_sentinel(st);
      n_l.fill_sentinel(st);
      auto launch = [&]() -> cudaError_t {
        long long total = (long long)p.B * p.H * p.Sq;
        int blocks = (int)((total + 127) / 128);
        naive_fwd_kernel<<<blocks, 128, 0, st>>>(g.q.p<__half>(), g.k.p<__half>(), g.v.p<__half>(), n_o.p<float>(),
                                                 n_l.p<float>(), p.B, p.H, p.Sq, p.Sk, p.D, scale, p.causal);
        return cudaGetLastError();
      };
      time_calls(st, 2, launch, n_med, n_min);
      n_o.download(hn_o.data(), st);
      n_l.download(hn_l.data(), st);
    }
    g.o.download(hout.data(), st);
    g.lse.download(hlse.data(), st);
    g.dq.download(hdq.data(), st);
    g.dk.download(hdk.data(), st);
    g.dv.download(hdv.data(), st);
    CK(cudaStreamSynchronize(st));

    // verification
    g_print_left = 8;
    std::vector<std::string> fails;
    std::string why;
    if (!g.o.guards_intact(st, why)) fails.push_back("out: " + why);
    if (!g.dq.guards_intact(st, why)) fails.push_back("dq: " + why);
    if (!g.dk.guards_intact(st, why)) fails.push_back("dk: " + why);
    if (!g.dv.guards_intact(st, why)) fails.push_back("dv: " + why);
    if (!g.lse.guards_intact(st, why)) fails.push_back("lse: " + why);
    size_t nf = count_nonfinite(hdq) + count_nonfinite(hdk) + count_nonfinite(hdv) + count_nonfinite(hout);
    if (nf) fails.push_back(fmt("%zu non-finite values in O/dQ/dK/dV", nf));

    Stats sNO("O-vs-naive-gpu"), sNL("lse-vs-naive-gpu");
    if (have_naive) {
      const size_t sqd = (size_t)p.Sq * p.D, skd = (size_t)p.Sk * p.D;
      std::vector<double> refd(sqd), absd(sqd), lsed;
      for (size_t bh = 0; bh < (size_t)p.B * p.H; ++bh) {
        double maxv = 0.0;
        for (size_t i = 0; i < skd; ++i) maxv = std::max(maxv, (double)std::fabs(__half2float(hv[bh * skd + i])));
        lsed.assign(p.Sq, 0.0);
        for (int i = 0; i < p.Sq; ++i) {
          double ln = (double)hn_l[bh * p.Sq + i];
          lsed[(size_t)i] = ln;
          double w = std::isinf(ln) ? 1.0 : 1.0 + LSE_EPS * std::fabs(ln) / FWD_COEF;
          for (int d = 0; d < p.D; ++d) {
            refd[(size_t)i * p.D + d] = (double)hn_o[bh * sqd + (size_t)i * p.D + d];
            absd[(size_t)i * p.D + d] = w * maxv;  // coarse but safe bound: sum_j P_j|V_j| <= max|V|
          }
        }
        std::string tag = fmt("b%d,h%d", (int)(bh / p.H), (int)(bh % p.H));
        cmp_half(sNO, hout.data() + bh * sqd, refd.data(), absd.data(), sqd, p.D, FWD_COEF, tag);
        cmp_lse(sNL, hlse.data() + bh * p.Sq, lsed.data(), (size_t)p.Sq, tag);
      }
      if (sNO.bad) fails.push_back(fmt("forward O differs from naive FP32 GPU reference in %zu elements", sNO.bad));
      if (sNL.bad) fails.push_back(fmt("forward lse differs from naive FP32 GPU reference in %zu rows", sNL.bad));
    }
    // one (batch, head) slice against the CPU double-precision oracle (forward and backward)
    Stats sO("O"), sL("lse"), sQ("dQ"), sK("dK"), sV("dV");
    {
      const size_t bh = (size_t)p.B * p.H - 1;
      const size_t sqd = (size_t)p.Sq * p.D, skd = (size_t)p.Sk * p.D;
      std::vector<double> rq, rk, rv, rdo, ro(sqd), roa(sqd), rl((size_t)p.Sq), tmp;
      to_double(hq.data() + bh * sqd, sqd, rq);
      to_double(hk.data() + bh * skd, skd, rk);
      to_double(hv.data() + bh * skd, skd, rv);
      to_double(hdo.data() + bh * sqd, sqd, rdo);
      ref_forward_slice(rq.data(), rk.data(), rv.data(), p.Sq, p.Sk, p.D, (double)scale, p.causal != 0, ro.data(),
                        roa.data(), rl.data(), tmp);
      std::vector<double> gq(sqd), gk(skd), gv(skd), aq(sqd), ak(skd), av(skd);
      ref_backward_slice(rq.data(), rk.data(), rv.data(), rdo.data(), ro.data(), rl.data(), p.Sq, p.Sk, p.D,
                         (double)scale, p.causal != 0, gq.data(), gk.data(), gv.data(), aq.data(), ak.data(), av.data());
      std::string tag = fmt("b%d,h%d", (int)(bh / p.H), (int)(bh % p.H));
      cmp_half(sO, hout.data() + bh * sqd, ro.data(), roa.data(), sqd, p.D, FWD_COEF, tag);
      cmp_lse(sL, hlse.data() + bh * p.Sq, rl.data(), (size_t)p.Sq, tag);
      cmp_half(sQ, hdq.data() + bh * sqd, gq.data(), aq.data(), sqd, p.D, BWD_COEF, tag);
      cmp_half(sK, hdk.data() + bh * skd, gk.data(), ak.data(), skd, p.D, BWD_COEF, tag);
      cmp_half(sV, hdv.data() + bh * skd, gv.data(), av.data(), skd, p.D, BWD_COEF, tag);
      Stats* all[5] = {&sO, &sL, &sQ, &sK, &sV};
      for (int i = 0; i < 5; ++i)
        if (all[i]->bad) fails.push_back(fmt("slice %s vs CPU oracle: %s: %zu bad of %zu", tag.c_str(), all[i]->name.c_str(), all[i]->bad, all[i]->n));
    }

    // effective flops over unmasked (query, key) pairs
    double pairs = 0.0;
    for (int i = 0; i < p.Sq; ++i) {
      long long lim = key_limit(i, p.Sq, p.Sk, p.causal != 0);
      if (lim > 0) pairs += (double)lim;
    }
    pairs *= (double)p.B * p.H;
    const double fwd_flop = 4.0 * pairs * p.D;   // QK^T and PV
    const double bwd_flop = 10.0 * pairs * p.D;  // recomputed QK^T, dP, dV, dQ, dK (2*pairs*D each)
    Status r = fails.empty() ? PASS : FAIL;
    printf("[%s] %s\n", r == PASS ? "PASS" : "FAIL", name.c_str());
    printf("        forward : median %.3f ms (min %.3f ms) -> %.3f TFLOP/s effective  [%d iters, %.3f GFLOP]\n", f_med,
           f_min, fwd_flop / (f_med * 1e-3) * 1e-12, iters, fwd_flop * 1e-9);
    printf("        backward: median %.3f ms (min %.3f ms) -> %.3f TFLOP/s effective  [%.3f GFLOP]\n", b_med, b_min,
           bwd_flop / (b_med * 1e-3) * 1e-12, bwd_flop * 1e-9);
    if (have_naive)
      printf("        naive FP32 scalar GPU forward: %.3f ms (min %.3f ms) -> implementation is %.1fx faster; cross-check %s %s\n",
             n_med, n_min, n_med / f_med, sNO.brief().c_str(), sNL.brief().c_str());
    printf("        CPU-oracle slice: %s %s %s %s %s  [worst err/tol]\n", sO.brief().c_str(), sL.brief().c_str(),
           sQ.brief().c_str(), sK.brief().c_str(), sV.brief().c_str());
    for (size_t i = 0; i < fails.size(); ++i) printf("        ! %s\n", fails[i].c_str());
    record(r, name);
    return r;
  } catch (const CudaFail& e) {
    printf("[FAIL] %s CUDA error: %s\n", name.c_str(), e.what());
  } catch (const std::exception& e) {
    printf("[FAIL] %s exception: %s\n", name.c_str(), e.what());
  }
  record(FAIL, name);
  return FAIL;
}

// ---------------------------------------------------------------------------------------------------------
// GQA / MQA against the plain multi-head ABI on explicitly expanded K/V (repeat_interleave on the head dim):
//   * forward O / LSE and dQ are bitwise identical (the grouped kernels only remap the K/V head index);
//   * dK / dV equal the per-head gradients of the expanded problem summed over each group (independent of the CPU
//     oracle; the oracle cases cover absolute correctness);
//   * a repeated grouped backward is bitwise identical (fixed accumulation order, no atomics);
//   * heads_k == heads_q through the GQA entry points equals the original entry points bitwise.
// ---------------------------------------------------------------------------------------------------------

static void test_gqa(uint64_t base_seed, cudaStream_t st) {
  struct Cfg {
    int B, H, Hk, Sq, Sk, D;
  };
  const Cfg cfgs[] = {{2, 6, 2, 70, 90, 64},  {1, 4, 1, 100, 77, 32}, {2, 3, 3, 65, 65, 64},
                      {1, 4, 2, 37, 53, 160}, {1, 8, 2, 130, 65, 128}, {1, 6, 3, 1, 200, 64}};
  for (size_t ci = 0; ci < sizeof(cfgs) / sizeof(cfgs[0]); ++ci) {
    for (int causal = 0; causal < 2; ++causal) {
      const Cfg& c = cfgs[ci];
      const std::string name = fmt("gqa-vs-expanded/B%d_H%d_Hk%d_Sq%d_Sk%d_D%d_%s", c.B, c.H, c.Hk, c.Sq, c.Sk, c.D,
                                   causal ? "causal" : "full");
      try {
        const size_t G = (size_t)(c.H / c.Hk);
        const float scale = (float)(1.0 / std::sqrt((double)c.D));
        const size_t sqd = (size_t)c.Sq * c.D, skd = (size_t)c.Sk * c.D;
        const size_t nq = (size_t)c.B * c.H * sqd, nk = (size_t)c.B * c.Hk * skd, ne = (size_t)c.B * c.H * skd;
        const size_t nl = (size_t)c.B * c.H * c.Sq;
        Rng rng(base_seed ^ fnv1a(name));
        Pinned<__half> hq(nq), hk(nk), hv(nk), hdo(nq), hke(ne), hve(ne);
        for (size_t i = 0; i < nq; ++i) hq[i] = __float2half_rn((float)(2.0 * rng.sym()));
        for (size_t i = 0; i < nk; ++i) hk[i] = __float2half_rn((float)(2.0 * rng.sym()));
        for (size_t i = 0; i < nk; ++i) hv[i] = __float2half_rn((float)rng.sym());
        for (size_t i = 0; i < nq; ++i) hdo[i] = __float2half_rn((float)rng.sym());
        for (size_t b = 0; b < (size_t)c.B; ++b)
          for (size_t h = 0; h < (size_t)c.H; ++h) {
            const size_t src = (b * c.Hk + h / G) * skd, dst = (b * c.H + h) * skd;
            std::memcpy(hke.data() + dst, hk.data() + src, skd * sizeof(__half));
            std::memcpy(hve.data() + dst, hv.data() + src, skd * sizeof(__half));
          }
        DevMem d_q(nq * 2), d_k(nk * 2), d_v(nk * 2), d_do(nq * 2), d_ke(ne * 2), d_ve(ne * 2);
        DevMem d_o(nq * 2), d_l(nl * 4), d_oe(nq * 2), d_le(nl * 4);
        DevMem d_dq(nq * 2), d_dk(nk * 2), d_dv(nk * 2), d_dq2(nq * 2), d_dk2(nk * 2), d_dv2(nk * 2);
        DevMem d_dqe(nq * 2), d_dke(ne * 2), d_dve(ne * 2);
        DevMem* all[] = {&d_q,  &d_k,  &d_v,  &d_do,  &d_ke,  &d_ve,  &d_o,   &d_l,   &d_oe, &d_le,
                         &d_dq, &d_dk, &d_dv, &d_dq2, &d_dk2, &d_dv2, &d_dqe, &d_dke, &d_dve};
        for (size_t i = 0; i < sizeof(all) / sizeof(all[0]); ++i) all[i]->fill_sentinel(st);
        d_q.upload(hq.data(), st);
        d_k.upload(hk.data(), st);
        d_v.upload(hv.data(), st);
        d_do.upload(hdo.data(), st);
        d_ke.upload(hke.data(), st);
        d_ve.upload(hve.data(), st);
        const __half *q = d_q.p<__half>(), *k = d_k.p<__half>(), *v = d_v.p<__half>(), *dO = d_do.p<__half>();
        throw_if(call_fwd_gqa(q, k, v, d_o.p<__half>(), d_l.p<float>(), c.B, c.H, c.Hk, c.Sq, c.Sk, c.D, scale, causal, st),
                 "xavier_fa_forward_gqa");
        throw_if(call_fwd(q, d_ke.p<__half>(), d_ve.p<__half>(), d_oe.p<__half>(), d_le.p<float>(), c.B, c.H, c.Sq,
                          c.Sk, c.D, scale, causal, st),
                 "xavier_fa_forward (expanded K/V)");
        throw_if(call_bwd_gqa(q, k, v, d_o.p<__half>(), d_l.p<float>(), dO, d_dq.p<__half>(), d_dk.p<__half>(),
                              d_dv.p<__half>(), c.B, c.H, c.Hk, c.Sq, c.Sk, c.D, scale, causal, st),
                 "xavier_fa_backward_gqa");
        throw_if(call_bwd_gqa(q, k, v, d_o.p<__half>(), d_l.p<float>(), dO, d_dq2.p<__half>(), d_dk2.p<__half>(),
                              d_dv2.p<__half>(), c.B, c.H, c.Hk, c.Sq, c.Sk, c.D, scale, causal, st),
                 "xavier_fa_backward_gqa (repeat)");
        throw_if(call_bwd(q, d_ke.p<__half>(), d_ve.p<__half>(), d_o.p<__half>(), d_l.p<float>(), dO,
                          d_dqe.p<__half>(), d_dke.p<__half>(), d_dve.p<__half>(), c.B, c.H, c.Sq, c.Sk, c.D, scale,
                          causal, st),
                 "xavier_fa_backward (expanded K/V)");
        Pinned<__half> ho(nq), hoe(nq), hdq(nq), hdq2(nq), hdqe(nq), hdk(nk), hdv(nk), hdk2(nk), hdv2(nk), hdke(ne),
            hdve(ne);
        Pinned<float> hl(nl), hle(nl);
        d_o.download(ho.data(), st);
        d_oe.download(hoe.data(), st);
        d_l.download(hl.data(), st);
        d_le.download(hle.data(), st);
        d_dq.download(hdq.data(), st);
        d_dq2.download(hdq2.data(), st);
        d_dqe.download(hdqe.data(), st);
        d_dk.download(hdk.data(), st);
        d_dv.download(hdv.data(), st);
        d_dk2.download(hdk2.data(), st);
        d_dv2.download(hdv2.data(), st);
        d_dke.download(hdke.data(), st);
        d_dve.download(hdve.data(), st);
        CK(cudaStreamSynchronize(st));

        std::vector<std::string> fails;
        std::string why;
        for (size_t i = 6; i < sizeof(all) / sizeof(all[0]); ++i)
          if (!all[i]->guards_intact(st, why)) fails.push_back("output buffer " + why);
        if (!d_q.equals_host(hq.data(), st, why)) fails.push_back("input q " + why);
        if (!d_k.equals_host(hk.data(), st, why)) fails.push_back("input k " + why);
        if (!d_v.equals_host(hv.data(), st, why)) fails.push_back("input v " + why);
        if (!d_do.equals_host(hdo.data(), st, why)) fails.push_back("input dout " + why);
        auto same = [](const void* a, const void* b, size_t bytes) { return bytes == 0 || std::memcmp(a, b, bytes) == 0; };
        if (!same(ho.data(), hoe.data(), ho.bytes())) fails.push_back("forward O differs from plain MHA on expanded K/V");
        if (!same(hl.data(), hle.data(), hl.bytes())) fails.push_back("forward LSE differs from plain MHA on expanded K/V");
        if (!same(hdq.data(), hdqe.data(), hdq.bytes())) fails.push_back("dQ differs from plain MHA on expanded K/V");
        if (!same(hdq.data(), hdq2.data(), hdq.bytes()) || !same(hdk.data(), hdk2.data(), hdk.bytes()) ||
            !same(hdv.data(), hdv2.data(), hdv.bytes()))
          fails.push_back("repeated grouped backward is not bitwise identical");
        if (count_nonfinite(ho) || count_nonfinite(hdq) || count_nonfinite(hdk) || count_nonfinite(hdv))
          fails.push_back("non-finite O / dQ / dK / dV");
        // dK / dV against the group sums of the expanded per-head gradients: both sides round operands identically,
        // so the difference is half-rounding of the per-head and summed values plus fp32 accumulation order.
        double worst[2] = {0.0, 0.0};
        size_t bad[2] = {0, 0};
        for (size_t b = 0; b < (size_t)c.B; ++b)
          for (size_t hk_ = 0; hk_ < (size_t)c.Hk; ++hk_)
            for (size_t i = 0; i < skd; ++i)
              for (int t = 0; t < 2; ++t) {
                const Pinned<__half>& ge = t == 0 ? hdke : hdve;
                const Pinned<__half>& gg = t == 0 ? hdk : hdv;
                double sum = 0.0, sabs = 0.0;
                for (size_t g = 0; g < G; ++g) {
                  const double x = (double)__half2float(ge[(b * c.H + hk_ * G + g) * skd + i]);
                  sum += x;
                  sabs += std::fabs(x);
                }
                const double gv = (double)__half2float(gg[(b * c.Hk + hk_) * skd + i]);
                const double tol = 4.0e-3 * g_tol_scale * (sabs + std::fabs(gv)) + (double)(G + 1) * TOL_FLOOR;
                const double ratio = std::fabs(gv - sum) / tol;
                worst[t] = std::max(worst[t], ratio);
                if (!(ratio <= 1.0)) ++bad[t];
              }
        if (bad[0]) fails.push_back(fmt("dK differs from the expanded per-head sum in %zu elements", bad[0]));
        if (bad[1]) fails.push_back(fmt("dV differs from the expanded per-head sum in %zu elements", bad[1]));
        const Status r = fails.empty() ? PASS : FAIL;
        printf("[%s] %-52s fwd/dQ bitwise vs expanded MHA; dK=%.3fx dV=%.3fx of group-sum tolerance\n",
               r == PASS ? "PASS" : "FAIL", name.c_str(), worst[0], worst[1]);
        for (size_t i = 0; i < fails.size(); ++i) printf("        ! %s\n", fails[i].c_str());
        record(r, name);
      } catch (const CudaFail& e) {
        printf("[FAIL] %s CUDA error: %s\n", name.c_str(), e.what());
        record(FAIL, name);
      } catch (const std::exception& e) {
        printf("[FAIL] %s exception: %s\n", name.c_str(), e.what());
        record(FAIL, name);
      }
    }
  }
}

// ---------------------------------------------------------------------------------------------------------
// attention dropout: xavier_fa_{forward,backward}_dropout_gqa
// ---------------------------------------------------------------------------------------------------------
// Independent verification layers (none of them reuses the Philox code under test):
//  1. host Philox4x32-10 written here from the Salmon et al. (SC'11) description, checked against the published Random123
//     known-answer vectors and against stream words computed with a separate Python implementation;
//  2. a cuRAND device-API reference (curand_init / skipahead / curand_uniform4: the PyTorch memory-efficient attention
//     convention) compared elementwise with the host mask;
//  3. mask probes: Q = 0 makes every score 0 (P = 1 / visible keys); with V = identity (forward), one-hot dO (dV) and
//     all-ones dO (dQ and dV) the kernel outputs reveal the dropout mask used by the forward, dK/dV and dQ kernels element by
//     element. Keep/drop decisions are compared with the host mask (GQA heads, causal, 64-bit offsets, 2^34 block carry);
//  4. a CPU double-precision oracle with the same host mask for random data (O, LSE, dQ, dK, dV);
//  5. determinism / reproducibility properties (repeat, batch- and head-slice invariance, seed / offset sensitivity,
//     p == 0 bitwise equal to the plain entry points, concurrent streams) and argument validation.

static void host_philox4x32_10(const uint32_t ctr[4], const uint32_t key[2], uint32_t out[4]) {
  uint32_t c0 = ctr[0], c1 = ctr[1], c2 = ctr[2], c3 = ctr[3];
  uint32_t k0 = key[0], k1 = key[1];
  for (int r = 0; r < 10; ++r) {
    const uint64_t p0 = (uint64_t)0xD2511F53u * c0;
    const uint64_t p1 = (uint64_t)0xCD9E8D57u * c2;
    const uint32_t n0 = (uint32_t)(p1 >> 32) ^ c1 ^ k0;
    const uint32_t n1 = (uint32_t)p1;
    const uint32_t n2 = (uint32_t)(p0 >> 32) ^ c3 ^ k1;
    const uint32_t n3 = (uint32_t)p0;
    c0 = n0;
    c1 = n1;
    c2 = n2;
    c3 = n3;
    k0 += 0x9E3779B9u;
    k1 += 0xBB67AE85u;
  }
  out[0] = c0;
  out[1] = c1;
  out[2] = c2;
  out[3] = c3;
}

// Output word n % 4 of the Philox block n / 4: key = (low32, high32)(seed), counter = (low32, high32)(n / 4), 0, 0.
static uint32_t host_dropout_word(uint64_t seed, uint64_t n) {
  const uint64_t blk = n >> 2;
  const uint32_t ctr[4] = {(uint32_t)blk, (uint32_t)(blk >> 32), 0u, 0u};
  const uint32_t key[2] = {(uint32_t)seed, (uint32_t)(seed >> 32)};
  uint32_t out[4];
  host_philox4x32_10(ctr, key, out);
  return out[n & 3u];
}

static bool host_dropout_keep(uint64_t seed, uint64_t n, float p) {
  const float u = std::fmaf((float)host_dropout_word(seed, n), 0x1p-32f, 0x1p-33f);  // the curand_uniform formula
  return u > p;
}

// m[(bh * Sq + i) * Sk + j] = keep decision of stream index off + that flat index.
static void host_dropout_mask(std::vector<unsigned char>& m, long long bh, int Sq, int Sk, uint64_t seed, uint64_t off,
                              float p) {
  const size_t total = (size_t)bh * (size_t)Sq * (size_t)Sk;
  m.assign(total, 0);
  for (size_t t = 0; t < total; ++t) m[t] = host_dropout_keep(seed, off + (uint64_t)t, p) ? 1 : 0;
}

static void test_philox_kat() {
  const std::string name = "dropout/philox-known-answer";
  struct Kat {
    uint32_t ctr[4], key[2], out[4];
  };
  // Random123 kat_vectors (philox4x32, 10 rounds).
  const Kat kats[] = {
      {{0u, 0u, 0u, 0u}, {0u, 0u}, {0x6627e8d5u, 0xe169c58du, 0xbc57ac4cu, 0x9b00dbd8u}},
      {{0xffffffffu, 0xffffffffu, 0xffffffffu, 0xffffffffu},
       {0xffffffffu, 0xffffffffu},
       {0x408f276du, 0x41c83b0eu, 0xa20bc7c6u, 0x6d5451fdu}},
      {{0x243f6a88u, 0x85a308d3u, 0x13198a2eu, 0x03707344u},
       {0xa4093822u, 0x299f31d0u},
       {0xd16cfe09u, 0x94fdccebu, 0x5001e420u, 0x24126ea1u}}};
  // Stream words (seed, n -> word) computed with an independent Python implementation of the same definition.
  struct Word {
    uint64_t seed, n;
    uint32_t word;
  };
  const Word words[] = {{0x123456789abcdef0ULL, 0ULL, 0x092c9b44u},
                        {0x123456789abcdef0ULL, 7ULL, 0x99b16edcu},
                        {0xdeadbeefcafef00dULL, (1ULL << 34) + 3ULL, 0xd8caa338u}};
  std::vector<std::string> fails;
  for (size_t i = 0; i < sizeof(kats) / sizeof(kats[0]); ++i) {
    uint32_t out[4];
    host_philox4x32_10(kats[i].ctr, kats[i].key, out);
    if (std::memcmp(out, kats[i].out, sizeof(out)) != 0)
      fails.push_back(fmt("Random123 vector %zu: got %08x %08x %08x %08x", i, out[0], out[1], out[2], out[3]));
  }
  for (size_t i = 0; i < sizeof(words) / sizeof(words[0]); ++i) {
    const uint32_t w = host_dropout_word(words[i].seed, words[i].n);
    if (w != words[i].word) fails.push_back(fmt("stream word %zu: got %08x expected %08x", i, w, words[i].word));
  }
  const Status r = fails.empty() ? PASS : FAIL;
  printf("[%s] %s (3 Random123 vectors, 3 stream words)\n", r == PASS ? "PASS" : "FAIL", name.c_str());
  for (size_t i = 0; i < fails.size(); ++i) printf("        ! %s\n", fails[i].c_str());
  record(r, name);
}

// cuRAND reference mask, one thread per aligned group of 4 columns exactly like PyTorch's memory-efficient forward:
// curand_init(seed, 0, offset + bh * Sq * Sk), skipahead(i * Sk + j0), curand_uniform4, kept iff u > p.
__global__ void curand_ref_mask_kernel(unsigned char* mask, unsigned long long seed, unsigned long long offset, float p,
                                       long long bh_count, int Sq, int Sk) {
  const int quads = (Sk + 3) / 4;
  const long long total = bh_count * Sq * quads;
  for (long long t = (long long)blockIdx.x * blockDim.x + threadIdx.x; t < total;
       t += (long long)gridDim.x * blockDim.x) {
    const int qd = (int)(t % quads);
    const long long r = t / quads;
    const int i = (int)(r % Sq);
    const long long bh = r / Sq;
    curandStatePhilox4_32_10_t state;
    curand_init(seed, 0ULL, offset + (unsigned long long)bh * (unsigned long long)Sq * (unsigned long long)Sk, &state);
    skipahead((unsigned long long)i * (unsigned long long)Sk + (unsigned long long)(4 * qd), &state);
    const float4 u4 = curand_uniform4(&state);
    const float u[4] = {u4.x, u4.y, u4.z, u4.w};
    for (int e = 0; e < 4; ++e) {
      const int j = 4 * qd + e;
      if (j < Sk) mask[((size_t)bh * Sq + i) * Sk + j] = u[e] > p ? 1 : 0;
    }
  }
}

static void curand_reference_mask(std::vector<unsigned char>& out, long long bh, int Sq, int Sk, uint64_t seed,
                                  uint64_t off, float p, cudaStream_t st) {
  const size_t total = (size_t)bh * (size_t)Sq * (size_t)Sk;
  out.assign(total, 0);
  DevMem d(total);
  d.fill_sentinel(st);  // an element the kernel failed to write reads back as 0xFF and mismatches the host mask
  const long long threads = bh * Sq * ((Sk + 3) / 4);
  const int blocks = (int)std::min<long long>((threads + 127) / 128, 4096);
  curand_ref_mask_kernel<<<blocks, 128, 0, st>>>(d.p<unsigned char>(), seed, off, p, bh, Sq, Sk);
  CK(cudaGetLastError());
  d.download(out.data(), st);
  CK(cudaStreamSynchronize(st));
}

// Device-resident Philox state for the *_device entry points: two 64-bit words (seed, offset) in guarded device memory. Every
// update is a single-thread kernel or a copy enqueued on a stream, so values change in stream order with no host involvement,
// the same way a framework would materialise generator state for a captured graph.
__global__ void dropout_state_set_kernel(unsigned long long* words, unsigned long long seed, unsigned long long offset) {
  words[0] = seed;
  words[1] = offset;
}
__global__ void dropout_state_advance_kernel(unsigned long long* words, unsigned long long delta) { words[1] += delta; }

struct DevState {
  DevMem mem;
  DevState() : mem(2 * sizeof(unsigned long long)) {}
  unsigned long long* words() const { return mem.p<unsigned long long>(); }
  const unsigned long long* seed() const { return words(); }
  const unsigned long long* off() const { return words() + 1; }
  void set(uint64_t seed_, uint64_t off_, cudaStream_t st) {
    dropout_state_set_kernel<<<1, 1, 0, st>>>(words(), (unsigned long long)seed_, (unsigned long long)off_);
    CK(cudaGetLastError());
  }
  void advance(uint64_t delta, cudaStream_t st) {
    dropout_state_advance_kernel<<<1, 1, 0, st>>>(words(), (unsigned long long)delta);
    CK(cudaGetLastError());
  }
  // Test-side readback only (synchronises st); the library itself never reads the words on the host.
  void read(cudaStream_t st, uint64_t& seed_, uint64_t& off_) const {
    unsigned long long w[2] = {0ULL, 0ULL};
    CK(cudaMemcpyAsync(w, words(), sizeof(w), cudaMemcpyDeviceToHost, st));
    CK(cudaStreamSynchronize(st));
    seed_ = w[0];
    off_ = w[1];
  }
};

struct DropIO {
  int B, H, Hk, Sq, Sk, D, causal;
  float scale, p;
  uint64_t seed, off;
  bool plain;  // call the no-dropout GQA entry points instead (p / seed / off are then unused)
  // device == true: call the *_device entry points with seed_dev / off_dev (device words; null is allowed for the
  // validation and p == 0 tests). seed / off then only record the values the words are expected to hold (references and
  // bookkeeping); they are not passed to the library.
  bool device = false;
  const unsigned long long* seed_dev = nullptr;
  const unsigned long long* off_dev = nullptr;
};

// The same call through the *_device entry points with the Philox state read from the words of s (c.seed / c.off must equal
// the values stored in s).
static DropIO device_io(DropIO c, const DevState& s) {
  c.device = true;
  c.seed_dev = s.seed();
  c.off_dev = s.off();
  return c;
}

static cudaError_t call_fwd_drop(const DropIO& c, const __half* q, const __half* k, const __half* v, __half* o,
                                 float* lse, cudaStream_t st) {
  (void)cudaGetLastError();
  cudaError_t e;
  if (c.plain)
    e = xavier_fa_forward_gqa(q, k, v, o, lse, c.B, c.H, c.Hk, c.Sq, c.Sk, c.D, c.scale, c.causal, st);
  else if (c.device)
    e = xavier_fa_forward_dropout_gqa_device(q, k, v, o, lse, c.B, c.H, c.Hk, c.Sq, c.Sk, c.D, c.scale, c.causal, c.p,
                                             c.seed_dev, c.off_dev, st);
  else
    e = xavier_fa_forward_dropout_gqa(q, k, v, o, lse, c.B, c.H, c.Hk, c.Sq, c.Sk, c.D, c.scale, c.causal, c.p, c.seed,
                                      c.off, st);
  const cudaError_t l = cudaGetLastError();
  return e != cudaSuccess ? e : l;
}

static cudaError_t call_bwd_drop(const DropIO& c, const __half* q, const __half* k, const __half* v, const __half* o,
                                 const float* lse, const __half* dO, __half* dq, __half* dk, __half* dv,
                                 cudaStream_t st) {
  (void)cudaGetLastError();
  cudaError_t e;
  if (c.plain)
    e = xavier_fa_backward_gqa(q, k, v, o, lse, dO, dq, dk, dv, c.B, c.H, c.Hk, c.Sq, c.Sk, c.D, c.scale, c.causal, st);
  else if (c.device)
    e = xavier_fa_backward_dropout_gqa_device(q, k, v, o, lse, dO, dq, dk, dv, c.B, c.H, c.Hk, c.Sq, c.Sk, c.D, c.scale,
                                              c.causal, c.p, c.seed_dev, c.off_dev, st);
  else
    e = xavier_fa_backward_dropout_gqa(q, k, v, o, lse, dO, dq, dk, dv, c.B, c.H, c.Hk, c.Sq, c.Sk, c.D, c.scale,
                                       c.causal, c.p, c.seed, c.off, st);
  const cudaError_t l = cudaGetLastError();
  return e != cudaSuccess ? e : l;
}

// One forward + backward on private guarded device buffers. enqueue() only enqueues work (no host synchronisation), so
// several jobs can run concurrently on different streams; check() synchronises and verifies guards / inputs / finiteness.
// prepare / compute / download are the three stages of enqueue(); the graph tests capture compute() alone.
struct DropJob {
  DropIO c;
  // Optional overrides for the device-state tests (inactive by default):
  //  * split_bwd: backward uses bwd_c instead of c (by-value reference for "backward saw other values than forward");
  //  * mid_state: after the forward call the device words are rewritten on the stream to (mid_seed, mid_off), so the
  //    backward kernels, which read the words when they execute, see other values than the forward kernels did.
  bool split_bwd = false;
  DropIO bwd_c = {};
  DevState* mid_state = nullptr;
  uint64_t mid_seed = 0, mid_off = 0;
  const __half *hq, *hk, *hv, *hdo;
  size_t nq, nk, nl;
  DevMem q, k, v, dO, o, l, dq, dk, dv;
  Pinned<__half> ho, hdq, hdk, hdv;
  Pinned<float> hl;
  cudaError_t ef = cudaSuccess, eb = cudaSuccess;

  DropJob(const DropIO& cc, const __half* q_, const __half* k_, const __half* v_, const __half* do_)
      : c(cc), hq(q_), hk(k_), hv(v_), hdo(do_),
        nq((size_t)cc.B * cc.H * cc.Sq * cc.D), nk((size_t)cc.B * cc.Hk * cc.Sk * cc.D), nl((size_t)cc.B * cc.H * cc.Sq),
        q(nq * 2), k(nk * 2), v(nk * 2), dO(nq * 2), o(nq * 2), l(nl * 4), dq(nq * 2), dk(nk * 2), dv(nk * 2),
        ho(nq), hdq(nq), hdk(nk), hdv(nk), hl(nl) {}

  void prepare(cudaStream_t st) {
    DevMem* all[] = {&q, &k, &v, &dO, &o, &l, &dq, &dk, &dv};
    for (size_t i = 0; i < sizeof(all) / sizeof(all[0]); ++i) all[i]->fill_sentinel(st);
    q.upload(hq, st);
    k.upload(hk, st);
    v.upload(hv, st);
    dO.upload(hdo, st);
  }

  // Sentinel-fills the five outputs again (used before every graph replay so an unwritten output cannot go unnoticed).
  void reset_outputs(cudaStream_t st) {
    DevMem* outs[] = {&o, &l, &dq, &dk, &dv};
    for (size_t i = 0; i < sizeof(outs) / sizeof(outs[0]); ++i) outs[i]->fill_sentinel(st);
  }

  void compute(cudaStream_t st) {
    ef = call_fwd_drop(c, q.p<__half>(), k.p<__half>(), v.p<__half>(), o.p<__half>(), l.p<float>(), st);
    if (ef == cudaSuccess && mid_state != nullptr) mid_state->set(mid_seed, mid_off, st);
    eb = ef == cudaSuccess ? call_bwd_drop(split_bwd ? bwd_c : c, q.p<__half>(), k.p<__half>(), v.p<__half>(),
                                           o.p<__half>(), l.p<float>(), dO.p<__half>(), dq.p<__half>(), dk.p<__half>(),
                                           dv.p<__half>(), st)
                           : ef;
  }

  void download(cudaStream_t st) {
    o.download(ho.data(), st);
    l.download(hl.data(), st);
    dq.download(hdq.data(), st);
    dk.download(hdk.data(), st);
    dv.download(hdv.data(), st);
  }

  void enqueue(cudaStream_t st) {
    prepare(st);
    compute(st);
    download(st);
  }

  void check(cudaStream_t st, std::vector<std::string>& fails) {
    CK(cudaStreamSynchronize(st));
    std::string why;
    if (ef != cudaSuccess) fails.push_back(std::string("forward returned ") + cudaGetErrorName(ef));
    else if (eb != cudaSuccess) fails.push_back(std::string("backward returned ") + cudaGetErrorName(eb));
    DevMem* outs[] = {&o, &l, &dq, &dk, &dv};
    for (size_t i = 0; i < sizeof(outs) / sizeof(outs[0]); ++i)
      if (!outs[i]->guards_intact(st, why)) fails.push_back("output buffer " + why);
    if (!q.equals_host(hq, st, why)) fails.push_back("input q " + why);
    if (!k.equals_host(hk, st, why)) fails.push_back("input k " + why);
    if (!v.equals_host(hv, st, why)) fails.push_back("input v " + why);
    if (!dO.equals_host(hdo, st, why)) fails.push_back("input dout " + why);
    if (count_nonfinite(ho) || count_nonfinite(hdq) || count_nonfinite(hdk) || count_nonfinite(hdv))
      fails.push_back("non-finite O / dQ / dK / dV");
  }
};

static bool jobs_bitwise_equal(const DropJob& a, const DropJob& b) {
  return a.ho.bytes() == b.ho.bytes() && a.hdk.bytes() == b.hdk.bytes() &&
         std::memcmp(a.ho.data(), b.ho.data(), a.ho.bytes()) == 0 &&
         std::memcmp(a.hl.data(), b.hl.data(), a.hl.bytes()) == 0 &&
         std::memcmp(a.hdq.data(), b.hdq.data(), a.hdq.bytes()) == 0 &&
         std::memcmp(a.hdk.data(), b.hdk.data(), a.hdk.bytes()) == 0 &&
         std::memcmp(a.hdv.data(), b.hdv.data(), a.hdv.bytes()) == 0;
}

static void report_drop(const std::string& name, const std::vector<std::string>& fails, const std::string& detail) {
  const Status r = fails.empty() ? PASS : FAIL;
  printf("[%s] %-60s %s\n", r == PASS ? "PASS" : "FAIL", name.c_str(), detail.c_str());
  for (size_t i = 0; i < fails.size(); ++i) printf("        ! %s\n", fails[i].c_str());
  record(r, name);
}

struct ProbeCfg {
  int B, H, Hk, Sq, Sk, D, causal;
  float p;
  uint64_t seed, off;
};

static void test_dropout_probes(cudaStream_t st, bool device_state) {
  // Each probe needs Sk <= D (identity K / V) and (H / Hk) * Sq <= D (one-hot dO per group member).
  const ProbeCfg cfgs[] = {
      {2, 3, 3, 40, 45, 64, 0, 0.3f, 0x123456789abcdef0ULL, 0ULL},
      {1, 4, 2, 60, 100, 128, 1, 0.5f, 0xdeadbeefcafef00dULL, 3ULL},
      {2, 6, 2, 20, 200, 256, 0, 0.9f, 0x0123456789abcdefULL, (1ULL << 34) - 37ULL},  // block index crosses 2^32
      {1, 1, 1, 50, 50, 64, 0, 0.1f, 0xFFFFFFFFFFFFFFFFULL, (1ULL << 62) + 1ULL},
      {1, 8, 1, 12, 64, 100, 1, 0.75f, 7ULL, 1ULL},  // MQA, dim not a multiple of 8
      {1, 2, 1, 30, 150, 160, 0, 0.5f, 99ULL, 12345ULL},
      {1, 1, 1, 5, 1, 32, 0, 0.5f, 5ULL, 0ULL},
      {1, 2, 2, 70, 30, 96, 1, 0.4f, 0x8000000000000001ULL, 0xFFFFFFFFULL * 4ULL + 1ULL},  // Sq > Sk: masked rows
      {1, 2, 2, 100, 190, 192, 1, 0.2f, 31337ULL, 1ULL << 40}};
  for (size_t ci = 0; ci < sizeof(cfgs) / sizeof(cfgs[0]); ++ci) {
    const ProbeCfg& pc = cfgs[ci];
    const std::string name = fmt("%s/B%d_H%d_Hk%d_Sq%d_Sk%d_D%d_%s_p%.2f", device_state ? "dropout-probe-device" : "dropout-probe",
                                 pc.B, pc.H, pc.Hk, pc.Sq, pc.Sk, pc.D, pc.causal ? "causal" : "full", (double)pc.p);
    try {
      const int B = pc.B, H = pc.H, Hk = pc.Hk, Sq = pc.Sq, Sk = pc.Sk, D = pc.D;
      const int G = H / Hk;
      if (Sk > D || G * Sq > D) throw std::runtime_error("probe configuration violates Sk <= D or G * Sq <= D");
      const float scale = 0.5f;
      DevState state;  // written and used only when device_state
      DropIO c = {B, H, Hk, Sq, Sk, D, pc.causal, scale, pc.p, pc.seed, pc.off, false};
      if (device_state) {
        state.set(pc.seed, pc.off, st);
        c = device_io(c, state);
      }
      const size_t nq = (size_t)B * H * Sq * D, nk = (size_t)B * Hk * Sk * D;
      Pinned<__half> hq(nq), hk(nk), hv(nk), hdo1(nq), hdo2(nq);  // zero-initialised
      const __half one = __float2half(1.f);
      for (int b = 0; b < B; ++b)
        for (int g = 0; g < Hk; ++g)
          for (int j = 0; j < Sk; ++j) {
            hk[(((size_t)b * Hk + g) * Sk + j) * D + j] = one;
            hv[(((size_t)b * Hk + g) * Sk + j) * D + j] = one;
          }
      for (int b = 0; b < B; ++b)
        for (int h = 0; h < H; ++h)
          for (int i = 0; i < Sq; ++i) hdo1[(((size_t)b * H + h) * Sq + i) * D + (size_t)(h % G) * Sq + i] = one;
      for (size_t i = 0; i < nq; ++i) hdo2[i] = one;

      DropJob j1(c, hq.data(), hk.data(), hv.data(), hdo1.data());  // dV probe
      DropJob j2(c, hq.data(), hk.data(), hv.data(), hdo2.data());  // dQ / dV-sum probe
      j1.enqueue(st);
      j2.enqueue(st);
      std::vector<std::string> fails;
      j1.check(st, fails);
      j2.check(st, fails);

      std::vector<unsigned char> mask;
      host_dropout_mask(mask, (long long)B * H, Sq, Sk, pc.seed, pc.off, pc.p);
      if (!device_state) {  // the host mask vs cuRAND comparison does not involve the library; the by-value pass checks it
        std::vector<unsigned char> cmask;
        curand_reference_mask(cmask, (long long)B * H, Sq, Sk, pc.seed, pc.off, pc.p, st);
        size_t cur_bad = 0;
        for (size_t t = 0; t < mask.size(); ++t) cur_bad += mask[t] != cmask[t];
        if (cur_bad)
          fails.push_back(fmt("host Philox mask differs from the cuRAND reference in %zu of %zu elements", cur_bad, mask.size()));
      }

      const double s = (double)(float)(1.0 / (1.0 - (double)pc.p));
      auto lim_of = [&](int i) { return key_limit(i, Sq, Sk, pc.causal != 0); };
      auto kept = [&](int b, int h, int i, int j) { return mask[(((size_t)b * H + h) * Sq + i) * Sk + j] != 0; };

      // Forward: O[i, d] = M[i, d] * s / visible for d < Sk (identity V), 0 elsewhere; LSE undropped = log(visible).
      size_t bad_o = 0, bad_l = 0, vis = 0, kept_n = 0;
      double worst_o = 0.0;
      for (int b = 0; b < B; ++b)
        for (int h = 0; h < H; ++h)
          for (int i = 0; i < Sq; ++i) {
            const long long lim = lim_of(i);
            const float lg = j1.hl[((size_t)b * H + h) * Sq + i];
            if (lim <= 0) {
              if (!(std::isinf(lg) && lg < 0)) ++bad_l;
            } else if (!(std::fabs((double)lg - std::log((double)lim)) <= 2e-5)) {
              ++bad_l;
            }
            for (int d = 0; d < D; ++d) {
              const bool visible = d < Sk && d < lim;
              const bool keep = visible && kept(b, h, i, d);
              if (visible) {
                ++vis;
                kept_n += keep ? 1 : 0;
              }
              const double expect = keep ? s / (double)lim : 0.0;
              const double got = (double)__half2float(j1.ho[(((size_t)b * H + h) * Sq + i) * D + d]);
              const double tol = 2e-3 * expect;
              const double err = std::fabs(got - expect);
              if (!(err <= tol)) ++bad_o;
              if (expect > 0.0) worst_o = std::max(worst_o, err / tol);
            }
          }
      if (bad_o) fails.push_back(fmt("forward O differs from the host mask / scaling in %zu elements", bad_o));
      if (bad_l) fails.push_back(fmt("forward LSE is not the undropped log(visible keys) in %zu rows", bad_l));
      if (vis >= 2000) {  // statistical sanity of the mask itself (6 sigma)
        const double frac = (double)kept_n / (double)vis;
        const double sd = std::sqrt((double)pc.p * (1.0 - (double)pc.p) / (double)vis);
        if (std::fabs(frac - (1.0 - (double)pc.p)) > 6.0 * sd)
          fails.push_back(fmt("keep fraction %.4f deviates from %.4f by more than 6 sigma (%zu elements)", frac,
                              1.0 - (double)pc.p, vis));
      }
      if (std::memcmp(j1.ho.data(), j2.ho.data(), j1.ho.bytes()) != 0 ||
          std::memcmp(j1.hl.data(), j2.hl.data(), j1.hl.bytes()) != 0)
        fails.push_back("two identical dropout forward calls produced different O / LSE");

      // dV probe (one-hot dO): dV[b, hk, j, g * Sq + i] = M[b, hk * G + g, i, j] * s / visible(i).
      size_t bad_dv1 = 0, bad_dk = 0, bad_dv2 = 0, bad_dq = 0;
      for (int b = 0; b < B; ++b)
        for (int hk_ = 0; hk_ < Hk; ++hk_)
          for (int j = 0; j < Sk; ++j)
            for (int col = 0; col < D; ++col) {
              double expect = 0.0;
              if (col < G * Sq) {
                const int g = col / Sq, i = col % Sq;
                const long long lim = lim_of(i);
                if (j < lim && kept(b, hk_ * G + g, i, j)) expect = s / (double)lim;
              }
              const double got = (double)__half2float(j1.hdv[(((size_t)b * Hk + hk_) * Sk + j) * D + col]);
              if (!(std::fabs(got - expect) <= 3e-3 * expect)) ++bad_dv1;
            }
      // dK = scale * dS^T Q = 0 exactly because Q = 0.
      for (size_t i = 0; i < nk; ++i)
        if (__half2float(j1.hdk[i]) != 0.f || __half2float(j2.hdk[i]) != 0.f) ++bad_dk;
      // dQ probe (all-ones dO, identity K / V): dQ[i, j] = scale * s / vis * (M[i, j] - cnt_i / vis), 0 for j >= vis.
      for (int b = 0; b < B; ++b)
        for (int h = 0; h < H; ++h)
          for (int i = 0; i < Sq; ++i) {
            const long long lim = lim_of(i);
            long long cnt = 0;
            for (long long j = 0; j < lim; ++j) cnt += kept(b, h, i, (int)j) ? 1 : 0;
            for (int col = 0; col < D; ++col) {
              double expect = 0.0, tol = 0.0;
              if (lim > 0 && col < lim) {
                const double unit = (double)scale * s / (double)lim;
                const double rho = (double)cnt / (double)lim;
                expect = unit * ((kept(b, h, i, col) ? 1.0 : 0.0) - rho);
                tol = 6e-3 * unit * (1.0 + rho) + 1.5e-3 * std::fabs(expect);
              }
              const double got = (double)__half2float(j2.hdq[(((size_t)b * H + h) * Sq + i) * D + col]);
              if (!(std::fabs(got - expect) <= tol)) ++bad_dq;
            }
          }
      // dV with all-ones dO: every column equals the group sum over (g, i) of M * s / visible(i).
      for (int b = 0; b < B; ++b)
        for (int hk_ = 0; hk_ < Hk; ++hk_)
          for (int j = 0; j < Sk; ++j) {
            double sum = 0.0;
            for (int g = 0; g < G; ++g)
              for (int i = 0; i < Sq; ++i) {
                const long long lim = lim_of(i);
                if (j < lim && kept(b, hk_ * G + g, i, j)) sum += s / (double)lim;
              }
            for (int col = 0; col < D; ++col) {
              const double got = (double)__half2float(j2.hdv[(((size_t)b * Hk + hk_) * Sk + j) * D + col]);
              if (!(std::fabs(got - sum) <= 4e-3 * sum)) ++bad_dv2;
            }
          }
      if (bad_dv1) fails.push_back(fmt("backward dV (one-hot dO) mask differs from the host mask in %zu elements", bad_dv1));
      if (bad_dk) fails.push_back(fmt("dK is not exactly zero for Q = 0 in %zu elements", bad_dk));
      if (bad_dq) fails.push_back(fmt("backward dQ mask probe differs from the host mask in %zu elements", bad_dq));
      if (bad_dv2) fails.push_back(fmt("backward dV (all-ones dO) group sum differs from the host mask in %zu elements", bad_dv2));
      report_drop(name, fails,
                  fmt("O/LSE/dV/dQ/dV-sum mask-exact vs %s (keep %.3f of %zu visible; O worst %.3fx)",
                      device_state ? "host Philox, seed/offset read from device words" : "host Philox and cuRAND",
                      vis ? (double)kept_n / (double)vis : 0.0, vis, worst_o));
    } catch (const CudaFail& e) {
      printf("[FAIL] %s CUDA error: %s\n", name.c_str(), e.what());
      record(FAIL, name);
    } catch (const std::exception& e) {
      printf("[FAIL] %s exception: %s\n", name.c_str(), e.what());
      record(FAIL, name);
    }
  }
}

static void fill_rand_half(Pinned<__half>& x, Rng& rng, double amp) {
  for (size_t i = 0; i < x.size(); ++i) x[i] = __float2half_rn((float)(amp * rng.sym()));
}

struct NumCfg {
  int B, H, Hk, Sq, Sk, D, causal;
  float p;
  uint64_t seed, off;
};

static void test_dropout_numeric(uint64_t base_seed, cudaStream_t st, bool quick, bool device_state) {
  const NumCfg cfgs[] = {
      {2, 4, 2, 70, 90, 64, 0, 0.2f, 0x1111222233334444ULL, 0ULL},
      {1, 6, 2, 130, 65, 128, 1, 0.5f, 0xABCDEF0123456789ULL, 17ULL},
      {2, 2, 2, 33, 150, 160, 0, 0.1f, 42ULL, (1ULL << 33) + 5ULL},
      {1, 3, 1, 200, 200, 100, 1, 0.7f, 0xFEDCBA9876543210ULL, 1ULL},
      {1, 2, 2, 64, 64, 256, 0, 0.5f, 2024ULL, 99ULL},
      {1, 2, 1, 40, 40, 192, 1, 0.3f, 77ULL, 123456789ULL},
      {1, 1, 1, 17, 129, 64, 1, 0.9f, 5ULL, 0ULL},
      {1, 2, 2, 129, 17, 64, 1, 0.5f, 11ULL, 3ULL},
      {1, 1, 1, 48, 48, 32, 0, 0.05f, 1ULL, 0ULL}};
  const size_t ncfg = (quick || device_state) ? 4 : sizeof(cfgs) / sizeof(cfgs[0]);
  for (size_t ci = 0; ci < ncfg; ++ci) {
    const NumCfg& nc = cfgs[ci];
    const std::string name = fmt("%s/B%d_H%d_Hk%d_Sq%d_Sk%d_D%d_%s_p%.2f", device_state ? "dropout-oracle-device" : "dropout-oracle",
                                 nc.B, nc.H, nc.Hk, nc.Sq, nc.Sk, nc.D, nc.causal ? "causal" : "full", (double)nc.p);
    try {
      const int B = nc.B, H = nc.H, Hk = nc.Hk, Sq = nc.Sq, Sk = nc.Sk, D = nc.D;
      const int G = H / Hk;
      const float scale = (float)(1.0 / std::sqrt((double)D));
      DevState state;  // written and used only when device_state
      DropIO c = {B, H, Hk, Sq, Sk, D, nc.causal, scale, nc.p, nc.seed, nc.off, false};
      if (device_state) {
        state.set(nc.seed, nc.off, st);
        c = device_io(c, state);
      }
      const size_t nq = (size_t)B * H * Sq * D, nk = (size_t)B * Hk * Sk * D, nl = (size_t)B * H * Sq;
      Rng rng(base_seed ^ fnv1a(name));
      Pinned<__half> hq(nq), hk(nk), hv(nk), hdo(nq);
      fill_rand_half(hq, rng, 2.0);
      fill_rand_half(hk, rng, 2.0);
      fill_rand_half(hv, rng, 1.0);
      fill_rand_half(hdo, rng, 1.0);
      DropJob job(c, hq.data(), hk.data(), hv.data(), hdo.data());
      job.enqueue(st);
      std::vector<std::string> fails;
      job.check(st, fails);

      std::vector<unsigned char> mask;
      host_dropout_mask(mask, (long long)B * H, Sq, Sk, nc.seed, nc.off, nc.p);
      const double dscale = (double)(float)(1.0 / (1.0 - (double)nc.p));
      std::vector<double> qd, kd, vd, dod;
      to_double(hq.data(), nq, qd);
      to_double(hk.data(), nk, kd);
      to_double(hv.data(), nk, vd);
      to_double(hdo.data(), nq, dod);
      std::vector<double> o_ref(nq), oa(nq), lse_ref(nl), dq_ref(nq), dqa(nq), dk_ref(nk, 0.0), dka(nk, 0.0),
          dv_ref(nk, 0.0), dva(nk, 0.0), tmp, dkh((size_t)Sk * D), dvh((size_t)Sk * D), dkah((size_t)Sk * D),
          dvah((size_t)Sk * D);
      for (int b = 0; b < B; ++b)
        for (int h = 0; h < H; ++h) {
          const size_t bh = (size_t)b * H + h;
          const size_t kvs = (size_t)b * Hk + h / G;
          const unsigned char* keep = mask.data() + bh * (size_t)Sq * Sk;
          ref_forward_slice(qd.data() + bh * Sq * D, kd.data() + kvs * Sk * D, vd.data() + kvs * Sk * D, Sq, Sk, D,
                            (double)scale, nc.causal != 0, o_ref.data() + bh * Sq * D, oa.data() + bh * Sq * D,
                            lse_ref.data() + bh * Sq, tmp, keep, dscale);
          ref_backward_slice(qd.data() + bh * Sq * D, kd.data() + kvs * Sk * D, vd.data() + kvs * Sk * D,
                             dod.data() + bh * Sq * D, o_ref.data() + bh * Sq * D, lse_ref.data() + bh * Sq, Sq, Sk, D,
                             (double)scale, nc.causal != 0, dq_ref.data() + bh * Sq * D, dkh.data(), dvh.data(),
                             dqa.data() + bh * Sq * D, dkah.data(), dvah.data(), keep, dscale);
          for (size_t t = 0; t < (size_t)Sk * D; ++t) {
            dk_ref[kvs * Sk * D + t] += dkh[t];
            dka[kvs * Sk * D + t] += dkah[t];
            dv_ref[kvs * Sk * D + t] += dvh[t];
            dva[kvs * Sk * D + t] += dvah[t];
          }
        }
      Stats so("O"), sl("LSE"), sdq("dQ"), sdk("dK"), sdv("dV");
      cmp_half(so, job.ho.data(), o_ref.data(), oa.data(), nq, D, FWD_COEF, "O");
      cmp_lse(sl, job.hl.data(), lse_ref.data(), nl, "LSE");
      cmp_half(sdq, job.hdq.data(), dq_ref.data(), dqa.data(), nq, D, BWD_COEF, "dQ");
      cmp_half(sdk, job.hdk.data(), dk_ref.data(), dka.data(), nk, D, BWD_COEF, "dK");
      cmp_half(sdv, job.hdv.data(), dv_ref.data(), dva.data(), nk, D, BWD_COEF, "dV");
      const Stats* all[] = {&so, &sl, &sdq, &sdk, &sdv};
      for (size_t i = 0; i < 5; ++i)
        if (all[i]->bad)
          fails.push_back(fmt("%s: %zu of %zu elements outside tolerance", all[i]->name.c_str(), all[i]->bad, all[i]->n));
      report_drop(name, fails,
                  so.brief() + " " + sl.brief() + " " + sdq.brief() + " " + sdk.brief() + " " + sdv.brief() +
                      " (error / tolerance)");
    } catch (const CudaFail& e) {
      printf("[FAIL] %s CUDA error: %s\n", name.c_str(), e.what());
      record(FAIL, name);
    } catch (const std::exception& e) {
      printf("[FAIL] %s exception: %s\n", name.c_str(), e.what());
      record(FAIL, name);
    }
  }
}

static void test_dropout_properties(uint64_t base_seed, cudaStream_t st) {
  const std::string name = "dropout-properties";
  try {
    const int B = 2, H = 4, Hk = 2, Sq = 50, Sk = 70, D = 64;
    const int G = H / Hk;
    const float scale = (float)(1.0 / std::sqrt((double)D));
    const DropIO c = {B, H, Hk, Sq, Sk, D, 1, scale, 0.3f, 0xA5A5A5A55A5A5A5AULL, 0x1234567ULL, false};
    const size_t nq = (size_t)B * H * Sq * D, nk = (size_t)B * Hk * Sk * D;
    Rng rng(base_seed ^ fnv1a(name));
    Pinned<__half> hq(nq), hk(nk), hv(nk), hdo(nq);
    fill_rand_half(hq, rng, 2.0);
    fill_rand_half(hk, rng, 2.0);
    fill_rand_half(hv, rng, 1.0);
    fill_rand_half(hdo, rng, 1.0);
    std::vector<std::string> fails;
    std::vector<std::string> done;
    auto run = [&](const DropIO& cc, size_t qoff, size_t koff, DropJob*& out_job, std::unique_ptr<DropJob>& holder) {
      holder.reset(new DropJob(cc, hq.data() + qoff, hk.data() + koff, hv.data() + koff, hdo.data() + qoff));
      holder->enqueue(st);
      holder->check(st, fails);
      out_job = holder.get();
    };
    std::unique_ptr<DropJob> hbase, hrep, hseed, hoff, hplain, hzero, hbatch;
    DropJob *base = nullptr, *rep = nullptr, *seedj = nullptr, *offj = nullptr, *plain = nullptr, *zero = nullptr,
            *batch = nullptr;
    run(c, 0, 0, base, hbase);
    run(c, 0, 0, rep, hrep);
    if (!jobs_bitwise_equal(*base, *rep)) fails.push_back("repeated dropout forward + backward is not bitwise identical");
    done.push_back("repeat");

    DropIO cs = c;
    cs.seed ^= 1ULL;
    run(cs, 0, 0, seedj, hseed);
    if (std::memcmp(base->ho.data(), seedj->ho.data(), base->ho.bytes()) == 0)
      fails.push_back("changing the seed did not change O");
    DropIO co = c;
    co.off += 1;
    run(co, 0, 0, offj, hoff);
    if (std::memcmp(base->ho.data(), offj->ho.data(), base->ho.bytes()) == 0)
      fails.push_back("changing the offset did not change O");
    done.push_back("seed/offset sensitivity");

    DropIO cp = c;
    cp.plain = true;
    run(cp, 0, 0, plain, hplain);
    DropIO cz = c;
    cz.p = 0.f;
    cz.seed = 0xFFFFFFFFFFFFFFFFULL;
    cz.off = 0xFFFFFFFFFFFFFFFFULL;  // ignored at p == 0
    run(cz, 0, 0, zero, hzero);
    if (!jobs_bitwise_equal(*plain, *zero)) fails.push_back("p == 0 is not bitwise identical to the no-dropout entry points");
    if (std::memcmp(base->ho.data(), plain->ho.data(), base->ho.bytes()) == 0)
      fails.push_back("p = 0.3 produced the no-dropout output");
    if (std::memcmp(base->hl.data(), plain->hl.data(), base->hl.bytes()) != 0) fails.push_back("dropout changed the saved LSE");
    done.push_back("p=0 == plain");

    // Batch-slice invariance: batch 1 of the B = 2 call equals a B = 1 call on batch 1 with the advanced offset.
    DropIO cb = c;
    cb.B = 1;
    cb.off = c.off + (uint64_t)H * Sq * Sk;
    run(cb, (size_t)H * Sq * D, (size_t)Hk * Sk * D, batch, hbatch);
    const size_t q1 = (size_t)H * Sq * D, k1 = (size_t)Hk * Sk * D;
    if (std::memcmp(base->ho.data() + q1, batch->ho.data(), q1 * sizeof(__half)) != 0 ||
        std::memcmp(base->hl.data() + (size_t)H * Sq, batch->hl.data(), (size_t)H * Sq * sizeof(float)) != 0 ||
        std::memcmp(base->hdq.data() + q1, batch->hdq.data(), q1 * sizeof(__half)) != 0 ||
        std::memcmp(base->hdk.data() + k1, batch->hdk.data(), k1 * sizeof(__half)) != 0 ||
        std::memcmp(base->hdv.data() + k1, batch->hdv.data(), k1 * sizeof(__half)) != 0)
      fails.push_back("batch-1 slice of the batched call differs from a single-batch call with the advanced offset");
    done.push_back("batch slice");

    // Head-slice invariance (query head h with K/V head h / G): O, LSE and dQ equal a 1-head call at offset + h * Sq * Sk.
    for (int h = 1; h < H; h += H - 2) {  // h = 1 and h = H - 1
      DropIO ch = c;
      ch.B = 1;
      ch.H = 1;
      ch.Hk = 1;
      ch.off = c.off + (uint64_t)h * Sq * Sk;
      DropJob* hj = nullptr;
      std::unique_ptr<DropJob> hh;
      run(ch, (size_t)h * Sq * D, (size_t)(h / G) * Sk * D, hj, hh);
      if (std::memcmp(base->ho.data() + (size_t)h * Sq * D, hj->ho.data(), (size_t)Sq * D * sizeof(__half)) != 0 ||
          std::memcmp(base->hl.data() + (size_t)h * Sq, hj->hl.data(), (size_t)Sq * sizeof(float)) != 0 ||
          std::memcmp(base->hdq.data() + (size_t)h * Sq * D, hj->hdq.data(), (size_t)Sq * D * sizeof(__half)) != 0)
        fails.push_back(fmt("query head %d of the GQA call differs from a single-head call at the advanced offset", h));
    }
    done.push_back("head slice");

    // Concurrent streams: two dropout jobs (different seeds) overlap; the host copies of the dropout arguments are
    // overwritten right after enqueue, so results can depend only on the by-value arguments captured at launch.
    DropIO c2 = c;
    c2.seed = 0x0F0F0F0F12345678ULL;
    DropJob* ref2 = nullptr;
    std::unique_ptr<DropJob> href2;
    run(c2, 0, 0, ref2, href2);
    cudaStream_t s1 = nullptr, s2 = nullptr;
    CK(cudaStreamCreateWithFlags(&s1, cudaStreamNonBlocking));
    CK(cudaStreamCreateWithFlags(&s2, cudaStreamNonBlocking));
    {
      DropJob ja(c, hq.data(), hk.data(), hv.data(), hdo.data());
      DropJob jb(c2, hq.data(), hk.data(), hv.data(), hdo.data());
      ja.enqueue(s1);
      jb.enqueue(s2);
      ja.c.seed = 0;
      jb.c.seed = 0;
      ja.c.p = 0.f;
      jb.c.p = 0.f;
      ja.check(s1, fails);
      jb.check(s2, fails);
      if (!jobs_bitwise_equal(ja, *base)) fails.push_back("concurrent stream 1 result differs from the serial result");
      if (!jobs_bitwise_equal(jb, *ref2)) fails.push_back("concurrent stream 2 result differs from the serial result");
    }
    CK(cudaStreamDestroy(s1));
    CK(cudaStreamDestroy(s2));
    done.push_back("concurrent streams");
    std::string detail;
    for (size_t i = 0; i < done.size(); ++i) detail += (i ? ", " : "") + done[i];
    report_drop(name, fails, detail);
  } catch (const CudaFail& e) {
    printf("[FAIL] %s CUDA error: %s\n", name.c_str(), e.what());
    record(FAIL, name);
  } catch (const std::exception& e) {
    printf("[FAIL] %s exception: %s\n", name.c_str(), e.what());
    record(FAIL, name);
  }
}

static void test_dropout_validation(cudaStream_t st) {
  try {
    const int B = 1, H = 2, Hk = 1, Sq = 8, Sk = 8, D = 64;
    const size_t nq = (size_t)B * H * Sq * D, nk = (size_t)B * Hk * Sk * D, nl = (size_t)B * H * Sq;
    const uint64_t total = (uint64_t)B * H * Sq * Sk;
    DevMem q(nq * 2), k(nk * 2), v(nk * 2), o(nq * 2), dO(nq * 2), dq(nq * 2), dk(nk * 2), dv(nk * 2), lse(nl * 4);
    DevMem* all[] = {&q, &k, &v, &o, &dO, &dq, &dk, &dv, &lse};
    DevMem* outs[] = {&o, &dq, &dk, &dv, &lse};
    struct VCase {
      const char* what;
      float p;
      uint64_t off;
      int h, hk;
      bool must_fail;
    };
    const VCase cs[] = {{"p=-0.1", -0.1f, 0, H, Hk, true},
                        {"p=1", 1.0f, 0, H, Hk, true},
                        {"p=1.5", 1.5f, 0, H, Hk, true},
                        {"p=NaN", std::nanf(""), 0, H, Hk, true},
                        {"p=+inf", INFINITY, 0, H, Hk, true},
                        {"p=-inf", -INFINITY, 0, H, Hk, true},
                        {"offset + count overflows 2^64", 0.5f, UINT64_MAX - total + 1, H, Hk, true},
                        {"heads_q not a multiple of heads_k", 0.5f, 0, 2, 3, true},
                        {"largest accepted offset", 0.5f, UINT64_MAX - total, H, Hk, false},
                        {"p=0 ignores an overflowing offset", 0.f, UINT64_MAX, H, Hk, false}};
    for (size_t ci = 0; ci < sizeof(cs) / sizeof(cs[0]); ++ci) {
      const VCase& t = cs[ci];
      const std::string name = std::string("dropout-validation/") + t.what;
      for (size_t i = 0; i < sizeof(all) / sizeof(all[0]); ++i) all[i]->fill_sentinel(st);
      CK(cudaStreamSynchronize(st));
      (void)cudaGetLastError();
      const cudaError_t ef = xavier_fa_forward_dropout_gqa(q.p<__half>(), k.p<__half>(), v.p<__half>(), o.p<__half>(),
                                                           lse.p<float>(), B, t.h, t.hk, Sq, Sk, D, 0.125f, 0, t.p, 1234ULL,
                                                           t.off, st);
      const cudaError_t eb = xavier_fa_backward_dropout_gqa(q.p<__half>(), k.p<__half>(), v.p<__half>(), o.p<__half>(),
                                                            lse.p<float>(), dO.p<__half>(), dq.p<__half>(), dk.p<__half>(),
                                                            dv.p<__half>(), B, t.h, t.hk, Sq, Sk, D, 0.125f, 0, t.p, 1234ULL,
                                                            t.off, st);
      const cudaError_t sync = cudaStreamSynchronize(st);
      std::vector<std::string> fails;
      std::string why;
      if (t.must_fail) {
        if (ef != cudaErrorInvalidValue) fails.push_back(std::string("forward returned ") + cudaGetErrorName(ef));
        if (eb != cudaErrorInvalidValue) fails.push_back(std::string("backward returned ") + cudaGetErrorName(eb));
        for (size_t i = 0; i < sizeof(outs) / sizeof(outs[0]); ++i)
          if (!outs[i]->body_is_sentinel(st, why)) fails.push_back("output written: " + why);
      } else {
        if (ef != cudaSuccess) fails.push_back(std::string("forward returned ") + cudaGetErrorName(ef));
        if (eb != cudaSuccess) fails.push_back(std::string("backward returned ") + cudaGetErrorName(eb));
        if (sync != cudaSuccess) fails.push_back(std::string("stream failed: ") + cudaGetErrorName(sync));
      }
      for (size_t i = 0; i < sizeof(outs) / sizeof(outs[0]); ++i)
        if (!outs[i]->guards_intact(st, why)) fails.push_back("output guard: " + why);
      (void)cudaGetLastError();
      report_drop(name, fails, "");
    }
  } catch (const CudaFail& e) {
    printf("[FAIL] dropout-validation CUDA error: %s\n", e.what());
    record(FAIL, "dropout-validation");
  }
}

// ---------------------------------------------------------------------------------------------------------
// device-resident Philox state: xavier_fa_{forward,backward}_dropout_gqa_device
// ---------------------------------------------------------------------------------------------------------
// Established when this runs on a GPU (nothing below has been observed to pass before that), through the public ABI only:
//  * test_dropout_probes / test_dropout_numeric with device_state: the mask probes (forward, dK/dV and dQ kernels against
//    the host Philox mask) and the CPU double-precision oracle (O, LSE, dQ, dK, dV) hold when seed / offset are read from
//    device words;
//  * equivalence: O, LSE, dQ, dK, dV are bitwise equal to the by-value call with the same values (GQA, causal, vector and
//    scalar dim paths, 64-bit seeds, offsets whose block counter crosses 2^32, the largest offset the by-value call accepts);
//    the library does not modify the words; rewriting the words changes the result to the by-value result of the new values;
//    p == 0 is bitwise the plain no-dropout call and does not inspect the pointers;
//  * stream order: single-thread kernels rewrite the words between back-to-back jobs with no host synchronisation and each
//    job uses the value current when its kernels run; rewriting between forward and backward changes the backward mask
//    exactly like a by-value backward with the new values; two streams with separate words do not interfere;
//  * no host synchronisation: both calls return while a spin kernel still occupies the stream (the host releases the spin
//    kernel only AFTER the calls returned; a call that waited for the stream would run into the spin kernel's cycle budget),
//    and the results follow words written behind the spin kernel, not the values present at enqueue time;
//  * CUDA graph: forward + backward captured once (global capture mode, after an eager warm-up of the same kernels) and replayed
//    five times with the words changed (a) by an eager kernel between replays, (b) by a host-to-device copy node inside the
//    graph that reads pinned host memory, (c) by a kernel node inside the graph that advances the offset by the reservation,
//    plus an eager reset between replays. Every replay is bitwise equal to the by-value call with the values it should have
//    used, and outputs are equal across replays exactly when those values are equal;
//  * validation: invalid p, null / misaligned / output-overlapping words and a heads mismatch are rejected without writes;
//    p == 0 and empty problems accept null words.
// NOT established: behaviour when offset + count overflows 2^64 (documented caller contract, deliberately not asserted);
// device pointers that are not GPU-accessible; mutation of the words concurrently with the kernels; any framework glue.

struct DevCfg {
  int B, H, Hk, Sq, Sk, D, causal;
  float p;
  uint64_t seed, off;
};

struct SeedOff {
  uint64_t seed, off;
};

static DropIO io_of(const DevCfg& g) {
  const float scale = (float)(1.0 / std::sqrt((double)g.D));
  return DropIO{g.B, g.H, g.Hk, g.Sq, g.Sk, g.D, g.causal, scale, g.p, g.seed, g.off, false};
}

static std::string cfg_tag(const DevCfg& g) {
  return fmt("B%d_H%d_Hk%d_Sq%d_Sk%d_D%d_%s_p%.2f", g.B, g.H, g.Hk, g.Sq, g.Sk, g.D, g.causal ? "causal" : "full",
             (double)g.p);
}

// Random FP16 inputs for one shape (pinned host copies; every job uploads them to its own guarded device buffers).
struct DropData {
  Pinned<__half> q, k, v, dO;
  DropData(const DropIO& c, uint64_t rng_seed)
      : q((size_t)c.B * c.H * c.Sq * c.D), k((size_t)c.B * c.Hk * c.Sk * c.D), v((size_t)c.B * c.Hk * c.Sk * c.D),
        dO((size_t)c.B * c.H * c.Sq * c.D) {
    Rng rng(rng_seed);
    fill_rand_half(q, rng, 2.0);
    fill_rand_half(k, rng, 2.0);
    fill_rand_half(v, rng, 1.0);
    fill_rand_half(dO, rng, 1.0);
  }
};

static std::unique_ptr<DropJob> new_job(const DropIO& c, const DropData& d) {
  return std::unique_ptr<DropJob>(new DropJob(c, d.q.data(), d.k.data(), d.v.data(), d.dO.data()));
}

struct StreamGuard {
  cudaStream_t s = nullptr;
  StreamGuard() { CK(cudaStreamCreateWithFlags(&s, cudaStreamNonBlocking)); }
  ~StreamGuard() {
    if (s) cudaStreamDestroy(s);
  }
  StreamGuard(const StreamGuard&) = delete;
  StreamGuard& operator=(const StreamGuard&) = delete;
};

// Two ints in mapped pinned host memory visible to both sides: [0] = release flag (host -> GPU), [1] = timed-out marker
// (GPU -> host).
struct MappedFlags {
  int* h_ = nullptr;
  int* d_ = nullptr;
  MappedFlags() {
    CK(cudaHostAlloc((void**)&h_, 2 * sizeof(int), cudaHostAllocMapped));
    h_[0] = 0;
    h_[1] = 0;
    const cudaError_t e = cudaHostGetDevicePointer((void**)&d_, h_, 0);
    if (e != cudaSuccess) {
      cudaFreeHost(h_);
      h_ = nullptr;
      CK(e);
    }
  }
  ~MappedFlags() {
    if (h_) cudaFreeHost(h_);
  }
  MappedFlags(const MappedFlags&) = delete;
  MappedFlags& operator=(const MappedFlags&) = delete;
  void release() { __atomic_store_n(h_, 1, __ATOMIC_SEQ_CST); }
  bool timed_out() const { return __atomic_load_n(h_ + 1, __ATOMIC_SEQ_CST) != 0; }
  int* device_flag() const { return d_; }
  int* device_timed_out() const { return d_ + 1; }
};

// Occupies the stream until the host sets *flag, or until `budget` GPU cycles passed (then *timed_out = 1), so a failure is
// bounded instead of a hang.
__global__ void spin_until_flag_kernel(const volatile int* flag, volatile int* timed_out, long long budget) {
  const long long t0 = clock64();
  while (*flag == 0) {
    if (clock64() - t0 > budget) {
      *timed_out = 1;
      return;
    }
  }
}

static void test_dropout_device_equivalence(uint64_t base_seed, cudaStream_t st) {
  const DevCfg cfgs[] = {
      {2, 4, 2, 70, 90, 64, 0, 0.2f, 0x1111222233334444ULL, 0ULL},
      {1, 6, 2, 130, 65, 128, 1, 0.5f, 0xABCDEF0123456789ULL, 17ULL},
      {2, 2, 2, 33, 150, 100, 0, 0.1f, 42ULL, (1ULL << 33) + 5ULL},  // dim not a multiple of 8: scalar load path
      // largest offset the by-value call accepts: the 1 * 2 * 40 * 40 reserved stream values end exactly at 2^64
      {1, 2, 1, 40, 40, 192, 1, 0.3f, 0xFFFFFFFFFFFFFFFFULL, UINT64_MAX - 3200ULL},
      {1, 1, 1, 50, 50, 256, 0, 0.9f, 7ULL, (1ULL << 34) - 37ULL},  // block counter crosses 2^32 inside the call
      {1, 8, 1, 12, 64, 32, 1, 0.75f, 0x8000000000000001ULL, 0xFFFFFFFFULL * 4ULL + 1ULL}};  // MQA
  for (size_t ci = 0; ci < sizeof(cfgs) / sizeof(cfgs[0]); ++ci) {
    const DevCfg& g = cfgs[ci];
    const std::string name = "dropout-device/equivalence_" + cfg_tag(g);
    try {
      const DropIO cv = io_of(g);
      const DropData data(cv, base_seed ^ fnv1a(name));
      DevState state;
      state.mem.fill_sentinel(st);
      state.set(g.seed, g.off, st);
      const DropIO cd = device_io(cv, state);
      std::vector<std::string> fails;
      std::unique_ptr<DropJob> ref = new_job(cv, data), dev = new_job(cd, data);
      ref->enqueue(st);
      dev->enqueue(st);
      ref->check(st, fails);
      dev->check(st, fails);
      if (!jobs_bitwise_equal(*ref, *dev))
        fails.push_back("device-state O / LSE / dQ / dK / dV differ bitwise from the by-value call with the same seed / offset");
      uint64_t ws = 0, wo = 0;
      state.read(st, ws, wo);
      if (ws != g.seed || wo != g.off) fails.push_back("the library modified the device state words");
      std::string why;
      if (!state.mem.guards_intact(st, why)) fails.push_back("state buffer " + why);

      // The words really drive the mask: rewriting them gives the by-value result of the new values (and a different O).
      const uint64_t seed2 = g.seed ^ 0xA5A5A5A5A5A5A5A5ULL, off2 = 12345ULL;
      state.set(seed2, off2, st);
      DropIO cv2 = cv;
      cv2.seed = seed2;
      cv2.off = off2;
      std::unique_ptr<DropJob> ref2 = new_job(cv2, data), dev2 = new_job(cd, data);
      ref2->enqueue(st);
      dev2->enqueue(st);
      ref2->check(st, fails);
      dev2->check(st, fails);
      if (!jobs_bitwise_equal(*ref2, *dev2))
        fails.push_back("after rewriting the words the device-state result differs bitwise from the by-value call with the new values");
      if (std::memcmp(dev->ho.data(), dev2->ho.data(), dev->ho.bytes()) == 0)
        fails.push_back("rewriting the state words did not change O");
      report_drop(name, fails, "bitwise equal to by-value (O, LSE, dQ, dK, dV); words unmodified; rewriting them follows");
    } catch (const CudaFail& e) {
      printf("[FAIL] %s CUDA error: %s\n", name.c_str(), e.what());
      record(FAIL, name);
    } catch (const std::exception& e) {
      printf("[FAIL] %s exception: %s\n", name.c_str(), e.what());
      record(FAIL, name);
    }
  }
}

static void test_dropout_device_p0(uint64_t base_seed, cudaStream_t st) {
  const std::string name = "dropout-device/p0-is-plain-no-dropout";
  try {
    const DevCfg g = {2, 4, 2, 50, 70, 64, 1, 0.3f, 0xA5A5A5A55A5A5A5AULL, 0x1234567ULL};
    const DropIO base = io_of(g);
    const DropData data(base, base_seed ^ fnv1a(name));
    DevState ok, garbage;
    ok.set(g.seed, g.off, st);
    garbage.set(UINT64_MAX, UINT64_MAX, st);  // an offset that would overflow: p == 0 must never use it
    DropIO cp = base;
    cp.plain = true;
    DropIO cn = base;  // device entry point, p == 0, null words
    cn.p = 0.f;
    cn.device = true;
    DropIO cg = device_io(base, garbage);  // device entry point, p == 0, words holding garbage
    cg.p = 0.f;
    const DropIO cd = device_io(base, ok);  // device entry point, p = 0.3
    std::unique_ptr<DropJob> plain = new_job(cp, data), nul = new_job(cn, data), gar = new_job(cg, data),
                             drop = new_job(cd, data);
    plain->enqueue(st);
    nul->enqueue(st);
    gar->enqueue(st);
    drop->enqueue(st);
    std::vector<std::string> fails;
    plain->check(st, fails);
    nul->check(st, fails);
    gar->check(st, fails);
    drop->check(st, fails);
    if (!jobs_bitwise_equal(*plain, *nul)) fails.push_back("p == 0 with null words is not bitwise the plain no-dropout call");
    if (!jobs_bitwise_equal(*plain, *gar)) fails.push_back("p == 0 with garbage words is not bitwise the plain no-dropout call");
    if (std::memcmp(plain->ho.data(), drop->ho.data(), plain->ho.bytes()) == 0)
      fails.push_back("p = 0.3 through the device words produced the no-dropout output");
    if (std::memcmp(plain->hl.data(), drop->hl.data(), plain->hl.bytes()) != 0)
      fails.push_back("dropout through the device words changed the saved LSE");
    report_drop(name, fails, "p == 0: bitwise plain call, words (null or garbage) not inspected; p > 0 differs, LSE unchanged");
  } catch (const CudaFail& e) {
    printf("[FAIL] %s CUDA error: %s\n", name.c_str(), e.what());
    record(FAIL, name);
  } catch (const std::exception& e) {
    printf("[FAIL] %s exception: %s\n", name.c_str(), e.what());
    record(FAIL, name);
  }
}

static void test_dropout_device_stream_order(uint64_t base_seed, cudaStream_t st) {
  const std::string name = "dropout-device/words-rewritten-on-stream";
  try {
    const DevCfg g = {2, 4, 2, 50, 70, 128, 1, 0.3f, 0, 0};
    const DropIO cv = io_of(g);
    const SeedOff S[3] = {{0x0123456789abcdefULL, 1000ULL},
                          {0x0123456789abcdefULL, 1007ULL},
                          {0xfedcba9876543210ULL, (1ULL << 34) - 100ULL}};
    const DropData data(cv, base_seed ^ fnv1a(name));
    DevState state;
    const DropIO cd = device_io(cv, state);
    std::vector<std::string> fails;
    std::unique_ptr<DropJob> dj[3], rj[3];

    // (1) Three jobs enqueued back to back with no host synchronisation; the words are rewritten on the stream between
    // them, so the host cannot have sampled the value that a job's kernels will see.
    for (int i = 0; i < 3; ++i) {
      state.set(S[i].seed, S[i].off, st);
      dj[i] = new_job(cd, data);
      dj[i]->enqueue(st);
    }
    for (int i = 0; i < 3; ++i) {
      DropIO cr = cv;
      cr.seed = S[i].seed;
      cr.off = S[i].off;
      rj[i] = new_job(cr, data);
      rj[i]->enqueue(st);
    }
    for (int i = 0; i < 3; ++i) {
      dj[i]->check(st, fails);
      rj[i]->check(st, fails);
      if (!jobs_bitwise_equal(*dj[i], *rj[i]))
        fails.push_back(fmt("job %d: device-state result differs bitwise from the by-value call with the words current when it ran", i));
    }
    for (int i = 0; i < 2; ++i)
      if (std::memcmp(dj[i]->ho.data(), dj[i + 1]->ho.data(), dj[i]->ho.bytes()) == 0)
        fails.push_back(fmt("jobs %d and %d ran with different words but produced identical O", i, i + 1));

    // (2) Two streams, each with its own words, overlapping in time.
    {
      StreamGuard sg1, sg2;
      DevState sa, sb;
      sa.set(S[0].seed, S[0].off, sg1.s);
      sb.set(S[1].seed, S[1].off, sg2.s);
      std::unique_ptr<DropJob> ja = new_job(device_io(cv, sa), data), jb = new_job(device_io(cv, sb), data);
      ja->enqueue(sg1.s);
      jb->enqueue(sg2.s);
      ja->check(sg1.s, fails);
      jb->check(sg2.s, fails);
      if (!jobs_bitwise_equal(*ja, *rj[0])) fails.push_back("concurrent stream 1 differs from the by-value result for its words");
      if (!jobs_bitwise_equal(*jb, *rj[1])) fails.push_back("concurrent stream 2 differs from the by-value result for its words");
    }

    // (3) Words rewritten between forward and backward: the backward kernels read the words when THEY execute, so backward
    // must use the new mask while forward used the old one (equals a by-value forward(S0) + backward(S1)).
    {
      state.set(S[0].seed, S[0].off, st);
      std::unique_ptr<DropJob> ds = new_job(cd, data);
      ds->mid_state = &state;
      ds->mid_seed = S[1].seed;
      ds->mid_off = S[1].off;
      DropIO ca = cv, cb = cv;
      ca.seed = S[0].seed;
      ca.off = S[0].off;
      cb.seed = S[1].seed;
      cb.off = S[1].off;
      std::unique_ptr<DropJob> rs = new_job(ca, data);
      rs->split_bwd = true;
      rs->bwd_c = cb;
      ds->enqueue(st);
      rs->enqueue(st);
      ds->check(st, fails);
      rs->check(st, fails);
      if (!jobs_bitwise_equal(*ds, *rs))
        fails.push_back("words rewritten between forward and backward: result differs bitwise from by-value forward(S0) + backward(S1)");
      if (std::memcmp(ds->ho.data(), dj[0]->ho.data(), ds->ho.bytes()) != 0 ||
          std::memcmp(ds->hl.data(), dj[0]->hl.data(), ds->hl.bytes()) != 0)
        fails.push_back("forward of the split job differs from the consistent job with the same first words");
      if (std::memcmp(ds->hdq.data(), dj[0]->hdq.data(), ds->hdq.bytes()) == 0)
        fails.push_back("backward did not see the rewritten words (dQ equals the consistent-mask dQ)");
      uint64_t ws = 0, wo = 0;
      state.read(st, ws, wo);
      if (ws != S[1].seed || wo != S[1].off) fails.push_back("words after the split job are not the rewritten values");
    }
    report_drop(name, fails,
                "3 back-to-back jobs with on-stream rewrites, 2 concurrent streams, rewrite between forward and backward");
  } catch (const CudaFail& e) {
    printf("[FAIL] %s CUDA error: %s\n", name.c_str(), e.what());
    record(FAIL, name);
  } catch (const std::exception& e) {
    printf("[FAIL] %s exception: %s\n", name.c_str(), e.what());
    record(FAIL, name);
  }
}

static void test_dropout_device_no_host_sync(uint64_t base_seed, cudaStream_t st) {
  const std::string name = "dropout-device/no-host-sync-state-read-in-stream-order";
  try {
    int dev = 0, khz = 0;
    CK(cudaGetDevice(&dev));
    CK(cudaDeviceGetAttribute(&khz, cudaDevAttrClockRate, dev));
    const long long budget = (long long)(khz > 0 ? khz : 1000000) * 1000LL * 10LL;  // about 10 s of GPU cycles
    const DevCfg g = {2, 4, 2, 50, 70, 128, 1, 0.3f, 0, 0};
    const DropIO cv = io_of(g);
    const SeedOff stale = {0x1111111122222222ULL, 77ULL}, fresh = {0x3333333344444444ULL, 5000ULL};
    const DropData data(cv, base_seed ^ fnv1a(name));
    DevState state;
    const DropIO cd = device_io(cv, state);
    std::vector<std::string> fails;

    // Warm-up with the same configuration: first launches load the kernels lazily and apply cudaFuncSetAttribute, which is
    // not what is under test. It also records the result for the values present when the timed jobs are enqueued.
    state.set(stale.seed, stale.off, st);
    std::unique_ptr<DropJob> warm = new_job(cd, data);
    warm->enqueue(st);
    warm->check(st, fails);

    // Everything that allocates (and may therefore synchronise) happens before the stream is blocked.
    MappedFlags flags;
    std::unique_ptr<DropJob> job = new_job(cd, data);
    job->prepare(st);  // do not measure CUDA memset/copy instrumentation as library launch latency
    spin_until_flag_kernel<<<1, 1, 0, st>>>(flags.device_flag(), flags.device_timed_out(), budget);
    CK(cudaGetLastError());
    state.set(fresh.seed, fresh.off, st);  // runs only after the spin kernel returned; at enqueue time the words are stale
    const auto t0 = std::chrono::steady_clock::now();
    job->compute(st);
    const double enq_ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count();
    const cudaError_t busy = cudaStreamQuery(st);
    (void)cudaGetLastError();
    flags.release();  // only now may the spin kernel finish
    job->download(st);
    job->check(st, fails);
    if (busy != cudaErrorNotReady)
      fails.push_back(fmt("cudaStreamQuery returned %s right after the calls returned (expected cudaErrorNotReady: the stream "
                          "is blocked by the spin kernel, so the calls must not have waited for it)",
                          cudaGetErrorName(busy)));
    if (flags.timed_out())
      fails.push_back("the spin kernel gave up after about 10 s: a call blocked on the stream (hidden host/device "
                      "synchronisation), or the host release store never became visible to the GPU");

    DropIO cr = cv;
    cr.seed = fresh.seed;
    cr.off = fresh.off;
    std::unique_ptr<DropJob> ref = new_job(cr, data);
    ref->enqueue(st);
    ref->check(st, fails);
    if (!jobs_bitwise_equal(*ref, *job))
      fails.push_back("results do not equal the by-value call with the words written behind the spin kernel");
    if (std::memcmp(warm->ho.data(), job->ho.data(), job->ho.bytes()) == 0)
      fails.push_back("results equal those of the values present at enqueue time: the words were not read in stream order");
    report_drop(name, fails,
                fmt("calls returned in %.2f ms with the stream blocked (cudaStreamQuery = %s); results follow the words "
                    "written behind the spin kernel",
                    enq_ms, cudaGetErrorName(busy)));
  } catch (const CudaFail& e) {
    printf("[FAIL] %s CUDA error: %s\n", name.c_str(), e.what());
    record(FAIL, name);
  } catch (const std::exception& e) {
    printf("[FAIL] %s exception: %s\n", name.c_str(), e.what());
    record(FAIL, name);
  }
}

enum GraphKind { GK_EXTERNAL_SET = 0, GK_HOST_COPY_NODE = 1, GK_DEVICE_ADVANCE = 2 };

static const char* graph_kind_name(GraphKind k) {
  return k == GK_EXTERNAL_SET ? "set-between-replays" : (k == GK_HOST_COPY_NODE ? "copy-node-in-graph" : "advance-node-in-graph");
}

struct GraphExecGuard {
  cudaGraphExec_t e = nullptr;
  GraphExecGuard() = default;
  ~GraphExecGuard() {
    if (e) cudaGraphExecDestroy(e);
  }
  GraphExecGuard(const GraphExecGuard&) = delete;
  GraphExecGuard& operator=(const GraphExecGuard&) = delete;
};

// Captures what body() enqueues on st (global capture mode, as PyTorch's torch.cuda.graph does by default) into an executable
// graph. The stream always leaves capture mode again, also when body() throws or a call invalidated the capture.
static cudaGraphExec_t capture_graph_exec(cudaStream_t st, const std::function<void()>& body) {
  CK(cudaStreamBeginCapture(st, cudaStreamCaptureModeGlobal));
  std::exception_ptr failure;
  try {
    body();
  } catch (...) {
    failure = std::current_exception();
  }
  cudaGraph_t graph = nullptr;
  const cudaError_t end = cudaStreamEndCapture(st, &graph);
  if (failure) {
    if (graph) cudaGraphDestroy(graph);
    (void)cudaGetLastError();
    std::rethrow_exception(failure);
  }
  CK(end);
  cudaGraphExec_t exec = nullptr;
  const cudaError_t inst = cudaGraphInstantiateWithFlags(&exec, graph, 0);
  cudaGraphDestroy(graph);
  CK(inst);
  return exec;
}

static void test_dropout_device_graph(uint64_t base_seed, cudaStream_t st) {
  struct GCfg {
    GraphKind kind;
    DevCfg g;
  };
  // dims 64 / 128 / 256 need the > 48 KB dynamic shared memory opt-in in backward (cudaFuncSetAttribute inside the capture);
  // dim 100 takes the scalar load path.
  const GCfg cfgs[] = {{GK_EXTERNAL_SET, {2, 4, 2, 50, 70, 64, 1, 0.3f, 0, 0}},
                       {GK_HOST_COPY_NODE, {1, 4, 1, 40, 90, 128, 0, 0.5f, 0, 0}},
                       {GK_DEVICE_ADVANCE, {2, 2, 2, 33, 65, 100, 1, 0.2f, 0, 0}},
                       {GK_HOST_COPY_NODE, {1, 2, 1, 30, 40, 256, 1, 0.4f, 0, 0}}};
  for (size_t ci = 0; ci < sizeof(cfgs) / sizeof(cfgs[0]); ++ci) {
    const GraphKind kind = cfgs[ci].kind;
    const DevCfg& g = cfgs[ci].g;
    const std::string name = std::string("dropout-device-graph/") + graph_kind_name(kind) + "_" + cfg_tag(g);
    try {
      const DropIO cv = io_of(g);
      const DropData data(cv, base_seed ^ fnv1a(name));
      DevState state;
      const DropIO cd = device_io(cv, state);
      Pinned<unsigned long long> hstate(2);
      std::unique_ptr<DropJob> gj = new_job(cd, data);
      const uint64_t stride = (uint64_t)g.B * g.H * g.Sq * g.Sk;  // stream values one call reserves
      std::vector<SeedOff> plan;                                   // values each replay must use
      if (kind == GK_DEVICE_ADVANCE) {
        const SeedOff s0 = {0xC0FFEE0DDF00DULL, (1ULL << 33) - 50ULL};
        const SeedOff s1 = {s0.seed, s0.off + stride};
        const SeedOff s2 = {s0.seed, s0.off + 2 * stride};
        plan = {s0, s1, s0, s1, s2};  // replay 2 follows an eager reset to s0; replays 1, 3, 4 follow the graph's own advance
      } else {
        const SeedOff a = {0x1234567890abcdefULL, 1000ULL};
        const SeedOff b = {a.seed, a.off + 7ULL};                          // offset only
        const SeedOff c = {a.seed ^ 0xFFFF0000FFFF0000ULL, a.off};          // seed only
        const SeedOff d = {0xFFFFFFFFFFFFFFFFULL, (1ULL << 34) - 100ULL};  // 2^34 block-counter carry
        plan = {a, b, c, d, a};                                             // last replay repeats the first
      }
      const int R = (int)plan.size();
      // Capture-time words differ from every replay's values (except for the advance variant, which starts from its plan).
      const SeedOff warm = kind == GK_DEVICE_ADVANCE ? plan[0] : SeedOff{0xAAAA5555AAAA5555ULL, 424242ULL};
      std::vector<std::string> fails;

      // Eager warm-up of exactly the kernels that are captured next (lazy module loading, cudaFuncSetAttribute).
      state.set(warm.seed, warm.off, st);
      gj->prepare(st);
      gj->compute(st);
      gj->download(st);
      CK(cudaStreamSynchronize(st));
      if (gj->ef != cudaSuccess || gj->eb != cudaSuccess)
        throw std::runtime_error(fmt("eager warm-up call failed: forward %s, backward %s", cudaGetErrorName(gj->ef),
                                     cudaGetErrorName(gj->eb)));

      GraphExecGuard ge;
      ge.e = capture_graph_exec(st, [&]() {
        if (kind == GK_HOST_COPY_NODE)
          CK(cudaMemcpyAsync(state.words(), hstate.data(), hstate.bytes(), cudaMemcpyHostToDevice, st));
        gj->compute(st);
        if (gj->ef != cudaSuccess || gj->eb != cudaSuccess)
          throw std::runtime_error(fmt("library call failed during capture: forward %s, backward %s",
                                       cudaGetErrorName(gj->ef), cudaGetErrorName(gj->eb)));
        if (kind == GK_DEVICE_ADVANCE) state.advance(stride, st);
      });

      std::vector<std::vector<unsigned char>> outs;
      for (int r = 0; r < R; ++r) {
        if (kind == GK_EXTERNAL_SET) {
          state.set(plan[r].seed, plan[r].off, st);
        } else if (kind == GK_DEVICE_ADVANCE) {
          if (r == 0 || r == 2) state.set(plan[r].seed, plan[r].off, st);
        } else {
          hstate[0] = plan[r].seed;  // no replay is in flight: the previous one was synchronised by check()
          hstate[1] = plan[r].off;
        }
        gj->reset_outputs(st);
        CK(cudaGraphLaunch(ge.e, st));
        gj->download(st);
        gj->check(st, fails);
        DropIO cr = cv;
        cr.seed = plan[r].seed;
        cr.off = plan[r].off;
        std::unique_ptr<DropJob> rj = new_job(cr, data);
        rj->enqueue(st);
        rj->check(st, fails);
        if (!jobs_bitwise_equal(*gj, *rj))
          fails.push_back(fmt("replay %d (seed %016llx, offset %llu): graph result differs bitwise from the by-value call", r,
                              (unsigned long long)plan[r].seed, (unsigned long long)plan[r].off));
        uint64_t ws = 0, wo = 0;
        state.read(st, ws, wo);
        const uint64_t want_off = kind == GK_DEVICE_ADVANCE ? plan[r].off + stride : plan[r].off;
        if (ws != plan[r].seed || wo != want_off)
          fails.push_back(fmt("replay %d: words afterwards are (%016llx, %llu), expected (%016llx, %llu)", r,
                              (unsigned long long)ws, (unsigned long long)wo, (unsigned long long)plan[r].seed,
                              (unsigned long long)want_off));
        outs.emplace_back((const unsigned char*)gj->ho.data(), (const unsigned char*)gj->ho.data() + gj->ho.bytes());
      }
      // Replays produce equal O exactly when their state values are equal (rules out stale or capture-time masks).
      for (int i = 0; i < R; ++i)
        for (int j = i + 1; j < R; ++j) {
          const bool same = plan[i].seed == plan[j].seed && plan[i].off == plan[j].off;
          const bool eq = outs[i] == outs[j];
          if (same != eq)
            fails.push_back(fmt("replays %d and %d: O is %s although their state values are %s", i, j,
                                eq ? "identical" : "different", same ? "identical" : "different"));
        }
      report_drop(name, fails,
                  fmt("%d replays of one captured forward+backward, each bitwise equal to by-value with its own values", R));
    } catch (const CudaFail& e) {
      printf("[FAIL] %s CUDA error: %s\n", name.c_str(), e.what());
      record(FAIL, name);
    } catch (const std::exception& e) {
      printf("[FAIL] %s exception: %s\n", name.c_str(), e.what());
      record(FAIL, name);
    }
  }
}

static void test_dropout_device_validation(cudaStream_t st) {
  try {
    typedef const unsigned long long* WordPtr;
    const int B = 1, H = 2, Hk = 1, Sq = 8, Sk = 8, D = 64;
    const size_t nq = (size_t)B * H * Sq * D, nk = (size_t)B * Hk * Sk * D, nl = (size_t)B * H * Sq;
    DevMem q(nq * 2), k(nk * 2), v(nk * 2), o(nq * 2), dO(nq * 2), dq(nq * 2), dk(nk * 2), dv(nk * 2), lse(nl * 4);
    DevMem sw(4 * sizeof(unsigned long long));
    DevMem* all[] = {&q, &k, &v, &o, &dO, &dq, &dk, &dv, &lse, &sw};
    DevMem* fouts[] = {&o, &lse};
    DevMem* bouts[] = {&dq, &dk, &dv};
    const WordPtr good_seed = sw.p<unsigned long long>();
    const WordPtr good_off = good_seed + 1;
    const WordPtr mis = reinterpret_cast<WordPtr>(sw.p<char>() + 4);  // 4 bytes into an 8-byte aligned buffer
    auto word_at = [](const DevMem& m, size_t byte) { return reinterpret_cast<WordPtr>(m.p<char>() + byte); };
    enum { FWD = 1, BWD = 2, BOTH = 3 };
    struct VCase {
      const char* what;
      int which;  // entry points called
      int b;
      float p;
      int h, hk;
      WordPtr seed, off;
      bool must_fail;  // cudaErrorInvalidValue without writing anything
      bool writes;     // for successful calls: whether outputs are written
    };
    const VCase cs[] = {
        {"p=-0.1", BOTH, B, -0.1f, H, Hk, good_seed, good_off, true, false},
        {"p=1", BOTH, B, 1.0f, H, Hk, good_seed, good_off, true, false},
        {"p=1.5", BOTH, B, 1.5f, H, Hk, good_seed, good_off, true, false},
        {"p=NaN", BOTH, B, std::nanf(""), H, Hk, good_seed, good_off, true, false},
        {"p=+inf", BOTH, B, INFINITY, H, Hk, good_seed, good_off, true, false},
        {"p=-inf", BOTH, B, -INFINITY, H, Hk, good_seed, good_off, true, false},
        {"p=NaN with null words", BOTH, B, std::nanf(""), H, Hk, nullptr, nullptr, true, false},
        {"null seed word", BOTH, B, 0.5f, H, Hk, nullptr, good_off, true, false},
        {"null offset word", BOTH, B, 0.5f, H, Hk, good_seed, nullptr, true, false},
        {"both words null", BOTH, B, 0.5f, H, Hk, nullptr, nullptr, true, false},
        {"seed word misaligned (+4 B)", BOTH, B, 0.5f, H, Hk, mis, good_off, true, false},
        {"offset word misaligned (+4 B)", BOTH, B, 0.5f, H, Hk, good_seed, mis, true, false},
        {"seed word overlaps O (forward)", FWD, B, 0.5f, H, Hk, word_at(o, 0), good_off, true, false},
        {"offset word overlaps the end of O (forward)", FWD, B, 0.5f, H, Hk, good_seed, word_at(o, nq * 2 - 8), true, false},
        {"seed word overlaps LSE (forward)", FWD, B, 0.5f, H, Hk, word_at(lse, 0), good_off, true, false},
        {"offset word overlaps LSE (forward)", FWD, B, 0.5f, H, Hk, good_seed, word_at(lse, 8), true, false},
        {"seed word overlaps dQ (backward)", BWD, B, 0.5f, H, Hk, word_at(dq, 0), good_off, true, false},
        {"offset word overlaps dK (backward)", BWD, B, 0.5f, H, Hk, good_seed, word_at(dk, 0), true, false},
        {"seed word overlaps dV (backward)", BWD, B, 0.5f, H, Hk, word_at(dv, 8), good_off, true, false},
        {"heads_q not a multiple of heads_k", BOTH, B, 0.5f, 2, 3, good_seed, good_off, true, false},
        {"p=0 ignores null words", BOTH, B, 0.f, H, Hk, nullptr, nullptr, false, true},
        {"empty problem (batch 0) does not inspect null words", BOTH, 0, 0.5f, H, Hk, nullptr, nullptr, false, false}};
    for (size_t ci = 0; ci < sizeof(cs) / sizeof(cs[0]); ++ci) {
      const VCase& t = cs[ci];
      const std::string name = std::string("dropout-device-validation/") + t.what;
      for (size_t i = 0; i < sizeof(all) / sizeof(all[0]); ++i) all[i]->fill_sentinel(st);
      CK(cudaStreamSynchronize(st));
      (void)cudaGetLastError();
      const cudaError_t ef = (t.which & FWD) ? xavier_fa_forward_dropout_gqa_device(
                                                    q.p<__half>(), k.p<__half>(), v.p<__half>(), o.p<__half>(),
                                                    lse.p<float>(), t.b, t.h, t.hk, Sq, Sk, D, 0.125f, 0, t.p, t.seed,
                                                    t.off, st)
                                              : cudaSuccess;
      const cudaError_t eb = (t.which & BWD) ? xavier_fa_backward_dropout_gqa_device(
                                                    q.p<__half>(), k.p<__half>(), v.p<__half>(), o.p<__half>(),
                                                    lse.p<float>(), dO.p<__half>(), dq.p<__half>(), dk.p<__half>(),
                                                    dv.p<__half>(), t.b, t.h, t.hk, Sq, Sk, D, 0.125f, 0, t.p, t.seed,
                                                    t.off, st)
                                              : cudaSuccess;
      const cudaError_t sync = cudaStreamSynchronize(st);
      std::vector<std::string> fails;
      std::string why;
      if (t.must_fail) {
        if ((t.which & FWD) && ef != cudaErrorInvalidValue) fails.push_back(std::string("forward returned ") + cudaGetErrorName(ef));
        if ((t.which & BWD) && eb != cudaErrorInvalidValue) fails.push_back(std::string("backward returned ") + cudaGetErrorName(eb));
        if (t.which & FWD)
          for (size_t i = 0; i < sizeof(fouts) / sizeof(fouts[0]); ++i)
            if (!fouts[i]->body_is_sentinel(st, why)) fails.push_back("forward output written: " + why);
        if (t.which & BWD)
          for (size_t i = 0; i < sizeof(bouts) / sizeof(bouts[0]); ++i)
            if (!bouts[i]->body_is_sentinel(st, why)) fails.push_back("backward output written: " + why);
      } else {
        if ((t.which & FWD) && ef != cudaSuccess) fails.push_back(std::string("forward returned ") + cudaGetErrorName(ef));
        if ((t.which & BWD) && eb != cudaSuccess) fails.push_back(std::string("backward returned ") + cudaGetErrorName(eb));
        if (sync != cudaSuccess) fails.push_back(std::string("stream failed: ") + cudaGetErrorName(sync));
        if (!t.writes) {
          for (size_t i = 0; i < sizeof(fouts) / sizeof(fouts[0]); ++i)
            if (!fouts[i]->body_is_sentinel(st, why)) fails.push_back("forward output written: " + why);
          for (size_t i = 0; i < sizeof(bouts) / sizeof(bouts[0]); ++i)
            if (!bouts[i]->body_is_sentinel(st, why)) fails.push_back("backward output written: " + why);
        }
      }
      for (size_t i = 0; i < sizeof(fouts) / sizeof(fouts[0]); ++i)
        if (!fouts[i]->guards_intact(st, why)) fails.push_back("forward output guard: " + why);
      for (size_t i = 0; i < sizeof(bouts) / sizeof(bouts[0]); ++i)
        if (!bouts[i]->guards_intact(st, why)) fails.push_back("backward output guard: " + why);
      (void)cudaGetLastError();
      report_drop(name, fails, "");
    }
  } catch (const CudaFail& e) {
    printf("[FAIL] dropout-device-validation CUDA error: %s\n", e.what());
    record(FAIL, "dropout-device-validation");
  }
}

static void test_dropout(uint64_t base_seed, cudaStream_t st, bool quick) {
  test_philox_kat();
  test_dropout_probes(st, false);
  test_dropout_numeric(base_seed, st, quick, false);
  test_dropout_properties(base_seed, st);
  test_dropout_validation(st);
  // device-resident state (the *_device entry points)
  test_dropout_probes(st, true);
  test_dropout_numeric(base_seed, st, quick, true);
  test_dropout_device_equivalence(base_seed, st);
  test_dropout_device_p0(base_seed, st);
  test_dropout_device_stream_order(base_seed, st);
  test_dropout_device_no_host_sync(base_seed, st);
  test_dropout_device_graph(base_seed, st);
  test_dropout_device_validation(st);
}

// ---------------------------------------------------------------------------------------------------------
// argument validation: invalid arguments must be rejected without writing anything
// ---------------------------------------------------------------------------------------------------------

static void test_validation(cudaStream_t st) {
  try {
    const int B = 1, H = 1, Sq = 8, Sk = 8, D = 64;
    const size_t n = (size_t)B * H * Sq * D;
    DevMem q(n * 2), k(n * 2), v(n * 2), o(n * 2), dO(n * 2), dq(n * 2), dk(n * 2), dv(n * 2), lse(Sq * 4);
    DevMem* all[] = {&q, &k, &v, &o, &dO, &dq, &dk, &dv, &lse};
    for (size_t i = 0; i < sizeof(all) / sizeof(all[0]); ++i) all[i]->fill_sentinel(st);
    CK(cudaStreamSynchronize(st));
    const char* an[9] = {"q", "k", "v", "out", "lse", "dout", "dq", "dk", "dv"};
    struct Dims {
      const char* what;
      int b, h, sq, sk, d;
    };
    const Dims bad[] = {{"batch=-1", -1, 1, 8, 8, 64}, {"heads=-1", 1, -1, 8, 8, 64},  {"seq_q=-1", 1, 1, -1, 8, 64},
                        {"seq_k=-1", 1, 1, 8, -1, 64}, {"dim=-1", 1, 1, 8, 8, -1}};
    auto check_untouched = [&](const std::string& what, cudaError_t e, bool must_fail) {
      CK(cudaStreamSynchronize(st));  // a wrongly accepted call that faults surfaces here
      std::string why;
      std::vector<std::string> fails;
      if (must_fail && e == cudaSuccess) fails.push_back("returned cudaSuccess for an invalid argument");
      if (must_fail && e != cudaSuccess && !is_unsupported(e) && e != cudaErrorInvalidDevicePointer)
        printf("        note: %s rejected with %s\n", what.c_str(), cudaGetErrorName(e));
      DevMem* outs[] = {&o, &dq, &dk, &dv, &lse};
      for (size_t i = 0; i < 5; ++i) {
        if (!outs[i]->guards_intact(st, why)) fails.push_back(why);
        if (!outs[i]->body_is_sentinel(st, why) && must_fail) fails.push_back("output written: " + why);
      }
      Status r = fails.empty() ? PASS : FAIL;
      printf("[%s] validation/%s (returned %s)\n", r == PASS ? "PASS" : "FAIL", what.c_str(), cudaGetErrorName(e));
      for (size_t i = 0; i < fails.size(); ++i) printf("        ! %s\n", fails[i].c_str());
      record(r, "validation/" + what);
      (void)cudaGetLastError();
    };
    for (size_t i = 0; i < sizeof(bad) / sizeof(bad[0]); ++i) {
      const Dims& d = bad[i];
      cudaError_t e = call_fwd(q.p<__half>(), k.p<__half>(), v.p<__half>(), o.p<__half>(), lse.p<float>(), d.b, d.h,
                               d.sq, d.sk, d.d, 0.125f, 1, st);
      check_untouched(std::string("forward ") + d.what, e, true);
      e = call_bwd(q.p<__half>(), k.p<__half>(), v.p<__half>(), o.p<__half>(), lse.p<float>(), dO.p<__half>(),
                   dq.p<__half>(), dk.p<__half>(), dv.p<__half>(), d.b, d.h, d.sq, d.sk, d.d, 0.125f, 1, st);
      check_untouched(std::string("backward ") + d.what, e, true);
    }
    for (int bit = 0; bit < 5; ++bit) {  // forward: q k v out lse
      const __half* pq = bit == 0 ? nullptr : q.p<__half>();
      const __half* pk = bit == 1 ? nullptr : k.p<__half>();
      const __half* pv = bit == 2 ? nullptr : v.p<__half>();
      __half* po = bit == 3 ? nullptr : o.p<__half>();
      float* pl = bit == 4 ? nullptr : lse.p<float>();
      cudaError_t e = call_fwd(pq, pk, pv, po, pl, B, H, Sq, Sk, D, 0.125f, 0, st);
      check_untouched(std::string("forward null ") + an[bit], e, true);
    }
    for (int bit = 0; bit < 9; ++bit) {  // backward: q k v out lse dout dq dk dv
      const __half* pq = bit == 0 ? nullptr : q.p<__half>();
      const __half* pk = bit == 1 ? nullptr : k.p<__half>();
      const __half* pv = bit == 2 ? nullptr : v.p<__half>();
      const __half* po = bit == 3 ? nullptr : o.p<__half>();
      const float* pl = bit == 4 ? nullptr : lse.p<float>();
      const __half* pdo = bit == 5 ? nullptr : dO.p<__half>();
      __half* pdq = bit == 6 ? nullptr : dq.p<__half>();
      __half* pdk = bit == 7 ? nullptr : dk.p<__half>();
      __half* pdv = bit == 8 ? nullptr : dv.p<__half>();
      cudaError_t e = call_bwd(pq, pk, pv, po, pl, pdo, pdq, pdk, pdv, B, H, Sq, Sk, D, 0.125f, 0, st);
      check_untouched(std::string("backward null ") + an[bit], e, true);
    }
    // Grouped-query head layouts that are not a positive multiple relation are rejected before any write.
    struct HeadLayout {
      const char* what;
      int h, hk;
    };
    const HeadLayout bad_heads[] = {{"heads_q=3 heads_k=2", 3, 2}, {"heads_q=2 heads_k=4", 2, 4},
                                    {"heads_q=4 heads_k=0", 4, 0}, {"heads_q=0 heads_k=1", 0, 1},
                                    {"heads_q=4 heads_k=-1", 4, -1}};
    for (size_t i = 0; i < sizeof(bad_heads) / sizeof(bad_heads[0]); ++i) {
      const HeadLayout& d = bad_heads[i];
      cudaError_t e = call_fwd_gqa(q.p<__half>(), k.p<__half>(), v.p<__half>(), o.p<__half>(), lse.p<float>(), B, d.h,
                                   d.hk, Sq, Sk, D, 0.125f, 1, st);
      check_untouched(std::string("forward gqa ") + d.what, e, true);
      e = call_bwd_gqa(q.p<__half>(), k.p<__half>(), v.p<__half>(), o.p<__half>(), lse.p<float>(), dO.p<__half>(),
                       dq.p<__half>(), dk.p<__half>(), dv.p<__half>(), B, d.h, d.hk, Sq, Sk, D, 0.125f, 1, st);
      check_untouched(std::string("backward gqa ") + d.what, e, true);
    }
    {  // heads_q = heads_k = 0 is an empty problem: success, nothing written
      cudaError_t e1 = call_fwd_gqa(q.p<__half>(), k.p<__half>(), v.p<__half>(), o.p<__half>(), lse.p<float>(), B, 0, 0,
                                    Sq, Sk, D, 0.125f, 1, st);
      cudaError_t e2 = call_bwd_gqa(q.p<__half>(), k.p<__half>(), v.p<__half>(), o.p<__half>(), lse.p<float>(),
                                    dO.p<__half>(), dq.p<__half>(), dk.p<__half>(), dv.p<__half>(), B, 0, 0, Sq, Sk, D,
                                    0.125f, 1, st);
      check_untouched("gqa heads_q=0 heads_k=0 writes nothing", e1 == cudaSuccess ? e2 : e1, false);
      const Status rs = (e1 == cudaSuccess && e2 == cudaSuccess) ? PASS : FAIL;
      printf("[%s] validation/gqa heads_q=0 heads_k=0 returns success (forward %s, backward %s)\n",
             rs == PASS ? "PASS" : "FAIL", cudaGetErrorName(e1), cudaGetErrorName(e2));
      record(rs, "validation/gqa empty heads success");
      DevMem* outs[] = {&o, &dq, &dk, &dv, &lse};
      std::string why;
      for (size_t i = 0; i < 5; ++i)
        if (!outs[i]->body_is_sentinel(st, why)) {
          printf("[FAIL] validation/gqa empty heads wrote an output: %s\n", why.c_str());
          record(FAIL, "validation/gqa empty heads writes nothing");
        }
    }
  } catch (const CudaFail& e) {
    printf("[FAIL] validation CUDA error (an invalid call was accepted and faulted, or a CUDA call failed): %s\n", e.what());
    record(FAIL, "validation");
  } catch (const std::exception& e) {
    printf("[FAIL] validation exception: %s\n", e.what());
    record(FAIL, "validation");
  }
}

// ---------------------------------------------------------------------------------------------------------
// main
// ---------------------------------------------------------------------------------------------------------

static bool sticky_cuda_error() {
  cudaError_t e = cudaDeviceSynchronize();
  (void)cudaGetLastError();
  if (e != cudaSuccess) {
    printf("FATAL: CUDA context is in a sticky error state (%s: %s); aborting remaining tests.\n", cudaGetErrorName(e),
           cudaGetErrorString(e));
    return true;
  }
  return false;
}

static void print_summary() {
  printf("\n==================== summary ====================\n");
  printf("passed: %d   failed: %d   unsupported (NOT verified): %d\n", g_cnt.pass, g_cnt.fail, g_cnt.unsup);
  for (size_t i = 0; i < g_cnt.failed.size(); ++i) printf("  FAILED     %s\n", g_cnt.failed[i].c_str());
  for (size_t i = 0; i < g_cnt.unsupported.size(); ++i) printf("  PENDING (rejected, not implemented, NOT verified) %s\n", g_cnt.unsupported[i].c_str());
  printf("Not covered by this binary: dropout through the PyTorch glue (the dropout ABI, including the device-state entry points,\n"
         "is covered), offset + count overflow of a device-resident offset (caller contract, deliberately not asserted), device\n"
         "pointers the GPU cannot access, concurrent mutation of the state words while kernels run, dtypes other than FP16, tensors\n"
         "beyond 2^31 elements, non-contiguous layouts, PyTorch integration.\n"
         "Timings depend on the Jetson power mode / clocks in effect.\n");
}

static void usage() {
  printf("usage: xavier_fa_selftest [--quick] [--device N]   (no arguments = full default run)\n"
         "  --quick            skip performance and reduce the extra head-dimension sweep (for sanitizers)\n"
         "  --device N         CUDA device ordinal (default 0)\n"
         "  debugging aids: --seed S --verbose --filter SUBSTR --no-perf --perf-shape B,H,Sq,Sk,D --perf-iters N\n"
         "                  --strict (pending dims fail) --tol-scale F\n");
}

int main(int argc, char** argv) {
  setvbuf(stdout, nullptr, _IOLBF, 0);
  int device = 0;
  uint64_t seed = 0x5EEDC0DEULL;
  std::string filter;
  bool run_perf_tests = true;
  int perf_iters = 10;
  bool quick = false;
  bool have_shape = false;
  PerfCfg shape = {2, 8, 512, 512, 64, 1};
  for (int i = 1; i < argc; ++i) {
    std::string a = argv[i];
    auto need = [&](const char* what) -> const char* {
      if (i + 1 >= argc) {
        fprintf(stderr, "missing value for %s\n", what);
        exit(2);
      }
      return argv[++i];
    };
    if (a == "--device") device = atoi(need("--device"));
    else if (a == "--seed") seed = strtoull(need("--seed"), nullptr, 0);
    else if (a == "--verbose") g_verbose = true;
    else if (a == "--filter") filter = need("--filter");
    else if (a == "--no-perf") run_perf_tests = false;
    else if (a == "--quick") { quick = true; run_perf_tests = false; }
    else if (a == "--perf-iters") perf_iters = std::max(1, atoi(need("--perf-iters")));
    else if (a == "--strict") g_strict = true;
    else if (a == "--tol-scale") g_tol_scale = atof(need("--tol-scale"));
    else if (a == "--perf-shape") {
      int b, h, sq, sk, d;
      if (sscanf(need("--perf-shape"), "%d,%d,%d,%d,%d", &b, &h, &sq, &sk, &d) != 5 || b < 1 || h < 1 || sq < 1 || sk < 1 || d < 1) {
        fprintf(stderr, "bad --perf-shape (expected B,H,Sq,Sk,D, all >= 1)\n");
        return 2;
      }
      shape.B = b; shape.H = h; shape.Sq = sq; shape.Sk = sk; shape.D = d;
      have_shape = true;
    } else {
      usage();
      return a == "--help" ? 0 : 2;
    }
  }

  auto t0 = std::chrono::steady_clock::now();
  try {
    int ndev = 0;
    CK(cudaGetDeviceCount(&ndev));
    if (device < 0 || device >= ndev) {
      fprintf(stderr, "invalid --device %d (have %d)\n", device, ndev);
      return 2;
    }
    CK(cudaSetDevice(device));
    cudaDeviceProp prop;
    CK(cudaGetDeviceProperties(&prop, device));
    int rt = 0, drv = 0, clk = 0, mclk = 0;
    CK(cudaRuntimeGetVersion(&rt));
    CK(cudaDriverGetVersion(&drv));
    CK(cudaDeviceGetAttribute(&clk, cudaDevAttrClockRate, device));
    CK(cudaDeviceGetAttribute(&mclk, cudaDevAttrMemoryClockRate, device));
    printf("device %d: %s, sm_%d%d, %d SMs, %.1f GiB, GPU clock %.0f MHz, mem clock %.0f MHz, runtime %d.%d driver %d.%d\n",
           device, prop.name, prop.major, prop.minor, prop.multiProcessorCount,
           (double)prop.totalGlobalMem / (1024.0 * 1024.0 * 1024.0), clk / 1000.0, mclk / 1000.0, rt / 1000,
           (rt % 1000) / 10, drv / 1000, (drv % 1000) / 10);
    if (prop.major != 7 || prop.minor != 2)
      printf("WARNING: device is not sm_72 (Xavier); results are not Xavier evidence.\n");
    printf("seed=0x%llx tol-scale=%g strict=%d\n", (unsigned long long)seed, g_tol_scale, (int)g_strict);

    printf("\n--- oracle self-check (CPU double: finite differences, closed forms, masked rows) ---\n");
    if (!oracle_selfcheck()) {
      printf("FATAL: CPU oracle failed its own validation; GPU results cannot be judged.\n");
      return 3;
    }
    printf("oracle self-check OK\n");

    cudaStream_t st = nullptr;
    CK(cudaStreamCreateWithFlags(&st, cudaStreamNonBlocking));

    printf("\n--- correctness cases (GPU vs CPU oracle; forward, backward with GPU out/lse, backward with oracle out/lse) ---\n");
    std::vector<Case> cases = build_cases(quick);
    for (size_t i = 0; i < cases.size(); ++i) {
      if (!filter.empty() && cases[i].name.find(filter) == std::string::npos) continue;
      run_case(cases[i], st, seed);
      if (sticky_cuda_error()) {
        print_summary();
        return 2;
      }
    }
    if (filter.empty() || std::string("streams").find(filter) != std::string::npos) {
      printf("\n--- concurrent streams / legacy default stream ---\n");
      test_streams(seed);
      if (sticky_cuda_error()) {
        print_summary();
        return 2;
      }
    }
    if (filter.empty() || std::string("gqa").find(filter) != std::string::npos) {
      printf("\n--- GQA / MQA: grouped kernels vs plain multi-head ABI on expanded K/V ---\n");
      test_gqa(seed, st);
      if (sticky_cuda_error()) {
        print_summary();
        return 2;
      }
    }
    if (filter.empty() || std::string("dropout").find(filter) != std::string::npos) {
      printf("\n--- attention dropout: Philox reference, mask probes vs host and cuRAND, CPU oracle, determinism, validation ---\n");
      test_dropout(seed, st, quick);
      if (sticky_cuda_error()) {
        print_summary();
        return 2;
      }
    }
    if (filter.empty() || std::string("fd").find(filter) != std::string::npos) {
      printf("\n--- finite-difference gradient checks (GPU forward vs GPU backward) ---\n");
      test_fd(seed, st);
      if (sticky_cuda_error()) {
        print_summary();
        return 2;
      }
    }
    if (run_perf_tests && (filter.empty() || std::string("perf").find(filter) != std::string::npos)) {
      printf("\n--- performance (event timed; verified against naive GPU and CPU oracle) ---\n");
      std::vector<PerfCfg> cfgs;
      if (have_shape) {
        PerfCfg a = shape;
        a.causal = 0;
        cfgs.push_back(a);
        a.causal = 1;
        cfgs.push_back(a);
      } else {
        PerfCfg a = {2, 8, 512, 512, 64, 0};
        cfgs.push_back(a);
        a.causal = 1;
        cfgs.push_back(a);
        PerfCfg b = {1, 4, 500, 500, 128, 1};
        cfgs.push_back(b);
      }
      for (size_t i = 0; i < cfgs.size(); ++i) {
        run_perf(cfgs[i], perf_iters, seed, st);
        if (sticky_cuda_error()) {
          print_summary();
          return 2;
        }
      }
    }
    if (filter.empty() || std::string("validation").find(filter) != std::string::npos) {
      printf("\n--- argument validation ---\n");
      test_validation(st);
      if (sticky_cuda_error()) {
        print_summary();
        return 2;
      }
    }
    CK(cudaStreamSynchronize(st));
    CK(cudaStreamDestroy(st));
  } catch (const CudaFail& e) {
    printf("FATAL CUDA error: %s\n", e.what());
    print_summary();
    return 2;
  }
  double secs = std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();
  print_summary();
  printf("total time %.1f s\n", secs);
  if (g_cnt.fail) return 1;
  if (g_cnt.unsup && g_strict) return 1;
  return 0;
}
