#!/usr/bin/env python3
"""Verify a private builder package snapshot against its lock and ALARM signing key.

Usage: python3 verify_gpu_builder_snapshot.py LOCK PACKAGE_DIR GNUPGHOME
The GNUPG home must already contain the independently checked Arch Linux ARM public key.
Owner: Xavier OS.
"""
import hashlib
import re
from pathlib import Path
import subprocess
import sys

FINGERPRINT = "68B3537F39A313B3E574D06777193F152BDBE6A6"


def main():
    if len(sys.argv) != 4:
        raise SystemExit(__doc__)
    lock, directory, home = map(Path, sys.argv[1:])
    seen = set()
    for line in lock.read_text().splitlines():
        if not line or line.startswith("#"):
            continue
        name, version, repository, filename, expected, size = line.split("\t")
        if Path(filename).name != filename or filename in seen or not re.fullmatch(r"[0-9a-f]{64}", expected):
            raise ValueError(f"invalid lock entry: {name} {version}")
        seen.add(filename)
        package = directory / filename
        signature = directory / (filename + ".sig")
        if package.is_symlink() or signature.is_symlink() or not package.is_file() or not signature.is_file():
            raise FileNotFoundError(f"package or signature absent: {filename}")
        if package.stat().st_size != int(size):
            raise ValueError(f"wrong size: {filename}")
        with package.open("rb") as stream:
            actual = hashlib.file_digest(stream, "sha256").hexdigest()
        if actual != expected:
            raise ValueError(f"wrong SHA-256: {filename}")
        result = subprocess.run(
            ["gpg", "--homedir", str(home), "--batch", "--no-auto-check-trustdb", "--status-fd=1", "--verify", str(signature), str(package)],
            check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        valid = [entry.split() for entry in result.stdout.splitlines() if entry.startswith("[GNUPG:] VALIDSIG ")]
        if len(valid) != 1 or valid[0][2] != FINGERPRINT:
            raise ValueError(f"unexpected signature fingerprint: {filename}")
    if not seen:
        raise ValueError("empty lock")
    print(f"PASS: {len(seen)} archives match locked size and SHA-256 and have valid ALARM signatures ({FINGERPRINT})")


if __name__ == "__main__":
    main()
