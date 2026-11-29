/* cudss.h - reimplementation of the cuDSS 0.5 public interface for Jetson AGX Xavier (sm_72), CUDA 12.6.
 *
 * This header is written for this project, not copied from NVIDIA's header. It declares the same 31 entry
 * points, enums with the same numeric values and the same opaque handle types so that a program built against
 * NVIDIA's published cuDSS 0.5 header can be relinked against this library. See docs/decisions/0023.
 *
 * What this library does: single-process, single-GPU sparse direct factorization and solve for real CSR
 * matrices (SPD -> Cholesky, symmetric -> unpivoted LDL^T), with analysis/factorization/refactorization/solve
 * phases, configuration and data queries. Device pointers are copied to the host for the solver core and
 * copied back, so it is correct but not performance-competitive with the vendor library.
 *
 * What it does not do (returns CUDSS_STATUS_NOT_SUPPORTED): general (non-symmetric) matrices, Hermitian and
 * complex values, 64-bit indices, batches, distributed communicators, hybrid memory modes, matching.
 */
#ifndef XAVIER_CUDSS_H
#define XAVIER_CUDSS_H

#include <cuda_runtime.h>
#include <library_types.h>
#include <stddef.h>
#include <stdint.h>

#define CUDSSAPI
#define CUDSS_ALLOCATOR_NAME_LEN 64

#ifdef __cplusplus
extern "C" {
#endif

typedef enum cudssStatus_t {
  CUDSS_STATUS_SUCCESS = 0,
  CUDSS_STATUS_NOT_INITIALIZED = 1,
  CUDSS_STATUS_ALLOC_FAILED = 2,
  CUDSS_STATUS_INVALID_VALUE = 3,
  CUDSS_STATUS_NOT_SUPPORTED = 4,
  CUDSS_STATUS_EXECUTION_FAILED = 5,
  CUDSS_STATUS_INTERNAL_ERROR = 6
} cudssStatus_t;

typedef enum cudssPhase_t {
  CUDSS_PHASE_ANALYSIS = 1,
  CUDSS_PHASE_FACTORIZATION = 2,
  CUDSS_PHASE_REFACTORIZATION = 4,
  CUDSS_PHASE_SOLVE = 8,
  CUDSS_PHASE_SOLVE_FWD = 16,
  CUDSS_PHASE_SOLVE_DIAG = 32,
  CUDSS_PHASE_SOLVE_BWD = 64
} cudssPhase_t;

typedef enum cudssMatrixType_t {
  CUDSS_MTYPE_GENERAL = 0,
  CUDSS_MTYPE_SYMMETRIC = 1,
  CUDSS_MTYPE_HERMITIAN = 2,
  CUDSS_MTYPE_SPD = 3,
  CUDSS_MTYPE_HPD = 4
} cudssMatrixType_t;

typedef enum cudssMatrixViewType_t {
  CUDSS_MVIEW_FULL = 0,
  CUDSS_MVIEW_LOWER = 1,
  CUDSS_MVIEW_UPPER = 2
} cudssMatrixViewType_t;

typedef enum cudssIndexBase_t { CUDSS_BASE_ZERO = 0, CUDSS_BASE_ONE = 1 } cudssIndexBase_t;

typedef enum cudssLayout_t { CUDSS_LAYOUT_COL_MAJOR = 0, CUDSS_LAYOUT_ROW_MAJOR = 1 } cudssLayout_t;

typedef enum cudssAlgType_t {
  CUDSS_ALG_DEFAULT = 0,
  CUDSS_ALG_1 = 1,
  CUDSS_ALG_2 = 2,
  CUDSS_ALG_3 = 3
} cudssAlgType_t;

typedef enum cudssPivotType_t {
  CUDSS_PIVOT_COL = 0,
  CUDSS_PIVOT_ROW = 1,
  CUDSS_PIVOT_NONE = 2
} cudssPivotType_t;

typedef enum cudssMatrixFormat_t {
  CUDSS_MFORMAT_DENSE = 1,
  CUDSS_MFORMAT_CSR = 2,
  CUDSS_MFORMAT_BATCH = 4
} cudssMatrixFormat_t;

typedef enum cudssConfigParam_t {
  CUDSS_CONFIG_REORDERING_ALG = 0,
  CUDSS_CONFIG_FACTORIZATION_ALG = 1,
  CUDSS_CONFIG_SOLVE_ALG = 2,
  CUDSS_CONFIG_MATCHING_TYPE = 3,
  CUDSS_CONFIG_SOLVE_MODE = 4,
  CUDSS_CONFIG_IR_N_STEPS = 5,
  CUDSS_CONFIG_IR_TOL = 6,
  CUDSS_CONFIG_PIVOT_TYPE = 7,
  CUDSS_CONFIG_PIVOT_THRESHOLD = 8,
  CUDSS_CONFIG_PIVOT_EPSILON = 9,
  CUDSS_CONFIG_MAX_LU_NNZ = 10,
  CUDSS_CONFIG_HYBRID_MODE = 11,
  CUDSS_CONFIG_HYBRID_DEVICE_MEMORY_LIMIT = 12,
  CUDSS_CONFIG_USE_CUDA_REGISTER_MEMORY = 13,
  CUDSS_CONFIG_HOST_NTHREADS = 14,
  CUDSS_CONFIG_HYBRID_EXECUTE_MODE = 15,
  CUDSS_CONFIG_PIVOT_EPSILON_ALG = 16
} cudssConfigParam_t;

typedef enum cudssDataParam_t {
  CUDSS_DATA_INFO = 0,
  CUDSS_DATA_LU_NNZ = 1,
  CUDSS_DATA_NPIVOTS = 2,
  CUDSS_DATA_INERTIA = 3,
  CUDSS_DATA_PERM_REORDER_ROW = 4,
  CUDSS_DATA_PERM_REORDER_COL = 5,
  CUDSS_DATA_PERM_ROW = 6,
  CUDSS_DATA_PERM_COL = 7,
  CUDSS_DATA_DIAG = 8,
  CUDSS_DATA_USER_PERM = 9,
  CUDSS_DATA_HYBRID_DEVICE_MEMORY_MIN = 10,
  CUDSS_DATA_COMM = 11,
  CUDSS_DATA_MEMORY_ESTIMATES = 12
} cudssDataParam_t;

typedef struct cudssContext* cudssHandle_t;
typedef struct cudssMatrix* cudssMatrix_t;
typedef struct cudssData* cudssData_t;
typedef struct cudssConfig* cudssConfig_t;

typedef struct {
  void* ctx;
  int (*device_alloc)(void* ctx, void** ptr, size_t size, cudaStream_t stream);
  int (*device_free)(void* ctx, void* ptr, size_t size, cudaStream_t stream);
  char name[CUDSS_ALLOCATOR_NAME_LEN];
} cudssDeviceMemHandler_t;

/* handle */
cudssStatus_t CUDSSAPI cudssCreate(cudssHandle_t* handle);
cudssStatus_t CUDSSAPI cudssDestroy(cudssHandle_t handle);
cudssStatus_t CUDSSAPI cudssSetStream(cudssHandle_t handle, cudaStream_t stream);
cudssStatus_t CUDSSAPI cudssSetCommLayer(cudssHandle_t handle, const char* commLibFileName);
cudssStatus_t CUDSSAPI cudssSetThreadingLayer(cudssHandle_t handle, const char* thrLibFileName);
cudssStatus_t CUDSSAPI cudssSetDeviceMemHandler(cudssHandle_t handle, const cudssDeviceMemHandler_t* handler);
cudssStatus_t CUDSSAPI cudssGetDeviceMemHandler(cudssHandle_t handle, cudssDeviceMemHandler_t* handler);
cudssStatus_t CUDSSAPI cudssGetProperty(libraryPropertyType propertyType, int* value);

/* configuration */
cudssStatus_t CUDSSAPI cudssConfigCreate(cudssConfig_t* solverConfig);
cudssStatus_t CUDSSAPI cudssConfigDestroy(cudssConfig_t solverConfig);
cudssStatus_t CUDSSAPI cudssConfigSet(cudssConfig_t config, cudssConfigParam_t param, void* value, size_t sizeInBytes);
cudssStatus_t CUDSSAPI cudssConfigGet(cudssConfig_t config, cudssConfigParam_t param, void* value, size_t sizeInBytes,
                                       size_t* sizeWritten);

/* solver data (factors and queries) */
cudssStatus_t CUDSSAPI cudssDataCreate(cudssHandle_t handle, cudssData_t* solverData);
cudssStatus_t CUDSSAPI cudssDataDestroy(cudssHandle_t handle, cudssData_t solverData);
cudssStatus_t CUDSSAPI cudssDataSet(cudssHandle_t handle, cudssData_t data, cudssDataParam_t param, void* value,
                                    size_t sizeInBytes);
cudssStatus_t CUDSSAPI cudssDataGet(cudssHandle_t handle, cudssData_t data, cudssDataParam_t param, void* value,
                                    size_t sizeInBytes, size_t* sizeWritten);

/* matrices */
cudssStatus_t CUDSSAPI cudssMatrixCreateDn(cudssMatrix_t* matrix, int64_t nrows, int64_t ncols, int64_t ld, void* values,
                                           cudaDataType_t valueType, cudssLayout_t layout);
cudssStatus_t CUDSSAPI cudssMatrixCreateCsr(cudssMatrix_t* matrix, int64_t nrows, int64_t ncols, int64_t nnz,
                                            void* rowStart, void* rowEnd, void* colIndices, void* values,
                                            cudaDataType_t indexType, cudaDataType_t valueType, cudssMatrixType_t mtype,
                                            cudssMatrixViewType_t mview, cudssIndexBase_t indexBase);
cudssStatus_t CUDSSAPI cudssMatrixCreateBatchDn(cudssMatrix_t* matrix, int64_t batchCount, void* nrows, void* ncols,
                                                void* ld, void** values, cudaDataType_t indexType,
                                                cudaDataType_t valueType, cudssLayout_t layout);
cudssStatus_t CUDSSAPI cudssMatrixCreateBatchCsr(cudssMatrix_t* matrix, int64_t batchCount, void* nrows, void* ncols,
                                                 void* nnz, void** rowStart, void** rowEnd, void** colIndices,
                                                 void** values, cudaDataType_t indexType, cudaDataType_t valueType,
                                                 cudssMatrixType_t mtype, cudssMatrixViewType_t mview,
                                                 cudssIndexBase_t indexBase);
cudssStatus_t CUDSSAPI cudssMatrixDestroy(cudssMatrix_t matrix);
cudssStatus_t CUDSSAPI cudssMatrixSetValues(cudssMatrix_t matrix, void* values);
cudssStatus_t CUDSSAPI cudssMatrixSetCsrPointers(cudssMatrix_t matrix, void* rowOffsets, void* rowEnd, void* colIndices,
                                                 void* values);
cudssStatus_t CUDSSAPI cudssMatrixSetBatchValues(cudssMatrix_t matrix, void** values);
cudssStatus_t CUDSSAPI cudssMatrixSetBatchCsrPointers(cudssMatrix_t matrix, void** rowOffsets, void** rowEnd,
                                                      void** colIndices, void** values);
cudssStatus_t CUDSSAPI cudssMatrixGetDn(cudssMatrix_t matrix, int64_t* nrows, int64_t* ncols, int64_t* ld, void** values,
                                        cudaDataType_t* type, cudssLayout_t* layout);
cudssStatus_t CUDSSAPI cudssMatrixGetCsr(cudssMatrix_t matrix, int64_t* nrows, int64_t* ncols, int64_t* nnz,
                                         void** rowStart, void** rowEnd, void** colIndices, void** values,
                                         cudaDataType_t* indexType, cudaDataType_t* valueType, cudssMatrixType_t* mtype,
                                         cudssMatrixViewType_t* mview, cudssIndexBase_t* indexBase);
cudssStatus_t CUDSSAPI cudssMatrixGetBatchDn(cudssMatrix_t matrix, int64_t* batchCount, void** nrows, void** ncols,
                                             void** ld, void*** values, cudaDataType_t* indexType,
                                             cudaDataType_t* valueType, cudssLayout_t* layout);
cudssStatus_t CUDSSAPI cudssMatrixGetBatchCsr(cudssMatrix_t matrix, int64_t* batchCount, void** nrows, void** ncols,
                                              void** nnz, void*** rowStart, void*** rowEnd, void*** colIndices,
                                              void*** values, cudaDataType_t* indexType, cudaDataType_t* valueType,
                                              cudssMatrixType_t* mtype, cudssMatrixViewType_t* mview,
                                              cudssIndexBase_t* indexBase);
cudssStatus_t CUDSSAPI cudssMatrixGetFormat(cudssMatrix_t matrix, int* format);

/* execution */
cudssStatus_t CUDSSAPI cudssExecute(cudssHandle_t handle, cudssPhase_t phase, cudssConfig_t solverConfig,
                                    cudssData_t solverData, cudssMatrix_t inputMatrix, cudssMatrix_t solution,
                                    cudssMatrix_t rhs);

#ifdef __cplusplus
}
#endif

#endif /* XAVIER_CUDSS_H */
