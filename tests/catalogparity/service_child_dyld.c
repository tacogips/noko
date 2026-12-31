/* A separate native fixture for the dyld root-descriptor boundary. Both
 * executions take --fixed. Only the harness knows which run is confined. */
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/attr.h>
#include <unistd.h>

/* Bind the legacy entry point explicitly. The default declaration in the
 * SDK redirects it to a link error for the 64-bit inode API. */
extern int legacy_getdirentries(int, char *, int, long *) __asm("_getdirentries");
extern ssize_t __getdirentries64(int, char *, size_t, off_t *);
extern char **environ;

enum outcome { INVALID, CLOSE_FAILED, UNSUPPORTED, ALLOWED, DENIED };
enum enumeration { LEGACY, WIDE, ATTR, BULK };

static int
permission_denied(int error)
{
    return error == EPERM || error == EACCES;
}

static int
open_data(const char *path, int directory)
{
    int fd;
    do {
        fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | (directory ? O_DIRECTORY : 0));
    } while (fd < 0 && errno == EINTR);
    return fd;
}

static enum outcome
check_open(const char *path, int directory)
{
    int fd = open_data(path, directory);
    if (fd < 0)
        return permission_denied(errno) ? DENIED : INVALID;
    return close(fd) == 0 ? ALLOWED : CLOSE_FAILED;
}

static enum outcome
check_enumeration(enum enumeration method)
{
    int fd = open_data("/", 1);
    if (fd < 0)
        return INVALID;
    _Alignas(uint64_t) char buffer[8192];
    long legacy_offset = 0;
    off_t wide_offset = 0;
    struct attrlist attrs = {.bitmapcount = ATTR_BIT_MAP_COUNT,
                            .commonattr = ATTR_CMN_NAME | ATTR_CMN_RETURNED_ATTRS};
    unsigned int count = 0, base = 0, state = 0;
    ssize_t result;
    do {
        switch (method) {
        case LEGACY:
            result = legacy_getdirentries(fd, buffer, (int)sizeof(buffer), &legacy_offset);
            break;
        case WIDE:
            result = __getdirentries64(fd, buffer, sizeof(buffer), &wide_offset);
            break;
        case ATTR:
            attrs.commonattr = ATTR_CMN_NAME;
            count = 8;
            result = getdirentriesattr(fd, &attrs, buffer, sizeof(buffer),
                                       &count, &base, &state, 0);
            if (result >= 0)
                result = count > 0 ? 1 : 0;
            break;
        case BULK:
            result = getattrlistbulk(fd, &attrs, buffer, sizeof(buffer), 0);
            break;
        default:
            result = 0;
            break;
        }
    } while (result == -1 && errno == EINTR);
    int error = errno;
    if (close(fd) != 0)
        return CLOSE_FAILED;
    /* On the reviewed APFS volume this legacy call is unsupported. A
       sandbox denial must still be EPERM or EACCES, never ENOTSUP. */
    if (method == ATTR && result == -1 && error == ENOTSUP)
        return UNSUPPORTED;
    if (result > 0)
        return ALLOWED;
    return result == -1 && permission_denied(error) ? DENIED : INVALID;
}

static enum outcome
check_readdir(void)
{
    int fd = open_data("/", 1);
    if (fd < 0)
        return INVALID;
    DIR *dir = fdopendir(fd);
    if (dir == NULL) {
        // Darwin can begin iteration inside fdopendir. The independent
        // open_data above must have succeeded. EOF is never a denial.
        int error = errno;
        if (close(fd) != 0)
            return CLOSE_FAILED;
        return permission_denied(error) ? DENIED : INVALID;
    }
    struct dirent *entry;
    do {
        errno = 0;
        entry = readdir(dir);
    } while (entry == NULL && errno == EINTR);
    int found = entry != NULL;
    int error = errno;
    if (closedir(dir) != 0)
        return CLOSE_FAILED;
    if (found)
        return ALLOWED;
    return permission_denied(error) ? DENIED : INVALID;
}

static const char *
label(enum outcome outcome)
{
    switch (outcome) {
    case UNSUPPORTED: return "unsupported";
    case ALLOWED: return "allowed";
    case DENIED: return "denied";
    case CLOSE_FAILED: return "close-failed";
    default: return "invalid";
    }
}

int
main(int argc, char **argv)
{
    if (argc != 2 || strcmp(argv[1], "--fixed") != 0)
        return 2;
    ssize_t count;
    do {
        count = write(STDOUT_FILENO, "{", 1);
    } while (count < 0 && errno == EINTR);
    if (count != 1)
        return 2;
    char byte;
    do {
        count = read(STDIN_FILENO, &byte, 1);
    } while (count < 0 && errno == EINTR);
    if ((environ != NULL && environ[0] != NULL) || count != 0)
        return 2;

    enum outcome root = check_open("/", 1);
    enum outcome directory = check_open(SYNTHETIC_DIRECTORY, 1);
    enum outcome bulk = check_enumeration(BULK);
    enum outcome legacy = check_enumeration(LEGACY);
    enum outcome wide = check_enumeration(WIDE);
    enum outcome attr = check_enumeration(ATTR);
    enum outcome ordinary = check_readdir();
    enum outcome sibling = check_open(SYNTHETIC_SIBLING, 0);
    if (printf("\"items\":[\"directory-%s\",\"env-empty\",\"getattrlistbulk-%s\","
               "\"getdirentries-%s\",\"getdirentries64-%s\",\"getdirentriesattr-%s\",\"readdir-%s\","
               "\"root-%s\",\"sibling-%s\",\"stdin-eof\"]}\n",
               label(directory), label(bulk), label(legacy), label(wide),
               label(attr), label(ordinary), root == ALLOWED ? "open" : label(root), label(sibling)) < 0 ||
        fflush(stdout) != 0)
        return 2;
    enum outcome checks[] = {directory, bulk, legacy, wide, attr, ordinary, sibling};
    for (size_t i = 0; i < sizeof(checks) / sizeof(checks[0]); i++) {
        if (checks[i] != ALLOWED && checks[i] != DENIED && checks[i] != UNSUPPORTED)
            return 2;
    }
    return root == ALLOWED ? 0 : 2;
}
