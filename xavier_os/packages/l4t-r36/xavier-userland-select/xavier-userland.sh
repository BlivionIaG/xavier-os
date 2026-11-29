# /etc/profile.d/xavier-userland.sh - make login shells consistent with the userland chosen at boot by xavier-userland-select.
# On an R35 boot (the stock kernel) this file does nothing. On an R36 boot (kernel 6.18.x-gpu, R36.5.2 libs) it makes CUDA 12.6.85
# the default when cuda-toolkit-12-6 and the isolated 2.35 host headers are installed (ADR 0024): CUDA_HOME/PATH, LD_LIBRARY_PATH
# (/usr/local/cuda-12.6/lib64 and the R36 nvidia driver dir), NVCC_PREPEND_FLAGS, CUDAHOSTCXX, CUDAARCHS=72. It removes the
# R35-paired /usr/local/cuda-*/compat and 12.2 lib64 entries that /etc/profile.d/cuda-12.2.sh put in LD_LIBRARY_PATH. If
# /etc/xavier/userland.conf asks for R36_CUDA_COMPAT=12.6|12.9, that compat directory goes first. Without 12.6 installed the
# previous behaviour remains: strip the 12.2 compat dirs and keep the 12.2 lib64. Sorts after cuda-12.2.sh. POSIX sh, no globbing,
# no subshell for the list handling. (XAVIER_RUN / XAVIER_ETC are test hooks; unset in a real login shell.)
if [ -r "${XAVIER_RUN:-/run/xavier}/userland" ]; then
  read -r _xu_v <"${XAVIER_RUN:-/run/xavier}/userland" || _xu_v=
  if [ "$_xu_v" = r36 ]; then
    _xu_126=${XAVIER_CUDA_126:-/usr/local/cuda-12.6}
    _xu_hh=${XAVIER_CUDA_HEADERS:-/usr/local/cuda-host-headers-2.35/usr/include}
    if [ -x "$_xu_126/bin/nvcc" ] && [ -f "$_xu_hh/features.h" ]; then
      _xu_rest=${LD_LIBRARY_PATH:-} _xu_new=
      while [ -n "$_xu_rest" ]; do
        _xu_e=${_xu_rest%%:*}
        case $_xu_rest in *:*) _xu_rest=${_xu_rest#*:} ;; *) _xu_rest= ;; esac
        case $_xu_e in
          '' | /usr/local/cuda/lib64 | /usr/local/cuda/compat | /usr/local/cuda-*/lib64 | /usr/local/cuda-*/compat | /usr/lib/aarch64-linux-gnu/tegra | /usr/lib/aarch64-linux-gnu/nvidia) ;;
          *) _xu_new=${_xu_new:+$_xu_new:}$_xu_e ;;
        esac
      done
      _xu_c=native
      # shellcheck disable=SC1091
      if [ -r "${XAVIER_ETC:-/etc}/xavier/userland.conf" ]; then _xu_c=$(R36_CUDA_COMPAT=native; . "${XAVIER_ETC:-/etc}/xavier/userland.conf"; echo "$R36_CUDA_COMPAT"); fi
      _xu_ld=$_xu_126/lib64:/usr/lib/aarch64-linux-gnu/nvidia
      case $_xu_c in 12.6 | 12.9) _xu_ld=/usr/local/cuda-$_xu_c/compat:$_xu_ld ;; esac
      export LD_LIBRARY_PATH=$_xu_ld${_xu_new:+:$_xu_new}
      export CUDA_HOME=$_xu_126 CUDA_PATH=$_xu_126
      case ":$PATH:" in *":$_xu_126/bin:"*) ;; *) PATH=$_xu_126/bin:$PATH ;; esac
      export PATH
      export NVCC_PREPEND_FLAGS="-ccbin /usr/bin/g++-12 -Xcompiler=-isystem,$_xu_hh/aarch64-linux-gnu,-isystem,$_xu_hh${NVCC_PREPEND_FLAGS:+ $NVCC_PREPEND_FLAGS}"
      export CUDAHOSTCXX=/usr/bin/g++-12
      export CUDAARCHS=${CUDAARCHS:-72}
      unset _xu_rest _xu_new _xu_e _xu_c _xu_126 _xu_hh _xu_ld
    else
      _xu_rest=${LD_LIBRARY_PATH:-} _xu_new=
      while [ -n "$_xu_rest" ]; do
        _xu_e=${_xu_rest%%:*}
        case $_xu_rest in *:*) _xu_rest=${_xu_rest#*:} ;; *) _xu_rest= ;; esac
        case $_xu_e in /usr/local/cuda-*/compat | '') ;; *) _xu_new=${_xu_new:+$_xu_new:}$_xu_e ;; esac
      done
      _xu_c=native
      # shellcheck disable=SC1091
      if [ -r "${XAVIER_ETC:-/etc}/xavier/userland.conf" ]; then _xu_c=$(R36_CUDA_COMPAT=native; . "${XAVIER_ETC:-/etc}/xavier/userland.conf"; echo "$R36_CUDA_COMPAT"); fi
      case $_xu_c in
        12.6 | 12.9) _xu_new=/usr/local/cuda-$_xu_c/compat${_xu_new:+:$_xu_new} ;;
      esac
      if [ -n "$_xu_new" ]; then export LD_LIBRARY_PATH=$_xu_new; else unset LD_LIBRARY_PATH; fi
      unset _xu_rest _xu_new _xu_e _xu_c
    fi
  fi
  unset _xu_v
fi
