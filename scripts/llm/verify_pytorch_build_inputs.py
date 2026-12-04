#!/usr/bin/env python3
"""Verify the Python input closure of the Xavier sm_72 PyTorch source build, offline unless `fetch` is used.

Usage:
  python verify_pytorch_build_inputs.py check [--pytorch-src DIR]
  python verify_pytorch_build_inputs.py check-wheelhouse DIR [--pytorch-src DIR]
  python verify_pytorch_build_inputs.py check-site-packages DIR [--pytorch-src DIR] [--wheelhouse DIR]
  python verify_pytorch_build_inputs.py check-uv-cache DIR
  python verify_pytorch_build_inputs.py fetch DIR            # only subcommand that uses the network (PyPI, SHA-256 verified)
  python verify_pytorch_build_inputs.py selftest
Needs Python >= 3.11 and `packaging`. It never touches a board, never builds and never installs anything.
Owner: xavier project. Details: docs/research/omarchy-port/37-cuda-126-native.md ("Offline Python input closure").

What each subcommand establishes (and what it does not):
  check             the experiment lock, the build subset that build_pytorch_cuda126.sh derives from it (lock minus nvidia-*/torch==),
                    and pytorch-cuda126-build-wheelhouse.tsv (exact wheel filename, URL and SHA-256 per package) are mutually consistent;
                    every wheel's tags fit CPython 3.14 / Linux / aarch64; the recipe's mandatory build tools are present.
                    With --pytorch-src (a checkout or extracted tree of the pinned PyTorch), [build-system].requires of its pyproject.toml
                    is satisfied by the build set and its version.txt equals the recipe's pin.
  check-wheelhouse  a directory holds exactly the TSV's wheels with the pinned SHA-256, and the wheels' own METADATA close over the
                    build set (every Requires-Dist that applies to CPython 3.14 / Linux / aarch64 is present and satisfied).
  check-site-packages
                    an installed environment (e.g. the retained build venv) holds exactly the build set, its METADATA closes, and every
                    hashed RECORD entry matches the file on disk. With --wheelhouse, each installed file must also equal the
                    byte content of its member in the pinned (SHA-256-checked) wheel, tying the venv to the pinned bytes.
  check-uv-cache    the uv cache retained with a past job records, for each package, the same SHA-256, wheel filename and URL as the TSV.
                    That is uv's own record of what it downloaded and installed under --require-hashes; it is evidence for the
                    original bytes, not a re-download.
Not established: the system toolchain (CUDA, cuDNN, GCC, glibc, Python itself), the git sources and the four NVIDIA wheels plus torch 2.9
that the experiment lock also lists but the build venv excludes. A wheel is not rebuilt from source, and nothing here shows a bit-identical
PyTorch build.
"""
import argparse
import base64
import csv
import hashlib
import io
import os
import pathlib
import re
import shutil
import sys
import tempfile
import urllib.request
import zipfile

try:
    from packaging.requirements import InvalidRequirement, Requirement
    from packaging.specifiers import SpecifierSet
    from packaging.utils import canonicalize_name, parse_wheel_filename
    from packaging.version import Version
except ImportError:
    sys.exit("error: the 'packaging' package is required (pip install packaging, or run inside the build venv)")

HERE = pathlib.Path(__file__).resolve().parent
LOCK = HERE / "pytorch-cuda126-experiment-requirements.lock"
TSV = HERE / "pytorch-cuda126-build-wheelhouse.tsv"
BUILD_SCRIPT = HERE / "build_pytorch_cuda126.sh"

# Same selection the board driver applies: grep -Ev '^(nvidia-|torch==)'; it also dies unless exactly 5 lines are removed.
EXCLUDED_RE = re.compile(r"^(nvidia-|torch==)")
EXCLUDED_COUNT = 5
# The driver refuses a build lock lacking any of these.
REQUIRED_BUILD = ("build", "cmake", "ninja", "numpy", "packaging", "pyyaml", "scikit-build-core", "setuptools", "six",
                  "typing-extensions", "wheel")
LOCK_RE = re.compile(r"^([A-Za-z0-9_.-]+)==(\S+) --hash=sha256:([0-9a-f]{64})$")
URL_RE = re.compile(r"^https://files\.pythonhosted\.org/packages/[0-9a-f]{2}/[0-9a-f]{2}/[0-9a-f]{60}/([A-Za-z0-9_.+-]+\.whl)$")
SHA_RE = re.compile(r"^[0-9a-f]{64}$")
TSV_HEADER = ["name", "version", "filename", "sha256", "url"]


class Failures(list):
    def add(self, message):
        self.append(message)

    def report(self, ok_message):
        if self:
            for message in self:
                print(f"FAIL: {message}", file=sys.stderr)
            print(f"{len(self)} check(s) failed", file=sys.stderr)
            return 1
        print(f"PASS: {ok_message}")
        return 0


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def recipe_pins(text):
    """The pinned values the verifier cross-checks, read from the recipe so they cannot drift silently."""
    pins = {}
    for key, pattern in (("pt_version", r"^pt_version=(\S+)$"), ("pt_rev", r"^pt_rev=([0-9a-f]{40})$"),
                         ("python", r"/usr/bin/python3 is not (\d+\.\d+\.\d+)'")):
        m = re.search(pattern, text, re.M)
        if not m:
            raise ValueError(f"cannot find {key} in {BUILD_SCRIPT.name}")
        pins[key] = m.group(1)
    return pins


def read_lock(path, fails):
    """name -> (version, sha256) for every line; also the raw lines for the recipe's derivation."""
    entries, raw = {}, []
    for lineno, line in enumerate(pathlib.Path(path).read_text().splitlines(), 1):
        if not line.strip() or line.startswith("#"):
            continue
        raw.append(line)
        m = LOCK_RE.match(line)
        if not m:
            fails.add(f"{path.name}:{lineno}: not 'name==version --hash=sha256:HEX': {line[:80]!r}")
            continue
        name = canonicalize_name(m.group(1))
        if name in entries:
            fails.add(f"{path.name}:{lineno}: duplicate requirement {name}")
        entries[name] = (m.group(2), m.group(3))
    return entries, raw


def build_subset(raw, fails, strict_recipe):
    kept = [line for line in raw if not EXCLUDED_RE.match(line)]
    removed = len(raw) - len(kept)
    if strict_recipe and removed != EXCLUDED_COUNT:
        fails.add(f"the lock drifted: {removed} nvidia-/torch== requirements, the recipe requires exactly {EXCLUDED_COUNT}")
    out = {}
    for line in kept:
        m = LOCK_RE.match(line)
        if m:
            out[canonicalize_name(m.group(1))] = (m.group(2), m.group(3))
    if strict_recipe:
        for need in REQUIRED_BUILD:
            if need not in out:
                fails.add(f"the build subset lacks {need}, which the recipe requires")
    return out


def read_tsv(path, fails):
    rows = {}
    lines = [ln for ln in pathlib.Path(path).read_text().splitlines() if ln and not ln.startswith("#")]
    reader = csv.reader(lines, delimiter="\t")
    header = next(reader, None)
    if header != TSV_HEADER:
        fails.add(f"{path.name}: header must be {TSV_HEADER}, got {header}")
        return rows
    for fields in reader:
        if len(fields) != len(TSV_HEADER):
            fails.add(f"{path.name}: expected {len(TSV_HEADER)} columns, got {len(fields)}: {fields[:1]}")
            continue
        row = dict(zip(TSV_HEADER, fields))
        name = canonicalize_name(row["name"])
        if row["name"] != name:
            fails.add(f"{path.name}: {row['name']}: the name column must be the canonical name {name}")
        if name in rows:
            fails.add(f"{path.name}: duplicate package {name}")
        rows[name] = row
    return rows


def wheel_fits(filename, python_tag="cp314"):
    """True if a tag of this wheel installs on CPython 3.14 / Linux / aarch64 (glibc policy is the board's, not checked here)."""
    _, _, _, tags = parse_wheel_filename(filename)
    for t in tags:
        py_ok = t.interpreter in (python_tag, "py3", "py314")
        abi_ok = t.abi in (python_tag, "abi3", "none")
        plat_ok = t.platform == "any" or (t.platform.startswith(("manylinux", "linux_")) and t.platform.endswith("_aarch64"))
        if py_ok and abi_ok and plat_ok:
            return True
    return False


def static_checks(lock, tsv, strict_recipe, fails):
    """Lock <-> build subset <-> TSV. Returns (build set, TSV rows)."""
    lock_all, raw = read_lock(lock, fails)
    build = build_subset(raw, fails, strict_recipe)
    rows = read_tsv(tsv, fails)
    for name in sorted(set(build) | set(rows)):
        if name not in rows:
            fails.add(f"{name}: in the build subset of the lock but missing from {tsv.name}")
            continue
        if name not in build:
            fails.add(f"{name}: in {tsv.name} but not in the build subset of the lock")
            continue
        version, sha = build[name]
        row = rows[name]
        if row["version"] != version:
            fails.add(f"{name}: lock {version} but {tsv.name} {row['version']}")
        if row["sha256"] != sha or not SHA_RE.match(row["sha256"]):
            fails.add(f"{name}: SHA-256 differs between the lock ({sha}) and {tsv.name} ({row['sha256']})")
        m = URL_RE.match(row["url"])
        if not m:
            fails.add(f"{name}: url is not a pythonhosted.org packages URL: {row['url']}")
        elif m.group(1) != row["filename"]:
            fails.add(f"{name}: url basename {m.group(1)} is not the filename {row['filename']}")
        try:
            wname, wver, _, _ = parse_wheel_filename(row["filename"])
        except Exception as exc:  # packaging raises InvalidWheelFilename and friends
            fails.add(f"{name}: invalid wheel filename {row['filename']!r}: {exc}")
            continue
        if wname != name or str(wver) != row["version"]:
            fails.add(f"{name}: wheel filename {row['filename']} does not name {name}=={row['version']}")
        elif not wheel_fits(row["filename"]):
            fails.add(f"{name}: wheel {row['filename']} does not fit CPython 3.14 / Linux / aarch64")
    return lock_all, build, rows


def check_pytorch_src(src, build, pins, fails):
    src = pathlib.Path(src)
    pyproject = src / "pyproject.toml"
    if not pyproject.is_file():
        fails.add(f"{src}: no pyproject.toml")
        return
    import tomllib
    requires = tomllib.loads(pyproject.read_text())["build-system"]["requires"]
    for text in requires:
        try:
            req = Requirement(text)
        except InvalidRequirement as exc:
            fails.add(f"pyproject.toml build-system.requires {text!r}: {exc}")
            continue
        name = canonicalize_name(req.name)
        if name not in build:
            fails.add(f"pyproject.toml requires {text!r} but the build set has no {name}")
        elif not req.specifier.contains(build[name][0], prereleases=True):
            fails.add(f"pyproject.toml requires {text!r} but the build set pins {name}=={build[name][0]}")
    version = (src / "version.txt").read_text().strip() if (src / "version.txt").is_file() else None
    if version != pins["pt_version"]:
        fails.add(f"{src}: version.txt is {version!r}, the recipe pins {pins['pt_version']}")
    if (src / ".git").exists():
        import subprocess
        head = subprocess.run(["git", "-C", str(src), "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
        if head != pins["pt_rev"]:
            fails.add(f"{src}: HEAD is {head!r}, the recipe pins {pins['pt_rev']}")
    else:
        print(f"note: {src} has no .git; only version.txt and pyproject.toml were compared, not the commit")


def marker_env(python):
    return {
        "python_version": ".".join(python.split(".")[:2]), "python_full_version": python, "implementation_name": "cpython",
        "implementation_version": python, "platform_python_implementation": "CPython", "os_name": "posix",
        "sys_platform": "linux", "platform_system": "Linux", "platform_machine": "aarch64", "platform_release": "",
        "platform_version": "", "extra": "",
    }


def closure_errors(dists, build, python, fails):
    """dists: name -> email.message.Message-like METADATA. Every applicable Requires-Dist must be in `build` and satisfied."""
    env = marker_env(python)
    for name, md in sorted(dists.items()):
        spec = md.get("Requires-Python")
        if spec and not SpecifierSet(spec).contains(python, prereleases=True):
            fails.add(f"{name}: Requires-Python {spec} excludes CPython {python}")
        for text in md.get_all("Requires-Dist") or []:
            try:
                req = Requirement(text)
            except InvalidRequirement as exc:
                fails.add(f"{name}: unparsable Requires-Dist {text!r}: {exc}")
                continue
            if req.marker is not None and not req.marker.evaluate(env):
                continue
            dep = canonicalize_name(req.name)
            if dep not in build:
                fails.add(f"{name} requires {text!r}, which the build set does not contain")
            elif not req.specifier.contains(build[dep][0], prereleases=True):
                fails.add(f"{name} requires {text!r}, but the build set pins {dep}=={build[dep][0]}")


def metadata_from_text(text):
    from email.parser import Parser
    return Parser().parsestr(text)


def cmd_check(args):
    fails = Failures()
    pins = recipe_pins(BUILD_SCRIPT.read_text())
    _, build, rows = static_checks(LOCK, TSV, True, fails)
    if args.pytorch_src:
        check_pytorch_src(args.pytorch_src, build, pins, fails)
    return fails.report(f"{len(build)} build packages: lock, build subset and {TSV.name} agree"
                        + (f"; {args.pytorch_src} build requirements satisfied" if args.pytorch_src else ""))


def cmd_check_wheelhouse(args):
    fails = Failures()
    pins = recipe_pins(BUILD_SCRIPT.read_text())
    _, build, rows = static_checks(LOCK, TSV, True, fails)
    if args.pytorch_src:
        check_pytorch_src(args.pytorch_src, build, pins, fails)
    return wheelhouse_checks(pathlib.Path(args.dir), build, rows, pins["python"], fails)


def wheelhouse_checks(directory, build, rows, python, fails):
    if not directory.is_dir():
        fails.add(f"{directory} is not a directory")
        return fails.report("")
    present = {p.name for p in directory.iterdir() if p.is_file() or p.is_symlink()}
    wanted = {row["filename"] for row in rows.values()}
    for extra in sorted(present - wanted):
        fails.add(f"{extra}: not in the pinned set (a wheelhouse must hold exactly the pinned wheels)")
    dists = {}
    for name, row in sorted(rows.items()):
        path = directory / row["filename"]
        if not path.is_file():
            fails.add(f"{row['filename']}: missing")
            continue
        got = sha256_file(path)
        if got != row["sha256"]:
            fails.add(f"{row['filename']}: SHA-256 {got} != pinned {row['sha256']}")
            continue
        with zipfile.ZipFile(path) as z:
            metas = [n for n in z.namelist() if n.count("/") == 1 and n.endswith(".dist-info/METADATA")]
            if len(metas) != 1:
                fails.add(f"{row['filename']}: expected exactly one *.dist-info/METADATA, found {len(metas)}")
                continue
            md = metadata_from_text(z.read(metas[0]).decode())
        if canonicalize_name(md["Name"]) != name or md["Version"] != row["version"]:
            fails.add(f"{row['filename']}: METADATA names {md['Name']}=={md['Version']}, expected {name}=={row['version']}")
            continue
        dists[name] = md
    closure_errors(dists, build, python, fails)
    return fails.report(f"{len(dists)} wheels match their pinned SHA-256 and their METADATA closes over the build set "
                        f"(CPython {python}, Linux, aarch64)")


def cmd_check_site_packages(args):
    fails = Failures()
    pins = recipe_pins(BUILD_SCRIPT.read_text())
    _, build, rows = static_checks(LOCK, TSV, True, fails)
    if args.pytorch_src:
        check_pytorch_src(args.pytorch_src, build, pins, fails)
    wheels = (pathlib.Path(args.wheelhouse), rows) if args.wheelhouse else None
    return site_checks(pathlib.Path(args.dir).resolve(), build, pins["python"], fails, wheels)


def site_checks(site, build, python, fails, wheels=None):
    infos = sorted(site.glob("*.dist-info")) if site.is_dir() else []
    if not infos:
        fails.add(f"{site}: no *.dist-info directories")
    dists, verified, unhashed = {}, 0, 0
    for info in infos:
        mdfile = info / "METADATA"
        if not mdfile.is_file():
            fails.add(f"{info.name}: no METADATA")
            continue
        md = metadata_from_text(mdfile.read_text())
        name = canonicalize_name(md["Name"])
        dists[name] = md
        if name not in build:
            fails.add(f"{name}=={md['Version']}: installed but not in the build set")
        elif md["Version"] != build[name][0]:
            fails.add(f"{name}: installed {md['Version']}, pinned {build[name][0]}")
        record = info / "RECORD"
        if not record.is_file():
            fails.add(f"{info.name}: no RECORD")
            continue
        for rel, digest, _size in csv.reader(record.read_text().splitlines()):
            if not digest:
                unhashed += 1
                continue
            algo, _, want = digest.partition("=")
            target = (site / rel).resolve()
            if algo != "sha256":
                fails.add(f"{info.name}: {rel}: unsupported hash {algo}")
            elif not target.is_file():
                fails.add(f"{info.name}: {rel}: listed in RECORD but missing")
            else:
                got = base64.urlsafe_b64encode(hashlib.sha256(target.read_bytes()).digest()).rstrip(b"=").decode()
                if got != want:
                    fails.add(f"{info.name}: {rel}: content differs from RECORD")
                else:
                    verified += 1
    for name in sorted(set(build) - set(dists)):
        fails.add(f"{name}: pinned but not installed")
    closure_errors(dists, build, python, fails)
    summary = (f"{len(dists)} installed distributions equal the build set, METADATA closes, {verified} RECORD hashes verified "
               f"({unhashed} unhashed entries, e.g. RECORD itself, not checked)")
    if wheels:
        compared, elsewhere = installed_vs_wheels(site, wheels[0], wheels[1], fails)
        summary += (f"; {compared} installed files are byte-identical to the pinned wheels' members "
                    f"({elsewhere} wheel members install outside site-packages and were not compared)")
    return fails.report(summary)


def installed_vs_wheels(site, directory, rows, fails):
    """Every wheel member an installed distribution carries under `site` must equal the pinned wheel's own bytes."""
    compared = elsewhere = 0
    for name, row in sorted(rows.items()):
        path = directory / row["filename"]
        if not path.is_file() or sha256_file(path) != row["sha256"]:
            fails.add(f"{row['filename']}: not present with its pinned SHA-256 in {directory}; cannot compare")
            continue
        with zipfile.ZipFile(path) as z:
            for member in z.namelist():
                top = member.split("/", 1)[0]
                if member.endswith("/") or top.endswith(".dist-info") or top.endswith(".data"):
                    elsewhere += top.endswith(".data")
                    continue
                target = site / member
                if not target.is_file():
                    fails.add(f"{name}: wheel member {member} is not installed")
                elif target.read_bytes() != z.read(member):
                    fails.add(f"{name}: installed {member} differs from the pinned wheel")
                else:
                    compared += 1
    return compared, elsewhere


def uv_pointer_rows(cache):
    """Rows recorded by uv for each wheel it downloaded: sha256, filename and URL, read from the *.http pointer files."""
    rows, problems = {}, []
    pointers = sorted(pathlib.Path(cache).glob("wheels-v*/pypi/*/*.http"))
    for p in pointers:
        data = p.read_bytes()
        shas = set(re.findall(rb"@([0-9a-f]{64})", data))
        urls = set(re.findall(rb"https://files\.pythonhosted\.org/packages/[0-9a-f/]+/[A-Za-z0-9_.+-]+\.whl", data))
        if len(shas) != 1 or len(urls) != 1:
            problems.append(f"{p.relative_to(cache)}: expected one SHA-256 and one URL, found {len(shas)} and {len(urls)}")
            continue
        url = urls.pop().decode()
        filename = url.rsplit("/", 1)[1]
        name, version, _, _ = parse_wheel_filename(filename)
        if name in rows:
            problems.append(f"{p.relative_to(cache)}: second pointer for {name}")
        rows[name] = {"name": name, "version": str(version), "filename": filename, "sha256": shas.pop().decode(), "url": url}
    return rows, problems


def cmd_check_uv_cache(args):
    fails = Failures()
    _, build, rows = static_checks(LOCK, TSV, True, fails)
    cached, problems = uv_pointer_rows(args.dir)
    for problem in problems:
        fails.add(problem)
    for name in sorted(set(cached) | set(rows)):
        if name not in cached:
            fails.add(f"{name}: in {TSV.name} but the uv cache holds no wheel pointer")
        elif name not in rows:
            fails.add(f"{name}: the uv cache recorded it but {TSV.name} does not")
        else:
            for key in ("version", "filename", "sha256", "url"):
                if cached[name][key] != rows[name][key]:
                    fails.add(f"{name}: {key} differs: uv cache {cached[name][key]!r}, {TSV.name} {rows[name][key]!r}")
    return fails.report(f"{len(cached)} uv wheel pointers record the same version, filename, SHA-256 and URL as {TSV.name}")


def cmd_fetch(args):
    fails = Failures()
    _, build, rows = static_checks(LOCK, TSV, True, fails)
    if fails:
        return fails.report("")
    out = pathlib.Path(args.dir)
    out.mkdir(parents=True, exist_ok=True)
    fetched = kept = 0
    for name, row in sorted(rows.items()):
        dest = out / row["filename"]
        if dest.is_file() and sha256_file(dest) == row["sha256"]:
            kept += 1
            continue
        if dest.exists():
            fails.add(f"{dest}: exists but does not match the pinned SHA-256; remove it deliberately")
            continue
        h = hashlib.sha256()
        fd, part = tempfile.mkstemp(prefix=".part-", dir=out)
        try:
            with os.fdopen(fd, "wb") as f, urllib.request.urlopen(row["url"], timeout=60) as resp:
                for chunk in iter(lambda: resp.read(1 << 20), b""):
                    h.update(chunk)
                    f.write(chunk)
            if h.hexdigest() != row["sha256"]:
                fails.add(f"{row['filename']}: downloaded SHA-256 {h.hexdigest()} != pinned {row['sha256']}")
            else:
                os.replace(part, dest)
                fetched += 1
        except OSError as exc:
            fails.add(f"{row['filename']}: download failed: {exc}")
        finally:
            if os.path.exists(part):
                os.unlink(part)
    return fails.report(f"{fetched} wheels fetched, {kept} already present; every file matches its pinned SHA-256 "
                        f"(verify the set with: check-wheelhouse {out})")


# --- self-test: synthetic data only, no network, no repository inputs ---------------------------------------------------------

def _make_wheel(directory, name, version, requires=(), requires_python=">=3.9"):
    fname = f"{name}-{version}-py3-none-any.whl"
    lines = ["Metadata-Version: 2.1", f"Name: {name}", f"Version: {version}", f"Requires-Python: {requires_python}"]
    lines += [f"Requires-Dist: {r}" for r in requires]
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as z:
        z.writestr(f"{name}-{version}.dist-info/METADATA", "\n".join(lines) + "\n")
    (directory / fname).write_bytes(buf.getvalue())
    return fname, hashlib.sha256(buf.getvalue()).hexdigest()


def cmd_selftest(_args):
    failures = []

    def expect(label, got, want):
        if got != want:
            failures.append(f"{label}: got {got!r}, expected {want!r}")

    def quiet(fn, *a):
        err, sys.stderr = sys.stderr, io.StringIO()
        out, sys.stdout = sys.stdout, io.StringIO()
        try:
            return fn(*a)
        finally:
            sys.stderr, sys.stdout = err, out

    with tempfile.TemporaryDirectory() as tmp:
        tmp = pathlib.Path(tmp)
        house = tmp / "house"
        house.mkdir()
        a_file, a_sha = _make_wheel(house, "alpha", "1.0", ["beta>=2", 'gamma; python_version < "3.0"',
                                                          'delta; extra == "x"', 'epsilon; platform_machine == "aarch64"'])
        b_file, b_sha = _make_wheel(house, "beta", "2.1")
        e_file, e_sha = _make_wheel(house, "epsilon", "3.0", requires_python=">=3.14")
        rows = {"alpha": dict(name="alpha", version="1.0", filename=a_file, sha256=a_sha),
                "beta": dict(name="beta", version="2.1", filename=b_file, sha256=b_sha),
                "epsilon": dict(name="epsilon", version="3.0", filename=e_file, sha256=e_sha)}
        build = {n: (r["version"], r["sha256"]) for n, r in rows.items()}
        expect("clean wheelhouse", quiet(wheelhouse_checks, house, build, rows, "3.14.9", Failures()), 0)
        # A dependency pinned outside the requested range must be reported (alpha wants beta>=3; the set pins 2.1).
        house2 = tmp / "house2"
        house2.mkdir()
        a2_file, a2_sha = _make_wheel(house2, "alpha", "1.0", ["beta>=3"])
        shutil.copy(house / b_file, house2 / b_file)
        rows2 = {"alpha": dict(name="alpha", version="1.0", filename=a2_file, sha256=a2_sha), "beta": rows["beta"]}
        build2 = {n: (r["version"], r["sha256"]) for n, r in rows2.items()}
        f = Failures()
        quiet(wheelhouse_checks, house2, build2, rows2, "3.14.9", f)
        expect("unsatisfied specifier", any("requires 'beta>=3'" in m for m in f), True)
        # An absent dependency (applicable marker) must be reported; inapplicable markers (gamma, extra) must not matter.
        expect("missing dependency", quiet(wheelhouse_checks, house, {k: v for k, v in build.items() if k != "epsilon"},
                                           {k: v for k, v in rows.items() if k != "epsilon"}, "3.14.9", Failures()), 1)
        # Requires-Python is enforced.
        expect("Requires-Python", quiet(wheelhouse_checks, house, build, rows, "3.13.0", Failures()), 1)
        # A tampered wheel and an unpinned extra file must be reported.
        (house / "stray-1.0-py3-none-any.whl").write_bytes(b"x")
        expect("extra file", quiet(wheelhouse_checks, house, build, rows, "3.14.9", Failures()), 1)
        (house / "stray-1.0-py3-none-any.whl").unlink()
        (house / b_file).write_bytes((house / b_file).read_bytes() + b"\0")
        expect("tampered wheel", quiet(wheelhouse_checks, house, build, rows, "3.14.9", Failures()), 1)
        # Static checks: lock/TSV consistency with strict_recipe off for the synthetic set.
        lock = tmp / "lock"
        lock.write_text("# c\nalpha==1.0 --hash=sha256:%s\nbeta==2.1 --hash=sha256:%s\n" % (a_sha, b_sha))
        tsv = tmp / "w.tsv"
        pre = "https://files.pythonhosted.org/packages/ab/cd/" + "0" * 60 + "/"
        tsv.write_text("\t".join(TSV_HEADER) + "\n" + "".join(
            "\t".join([n, v, f, s, pre + f]) + "\n" for n, v, f, s in
            (("alpha", "1.0", a_file, a_sha), ("beta", "2.1", b_file, b_sha))))
        f = Failures()
        static_checks(lock, tsv, False, f)
        expect("static consistent set", list(f), [])
        lock.write_text("alpha==1.0 --hash=sha256:%s\nbeta==2.1 --hash=sha256:%s\n" % (a_sha, "1" * 64))
        f = Failures()
        static_checks(lock, tsv, False, f)
        expect("static hash drift detected", any("SHA-256 differs" in m for m in f), True)
        lock.write_text("alpha==1.0 --hash=sha256:%s\nalpha==1.0 --hash=sha256:%s\n" % (a_sha, a_sha))
        f = Failures()
        static_checks(lock, tsv, False, f)
        expect("duplicate lock entry detected", any("duplicate" in m for m in f), True)
        # Wheel tag policy.
        expect("tag any", wheel_fits("x-1-py3-none-any.whl"), True)
        expect("tag aarch64", wheel_fits("x-1-cp314-cp314-manylinux2014_aarch64.manylinux_2_17_aarch64.whl"), True)
        expect("tag x86_64", wheel_fits("x-1-cp314-cp314-manylinux2014_x86_64.whl"), False)
        expect("tag cp313", wheel_fits("x-1-cp313-cp313-manylinux2014_aarch64.whl"), False)
        # RECORD verification: a matching file passes, an edited one is reported.
        site = tmp / "site"
        (site / "alpha-1.0.dist-info").mkdir(parents=True)
        (site / "alpha.py").write_text("x = 1\n")
        digest = base64.urlsafe_b64encode(hashlib.sha256(b"x = 1\n").digest()).rstrip(b"=").decode()
        (site / "alpha-1.0.dist-info" / "METADATA").write_text("Name: alpha\nVersion: 1.0\n")
        (site / "alpha-1.0.dist-info" / "RECORD").write_text(f"alpha.py,sha256={digest},6\nalpha-1.0.dist-info/RECORD,,\n")
        one = {"alpha": ("1.0", "0" * 64)}
        expect("clean site-packages", quiet(site_checks, site, one, "3.14.9", Failures()), 0)
        (site / "alpha.py").write_text("x = 2\n")
        f = Failures()
        quiet(site_checks, site, one, "3.14.9", f)
        expect("edited installed file", any("content differs from RECORD" in m for m in f), True)
        f = Failures()
        quiet(site_checks, site, {**one, "beta": ("1", "0" * 64)}, "3.14.9", f)
        expect("pinned but not installed", any("beta: pinned but not installed" in m for m in f), True)
        # Installed bytes vs the pinned wheel's members.
        wheel_file, wheel_sha = "pkg-1.0-py3-none-any.whl", None
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as z:
            z.writestr("pkg.py", "y = 1\n")
            z.writestr("pkg-1.0.dist-info/METADATA", "Name: pkg\nVersion: 1.0\n")
        (house / wheel_file).write_bytes(buf.getvalue())
        pkg_rows = {"pkg": dict(name="pkg", version="1.0", filename=wheel_file, sha256=hashlib.sha256(buf.getvalue()).hexdigest())}
        (site / "pkg.py").write_text("y = 1\n")
        f = Failures()
        expect("installed equals wheel", installed_vs_wheels(site, house, pkg_rows, f), (1, 0))
        expect("no failures for matching install", list(f), [])
        (site / "pkg.py").write_text("y = 2\n")
        f = Failures()
        installed_vs_wheels(site, house, pkg_rows, f)
        expect("installed differs from wheel", any("differs from the pinned wheel" in m for m in f), True)
    # uv pointer parser on a synthetic pointer.
    with tempfile.TemporaryDirectory() as cache:
        pdir = pathlib.Path(cache) / "wheels-v7/pypi/six"
        pdir.mkdir(parents=True)
        sha = "ab" * 32
        url = "https://files.pythonhosted.org/packages/b7/ce/" + "1" * 60 + "/six-1.17.0-py2.py3-none-any.whl"
        (pdir / "1.17.0-py2.py3-none-any.http").write_bytes(b"\x00@" + sha.encode() + b" junk " + url.encode() + b'"etag"')
        got, problems = uv_pointer_rows(cache)
        expect("uv pointer", (got.get("six", {}).get("sha256"), problems), (sha, []))
    for message in failures:
        print(f"FAIL: {message}", file=sys.stderr)
    if failures:
        return 1
    print("PASS: selftest (synthetic wheelhouse, lock, TSV, tag and pointer cases)")
    return 0


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("check")
    p.add_argument("--pytorch-src")
    p.set_defaults(fn=cmd_check)
    for name, fn in (("check-wheelhouse", cmd_check_wheelhouse), ("check-site-packages", cmd_check_site_packages)):
        p = sub.add_parser(name)
        p.add_argument("dir")
        p.add_argument("--pytorch-src")
        if fn is cmd_check_site_packages:
            p.add_argument("--wheelhouse", help="also require every installed file to equal its member in the pinned wheels here")
        p.set_defaults(fn=fn)
    for name, fn in (("check-uv-cache", cmd_check_uv_cache), ("fetch", cmd_fetch)):
        p = sub.add_parser(name)
        p.add_argument("dir")
        p.set_defaults(fn=fn)
    p = sub.add_parser("selftest")
    p.set_defaults(fn=cmd_selftest)
    args = ap.parse_args()
    sys.exit(args.fn(args))


if __name__ == "__main__":
    main()
