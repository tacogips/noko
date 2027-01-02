#+test
#+build darwin
package hookintake

// Real loopback exchanges in one process. The client connects and writes first,
// which the listener backlog holds, then serve_once accepts, reads and replies.
// Every key is an invented synthetic value. The store path names no directory,
// so a 401 or 400 proves the store was never touched.

import "core:fmt"
import "core:net"
import "core:sys/posix"
import "core:testing"
import "core:time"
import es "../eventstore"

HOST_STORE :: "/nonexistent-hook-store"
// The longest a test client waits for a server that has already returned.
HOST_WAIT :: 5 * time.Second

host_cfg :: proc() -> Serve_Config {
	return {store = HOST_STORE, body_limit = 4096, skew = 300, deadline_ms = 400, key_quota = 8, outcome_quota = 8}
}

host_now :: proc() -> i64 {
	return time.to_unix_nanoseconds(time.now()) / 1_000_000_000
}

host_request :: proc(l: ^Listener, route, body, stamp, sig: string) -> string {
	return fmt.tprintf(
		"POST %s HTTP/1.1\r\nHost: %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\nHook-Timestamp: %s\r\nHook-Signature: %s\r\n\r\n%s",
		route,
		listener_authority(l),
		len(body),
		stamp,
		sig,
		body,
	)
}

host_connect :: proc(t: ^testing.T, l: ^Listener) -> net.TCP_Socket {
	sock, err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = l.port})
	testing.expect(t, err == nil)
	testing.expect(t, net.set_option(sock, .Receive_Timeout, HOST_WAIT) == nil)
	return sock
}

host_send :: proc(t: ^testing.T, sock: net.TCP_Socket, raw: string) {
	data := transmute([]u8)raw
	sent := 0
	for sent < len(data) {
		n, err := net.send_tcp(sock, data[sent:])
		testing.expect(t, err == nil)
		if err != nil || n <= 0 {
			return
		}
		sent += n
	}
}

// Reads until the server closes. Returns the status, or zero without a reply.
// Reaching the receive limit is a failure and never counts as closed. Darwin
// reports an expired limit as Would_Block.
host_status :: proc(t: ^testing.T, sock: net.TCP_Socket, loc := #caller_location) -> (status: int, bytes: int) {
	buf: [256]u8
	for bytes < len(buf) {
		n, err := net.recv_tcp(sock, buf[bytes:])
		if err == .Interrupted {
			continue
		}
		if err == .Would_Block || err == .Timeout {
			testing.expect(t, false, "the server left the client waiting", loc = loc)
			break
		}
		if err != nil || n <= 0 {
			break
		}
		bytes += n
	}
	if bytes >= 12 && string(buf[:9]) == "HTTP/1.1 " {
		for i in 9 ..< 12 {
			status = status * 10 + int(buf[i] - '0')
		}
	}
	return
}

host_listen :: proc(t: ^testing.T) -> Listener {
	l, ok := listen(0)
	testing.expect(t, ok)
	return l
}

@(test)
listener_binds_literal_loopback_only :: proc(t: ^testing.T) {
	l := host_listen(t)
	defer listener_close(&l)
	testing.expect(t, l.port >= 1 && l.port <= 65535)
	testing.expect_value(t, listener_authority(&l), fmt.tprintf("127.0.0.1:%d", l.port))
	testing.expect(t, frame_config_valid(Frame_Config{authority = listener_authority(&l), body_limit = 1}))
	_, bad := listen(-1)
	testing.expect(t, !bad)
	_, bad = listen(65536)
	testing.expect(t, !bad)
	free_all(context.temp_allocator)
}

@(test)
bad_config_refuses_before_accept :: proc(t: ^testing.T) {
	l := host_listen(t)
	defer listener_close(&l)
	reg := make_reg(t, PROFILE_SVIX)
	defer registration_wipe(&reg)
	for mutate in 0 ..< 6 {
		cfg := host_cfg()
		switch mutate {
		case 0:
			cfg.store = ""
		case 1:
			cfg.body_limit = 0
		case 2:
			cfg.body_limit = 32769
		case 3:
			cfg.skew = 301
		case 4:
			cfg.deadline_ms = 10001
		case 5:
			cfg.key_quota = 0
		}
		ex := serve_once(&l, &reg, cfg)
		testing.expect_value(t, ex.slug, "bad_config")
		testing.expect(t, !ex.replied && !ex.success && ex.status == 0)
		// The host never started to wait, so the listener is untouched.
		testing.expect(t, l.open)
	}
	free_all(context.temp_allocator)
}

@(test)
no_peer_expires_without_a_reply :: proc(t: ^testing.T) {
	l := host_listen(t)
	defer listener_close(&l)
	reg := make_reg(t, PROFILE_SVIX)
	defer registration_wipe(&reg)
	cfg := host_cfg()
	cfg.deadline_ms = 100
	ex := serve_once(&l, &reg, cfg)
	testing.expect(t, ex.expired && !ex.replied && !ex.success)
	testing.expect_value(t, ex.slug, "timeout")
	testing.expect(t, !l.open)
	free_all(context.temp_allocator)
}

@(test)
stalled_peer_gets_a_timeout_reply :: proc(t: ^testing.T) {
	l := host_listen(t)
	defer listener_close(&l)
	reg := make_reg(t, PROFILE_SVIX)
	defer registration_wipe(&reg)
	client := host_connect(t, &l)
	defer net.close(client)
	host_send(t, client, "POST /hooks/v1 HTTP/1.1\r\nHost: ")
	cfg := host_cfg()
	cfg.deadline_ms = 150
	ex := serve_once(&l, &reg, cfg)
	testing.expect(t, ex.expired && !ex.success)
	status, _ := host_status(t, client)
	testing.expect_value(t, status, 408)
	free_all(context.temp_allocator)
}

@(test)
cancellation_closes_without_a_reply :: proc(t: ^testing.T) {
	l := host_listen(t)
	defer listener_close(&l)
	reg := make_reg(t, PROFILE_SVIX)
	defer registration_wipe(&reg)
	// Both clients stay in the listen queue: the host stops before it accepts.
	client := host_connect(t, &l)
	defer net.close(client)
	second := host_connect(t, &l)
	defer net.close(second)
	stop_request()
	ex := serve_once(&l, &reg, host_cfg())
	stop_clear()
	testing.expect(t, ex.cancelled && !ex.replied && !ex.success && !ex.committed)
	testing.expect(t, !l.open)
	for queued in ([]net.TCP_Socket{client, second}) {
		status, bytes := host_status(t, queued)
		testing.expect(t, status == 0 && bytes == 0)
	}
	free_all(context.temp_allocator)
}

@(test)
wrong_route_and_oversized_declaration_are_refused :: proc(t: ^testing.T) {
	l := host_listen(t)
	defer listener_close(&l)
	reg := make_reg(t, PROFILE_SVIX)
	defer registration_wipe(&reg)
	key := test_key()
	stamp := fmt.tprintf("%d", host_now())
	body := envelope(`"t":1,"payload":{}`)
	sig := sign(key[:], "msg_1", stamp, body, true)

	client := host_connect(t, &l)
	host_send(t, client, host_request(&l, "/hooks/v2", body, stamp, sig))
	ex := serve_once(&l, &reg, host_cfg())
	status, _ := host_status(t, client)
	net.close(client)
	testing.expect_value(t, status, 400)
	testing.expect(t, ex.replied && !ex.success && !ex.committed)

	client = host_connect(t, &l)
	big := "POST /hooks/v1 HTTP/1.1\r\nHost: %s\r\nContent-Type: application/json\r\nContent-Length: 40000\r\nHook-Timestamp: 1\r\nHook-Signature: v1,AAAA\r\n\r\n"
	host_send(t, client, fmt.tprintf(big, listener_authority(&l)))
	ex = serve_once(&l, &reg, host_cfg())
	status, _ = host_status(t, client)
	net.close(client)
	testing.expect_value(t, status, 413)
	testing.expect(t, ex.replied && !ex.success)
	free_all(context.temp_allocator)
}

@(test)
truncated_and_surplus_requests_are_refused :: proc(t: ^testing.T) {
	l := host_listen(t)
	defer listener_close(&l)
	reg := make_reg(t, PROFILE_SVIX)
	defer registration_wipe(&reg)
	key := test_key()
	stamp := fmt.tprintf("%d", host_now())
	body := envelope(`"t":1,"payload":{}`)
	sig := sign(key[:], "msg_1", stamp, body, true)
	raw := host_request(&l, "/hooks/v1", body, stamp, sig)

	client := host_connect(t, &l)
	host_send(t, client, raw[:len(raw) - 3])
	_ = net.shutdown(client, .Send)
	ex := serve_once(&l, &reg, host_cfg())
	status, _ := host_status(t, client)
	net.close(client)
	testing.expect_value(t, status, 400)
	testing.expect_value(t, ex.slug, "truncated")

	client = host_connect(t, &l)
	host_send(t, client, fmt.tprintf("%sGET / HTTP/1.1\r\n\r\n", raw))
	ex = serve_once(&l, &reg, host_cfg())
	status, _ = host_status(t, client)
	net.close(client)
	testing.expect_value(t, status, 400)
	testing.expect(t, !ex.success && !ex.committed)
	free_all(context.temp_allocator)
}

@(test)
bad_signature_is_unauthorized_and_never_touches_the_store :: proc(t: ^testing.T) {
	l := host_listen(t)
	defer listener_close(&l)
	reg := make_reg(t, PROFILE_SVIX)
	defer registration_wipe(&reg)
	key := test_key()
	stamp := fmt.tprintf("%d", host_now())
	body := envelope(`"t":1,"payload":{}`)
	// Signed for another ID, so the Hook-Id line below fails verification.
	sig := sign(key[:], "msg_2", stamp, body, true)
	raw, _ := replace_once(host_request(&l, "/hooks/v1", body, stamp, sig), "Hook-Signature:", "Hook-Id: msg_1\r\nHook-Signature:")
	client := host_connect(t, &l)
	host_send(t, client, raw)
	ex := serve_once(&l, &reg, host_cfg())
	status, _ := host_status(t, client)
	net.close(client)
	testing.expect_value(t, status, 401)
	testing.expect(t, ex.replied && !ex.success && !ex.committed && !ex.has_relay)
	free_all(context.temp_allocator)
}

@(test)
fetched_records_are_dropped_without_a_write :: proc(t: ^testing.T) {
	l := host_listen(t)
	defer listener_close(&l)
	reg := make_reg(t, PROFILE_TIMESTAMP_BODY)
	defer registration_wipe(&reg)
	key := test_key()
	stamp := fmt.tprintf("%d", host_now())
	body := `{"instance":"inst","source":"src","scope":"scp","kind":"push","fetched":true,"t":1,"payload":{"s":1}}`
	sig := sign(key[:], "", stamp, body, false)
	client := host_connect(t, &l)
	host_send(t, client, host_request(&l, "/hooks/v1", body, stamp, sig))
	ex := serve_once(&l, &reg, host_cfg())
	status, _ := host_status(t, client)
	net.close(client)
	testing.expect_value(t, status, 204)
	testing.expect(t, ex.dropped && ex.success && !ex.committed && !ex.has_relay)
	free_all(context.temp_allocator)
}

foreign import hook_test_libc "system:c"

@(default_calling_convention = "c")
foreign hook_test_libc {
	@(link_name = "flock")
	host_flock :: proc(fd: i32, op: i32) -> i32 ---
}

// Darwin confstr name of the canonical per-user temporary directory, whose
// ancestors satisfy the store's custody rules.
HOST_USER_TEMP :: 65537
HOST_LOCK_EX :: 2
HOST_LOCK_NB :: 4

@(private = "file")
host_refusals: int

// Stops the host from inside its own wait for the store lock.
@(private = "file")
host_stop_on_refusal :: proc() {
	host_refusals += 1
	stop_request()
}

// Removes one fixture leaf. A leaf that was never made is fine.
@(private = "file")
host_remove :: proc(t: ^testing.T, path: cstring, directory: bool) {
	gone := (posix.rmdir(path) if directory else posix.unlink(path)) == .OK
	testing.expectf(t, gone || posix.errno() == .ENOENT, "cannot remove %s", path)
}

// A held store lock spends the exchange deadline. The peer gets 408, nothing is
// taken in late and the same signed request is admitted once afterwards.
@(test)
a_store_held_past_the_deadline_refuses_and_a_retry_admits_once :: proc(t: ^testing.T) {
	// Registered first, so it runs last: the paths below live in this allocator
	// until the cleanup has used them.
	defer free_all(context.temp_allocator)
	base, resolved: [1024]u8
	length := posix.confstr(posix.CS(HOST_USER_TEMP), raw_data(base[:]), len(base))
	if !testing.expect(t, length > 1 && length <= len(base)) { return }
	real := posix.realpath(cstring(raw_data(base[:])), raw_data(resolved[:]))
	if !testing.expect(t, real != nil) { return }
	template := fmt.ctprintf("%s/hook-host.XXXXXXXX", real)
	made := posix.mkdtemp(([^]u8)(rawptr(template)))
	if !testing.expect(t, made != nil) { return }
	root := string(template)
	defer {
		for leaf in ([]string{"lock", "events.db", "events.db-journal"}) {
			host_remove(t, fmt.ctprintf("%s/%s", root, leaf), false)
		}
		for leaf in ([]string{"inbox", "sink"}) {
			host_remove(t, fmt.ctprintf("%s/%s", root, leaf), true)
		}
		testing.expectf(t, posix.rmdir(template) == .OK, "cannot remove %s", template)
	}
	if !testing.expect_value(t, es.store_init(root, "inst"), es.Error.None) { return }

	reg := make_reg(t, PROFILE_TIMESTAMP_BODY)
	defer registration_wipe(&reg)
	key := test_key()
	body := envelope(`"t":1,"payload":{}`)
	conf := host_cfg()
	conf.store = root
	exchange :: proc(t: ^testing.T, reg: ^Registration, conf: Serve_Config, body: string, key: []u8) -> (Exchange, int, int) {
		l := host_listen(t)
		defer listener_close(&l)
		stamp := fmt.tprintf("%d", host_now())
		client := host_connect(t, &l)
		defer net.close(client)
		host_send(t, client, host_request(&l, "/hooks/v1", body, stamp, sign(key, "", stamp, body, false)))
		ex := serve_once(&l, reg, conf)
		status, bytes := host_status(t, client)
		return ex, status, bytes
	}

	lock := posix.open(fmt.ctprintf("%s/lock", root), {.RDWR})
	if !testing.expect(t, lock >= 0) { return }
	defer if lock >= 0 { _ = posix.close(lock) }
	if !testing.expect(t, host_flock(i32(lock), HOST_LOCK_EX | HOST_LOCK_NB) == 0) { return }

	// A stop while the store is held: no reply at all and nothing taken in.
	stop_clear()
	host_refusals = 0
	es.test_lock_refused = host_stop_on_refusal
	conf.deadline_ms = 5000
	stopped, silent, sent := exchange(t, &reg, conf, body, key[:])
	es.test_lock_refused = nil
	stop_clear()
	testing.expect_value(t, host_refusals, 1)
	testing.expect(t, stopped.cancelled && !stopped.replied && !stopped.committed && !stopped.success)
	testing.expect(t, silent == 0 && sent == 0)

	conf.deadline_ms = 200
	refused, status, _ := exchange(t, &reg, conf, body, key[:])
	_ = posix.close(lock)
	lock = -1
	testing.expect_value(t, status, 408)
	testing.expect(t, refused.expired && refused.replied && !refused.committed && !refused.success)
	// Neither the stopped exchange nor the late one took anything in.
	before, berr := es.hook_inspect(root, "inst")
	testing.expect(t, berr == .None && before.intake == 0)

	conf.deadline_ms = 5000
	admitted, _, _ := exchange(t, &reg, conf, body, key[:])
	testing.expect(t, admitted.committed && admitted.success && !admitted.expired)
	after, aerr := es.hook_inspect(root, "inst")
	testing.expect(t, aerr == .None && after.intake == 1)
}

@(test)
registration_reads_one_bounded_document_from_a_descriptor :: proc(t: ^testing.T) {
	text := reg_json(PROFILE_SVIX)
	fds: [2]posix.FD
	testing.expect(t, posix.pipe(&fds) == .OK)
	data := transmute([]u8)text
	testing.expect_value(t, int(posix.write(fds[1], raw_data(data), uint(len(data)))), len(data))
	posix.close(fds[1])
	reg, err := read_registration(int(fds[0]), {"inst", "src", "scp"}, context.temp_allocator)
	posix.close(fds[0])
	testing.expect_value(t, err, Error.None)
	registration_wipe(&reg)

	// An oversized document is refused without decoding.
	testing.expect(t, posix.pipe(&fds) == .OK)
	big := make([]u8, MAX_REGISTRATION_BYTES + 1, context.temp_allocator)
	for i in 0 ..< len(big) {
		big[i] = ' '
	}
	testing.expect_value(t, int(posix.write(fds[1], raw_data(big), uint(len(big)))), len(big))
	posix.close(fds[1])
	_, err = read_registration(int(fds[0]), {"inst", "src", "scp"}, context.temp_allocator)
	posix.close(fds[0])
	testing.expect_value(t, err, Error.Bad_Registration)

	// A different tuple is a mismatch.
	testing.expect(t, posix.pipe(&fds) == .OK)
	testing.expect_value(t, int(posix.write(fds[1], raw_data(data), uint(len(data)))), len(data))
	posix.close(fds[1])
	_, err = read_registration(int(fds[0]), {"inst", "other", "scp"}, context.temp_allocator)
	posix.close(fds[0])
	testing.expect_value(t, err, Error.Registration_Mismatch)
	free_all(context.temp_allocator)
}

@(test)
exit_statuses_are_fixed :: proc(t: ^testing.T) {
	for s in ([]u16{200, 202, 204, 422}) {
		testing.expect(t, status_success(s))
	}
	for s in ([]u16{0, 400, 401, 403, 408, 409, 413, 429, 503}) {
		testing.expect(t, !status_success(s))
	}
	testing.expect_value(t, reason_of(422), "Unprocessable Content")
}
