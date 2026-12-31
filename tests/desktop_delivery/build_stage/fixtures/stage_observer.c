/* Interpose only in the fixture driver. Each child exercises one stage attempt. */
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <unistd.h>

#define INTERPOSE(replacement, original) \
    __attribute__((used, section("__DATA,__interpose"))) \
    static const struct { const void *replacement, *original; } bind_##original = { \
        (const void *)&replacement, (const void *)&original \
    }

static const char *workspace, *source, *trace, *fault, *target;
static int lock_fd = -1, active, random_seen, stat_count, read_count, pending_fd = -1;
static const char *reader[1024];
static const char *members[] = {"noko", "noko-app", "noko-storage"};

__attribute__((constructor)) static void configure(void) {
    workspace = getenv("STAGE_FIXTURE_WORKSPACE");
    source = getenv("STAGE_FIXTURE_SOURCE");
    trace = getenv("STAGE_FIXTURE_TRACE");
    fault = getenv("STAGE_FIXTURE_FAULT");
    target = getenv("STAGE_FIXTURE_TARGET");
    if (!workspace || !source || !trace || !fault || !target) _exit(90);
}

static int is_fault(const char *name) {
    return strcmp(fault, name) == 0;
}

static void mark(const char *event, const char *leaf) {
    int saved = errno;
    int fd = open(trace, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0600);
    if (fd < 0 || dprintf(fd, "%s %s\n", event, leaf) < 0 || close(fd) != 0) _exit(91);
    errno = saved;
}

static int at_path(int fd, const char *expected) {
    char path[PATH_MAX];
    return fcntl(fd, F_GETPATH, path) == 0 && strcmp(path, expected) == 0;
}

static const char *member_at(int fd, const char *leaf) {
    for (size_t i = 0; i < sizeof(members) / sizeof(*members); ++i)
        if (strcmp(leaf, members[i]) == 0 && at_path(fd, source)) return members[i];
    return NULL;
}

static int io_failure(void) {
    errno = EIO;
    return -1;
}

static void change_bytes(int parent, const char *leaf) {
    int fd = openat(parent, leaf, O_WRONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0 || pwrite(fd, "X", 1, 0) != 1 || close(fd) != 0) _exit(92);
    mark("mutate", leaf);
}

/* Replace a member with the prepared independent same-byte inode. */
static void replace_member(int parent, const char *leaf) {
    int fd = open(workspace, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0 || renameat(fd, "replacement", parent, leaf) != 0 || close(fd) != 0) _exit(93);
    mark("mutate", leaf);
}

static void alias_member(int parent, const char *leaf) {
    int fd = open(workspace, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0 || unlinkat(parent, leaf, 0) != 0 ||
        linkat(fd, "replacement", parent, leaf, 0) != 0 || close(fd) != 0) _exit(94);
    mark("mutate", leaf);
}

static int watch_flock(int fd, int operation) {
    int result = flock(fd, operation);
    if (result == 0 && operation == (LOCK_EX | LOCK_NB) && at_path(fd, workspace)) {
        lock_fd = fd;
        active = 1;
        mark("lock", ".");
        if (is_fault("workspace-replaced")) {
            const char *alternate = getenv("STAGE_FIXTURE_ALTERNATE");
            char held[PATH_MAX];
            int len = snprintf(held, sizeof(held), "%s.held", workspace);
            if (!alternate || len < 0 || (size_t)len >= sizeof(held) ||
                rename(workspace, held) != 0 || rename(alternate, workspace) != 0) _exit(95);
            mark("mutate", "workspace");
        }
    }
    return result;
}
INTERPOSE(watch_flock, flock);

static void watch_random(void *buffer, size_t size) {
    if (active && !random_seen && size == 16) {
        random_seen = 1;
        memset(buffer, is_fault("zero-id") ? 0 : 0x31, size);
        mark("id", is_fault("zero-id") ? "zero" : "fixed");
        return;
    }
    arc4random_buf(buffer, size);
}
INTERPOSE(watch_random, arc4random_buf);

static int watch_stat(int parent, const char *leaf, struct stat *info, int flags) {
    if (active) {
        const char *member = member_at(parent, leaf);
        if (member) {
            mark("stat", member);
            if (strcmp(member, target) == 0) {
                ++stat_count;
                if ((is_fault("named-stat") && stat_count == 1) ||
                    (is_fault("finish-stat") && stat_count == 3)) return io_failure();
            }
        } else if (strncmp(leaf, "build-", 6) == 0 && at_path(parent, workspace)) {
            mark("source-stat", leaf);
            if (is_fault("source-drift") && random_seen && read_count == 1) {
                int fd = open(source, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
                if (fd < 0) _exit(96);
                replace_member(fd, target);
                if (close(fd) != 0) _exit(96);
                read_count++;
            }
            if (is_fault("source-substitution") && random_seen && read_count == 1) {
                if (renameat(parent, leaf, parent, "held-source") != 0 ||
                    mkdirat(parent, leaf, 0700) != 0) _exit(106);
                mark("mutate", "source");
                read_count++;
            }
        }
    }
    return fstatat(parent, leaf, info, flags);
}
INTERPOSE(watch_stat, fstatat);

static int watch_open(int parent, const char *leaf, int flags, ...) {
    mode_t mode = 0;
    if (flags & O_CREAT) {
        va_list args;
        va_start(args, flags);
        mode = (mode_t)va_arg(args, int);
        va_end(args);
    }
    const char *member = active ? member_at(parent, leaf) : NULL;
    if (member) {
        mark("open", member);
        if ((flags & (O_ACCMODE | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)) !=
            (O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)) _exit(97);
        if (strcmp(member, target) == 0 && stat_count == 1) {
            if (is_fault("open")) return io_failure();
            if (is_fault("before-open-replace") || is_fault("before-open-fifo")) replace_member(parent, leaf);
            if (is_fault("before-open-symlink")) {
                if (unlinkat(parent, leaf, 0) != 0 || symlinkat("build.record", parent, leaf) != 0) _exit(98);
                mark("mutate", leaf);
            }
        }
    }
    if (active && (flags & O_CREAT) && strncmp(leaf, "stage-metadata-", 15) == 0) {
        mark("seal", leaf);
        if (is_fault("seal")) return io_failure();
    }
    int fd = openat(parent, leaf, flags, mode);
    if (fd >= 0 && member) {
        if (fd >= (int)(sizeof(reader) / sizeof(*reader))) _exit(99);
        reader[fd] = member;
    }
    if (fd >= 0 && active && strncmp(leaf, ".stage-", 7) == 0 && at_path(parent, workspace))
        pending_fd = fd;
    return fd;
}
INTERPOSE(watch_open, openat);

static ssize_t watch_read(int fd, void *bytes, size_t len, off_t offset) {
    const char *member = fd >= 0 && fd < (int)(sizeof(reader) / sizeof(*reader)) ? reader[fd] : NULL;
    if (member) {
        mark("read", member);
        if (strcmp(member, target) == 0 && read_count++ == 0) {
            if (is_fault("eintr")) {
                errno = EINTR;
                return -1;
            }
            if (is_fault("short-eof")) return pread(fd, bytes, 1, offset);
            if (is_fault("read-close")) return io_failure();
            if (is_fault("during-read")) {
                int parent = open(source, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
                if (parent < 0) _exit(100);
                change_bytes(parent, member);
                if (close(parent) != 0) _exit(100);
            }
        } else if (strcmp(member, target) == 0 && is_fault("short-eof")) {
            return 0;
        }
    }
    return pread(fd, bytes, len, offset);
}
INTERPOSE(watch_read, pread);

static int watch_close(int fd) {
    int fail = 0;
    if (fd >= 0 && fd < (int)(sizeof(reader) / sizeof(*reader)) && reader[fd]) {
        fail = strcmp(reader[fd], target) == 0 && (is_fault("member-close") || is_fault("read-close"));
        mark("close", reader[fd]);
        reader[fd] = NULL;
    } else if (active && fd == lock_fd) {
        mark("close", "lock");
        lock_fd = -1;
        active = 0;
        fail = is_fault("lock-close");
    } else if (active && at_path(fd, source)) {
        mark("close", "source");
        fail = is_fault("source-close");
    } else if (active && fd == pending_fd) {
        mark("close", "pending");
        pending_fd = -1;
        fail = is_fault("pending-close");
    }
    int result = close(fd);
    return result == 0 && fail ? io_failure() : result;
}
INTERPOSE(watch_close, close);

static int watch_mkdir(int parent, const char *leaf, mode_t mode) {
    if (active) mark("mkdir", leaf);
    int result = mkdirat(parent, leaf, mode);
    if (result != 0 || !active || strncmp(leaf, ".stage-", 7) != 0) return result;
    if (is_fault("late-alias") || is_fault("late-fifo") || is_fault("late-pin") || is_fault("foreign-child") ||
        is_fault("changed-stamp") || is_fault("pending-close")) {
        int fd = open(source, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (fd < 0) _exit(101);
        if (is_fault("late-alias")) alias_member(fd, target);
        else if (is_fault("late-fifo")) replace_member(fd, target);
        else change_bytes(fd, target);
        if (close(fd) != 0) _exit(101);
    }
    if (is_fault("foreign-child")) {
        int fd = openat(parent, leaf, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        int foreign = fd < 0 ? -1 : openat(fd, "foreign", O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
        if (foreign < 0 || write(foreign, "keep", 4) != 4 || close(foreign) != 0 || close(fd) != 0) _exit(102);
    }
    return result;
}
INTERPOSE(watch_mkdir, mkdirat);

static int watch_unlink(int parent, const char *leaf, int flags) {
    if (active) mark("unlink", leaf);
    return unlinkat(parent, leaf, flags);
}
INTERPOSE(watch_unlink, unlinkat);

static int watch_rename(int parent, const char *leaf, int dest, const char *final, unsigned flags) {
    if (active) mark("publish", final);
    if (active && is_fault("move")) return io_failure();
    int result = renameatx_np(parent, leaf, dest, final, flags);
    if (result == 0 && active && is_fault("post-move") && strncmp(final, "stage-", 6) == 0) {
        if (renameat(dest, final, dest, "displaced-stage") != 0) _exit(103);
    }
    return result;
}
INTERPOSE(watch_rename, renameatx_np);

static int changed_plist_stamp(int fd) {
    char path[PATH_MAX];
    if (!active || !is_fault("changed-stamp") || read_count < 2 ||
        fcntl(fd, F_GETPATH, path) != 0) return 0;
    const char *leaf = strrchr(path, '/');
    return leaf && strcmp(leaf, "/Info.plist") == 0;
}

static const char provenance[] = "com.apple.provenance";

static ssize_t watch_listxattr(int fd, char *names, size_t size, int flags) {
    if (!changed_plist_stamp(fd)) return flistxattr(fd, names, size, flags);
    mark("stamp", "Info.plist");
    if (names) {
        if (size < sizeof(provenance)) _exit(104);
        memcpy(names, provenance, sizeof(provenance));
    }
    return sizeof(provenance);
}
INTERPOSE(watch_listxattr, flistxattr);

static ssize_t watch_getxattr(int fd, const char *name, void *value, size_t size, uint32_t position, int flags) {
    if (!changed_plist_stamp(fd) || strcmp(name, provenance) != 0)
        return fgetxattr(fd, name, value, size, position, flags);
    if (value) {
        if (size != 1) _exit(105);
        *(unsigned char *)value = 0x42;
    }
    return 1;
}
INTERPOSE(watch_getxattr, fgetxattr);
