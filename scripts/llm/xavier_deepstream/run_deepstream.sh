#!/usr/bin/env bash
# run_deepstream.sh - Launch NVIDIA DeepStream 7.0 on Jetson AGX Xavier inside xavier-deepstream:7.0.
# Runs ON THE XAVIER BOARD (or remotely via ssh xavier) once xavier-deepstream:7.0 and /dev/v4l2-nvdec exist.
#
# Usage:
#   run_deepstream.sh [--image TAG] [--cache-dir DIR] --smoke
#   run_deepstream.sh [--image TAG] -- codec-check
#   run_deepstream.sh [--image TAG] -- jpeg-check
#   run_deepstream.sh [--image TAG] -- trt86
#   run_deepstream.sh [--image TAG] -- <cmd...>
set -euo pipefail

IMAGE=${DS_IMAGE:-xavier-deepstream:7.0}
CACHE_DIR=${DS_CACHE_DIR:-/var/tmp/ds-cache}
DOCKER_BIN=${DOCKER_BIN:-}
if [[ -z $DOCKER_BIN ]]; then
  if [[ ${EUID:-$(id -u)} -eq 0 ]]; then
    DOCKER_BIN=(docker)
  else
    DOCKER_BIN=(sudo docker)
  fi
fi

mode=exec
cmd=()
while (($#)); do
  case $1 in
    --image) IMAGE=$2; shift 2 ;;
    --cache-dir) CACHE_DIR=$2; shift 2 ;;
    --smoke) mode=smoke; shift ;;
    -h | --help) sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    --) shift; cmd=("$@"); break ;;
    *) cmd=("$@"); break ;;
  esac
done

for dev in /dev/v4l2-nvdec /dev/v4l2-nvenc /dev/dri/renderD128 /dev/host1x-fence; do
  [[ -e $dev ]] || { echo "run_deepstream.sh: missing device $dev" >&2; exit 1; }
done

mkdir -p "$CACHE_DIR"

run_container() {
  "${DOCKER_BIN[@]}" run --rm --gpus all \
    --device=/dev/v4l2-nvdec \
    --device=/dev/v4l2-nvenc \
    -v "$CACHE_DIR:/ds-cache" \
    "$IMAGE" "$@"
}

if [[ $mode == smoke ]]; then
  run_container bash -lc '
    set -euo pipefail
    cd /opt/nvidia/deepstream/deepstream-7.0/samples/configs/deepstream-app
    sed -e "s|^model-engine-file=.*|model-engine-file=/ds-cache/resnet18_trafficcamnet.etlt_b1_gpu0_fp16.engine|" \
        -e "s|^batch-size=.*|batch-size=1|" \
        -e "s|^network-mode=.*|network-mode=2|" \
        -e "s|../../|/opt/nvidia/deepstream/deepstream-7.0/samples/|g" \
        config_infer_primary.txt > /tmp/infer_b1.txt
    cat > /tmp/ds_smoke.txt <<"EOF"
[application]
enable-perf-measurement=1
perf-measurement-interval-sec=2

[tiled-display]
enable=0

[source0]
enable=1
type=3
uri=file:///opt/nvidia/deepstream/deepstream-7.0/samples/streams/sample_1080p_h264.mp4
num-sources=1
gpu-id=0
cudadec-memtype=0

[sink0]
enable=1
type=1
sync=0
source-id=0
gpu-id=0
nvbuf-memory-type=0

[osd]
enable=1
gpu-id=0
border-width=2
text-size=15
text-color=1;1;1;1;
text-bg-color=0.3;0.3;0.3;1
font=Serif

[streammux]
gpu-id=0
live-source=0
batch-size=1
batched-push-timeout=40000
width=1280
height=720
nvbuf-memory-type=0

[primary-gie]
enable=1
gpu-id=0
batch-size=1
bbox-border-color0=1;0;0;1
gie-unique-id=1
config-file=/tmp/infer_b1.txt
EOF
    deepstream-app -c /tmp/ds_smoke.txt
    if [[ ! -s /ds-cache/resnet18_trafficcamnet.etlt_b1_gpu0_fp16.engine && -s /opt/nvidia/deepstream/deepstream-7.0/samples/models/Primary_Detector/resnet18_trafficcamnet.etlt_b1_gpu0_fp16.engine ]]; then
      cp -f /opt/nvidia/deepstream/deepstream-7.0/samples/models/Primary_Detector/resnet18_trafficcamnet.etlt_b1_gpu0_fp16.engine /ds-cache/
    fi
  '
  exit 0
fi

if ((${#cmd[@]} == 1)) && [[ ${cmd[0]} == codec-check ]]; then
  run_container bash -lc '
    set -euo pipefail
    gst-launch-1.0 -e videotestsrc num-buffers=60 ! \
      "video/x-raw,width=640,height=480,framerate=30/1" ! \
      nvvideoconvert ! "video/x-raw(memory:NVMM),format=NV12" ! \
      nvv4l2h264enc ! h264parse ! nvv4l2decoder ! fakesink
  '
  exit 0
fi

if ((${#cmd[@]} == 1)) && [[ ${cmd[0]} == jpeg-check ]]; then
  run_container bash -lc '
    set -euo pipefail
    gst-launch-1.0 -e videotestsrc num-buffers=30 ! \
      "video/x-raw,width=640,height=480,framerate=30/1" ! \
      nvvideoconvert ! "video/x-raw(memory:NVMM),format=I420" ! \
      nvjpegenc ! nvjpegdec ! fakesink
  '
  exit 0
fi

if ((${#cmd[@]} == 1)) && [[ ${cmd[0]} == trt86 ]]; then
  run_container bash -lc '
    set -euo pipefail
    echo "=== dpkg nvinfer/cudnn/tensorrt ==="
    dpkg -l | grep -E "nvinfer|cudnn|tensorrt" || echo "(extracted via dpkg-deb; no dpkg status entries)"
    echo "=== TensorRT libraries ==="
    ls -la /usr/lib/aarch64-linux-gnu/libnvinfer* 2>/dev/null || true
    echo "=== trtexec / /usr/src/tensorrt ==="
    if command -v trtexec >/dev/null 2>&1; then
      trtexec --version 2>&1 || true
    elif [[ -x /usr/src/tensorrt/bin/trtexec ]]; then
      /usr/src/tensorrt/bin/trtexec --version 2>&1 || true
    else
      ls -la /usr/src/tensorrt 2>/dev/null || echo "trtexec not installed in container"
    fi
    if command -v python3 >/dev/null 2>&1; then
      python3 -c "import tensorrt as trt; print(\"python3 tensorrt:\", trt.__version__)" 2>/dev/null || true
    fi
    echo "=== ldd libnvinfer / libnvdsgst_infer ==="
    if [[ -e /usr/lib/aarch64-linux-gnu/libnvinfer.so.8 ]]; then
      ldd /usr/lib/aarch64-linux-gnu/libnvinfer.so.8 | grep -E "not found|cuda|cudnn|nvrm" || true
    fi
    if [[ -e /opt/nvidia/deepstream/deepstream-7.0/lib/gst-plugins/libnvdsgst_infer.so ]]; then
      ldd /opt/nvidia/deepstream/deepstream-7.0/lib/gst-plugins/libnvdsgst_infer.so | grep -E "not found|nvinfer|cuda|nvrm" || true
    fi
  '
  exit 0
fi

if ((${#cmd[@]} == 0)); then
  exec "${DOCKER_BIN[@]}" run --rm -it --gpus all \
    --device=/dev/v4l2-nvdec --device=/dev/v4l2-nvenc \
    -v "$CACHE_DIR:/ds-cache" "$IMAGE" /bin/bash
fi

exec run_container "${cmd[@]}"
