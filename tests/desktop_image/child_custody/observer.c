/* Private, direct-child witness for child-custody-fixture.md. */
#if !defined(__APPLE__) || !defined(__MACH__)
#error "The custody observer requires Darwin."
#endif

#include <errno.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include <sys/acl.h>
#include <sys/mount.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <unistd.h>

enum {
    REFUSED = 90,
    ARG_COUNT = 4,
    ENV_COUNT = 10,
    TEXT_LIMIT = 1023,
    FD_CEILING = 4096,
    REPORT_LIMIT = 16 * 1024,
    STREAM_CAP = 262144,
    CHUNK = 4096,
    LINEAGE_SIZE = 24,
    FIRST_SIZE = 64,
    PEER_SIZE = 8192,
    ALARM_SECONDS = 8,
    GATE_POLLS = 400,
    GATE_POLL_MS = 20,
    IO_INTERRUPTS = 16
};

enum Case {
    INSPECT, SEVEN, NINETEEN, SIGNAL, OUT_CAP, ERR_CAP, OUT_OVER, ERR_OVER,
    FLOOD, OUT_FIRST, ERR_FIRST, HOLD, CANCEL, INVALID
};

static const char *const case_words[] = {
    "Inspect", "Seven", "Nineteen", "Signal", "OutCap", "ErrCap", "OutOver",
    "ErrOver", "Flood", "OutFirst", "ErrFirst", "Hold", "Cancel"
};
_Static_assert(sizeof(case_words) / sizeof(case_words[0]) == INVALID,
               "One word per launched case");

/* Fixed installation layout inside the coordinator's fresh run directory. */
#define WORK_SUFFIX "/work dir"
#define PROGRAM_SUFFIX "/.raven/observer bin/notarytool"
#define GATE_LEAF "gate"

struct Startup {
    char cwd[TEXT_LIMIT + 1];
    struct stat work;
    struct stat fds[3];
    uint64_t lineage[3];
};

struct Report {
    uint8_t bytes[REPORT_LIMIT];
    size_t length;
};

static bool equal_text(const char *value, const char *literal)
{
    if (value == NULL) return false;
    size_t size = strlen(literal);
    return strnlen(value, size + 1) == size && memcmp(value, literal, size) == 0;
}

static enum Case select_case(int argc, char *const argv[])
{
    if (argc != ARG_COUNT || argv[ARG_COUNT] != NULL ||
        !equal_text(argv[1], "submit") || !equal_text(argv[3], "two words *")) {
        return INVALID;
    }
    for (size_t i = 0; i < sizeof(case_words) / sizeof(case_words[0]); ++i) {
        if (equal_text(argv[2], case_words[i])) return (enum Case)i;
    }
    return INVALID; /* Invalid, PreCancel and Refuse have no launch row. */
}

/* Check canonical component spelling and UTF-8 without consulting a locale. */
static bool canonical_path(const char *path, size_t length)
{
    if (length < 2 || length > TEXT_LIMIT || path[0] != '/') return false;
    size_t component = 1;
    for (size_t i = 1; i < length;) {
        unsigned char byte = (unsigned char)path[i];
        if (byte == '/') {
            size_t size = i - component;
            if (size == 0 || (size == 1 && path[component] == '.') ||
                (size == 2 && memcmp(path + component, "..", 2) == 0)) {
                return false;
            }
            component = ++i;
            continue;
        }
        if (byte < 0x80) {
            if (byte < 0x20 || byte == 0x7f) return false;
            ++i;
            continue;
        }
        size_t width;
        unsigned char low = 0x80, high = 0xbf;
        if (byte >= 0xc2 && byte <= 0xdf) {
            width = 2;
        } else if (byte >= 0xe0 && byte <= 0xef) {
            width = 3;
            if (byte == 0xe0) low = 0xa0;
            if (byte == 0xed) high = 0x9f;
        } else if (byte >= 0xf0 && byte <= 0xf4) {
            width = 4;
            if (byte == 0xf0) low = 0x90;
            if (byte == 0xf4) high = 0x8f;
        } else {
            return false;
        }
        if (width > length - i) return false;
        for (size_t j = 1; j < width; ++j) {
            unsigned char continuation = (unsigned char)path[i + j];
            if (continuation < low || continuation > high) return false;
            low = 0x80;
            high = 0xbf;
        }
        i += width;
    }
    size_t tail = length - component;
    return tail != 0 && !(tail == 1 && path[component] == '.') &&
           !(tail == 2 && memcmp(path + component, "..", 2) == 0);
}

static bool run_suffix(const char *path, size_t size)
{
    enum { RUN_SUFFIX_SIZE = 13 };
    if (size <= RUN_SUFFIX_SIZE) return false;
    const char *suffix = path + size - RUN_SUFFIX_SIZE;
    if (memcmp(suffix, "/run.", 5) != 0) return false;
    for (size_t i = 5; i < RUN_SUFFIX_SIZE; ++i) {
        char ch = suffix[i];
        if (!((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') ||
              (ch >= '0' && ch <= '9'))) {
            return false;
        }
    }
    return true;
}

static bool matches_run(const char *value, const char *key, const char *cwd,
                        size_t root_size, const char *suffix)
{
    size_t key_size = strlen(key);
    size_t suffix_size = strlen(suffix);
    size_t size = key_size + root_size + suffix_size;
    return value != NULL && size <= TEXT_LIMIT &&
           strnlen(value, size + 1) == size &&
           memcmp(value, key, key_size) == 0 &&
           memcmp(value + key_size, cwd, root_size) == 0 &&
           memcmp(value + key_size + root_size, suffix, suffix_size) == 0;
}

static bool expected_text(const char *program, char *const env[], const char *cwd)
{
    static const struct {
        const char *key, *suffix;
    } roots[] = {
        {"HOME=", "/home"}, {"XDG_CONFIG_HOME=", "/config"},
        {"XDG_DATA_HOME=", "/data"}, {"XDG_STATE_HOME=", "/state"},
        {"XDG_CACHE_HOME=", "/cache"}, {"TMPDIR=", "/scratch"},
        {"TMP=", "/scratch"}, {"TEMP=", "/scratch"}
    };
    size_t size = strnlen(cwd, TEXT_LIMIT + 1);
    size_t work_size = sizeof(WORK_SUFFIX) - 1;
    if (!canonical_path(cwd, size) || size <= work_size ||
        !equal_text(cwd + size - work_size, WORK_SUFFIX)) {
        return false;
    }
    size_t root_size = size - work_size;
    char image[TEXT_LIMIT + 1];
    uint32_t image_size = (uint32_t)sizeof(image);
    if (!run_suffix(cwd, root_size) ||
        !matches_run(program, "", cwd, root_size, PROGRAM_SUFFIX) ||
        _NSGetExecutablePath(image, &image_size) != 0 ||
        !matches_run(image, "", cwd, root_size, PROGRAM_SUFFIX) ||
        env == NULL) {
        return false;
    }
    for (size_t i = 0; i < sizeof(roots) / sizeof(roots[0]); ++i) {
        if (!matches_run(env[i], roots[i].key, cwd, root_size, roots[i].suffix)) {
            return false;
        }
    }
    return equal_text(env[8], "LC_ALL=C") && equal_text(env[9], "PATH=") &&
           env[ENV_COUNT] == NULL;
}

static bool same_id(const struct stat *a, const struct stat *b)
{
    return a->st_dev == b->st_dev && a->st_ino == b->st_ino;
}

static bool same_node(const struct stat *a, const struct stat *b)
{
    return same_id(a, b) && a->st_mode == b->st_mode && a->st_uid == b->st_uid &&
           a->st_gid == b->st_gid && a->st_nlink == b->st_nlink &&
           a->st_gen == b->st_gen && a->st_flags == b->st_flags;
}

static bool same_binding(const struct stat *a, const struct stat *b)
{
    return same_node(a, b) && a->st_size == b->st_size &&
           a->st_ctimespec.tv_sec == b->st_ctimespec.tv_sec &&
           a->st_ctimespec.tv_nsec == b->st_ctimespec.tv_nsec;
}

static bool empty_acl(acl_t acl)
{
    if (acl == NULL) return errno == ENOENT;
    acl_entry_t entry = NULL;
    int result = acl_get_entry(acl, ACL_FIRST_ENTRY, &entry);
    int error = errno;
    int released = acl_free(acl);
    return result == -1 && error == EINVAL && entry == NULL && released == 0;
}

/* All names used for filesystem operations are fixed literals. */
static bool private_node(const char *name, mode_t mode, struct stat *info)
{
    struct stat current;
    return lstat(name, info) == 0 && info->st_mode == mode &&
           info->st_uid == geteuid() && info->st_ino != 0 &&
           empty_acl(acl_get_link_np(name, ACL_TYPE_EXTENDED)) &&
           lstat(name, &current) == 0 && same_binding(info, &current);
}

static bool private_layout(struct Startup *startup)
{
    static const char *const dirs[] = {
        "..", ".", "../home", "../config", "../data", "../state", "../cache",
        "../scratch", "../.raven", "../.raven/observer bin"
    };
    struct stat seen[sizeof(dirs) / sizeof(dirs[0])];
    struct statfs fs;
    if (statfs(".", &fs) != 0 || (fs.f_flags & MNT_LOCAL) == 0) return false;
    for (size_t i = 0; i < sizeof(dirs) / sizeof(dirs[0]); ++i) {
        if (!private_node(dirs[i], S_IFDIR | 0700, &seen[i]) ||
            seen[i].st_dev != seen[0].st_dev) {
            return false;
        }
        for (size_t j = 0; j < i; ++j) {
            if (same_id(&seen[i], &seen[j])) return false;
        }
    }
    if (!same_binding(&startup->work, &seen[1])) return false;
    struct stat image;
    return private_node("../.raven/observer bin/notarytool", S_IFREG | 0500, &image) &&
           image.st_dev == startup->work.st_dev && image.st_nlink == 1 &&
           image.st_size >= 1 && image.st_size <= 8 * 1024 * 1024;
}

static bool default_signal(int number)
{
    struct sigaction action;
    return sigaction(number, NULL, &action) == 0 && action.sa_handler == SIG_DFL;
}

static bool start_alarm(void)
{
    sigset_t mask;
    if (sigprocmask(SIG_BLOCK, NULL, &mask) != 0) return false;
    for (int sig = 1; sig < NSIG; ++sig) {
        if (sigismember(&mask, sig) != 0) return false;
    }
    return default_signal(SIGALRM) && default_signal(SIGUSR1) &&
           default_signal(SIGTERM) && default_signal(SIGPIPE) &&
           alarm(ALARM_SECONDS) == 0;
}

static bool standard_fds(struct Startup *startup)
{
    struct rlimit limit;
    /* This checks the current limit. Admission must also exclude inherited
       descriptors above the scan, even if a limit was lowered earlier. */
    if (getrlimit(RLIMIT_NOFILE, &limit) != 0 ||
        limit.rlim_cur < 4 || limit.rlim_cur > limit.rlim_max ||
        limit.rlim_max > FD_CEILING) {
        return false;
    }
    for (int fd = 0; fd < FD_CEILING; ++fd) {
        int flags = fcntl(fd, F_GETFD);
        if (fd >= 3) {
            if (flags != -1 || errno != EBADF) return false;
            continue;
        }
        if (flags != 0 || fstat(fd, &startup->fds[fd]) != 0 ||
            startup->fds[fd].st_ino == 0) {
            return false;
        }
        int status = fcntl(fd, F_GETFL);
        int access = fd == STDIN_FILENO ? O_RDONLY : O_WRONLY;
        if (status < 0 || (status & O_ACCMODE) != access) return false;
    }

    const struct stat *in = &startup->fds[STDIN_FILENO];
    const struct stat *out = &startup->fds[STDOUT_FILENO];
    const struct stat *err = &startup->fds[STDERR_FILENO];
    struct stat null;
    if (lstat("/dev/null", &null) != 0 || !S_ISCHR(null.st_mode) ||
        !S_ISCHR(in->st_mode) || in->st_rdev != null.st_rdev || !same_id(in, &null) ||
        !S_ISFIFO(out->st_mode) || out->st_nlink != 0 ||
        !S_ISFIFO(err->st_mode) || err->st_nlink != 0 || same_id(out, err)) {
        return false;
    }
    unsigned char byte;
    for (int attempt = 0; attempt <= IO_INTERRUPTS; ++attempt) {
        ssize_t count = read(STDIN_FILENO, &byte, 1);
        if (count >= 0) return count == 0;
        if (errno != EINTR) return false;
    }
    return false;
}

static bool startup_audit(struct Startup *startup, const char *program, char *const env[])
{
    pid_t pid = getpid(), parent = getppid(), group = getpgrp();
    if (pid <= 1 || parent <= 1 || parent == pid || group != pid ||
        geteuid() == 0 || getuid() != geteuid() || getgid() != getegid() ||
        !standard_fds(startup) || getcwd(startup->cwd, sizeof(startup->cwd)) == NULL ||
        lstat(".", &startup->work) != 0 ||
        !expected_text(program, env, startup->cwd) || !private_layout(startup) ||
        getppid() != parent) {
        return false;
    }
    startup->lineage[0] = (uint64_t)pid;
    startup->lineage[1] = (uint64_t)parent;
    startup->lineage[2] = (uint64_t)group;
    return true;
}

static void store_be(uint8_t *bytes, size_t width, uint64_t number)
{
    for (size_t i = width; i > 0; --i) {
        bytes[i - 1] = (uint8_t)(number & 0xffu);
        number >>= 8;
    }
}

/* Only audited strings reach the encoder. This also bounds the whole report
   if every variable string occupies its maximum wire size. */
_Static_assert(1 + 5 * 4 + (ARG_COUNT + ENV_COUNT + 1) * (4 + TEXT_LIMIT) +
               (2 + 3 + 2 + 3 * 6 + 1) * 8 <= REPORT_LIMIT,
               "Largest version 1 report fits");

static void report_number(struct Report *report, size_t width, uint64_t number)
{
    store_be(report->bytes + report->length, width, number);
    report->length += width;
}

static void report_text(struct Report *report, const char *value)
{
    size_t size = strnlen(value, TEXT_LIMIT + 1);
    report_number(report, 4, (uint64_t)size);
    memcpy(report->bytes + report->length, value, size);
    report->length += size;
}

static void report_id(struct Report *report, const struct stat *info)
{
    report_number(report, 8, (uint32_t)info->st_dev);
    report_number(report, 8, info->st_ino);
}

static void report_startup(struct Report *report, const struct Startup *startup,
                           char *const argv[], char *const env[])
{
    report_number(report, 1, 1);
    report_number(report, 4, ARG_COUNT);
    for (size_t i = 0; i < ARG_COUNT; ++i) report_text(report, argv[i]);
    report_number(report, 4, 0);
    report_number(report, 4, ENV_COUNT);
    for (size_t i = 0; i < ENV_COUNT; ++i) report_text(report, env[i]);
    report_number(report, 4, 0);
    report_text(report, startup->cwd);
    report_id(report, &startup->work);
    for (size_t i = 0; i < 3; ++i) report_number(report, 8, startup->lineage[i]);
    report_number(report, 8, 0); /* Observed empty signal mask. */
    report_number(report, 8, 0); /* Observed default control disposition. */
    report_number(report, 4, 3);
    for (size_t i = 0; i < 3; ++i) {
        report_number(report, 8, (uint64_t)i);
        report_number(report, 8, i == 0 ? 1 : 2);
        report_number(report, 8, 0); /* Observed descriptor flags. */
        report_number(report, 8, i == 0 ? 0 : 1);
        report_id(report, &startup->fds[i]);
    }
    report_number(report, 8, 0); /* Observed immediate EOF on null stdin. */
}

static bool write_all(int fd, const uint8_t *bytes, size_t length)
{
    unsigned int interrupts = 0;
    while (length != 0) {
        ssize_t count = write(fd, bytes, length);
        if (count < 0 && errno == EINTR && interrupts < IO_INTERRUPTS) {
            ++interrupts;
            continue;
        }
        if (count <= 0 || (size_t)count > length) return false;
        bytes += (size_t)count;
        length -= (size_t)count;
    }
    return true;
}

static bool payload_chunk(int fd, size_t offset, size_t length, const uint8_t *lineage)
{
    uint8_t bytes[CHUNK];
    uint8_t mask = fd == STDOUT_FILENO ? 0x35 : 0xca;
    for (size_t i = 0; i < length; ++i) {
        size_t position = offset + i;
        bytes[i] = lineage != NULL && position < LINEAGE_SIZE
                       ? lineage[position] : (uint8_t)((position & 0xffu) ^ mask);
    }
    return write_all(fd, bytes, length);
}

static bool bulk_payload(enum Case which, const uint8_t lineage[LINEAGE_SIZE])
{
    int first = which == ERR_CAP || which == ERR_OVER ? STDERR_FILENO : STDOUT_FILENO;
    for (size_t offset = 0; offset < STREAM_CAP; offset += CHUNK) {
        if (!payload_chunk(first, offset, CHUNK, lineage) ||
            (which == FLOOD && !payload_chunk(STDERR_FILENO, offset, CHUNK, NULL))) {
            return false;
        }
    }
    return (which != OUT_OVER && which != ERR_OVER) ||
           payload_chunk(first, STREAM_CAP, 1, NULL);
}

static bool gate_binding(int fd, const struct stat *expected)
{
    struct stat held, named;
    int status = fcntl(fd, F_GETFL);
    /* The keeper's intended write can change the FIFO's timestamps. */
    return status >= 0 && (status & (O_ACCMODE | O_NONBLOCK)) == O_NONBLOCK &&
           fcntl(fd, F_GETFD) == FD_CLOEXEC && fstat(fd, &held) == 0 &&
           same_node(expected, &held) &&
           empty_acl(acl_get_fd_np(fd, ACL_TYPE_EXTENDED)) &&
           private_node(GATE_LEAF, S_IFIFO | 0600, &named) &&
           same_node(expected, &named);
}

/* EAGAIN on the checked FIFO means no queued bytes and a live writer.
   Exclusive keeper ownership is established by the driver. */
static bool gate_empty(int fd)
{
    uint8_t byte;
    for (int attempt = 0; attempt <= IO_INTERRUPTS; ++attempt) {
        ssize_t count = read(fd, &byte, 1);
        if (count >= 0 || errno != EINTR) return count == -1 && errno == EAGAIN;
    }
    return false;
}

static bool gate_release(int fd, bool release)
{
    struct pollfd event = {.fd = fd, .events = POLLIN};
    for (int attempt = 0; attempt < GATE_POLLS; ++attempt) {
        event.revents = 0;
        int result = poll(&event, 1, GATE_POLL_MS);
        if (result == 0 || (result < 0 && errno == EINTR)) continue;
        if (result != 1 || event.revents != POLLIN || !release) return false;
        uint8_t bytes[2]; /* Detect a surplus byte in the same release. */
        ssize_t count = read(fd, bytes, sizeof(bytes));
        if (count < 0 && errno == EINTR) continue;
        return count == 1 && bytes[0] == 0x01 && gate_empty(fd);
    }
    return false;
}

static bool paired_payload(enum Case which, const struct Startup *startup,
                           const uint8_t lineage[LINEAGE_SIZE])
{
    struct stat gate;
    if (!private_node(GATE_LEAF, S_IFIFO | 0600, &gate) ||
        gate.st_nlink != 1 || gate.st_dev != startup->work.st_dev) {
        return false;
    }
    int fd = open(GATE_LEAF, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return false;
    bool release = which == OUT_FIRST || which == ERR_FIRST;
    int first = which == ERR_FIRST ? STDERR_FILENO : STDOUT_FILENO;
    int peer = first == STDOUT_FILENO ? STDERR_FILENO : STDOUT_FILENO;
    bool ready = gate_binding(fd, &gate) && gate_empty(fd) &&
                 payload_chunk(first, 0, release ? FIRST_SIZE : LINEAGE_SIZE, lineage) &&
                 close(first) == 0;
    bool received = ready && gate_release(fd, release) && gate_binding(fd, &gate);
    int closed = close(fd); /* Never retry: an interrupted close can consume the fd. */
    return received && closed == 0 &&
           payload_chunk(peer, 0, CHUNK, NULL) &&
           payload_chunk(peer, CHUNK, PEER_SIZE - CHUNK, NULL);
}

int main(int argc, char *argv[])
{
    extern char **environ;
    enum Case which = select_case(argc, argv);
    struct Startup startup;
    if (which == INVALID || !start_alarm() || !startup_audit(&startup, argv[0], environ)) {
        _exit(REFUSED);
    }
    if (which == INSPECT || which == SEVEN || which == NINETEEN || which == SIGNAL) {
        struct Report report = {.length = 0};
        report_startup(&report, &startup, argv, environ);
        static const uint8_t error_bytes[] = {'E', 'R', 'R', '!'};
        if (!write_all(STDOUT_FILENO, report.bytes, report.length) ||
            !write_all(STDERR_FILENO, error_bytes, sizeof(error_bytes))) {
            _exit(REFUSED);
        }
        if (which == SIGNAL) {
            (void)raise(SIGTERM); /* Only this process, after both writes. */
            _exit(REFUSED);
        }
        _exit(which == SEVEN ? 7 : which == NINETEEN ? 19 : 0);
    }

    uint8_t lineage[LINEAGE_SIZE];
    for (size_t i = 0; i < 3; ++i) store_be(lineage + 8 * i, 8, startup.lineage[i]);
    bool paired = which == OUT_FIRST || which == ERR_FIRST || which == HOLD || which == CANCEL;
    bool complete = paired ? paired_payload(which, &startup, lineage) : bulk_payload(which, lineage);
    _exit(complete ? 0 : REFUSED);
}
