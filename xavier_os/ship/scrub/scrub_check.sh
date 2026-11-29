#!/usr/bin/env bash
# scrub_check.sh - privacy / secret / NVIDIA-blob scan of a directory (or of a git history) before ANY export of this repo.
# Why   : an export (tarball, release, public repo) must carry no credential, key, host/user identity, address, serial, token or
#         NVIDIA-derived binary (docs/ship/SCRUB.md is the policy). This tool is read-only: it never modifies, uploads or deletes anything.
#         It never prints a matched secret: every value is masked to its first 2 characters and its length (ab..(12)); only
#         file:line, class and the mask are reported. Exit status 1 = findings, so it can gate an export script.
# Usage : scrub_check.sh [options] DIR            scan the working tree below DIR (all files, ignored ones are reported, not read)
#         scrub_check.sh --history [options] REPO report the COMMITS of a git repository that touched each class (ids only, never values)
#         scrub_check.sh --self-test              synthetic fixtures prove every class is caught, masked and allowlistable
#         scrub_check.sh --list-classes           print the class table (id, severity, description)
#   --allowlist FILE   intentional placeholders (default: allowlist.txt next to this script; the allowlist itself is never scanned)
#   --no-allowlist     report everything (used by the self-test and to size the real problem)
#   --literals FILE    extra known secret strings, one per line (e.g. a password): searched as fixed strings in the tree, or with
#                      --history in every commit (git grep -l); class LITERAL; the file is read, never echoed
#   --max-size BYTES   BIG_FILE threshold (default 1048576)
#   --summary          counts per class plus the 6 busiest locations per class instead of every finding
#   --history-full     with --history: list every commit id per class (default: oldest 3, newest 3 and the count)
#   --check-allowlist  validate the allowlist and exit
#   -h, --help
# Allowlist format (one rule per line, '#' comments, fields split on whitespace, PATTERN = rest of line):
#   CLASS KIND PATTERN       CLASS = class id or *;  KIND = value (exact, case-insensitive match of the found text)
#                            | prefix | regex (POSIX ERE matched against the whole value, no {n} intervals) | path (glob, * crosses /)
#   e.g.   PRIVATE_IP prefix 10.1.       MAC regex 00:00:5e:00:53:[0-9a-f][0-9a-f]      EMAIL path docs/upstream/*
# Exit  : 0 clean (or self-test passed), 1 findings (or self-test failed), 2 usage / unreadable input.
# Needs : bash >= 4, find, grep (BSD or GNU, -E -o -I), awk (POSIX), od, git (only for ignored-file / --history checks), xargs.
# Owner : ShipLicense. Classes and policy: docs/ship/SCRUB.md. Regexes are written so this file does not match itself (klet[o]r, ...).
set -euo pipefail
export LC_ALL=C

if ((BASH_VERSINFO[0] < 4)); then echo "scrub_check: bash >= 4 required (found $BASH_VERSION)" >&2; exit 2; fi

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
self=$here/$(basename "${BASH_SOURCE[0]}")
DEFAULT_ALLOW=$here/allowlist.txt

# ---- class table -------------------------------------------------------------------------------------------------------------------
# cls ID SEVERITY FLAGS REGEX DESCRIPTION   (FLAGS: i = case-insensitive, t = trim non-alphanumeric edges of the match)
CLS_ID=() CLS_SEV=() CLS_FLAGS=() CLS_RE=() CLS_DESC=()
cls() { CLS_ID+=("$1"); CLS_SEV+=("$2"); CLS_FLAGS+=("$3"); CLS_RE+=("$4"); CLS_DESC+=("$5"); }

cls PRIVATE_KEY crit  ''  '-----BEGIN ([A-Z0-9]+ )*PRIVATE KEY( BLOCK)?-----' 'private key block (PEM / OpenSSH / PGP)'
cls TOKEN       crit  t   'hf_[A-Za-z0-9]{30,}|gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{40,}|(AKIA|ASIA)[0-9A-Z]{16}|xox[abprs]-[A-Za-z0-9-]{10,}|(^|[^A-Za-z0-9_-])sk-[A-Za-z0-9]{32,}|tskey-[a-z]*-?[A-Za-z0-9]{10,}|glpat-[A-Za-z0-9_-]{20,}|nvapi-[A-Za-z0-9_-]{30,}|AIza[0-9A-Za-z_-]{35}|eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}|Authorization:[[:space:]]*(Bearer|Basic)[[:space:]]+[A-Za-z0-9._=+/-]{20,}' 'API / access token (Hugging Face, GitHub, AWS, Slack, Tailscale, GitLab, NVIDIA, JWT, bearer header)'
cls PASSWORD    high  it  '(^|[^A-Za-z0-9_$])((pass(word|wd|phrase)|pwd)[A-Za-z_]{0,12}[[:space:]]*[:=][[:space:]]*[^[:space:]<$({\[,;]{5,}|pass(word|wd) fallback[^`]{0,12}`[^`]+`|[A-Za-z0-9_]+:[^[:space:]]{4,}[[:space:]]*\|[[:space:]]*(sudo[[:space:]]+)?chpasswd|sshpass[[:space:]]+-p[[:space:]]*[^[:space:]$]{3,})' 'literal password / credential pair in text'
cls PASSWORD_HASH high  ''  '\$(1|5|6|y|2[aby])\$[./A-Za-z0-9,$-]{1,40}\$[./A-Za-z0-9]{20,}' 'crypt/yescrypt password hash (shadow line)'
cls SSH_PUBKEY  high  ''  '(ssh-(ed25519|rsa|dss)|ecdsa-sha2-nistp[0-9]+|sk-ssh-ed25519@openssh\.com) AAAA[0-9A-Za-z+/]{20,}' 'ssh public key (identifies the owner; authorized_keys / known_hosts material)'
cls HOSTKEY_FP  med   t   'SHA256:[A-Za-z0-9+/]{43}([^A-Za-z0-9+/=]|$)' 'ssh host / key fingerprint (43 base64 characters, not a hex hash)'
cls CERT_PEM    med   ''  '-----BEGIN (TRUSTED )?CERTIFICATE( REQUEST)?-----' 'X.509 certificate (module-signing / TLS: identifies the signer)'
cls CLOUD_ID    med   i   '[A-Za-z0-9-]+\.ts\.net|trycloudflare\.com|cfargotunnel\.com|[A-Za-z0-9-]+\.cloudflareaccess\.com|(account|zone|tunnel)[_-]?id[[:space:]]*[:=][[:space:]]*[0-9a-f]{32}' 'Cloudflare / Tailscale identifier'
cls SERIAL_ID   high  i   '(serial[ _-]?(number|no)|boardserial|ecid|chip[ _-]?id)[[:space:]]*[:=][[:space:]]*(0x)?[0-9A-Za-z]{8,}' 'device serial number / ECID / chip id'
cls MAC         med   t   '(^|[^0-9A-Fa-f:])([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}([^0-9A-Fa-f:]|$)|mac-address[[:space:]]*=[[:space:]]*\[[0-9A-Fa-f ]{17}\]' 'MAC address (48:b0:2d is the OUI of this board)'
cls PRIVATE_IP  med   t   '(^|[^0-9.])(10(\.[0-9]{1,3}){3}|192\.168(\.[0-9]{1,3}){2}|172\.(1[6-9]|2[0-9]|3[01])(\.[0-9]{1,3}){2}|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])(\.[0-9]{1,3}){2})([^0-9]|$)' 'private / CGNAT IPv4 address (RFC 1918, 100.64/10)'
cls HOSTNAME    med   i   'par1-dgxspark[a]tom|mia[b]i' 'our machine names (board, build host)'
cls USERNAME    med   i   'klet[o]r|chenco_ad[m]|/Users/[A-Za-z0-9._-]+|/home/[A-Za-z0-9._-]+' 'account names and home-directory paths'
cls UUID        low   t   '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}' 'UUID / PARTUUID / GUID (our disks, or a public constant that needs an allowlist entry)'
cls EMAIL       low   i   '[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}' 'e-mail address'
cls SSH_KEYPATH low   ''  '\.ssh/id_[A-Za-z0-9_]+' 'names of private key files (reveals the owner key naming)'

# file-level classes (no regex): id, severity, description
FILE_CLASSES=(
  'SECRET_FILE|crit|file whose NAME says secret (pem key p12 id_* known_hosts authorized_keys .env serial-password signing_key ...)'
  'BINARY_BLOB|high|binary or archive by magic bytes / extension (ELF, ar, gz, xz, zst, zip, deb, dtb, gguf ...): NVIDIA-derived bytes must never ship'
  'NVIDIA_NAME|high|file named like NVIDIA userland or firmware (libcuda, libnvrm, libnvidia, nvgpu, gv11b, tegra19x, nvidia-l4t, *.deb)'
  'BIG_FILE|med|file larger than --max-size'
  'MEDIA|med|image / pdf (screenshots show hostnames, addresses, TV): manual review, allowlist per file once reviewed'
  'SCRATCH|med|scratch / tool state directory or file (.omo .codegraph .venv node_modules __pycache__ .DS_Store ...)'
  'IGNORED_PRESENT|med|path that .gitignore excludes but exists locally (not descended into; never part of an export)'
  'GIT_DIR|high|a .git directory inside the tree (full history incl. everything ever committed)'
  'ODD_PATH|low|path containing a colon or newline (cannot be reported unambiguously; skipped)'
  'SYMLINK_OUT|med|symlink pointing outside the tree (absolute or escaping ../)'
)

class_known() {
  local c=$1 i f
  [[ $c == '*' || $c == LITERAL ]] && return 0
  for i in "${CLS_ID[@]}"; do [[ $i == "$c" ]] && return 0; done
  for f in "${FILE_CLASSES[@]}"; do [[ ${f%%|*} == "$c" ]] && return 0; done
  return 1
}

# scratch / tool state names that must not be in an export (pruned, reported once)
SCRATCH_NAMES=(.omo .codegraph .venv venv node_modules __pycache__ .pytest_cache .idea .vscode .DS_Store .terraform .ruff_cache .mypy_cache)

# ---- helpers -----------------------------------------------------------------------------------------------------------------------
die() { echo "scrub_check: $*" >&2; exit 2; }
usage() { sed -n '2,/^set -euo/p' "$self" | grep '^#' | sed 's/^# \{0,1\}//'; }

T=
cleanup() { [[ -n $T && -d $T ]] && rm -rf "$T"; return 0; }
trap cleanup EXIT

# glob (PATTERN, * crosses /, ? = any char) -> anchored ERE
glob2re() {
  local g=$1 out= c i
  for ((i = 0; i < ${#g}; i++)); do
    c=${g:i:1}
    case $c in
      '*') out+='.*' ;;
      '?') out+='.' ;;
      '.' | '+' | '(' | ')' | '[' | ']' | '{' | '}' | '|' | '^' | '$' | '\') out+="\\$c" ;;
      *) out+=$c ;;
    esac
  done
  printf '^%s$' "$out"
}

# load_allowlist FILE -> $T/allow.spec  (class TAB kind TAB pattern); validates
load_allowlist() {
  local f=$1 n=0 line cl kd pat
  : >"$T/allow.spec"
  [[ $f == none ]] && return 0
  [[ -r $f ]] || die "allowlist not readable: $f"
  while IFS= read -r line || [[ -n $line ]]; do
    n=$((n + 1))
    line=${line%%$'\r'}
    [[ $line =~ ^[[:space:]]*(#|$) ]] && continue
    read -r cl kd pat <<<"$line"
    [[ -n ${pat:-} ]] || die "$f:$n: need 'CLASS KIND PATTERN'"
    class_known "$cl" || die "$f:$n: unknown class '$cl' (see --list-classes)"
    case $kd in
      value | prefix | regex) ;;
      path) pat=$(glob2re "$pat") ;;
      *) die "$f:$n: unknown kind '$kd' (value|prefix|regex|path)" ;;
    esac
    printf '%s\t%s\t%s\n' "$cl" "$kd" "$pat" >>"$T/allow.spec"
  done <"$f"
}

# FILTER: stdin 'path:line:value' -> 'CLASS TAB path TAB line TAB shown' minus allowlisted; -v cls= mask=0|1 trim=0|1 spec=FILE
FILTER_AWK='
function lc(s) { return tolower(s) }
BEGIN {
  n = 0
  while ((getline line < spec) > 0) { split(line, p, "\t"); n++; ac[n] = p[1]; ak[n] = p[2]; ap[n] = p[3] }
  close(spec)
}
function allowed(c, path, val,   i, v) {
  v = lc(val)
  for (i = 1; i <= n; i++) {
    if (ac[i] != "*" && ac[i] != c) continue
    if (ak[i] == "value") { if (v == lc(ap[i])) return 1 }
    else if (ak[i] == "prefix") { if (index(v, lc(ap[i])) == 1) return 1 }
    else if (ak[i] == "regex") { if (v ~ ("^(" lc(ap[i]) ")$")) return 1 }
    else if (ak[i] == "path") { if (path ~ ap[i]) return 1 }
  }
  return 0
}
{
  p1 = index($0, ":"); path = substr($0, 1, p1 - 1); rest = substr($0, p1 + 1)
  p2 = index(rest, ":"); ln = substr(rest, 1, p2 - 1); val = substr(rest, p2 + 1)
  if (trim == 1) { gsub(/^[^0-9A-Za-z]+/, "", val); gsub(/[^0-9A-Za-z]+$/, "", val) }
  if (val == "") next
  sub(/^\.\//, "", path)
  if (allowed(cls, path, val)) next
  shown = (mask == 1) ? substr(val, 1, 2) ".." "(" length(val) ")" : val
  printf "%s\t%s\t%s\t%s\n", cls, path, ln, shown
}'

emit() { # emit CLASS MASK TRIM   (stdin: path:line:value)
  awk -v cls="$1" -v mask="$2" -v trim="$3" -v spec="$T/allow.spec" "$FILTER_AWK" >>"$T/findings.tsv"
}

severity_of() {
  local c=$1 i f
  for ((i = 0; i < ${#CLS_ID[@]}; i++)); do [[ ${CLS_ID[i]} == "$c" ]] && { echo "${CLS_SEV[i]}"; return; }; done
  for f in "${FILE_CLASSES[@]}"; do [[ ${f%%|*} == "$c" ]] && { f=${f#*|}; echo "${f%%|*}"; return; }; done
  echo crit  # LITERAL
}

# file-name predicates (case-insensitive)
is_secret_name() {
  local b=$1 r=1
  shopt -s nocasematch
  case $b in
    *.pem | *.key | *.p12 | *.pfx | *.jks | *.keystore | *.kdbx | *.der | *.crt | *.cer | *.gpg | id_rsa* | id_ed25519* | id_ecdsa* | id_dsa* | \
      known_hosts* | authorized_keys* | .env | .env.* | .netrc | .pgpass | .htpasswd | *serial-password* | signing_key* | *modsign* | \
      credentials* | *.tfstate | *secret* | *passwd* ) r=0 ;;
  esac
  shopt -u nocasematch
  return $r
}
is_nvidia_name() {
  local b=$1 r=1
  shopt -s nocasematch
  case $b in
    libcuda* | libnvrm* | libnvidia* | libnvos* | libnvdc* | libnvgpu* | libnvmap* | libnvcuvid* | libnvscic* | libnvsci* | nvgpu*.ko* | nvmap*.ko* | \
      gv11b* | tegra19x* | tegra21x* | nvidia-l4t-* | *_l4t_* | *.deb | libnvbuf* | libnvfnc* | libnvll* | libnvwinsys* | nvhost* | tegra_xusb* | *xusb*.bin | \
      jetson_linux_r* | tegra_linux_sample* | public_sources* ) r=0 ;;
  esac
  shopt -u nocasematch
  return $r
}
blob_by_name() {
  local b=$1 r=1
  shopt -s nocasematch
  case $b in
    *.deb | *.rpm | *.so | *.so.* | *.ko | *.ko.* | *.bin | *.img | *.dtb | *.dtbo | *.tbz2 | *.tgz | *.tar | *.tar.* | *.gz | *.xz | *.zst | *.bz2 | \
      *.zip | *.7z | *.rar | *.iso | *.a | *.o | *.elf | *.gguf | *.safetensors | *.pt | *.onnx | *.apk | *.pkg.tar* | \
      *.whl | *.engine | *.plan | *.cubin | *.fatbin | *.fw | *.ucode | vmlinux* | uimage | image | image-[0-9]*) r=0 ;;
  esac
  shopt -u nocasematch
  return $r
}
media_by_name() {
  local b=$1 r=1
  shopt -s nocasematch
  case $b in *.png | *.jpg | *.jpeg | *.gif | *.webp | *.bmp | *.tif | *.tiff | *.svg | *.pdf | *.heic | *.mp4 | *.mov | *.webm) r=0 ;; esac
  shopt -u nocasematch
  return $r
}

magic_kind() { # magic_kind HEX4 -> kind or empty
  case $1 in
    7f454c46) echo ELF ;;
    1f8b08*) echo gzip ;;
    28b52ffd) echo zstd ;;
    fd377a58) echo xz ;;
    425a68*) echo bzip2 ;;
    504b0304) echo zip ;;
    213c6172) echo ar ;;
    377abcaf) echo 7z ;;
    52617221) echo rar ;;
    d00dfeed) echo dtb ;;
    53514c69) echo sqlite ;;
    89504e47 | ffd8ff* | 47494638 | 25504446) echo media ;;
    *) echo ;;
  esac
}

# apply_prune: stdin = relative paths, stdout = those not below / equal to an entry of $T/prune.lst
apply_prune() {
  awk -v prune="$T/prune.lst" '
    BEGIN { while ((getline l < prune) > 0) { if (l != "") { np++; pr[np] = l } } }
    { for (i = 1; i <= np; i++) { e = pr[i]; if (substr(e, length(e)) == "/") { if (index($0, e) == 1) next } else if ($0 == e) next }
      print }'
}

# ---- tree scan ---------------------------------------------------------------------------------------------------------------------
scan_tree() {
  local dir=$1 allow=$2 literals=${3:-}
  [[ -d $dir ]] || die "not a directory: $dir"
  dir=$(cd "$dir" && pwd)
  local abs_allow=
  if [[ $allow != none && -e $allow ]]; then abs_allow=$(cd "$(dirname "$allow")" && pwd)/$(basename "$allow"); fi
  if [[ -n $literals && -e $literals ]]; then literals=$(cd "$(dirname "$literals")" && pwd)/$(basename "$literals"); fi
  T=$(mktemp -d "${TMPDIR:-/tmp}/scrub.XXXXXX")
  load_allowlist "$allow"
  : >"$T/findings.tsv"
  cd "$dir"

  # 1. prune list: scratch names, .git, git-ignored paths
  local names=() n
  names+=(-name .git)
  for n in "${SCRATCH_NAMES[@]}"; do names+=(-o -name "$n"); done
  find . \( "${names[@]}" \) -prune -print | LC_ALL=C sort >"$T/pruned.raw" || true
  : >"$T/prune.lst"
  local p
  while IFS= read -r p; do
    p=${p#./}
    case ${p##*/} in
      .git) printf '%s:0:%s\n' "$p" "history of every commit" | emit GIT_DIR 0 0 ;;
      *) printf '%s:0:%s\n' "$p" "tool state" | emit SCRATCH 0 0 ;;
    esac
    printf '%s/\n%s\n' "$p" "$p" >>"$T/prune.lst"
  done <"$T/pruned.raw"
  if [[ -e .git ]] && command -v git >/dev/null 2>&1 && git rev-parse --show-toplevel >/dev/null 2>&1 && [[ $(git rev-parse --show-prefix) == '' ]]; then
    git ls-files -o -i --exclude-standard --directory 2>/dev/null | while IFS= read -r p; do
      printf '%s:0:%s\n' "${p%/}" "ignored by .gitignore" | emit IGNORED_PRESENT 0 0
      printf '%s\n' "$p" >>"$T/prune.lst"
      [[ $p == */ ]] || printf '%s/\n' "$p" >>"$T/prune.lst"
    done || true
  fi

  # 2. file list minus pruned
  find . -type f -print | sed 's|^\./||' | LC_ALL=C sort >"$T/all.raw"
  apply_prune <"$T/all.raw" >"$T/all.lst"
  # the allowlist file itself is never scanned
  if [[ -n $abs_allow && $abs_allow == "$dir"/* ]]; then
    local rel=${abs_allow#"$dir"/}
    grep -vxF -- "$rel" "$T/all.lst" >"$T/all2.lst" || true
    mv "$T/all2.lst" "$T/all.lst"
  fi
  # odd paths (colon/newline can not be reported unambiguously)
  grep ':' "$T/all.lst" | while IFS= read -r p; do printf '%s:0:%s\n' "${p//:/_}" "colon in path, skipped" | emit ODD_PATH 0 0; done || true
  grep -v ':' "$T/all.lst" >"$T/scan.lst" || true
  mv "$T/scan.lst" "$T/all.lst"

  # 3. symlinks pointing out of the tree
  local l tgt dd k up
  find . -type l -print | sed 's|^\./||' | apply_prune | while IFS= read -r l; do
    tgt=$(readlink "$l" || true)
    dd=${l%/*}; [[ $dd == "$l" ]] && dd=
    up=0
    if [[ $tgt == /* ]]; then up=1
    else
      k=${tgt}; local cnt=0
      while [[ $k == ../* ]]; do cnt=$((cnt + 1)); k=${k#../}; done
      local depth=0
      if [[ -n $dd ]]; then local tmp=${dd//[^\/]/}; depth=$((${#tmp} + 1)); fi
      ((cnt > depth)) && up=1
    fi
    ((up)) && printf '%s:0:%s\n' "$l" "symlink out of tree" | emit SYMLINK_OUT 0 0
  done || true

  [[ -s $T/all.lst ]] || { finish_report "$dir"; return; }
  tr '\n' '\0' <"$T/all.lst" >"$T/all.nul"

  # 4. text files = files grep treats as text; the rest is binary (or empty)
  ( xargs -0 grep -lI -e '' <"$T/all.nul" 2>/dev/null || true ) | LC_ALL=C sort >"$T/text.lst"
  LC_ALL=C comm -23 "$T/all.lst" "$T/text.lst" >"$T/bin.lst"
  tr '\n' '\0' <"$T/text.lst" >"$T/text.nul"

  # 5. file-level classes
  local f b hex kind sz
  while IFS= read -r f; do
    b=${f##*/}
    is_secret_name "$b" && printf '%s:0:%s\n' "$f" "name" | emit SECRET_FILE 0 0
    is_nvidia_name "$b" && printf '%s:0:%s\n' "$f" "name" | emit NVIDIA_NAME 0 0
    if media_by_name "$b"; then printf '%s:0:%s\n' "$f" "media" | emit MEDIA 0 0
    elif blob_by_name "$b"; then printf '%s:0:%s\n' "$f" "extension" | emit BINARY_BLOB 0 0; fi
  done <"$T/all.lst"
  while IFS= read -r f; do
    [[ -s $f ]] || continue
    hex=$(od -An -tx1 -N4 "$f" 2>/dev/null | tr -d ' \n' || true)
    kind=$(magic_kind "$hex")
    if [[ $kind == media ]]; then printf '%s:0:%s\n' "$f" "media (magic)" | emit MEDIA 0 0
    elif [[ -n $kind ]]; then printf '%s:0:%s\n' "$f" "magic $kind" | emit BINARY_BLOB 0 0
    elif ! blob_by_name "${f##*/}" && ! media_by_name "${f##*/}"; then printf '%s:0:%s\n' "$f" "binary data" | emit BINARY_BLOB 0 0; fi
  done <"$T/bin.lst"
  find . -type f -size +"${MAX_SIZE}c" -print | sed 's|^\./||' | LC_ALL=C sort >"$T/big.lst" || true
  grep -Fxf "$T/all.lst" "$T/big.lst" 2>/dev/null | while IFS= read -r f; do
    sz=$(wc -c <"$f" | tr -d ' ')
    printf '%s:0:size=%s\n' "$f" "$sz" | emit BIG_FILE 0 0
  done || true

  # 6. content classes
  local i opt trim
  if [[ -s $T/text.nul ]]; then
    for ((i = 0; i < ${#CLS_ID[@]}; i++)); do
      opt=-IEonH; [[ ${CLS_FLAGS[i]} == *i* ]] && opt=-IEonHi
      trim=0; [[ ${CLS_FLAGS[i]} == *t* ]] && trim=1
      ( xargs -0 grep "$opt" -e "${CLS_RE[i]}" <"$T/text.nul" 2>/dev/null || true ) | emit "${CLS_ID[i]}" 1 "$trim"
    done
    if [[ -n $literals ]]; then
      [[ -r $literals ]] || die "literals file not readable: $literals"
      awk 'NF' "$literals" >"$T/lit.pat"
      if [[ -s $T/lit.pat ]]; then
        ( xargs -0 grep -IFonH -f "$T/lit.pat" <"$T/text.nul" 2>/dev/null || true ) | emit LITERAL 1 0
      fi
    fi
  fi
  finish_report "$dir"
}

SUMMARY=0
finish_report() {
  local dir=$1 total
  total=$(wc -l <"$T/findings.tsv" | tr -d ' ')
  echo "scrub_check: scanned $(wc -l <"$T/all.lst" | tr -d ' ') files below ${dir##*/} (values are masked: first 2 chars + length)"
  if ((total)); then
    if ((SUMMARY)); then :; else
      LC_ALL=C sort -t "$(printf '\t')" -k1,1 -k2,2 -k3,3n "$T/findings.tsv" | awk -F '\t' '{ printf "%s:%s  [%s]  %s\n", $2, $3, $1, $4 }'
    fi
    echo
    echo "CLASS            SEV   FINDINGS  FILES"
    awk -F '\t' '{ c[$1]++; k = $1 SUBSEP $2; if (!(k in s)) { s[k] = 1; f[$1]++ } } END { for (x in c) printf "%s\t%d\t%d\n", x, c[x], f[x] }' "$T/findings.tsv" |
      LC_ALL=C sort | while IFS=$'\t' read -r c n fl; do printf '%-16s %-5s %8d  %5d\n' "$c" "$(severity_of "$c")" "$n" "$fl"; done
    if ((SUMMARY)); then
      echo
      echo "busiest locations per class (top 2 path components : findings)"
      awk -F '\t' '{ na = split($2, a, "/"); loc = a[1]; if (na > 2) loc = loc "/" a[2]; k = $1 "\t" loc; c[k]++ } END { for (k in c) printf "%s\t%d\n", k, c[k] }' "$T/findings.tsv" |
        LC_ALL=C sort -t "$(printf '\t')" -k1,1 -k3,3nr | awk -F '\t' '{ if (cnt[$1]++ < 6) printf "  %-16s %-48s %d\n", $1, $2, $3 }'
    fi
    echo
    echo "scrub_check: FAIL - $total finding(s) (see docs/ship/SCRUB.md; allowlist only intentional placeholders)"
    return 1
  fi
  echo "scrub_check: PASS - no findings"
  return 0
}

# ---- history scan ------------------------------------------------------------------------------------------------------------------
HISTORY_FULL=0
scan_history() {
  local repo=$1 literals=${2:-} i opt ids cnt oldest newest f
  command -v git >/dev/null || die "git not found"
  git -C "$repo" rev-parse --git-dir >/dev/null 2>&1 || die "not a git repository: $repo"
  T=$(mktemp -d "${TMPDIR:-/tmp}/scrub.XXXXXX")
  local total
  total=$(git -C "$repo" rev-list --all | wc -l | tr -d ' ')
  echo "scrub_check --history: $total commits on all refs; ids of commits whose diff adds or removes a match (values are never printed)"
  printf '%-16s %-5s %7s  %s\n' CLASS SEV COMMITS IDS
  local any=0
  for ((i = 0; i < ${#CLS_ID[@]}; i++)); do
    opt=(); [[ ${CLS_FLAGS[i]} == *i* ]] && opt=(-i)
    git -C "$repo" log --all "${opt[@]+"${opt[@]}"}" -G"${CLS_RE[i]}" --format=%h >"$T/ids" 2>/dev/null || true
    cnt=$(wc -l <"$T/ids" | tr -d ' ')
    ((cnt)) && any=1
    if ((HISTORY_FULL || cnt <= 6)); then ids=$(tr '\n' ' ' <"$T/ids")
    else oldest=$(tail -n 3 "$T/ids" | tr '\n' ' '); newest=$(head -n 3 "$T/ids" | tr '\n' ' '); ids="oldest: ${oldest}| newest: ${newest}"; fi
    printf '%-16s %-5s %7d  %s\n' "${CLS_ID[i]}" "${CLS_SEV[i]}" "$cnt" "$ids"
  done
  # added files with secret / NVIDIA / blob names, and big blobs anywhere in history (names + commit ids only)
  echo
  echo "files ADDED in history whose name is secret-like, NVIDIA-like or a binary (commit  path)"
  local c= line
  git -C "$repo" log --all --diff-filter=A --name-only --format='C %h' 2>/dev/null | while IFS= read -r line; do
    if [[ $line == 'C '* ]]; then c=${line#C }; continue; fi
    [[ -z $line ]] && continue
    f=${line##*/}
    if is_secret_name "$f" || is_nvidia_name "$f" || blob_by_name "$f"; then printf '  %s  %s\n' "$c" "$line"; fi
  done | LC_ALL=C sort -u | head -n 60
  echo
  echo "blobs larger than ${MAX_SIZE} bytes anywhere in history (size  path)"
  git -C "$repo" rev-list --objects --all 2>/dev/null | git -C "$repo" cat-file --batch-check='%(objecttype) %(objectsize) %(rest)' 2>/dev/null |
    awk -v m="$MAX_SIZE" '$1 == "blob" && $2 + 0 > m + 0 { s = $2; $1 = ""; $2 = ""; sub(/^  /, ""); printf "  %s  %s\n", s, $0 }' | LC_ALL=C sort -u | head -n 40
  if [[ -n $literals ]]; then
    [[ -r $literals ]] || die "literals file not readable: $literals"
    awk 'NF' "$literals" >"$T/lit.pat"
    echo
    echo "LITERAL (strings from the literals file) - commits and paths that contain any of them"
    if [[ -s $T/lit.pat ]]; then
      git -C "$repo" rev-list --all >"$T/revs"
      # shellcheck disable=SC2046
      ( git -C "$repo" grep -l -F -f "$T/lit.pat" $(cat "$T/revs") 2>/dev/null || true ) | awk -F: '{ c[$1]++; if (!(($1 SUBSEP $2) in s)) { s[$1 SUBSEP $2] = 1; p[$1] = p[$1] " " $2 } } END { for (k in c) printf "  %s %s\n", substr(k, 1, 10), p[k] }' | LC_ALL=C sort | head -n 80
    fi
  fi
  ((any)) && return 1
  return 0
}

# ---- self-test ---------------------------------------------------------------------------------------------------------------------
SELFTEST_FAILS=0
st_ok() { echo "  ok    $*"; }
st_bad() { echo "  FAIL  $*"; SELFTEST_FAILS=$((SELFTEST_FAILS + 1)); }

self_test() {
  local fx out rc cl s v
  fx=$(mktemp -d "${TMPDIR:-/tmp}/scrub-selftest.XXXXXX")
  # shellcheck disable=SC2064
  trap "rm -rf '$fx'" RETURN
  local R=$fx/repo
  mkdir -p "$R/docs" "$R/dir with space" "$R/.omo"
  echo "scrub_check self-test (fixtures are synthetic and assembled at run time, in $fx)"

  # values (assembled from parts: this file must not match itself)
  local fx_key fx_pub fx_fp fx_cert fx_pw fx_hash fx_tok1 fx_tok2 fx_tok3 fx_cf fx_ser fx_mac fx_ip1 fx_ip2 fx_ip3 fx_host1 fx_host2 fx_u1 fx_u2 fx_u3 fx_u4 fx_uuid fx_mail fx_kp
  fx_key="-----BEGIN ""OPENSSH PRIVATE KEY-----"
  fx_pub="ssh-ed""25519 AAAAC3NzaC1lZDI1NTE5AAAAIFAKEFAKEFAKEFAKEFAKEFAKEFAKEFAKEFAKEFAKEFAKE"
  fx_fp="SHA""256:abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQ"
  fx_cert="-----BEGIN ""CERTIFICATE-----"
  fx_pw="pass""word=hunter2hunter2"
  fx_hash='$6''$saltsalt$abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789'
  fx_tok1="hf""_abcdefghijklmnopqrstuvwxyzABCDEF12"
  fx_tok2="gh""p_abcdefghijklmnopqrstuvwxyzABCDEF123456"
  fx_tok3="AK""IAABCDEFGHIJKLMNOP"
  fx_cf="my-node.tail123456.ts"".net"
  fx_ser="serial""_number=ABC1234567890"
  fx_mac="48:b0:2d"":11:22:33"
  fx_ip1="192.168"".7.77"
  fx_ip2="10.20"".30.40"
  fx_ip3="172.20"".1.9"
  fx_host1="par1-dgx""sparkatom"
  fx_host2="mia""bi"
  fx_u1="klet""or"
  fx_u2="chenco_""adm"
  fx_u3="/Us""ers/jdoe"
  fx_u4="/ho""me/jdoe"
  fx_uuid="123e4567-e89b-12d3"
  fx_uuid="$fx_uuid-a456-426614174000"
  fx_mail="jane.doe""@corp-mail.test"
  fx_kp=".ssh/id""_ed25519_board"

  printf '%s\n' "$fx_key" >"$R/docs/a-key.txt"
  printf 'authorized: %s\n' "$fx_pub" >"$R/docs/b-pub.txt"
  printf 'host %s\n' "$fx_fp" >"$R/docs/c-fp.txt"
  printf '%s\n' "$fx_cert" >"$R/docs/d-cert.txt"
  printf 'login: %s\n' "$fx_pw" >"$R/docs/e-pw.txt"
  printf 'root:%s:19000:0:99999:7:::\n' "$fx_hash" >"$R/docs/f-hash.txt"
  printf 'export HF_TOKEN=%s\ntoken2 %s\naws %s\n' "$fx_tok1" "$fx_tok2" "$fx_tok3" >"$R/docs/g-tok.txt"
  printf 'tunnel at https://%s/\n' "$fx_cf" >"$R/docs/h-cf.txt"
  printf 'Serial: x\n%s\n' "$fx_ser" >"$R/docs/i-serial.txt"
  printf 'eth0 link/ether %s\n' "$fx_mac" >"$R/docs/j-mac.txt"
  printf 'ssh board@%s and (%s) and "%s"\n' "$fx_ip1" "$fx_ip2" "$fx_ip3" >"$R/docs/k-ip.txt"
  printf 'host %s and %s\n' "$fx_host1" "$fx_host2" >"$R/docs/l-host.txt"
  printf 'user %s, %s, %s, %s\n' "$fx_u1" "$fx_u2" "$fx_u3" "$fx_u4" >"$R/docs/m-user.txt"
  printf 'root=PARTUUID=%s rw\n' "$fx_uuid" >"$R/docs/n-uuid.txt"
  printf 'contact %s today\n' "$fx_mail" >"$R/docs/o-mail.txt"
  printf 'IdentityFile ~/%s\n' "$fx_kp" >"$R/docs/p-keypath.txt"
  # file-level
  printf 'x\n' >"$R/id_ed25519"
  printf '\177ELF\002\001\001\000 payload\n' >"$R/tool.dat"
  printf 'x\n' >"$R/libcuda.so.1.txt"
  printf '\211PNG\r\n\032\n' >"$R/shot.png"
  head -c 5000 /dev/zero | tr '\0' 'a' >"$R/big.txt"; printf '\n' >>"$R/big.txt"
  printf 'x\n' >"$R/.omo/state"
  printf 'x\n' >"$R/dir with space/odd:name.txt"
  ln -s /etc/hosts "$R/abs-link"
  # a clean sibling and a placeholder file (must stay silent with the allowlist)
  printf 'ssh <BOARD_USER>@<BOARD_IP>, doc net 192.0.2.10, 203.0.113.5\n' >"$R/docs/z-clean.txt"

  # --- 1. every content class fires, values are masked ---------------------------------------------------------------------------
  out=$("$self" --no-allowlist --max-size 4000 "$R" 2>&1) && rc=0 || rc=$?
  [[ $rc -eq 1 ]] && st_ok "exit status 1 on findings" || st_bad "exit status $rc, expected 1"
  for ((s = 0; s < ${#CLS_ID[@]}; s++)); do
    cl=${CLS_ID[s]}
    [[ $out == *"[$cl]"* ]] && st_ok "class $cl caught" || st_bad "class $cl NOT caught"
  done
  for s in SECRET_FILE BINARY_BLOB NVIDIA_NAME BIG_FILE MEDIA SCRATCH ODD_PATH SYMLINK_OUT; do
    [[ $out == *"[$s]"* ]] && st_ok "file-level class $s caught" || st_bad "file-level class $s NOT caught"
  done
  for v in "$fx_key" "$fx_pub" "$fx_fp" "$fx_cert" "hunter2hunter2" "$fx_hash" "$fx_tok1" "$fx_tok2" "$fx_tok3" "$fx_cf" "ABC1234567890" "$fx_mac" "$fx_ip1" "$fx_ip2" "$fx_ip3" \
    "$fx_host1" "$fx_host2" "$fx_u1" "$fx_u2" "$fx_u3" "$fx_u4" "$fx_uuid" "$fx_mail" "$fx_kp"; do
    if [[ $out == *"$v"* ]]; then st_bad "value leaked in output: ${v:0:2}..(${#v})"; else st_ok "masked: ${v:0:2}..(${#v})"; fi
  done
  [[ $out == *"hu..("* || $out == *"pa..("* ]] && st_ok "mask format is first-2-chars..(length)" || st_bad "mask format not seen"
  [[ $out == *"z-clean"* ]] && st_bad "placeholder / documentation-address file reported without any allowlist" || st_ok "<BOARD_IP>, 192.0.2.x, 203.0.113.x are not findings even without an allowlist"

  # --- 2. allowlist suppresses, placeholders and documentation addresses are silent ------------------------------------------------
  cat >"$fx/allow.txt" <<EOF
# self-test allowlist
PRIVATE_IP value $fx_ip1
PRIVATE_IP prefix 10.20.
PRIVATE_IP regex 172\.20\.[0-9.]+
MAC regex 48:b0:2d:11:[0-9a-f:]+
EMAIL path docs/o-*
USERNAME value $fx_u1
UUID value $fx_uuid
EOF
  out=$("$self" --allowlist "$fx/allow.txt" "$R" 2>&1) || true
  for s in PRIVATE_IP MAC EMAIL UUID; do
    [[ $out == *"[$s]"* ]] && st_bad "allowlist did not suppress $s" || st_ok "allowlist suppresses $s (value / prefix / regex / path kinds)"
  done
  [[ $out == *"[USERNAME]"* ]] && st_ok "allowlisting one value leaves the other usernames reported" || st_bad "USERNAME fully suppressed by a single-value rule"
  [[ $out == *"z-clean"* ]] && st_bad "placeholder / documentation-address file reported" || st_ok "<BOARD_IP>, 192.0.2.x, 203.0.113.x are not findings"
  "$self" --allowlist "$fx/allow.txt" --check-allowlist >/dev/null 2>&1 && st_ok "allowlist validates" || st_bad "allowlist validation failed"
  printf 'NOSUCH value x\n' >"$fx/bad.txt"
  "$self" --allowlist "$fx/bad.txt" --check-allowlist >/dev/null 2>&1 && st_bad "unknown class accepted" || st_ok "unknown allowlist class rejected"
  printf 'MAC wrongkind x\n' >"$fx/bad.txt"
  "$self" --allowlist "$fx/bad.txt" --check-allowlist >/dev/null 2>&1 && st_bad "unknown kind accepted" || st_ok "unknown allowlist kind rejected"

  # --- 3. clean tree passes, empty tree passes ------------------------------------------------------------------------------------
  mkdir -p "$fx/clean/sub"
  printf 'hello world\nsee <BOARD_IP> and 192.0.2.7\nuser <BOARD_USER>\n' >"$fx/clean/sub/readme.md"
  out=$("$self" --no-allowlist "$fx/clean" 2>&1) && rc=0 || rc=$?
  [[ $rc -eq 0 && $out == *PASS* ]] && st_ok "clean tree: exit 0" || st_bad "clean tree reported findings (rc=$rc)"
  mkdir -p "$fx/empty"
  out=$("$self" --no-allowlist "$fx/empty" 2>&1) && rc=0 || rc=$?
  [[ $rc -eq 0 ]] && st_ok "empty tree: exit 0" || st_bad "empty tree rc=$rc"

  # --- 4. literals ---------------------------------------------------------------------------------------------------------------
  printf 'the console string is %s here\n' "zq9-literal-secret-value" >"$fx/clean/sub/lit.txt"
  printf '%s\n\n' "zq9-literal-secret-value" >"$fx/lit.list"
  out=$("$self" --no-allowlist --literals "$fx/lit.list" "$fx/clean" 2>&1) && rc=0 || rc=$?
  [[ $rc -eq 1 && $out == *"[LITERAL]"* && $out != *"zq9-literal-secret-value"* ]] && st_ok "--literals finds the string and masks it (zq..(24))" || st_bad "--literals failed (rc=$rc)"
  rm -f "$fx/clean/sub/lit.txt"

  # --- 5. git: ignored-but-present files, .git dir, history ---------------------------------------------------------------------
  if command -v git >/dev/null 2>&1; then
    local G=$fx/gitrepo
    mkdir -p "$G/docs" "$G/venv-like"
    ( cd "$G" && git init -q . && git config user.email t@invalid && git config user.name t && printf 'secret.dat\nlocal-only/\n' >.gitignore &&
      printf 'plain\n' >docs/a.md && git add . && git commit -q -m base ) || { st_bad "git fixture failed"; return; }
    printf 'x\n' >"$G/secret.dat"; mkdir -p "$G/local-only"; printf 'x\n' >"$G/local-only/f"
    out=$("$self" --no-allowlist "$G" 2>&1) && rc=0 || rc=$?
    [[ $out == *"[IGNORED_PRESENT]"* ]] && st_ok "IGNORED_PRESENT: ignored files that exist locally are reported" || st_bad "IGNORED_PRESENT not reported"
    [[ $out == *"[GIT_DIR]"* ]] && st_ok "GIT_DIR: a .git directory in the tree is reported" || st_bad "GIT_DIR not reported"
    # history: commit a token, then remove it
    ( cd "$G" && printf 'tok %s\n' "$fx_tok2" >docs/t.md && git add docs/t.md && git commit -q -m add-token && git rm -q docs/t.md && git commit -q -m rm-token )
    local added
    added=$(cd "$G" && git log --all --format=%h --diff-filter=A -- docs/t.md | head -n 1)
    out=$("$self" --history "$G" 2>&1) && rc=0 || rc=$?
    [[ $rc -eq 1 && $out == *TOKEN* && $out == *"$added"* ]] && st_ok "--history lists the commit that introduced a token" || st_bad "--history missed the token commit (rc=$rc)"
    [[ $out == *"$fx_tok2"* ]] && st_bad "--history leaked the token" || st_ok "--history never prints the value"
    printf '%s\n' "$fx_tok2" >"$fx/hist.lit"
    out=$("$self" --history --literals "$fx/hist.lit" "$G" 2>&1) || true
    [[ $out == *"LITERAL"* && $out == *"docs/t.md"* && $out != *"$fx_tok2"* ]] && st_ok "--history --literals reports commit + path, not the string" || st_bad "--history --literals failed"
    out=$("$self" --history "$fx/clean" 2>&1) && rc=0 || rc=$?
    [[ $rc -eq 2 ]] && st_ok "--history on a non-repository: exit 2" || st_bad "--history non-repo rc=$rc"
  else
    echo "  skip  git not installed: IGNORED_PRESENT / GIT_DIR / --history not exercised"
  fi

  # --- 6. this tool, its tests and its allowlist are clean against themselves (the allowlist file is never scanned) -----------------
  out=$("$self" --allowlist "$DEFAULT_ALLOW" "$here" 2>&1) && rc=0 || rc=$?
  if [[ $rc -eq 0 ]]; then st_ok "the scrub directory itself has no findings"; else st_bad "the scrub directory has findings:"; echo "$out" | sed 's/^/        /'; fi

  echo
  if ((SELFTEST_FAILS)); then echo "scrub_check --self-test: FAIL ($SELFTEST_FAILS check(s))"; return 1; fi
  echo "scrub_check --self-test: PASS"
}

# ---- main --------------------------------------------------------------------------------------------------------------------------
ALLOW=$DEFAULT_ALLOW LITERALS= MAX_SIZE=1048576 MODE=scan DIR= CHECK_ONLY=0
while (($#)); do
  case $1 in
    --allowlist) ALLOW=${2:?--allowlist needs a file}; shift ;;
    --no-allowlist) ALLOW=none ;;
    --literals) LITERALS=${2:?--literals needs a file}; shift ;;
    --max-size) MAX_SIZE=${2:?--max-size needs bytes}; shift ;;
    --summary) SUMMARY=1 ;;
    --history) MODE=history ;;
    --history-full) HISTORY_FULL=1 ;;
    --check-allowlist) CHECK_ONLY=1 ;;
    --self-test) MODE=selftest ;;
    --list-classes)
      for ((i = 0; i < ${#CLS_ID[@]}; i++)); do printf '%-16s %-5s %s\n' "${CLS_ID[i]}" "${CLS_SEV[i]}" "${CLS_DESC[i]}"; done
      for f in "${FILE_CLASSES[@]}"; do IFS='|' read -r a b c <<<"$f"; printf '%-16s %-5s %s\n' "$a" "$b" "$c"; done
      printf '%-16s %-5s %s\n' LITERAL crit 'string from --literals (known secrets such as a password)'
      exit 0 ;;
    -h | --help) usage; exit 0 ;;
    -*) die "unknown option $1 (try --help)" ;;
    *) [[ -z $DIR ]] || die "one directory only"; DIR=$1 ;;
  esac
  shift
done

if ((CHECK_ONLY)); then
  T=$(mktemp -d "${TMPDIR:-/tmp}/scrub.XXXXXX")
  load_allowlist "$ALLOW"
  echo "allowlist OK ($(wc -l <"$T/allow.spec" | tr -d ' ') rules): $ALLOW"
  exit 0
fi

case $MODE in
  selftest) self_test ;;
  history)
    [[ -n $DIR ]] || die "--history needs a repository directory"
    scan_history "$DIR" "$LITERALS" ;;
  scan)
    [[ -n $DIR ]] || { usage >&2; exit 2; }
    scan_tree "$DIR" "$ALLOW" "$LITERALS" ;;
esac
