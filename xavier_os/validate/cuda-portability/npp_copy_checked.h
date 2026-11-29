#ifndef XAVIER_NPP_COPY_CHECKED_H
#define XAVIER_NPP_COPY_CHECKED_H

#include <nppi.h>

namespace xavier {

// Opt-in host guard for CUDA 12.6 NPP on Xavier, where raw C3 copy accepted
// invalid strides. A valid call still goes directly to NPP on ctx.hStream.
// Pointers need to denote nonoverlapping, valid device ROIs: the caller must
// check allocation height and any x/y offsets; a pitch alone cannot prove these.
inline NppStatus checked_copy_8u_c3(const Npp8u* src, int src_step,
                                  Npp8u* dst, int dst_step, NppiSize roi,
                                  const NppStreamContext& ctx) {
  if (!src || !dst) return NPP_NULL_POINTER_ERROR;
  if (roi.width <= 0 || roi.height <= 0) return NPP_SIZE_ERROR;
  // Compare pixels without overflowing an int when computing width * 3.
  if (src_step <= 0 || dst_step <= 0 ||
      roi.width > src_step / 3 || roi.width > dst_step / 3) {
    return NPP_STEP_ERROR;
  }
  return nppiCopy_8u_C3R_Ctx(src, src_step, dst, dst_step, roi, ctx);
}

}  // namespace xavier

#endif
