// t_cusparse.cu - CUDX-11: cuSPARSE 12.1: generic-API CSR SpMV and SpMM on a 100000x100000 tridiagonal matrix, compared with the CPU.
// Build: nvcc -arch=sm_72 -O2 t_cusparse.cu -o t_cusparse -lcusparse
#include "cudx.h"
#include <cusparse.h>
#include <cmath>
#include <vector>

#define CS(x) do { cusparseStatus_t r_ = (x); if (r_ != CUSPARSE_STATUS_SUCCESS) CUDX_FAIL("%s -> cusparseStatus %d (%s) at line %d", #x, (int)r_, cusparseGetErrorString(r_), __LINE__); } while (0)

int main() {
  cudx_init("cusparse");
  int ver = 0;
  cusparseHandle_t h;
  CS(cusparseCreate(&h));
  cusparseGetVersion(h, &ver);
  cudx_info("cusparse_version=%d", ver);
  const int n = 100000;
  std::vector<int> rp(n + 1), ci;
  std::vector<float> va, x(n), y(n, 0.f);
  for (int i = 0; i < n; i++) {
    rp[i] = (int)ci.size();
    if (i > 0) { ci.push_back(i - 1); va.push_back(-1.f); }
    ci.push_back(i); va.push_back(2.f + (i % 3) * 0.5f);
    if (i + 1 < n) { ci.push_back(i + 1); va.push_back(-1.f); }
    x[i] = 1.f + (i % 17) * 0.1f;
  }
  rp[n] = (int)ci.size();
  const int nnz = (int)ci.size();
  int *drp, *dci; float *dva, *dx, *dy;
  CK(cudaMalloc(&drp, (n + 1) * sizeof(int))); CK(cudaMalloc(&dci, nnz * sizeof(int))); CK(cudaMalloc(&dva, nnz * sizeof(float)));
  CK(cudaMalloc(&dx, n * sizeof(float))); CK(cudaMalloc(&dy, n * sizeof(float)));
  CK(cudaMemcpy(drp, rp.data(), (n + 1) * sizeof(int), cudaMemcpyHostToDevice));
  CK(cudaMemcpy(dci, ci.data(), nnz * sizeof(int), cudaMemcpyHostToDevice));
  CK(cudaMemcpy(dva, va.data(), nnz * sizeof(float), cudaMemcpyHostToDevice));
  CK(cudaMemcpy(dx, x.data(), n * sizeof(float), cudaMemcpyHostToDevice));
  CK(cudaMemset(dy, 0, n * sizeof(float)));
  cusparseSpMatDescr_t A; cusparseDnVecDescr_t vx, vy;
  CS(cusparseCreateCsr(&A, n, n, nnz, drp, dci, dva, CUSPARSE_INDEX_32I, CUSPARSE_INDEX_32I, CUSPARSE_INDEX_BASE_ZERO, CUDA_R_32F));
  CS(cusparseCreateDnVec(&vx, n, dx, CUDA_R_32F));
  CS(cusparseCreateDnVec(&vy, n, dy, CUDA_R_32F));
  float one = 1.f, zero = 0.f;
  size_t bsz = 0; void* buf = nullptr;
  CS(cusparseSpMV_bufferSize(h, CUSPARSE_OPERATION_NON_TRANSPOSE, &one, A, vx, &zero, vy, CUDA_R_32F, CUSPARSE_SPMV_ALG_DEFAULT, &bsz));
  CK(cudaMalloc(&buf, bsz ? bsz : 1));
  CS(cusparseSpMV(h, CUSPARSE_OPERATION_NON_TRANSPOSE, &one, A, vx, &zero, vy, CUDA_R_32F, CUSPARSE_SPMV_ALG_DEFAULT, buf));
  CK(cudaMemcpy(y.data(), dy, n * sizeof(float), cudaMemcpyDeviceToHost));
  double md = 0;
  for (int i = 0; i < n; i++) {
    double r = 0;
    for (int k = rp[i]; k < rp[i + 1]; k++) r += (double)va[k] * x[ci[k]];
    md = fmax(md, fabs(r - y[i]));
  }
  cudx_info("spmv_csr n=%d nnz=%d max_abs_diff=%g", n, nnz, md);
  if (!(md < 1e-4)) CUDX_FAIL("cuSPARSE CSR SpMV max_abs_diff=%g", md);

  // SpMM: A (CSR) * dense B (n x 4, column-major)
  const int nc = 4;
  std::vector<float> Bm(n * nc), Cm(n * nc);
  for (int j = 0; j < nc; j++) for (int i = 0; i < n; i++) Bm[i + (size_t)j * n] = x[i] * (j + 1);
  float *dB, *dC;
  CK(cudaMalloc(&dB, n * nc * sizeof(float))); CK(cudaMalloc(&dC, n * nc * sizeof(float)));
  CK(cudaMemcpy(dB, Bm.data(), n * nc * sizeof(float), cudaMemcpyHostToDevice));
  cusparseDnMatDescr_t mB, mC;
  CS(cusparseCreateDnMat(&mB, n, nc, n, dB, CUDA_R_32F, CUSPARSE_ORDER_COL));
  CS(cusparseCreateDnMat(&mC, n, nc, n, dC, CUDA_R_32F, CUSPARSE_ORDER_COL));
  size_t bsz2 = 0; void* buf2 = nullptr;
  CS(cusparseSpMM_bufferSize(h, CUSPARSE_OPERATION_NON_TRANSPOSE, CUSPARSE_OPERATION_NON_TRANSPOSE, &one, A, mB, &zero, mC, CUDA_R_32F, CUSPARSE_SPMM_ALG_DEFAULT, &bsz2));
  CK(cudaMalloc(&buf2, bsz2 ? bsz2 : 1));
  CS(cusparseSpMM(h, CUSPARSE_OPERATION_NON_TRANSPOSE, CUSPARSE_OPERATION_NON_TRANSPOSE, &one, A, mB, &zero, mC, CUDA_R_32F, CUSPARSE_SPMM_ALG_DEFAULT, buf2));
  CK(cudaMemcpy(Cm.data(), dC, n * nc * sizeof(float), cudaMemcpyDeviceToHost));
  double md2 = 0;
  for (int j = 0; j < nc; j++) for (int i = 0; i < n; i += 11) md2 = fmax(md2, fabs((double)y[i] * (j + 1) - Cm[i + (size_t)j * n]));
  cudx_info("spmm_csr_x4 max_abs_diff=%g", md2);
  if (!(md2 < 1e-3)) CUDX_FAIL("cuSPARSE CSR SpMM max_abs_diff=%g", md2);
  CS(cusparseDestroyDnMat(mB)); CS(cusparseDestroyDnMat(mC)); CS(cusparseDestroySpMat(A)); CS(cusparseDestroyDnVec(vx)); CS(cusparseDestroyDnVec(vy)); CS(cusparseDestroy(h));
  cudaFree(drp); cudaFree(dci); cudaFree(dva); cudaFree(dx); cudaFree(dy); cudaFree(buf); cudaFree(dB); cudaFree(dC); cudaFree(buf2);
  cudx_result("PASS", "cuSPARSE %d: CSR SpMV (n=%d nnz=%d) max_abs_diff=%g and SpMM x4 %g vs CPU", ver, n, nnz, md, md2);
  return 0;
}
