#+test
#+build darwin
package settings_screen

import "base:intrinsics"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"
import appmodel "../../appmodel"
import appshell "../../appshell"
import approot "../../approot"
import au "../../authusers"
import users "../../authusers/local"
import json "../../authusers/strictjson"
import lc "../../localconfig"
import lw "../../localweb"
import sc "../../serviceclient"
import wa "../../webauth"
import wd "../../webdevice"
import devices "../../webdevice/local"
import screenfence "../fence"
import screenprofiles "../profiles"
import "../../../tests/native_completion/testbirth"
import auth "../../../tests/web_auth_accounts/authenticator"
import ui "../../../vendor/emaki/odin/gekko/ui"
import window "../../../vendor/emaki/odin/gekko/window"

@(private)
TEST_REF_A :: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
@(private)
TEST_REF_B :: "cccccccccccccccccccccccccccccccc"
@(private)
TEST_REF_TRY :: "dddddddddddddddddddddddddddddddd"
@(private)
TEST_LAUNCH_TOKEN :: "1234567890abcdef1234567890abcdef1234567890abcdef1234567890abcdef"
@(private)
TEST_DELIVERY :: "nk1_0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\n"

@(private)
connection_test_home :: proc(t: ^testing.T) -> (string, bool) {
	base := posix.getenv("TMPDIR")
	resolved: [posix.PATH_MAX]u8
	buf: [posix.PATH_MAX]u8
	if base == nil || posix.realpath(base, &resolved[0]) == nil {return "", false}
	path := fmt.bprintf(buf[:len(buf)-1], "%s/native-connection.XXXXXXXX", string(cstring(&resolved[0])))
	if len(path) >= len(buf)-1 || posix.mkdtemp(&buf[0]) == nil {return "", false}
	home, err := strings.clone(string(cstring(&buf[0])), context.temp_allocator)
	return home, testing.expect(t, err == nil)
}

@(private)
connection_test_profile :: proc(t: ^testing.T, home: string) -> (string, bool) {
	observed: screenprofiles.Observed
	ready := screenprofiles.bootstrap(home, &observed)
	if !testing.expect_value(t, ready, lc.Reason.None) {return "", false}
	root_buf, base_buf: [approot.MAX_PATH]u8
	root, ok := screenprofiles.root(home, root_buf[:])
	if !testing.expect(t, ok) {return "", false}
	loc, reason := lc.catalog_locator(root, screenprofiles.active_name(&observed))
	if !testing.expect_value(t, reason, lc.Catalog_Reason.None) {return "", false}
	base, found := lc.data_root(&loc, base_buf[:])
	if !testing.expect(t, found) {return "", false}
	profile := fmt.tprintf("%s/%s", base, lc.locator_name(&loc))
	cred := fmt.tprintf("%s/credentials", profile)
	if !testing.expect(t, os.mkdir(cred, {.Read_User, .Write_User, .Execute_User}) == nil) {return "", false}
	for ref in ([?]string{TEST_REF_A, TEST_REF_B, TEST_REF_TRY}) {
		err := os.write_entire_file(fmt.tprintf("%s/%s", cred, ref), TEST_DELIVERY, {.Read_User, .Write_User})
		if !testing.expect(t, err == nil) {return "", false}
	}
	return profile, true
}

@(private)
connection_test_approve :: proc(t: ^testing.T, root: string, port: u16, code: [8]u8, user: string, expected := wd.Error.None) -> (id: [43]u8, ok: bool) {
	origin := fmt.tprintf("http://127.0.0.1:%d", port)
	store, opened := devices.open(root, origin, wd.DEFAULT_POLICY)
	if !testing.expect_value(t, opened, wd.Error.None) {return {}, false}
	defer devices.close(store)
	local := code
	approved, _, err := devices.approve_code(store, string(local[:]), user, devices.CLOCK_NOW)
	return approved, testing.expect_value(t, err, expected)
}

@(private)
connection_test_rest :: proc(port: u16, route, headers: string, buf: []u8) -> (string, bool) {
	s, err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = int(port)})
	if err != nil {return "", false}
	defer net.close(s)
	flag: i32 = 1
	if posix.setsockopt(posix.FD(s), posix.SOL_SOCKET, posix.Sock_Option(0x1022), &flag, size_of(flag)) != .OK {return "", false}
	if net.set_blocking(s, false) != nil {return "", false}
	head: [4096]u8
	defer mem.zero_explicit(&head, size_of(head))
	request := fmt.bprintf(head[:], "%s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nConnection: close\r\n%s", route, port, headers)
	fd := posix.FD(s)
	deadline := time.tick_add(time.tick_now(), 3 * time.Second)
	used := 0
	for used < len(request) {
		event := posix.pollfd{fd = fd, events = {.OUT}}
		if time.tick_diff(time.tick_now(), deadline) <= 0 || posix.poll(&event, 1, 30) < 0 {return "", false}
		if .OUT not_in event.revents {continue}
		n := posix.write(fd, raw_data(request[used:]), uint(len(request)) - uint(used))
		if n <= 0 {return "", false}
		used += int(n)
	}
	used = 0
	for used < len(buf) {
		event := posix.pollfd{fd = fd, events = {.IN}}
		if time.tick_diff(time.tick_now(), deadline) <= 0 || posix.poll(&event, 1, 30) < 0 {return "", false}
		if event.revents & {.IN, .HUP} == {} {continue}
		n := posix.read(fd, &buf[used], uint(len(buf)) - uint(used))
		if n < 0 {return "", false}
		if n == 0 {return string(buf[:used]), true}
		used += int(n)
	}
	return "", false
}

@(private)
connection_test_logout_origin :: proc(t: ^testing.T, port: u16, token: string) {
	reply: [4096]u8
	defer mem.zero_explicit(&reply, size_of(reply))
	for headers in ([?]string{"", "Origin: http://127.0.0.1:8787\r\n",
		"Origin: " + CONNECTION_TEST_ORIGIN + "\r\nOrigin: " + CONNECTION_TEST_ORIGIN + "\r\n"}) {
		request: [256]u8
		value := fmt.bprintf(request[:], "%sCookie: noko_session=%s\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{{}}", headers, token)
		raw, ok := connection_test_rest(port, "POST /api/v1/auth/logout", value, reply[:])
		mem.zero_explicit(&request, size_of(request))
		testing.expect(t, ok && strings.has_prefix(raw, "HTTP/1.1 403 ") && strings.contains(raw, "invalid_origin"))
	}
	request: [128]u8
	value := fmt.bprintf(request[:], "Cookie: noko_session=%s\r\n\r\n", token)
	raw, ok := connection_test_rest(port, "GET /api/v1/auth/status", value, reply[:])
	mem.zero_explicit(&request, size_of(request))
	testing.expect(t, ok && strings.contains(raw, `"status":"signed-in","user":"ada"`))
}

@(private)
connection_test_finish_once :: proc(t: ^testing.T, port: u16, owner: au.Id, counter: u32) -> bool {
	head, reply: [4096]u8
	defer {
		mem.zero_explicit(&head, size_of(head))
		mem.zero_explicit(&reply, size_of(reply))
	}
	origin_header :: "Origin: " + CONNECTION_TEST_ORIGIN + "\r\nContent-Type: application/json\r\nContent-Length: "
	started, ok := connection_test_rest(port, "POST /api/v1/auth/login/options", origin_header + "2\r\n\r\n{}", reply[:])
	if !testing.expect(t, ok && strings.has_prefix(started, "HTTP/1.1 200 ")) {return false}
	_, _, body := strings.partition(started, "\r\n\r\n")
	options, parsed := json.parse(body, context.temp_allocator)
	if !testing.expect(t, parsed) {return false}
	ceremony, found := json.text_member(options, "ceremonyID")
	public_key, has_key := json.member(options, "publicKey")
	challenge, has_challenge := json.text_member(public_key, "challenge")
	if !testing.expect(t, found && has_key && has_challenge) {return false}
	challenge_bytes: [wa.CHALLENGE_BYTES]u8
	n, good := wa.base64url_decode(challenge_bytes[:], challenge)
	if !testing.expect(t, good && n == len(challenge_bytes)) {return false}
	out := auth.assert_login({.Ed25519, 4}, CONNECTION_TEST_ORIGIN, challenge_bytes[:], counter, allocator = context.temp_allocator)
	handle := owner
	id, client, authenticator, signature, tag: [256]u8
	id_text, id_ok := wa.base64url_encode(id[:], out.raw_id)
	client_text, client_ok := wa.base64url_encode(client[:], out.client_data)
	authenticator_text, data_ok := wa.base64url_encode(authenticator[:], out.authenticator_data)
	signature_text, sig_ok := wa.base64url_encode(signature[:], out.signature)
	tag_text, tag_ok := wa.base64url_encode(tag[:], handle[:])
	if !testing.expect(t, id_ok && client_ok && data_ok && sig_ok && tag_ok) {return false}
	request: [2048]u8
	defer mem.zero_explicit(&request, size_of(request))
	payload := fmt.bprintf(request[:],
		`{{"ceremonyID":"%s","credential":{{"type":"public-key","id":"%s","rawId":"%s","response":{{"clientDataJSON":"%s","authenticatorData":"%s","signature":"%s","userHandle":"%s"}}}}}}`,
		ceremony, id_text, id_text, client_text, authenticator_text, signature_text, tag_text)
	headers := fmt.bprintf(head[:], "%s%d\r\n\r\n%s", origin_header, len(payload), payload)
	finished, delivered := connection_test_rest(port, "POST /api/v1/auth/login/finish", headers, reply[:])
	if !testing.expect(t, delivered && strings.has_prefix(finished, "HTTP/1.1 200 ") && strings.has_suffix(finished, `{"user":"ada"}`)) {return false}
	after := strings.index(finished, "Set-Cookie: noko_session=")
	if !testing.expect(t, after >= 0 && after + len("Set-Cookie: noko_session=") + 43 < len(finished)) {return false}
	at := after + len("Set-Cookie: noko_session=")
	token: [43]u8
	defer mem.zero_explicit(&token, size_of(token))
	copy(token[:], finished[at:at+43])
	repeated, refused := connection_test_rest(port, "POST /api/v1/auth/login/finish", headers, reply[:])
	if !testing.expect(t, refused && strings.has_prefix(repeated, "HTTP/1.1 410 ") && !strings.contains(repeated, "Set-Cookie:")) {return false}
	logout := fmt.bprintf(head[:], "Cookie: noko_session=%s\r\n%s2\r\n\r\n{{}}", string(token[:]), origin_header)
	cleared, logged_out := connection_test_rest(port, "POST /api/v1/auth/logout", logout, reply[:])
	cookie: [256]u8
	exact, formatted := lw.format_set_cookie(cookie[:], "", CONNECTION_TEST_ORIGIN, true)
	return testing.expect(t, formatted && logged_out && strings.has_prefix(cleared, "HTTP/1.1 200 ") &&
		strings.contains(cleared, fmt.tprintf("Set-Cookie: %s\r\n", exact)))
}

@(private)
connection_test_switch :: proc(t: ^testing.T, home: string, op: lc.Catalog_Op, name: string) -> bool {
	buf: [approot.MAX_PATH]u8
	root, ok := screenprofiles.root(home, buf[:])
	if !testing.expect(t, ok) {return false}
	catalog: lc.Catalog
	reason := lc.catalog_observe(root, &catalog)
	if !testing.expect_value(t, reason, lc.Catalog_Reason.None) {return false}
	input := lc.Catalog_Input{
		op = op, name = name, expected_profile = lc.name_string(&catalog.active), expected_revision = catalog.revision,
	}
	out: lc.Catalog
	return testing.expect_value(t, lc.catalog_change(root, input, &out), lc.Catalog_Reason.None)
}

@(private)
connection_test_unchanged_index :: proc(t: ^testing.T, profile: string, old: []u8) -> bool {
	path := fmt.tprintf("%s/client-index", profile)
	found, err := os.read_entire_file(path, context.temp_allocator)
	defer if err == nil {mem.zero_explicit(raw_data(found), len(found))}
	return testing.expect(t, err == nil && string(found) == string(old), "the prior private index must survive the refusal byte for byte")
}

@(private)
connection_test_submit :: proc(t: ^testing.T, home, profile: string, target: ^sc.Result, launch: ^Connection_Test_Peer) -> bool {
	birth, observed := testbirth.current()
	if !testing.expect(t, observed && birth.sec != 0) {return false}
	binding := &target.entries[0]
	env := [?]string{fmt.tprintf("HOME=%s", home), fmt.tprintf("TMPDIR=%s", home)}
	args := [?]string{CONNECTION_TEST_NOKO, "run", "demo", "--profile-dir", profile, "--selected", "--submit-stdin"}
	runs := fmt.tprintf("%s/runs", profile)
	had_local := os.exists(runs)
	for stale in ([?]bool{true, false}) {
		rev := target.revision - 1 if stale else target.revision
		buf: [512]u8
		defer mem.zero_explicit(&buf, size_of(buf))
		local := binding.instance
		lines := fmt.bprintf(buf[:], "execute-v1 demo http://127.0.0.1:%d/graphql %d %d %d 7\nsaved %s %d http://127.0.0.1:%d/graphql %s %d %d\n%s\n",
			launch.port, birth.pid, birth.sec, birth.usec, sc.name_text_native(&binding.name),
			rev, binding.port, string(local[:]), binding.generation, binding.run, TEST_LAUNCH_TOKEN)
		read_end, write_end, pipe_err := os.pipe()
		if !testing.expect(t, pipe_err == nil) {return false}
		n, sent := os.write(write_end, transmute([]u8)lines)
		write_closed := os.close(write_end)
		if !testing.expect(t, n == len(lines) && sent == nil && write_closed == nil) {
			_ = os.close(read_end)
			return false
		}
		process, spawned := os.process_start({command = args[:], working_dir = home, env = env[:], stdin = read_end})
		read_closed := os.close(read_end)
		if !testing.expect(t, spawned == nil) {return false}
		testing.expect(t, read_closed == nil)
		exited, err := os.process_wait(process, 14 * time.Second)
		if err == os.General_Error.Timeout {
			_ = os.process_kill(process)
			_, _ = os.process_wait(process, 6 * time.Second)
		}
		if !testing.expect(t, err == nil && exited.exited && (exited.exit_code == 0) != stale) {return false}
		count := intrinsics.atomic_load(&launch.reads)
		if !testing.expect_value(t, count, 0 if stale else 1) {return false}
	}
	return testing.expect(t, os.exists(runs) == had_local && intrinsics.atomic_load(&launch.leaked) == 0)
}

@(private)
connection_test_save_use :: proc(t: ^testing.T, rig: ^Connection_Test_Rig) -> bool {
	if !connection_test_post(t, rig, .List) {return false}
	list, ready := connection_test_wait(t, rig, .Done)
	if !ready || !testing.expect_value(t, list.error, sc.Error.None) {return false}
	if !connection_test_post(t, rig, .Save) {return false}
	saved, settled := connection_test_wait(t, rig, .Done)
	if !settled || !testing.expect_value(t, saved.error, sc.Error.None) {return false}
	if !connection_test_post(t, rig, .List) {return false}
	list, ready = connection_test_wait(t, rig, .Done)
	if !ready || !testing.expect_value(t, list.index.count, 1) {return false}
	if !connection_test_post(t, rig, .Use) {return false}
	chosen, used := connection_test_wait(t, rig, .Done)
	return used && testing.expect(t, chosen.error == .None && chosen.detail.entries[0].selected)
}

@(private)
connection_test_disable_user :: proc(t: ^testing.T, account_root, user: string) -> bool {
	store, admitted := users.open(account_root, CONNECTION_TEST_ORIGIN)
	return testing.expect_value(t, admitted, users.Error.None) &&
	       testing.expect_value(t, users.revoke_user(&store, user), users.Error.None)
}

@(private)
connection_test_hold_passkey :: proc(t: ^testing.T, rig: ^Connection_Test_Rig, desk: ^Connection_Test_Desk) -> bool {
	desk.mode = .Hold
	starts, takes := desk.starts, desk.takes
	if !connection_test_post(t, rig, .Passkey) {return false}
	if _, held := connection_test_wait(t, rig, .Passkey); !held {return false}
	connection_test_frame(t, rig)
	return testing.expect(t, desk.starts == starts + 1 && desk.takes == takes && desk.active != 0 &&
		!rig.sh.dirty && !rig.sh.shown_pending, "present one pending prompt and settle the frame")
}

@(private)
Connection_Test_Read :: struct {
	rig: ^Connection_Test_Rig,
	status: appmodel.Read_Status,
	read: bool,
	thread_id: int,
}

@(private)
connection_test_read_once :: proc(probe: ^Connection_Test_Read) {
	probe.thread_id = sync.current_thread_id()
	probe.status, probe.read = connection_test_read(probe.rig)
}

@(private)
connection_test_deliver_passkey :: proc(t: ^testing.T, rig: ^Connection_Test_Rig, desk: ^Connection_Test_Desk) -> bool {
	view := appshell.View{shell = rig.sh}
	revision := appshell.view_revision(&view, ID)
	probe := Connection_Test_Read{rig = rig}
	// lifetime: this call owns the probe and borrows the rig through the join.
	worker := thread.create_and_start_with_poly_data(&probe, connection_test_read_once)
	if !testing.expect(t, worker != nil) {return false}
	thread.destroy(worker)
	if !testing.expect(t, probe.read && probe.status == .Unchanged && probe.thread_id != desk.ui_thread,
		"the separate reader thread must publish nothing while the prompt is held") {return false}
	takes := desk.takes
	desk.queued = desk.active
	_ = appshell.shell_turn({phase = .Live}, rig.sh)
	return testing.expect(t, desk.takes == takes + 1 && desk.active == 0 && !desk.wrong_thread &&
		appshell.view_revision(&view, ID) == revision && !rig.sh.dirty,
		"consume the result on the UI thread with no new snapshot or frame")
}

@(private)
connection_test_retire_passkey :: proc(t: ^testing.T, rig: ^Connection_Test_Rig, desk: ^Connection_Test_Desk, profile: string, prior: []u8) -> bool {
	if !connection_test_hold_passkey(t, rig, desk) {return false}
	closed_ticket := desk.active
	takes, cancels, late := desk.takes, desk.cancels, desk.late
	_ = appshell.shell_turn({phase = .Ended}, rig.sh)
	if !testing.expect(t, desk.cancels == cancels + 1 && !connection_test_state(rig).connections.opened,
		"ending the resident window must cancel the held prompt immediately") {return false}
	deadline := time.tick_add(time.tick_now(), 3 * time.Second)
	for rig.reader.connections.worker != nil && time.tick_diff(time.tick_now(), deadline) > 0 {
		connection_test_feed(t, rig)
		time.sleep(10 * time.Millisecond)
	}
	if !testing.expect(t, rig.reader.connections.worker == nil, "close must settle before the ceremony deadline") {return false}

	short: Connection_Test_Peer
	if !testing.expect(t, connection_test_peer_open(&short, "", short_passkey = true)) {return false}
	defer connection_test_peer_close(&short)
	auth_port, auth_pid := desk.auth_port, desk.auth_pid
	desk.auth_port, desk.auth_pid = short.port, int(posix.getpid())
	defer {desk.auth_port, desk.auth_pid = auth_port, auth_pid}
	connection_test_fields(t, rig)
	if !connection_test_hold_passkey(t, rig, desk) {return false}
	timeout_ticket := desk.active
	desk.mode, desk.queued = .Cancel, closed_ticket
	_ = appshell.shell_turn({phase = .Live}, rig.sh)
	if !testing.expect(t, desk.active == timeout_ticket && desk.late == late + 1 && desk.takes == takes,
		"a cancellation callback from the closed window cannot answer the new prompt") {return false}
	expired, done := connection_test_wait(t, rig, .Done, 5 * time.Second)
	if !done || !testing.expect(t, expired.error == .Denied && desk.cancels == cancels + 2 && desk.active == 0,
		"the advertised ceremony deadline retires the held prompt") {return false}
	desk.queued = timeout_ticket
	_ = appshell.shell_turn({phase = .Live}, rig.sh)
	return testing.expect(t, desk.late == late + 2 && desk.takes == takes && !desk.wrong_thread &&
		intrinsics.atomic_load(&short.reads) == 2, "late callbacks must send no finish request") &&
		connection_test_unchanged_index(t, profile, prior)
}

@(private = "file")
pending_view :: proc(r: ^Connection_Test_Rig) -> appshell.View {
	return {shell = r.sh, area = {200, 0, 1180, 840}, theme = &r.sh.theme,
		selection = r.sh.selection, generation = r.sh.generation}
}

@(private = "file")
pending_event :: proc(r: ^Connection_Test_Rig, e: appshell.Event) -> bool {
	v := pending_view(r)
	changed := SCREEN.event(r.sh.states[0], &v, e)
	if changed {r.sh.dirty = true}
	return changed
}

@(private = "file")
pending_target :: proc(r: ^Connection_Test_Rig, kind: u8, key: u64 = 0) -> (target: appshell.Target, rect: ui.Rect, count: int) {
	for command in ui.window_commands(&r.sh.scene) {
		id := u64(command.id)
		if command.kind != .Target || u8(id >> 56) != kind {continue}
		found := id & appshell.MAX_TARGET_KEY
		if key != 0 && found != key {continue}
		target, rect = {kind, found}, command.rect
		count += 1
	}
	return
}

@(private = "file")
pending_press :: proc(t: ^testing.T, r: ^Connection_Test_Rig, kind: u8, key: u64 = 0) -> bool {
	_, rect, count := pending_target(r, kind, key)
	if !testing.expect_value(t, count, 1) {return false}
	connection_test_press(r, f64(rect.left + rect.width/2), f64(rect.top + rect.height/2))
	return true
}

@(private = "file")
pending_round_trip :: proc(t: ^testing.T, r: ^Connection_Test_Rig) -> bool {
	queued, issued := r.hub.queued, r.hub.next_ticket
	if !pending_press(t, r, CONNECTIONS_OPEN) ||
	   !testing.expect(t, connection_test_state(r).connections.opened, "Connections opens on the eligible frame") {return false}
	connection_test_capture(t, r)
	if !pending_press(t, r, CONNECTIONS_BACK) {return false}
	connection_test_capture(t, r)
	return testing.expect(t, !connection_test_state(r).connections.opened && r.hub.queued == queued &&
		r.hub.next_ticket == issued, "opening and going Back posts nothing")
}

@(private = "file")
pending_refused :: proc(t: ^testing.T, r: ^Connection_Test_Rig, target: appshell.Target, blocker: string) -> bool {
	s := connection_test_state(r)
	c := (^Connections)(appmodel.hub_env(r.hub).connections)
	profile, action, issued := s.connections.profile, s.connections.action_ticket, r.hub.next_ticket
	counter, queued := c.counter, r.hub.queued
	desk := (^Connection_Test_Desk)(r.sh.desk.user)
	starts := desk.starts
	_, _, count := pending_target(r, CONNECTIONS_OPEN)
	absent := testing.expect(t, count == 0, blocker)
	v := pending_view(r)
	presented := testing.expect(t, appshell.view_presented(&v), "test the retained click on a presented frame")
	connection_test_press(r, 1280, 29)
	rejected := testing.expect(t, !pending_event(r, {kind = .Click, target = target}), blocker)
	quiet := testing.expect(t, !s.connections.opened && s.connections.profile == profile &&
		s.connections.action_ticket == action && !s.connections.editing &&
		r.hub.next_ticket == issued && r.hub.queued == queued && c.counter == counter && desk.starts == starts,
		"refusal changes no connection state and starts no action or passkey")
	return absent && presented && rejected && quiet
}

@(private = "file")
pending_color_shown :: proc(t: ^testing.T, r: ^Connection_Test_Rig, loc: ^lc.Locator, color: lc.Color, revision: u64) -> bool {
	v := pending_view(r)
	data, ready := data_of(&v)
	stored, reason := lc.inspect(loc)
	note := false
	for label in r.sh.frame.labels[:r.sh.frame.label_count] {
		if label.text == "Colors changed." {note = true}
	}
	return testing.expect(t, ready && data.profiles.color == color && data.profiles.settings_revision == revision &&
		reason == .None && stored.color == color && stored.revision == revision && note,
		"the frame and the same profile show exactly one persisted color change")
}

@(private = "file")
pending_colors :: proc(t: ^testing.T, r: ^Connection_Test_Rig, loc: ^lc.Locator, revision: u64) -> bool {
	s := connection_test_state(r)
	old, _, count := pending_target(r, CONNECTIONS_OPEN)
	if !testing.expect(t, count == 1 && old.key != 0) {return false}
	connection_test_press(r, 1280, 29)
	if !testing.expect(t, s.connections.opened) {return false}
	connection_test_capture(t, r)
	if !pending_press(t, r, CONNECTIONS_BACK) {return false}
	connection_test_capture(t, r)
	if !testing.expect(t, !s.connections.opened && r.hub.next_ticket == 0) {return false}

	connection_test_press(r, 680, 86)
	dark := s.write_ticket
	if !testing.expect(t, dark != 0 && r.hub.queued == 1 && s.write_verb == VERB_COLOR) {return false}
	connection_test_press(r, 1280, 29)
	if !testing.expect(t, !s.connections.opened, "the dirty frame cannot open Connections") {return false}
	connection_test_frame(t, r)
	v := pending_view(r)
	data, ready := data_of(&v)
	if !testing.expect(t, ready && screenfence.key_make(data.stamp, 0) == old.key) {return false}
	if !pending_refused(t, r, old, "the current frame must exclude Connections while Dark is queued") ||
	   !testing.expect(t, s.write_ticket == dark && r.hub.queued == 1) {return false}
	if !testing.expect_value(t, connection_test_dispatch(t, r), Code.Done) {return false}
	_ = appshell.shell_turn({phase = .Live}, r.sh)
	connection_test_capture(t, r)
	connection_test_press(r, 576, 86)
	if !testing.expect(t, s.write_ticket == dark && s.write_answered && appshell.view_acted(&v) < dark &&
		string(s.note[:s.note_n]) == "Colors changed." && r.hub.queued == 0) ||
	   !pending_refused(t, r, old, "the outcome alone cannot release entry before readback") {return false}
	connection_test_frame(t, r)
	if !testing.expect(t, s.write_ticket == 0 && !s.write_answered) ||
	   !pending_color_shown(t, r, loc, .Dark, revision + 1) {return false}
	fresh, _, open_count := pending_target(r, CONNECTIONS_OPEN)
	if !testing.expect(t, open_count == 1 && fresh.key != old.key &&
		!pending_event(r, {kind = .Click, target = old}), "the old profile key is stale on an eligible frame") ||
	   !pending_round_trip(t, r) {return false}

	connection_test_press(r, 576, 86)
	light := s.write_ticket
	connection_test_press(r, 576, 86)
	if !testing.expect(t, light > dark && s.write_ticket == light && r.hub.queued == 1) ||
	   !testing.expect_value(t, connection_test_dispatch(t, r), Code.Done) {return false}
	// This turn delivers the covering Data before the Outcome.
	connection_test_frame(t, r)
	if !testing.expect(t, s.write_ticket == 0 && !s.write_answered && r.hub.queued == 0 && r.hub.outcome_count == 0) ||
	   !pending_color_shown(t, r, loc, .Light, revision + 2) || !pending_round_trip(t, r) {return false}
	connection_test_frame(t, r)
	_, _, new_count := pending_target(r, KIND_NEW)
	return testing.expect(t, new_count == 1 && r.hub.next_ticket == light) &&
		pending_color_shown(t, r, loc, .Light, revision + 2)
}

// Controlled completions for commands whose services are absent in this rig.
// The real Dark, Light and Create dispatches use connection_test_dispatch.
@(private = "file")
pending_finish :: proc(t: ^testing.T, r: ^Connection_Test_Rig, ticket: u64, code: Code) -> bool {
	action, ok := appmodel.hub_begin_action(r.hub)
	if !testing.expect(t, ok) {return false}
	appmodel.hub_finish_action(r.hub, action, u8(code))
	return testing.expect(t, action.ticket == ticket && ticket != 0)
}

@(private = "file")
pending_publish_health :: proc(t: ^testing.T, r: ^Connection_Test_Rig, status: appmodel.Read_Status) -> bool {
	snapshot, draft, ok := appmodel.snapshot_begin(r.hub)
	if !testing.expect(t, ok) {return false}
	problem: appmodel.Problem
	if status == .Failed {appmodel.problem_set(&problem, "Settings read failed.")}
	appmodel.read_complete(r.hub, 0, snapshot, draft, status, problem)
	_ = appshell.shell_turn({phase = .Live}, r.sh)
	connection_test_capture(t, r)
	return true
}

@(private = "file")
pending_full :: proc(t: ^testing.T, r: ^Connection_Test_Rig) -> bool {
	for _ in 0 ..< appmodel.MAX_ACTIONS {
		_, posted := appmodel.hub_post(r.hub, 0, 0, 0)
		if !testing.expect(t, posted) {return false}
	}
	return true
}

@(private = "file")
pending_drain :: proc(t: ^testing.T, r: ^Connection_Test_Rig) -> bool {
	for _ in 0 ..< appmodel.MAX_ACTIONS {
		action, ok := appmodel.hub_begin_action(r.hub)
		if !testing.expect(t, ok) {return false}
		appmodel.hub_finish_action(r.hub, action, u8(Code.Refused))
	}
	_ = appshell.shell_turn({phase = .Live}, r.sh)
	connection_test_capture(t, r)
	return testing.expect(t, r.hub.queued == 0 && r.hub.outcome_count == 0)
}

@(private = "file")
pending_write_refusals :: proc(t: ^testing.T, r: ^Connection_Test_Rig) -> bool {
	s := connection_test_state(r)
	entry, _, _ := pending_target(r, CONNECTIONS_OPEN)
	for code in ([?]Code{.Stale, .Failed, .Busy}) {
		connection_test_press(r, 680, 86)
		ticket := s.write_ticket
		connection_test_frame(t, r) // Read while the action is still queued.
		if !pending_finish(t, r, ticket, code) {return false}
		_ = appshell.shell_turn({phase = .Live}, r.sh)
		connection_test_capture(t, r)
		v := pending_view(r)
		if !testing.expect(t, s.write_ticket == ticket && s.write_answered && appshell.view_acted(&v) < ticket) ||
		   !pending_refused(t, r, entry, "a refused write still needs its covering read") {return false}
		if code == .Stale &&
		   !testing.expect(t, string(s.note[:s.note_n]) == "The settings changed. Look again and repeat.") {return false}
		if !pending_publish_health(t, r, .Failed if code == .Failed else .Unchanged) ||
		   !testing.expect(t, s.write_ticket == 0 && !s.write_answered) || !pending_round_trip(t, r) {return false}
		connection_test_frame(t, r)
	}
	if !pending_full(t, r) {return false}
	connection_test_press(r, 680, 86)
	connection_test_capture(t, r)
	return testing.expect(t, s.write_ticket == 0 && r.hub.queued == appmodel.MAX_ACTIONS &&
		string(s.note[:s.note_n]) == "Too many requests are waiting. Try again.") &&
		pending_round_trip(t, r) && pending_drain(t, r)
}

@(private = "file")
pending_worker_and_local :: proc(t: ^testing.T, r: ^Connection_Test_Rig) -> bool {
	s := connection_test_state(r)
	entry, _, _ := pending_target(r, CONNECTIONS_OPEN)
	for code in ([?]Code{.Done, .Uncertain, .Failed}) {
		worker, posted := appmodel.hub_post(r.hub, 0, VERB_WORKERS, 0)
		if !testing.expect(t, posted) {return false}
		s.workers_ticket = worker
		r.sh.dirty = true
		connection_test_capture(t, r)
		if !pending_refused(t, r, entry, "an outstanding worker command blocks entry by itself") {return false}
		if code == .Done {
			connection_test_press(r, 680, 86)
			if !testing.expect(t, s.write_ticket > worker && r.hub.queued == 2) {return false}
		}
		if !pending_finish(t, r, worker, code) {return false}
		_ = appshell.shell_turn({phase = .Live}, r.sh)
		connection_test_capture(t, r)
		if code != .Failed {
			if !pending_publish_health(t, r, .Failed) ||
			   !testing.expect(t, s.workers_ticket == worker && s.workers_answered) ||
			   !pending_refused(t, r, entry, "worker readback requires a healthy publication") {return false}
			connection_test_frame(t, r)
		}
		if !testing.expect(t, s.workers_ticket == 0 && !s.workers_answered) {return false}
		if code == .Done {
			if !pending_refused(t, r, entry, "worker settlement leaves the independent write pending") ||
			   !pending_finish(t, r, s.write_ticket, .Failed) {return false}
			connection_test_frame(t, r)
		}
		if !pending_round_trip(t, r) {return false}
	}

	if !pending_snapshot(t, r, proc(data: ^Data) {
		data.workers.fault, data.workers.profile[0], data.workers.profile_n = .None, 'x', 1
		data.workers.view = {phase = .Running, enabled = true, count = 1, live = 1}
		data.local.enabled, data.local.available = true, true
		data.local.observed[0].outcome.state, data.local.observed[0].busy = .Committed, true
		data.local.observed[1].outcome.state = .Failed
	}) || !pending_round_trip(t, r) {return false}
	for verb in ([?]u8{LOCAL_START, LOCAL_STOP, LOCAL_OPEN}) {
		ticket, posted := appmodel.hub_post(r.hub, 0, verb, 0)
		if !testing.expect(t, posted) {return false}
		s.local_ticket, s.local_verb = ticket, verb
		r.sh.dirty = true
		connection_test_capture(t, r)
		_ = pending_event(r, {kind = .Outcome, outcome = {ticket = ticket, section = 1, code = u8(Code.Failed)}})
		_ = pending_event(r, {kind = .Outcome, outcome = {ticket = ticket + 1, code = u8(Code.Failed)}})
		connection_test_capture(t, r)
		if !testing.expect(t, s.local_ticket == ticket) ||
		   !pending_refused(t, r, entry, "foreign outcomes cannot release Local Work") ||
		   !pending_finish(t, r, ticket, .Failed) {return false}
		_ = appshell.shell_turn({phase = .Live}, r.sh)
		connection_test_capture(t, r)
		if !testing.expect(t, s.local_ticket == 0) || !pending_round_trip(t, r) {return false}
	}
	return true
}

@(private = "file")
pending_create_and_remove :: proc(t: ^testing.T, r: ^Connection_Test_Rig) -> bool {
	s := connection_test_state(r)
	entry, _, _ := pending_target(r, CONNECTIONS_OPEN)
	if !pending_press(t, r, KIND_NEW) {return false}
	connection_test_capture(t, r)
	if !testing.expect(t, s.creation.editor != 0 && s.confirm.phase == .Idle) ||
	   !pending_refused(t, r, entry, "the New editor owns entry even with idle confirmation") ||
	   !pending_press(t, r, KIND_CANCEL_DRAFT) {return false}
	connection_test_capture(t, r)
	if !pending_round_trip(t, r) || !pending_press(t, r, KIND_NEW) {return false}
	connection_test_capture(t, r)
	if !pending_press(t, r, KIND_BYTE, screenfence.key_make(s.creation.editor, 22)) {return false} // "w"
	connection_test_capture(t, r)
	if !pending_press(t, r, KIND_REVIEW) ||
	   !testing.expect(t, s.confirm.phase == .Armed && !pending_event(r, {kind = .Click, target = entry})) {return false}
	connection_test_capture(t, r)
	if !testing.expect(t, s.confirm.phase == .Ready) ||
	   !pending_refused(t, r, entry, "a presented creation confirmation blocks entry") ||
	   !pending_press(t, r, KIND_YES_CREATE) {return false}
	connection_test_capture(t, r)
	create := s.creation.ticket
	if !testing.expect(t, s.confirm.phase == .Sent && create != 0 && r.hub.queued == 1) ||
	   !pending_refused(t, r, entry, "a sent creation blocks entry") ||
	   !testing.expect_value(t, connection_test_dispatch(t, r), Code.Done) {return false}
	_ = appshell.shell_turn({phase = .Live}, r.sh)
	connection_test_capture(t, r)
	if !testing.expect(t, s.confirm.phase == .Idle && s.creation.ticket == create && s.creation.answered) ||
	   !pending_refused(t, r, entry, "answered creation still needs matching readback") {return false}
	if !pending_publish_health(t, r, .Unchanged) ||
	   !testing.expect(t, s.creation.ticket == create && s.creation.answered) ||
	   !pending_refused(t, r, entry, "a covering publication without the creation marker cannot release entry") {return false}
	connection_test_frame(t, r)
	v := pending_view(r)
	data, ready := data_of(&v)
	if !testing.expect(t, ready && data.creation.ticket == create && data.creation.match &&
		s.creation.ticket == 0 && data.profiles.count == 2 && s.confirm.phase == .Idle) {return false}
	other := 1 - data.profiles.active
	if !pending_round_trip(t, r) {return false}
	entry, _, _ = pending_target(r, CONNECTIONS_OPEN)
	if !pending_press(t, r, KIND_ROW, screenfence.key_make(entry.key >> screenfence.INDEX_BITS, other)) {return false}
	connection_test_capture(t, r)
	if !pending_press(t, r, KIND_USE) {return false}
	connection_test_capture(t, r)
	use := s.write_ticket
	if !testing.expect(t, use != 0 && s.write_verb == VERB_USE) ||
	   !pending_refused(t, r, entry, "Use owns the write ticket") ||
	   !pending_finish(t, r, use, .Failed) {return false}
	connection_test_frame(t, r)
	_, _, use_count := pending_target(r, KIND_USE)
	if !testing.expect(t, use_count == 1 && s.write_ticket == 0) || !pending_round_trip(t, r) {return false}

	for cancel in ([?]appshell.Event{{kind = .Key, key = window.KEY_ESCAPE}, {kind = .Hidden}}) {
		if !pending_press(t, r, KIND_REMOVE) ||
		   !testing.expect(t, s.confirm.phase == .Armed && !pending_event(r, {kind = .Click, target = entry})) {return false}
		connection_test_capture(t, r)
		if !testing.expect(t, s.confirm.phase == .Ready) ||
		   !pending_refused(t, r, entry, "Remove blocks entry without a write ticket") ||
		   !testing.expect(t, pending_event(r, cancel)) {return false}
		connection_test_capture(t, r)
		if !pending_round_trip(t, r) {return false}
	}
	if !pending_press(t, r, KIND_REMOVE) {return false}
	connection_test_capture(t, r)
	if !pending_press(t, r, KIND_YES) {return false}
	remove := s.confirm.ticket
	_ = pending_event(r, {kind = .Hidden})
	connection_test_capture(t, r)
	if !testing.expect(t, s.confirm.phase == .Sent && remove != 0) ||
	   !pending_refused(t, r, entry, "hiding cannot release a sent Remove") ||
	   !pending_finish(t, r, remove, .Failed) {return false}
	_ = appshell.shell_turn({phase = .Live}, r.sh)
	connection_test_capture(t, r)
	if !testing.expect(t, s.confirm.phase == .Idle) || !pending_round_trip(t, r) {return false}

	if !pending_press(t, r, KIND_REMOVE) {return false}
	connection_test_capture(t, r)
	if !pending_full(t, r) || !pending_press(t, r, KIND_YES) {return false}
	connection_test_capture(t, r)
	return testing.expect(t, s.confirm.phase == .Idle && r.hub.queued == appmodel.MAX_ACTIONS) &&
		pending_round_trip(t, r) && pending_drain(t, r)
}

@(private = "file")
pending_snapshot :: proc(t: ^testing.T, r: ^Connection_Test_Rig, edit: proc(data: ^Data)) -> bool {
	v := pending_view(r)
	current, ready := data_of(&v)
	if !testing.expect(t, ready) {return false}
	snapshot, draft, opened := appmodel.snapshot_begin(r.hub)
	if !testing.expect(t, opened) {return false}
	data, made := appmodel.draft_new(&draft, Data)
	if !testing.expect(t, made) {
		appmodel.read_complete(r.hub, 0, snapshot, draft, .Failed, {})
		return false
	}
	data^ = current^
	edit(data)
	appmodel.read_complete(r.hub, 0, snapshot, draft, .Published, {})
	_ = appshell.shell_turn({phase = .Live}, r.sh)
	connection_test_capture(t, r)
	return true
}

@(private = "file")
pending_entry_guards :: proc(t: ^testing.T, r: ^Connection_Test_Rig) -> bool {
	entry, _, _ := pending_target(r, CONNECTIONS_OPEN)
	r.sh.shown_pending = true
	unshown := !pending_event(r, {kind = .Click, target = entry})
	r.sh.shown_pending = false
	v := pending_view(r)
	v.selection.selection_generation += 1
	old_selection := SCREEN.event(r.sh.states[0], &v, {kind = .Click, target = entry})
	if !testing.expect(t, unshown && !old_selection && !pending_event(r, {kind = .Click, target = {CONNECTIONS_OPEN, 0}}),
		"an unshown frame, old selection and invalid key cannot enter") {return false}
	connections := r.reader.connections
	r.reader.connections = nil
	connection_test_frame(t, r)
	refused := pending_refused(t, r, entry, "a snapshot without Connections service cannot enter")
	r.reader.connections = connections
	connection_test_frame(t, r)
	if !refused || !pending_round_trip(t, r) {return false}
	if !pending_snapshot(t, r, proc(data: ^Data) {data.connections.available = false}) ||
	   !pending_refused(t, r, entry, "an unavailable active profile cannot enter") {return false}
	return pending_snapshot(t, r, proc(data: ^Data) {data.stamp, data.connections.available = 0, true}) &&
		pending_refused(t, r, {CONNECTIONS_OPEN, 0}, "a zero profile stamp cannot expose or accept a zero-key target")
}

@(private = "file")
connection_test_pending_actions :: proc(t: ^testing.T) -> bool {
	home, made := connection_test_home(t)
	if !testing.expect(t, made, "use a private coordinator TMPDIR") {return false}
	observed: screenprofiles.Observed
	if !testing.expect_value(t, screenprofiles.bootstrap(home, &observed), lc.Reason.None) {return false}
	screenprofiles.observe(home, &observed)
	if !testing.expect(t, observed.state == .Ready) {return false}
	root_buf: [approot.MAX_PATH]u8
	root, rooted := screenprofiles.root(home, root_buf[:])
	if !testing.expect(t, rooted) {return false}
	loc, located := lc.catalog_locator(root, screenprofiles.active_name(&observed))
	if !testing.expect(t, located == .None && loc.valid, "the observed active profile has a valid locator") {return false}
	before, inspected := lc.inspect(&loc)
	if !testing.expect(t, inspected == .None && (before.color == .System || before.color == .Unset)) {return false}
	c := connections_open(home, context.allocator)
	if !testing.expect(t, c != nil) {return false}
	rig: Connection_Test_Rig
	fake: Connection_Test_Desk
	if !testing.expect(t, connection_test_rig(&rig, c, &fake)) {connections_close(c); return false}
	defer {
		connections_close(c)
		connection_test_close_rig(&rig)
	}

	connection_test_capture(t, &rig)
	if !pending_refused(t, &rig, {CONNECTIONS_OPEN, screenfence.key_make(1, 0)}, "missing Settings data cannot enter") {return false}
	connection_test_frame(t, &rig)
	v := pending_view(&rig)
	data, ready := data_of(&v)
	if !testing.expect(t, ready && data.profiles.state == .Ready && data.profiles.has_settings &&
		(data.profiles.color == .System || data.profiles.color == .Unset) && data.connections.available &&
		data.connections.profile.name == observed.catalog.active, "the mounted profile starts in logical System") {return false}
	return pending_colors(t, &rig, &loc, before.revision) && pending_write_refusals(t, &rig) &&
		pending_create_and_remove(t, &rig) && pending_worker_and_local(t, &rig) && pending_entry_guards(t, &rig)
}

when CONNECTION_TEST_NOKO != "" {
	@(test)
	native_connections_mounted_journey :: proc(t: ^testing.T) {
		if !connection_test_pending_actions(t) {return}
		home, made := connection_test_home(t)
		if !testing.expect(t, made, "use a private coordinator TMPDIR") {return}
		profile, configured := connection_test_profile(t, home)
		if !configured {return}
		account_root, device_root := fmt.tprintf("%s/accounts", home), fmt.tprintf("%s/devices", home)
		for path in ([?]string{account_root, device_root}) {
			if !testing.expect(t, os.mkdir(path, {.Read_User, .Write_User, .Execute_User}) == nil) {return}
		}
		user, enrolled := connection_test_user(t, account_root, "ada", 4)
		if !enrolled {return}
		if _, good := connection_test_user(t, account_root, "lin", 5); !good {return}
		host: Connection_Test_Host
		defer connection_test_account_close(t, &host)
		if !connection_test_account_start(t, home, account_root, device_root, &host) {return}
		a, b: Connection_Test_Peer
		if !testing.expect(t, connection_test_peer_open(&a, "succeeded")) {return}
		defer connection_test_peer_close(&a)
		if !testing.expect(t, connection_test_peer_open(&b, "failed")) {return}
		defer connection_test_peer_close(&b)
		c := connections_open(home, context.allocator)
		if !testing.expect(t, c != nil) {return}
		fake := Connection_Test_Desk{
			origin = CONNECTION_TEST_ORIGIN, service_port = a.port, auth_port = host.port,
			auth_pid = host.process.pid, reference = TEST_REF_A, expected = "ada", name = "peer-a", user_handle = user, counter = 2,
		}
		defer mem.zero_explicit(&fake.request, size_of(fake.request))
		rig: Connection_Test_Rig
		if !testing.expect(t, connection_test_rig(&rig, c, &fake)) {connections_close(c); return}
		defer {
			connections_close(c)
			connection_test_close_rig(&rig)
		}

		// A canonical but mismatched independent origin reaches only preflight.
		for origin in ([?]string{"", "http://127.0.0.1:8787", "http://LOCALHOST:8787", "http://localhost:8788"}) {
			fake.origin = origin
			connection_test_fields(t, &rig)
			for op in ([?]Connection_Op{.Device, .Passkey}) {
				if !connection_test_post(t, &rig, op) {return}
				refused, done := connection_test_wait(t, &rig, .Done)
				if !done || !testing.expect(t, refused.error != .None && refused.code == {} && fake.starts == 0) {return}
			}
		}
		if !connection_count_rows(t, device_root, "device_auth.sqlite", "SELECT count(*) FROM device_starts", 0) {return}
		fake.origin = CONNECTION_TEST_ORIGIN
		connection_test_fields(t, &rig)
		if !connection_test_post(t, &rig, .Device) {return}
		pending, waiting := connection_test_wait(t, &rig, .Device)
		if !waiting {return}
		// Cross the first five-second poll and then cancel through the screen.
		time.sleep(5200 * time.Millisecond)
		connection_test_frame(t, &rig)
		connection_test_press(&rig, 520, 170)
		cancelled, done := connection_test_wait(t, &rig, .Done)
		if !done || !testing.expect_value(t, cancelled.error, sc.Error.Stale) {return}
		if _, denied := connection_test_approve(t, device_root, host.port, pending.code, "ada", .Expired); !denied {return}
		session_a := fmt.tprintf("%s/session-%s", profile, TEST_REF_A)
		testing.expect(t, !os.exists(session_a))

		if !connection_test_post(t, &rig, .Device) {return}
		pending, waiting = connection_test_wait(t, &rig, .Device)
		if !waiting {return}
		if _, approved := connection_test_approve(t, device_root, host.port, pending.code, "lin"); !approved {return}
		mismatch, rejected := connection_test_wait(t, &rig, .Done)
		if !rejected || !testing.expect(t, mismatch.error == .Denied && mismatch.cleanup == .Confirmed && !os.exists(session_a)) {return}

		if !connection_count_rows(t, account_root, "sessions.db", "SELECT count(*) FROM web_auth_sessions", 0) {return}
		if !connection_test_post(t, &rig, .Device) {return}
		pending, waiting = connection_test_wait(t, &rig, .Device)
		if !waiting {return}
		if _, approved := connection_test_approve(t, device_root, host.port, pending.code, "lin"); !approved {return}
		if !connection_test_disable_user(t, account_root, "lin") {return}
		disabled, refused := connection_test_wait(t, &rig, .Done)
		if !refused || !testing.expect(t, disabled.error == .Denied && !os.exists(session_a)) {return}

		// Two real screen controllers collect on the same profile and
		// reference. The private writer may install only one of them.
		second := connections_open(home, context.allocator)
		if !testing.expect(t, second != nil) {return}
		rival_fake := fake
		rival: Connection_Test_Rig
		if !testing.expect(t, connection_test_rig(&rival, second, &rival_fake)) {connections_close(second); return}
		defer {
			connections_close(second)
			connection_test_close_rig(&rival)
		}
		connection_test_fields(t, &rival)
		if !connection_test_post(t, &rig, .Device) || !connection_test_post(t, &rival, .Device) {return}
		pending, waiting = connection_test_wait(t, &rig, .Device)
		if !waiting {return}
		other_code, other_waiting := connection_test_wait(t, &rival, .Device)
		if !other_waiting {return}
		device_a, approved := connection_test_approve(t, device_root, host.port, pending.code, "ada")
		if !approved {return}
		device_other, approved_other := connection_test_approve(t, device_root, host.port, other_code.code, "ada")
		if !approved_other {return}
		device, settled := connection_test_wait(t, &rig, .Done)
		other, other_settled := connection_test_wait(t, &rival, .Done)
		if !settled || !other_settled || !testing.expect(t, (device.error == .None) != (other.error == .None)) {return}
		if other.error == .None {device_a = device_other}
		if !connection_test_post(t, &rig, .Direct) {return}
		direct, read := connection_test_wait(t, &rig, .Done)
		if !read || !testing.expect(t, direct.error == .None && direct.detail.facts.cause == .Succeeded && !direct.detail.entries[0].selected) {return}
		first, opened := os.read_entire_file(session_a, context.temp_allocator)
		if !testing.expect(t, opened == nil && len(first) >= 43) {return}
		defer mem.zero_explicit(raw_data(first), len(first))
		connection_test_logout_origin(t, host.port, string(first[:43]))

		fake.service_port, fake.reference, fake.name = b.port, TEST_REF_B, "peer-b"
		connection_test_fields(t, &rig)
		for mode in ([?]type_of(fake.mode){.Wrong_Origin, .Bad_Signature}) {
			fake.mode = mode
			if !connection_test_post(t, &rig, .Passkey) {return}
			refused, ended := connection_test_wait(t, &rig, .Done)
			if !ended || !testing.expect(t, refused.error != .None) {return}
		}
		if !connection_test_hold_passkey(t, &rig, &fake) {return}
		fake.mode = .Cancel
		if !connection_test_deliver_passkey(t, &rig, &fake) {return}
		cancelled_prompt, prompt_done := connection_test_wait(t, &rig, .Done, 3 * time.Second)
		if !prompt_done || !testing.expect_value(t, cancelled_prompt.error, sc.Error.Denied) {return}
		fake.mode, fake.counter = .Good, 1
		if !connection_test_post(t, &rig, .Passkey) {return}
		stale, finished := connection_test_wait(t, &rig, .Done)
		if !finished || !testing.expect(t, stale.error != .None) {return}

		session_count, counted := connection_rows(t, account_root, "sessions.db", "SELECT count(*) FROM web_auth_sessions")
		if !counted || !testing.expect(t, session_count >= 1 && session_count <= 2) {return}

		// Hold a real server challenge at the Desk boundary and switch the
		// local profile through the catalog's normal writer.
		prior, index_error := os.read_entire_file(fmt.tprintf("%s/client-index", profile), context.temp_allocator)
		if !testing.expect(t, index_error == nil) {return}
		defer mem.zero_explicit(raw_data(prior), len(prior))
		if !connection_test_switch(t, home, .Create, "other") {return}
		connection_test_fields(t, &rig)
		fake.counter = 2
		before_cancel := fake.cancels
		if !connection_test_hold_passkey(t, &rig, &fake) {return}
		before_take := fake.takes
		if !connection_test_switch(t, home, .Switch, "other") {return}
		fake.mode, fake.queued = .Good, fake.active
		connection_test_frame(t, &rig)
		if !testing.expect(t, fake.cancels == before_cancel + 1 && fake.takes == before_take &&
			!connection_test_state(&rig).connections.opened) {return}
		if !connection_test_unchanged_index(t, profile, prior) {return}
		if !connection_test_switch(t, home, .Switch, "default") {return}
		deadline := time.tick_add(time.tick_now(), 6 * time.Second)
		for c.worker != nil && time.tick_diff(time.tick_now(), deadline) > 0 {
			connection_test_feed(t, &rig)
			time.sleep(10 * time.Millisecond)
		}
		if !testing.expect(t, c.worker == nil) {return}
		connection_test_fields(t, &rig)
		if !connection_test_retire_passkey(t, &rig, &fake, profile, prior) {return}
		connection_test_fields(t, &rig)
		fake.mode = .Good

		fake.counter = 2
		intrinsics.atomic_store(&b.denied, true)
		if !connection_test_post(t, &rig, .Passkey) {return}
		discarded, discarded_done := connection_test_wait(t, &rig, .Done)
		if !discarded_done || !testing.expect(t, discarded.error != .None && discarded.cleanup == .Confirmed) {return}
		testing.expect(t, !os.exists(fmt.tprintf("%s/session-%s", profile, TEST_REF_B)))

		if !connection_count_rows(t, account_root, "sessions.db", "SELECT count(*) FROM web_auth_sessions", session_count) {return}
		fake.counter = 3
		intrinsics.atomic_store(&b.denied, false)
		if !connection_test_hold_passkey(t, &rig, &fake) {return}
		fake.mode = .Good
		if !connection_test_deliver_passkey(t, &rig, &fake) {return}
		passkey, passkey_done := connection_test_wait(t, &rig, .Done)
		if !passkey_done || !testing.expect(t, passkey.error == .None && passkey.detail.facts.cause == .Failed) {return}
		if !connection_test_finish_once(t, host.port, user, 4) {return}

		// Hold A's managed reply while B changes the shared index. The old
		// Direct result must be retired when the held peer releases it.
		// The rival's previous form belongs to the old selection generation.
		// Even switching back to the same profile requires a new selection.
		connection_test_frame(t, &rival)
		if !testing.expect(t, !connection_test_state(&rival).connections.opened) {return}
		connection_test_fields(t, &rival)
		reads_a := intrinsics.atomic_load(&a.reads)
		intrinsics.atomic_store(&a.hold, true)
		defer intrinsics.atomic_store(&a.hold, false)
		if !connection_test_post(t, &rival, .Direct) {return}
		hold_deadline := time.tick_add(time.tick_now(), 3 * time.Second)
		for intrinsics.atomic_load(&a.reads) == reads_a && time.tick_diff(time.tick_now(), hold_deadline) > 0 {
			time.sleep(5 * time.Millisecond)
		}
		if !testing.expect(t, intrinsics.atomic_load(&a.reads) > reads_a) {return}
		if !connection_test_save_use(t, &rig) {return}
		intrinsics.atomic_store(&a.hold, false)
		late, late_done := connection_test_wait(t, &rival, .Done)
		if !late_done || !testing.expect(t, late.error != .None && late.detail.count == 0) {return}


		// Revocation of A leaves the independently selected B binding usable.
		store, device_err := devices.open(device_root, fmt.tprintf("http://127.0.0.1:%d", host.port), wd.DEFAULT_POLICY)
		if !testing.expect_value(t, device_err, wd.Error.None) {return}
		_, revoked := devices.withdraw_device(store, string(device_a[:]), devices.CLOCK_NOW)
		devices.close(store)
		if !testing.expect_value(t, revoked, wd.Error.None) {return}
		after, again := os.read_entire_file(session_a, context.temp_allocator)
		testing.expect(t, again == nil && string(after) == string(first))
		if again == nil {mem.zero_explicit(raw_data(after), len(after))}

		// Tear down the offscreen host while keeping the private profile.
		connection_test_close_rig(&rig)
		connections_close(c)
		c = connections_open(home, context.allocator)
		if !testing.expect(t, c != nil) {return}
		if !testing.expect(t, connection_test_rig(&rig, c, &fake)) {return}
		connection_test_fields(t, &rig)
		if !connection_test_post(t, &rig, .List) {return}
		if _, listed := connection_test_wait(t, &rig, .Done); !listed {return}
		if !connection_test_post(t, &rig, .Selected) {return}
		selected, valid := connection_test_wait(t, &rig, .Done)
		if !valid || !testing.expect(t, selected.error == .None && selected.detail.facts.cause == .Failed && selected.detail.entries[0].port == b.port) {return}
		launch: Connection_Test_Peer
		if !testing.expect(t, connection_test_peer_open(&launch, "")) {return}
		defer connection_test_peer_close(&launch)
		if !connection_test_submit(t, home, profile, &selected.detail, &launch) {return}

		// A profile switch while the managed check holds the just-issued
		// session makes installation stale. The issued session is left for
		// expiry, because this attempt no longer owns the original selection.
		baseline_count, counted_before := connection_rows(t, account_root, "sessions.db", "SELECT count(*) FROM web_auth_sessions")
		if !counted_before {return}
		previous_index, index_read := os.read_entire_file(fmt.tprintf("%s/client-index", profile), context.temp_allocator)
		if !testing.expect(t, index_read == nil) {return}
		defer mem.zero_explicit(raw_data(previous_index), len(previous_index))
		fake.reference, fake.counter = TEST_REF_TRY, 5
		connection_test_fields(t, &rig)
		at_b := intrinsics.atomic_load(&b.reads)
		intrinsics.atomic_store(&b.hold, true)
		defer intrinsics.atomic_store(&b.hold, false)
		if !connection_test_post(t, &rig, .Passkey) {return}
		switched_by := time.tick_add(time.tick_now(), 6 * time.Second)
		for intrinsics.atomic_load(&b.reads) == at_b && time.tick_diff(time.tick_now(), switched_by) > 0 {
			connection_test_feed(t, &rig)
			time.sleep(15 * time.Millisecond)
		}
		if !testing.expect(t, intrinsics.atomic_load(&b.reads) > at_b) {return}
		if !connection_test_switch(t, home, .Switch, "other") {return}
		connection_test_frame(t, &rig)
		intrinsics.atomic_store(&b.hold, false)
		switched_by = time.tick_add(time.tick_now(), 6 * time.Second)
		for c.worker != nil && time.tick_diff(time.tick_now(), switched_by) > 0 {
			connection_test_feed(t, &rig)
			time.sleep(15 * time.Millisecond)
		}
		if !testing.expect(t, c.worker == nil && !os.exists(fmt.tprintf("%s/session-%s", profile, TEST_REF_TRY))) {return}
		if !connection_test_unchanged_index(t, profile, previous_index) ||
		   !connection_count_rows(t, account_root, "sessions.db", "SELECT count(*) FROM web_auth_sessions", baseline_count + 1) {return}
		if !connection_test_switch(t, home, .Switch, "default") {return}
		fake.reference = TEST_REF_B
		connection_test_fields(t, &rig)

		// Replace the managed listener with a different process on the
		// exact same port. The enrolled process pin must still win.
		replacement_home, replacement_ready := connection_test_home(t)
		if !testing.expect(t, replacement_ready) {return}
		replacement_devices := fmt.tprintf("%s/devices", replacement_home)
		if !testing.expect(t, os.mkdir(replacement_devices, {.Read_User, .Write_User, .Execute_User}) == nil) {return}
		connection_test_peer_close(&b)
		replacement: Connection_Test_Host
		defer connection_test_account_close(t, &replacement)
		if !connection_test_account_start(t, replacement_home, account_root, replacement_devices, &replacement, b.port) {return}
		if !connection_test_post(t, &rig, .List) {return}
		if _, listed := connection_test_wait(t, &rig, .Done); !listed {return}
		if !connection_test_post(t, &rig, .Selected) {return}
		unattributed, finished_replacement := connection_test_wait(t, &rig, .Done)
		if !finished_replacement || !testing.expect(t, unattributed.error != .None && unattributed.detail.count == 0) {return}

		if !connection_test_post(t, &rig, .List) {return}
		if _, listed := connection_test_wait(t, &rig, .Done); !listed {return}
		if !connection_test_post(t, &rig, .Remove) {return}
		removed, completed := connection_test_wait(t, &rig, .Done)
		if !completed || !testing.expect_value(t, removed.error, sc.Error.None) {return}
		if !connection_test_post(t, &rig, .Selected) {return}
		unselected, unselected_done := connection_test_wait(t, &rig, .Done)
		testing.expect(t, unselected_done && unselected.error == .No_Selection)
		testing.expect(t, os.exists(fmt.tprintf("%s/credentials/%s", profile, TEST_REF_B)))
		// Age only this synthetic row so the mounted route reaches its
		// expiry branch without sleeping for the whole device lifetime.
		fake.reference, fake.service_port = TEST_REF_TRY, a.port
		connection_test_fields(t, &rig)
		if !connection_test_post(t, &rig, .Device) {return}
		expiring, reached := connection_test_wait(t, &rig, .Device)
		if !reached {return}
		if !connection_expire_device(t, device_root, expiring.code) {return}
		got_expiry, expired_done := connection_test_wait(t, &rig, .Done)
		testing.expect(t, expired_done && got_expiry.error == .Denied && !os.exists(fmt.tprintf("%s/session-%s", profile, TEST_REF_TRY)))

		testing.expect(t, intrinsics.atomic_load(&a.reads) > 0 && intrinsics.atomic_load(&b.reads) > 0)
		testing.expect(t, intrinsics.atomic_load(&a.leaked) == 0 && intrinsics.atomic_load(&b.leaked) == 0)
	}
}
