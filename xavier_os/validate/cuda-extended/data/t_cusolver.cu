// t_cusolver.cu - CUDX-12: cuSOLVER dense 11.5: LU solve (Sgetrf/Sgetrs, n=512), Cholesky solve (Dpotrf/Dpotrs, n=256), SVD (Sgesvd, 128x128).
// Purpose: residual / known-singular-value checks, so a library that runs but returns garbage is a FAIL.
// Build: nvcc -arch=sm_72 -O2 t_cusolver.cu -o t_cusolver -lcusolver -lcublas
#include "cudx.h"
#include <cusolverDn.h>
#include <cmath>
#include <vector>

#define CSV(x) do { cusolverStatus_t r_ = (x); if (r_ != CUSOLVER_STATUS_SUCCESS) CUDX_FAIL("%s -> cusolverStatus %d at line %d", #x, (int)r_, __LINE__); } while (0)

int main() {
  cudx_init("cusolver");
  cusolverDnHandle_t h;
  CSV(cusolverDnCreate(&h));
  int maj = 0, min = 0, pl = 0;
  cusolverGetProperty(MAJOR_VERSION, &maj); cusolverGetProperty(MINOR_VERSION, &min); cusolverGetProperty(PATCH_LEVEL, &pl);
  cudx_info("cusolver_version=%d.%d.%d", maj, min, pl);
  int* dinfo; CK(cudaMalloc(&dinfo, sizeof(int)));

  // 1. LU: A x = b, A diagonally dominant (column-major)
  {
    const int n = 512;
    std::vector<float> A(n * n), b(n), x(n), A0;
    for (int j = 0; j < n; j++) for (int i = 0; i < n; i++) A[i + (size_t)j * n] = (float)(((i * 31 + j * 17) % 23) - 11) * 0.01f + (i == j ? 8.0f : 0.f);
    for (int i = 0; i < n; i++) b[i] = (float)(i % 9) - 4.0f;
    A0 = A;
    float *dA, *db, *wk; int* piv; int lwork = 0;
    CK(cudaMalloc(&dA, n * n * sizeof(float))); CK(cudaMalloc(&db, n * sizeof(float))); CK(cudaMalloc(&piv, n * sizeof(int)));
    CK(cudaMemcpy(dA, A.data(), n * n * sizeof(float), cudaMemcpyHostToDevice));
    CK(cudaMemcpy(db, b.data(), n * sizeof(float), cudaMemcpyHostToDevice));
    CSV(cusolverDnSgetrf_bufferSize(h, n, n, dA, n, &lwork));
    CK(cudaMalloc(&wk, (lwork ? lwork : 1) * sizeof(float)));
    CSV(cusolverDnSgetrf(h, n, n, dA, n, wk, piv, dinfo));
    CSV(cusolverDnSgetrs(h, CUBLAS_OP_N, n, 1, dA, n, piv, db, n, dinfo));
    int info = -1; CK(cudaMemcpy(&info, dinfo, sizeof(int), cudaMemcpyDeviceToHost));
    CK(cudaMemcpy(x.data(), db, n * sizeof(float), cudaMemcpyDeviceToHost));
    double res = 0;
    for (int i = 0; i < n; i++) { double r = -b[i]; for (int j = 0; j < n; j++) r += (double)A0[i + (size_t)j * n] * x[j]; res = fmax(res, fabs(r)); }
    cudx_info("lu_n512 info=%d residual_inf=%g", info, res);
    if (info != 0 || !(res < 1e-3)) CUDX_FAIL("cusolverDnSgetrf/getrs n=%d info=%d residual=%g", n, info, res);
    cudaFree(dA); cudaFree(db); cudaFree(wk); cudaFree(piv);
  }
  // 2. Cholesky in double: A = M M^T + n I
  {
    const int n = 256;
    std::vector<double> M(n * n), A(n * n, 0.0), b(n), x(n);
    for (int i = 0; i < n * n; i++) M[i] = ((i * 7) % 13 - 6) * 0.05;
    for (int j = 0; j < n; j++) for (int i = 0; i < n; i++) { double s = 0; for (int k = 0; k < n; k++) s += M[i + (size_t)k * n] * M[j + (size_t)k * n]; A[i + (size_t)j * n] = s + (i == j ? n : 0); }
    for (int i = 0; i < n; i++) b[i] = 1.0 + (i % 5);
    std::vector<double> A0 = A;
    double *dA, *db, *wk; int lwork = 0;
    CK(cudaMalloc(&dA, n * n * sizeof(double))); CK(cudaMalloc(&db, n * sizeof(double)));
    CK(cudaMemcpy(dA, A.data(), n * n * sizeof(double), cudaMemcpyHostToDevice));
    CK(cudaMemcpy(db, b.data(), n * sizeof(double), cudaMemcpyHostToDevice));
    CSV(cusolverDnDpotrf_bufferSize(h, CUBLAS_FILL_MODE_LOWER, n, dA, n, &lwork));
    CK(cudaMalloc(&wk, (lwork ? lwork : 1) * sizeof(double)));
    CSV(cusolverDnDpotrf(h, CUBLAS_FILL_MODE_LOWER, n, dA, n, wk, lwork, dinfo));
    CSV(cusolverDnDpotrs(h, CUBLAS_FILL_MODE_LOWER, n, 1, dA, n, db, n, dinfo));
    int info = -1; CK(cudaMemcpy(&info, dinfo, sizeof(int), cudaMemcpyDeviceToHost));
    CK(cudaMemcpy(x.data(), db, n * sizeof(double), cudaMemcpyDeviceToHost));
    double res = 0;
    for (int i = 0; i < n; i++) { double r = -b[i]; for (int j = 0; j < n; j++) r += A0[i + (size_t)j * n] * x[j]; res = fmax(res, fabs(r)); }
    cudx_info("cholesky_n256_fp64 info=%d residual_inf=%g", info, res);
    if (info != 0 || !(res < 1e-8)) CUDX_FAIL("cusolverDnDpotrf/potrs n=%d info=%d residual=%g", n, info, res);
    cudaFree(dA); cudaFree(db); cudaFree(wk);
  }
  // 3. SVD of a permuted diagonal matrix: singular values are exactly 128..1
  {
    const int n = 128;
    std::vector<float> A(n * n, 0.f), s(n), U(n * n), VT(n * n);
    for (int i = 0; i < n; i++) A[((i * 37) % n) + (size_t)i * n] = (float)(n - i);
    float *dA, *dS, *dU, *dVT, *wk; int lwork = 0;
    CK(cudaMalloc(&dA, n * n * sizeof(float))); CK(cudaMalloc(&dS, n * sizeof(float))); CK(cudaMalloc(&dU, n * n * sizeof(float))); CK(cudaMalloc(&dVT, n * n * sizeof(float)));
    CK(cudaMemcpy(dA, A.data(), n * n * sizeof(float), cudaMemcpyHostToDevice));
    CSV(cusolverDnSgesvd_bufferSize(h, n, n, &lwork));
    CK(cudaMalloc(&wk, lwork * sizeof(float)));
    CSV(cusolverDnSgesvd(h, 'A', 'A', n, n, dA, n, dS, dU, n, dVT, n, wk, lwork, nullptr, dinfo));
    int info = -1; CK(cudaMemcpy(&info, dinfo, sizeof(int), cudaMemcpyDeviceToHost));
    CK(cudaMemcpy(s.data(), dS, n * sizeof(float), cudaMemcpyDeviceToHost));
    double md = 0;
    for (int i = 0; i < n; i++) md = fmax(md, fabs(s[i] - (float)(n - i)));
    cudx_info("svd_n128 info=%d max_sv_error=%g", info, md);
    if (info != 0 || !(md < 1e-3)) CUDX_FAIL("cusolverDnSgesvd n=%d info=%d singular-value error=%g", n, info, md);
    cudaFree(dA); cudaFree(dS); cudaFree(dU); cudaFree(dVT); cudaFree(wk);
  }
  CSV(cusolverDnDestroy(h));
  cudx_result("PASS", "cuSOLVER %d.%d.%d: LU n=512 fp32, Cholesky n=256 fp64, SVD n=128 within tolerance", maj, min, pl);
  return 0;
}
