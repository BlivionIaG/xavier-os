#!/usr/bin/env bash
# export.sh - `xavier-os export --out DIR`: a clean, scrubbed, reproducible export of the COMMITTED source tree. SOURCED.
# Purpose: DIR/xavier-os-<version>/ (+ .tar.gz and its .sha256) holding exactly what `git ls-tree` lists at a commit, minus an exclusion list, plus a generated sanitised
#   AGENTS.md and a MANIFEST (sha256 of every exported file, the exclusion list). The result is what could be handed to another person; this tool never sends it anywhere.
# Why: an export must carry no maintainer data, no key, no NVIDIA-derived byte; it must be explainable (MANIFEST) and repeatable (two exports of one commit are bit-identical).
#   Content comes from `git archive <rev>` (committed bytes only, never the working tree or untracked files) and each exported file is re-hashed against the git object id.
#   Nothing is rewritten silently: a file is exported byte-for-byte or excluded, and every exclusion is listed. The scrub hook (scrub/scrub_check.sh, owner ShipLicense)
#   runs on the staged tree and a finding FAILS the export: no tree and no tarball are produced.
# Exclusion rules (git-style globs, one per line; ShipLicense's list is read from xavier_os/ship/manifest/export-exclude.txt when present):
#     /path       anchored at the export root        name       a file or (with trailing /) a directory at ANY depth
#     a/b/        the subtree a/b/ (anchored when it has an inner slash)       *  matches across /      !pattern   re-includes what an earlier rule excluded
#     Last matching rule wins. Matched against the paths of `git ls-tree -r <rev>`.
# Determinism: sorted paths, modes normalised to 644/755, all mtimes = the commit time, owner 0:0 numeric, tar --sort=name --owner=0 --group=0 --numeric-owner --mtime,
#   gzip -n; the MANIFEST holds no wall-clock time. Same commit + same tool versions -> identical bytes (tests/run_tests.sh proves it on a fixture repository).
# Owner: ShipInstaller.

help_export() {
  cat <<EOF
Usage: $XOS_PROG export --out DIR [--rev REV] [--name NAME] [--no-tar] [--force] [--keep-failed] [--list-rules] [--repo DIR] [--scrub-script FILE] [--exclude-file FILE]

Export the committed content of REV (default HEAD) of the repository that contains this tool to DIR/xavier-os-<version>/ and DIR/xavier-os-<version>.tar.gz.

  --out DIR        output parent directory (default ./dist; created); never inside the git work tree's tracked files by accident: dist/ is git-ignored
  --rev REV        commit-ish to export (default HEAD). Untracked and uncommitted changes are NOT exported
  --name NAME      directory name (default xavier-os-<VERSION>, VERSION = xavier_os/ship/VERSION at REV)
  --no-tar         write only the directory
  --force          replace an existing DIR/NAME
  --keep-failed    when the scrub hook fails, keep the staged tree in DIR/NAME.rejected for inspection (it still contains the findings' files)
  --list-rules     print the effective exclusion rules (built-in + manifest/export-exclude.txt + --exclude-file) and exit
  --repo DIR       export another git repository (used by the tests)
  --scrub-script F scrub tool to run (default: xavier_os/ship/scrub/scrub_check.sh of this tree; absent = the export says so in the MANIFEST and on the terminal)
  --exclude-file F additional exclusion rules, same syntax

Exit: 0 exported | 1 failed or scrub findings (nothing is left behind) | 2 usage | 3 refused (no git, dirty target, bad rev).
Nothing is uploaded, pushed or sent. A passing scrub hook is necessary, not sufficient: read the MANIFEST before sharing.
EOF
}

export_builtin_rules() {
  cat <<'EOF'
# repository meta, scratch and tool state
/AGENTS.md
.omo/
.codegraph/
.github/
.git/
.DS_Store
__pycache__/
node_modules/
.venv/
.env
.env.*
# Safety net only. What is private or out of scope is decided in xavier_os/ship/manifest/export-exclude.txt (ShipLicense); this list is read first and
# that file after it, so a '!' rule there can re-include something from here.
# keys, secrets, credentials
*.pem
*.key
*.p12
*.pfx
id_*
*secret*
*credential*
known_hosts
authorized_keys
serial-password*
signing_key*
x509.genkey
# binary / NVIDIA-derived payloads: never part of the source tree
*.deb
*.tbz2
*.tgz
*.tar
*.tar.*
*.zst
*.xz
*.gz
*.zip
*.ko
*.dtb
*.dtbo
*.img
*.gguf
*.so
*.so.*
*.a
EOF
}

# rules in RULE_PAT/RULE_NEG/RULE_SRC/RULE_CNT
export_load_rules() { # extra-file
  RULE_PAT=() RULE_NEG=() RULE_SRC=() RULE_CNT=()
  local src line neg
  local -a files=()
  files+=("builtin")
  [[ -r $XOS_SHIP/manifest/export-exclude.txt ]] && files+=("manifest:$XOS_SHIP/manifest/export-exclude.txt")
  [[ -z ${1:-} ]] || files+=("file:$1")
  local entry
  for entry in "${files[@]}"; do
    src=${entry%%:*}
    while IFS= read -r line || [[ -n $line ]]; do
      [[ $line =~ ^[[:space:]]*(#.*)?$ ]] && continue
      line=${line%"${line##*[![:space:]]}"}
      line=${line#"${line%%[![:space:]]*}"}
      neg=0
      if [[ $line == '!'* ]]; then neg=1; line=${line#!}; fi
      RULE_PAT+=("$line") RULE_NEG+=("$neg") RULE_SRC+=("$src") RULE_CNT+=(0)
    done < <(if [[ $entry == builtin ]]; then export_builtin_rules; else cat "${entry#*:}"; fi)
  done
}

# export_match PATH PATTERN
export_match() {
  local p=$1 pat=$2 d
  if [[ $pat == /* ]]; then
    pat=${pat#/}
    if [[ $pat == */ ]]; then d=${pat%/}; [[ $p == "$d"/* ]]; return; fi
    # shellcheck disable=SC2053
    [[ $p == $pat ]]
    return
  fi
  if [[ $pat == */ ]]; then
    d=${pat%/}
    if [[ $d == */* ]]; then [[ $p == "$d"/* ]]; return; fi
    [[ $p == "$d"/* || $p == */"$d"/* ]]
    return
  fi
  if [[ $pat == */* ]]; then
    # shellcheck disable=SC2053
    [[ $p == $pat ]]
    return
  fi
  # shellcheck disable=SC2053
  [[ ${p##*/} == $pat ]]
}

# export_decide PATH -> sets EXC=1/0 and EXC_RULE=index
export_decide() {
  local p=$1 i
  EXC=0 EXC_RULE=-1
  for i in "${!RULE_PAT[@]}"; do
    if export_match "$p" "${RULE_PAT[$i]}"; then
      if ((RULE_NEG[i])); then EXC=0 EXC_RULE=-1; else EXC=1 EXC_RULE=$i; fi
    fi
  done
}

export_touch_stamp() { # EPOCH -> [[CC]YY]MMDDhhmm.SS in UTC, for touch -t
  if date -u -d "@$1" +%Y%m%d%H%M.%S >/dev/null 2>&1; then date -u -d "@$1" +%Y%m%d%H%M.%S
  else date -u -r "$1" +%Y%m%d%H%M.%S; fi
}

export_sha256_stdin0() { # NUL-separated paths on stdin (relative to cwd) -> "hash  path" lines
  if xos_have sha256sum; then xargs -0 sha256sum
  else xargs -0 shasum -a 256; fi
}
export_sha256_pipe() { if xos_have sha256sum; then sha256sum; else shasum -a 256; fi | cut -d' ' -f1; }
export_files_sorted() { # cwd = the tree; regular files except the two generated lists, relative, C-locale sorted, one per line (paths never contain newlines: checked)
  find . -type f ! -name MANIFEST ! -name SHA256SUMS | sed 's|^\./||' | LC_ALL=C sort
}

export_gnu_tar() {
  if tar --version 2>/dev/null | head -n1 | grep -q 'GNU tar'; then echo tar
  elif xos_have gtar && gtar --version 2>/dev/null | head -n1 | grep -q 'GNU tar'; then echo gtar
  fi
}

export_make_tar() { # PARENT NAME EPOCH OUTFILE
  local parent=$1 name=$2 epoch=$3 outfile=$4 gtar list
  gtar=$(export_gnu_tar)
  if [[ -n $gtar ]]; then
    "$gtar" --sort=name --owner=0 --group=0 --numeric-owner --mtime="@$epoch" --format=gnu -C "$parent" -cf - "$name" | gzip -n -9 >"$outfile"
    return
  fi
  # bsdtar: the same result from an explicit sorted path list; mtimes were set on the files; no AppleDouble/xattr entries
  list=$(mktemp "${TMPDIR:-/tmp}/xos-tarlist.XXXXXX")
  (cd "$parent" && find "$name" | LC_ALL=C sort) >"$list"
  # --format gnutar: long names via GNU extension headers; the pax format would add per-file atime/ctime records (wall-clock, not reproducible)
  local -a opts=(--uid 0 --gid 0 --uname '' --gname '' --numeric-owner --no-recursion --format gnutar)
  tar --no-mac-metadata --version >/dev/null 2>&1 && opts+=(--no-mac-metadata)
  tar --no-xattrs --version >/dev/null 2>&1 && opts+=(--no-xattrs)
  COPYFILE_DISABLE=1 tar "${opts[@]}" -C "$parent" -T "$list" -cf - | gzip -n -9 >"$outfile"
  rm -f "$list"
}

EXPORT_TMP=''
export_cleanup() { [[ -z $EXPORT_TMP || ! -d $EXPORT_TMP ]] || rm -rf "$EXPORT_TMP"; }

cmd_export() {
  local out=dist rev=HEAD name='' notar=0 force=0 keepfailed=0 listrules=0 repo=$XOS_ROOT scrub='' extra=''
  while (($#)); do
    case $1 in
      -h | --help) help_export; return 0 ;;
      --out) out=${2:?--out needs a directory}; shift ;;
      --rev) rev=${2:?--rev needs a commit-ish}; shift ;;
      --name) name=${2:?--name needs a value}; shift ;;
      --no-tar) notar=1 ;;
      --force) force=1 ;;
      --keep-failed) keepfailed=1 ;;
      --list-rules) listrules=1 ;;
      --repo) repo=${2:?--repo needs a directory}; shift ;;
      --scrub-script) scrub=${2:?--scrub-script needs a file}; shift ;;
      --exclude-file) extra=${2:?--exclude-file needs a file}; shift ;;
      *) xos_usage_err "export: unknown argument $1" ;;
    esac
    shift
  done
  [[ -z $extra || -r $extra ]] || xos_die -c 2 "--exclude-file $extra is not readable"
  [[ -z $scrub || -r $scrub ]] || xos_die -c 2 "--scrub-script $scrub is not readable"
  export_load_rules "$extra"
  if ((listrules)); then
    local i
    for i in "${!RULE_PAT[@]}"; do printf '%s\t%s%s\n' "${RULE_SRC[$i]}" "$( ((RULE_NEG[i])) && echo '!')" "${RULE_PAT[$i]}"; done
    return 0
  fi
  xos_have git || xos_die -c 3 "git is required (export reads the committed tree)"
  repo=$(cd "$repo" && pwd -P)
  [[ $(cd "$(git -C "$repo" rev-parse --show-toplevel 2>/dev/null || echo /nonexistent)" 2>/dev/null && pwd -P) == "$repo" ]] || xos_die -c 3 "$repo is not the top of a git work tree"
  local commit
  commit=$(git -C "$repo" rev-parse --verify --quiet "$rev^{commit}") || xos_die -c 3 "no such commit: $rev"
  local ctime
  ctime=$(git -C "$repo" show -s --format=%ct "$commit")
  local version
  version=$(git -C "$repo" show "$commit:xavier_os/ship/VERSION" 2>/dev/null | tr -d '[:space:]' || true)
  [[ -n $version ]] || version=$XOS_VERSION
  [[ -n $name ]] || name=xavier-os-$version
  [[ $name != */* && $name != . && $name != .. ]] || xos_die -c 2 "bad --name"

  if ((DRY)); then
    xos_info "[dry-run] would export commit ${commit:0:12} of $repo to $out/$name (+ .tar.gz): ${#RULE_PAT[@]} exclusion rules, scrub hook ${scrub:-$XOS_SHIP/scrub/scrub_check.sh}; nothing is created"
    return 0
  fi
  mkdir -p "$out"
  out=$(cd "$out" && pwd)
  local final=$out/$name
  if [[ -e $final || -e $final.tar.gz ]]; then
    if ((force)); then rm -rf "$final" "$final.tar.gz" "$final.tar.gz.sha256" "$final.rejected" "$final.excluded-paths.txt"
    else xos_die -c 3 "$final (or its tarball) exists: --force replaces it"; fi
  fi

  EXPORT_TMP=$(mktemp -d "$out/.xavier-os-export.XXXXXX")
  trap export_cleanup EXIT
  local stage=$EXPORT_TMP/$name
  mkdir -p "$stage"

  # 1. the committed file list (mode, oid, path) and the exclusion decision
  local rec meta path mode oid
  local -a inc_paths=() inc_modes=() inc_oids=() exc_paths=()
  while IFS= read -r -d '' rec; do
    meta=${rec%%$'\t'*} path=${rec#*$'\t'}
    mode=${meta%% *}
    oid=${meta##* }
    [[ $path != *$'\n'* ]] || xos_die -c 3 "a committed path contains a newline: $path"
    if [[ $mode == 160000 ]]; then exc_paths+=("$path"); continue; fi   # submodule commit: no content to export
    export_decide "$path"
    if ((EXC)); then
      exc_paths+=("$path")
      RULE_CNT[EXC_RULE]=$((RULE_CNT[EXC_RULE] + 1))
    else
      inc_paths+=("$path") inc_modes+=("$mode") inc_oids+=("$oid")
    fi
  done < <(git -C "$repo" ls-tree -r -z "$commit")
  ((${#inc_paths[@]} > 0)) || xos_die -c 1 "every path of $rev is excluded: nothing to export"

  # 2. committed bytes only: git archive, then delete what is excluded
  git -C "$repo" archive --format=tar "$commit" | tar -x -C "$stage"
  local i
  if ((${#exc_paths[@]} > 0)); then
    for i in "${!exc_paths[@]}"; do printf '%s\0' "$stage/${exc_paths[$i]}"; done | xargs -0 rm -f --
  fi
  find "$stage" -depth -type d -empty -delete 2>/dev/null || true

  # 3. integrity: every exported regular file has the git object id of its tree entry (byte-exact), every symlink its target
  local -a reg_paths=() reg_oids=()
  for i in "${!inc_paths[@]}"; do
    case ${inc_modes[$i]} in
      100644 | 100755) reg_paths+=("${inc_paths[$i]}") reg_oids+=("${inc_oids[$i]}") ;;
      120000)
        [[ -L $stage/${inc_paths[$i]} ]] || xos_die -c 1 "integrity: ${inc_paths[$i]} is not a symlink in the export"
        [[ $(printf '%s' "$(readlink "$stage/${inc_paths[$i]}")" | git hash-object --stdin) == "${inc_oids[$i]}" ]] || xos_die -c 1 "integrity: symlink ${inc_paths[$i]} differs from the commit"
        ;;
      *) xos_die -c 1 "unexpected mode ${inc_modes[$i]} for ${inc_paths[$i]}" ;;
    esac
  done
  local hashes
  hashes=$(cd "$stage" && printf '%s\n' "${reg_paths[@]}" | git hash-object --no-filters --stdin-paths)
  local n=0 h
  while IFS= read -r h; do
    [[ $h == "${reg_oids[$n]}" ]] || xos_die -c 1 "integrity: ${reg_paths[$n]} differs from the committed object ($h != ${reg_oids[$n]})"
    n=$((n + 1))
  done <<<"$hashes"
  ((n == ${#reg_paths[@]})) || xos_die -c 1 "integrity: hashed $n of ${#reg_paths[@]} files"

  # 4. normalise modes; the generated sanitised AGENTS.md
  find "$stage" -type d -exec chmod 755 {} +
  for i in "${!inc_paths[@]}"; do
    case ${inc_modes[$i]} in
      100755) printf '%s\0' "$stage/${inc_paths[$i]}" ;;
    esac
  done | xargs -0 chmod 755 2>/dev/null || true
  for i in "${!inc_paths[@]}"; do
    case ${inc_modes[$i]} in
      100644) printf '%s\0' "$stage/${inc_paths[$i]}" ;;
    esac
  done | xargs -0 chmod 644 2>/dev/null || true
  local agents_src='xavier_os/ship/export/AGENTS-public.md'
  if git -C "$repo" cat-file -e "$commit:$agents_src" 2>/dev/null; then git -C "$repo" show "$commit:$agents_src" >"$stage/AGENTS.md"
  elif [[ -r $XOS_SHIP/export/AGENTS-public.md ]]; then cp "$XOS_SHIP/export/AGENTS-public.md" "$stage/AGENTS.md"; agents_src="$agents_src (from the running tool, not from the commit)"
  else printf '# AGENTS.md (public export)\n\nSee docs/ship/README.md.\n' >"$stage/AGENTS.md"; agents_src='built-in minimal stub'; fi
  chmod 644 "$stage/AGENTS.md"

  # 5. MANIFEST + SHA256SUMS (no wall-clock time anywhere)
  local rules_sha manifest=$stage/MANIFEST
  rules_sha=$(for i in "${!RULE_PAT[@]}"; do printf '%s %s\n' "${RULE_NEG[$i]}" "${RULE_PAT[$i]}"; done | export_sha256_pipe)
  local scrub_script=${scrub:-$XOS_SHIP/scrub/scrub_check.sh}
  local scrub_state='not-run (scrub_check.sh absent)'
  [[ ! -r $scrub_script ]] || scrub_state="pending ($(basename "$scrub_script") sha256 $(xos_sha256 "$scrub_script"))"
  export_write_manifest() { # scrub-state-string
    local l hh pp mm tt
    {
      printf '# xavier-os export MANIFEST. Deterministic: no wall-clock time; paths sorted (C locale); sha256 of every exported file.\n'
      printf 'name\t%s\nversion\t%s\ncommit\t%s\ncommit_time_utc\t%s\n' "$name" "$version" "$commit" "$(date -u -d "@$ctime" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -r "$ctime" +%Y-%m-%dT%H:%M:%SZ)"
      printf 'generator\txavier-os export %s\n' "$XOS_VERSION"
      printf 'exclusion_rules_sha256\t%s\n' "$rules_sha"
      printf 'generated_files\tAGENTS.md (from %s)\n' "$agents_src"
      printf 'scrub\t%s\n' "$1"
      printf 'excluded_path_count\t%d\n' "${#exc_paths[@]}"
      printf '[exclusions]\t# count<TAB>source<TAB>rule (a count of 0 = the rule matched nothing at this commit)\n'
      for i in "${!RULE_PAT[@]}"; do
        printf '%d\t%s\t%s%s\n' "${RULE_CNT[$i]}" "${RULE_SRC[$i]}" "$( ((RULE_NEG[i])) && echo '!')" "${RULE_PAT[$i]}"
      done
      printf '[files]\t# sha256<TAB>mode<TAB>size<TAB>path\n'
      (
        cd "$stage" || exit 1
        export_files_sorted | tr '\n' '\0' | export_sha256_stdin0 | while IFS= read -r l; do
          hh=${l%% *}
          pp=${l#*  }
          pp=${pp#\*}
          if [[ -x $pp ]]; then mm=755; else mm=644; fi
          printf '%s\t%s\t%s\t%s\n' "$hh" "$mm" "$(wc -c <"$pp" | tr -d ' ')" "$pp"
        done
        find . -type l | sed 's|^\./||' | LC_ALL=C sort | while IFS= read -r pp; do
          tt=$(readlink "$pp")
          printf '%s\t120000\t%d\t%s -> %s\n' "$(printf '%s' "$tt" | export_sha256_pipe)" "${#tt}" "$pp" "$tt"
        done
      )
    } >"$manifest"
  }
  export_write_manifest "$scrub_state"
  (cd "$stage" && export_files_sorted | tr '\n' '\0' | export_sha256_stdin0 >SHA256SUMS)

  # 6. the scrub hook: a finding fails the export
  local rc=0 scrub_out
  if [[ -r $scrub_script ]]; then
    scrub_out=$(bash "$scrub_script" "$stage" 2>&1) || rc=$?
    if ((rc != 0)); then
      printf '%s\n' "$scrub_out" | tail -n 40 >&2
      if ((keepfailed)); then rm -rf "$final.rejected"; mv "$stage" "$final.rejected"; xos_note "kept the rejected staging tree: $final.rejected"; fi
      xos_die -c 1 "export REFUSED: the scrub hook ($scrub_script) exited $rc; nothing was exported. Fix the finding(s), extend xavier_os/ship/manifest/export-exclude.txt, or (ShipLicense) the allowlist."
    fi
    export_write_manifest "passed ($(basename "$scrub_script") sha256 $(xos_sha256 "$scrub_script"))"
  else
    xos_warn "no scrub hook ($scrub_script): this export is NOT scrubbed; do not share it"
  fi

  # 7. fixed mtimes, then the deterministic tarball
  local stamp
  stamp=$(export_touch_stamp "$ctime")
  # modes must not depend on the exporter's umask (the generated files, directories, and the permission bits bsdtar records for symlinks)
  find "$stage" -type d -exec chmod 755 {} +
  chmod 644 "$stage/MANIFEST" "$stage/SHA256SUMS"
  find "$stage" -type l -exec chmod -h 755 {} + 2>/dev/null || true
  find "$stage" -print0 | xargs -0 touch -h -t "$stamp"
  mv "$stage" "$final"
  printf '%s\n' "${exc_paths[@]}" | LC_ALL=C sort >"$final.excluded-paths.txt"
  if ((!notar)); then
    export_make_tar "$out" "$name" "$ctime" "$final.tar.gz"
    (cd "$out" && { if xos_have sha256sum; then sha256sum "$name.tar.gz"; else shasum -a 256 "$name.tar.gz"; fi; } >"$name.tar.gz.sha256")
  fi
  local nfiles
  nfiles=$(grep -c . <(sed -n '/^\[files\]/,$p' "$final/MANIFEST" | tail -n +2))
  xos_info "export: commit ${commit:0:12} -> $final ($nfiles files, ${#exc_paths[@]} excluded; scrub: ${scrub_state%% *} -> $(sed -n 's/^scrub\t//p' "$final/MANIFEST" | cut -d' ' -f1))"
  ((notar)) || xos_info "export: $final.tar.gz  $(cut -d' ' -f1 "$final.tar.gz.sha256")"
  xos_info "export: excluded paths (for you only, not in the tree): $final.excluded-paths.txt. Nothing was uploaded."
}
