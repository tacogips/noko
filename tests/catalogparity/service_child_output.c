#include <signal.h>
#include <string.h>
#include <unistd.h>

int
main(int argc, char **argv)
{
    if (argc != 2 || strcmp(argv[1], "--fixed") != 0)
        return 2;
#if CASE == 1
    static const char result[] = "{\"items\":[\"ok\"],\"items\":[]}\n";
    return write(1, result, sizeof(result) - 1) == (ssize_t)(sizeof(result) - 1) ? 0 : 1;
#elif CASE == 2
    static const char result[] = "{\"items\":[\"ok\"]}\n";
    char block[4096];
    memset(block, 'x', sizeof(block));
    if (write(1, result, sizeof(result) - 1) != (ssize_t)(sizeof(result) - 1))
        return 1;
    for (int i = 0; i < 17; ++i)
        if (write(2, block, sizeof(block)) != (ssize_t)sizeof(block))
            return 1;
    return 0;
#elif CASE == 3
    static const char result[] = "{\"items\":[\"ok\"]}\n";
    if (write(1, result, sizeof(result) - 1) != (ssize_t)(sizeof(result) - 1))
        return 1;
    __builtin_trap();
#elif CASE == 4
    if (write(1, "{", 1) != 1)
        return 1;
    for (;;)
        pause();
#else
#error Unknown service-child output fixture
#endif
}
