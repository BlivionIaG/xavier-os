R=$HOME/dsp-egl/usr/lib/aarch64-linux-gnu
export LD_LIBRARY_PATH=$R/nvidia:$R/tegra-egl
export __EGL_VENDOR_LIBRARY_FILENAMES=$R/tegra-egl/nvidia.json
export __EGL_EXTERNAL_PLATFORM_CONFIG_DIRS=$HOME/dsp-egl/usr/share/egl/egl_external_platform.d
export GBM_BACKENDS_PATH=$R/gbm
exec "$@"
