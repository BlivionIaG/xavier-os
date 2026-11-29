/*
 * libgpuc-fdbroker.so: LD_PRELOAD shim that lets NVIDIA's R36 userland run inside Chromium's SANDBOXED GPU process (report 33 §16).
 *
 * Measured cause (Chromium 156.0.8078.79 + R36.5.2, strace -f of the whole browser, sandbox on vs --disable-gpu-sandbox): EGL is initialised
 * BEFORE the GPU process engages its seccomp-bpf sandbox, so /dev/nvmap, /dev/nvgpu/igpu0/{power,ctrl} and a /dev/dri/renderD128 fd are already
 * open. AFTER the sandbox is on, libnvrm_host1x (the "nvrm channel", needed by every eglCreateSync) re-does, per channel:
 *     opendir("/dev/dri") -> open("/dev/dri/renderD128") -> DRM_IOCTL_VERSION -> open("/dev/host1x-fence") -> ioctl
 * The GPU broker allowlist of Chromium 156 (content/common/gpu_pre_sandbox_hook_linux.cc) has, on desktop Linux, only /etc/drirc, Vulkan ICD
 * JSON, /dev/shm, /dev/dri/card0..9, /dev/nvidia*; "/dev/dri" (directory) and "/dev/dri/renderD*" are added on ChromeOS only and
 * /dev/host1x-fence nowhere. The first step is refused in the broker CLIENT (EACCES, no round trip): "Can't initialize nvrm channel", then
 * "eglCreateSync failed with 0x3003". The allowlist is compiled in; there is no switch for it.
 *
 * What this shim does: the first time the GPU process (cmdline has --type=gpu-process) opens one of three exact device paths, which happens
 * before the sandbox, it forks a tiny helper (not sandboxed, but it drops dumpable, sets no_new_privs and installs its own seccomp filter
 * that allows only recvmsg/sendmsg/openat/close/exit) and keeps a SOCK_SEQPACKET socket to it. Later opens of EXACTLY those three paths, with
 * validated flags, are answered by the helper (a fresh open each time, fd passed with SCM_RIGHTS), instead of going to the denying broker.
 * Everything else (every other path, other flags, a missing helper, another process, any error) goes to the real libc function and is
 * therefore denied or allowed exactly as without the shim. The client never sends a path, only a table index; the helper owns the table.
 *
 * What it does not do: it does not weaken the seccomp filter, add syscalls or touch the broker. A compromised GPU process can ask the helper
 * for these three nodes, which is what the ChromeOS allowlist grants too; it can still issue any ioctl on the device fds it holds (Chromium's GPU
 * policy allows ioctl wholesale).
 *
 * Build: gcc -O2 -fPIC -shared -Wall -Wextra -o libgpuc-fdbroker.so fdbroker-shim.c -ldl -lpthread
 * Test builds override GPUC_FDB_PATH_{DIR,NODE,FENCE} and GPUC_FDB_REQUIRE_MARK with -D (tests/fdbroker_test.c); the package build never does.
 */
#define _GNU_SOURCE
#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/audit.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <sys/uio.h>
#include <unistd.h>

#ifndef GPUC_FDB_PATH_DIR
#define GPUC_FDB_PATH_DIR "/dev/dri"
#endif
#ifndef GPUC_FDB_PATH_NODE
#define GPUC_FDB_PATH_NODE "/dev/dri/renderD128"
#endif
#ifndef GPUC_FDB_PATH_FENCE
#define GPUC_FDB_PATH_FENCE "/dev/host1x-fence"
#endif
/* only a process whose /proc/self/cmdline contains this string starts a helper; "" disables the check (tests only) */
#ifndef GPUC_FDB_REQUIRE_MARK
#define GPUC_FDB_REQUIRE_MARK "--type=gpu-process"
#endif

#define FDB_MAGIC 0x62644667u /* "gFdb" */

struct entry {
  const char *path;
  int acc;    /* required O_ACCMODE */
  int is_dir; /* needs O_DIRECTORY (and O_DIRECTORY is refused otherwise) */
};

static const struct entry table[] = {
    {GPUC_FDB_PATH_DIR, O_RDONLY, 1},
    {GPUC_FDB_PATH_NODE, O_RDWR, 0},
    {GPUC_FDB_PATH_FENCE, O_RDWR, 0},
};
#define NENTRIES ((int)(sizeof table / sizeof table[0]))

/* flags a request may carry; anything else is not served (it falls through to the real open and is judged by the sandbox as before) */
#define OKFLAGS (O_ACCMODE | O_CLOEXEC | O_NONBLOCK | O_NOCTTY | O_DIRECTORY | O_LARGEFILE)

struct req { uint32_t magic, idx, flags; };
struct rep { int32_t err; };

enum { ST_NEW, ST_READY, ST_OFF };
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static int state = ST_NEW;
static int sock = -1;
static pid_t owner;
static pid_t helper_pid;
static int logging;

static int (*real_open)(const char *, int, ...);
static int (*real_open64)(const char *, int, ...);
static int (*real_openat)(int, const char *, int, ...);
static int (*real_openat64)(int, const char *, int, ...);
static DIR *(*real_opendir)(const char *);

static void logmsg(const char *s) {
  if (logging) {
    size_t n = strlen(s);
    ssize_t r = write(2, s, n);
    (void)r;
  }
}

static void logerr(const char *what, long n) {
  if (logging) {
    char b[160];
    int e = errno;
    snprintf(b, sizeof b, "gpuc-fdbroker: %s: %ld (errno %d)\n", what, n, e);
    logmsg(b);
    errno = e;
  }
}

__attribute__((constructor)) static void init(void) {
  real_open = (int (*)(const char *, int, ...))dlsym(RTLD_NEXT, "open");
  real_open64 = (int (*)(const char *, int, ...))dlsym(RTLD_NEXT, "open64");
  real_openat = (int (*)(int, const char *, int, ...))dlsym(RTLD_NEXT, "openat");
  real_openat64 = (int (*)(int, const char *, int, ...))dlsym(RTLD_NEXT, "openat64");
  real_opendir = (DIR * (*)(const char *)) dlsym(RTLD_NEXT, "opendir");
  const char *e = getenv("GPUC_FDBROKER_LOG");
  logging = e && *e == '1';
}

/* ---- helper (child) ---- */

#if defined(__x86_64__)
#define FDB_AUDIT_ARCH AUDIT_ARCH_X86_64
#elif defined(__aarch64__)
#define FDB_AUDIT_ARCH AUDIT_ARCH_AARCH64
#else
#error "fdbroker-shim: unsupported architecture"
#endif
#ifndef SECCOMP_RET_KILL_PROCESS
#define SECCOMP_RET_KILL_PROCESS 0x80000000U
#endif

static int helper_seccomp(void) {
  static const int allowed[] = {SYS_recvmsg, SYS_sendmsg, SYS_openat, SYS_close, SYS_exit_group, SYS_rt_sigreturn};
  struct sock_filter f[4 + 2 * (sizeof allowed / sizeof allowed[0]) + 1];
  size_t n = 0, i;
  f[n++] = (struct sock_filter)BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, arch));
  f[n++] = (struct sock_filter)BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, FDB_AUDIT_ARCH, 1, 0);
  f[n++] = (struct sock_filter)BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_KILL_PROCESS);
  f[n++] = (struct sock_filter)BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr));
  for (i = 0; i < sizeof allowed / sizeof allowed[0]; i++) {
    f[n++] = (struct sock_filter)BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, (unsigned)allowed[i], 0, 1);
    f[n++] = (struct sock_filter)BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW);
  }
  f[n++] = (struct sock_filter)BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_KILL_PROCESS);
  struct sock_fprog prog = {.len = (unsigned short)n, .filter = f};
  if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0)) return -1;
  return prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &prog);
}

static void helper_main(int s) {
  prctl(PR_SET_NAME, "gpuc-fdbroker", 0, 0, 0);
  prctl(PR_SET_DUMPABLE, 0, 0, 0, 0);
  if (helper_seccomp() != 0) _exit(1);
  for (;;) {
    struct req rq;
    struct iovec iov = {&rq, sizeof rq};
    struct msghdr m;
    memset(&m, 0, sizeof m);
    m.msg_iov = &iov;
    m.msg_iovlen = 1;
    ssize_t n = recvmsg(s, &m, 0);
    if (n < 0 && errno == EINTR) continue;
    if (n != (ssize_t)sizeof rq) _exit(0); /* EOF: the GPU process is gone (or a short, malformed message: stop) */

    struct rep rp = {0};
    int fd = -1;
    if (rq.magic != FDB_MAGIC || rq.idx >= (uint32_t)NENTRIES) {
      rp.err = EINVAL;
    } else {
      const struct entry *e = &table[rq.idx];
      int fl = (int)rq.flags;
      if ((fl & ~OKFLAGS) || (fl & O_ACCMODE) != e->acc || (!!(fl & O_DIRECTORY)) != e->is_dir) {
        rp.err = EACCES;
      } else {
        /* raw syscall: our own interposed openat() would take the lock the parent held when it cloned (deadlock) */
        fd = (int)syscall(SYS_openat, AT_FDCWD, e->path, fl, 0);
        if (fd < 0) rp.err = errno;
      }
    }
    char cbuf[CMSG_SPACE(sizeof(int))];
    struct msghdr o;
    struct iovec oiov = {&rp, sizeof rp};
    memset(&o, 0, sizeof o);
    o.msg_iov = &oiov;
    o.msg_iovlen = 1;
    if (fd >= 0) {
      memset(cbuf, 0, sizeof cbuf);
      o.msg_control = cbuf;
      o.msg_controllen = sizeof cbuf;
      struct cmsghdr *c = CMSG_FIRSTHDR(&o);
      c->cmsg_level = SOL_SOCKET;
      c->cmsg_type = SCM_RIGHTS;
      c->cmsg_len = CMSG_LEN(sizeof(int));
      memcpy(CMSG_DATA(c), &fd, sizeof(int));
    }
    ssize_t w;
    do w = sendmsg(s, &o, MSG_NOSIGNAL);
    while (w < 0 && errno == EINTR);
    if (fd >= 0) close(fd);
    if (w < 0) _exit(0);
  }
}

/* ---- client ---- */

static int process_wants_helper(void) {
  if (!GPUC_FDB_REQUIRE_MARK[0]) return 1;
  char buf[8192];
  int fd = (int)syscall(SYS_openat, AT_FDCWD, "/proc/self/cmdline", O_RDONLY | O_CLOEXEC);
  if (fd < 0) return 0;
  ssize_t n = read(fd, buf, sizeof buf - 1);
  close(fd);
  if (n <= 0) return 0;
  /* Chromium rewrites the argv area of a zygote-forked child as ONE space-joined string (setproctitle style), so a substring search is
   * the only test that works for both that and a plain NUL-separated exec'd cmdline. */
  buf[n] = 0;
  for (ssize_t i = 0; i < n; i++)
    if (buf[i] == 0) buf[i] = ' ';
  return strstr(buf, GPUC_FDB_REQUIRE_MARK) != NULL;
}

static void start_helper_locked(void) {
  int sv[2];
  /* A zygote-forked GPU process only gets its final cmdline (--type=gpu-process) a little after the fork: a "no" is therefore not final
   * (state stays ST_NEW and the next open of a table path asks again); only a failure to build the helper is. */
  if (!process_wants_helper()) {
    logmsg("gpuc-fdbroker: not (yet) a --type=gpu-process\n");
    return;
  }
  state = ST_OFF;
  if (socketpair(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0, sv) != 0) return;
  /* raw clone: no atfork handlers of the host program run, the child only makes syscalls */
  long pid = syscall(SYS_clone, (unsigned long)SIGCHLD, 0UL, 0UL, 0UL, 0UL);
  if (pid < 0) {
    close(sv[0]);
    close(sv[1]);
    return;
  }
  if (pid == 0) {
    /* child: keep only the helper end, as fd 3 */
    if (sv[1] != 3) {
      if (dup2(sv[1], 3) < 0) _exit(1);
    } else {
      fcntl(3, F_SETFD, 0);
    }
#ifdef SYS_close_range
    if (syscall(SYS_close_range, 4U, ~0U, 0U) != 0)
#endif
      for (int i = 4; i < 65536; i++) close(i);
    for (int i = 0; i < 3; i++) close(i); /* no stdio either: the helper never prints */
    helper_main(3);
    _exit(0);
  }
  close(sv[1]);
  sock = sv[0];
  helper_pid = (pid_t)pid;
  owner = getpid();
  state = ST_READY;
  logmsg("gpuc-fdbroker: helper started\n");
}

/* 1 = handled (result in *ret, errno set when -1), 0 = not ours: use the real function */
static int serve(const char *path, int flags, int *ret) {
  int idx;
  if (!path || (flags & ~OKFLAGS)) return 0;
  for (idx = 0; idx < NENTRIES; idx++)
    if (strcmp(path, table[idx].path) == 0) break;
  if (idx == NENTRIES) return 0;
  if ((flags & O_ACCMODE) != table[idx].acc || (!!(flags & O_DIRECTORY)) != table[idx].is_dir) return 0;

  pthread_mutex_lock(&lock);
  if (state == ST_NEW) start_helper_locked();
  if (state != ST_READY || owner != getpid()) {
    pthread_mutex_unlock(&lock);
    return 0;
  }
  struct req rq = {FDB_MAGIC, (uint32_t)idx, (uint32_t)flags};
  struct iovec iov = {&rq, sizeof rq};
  struct msghdr m;
  ssize_t n;
  memset(&m, 0, sizeof m);
  m.msg_iov = &iov;
  m.msg_iovlen = 1;
  do n = sendmsg(sock, &m, MSG_NOSIGNAL);
  while (n < 0 && errno == EINTR);
  if (n != (ssize_t)sizeof rq) {
    logerr("request send failed", (long)n);
    state = ST_OFF; /* helper gone: stop using it, behave like stock from now on */
    pthread_mutex_unlock(&lock);
    return 0;
  }
  struct rep rp;
  char cbuf[CMSG_SPACE(sizeof(int))];
  struct iovec riov = {&rp, sizeof rp};
  memset(&m, 0, sizeof m);
  m.msg_iov = &riov;
  m.msg_iovlen = 1;
  m.msg_control = cbuf;
  m.msg_controllen = sizeof cbuf;
  do n = recvmsg(sock, &m, MSG_CMSG_CLOEXEC);
  while (n < 0 && errno == EINTR);
  if (n != (ssize_t)sizeof rp) {
    logerr("reply recv failed", (long)n);
    state = ST_OFF;
    pthread_mutex_unlock(&lock);
    return 0;
  }
  pthread_mutex_unlock(&lock);
  if (rp.err) {
    errno = rp.err;
    *ret = -1;
    return 1;
  }
  struct cmsghdr *c = CMSG_FIRSTHDR(&m);
  if (!c || c->cmsg_level != SOL_SOCKET || c->cmsg_type != SCM_RIGHTS || c->cmsg_len != CMSG_LEN(sizeof(int))) {
    errno = EIO;
    *ret = -1;
    return 1;
  }
  int fd;
  memcpy(&fd, CMSG_DATA(c), sizeof fd);
  if (flags & O_CLOEXEC) {
    /* MSG_CMSG_CLOEXEC already set it; a request without O_CLOEXEC wants an inheritable fd */
  } else {
    fcntl(fd, F_SETFD, 0);
  }
  logmsg("gpuc-fdbroker: served an fd\n");
  *ret = fd;
  return 1;
}

/* ---- interposed entry points ---- */

static mode_t get_mode(int flags, va_list ap) {
  return (flags & (O_CREAT | O_TMPFILE)) ? (mode_t)va_arg(ap, int) : 0;
}

int open(const char *path, int flags, ...) {
  va_list ap;
  int r;
  va_start(ap, flags);
  mode_t mode = get_mode(flags, ap);
  va_end(ap);
  if (serve(path, flags, &r)) return r;
  return real_open(path, flags, mode);
}

int open64(const char *path, int flags, ...) {
  va_list ap;
  int r;
  va_start(ap, flags);
  mode_t mode = get_mode(flags, ap);
  va_end(ap);
  if (serve(path, flags, &r)) return r;
  return real_open64 ? real_open64(path, flags, mode) : real_open(path, flags, mode);
}

int openat(int dirfd, const char *path, int flags, ...) {
  va_list ap;
  int r;
  va_start(ap, flags);
  mode_t mode = get_mode(flags, ap);
  va_end(ap);
  if (dirfd == AT_FDCWD && serve(path, flags, &r)) return r;
  return real_openat(dirfd, path, flags, mode);
}

int openat64(int dirfd, const char *path, int flags, ...) {
  va_list ap;
  int r;
  va_start(ap, flags);
  mode_t mode = get_mode(flags, ap);
  va_end(ap);
  if (dirfd == AT_FDCWD && serve(path, flags, &r)) return r;
  return real_openat64 ? real_openat64(dirfd, path, flags, mode) : real_openat(dirfd, path, flags, mode);
}

/* the _FORTIFY_SOURCE entry points (libnvrm_gpu imports __open_2): same checks as the plain ones, which never have O_CREAT here */
int __open_2(const char *path, int flags) { return open(path, flags); }
int __open64_2(const char *path, int flags) { return open64(path, flags); }
int __openat_2(int dirfd, const char *path, int flags) { return openat(dirfd, path, flags); }
int __openat64_2(int dirfd, const char *path, int flags) { return openat64(dirfd, path, flags); }

DIR *opendir(const char *name) {
  int fd;
  if (serve(name, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_DIRECTORY, &fd)) {
    if (fd < 0) return NULL;
    DIR *d = fdopendir(fd);
    if (!d) {
      int e = errno;
      close(fd);
      errno = e;
    }
    return d;
  }
  return real_opendir(name);
}

#ifdef GPUC_FDB_TEST
/* test hooks (tests/fdbroker_test.c); never compiled into the package */
int gpuc_fdb_test_sock(void) { return state == ST_READY ? sock : -1; }
int gpuc_fdb_test_helper_pid(void) { return state == ST_READY ? (int)helper_pid : 0; }
#endif
