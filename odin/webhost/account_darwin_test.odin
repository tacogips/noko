#+test
#+build darwin
package webhost

import "base:intrinsics"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"
import "../../vendor/odin-graphql/graphql/transport"
import lw "../localweb"

@(private = "file")
account_test_imports :: proc() {
	_ = intrinsics.atomic_load(&stop_requested)
	_ = fmt.bprintf
	_ = os.remove_all
	_ = strings.has_prefix
	_ = transport.listen
	_ = size_of(net.TCP_Socket)
	_ = size_of(posix.stat_t)
	_ = size_of(testing.T)
	_ = size_of(thread.Thread)
	_ = size_of(time.Tick)
	_ = lw.RECORD_BUF
}

// These tests use a coordinator-owned canonical scratch directory and run
// serially because serve owns the process signal handlers.
when #config(WEB_ACCOUNT_HOST_TESTS, false) {
	@(private = "file")
	ACCOUNT_TEST_ROOT :: #config(WEB_ACCOUNT_HOST_TEST_ROOT, "")
	@(private = "file")
	ACCOUNT_TEST_DOC :: Browser_Document{
		body = "<!doctype html><title>Account host fixture</title>",
		script_csp = "sha256-47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU=",
		style_csp = "sha256-47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU=",
	}
	@(private = "file")
	ACCOUNT_TEST_NAV :: "Sec-Fetch-Mode: navigate\r\nSec-Fetch-Dest: document\r\nSec-Fetch-Site: none\r\n"

	@(private = "file")
	Account_Test :: struct {
		home, root: string,
		port: u16,
		thread: ^thread.Thread,
		announced, control_ok, routes_ok, reply_ended, swapped: bool,
		used: int,
		reply: [BROWSER_FRAME_MAX + 1]u8,
	}

	@(private = "file", thread_local)
	account_test: ^Account_Test

	@(private = "file")
	account_test_fixture :: proc(t: ^testing.T, job: ^Account_Test, path, home, auth: []u8) -> bool {
		if !testing.expect(t, ACCOUNT_TEST_ROOT != "", "WEB_ACCOUNT_HOST_TEST_ROOT must name canonical scratch") {return false}
		template := fmt.bprintf(path[:len(path) - 1], "%s/account-host.XXXXXXXX", ACCOUNT_TEST_ROOT)
		if !testing.expect(t, len(template) == len(ACCOUNT_TEST_ROOT) + len("/account-host.XXXXXXXX") &&
		                   posix.mkdtemp(raw_data(path)) != nil) {return false}
		base := string(cstring(raw_data(path)))
		job.home = fmt.bprintf(home[:len(home) - 1], "%s/home", base)
		job.root = fmt.bprintf(auth[:len(auth) - 1], "%s/auth", base)
		mode := transmute(posix.mode_t)u16(0o700)
		return testing.expect(t, len(job.home) == len(base) + 5 && len(job.root) == len(base) + 5 &&
			posix.mkdir(cstring(raw_data(home)), mode) == .OK &&
			posix.mkdir(cstring(raw_data(auth)), mode) == .OK)
	}

	@(private = "file")
	account_test_port :: proc(t: ^testing.T, job: ^Account_Test) -> bool {
		socket, port, err := transport.listen(0)
		if !testing.expect(t, err == nil) {return false}
		transport.close_listener(socket)
		if !testing.expect(t, port > 1024 && port <= 65535) {return false}
		job.port = u16(port)
		return true
	}

	@(private = "file")
	account_test_mount :: proc(job: ^Account_Test, raw, origin: []u8) -> Account_Mount {
		return {
			enabled = true, root = job.root, document = ACCOUNT_TEST_DOC,
			raw_port = fmt.bprintf(raw, "%d", job.port),
			origin = fmt.bprintf(origin, "http://localhost:%d", job.port),
		}
	}

	@(private = "file")
	account_test_refuse_announce :: proc(_: string) -> bool {
		account_test.announced = true
		return false
	}

	@(private = "file")
	account_test_request :: proc(port: u16, request: string, out: []u8) -> (used: int, ended: bool) {
		socket, err := dial_loopback(port, time.tick_now())
		if err != .None {return 0, false}
		defer net.close(socket)
		if net.set_blocking(socket, true) != nil ||
		   net.set_option(socket, .Receive_Timeout, 3 * time.Second) != nil ||
		   net.set_option(socket, .Send_Timeout, 3 * time.Second) != nil {return 0, false}
		if !send_all(i32(socket), transmute([]u8)request) {return 0, false}
		for used < len(out) {
			n, err := net.recv_tcp(socket, out[used:])
			if err == .Interrupted {continue}
			if err != nil {return used, false}
			if n == 0 {return used, true}
			used += n
		}
		return used, false
	}

	@(private = "file")
	account_test_client :: proc(job: ^Account_Test) {
		defer on_stop(.SIGTERM)
		storage: [CONTROL_MAX + 1]u8
		status, err := environment_control(job.home, "default", .Status, "fixture", &storage)
		job.control_ok = err == .None && status.code == .Unconfigured
		buffer: [512]u8
		out: [1024]u8
		for host in ([2]string{"127.0.0.1", "localhost"}) {
			request := fmt.bprintf(buffer[:], "GET /healthz HTTP/1.1\r\nHost: %s:%d\r\n\r\n", host, job.port)
			n, ended := account_test_request(job.port, request, out[:])
			if !ended || !strings.has_prefix(string(out[:n]), "HTTP/1.1 200 ") ||
			   !strings.has_suffix(string(out[:n]), `{"serviceName":"noko"}`) {return}
			request = fmt.bprintf(buffer[:], "POST /api/v1/auth/login/options HTTP/1.1\r\nHost: %s:%d\r\n" +
				"Content-Type: application/json\r\nContent-Length: 2\r\nExpect: 100-continue\r\n\r\n", host, job.port)
			n, ended = account_test_request(job.port, request, out[:])
			if !ended || !strings.has_prefix(string(out[:n]), "HTTP/1.1 404 ") ||
			   !strings.has_suffix(string(out[:n]), `{"error":"not_found"}`) {return}
		}
		request := fmt.bprintf(buffer[:], "GET / HTTP/1.1\r\nHost: localhost:%d\r\n%s\r\n", job.port, ACCOUNT_TEST_NAV)
		n, ended := account_test_request(job.port, request, out[:])
		if !ended || !strings.has_prefix(string(out[:n]), "HTTP/1.1 404 ") {return}
		request = fmt.bprintf(buffer[:], "GET / HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n%s" +
			"Transfer-Encoding: chunked\r\n\r\n0\r\n\r\n", job.port, ACCOUNT_TEST_NAV)
		job.used, job.reply_ended = account_test_request(job.port, request, job.reply[:])
		job.routes_ok = true
	}

	@(private = "file")
	account_test_loss_client :: proc(job: ^Account_Test) {
		defer on_stop(.SIGTERM)
		buffer: [512]u8
		request := fmt.bprintf(buffer[:], "GET / HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n%s\r\n",
		                      job.port, ACCOUNT_TEST_NAV)
		job.used, job.reply_ended = account_test_request(job.port, request, job.reply[:])
	}

	@(private = "file")
	account_test_announce :: proc(line: string) -> bool {
		job := account_test
		buffer: [64]u8
		job.announced = line == readiness_line(buffer[:], job.port)
		if !job.announced {return false}
		// lifetime: the fixture joins this client before its job or paths end.
		job.thread = thread.create_and_start_with_poly_data(job, account_test_client)
		return job.thread != nil
	}

	@(private = "file")
	account_test_announce_loss :: proc(line: string) -> bool {
		job := account_test
		buffer: [64]u8
		job.announced = line == readiness_line(buffer[:], job.port)
		if !job.announced {return false}
		// lifetime: the fixture joins this client before its job or paths end.
		job.thread = thread.create_and_start_with_poly_data(job, account_test_loss_client)
		return job.thread != nil
	}

	// Replace discovery by equal bytes just after the first successful write.
	// The serving thread already owns the publication lock at this exact cut.
	@(private = "file")
	account_test_replace_after_prefix :: proc(socket: net.TCP_Socket, data: []u8) -> int {
		job := account_test
		if job.swapped {return int(posix.send(posix.FD(socket), raw_data(data), uint(len(data)), {.NOSIGNAL}))}
		prefix := data[:min(len(data), 32)]
		n := posix.send(posix.FD(socket), raw_data(prefix), uint(len(prefix)), {.NOSIGNAL})
		if n <= 0 {return int(n)}

		state := open_state_dir(job.home, false)
		if state < 0 {on_stop(.SIGTERM); return int(n)}
		defer close_fd(state)
		buf: [lw.RECORD_BUF + 1]u8
		used, found := read_private(state, STATE_NAME, buf[:])
		fd := i32(posix.openat(posix.FD(state), "replacement", {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC},
		                       transmute(posix.mode_t)u16(0o600)))
		written := fd >= 0 && found == .Safe && write_fd(fd, buf[:used])
		if account_close_fd(fd) && written {
			job.swapped = account_rename_exclusive(state, STATE_NAME, state, "replacement", 2) == 0 // RENAME_SWAP
		}
		if !job.swapped {on_stop(.SIGTERM)}
		return int(n)
	}

	@(private = "file")
	account_test_absent :: proc(dir: i32, name: cstring) -> bool {
		st: posix.stat_t
		return posix.fstatat(posix.FD(dir), name, &st, {.SYMLINK_NOFOLLOW}) != .OK && posix.errno() == .ENOENT
	}

	@(private = "file")
	ACCOUNT_TEST_SIGNALS :: [?]posix.Signal{.SIGPIPE, .SIGINT, .SIGTERM}

	@(private = "file")
	account_test_signals :: proc(before: ^[len(ACCOUNT_TEST_SIGNALS)]posix.sigaction_t) -> bool {
		for sig, i in ACCOUNT_TEST_SIGNALS {
			if posix.sigaction(sig, nil, &before[i]) != .OK {return false}
		}
		return true
	}

	@(test)
	account_public_serve_refuses_inconsistent_and_hidden_mounts :: proc(t: ^testing.T) {
		job: Account_Test
		account_test = &job
		defer account_test = nil
		mount := Account_Mount{enabled = true, raw_port = "4100", origin = "http://localhost:4100", root = "/absent"}
		testing.expect_value(t, serve("", "default", 4101, account_test_refuse_announce, account = mount), Serve_Error.State)
		mount.raw_port = "04100"
		testing.expect_value(t, serve("", "default", 4100, account_test_refuse_announce, account = mount), Serve_Error.State)
		mount.raw_port = "4100"
		testing.expect_value(t, serve("", "default", 4100, account_test_refuse_announce, graphql = {process_read = true}, account = mount), Serve_Error.State)
		testing.expect_value(t, serve("", "default", 4100, account_test_refuse_announce, browser = ACCOUNT_TEST_DOC, account = mount), Serve_Error.State)
		testing.expect_value(t, serve("", "default", 4100, account_test_refuse_announce, store = {root = "/absent"}, account = mount), Serve_Error.State)
		testing.expect_value(t, serve("", "default", 4100, account_test_refuse_announce, auth = {origin = mount.origin}, account = mount), Serve_Error.State)
		mount.enabled = false
		testing.expect_value(t, serve("", "default", 4100, account_test_refuse_announce, account = mount), Serve_Error.State)
		testing.expect(t, !job.announced)
	}

	@(test)
	account_public_serve_limits_http_and_control_to_public_slice :: proc(t: ^testing.T) {
		account_test_journey(t, false)
	}

	@(test)
	account_public_serve_drops_continuation_on_equal_bytes_replacement :: proc(t: ^testing.T) {
		account_test_journey(t, true)
	}

	@(test)
	account_public_serve_preserves_stale_publication_and_releases_listener :: proc(t: ^testing.T) {
		job: Account_Test
		path, home, auth: [posix.PATH_MAX]u8
		made := account_test_fixture(t, &job, path[:], home[:], auth[:])
		defer if path[0] != 0 && job.home != "" {testing.expect(t, os.remove_all(string(cstring(&path[0]))) == nil)}
		if !made || !account_test_port(t, &job) {return}
		signals: [len(ACCOUNT_TEST_SIGNALS)]posix.sigaction_t
		if !testing.expect(t, account_test_signals(&signals)) {return}
		defer for sig, i in ACCOUNT_TEST_SIGNALS {_ = posix.sigaction(sig, &signals[i], nil)}
		saved_stop := intrinsics.atomic_load(&stop_requested)
		defer intrinsics.atomic_store(&stop_requested, saved_stop)
		account_test = &job
		defer account_test = nil

		state := open_state_dir(job.home, true)
		if !testing.expect(t, state >= 0) {return}
		defer close_fd(state)
		stale :: "foreign-publication"
		fd := i32(posix.openat(posix.FD(state), STATE_NAME, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC},
		                       transmute(posix.mode_t)u16(0o600)))
		if !testing.expect(t, fd >= 0) {return}
		written := write_fd(fd, transmute([]u8)string(stale))
		closed := account_close_fd(fd)
		if !testing.expect(t, written && closed) {return}
		before, after: posix.stat_t
		if !testing.expect(t, posix.fstatat(posix.FD(state), STATE_NAME, &before, {.SYMLINK_NOFOLLOW}) == .OK) {return}

		port, origin: [32]u8
		mount := account_test_mount(&job, port[:], origin[:])
		result := serve(job.home, "default", job.port, account_test_refuse_announce, account = mount)
		testing.expect_value(t, result, Serve_Error.Publish)
		testing.expect(t, !job.announced)
		buf: [lw.RECORD_BUF + 1]u8
		n, found := read_private(state, STATE_NAME, buf[:])
		testing.expect(t, found == .Safe && string(buf[:n]) == stale)
		testing.expect(t, posix.fstatat(posix.FD(state), STATE_NAME, &after, {.SYMLINK_NOFOLLOW}) == .OK &&
		                 account_same_file(before, after))
		holder, rebound, err := transport.listen(int(job.port))
		if testing.expect(t, err == nil) {
			transport.close_listener(holder)
			testing.expect_value(t, rebound, int(job.port))
		}
	}

	@(private = "file")
	account_test_journey :: proc(t: ^testing.T, loss: bool) {
		job: Account_Test
		path, home, auth: [posix.PATH_MAX]u8
		made := account_test_fixture(t, &job, path[:], home[:], auth[:])
		defer if path[0] != 0 && job.home != "" {testing.expect(t, os.remove_all(string(cstring(&path[0]))) == nil)}
		if !made || !account_test_port(t, &job) {return}
		signals: [len(ACCOUNT_TEST_SIGNALS)]posix.sigaction_t
		if !testing.expect(t, account_test_signals(&signals)) {return}
		defer for sig, i in ACCOUNT_TEST_SIGNALS {_ = posix.sigaction(sig, &signals[i], nil)}
		saved_stop := intrinsics.atomic_load(&stop_requested)
		defer intrinsics.atomic_store(&stop_requested, saved_stop)
		account_test = &job
		defer account_test = nil
		if loss {test_reply_send = account_test_replace_after_prefix}
		defer test_reply_send = nil

		port, origin: [32]u8
		mount := account_test_mount(&job, port[:], origin[:])
		announce := account_test_announce_loss if loss else account_test_announce
		result := serve(job.home, "default", job.port, announce, account = mount)
		if job.thread != nil {thread.destroy(job.thread)}
		if !testing.expect_value(t, result, Serve_Error.None) || !testing.expect(t, job.announced) {return}

		state := open_state_dir(job.home, false)
		if !testing.expect(t, state >= 0) {return}
		defer close_fd(state)
		if loss {
			testing.expect(t, job.swapped && job.reply_ended)
			header := "HTTP/1.1 200 OK\r\nContent-Type: text/html"
			testing.expect_value(t, string(job.reply[:job.used]), header[:32])
			// The replacement remains while the original occupies the alternate
			// name. Its equal bytes are insufficient for removal or continuation.
			a, b: [lw.RECORD_BUF + 1]u8
			an, astate := read_private(state, STATE_NAME, a[:])
			bn, bstate := read_private(state, "replacement", b[:])
			testing.expect(t, astate == .Safe && bstate == .Safe && an > 0 && string(a[:an]) == string(b[:bn]))
		} else {
			testing.expect(t, job.control_ok && job.routes_ok && job.reply_ended)
			testing.expect(t, strings.has_prefix(string(job.reply[:job.used]), "HTTP/1.1 200 "))
			testing.expect(t, strings.has_suffix(string(job.reply[:job.used]), ACCOUNT_TEST_DOC.body))
			testing.expect(t, account_test_absent(state, STATE_NAME))
		}
		parent := open_dir(state, CONTROL_PARENT, false)
		if !testing.expect(t, parent >= 0) {return}
		defer close_fd(parent)
		dir := open_dir(parent, "default", false)
		if !testing.expect(t, dir >= 0) {return}
		defer close_fd(dir)
		testing.expect(t, account_test_absent(dir, CONTROL_SOCKET))
		auth_fd := open_home(job.root)
		if !testing.expect(t, auth_fd >= 0) {return}
		defer close_fd(auth_fd)
		for name in ([3]cstring{"credentials.json", "store.lock", "sessions.db"}) {
			testing.expect(t, account_test_absent(auth_fd, name))
		}
	}
}
