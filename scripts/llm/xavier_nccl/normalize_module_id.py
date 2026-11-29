#!/usr/bin/env python3
# Purpose: normalise the compiler-assigned module identifier in NCCL device objects so two
#          independent canonical builds can be compared byte for byte.
# Why: nvcc 12.6 writes __nv_module_id as _<hash>_<len>_<name>_<hash>[_<pid>]. For FP8 kernels
#      the second hash and the trailing six digits change on every invocation, which changes the
#      object, device_glue.o and both libraries even when the source and paths are identical.
#      Keeping the module name leaves every identifier unique; only the volatile fields are set to
#      zero. Hash and length fields that are already stable are preserved.
# Usage: python3 normalize_module_id.py [--dry-run] [--self-test] BUILD_ROOT...
#        BUILD_ROOT is a prepared NCCL tree (must contain src/build/obj/device).
# Owner: Xavier OS. Caller must hold the board build/GPU lock; objects must already be built.
import argparse
import re
import subprocess
import sys
import tempfile
from pathlib import Path

ID = re.compile(
    rb"(?P<pre>.*?)(?P<h1>_[0-9a-f]{8}_[0-9]{1,3}_)(?P<name>[A-Za-z0-9_]+?)"
    rb"(?:_(?P<h2>[0-9a-f]{8}))(?:(?P<pid>_[0-9]{6}))?$"
)


def normalise(old: bytes) -> bytes:
    """Return one record with volatile fields zeroed, preserving its length.

    device_glue.o stores a NUL-separated table whose records are e.g. b"def _<id>", so a leading
    label is preserved. Callers split the section on NUL and pass records without the terminator.
    """
    m = ID.fullmatch(old)
    if m is None:
        raise ValueError(f"unexpected module id {old!r}")
    pid = b"_000000" if m.group("pid") else b""
    return m.group("pre") + m.group("h1") + m.group("name") + b"_00000000" + pid


def read_id(obj: Path, tmp: Path) -> bytes | None:
    r = subprocess.run(
        ["objcopy", "-O", "binary", "--only-section=__nv_module_id", str(obj), str(tmp)],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    if r.returncode != 0 or not tmp.exists():
        return None
    data = tmp.read_bytes()
    tmp.unlink()
    return data or None


def process(root: Path, dry_run: bool) -> tuple[int, int]:
    objs = sorted(p for p in (root / "src/build/obj").rglob("*.o") if p.is_file())
    if not objs:
        raise SystemExit(f"{root}: no objects under src/build/obj")
    changed = 0
    with tempfile.NamedTemporaryFile() as t:
        tmp = Path(t.name)
        for obj in objs:
            section = read_id(obj, tmp)
            if section is None:
                continue
            # A section holds one id per line, or a NUL-separated table in device_glue.o whose
            # first record is the literal header "__NV_MODULE_ID".
            records = [r for r in section.split(b"\x00") if r and ID.fullmatch(r)]
            pairs = [(r, normalise(r)) for r in records]
            pairs = [(o, n) for o, n in pairs if o != n]
            if not pairs:
                continue
            changed += 1
            if dry_run:
                print(f"would normalise {obj.relative_to(root)}: {len(pairs)} id(s)")
                continue
            data = obj.read_bytes()
            for old, new in pairs:
                if old not in data:
                    raise SystemExit(f"{obj}: id {old!r} not found in file bytes")
                # Same length, so every offset and section size is unchanged.
                data = data.replace(old, new)
            obj.write_bytes(data)
    return len(objs), changed


def self_test() -> None:
    cases = {
        b"_03c7ba5b_27_all_reduce_minmax_f8e4m3_cu_16b7f2e0_935107":
            b"_03c7ba5b_27_all_reduce_minmax_f8e4m3_cu_00000000_000000",
        b"_292fe6e6_24_all_reduce_minmax_f16_cu_023959b6":
            b"_292fe6e6_24_all_reduce_minmax_f16_cu_00000000",
        b"def _03c7ba5b_27_all_reduce_minmax_f8e4m3_cu_16b7f2e0_935107":
            b"def _03c7ba5b_27_all_reduce_minmax_f8e4m3_cu_00000000_000000",
    }
    for old, want in cases.items():
        got = normalise(old)
        assert got == want, (old, got, want)
        assert len(got) == len(old), "length must be preserved"
        assert normalise(got) == got, "must be idempotent"
    for bad in (b"", b"_zzz", b"_03c7ba5b_27_x_cu_16b7f2e0_12", b"_03c7ba5b_27_x_cu"):
        try:
            normalise(bad)
        except ValueError:
            continue
        raise AssertionError(f"accepted malformed id {bad!r}")
    print("self-test PASS")


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--self-test", action="store_true")
    ap.add_argument("roots", nargs="*", type=Path)
    a = ap.parse_args()
    if a.self_test:
        self_test()
    if not a.roots:
        return 0 if a.self_test else ap.error("no build root given")
    for root in a.roots:
        total, changed = process(root, a.dry_run)
        verb = "would change" if a.dry_run else "changed"
        print(f"{root}: {total} objects, {verb} {changed}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
