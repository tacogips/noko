#+test
#+build darwin
package settings_screen

import "base:intrinsics"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"
import appmodel "../../appmodel"
import appshell "../../appshell"
import au "../../authusers"
import users "../../authusers/local"
import sc "../../serviceclient"
import wa "../../webauth"
import accounts "../../webauth/local"
import auth "../../../tests/web_auth_accounts/authenticator"
import paint "../../../vendor/emaki/odin/gekko/scene_paint"
import window "../../../vendor/emaki/odin/gekko/window"

@(private)
CONNECTION_TEST_ORIGIN :: "http://localhost:8787"
@(private)
CONNECTION_TEST_NOKO :: #config(NOKO_NATIVE_CONNECTIONS_TEST_CLI, "")

@(private)
Connection_Test_Host :: struct {
	process: os.Process,
	port: u16,
}

@(private)
connection_test_account_start :: proc(t: ^testing.T, home, account_root, device_root: string, host: ^Connection_Test_Host, port: u16 = 0) -> bool {
	if !testing.expect(t, strings.has_prefix(CONNECTION_TEST_NOKO, "/"), "configure an absolute path to the coordinator-built Noko CLI") {return false}
	reader_pipe, writer_pipe, pipe_err := os.pipe()
	if !testing.expect(t, pipe_err == nil) {return false}
	defer os.close(reader_pipe)
	env := [?]string{fmt.tprintf("HOME=%s", home), fmt.tprintf("TMPDIR=%s", home), fmt.tprintf("NOKO_DEVICE_AUTH_ROOT=%s", device_root)}
	args := [?]string{CONNECTION_TEST_NOKO, "serve", "--port", fmt.tprintf("%d", port), "--auth-root", account_root, "--auth-origin", CONNECTION_TEST_ORIGIN}
	process, err := os.process_start({command = args[:], env = env[:], working_dir = home, stdout = writer_pipe})
	close_err := os.close(writer_pipe)
	if !testing.expect(t, err == nil) {return false}
	host.process = process
	if !testing.expect(t, close_err == nil) {return false}
	deadline := time.tick_add(time.tick_now(), 8 * time.Second)
	buf: [64]u8
	used := 0
	for used < len(buf) && time.tick_diff(time.tick_now(), deadline) > 0 {
		ready, available := os.pipe_has_data(reader_pipe)
		if available != nil {break}
		if !ready {time.sleep(5 * time.Millisecond); continue}
		n, issue := os.read(reader_pipe, buf[used:used+1])
		if issue != nil || n != 1 {break}
		used += 1
		if buf[used-1] != '\n' {continue}
		url := string(buf[:used-1])
		prefix :: "http://127.0.0.1:"
		if !strings.has_prefix(url, prefix) {break}
		port, valid := strconv.parse_u64(url[len(prefix):])
		if valid && port > 0 && port <= u64(max(u16)) {
			host.port = u16(port)
			return true
		}
		break
	}
	testing.expect(t, false, "mounted account listener did not publish a valid port")
	return false
}

@(private)
connection_test_account_close :: proc(t: ^testing.T, host: ^Connection_Test_Host) {
	if host.process.pid == 0 {return}
	_ = os.process_terminate(host.process)
	end, err := os.process_wait(host.process, 8 * time.Second)
	if err == os.General_Error.Timeout {
		_ = os.process_kill(host.process)
		end, err = os.process_wait(host.process, 8 * time.Second)
	}
	testing.expect(t, err == nil && end.exited && end.exit_code == 0, "account fixture must exit normally")
	host^ = {}
}

@(private)
connection_test_user :: proc(t: ^testing.T, root, name: string, seed: u8) -> (au.Id, bool) {
	store, err := users.open(root, CONNECTION_TEST_ORIGIN)
	if !testing.expect_value(t, err, users.Error.None) {return {}, false}
	invite, invited := users.invite(&store, name)
	if !testing.expect_value(t, invited, users.Error.None) {return {}, false}
	defer users.release_issued(&invite)
	service, opened := accounts.open(root, CONNECTION_TEST_ORIGIN)
	if !testing.expect_value(t, opened, wa.Error.None) {return {}, false}
	defer accounts.close(service)
	options, offered := accounts.register_options(service, string(invite.token), allocator = context.temp_allocator)
	if !testing.expect_value(t, offered, wa.Error.None) {return {}, false}
	defer accounts.release_options(&options, context.temp_allocator)
	response := auth.register({.Ed25519, seed}, CONNECTION_TEST_ORIGIN, options.challenge[:], 1, allocator = context.temp_allocator)
	id: [au.MAX_CREDENTIAL_ID_TEXT]u8
	text, ok := wa.base64url_encode(id[:], response.raw_id)
	if !testing.expect(t, ok) {return {}, false}
	input := wa.Registration_Input{
		type = "public-key", id = text, raw_id = response.raw_id,
		client_data_json = response.client_data, attestation_object = response.attestation,
	}
	issued, finished := accounts.register_finish(service, string(options.ceremony_id[:]), input, context.temp_allocator)
	if !testing.expect_value(t, finished, wa.Error.None) {return {}, false}
	// Fixture registration owns its own session; retire it before the run.
	testing.expect_value(t, accounts.logout(service, string(issued.token[:])), wa.Error.None)
	accounts.release_session(&issued)
	return invite.user, true
}

@(private)
Connection_Test_Peer :: struct {
	listener: net.TCP_Socket,
	thread: ^thread.Thread,
	port: u16,
	cause: string, // immutable fixture text
	short_passkey: bool,
	stopped, denied: bool,
	reads, leaked: int,
	hold: bool,
}

@(private)
connection_test_peer_exchange :: proc(p: ^Connection_Test_Peer, socket: net.TCP_Socket) {
	defer net.close(socket)
	_ = net.set_blocking(socket, false)
	fd := posix.FD(socket)
	no_signal: i32 = 1
	if posix.setsockopt(fd, posix.SOL_SOCKET, posix.Sock_Option(0x1022), &no_signal, size_of(no_signal)) != .OK {return}
	deadline := time.tick_add(time.tick_now(), time.Second)
	buf: [1024]u8
	defer mem.zero_explicit(&buf, size_of(buf))
	used := 0
	for used < len(buf) && time.tick_diff(time.tick_now(), deadline) > 0 {
		event := posix.pollfd{fd = fd, events = {.IN}}
		polled := posix.poll(&event, 1, 20)
		if polled == 0 {continue}
		if polled < 0 {break}
		n := posix.read(fd, &buf[used], uint(len(buf)) - uint(used))
		if n <= 0 {break}
		used += int(n)
		raw := string(buf[:used])
		head, end, body := strings.partition(raw, "\r\n\r\n")
		if end == "" {continue}
		length := -1
		fields := head
		for row in strings.split_iterator(&fields, "\r\n") {
			prefix :: "Content-Length: "
			if strings.has_prefix(row, prefix) {
				value, valid := strconv.parse_int(row[len(prefix):])
				if !valid || length != -1 {return}
				length = value
			}
		}
		if length == -1 && p.short_passkey && strings.has_prefix(head, "GET ") {length = 0}
		if length < 0 || len(body) > length {return}
		if len(body) != length {continue}
		intrinsics.atomic_add(&p.reads, 1)
		if p.short_passkey {
			reply: string
			switch {
			case strings.has_prefix(head, "GET /api/v1/auth/status HTTP/1.1\r\n"):
				reply = `{"status":"signed-out","user":null,"method":"passkey","origin":"http://localhost:8787"}`
			case strings.has_prefix(head, "POST /api/v1/auth/login/options HTTP/1.1\r\n"):
				reply = `{"ceremonyID":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","publicKey":{"allowCredentials":[],"challenge":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","rpId":"localhost","timeout":2000,"userVerification":"required"}}`
			case: return
			}
			answer: [512]u8
			response := fmt.bprintf(answer[:], "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s", len(reply), reply)
			_, _ = net.send_tcp(socket, transmute([]u8)response)
			return
		}
		if strings.contains(head, "\r\nCookie:") || strings.contains(head, "\r\nOrigin:") {
			intrinsics.atomic_add(&p.leaked, 1)
		}
		if !strings.has_prefix(raw, "POST /graphql HTTP/1.1\r\n") {return}
		payload: [240]u8
		reply: string
		if p.cause == "" {
			if !strings.contains(head, "\r\nAuthorization: Bearer " + TEST_LAUNCH_TOKEN) ||
			   !strings.contains(body, "executeWorkflow") {return}
			reply = `{"data":{"executeWorkflow":{"sessionId":"7","status":"completed","exitCode":0}}}`
		} else {
			if !strings.contains(head, "\r\nAuthorization: Bearer nk1_") ||
			   !strings.contains(head, "\r\nX-Noko-Generation: ") {return}
			reply = fmt.bprintf(payload[:], `{{"data":{{"sessionStatus":{{"sessionId":"7","revision":"1","terminal":{{"cause":"%s"}}}}}}}}`, p.cause)
		}
		held_until := time.tick_add(time.tick_now(), 6 * time.Second)
		for intrinsics.atomic_load(&p.hold) && !intrinsics.atomic_load(&p.stopped) &&
		    time.tick_diff(time.tick_now(), held_until) > 0 {time.sleep(15 * time.Millisecond)}

		status := "200 OK"
		if intrinsics.atomic_load(&p.denied) {status, reply = "403 Forbidden", "{}"}
		answer: [512]u8
		response := fmt.bprintf(answer[:], "HTTP/1.1 %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s", status, len(reply), reply)
		_, _ = net.send_tcp(socket, transmute([]u8)response)
		return
	}
}

@(private)
connection_test_peer_run :: proc(p: ^Connection_Test_Peer) {
	for !intrinsics.atomic_load(&p.stopped) {
		event := posix.pollfd{fd = posix.FD(p.listener), events = {.IN}}
		if posix.poll(&event, 1, 30) != 1 {continue}
		socket, _, err := net.accept_tcp(p.listener)
		if err == nil {connection_test_peer_exchange(p, socket)}
	}
}

@(private)
connection_test_peer_open :: proc(p: ^Connection_Test_Peer, cause: string, short_passkey := false) -> bool {
	listener, err := net.listen_tcp({address = net.IP4_Loopback, port = 0})
	if err != nil {return false}
	endpoint, bound := net.bound_endpoint(listener)
	if bound != nil || net.set_blocking(listener, false) != nil {
		net.close(listener)
		return false
	}
	p^ = {listener = listener, port = u16(endpoint.port), cause = cause, short_passkey = short_passkey}
	// lifetime: the calling fixture owns p until connection_test_peer_close joins.
	p.thread = thread.create_and_start_with_poly_data(p, connection_test_peer_run)
	if p.thread == nil {
		net.close(listener)
		return false
	}
	return true
}

@(private)
connection_test_peer_close :: proc(p: ^Connection_Test_Peer) {
	if p.thread == nil {return}
	intrinsics.atomic_store(&p.stopped, true)
	thread.destroy(p.thread)
	p.thread = nil
	net.close(p.listener)
}

@(private)
Connection_Test_Desk :: struct {
	origin: string,
	service_port, auth_port: u16,
	auth_pid: int,
	reference, expected, name: string,
	user_handle: au.Id,
	mode: enum {Good, Cancel, Wrong_Origin, Bad_Signature, Hold},
	counter: u32,
	starts, takes, cancels, late: int,
	ui_thread: int,
	wrong_thread: bool,
	ticket, active, ready, queued: u64,
	request: sc.Passkey_Request,
}

@(private)
connection_test_form :: proc(user: rawptr, w: ^window.Window, fields: []appshell.Connection_Field) -> bool {
	d := (^Connection_Test_Desk)(user)
	values := [Connection_Field]string{
		.Managed = fmt.tprintf("http://127.0.0.1:%d/graphql", d.service_port),
		.Instance = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", .Generation = "2", .Reference = d.reference, .Run = "7",
		.Service_PID = fmt.tprintf("%d", posix.getpid()),
		.Auth = fmt.tprintf("http://127.0.0.1:%d", d.auth_port), .Auth_PID = fmt.tprintf("%d", d.auth_pid),
		.User = d.expected, .Origin = d.origin, .Name = d.name,
	}
	for field in Connection_Field {fields[int(field)].n = copy(fields[int(field)].bytes[:], values[field])}
	return true
}

@(private)
connection_test_sign_start :: proc(user: rawptr, w: ^window.Window, input: ^sc.Passkey_Request) -> u64 {
	d := (^Connection_Test_Desk)(user)
	d.wrong_thread |= sync.current_thread_id() != d.ui_thread
	d.starts += 1
	d.ticket += 1
	d.active = d.ticket
	d.ready = d.ticket if d.mode != .Hold else 0
	d.request = input^
	return d.ticket
}

@(private)
connection_test_sign_ready :: proc(user: rawptr, ticket: u64) -> bool {
	d := (^Connection_Test_Desk)(user)
	d.wrong_thread |= sync.current_thread_id() != d.ui_thread
	return ticket != 0 && d.active == ticket && d.ready == ticket
}

@(private)
connection_test_pump :: proc(user: rawptr, wait_ms: int) -> bool {
	d := (^Connection_Test_Desk)(user)
	d.wrong_thread |= sync.current_thread_id() != d.ui_thread
	if d.queued != 0 {
		if d.queued == d.active {
			d.ready = d.queued
		} else {
			d.late += 1
		}
		d.queued = 0
	}
	return true
}

@(private)
connection_test_sign_take :: proc(user: rawptr, ticket: u64, out: ^sc.Assertion) -> (sc.Error, bool) {
	d := (^Connection_Test_Desk)(user)
	d.takes += 1
	if !connection_test_sign_ready(user, ticket) {return .Unavailable, false}
	d.active, d.ready = 0, 0
	defer mem.zero_explicit(&d.request, size_of(d.request))
	if d.mode == .Cancel {return .Denied, true}
	origin := au.origin_text(&d.request.origin)
	if d.mode == .Wrong_Origin {origin = "https://different.example"}
	a := auth.assert_login({.Ed25519, 4}, origin, d.request.challenge[:], d.counter, allocator = context.temp_allocator)
	if d.mode == .Bad_Signature {a.signature[0] ~= 1}
	out.id_n = copy(out.id[:], a.raw_id)
	out.client_n = copy(out.client[:], a.client_data)
	out.authenticator_n = copy(out.authenticator[:], a.authenticator_data)
	out.signature_n = copy(out.signature[:], a.signature)
	out.handle_n = copy(out.handle[:], d.user_handle[:])
	return .None, true
}

@(private)
connection_test_sign_cancel :: proc(user: rawptr, ticket: u64) {
	d := (^Connection_Test_Desk)(user)
	d.wrong_thread |= sync.current_thread_id() != d.ui_thread
	if d.active == ticket {
		d.active, d.ready = 0, 0
		d.cancels += 1
		mem.zero_explicit(&d.request, size_of(d.request))
	}
}

@(private)
Connection_Test_Rig :: struct {
	hub: ^appmodel.Hub,
	reader: ^Reader,
	sh: ^appshell.Shell,
}

@(private)
connection_test_state :: proc(r: ^Connection_Test_Rig) -> ^Screen_State {
	return (^Screen_State)(r.sh.states[0])
}

@(private)
connection_test_read :: proc(r: ^Connection_Test_Rig) -> (appmodel.Read_Status, bool) {
	snapshot, draft, ready := appmodel.snapshot_begin(r.hub)
	if !ready {return .Failed, false}
	problem: appmodel.Problem
	status := SCREEN.source.read(r.reader, false, nil, &draft, &problem)
	appmodel.read_complete(r.hub, 0, snapshot, draft, status, problem)
	return status, true
}

@(private)
connection_test_feed :: proc(t: ^testing.T, r: ^Connection_Test_Rig) {
	_, ready := connection_test_read(r)
	if !testing.expect(t, ready) {return}
	_ = appshell.shell_turn({phase = .Live}, r.sh)
}

@(private)
connection_test_press :: proc(r: ^Connection_Test_Rig, x, y: f64) {
	appshell.shell_pointer(r.sh, {kind = .Down, x = x, y = y})
	appshell.shell_pointer(r.sh, {kind = .Up, x = x, y = y})
}

@(private)
connection_test_dispatch :: proc(t: ^testing.T, r: ^Connection_Test_Rig) -> Code {
	action, ok := appmodel.hub_begin_action(r.hub)
	if !testing.expect(t, ok) {return .Failed}
	result := reader_act(r.reader, action)
	appmodel.hub_finish_action(r.hub, action, result)
	return Code(result)
}

@(private)
connection_test_close_rig :: proc(r: ^Connection_Test_Rig) {
	if r.sh == nil {return}
	appshell.shell_destroy(r.sh)
	appmodel.hub_destroy(r.hub)
	reader_close(r.reader)
	r^ = {}
}

@(private)
connection_test_rig :: proc(r: ^Connection_Test_Rig, c: ^Connections, fake: ^Connection_Test_Desk) -> bool {
	hub, opened := appmodel.hub_create({home = c.home, connections = c}, {SCREEN.source}, context.allocator)
	if !opened {return false}
	reader, ready := source_open({home = c.home, connections = c}, context.allocator)
	if !ready {appmodel.hub_destroy(hub); return false}
	fake.ui_thread = sync.current_thread_id()
	desk := appshell.Desk{
		user = fake,
		connection_input = connection_test_form,
		passkey = {
			available = proc(user: rawptr, w: ^window.Window, origin: string) -> bool {return true},
			start = connection_test_sign_start, ready = connection_test_sign_ready,
			take = connection_test_sign_take, cancel = connection_test_sign_cancel,
		},
		pump = connection_test_pump,
		config = {title = "Noko", width = 1380, height = 840},
	}
	shell, created := appshell.shell_create({SCREEN}, hub, desk, context.allocator)
	if !created {source_close(reader); appmodel.hub_destroy(hub); return false}
	r^ = {hub = hub, reader = (^Reader)(reader), sh = shell}
	return true
}

@(private)
connection_test_frame :: proc(t: ^testing.T, r: ^Connection_Test_Rig) {
	connection_test_feed(t, r)
	connection_test_capture(t, r)
}

@(private)
connection_test_capture :: proc(t: ^testing.T, r: ^Connection_Test_Rig) {
	pixels, err := appshell.shell_capture(r.sh, 1380, 840, 1)
	testing.expect_value(t, err, paint.Error.None)
	paint.release(&pixels)
}

@(private)
connection_test_fields :: proc(t: ^testing.T, r: ^Connection_Test_Rig) {
	connection_test_frame(t, r)
	if !connection_test_state(r).connections.opened {
		connection_test_press(r, 1280, 29)
		testing.expect(t, connection_test_state(r).connections.opened, "open Connections through its hit target")
		connection_test_frame(t, r)
	}
	connection_test_press(r, 270, 170)
	connection_test_frame(t, r)
}

@(private)
connection_test_post :: proc(t: ^testing.T, r: ^Connection_Test_Rig, op: Connection_Op) -> bool {
	connection_test_frame(t, r)
	connection_test_press(r, f64(250 + (int(op) % 5) * 159), f64(205 + (int(op) / 5) * 33))
	return testing.expect_value(t, connection_test_dispatch(t, r), Code.Done)
}

@(private)
connection_test_wait :: proc(t: ^testing.T, r: ^Connection_Test_Rig, phase: Connection_Phase, duration := 12 * time.Second, loc := #caller_location) -> (Connection_View, bool) {
	sampled, worker_present: bool
	last_phase: Connection_Phase
	last_op: Connection_Op
	last_error: sc.Error
	last_serial: u64
	deadline := time.tick_add(time.tick_now(), duration)
	for time.tick_diff(time.tick_now(), deadline) > 0 {
		connection_test_feed(t, r)
		c := r.reader.connections
		view := connection_snapshot(c, connection_profile(&r.reader.last, &r.reader.target))
		if view.phase == phase && (phase != .Done || c.worker == nil) {return view, true}
		sampled = true
		last_phase, last_op, last_error, last_serial = view.phase, view.op, view.error, view.serial
		worker_present = c != nil && c.worker != nil
		time.sleep(15 * time.Millisecond)
	}
	prefix :: "connection screen did not reach the expected phase"
	message: string
	if sampled {
		message = fmt.tprintf("%s (caller line=%d, expected phase=%v, last phase=%v, op=%v, error=%v, serial=%d, worker present=%v)",
			prefix, loc.line, phase, last_phase, last_op, last_error, last_serial, worker_present)
	} else {
		message = fmt.tprintf("%s (caller line=%d, expected phase=%v, no sample)", prefix, loc.line, phase)
	}
	testing.expect(t, false, message)
	return {}, false
}
