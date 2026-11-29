# shellcheck shell=bash
# 90-cuda.sh - CUF group (tier 2): CUDA. CUF-01 is the stock sanity program (device, VECADD, SGEMM) run on its own so `make validate-cuda` does not need
# tier 1; CUF-02/03 call the extended suite xavier_os/validate/cuda-extended/run.sh (CUDX-01..24, owner FeatureMatrix) as the desktop user and fold its
# verdict in; both SKIP with a clear message while that suite is not present next to this one.

cuf_sanity() { cuda_sanity; }
# run the extended suite as the desktop user; JSON/TSV land in /var/tmp (user-writable) and are copied to the artifact directory by the caller
cuf_ext() {
  local run=$XV_DIR/cuda-extended/run.sh out=/var/tmp/xvf-cudx
  [[ -f $run ]] || { echo "NOSUITE"; return 127; }
  rm -rf "$out"; mkdir -p "$out"; chown "$(desk_user)" "$out" 2>/dev/null
  XV_TIMEOUT=${XV_CUDX_TIMEOUT:-1500} as_user bash "$run" --profile "$PROFILE" --json "$out/cuda-extended.json" --tsv "$out/cuda-extended.tsv" --quiet "$@" 2>&1
}
cuf_save() { cp /var/tmp/xvf-cudx/cuda-extended.json "$(art cuda-extended.json)" 2>/dev/null; cp /var/tmp/xvf-cudx/cuda-extended.tsv "$(art cuda-extended.tsv)" 2>/dev/null; return 0; }
cln_CUF() { rm -rf /var/tmp/xvf-cudx; return 0; }

# CUF-01: device sm_72, vector add and SGEMM verified on the GPU through CUDA 12.2 (the program of tier 1 GPU-03..05)
ft_CUF_01() {
  local o rc
  need_root || return 0
  XV_TIMEOUT=400 xrun o cuf_sanity; rc=$?
  [[ $o == *"sm=7.2"* ]] && ok "device sm_72" || bad "no sm_72 device line: ${o:0:120}"
  [[ $o == *"VECADD PASS"* ]] && ok "vector add PASS" || bad "vector add failed"
  [[ $o == *"SGEMM PASS"* ]] && ok "cuBLAS SGEMM PASS" || bad "SGEMM failed (rc $rc)"
}

# _cuf_ext ARGS...: run the extended suite with ARGS, judge by its exit code (0 pass, 1 FAIL, 2 error)
_cuf_ext() {
  local o rc fails
  need_root || return 0
  defer cln_CUF
  XV_TIMEOUT=${XV_CUDX_TIMEOUT:-1500} xrun o cuf_ext "$@"; rc=$?
  if ((rc == 127)); then na "cuda-extended/run.sh is not present next to xavier-validate (FeatureMatrix's suite: copy xavier_os/validate/cuda-extended)"; return 0; fi
  cuf_save
  case $rc in
    0) ok "cuda-extended $*: $(grep -E '^== summary' <<<"$o" | tail -n1 | cut -c1-120)" ;;
    1) fails=$(grep -E '^FAIL' <<<"$o" | awk '{ printf "%s ", $2 }'); bad "cuda-extended FAIL: ${fails:-see the artifact cuda-extended.tsv}" ;;
    *) bad "cuda-extended exited $rc: ${o: -200}" ;;
  esac
}

# CUF-02: the extended CUDA suite without the 16 GiB memory stress (streams, graphs, tensor cores, libraries, sanitizer, session coexistence, caps)
ft_CUF_02() { _cuf_ext --no-stress; }
# CUF-03: the memory stress group of the extended suite (opt-in: --deep)
ft_CUF_03() { _cuf_ext --only STRESS; }
