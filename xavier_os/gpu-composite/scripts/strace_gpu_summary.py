#!/usr/bin/env python3
"""Summarise the GPU process part of an `strace -f -ttt -y` of the whole Chromium (written by chromium_sandbox_probe.sh --strace). Report 33 §16.

usage: strace_gpu_summary.py <probe-outdir>      (reads all.strace and gpu-proc.txt)

Prints: the line where the GPU process engaged its seccomp-bpf filter; every syscall of the GPU process's threads after that point that the
sandbox answered with SIGSYS (the broker client's EACCES for a path outside the allowlist shows up as a trapped openat/newfstatat/faccessat),
grouped by path; every /dev, /sys, /proc open that was NOT trapped after that point (served by the broker, or by the fd-broker shim's helper:
the helper's answer is a recvmsg with SCM_RIGHTS, the following open-looking call is the libc wrapper, so shim-served paths appear as trapped-free
sendmsg/recvmsg pairs and are counted separately); and ioctl/mmap counts per device fd. Python 3 standard library only.
"""
import collections
import re
import sys


def main(d):
    lines = open(f"{d}/all.strace", errors="replace").read().split("\n")
    gp = re.search(r"=== gpu-process (\d+)", open(f"{d}/gpu-proc.txt").read()).group(1)
    engaged = None
    for i, l in enumerate(lines):
        if l.startswith(gp + " ") and "SECCOMP_FILTER_FLAG_SPEC_ALLOW, {len=" in l:
            engaged = i
            break
    print(f"gpu process {gp}; seccomp filter installed at strace line {engaged}")
    if engaged is None:
        print("the GPU process never installed a seccomp filter in this trace (sandbox off?)")
        engaged = 0
    threads = {gp}
    for l in lines:
        m = re.match(r"(\d+) \S+ <\.\.\. clone3? resumed>.*parent_tid=\[(\d+)\]", l)
        if m and m.group(1) in threads:
            threads.add(m.group(2))
    print(f"threads of the GPU process: {len(threads)}")

    pending = {}
    trapped = collections.Counter()
    opened = collections.Counter()
    fdio = collections.Counter()
    scm_rights = 0
    for i, l in enumerate(lines):
        m = re.match(r"(\d+) ([\d.]+) (.*)", l)
        if not m or m.group(1) not in threads or i <= engaged:
            continue
        tid, _, rest = m.groups()
        if "SIGSYS" in rest:
            sc = re.search(r"si_syscall=__NR_(\w+)", rest).group(1)
            trapped[(sc, pending.get(tid, "?"))] += 1
            continue
        mm = re.match(r"(openat|newfstatat|faccessat2?|statx|readlinkat)\(([^)]*)", rest)
        if mm and "resumed" not in rest:
            p = re.search(r'"([^"]*)"', mm.group(2))
            pending[tid] = p.group(1) if p else "?"
            continue
        mm = re.match(r"(ioctl|mmap|sendmsg|recvmsg)\((\d+)<([^>]*)>", rest)
        if mm and re.search(r"/dev/|anon_inode|dmabuf|host1x", mm.group(3)):
            fdio[(mm.group(1), mm.group(3))] += 1
        if "SCM_RIGHTS" in rest and rest.startswith("recvmsg"):
            scm_rights += 1
        mm = re.match(r"(openat)\(AT_FDCWD<[^>]*>, \"(/dev/[^\"]*|/sys/[^\"]*|/proc/[^\"]*)\".*= (\d+)<", rest)
        if mm:
            opened[mm.group(2)] += 1
    print("\nTRAPPED after the sandbox (denied by the broker client / policy), by path:")
    for (sc, p), n in sorted(trapped.items(), key=lambda x: (-x[1], x[0][1])):
        print(f"  {n:4d}  {sc:10s} {p}")
    print("\nopen()s of /dev,/sys,/proc that returned an fd without being trapped, after the sandbox:")
    for p, n in sorted(opened.items()):
        print(f"  {n:4d}  {p}")
    print(f"\nrecvmsg with SCM_RIGHTS after the sandbox (mojo + shim helper replies): {scm_rights}")
    helper = None
    for l in lines:
        m = re.match(r'(\d+) \S+ prctl\(PR_SET_NAME, "gpuc-fdbroker"', l)
        if m:
            helper = m.group(1)
            break
    if helper:
        served = collections.Counter()
        for i, l in enumerate(lines):
            # the helper is dumpable=0: strace cannot read its memory, so the path is a raw pointer and the flags tell the three entries apart
            m = re.match(rf"{helper} \S+ openat\(AT_FDCWD, 0x[0-9a-f]+, ([A-Z_|]+)", l)
            if m:
                served[m.group(1)] += 1
        print(f"\nshim helper pid {helper} (dumpable=0: paths unreadable to strace): openat() requests by flags, i.e. served opens:")
        for fl, n in sorted(served.items()):
            print(f"  {n:4d}  {fl}   ({'/dev/dri directory' if 'O_DIRECTORY' in fl else 'renderD128 or host1x-fence'})")
    print("\nioctl/mmap/sendmsg/recvmsg on device-ish fds after the sandbox:")
    for (sc, p), n in sorted(fdio.items(), key=lambda x: -x[1])[:25]:
        print(f"  {n:5d}  {sc:8s} {p}")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        print(__doc__)
        sys.exit(2)
    main(sys.argv[1])
