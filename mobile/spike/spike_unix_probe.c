/* spike_unix_probe (mobile plan M2.2, Android): the local unix-stream profile's four moves, as
 * core's transport makes them (src/logos_core/transport/io/sock.c; TRANSPORT §8), in one
 * directory, by the process this runs as:
 *
 *   1. create: a private directory (0700), a unix-stream socket bound to a path in it, listen;
 *   2. validate: the path is a socket owned by this user; the socket is a stream socket of
 *      the unix family, in the listening state (SO_ACCEPTCONN);
 *   3. connect: a second socket connects to the path, the listener accepts it, a byte goes
 *      each way;
 *   4. peer check: SO_PEERCRED on both ends names this process's user (and pid).
 *
 *   spike_unix_probe DIR
 *
 * It prints who it runs as (uid, gid, the SELinux context) and each move's result with the
 * errno of any failure, removes what it made, and exits 0 when all four passed. Built with
 * -DSPIKE_LIBRARY it is the function `spike_unix_probe(dir)` alone, which the app's own
 * process calls (spike_native_activity.c). */

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/un.h>
#include <unistd.h>

static int probe_failures = 0;

static void result(const char *move, int ok, const char *detail) {
  printf("unix-stream %s: %s%s%s\n", move, ok ? "PASS" : "FAIL", detail[0] ? ": " : "", detail);
  fflush(stdout);
  if (!ok) probe_failures++;
}

static void context(void) {
  char ctx[256] = "";
  int fd = open("/proc/self/attr/current", O_RDONLY);
  if (fd >= 0) {
    ssize_t n = read(fd, ctx, sizeof ctx - 1);
    if (n > 0) ctx[n] = 0;
    close(fd);
  }
  char cwd[512] = "";
  if (getcwd(cwd, sizeof cwd) == NULL) snprintf(cwd, sizeof cwd, "?");
  printf("process: uid %d, gid %d, pid %d, SELinux context %s, cwd %s\n", (int)geteuid(),
         (int)getegid(), (int)getpid(), ctx[0] ? ctx : "(none)", cwd);
}

int spike_unix_probe(const char *base) {
  probe_failures = 0;
  context();
  char dir[512], path[600], detail[700];
  snprintf(dir, sizeof dir, "%s/lcn-unix-probe", base);
  snprintf(path, sizeof path, "%s/s", dir);
  printf("directory %s, socket %s\n", dir, path);

  /* 1. create */
  unlink(path);
  rmdir(dir);
  if (mkdir(dir, 0700) != 0) {
    snprintf(detail, sizeof detail, "mkdir %s: %s", dir, strerror(errno));
    result("create", 0, detail);
    return 1;
  }
  int l = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (l < 0) {
    snprintf(detail, sizeof detail, "socket: %s", strerror(errno));
    result("create", 0, detail);
    rmdir(dir);
    return 1;
  }
  struct sockaddr_un a;
  memset(&a, 0, sizeof a);
  a.sun_family = AF_UNIX;
  snprintf(a.sun_path, sizeof a.sun_path, "%s", path);
  if (bind(l, (struct sockaddr *)&a, sizeof a) != 0) {
    snprintf(detail, sizeof detail, "bind: %s", strerror(errno));
    result("create", 0, detail);
    close(l);
    rmdir(dir);
    return 1;
  }
  if (listen(l, 16) != 0) {
    snprintf(detail, sizeof detail, "listen: %s", strerror(errno));
    result("create", 0, detail);
    close(l);
    unlink(path);
    rmdir(dir);
    return 1;
  }
  result("create", 1, "mkdir 0700, socket, bind, listen");

  /* 2. validate */
  struct stat st;
  int type = 0, listening = 0;
  socklen_t n = sizeof type;
  struct sockaddr_un got;
  socklen_t gl = sizeof got;
  int ok2 = lstat(path, &st) == 0 && S_ISSOCK(st.st_mode) && st.st_uid == geteuid() &&
            getsockopt(l, SOL_SOCKET, SO_TYPE, &type, &n) == 0 && type == SOCK_STREAM &&
            getsockname(l, (struct sockaddr *)&got, &gl) == 0 && got.sun_family == AF_UNIX;
  n = sizeof listening;
  int acc = getsockopt(l, SOL_SOCKET, SO_ACCEPTCONN, &listening, &n);
  snprintf(detail, sizeof detail,
           "path a socket %s, owner uid %d, mode 0%o; SO_TYPE %s; SO_ACCEPTCONN %s (%d)",
           S_ISSOCK(st.st_mode) ? "yes" : "no", (int)st.st_uid, (unsigned)(st.st_mode & 0777),
           type == SOCK_STREAM ? "stream" : "other", acc == 0 ? "read" : strerror(errno),
           listening);
  result("validate", ok2 && acc == 0 && listening == 1, detail);

  /* 3. connect */
  int c = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
  int s = -1;
  int ok3 = c >= 0 && connect(c, (struct sockaddr *)&a, sizeof a) == 0;
  if (!ok3) {
    snprintf(detail, sizeof detail, "connect: %s", strerror(errno));
  } else {
    s = accept(l, NULL, NULL);
    char x = 'q', y = 0, z = 0;
    ok3 = s >= 0 && write(c, &x, 1) == 1 && read(s, &y, 1) == 1 && y == 'q' &&
          write(s, &x, 1) == 1 && read(c, &z, 1) == 1 && z == 'q';
    snprintf(detail, sizeof detail, "connect, accept, a byte each way%s%s", ok3 ? "" : ": ",
             ok3 ? "" : strerror(errno));
  }
  result("connect", ok3, detail);

  /* 4. peer check */
  if (ok3) {
    struct ucred cs, cc;
    socklen_t ls = sizeof cs, lc = sizeof cc;
    int ok4 = getsockopt(s, SOL_SOCKET, SO_PEERCRED, &cs, &ls) == 0 &&
              getsockopt(c, SOL_SOCKET, SO_PEERCRED, &cc, &lc) == 0;
    snprintf(detail, sizeof detail,
             "the listener's peer: uid %d pid %d; the client's peer: uid %d pid %d", (int)cs.uid,
             (int)cs.pid, (int)cc.uid, (int)cc.pid);
    ok4 = ok4 && cs.uid == geteuid() && cc.uid == geteuid() && cs.pid == getpid() &&
          cc.pid == getpid();
    result("peer check", ok4, detail);
  } else {
    result("peer check", 0, "not reached");
  }

  if (s >= 0) close(s);
  if (c >= 0) close(c);
  close(l);
  unlink(path);
  rmdir(dir);
  printf("spike_unix_probe: %d failures\n", probe_failures);
  return probe_failures == 0 ? 0 : 1;
}

#ifndef SPIKE_LIBRARY
int main(int argc, char **argv) {
  if (argc != 2) {
    fprintf(stderr, "usage: spike_unix_probe DIR\n");
    return 2;
  }
  setvbuf(stdout, NULL, _IOLBF, 0);
  return spike_unix_probe(argv[1]);
}
#endif
