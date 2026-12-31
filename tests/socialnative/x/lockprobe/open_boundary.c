/* Loaded only by the scheduled, audited candidate controls. */
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <string.h>
#include <sys/types.h>

typedef void (*checkpoint)(void *, int, int, int);
static checkpoint notify;
static void *owner;
static int directory;
static const char *name;
static int wanted;

void x_lockprobe_boundary(checkpoint callback, void *user, int dir,
                          const char *leaf, int stage) {
    notify = callback;
    owner = user;
    directory = dir;
    name = leaf;
    wanted = stage;
}

static int observe_openat(int dir, const char *leaf, int flags, ...) {
    int fd;
    if (flags & O_CREAT) {
        va_list args;
        va_start(args, flags);
        int mode = va_arg(args, int);
        va_end(args);
        fd = openat(dir, leaf, flags, mode);
    } else {
        fd = openat(dir, leaf, flags);
    }
    int saved = errno;
    if (notify && dir == directory &&
        flags == (O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) &&
        strcmp(leaf, name) == 0 &&
        ((wanted == 1 && fd >= 0) || (wanted == 2 && fd == -1 && saved == EEXIST))) {
        checkpoint callback = notify;
        notify = NULL;
        callback(owner, wanted, fd, fd < 0 ? saved : 0);
    }
    errno = saved;
    return fd;
}

__attribute__((used, section("__DATA,__interpose")))
static const struct { const void *replacement, *original; } interpose_openat = {
    (const void *)observe_openat, (const void *)openat,
};
