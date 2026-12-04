#!/usr/bin/env bash
# Reproducible Jetson AGX Xavier 25W TensorFold benchmark & verification harness.
# Strictly enforces <= 25w-perf power profile (refuses maxn-perf) and restores 15w-stock on exit.
set -euo pipefail

PROFILE="25w-perf"
MODEL="/mnt/llm-models/Inkling-2-Mini-HI2-3.5bpw"
BIN="${HOME}/TensorFold/zig-out/bin/tensorfold"
DENSE_I4_MODE="both"
SKIP_16K=0
MAX_TEMP_MC=75000
MAX_TOKENS=128
CHECK_PARITY=1

usage() {
    cat <<'EOF'
Usage: bench_tensorfold_25w.sh [OPTIONS]
  --profile 15w-stock|25w-perf   Power profile (default: 25w-perf; maxn-perf is refused)
  --model PATH                   Model directory (default: /mnt/llm-models/Inkling-2-Mini-HI2-3.5bpw)
  --bin PATH                     tensorfold binary (default: ~/TensorFold/zig-out/bin/tensorfold)
  --dense-i4 0|1|both            Run INT8 dense (0), INT4 asym dense (1), or both (default: both)
  --max-tokens N                 Tokens to decode per case (default: 128)
  --skip-16k                     Skip pp16384 cases
  --no-parity                    Skip exact plain vs DSpark SHA parity check
  -h, --help                     Show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --profile) PROFILE="$2"; shift 2 ;;
        --model) MODEL="$2"; shift 2 ;;
        --bin) BIN="$2"; shift 2 ;;
        --dense-i4) DENSE_I4_MODE="$2"; shift 2 ;;
        --max-tokens) MAX_TOKENS="$2"; shift 2 ;;
        --skip-16k) SKIP_16K=1; shift ;;
        --no-parity) CHECK_PARITY=0; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done

case "$PROFILE" in
    15w-stock|25w-perf) ;;
    *) echo "REFUSED: --profile '$PROFILE' is not allowed (strictly 15w-stock or 25w-perf only)." >&2; exit 2 ;;
esac

if [[ ! -x "$BIN" ]]; then
    echo "ERROR: tensorfold binary not executable: $BIN" >&2
    exit 1
fi
if [[ ! -d "$MODEL" ]]; then
    echo "ERROR: model directory not found: $MODEL" >&2
    exit 1
fi

PROMPT_DIR="$(mktemp -d /tmp/tf_prompts.XXXXXX)"
REPORT_DIR="$(mktemp -d /tmp/tf_reports.XXXXXX)"
DMESG_BEFORE="$(sudo -n dmesg 2>/dev/null | wc -l || true)"
DMESG_BEFORE="${DMESG_BEFORE:-0}"

cleanup() {
    sudo xavier-power-profile 15w-stock >/dev/null 2>&1 || true
    rm -rf "$PROMPT_DIR" "$REPORT_DIR"
}
trap cleanup EXIT

max_temp_mc() {
    local m=0 t
    for f in /sys/devices/virtual/thermal/thermal_zone*/temp; do
        [[ -r "$f" ]] || continue
        t=$(cat "$f" 2>/dev/null || echo 0)
        if [[ "$t" =~ ^[0-9]+$ ]] && (( t > m )); then
            m=$t
        fi
    done
    echo "$m"
}

check_temp() {
    local t
    t=$(max_temp_mc)
    if (( t >= MAX_TEMP_MC )); then
        echo "ABORT: thermal guard triggered (${t} mC >= ${MAX_TEMP_MC} mC)" >&2
        exit 1
    fi
}

gen_prompts() {
    python3 - "$PROMPT_DIR" "$MODEL" <<'PY'
import json, os, re, sys
d, model_dir = sys.argv[1], sys.argv[2]
with open(os.path.join(model_dir, "tokenizer.json")) as f:
    tok_data = json.load(f)
vocab = tok_data["model"]["vocab"]
merges = {}
for rank, m in enumerate(tok_data["model"]["merges"]):
    if isinstance(m, str):
        a, b = m.split(" ", 1)
    else:
        a, b = m[0], m[1]
    merges[(a, b)] = rank

def bpe(piece):
    syms = list(piece)
    while len(syms) > 1:
        best = None
        for i in range(len(syms) - 1):
            r = merges.get((syms[i], syms[i + 1]))
            if r is not None and (best is None or r < best[0]):
                best = (r, syms[i], syms[i + 1])
        if best is None:
            break
        _, a, b = best
        out = []
        i = 0
        while i < len(syms):
            if i + 1 < len(syms) and syms[i] == a and syms[i + 1] == b:
                out.append(a + b)
                i += 2
            else:
                out.append(syms[i])
                i += 1
        syms = out
    return [vocab[s] for s in syms if s in vocab]

def encode(text):
    tokens = []
    text = text.replace(" ", "\u0120").replace("\n", "\u010a")
    for ch in re.findall(r"\u0120?[^\u0120\u010a]+|\u010a+|\u0120+", text):
        tokens.extend(bpe(ch))
    return tokens

base_text = "Write a clean, well-structured explanation of how FlashAttention tiling reduces HBM traffic using online softmax rescaling, followed by a Python example of blockwise matrix multiplication.\n\n"
ha_text = "```python\ndef fibonacci(n: int) -> list[int]:\n    \"\"\"Return the first n Fibonacci numbers iteratively.\"\"\"\n    out = []\n    a, b = 0, 1\n    for i in range(n):\n        out.append(a)\n        a, b = b, a + b\n    return out\n\nfor i in range(1, 21):\n    print(f\"fib({i}) = {fibonacci(i)}\")\n\n# Now implement iterative merge_sort(arr: list[int]) -> list[int]:\ndef merge_sort(arr: list[int]) -> list[int]:\n"

p_ids = encode(base_text * 35)[:1024]
p16_ids = (p_ids * 16)[:16384]
ha_ids = encode(ha_text)
for name, arr in [("pp1024.ids", p_ids), ("pp16384.ids", p16_ids), ("ha.ids", ha_ids)]:
    with open(os.path.join(d, name), "w") as f:
        json.dump(arr, f)
PY
}

mem_snap() {
    awk '/MemAvailable:|CmaFree:/ {printf "%s=%.1fMB ", $1, $2/1024}' /proc/meminfo | sed 's/:=/=/g'
}

apply_profile() {
    if [[ "$PROFILE" == "25w-perf" ]]; then
        sudo xavier-power-profile 25w-perf --allow-over-15w >/dev/null
    else
        sudo xavier-power-profile 15w-stock >/dev/null
    fi
}

run_case() {
    local dense_i4="$1"
    local name="$2"
    local prompt_file="$3"
    local drafts_flag="$4"
    local mode_label="$5"
    local rpt="${REPORT_DIR}/${dense_i4}_${name}_${mode_label}.json"

    check_temp
    local t_before
    t_before=$(max_temp_mc)

    if ! TF_XAVIER_DENSE_I4="$dense_i4" "$BIN" run "$MODEL" \
        --tokens-file "$prompt_file" \
        --max-tokens "$MAX_TOKENS" \
        --context 262144 \
        --ignore-eos \
        ${drafts_flag} \
        --report "$rpt" >"${rpt}.log" 2>&1; then
        echo "ERROR: tensorfold failed on dense_i4=${dense_i4} case=${name} mode=${mode_label}:" >&2
        tail -n 30 "${rpt}.log" >&2 || true
        return 1
    fi

    local t_after
    t_after=$(max_temp_mc)

    python3 - "$rpt" "$dense_i4" "$name" "$mode_label" "$t_before" "$t_after" <<'PY'
import json, sys
rpt, di4, name, mode, tb, ta = sys.argv[1:]
with open(rpt) as f:
    d = json.load(f)
apr = (d["accepted"] / d["rounds"]) if d["rounds"] else 0.0
acc_str = f'{d["accepted"]}/{d["drafted"]} ({apr:.2f}/rd)' if d["drafts"] == "dspark" else "-"
print(f'| `i4={di4}` | `{name}` | `{mode}` | {d["prompt_tokens_per_second"]:.2f} | **{d["decode_tokens_per_second"]:.2f}** | {d["itl_ms"]:.2f} | {d["rounds"]} | {acc_str} | `{d["token_sha256"][:12]}` | {int(ta)/1000:.1f}C |')
PY
}

gen_prompts
apply_profile

GPU_MAX=$(cat /sys/class/devfreq/17000000.gpu/max_freq 2>/dev/null || echo "?")
echo "=== TensorFold Xavier Benchmark (profile=${PROFILE}, gpu_max_freq=${GPU_MAX}, max_tokens=${MAX_TOKENS}) ==="
echo "Before: temp=$(($(max_temp_mc)/1000))C $(mem_snap)"
echo ""
echo "| Dense | Prompt | Mode | Prefill tok/s | Decode tok/s | ITL ms | Rounds | Accepted | SHA-12 | Temp |"
echo "|---|---|---|---:|---:|---:|---:|---|---|---:|"

MODES=()
case "$DENSE_I4_MODE" in
    0) MODES=(0) ;;
    1) MODES=(1) ;;
    both) MODES=(0 1) ;;
    *) echo "Invalid --dense-i4: $DENSE_I4_MODE" >&2; exit 2 ;;
esac

CASES=("pp1024:${PROMPT_DIR}/pp1024.ids" "ha:${PROMPT_DIR}/ha.ids")
if [[ "$SKIP_16K" -eq 0 ]]; then
    CASES+=("pp16384:${PROMPT_DIR}/pp16384.ids")
fi

for di4 in "${MODES[@]}"; do
    for entry in "${CASES[@]}"; do
        name="${entry%%:*}"
        pfile="${entry#*:}"
        run_case "$di4" "$name" "$pfile" "--no-drafts" "plain"
        run_case "$di4" "$name" "$pfile" "" "dspark"
    done
done

if [[ "$CHECK_PARITY" -eq 1 ]]; then
    python3 - "$REPORT_DIR" "$MODEL" "${MODES[*]}" "$SKIP_16K" <<'PY'
import json, os, sys
rdir, model_dir, modes_str, skip16 = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
modes = modes_str.split()
names = ["pp1024", "ha"] + ([] if skip16 else ["pp16384"])
ok = True
with open(os.path.join(model_dir, "tokenizer.json")) as f:
    id2tok = {v: k for k, v in json.load(f)["model"]["vocab"].items()}
def decode_ids(ids):
    return "".join(id2tok.get(i, f"<{i}>") for i in ids).replace("\u0120", " ").replace("\u010a", "\n")

print("\n### Parity & Quality Checks")
for di4 in modes:
    for name in names:
        with open(os.path.join(rdir, f"{di4}_{name}_plain.json")) as f:
            p = json.load(f)
        with open(os.path.join(rdir, f"{di4}_{name}_dspark.json")) as f:
            s = json.load(f)
        same = (p["token_sha256"] == s["token_sha256"]) and (p["tokens"] == s["tokens"])
        print(f"- `i4={di4}` `{name}` plain vs dspark: {'PASS' if same else 'FAIL'} (`{p['token_sha256'][:12]}` vs `{s['token_sha256'][:12]}`)")
        if not same:
            ok = False
if "0" in modes and "1" in modes:
    for name in names:
        with open(os.path.join(rdir, f"0_{name}_plain.json")) as f:
            t0 = json.load(f)["tokens"]
        with open(os.path.join(rdir, f"1_{name}_plain.json")) as f:
            t1 = json.load(f)["tokens"]
        prefix = 0
        for a, b in zip(t0, t1):
            if a == b:
                prefix += 1
            else:
                break
        exact = sum(1 for a, b in zip(t0, t1) if a == b)
        print(f"- `i4=0` vs `i4=1` `{name}` token agreement: {exact}/{len(t0)} matching positions (identical prefix: {prefix})")
    with open(os.path.join(rdir, "0_ha_plain.json")) as f:
        ha0 = json.load(f)["tokens"][:40]
    with open(os.path.join(rdir, "1_ha_plain.json")) as f:
        ha1 = json.load(f)["tokens"][:40]
    print("\n#### `ha` First 40 Tokens Sample")
    print(f"- `i4=0`: {decode_ids(ha0)!r}")
    print(f"- `i4=1`: {decode_ids(ha1)!r}")
if not ok:
    sys.exit(1)
PY
fi

sudo xavier-power-profile 15w-stock >/dev/null
RESTORED_MAX=$(cat /sys/class/devfreq/17000000.gpu/max_freq 2>/dev/null || echo "0")
echo ""
echo "Restored: 15w-stock (gpu_max_freq=${RESTORED_MAX}) temp=$(($(max_temp_mc)/1000))C $(mem_snap)"
if [[ "$RESTORED_MAX" != "675750000" ]]; then
    echo "ERROR: expected restored 15w-stock max_freq 675750000, got ${RESTORED_MAX}" >&2
    exit 1
fi
DMESG_NEW=$(sudo -n dmesg 2>/dev/null | tail -n +$((DMESG_BEFORE + 1)) | grep -E "nvgpu.*\[ERR\]|Out of memory|OOM|Xid|gpu fault|Unhandled|mmu fault" || true)
if [[ -n "$DMESG_NEW" ]]; then
    echo "ERROR: new GPU/OOM dmesg errors:" >&2
    echo "$DMESG_NEW" >&2
    exit 1
fi
echo "dmesg check: clean (0 new nvgpu/OOM/Xid lines)"
