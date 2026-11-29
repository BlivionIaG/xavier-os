#!/usr/bin/env python3
"""Hash-based, read-only capture and verification of the Xavier toolchain that the sm_72 PyTorch source build uses.

Usage (run on the board, or from a workstation with --ssh; the script is streamed to the board's python3 over stdin):
  python3 pytorch_toolchain_lock.py capture --output LOCK.json [--ssh HOST] [--with-debs] [--site-packages DIR ...] [--force]
  python3 pytorch_toolchain_lock.py verify LOCK.json [--ssh HOST] [--deep] [--verbose]
  python3 pytorch_toolchain_lock.py selftest          # local, no board, no network; uses a temporary fake tree
Needs Python >= 3.9 and only the standard library (the board has 3.14, the workstation any 3.9+).
Owner: xavier project. Context: docs/research/omarchy-port/37-cuda-126-native.md ("Not closed: the toolchain ... cannot be
reproduced from this repository"). The lock is meant to be kept NEXT TO the retained wheel and build manifest of one build.

What `capture` records (JSON, SHA-256 per file; no vendor binary is copied into the lock or the repository):
  entries        for every pinned path: kind (file / symlink / absent), size, mode, SHA-256 of the content, a symlink's target, the pacman
                 package that owns it and whether that package's own mtree digest agrees with the file on disk. Covered: the CUDA 12.6
                 bin/ and nvvm/ trees, its lib/ (all .so and .a), include/ and lib/stubs trees (cuDNN and cuFile headers/libs included),
                 the isolated host headers, the xavier-cuda-12.6-env wrapper, GCC 12 (driver, cc1plus, collect2, libgcc, libstdc++ ...
                 as resolved by `g++-12 -print-prog-name/-print-file-name`), binutils, CMake, Ninja, Make, Git, ccache, uv (resolved
                 through the mise shim), Python and its headers/libpython, glibc, libgomp, libstdc++, libgcc_s, the Jetson R36 driver
                 libraries, the staged cuFile debs and files, and the local PKGBUILD that built cuda-toolkit-12-6 (with the SHA-256 of
                 each NVIDIA .deb it consumed). Absence of an optional input is recorded and checked too.
  groups         the glob / tree patterns behind the entries, so a file that APPEARS later in the same place is detected.
  probes         the output of `nvcc --version`, the CUDA env wrapper's environment, `gcc-12/g++-12 --version -v -print-search-dirs`,
                 python sysconfig, glibc's banner, tool versions ... (as exit status plus output SHA-256).
  packages       the installed pacman packages that own any of the above, plus every installed package that the resume driver treats
                 as build-relevant (cuda*, cudnn*, gcc*, glibc, python, l4t-*, xavier-* ...): full desc metadata (without install date),
                 SHA-256 of its mtree (the package's own per-file digest list) and of its files list.
  inventory      name -> version of every installed package; drift is reported but never fails `verify`.
  site_packages  per dist-info of each --site-packages DIR: name, version, SHA-256 of METADATA and RECORD.
`verify` re-reads every input, re-runs every probe and prints CHANGED / MISSING / UNEXPECTED for any difference (exit 1), INFO lines for
non-gating drift (host, kernel, inventory, install dates, deep package check hints) and exit 0 only when nothing differs.
--deep additionally hashes EVERY file of each recorded package against that package's own mtree (like `pacman -Qkk`, several GiB).

Guarantees and limits:
  * Strictly read-only: it opens files for reading, lists directories, reads /var/lib/pacman/local, and runs version probes
    (`--version`, `-print-*`, `-E -v` on /dev/null, `python -I -c`, `mise which uv` to resolve the uv shim). It never writes files
    on purpose, never installs, never builds,
    never contacts the network and never uses sudo. `--ssh` only streams this script to `python3 -c` over stdin.
  * It does NOT reconstruct packages: the lock holds hashes and metadata, not bytes. The CUDA 12.6 and cuDNN packages were built
    locally from NVIDIA .debs (PKGBUILD in the stage directory, packager "Unknown"); this lock identifies the installed bytes but
    cannot recreate them. Keep the .debs (or `--with-debs` hashes of them) and the built *.pkg.tar.zst somewhere safe.
  * It does NOT prove that two PyTorch builds are identical: it shows only that the recorded toolchain inputs were (or were not)
    unchanged between capture and verify. Compiler flags, environment, git sources, and non-recorded system files are outside it;
    the Python wheels are covered by verify_pytorch_build_inputs.py, the git sources by the build recipe's pins.
  * Verify only trusted lock files: `verify` runs the recorded probe commands. The unkeyed content hash detects accidental changes,
    not malicious edits or authenticity; it is not a signature.
  * Unrelated installed packages (inventory) and the host kernel are informational, because they do not enter the build.
"""
import argparse
import glob as globmod
import gzip
import hashlib
import json
import os
import platform
import re
import shlex
import stat
import subprocess
import sys
import tempfile
import time

SCHEMA = "xavier-pytorch-toolchain-lock/1"
NOTICE = (
    "Hashes and package metadata of the toolchain inputs of ONE board at ONE time. It contains no vendor binary and cannot "
    "reconstruct any package; it does not prove that any two builds are identical. A passing verify only shows that the "
    "recorded inputs are unchanged."
)
CUDA = "/usr/local/cuda-12.6"
CUDA_TGT = CUDA + "/targets/aarch64-linux"
STAGE = "/var/tmp/xavier-cuda126-stage"
PACMAN_DB = "/var/lib/pacman/local"
# Same set as `relevant_pkg_re` in resume_pytorch_cuda126_driver.sh, plus the split-out GCC runtime packages the board really ships.
PKG_RE = (
    r"^(glibc|gcc12|gcc12-libs|gcc|gcc-libs|libgcc|libgomp|libstdc\+\+|libatomic|binutils|linux-api-headers|python|cmake|ninja|make|"
    r"pkgconf|git|ccache|zlib|openssl|libffi|openblas|blas|lapack|cblas|openmpi|libuv|protobuf|libarchive|xavier-.*|l4t-.*|cuda.*|"
    r"cudnn.*|libcudnn.*|libcufile.*|nvidia.*|tegra.*|tensorrt.*|nccl.*)$"
)
PROBE_ENV = {"PATH": "/usr/local/sbin:/usr/local/bin:/usr/bin", "LC_ALL": "C", "LANG": "C"}
OUTPUT_KEEP = 4000
VOLATILE_DESC = ("INSTALLDATE", "REASON")
GREEN_FAIL = ("CHANGED", "MISSING", "UNEXPECTED")
BOOT = (
    "import sys;n=int(sys.argv[1]);src=sys.stdin.buffer.read(n);sys.argv=['pytorch_toolchain_lock.py']+sys.argv[2:];"
    "exec(compile(src,'pytorch_toolchain_lock.py','exec'),{'__name__':'__main__','__file__':'pytorch_toolchain_lock.py'})"
)


class Fatal(Exception):
    pass


def log(msg):
    print(msg, file=sys.stderr, flush=True)


# ---------------------------------------------------------------------------------------------------------------------------------
# hashing and observation
# ---------------------------------------------------------------------------------------------------------------------------------
class Ctx:
    """Per-run state: pacman database, a hash cache keyed by real path and byte counters."""

    def __init__(self, db):
        self.db = db
        self.hashes = {}
        self.bytes = 0
        self.errors = []

    def sha256(self, path):
        real = os.path.realpath(path)
        if real in self.hashes:
            return self.hashes[real]
        h = hashlib.sha256()
        buf = bytearray(4 << 20)
        view = memoryview(buf)
        with open(real, "rb", buffering=0) as f:
            while True:
                n = f.readinto(buf)
                if not n:
                    break
                h.update(view[:n])
                self.bytes += n
        self.hashes[real] = h.hexdigest()
        return self.hashes[real]


def sha256_bytes(data):
    return hashlib.sha256(data).hexdigest()


def sha256_small(path):
    with open(path, "rb") as f:
        return sha256_bytes(f.read())


def canon(path):
    """Path with directory symlinks resolved but the final component kept (how pacman lists it)."""
    d, b = os.path.split(path)
    return os.path.join(os.path.realpath(d), b)


def claim(ctx, path, disk_sha):
    """(owner label, package-declared sha256, agrees) for the regular file `path`."""
    owner = ctx.db.owner_of(path)
    if not owner:
        return None, None, None
    kv = ctx.db.mtree(owner).get(path)
    pkg_sha = kv.get("sha256digest") if kv else None
    return ctx.db.label(owner), pkg_sha, (pkg_sha == disk_sha if pkg_sha else None)


def observe(ctx, path):
    """One input as a JSON-able record. Never raises for ordinary filesystem states; unreadable files become kind=error."""
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        return {"kind": "absent"}
    except OSError as e:
        return {"kind": "error", "error": "%s: %s" % (type(e).__name__, e.strerror or e)}
    try:
        if stat.S_ISLNK(st.st_mode):
            rec = {"kind": "symlink", "target": os.readlink(path), "realpath": os.path.realpath(path)}
            owner = ctx.db.owner_of(canon(path))
            rec["owner"] = ctx.db.label(owner) if owner else None
            try:
                rst = os.stat(path)
            except OSError:
                rec["dangling"] = True
                return rec
            if stat.S_ISDIR(rst.st_mode):
                rec["target_kind"] = "dir"
            elif stat.S_ISREG(rst.st_mode):
                rec["size"] = rst.st_size
                rec["mode"] = "%04o" % stat.S_IMODE(rst.st_mode)
                rec["sha256"] = ctx.sha256(path)
                own, psha, ok = claim(ctx, rec["realpath"], rec["sha256"])
                rec["real_owner"], rec["pkg_sha256"], rec["pkg_match"] = own, psha, ok
            else:
                rec["target_kind"] = "other"
            return rec
        if stat.S_ISREG(st.st_mode):
            rec = {"kind": "file", "size": st.st_size, "mode": "%04o" % stat.S_IMODE(st.st_mode), "sha256": ctx.sha256(path)}
            own, psha, ok = claim(ctx, canon(path), rec["sha256"])
            rec["owner"], rec["pkg_sha256"], rec["pkg_match"] = own, psha, ok
            return rec
        if stat.S_ISDIR(st.st_mode):
            return {"kind": "dir"}
        return {"kind": "other", "mode": "%o" % stat.S_IFMT(st.st_mode)}
    except OSError as e:
        return {"kind": "error", "error": "%s: %s" % (type(e).__name__, e.strerror or e)}


def expand_glob(pattern):
    out = []
    for p in sorted(globmod.glob(pattern)):
        if os.path.isdir(p) and not os.path.islink(p):
            continue
        out.append(p)
    return out


def expand_tree(root):
    out = []
    if not os.path.isdir(root):
        return out
    for dirpath, dirnames, filenames in os.walk(root, topdown=True, followlinks=False):
        dirnames.sort()
        for d in list(dirnames):
            p = os.path.join(dirpath, d)
            if os.path.islink(p):
                out.append(p)
        for f in sorted(filenames):
            out.append(os.path.join(dirpath, f))
    return sorted(out)


def expand_group(kind, pattern):
    return expand_glob(pattern) if kind == "glob" else expand_tree(pattern)


# ---------------------------------------------------------------------------------------------------------------------------------
# pacman local database (read-only parsing of /var/lib/pacman/local)
# ---------------------------------------------------------------------------------------------------------------------------------
def parse_sections(text):
    sec, cur = {}, None
    for line in text.splitlines():
        m = re.match(r"^%([A-Z0-9_]+)%$", line)
        if m:
            cur = sec.setdefault(m.group(1), [])
        elif line == "":
            cur = None
        elif cur is not None:
            cur.append(line)
    return sec


def unvis(raw):
    """mtree escapes ( \\NNN octal, \\\\ ) -> str."""
    b = re.sub(rb"\\([0-7]{3})", lambda m: bytes([int(m.group(1), 8) & 0xFF]), raw.encode("utf-8", "surrogateescape"))
    return os.fsdecode(b.replace(b"\\\\", b"\\"))


def parse_mtree(text):
    """{'/abs/path': {key: value}} with /set defaults applied (the leading './' becomes '/')."""
    defaults, out = {}, {}
    for line in text.splitlines():
        if not line or line.startswith("#"):
            continue
        parts = line.split(" ")
        kv = dict(p.split("=", 1) for p in parts[1:] if "=" in p)
        if parts[0] == "/set":
            defaults.update(kv)
            continue
        if parts[0] == "/unset":
            for k in parts[1:]:
                defaults.pop(k, None)
            continue
        path = unvis(parts[0])
        path = "/" + path[2:] if path.startswith("./") else path
        merged = dict(defaults)
        merged.update(kv)
        out[path] = merged
    return out


class PacmanDB:
    def __init__(self, root):
        self.root = root
        self.pkgs = {}
        self._owners = None
        self._backup = {}
        self._mtrees = {}
        if not os.path.isdir(root):
            return
        for d in sorted(os.listdir(root)):
            desc = os.path.join(root, d, "desc")
            try:
                with open(desc, encoding="utf-8", errors="replace") as f:
                    fields = parse_sections(f.read())
            except OSError:
                continue
            if "NAME" in fields and "VERSION" in fields:
                self.pkgs[fields["NAME"][0]] = {"dir": os.path.join(root, d), "fields": fields}

    def label(self, name):
        return "%s %s" % (name, self.pkgs[name]["fields"]["VERSION"][0])

    def _load_owners(self):
        if self._owners is not None:
            return
        owners = {}
        for name, p in self.pkgs.items():
            try:
                with open(os.path.join(p["dir"], "files"), encoding="utf-8", errors="surrogateescape") as f:
                    sec = parse_sections(f.read())
            except OSError:
                continue
            for rel in sec.get("FILES", []):
                if not rel.endswith("/"):
                    owners.setdefault("/" + rel, name)
            self._backup[name] = {"/" + line.split("\t", 1)[0] for line in sec.get("BACKUP", [])}
        self._owners = owners

    def owner_of(self, abspath):
        self._load_owners()
        return self._owners.get(abspath)

    def backup(self, name):
        self._load_owners()
        return self._backup.get(name, set())

    def mtree(self, name):
        if name not in self._mtrees:
            path = os.path.join(self.pkgs[name]["dir"], "mtree")
            try:
                with gzip.open(path, "rt", encoding="utf-8", errors="surrogateescape") as f:
                    self._mtrees[name] = parse_mtree(f.read())
            except (OSError, EOFError):
                self._mtrees[name] = {}
        return self._mtrees[name]

    def record(self, name):
        p = self.pkgs[name]
        meta = {k: v for k, v in p["fields"].items() if k not in VOLATILE_DESC}

        def sha(fn):
            try:
                return sha256_small(os.path.join(p["dir"], fn))
            except OSError:
                return None

        return {
            "version": p["fields"]["VERSION"][0],
            "meta": meta,
            "mtree_sha256": sha("mtree"),
            "files_sha256": sha("files"),
            "installed_epoch": (p["fields"].get("INSTALLDATE") or [None])[0],
            "reason": (p["fields"].get("REASON") or ["0"])[0],
        }


# ---------------------------------------------------------------------------------------------------------------------------------
# probes (version/diagnostic commands) and site-packages
# ---------------------------------------------------------------------------------------------------------------------------------
def run_probe(argv, timeout=60, extra_env=None):
    rec = {"exit": None, "output": "", "output_sha256": None, "error": None}
    try:
        p = subprocess.run(argv, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, env=dict(PROBE_ENV, **(extra_env or {})),
                           timeout=timeout)
    except (FileNotFoundError, PermissionError, NotADirectoryError) as e:
        rec["error"] = "cannot execute: %s" % type(e).__name__
        return rec
    except subprocess.TimeoutExpired:
        rec["error"] = "timeout after %ds" % timeout
        return rec
    rec["exit"] = p.returncode
    rec["output_sha256"] = sha256_bytes(p.stdout)
    rec["output"] = p.stdout.decode("utf-8", "replace")[:OUTPUT_KEEP]
    return rec


def resolve_command(name):
    """Absolute real path of `name` on PATH; a mise shim is resolved through `mise which` (read-only)."""
    for d in os.environ.get("PATH", PROBE_ENV["PATH"]).split(":"):
        cand = os.path.join(d, name)
        if os.path.isfile(cand) and os.access(cand, os.X_OK):
            real = os.path.realpath(cand)
            if os.path.basename(real) == name:
                return real
            home = {"HOME": os.environ["HOME"]} if os.environ.get("HOME") else None
            r = run_probe(["mise", "which", name], timeout=20, extra_env=home)
            out = r["output"].strip()
            if r["exit"] == 0 and out.startswith("/") and os.path.isfile(out):
                return os.path.realpath(out)
            return real
    return None


def scan_site(dirpath):
    out = {}
    for entry in sorted(os.listdir(dirpath)):
        if not (entry.endswith(".dist-info") or entry.endswith(".egg-info")):
            continue
        d = os.path.join(dirpath, entry)
        if os.path.isdir(d):
            meta, record = os.path.join(d, "METADATA"), os.path.join(d, "RECORD")
            if not os.path.isfile(meta):
                meta = os.path.join(d, "PKG-INFO")
        else:
            meta, record = d, None
        rec = {"name": None, "version": None, "metadata_sha256": None, "record_sha256": None}
        try:
            with open(meta, "rb") as f:
                data = f.read()
            rec["metadata_sha256"] = sha256_bytes(data)
            for line in data.decode("utf-8", "replace").splitlines()[:80]:
                if not line:
                    break
                if line.startswith("Name: "):
                    rec["name"] = line[6:].strip()
                elif line.startswith("Version: "):
                    rec["version"] = line[9:].strip()
            if record and os.path.isfile(record):
                rec["record_sha256"] = sha256_small(record)
        except OSError:
            pass
        out[entry] = rec
    return out


# ---------------------------------------------------------------------------------------------------------------------------------
# what is pinned
# ---------------------------------------------------------------------------------------------------------------------------------
def default_spec(stage=STAGE, with_debs=False, site=()):
    files = []  # (role, path, required)

    def add(role, required, *paths):
        files.extend((role, p, required) for p in paths)

    add("cuda-wrapper", True, "/usr/bin/xavier-cuda-12.6-env", CUDA + "/lib64", CUDA + "/include")
    add("cuda-wrapper", False, "/usr/local/cuda", CUDA + "/version.json", CUDA + "/version.txt")
    add("compiler", True, "/usr/bin/gcc-12", "/usr/bin/g++-12", "/usr/bin/aarch64-linux-gnu-gcc-12", "/usr/bin/aarch64-linux-gnu-g++-12")
    add("compiler", False, "/usr/bin/aarch64-linux-gnu-cpp-12", "/usr/bin/gcc", "/usr/bin/g++", "/usr/bin/cc", "/usr/bin/c++")
    add("binutils", True, *["/usr/bin/" + t for t in ("ld", "as", "ar", "nm", "objdump", "objcopy", "readelf", "strip", "ranlib")])
    add("build-tool", True, "/usr/bin/cmake", "/usr/bin/ninja", "/usr/bin/make", "/usr/bin/git", "/usr/bin/pkgconf", "/usr/bin/bsdtar",
        "/usr/bin/flock")
    add("build-tool", False, "/usr/bin/ccache", "/usr/bin/unzip")
    add("python", True, "/usr/bin/python3", "/usr/lib/libpython3.14.so", "/usr/lib/libpython3.14.so.1.0",
        "/usr/include/python3.14/Python.h", "/usr/include/python3.14/pyconfig.h")
    add("system-lib", True, "/usr/lib/ld-linux-aarch64.so.1", "/usr/lib/libc.so.6", "/usr/lib/libm.so.6", "/usr/lib/libpthread.so.0",
        "/usr/lib/libgomp.so.1", "/usr/lib/libstdc++.so.6", "/usr/lib/libgcc_s.so.1")
    add("system-lib", False, "/usr/lib/libdl.so.2", "/usr/lib/librt.so.1", "/usr/lib/libgomp.so", "/usr/lib/libatomic.so.1")
    add("host", False, "/run/xavier/userland", "/etc/nv_tegra_release", "/etc/os-release")
    add("stage-provenance", False, stage + "/PKGBUILD", stage + "/makepkg.conf")
    cufile = stage + "/extra/root" + CUDA_TGT
    add("cufile", True, cufile + "/include/cufile.h", cufile + "/lib/libcufile.so")

    commands = [("uv", "build-tool", True)]
    globs = [  # (role, pattern, optional)
        ("cuda-lib", CUDA_TGT + "/lib/*", False),
        ("driver-lib", "/usr/lib/aarch64-linux-gnu/nvidia/libcuda.so*", False),
        ("driver-lib", "/usr/lib/aarch64-linux-gnu/nvidia/libnvcucompat.so*", True),
        ("driver-lib", "/usr/lib/aarch64-linux-gnu/nvidia/libnvcudla.so*", True),
        ("driver-lib", "/usr/lib/aarch64-linux-gnu/nvidia/libnvos.so*", True),
        ("driver-lib", "/usr/lib/aarch64-linux-gnu/nvidia/libnvrm_*.so*", True),
        ("cufile", stage + "/extra/libcufile*.deb", False),
    ]
    trees = [  # (role, root, optional)
        ("cuda-bin", CUDA + "/bin", False),
        ("cuda-nvvm", CUDA + "/nvvm", False),
        ("cuda-include", CUDA_TGT + "/include", False),
        ("host-headers", "/usr/local/cuda-host-headers-2.35", False),
        ("python-headers", "/usr/include/python3.14", False),
    ]
    if with_debs:
        globs.append(("stage-deb", stage + "/debs/*.deb", True))
        globs.append(("stage-deb", stage + "/extra/*.deb", True))

    gxx = "/usr/bin/g++-12"
    probes = [  # (id, argv, optional, discover)  argv items "@cmd:NAME" are replaced by the resolved path of NAME
        ("nvcc-version", ["/usr/bin/xavier-cuda-12.6-env", "nvcc", "--version"], False, False),
        ("cuda-env", ["/usr/bin/xavier-cuda-12.6-env", "/usr/bin/env"], False, False),
        ("gcc12-version", ["/usr/bin/gcc-12", "--version"], False, False),
        ("gxx12-version", [gxx, "--version"], False, False),
        ("gxx12-dumpfullversion", [gxx, "-dumpfullversion", "-dumpmachine"], False, False),
        ("gxx12-search-dirs", [gxx, "-print-search-dirs"], False, False),
        ("gxx12-preprocessor-config", [gxx, "-E", "-v", "-x", "c++", "/dev/null"], False, False),
        ("gcc-system-version", ["/usr/bin/gcc", "--version"], True, False),
        ("python-config", ["/usr/bin/python3", "-I", "-c",
                           "import sys,sysconfig,platform;print(sys.version);print(platform.python_version(),platform.python_implementation());"
                           "v=sysconfig.get_config_vars();[print(k,'=',v.get(k)) for k in "
                           "('CC','CXX','CFLAGS','LDFLAGS','SOABI','MULTIARCH','Py_GIL_DISABLED','LIBDIR','INCLUDEPY')]"], False, False),
        ("glibc-banner", ["/usr/lib/libc.so.6"], False, False),
        ("ld-version", ["/usr/bin/ld", "--version"], False, False),
        ("as-version", ["/usr/bin/as", "--version"], False, False),
        ("cmake-version", ["/usr/bin/cmake", "--version"], False, False),
        ("ninja-version", ["/usr/bin/ninja", "--version"], False, False),
        ("make-version", ["/usr/bin/make", "--version"], False, False),
        ("git-version", ["/usr/bin/git", "--version"], False, False),
        ("ccache-version", ["/usr/bin/ccache", "--version"], True, False),
        ("uv-version", ["@cmd:uv", "--version"], False, False),
    ]
    for name in ("cc1", "cc1plus", "collect2", "lto-wrapper", "lto1"):
        probes.append(("gxx12-prog-" + name, [gxx, "-print-prog-name=" + name], False, True))
    for name in ("libgcc.a", "libgcc_s.so", "libgcc_eh.a", "libstdc++.so", "libstdc++.a", "libgomp.so", "libatomic.so", "crtbeginS.o",
                 "crtendS.o", "libc.so"):
        probes.append(("gxx12-file-" + name, [gxx, "-print-file-name=" + name], False, True))
    probes.append(("gxx12-libgcc-file", [gxx, "-print-libgcc-file-name"], False, True))
    return {"files": files, "commands": commands, "globs": globs, "trees": trees, "probes": probes, "pkg_re": PKG_RE,
            "pacman_db": PACMAN_DB, "site": list(site), "stage": stage}


# ---------------------------------------------------------------------------------------------------------------------------------
# capture
# ---------------------------------------------------------------------------------------------------------------------------------
def host_info():
    try:
        with open("/run/xavier/userland") as f:
            userland = f.read().strip()
    except OSError:
        userland = None
    return {"hostname": platform.node(), "kernel": platform.release(), "machine": platform.machine(), "userland": userland}


def content_digest(lock):
    body = {k: v for k, v in lock.items() if k != "content_sha256"}
    return sha256_bytes(json.dumps(body, sort_keys=True, separators=(",", ":")).encode())


def capture(spec, script_sha256=None):
    """Returns (lock, warnings). Raises Fatal with every problem listed when a required input is missing or unreadable."""
    db = PacmanDB(spec["pacman_db"])
    ctx = Ctx(db)
    problems, warnings = [], []
    entries, groups, probes = {}, [], []
    paths = {}  # path -> (role, required)
    for role, p, req in spec["files"]:
        paths.setdefault(p, (role, req))
    resolved = {}
    for name, role, req in spec["commands"]:
        real = resolve_command(name)
        if real is None:
            if req:
                problems.append("required command not found: %s" % name)
        else:
            resolved[name] = real
            paths.setdefault(real, (role, req))

    for pid, argv, optional, discover in spec["probes"]:
        argv = [resolved.get(a[5:], a) if a.startswith("@cmd:") else a for a in argv]
        rec = run_probe(argv)
        if argv and argv[0].startswith("@cmd:"):
            rec["error"] = "unresolved command"
        rec.update({"id": pid, "argv": argv, "optional": optional})
        if (rec["error"] or rec["exit"] != 0) and not optional:
            problems.append("probe %s failed: %s" % (pid, rec["error"] or "exit %s" % rec["exit"]))
        if discover and rec["exit"] == 0:
            out = rec["output"].strip()
            if out.startswith("/"):
                paths.setdefault(os.path.normpath(out), ("gcc-discovered", False))
        probes.append(rec)

    for role, pattern, optional in spec["globs"]:
        members = expand_glob(pattern)
        if not members and not optional:
            problems.append("no file matches required pattern %s" % pattern)
        groups.append({"kind": "glob", "pattern": pattern, "role": role, "optional": optional, "members": members})
        for m in members:
            paths.setdefault(m, (role, not optional))
    for role, root, optional in spec["trees"]:
        members = expand_tree(root)
        if not members and not optional:
            problems.append("required tree is missing or empty: %s" % root)
        groups.append({"kind": "tree", "pattern": root, "role": role, "optional": optional, "members": members})
        for m in members:
            paths.setdefault(m, (role, not optional))

    t0 = time.time()
    for i, (p, (role, req)) in enumerate(sorted(paths.items())):
        rec = observe(ctx, p)
        rec["role"] = role
        if rec["kind"] == "absent" and req:
            problems.append("required input is missing: %s" % p)
        elif rec["kind"] in ("error", "dir", "other"):
            problems.append("cannot pin %s: %s" % (p, rec.get("error") or rec["kind"]))
        elif rec.get("dangling"):
            (problems if req else warnings).append("dangling symlink: %s -> %s" % (p, rec["target"]))
        elif rec.get("pkg_match") is False:
            warnings.append("differs from its package's mtree digest: %s (%s)" % (p, rec.get("owner") or rec.get("real_owner")))
        entries[p] = rec
    if problems:
        raise Fatal("capture refused:\n  " + "\n  ".join(problems))

    pinned = set()
    for rec in entries.values():
        for k in ("owner", "real_owner"):
            if rec.get(k):
                pinned.add(rec[k].rsplit(" ", 1)[0])
    rx = re.compile(spec["pkg_re"])
    pinned.update(n for n in db.pkgs if rx.match(n))
    packages = {n: db.record(n) for n in sorted(pinned) if n in db.pkgs}
    inventory = {n: db.pkgs[n]["fields"]["VERSION"][0] for n in sorted(db.pkgs)}
    unowned = sorted(p for p, r in entries.items() if r["kind"] != "absent" and not r.get("owner") and not r.get("real_owner")
                     and r["role"] not in ("host", "stage-provenance", "cufile", "stage-deb"))
    if unowned:
        warnings.append("%d pinned path(s) are owned by no installed package (hashed anyway), e.g. %s" % (len(unowned), unowned[0]))

    site = {}
    for d in spec["site"]:
        if not os.path.isdir(d):
            raise Fatal("--site-packages is not a directory: %s" % d)
        site[os.path.realpath(d)] = scan_site(d)

    lock = {
        "schema": SCHEMA,
        "notice": NOTICE,
        "captured_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "script_sha256": script_sha256,
        "host": host_info(),
        "spec": {"pkg_re": spec["pkg_re"], "stage": spec["stage"], "with_debs": any(g["role"] == "stage-deb" for g in groups)},
        "entries": entries,
        "groups": groups,
        "probes": probes,
        "packages": packages,
        "inventory": inventory,
        "site_packages": site,
        "stats": {"hashed_bytes": ctx.bytes, "seconds": round(time.time() - t0, 1)},
    }
    lock["content_sha256"] = content_digest(lock)
    return lock, warnings


# ---------------------------------------------------------------------------------------------------------------------------------
# verify
# ---------------------------------------------------------------------------------------------------------------------------------
def short(v):
    s = str(v)
    return s[:12] + "…" if re.fullmatch(r"[0-9a-f]{64}", s) else s


def diff_rec(old, new):
    keys = sorted(set(old) | set(new))
    parts = ["%s %s -> %s" % (k, short(old.get(k)), short(new.get(k))) for k in keys if k != "role" and old.get(k) != new.get(k)]
    return "; ".join(parts)


def verify(lock, deep=False, spec_override=None):
    """Returns findings: list of (severity, subject, detail). Severity CHANGED/MISSING/UNEXPECTED fail; INFO does not."""
    if lock.get("schema") != SCHEMA:
        raise Fatal("not a %s file" % SCHEMA)
    if lock.get("content_sha256") != content_digest(lock):
        raise Fatal("the lock file's content_sha256 does not match its content (changed or corrupted)")
    f = []
    db = PacmanDB((spec_override or {}).get("pacman_db", PACMAN_DB))
    ctx = Ctx(db)

    for p, old in sorted(lock["entries"].items()):
        new = observe(ctx, p)
        new["role"] = old.get("role")
        if new == old:
            continue
        if new["kind"] == "absent":
            f.append(("MISSING", p, "was %s, now absent" % old["kind"]))
        elif old["kind"] == "absent":
            f.append(("CHANGED", p, "was absent when captured, now exists (%s)" % new["kind"]))
        else:
            f.append(("CHANGED", p, diff_rec(old, new)))

    for g in lock["groups"]:
        now = set(expand_group(g["kind"], g["pattern"]))
        for extra in sorted(now - set(g["members"])):
            f.append(("UNEXPECTED", extra, "new file under %s %s (not in the lock)" % (g["kind"], g["pattern"])))

    for old in lock["probes"]:
        new = run_probe(old["argv"])
        if new["error"] != old["error"] or new["exit"] != old["exit"] or new["output_sha256"] != old["output_sha256"]:
            sev = "MISSING" if new["error"] and not old["error"] else "CHANGED"
            detail = new["error"] or ("exit %s -> %s; output differs" % (old["exit"], new["exit"]) if new["exit"] != old["exit"]
                                      else "output differs")
            f.append((sev, "probe %s (%s)" % (old["id"], " ".join(shlex.quote(a) for a in old["argv"][:3])), detail))

    locked = lock["packages"]
    for name, old in sorted(locked.items()):
        if name not in db.pkgs:
            f.append(("MISSING", "package " + name, "was %s, no longer installed" % old["version"]))
            continue
        new = db.record(name)
        for k in ("version", "meta", "mtree_sha256", "files_sha256"):
            if new[k] != old[k]:
                f.append(("CHANGED", "package " + name, "%s %s -> %s" % (k, short(old[k]) if k != "meta" else "metadata",
                                                                       short(new[k]) if k != "meta" else "metadata differs")))
        if new["installed_epoch"] != old["installed_epoch"] and all(new[k] == old[k] for k in ("version", "meta", "mtree_sha256")):
            f.append(("INFO", "package " + name, "reinstalled with identical version and mtree (install date changed)"))
    rx = re.compile(lock["spec"]["pkg_re"])
    for name in sorted(db.pkgs):
        if name not in locked and rx.match(name):
            f.append(("UNEXPECTED", "package " + name, "build-relevant package installed after capture (%s)" % db.pkgs[name]["fields"]["VERSION"][0]))

    inv = lock["inventory"]
    cur = {n: db.pkgs[n]["fields"]["VERSION"][0] for n in db.pkgs}
    drift = ["+%s %s" % (n, v) for n, v in cur.items() if n not in inv] + ["-%s %s" % (n, v) for n, v in inv.items() if n not in cur] \
        + ["%s %s->%s" % (n, inv[n], v) for n, v in cur.items() if n in inv and inv[n] != v]
    if drift:
        f.append(("INFO", "package inventory", "%d unrelated or all-package differences since capture: %s%s" % (
            len(drift), ", ".join(sorted(drift)[:8]), " ..." if len(drift) > 8 else "")))

    for d, old_dists in sorted(lock["site_packages"].items()):
        if not os.path.isdir(d):
            f.append(("MISSING", "site-packages " + d, "directory is gone"))
            continue
        new_dists = scan_site(d)
        for k in sorted(set(old_dists) | set(new_dists)):
            if k not in new_dists:
                f.append(("MISSING", "%s/%s" % (d, k), "dist-info gone"))
            elif k not in old_dists:
                f.append(("UNEXPECTED", "%s/%s" % (d, k), "dist-info added after capture"))
            elif new_dists[k] != old_dists[k]:
                f.append(("CHANGED", "%s/%s" % (d, k), diff_rec(old_dists[k], new_dists[k])))

    hnow, hold = host_info(), lock.get("host", {})
    for k in sorted(hold):
        if hold[k] != hnow.get(k):
            f.append(("INFO", "host " + k, "%s -> %s" % (hold[k], hnow.get(k))))

    if deep:
        for name in sorted(locked):
            if name in db.pkgs:
                f.extend(deep_package(ctx, db, name))
    return f


def deep_package(ctx, db, name):
    out, backup = [], db.backup(name)
    for path, kv in sorted(db.mtree(name).items()):
        if kv.get("type", "file") != "file" or "sha256digest" not in kv or path.startswith("/."):
            continue
        if path in backup:
            continue
        try:
            st = os.lstat(path)
        except OSError:
            out.append(("MISSING", "deep %s: %s" % (name, path), "listed in the package's mtree, absent on disk"))
            continue
        if not stat.S_ISREG(st.st_mode):
            out.append(("CHANGED", "deep %s: %s" % (name, path), "no longer a regular file"))
        elif "size" in kv and int(kv["size"]) != st.st_size:
            out.append(("CHANGED", "deep %s: %s" % (name, path), "size %s -> %d" % (kv["size"], st.st_size)))
        elif ctx.sha256(path) != kv["sha256digest"]:
            out.append(("CHANGED", "deep %s: %s" % (name, path), "content differs from the package's mtree digest"))
    return out


def report(findings, verbose=False, lock=None, out=sys.stdout):
    failing = [x for x in findings if x[0] in GREEN_FAIL]
    for sev, subj, detail in sorted(findings, key=lambda x: (x[0] == "INFO", x[0], x[1])):
        if sev == "INFO" and not verbose and not subj.startswith(("package inventory", "host ")):
            continue
        print("%-10s %s: %s" % (sev, subj, detail), file=out)
    counts = {s: sum(1 for x in findings if x[0] == s) for s in ("CHANGED", "MISSING", "UNEXPECTED", "INFO")}
    print("", file=out)
    if lock:
        print("lock: captured %s on %s (kernel %s, userland %s); %d entries, %d packages, %d probes" % (
            lock.get("captured_utc"), lock["host"].get("hostname"), lock["host"].get("kernel"), lock["host"].get("userland"),
            len(lock["entries"]), len(lock["packages"]), len(lock["probes"])), file=out)
    print("result: %s (%d changed, %d missing, %d unexpected, %d info)" % (
        "FAIL - recorded toolchain inputs differ from the lock" if failing else "OK - every recorded input matches the lock",
        counts["CHANGED"], counts["MISSING"], counts["UNEXPECTED"], counts["INFO"]), file=out)
    print("note: " + NOTICE, file=out)
    return 1 if failing else 0


# ---------------------------------------------------------------------------------------------------------------------------------
# command line, ssh transport
# ---------------------------------------------------------------------------------------------------------------------------------
def own_source():
    with open(os.path.abspath(__file__), "rb") as f:
        return f.read()


def ssh_run(host, python, args, payload, capture_stdout):
    src = own_source()
    remote = " ".join(shlex.quote(x) for x in [python, "-c", BOOT, str(len(src))] + args + ["--script-sha256", sha256_bytes(src)])
    p = subprocess.run(["ssh", "-o", "BatchMode=yes", host, remote], input=src + payload,
                       stdout=subprocess.PIPE if capture_stdout else None)
    return p.returncode, p.stdout


def write_lock(path, lock, force):
    if os.path.exists(path) and not force:
        raise Fatal("%s exists (use --force to replace it)" % path)
    tmp = "%s.tmp.%d" % (path, os.getpid())
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(lock, f, indent=1, sort_keys=True)
        f.write("\n")
    os.replace(tmp, path)


def cmd_capture(a):
    if a.ssh:
        args = ["capture", "--remote"] + (["--with-debs"] if a.with_debs else []) + ["--stage-dir", a.stage_dir]
        for d in a.site_packages:
            args += ["--site-packages", d]
        rc, out = ssh_run(a.ssh, a.remote_python, args, b"", True)
        if rc != 0:
            raise Fatal("remote capture failed (exit %d)" % rc)
        lock = json.loads(out.decode("utf-8"))
        if lock.get("schema") != SCHEMA or lock.get("content_sha256") != content_digest(lock):
            raise Fatal("remote capture returned a malformed or corrupted lock")
        warnings = []
    else:
        require_board()
        lock, warnings = capture(default_spec(a.stage_dir, a.with_debs, a.site_packages), a.script_sha256 or sha256_bytes(own_source()))
        if a.remote:
            for w in warnings:
                log("warning: " + w)
            sys.stdout.write(json.dumps(lock, sort_keys=True))
            return 0
    if not a.output:
        raise Fatal("--output LOCK.json is required")
    write_lock(a.output, lock, a.force)
    for w in warnings:
        log("warning: " + w)
    s = lock["stats"]
    log("wrote %s: %d entries (%.2f GiB hashed in %ss), %d packages, %d probes, content_sha256 %s" % (
        a.output, len(lock["entries"]), s["hashed_bytes"] / 2**30, s["seconds"], len(lock["packages"]), len(lock["probes"]),
        lock["content_sha256"]))
    log("note: " + NOTICE)
    return 0


def cmd_verify(a):
    raw = sys.stdin.buffer.read() if a.lock == "-" else open(a.lock, "rb").read()
    if a.ssh:
        args = ["verify", "-"] + (["--deep"] if a.deep else []) + (["--verbose"] if a.verbose else [])
        rc, _ = ssh_run(a.ssh, a.remote_python, args, raw, False)
        return rc
    require_board()
    lock = json.loads(raw.decode("utf-8"))
    return report(verify(lock, deep=a.deep), a.verbose, lock)


def require_board():
    if not sys.platform.startswith("linux"):
        raise Fatal("this reads the board's toolchain: run it on the board, or pass --ssh HOST from a workstation")


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    for name in ("capture", "verify"):
        p = sub.add_parser(name)
        p.add_argument("--ssh", metavar="HOST", help="run on this board over ssh (read-only; the script is streamed to python3 on stdin)")
        p.add_argument("--remote-python", default="python3", help="python on the board for --ssh (default python3)")
        p.add_argument("--remote", action="store_true", help=argparse.SUPPRESS)
        p.add_argument("--script-sha256", help=argparse.SUPPRESS)
        if name == "capture":
            p.add_argument("--output", metavar="LOCK.json")
            p.add_argument("--force", action="store_true", help="replace an existing lock file")
            p.add_argument("--with-debs", action="store_true", help="also hash stage debs/*.deb and extra/*.deb (about 3 GiB)")
            p.add_argument("--site-packages", action="append", default=[], metavar="DIR", help="also record dist-info hashes of DIR")
            p.add_argument("--stage-dir", default=STAGE)
        else:
            p.add_argument("lock", help="lock file, or - for stdin")
            p.add_argument("--deep", action="store_true", help="also hash every file of each recorded package against its mtree (GiBs)")
            p.add_argument("--verbose", action="store_true", help="also print non-gating INFO lines")
    sub.add_parser("selftest")
    a = ap.parse_args(argv)
    try:
        if a.cmd == "selftest":
            return selftest()
        return cmd_capture(a) if a.cmd == "capture" else cmd_verify(a)
    except Fatal as e:
        print("error: %s" % e, file=sys.stderr)
        return 2


# ---------------------------------------------------------------------------------------------------------------------------------
# selftest: a fake root and a fake pacman database in a temporary directory; nothing outside it is touched
# ---------------------------------------------------------------------------------------------------------------------------------
def selftest():
    def check(cond, what):
        if not cond:
            raise AssertionError("selftest failed: " + what)

    def put(path, data):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "wb") as f:
            f.write(data)

    assert parse_mtree("#mtree\n/set type=file mode=644\n./a\\040b size=3 sha256digest=ab\n./d type=dir\n")["/a b"]["sha256digest"] == "ab"
    check(unvis("a\\040b\\\\c") == "a b\\c", "mtree unescape")
    with tempfile.TemporaryDirectory() as tmp:
        root = os.path.join(tmp := os.path.realpath(tmp), "root")
        db = os.path.join(tmp, "db")
        tool, lib, hdr = root + "/bin/tool", root + "/lib/libx.so.1", root + "/inc/a.h"
        put(tool, b"tool-v1")
        put(lib, b"lib-v1")
        put(hdr, b"hdr-v1")
        os.symlink("libx.so.1", root + "/lib/libx.so")
        os.chmod(tool, 0o755)

        pk = os.path.join(db, "fakepkg-1.0-1")
        os.makedirs(pk)
        put(pk + "/desc", b"%NAME%\nfakepkg\n\n%VERSION%\n1.0-1\n\n%INSTALLDATE%\n1\n\n%REASON%\n1\n")
        # The fake root is not '/', so the package lists real absolute paths (pacman's own lists are relative to '/').
        put(pk + "/files", ("%FILES%\n" + "\n".join(x.lstrip("/") for x in (tool, lib, hdr, root + "/lib/libx.so")) + "\n").encode())
        with gzip.open(pk + "/mtree", "wt") as m:
            m.write("#mtree\n/set type=file\n" + "\n".join("./%s size=%d sha256digest=%s" % (p.lstrip("/"), len(d), sha256_bytes(d)) for p, d in
                    ((tool, b"tool-v1"), (lib, b"lib-v1"), (hdr, b"hdr-v1"))) + "\n")
        site = os.path.join(tmp, "site")
        os.makedirs(site + "/foo-1.0.dist-info")
        put(site + "/foo-1.0.dist-info/METADATA", b"Metadata-Version: 2.1\nName: foo\nVersion: 1.0\n\nbody\n")
        put(site + "/foo-1.0.dist-info/RECORD", b"foo.py,,\n")

        spec = {
            "files": [("tool", tool, True), ("opt", root + "/bin/optional", False)], "commands": [],
            "globs": [("lib", root + "/lib/*", False)], "trees": [("inc", root + "/inc", False)],
            "probes": [("echo", [sys.executable, "-c", "print('probe-v1')"], False, False),
                       ("disc", [sys.executable, "-c", "print(%r)" % (root + "/inc/found.h")], False, True)],
            "pkg_re": r"^(fake.*)$", "pacman_db": db, "site": [site], "stage": root,
        }
        put(root + "/inc/found.h", b"found")
        lock, warns = capture(spec)
        check(lock["entries"][tool]["owner"] == "fakepkg 1.0-1" and lock["entries"][tool]["pkg_match"] is True, "owner and mtree agreement")
        check(lock["entries"][root + "/lib/libx.so"]["real_owner"] == "fakepkg 1.0-1", "symlink real owner")
        check(lock["entries"][root + "/bin/optional"]["kind"] == "absent", "optional absence is recorded")
        check(root + "/inc/found.h" in lock["entries"], "probe discovery adds a path")
        check("fakepkg" in lock["packages"] and lock["inventory"]["fakepkg"] == "1.0-1", "package metadata")
        text = json.dumps(lock)
        check("tool-v1" not in text, "no file content is stored in the lock")
        lock = json.loads(text)

        def run(lk, **kw):
            return verify(lk, spec_override={"pacman_db": db}, **kw)

        check([x for x in run(lock) if x[0] in GREEN_FAIL] == [], "unchanged tree verifies clean")
        check(all(x[0] == "INFO" for x in run(lock, deep=True)), "deep check clean")
        os.remove(lib)
        try:
            capture(spec)
            check(False, "required dangling symlink must prevent capture")
        except Fatal:
            pass
        put(lib, b"lib-v1")

        def kinds(lk):
            return sorted((s, os.path.basename(p)) for s, p, _d in run(lk) if s in GREEN_FAIL)

        put(tool, b"tool-v2")
        check(("CHANGED", "tool") in kinds(lock), "changed file detected")
        put(tool, b"tool-v1")
        os.remove(lib)
        check(("MISSING", "libx.so.1") in kinds(lock), "missing file detected")
        put(lib, b"lib-v1")
        put(root + "/inc/new.h", b"n")
        check(("UNEXPECTED", "new.h") in kinds(lock), "new file in a tree detected")
        os.remove(root + "/inc/new.h")
        put(root + "/bin/optional", b"x")
        check(("CHANGED", "optional") in kinds(lock), "formerly absent input appearing is detected")
        os.remove(root + "/bin/optional")
        put(site + "/foo-1.0.dist-info/RECORD", b"foo.py,,changed\n")
        check(("CHANGED", "foo-1.0.dist-info") in kinds(lock), "site-packages change detected")
        put(site + "/foo-1.0.dist-info/RECORD", b"foo.py,,\n")
        tampered = json.loads(text)
        tampered["probes"][0]["output_sha256"] = "0" * 64
        try:
            run(tampered)
            check(False, "a hand-edited lock must be refused")
        except Fatal:
            pass
        tampered["content_sha256"] = content_digest(tampered)
        check(any(s == "CHANGED" and "probe echo" in p for s, p, _d in run(tampered)), "changed probe output detected")
        put(hdr, b"hdr-v2")
        check(any(s == "CHANGED" and "deep fakepkg" in p for s, p, _d in run(lock, deep=True)), "deep check finds file differing from mtree")
        put(hdr, b"hdr-v1")
        shutil_rmtree(pk)
        check(("MISSING", "package fakepkg") in [(s, p) for s, p, _d in run(lock)], "removed package detected")
    print("selftest ok")
    return 0


def shutil_rmtree(path):
    for dirpath, dirnames, filenames in os.walk(path, topdown=False):
        for n in filenames:
            os.remove(os.path.join(dirpath, n))
        for n in dirnames:
            os.rmdir(os.path.join(dirpath, n))
    os.rmdir(path)


if __name__ == "__main__":
    sys.exit(main())
