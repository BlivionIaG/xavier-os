#   CUDX_CUDA_HOME=/usr/local/cuda-12.6 [CUDX_ENV_CMD=/path/to/env-wrapper] run.sh [--egl | --egl-only] [--imaging | --imaging-only] [--keep] [--help]
#   --egl adds EGL interop; --imaging adds NPP/nvJPEG. The corresponding --*-only option runs just that case.
KEEP=0 ONLY=''
    --egl-only | --imaging-only) [[ -z $ONLY ]] || die "only one --*-only option is allowed"; ONLY=$1 ;;
if [[ -n $ONLY ]]; then
  ((${#SOURCES[@]} == 3)) || die "--*-only cannot be combined with --egl or --imaging"
  if [[ $ONLY == --egl-only ]]; then SOURCES=(t_egl_interop.cu); else SOURCES=(t_imaging.cu); fi
fi
[[ -n $ONLY ]] || run_tools