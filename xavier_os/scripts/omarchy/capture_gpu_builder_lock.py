#!/usr/bin/env python3
"""Capture installed package versions and matching pacman repository metadata in a builder.

Usage: docker run --rm -i --entrypoint python IMAGE - < capture_gpu_builder_lock.py
The repository metadata is an observation, not proof that uncached package bytes were installed.
Owner: Xavier OS.
"""
import glob
from pathlib import Path
import tarfile


def fields(text):
    result = {}
    for block in text.strip().split("\n\n"):
        lines = block.splitlines()
        if lines and lines[0].startswith("%"):
            result[lines[0]] = lines[1:]
    return result


installed = {}
for path in glob.glob("/var/lib/pacman/local/*/desc"):
    metadata = fields(Path(path).read_text())
    name, version = metadata["%NAME%"][0], metadata["%VERSION%"][0]
    if name in installed:
        raise RuntimeError(f"duplicate installed package: {name}")
    installed[name] = version

repositories = {}
for path in sorted(glob.glob("/var/lib/pacman/sync/*.db")):
    repository = Path(path).stem
    with tarfile.open(path, "r:*") as archive:
        for member in archive:
            if not member.name.endswith("/desc"):
                continue
            entry = archive.extractfile(member)
            if entry is None:
                raise RuntimeError(f"missing metadata: {member.name}")
            metadata = fields(entry.read().decode())
            key = (metadata["%NAME%"][0], metadata["%VERSION%"][0])
            if key not in installed.items():
                continue
            candidate = (
                repository,
                metadata["%FILENAME%"][0],
                metadata["%SHA256SUM%"][0],
                metadata["%CSIZE%"][0],
            )
            if key in repositories and repositories[key][1:] != candidate[1:]:
                raise RuntimeError(f"conflicting repository metadata: {key}")
            repositories.setdefault(key, candidate)

missing = [(name, version) for name, version in installed.items() if (name, version) not in repositories]
if missing:
    raise RuntimeError(f"no matching repository metadata: {missing}")
print("# Installed packages and matching builder pacman sync metadata; not a verified archive snapshot.")
print("# name\tversion\trepository\tfilename\tsha256\tcompressed_bytes")
for name, version in sorted(installed.items()):
    repository, filename, digest, size = repositories[(name, version)]
    if len(digest) != 64 or any(c not in "0123456789abcdef" for c in digest) or not size.isdecimal():
        raise RuntimeError(f"invalid metadata: {name} {version}")
    print("\t".join((name, version, repository, filename, digest, size)))
