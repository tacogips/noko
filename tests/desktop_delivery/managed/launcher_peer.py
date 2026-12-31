"""Emit the Darwin test peer source for a coordinator-owned compilation."""

# This peer exercises the real launcher process and descriptor ABI without
# election, UI, profile creation or provider activity.
SOURCE = r'''
#include <CommonCrypto/CommonDigest.h>
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/proc_info.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

static int exact(int fd, void *buffer, size_t size, int writing) {
    unsigned char *at = buffer;
    while (size) {
        ssize_t count = writing ? write(fd, at, size) : read(fd, at, size);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) return 0;
        at += count;
        size -= (size_t)count;
    }
    return 1;
}

static uint64_t number(const unsigned char *p, int width) {
    uint64_t value = 0;
    for (int i = 0; i < width; ++i) value = (value << 8) | p[i];
    return value;
}

static void header(unsigned char *p, unsigned char kind, unsigned size) {
    memcpy(p, "NOKOLCH1", 8);
    p[8] = kind;
    p[9] = size >> 8;
    p[10] = size;
}

static uint64_t birth(pid_t pid) {
    struct proc_bsdinfo info = {0};
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != sizeof(info)) return 0;
    return info.pbi_start_tvsec * 1000000 + info.pbi_start_tvusec;
}

static int id(int fd, const unsigned char *fields) {
    struct stat st;
    return fstat(fd, &st) == 0 && (uint32_t)st.st_dev == number(fields, 8) &&
        st.st_ino == number(fields + 8, 8);
}

static int mark(const char *name) {
    int fd = open(name, O_WRONLY | O_CREAT | O_EXCL, 0600);
    return fd >= 0 && close(fd) == 0;
}

static int event(const char *name) {
    for (int i = 0; i < 600; ++i) {
        if (access(name, F_OK) == 0) return 1;
        usleep(20000);
    }
    return 0;
}

int main(int argc, char **argv) {
    (void)argv;
    char cwd[1024], mode[32] = {0};
    if (argc != 1 || !getcwd(cwd, sizeof(cwd)) || !getenv("TMPDIR") ||
        strcmp(cwd, getenv("TMPDIR")) || !getenv("PATH") || *getenv("PATH")) return 10;
    for (int fd = 7; fd < 100; ++fd) {
        if (fcntl(fd, F_GETFD) != -1 || errno != EBADF) return 11;
    }
    for (int fd = 3; fd <= 6; ++fd) {
        if (fcntl(fd, F_SETFD, FD_CLOEXEC) != 0) return 11;
    }
    if (!mark("peer-exec")) return 12;
    int input = open("peer-mode", O_RDONLY);
    if (input < 0 || read(input, mode, sizeof(mode) - 1) <= 0 || close(input)) return 13;
    unsigned char frame[604], reply[124], binding[80];
    if (!exact(5, frame, 11, 0) || memcmp(frame, "NOKOLCH1\1", 9)) return 14;
    unsigned size = (unsigned)number(frame + 9, 2);
    if ((size != 545 && size != 593) || !exact(5, frame + 11, size, 0)) return 15;
    unsigned char *p = frame + 11;
    pid_t parent = 0;
    socklen_t plen = sizeof(parent);
    uid_t uid;
    gid_t gid;
    if (getsockopt(5, 0, 2, &parent, &plen) || plen != sizeof(parent) ||
        parent != getppid() || getpeereid(5, &uid, &gid) || uid != geteuid()) return 16;
    if (!id(6, p + 64) || !id(3, p + 80) || !id(4, p + 96)) return 17;
    int home = open(getenv("HOME"), O_RDONLY | O_NOFOLLOW | O_DIRECTORY);
    if (home < 0 || !id(home, p + 112) || close(home)) return 18;
    uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    uint64_t deadline = number(p + 156, 8);
    if (geteuid() != number(p + 128, 4) || parent != number(p + 132, 4) ||
        getpid() != number(p + 136, 4) || birth(parent) != number(p + 140, 8) ||
        birth(getpid()) != number(p + 148, 8) || now >= deadline ||
        deadline - now > 5000000000ULL || number(p + 164, 2) != size - 446) return 19;
    int lease = openat(6, ".", O_RDONLY | O_NOFOLLOW | O_DIRECTORY);
    if (lease < 0 || flock(lease, LOCK_EX | LOCK_NB) == 0 || errno != EWOULDBLOCK || close(lease)) return 20;

    memcpy(binding, p + 32, 16);
    CC_SHA256(frame, 11 + size, binding + 16);
    header(reply, 2, 80);
    memcpy(reply + 11, binding, 48);
    memset(reply + 59, 0x5a, 32);
    if (!strcmp(mode, "replay")) reply[11] ^= 1;
    if (!strcmp(mode, "oversize")) header(reply, 2, 594);
    if (!exact(5, reply, 5, 1)) return 21;
    if (!strcmp(mode, "partial")) {
        if (!mark("peer-partial") || !event("peer-go")) return 22;
    }
    if (!exact(5, reply + 5, 86, 1) || !exact(5, reply, 123, 0)) return 23;
    if (memcmp(reply, "NOKOLCH1\3", 9) || number(reply + 9, 2) != 112 ||
        memcmp(reply + 11, binding, 48)) return 24;
    for (int i = 59; i < 91; ++i) if (reply[i] != 0x5a) return 25;
    memcpy(binding + 48, reply + 91, 32);
    if (!mark("peer-ack")) return 26;
    if (!strcmp(mode, "loss")) return 0;
    if (!strcmp(mode, "abnormal")) return 39;
    if (!strcmp(mode, "stop")) {
        if (!exact(5, reply, 91, 0) || memcmp(reply, "NOKOLCH1\4", 9) ||
            number(reply + 9, 2) != 80 || memcmp(reply + 11, binding, 80)) return 27;
    }
    if (!strcmp(mode, "hold")) {
        pid_t descendant = fork();
        if (descendant == 0) {
            for (int fd = 3; fd <= 6; ++fd) close(fd);
            _exit(event("peer-go") ? 0 : 1);
        }
        if (descendant < 0) return 28;
    }
    header(reply, !strcmp(mode, "attach") ? 6 : 5, 80);
    memcpy(reply + 11, binding, 80);
    reply[91] = 0x5a;
    return exact(5, reply, !strcmp(mode, "trailing") ? 92 : 91, 1) ? 0 : 29;
}
'''

if __name__ == "__main__":
    print(SOURCE, end="")
