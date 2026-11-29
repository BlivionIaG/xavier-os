// Same-GPU multi-rank NCCL validation for one Jetson AGX Xavier (sm_72), native CUDA 12.6.
//
// Scope. Xavier has exactly one CUDA device (an integrated GPU), so NCCL's usual one-rank-per-GPU topology cannot
// have more than one rank here. NCCL 2.30 adds an experimental, documented switch, NCCL_MULTI_RANK_GPU_ENABLE=1
// (docs/userguide/source/env.rst: "allows NCCL to run with multiple ranks using the same GPU device"; up to 2 ranks
// per GPU by default). This program uses ONLY that switch and the ordinary NCCL API: N ranks, all on CUDA device 0,
// either as N communicators in one process (topology "inproc") or as N processes with one communicator each
// (topology "rank", launched once per rank by nccl_multirank_board.sh; rank 0 publishes the ncclUniqueId in a file).
//
// What a PASS establishes: with real nranks > 1 on this one device, the Xavier-patched NCCL initializes, runs
// AllReduce/Broadcast/Reduce/AllGather/ReduceScatter/Send-Recv over its P2P, SHM or NET transport (the runner
// records which), and every element equals an independently computed host reference. Reductions use values whose
// results are exactly representable in the datatype, so comparisons are bit-exact, not tolerance-based.
// What it does NOT establish: inter-GPU (NVLink/PCIe peer) or inter-node behaviour, GPUDirect RDMA, performance,
// or anything about more than one physical device. All ranks share one GPU; do not cite this as multi-device or
// multi-node evidence.
//
// Gate. Suite "gate" is the negative control: it runs WITHOUT NCCL_MULTI_RANK_GPU_ENABLE and requires NCCL to
// reject duplicate-GPU ranks with ncclInvalidUsage (never succeed, never hang). Every other suite refuses to run
// unless NCCL_MULTI_RANK_GPU_ENABLE=1, so a configuration mistake cannot pass silently in either direction.
//
// Failure propagation. NCCL errors, CUDA errors and timeouts abort every local communicator (ncclCommAbort, so
// peers blocked in a collective get an error instead of hanging) and exit non-zero. A numeric mismatch is
// recorded, the remaining sub-tests still run (all ranks execute the same collective sequence, so a local
// mismatch cannot desynchronize peers) and the exit code is 1. Two controls prove that these paths can fire:
// suite "selfcheck" flips one output element on the host and must be reported as exactly one mismatch (exit 1);
// suite "fault" makes the last rank exit without joining a collective, and every survivor must fail by itself
// (exit 1 or 3) instead of hanging.
//
// Exit codes: 0 pass | 1 failed check, CUDA or NCCL error | 2 usage or unmet precondition | 3 timeout.
// Compile: nvcc --cudart shared -arch=sm_72 -std=c++14 -I<nccl>/build/include this.cu -L<nccl>/build/lib -lnccl -ldl
#include <cuda_runtime.h>
#include <cuda_fp16.h>
#include <cuda_bf16.h>
#include <nccl.h>

#include <dlfcn.h>
#include <fcntl.h>
#include <signal.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <cerrno>
#include <cmath>
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <functional>
#include <string>
#include <vector>

// ---------------------------------------------------------------------------------------------------------------
// State, failure handling

struct Local {
  int rank;
  ncclComm_t comm;
  cudaStream_t stream;
};

static std::vector<Local> g_local;  // ranks owned by this process
static int g_n = 0;                 // total ranks in the communicator
static double g_wait_s = 180.0;     // per-wait deadline
static unsigned long g_checks = 0;  // element comparisons performed
static int g_subtests = 0, g_failed = 0, g_skipped = 0;
static bool g_inject = false, g_injected = false;  // selfcheck: corrupt one received element once

static double now_s() {
  timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (double)ts.tv_sec + 1e-9 * (double)ts.tv_nsec;
}

static void abort_all() {
  bool any = false;
  for (const Local& l : g_local) any = any || l.comm != nullptr;
  if (!any) return;
  if (ncclGroupStart() == ncclSuccess) {
    for (Local& l : g_local) {
      if (l.comm != nullptr) (void)ncclCommAbort(l.comm);
    }
    (void)ncclGroupEnd();
  }
  for (Local& l : g_local) l.comm = nullptr;
}

static void die(int code, const char* fmt, ...) __attribute__((noreturn, format(printf, 2, 3)));
static void die(int code, const char* fmt, ...) {
  static bool dying = false;
  va_list ap;
  va_start(ap, fmt);
  std::fprintf(stderr, "FAIL: ");
  std::vfprintf(stderr, fmt, ap);
  std::fputc('\n', stderr);
  va_end(ap);
  std::fflush(stdout);
  std::fflush(stderr);
  if (!dying) {
    dying = true;
    abort_all();
  }
  std::fprintf(stderr, "RESULT: FAIL exit=%d\n", code);
  std::fflush(stderr);
  _exit(code);
}

static void on_alarm(int) {
  static const char msg[] = "FAIL: total time limit reached (SIGALRM): hang outside a wait loop\nRESULT: FAIL exit=3\n";
  (void)!write(2, msg, sizeof(msg) - 1);
  _exit(3);
}

#define CUDA_CHECK(call) \
  do { \
    cudaError_t e_ = (call); \
    if (e_ != cudaSuccess) die(1, "%s:%d %s: %s", __FILE__, __LINE__, #call, cudaGetErrorString(e_)); \
  } while (0)
#define NCCL_CHECK(call) \
  do { \
    ncclResult_t r_ = (call); \
    if (r_ != ncclSuccess) die(1, "%s:%d %s: %s", __FILE__, __LINE__, #call, ncclGetErrorString(r_)); \
  } while (0)

// ncclGroupStart/End bracket. An error inside the group is remembered and reported only after ncclGroupEnd, so the
// group is never left open when the failure path aborts the communicators.
struct Group {
  ncclResult_t err;
  const char* what;
  Group() : err(ncclSuccess), what("") {
    ncclResult_t r = ncclGroupStart();
    if (r != ncclSuccess) die(1, "ncclGroupStart: %s", ncclGetErrorString(r));
  }
  void check(ncclResult_t r, const char* w) {
    if (err == ncclSuccess && r != ncclSuccess) {
      err = r;
      what = w;
    }
  }
  void end() {
    ncclResult_t r = ncclGroupEnd();
    if (err == ncclSuccess && r != ncclSuccess) {
      err = r;
      what = "ncclGroupEnd";
    }
    if (err != ncclSuccess) die(1, "%s: %s", what, ncclGetErrorString(err));
  }
};

// Wait for every local stream. A hang or a remote/transport failure becomes a diagnosable failure: the deadline
// and ncclCommGetAsyncError are polled, and die() aborts the communicators so peers are released too.
static void wait_streams(const char* what) {
  const double deadline = now_s() + g_wait_s;
  for (;;) {
    bool pending = false;
    for (const Local& l : g_local) {
      cudaError_t q = cudaStreamQuery(l.stream);
      if (q == cudaErrorNotReady) {
        pending = true;
      } else if (q != cudaSuccess) {
        die(1, "%s: rank %d stream error: %s", what, l.rank, cudaGetErrorString(q));
      }
      ncclResult_t async = ncclSuccess;
      NCCL_CHECK(ncclCommGetAsyncError(l.comm, &async));
      if (async != ncclSuccess && async != ncclInProgress) {
        die(1, "%s: rank %d NCCL async error: %s (%s)", what, l.rank, ncclGetErrorString(async),
            ncclGetLastError(l.comm));
      }
    }
    if (!pending) return;
    if (now_s() > deadline) die(3, "%s: not complete after %.0f s: collective hung or a peer is gone", what, g_wait_s);
    usleep(1000);
  }
}

struct Arena {
  std::vector<void*> ptrs;
  void* bytes(size_t n) {
    void* p = nullptr;
    CUDA_CHECK(cudaMalloc(&p, n > 0 ? n : 1));
    ptrs.push_back(p);
    return p;
  }
  template <class T>
  T* alloc(size_t n) {
    return static_cast<T*>(bytes(n * sizeof(T)));
  }
  ~Arena() {
    for (void* p : ptrs) (void)cudaFree(p);
  }
};

// ---------------------------------------------------------------------------------------------------------------
// Reference data. Everything is a pure function of (rank, index), so every process can compute every other rank's
// input and the expected result without communicating.

static const int32_t kSkip = INT32_MIN;  // "do not check this element" (e.g. non-root Reduce output)

// Index-dependent values in [1, 1000003]; a sum over <= 4 ranks stays far below 2^31 and is exact in float.
static inline int32_t pat(int rank, size_t i, int salt) {
  uint64_t x = (uint64_t)i * 2654435761ULL + (uint64_t)(rank + 1) * 40503ULL + (uint64_t)salt * 9973ULL;
  return (int32_t)(1 + x % 1000003ULL);
}

static inline int32_t sum_pat(size_t i, int salt) {
  int64_t s = 0;
  for (int q = 0; q < g_n; ++q) s += pat(q, i, salt);
  return (int32_t)s;
}

// Small positive values in [1, m] for the datatype x operation matrix.
static inline double value(int rank, size_t i, int m) {
  return 1.0 + (double)(((uint64_t)i * 31ULL + (uint64_t)rank * 17ULL + (uint64_t)(i / 1021)) % (uint64_t)m);
}

template <class T>
static inline T enc(double v) {
  return static_cast<T>(v);
}
template <class T>
static inline double dec(T v) {
  return static_cast<double>(v);
}
template <>
inline __half enc<__half>(double v) {
  return __float2half(static_cast<float>(v));
}
template <>
inline double dec<__half>(__half v) {
  return static_cast<double>(__half2float(v));
}
template <>
inline __nv_bfloat16 enc<__nv_bfloat16>(double v) {
  return __float2bfloat16(static_cast<float>(v));
}
template <>
inline double dec<__nv_bfloat16>(__nv_bfloat16 v) {
  return static_cast<double>(__bfloat162float(v));
}

template <class T>
static void fill_t(void* p, size_t n, int rank, int m) {
  T* a = static_cast<T*>(p);
  for (size_t i = 0; i < n; ++i) a[i] = enc<T>(value(rank, i, m));
}
template <class T>
static double get_t(const void* p, size_t i) {
  return dec<T>(static_cast<const T*>(p)[i]);
}

struct DT {
  const char* name;
  ncclDataType_t nccl;
  size_t size;
  double lim;  // largest N such that every integer in [0, N] is exact in the type (and no overflow)
  bool fp;
  void (*fill)(void*, size_t, int, int);
  double (*get)(const void*, size_t);
};

static const DT kDtypes[] = {
    {"int8", ncclInt8, 1, 127.0, false, fill_t<int8_t>, get_t<int8_t>},
    {"uint8", ncclUint8, 1, 255.0, false, fill_t<uint8_t>, get_t<uint8_t>},
    {"int32", ncclInt32, 4, 2147483647.0, false, fill_t<int32_t>, get_t<int32_t>},
    {"uint32", ncclUint32, 4, 4294967295.0, false, fill_t<uint32_t>, get_t<uint32_t>},
    {"int64", ncclInt64, 8, 9007199254740992.0, false, fill_t<int64_t>, get_t<int64_t>},
    {"uint64", ncclUint64, 8, 9007199254740992.0, false, fill_t<uint64_t>, get_t<uint64_t>},
    {"half", ncclFloat16, 2, 2048.0, true, fill_t<__half>, get_t<__half>},
    {"float", ncclFloat32, 4, 16777216.0, true, fill_t<float>, get_t<float>},
    {"double", ncclFloat64, 8, 9007199254740992.0, true, fill_t<double>, get_t<double>},
    {"bfloat16", ncclBfloat16, 2, 256.0, true, fill_t<__nv_bfloat16>, get_t<__nv_bfloat16>},
};

// Largest value bound m (<= 1021) such that the operation's exact result over g_n ranks stays within `lim`.
// Avg: the exact reference needs a power-of-two rank count and one spare bit for the fractional part.
static int pick_m(double lim, ncclRedOp_t op, int n) {
  const double cap = 1021.0;
  double m;
  if (op == ncclSum) {
    m = std::floor(lim / n);
  } else if (op == ncclAvg) {
    m = std::floor(lim / (2.0 * n));
  } else if (op == ncclProd) {
    m = 1.0;
    while (m < cap && std::pow(m + 1.0, n) <= lim) m += 1.0;
  } else {
    m = lim;
  }
  return (int)std::min(m, cap);
}

// ---------------------------------------------------------------------------------------------------------------
// int32 positional collectives

using Gen = std::function<int32_t(int rank, size_t idx)>;
using Issue = std::function<void(Group&, Local&, int32_t* din, int32_t* dout)>;

static void report(const std::string& name, size_t bad, size_t checks, double secs, const char* first) {
  ++g_subtests;
  if (bad == 0) {
    std::printf("SUBTEST PASS %s checks=%zu %.2fs\n", name.c_str(), checks, secs);
  } else {
    ++g_failed;
    std::printf("SUBTEST FAIL %s mismatches=%zu of %zu checks; first: %s\n", name.c_str(), bad, checks, first);
  }
  std::fflush(stdout);
}

static void skip(const std::string& name, const char* why) {
  ++g_skipped;
  std::printf("SUBTEST SKIP %s: %s\n", name.c_str(), why);
  std::fflush(stdout);
}

static void run_i32(const std::string& name, size_t nin, size_t nout, bool in_place, const Gen& in, const Gen& expect,
                    const Issue& issue) {
  const double t0 = now_s();
  Arena arena;
  const size_t L = g_local.size();
  std::vector<int32_t*> din(L), dout(L);
  std::vector<std::vector<int32_t>> hin(L), hout(L);
  for (size_t k = 0; k < L; ++k) {
    Local& l = g_local[k];
    din[k] = arena.alloc<int32_t>(nin);
    dout[k] = in_place ? din[k] : arena.alloc<int32_t>(nout);
    hin[k].resize(nin);
    for (size_t j = 0; j < nin; ++j) hin[k][j] = in(l.rank, j);
    hout[k].assign(nout, 0);
    CUDA_CHECK(cudaMemcpyAsync(din[k], hin[k].data(), nin * sizeof(int32_t), cudaMemcpyHostToDevice, l.stream));
    // Zero is never an expected value, so an output NCCL did not write cannot pass.
    if (!in_place) CUDA_CHECK(cudaMemsetAsync(dout[k], 0, nout * sizeof(int32_t), l.stream));
  }
  {
    Group g;
    for (size_t k = 0; k < L; ++k) issue(g, g_local[k], din[k], dout[k]);
    g.end();
  }
  for (size_t k = 0; k < L; ++k) {
    CUDA_CHECK(cudaMemcpyAsync(hout[k].data(), dout[k], nout * sizeof(int32_t), cudaMemcpyDeviceToHost,
                               g_local[k].stream));
  }
  wait_streams(name.c_str());
  if (g_inject && !g_injected && nout > 0) {
    hout[0][0] ^= 1;  // deliberate single-bit corruption: the checker below must notice it
    g_injected = true;
  }
  size_t bad = 0, checks = 0;
  char first[160] = "";
  for (size_t k = 0; k < L; ++k) {
    const int rank = g_local[k].rank;
    for (size_t idx = 0; idx < nout; ++idx) {
      const int32_t e = expect(rank, idx);
      if (e == kSkip) continue;
      ++checks;
      if (hout[k][idx] != e) {
        if (bad++ == 0) {
          std::snprintf(first, sizeof(first), "rank %d index %zu got %d expected %d", rank, idx, hout[k][idx], e);
        }
      }
    }
  }
  g_checks += checks;
  report(name, bad, checks, now_s() - t0, first);
}

static std::string nm(const char* base, size_t count, const char* extra = "") {
  char buf[96];
  std::snprintf(buf, sizeof(buf), "%s count=%zu%s%s", base, count, extra[0] ? " " : "", extra);
  return buf;
}

static void t_allreduce(size_t c, bool in_place, int salt) {
  run_i32(nm("allreduce.sum.int32", c, in_place ? "in-place" : "out-of-place"), c, c, in_place,
          [salt](int r, size_t i) { return pat(r, i, salt); },
          [salt](int, size_t i) { return sum_pat(i, salt); },
          [c](Group& g, Local& l, int32_t* in, int32_t* out) {
            g.check(ncclAllReduce(in, out, c, ncclInt32, ncclSum, l.comm, l.stream), "ncclAllReduce");
          });
}

static void t_broadcast(size_t c, int root, int salt) {
  char extra[24];
  std::snprintf(extra, sizeof(extra), "root=%d", root);
  run_i32(nm("broadcast.int32", c, extra), c, c, false, [salt](int r, size_t i) { return pat(r, i, salt); },
          [root, salt](int, size_t i) { return pat(root, i, salt); },
          [c, root](Group& g, Local& l, int32_t* in, int32_t* out) {
            g.check(ncclBroadcast(in, out, c, ncclInt32, root, l.comm, l.stream), "ncclBroadcast");
          });
}

static void t_reduce(size_t c, int root, int salt) {
  char extra[24];
  std::snprintf(extra, sizeof(extra), "root=%d", root);
  run_i32(nm("reduce.sum.int32", c, extra), c, c, false, [salt](int r, size_t i) { return pat(r, i, salt); },
          [root, salt](int r, size_t i) { return r == root ? sum_pat(i, salt) : kSkip; },
          [c, root](Group& g, Local& l, int32_t* in, int32_t* out) {
            g.check(ncclReduce(in, out, c, ncclInt32, ncclSum, root, l.comm, l.stream), "ncclReduce");
          });
}

static void t_allgather(size_t c, int salt) {
  const size_t total = c * (size_t)g_n;
  run_i32(nm("allgather.int32", c), c, total, false, [salt](int r, size_t i) { return pat(r, i, salt); },
          [c, salt](int, size_t idx) { return pat((int)(idx / c), idx % c, salt); },
          [c](Group& g, Local& l, int32_t* in, int32_t* out) {
            g.check(ncclAllGather(in, out, c, ncclInt32, l.comm, l.stream), "ncclAllGather");
          });
}

static void t_reducescatter(size_t c, int salt) {
  const size_t total = c * (size_t)g_n;
  run_i32(nm("reducescatter.sum.int32", c), total, c, false, [salt](int r, size_t i) { return pat(r, i, salt); },
          [c, salt](int r, size_t i) { return sum_pat((size_t)r * c + i, salt); },
          [c](Group& g, Local& l, int32_t* in, int32_t* out) {
            g.check(ncclReduceScatter(in, out, c, ncclInt32, ncclSum, l.comm, l.stream), "ncclReduceScatter");
          });
}

// All-to-all from grouped Send/Recv, including each rank's send to itself.
static void t_alltoall(size_t c, int salt) {
  const size_t total = c * (size_t)g_n;
  run_i32(nm("alltoall.sendrecv.int32", c), total, total, false,
          [salt](int r, size_t j) { return pat(r, j, salt); },
          [c, salt](int r, size_t idx) { return pat((int)(idx / c), (size_t)r * c + idx % c, salt); },
          [c](Group& g, Local& l, int32_t* in, int32_t* out) {
            for (int p = 0; p < g_n; ++p) {
              g.check(ncclSend(in + (size_t)p * c, c, ncclInt32, p, l.comm, l.stream), "ncclSend");
              g.check(ncclRecv(out + (size_t)p * c, c, ncclInt32, p, l.comm, l.stream), "ncclRecv");
            }
          });
}

// K AllReduces enqueued back to back on every stream before the first wait: stream-ordering and buffer reuse.
static void t_pipeline(size_t c, int k_ops, int salt0) {
  char queued[16];
  std::snprintf(queued, sizeof(queued), "queued=%d", k_ops);
  const std::string name = nm("allreduce.pipeline.int32", c, queued);
  const double t0 = now_s();
  Arena arena;
  const size_t L = g_local.size();
  std::vector<std::vector<int32_t*>> din(L), dout(L);
  std::vector<std::vector<std::vector<int32_t>>> hin(L), hout(L);
  for (size_t k = 0; k < L; ++k) {
    Local& l = g_local[k];
    din[k].resize(k_ops);
    dout[k].resize(k_ops);
    hin[k].resize(k_ops);
    hout[k].resize(k_ops);
    for (int j = 0; j < k_ops; ++j) {
      din[k][j] = arena.alloc<int32_t>(c);
      dout[k][j] = arena.alloc<int32_t>(c);
      hin[k][j].resize(c);
      hout[k][j].assign(c, 0);
      for (size_t i = 0; i < c; ++i) hin[k][j][i] = pat(l.rank, i, salt0 + j);
      CUDA_CHECK(cudaMemcpyAsync(din[k][j], hin[k][j].data(), c * sizeof(int32_t), cudaMemcpyHostToDevice, l.stream));
      CUDA_CHECK(cudaMemsetAsync(dout[k][j], 0, c * sizeof(int32_t), l.stream));
    }
  }
  for (int j = 0; j < k_ops; ++j) {
    Group g;
    for (size_t k = 0; k < L; ++k) {
      Local& l = g_local[k];
      g.check(ncclAllReduce(din[k][j], dout[k][j], c, ncclInt32, ncclSum, l.comm, l.stream), "ncclAllReduce");
    }
    g.end();
  }
  for (size_t k = 0; k < L; ++k) {
    for (int j = 0; j < k_ops; ++j) {
      CUDA_CHECK(cudaMemcpyAsync(hout[k][j].data(), dout[k][j], c * sizeof(int32_t), cudaMemcpyDeviceToHost,
                                 g_local[k].stream));
    }
  }
  wait_streams(name.c_str());
  size_t bad = 0, checks = 0;
  char first[160] = "";
  for (size_t k = 0; k < L; ++k) {
    for (int j = 0; j < k_ops; ++j) {
      for (size_t i = 0; i < c; ++i) {
        const int32_t e = sum_pat(i, salt0 + j);
        ++checks;
        if (hout[k][j][i] != e && bad++ == 0) {
          std::snprintf(first, sizeof(first), "rank %d op %d index %zu got %d expected %d", g_local[k].rank, j, i,
                        hout[k][j][i], e);
        }
      }
    }
  }
  g_checks += checks;
  report(name, bad, checks, now_s() - t0, first);
}

static void suite_core(size_t max_count) {
  std::vector<size_t> counts;
  for (size_t c : {(size_t)1, (size_t)3, (size_t)1031, (size_t)65537}) {
    if (c <= max_count) counts.push_back(c);
  }
  if (max_count > 65537) counts.push_back(max_count);
  int salt = 10;
  for (size_t c : counts) {
    t_allreduce(c, false, ++salt);
    t_allreduce(c, true, ++salt);
    t_broadcast(c, 0, ++salt);
    if (g_n > 1) t_broadcast(c, g_n - 1, ++salt);
    t_reduce(c, 0, ++salt);
    if (g_n > 1) t_reduce(c, g_n - 1, ++salt);
    t_allgather(c, ++salt);
    t_reducescatter(c, ++salt);
    t_alltoall(c, ++salt);
  }
  // Reuse the same communicators repeatedly with fresh data (stale-state and FIFO-ordering errors).
  for (int it = 0; it < 6; ++it) t_allreduce(it % 2 ? 1031 : 65537, false, 100 + it);
  t_pipeline(1031, 4, 200);
  t_pipeline(65537, 4, 300);
}

// ---------------------------------------------------------------------------------------------------------------
// datatype x reduction-operation matrix (AllReduce, bit-exact against a double reference)

static void run_typed(const DT& dt, ncclRedOp_t op, const char* opname, size_t count, int m) {
  char base[64];
  std::snprintf(base, sizeof(base), "allreduce.%s.%s", opname, dt.name);
  const std::string name = nm(base, count, "");
  const double t0 = now_s();
  const int N = g_n;
  std::vector<double> expect(count);
  for (size_t i = 0; i < count; ++i) {
    double e = value(0, i, m);
    for (int q = 1; q < N; ++q) {
      const double v = value(q, i, m);
      if (op == ncclSum || op == ncclAvg) e += v;
      else if (op == ncclProd) e *= v;
      else if (op == ncclMax) e = std::max(e, v);
      else e = std::min(e, v);
    }
    if (op == ncclAvg) e /= N;
    expect[i] = e;
  }
  Arena arena;
  const size_t L = g_local.size(), bytes = count * dt.size;
  std::vector<void*> din(L), dout(L);
  std::vector<std::vector<unsigned char>> hin(L), hout(L);
  for (size_t k = 0; k < L; ++k) {
    Local& l = g_local[k];
    din[k] = arena.bytes(bytes);
    dout[k] = arena.bytes(bytes);
    hin[k].resize(bytes);
    hout[k].assign(bytes, 0);
    dt.fill(hin[k].data(), count, l.rank, m);
    CUDA_CHECK(cudaMemcpyAsync(din[k], hin[k].data(), bytes, cudaMemcpyHostToDevice, l.stream));
    CUDA_CHECK(cudaMemsetAsync(dout[k], 0, bytes, l.stream));
  }
  {
    Group g;
    for (size_t k = 0; k < L; ++k) {
      Local& l = g_local[k];
      g.check(ncclAllReduce(din[k], dout[k], count, dt.nccl, op, l.comm, l.stream), "ncclAllReduce");
    }
    g.end();
  }
  for (size_t k = 0; k < L; ++k) {
    CUDA_CHECK(cudaMemcpyAsync(hout[k].data(), dout[k], bytes, cudaMemcpyDeviceToHost, g_local[k].stream));
  }
  wait_streams(name.c_str());
  size_t bad = 0, checks = 0;
  char first[160] = "";
  for (size_t k = 0; k < L; ++k) {
    for (size_t i = 0; i < count; ++i) {
      const double got = dt.get(hout[k].data(), i);
      ++checks;
      if (got != expect[i] && bad++ == 0) {
        std::snprintf(first, sizeof(first), "rank %d index %zu got %.17g expected %.17g (m=%d)", g_local[k].rank, i,
                      got, expect[i], m);
      }
    }
  }
  g_checks += checks;
  report(name, bad, checks, now_s() - t0, first);
}

static void suite_dtypes(size_t count) {
  const ncclRedOp_t ops[] = {ncclSum, ncclProd, ncclMax, ncclMin, ncclAvg};
  const char* opn[] = {"sum", "prod", "max", "min", "avg"};
  const bool pow2 = (g_n & (g_n - 1)) == 0;
  for (const DT& dt : kDtypes) {
    for (int o = 0; o < 5; ++o) {
      char base[64];
      std::snprintf(base, sizeof(base), "allreduce.%s.%s", opn[o], dt.name);
      if (ops[o] == ncclAvg && !dt.fp) {
        skip(base, "integer Avg rounding semantics are not asserted");
        continue;
      }
      if (ops[o] == ncclAvg && !pow2) {
        skip(base, "an exact Avg reference needs a power-of-two rank count");
        continue;
      }
      const int m = pick_m(dt.lim, ops[o], g_n);
      if (m < 2) {
        skip(base, "no exactly representable value range for this rank count");
        continue;
      }
      run_typed(dt, ops[o], opn[o], count, m);
    }
  }
}

// ---------------------------------------------------------------------------------------------------------------
// CUDA graph capture and replay of multi-rank collectives (one rank per process)

static void suite_graph() {
  if (g_local.size() != 1) die(2, "suite graph needs exactly one local rank per process");
  Local& l = g_local[0];
  const int N = g_n;
  for (size_t c : {(size_t)1031, (size_t)65537}) {
    const std::string name = nm("graph.allreduce.sum+inplace.int32", c, "replays=3");
    const double t0 = now_s();
    Arena arena;
    int32_t* din = arena.alloc<int32_t>(c);
    int32_t* dout = arena.alloc<int32_t>(c);
    std::vector<int32_t> hin(c), hout(c);
    for (size_t i = 0; i < c; ++i) hin[i] = pat(l.rank, i, 900);
    CUDA_CHECK(cudaMemcpyAsync(din, hin.data(), c * sizeof(int32_t), cudaMemcpyHostToDevice, l.stream));
    {
      // Warm-up outside capture: connects the transports for this size and algorithm, as capture requires.
      Group g;
      g.check(ncclAllReduce(din, dout, c, ncclInt32, ncclSum, l.comm, l.stream), "warm-up ncclAllReduce");
      g.end();
      Group g2;
      g2.check(ncclAllReduce(dout, dout, c, ncclInt32, ncclSum, l.comm, l.stream), "warm-up in-place ncclAllReduce");
      g2.end();
    }
    wait_streams("graph warm-up");

    cudaGraph_t graph = nullptr;
    cudaGraphExec_t exec = nullptr;
    // Relaxed: NCCL's proxy and bootstrap threads may call CUDA while this stream is capturing.
    CUDA_CHECK(cudaStreamBeginCapture(l.stream, cudaStreamCaptureModeRelaxed));
    {
      Group g;
      g.check(ncclAllReduce(din, dout, c, ncclInt32, ncclSum, l.comm, l.stream), "captured ncclAllReduce");
      g.end();
      Group g2;
      g2.check(ncclAllReduce(dout, dout, c, ncclInt32, ncclSum, l.comm, l.stream), "captured in-place ncclAllReduce");
      g2.end();
    }
    CUDA_CHECK(cudaStreamEndCapture(l.stream, &graph));
    CUDA_CHECK(cudaGraphInstantiateWithFlags(&exec, graph, 0));

    size_t bad = 0, checks = 0;
    char first[160] = "";
    for (int rep = 0; rep < 3; ++rep) {
      const int salt = 910 + rep;
      for (size_t i = 0; i < c; ++i) hin[i] = pat(l.rank, i, salt);
      CUDA_CHECK(cudaMemcpyAsync(din, hin.data(), c * sizeof(int32_t), cudaMemcpyHostToDevice, l.stream));
      CUDA_CHECK(cudaMemsetAsync(dout, 0, c * sizeof(int32_t), l.stream));
      CUDA_CHECK(cudaGraphLaunch(exec, l.stream));
      CUDA_CHECK(cudaMemcpyAsync(hout.data(), dout, c * sizeof(int32_t), cudaMemcpyDeviceToHost, l.stream));
      wait_streams(name.c_str());
      for (size_t i = 0; i < c; ++i) {
        // First AllReduce leaves the sum on every rank; the in-place second one sums N identical copies.
        const int32_t e = (int32_t)((int64_t)N * sum_pat(i, salt));
        ++checks;
        if (hout[i] != e && bad++ == 0) {
          std::snprintf(first, sizeof(first), "replay %d rank %d index %zu got %d expected %d", rep, l.rank, i,
                        hout[i], e);
        }
      }
    }
    CUDA_CHECK(cudaGraphExecDestroy(exec));
    CUDA_CHECK(cudaGraphDestroy(graph));
    g_checks += checks;
    report(name, bad, checks, now_s() - t0, first);
  }
}

// ---------------------------------------------------------------------------------------------------------------
// Controls for the harness itself (each must fail in the designed way; the runner checks that it does)

// One deliberately corrupted received element must be reported as exactly one mismatch.
static void suite_selfcheck() {
  g_inject = true;
  t_allreduce(1031, false, 7);
  if (!g_injected) die(1, "selfcheck: no element was corrupted, the control did not run");
}

// The last rank leaves without joining the collective, as a crashed rank would. The survivors' AllReduce cannot
// complete, so each must fail by itself: an NCCL asynchronous error or the wait deadline, never a hang.
static void suite_fault() {
  if (g_local.size() != 1) die(2, "suite fault needs exactly one local rank per process");
  if (g_local[0].rank == g_n - 1) {
    std::printf("INFO fault: rank %d exits with status 77 without joining the collective\n", g_local[0].rank);
    std::fflush(stdout);
    _exit(77);
  }
  // Do not copy to pageable host memory after launching the incomplete collective: CUDA may block
  // that copy before wait_streams can enforce its deadline, hiding where the failure occurred.
  Arena arena;
  int32_t* data = arena.alloc<int32_t>(1031);
  Local& l = g_local[0];
  CUDA_CHECK(cudaMemsetAsync(data, 0, 1031 * sizeof(int32_t), l.stream));
  std::printf("INFO fault: rank %d launching AllReduce\n", l.rank);
  std::fflush(stdout);
  {
    Group g;
    g.check(ncclAllReduce(data, data, 1031, ncclInt32, ncclSum, l.comm, l.stream), "ncclAllReduce");
    g.end();
  }
  std::printf("INFO fault: rank %d waiting for stream or NCCL error\n", l.rank);
  std::fflush(stdout);
  wait_streams("fault AllReduce");
  die(1, "fault: the AllReduce completed although rank %d never joined it", g_n - 1);
}

// ---------------------------------------------------------------------------------------------------------------
// Setup

struct Opts {
  std::string topology;  // inproc | rank
  std::string suite;     // gate | core | dtypes | graph | selfcheck | fault
  std::string init = "all";  // inproc only: all (ncclCommInitAll) | group (grouped ncclCommInitRank)
  std::string id_file;
  int nranks = 2;
  int rank = -1;
  size_t max_count = 1u << 20;
  size_t dtype_count = 4099;
  double wait_s = 180.0;
  unsigned total_s = 0;
};

[[noreturn]] static void usage() {
  std::fprintf(stderr,
               "usage: nccl_multirank_samegpu --topology inproc|rank --suite gate|core|dtypes|graph|selfcheck|fault\n"
               "         --nranks N [--init all|group] [--rank R --id-file PATH] [--max-count N] [--dtype-count N]\n"
               "         [--wait-seconds S] [--total-seconds S]\n");
  _exit(2);
}

static Opts parse(int argc, char** argv) {
  Opts o;
  for (int i = 1; i < argc; ++i) {
    const std::string a = argv[i];
    auto val = [&]() -> const char* {
      if (i + 1 >= argc) usage();
      return argv[++i];
    };
    if (a == "--topology") o.topology = val();
    else if (a == "--suite") o.suite = val();
    else if (a == "--init") o.init = val();
    else if (a == "--id-file") o.id_file = val();
    else if (a == "--nranks") o.nranks = std::atoi(val());
    else if (a == "--rank") o.rank = std::atoi(val());
    else if (a == "--max-count") o.max_count = (size_t)std::strtoull(val(), nullptr, 10);
    else if (a == "--dtype-count") o.dtype_count = (size_t)std::strtoull(val(), nullptr, 10);
    else if (a == "--wait-seconds") o.wait_s = std::atof(val());
    else if (a == "--total-seconds") o.total_s = (unsigned)std::strtoul(val(), nullptr, 10);
    else usage();
  }
  const bool suite_ok = o.suite == "gate" || o.suite == "core" || o.suite == "dtypes" || o.suite == "graph" ||
                        o.suite == "selfcheck" || o.suite == "fault";
  if (!suite_ok || (o.topology != "inproc" && o.topology != "rank")) usage();
  if (o.nranks < 2 || o.nranks > 8 || o.wait_s <= 0 || o.max_count < 1 || o.dtype_count < 1) usage();
  if (o.init != "all" && o.init != "group") usage();
  if (o.topology == "rank" && (o.rank < 0 || o.rank >= o.nranks || o.id_file.empty())) usage();
  if ((o.suite == "graph" || o.suite == "fault") && o.topology != "rank") {
    std::fprintf(stderr, "suite %s is only defined for topology rank (one rank per process)\n", o.suite.c_str());
    _exit(2);
  }
  return o;
}

static void print_header() {
  int rt = 0, drv = 0, nver = 0, ndev = 0;
  CUDA_CHECK(cudaRuntimeGetVersion(&rt));
  CUDA_CHECK(cudaDriverGetVersion(&drv));
  NCCL_CHECK(ncclGetVersion(&nver));
  CUDA_CHECK(cudaGetDeviceCount(&ndev));
  if (ndev < 1) die(2, "no CUDA device");
  cudaDeviceProp p;
  CUDA_CHECK(cudaGetDeviceProperties(&p, 0));
  char bus[32] = "";
  CUDA_CHECK(cudaDeviceGetPCIBusId(bus, sizeof(bus), 0));
  int integrated = -1, mode = -1;
  CUDA_CHECK(cudaDeviceGetAttribute(&integrated, cudaDevAttrIntegrated, 0));
  CUDA_CHECK(cudaDeviceGetAttribute(&mode, cudaDevAttrComputeMode, 0));
  Dl_info info;
  const char* lib = "unknown";
  if (dladdr(reinterpret_cast<void*>(&ncclGetVersion), &info) != 0 && info.dli_fname != nullptr) lib = info.dli_fname;
  std::printf("INFO cuda_runtime=%d cuda_driver=%d nccl_runtime=%d nccl_header=%d libnccl=%s\n", rt, drv, nver,
              (int)NCCL_VERSION_CODE, lib);
  std::printf("INFO cuda_devices=%d device0=\"%s\" sm=%d.%d multiprocessors=%d integrated=%d compute_mode=%d bus=%s\n",
              ndev, p.name, p.major, p.minor, p.multiProcessorCount, integrated, mode, bus);
  std::fflush(stdout);
  if (nver != (int)NCCL_VERSION_CODE) die(2, "libnccl runtime version %d differs from the header version %d", nver, (int)NCCL_VERSION_CODE);
  if (mode != cudaComputeModeDefault) {
    die(2, "device 0 compute mode %d is not Default: several ranks cannot share it (CUDA, not NCCL, would refuse)",
        mode);
  }
}

static void write_id(const std::string& path, const ncclUniqueId& id) {
  const std::string tmp = path + ".tmp." + std::to_string((long)getpid());
  int fd = open(tmp.c_str(), O_WRONLY | O_CREAT | O_EXCL, 0600);
  if (fd < 0) die(2, "cannot create %s: %s", tmp.c_str(), std::strerror(errno));
  const char* p = reinterpret_cast<const char*>(&id);
  size_t left = sizeof(id);
  while (left > 0) {
    ssize_t w = write(fd, p, left);
    if (w < 0 && errno == EINTR) continue;
    if (w <= 0) die(2, "cannot write %s: %s", tmp.c_str(), std::strerror(errno));
    p += w;
    left -= (size_t)w;
  }
  if (fsync(fd) != 0 || close(fd) != 0) die(2, "cannot flush %s: %s", tmp.c_str(), std::strerror(errno));
  if (rename(tmp.c_str(), path.c_str()) != 0) die(2, "cannot publish %s: %s", path.c_str(), std::strerror(errno));
}

static void read_id(const std::string& path, ncclUniqueId* id) {
  const double deadline = now_s() + g_wait_s;
  for (;;) {
    int fd = open(path.c_str(), O_RDONLY);
    if (fd >= 0) {
      ssize_t n = read(fd, id, sizeof(*id));
      close(fd);
      if (n == (ssize_t)sizeof(*id)) return;
      die(2, "unique-id file %s has %zd bytes, expected %zu", path.c_str(), n, sizeof(*id));
    } else if (errno != ENOENT) {
      die(2, "cannot open %s: %s", path.c_str(), std::strerror(errno));
    }
    if (now_s() > deadline) die(3, "rank 0 did not publish %s within %.0f s", path.c_str(), g_wait_s);
    usleep(50000);
  }
}

static ncclResult_t init_inproc_all(int n, std::vector<ncclComm_t>* comms) {
  std::vector<int> devs(n, 0);  // every rank on CUDA device 0
  return ncclCommInitAll(comms->data(), n, devs.data());
}

// Grouped ncclCommInitRank for n ranks on device 0 in this process. Returns the first failure.
static ncclResult_t init_inproc_group(int n, std::vector<ncclComm_t>* comms) {
  ncclUniqueId id;
  NCCL_CHECK(ncclGetUniqueId(&id));
  ncclResult_t first = ncclSuccess;
  NCCL_CHECK(ncclGroupStart());
  for (int r = 0; r < n; ++r) {
    CUDA_CHECK(cudaSetDevice(0));
    ncclResult_t s = ncclCommInitRank(&(*comms)[r], n, id, r);
    if (first == ncclSuccess) first = s;
  }
  ncclResult_t e = ncclGroupEnd();
  return first != ncclSuccess ? first : e;
}

static const char* env_multi_rank() {
  const char* v = std::getenv("NCCL_MULTI_RANK_GPU_ENABLE");
  return v == nullptr ? "" : v;
}

// Negative control: duplicate-GPU ranks must be rejected with ncclInvalidUsage.
static void run_gate(const Opts& o) {
  const std::string v = env_multi_rank();
  if (!v.empty() && v != "0") die(2, "gate requires NCCL_MULTI_RANK_GPU_ENABLE unset or 0, found '%s'", v.c_str());
  ncclResult_t r;
  std::vector<ncclComm_t> comms(o.nranks, nullptr);
  CUDA_CHECK(cudaSetDevice(0));
  if (o.topology == "inproc") {
    r = o.init == "all" ? init_inproc_all(o.nranks, &comms) : init_inproc_group(o.nranks, &comms);
  } else {
    ncclUniqueId id;
    if (o.rank == 0) {
      NCCL_CHECK(ncclGetUniqueId(&id));
      write_id(o.id_file, id);
    } else {
      read_id(o.id_file, &id);
    }
    r = ncclCommInitRank(&comms[0], o.nranks, id, o.rank);
  }
  if (r == ncclSuccess) {
    for (ncclComm_t c : comms) {
      if (c != nullptr) g_local.push_back({-1, c, nullptr});
    }
    die(1, "GATE: %d ranks on one GPU were accepted although NCCL_MULTI_RANK_GPU_ENABLE is not set", o.nranks);
  }
  if (r != ncclInvalidUsage) die(1, "GATE: expected ncclInvalidUsage for duplicate-GPU ranks, got %s", ncclGetErrorString(r));
  std::printf("GATE PASS: NCCL rejected %d ranks on one GPU with ncclInvalidUsage (%s %s)\n", o.nranks,
              o.topology.c_str(), o.topology == "inproc" ? o.init.c_str() : "single rank per process");
  std::printf("RESULT: PASS suite=gate topology=%s ranks=%d\n", o.topology.c_str(), o.nranks);
  std::fflush(stdout);
  _exit(0);  // the rejected communicators are unusable; do not run their teardown
}

static void create_streams() {
  for (Local& l : g_local) {
    CUDA_CHECK(cudaSetDevice(0));
    CUDA_CHECK(cudaStreamCreateWithFlags(&l.stream, cudaStreamNonBlocking));
  }
}

int main(int argc, char** argv) {
  setvbuf(stdout, nullptr, _IOLBF, 0);
  Opts o = parse(argc, argv);
  g_n = o.nranks;
  g_wait_s = o.wait_s;
  if (o.total_s > 0) {
    signal(SIGALRM, on_alarm);
    alarm(o.total_s);
  }
  std::printf("INFO topology=%s suite=%s nranks=%d rank=%d init=%s pid=%ld NCCL_MULTI_RANK_GPU_ENABLE=%s\n",
              o.topology.c_str(), o.suite.c_str(), o.nranks, o.rank, o.init.c_str(), (long)getpid(),
              env_multi_rank()[0] ? env_multi_rank() : "(unset)");
  CUDA_CHECK(cudaSetDevice(0));
  print_header();
  if (o.suite == "gate") run_gate(o);
  if (std::string(env_multi_rank()) != "1") {
    die(2, "suite %s needs NCCL_MULTI_RANK_GPU_ENABLE=1 (found '%s'); without it NCCL rejects same-GPU ranks",
        o.suite.c_str(), env_multi_rank());
  }

  const double t_init = now_s();
  if (o.topology == "inproc") {
    std::vector<ncclComm_t> comms(o.nranks, nullptr);
    ncclResult_t r = o.init == "all" ? init_inproc_all(o.nranks, &comms) : init_inproc_group(o.nranks, &comms);
    // A failed initialization leaves no usable communicator: do not abort handles NCCL may already have released.
    if (r != ncclSuccess) die(1, "communicator initialization for %d same-GPU ranks failed: %s", o.nranks, ncclGetErrorString(r));
    for (int k = 0; k < o.nranks; ++k) {
      if (comms[k] != nullptr) g_local.push_back({k, comms[k], nullptr});
    }
    if ((int)g_local.size() != o.nranks) die(1, "initialization returned %zu communicators for %d ranks", g_local.size(), o.nranks);
  } else {
    ncclUniqueId id;
    if (o.rank == 0) {
      NCCL_CHECK(ncclGetUniqueId(&id));
      write_id(o.id_file, id);
    } else {
      read_id(o.id_file, &id);
    }
    ncclComm_t comm = nullptr;
    ncclResult_t r = ncclCommInitRank(&comm, o.nranks, id, o.rank);
    if (r != ncclSuccess) die(1, "ncclCommInitRank rank %d of %d failed: %s", o.rank, o.nranks, ncclGetErrorString(r));
    g_local.push_back({o.rank, comm, nullptr});
  }
  create_streams();
  for (const Local& l : g_local) {
    int cnt = -1, urank = -1, dev = -1;
    NCCL_CHECK(ncclCommCount(l.comm, &cnt));
    NCCL_CHECK(ncclCommUserRank(l.comm, &urank));
    NCCL_CHECK(ncclCommCuDevice(l.comm, &dev));
    if (cnt != o.nranks || urank != l.rank || dev != 0) {
      die(1, "communicator reports count=%d rank=%d device=%d, expected count=%d rank=%d device=0", cnt, urank, dev,
          o.nranks, l.rank);
    }
  }
  std::printf("INFO init ok: %zu local rank(s) of %d, all on CUDA device 0, %.2f s\n", g_local.size(), o.nranks,
              now_s() - t_init);
  std::fflush(stdout);

  const double t_suite = now_s();
  if (o.suite == "core") suite_core(o.max_count);
  else if (o.suite == "dtypes") suite_dtypes(o.dtype_count);
  else if (o.suite == "graph") suite_graph();
  else if (o.suite == "selfcheck") suite_selfcheck();
  else suite_fault();

  wait_streams("suite end");
  {
    Group g;
    for (Local& l : g_local) g.check(ncclCommFinalize(l.comm), "ncclCommFinalize");
    g.end();
  }
  {
    Group g;
    for (Local& l : g_local) g.check(ncclCommDestroy(l.comm), "ncclCommDestroy");
    g.end();
    for (Local& l : g_local) l.comm = nullptr;
  }
  for (Local& l : g_local) CUDA_CHECK(cudaStreamDestroy(l.stream));

  const bool ok = g_failed == 0;
  std::printf("%s: %s suite=%s topology=%s ranks=%d local_ranks=%zu subtests=%d failed=%d skipped=%d checks=%lu %.2f s\n",
              "RESULT", ok ? "PASS" : "FAIL", o.suite.c_str(), o.topology.c_str(), o.nranks, g_local.size(), g_subtests,
              g_failed, g_skipped, g_checks, now_s() - t_suite);
  std::fflush(stdout);
  return ok ? 0 : 1;
}
