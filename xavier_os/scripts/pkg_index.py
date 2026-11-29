#!/usr/bin/env python3
"""Look up .deb entries in cached NVIDIA apt `Packages` indexes.

Used to fill `source=()` / `sha256sums=()` in the PKGBUILDs under xavier_os/packages/.
Indexes are fetched by build_rootfs.sh (or by hand) into <dl-dir>/Packages-{t194,common,cuda-ubuntu2004-arm64}.

  pkg_index.py DLDIR name=version [name=version ...]   # print "feed filename size sha256"
  pkg_index.py DLDIR --provides NAME                   # print every version of NAME
"""
import re
import sys
from pathlib import Path

FEEDS = {
    "t194": "https://repo.download.nvidia.com/jetson/t194/",
    "common": "https://repo.download.nvidia.com/jetson/common/",
    "cuda-ubuntu2004-arm64": "https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2004/arm64/",
}


def load(dl: Path):
    out = {}
    for feed, base in FEEDS.items():
        p = dl / f"Packages-{feed}"
        if not p.exists():
            continue
        for blk in p.read_text().split("\n\n"):
            d = dict(re.findall(r"^([\w-]+): (.*)$", blk, re.M))
            if "Package" in d:
                out[(d["Package"], d["Version"])] = (feed, base + d["Filename"].lstrip("./"), d["Size"], d["SHA256"], d)
    return out


def main():
    dl = Path(sys.argv[1])
    idx = load(dl)
    if sys.argv[2] == "--provides":
        for (n, v), (feed, url, size, sha, _) in sorted(idx.items()):
            if n == sys.argv[3]:
                print(feed, v, url, size, sha)
        return
    rc = 0
    for arg in sys.argv[2:]:
        n, v = arg.split("=", 1)
        e = idx.get((n, v))
        if not e:
            print(f"MISSING {arg}", file=sys.stderr)
            rc = 1
            continue
        print(e[0], e[1], e[2], e[3])
    sys.exit(rc)


main()
