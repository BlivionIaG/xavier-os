#!/usr/bin/env bash
# scripts/flash/make_mke2fs_conf.sh
#
# Purpose: write an mke2fs.conf whose ext4 defaults do NOT enable `metadata_csum_seed`
#   or `orphan_file`, and print its path on stdout. Use it as MKE2FS_CONFIG for any mke2fs
#   run whose filesystem the Jetson's UEFI must read (the APP rootfs holding /boot/extlinux).
#
# Why: NVIDIA's UEFI Ext4Dxe refuses ext4 with incompat `metadata_csum_seed` (0x2000; UEFI log
#   "[ext4] Unsupported features 2000"). L4TLauncher then cannot open boot\extlinux\extlinux.conf
#   ("Attempting Direct Boot / Failed to open ... Not Found / Attempting Kernel Boot") and silently
#   boots from the `kernel` partition, so every extlinux edit is ignored. mke2fs >= 1.47 (Fedora 44
#   flash host) enables metadata_csum_seed and orphan_file by default.
#   See docs/decisions/0007-ext4-csum-seed-uefi.md. BSP call sites that honour MKE2FS_CONFIG:
#   flash.sh `mkfs -t ${rootfs_type}` on a loop device (host mke2fs, BSP r35.6.5 flash.sh:573).
#   The flash initrd's own mkfs.ext4 is e2fsprogs 1.45.5 (libext2fs.so.2 inside
#   bootloader/l4t_initrd.img) and cannot set either feature; no config is needed there.
#
# How: copy the host's mke2fs config (so block size, inode ratio and size types stay the distro's)
#   and strip both feature names from every features list. If the host has no config file, write a
#   self-contained one with the usual ext4 feature set. Self-check: the result must not name either
#   feature outside a `^` negation. Idempotent: overwrites the output each run.
#
# Usage:
#   export MKE2FS_CONFIG="$(./scripts/flash/make_mke2fs_conf.sh)"     # then run mkfs.ext4 / flash.sh
#   ./scripts/flash/make_mke2fs_conf.sh --selftest                    # also builds a 64 MiB image file
#                                                                     # (no loop device) and checks it
# Env: MKE2FS_CONFIG_SRC (default /etc/mke2fs.conf), MKE2FS_UEFI_CONF (output, default
#   ${XDG_CACHE_HOME:-$HOME/.cache}/xavier/mke2fs-uefi.conf; must be readable by root).
# Owner: xavier repo, scripts/flash/
set -euo pipefail

SRC="${MKE2FS_CONFIG_SRC:-/etc/mke2fs.conf}"
OUT="${MKE2FS_UEFI_CONF:-${XDG_CACHE_HOME:-$HOME/.cache}/xavier/mke2fs-uefi.conf}"
BAD='metadata_csum_seed|orphan_file'

mkdir -p "$(dirname "$OUT")"
TMP="$(mktemp "${OUT}.XXXXXX")"
trap 'rm -f "$TMP"' EXIT

if [ -r "$SRC" ]; then
  # Remove ",token" (also adjacent runs), a leading "= token," and a lone "= token".
  awk -v bad="$BAD" '
    {
      line = $0
      if (line ~ bad) {
        gsub("[ \t]*,[ \t]*(" bad ")", "", line)
        gsub("=[ \t]*(" bad ")[ \t]*,[ \t]*", "= ", line)
        gsub("=[ \t]*(" bad ")[ \t]*$", "=", line)
      }
      print line
    }' "$SRC" > "$TMP"
else
  cat > "$TMP" <<'EOF'
[defaults]
	base_features = sparse_super,large_file,filetype,resize_inode,dir_index,ext_attr
	default_mntopts = acl,user_xattr
	enable_periodic_fsck = 0
	blocksize = 4096
	inode_size = 256
	inode_ratio = 16384

[fs_types]
	ext3 = {
		features = has_journal
	}
	ext4 = {
		features = has_journal,extent,huge_file,flex_bg,metadata_csum,64bit,dir_nlink,extra_isize
	}
EOF
fi

# Self-check: neither feature may remain, except as `^feature` (an explicit negation).
if grep -vE '^[[:space:]]*#' "$TMP" | sed -E 's/\^(metadata_csum_seed|orphan_file)//g' | grep -Eq "$BAD"; then
  echo "ERROR: $SRC still names a forbidden feature after filtering:" >&2
  grep -nE "$BAD" "$TMP" >&2
  exit 1
fi

chmod 0644 "$TMP"
mv -f "$TMP" "$OUT"
trap - EXIT

if [ "${1:-}" = "--selftest" ]; then
  command -v mke2fs >/dev/null && command -v dumpe2fs >/dev/null \
    || { echo "selftest needs mke2fs and dumpe2fs (e2fsprogs)" >&2; exit 2; }
  IMG="$(mktemp "${OUT}.img.XXXXXX")"
  trap 'rm -f "$IMG"' EXIT
  truncate -s 64M "$IMG"
  MKE2FS_CONFIG="$OUT" mke2fs -q -t ext4 -F "$IMG"
  FEATURES="$(dumpe2fs -h "$IMG" 2>/dev/null | grep -i '^Filesystem features:')"
  echo "$FEATURES" >&2
  if echo "$FEATURES" | grep -Eq "$BAD"; then
    echo "SELFTEST FAIL: image has a forbidden feature" >&2
    exit 1
  fi
  echo "SELFTEST OK: no metadata_csum_seed / orphan_file" >&2
fi

echo "$OUT"
