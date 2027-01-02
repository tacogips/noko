/* The native read handler for shared/command/list. Its only source of
 * operation names is this package. The CLI provides the confinement. */
#include <errno.h>
#include <stddef.h>
#include <string.h>
#include <unistd.h>

int
main(int argc, char **argv)
{
    if (argc != 2 || strcmp(argv[1], "--fixed") != 0)
        return 2;

    static const char result[] = "{\"items\":[\"list\"]}\n";
    size_t offset = 0;
    while (offset < sizeof(result) - 1) {
        ssize_t count = write(STDOUT_FILENO, result + offset,
                              sizeof(result) - 1 - offset);
        if (count < 0 && errno == EINTR)
            continue;
        if (count <= 0)
            return 1;
        offset += (size_t)count;
    }
    return 0;
}
