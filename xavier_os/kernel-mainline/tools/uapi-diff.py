#!/usr/bin/env python3
"""uapi-diff.py <label=dir>... : compare NVIDIA UAPI ioctl sets across source trees.

For every header given (dirs containing nvgpu*.h / nvmap.h / nvhost_ioctl.h) it
  1. lists every `#define NAME _IO*(...)` ioctl,
  2. compiles a probe against that tree's headers (host gcc; the UAPI uses fixed-width types only) printing the encoded
     command number (direction, magic, nr, **argument size**),
  3. extracts every `struct X { ... };` body, comment-stripped and whitespace-normalised.
Report: ioctls added/removed, ioctls whose encoded size changed, and for ioctls present in all trees the argument
structs whose *text* differs (field-level layout change that keeps the size is caught by the text compare).
Usage: uapi-diff.py r35=/path/include/uapi/linux r36=... r39=... [--md]
"""
import re, subprocess, sys, tempfile, os, collections

HEADERS = ["nvgpu.h", "nvgpu-ctrl.h", "nvgpu-as.h", "nvgpu-event.h", "nvgpu-nvs.h", "nvmap.h", "nvhost_ioctl.h"]
IOCTL_RE = re.compile(r"^#\s*define\s+(\w+)\s+_IO(?:R|W|WR)?\s*\(", re.M)

def strip_comments(s):
    s = re.sub(r"/\*.*?\*/", "", s, flags=re.S)
    s = re.sub(r"//[^\n]*", "", s)
    return re.sub(r"\\\n[ \t]*", " ", s)   # join backslash-continued #defines

def structs(text):
    out = {}
    for m in re.finditer(r"\bstruct\s+(\w+)\s*\{", text):
        i = m.end(); depth = 1
        while depth and i < len(text):
            depth += (text[i] == "{") - (text[i] == "}"); i += 1
        out.setdefault(m.group(1), " ".join(text[m.end():i-1].split()))
    return out

def ioctl_arg(text, name):
    m = re.search(r"#\s*define\s+" + name + r"\s+_IO\w*\s*\(([^)]*)\)", text)
    if not m: return None
    a = [x.strip() for x in m.group(1).split(",")]
    return re.sub(r"^struct\s+", "", a[2]) if len(a) >= 3 else None

def probe(d, names):
    present = [h for h in HEADERS if os.path.exists(os.path.join(d, h))]
    inc = "".join('#include "%s"\n' % h for h in present)
    body = "".join('#ifdef %s\n printf("%s %%u\\n",(unsigned)%s);\n#endif\n' % (n, n, n) for n in names)
    src = "#define __packed __attribute__((packed))\n#include <stdio.h>\n#include <linux/types.h>\n#include <linux/ioctl.h>\n#include <linux/time.h>\n" + inc + "int main(void){\n" + body + "return 0;}\n"
    with tempfile.TemporaryDirectory() as t:
        c = os.path.join(t, "p.c"); open(c, "w").write(src)
        r = subprocess.run(["gcc", "-w", "-I", d, "-o", os.path.join(t, "p"), c], capture_output=True, text=True)
        if r.returncode:
            sys.stderr.write(r.stderr[:2000]); return {}
        o = subprocess.run([os.path.join(t, "p")], capture_output=True, text=True).stdout
    return {l.split()[0]: int(l.split()[1]) for l in o.splitlines()}

def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    trees = [a.split("=", 1) for a in args]
    data = {}
    for label, d in trees:
        txt = ""; 
        for h in HEADERS:
            p = os.path.join(d, h)
            if os.path.exists(p): txt += strip_comments(open(p, errors="replace").read()) + "\n"
        names = sorted(set(IOCTL_RE.findall(txt)))
        data[label] = dict(text=txt, names=names, cmds=probe(d, names), structs=structs(txt))
    labels = [l for l, _ in trees]
    allnames = sorted(set().union(*[set(data[l]["cmds"]) for l in labels]))
    print("ioctl counts: " + ", ".join("%s=%d" % (l, len(data[l]["cmds"])) for l in labels))
    for a, b in zip(labels, labels[1:]):
        A, B = data[a]["cmds"], data[b]["cmds"]
        rem = sorted(set(A) - set(B)); add = sorted(set(B) - set(A))
        chg = [(n, (A[n] >> 16) & 0x3fff, (B[n] >> 16) & 0x3fff) for n in sorted(set(A) & set(B)) if A[n] != B[n]]
        print("\n== %s -> %s: %d removed, %d added, %d changed encoding (size/nr/dir)" % (a, b, len(rem), len(add), len(chg)))
        for n in rem: print("  removed", n)
        for n in add: print("  added  ", n)
        for n, sa, sb in chg: print("  changed %-60s argsize %d -> %d" % (n, sa, sb))
        sd = []
        for n in sorted(set(A) & set(B)):
            sa = ioctl_arg(data[a]["text"], n); sb = ioctl_arg(data[b]["text"], n)
            if sa and sa == sb and sa in data[a]["structs"] and sa in data[b]["structs"] and data[a]["structs"][sa] != data[b]["structs"][sa]:
                sd.append((n, sa))
        print("  ioctls present in both whose argument struct body text differs: %d" % len(sd))
        for n, s in sd: print("    %-58s struct %s" % (n, s))
main()
