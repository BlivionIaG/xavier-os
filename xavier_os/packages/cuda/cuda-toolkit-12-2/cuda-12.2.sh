# CUDA 12.2 on Jetson AGX Xavier (L4T R35.6.5, kernel driver 35.x = CUDA 11.4 driver half).
# This OS ships exactly one toolkit, so (unlike the Ubuntu opt-in helper `use-cuda-12.2`) this is always on
# for login shells. Non-login contexts (systemd units, cron): use `cuda-12.2-env <cmd>` or set these in the unit.
export CUDA_HOME=/usr/local/cuda-12.2
export CUDA_PATH=$CUDA_HOME
case ":$PATH:" in *":$CUDA_HOME/bin:"*) ;; *) PATH="$CUDA_HOME/bin:$PATH" ;; esac
# compat FIRST: libcuda.so.1 from cuda-compat-12-2 makes cuDriverGetVersion() report 12020 on the
# 11.4-era L4T driver. It is deliberately not in /etc/ld.so.conf.d (that would shadow the L4T libcuda
# for every process, including CUDA 11.4 workloads).
case ":${LD_LIBRARY_PATH:-}:" in *":$CUDA_HOME/compat:"*) ;; *) export LD_LIBRARY_PATH="$CUDA_HOME/compat:$CUDA_HOME/lib64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" ;; esac
export PATH
