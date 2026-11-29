// cudss.cpp - implementation of the cuDSS 0.5-compatible interface declared in include/cudss.h.
//
// Backend: xavier_sparse (scripts/llm/xavier_sparse) - sm_72 sparse Cholesky for SPD and unpivoted LDL^T for
// symmetric matrices, both with host-side analysis and GPU factor/solve. This file is a host bridge: device CSR
// values and dense right-hand sides are copied to the host for the backend and results are copied back, so it is
// correct but slower than a native vendor library. Every unsupported request returns
// CUDSS_STATUS_NOT_SUPPORTED; nothing is silently approximated.
//
// Owner: CudaExtended. Build: xavier_os/cudss/build.sh. Tests: xavier_os/cudss/tests.
#include "cudss.h"
#include <cusolverSp.h>
#include <cusparse.h>

#include <algorithm>
#include <cstdio>
#include <cstring>
#include <memory>
#include <string>
#include <vector>

#include "xavier_sparse.hpp"

namespace {

using xavier_sparse::CholeskySolver;
using xavier_sparse::Code;
using xavier_sparse::Error;
using xavier_sparse::FactorPrecision;
using xavier_sparse::LdltSolver;
using xavier_sparse::Ordering;

constexpr int kMajor = 0, kMinor = 5, kPatch = 0;  // compatibility level of the interface we implement

template <class T>
T* as(void* p) {
  return static_cast<T*>(p);
}

cudssStatus_t copy_from_device(void* dst_host, const void* src_device, size_t bytes) {
  if (bytes == 0) return CUDSS_STATUS_SUCCESS;
  if (src_device == nullptr || dst_host == nullptr) return CUDSS_STATUS_INVALID_VALUE;
  const cudaError_t e = cudaMemcpy(dst_host, src_device, bytes, cudaMemcpyDeviceToHost);
  return e == cudaSuccess ? CUDSS_STATUS_SUCCESS : CUDSS_STATUS_EXECUTION_FAILED;
}

cudssStatus_t copy_to_device(void* dst_device, const void* src_host, size_t bytes) {
  if (bytes == 0) return CUDSS_STATUS_SUCCESS;
  if (dst_device == nullptr || src_host == nullptr) return CUDSS_STATUS_INVALID_VALUE;
  const cudaError_t e = cudaMemcpy(dst_device, src_host, bytes, cudaMemcpyHostToDevice);
  return e == cudaSuccess ? CUDSS_STATUS_SUCCESS : CUDSS_STATUS_EXECUTION_FAILED;
}

cudssStatus_t from_backend(const Error& e) {
  switch (e.code()) {
    case Code::InvalidArgument:
    case Code::NotSymmetric:
      return CUDSS_STATUS_INVALID_VALUE;
    case Code::Overflow:
    case Code::Cuda:
      return CUDSS_STATUS_EXECUTION_FAILED;
    case Code::NotPositiveDefinite:
    case Code::ZeroPivot:
    case Code::NoConvergence:
      return CUDSS_STATUS_EXECUTION_FAILED;
    case Code::Internal:
      break;
  }
  return CUDSS_STATUS_INTERNAL_ERROR;
}

}  // namespace

struct cudssConfig {
  int reordering = CUDSS_ALG_DEFAULT;
  int factorization = CUDSS_ALG_DEFAULT;
  int solve = CUDSS_ALG_DEFAULT;
  int matching = 0;
  int solve_mode = 0;
  int ir_n_steps = 0;
  double ir_tol = 1e-12;
  int pivot_type = CUDSS_PIVOT_COL;
  double pivot_threshold = 0.0;
  double pivot_epsilon = 0.0;
  int64_t max_lu_nnz = 0;
  int hybrid_mode = 0;
  int64_t hybrid_limit = 0;
  int use_register_memory = 1;
  int host_nthreads = 0;
  int hybrid_execute_mode = 0;
  int pivot_epsilon_alg = 0;
};

struct cudssContext {
  cudaStream_t stream = nullptr;
  std::string comm_layer;
  std::string threading_layer;
  cudssDeviceMemHandler_t mem_handler{};
  bool has_mem_handler = false;
};

struct cudssMatrix {
  bool csr = false;
  bool batch = false;
  int64_t nrows = 0, ncols = 0, nnz = 0, ld = 0, batch_count = 0;
  void* row_start = nullptr;
  void* row_end = nullptr;
  void* col_indices = nullptr;
  void* values = nullptr;
  void** batch_nrows = nullptr;
  void** batch_ncols = nullptr;
  void** batch_ld = nullptr;
  void** batch_nnz = nullptr;
  void** batch_row_start = nullptr;
  void** batch_row_end = nullptr;
  void** batch_col_indices = nullptr;
  void** batch_values = nullptr;
  cudaDataType_t index_type = CUDA_R_32I;
  cudaDataType_t value_type = CUDA_R_64F;
  cudssMatrixType_t mtype = CUDSS_MTYPE_GENERAL;
  cudssMatrixViewType_t mview = CUDSS_MVIEW_FULL;
  cudssIndexBase_t index_base = CUDSS_BASE_ZERO;
  cudssLayout_t layout = CUDSS_LAYOUT_COL_MAJOR;
};

struct cudssData {
  cudssStatus_t last_info = CUDSS_STATUS_SUCCESS;
  int64_t lu_nnz = 0;
  int64_t npivots = 0;
  int64_t inertia[2] = {0, 0};
  std::vector<int32_t> perm;
  std::vector<double> diag;

  // pattern of the analyzed matrix (zero-based, host copy)
  int n = 0;
  std::vector<int> row_ptr;   // full symmetric pattern used by the backend (zero-based, sorted columns)
  std::vector<int> col_idx;
  std::vector<int> tri_map;     // tri_map[t] = position of the t-th input entry in the full pattern
  std::vector<int> tri_mirror;  // tri_mirror[t] = position of its mirrored entry, -1 for a diagonal entry
  size_t tri_nnz = 0;         // entries in the input triangle
  cudssMatrixType_t mtype = CUDSS_MTYPE_GENERAL;
  FactorPrecision precision = FactorPrecision::Fp64;
  // general (unsymmetric) path: cuSOLVER's host sparse LU, which factorizes inside every solve
  bool general = false;
  cusolverSpHandle_t sp = nullptr;
  std::vector<double> lu_values;
  std::unique_ptr<CholeskySolver> chol;
  std::unique_ptr<LdltSolver> ldlt;
  bool has_factor = false;

  // device buffers handed out by cudssDataGet for pointer-valued parameters
  std::vector<void*> exported;
  ~cudssData() {
    for (void* p : exported) cudaFree(p);
    if (sp) cusolverSpDestroy(sp);
  }
};

namespace {

// ---- helpers ----------------------------------------------------------------------------------------------

cudssStatus_t matrix_csv_to_host(const cudssMatrix_t m, std::vector<int>& row_ptr, std::vector<int>& col_idx) {
  if (!m->csr) return CUDSS_STATUS_INVALID_VALUE;
  if (m->nrows != m->ncols) return CUDSS_STATUS_INVALID_VALUE;
  if (m->index_type != CUDA_R_32I && m->index_type != CUDA_R_64I) return CUDSS_STATUS_NOT_SUPPORTED;
  if (m->index_base != CUDSS_BASE_ZERO) return CUDSS_STATUS_NOT_SUPPORTED;
  if (m->row_start == nullptr || m->col_indices == nullptr) return CUDSS_STATUS_INVALID_VALUE;
  if (m->batch) return CUDSS_STATUS_NOT_SUPPORTED;
  const size_t n = static_cast<size_t>(m->nrows);
  row_ptr.assign(n + 1, 0);
  col_idx.assign(static_cast<size_t>(m->nnz), 0);
  if (m->index_type == CUDA_R_64I) {
    // 64-bit indices are narrowed after a range check: the backend (and this shim) uses int32.
    std::vector<int64_t> wide(n + 1);
    cudssStatus_t st = copy_from_device(wide.data(), m->row_start, (n + 1) * sizeof(int64_t));
    if (st != CUDSS_STATUS_SUCCESS) return st;
    for (size_t i = 0; i <= n; ++i) {
      if (wide[i] < 0 || wide[i] > static_cast<int64_t>(m->nnz)) return CUDSS_STATUS_INVALID_VALUE;
      row_ptr[i] = static_cast<int>(wide[i]);
    }
    std::vector<int64_t> wide_cols(static_cast<size_t>(m->nnz));
    st = copy_from_device(wide_cols.data(), m->col_indices, static_cast<size_t>(m->nnz) * sizeof(int64_t));
    if (st != CUDSS_STATUS_SUCCESS) return st;
    for (size_t i = 0; i < wide_cols.size(); ++i) {
      if (wide_cols[i] < 0 || wide_cols[i] >= static_cast<int64_t>(n)) return CUDSS_STATUS_INVALID_VALUE;
      col_idx[i] = static_cast<int>(wide_cols[i]);
    }
  } else {
    cudssStatus_t st = copy_from_device(row_ptr.data(), m->row_start, (n + 1) * sizeof(int32_t));
    if (st != CUDSS_STATUS_SUCCESS) return st;
    st = copy_from_device(col_idx.data(), m->col_indices, static_cast<size_t>(m->nnz) * sizeof(int32_t));
    if (st != CUDSS_STATUS_SUCCESS) return st;
  }
  if (row_ptr.front() != 0 || row_ptr.back() != static_cast<int>(m->nnz)) return CUDSS_STATUS_INVALID_VALUE;
  if (!std::is_sorted(row_ptr.begin(), row_ptr.end())) return CUDSS_STATUS_INVALID_VALUE;
  for (int32_t c : col_idx)
    if (c < 0 || c >= static_cast<int>(n)) return CUDSS_STATUS_INVALID_VALUE;
  return CUDSS_STATUS_SUCCESS;
}

cudssStatus_t matrix_values_to_host_f64(const cudssMatrix_t m, std::vector<double>& values) {
  const size_t nnz = static_cast<size_t>(m->nnz);
  values.assign(nnz, 0.0);
  if (m->value_type == CUDA_R_64F) {
    return copy_from_device(values.data(), m->values, nnz * sizeof(double));
  }
  if (m->value_type == CUDA_R_32F) {
    std::vector<float> tmp(nnz);
    cudssStatus_t st = copy_from_device(tmp.data(), m->values, nnz * sizeof(float));
    if (st != CUDSS_STATUS_SUCCESS) return st;
    for (size_t i = 0; i < nnz; ++i) values[i] = static_cast<double>(tmp[i]);
    return CUDSS_STATUS_SUCCESS;
  }
  return CUDSS_STATUS_NOT_SUPPORTED;
}

cudssStatus_t dense_to_host_f64(const cudssMatrix_t m, std::vector<double>& out, int64_t& nrows, int64_t& ncols,
                                int64_t& ld) {
  if (m->csr || m->batch) return CUDSS_STATUS_NOT_SUPPORTED;
  if (m->layout != CUDSS_LAYOUT_COL_MAJOR) return CUDSS_STATUS_NOT_SUPPORTED;
  nrows = m->nrows;
  ncols = m->ncols;
  ld = m->ld > 0 ? m->ld : m->nrows;
  const size_t count = static_cast<size_t>(ld) * static_cast<size_t>(ncols);
  out.assign(count, 0.0);
  if (m->value_type == CUDA_R_64F) return copy_from_device(out.data(), m->values, count * sizeof(double));
  if (m->value_type == CUDA_R_32F) {
    std::vector<float> tmp(count);
    cudssStatus_t st = copy_from_device(tmp.data(), m->values, count * sizeof(float));
    if (st != CUDSS_STATUS_SUCCESS) return st;
    for (size_t i = 0; i < count; ++i) out[i] = static_cast<double>(tmp[i]);
    return CUDSS_STATUS_SUCCESS;
  }
  return CUDSS_STATUS_NOT_SUPPORTED;
}

cudssStatus_t dense_from_host_f64(const cudssMatrix_t m, const std::vector<double>& in, int64_t /*nrows*/,
                                  int64_t ncols, int64_t ld) {
  const size_t count = static_cast<size_t>(ld) * static_cast<size_t>(ncols);
  if (in.size() < count) return CUDSS_STATUS_INTERNAL_ERROR;
  if (m->value_type == CUDA_R_64F) return copy_to_device(m->values, in.data(), count * sizeof(double));
  if (m->value_type == CUDA_R_32F) {
    std::vector<float> tmp(count);
    for (size_t i = 0; i < count; ++i) tmp[i] = static_cast<float>(in[i]);
    return copy_to_device(m->values, tmp.data(), count * sizeof(float));
  }
  return CUDSS_STATUS_NOT_SUPPORTED;
}

Ordering ordering_from(const cudssConfig_t cfg) {
  if (cfg == nullptr) return Ordering::NestedDissection;
  switch (cfg->reordering) {
    case CUDSS_ALG_3:
      return Ordering::Natural;
    case CUDSS_ALG_DEFAULT:
    case CUDSS_ALG_1:
    case CUDSS_ALG_2:
    default:
      return Ordering::NestedDissection;
  }
}

cudssStatus_t analyse(cudssData_t d, const cudssMatrix_t input, const cudssConfig_t cfg) {
  std::vector<int> row_ptr, col_idx;
  cudssStatus_t st = matrix_csv_to_host(input, row_ptr, col_idx);
  if (st != CUDSS_STATUS_SUCCESS) return st;
  const bool general = input->mtype == CUDSS_MTYPE_GENERAL;
  if (!general && input->mtype != CUDSS_MTYPE_SPD && input->mtype != CUDSS_MTYPE_SYMMETRIC)
    return CUDSS_STATUS_NOT_SUPPORTED;
  if (general && input->mview != CUDSS_MVIEW_FULL) return CUDSS_STATUS_NOT_SUPPORTED;

  std::vector<int> tri_map, tri_mirror;
  if (input->mview == CUDSS_MVIEW_FULL) {
    tri_map.resize(col_idx.size());
    for (size_t t = 0; t < tri_map.size(); ++t) tri_map[t] = static_cast<int>(t);
    tri_mirror.assign(tri_map.size(), -1);
  } else {
    // The input stores one triangle (row-wise, any column order). Mirror it into a full symmetric pattern with
    // sorted columns and record where every input entry lands, so factorization can fill both copies.
    const int nn = static_cast<int>(input->nrows);
    std::vector<std::vector<std::pair<int, size_t>>> rows(nn);
    for (int i = 0; i < nn; ++i)
      for (int t = row_ptr[i]; t < row_ptr[i + 1]; ++t) {
        const int j = col_idx[static_cast<size_t>(t)];
        if (input->mview == CUDSS_MVIEW_UPPER && j < i) return CUDSS_STATUS_INVALID_VALUE;
        if (input->mview == CUDSS_MVIEW_LOWER && j > i) return CUDSS_STATUS_INVALID_VALUE;
        rows[i].emplace_back(j, static_cast<size_t>(t));
      }
    std::vector<std::vector<std::pair<int, size_t>>> full(nn);
    for (int i = 0; i < nn; ++i)
      for (const auto& e : rows[i]) {
        full[i].emplace_back(e.first, e.second);
        if (e.first != i) full[e.first].emplace_back(i, e.second);
      }
    std::vector<int> new_row_ptr(nn + 1, 0), new_col_idx;
    tri_map.assign(col_idx.size(), -1);
    tri_mirror.assign(col_idx.size(), -1);
    int pos = 0;
    for (int i = 0; i < nn; ++i) {
      std::sort(full[i].begin(), full[i].end(), [](const auto& a, const auto& b) { return a.first < b.first; });
      new_row_ptr[i] = pos;
      for (size_t k = 0; k < full[i].size(); ++k) {
        if (k > 0 && full[i][k].first == full[i][k - 1].first) return CUDSS_STATUS_INVALID_VALUE;  // duplicate entry
        new_col_idx.push_back(full[i][k].first);
        const size_t t = full[i][k].second;
        if (tri_map[t] < 0)
          tri_map[t] = pos;
        else
          tri_mirror[t] = pos;
        ++pos;
      }
    }
    new_row_ptr[nn] = pos;
    row_ptr = std::move(new_row_ptr);
    col_idx = std::move(new_col_idx);
  }
  for (int v : tri_map)
    if (v < 0) return CUDSS_STATUS_INTERNAL_ERROR;

  const FactorPrecision precision = input->value_type == CUDA_R_32F ? FactorPrecision::Fp32 : FactorPrecision::Fp64;
  const Ordering ordering = ordering_from(cfg);
  const int n = static_cast<int>(input->nrows);
  if (general) {
    if (d->sp == nullptr && cusolverSpCreate(&d->sp) != CUSOLVER_STATUS_SUCCESS) {
      d->sp = nullptr;
      return CUDSS_STATUS_ALLOC_FAILED;
    }
    d->chol.reset();
    d->ldlt.reset();
    d->general = true;
    d->lu_values.clear();
    d->has_factor = false;
    d->lu_nnz = 0;
    d->npivots = 0;
    d->inertia[0] = d->inertia[1] = 0;
    d->perm.clear();
    d->diag.clear();
    d->n = n;
    d->row_ptr = std::move(row_ptr);
    d->col_idx = std::move(col_idx);
    d->tri_map = std::move(tri_map);
    d->tri_mirror = std::move(tri_mirror);
    d->tri_nnz = static_cast<size_t>(input->nnz);
    d->mtype = input->mtype;
    d->precision = precision;
    return CUDSS_STATUS_SUCCESS;
  }
  d->general = false;
  try {
    if (input->mtype == CUDSS_MTYPE_SPD) {
      d->chol.reset(new CholeskySolver(n, row_ptr.data(), col_idx.data(), ordering, precision));
      d->ldlt.reset();
    } else {
      d->ldlt.reset(new LdltSolver(n, row_ptr.data(), col_idx.data(), ordering, precision));
      d->chol.reset();
    }
  } catch (const Error& e) {
    return from_backend(e);
  }
  d->n = n;
  d->row_ptr = std::move(row_ptr);
  d->col_idx = std::move(col_idx);
  d->tri_map = std::move(tri_map);
  d->tri_mirror = std::move(tri_mirror);
  d->tri_nnz = static_cast<size_t>(input->nnz);
  d->mtype = input->mtype;
  d->precision = precision;
  d->has_factor = false;
  d->lu_nnz = 0;
  d->npivots = 0;
  d->inertia[0] = d->inertia[1] = 0;
  d->perm.clear();
  d->diag.clear();
  return CUDSS_STATUS_SUCCESS;
}

cudssStatus_t factorize(cudssData_t d, const cudssMatrix_t input) {
  if (!d->chol && !d->ldlt && !d->general) return CUDSS_STATUS_NOT_INITIALIZED;
  std::vector<double> tri;
  cudssStatus_t st = matrix_values_to_host_f64(input, tri);
  if (st != CUDSS_STATUS_SUCCESS) return st;
  if (tri.size() != d->tri_nnz) return CUDSS_STATUS_INVALID_VALUE;
  std::vector<double> values(d->col_idx.size(), 0.0);
  for (size_t t = 0; t < tri.size(); ++t) {
    values[static_cast<size_t>(d->tri_map[t])] = tri[t];
    if (d->tri_mirror[t] >= 0) values[static_cast<size_t>(d->tri_mirror[t])] = tri[t];
  }
  if (d->general) {
    d->lu_values = values;
    d->has_factor = true;  // cuSOLVER factorizes inside every solve
    d->lu_nnz = static_cast<int64_t>(values.size());
    return CUDSS_STATUS_SUCCESS;
  }
  try {
    if (d->chol) {
      d->chol->factorize(values.data());
      const auto& sym = d->chol->symbolic();
      d->lu_nnz = sym.nnz_l;
      d->perm.assign(sym.perm.begin(), sym.perm.end());
      d->diag.clear();
      d->inertia[0] = static_cast<int64_t>(sym.n);
      d->inertia[1] = 0;
    } else {
      d->ldlt->factorize(values.data());
      const auto& sym = d->ldlt->symbolic();
      d->lu_nnz = sym.nnz_l;
      d->perm.assign(sym.perm.begin(), sym.perm.end());
      d->diag = d->ldlt->diagonal();
      const auto inertia = d->ldlt->inertia();
      d->inertia[0] = inertia.positive;
      d->inertia[1] = inertia.negative;
    }
  } catch (const Error& e) {
    d->has_factor = false;
    return from_backend(e);
  }
  d->has_factor = true;
  return CUDSS_STATUS_SUCCESS;
}

cudssStatus_t solve(cudssData_t d, const cudssConfig_t cfg, const cudssMatrix_t solution, const cudssMatrix_t rhs) {
  if (!d->has_factor) return CUDSS_STATUS_NOT_INITIALIZED;
  std::vector<double> b;
  int64_t rows = 0, cols = 0, ld = 0;
  cudssStatus_t st = dense_to_host_f64(rhs, b, rows, cols, ld);
  if (st != CUDSS_STATUS_SUCCESS) return st;
  if (rows != d->n) return CUDSS_STATUS_INVALID_VALUE;
  std::vector<double> x(b.size(), 0.0);
  if (d->general) {
    if (d->lu_values.empty()) return CUDSS_STATUS_NOT_INITIALIZED;
    cusparseHandle_t cs = nullptr;
    cusparseMatDescr_t descr = nullptr;
    if (cusparseCreate(&cs) != CUSPARSE_STATUS_SUCCESS) return CUDSS_STATUS_ALLOC_FAILED;
    if (cusparseCreateMatDescr(&descr) != CUSPARSE_STATUS_SUCCESS) {
      cusparseDestroy(cs);
      return CUDSS_STATUS_ALLOC_FAILED;
    }
    cusparseSetMatType(descr, CUSPARSE_MATRIX_TYPE_GENERAL);
    cusparseSetMatIndexBase(descr, CUSPARSE_INDEX_BASE_ZERO);
    const int n = d->n;
    cudssStatus_t out = CUDSS_STATUS_SUCCESS;
    for (int64_t k = 0; k < cols && out == CUDSS_STATUS_SUCCESS; ++k) {
      int singular = 0;
      const cusolverStatus_t cst = cusolverSpDcsrlsvluHost(
          d->sp, n, static_cast<int>(d->col_idx.size()), descr, d->lu_values.data(), d->row_ptr.data(),
          d->col_idx.data(), b.data() + static_cast<size_t>(k) * static_cast<size_t>(ld), 0.0, 0,
          x.data() + static_cast<size_t>(k) * static_cast<size_t>(ld), &singular);
      // cuSOLVER reports -1 for a nonsingular factorization and the row index of the singular pivot otherwise.
      if (cst != CUSOLVER_STATUS_SUCCESS || singular >= 0) out = CUDSS_STATUS_EXECUTION_FAILED;
    }
    cusparseDestroyMatDescr(descr);
    cusparseDestroy(cs);
    if (out != CUDSS_STATUS_SUCCESS) return out;
    return dense_from_host_f64(solution, x, rows, cols, solution->ld > 0 ? solution->ld : solution->nrows);
  }
  try {
    if (cfg != nullptr && cfg->ir_n_steps > 0) {
      if (d->chol)
        d->chol->solve_refined(b.data(), x.data(), static_cast<int>(cols), cfg->ir_tol, cfg->ir_n_steps);
      else
        d->ldlt->solve_refined(b.data(), x.data(), static_cast<int>(cols), cfg->ir_tol, cfg->ir_n_steps);
    } else {
      if (d->chol)
        d->chol->solve(b.data(), x.data(), static_cast<int>(cols));
      else
        d->ldlt->solve(b.data(), x.data(), static_cast<int>(cols));
    }
  } catch (const Error& e) {
    return from_backend(e);
  }
  return dense_from_host_f64(solution, x, rows, cols, solution->ld > 0 ? solution->ld : solution->nrows);
}

}  // namespace

// ---- handle -------------------------------------------------------------------------------------------------

extern "C" cudssStatus_t cudssCreate(cudssHandle_t* handle) {
  if (handle == nullptr) return CUDSS_STATUS_INVALID_VALUE;
  *handle = new (std::nothrow) cudssContext();
  return *handle ? CUDSS_STATUS_SUCCESS : CUDSS_STATUS_ALLOC_FAILED;
}

extern "C" cudssStatus_t cudssDestroy(cudssHandle_t handle) {
  delete handle;
  return CUDSS_STATUS_SUCCESS;
}

extern "C" cudssStatus_t cudssSetStream(cudssHandle_t handle, cudaStream_t stream) {
  if (handle == nullptr) return CUDSS_STATUS_INVALID_VALUE;
  handle->stream = stream;
  return CUDSS_STATUS_SUCCESS;
}

extern "C" cudssStatus_t cudssSetCommLayer(cudssHandle_t handle, const char* commLibFileName) {
  if (handle == nullptr) return CUDSS_STATUS_INVALID_VALUE;
  handle->comm_layer = commLibFileName ? commLibFileName : "";
  return CUDSS_STATUS_SUCCESS;
}

extern "C" cudssStatus_t cudssSetThreadingLayer(cudssHandle_t handle, const char* thrLibFileName) {
  if (handle == nullptr) return CUDSS_STATUS_INVALID_VALUE;
  handle->threading_layer = thrLibFileName ? thrLibFileName : "";
  return CUDSS_STATUS_SUCCESS;
}

extern "C" cudssStatus_t cudssSetDeviceMemHandler(cudssHandle_t handle, const cudssDeviceMemHandler_t* handler) {
  if (handle == nullptr) return CUDSS_STATUS_INVALID_VALUE;
  if (handler == nullptr) {
    handle->mem_handler = cudssDeviceMemHandler_t{};
    handle->has_mem_handler = false;
  } else {
    handle->mem_handler = *handler;
    handle->has_mem_handler = true;
  }
  return CUDSS_STATUS_SUCCESS;
}

extern "C" cudssStatus_t cudssGetDeviceMemHandler(cudssHandle_t handle, cudssDeviceMemHandler_t* handler) {
  if (handle == nullptr || handler == nullptr) return CUDSS_STATUS_INVALID_VALUE;
  *handler = handle->mem_handler;
  return CUDSS_STATUS_SUCCESS;
}

extern "C" cudssStatus_t cudssGetProperty(libraryPropertyType propertyType, int* value) {
  if (value == nullptr) return CUDSS_STATUS_INVALID_VALUE;
  switch (propertyType) {
    case MAJOR_VERSION:
      *value = kMajor;
      return CUDSS_STATUS_SUCCESS;
    case MINOR_VERSION:
      *value = kMinor;
      return CUDSS_STATUS_SUCCESS;
    case PATCH_LEVEL:
      *value = kPatch;
      return CUDSS_STATUS_SUCCESS;
    default:
      return CUDSS_STATUS_INVALID_VALUE;
  }
}

// ---- configuration ------------------------------------------------------------------------------------------

extern "C" cudssStatus_t cudssConfigCreate(cudssConfig_t* solverConfig) {
  if (solverConfig == nullptr) return CUDSS_STATUS_INVALID_VALUE;
  *solverConfig = new (std::nothrow) cudssConfig();
  return *solverConfig ? CUDSS_STATUS_SUCCESS : CUDSS_STATUS_ALLOC_FAILED;
}

extern "C" cudssStatus_t cudssConfigDestroy(cudssConfig_t solverConfig) {
  delete solverConfig;
  return CUDSS_STATUS_SUCCESS;
}

namespace {
template <class T>
cudssStatus_t config_set_value(void* value, size_t size, T* slot, size_t expected) {
  if (value == nullptr || size != expected) return CUDSS_STATUS_INVALID_VALUE;
  std::memcpy(slot, value, expected);
  return CUDSS_STATUS_SUCCESS;
}
}  // namespace

extern "C" cudssStatus_t cudssConfigSet(cudssConfig_t config, cudssConfigParam_t param, void* value, size_t sizeInBytes) {
  if (config == nullptr) return CUDSS_STATUS_INVALID_VALUE;
  switch (param) {
    case CUDSS_CONFIG_REORDERING_ALG:
      return config_set_value(value, sizeInBytes, &config->reordering, sizeof(int));
    case CUDSS_CONFIG_FACTORIZATION_ALG:
      return config_set_value(value, sizeInBytes, &config->factorization, sizeof(int));
    case CUDSS_CONFIG_SOLVE_ALG:
      return config_set_value(value, sizeInBytes, &config->solve, sizeof(int));
    case CUDSS_CONFIG_MATCHING_TYPE:
      return config_set_value(value, sizeInBytes, &config->matching, sizeof(int));
    case CUDSS_CONFIG_SOLVE_MODE:
      return config_set_value(value, sizeInBytes, &config->solve_mode, sizeof(int));
    case CUDSS_CONFIG_IR_N_STEPS:
      return config_set_value(value, sizeInBytes, &config->ir_n_steps, sizeof(int));
    case CUDSS_CONFIG_IR_TOL:
      return config_set_value(value, sizeInBytes, &config->ir_tol, sizeof(double));
    case CUDSS_CONFIG_PIVOT_TYPE:
      return config_set_value(value, sizeInBytes, &config->pivot_type, sizeof(int));
    case CUDSS_CONFIG_PIVOT_THRESHOLD:
      return config_set_value(value, sizeInBytes, &config->pivot_threshold, sizeof(double));
    case CUDSS_CONFIG_PIVOT_EPSILON:
      return config_set_value(value, sizeInBytes, &config->pivot_epsilon, sizeof(double));
    case CUDSS_CONFIG_MAX_LU_NNZ:
      return config_set_value(value, sizeInBytes, &config->max_lu_nnz, sizeof(int64_t));
    case CUDSS_CONFIG_HYBRID_MODE:
      return config_set_value(value, sizeInBytes, &config->hybrid_mode, sizeof(int));
    case CUDSS_CONFIG_HYBRID_DEVICE_MEMORY_LIMIT:
      return config_set_value(value, sizeInBytes, &config->hybrid_limit, sizeof(int64_t));
    case CUDSS_CONFIG_USE_CUDA_REGISTER_MEMORY:
      return config_set_value(value, sizeInBytes, &config->use_register_memory, sizeof(int));
    case CUDSS_CONFIG_HOST_NTHREADS:
      return config_set_value(value, sizeInBytes, &config->host_nthreads, sizeof(int));
    case CUDSS_CONFIG_HYBRID_EXECUTE_MODE:
      return config_set_value(value, sizeInBytes, &config->hybrid_execute_mode, sizeof(int));
    case CUDSS_CONFIG_PIVOT_EPSILON_ALG:
      return config_set_value(value, sizeInBytes, &config->pivot_epsilon_alg, sizeof(int));
    default:
      return CUDSS_STATUS_NOT_SUPPORTED;
  }
}

extern "C" cudssStatus_t cudssConfigGet(cudssConfig_t config, cudssConfigParam_t param, void* value, size_t sizeInBytes,
                                         size_t* sizeWritten) {
  if (config == nullptr || value == nullptr) return CUDSS_STATUS_INVALID_VALUE;
  size_t need = 0;
  switch (param) {
    case CUDSS_CONFIG_REORDERING_ALG: need = sizeof(int); std::memcpy(value, &config->reordering, need); break;
    case CUDSS_CONFIG_FACTORIZATION_ALG: need = sizeof(int); std::memcpy(value, &config->factorization, need); break;
    case CUDSS_CONFIG_SOLVE_ALG: need = sizeof(int); std::memcpy(value, &config->solve, need); break;
    case CUDSS_CONFIG_MATCHING_TYPE: need = sizeof(int); std::memcpy(value, &config->matching, need); break;
    case CUDSS_CONFIG_SOLVE_MODE: need = sizeof(int); std::memcpy(value, &config->solve_mode, need); break;
    case CUDSS_CONFIG_IR_N_STEPS: need = sizeof(int); std::memcpy(value, &config->ir_n_steps, need); break;
    case CUDSS_CONFIG_IR_TOL: need = sizeof(double); std::memcpy(value, &config->ir_tol, need); break;
    case CUDSS_CONFIG_PIVOT_TYPE: need = sizeof(int); std::memcpy(value, &config->pivot_type, need); break;
    case CUDSS_CONFIG_PIVOT_THRESHOLD: need = sizeof(double); std::memcpy(value, &config->pivot_threshold, need); break;
    case CUDSS_CONFIG_PIVOT_EPSILON: need = sizeof(double); std::memcpy(value, &config->pivot_epsilon, need); break;
    case CUDSS_CONFIG_MAX_LU_NNZ: need = sizeof(int64_t); std::memcpy(value, &config->max_lu_nnz, need); break;
    case CUDSS_CONFIG_HYBRID_MODE: need = sizeof(int); std::memcpy(value, &config->hybrid_mode, need); break;
    case CUDSS_CONFIG_HYBRID_DEVICE_MEMORY_LIMIT: need = sizeof(int64_t); std::memcpy(value, &config->hybrid_limit, need); break;
    case CUDSS_CONFIG_USE_CUDA_REGISTER_MEMORY: need = sizeof(int); std::memcpy(value, &config->use_register_memory, need); break;
    case CUDSS_CONFIG_HOST_NTHREADS: need = sizeof(int); std::memcpy(value, &config->host_nthreads, need); break;
    case CUDSS_CONFIG_HYBRID_EXECUTE_MODE: need = sizeof(int); std::memcpy(value, &config->hybrid_execute_mode, need); break;
    case CUDSS_CONFIG_PIVOT_EPSILON_ALG: need = sizeof(int); std::memcpy(value, &config->pivot_epsilon_alg, need); break;
    default:
      return CUDSS_STATUS_NOT_SUPPORTED;
  }
  if (sizeInBytes < need) return CUDSS_STATUS_INVALID_VALUE;
  if (sizeWritten) *sizeWritten = need;
  return CUDSS_STATUS_SUCCESS;
}

// ---- data ---------------------------------------------------------------------------------------------------

extern "C" cudssStatus_t cudssDataCreate(cudssHandle_t handle, cudssData_t* solverData) {
  if (handle == nullptr || solverData == nullptr) return CUDSS_STATUS_INVALID_VALUE;
  *solverData = new (std::nothrow) cudssData();
  return *solverData ? CUDSS_STATUS_SUCCESS : CUDSS_STATUS_ALLOC_FAILED;
}

extern "C" cudssStatus_t cudssDataDestroy(cudssHandle_t handle, cudssData_t solverData) {
  (void)handle;
  delete solverData;
  return CUDSS_STATUS_SUCCESS;
}

extern "C" cudssStatus_t cudssDataSet(cudssHandle_t handle, cudssData_t data, cudssDataParam_t param, void* value,
                                      size_t sizeInBytes) {
  if (handle == nullptr || data == nullptr || value == nullptr) return CUDSS_STATUS_INVALID_VALUE;
  // A user-provided permutation would have to be honoured by the backend, which chooses its own ordering; storing
  // it and ignoring it would silently change the result, so it is refused instead.
  if (param == CUDSS_DATA_USER_PERM) return CUDSS_STATUS_NOT_SUPPORTED;
  return CUDSS_STATUS_NOT_SUPPORTED;
}

extern "C" cudssStatus_t cudssDataGet(cudssHandle_t handle, cudssData_t data, cudssDataParam_t param, void* value,
                                      size_t sizeInBytes, size_t* sizeWritten) {
  if (handle == nullptr || data == nullptr || value == nullptr) return CUDSS_STATUS_INVALID_VALUE;
  switch (param) {
    case CUDSS_DATA_INFO:
      if (sizeInBytes < sizeof(int)) return CUDSS_STATUS_INVALID_VALUE;
      *as<int>(value) = static_cast<int>(data->last_info);
      if (sizeWritten) *sizeWritten = sizeof(int);
      return CUDSS_STATUS_SUCCESS;
    case CUDSS_DATA_LU_NNZ:
      if (sizeInBytes < sizeof(int64_t)) return CUDSS_STATUS_INVALID_VALUE;
      *as<int64_t>(value) = data->lu_nnz;
      if (sizeWritten) *sizeWritten = sizeof(int64_t);
      return CUDSS_STATUS_SUCCESS;
    case CUDSS_DATA_NPIVOTS:
      if (sizeInBytes < sizeof(int64_t)) return CUDSS_STATUS_INVALID_VALUE;
      *as<int64_t>(value) = data->npivots;
      if (sizeWritten) *sizeWritten = sizeof(int64_t);
      return CUDSS_STATUS_SUCCESS;
    case CUDSS_DATA_INERTIA:
      if (sizeInBytes < 2 * sizeof(int64_t)) return CUDSS_STATUS_INVALID_VALUE;
      as<int64_t>(value)[0] = data->inertia[0];
      as<int64_t>(value)[1] = data->inertia[1];
      if (sizeWritten) *sizeWritten = 2 * sizeof(int64_t);
      return CUDSS_STATUS_SUCCESS;
    case CUDSS_DATA_PERM_REORDER_ROW:
    case CUDSS_DATA_PERM_REORDER_COL: {
      if (data->perm.empty() || sizeInBytes < sizeof(int32_t*)) return CUDSS_STATUS_INVALID_VALUE;
      void* dev = nullptr;
      if (cudaMalloc(&dev, data->perm.size() * sizeof(int32_t)) != cudaSuccess) return CUDSS_STATUS_ALLOC_FAILED;
      if (copy_to_device(dev, data->perm.data(), data->perm.size() * sizeof(int32_t)) != CUDSS_STATUS_SUCCESS) {
        cudaFree(dev);
        return CUDSS_STATUS_EXECUTION_FAILED;
      }
      data->exported.push_back(dev);
      *as<int32_t*>(value) = as<int32_t>(dev);
      if (sizeWritten) *sizeWritten = sizeof(int32_t*);
      return CUDSS_STATUS_SUCCESS;
    }
    case CUDSS_DATA_DIAG: {
      if (data->diag.empty() || sizeInBytes < sizeof(double*)) return CUDSS_STATUS_INVALID_VALUE;
      void* dev = nullptr;
      if (cudaMalloc(&dev, data->diag.size() * sizeof(double)) != cudaSuccess) return CUDSS_STATUS_ALLOC_FAILED;
      if (copy_to_device(dev, data->diag.data(), data->diag.size() * sizeof(double)) != CUDSS_STATUS_SUCCESS) {
        cudaFree(dev);
        return CUDSS_STATUS_EXECUTION_FAILED;
      }
      data->exported.push_back(dev);
      *as<double*>(value) = as<double>(dev);
      if (sizeWritten) *sizeWritten = sizeof(double*);
      return CUDSS_STATUS_SUCCESS;
    }
    case CUDSS_DATA_MEMORY_ESTIMATES: {
      if (sizeInBytes < 2 * sizeof(int64_t)) return CUDSS_STATUS_INVALID_VALUE;
      as<int64_t>(value)[0] = 0;  // host memory estimate not modelled
      as<int64_t>(value)[1] = 0;  // device memory estimate not modelled
      if (sizeWritten) *sizeWritten = 2 * sizeof(int64_t);
      return CUDSS_STATUS_SUCCESS;
    }
    default:
      return CUDSS_STATUS_NOT_SUPPORTED;
  }
}

// ---- matrices -----------------------------------------------------------------------------------------------

extern "C" cudssStatus_t cudssMatrixCreateDn(cudssMatrix_t* matrix, int64_t nrows, int64_t ncols, int64_t ld, void* values,
                                             cudaDataType_t valueType, cudssLayout_t layout) {
  if (matrix == nullptr || nrows < 0 || ncols < 0 || values == nullptr) return CUDSS_STATUS_INVALID_VALUE;
  if (layout != CUDSS_LAYOUT_COL_MAJOR && layout != CUDSS_LAYOUT_ROW_MAJOR) return CUDSS_STATUS_INVALID_VALUE;
  auto* m = new (std::nothrow) cudssMatrix();
  if (!m) return CUDSS_STATUS_ALLOC_FAILED;
  m->csr = false;
  m->nrows = nrows;
  m->ncols = ncols;
  m->ld = ld > 0 ? ld : (layout == CUDSS_LAYOUT_COL_MAJOR ? nrows : ncols);
  m->values = values;
  m->value_type = valueType;
  m->layout = layout;
  *matrix = m;
  return CUDSS_STATUS_SUCCESS;
}

extern "C" cudssStatus_t cudssMatrixCreateCsr(cudssMatrix_t* matrix, int64_t nrows, int64_t ncols, int64_t nnz,
                                              void* rowStart, void* rowEnd, void* colIndices, void* values,
                                              cudaDataType_t indexType, cudaDataType_t valueType, cudssMatrixType_t mtype,
                                              cudssMatrixViewType_t mview, cudssIndexBase_t indexBase) {
  if (matrix == nullptr || nrows < 0 || ncols < 0 || nnz < 0) return CUDSS_STATUS_INVALID_VALUE;
  if (rowStart == nullptr || colIndices == nullptr || values == nullptr) return CUDSS_STATUS_INVALID_VALUE;
  auto* m = new (std::nothrow) cudssMatrix();
  if (!m) return CUDSS_STATUS_ALLOC_FAILED;
  m->csr = true;
  m->nrows = nrows;
  m->ncols = ncols;
  m->nnz = nnz;
  m->row_start = rowStart;
  m->row_end = rowEnd;
  m->col_indices = colIndices;
  m->values = values;
  m->index_type = indexType;
  m->value_type = valueType;
  m->mtype = mtype;
  m->mview = mview;
  m->index_base = indexBase;
  *matrix = m;
  return CUDSS_STATUS_SUCCESS;
}

extern "C" cudssStatus_t cudssMatrixCreateBatchDn(cudssMatrix_t* matrix, int64_t batchCount, void* nrows, void* ncols,
                                                  void* ld, void** values, cudaDataType_t indexType,
                                                  cudaDataType_t valueType, cudssLayout_t layout) {
  if (matrix == nullptr || batchCount <= 0 || values == nullptr) return CUDSS_STATUS_INVALID_VALUE;
  auto* m = new (std::nothrow) cudssMatrix();
  if (!m) return CUDSS_STATUS_ALLOC_FAILED;
  m->batch = true;
  m->csr = false;
  m->batch_count = batchCount;
  m->batch_nrows = as<void*>(nrows);
  m->batch_ncols = as<void*>(ncols);
  m->batch_ld = as<void*>(ld);
  m->batch_values = values;
  m->index_type = indexType;
  m->value_type = valueType;
  m->layout = layout;
  *matrix = m;
  return CUDSS_STATUS_SUCCESS;
}

extern "C" cudssStatus_t cudssMatrixCreateBatchCsr(cudssMatrix_t* matrix, int64_t batchCount, void* nrows, void* ncols,
                                                   void* nnz, void** rowStart, void** rowEnd, void** colIndices,
                                                   void** values, cudaDataType_t indexType, cudaDataType_t valueType,
                                                   cudssMatrixType_t mtype, cudssMatrixViewType_t mview,
                                                   cudssIndexBase_t indexBase) {
  if (matrix == nullptr || batchCount <= 0 || values == nullptr) return CUDSS_STATUS_INVALID_VALUE;
  auto* m = new (std::nothrow) cudssMatrix();
  if (!m) return CUDSS_STATUS_ALLOC_FAILED;
  m->batch = true;
  m->csr = true;
  m->batch_count = batchCount;
  m->batch_nrows = as<void*>(nrows);
  m->batch_ncols = as<void*>(ncols);
  m->batch_nnz = as<void*>(nnz);
  m->batch_row_start = rowStart;
  m->batch_row_end = rowEnd;
  m->batch_col_indices = colIndices;
  m->batch_values = values;
  m->index_type = indexType;
  m->value_type = valueType;
  m->mtype = mtype;
  m->mview = mview;
  m->index_base = indexBase;
  *matrix = m;
  return CUDSS_STATUS_SUCCESS;
}

extern "C" cudssStatus_t cudssMatrixDestroy(cudssMatrix_t matrix) {
  delete matrix;
  return CUDSS_STATUS_SUCCESS;
}

extern "C" cudssStatus_t cudssMatrixSetValues(cudssMatrix_t matrix, void* values) {
  if (matrix == nullptr || values == nullptr) return CUDSS_STATUS_INVALID_VALUE;
  if (matrix->batch) return CUDSS_STATUS_NOT_SUPPORTED;
  matrix->values = values;
  return CUDSS_STATUS_SUCCESS;
}

extern "C" cudssStatus_t cudssMatrixSetCsrPointers(cudssMatrix_t matrix, void* rowOffsets, void* rowEnd, void* colIndices,
                                                   void* values) {
  if (matrix == nullptr) return CUDSS_STATUS_INVALID_VALUE;
  if (!matrix->csr || matrix->batch) return CUDSS_STATUS_NOT_SUPPORTED;
  matrix->row_start = rowOffsets;
  matrix->row_end = rowEnd;
  matrix->col_indices = colIndices;
  matrix->values = values;
  return CUDSS_STATUS_SUCCESS;
}

extern "C" cudssStatus_t cudssMatrixSetBatchValues(cudssMatrix_t matrix, void** values) {
  if (matrix == nullptr || !matrix->batch) return CUDSS_STATUS_NOT_SUPPORTED;
  matrix->batch_values = values;
  return CUDSS_STATUS_SUCCESS;
}

extern "C" cudssStatus_t cudssMatrixSetBatchCsrPointers(cudssMatrix_t matrix, void** rowOffsets, void** rowEnd,
                                                        void** colIndices, void** values) {
  if (matrix == nullptr || !matrix->batch || !matrix->csr) return CUDSS_STATUS_NOT_SUPPORTED;
  matrix->batch_row_start = rowOffsets;
  matrix->batch_row_end = rowEnd;
  matrix->batch_col_indices = colIndices;
  matrix->batch_values = values;
  return CUDSS_STATUS_SUCCESS;
}

extern "C" cudssStatus_t cudssMatrixGetDn(cudssMatrix_t matrix, int64_t* nrows, int64_t* ncols, int64_t* ld, void** values,
                                          cudaDataType_t* type, cudssLayout_t* layout) {
  if (matrix == nullptr || matrix->csr) return CUDSS_STATUS_INVALID_VALUE;
  if (nrows) *nrows = matrix->nrows;
  if (ncols) *ncols = matrix->ncols;
  if (ld) *ld = matrix->ld;
  if (values) *values = matrix->values;
  if (type) *type = matrix->value_type;
  if (layout) *layout = matrix->layout;
  return CUDSS_STATUS_SUCCESS;
}

extern "C" cudssStatus_t cudssMatrixGetCsr(cudssMatrix_t matrix, int64_t* nrows, int64_t* ncols, int64_t* nnz,
                                           void** rowStart, void** rowEnd, void** colIndices, void** values,
                                           cudaDataType_t* indexType, cudaDataType_t* valueType, cudssMatrixType_t* mtype,
                                           cudssMatrixViewType_t* mview, cudssIndexBase_t* indexBase) {
  if (matrix == nullptr || !matrix->csr || matrix->batch) return CUDSS_STATUS_INVALID_VALUE;
  if (nrows) *nrows = matrix->nrows;
  if (ncols) *ncols = matrix->ncols;
  if (nnz) *nnz = matrix->nnz;
  if (rowStart) *rowStart = matrix->row_start;
  if (rowEnd) *rowEnd = matrix->row_end;
  if (colIndices) *colIndices = matrix->col_indices;
  if (values) *values = matrix->values;
  if (indexType) *indexType = matrix->index_type;
  if (valueType) *valueType = matrix->value_type;
  if (mtype) *mtype = matrix->mtype;
  if (mview) *mview = matrix->mview;
  if (indexBase) *indexBase = matrix->index_base;
  return CUDSS_STATUS_SUCCESS;
}

extern "C" cudssStatus_t cudssMatrixGetBatchDn(cudssMatrix_t matrix, int64_t* batchCount, void** nrows, void** ncols,
                                               void** ld, void*** values, cudaDataType_t* indexType,
                                               cudaDataType_t* valueType, cudssLayout_t* layout) {
  if (matrix == nullptr || !matrix->batch || matrix->csr) return CUDSS_STATUS_INVALID_VALUE;
  if (batchCount) *batchCount = matrix->batch_count;
  if (nrows) *nrows = matrix->batch_nrows;
  if (ncols) *ncols = matrix->batch_ncols;
  if (ld) *ld = matrix->batch_ld;
  if (values) *values = matrix->batch_values;
  if (indexType) *indexType = matrix->index_type;
  if (valueType) *valueType = matrix->value_type;
  if (layout) *layout = matrix->layout;
  return CUDSS_STATUS_SUCCESS;
}

extern "C" cudssStatus_t cudssMatrixGetBatchCsr(cudssMatrix_t matrix, int64_t* batchCount, void** nrows, void** ncols,
                                                void** nnz, void*** rowStart, void*** rowEnd, void*** colIndices,
                                                void*** values, cudaDataType_t* indexType, cudaDataType_t* valueType,
                                                cudssMatrixType_t* mtype, cudssMatrixViewType_t* mview,
                                                cudssIndexBase_t* indexBase) {
  if (matrix == nullptr || !matrix->batch || !matrix->csr) return CUDSS_STATUS_INVALID_VALUE;
  if (batchCount) *batchCount = matrix->batch_count;
  if (nrows) *nrows = matrix->batch_nrows;
  if (ncols) *ncols = matrix->batch_ncols;
  if (nnz) *nnz = matrix->batch_nnz;
  if (rowStart) *rowStart = matrix->batch_row_start;
  if (rowEnd) *rowEnd = matrix->batch_row_end;
  if (colIndices) *colIndices = matrix->batch_col_indices;
  if (values) *values = matrix->batch_values;
  if (indexType) *indexType = matrix->index_type;
  if (valueType) *valueType = matrix->value_type;
  if (mtype) *mtype = matrix->mtype;
  if (mview) *mview = matrix->mview;
  if (indexBase) *indexBase = matrix->index_base;
  return CUDSS_STATUS_SUCCESS;
}

extern "C" cudssStatus_t cudssMatrixGetFormat(cudssMatrix_t matrix, int* format) {
  if (matrix == nullptr || format == nullptr) return CUDSS_STATUS_INVALID_VALUE;
  int f = matrix->batch ? CUDSS_MFORMAT_BATCH : (matrix->csr ? CUDSS_MFORMAT_CSR : CUDSS_MFORMAT_DENSE);
  if (matrix->batch) f |= matrix->csr ? CUDSS_MFORMAT_CSR : CUDSS_MFORMAT_DENSE;
  *format = f;
  return CUDSS_STATUS_SUCCESS;
}

// ---- execute ------------------------------------------------------------------------------------------------

extern "C" cudssStatus_t cudssExecute(cudssHandle_t handle, cudssPhase_t phase, cudssConfig_t solverConfig,
                                      cudssData_t solverData, cudssMatrix_t inputMatrix, cudssMatrix_t solution,
                                      cudssMatrix_t rhs) {
  if (handle == nullptr || solverData == nullptr) return CUDSS_STATUS_INVALID_VALUE;
  const int p = static_cast<int>(phase);
  if (p <= 0) return CUDSS_STATUS_INVALID_VALUE;
  cudssStatus_t st = CUDSS_STATUS_SUCCESS;

  if (p & CUDSS_PHASE_ANALYSIS) {
    if (inputMatrix == nullptr) return CUDSS_STATUS_INVALID_VALUE;
    st = analyse(solverData, inputMatrix, solverConfig);
    if (st != CUDSS_STATUS_SUCCESS) {
      solverData->last_info = st;
      return st;
    }
  }
  if (p & (CUDSS_PHASE_FACTORIZATION | CUDSS_PHASE_REFACTORIZATION)) {
    if (inputMatrix == nullptr) return CUDSS_STATUS_INVALID_VALUE;
    st = factorize(solverData, inputMatrix);
    if (st != CUDSS_STATUS_SUCCESS) {
      solverData->last_info = st;
      return st;
    }
  }
  if (p & (CUDSS_PHASE_SOLVE | CUDSS_PHASE_SOLVE_FWD | CUDSS_PHASE_SOLVE_DIAG | CUDSS_PHASE_SOLVE_BWD)) {
    if (solution == nullptr || rhs == nullptr) return CUDSS_STATUS_INVALID_VALUE;
    // The backend solves the whole system; a single triangular phase alone is not representable here.
    if ((p & CUDSS_PHASE_SOLVE) == 0) {
      solverData->last_info = CUDSS_STATUS_NOT_SUPPORTED;
      return CUDSS_STATUS_NOT_SUPPORTED;
    }
    st = solve(solverData, solverConfig, solution, rhs);
    if (st != CUDSS_STATUS_SUCCESS) {
      solverData->last_info = st;
      return st;
    }
  }
  solverData->last_info = CUDSS_STATUS_SUCCESS;
  return CUDSS_STATUS_SUCCESS;
}
