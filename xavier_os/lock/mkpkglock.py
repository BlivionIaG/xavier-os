#!/usr/bin/env python3
"""mkpkglock.py - write xavier_os/lock/packages-base.lock from a pacman database.

Purpose : turn "what is installed in the rootfs" (<root>/var/lib/pacman/local) plus the sync databases the
          rootfs was built against (<root>/var/lib/pacman/sync/*.db, they carry %FILENAME% and %SHA256SUM% of the
          exact package files) into one machine-readable, sorted TSV.
Why     : Arch Linux ARM is rolling and keeps no dated archive (ADR 0012): the only way to reproduce the base rootfs
          is to know the exact package files (name, version, file name, sha256) and mirror them while the mirror
          still has them (`make alarm-snapshot`).
Usage   : mkpkglock.py --root DIR [--sync DIR] [--ours REPO] > packages-base.lock
            --root DIR  rootfs tree (or any directory that has var/lib/pacman/local)
            --sync DIR  directory with core.db extra.db alarm.db xavier-os.db; repeatable (the snapshot has one dir per repo)   [<root>/var/lib/pacman/sync]
            --ours NAME repo name of our own packages (default xavier-os); its rows get the xavier-os SHA256SUMS
                        from --ours-sums if given
Output columns (TAB): name  version  repo  filename  sha256  csize  reason(explicit|dep)  installed_size
Idempotent, read-only, stdlib only. Owner: ReproPipeline.
"""
import argparse
import os
import sys
import tarfile


def parse_desc(text):
    out, key = {}, None
    for line in text.splitlines():
        if line.startswith("%") and line.endswith("%"):
            key = line.strip("%")
            out[key] = []
        elif line and key:
            out[key].append(line)
    return out


def read_sync(sync_dir):
    """{(name, version): (repo, filename, sha256, csize)} over every *.db in sync_dir (first repo wins, like pacman)."""
    res = {}
    for db in sorted(os.listdir(sync_dir)):
        if not db.endswith(".db"):
            continue
        repo = db[:-3]
        try:
            tf = tarfile.open(os.path.join(sync_dir, db))
        except tarfile.TarError:
            continue
        with tf:
            for m in tf.getmembers():
                if not m.name.endswith("/desc"):
                    continue
                d = parse_desc(tf.extractfile(m).read().decode("utf-8", "replace"))
                try:
                    key = (d["NAME"][0], d["VERSION"][0])
                    res.setdefault(key, (repo, d["FILENAME"][0], d.get("SHA256SUM", [""])[0], d.get("CSIZE", ["0"])[0]))
                except KeyError:
                    continue
    return res


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", required=True)
    ap.add_argument("--sync", action="append")
    ap.add_argument("--ours", default="xavier-os")
    a = ap.parse_args()
    local = os.path.join(a.root, "var/lib/pacman/local")
    syncs = a.sync or [os.path.join(a.root, "var/lib/pacman/sync")]
    if not os.path.isdir(local):
        sys.exit("no %s" % local)
    sy = {}
    for d_ in syncs:
        if os.path.isdir(d_):
            for k, v in read_sync(d_).items():
                sy.setdefault(k, v)
    rows, missing = [], []
    for ent in sorted(os.listdir(local)):
        p = os.path.join(local, ent, "desc")
        if not os.path.isfile(p):
            continue
        d = parse_desc(open(p, encoding="utf-8", errors="replace").read())
        name, ver = d["NAME"][0], d["VERSION"][0]
        reason = "dep" if d.get("REASON", ["0"])[0] == "1" else "explicit"
        repo, fn, sha, cs = sy.get((name, ver), ("?", "", "", ""))
        if not sha:
            missing.append("%s-%s" % (name, ver))
        rows.append((name, ver, repo, fn, sha, cs, reason, d.get("SIZE", [""])[0]))
    print("\t".join(["name", "version", "repo", "filename", "sha256", "csize", "reason", "installed_size"]))
    for r in sorted(rows):
        print("\t".join(r))
    if missing:
        print("mkpkglock: no sync-db entry (no sha256) for %d packages: %s" % (len(missing), " ".join(missing)), file=sys.stderr)


if __name__ == "__main__":
    main()
