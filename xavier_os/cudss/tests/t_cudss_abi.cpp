// t_cudss_abi.cpp - exercises the cuDSS-compatible library through its public header only.
//
// Purpose: prove the ABI and the phase semantics of xavier_os/cudss (analysis -> factorization -> solve,
// refactorization with new values, data queries, error codes) on a system with a known answer.
// Usage: ./t_cudss_abi (needs a CUDA device; the library copies CSR values and RHS to the host internally)
// Exit: 0 PASS, 1 FAIL.
// Owner: CudaExtended.
#include <cuda_runtime.h>
#include <algorithm>
#include <utility>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

#include "cudss.h"

static int failures = 0;
static void check(bool ok, const char* what, double v = 0.0) {
  std::printf("%s %s", ok ? "ok  " : "FAIL", what);
  if (v != 0.0) std::printf(" (%g)", v);
  std::printf("\n");
  if (!ok) ++failures;
}

// 1-D Laplacian with Dirichlet boundaries: n x n, tridiagonal (2 on the diagonal, -1 off), stored fully
// symmetric in CSR. Right-hand side ones; the exact solution is known analytically through a dense solve.
struct System {
  int n = 0;
  std::vector<int> row_ptr, col_idx;
  std::vector<double> values;
};

static System make_laplacian(int n, double diagonal) {
  System s;
  s.n = n;
  s.row_ptr.resize(n + 1);
  int nnz = 0;
  for (int i = 0; i < n; ++i) {
    s.row_ptr[i] = nnz;
    if (i > 0) {
      s.col_idx.push_back(i - 1);
      s.values.push_back(-1.0);
      ++nnz;
    }
    s.col_idx.push_back(i);
    s.values.push_back(diagonal);
    ++nnz;
    if (i + 1 < n) {
      s.col_idx.push_back(i + 1);
      s.values.push_back(-1.0);
      ++nnz;
    }
  }
  s.row_ptr[n] = nnz;
  return s;
}

// Dense reference solve (partial pivoting) on the same matrix, column-major n x nrhs.
static std::vector<double> dense_solve(const System& s, const std::vector<double>& b, int nrhs) {
  const int n = s.n;
  std::vector<double> a(static_cast<size_t>(n) * n, 0.0);
  for (int i = 0; i < n; ++i)
    for (int t = s.row_ptr[i]; t < s.row_ptr[i + 1]; ++t) a[static_cast<size_t>(i) + static_cast<size_t>(s.col_idx[t]) * n] = s.values[t];
  std::vector<double> x = b;
  for (int c = 0; c < n; ++c) {
    int p = c;
    for (int r = c + 1; r < n; ++r)
      if (std::fabs(a[static_cast<size_t>(r) + static_cast<size_t>(c) * n]) > std::fabs(a[static_cast<size_t>(p) + static_cast<size_t>(c) * n])) p = r;
    if (p != c) {
      for (int k = 0; k < n; ++k)
        std::swap(a[static_cast<size_t>(c) + static_cast<size_t>(k) * n], a[static_cast<size_t>(p) + static_cast<size_t>(k) * n]);
      for (int k = 0; k < nrhs; ++k)
        std::swap(x[static_cast<size_t>(c) + static_cast<size_t>(k) * n], x[static_cast<size_t>(p) + static_cast<size_t>(k) * n]);
    }
    const double piv = a[static_cast<size_t>(c) + static_cast<size_t>(c) * n];
    // eliminate below
    for (int r = c + 1; r < n; ++r) {
      const double f = a[static_cast<size_t>(r) + static_cast<size_t>(c) * n] / piv;
      if (f == 0.0) continue;
      for (int k = c; k < n; ++k) a[static_cast<size_t>(r) + static_cast<size_t>(k) * n] -= f * a[static_cast<size_t>(c) + static_cast<size_t>(k) * n];
      for (int k = 0; k < nrhs; ++k) x[static_cast<size_t>(r) + static_cast<size_t>(k) * n] -= f * x[static_cast<size_t>(c) + static_cast<size_t>(k) * n];
    }
  }
  for (int k = 0; k < nrhs; ++k)
    for (int r = n - 1; r >= 0; --r) {
      double sum = x[static_cast<size_t>(r) + static_cast<size_t>(k) * n];
      for (int c = r + 1; c < n; ++c) sum -= a[static_cast<size_t>(r) + static_cast<size_t>(c) * n] * x[static_cast<size_t>(c) + static_cast<size_t>(k) * n];
      x[static_cast<size_t>(r) + static_cast<size_t>(k) * n] = sum / a[static_cast<size_t>(r) + static_cast<size_t>(r) * n];
    }
  return x;
}

static void* to_device(const void* host, size_t bytes) {
  void* d = nullptr;
  if (cudaMalloc(&d, bytes) != cudaSuccess) {
    std::printf("FAIL cudaMalloc(%zu)\n", bytes);
    std::exit(1);
  }
  cudaMemcpy(d, host, bytes, cudaMemcpyHostToDevice);
  return d;
}

// Unsymmetric tridiagonal: diagonal 4, super-diagonal -1, sub-diagonal -2 (strictly diagonally dominant).
static System make_unsymmetric(int n) {
  System s;
  s.n = n;
  s.row_ptr.resize(n + 1);
  int nnz = 0;
  for (int i = 0; i < n; ++i) {
    s.row_ptr[i] = nnz;
    if (i > 0) {
      s.col_idx.push_back(i - 1);
      s.values.push_back(-2.0);
      ++nnz;
    }
    s.col_idx.push_back(i);
    s.values.push_back(4.0);
    ++nnz;
    if (i + 1 < n) {
      s.col_idx.push_back(i + 1);
      s.values.push_back(-1.0);
      ++nnz;
    }
  }
  s.row_ptr[n] = nnz;
  return s;
}

int main() {
  int devices = 0;
  if (cudaGetDeviceCount(&devices) != cudaSuccess || devices < 1) {
    std::printf("SKIP no CUDA device\n");
    return 3;
  }
  cudaSetDevice(0);

  const int n = 64;
  const int nrhs = 2;
  System sys = make_laplacian(n, 2.0);

  int* d_row = static_cast<int*>(to_device(sys.row_ptr.data(), (n + 1) * sizeof(int)));
  int* d_col = static_cast<int*>(to_device(sys.col_idx.data(), sys.col_idx.size() * sizeof(int)));
  double* d_val = static_cast<double*>(to_device(sys.values.data(), sys.values.size() * sizeof(double)));

  std::vector<double> b(static_cast<size_t>(n) * nrhs);
  for (int i = 0; i < n; ++i) {
    b[static_cast<size_t>(i)] = 1.0;
    b[static_cast<size_t>(i) + n] = (i % 7) - 3.0;
  }
  double* d_b = static_cast<double*>(to_device(b.data(), b.size() * sizeof(double)));
  double* d_x = nullptr;
  cudaMalloc(&d_x, b.size() * sizeof(double));
  cudaMemset(d_x, 0, b.size() * sizeof(double));

  cudssHandle_t handle = nullptr;
  cudssConfig_t config = nullptr;
  cudssData_t data = nullptr;
  cudssMatrix_t A = nullptr, X = nullptr, B = nullptr;
  check(cudssCreate(&handle) == CUDSS_STATUS_SUCCESS && handle != nullptr, "cudssCreate");
  check(cudssConfigCreate(&config) == CUDSS_STATUS_SUCCESS, "cudssConfigCreate");
  check(cudssDataCreate(handle, &data) == CUDSS_STATUS_SUCCESS, "cudssDataCreate");
  check(cudssMatrixCreateCsr(&A, n, n, static_cast<int64_t>(sys.col_idx.size()), d_row, nullptr, d_col, d_val,
                             CUDA_R_32I, CUDA_R_64F, CUDSS_MTYPE_SPD, CUDSS_MVIEW_FULL,
                             CUDSS_BASE_ZERO) == CUDSS_STATUS_SUCCESS,
        "cudssMatrixCreateCsr");
  check(cudssMatrixCreateDn(&B, n, nrhs, n, d_b, CUDA_R_64F, CUDSS_LAYOUT_COL_MAJOR) == CUDSS_STATUS_SUCCESS,
        "cudssMatrixCreateDn (rhs)");
  check(cudssMatrixCreateDn(&X, n, nrhs, n, d_x, CUDA_R_64F, CUDSS_LAYOUT_COL_MAJOR) == CUDSS_STATUS_SUCCESS,
        "cudssMatrixCreateDn (solution)");
  int format = 0;
  check(cudssMatrixGetFormat(A, &format) == CUDSS_STATUS_SUCCESS && format == CUDSS_MFORMAT_CSR, "matrix format is CSR");

  // Solve before any analysis must be refused.
  check(cudssExecute(handle, CUDSS_PHASE_SOLVE, config, data, A, X, B) == CUDSS_STATUS_NOT_INITIALIZED,
        "solve before analysis is refused");

  cudssStatus_t st = cudssExecute(handle,
                                  static_cast<cudssPhase_t>(CUDSS_PHASE_ANALYSIS | CUDSS_PHASE_FACTORIZATION | CUDSS_PHASE_SOLVE),
                                  config, data, A, X, B);
  check(st == CUDSS_STATUS_SUCCESS, "analysis+factorization+solve", static_cast<double>(st));
  if (st == CUDSS_STATUS_SUCCESS) {
    std::vector<double> got(static_cast<size_t>(n) * nrhs), want = dense_solve(sys, b, nrhs);
    cudaMemcpy(got.data(), d_x, got.size() * sizeof(double), cudaMemcpyDeviceToHost);
    double maxd = 0;
    for (size_t i = 0; i < got.size(); ++i) maxd = std::max(maxd, std::fabs(got[i] - want[i]));
    check(maxd < 1e-9, "solution matches the dense reference", maxd);

    // residual
    std::vector<double> r(static_cast<size_t>(n) * nrhs, 0.0);
    for (int i = 0; i < n; ++i)
      for (int t = sys.row_ptr[i]; t < sys.row_ptr[i + 1]; ++t)
        for (int k = 0; k < nrhs; ++k)
          r[static_cast<size_t>(i) + static_cast<size_t>(k) * n] +=
              sys.values[t] * got[static_cast<size_t>(sys.col_idx[t]) + static_cast<size_t>(k) * n];
    double res = 0;
    for (size_t i = 0; i < r.size(); ++i) res = std::max(res, std::fabs(r[i] - b[i]));
    check(res < 1e-10, "residual ||Ax-b||_max", res);

    int64_t lu_nnz = 0, npivots = 0, inertia[2] = {0, 0};
    check(cudssDataGet(handle, data, CUDSS_DATA_LU_NNZ, &lu_nnz, sizeof lu_nnz, nullptr) == CUDSS_STATUS_SUCCESS && lu_nnz > 0,
          "CUDSS_DATA_LU_NNZ", static_cast<double>(lu_nnz));
    check(cudssDataGet(handle, data, CUDSS_DATA_NPIVOTS, &npivots, sizeof npivots, nullptr) == CUDSS_STATUS_SUCCESS,
          "CUDSS_DATA_NPIVOTS");
    check(cudssDataGet(handle, data, CUDSS_DATA_INERTIA, inertia, sizeof inertia, nullptr) == CUDSS_STATUS_SUCCESS &&
              inertia[0] == n && inertia[1] == 0,
          "CUDSS_DATA_INERTIA is all positive for an SPD matrix");
    int32_t* perm_dev = nullptr;
    check(cudssDataGet(handle, data, CUDSS_DATA_PERM_REORDER_ROW, &perm_dev, sizeof perm_dev, nullptr) ==
                  CUDSS_STATUS_SUCCESS &&
              perm_dev != nullptr,
          "CUDSS_DATA_PERM_REORDER_ROW returns a device permutation");

    // Refactorization with a different scaling: 2*A -> the solution halves. (Scaling only the diagonal would
    // change the matrix rather than scale it, so every value is doubled.)
    System sys2 = make_laplacian(n, 2.0);
    for (double& v : sys2.values) v *= 2.0;
    cudaMemcpy(d_val, sys2.values.data(), sys2.values.size() * sizeof(double), cudaMemcpyHostToDevice);
    st = cudssExecute(handle, CUDSS_PHASE_REFACTORIZATION, config, data, A, nullptr, nullptr);
    check(st == CUDSS_STATUS_SUCCESS, "refactorization with new values", static_cast<double>(st));
    st = cudssExecute(handle, CUDSS_PHASE_SOLVE, config, data, A, X, B);
    check(st == CUDSS_STATUS_SUCCESS, "solve with the refactored factor");
    cudaMemcpy(got.data(), d_x, got.size() * sizeof(double), cudaMemcpyDeviceToHost);
    maxd = 0;
    for (size_t i = 0; i < got.size(); ++i) maxd = std::max(maxd, std::fabs(got[i] - want[i] * 0.5));
    check(maxd < 1e-9, "refactorized solution is half of the original", maxd);
  }

  // A non-SPD matrix must fail the factorization, not return a wrong answer.
  System neg = make_laplacian(n, -2.0);
  cudaMemcpy(d_val, neg.values.data(), neg.values.size() * sizeof(double), cudaMemcpyHostToDevice);
  st = cudssExecute(handle, CUDSS_PHASE_REFACTORIZATION, config, data, A, nullptr, nullptr);
  check(st != CUDSS_STATUS_SUCCESS, "a non-SPD factorization is rejected", static_cast<double>(st));

  // General (unsymmetric) path: cuSOLVER host sparse LU, validated against the dense reference.
  {
    System gen = make_unsymmetric(n);
    double* d_val_gen = static_cast<double*>(to_device(gen.values.data(), gen.values.size() * sizeof(double)));
    int* d_col_gen = static_cast<int*>(to_device(gen.col_idx.data(), gen.col_idx.size() * sizeof(int)));
    cudssMatrix_t Agen = nullptr;
    cudssData_t dgen = nullptr;
    check(cudssMatrixCreateCsr(&Agen, n, n, static_cast<int64_t>(gen.col_idx.size()), d_row, nullptr, d_col_gen,
                               d_val_gen, CUDA_R_32I, CUDA_R_64F, CUDSS_MTYPE_GENERAL, CUDSS_MVIEW_FULL,
                               CUDSS_BASE_ZERO) == CUDSS_STATUS_SUCCESS,
          "create a GENERAL (unsymmetric) matrix");
    check(cudssDataCreate(handle, &dgen) == CUDSS_STATUS_SUCCESS, "cudssDataCreate for the general case");
    cudaMemset(d_x, 0, b.size() * sizeof(double));
    st = cudssExecute(handle,
                      static_cast<cudssPhase_t>(CUDSS_PHASE_ANALYSIS | CUDSS_PHASE_FACTORIZATION | CUDSS_PHASE_SOLVE),
                      config, dgen, Agen, X, B);
    check(st == CUDSS_STATUS_SUCCESS, "general LU analysis+factorization+solve", static_cast<double>(st));
    if (st == CUDSS_STATUS_SUCCESS) {
      std::vector<double> got3(static_cast<size_t>(n) * nrhs), want3 = dense_solve(gen, b, nrhs);
      cudaMemcpy(got3.data(), d_x, got3.size() * sizeof(double), cudaMemcpyDeviceToHost);
      double md = 0;
      for (size_t i = 0; i < got3.size(); ++i) md = std::max(md, std::fabs(got3[i] - want3[i]));
      check(md < 1e-9, "general solution matches the dense reference", md);
    }
    cudssMatrixDestroy(Agen);
    cudssDataDestroy(handle, dgen);
    cudaFree(d_val_gen);
    cudaFree(d_col_gen);
  }

  // A user permutation is refused rather than silently ignored.
  {
    std::vector<int32_t> perm(n);
    for (int i = 0; i < n; ++i) perm[i] = i;
    check(cudssDataSet(handle, data, CUDSS_DATA_USER_PERM, perm.data(), perm.size() * sizeof(int32_t)) ==
              CUDSS_STATUS_NOT_SUPPORTED,
          "CUDSS_DATA_USER_PERM is refused (never silently ignored)");
  }

  // Unsupported requests are reported, never approximated.
  cudssMatrix_t H = nullptr;
  check(cudssMatrixCreateCsr(&H, n, n, static_cast<int64_t>(sys.col_idx.size()), d_row, nullptr, d_col, d_val,
                             CUDA_R_32I, CUDA_R_64F, CUDSS_MTYPE_HERMITIAN, CUDSS_MVIEW_FULL,
                             CUDSS_BASE_ZERO) == CUDSS_STATUS_SUCCESS,
        "create a HERMITIAN matrix");
  check(cudssExecute(handle, CUDSS_PHASE_ANALYSIS, config, data, H, nullptr, nullptr) == CUDSS_STATUS_NOT_SUPPORTED,
        "HERMITIAN matrices are NOT_SUPPORTED");
  cudssMatrixDestroy(H);

  // 64-bit indices are narrowed to the backend's int32 after a range check.
  {
    std::vector<int64_t> row64(sys.row_ptr.begin(), sys.row_ptr.end());
    std::vector<int64_t> col64(sys.col_idx.begin(), sys.col_idx.end());
    int64_t* d_row64 = static_cast<int64_t*>(to_device(row64.data(), row64.size() * sizeof(int64_t)));
    int64_t* d_col64 = static_cast<int64_t*>(to_device(col64.data(), col64.size() * sizeof(int64_t)));
    System sys64 = make_laplacian(n, 2.0);
    double* d_val64 = static_cast<double*>(to_device(sys64.values.data(), sys64.values.size() * sizeof(double)));
    cudssMatrix_t A64 = nullptr;
    cudssData_t d64 = nullptr;
    check(cudssMatrixCreateCsr(&A64, n, n, static_cast<int64_t>(col64.size()), d_row64, nullptr, d_col64, d_val64,
                               CUDA_R_64I, CUDA_R_64F, CUDSS_MTYPE_SPD, CUDSS_MVIEW_FULL,
                               CUDSS_BASE_ZERO) == CUDSS_STATUS_SUCCESS,
          "create a 64-bit-index matrix");
    check(cudssDataCreate(handle, &d64) == CUDSS_STATUS_SUCCESS, "cudssDataCreate for the 64-bit case");
    cudaMemset(d_x, 0, b.size() * sizeof(double));
    st = cudssExecute(handle,
                      static_cast<cudssPhase_t>(CUDSS_PHASE_ANALYSIS | CUDSS_PHASE_FACTORIZATION | CUDSS_PHASE_SOLVE),
                      config, d64, A64, X, B);
    check(st == CUDSS_STATUS_SUCCESS, "64-bit-index SPD solve", static_cast<double>(st));
    if (st == CUDSS_STATUS_SUCCESS) {
      std::vector<double> got4(static_cast<size_t>(n) * nrhs), want4 = dense_solve(sys64, b, nrhs);
      cudaMemcpy(got4.data(), d_x, got4.size() * sizeof(double), cudaMemcpyDeviceToHost);
      double md = 0;
      for (size_t i = 0; i < got4.size(); ++i) md = std::max(md, std::fabs(got4[i] - want4[i]));
      check(md < 1e-9, "64-bit-index solution matches the dense reference", md);
    }
    cudssMatrixDestroy(A64);
    cudssDataDestroy(handle, d64);
    cudaFree(d_row64);
    cudaFree(d_col64);
    cudaFree(d_val64);
  }

  // Symmetric (indefinite) path: the negative-definite Laplacian is solved through LDL^T, and its solution is
  // the negative of the SPD system's.
  {
    System nega = make_laplacian(n, 2.0);
    for (double& v : nega.values) v = -v;
    double* d_val_neg = static_cast<double*>(to_device(nega.values.data(), nega.values.size() * sizeof(double)));
    cudssMatrix_t Aneg = nullptr;
    cudssData_t dneg = nullptr;
    check(cudssMatrixCreateCsr(&Aneg, n, n, static_cast<int64_t>(nega.col_idx.size()), d_row, nullptr, d_col,
                               d_val_neg, CUDA_R_32I, CUDA_R_64F, CUDSS_MTYPE_SYMMETRIC, CUDSS_MVIEW_FULL,
                               CUDSS_BASE_ZERO) == CUDSS_STATUS_SUCCESS,
          "create a SYMMETRIC (negative definite) matrix");
    check(cudssDataCreate(handle, &dneg) == CUDSS_STATUS_SUCCESS, "cudssDataCreate for the symmetric case");
    cudaMemset(d_x, 0, b.size() * sizeof(double));
    st = cudssExecute(handle,
                      static_cast<cudssPhase_t>(CUDSS_PHASE_ANALYSIS | CUDSS_PHASE_FACTORIZATION | CUDSS_PHASE_SOLVE),
                      config, dneg, Aneg, X, B);
    check(st == CUDSS_STATUS_SUCCESS, "symmetric LDL^T analysis+factorization+solve", static_cast<double>(st));
    if (st == CUDSS_STATUS_SUCCESS) {
      std::vector<double> got2(static_cast<size_t>(n) * nrhs), want2 = dense_solve(nega, b, nrhs);
      cudaMemcpy(got2.data(), d_x, got2.size() * sizeof(double), cudaMemcpyDeviceToHost);
      double md = 0;
      for (size_t i = 0; i < got2.size(); ++i) md = std::max(md, std::fabs(got2[i] - want2[i]));
      check(md < 1e-9, "symmetric solution matches the dense reference", md);
      int64_t in2[2] = {0, 0};
      check(cudssDataGet(handle, dneg, CUDSS_DATA_INERTIA, in2, sizeof in2, nullptr) == CUDSS_STATUS_SUCCESS &&
                in2[0] == 0 && in2[1] == n,
            "CUDSS_DATA_INERTIA is all negative for a negative-definite matrix");
    }
    cudssMatrixDestroy(Aneg);
    cudssDataDestroy(handle, dneg);
    cudaFree(d_val_neg);
  }

  cudssMatrixDestroy(X);
  cudssMatrixDestroy(B);
  cudssMatrixDestroy(A);
  cudssDataDestroy(handle, data);
  cudssConfigDestroy(config);
  cudssDestroy(handle);
  cudaFree(d_row);
  cudaFree(d_col);
  cudaFree(d_val);
  cudaFree(d_b);
  cudaFree(d_x);

  if (failures) {
    std::printf("RESULT FAIL %d check(s) failed\n", failures);
    return 1;
  }
  std::printf("RESULT PASS cuDSS-compatible phases, refactorization, data queries and error codes\n");
  return 0;
}
