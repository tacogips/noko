/* Synthetic Apple Container CLI for native parity scenarios only.
 * It does not execute the guest program or provide isolation. */
#include <stdio.h>
#include <string.h>

int main(int argc, char **argv) {
    if (argc == 2 && strcmp(argv[1], "--version") == 0) {
        puts("container CLI version 9.9.9 (build: release, commit: fixture)");
        return 0;
    }
    if (argc >= 2 && strcmp(argv[1], "list") == 0) return 0;
    if (argc >= 3 && strcmp(argv[1], "image") == 0 && strcmp(argv[2], "inspect") == 0) {
        puts("[{\"configuration\":{\"descriptor\":{\"digest\":\"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}}}]");
        return 0;
    }
    if (argc >= 3 && strcmp(argv[1], "inspect") == 0) {
        /* The product generates the name from a UUID; accept only that shape
         * to avoid printing arbitrary fixture input into JSON. */
        const char *p = argv[2];
        if (strncmp(p, "noko-", 5) != 0) return 1;
        for (p += 5; *p; ++p)
            if (!((*p >= '0' && *p <= '9') || (*p >= 'a' && *p <= 'f') || *p == '-')) return 1;
        printf("[{\"id\":\"%s\"}]\n", argv[2]);
        return 0;
    }
    if (argc >= 2 && strcmp(argv[1], "run") == 0) {
        /* Emit only the two literal outputs declared by these scenarios. */
        if (argc > 2 && strcmp(argv[argc - 1], "first") == 0) puts("first");
        else if (argc > 2 && strcmp(argv[argc - 1], "second") == 0) puts("second");
        else return 1;
        return 0;
    }
    if (argc >= 2 && (strcmp(argv[1], "delete") == 0 || strcmp(argv[1], "stop") == 0)) return 0;
    return 1;
}
