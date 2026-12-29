#define main measure_guest_main
#include "measure.c"
#undef main

#include <assert.h>

int main(void)
{
    uint64_t out[5];
    assert(limits("1073741824\n", "200000 100000\n", out));
    assert(out[0] == 1073741824 && out[1] == 200000 && out[2] == 100000);
    assert(!limits("max\n", "200000 100000\n", out));
    assert(!limits("1073741824\n", "max 100000\n", out));
    assert(!limits("1073741824\n", "200000 0\n", out));
    assert(!limits("1073741824\n", "18446744073709551615 100000\n", out));
    assert(!limits("1073741824\n", "200000 100000\nextra", out));

    char ok[] = "0::/workload\n";
    char escaped[] = "0::/workload/../other\n";
    assert(cgroup_path(ok) && !cgroup_path(escaped));

    char caps[] = "CapInh:\t0000000000000000\nCapPrm:\t0000000000000000\n"
                  "CapEff:\t0000000000000000\nCapBnd:\t0000000000000000\nCapAmb:\t0000000000000000\n";
    char mutated[sizeof caps];
    memcpy(mutated, caps, sizeof caps);
    mutated[sizeof caps - 3] = '1';
    assert(no_capabilities(caps) && !no_capabilities(mutated));

    const char rows[] = "1 0 10:1 / / ro - ext4 /dev/vda ro\n"
                        "2 1 0:2 / /input/media ro,nosuid,nodev,noexec - virtiofs share rw\n"
                        "3 1 0:3 / /sys/fs/cgroup ro - cgroup2 cgroup rw\n";
    char mounts[512];
    strcpy(mounts, rows);
    assert(safe_mounts(mounts));
    strcpy(mounts, rows);
    strcpy(mounts + sizeof rows - 1, "4 2 0:9 / /input/media/input rw - tmpfs tmpfs rw\n");
    assert(!safe_mounts(mounts));
    strcpy(mounts, rows);
    mounts[strstr(mounts, "ro,nosuid") - mounts + 1] = 'w';
    assert(!safe_mounts(mounts));
    return 0;
}
