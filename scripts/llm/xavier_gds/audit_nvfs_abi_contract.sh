#!/usr/bin/env bash
# Purpose: source-level ABI contract audit between the published nvidia-fs kernel driver (the kernel half of GPUDirect Storage) and what THIS Xavier stack
#   provides to it: the Tegra `nvidia-p2p` module (OE4T/NVIDIA linux-nv-oot, the exact revision the mainline recipe builds) and the mainline 6.18.63 NVMe host driver.
# Why: docs/status/cuda126-validation-queue.md section 4 asks to "map published nvidia-fs, Tegra peer DMA, NVMe/IOMMU and closed cuFile interfaces ... and identify
#   whether Xavier-specific changes and compatible userspace are feasible". inspect_gds_stack.sh records the board's missing nodes/modules, but it never compares the
#   two sides' interfaces: it infers "iGPU has no BAR to DMA into" and never asks what the Tegra peer-memory API actually is. This script reads the pinned sources and
#   reports every place where published nvidia-fs cannot build or run against the Tegra/mainline interfaces. It is the "design before kernel work" input that makes
#   the missing prerequisites concrete (which symbol, which struct member, which page size, which NVMe hook).
# Usage: bash scripts/llm/xavier_gds/audit_nvfs_abi_contract.sh          (no board; needs curl, grep, sed, tr, sort and sha256sum or shasum)
# Pins (all content-addressed fetches; each file is checked against an embedded SHA-256, any mismatch is a hard error, never a silent different input):
#   nvidia-fs    NVIDIA/gds-nvidia-fs        6a65099b667e1838109952a87dcc6c9414ebf81f  (master 2026-10-20, src/GDS_VERSION 1.20.0, GDS/cuFile 1.20 era)
#   Tegra p2p    OE4T/linux-nv-oot           ccf7646c57462776fe1093af6643c54653f59861  (nvidia-oot submodule of OE4T/nvidia-kernel-oot 3428d01926de, = OOT_REV in
#                                                                                       xavier_os/kernel-mainline/versions.env)
#   NVMe driver  stable/linux.git            tag v6.18.63                              (= DEFAULT_KVER of the mainline recipe; drivers/nvme/host/*)
# Output: `FACT ...` lines (read from a pinned source), `BLOCKER ...` lines (a place where nvidia-fs and this stack are incompatible), `NOTE ...` lines (context),
#   final `RESULT nvfs_abi ...`.
# Exit codes: 10 at least one incompatibility (published nvidia-fs cannot run on this stack as it stands; the list is the port/patch work) | 0 no incompatibility
#   found by these checks (NOT a support claim: nothing here loads or runs anything) | 1 fetch, hash or parse error | 2 usage.
# Scope limits: this audits what the SOURCES state. It does not run a module, does not touch the board and does not look at the closed libcufile.so (that is
#   inspect_gds_stack.sh and validate_cufile_native.sh). A BLOCKER is an interface difference in published source, not a proof that a port is impossible.
# Board effects: none. Network: HTTPS GET to raw.githubusercontent.com and git.kernel.org. Writes only a private mktemp directory, removed on exit. Owner: Xavier OS.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$HERE/../../.." && pwd)
[[ $# -eq 0 ]] || { sed -n '2,25p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2; exit 2; }

NVFS_REV=6a65099b667e1838109952a87dcc6c9414ebf81f
OOT_REV=ccf7646c57462776fe1093af6643c54653f59861
KTAG=v6.18.63
NVFS_URL=https://raw.githubusercontent.com/NVIDIA/gds-nvidia-fs/$NVFS_REV/src
OOT_URL=https://raw.githubusercontent.com/OE4T/linux-nv-oot/$OOT_REV
KERN_URL=https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git/plain/drivers/nvme/host

if command -v sha256sum >/dev/null; then sha() { sha256sum | cut -d' ' -f1; }; else sha() { shasum -a 256 | cut -d' ' -f1; }; fi
for t in curl grep sed tr sort; do command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 1; }; done

W=$(mktemp -d "${TMPDIR:-/tmp}/xavier-nvfs-abi.XXXXXX")
trap 'rm -rf "$W"' EXIT
mkdir -p "$W/nvfs" "$W/oot" "$W/nvme"

# fetch DEST URL SHA256: content-addressed download, verified against the pin.
fetch() {
  local dest=$1 url=$2 want=$3 got
  curl -fsSL --retry 8 --retry-delay 4 --retry-all-errors -o "$dest" "$url" || { echo "fetch failed: $url" >&2; exit 1; }
  got=$(sha <"$dest")
  [[ $got == "$want" ]] || { echo "SHA-256 mismatch for $url: got $got, pinned $want" >&2; exit 1; }
}

fetch "$W/nvfs/nvfs-p2p.h"            "$NVFS_URL/nvfs-p2p.h"            7728ac8392a7c4e6fc806a9453b01edc9269a9f61e43deb9f8bc1090b7f6445d
fetch "$W/nvfs/nvfs-batch.c"          "$NVFS_URL/nvfs-batch.c"          337280b256eea1136f991c2b05d848dd207fe30a26cbe6af748a9b9e809131f9
fetch "$W/nvfs/nvfs-core.c"           "$NVFS_URL/nvfs-core.c"           9cddc4d249eafcc1ba167cfea1d49e24e8508e3d3afa269103da86be3c940162
fetch "$W/nvfs/nvfs-dma.c"            "$NVFS_URL/nvfs-dma.c"            b82f13891230b0d0c39ec9b7a4619b4aef9f4a6fa3471c9e00e34a442f309e9b
fetch "$W/nvfs/nvfs-fault.c"          "$NVFS_URL/nvfs-fault.c"          1e67be152c805b39bd40f8129ffe10ce9ac26eb0e70bcee2199da5a30e8bd08e
fetch "$W/nvfs/nvfs-kernel-interface.c" "$NVFS_URL/nvfs-kernel-interface.c" 9565909aa3afd8bc284337d2ab385c71790d070616b8994fdce0d4b5704a7847
fetch "$W/nvfs/nvfs-mmap.c"           "$NVFS_URL/nvfs-mmap.c"           0fdec449c5f6e4b18748c2404775154b333da2dd0db38a684e97e45639638eb3
fetch "$W/nvfs/nvfs-mod.c"            "$NVFS_URL/nvfs-mod.c"            45f0455c787018c3613bdb7db3fc493cbda732fa672efab7bb5c649dc6601313
fetch "$W/nvfs/nvfs-pci.c"            "$NVFS_URL/nvfs-pci.c"            24b4d094cde70d9e99482f020b88f4412c3d39763646ff07370a78b7fa77dc79
fetch "$W/nvfs/nvfs-proc.c"           "$NVFS_URL/nvfs-proc.c"           43544aa2bfae954bdd3e85b01204265f71e012bd9c2487d289727c968e147bf3
fetch "$W/nvfs/nvfs-rdma.c"           "$NVFS_URL/nvfs-rdma.c"           43174ea7bc8f653710d4f9059cfc7ed0ac1b55a3454ae3dff6f6cf0341dbe651
fetch "$W/nvfs/nvfs-stat.c"           "$NVFS_URL/nvfs-stat.c"           621e0f708792ccaa92d18c7a95556378697e1939a50e0992845b0de9027e80ca

fetch "$W/oot/nvidia-p2p.c"           "$OOT_URL/drivers/nv-p2p/nvidia-p2p.c" 55e02a7f474e7e9751570e9c44252ee642b548cb080fd1b46406b4295edeb373
fetch "$W/oot/nv-p2p.h"               "$OOT_URL/include/linux/nv-p2p.h"      26ee80bce6aede62636edcdba34d3d401586a44a032e8d33e881c84bb4fdab94

# Every file of drivers/nvme/host at the pinned tag (listing taken from the tag's tree).
while read -r f h; do
  fetch "$W/nvme/$f" "$KERN_URL/$f?h=$KTAG" "$h"
done <<'EOF'
Kconfig 07a56b6036fa42113d971c84285d9bd4daf1d8582b225a430c1cd38f7f528673
Makefile 6b5b1ef12c7a739775a13670e077169e675fa1c349f85394384b9e111670623e
apple.c 658eff8ae374a10db0fc6779410410032e7f447f66fc6a2ccc5c41374632b75b
auth.c 26d33e77cb6b59edc6ba09c3cd17879b3fbf0d905b244461beba1455460e7a55
constants.c 23ed56415f3ecaa6f3efba60c3c94aff7a04a6001dd279223716fc5d8254b7fd
core.c e2e7c4e98d24908c292448ac01f6ef95313d972132da1fc07e1924e07fd6849f
fabrics.c a9de3e41803e2eba50976d54b64c0c26cd8a269e35cc591ff51eaca84192b256
fabrics.h 004faadb57e8ad9f639da8d163c00c060ed253e5292d2822b1b8dbf97ec06b0f
fault_inject.c 4169846bc7b7422bd1053108577b05ebe600c3cc918f798e3c3c83d2e48be429
fc.c b4841a07ade0c6678b277298ae6b9425cd4bdb9a14eba69c855975910607f4e3
fc.h a4f1aff6059259e2d56aa48eb79caef8ba476073f3a181828370e0197e4e0195
hwmon.c dbb9c44aa0a1834dcdc16e2150cc040675e5235fd53ef0d3ac908bfb2ff944a4
ioctl.c a5e513c94218b2cf5408cd0b070a791188c4e9028538b9a18a82c38edc49497d
multipath.c a94d0ac73b56376a4e2312686ad882e57c6bfe6eef4ec1a8cfaf81543e9dfde2
nvme.h 5c88b87b73d1d8046147e796e7dd53c5533970fddcb04d6d566dba29f52ae76e
pci.c dc9ed9e3c803371c6b6f864cd0ee97e3e71cf324345ea5593474f000fffc24b1
pr.c add7f4252500bd9603428b6211b71b5856d4a2d7b1d11efc996345a7763ed969
rdma.c 7ed7803e27e976536dacfab47b851d3d2110eb1d784aeaa49a4d24af7e326d5c
sysfs.c fccfc284fe3092fd2deea62cb5e84812212744a2dcb18bfb028549551510d789
tcp.c 989db40e42aa3f1b9a4851d7f43ee17debfa160ea2f85a7c6fd6c0a5cf2554e2
trace.c c06c08c479fcdd79825363e34740bbd731bf8e2a7474668ee8418b7bf4de68c0
trace.h 54468fe437c50c40c9a7009cfeaf64ae5848dcd66e1d8a82b7e4b193801607fa
zns.c 8af4c2aacb66594ce23abac5219a3c80a60c43fcf3889bc08f56ce626ddcc723
EOF

blockers=0
fact() { echo "FACT $*"; }
note() { echo "NOTE $*"; }
blocker() { echo "BLOCKER $*"; blockers=$((blockers + 1)); }
flat() { tr '\n\t' '  ' <"$1" | tr -s ' '; }   # one line, so declarations and calls that span lines can be matched

echo "== inputs (all SHA-256 verified) =="
fact "nvidia-fs $NVFS_REV"
fact "Tegra nvidia-p2p (linux-nv-oot) $OOT_REV; module license: $(grep -o 'MODULE_LICENSE("[^"]*")' "$W/oot/nvidia-p2p.c" | head -n 1)"
fact "linux $KTAG drivers/nvme/host: $(find "$W/nvme" -type f | wc -l | tr -d ' ') files"

echo "== 1. GPU-memory pinning symbols: what nvidia-fs calls vs what Tegra nvidia-p2p exports =="
# nvfs-p2p.h aliases nvfs_nvidia_p2p_X to nvidia_p2p_X; the .c files call the aliases.
required=$(grep -h -o 'nvfs_nvidia_p2p_[a-z_]*' "$W"/nvfs/*.c | sort -u | sed 's/^nvfs_//')
exported=$(grep -o 'EXPORT_SYMBOL[_GPL]*(nvidia_p2p_[a-z_]*)' "$W/oot/nvidia-p2p.c" | sed 's/.*(\(.*\))/\1/' | sort -u)
[[ -n $required && -n $exported ]] || { echo 'could not extract the required/exported nvidia_p2p symbol sets (source layout changed?)' >&2; exit 1; }
fact "nvidia-fs calls: $(tr '\n' ' ' <<<"$required")"
fact "Tegra nvidia-p2p exports: $(tr '\n' ' ' <<<"$exported")"
for s in $required; do
  grep -qx "$s" <<<"$exported" || blocker "nvidia-fs calls $s but the Tegra nvidia-p2p module does not export it"
done
if grep -q 'nvidia_p2p_get_pages_persistent' "$W/oot/nv-p2p.h"; then fact 'Tegra nv-p2p.h declares the persistent API'; else note 'Tegra nv-p2p.h has no persistent get/put API (desktop NVIDIA_P2P_CAP_GET_PAGES_PERSISTENT_API); nvidia-fs pins GPU pages only through it'; fi

echo "== 2. dma_map_pages calling convention =="
fs_call=$(flat "$W/nvfs/nvfs-core.c" | grep -oE 'ret = nvfs_nvidia_p2p_dma_map_pages\([^;]*\);' | head -n 1 || true)
te_decl=$(flat "$W/oot/nv-p2p.h" | grep -oE 'int nvidia_p2p_dma_map_pages\([^;]*\);' | head -n 1 || true)
if [[ -z $fs_call || -z $te_decl ]]; then echo "could not locate the dma_map_pages call or declaration" >&2; exit 1; fi
fs_n=$(( $(tr -cd ',' <<<"$fs_call" | wc -c) + 1 ))
te_n=$(( $(tr -cd ',' <<<"$te_decl" | wc -c) + 1 ))
fact "nvidia-fs call: $fs_call"
fact "Tegra declaration: $te_decl"
if ((fs_n != te_n)); then blocker "dma_map_pages takes $te_n arguments on Tegra (struct device *, page_table, &mapping, enum dma_data_direction) but nvidia-fs passes $fs_n (struct pci_dev *peer, page_table, &mapping)"; fi

echo "== 3. struct members nvidia-fs dereferences =="
for m in physical_address dma_addresses; do
  uses=$(grep -h -o -- "->$m" "$W"/nvfs/*.c | wc -l | tr -d ' ')
  decl=$(grep -c -w "$m" "$W/oot/nv-p2p.h" || true)
  if ((uses > 0 && decl == 0)); then
    blocker "nvidia-fs dereferences ->$m ($uses places) but Tegra nv-p2p.h has no member $m"
  else
    fact "->$m: $uses uses in nvidia-fs, $decl mentions in Tegra nv-p2p.h"
  fi
done
fact "Tegra page table: $(flat "$W/oot/nv-p2p.h" | grep -oE 'struct page \*\*pages;' | head -n 1) (host struct page pointers, not GPU BAR physical addresses); DMA mapping: $(flat "$W/oot/nv-p2p.h" | grep -oE 'dma_addr_t \*hw_address; u32 \*hw_len;' | head -n 1)"

echo "== 4. GPU page size =="
fs_pg=$(for f in "$W"/nvfs/*.c; do flat "$f"; done | grep -o '!= NVIDIA_P2P_PAGE_SIZE_[0-9A-Z]*' | sort -u | tr '\n' ' ')
te_pg=$(grep -o 'page_size *= *NVIDIA_P2P_PAGE_SIZE_[0-9A-Z]*' "$W/oot/nvidia-p2p.c" | sort -u | tr '\n' ' ')
fact "nvidia-fs rejects page tables whose page_size ${fs_pg:-<no check found>}"
fact "Tegra nvidia-p2p assigns: ${te_pg:-<none found>}"
if [[ $fs_pg == *64KB* ]] && ! grep -q 'NVIDIA_P2P_PAGE_SIZE_64KB' <<<"$te_pg"; then blocker 'nvidia-fs requires 64 KiB GPU pages (it fails the pin otherwise) and Tegra nvidia-p2p only ever reports 4 KiB pages'; fi

echo "== 5. How Tegra nvidia-p2p pins 'GPU memory' =="
if grep -q 'get_user_pages_unlocked' "$W/oot/nvidia-p2p.c" && ! grep -q -i 'bar\|nvgpu\|nvmap\|cuda' "$W/oot/nvidia-p2p.c"; then
  note 'nvidia_p2p_get_pages is get_user_pages_unlocked() on the caller VA plus dma_map_sg(): ordinary host-page pinning, with no GPU-driver call. The same VA that CUDA maps (cudaHostAlloc) is what it pins [INFERENCE from the source: pages are host DRAM, shared with the iGPU]. This is not a discrete-GPU BAR path.'
else
  note 'Tegra nvidia-p2p no longer matches the get_user_pages_unlocked-only shape; re-read its source before relying on note 5 of this script'
fi

echo "== 6. NVMe hook symbols nvidia-fs resolves in the NVMe driver =="
hooks=$(grep -h -o '"nvme_v[12]_register_nvfs_dma_ops"' "$W/nvfs/nvfs-dma.c" | tr -d '"' | sort -u)
[[ -n $hooks ]] || { echo 'could not find the NVMe hook symbol names in nvfs-dma.c (source layout changed?)' >&2; exit 1; }
fact "nvidia-fs looks up: $(tr '\n' ' ' <<<"$hooks")"
iter=$(grep -c 'blk_rq_dma_map_iter_start' "$W/nvme/pci.c" || true)
fact "drivers/nvme/host/pci.c uses blk_rq_dma_map_iter_start ${iter}x (nvidia-fs selects the v2 hook name when configure finds that API)"
for h in $hooks; do
  if grep -q -w "$h" "$W"/nvme/*; then fact "$KTAG drivers/nvme/host provides $h"; else blocker "$KTAG drivers/nvme/host does not define $h (published nvidia-fs registers its DMA ops through an NVMe-driver patch that is not in mainline)"; fi
done
if grep -q -i 'nvfs' "$W"/nvme/*; then fact "other nvfs mentions in $KTAG nvme host: $(grep -l -i nvfs "$W"/nvme/* | xargs -n1 basename | tr '\n' ' ')"; else fact "no 'nvfs' string anywhere in $KTAG drivers/nvme/host"; fi

echo "== 7. This repository's own kernel recipe =="
oot="$REPO/xavier_os/kernel-mainline/results/oot-6.18.63-gpu"
if [[ -r $oot/oot-modules.list ]]; then
  fact "nvidia-p2p.ko built by the recipe (oot-modules.list): $(grep -c 'nvidia-p2p.ko' "$oot/oot-modules.list" || true)"
  [[ -r $oot/oot-modules-compute.list ]] && fact "nvidia-p2p.ko in the compute module set (oot-modules-compute.list): $(grep -c 'nvidia-p2p.ko' "$oot/oot-modules-compute.list" || true)"
else
  note "no $oot/oot-modules.list: recipe module lists not consulted"
fi
if [[ -d $REPO/xavier_os/kernel-mainline/patches ]]; then
  p=$(grep -rIl -i 'nvfs' "$REPO/xavier_os/kernel-mainline/patches" 2>/dev/null || true)
  if [[ -z $p ]]; then fact 'no recipe patch mentions nvfs (no NVMe hook patch is carried)'; else fact "recipe patches mentioning nvfs: $p"; fi
fi

echo "== summary =="
note 'Source-level audit only: it loads nothing and says nothing about the closed libcufile.so. Each BLOCKER is a published-source incompatibility whose fix is kernel/module porting work, not evidence that a port is impossible.'
note 'No fallback counts as GDS: compatibility mode, ordinary O_DIRECT and mapped host memory (run_odirect_pipeline.sh) are separate, non-GDS paths.'
if ((blockers)); then
  echo "RESULT nvfs_abi BLOCKED $blockers incompatibilit(ies): published nvidia-fs $NVFS_REV cannot build or run against Tegra nvidia-p2p $OOT_REV and the $KTAG NVMe driver without porting."
  exit 10
fi
echo 'RESULT nvfs_abi NO_INCOMPATIBILITY_FOUND these source checks found none; this is not a support claim (nothing was built or loaded).'
exit 0
