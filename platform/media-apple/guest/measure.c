/*
 * Fixed, unprivileged guest probe. Successful output is NMM1 followed by
 * five unsigned 64-bit big-endian words: memory bytes, CPU quota, CPU
 * period, soft NPROC and hard NPROC. Every other invariant is checked
 * against this process before any bytes are emitted.
 */
#define _POSIX_C_SOURCE 200809L
#define _DEFAULT_SOURCE
#if defined(__APPLE__)
#define _DARWIN_C_SOURCE
#endif
#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <unistd.h>

static const char sentinel[] = "noko-media-apple-1\n";

static bool read_exact_file(const char *name, char *buf, size_t capacity, size_t *length)
{
    int fd = open(name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0)
        return false;
    struct stat st;
    size_t used = 0;
    bool ok = fstat(fd, &st) == 0 && S_ISREG(st.st_mode);
    while (ok && used < capacity) {
        ssize_t n = read(fd, buf + used, capacity - used);
        if (n < 0 && errno == EINTR)
            continue;
        if (n <= 0) {
            ok = n == 0;
            break;
        }
        used += (size_t)n;
    }
    if (close(fd) != 0 || !ok || used == capacity)
        return false;
    buf[used] = 0;
    *length = used;
    return true;
}

static bool text_file(const char *name, char *buf, size_t capacity)
{
    size_t length;
    return read_exact_file(name, buf, capacity, &length) && length > 0 &&
           buf[length - 1] == '\n' && memchr(buf, 0, length) == NULL;
}

static bool number(const char **p, uint64_t max, uint64_t *out)
{
    const char *at = *p;
    uint64_t n = 0;
    if (*at < '0' || *at > '9')
        return false;
    if (*at == '0' && at[1] >= '0' && at[1] <= '9')
        return false;
    while (*at >= '0' && *at <= '9') {
        unsigned digit = (unsigned)(*at - '0');
        if (digit > max || n > (max - digit) / 10)
            return false;
        n = n * 10 + digit;
        ++at;
    }
    *p = at;
    *out = n;
    return true;
}

static bool path_segment(const char *s, size_t length)
{
    if (length == 0 || (length == 1 && s[0] == '.') ||
        (length == 2 && s[0] == '.' && s[1] == '.'))
        return false;
    for (size_t i = 0; i < length; ++i) {
        char c = s[i];
        if (!(('a' <= c && c <= 'z') || ('A' <= c && c <= 'Z') ||
              ('0' <= c && c <= '9') || c == '_' || c == '-' || c == '.'))
            return false;
    }
    return true;
}

static bool cgroup_path(char *row)
{
    if (strncmp(row, "0::/", 4) != 0)
        return false;
    char *newline = strchr(row, '\n');
    if (newline == NULL || newline[1] != 0)
        return false;
    *newline = 0;
    if (row[4] == 0)
        return true;
    for (const char *part = row + 4; ; ) {
        const char *slash = strchr(part, '/');
        if (!path_segment(part, slash ? (size_t)(slash - part) : strlen(part)))
            return false;
        if (slash == NULL)
            return true;
        part = slash + 1;
    }
}

static bool limits(const char *memory, const char *cpu, uint64_t out[5])
{
    uint64_t bytes, quota, period;
    if (!number(&memory, UINT64_C(8192) << 20, &bytes) || bytes == 0 || strcmp(memory, "\n") ||
        !number(&cpu, UINT64_C(8000000), &quota) || quota == 0 || *cpu++ != ' ' ||
        !number(&cpu, UINT64_C(1000000), &period) || period == 0 || strcmp(cpu, "\n"))
        return false;
    out[0] = bytes;
    out[1] = quota;
    out[2] = period;
    return true;
}

static bool no_capabilities(char *status)
{
    const char *keys[] = {"CapInh:", "CapPrm:", "CapEff:", "CapBnd:", "CapAmb:"};
    unsigned found = 0;
    char *next;
    for (char *line = strtok_r(status, "\n", &next); line; line = strtok_r(NULL, "\n", &next)) {
        for (unsigned i = 0; i < 5; ++i) {
            size_t key = strlen(keys[i]);
            if (strncmp(line, keys[i], key) != 0)
                continue;
            const char *value = line + key;
            while (*value == '\t' || *value == ' ')
                ++value;
            if ((found & (1u << i)) || strcmp(value, "0000000000000000"))
                return false;
            found |= 1u << i;
        }
    }
    return found == 31;
}

static bool has_option(const char *list, const char *option)
{
    size_t size = strlen(option);
    for (const char *at = list; ; ) {
        size_t len = strcspn(at, ",");
        if (len == size && memcmp(at, option, len) == 0)
            return true;
        if (at[len] == 0)
            return false;
        at += len + 1;
    }
}

static bool readonly(const char *options)
{
    return has_option(options, "ro") && !has_option(options, "rw");
}

static bool safe_mounts(char *mountinfo)
{
    unsigned root = 0, input = 0, cgroup = 0;
    char *next;
    for (char *row = strtok_r(mountinfo, "\n", &next); row; row = strtok_r(NULL, "\n", &next)) {
        char *tail;
        char *fields[6];
        fields[0] = strtok_r(row, " ", &tail);
        for (unsigned i = 1; i < 6; ++i)
            fields[i] = strtok_r(NULL, " ", &tail);
        if (fields[5] == NULL)
            return false;
        const char *mountpoint = fields[4], *options = fields[5];
        char *separator;
        do {
            separator = strtok_r(NULL, " ", &tail);
        } while (separator && strcmp(separator, "-"));
        const char *type = strtok_r(NULL, " ", &tail);
        const char *source = strtok_r(NULL, " ", &tail);
        const char *super = strtok_r(NULL, " ", &tail);
        if (!separator || !type || !source || !super || strtok_r(NULL, " ", &tail))
            return false;
        if (!strcmp(mountpoint, "/")) {
            if (++root != 1 || strcmp(fields[3], "/") || strcmp(type, "ext4") ||
                !readonly(options) || !readonly(super))
                return false;
        } else if (!strcmp(mountpoint, "/input/media")) {
            if (++input != 1 || strcmp(fields[3], "/") || strcmp(type, "virtiofs") ||
                !readonly(options) || !has_option(options, "nosuid") ||
                !has_option(options, "nodev") || !has_option(options, "noexec"))
                return false;
        } else if (!strcmp(mountpoint, "/sys/fs/cgroup")) {
            if (++cgroup != 1 || strcmp(type, "cgroup2"))
                return false;
        } else if (strncmp(mountpoint, "/input/", 7) == 0 || !strcmp(mountpoint, "/input")) {
            return false;
        }
    }
    return root == 1 && input == 1 && cgroup == 1;
}

static bool loopback_only(void)
{
    struct if_nameindex *names = if_nameindex();
    if (!names)
        return false;
    struct ifaddrs *addresses = NULL;
    bool ok = getifaddrs(&addresses) == 0;
    for (struct if_nameindex *entry = names; ok && (entry->if_index || entry->if_name); ++entry) {
        if (!entry->if_name || strcmp(entry->if_name, "lo")) {
            ok = false;
            break;
        }
        bool loopback = false;
        for (struct ifaddrs *addr = addresses; addr; addr = addr->ifa_next) {
            if (addr->ifa_name && strcmp(addr->ifa_name, entry->if_name) == 0)
                loopback |= (addr->ifa_flags & IFF_LOOPBACK) != 0;
        }
        ok = loopback;
    }
    if (addresses)
        freeifaddrs(addresses);
    if_freenameindex(names);
    return ok;
}

static bool guest_limits(uint64_t out[5])
{
    char cgroup[1024], path[1152], memory[32], cpu[48];
    if (!text_file("/proc/self/cgroup", cgroup, sizeof cgroup) || !cgroup_path(cgroup))
        return false;
    int n = snprintf(path, sizeof path, "/sys/fs/cgroup%s/memory.max", cgroup + 3);
    if (n < 0 || (size_t)n >= sizeof path || !text_file(path, memory, sizeof memory))
        return false;
    n = snprintf(path, sizeof path, "/sys/fs/cgroup%s/cpu.max", cgroup + 3);
    if (n < 0 || (size_t)n >= sizeof path || !text_file(path, cpu, sizeof cpu))
        return false;
    struct rlimit nproc;
    if (!limits(memory, cpu, out) || getrlimit(RLIMIT_NPROC, &nproc) != 0 ||
        nproc.rlim_cur < 16 || nproc.rlim_cur > 256 || nproc.rlim_max < 16 || nproc.rlim_max > 256)
        return false;
    out[3] = nproc.rlim_cur;
    out[4] = nproc.rlim_max;
    return true;
}

static bool measure(uint64_t out[5])
{
    char status[16384], mountinfo[65536], bytes[sizeof sentinel];
    size_t length;
    return getuid() == 65534 && geteuid() == 65534 && getgid() == 65534 &&
           getegid() == 65534 && getgroups(0, NULL) == 0 && loopback_only() &&
           text_file("/proc/self/status", status, sizeof status) && no_capabilities(status) &&
           text_file("/proc/self/mountinfo", mountinfo, sizeof mountinfo) && safe_mounts(mountinfo) &&
           read_exact_file("/input/media/input", bytes, sizeof bytes, &length) &&
           length == sizeof sentinel - 1 && !memcmp(bytes, sentinel, length) &&
           guest_limits(out);
}

int main(void)
{
    uint64_t values[5];
    if (!measure(values))
        return 1;
    unsigned char report[44] = {'N', 'M', 'M', '1'};
    for (unsigned i = 0; i < 5; ++i)
        for (unsigned j = 0; j < 8; ++j)
            report[4 + 8 * i + j] = (unsigned char)(values[i] >> (56 - 8 * j));
    size_t sent = 0;
    while (sent < sizeof report) {
        ssize_t n = write(STDOUT_FILENO, report + sent, sizeof report - sent);
        if (n < 0 && errno == EINTR)
            continue;
        if (n <= 0)
            return 1;
        sent += (size_t)n;
    }
    return 0;
}
