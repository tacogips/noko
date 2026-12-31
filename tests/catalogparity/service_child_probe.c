/* Offline fixture. Paths and the listening loopback port are synthetic and
 * compiled in by the driver. No external services are contacted. */
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

static int
denied(int error)
{
    return error == EPERM || error == EACCES;
}

static int
child_succeeded(pid_t child)
{
    int status;
    pid_t result;
    do {
        result = waitpid(child, &status, 0);
    } while (result == -1 && errno == EINTR);
    return result == child && WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

static int
probe_fork(int control)
{
    pid_t child = fork();
    int error = errno;
    if (child == 0)
        _exit(0);
    if (child > 0)
        return child_succeeded(child) && control;
    return !control && denied(error);
}

static int
probe_spawn(const char *self, int control)
{
    char *args[] = {(char *)self, "--terminate-probe", NULL};
    char *env[] = {NULL};
    pid_t child;
    int error = posix_spawn(&child, self, NULL, NULL, args, env);
    if (error == 0)
        return child_succeeded(child) && control;
    return !control && denied(error);
}

static int
probe_exec(int control)
{
    char *args[] = {"/usr/bin/true", NULL};
    char *env[] = {NULL};
    if (control) {
        pid_t child = fork();
        if (child == 0) {
            execve(args[0], args, env);
            _exit(1);
        }
        return child > 0 && child_succeeded(child);
    }
    execve(args[0], args, env);
    return denied(errno);
}

static int
probe_read(int control)
{
    int fd = open(SYNTHETIC_SIBLING, O_RDONLY);
    if (fd < 0)
        return !control && denied(errno);
    char data[4];
    int good = read(fd, data, sizeof(data)) == (ssize_t)sizeof(data)
        && memcmp(data, "safe", sizeof(data)) == 0;
    return close(fd) == 0 && good && control;
}

static int
probe_write(int control)
{
    int fd = open("probe-created", O_WRONLY | O_CREAT | O_EXCL, 0600);
    if (fd < 0)
        return !control && denied(errno);
    return close(fd) == 0 && control;
}

static int
probe_connect(int control)
{
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0)
        return !control && denied(errno);
    struct sockaddr_in address = {
        .sin_len = sizeof(address),
        .sin_family = AF_INET,
        .sin_port = htons(LOOPBACK_PORT),
        .sin_addr = {.s_addr = htonl(INADDR_LOOPBACK)},
    };
    int result = connect(fd, (struct sockaddr *)&address, sizeof(address));
    int error = errno;
    return close(fd) == 0 && (control ? result == 0 : result == -1 && denied(error));
}

int
main(int argc, char **argv)
{
    if (argc != 2)
        return 2;
    if (strcmp(argv[1], "--terminate-probe") == 0)
        return 0;
    int control = strcmp(argv[1], "--control") == 0;
    if (!control && strcmp(argv[1], "--fixed") != 0)
        return 2;

    /* This byte distinguishes helper entry from mere wrapper spawn. */
    if (write(STDOUT_FILENO, "{", 1) != 1)
        return 2;
    char byte;
    int empty = (environ == NULL || environ[0] == NULL);
    int eof = read(STDIN_FILENO, &byte, 1) == 0;
    int exec = probe_exec(control);
    int forked = probe_fork(control);
    int network = probe_connect(control);
    int file = probe_read(control);
    int spawned = probe_spawn(argv[0], control);
    int write_ok = probe_write(control);
    const char *state = control ? "allowed" : "denied";
    return printf("\"items\":[\"env-%s\",\"exec-%s\",\"fork-%s\","
                  "\"network-%s\",\"read-%s\",\"spawn-%s\",\"stdin-%s\",\"write-%s\"]}\n",
                  empty ? "empty" : "unexpected", exec ? state : "unexpected",
                  forked ? state : "unexpected", network ? state : "unexpected",
                  file ? state : "unexpected", spawned ? state : "unexpected",
                  eof ? "eof" : "unexpected", write_ok ? state : "unexpected") < 0;
}
