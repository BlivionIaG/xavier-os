#!/usr/bin/env bash
# Purpose: local, offline test of build_pytorch_cuda126.sh's optional wheelhouse and source-archive modes. ssh/scp are stubs on PATH: no board, no network, no build.
# Checks: (1) the embedded board driver hashes to the v2 pin in resume_pytorch_cuda126_driver.sh, the historical v1 pin is kept, and the
#   archive hash is the same constant in the launcher, the driver, the resume driver and the restore script; (2) the online default sends
#   no UV_* or source variables; (3) every refused wheelhouse reaches the stubs with zero ssh/scp calls; (4) with the wheelhouse verifier
#   replaced by a stub interpreter, the offline plumbing (scp set, board check, UV_* variables, cleanup on board failure) behaves as
#   specified; (5) the same for the source archive (a stub sha256sum reports the pinned hash for the fixture file): refusals before any
#   board contact, copy + board verification + XAVIER_PYTORCH_SOURCE_MODE=archive on preflight and run, combination with the wheelhouse,
#   cleanup on board failure; (6) the embedded driver's verify_source_mode, run on a fixture directory, refuses every state without a silent fallback.
# Not tested here: the real wheel bytes (use verify_pytorch_build_inputs.py check-wheelhouse), uv or the archive restore on the board
#   (use prepare_pytorch_cuda126_sources.sh on the real archive), and the resume tool's manifest checks.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
LAUNCHER=$HERE/build_pytorch_cuda126.sh
fails=0
fail() { echo "FAIL: $*" >&2; fails=$((fails + 1)); }
ok() { echo "ok: $*"; }
sha() { if command -v sha256sum >/dev/null; then sha256sum | cut -d' ' -f1; else shasum -a 256 | cut -d' ' -f1; fi; }
REAL_SHA256SUM=$(command -v sha256sum || true)

work=$(mktemp -d "${TMPDIR:-/tmp}/wheelhouse-test.XXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"
cat >"$work/bin/ssh" <<'STUB'
#!/usr/bin/env bash
printf 'ssh %s\n' "$*" >>"$STUB_LOG"
cat >/dev/null
case " $* " in *' mktemp '*) echo /var/tmp/xavier-cuda126-stage/pytorch-sm72.AbCdEfGh ;; esac
if [[ -n ${STUB_FAIL:-} && $* == *"$STUB_FAIL"* ]]; then exit 1; fi
exit 0
STUB
cat >"$work/bin/scp" <<'STUB'
#!/usr/bin/env bash
printf 'scp %s\n' "$*" >>"$STUB_LOG"
STUB
cat >"$work/bin/fake-verifier-python" <<'STUB'
#!/usr/bin/env bash
exit "${FAKE_VERIFIER_RC:-0}"
STUB
cat >"$work/bin/sha256sum" <<'STUB'
#!/usr/bin/env bash
# Reports the pinned archive hash for the fixture archive only; every other call goes to the real tool.
last=${!#}
if [[ ${last##*/} == fake-archive.tar ]]; then printf '%s  %s\n' "$FAKE_ARCHIVE_SHA" "$last"; exit 0; fi
if [[ -n $REAL_SHA256SUM ]]; then exec "$REAL_SHA256SUM" "$@"; fi
exec shasum -a 256 "$@"
STUB
chmod +x "$work/bin/"*
arch_pin=$(sed -n 's/^source_archive_sha=//p' "$LAUNCHER" | sort -u)
[[ $arch_pin =~ ^[0-9a-f]{64}$ ]] || { echo "FAIL: the launcher and its embedded driver do not share one source archive pin: '$arch_pin'" >&2; exit 1; }
export PATH="$work/bin:$PATH" XAVIER_HOST=stub-host STUB_LOG=$work/log REAL_SHA256SUM FAKE_ARCHIVE_SHA=$arch_pin
unset XAVIER_PYTORCH_WHEELHOUSE XAVIER_PYTORCH_SOURCE_ARCHIVE XAVIER_PYTORCH_SOURCE_MODE

run() { : >"$STUB_LOG"; "$@" >"$work/out" 2>&1 </dev/null; }

# (1) The embedded driver is byte-identical to the v2 driver resume_pytorch_cuda126_driver.sh pins; v1 (the historical job's driver) stays accepted.
RESUME=$HERE/resume_pytorch_cuda126_driver.sh
pin=$(sed -n 's/^known_driver_sha256_v2=//p' "$RESUME")
pin_v1=$(sed -n 's/^known_driver_sha256_v1=//p' "$RESUME")
have=$(awk "/<<'DRIVER'\$/ {on=1; next} /^DRIVER\$/ {on=0} on" "$LAUNCHER" | sha)
[[ -n $pin && $pin == "$have" ]] && ok 'embedded driver equals the v2 pin' || fail "embedded driver $have != v2 pin $pin"
[[ $pin_v1 == e90c8103bb9e7ffed0ba23c1962d0f366652a219a02a1e11842d69ee9c68bb12 && $pin_v1 != "$pin" ]] &&
  ok 'the historical v1 driver pin is kept' || fail "v1 pin is '$pin_v1'"
grep -q '"\$known_driver_sha256_v1")' "$RESUME" && grep -q '"\$known_driver_sha256_v2")' "$RESUME" && ok 'resume accepts exactly the v1 and v2 hashes' ||
  fail 'resume does not select on both pins'
[[ $(sed -n 's/^source_archive_sha256=//p' "$RESUME") == "$arch_pin" && $(sed -n 's/^expected=//p' "$HERE/restore_pytorch_cuda126_sources.sh") == "$arch_pin" ]] &&
  ok 'one source archive hash in launcher, driver, resume and restore script' || fail 'source archive hashes differ between the scripts'
[[ $(awk "/<<'DRIVER'\$/ {on=1; next} /^DRIVER\$/ {on=0} on" "$LAUNCHER" | grep -c '^  export ') == 7 ]] &&
  ok 'embedded driver keeps exactly 7 two-space export lines (the resume reads them)' || fail 'export line count changed: the resume tool would refuse the driver'

# (2) Online default: no UV_* on the preflight or run command line, no wheelhouse traffic.
if run env bash "$LAUNCHER"; then
  grep -q 'UV_\|wheelhouse\|SOURCE_MODE\|source-archive\|verify-archive-sha' "$STUB_LOG" && fail 'online default mentions UV_, wheelhouse or the source archive' || ok 'online default unchanged (no UV_*, no wheelhouse, no archive)'
  grep -q 'ssh .* bash /var/tmp/xavier-cuda126-stage/pytorch-sm72.AbCdEfGh/inputs/driver.sh run ' "$STUB_LOG" && ok 'online default reaches the run step' || fail 'online default did not reach run'
else fail "online default failed: $(cat "$work/out")"; fi

# (3) Refusals before any board contact.
refuse() { # name, then env assignments/command
  local name=$1; shift
  if run "$@"; then fail "$name: accepted"; else
    [[ ! -s $STUB_LOG ]] && ok "$name: refused before any ssh/scp" || fail "$name: ssh/scp was called: $(cat "$STUB_LOG")"
  fi
}
house=$work/house; mkdir "$house"
refuse 'empty variable' env XAVIER_PYTORCH_WHEELHOUSE= bash "$LAUNCHER"
refuse 'missing directory' env XAVIER_PYTORCH_WHEELHOUSE="$work/nope" bash "$LAUNCHER"
ln -s "$house" "$work/link"
refuse 'symlinked directory' env XAVIER_PYTORCH_WHEELHOUSE="$work/link" bash "$LAUNCHER"
refuse 'empty wheelhouse (real verifier)' env XAVIER_PYTORCH_WHEELHOUSE="$house" bash "$LAUNCHER"
files=$(awk -F'\t' '!/^#/ && $1 != "name" && NF == 5 {print $3}' "$HERE/pytorch-cuda126-build-wheelhouse.tsv")
n=0; for f in $files; do : >"$house/$f"; n=$((n + 1)); done
refuse 'zero-byte wheels with wrong hashes (real verifier)' env XAVIER_PYTORCH_WHEELHOUSE="$house" bash "$LAUNCHER"
ln -s /etc/hosts "$house/extra-link"
refuse 'symlink inside wheelhouse' env XAVIER_PYTORCH_WHEELHOUSE="$house" XAVIER_PYTHON="$work/bin/fake-verifier-python" bash "$LAUNCHER"
rm "$house/extra-link"; mkdir "$house/sub"
refuse 'subdirectory inside wheelhouse' env XAVIER_PYTORCH_WHEELHOUSE="$house" XAVIER_PYTHON="$work/bin/fake-verifier-python" bash "$LAUNCHER"
rmdir "$house/sub"
refuse 'verifier failure' env XAVIER_PYTORCH_WHEELHOUSE="$house" XAVIER_PYTHON="$work/bin/fake-verifier-python" FAKE_VERIFIER_RC=1 bash "$LAUNCHER"

# (4) Offline plumbing with a stub verifier (success), then a board-side verification failure.
if run env XAVIER_PYTORCH_WHEELHOUSE="$house" XAVIER_PYTHON="$work/bin/fake-verifier-python" bash "$LAUNCHER"; then
  grep -q "^scp .* -- .* stub-host:/var/tmp/xavier-cuda126-stage/pytorch-sm72.AbCdEfGh/inputs/wheelhouse/\$" "$STUB_LOG" &&
    [[ $(grep '^scp .*wheelhouse/$' "$STUB_LOG" | tr ' ' '\n' | grep -c '\.whl$') == "$n" ]] && ok "offline: $n pinned wheel names copied" || fail 'offline: wrong scp set'
  grep -q 'bash -s -- /var/tmp/xavier-cuda126-stage/pytorch-sm72.AbCdEfGh' "$STUB_LOG" && ok 'offline: board verification ran' || fail 'offline: no board verification'
  for step in preflight run; do
    grep -q "env UV_OFFLINE=1 UV_NO_INDEX=1 UV_FIND_LINKS=/var/tmp/xavier-cuda126-stage/pytorch-sm72.AbCdEfGh/inputs/wheelhouse bash .*driver.sh $step " "$STUB_LOG" &&
      ok "offline: $step runs with UV_OFFLINE/UV_NO_INDEX/UV_FIND_LINKS" || fail "offline: $step lacks the UV_* variables"
  done
else fail "offline plumbing failed: $(cat "$work/out")"; fi
if run env XAVIER_PYTORCH_WHEELHOUSE="$house" XAVIER_PYTHON="$work/bin/fake-verifier-python" STUB_FAIL='bash -s' bash "$LAUNCHER"; then
  fail 'board verification failure was ignored'
else
  grep -q 'rm -rf -- /var/tmp/xavier-cuda126-stage/pytorch-sm72.AbCdEfGh' "$STUB_LOG" && ! grep -q 'driver.sh \(preflight\|run\)' "$STUB_LOG" &&
    ok 'board verification failure: job removed, no preflight/run' || fail 'board verification failure: wrong cleanup'
fi

# (5) Source archive. A real file named fake-archive.tar gets the pinned hash from the stub sha256sum; any other name is hashed for real.
workp=$(cd "$work" && pwd -P)
printf 'fixture, not a real archive\n' >"$workp/fake-archive.tar"
printf 'other\n' >"$workp/other.tar"
ln -s "$workp/fake-archive.tar" "$workp/archive-link.tar"
mkdir "$workp/archive-dir"
refuse 'archive: empty variable' env XAVIER_PYTORCH_SOURCE_ARCHIVE= bash "$LAUNCHER"
refuse 'archive: missing file' env XAVIER_PYTORCH_SOURCE_ARCHIVE="$workp/nope.tar" bash "$LAUNCHER"
refuse 'archive: symlink' env XAVIER_PYTORCH_SOURCE_ARCHIVE="$workp/archive-link.tar" bash "$LAUNCHER"
refuse 'archive: directory' env XAVIER_PYTORCH_SOURCE_ARCHIVE="$workp/archive-dir" bash "$LAUNCHER"
refuse 'archive: wrong SHA-256' env XAVIER_PYTORCH_SOURCE_ARCHIVE="$workp/other.tar" bash "$LAUNCHER"
base_dir=/var/tmp/xavier-cuda126-stage/pytorch-sm72.AbCdEfGh
prep_sha=$(sha <"$HERE/prepare_pytorch_cuda126_sources.sh"); rest_sha=$(sha <"$HERE/restore_pytorch_cuda126_sources.sh")
if run env XAVIER_PYTORCH_SOURCE_ARCHIVE="$workp/fake-archive.tar" bash "$LAUNCHER"; then
  grep -q "^scp -q -- $workp/fake-archive.tar stub-host:$base_dir/inputs/source-archive/source-git.tar\$" "$STUB_LOG" && ok 'archive: copied to inputs/source-archive' || fail 'archive: wrong archive scp'
  grep -q "^scp -q -- .*/prepare_pytorch_cuda126_sources.sh .*/restore_pytorch_cuda126_sources.sh stub-host:$base_dir/inputs/\$" "$STUB_LOG" && ok 'archive: prepare and restore scripts staged next to the patches' ||
    fail 'archive: scripts not staged'
  grep -q "bash -s -- $base_dir verify-archive-sha $arch_pin $prep_sha $rest_sha\$" "$STUB_LOG" && ok 'archive: board verification ran with the pinned and local hashes' ||
    fail 'archive: no board verification with the expected hashes'
  for step in preflight run; do
    grep -q "env XAVIER_PYTORCH_SOURCE_MODE=archive bash $base_dir/inputs/driver.sh $step " "$STUB_LOG" && ok "archive: $step runs with XAVIER_PYTORCH_SOURCE_MODE=archive" ||
      fail "archive: $step lacks XAVIER_PYTORCH_SOURCE_MODE=archive"
  done
  grep -q 'UV_' "$STUB_LOG" && fail 'archive alone must not set UV_*' || ok 'archive alone leaves uv online'
else fail "archive plumbing failed: $(cat "$work/out")"; fi
if run env XAVIER_PYTORCH_SOURCE_ARCHIVE="$workp/fake-archive.tar" XAVIER_PYTORCH_WHEELHOUSE="$house" XAVIER_PYTHON="$work/bin/fake-verifier-python" bash "$LAUNCHER"; then
  grep -q "env UV_OFFLINE=1 UV_NO_INDEX=1 UV_FIND_LINKS=$base_dir/inputs/wheelhouse XAVIER_PYTORCH_SOURCE_MODE=archive bash $base_dir/inputs/driver.sh run " "$STUB_LOG" &&
    ok 'archive + wheelhouse: both requested on the run command' || fail 'archive + wheelhouse: wrong run command'
else fail "archive + wheelhouse failed: $(cat "$work/out")"; fi
if run env XAVIER_PYTORCH_SOURCE_ARCHIVE="$workp/fake-archive.tar" STUB_FAIL='verify-archive-sha' bash "$LAUNCHER"; then
  fail 'archive: board verification failure was ignored'
else
  grep -q "rm -rf -- $base_dir" "$STUB_LOG" && ! grep -q 'driver.sh \(preflight\|run\)' "$STUB_LOG" &&
    ok 'archive: board verification failure: job removed, no preflight/run, no online fallback' || fail 'archive: board verification failure: wrong cleanup'
fi

# (6) The embedded driver's verify_source_mode on a fixture job directory (function text extracted from the launcher).
fn=$(awk "/<<'DRIVER'\$/ {on=1; next} /^DRIVER\$/ {on=0} on" "$LAUNCHER" | awk '/^verify_source_mode\(\) \{/ {p=1} p {print} p && /^}/ {exit}')
[[ -n $fn ]] || fail 'verify_source_mode not found in the embedded driver'
smode() { # mode, then the fixture state: with-archive / hash-bad / no-scripts
  local mode=$1 state=$2 b=$workp/jobfix
  rm -rf "$b"; mkdir -p "$b/inputs"
  case $state in
    none) ;;
    with-archive | hash-bad | no-scripts)
      mkdir "$b/inputs/source-archive"; printf 'fixture\n' >"$b/inputs/source-archive/source-git.tar"
      [[ $state == no-scripts ]] || : >"$b/inputs/prepare_pytorch_cuda126_sources.sh"
      [[ $state == no-scripts ]] || : >"$b/inputs/restore_pytorch_cuda126_sources.sh" ;;
  esac
  (
    die() { echo "ERROR: $*" >&2; exit 1; }
    sha_is() { [[ $(sha <"$2") = "$1" ]] || die "SHA-256 mismatch: $2"; }
    base=$b source_mode=$mode source_archive=$b/inputs/source-archive/source-git.tar
    prepare_script=$b/inputs/prepare_pytorch_cuda126_sources.sh restore_script=$b/inputs/restore_pytorch_cuda126_sources.sh
    source_archive_sha=$(printf 'fixture\n' | sha)
    [[ $state != hash-bad ]] || source_archive_sha=$arch_pin
    eval "$fn"
    verify_source_mode
  ) >"$work/out" 2>&1
}
smode git none && ok 'driver: git mode without a staged archive passes' || fail "driver: git mode failed: $(cat "$work/out")"
smode git with-archive && fail 'driver: git mode accepted a staged archive (silent online fallback)' || ok 'driver: git mode refuses a staged archive'
smode archive with-archive && ok 'driver: archive mode with staged files and matching hash passes' || fail "driver: archive mode failed: $(cat "$work/out")"
smode archive none && fail 'driver: archive mode accepted missing files (silent fallback)' || ok 'driver: archive mode refuses missing files'
smode archive no-scripts && fail 'driver: archive mode accepted missing scripts' || ok 'driver: archive mode refuses missing scripts'
smode archive hash-bad && fail 'driver: archive mode accepted a wrong hash' || ok 'driver: archive mode refuses a wrong hash'
smode bogus none && fail 'driver: unknown mode accepted' || ok 'driver: unknown mode refused'
smode '' none && fail 'driver: empty mode accepted' || ok 'driver: empty mode refused'

((fails == 0)) && echo 'PASS: build_pytorch_cuda126.sh wheelhouse and source-archive modes' || { echo "$fails check(s) failed" >&2; exit 1; }
