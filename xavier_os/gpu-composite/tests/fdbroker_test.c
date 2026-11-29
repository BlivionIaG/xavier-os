/*
 * fdbroker_test.c: off-board unit test of libgpuc-fdbroker.so (xavier_os/packages/gpu-session/xavier-gpu-session/fdbroker-shim.c), report 33 §16.
 *
 * It models the Chromium GPU process in miniature: first open the device paths (pre-sandbox: this is when the shim starts its helper), then
 * install a seccomp filter that makes EVERY open/openat fail with EACCES (what the GPU broker client does for a path outside its allowlist),
 * then check what still works. Build the shim with test paths, run this with LD_PRELOAD of that build:
 *
 *   gcc -O2 -fPIC -shared -DGPUC_FDB_TEST -DGPUC_FDB_REQUIRE_MARK='""' -DGPUC_FDB_PATH_DIR='"/tmp/t/dir"' -DGPUC_FDB_PATH_NODE='"/tmp/t/node"' \
 *       -DGPUC_FDB_PATH_FENCE='"/tmp/t/fence"' -o libfdb-test.so fdbroker-shim.c -ldl -lpthread
 *   gcc -O2 -o fdbroker_test fdbroker_test.c
 *   LD_PRELOAD=./libfdb-test.so ./fdbroker_test /tmp/t gate-open
 *
 * The second argument is "gate-open" (REQUIRE_MARK is empty: the helper starts) or "gate-closed" (shim built with the production mark
 * "--type=gpu-process"; this process does not have it, so the shim must stay inert: nothing opens after the filter).
 * Exit status 0 = every check passed. Ours; no dependency beyond libc.
 */
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/audit.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <stddef.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/uio.h>
#include <unistd.h>

/* test hooks exported by a -DGPUC_FDB_TEST build of the shim */
extern int gpuc_fdb_test_sock(void) __attribute__((weak));
extern int gpuc_fdb_test_helper_pid(void) __attribute__((weak));

static int fails;
#define CHECK(cond, what)                                                       \
  do {                                                                          \
    if (cond) printf("PASS  %s\n", what);                                       \
    else { printf("FAIL  %s (errno %d %s)\n", what, errno, strerror(errno)); fails++; } \
  } while (0)

static void write_file(const char *path, const char *content) {
  FILE *f = fopen(path, "w");
  if (!f) { perror(path); exit(2); }
  fputs(content, f);
  fclose(f);
}

static void engage_deny_open(void) {
  struct sock_filter f[] = {
      BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)),
#ifdef SYS_open
      BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, SYS_open, 2, 0),
#else
      BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, 0xffff, 2, 0),
#endif
      BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, SYS_openat, 1, 0),
      BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
      BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EACCES),
  };
  struct sock_fprog p = {.len = sizeof f / sizeof f[0], .filter = f};
  if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) || prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &p)) { perror("seccomp"); exit(2); }
}

static int raw_request(int sock, uint32_t magic, uint32_t idx, uint32_t flags, int *err) {
  struct { uint32_t m, i, f; } rq = {magic, idx, flags};
  struct iovec iov = {&rq, sizeof rq};
  struct msghdr m;
  memset(&m, 0, sizeof m);
  m.msg_iov = &iov;
  m.msg_iovlen = 1;
  if (sendmsg(sock, &m, MSG_NOSIGNAL) != (ssize_t)sizeof rq) return -2;
  int32_t rep = 99;
  char cbuf[CMSG_SPACE(sizeof(int))];
  struct iovec riov = {&rep, sizeof rep};
  memset(&m, 0, sizeof m);
  m.msg_iov = &riov;
  m.msg_iovlen = 1;
  m.msg_control = cbuf;
  m.msg_controllen = sizeof cbuf;
  if (recvmsg(sock, &m, 0) != (ssize_t)sizeof rep) return -3;
  *err = rep;
  struct cmsghdr *c = CMSG_FIRSTHDR(&m);
  if (c && c->cmsg_type == SCM_RIGHTS) {
    int fd;
    memcpy(&fd, CMSG_DATA(c), sizeof fd);
    return fd;
  }
  return -1;
}

int main(int argc, char **argv) {
  if (argc < 3) { fprintf(stderr, "usage: fdbroker_test <dir> gate-open|gate-closed\n"); return 2; }
  setvbuf(stdout, NULL, _IOLBF, 0);
  const char *d = argv[1];
  int gate_open = strcmp(argv[2], "gate-open") == 0;
  char dir[512], node[512], fence[512], sub[600];
  snprintf(dir, sizeof dir, "%s/dir", d);
  snprintf(node, sizeof node, "%s/node", d);
  snprintf(fence, sizeof fence, "%s/fence", d);
  snprintf(sub, sizeof sub, "%s/dir/x", d);
  mkdir(d, 0700);
  mkdir(dir, 0700);
  write_file(sub, "x");
  write_file(node, "node-content\n");
  write_file(fence, "fence-content\n");

  /* pre-sandbox: the real GPU process opens these during EGL init; this is when the shim starts its helper */
  int pre = open(node, O_RDWR | O_CLOEXEC);
  CHECK(pre >= 0, "pre-sandbox open of the node works");
  if (pre >= 0) close(pre);

  int helper_pid = 0, helper_sock = -1;
  if (gate_open) {
    helper_pid = gpuc_fdb_test_helper_pid();
    helper_sock = gpuc_fdb_test_sock();
    CHECK(helper_pid > 0 && helper_sock >= 0, "helper started (cmdline gate open)");
    char p[64], line[256];
    int seccomp = -1, nnp = -1, dumpable = 1;
    snprintf(p, sizeof p, "/proc/%d/status", helper_pid);
    FILE *f = fopen(p, "r");
    if (f) {
      while (fgets(line, sizeof line, f)) {
        sscanf(line, "Seccomp: %d", &seccomp);
        sscanf(line, "NoNewPrivs: %d", &nnp);
      }
      fclose(f);
    }
    snprintf(p, sizeof p, "/proc/%d/comm", helper_pid);
    f = fopen(p, "r");
    if (f) { if (fgets(line, sizeof line, f)) CHECK(strncmp(line, "gpuc-fdbroker", 13) == 0, "helper comm is gpuc-fdbroker"); fclose(f); }
    CHECK(seccomp == 2 && nnp == 1, "helper runs under its own seccomp filter (Seccomp 2) and NoNewPrivs 1");
    (void)dumpable;
  } else {
    CHECK(gpuc_fdb_test_helper_pid() == 0, "gate closed: no helper was started in a process without --type=gpu-process");
  }

  engage_deny_open();
  errno = 0;
  int x = open("/etc/passwd", O_RDONLY);
  CHECK(x < 0 && errno == EACCES, "model sandbox: /etc/passwd is denied (EACCES)");
  if (x >= 0) close(x);

  if (!gate_open) {
    errno = 0;
    int n = open(node, O_RDWR | O_CLOEXEC);
    CHECK(n < 0 && errno == EACCES, "gate closed: the allowlisted node is NOT served (shim inert, sandbox decides)");
    if (n >= 0) close(n);
    return fails ? 1 : 0;
  }

  /* served: exact paths, validated flags, fresh open each time */
  int a = open(node, O_RDWR | O_CLOEXEC);
  CHECK(a >= 0, "post-sandbox open(node, O_RDWR|O_CLOEXEC) is served by the helper");
  int b = open(node, O_RDWR | O_CLOEXEC);
  CHECK(b >= 0 && b != a, "a second open returns a second fd");
  if (a >= 0 && b >= 0) {
    char buf[32] = {0};
    CHECK(read(a, buf, 4) == 4 && strncmp(buf, "node", 4) == 0, "served fd reads the real node");
    CHECK(lseek(b, 0, SEEK_CUR) == 0, "the second fd is a fresh open file description (offset 0, not shared with the first)");
    CHECK((fcntl(a, F_GETFD) & FD_CLOEXEC) != 0, "O_CLOEXEC is honoured");
  }
  int c = open64(fence, O_RDWR | O_CLOEXEC);
  CHECK(c >= 0, "open64(fence) is served");
  int e = openat(AT_FDCWD, fence, O_RDWR | O_CLOEXEC);
  CHECK(e >= 0, "openat(AT_FDCWD, fence) is served");
  int n = open(fence, O_RDWR);
  CHECK(n >= 0 && (fcntl(n, F_GETFD) & FD_CLOEXEC) == 0, "no O_CLOEXEC requested: fd is inheritable");
  DIR *dd = opendir(dir);
  int found = 0;
  if (dd) {
    struct dirent *de;
    while ((de = readdir(dd))) if (strcmp(de->d_name, "x") == 0) found = 1;
    closedir(dd);
  }
  CHECK(dd != NULL && found, "opendir(dir) is served and lists the entry (readdir works on the passed fd)");
  DIR *d2 = opendir(dir);
  int found2 = 0;
  if (d2) {
    struct dirent *de;
    while ((de = readdir(d2))) if (strcmp(de->d_name, "x") == 0) found2 = 1;
    closedir(d2);
  }
  CHECK(d2 != NULL && found2, "a second opendir lists again (fresh directory offset)");

  /* NEGATIVE: nothing outside the table */
  errno = 0; x = open("/etc/passwd", O_RDONLY);
  CHECK(x < 0 && errno == EACCES, "negative: /etc/passwd still not openable through the shim");
  errno = 0; x = open("/etc/shadow", O_RDONLY);
  CHECK(x < 0 && errno == EACCES, "negative: /etc/shadow still not openable through the shim");
  char tricky[700];
  snprintf(tricky, sizeof tricky, "%s/../../etc/passwd", dir);
  errno = 0; x = open(tricky, O_RDONLY);
  CHECK(x < 0 && errno == EACCES, "negative: a path that merely starts like the dir is not served");
  snprintf(tricky, sizeof tricky, "%s/", node);
  errno = 0; x = open(tricky, O_RDWR);
  CHECK(x < 0 && errno == EACCES, "negative: node + trailing slash is not an exact match");
  snprintf(tricky, sizeof tricky, "%s/x", dir);
  errno = 0; x = open(tricky, O_RDONLY);
  CHECK(x < 0 && errno == EACCES, "negative: a file inside the served directory is not served");
  errno = 0; x = open(node, O_RDONLY);
  CHECK(x < 0 && errno == EACCES, "negative: wrong access mode (O_RDONLY on an O_RDWR entry) is not served");
  errno = 0; x = open(node, O_RDWR | O_CREAT | O_TRUNC, 0600);
  CHECK(x < 0 && errno == EACCES, "negative: O_CREAT|O_TRUNC is not served");
  errno = 0; x = open(node, O_RDWR | O_PATH);
  CHECK(x < 0 && errno == EACCES, "negative: O_PATH is not served");
  errno = 0; x = open(dir, O_RDONLY);
  CHECK(x < 0 && errno == EACCES, "negative: the directory entry needs O_DIRECTORY");
  errno = 0; x = open(node, O_RDWR | O_DIRECTORY);
  CHECK(x < 0 && errno == EACCES, "negative: O_DIRECTORY on a non-directory entry is not served");
  errno = 0; x = openat(a >= 0 ? a : 0, "node", O_RDWR);
  CHECK(x < 0 && errno == EACCES, "negative: openat with a dirfd other than AT_FDCWD is not served");

  /* NEGATIVE: forged messages on the helper socket (a compromised process can write to it) */
  int err = 0, fd;
  fd = raw_request(helper_sock, 0xdeadbeef, 0, O_RDWR, &err);
  CHECK(fd < 0 && err == EINVAL, "forged: bad magic is refused (EINVAL)");
  fd = raw_request(helper_sock, 0x62644667u, 3, O_RDWR, &err);
  CHECK(fd < 0 && err == EINVAL, "forged: index outside the table is refused (EINVAL)");
  fd = raw_request(helper_sock, 0x62644667u, 1, O_RDWR | O_CREAT | O_TRUNC, &err);
  CHECK(fd < 0 && err == EACCES, "forged: O_CREAT|O_TRUNC in a request is refused by the helper (EACCES)");
  fd = raw_request(helper_sock, 0x62644667u, 1, O_RDONLY, &err);
  CHECK(fd < 0 && err == EACCES, "forged: wrong access mode is refused by the helper");
  fd = raw_request(helper_sock, 0x62644667u, 0, O_RDONLY, &err);
  CHECK(fd < 0 && err == EACCES, "forged: directory entry without O_DIRECTORY is refused by the helper");
  fd = raw_request(helper_sock, 0x62644667u, 1, O_RDWR | O_APPEND, &err);
  CHECK(fd < 0 && err == EACCES, "forged: O_APPEND is refused by the helper");
  fd = raw_request(helper_sock, 0x62644667u, 1, O_RDWR | O_CLOEXEC, &err);
  CHECK(fd >= 0 && err == 0, "control: a well-formed raw request is answered");
  if (fd >= 0) close(fd);

  /* the file the forged O_TRUNC aimed at is intact (read through a fd we already hold: the sandbox model denies new opens) */
  if (a >= 0) {
    char buf[32] = {0};
    CHECK(lseek(a, 0, SEEK_SET) == 0 && read(a, buf, 13) == 13 && strcmp(buf, "node-content\n") == 0, "the node was not truncated or created by any forged request");
  }
  CHECK(kill(helper_pid, 0) == 0, "helper still alive after the forged requests");
  printf("%s\n", fails ? "RESULT FAIL" : "RESULT PASS");
  return fails ? 1 : 0;
}
