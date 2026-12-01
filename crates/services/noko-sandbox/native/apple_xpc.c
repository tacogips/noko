/* Private XPC bridge. stdin/stdout carry bounded control frames only; the
 * guest descriptors are opened separately and transferred directly to XPC. */
#include <dispatch/dispatch.h>
#include <xpc/xpc.h>
#include <fcntl.h>
#include <errno.h>
#include <sys/socket.h>
#include <inttypes.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define FRAME_MAX 32
#define ARG_MAX_LENGTH 4096
static xpc_connection_t service;
static xpc_connection_t runtime;
/* The callback publishes the exit code before the terminal state. Commands
 * retain one ordered response each, even while the XPC wait is pending. */
static atomic_int wait_state; /* 0 = not requested, 1 = pending, 2 = exit, 3 = error */
static atomic_int_fast64_t wait_code;

static void reply(const char *s) {
    size_t len = strlen(s);
    while (len) {
        ssize_t n = write(STDOUT_FILENO, s, len);
        if (n <= 0) _exit(1);
        s += n;
        len -= (size_t)n;
    }
}

static bool success(xpc_object_t r) {
    return r && xpc_get_type(r) == XPC_TYPE_DICTIONARY &&
        !xpc_dictionary_get_value(r, "com.apple.container.xpc.error");
}

static xpc_object_t message(const char *route, const char *id) {
    xpc_object_t m = xpc_dictionary_create(NULL, NULL, 0);
    if (!m) return NULL;
    xpc_dictionary_set_string(m, "com.apple.container.xpc.route", route);
    if (id) xpc_dictionary_set_string(m, "id", id);
    return m;
}

static bool invoke(const char *route, const char *id) {
    xpc_object_t m = message(route, id);
    if (!m || !runtime) { if (m) xpc_release(m); return false; }
    if (!strcmp(route, "com.apple.container.runtime/kill"))
        xpc_dictionary_set_string(m, "signal", "SIGKILL");
    if (!strcmp(route, "com.apple.container.runtime/stop")) {
        static const char options[] = "{\"signal\":\"SIGKILL\",\"timeoutInSeconds\":0}";
        xpc_dictionary_set_data(m, "stopOptions", options, sizeof(options) - 1);
    }
    xpc_object_t r = xpc_connection_send_message_with_reply_sync(runtime, m);
    bool ok = success(r);
    if (r) xpc_release(r);
    xpc_release(m);
    return ok;
}

static bool bootstrap(const char *name, const char *in_path, const char *out_path, const char *err_path, int *fds, bool *sent) {
    if (service || runtime) return false;
    service = xpc_connection_create_mach_service(name, NULL, 0);
    if (!service) return false;
    xpc_connection_set_event_handler(service, ^(xpc_object_t event) { (void)event; });
    xpc_connection_resume(service);
    xpc_object_t m = message("com.apple.container.runtime/createEndpoint", NULL);
    if (!m) return false;
    xpc_object_t r = xpc_connection_send_message_with_reply_sync(service, m);
    xpc_release(m);
    if (!success(r)) { if (r) xpc_release(r); return false; }
    xpc_object_t endpoint = xpc_dictionary_get_value(r, "runtimeServiceEndpoint");
    if (endpoint && xpc_get_type(endpoint) == XPC_TYPE_ENDPOINT)
        runtime = xpc_connection_create_from_endpoint(endpoint);
    xpc_release(r);
    if (!runtime) return false;
    xpc_connection_set_event_handler(runtime, ^(xpc_object_t event) { (void)event; });
    xpc_connection_resume(runtime);

    int input = fds ? fds[0] : open(in_path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (input < 0) return false;
    int output = fds ? fds[1] : open(out_path, O_WRONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (output < 0) { if (!fds) close(input); return false; }
    int error = fds ? fds[2] : open(err_path, O_WRONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (error < 0) { if (!fds) { close(input); close(output); } return false; }
    if (!fds) {
        int descriptors[] = {input, output, error};
        for (int i = 0; i < 3; ++i) {
            int flags = fcntl(descriptors[i], F_GETFL);
            if (flags < 0 || fcntl(descriptors[i], F_SETFL, flags & ~O_NONBLOCK) < 0) {
                close(input); close(output); close(error); return false;
            }
        }
    }
    m = message("com.apple.container.runtime/bootstrap", NULL);
    if (!m) { if (!fds) { close(input); close(output); close(error); } return false; }
    xpc_dictionary_set_data(m, "dynamicEnv", "{}", 2);
    xpc_dictionary_set_data(m, "networkBootstrapInfos", "[]", 2);
    xpc_dictionary_set_fd(m, "stdin", input);
    xpc_dictionary_set_fd(m, "stdout", output);
    xpc_dictionary_set_fd(m, "stderr", error);
    close(input);
    close(output);
    close(error);
    if (fds) fds[0] = fds[1] = fds[2] = -1;
    *sent = true;
    r = xpc_connection_send_message_with_reply_sync(runtime, m);
    xpc_release(m);
    bool ok = success(r);
    if (r) xpc_release(r);
    return ok;
}

static void wait_for_exit(const char *id) {
    if (!runtime) { reply("error\n"); return; }
    int state = atomic_load(&wait_state);
    if (state == 0) {
        xpc_object_t m = message("com.apple.container.runtime/wait", id);
        if (!m) { reply("error\n"); return; }
        atomic_store(&wait_state, 1);
        xpc_connection_send_message_with_reply(runtime, m,
            dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^(xpc_object_t r) {
                xpc_object_t code = success(r) ? xpc_dictionary_get_value(r, "exitCode") : NULL;
                if (code && xpc_get_type(code) == XPC_TYPE_INT64) {
                    atomic_store(&wait_code, xpc_int64_get_value(code));
                    atomic_store(&wait_state, 2);
                } else atomic_store(&wait_state, 3);
            });
        xpc_release(m);
        state = atomic_load(&wait_state);
    }
    if (state == 1) reply("pending\n");
    else if (state == 2) {
        char result[FRAME_MAX];
        int n = snprintf(result, sizeof(result), "exit %" PRId64 "\n", (int64_t)atomic_load(&wait_code));
        if (n > 0 && (size_t)n < sizeof(result)) reply(result);
        else reply("error\n");
    } else reply("error\n");
}

static bool receive_fds(int *fds) {
    char byte;
    struct iovec iov = { .iov_base = &byte, .iov_len = 1 };
    union { struct cmsghdr align; char bytes[CMSG_SPACE(sizeof(int) * 3)]; } control;
    struct msghdr msg = {0};
    msg.msg_iov = &iov; msg.msg_iovlen = 1;
    msg.msg_control = control.bytes; msg.msg_controllen = sizeof(control.bytes);
    ssize_t received;
    do { received = recvmsg(STDIN_FILENO, &msg, 0); } while (received < 0 && errno == EINTR);
    bool valid = received == 1 && byte == 'F' && !(msg.msg_flags & MSG_CTRUNC);
    int count = 0;
    for (struct cmsghdr *c = CMSG_FIRSTHDR(&msg); c; c = CMSG_NXTHDR(&msg, c)) {
        if (c->cmsg_level != SOL_SOCKET || c->cmsg_type != SCM_RIGHTS || c->cmsg_len < CMSG_LEN(0)) { valid = false; continue; }
        size_t n = (c->cmsg_len - CMSG_LEN(0)) / sizeof(int);
        int *received_fds = (int *)CMSG_DATA(c);
        for (size_t i = 0; i < n; ++i) {
            int fd = received_fds[i];
            if (count < 3) fds[count++] = fd; else { close(fd); valid = false; }
        }
    }
    if (count != 3) valid = false;
    for (int i = 0; i < count; ++i) {
        if (fcntl(fds[i], F_SETFD, FD_CLOEXEC) < 0) valid = false;
    }
    if (!valid) { for (int i = 0; i < count; ++i) { close(fds[i]); fds[i] = -1; } }
    return valid;
}

int main(int argc, char **argv) {
    if (argc != 3 && argc != 6) return 2;
    for (int i = 1; i < argc; ++i)
        if (!argv[i][0] || strlen(argv[i]) > ARG_MAX_LENGTH) return 2;
    int fds[3] = {-1, -1, -1};
    if (argc == 3 && !receive_fds(fds)) return 2;
    char frame[FRAME_MAX];
    while (fgets(frame, sizeof(frame), stdin)) {
        size_t n = strlen(frame);
        if (!n || frame[n - 1] != '\n') { reply("error\n"); break; }
        bool ok;
        if (!strcmp(frame, "bootstrap\n")) {
            /* A previous attempt may own a guest even if its reply failed.
             * Never report definite absence while either connection exists. */
            if (service || runtime) { reply("error\n"); continue; }
            bool sent = false;
            ok = bootstrap(argv[1], argc == 6 ? argv[3] : NULL, argc == 6 ? argv[4] : NULL, argc == 6 ? argv[5] : NULL, argc == 3 ? fds : NULL, &sent);
            for (int i = 0; i < 3; ++i) { if (fds[i] >= 0) close(fds[i]); fds[i] = -1; }
            if (!ok && !sent) { reply("not-started\n"); continue; }
        }
        else if (!strcmp(frame, "start\n")) ok = invoke("com.apple.container.runtime/start", argv[2]);
        else if (!strcmp(frame, "kill\n")) ok = invoke("com.apple.container.runtime/kill", argv[2]);
        else if (!strcmp(frame, "stop\n")) ok = invoke("com.apple.container.runtime/stop", NULL);
        else if (!strcmp(frame, "shutdown\n")) ok = invoke("com.apple.container.runtime/shutdown", NULL);
        else if (!strcmp(frame, "wait\n")) { wait_for_exit(argv[2]); continue; }
        else ok = false;
        reply(ok ? "ok\n" : "error\n");
    }
    for (int i = 0; i < 3; ++i) if (fds[i] >= 0) close(fds[i]);
    if (runtime) { xpc_connection_cancel(runtime); xpc_release(runtime); }
    if (service) { xpc_connection_cancel(service); xpc_release(service); }
    return 0;
}
