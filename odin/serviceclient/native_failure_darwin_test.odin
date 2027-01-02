#+test
package serviceclient

import "base:intrinsics"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

@(private)
SCRIPT_ORIGIN :: "http://localhost:8787"
@(private)
SCRIPT_TOKEN :: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
@(private)
SCRIPT_REF :: "11111111111111111111111111111111"
@(private)
SCRIPT_DELIVERY :: "nk1_0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\n"

@(private)
Native_Fault :: enum {Lost_Poll, Changed_Delivery, Changed_Origin, Lost_Logout, Bad_Clearing_Cookie, Cut}

@(private)
Native_Peer :: struct {
	socket: net.TCP_Socket,
	worker: ^thread.Thread,
	managed, stop: bool,
	mode: Native_Fault,
	port: u16,
	profile: string,
	status_reads, starts, polls, logouts, violations: int,
}

@(private)
native_script_reply :: proc(p: ^Native_Peer, head, body: string) -> (string, string) {
	origin := strings.count(head, "\r\nOrigin: " + SCRIPT_ORIGIN + "\r\n")
	cookie := strings.count(head, "\r\nCookie: noko_session=" + SCRIPT_TOKEN + "\r\n")
	has_origin := strings.contains(head, "\r\nOrigin:")
	has_cookie := strings.contains(head, "\r\nCookie:")
	if p.managed {
		if has_origin || has_cookie || !strings.has_prefix(head, "POST /graphql ") ||
		   !strings.contains(head, "Authorization: Bearer nk1_") {intrinsics.atomic_add(&p.violations, 1)}
		return `{"data":{"sessionStatus":{"sessionId":"7","revision":"1","terminal":{"cause":"succeeded"}}}}`, ""
	}
	if strings.has_prefix(head, "GET /api/v1/auth/status ") {
		turn := intrinsics.atomic_add(&p.status_reads, 1)
		if has_origin || (has_cookie && cookie != 1) {intrinsics.atomic_add(&p.violations, 1)}
		if cookie == 1 {return `{"status":"signed-in","user":"ada","method":"passkey","origin":"http://localhost:8787"}`, ""}
		if turn > 0 && p.mode == .Changed_Origin {
			return `{"status":"signed-out","user":null,"method":"passkey","origin":"http://localhost:8788"}`, ""
		}
		return `{"status":"signed-out","user":null,"method":"passkey","origin":"http://localhost:8787"}`, ""
	}
	if strings.has_prefix(head, "POST /api/v1/auth/device/start ") {
		intrinsics.atomic_add(&p.starts, 1)
		if has_origin || has_cookie || body != "{}" {intrinsics.atomic_add(&p.violations, 1)}
		return fmt.tprintf(`{{"code":"ABCDEFGH","deviceID":"%s","deviceSecret":"%s","verificationURL":"http://127.0.0.1:%d/#/auth/device/%s"}}`,
			SCRIPT_TOKEN, SCRIPT_TOKEN, p.port, SCRIPT_TOKEN), ""
	}
	if strings.has_prefix(head, "POST /api/v1/auth/device/poll ") {
		intrinsics.atomic_add(&p.polls, 1)
		shape := fmt.tprintf(`{{"deviceID":"%s","deviceSecret":"%s"}}`, SCRIPT_TOKEN, SCRIPT_TOKEN)
		if has_origin || has_cookie || body != shape {intrinsics.atomic_add(&p.violations, 1)}
		if p.mode == .Lost_Poll {return "", ""}
		if p.mode == .Changed_Delivery {
			target := fmt.tprintf("%s/credentials/%s", p.profile, SCRIPT_REF)
			stage := fmt.tprintf("%s/credentials/new", p.profile)
			err := os.write_entire_file(stage, SCRIPT_DELIVERY, {.Read_User, .Write_User})
			if err != nil || os.rename(stage, target) != nil {intrinsics.atomic_add(&p.violations, 1)}
		}
		user := "ada" if p.mode == .Cut else "lin"
		return fmt.tprintf(`{{"status":"authorized","user":"%s","token":"%s"}}`, user, SCRIPT_TOKEN), ""
	}
	if strings.has_prefix(head, "POST /api/v1/auth/logout ") {
		intrinsics.atomic_add(&p.logouts, 1)
		if origin != 1 || cookie != 1 || body != "{}" {intrinsics.atomic_add(&p.violations, 1)}
		if p.mode == .Lost_Logout {return "", ""}
		return `{"status":"signed-out"}`, "Set-Cookie: noko_session=; Path=/; HttpOnly; SameSite=Strict; Max-Age=1\r\n"
	}
	intrinsics.atomic_add(&p.violations, 1)
	return "", ""
}

@(private)
native_script_connection :: proc(p: ^Native_Peer, s: net.TCP_Socket) {
	defer net.close(s)
	fd := posix.FD(s)
	if !no_sigpipe(fd) || net.set_blocking(s, false) != nil {return}
	deadline := time.tick_add(time.tick_now(), 2 * time.Second)
	buf: [1024]u8
	defer mem.zero_explicit(&buf, size_of(buf))
	used := 0
	for used < len(buf) {
		if !pause_io(fd, {.IN}, deadline) {return}
		n := posix.read(fd, &buf[used], uint(len(buf)) - uint(used))
		if n <= 0 {return}
		used += int(n)
		head, separator, body := strings.partition(string(buf[:used]), "\r\n\r\n")
		if separator == "" {continue}
		head_len := len(head)
		head = string(buf[:head_len+2])
		length := 0
		fields := head
		for row in strings.split_iterator(&fields, "\r\n") {
			if strings.has_prefix(row, "Content-Length: ") {
				x, parsed := strconv.parse_int(row[len("Content-Length: "):])
				if !parsed || x < 0 || x > len(buf) {return}
				length = x
			}
		}
		if len(body) < length {continue}
		if len(body) > length {return}
		out, cookie := native_script_reply(p, head, body)
		if out == "" {return}
		response: [1024]u8
		reply := fmt.bprintf(response[:], "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\n%s\r\n%s", len(out), cookie, out)
		defer mem.zero_explicit(&response, size_of(response))
		_ = write_deadline(fd, transmute([]u8)reply, deadline)
		return
	}
}

@(private)
native_script_thread :: proc(p: ^Native_Peer) {
	for !intrinsics.atomic_load(&p.stop) {
		event := posix.pollfd{fd = posix.FD(p.socket), events = {.IN}}
		if posix.poll(&event, 1, 50) != 1 {continue}
		s, _, err := net.accept_tcp(p.socket)
		if err == nil {native_script_connection(p, s)}
	}
}

@(private)
native_script_open :: proc(p: ^Native_Peer, mode: Native_Fault, profile: string, managed: bool) -> bool {
	socket, err := net.listen_tcp({address = net.IP4_Loopback, port = 0})
	if err != nil {return false}
	bound, info := net.bound_endpoint(socket)
	if info != nil || net.set_blocking(socket, false) != nil {net.close(socket); return false}
	p^ = {socket = socket, mode = mode, profile = profile, managed = managed, port = u16(bound.port)}
	p.worker = thread.create_and_start_with_poly_data(p, native_script_thread)
	if p.worker == nil {net.close(socket); return false}
	return true
}

@(private)
native_script_close :: proc(p: ^Native_Peer) {
	intrinsics.atomic_store(&p.stop, true)
	thread.destroy(p.worker)
	net.close(p.socket)
}

@(private)
native_script_profile :: proc(t: ^testing.T) -> (string, bool) {
	base := posix.getenv("TMPDIR")
	path, tmp: [posix.PATH_MAX]u8
	if base == nil || posix.realpath(base, &tmp[0]) == nil {return "", false}
	text := fmt.bprintf(path[:len(path)-1], "%s/native-client.XXXXXXXX", string(cstring(&tmp[0])))
	if len(text) == len(path)-1 || posix.mkdtemp(&path[0]) == nil {return "", false}
	profile, issue := strings.clone(string(cstring(&path[0])), context.temp_allocator)
	if !testing.expect(t, issue == nil) {return "", false}
	credentials := fmt.tprintf("%s/credentials", profile)
	if !testing.expect(t, os.mkdir(credentials, {.Read_User, .Write_User, .Execute_User}) == nil) {return "", false}
	err := os.write_entire_file(fmt.tprintf("%s/%s", credentials, SCRIPT_REF), SCRIPT_DELIVERY, {.Read_User, .Write_User})
	return profile, testing.expect(t, err == nil)
}

@(private)
Status_Publication_Probe :: struct {
	fd: posix.FD,
	expected: ^Result,
	reply: Error,
	calls: int,
	complete, same_lock, contended, released: bool,
}

@(private)
probe_status_publication :: proc(result: ^Result) -> Error {
	probe := (^Status_Publication_Probe)(context.user_ptr)
	probe.calls += 1
	probe.complete = result^ == probe.expected^
	id, valid := identity(probe.fd, 0o100600)
	probe.same_lock = valid && id == result.lock
	locked := lock_file(probe.fd, 2 | 4) // LOCK_EX | LOCK_NB
	issue := posix.errno()
	probe.contended = locked != 0 && issue == .EWOULDBLOCK
	probe.released = locked != 0 || lock_file(probe.fd, 8) == 0 // LOCK_UN
	return probe.reply
}

@(private)
open_status_probe_lock :: proc(t: ^testing.T, dir: posix.FD, expected: File_ID) -> posix.FD {
	fd := open_at(dir, LOCK_FILE, {.RDWR})
	if !testing.expect(t, fd >= 0, "open independent status probe lock") {return -1}
	id, valid := identity(fd, 0o100600)
	if !testing.expect(t, valid && id == expected && named_identity(dir, LOCK_FILE, id), "status probe lock identity") {
		testing.expect(t, posix.close(fd) == .OK)
		return -1
	}
	return fd
}

@(private)
native_script_status_publication :: proc(t: ^testing.T, selection: Request, selected: ^Result, account, managed: ^Native_Peer) {
	dir := open_profile_dir(selection.profile)
	if !testing.expect(t, dir >= 0, "open status probe profile") {return}
	defer testing.expect(t, posix.close(dir) == .OK)
	profile, valid := identity(dir, 0o40700)
	if !testing.expect(t, valid && profile == selected.profile, "status probe profile identity") {return}
	entry := selected.entries[0]
	testing.expect(t, selected.observed && selected.incarnation != {} && selected.revision == 3 && selected.count == 1)
	testing.expect(t, name_text(&entry.name) == "cut-case" && entry.selected && entry.run == 7 && entry.generation == 2)
	want_status := selected^
	want_status.facts = {run = 7, revision = 1, cause = .Succeeded}
	want_list := selected^
	want_list.facts = {}
	for expected in ([?]Error{.None, .Output, .Missing_Name}) {
		request := Request{profile = selection.profile, verb = selection.verb, selector = selection.selector}
		if expected == .Missing_Name {
			request.selector = .Named
			request.name, _ = name_from_text("missing")
		}

		control := open_status_probe_lock(t, dir, selected.lock)
		if control < 0 {return}
		acquired := testing.expect(t, lock_file(control, 2 | 4) == 0, "uncontended status probe control")
		closed := testing.expect(t, posix.close(control) == .OK, "close status probe control")
		if !acquired || !closed {return}
		fd := open_status_probe_lock(t, dir, selected.lock)
		if fd < 0 {return}

		probe := Status_Publication_Probe{fd = fd, expected = &want_status, reply = .Output}
		if expected == .None {probe.reply = .None}
		result: Result
		issue: Error
		{
			// The synchronous publisher borrows the stack probe only during read_status.
			previous := context.user_ptr
			context.user_ptr = &probe
			defer context.user_ptr = previous
			issue = read_status(request, &result, publish = probe_status_publication)
		}
		acquired = lock_file(fd, 2 | 4) == 0
		id, safe := identity(fd, 0o100600)
		same_lock := safe && id == selected.lock && named_identity(dir, LOCK_FILE, id)
		closed = posix.close(fd) == .OK
		testing.expect(t, issue == expected, "status returns the expected error")
		testing.expect(t, acquired && same_lock, "status released the same lock before returning")
		testing.expect(t, closed, "close status probe after reacquisition")
		if expected == .Missing_Name {
			testing.expect(t, probe.calls == 0 && result == {}, "missing name does not publish a result")
		} else {
			testing.expect(t, probe.calls == 1, "status publishes once")
			testing.expect(t, probe.complete && result == want_status, "publisher sees and preserves the complete status result")
			testing.expect(t, probe.same_lock, "publisher sees the independently opened lock identity")
			testing.expect(t, probe.contended, "independent lock attempt fails with EWOULDBLOCK during publication")
			testing.expect(t, probe.released, "release any unexpected acquisition")
		}

		listed: Result
		listed_error := native_remote({profile = selection.profile, verb = .List}, SCRIPT_ORIGIN, {}, &listed)
		testing.expect(t, listed_error == .None && listed == want_list, "status preserves the selected view")
		testing.expect_value(t, intrinsics.atomic_load(&account.violations), 0)
		testing.expect_value(t, intrinsics.atomic_load(&managed.violations), 0)
	}
}

@(private)
native_script_requests :: proc(t: ^testing.T, mode: Native_Fault) {
	profile, ready := native_script_profile(t)
	if !testing.expect(t, ready, "use a private coordinator TMPDIR") {return}
	account, managed: Native_Peer
	if !testing.expect(t, native_script_open(&account, mode, profile, false)) {return}
	defer native_script_close(&account)
	if !testing.expect(t, native_script_open(&managed, mode, profile, true)) {return}
	defer native_script_close(&managed)

	r := Request{profile = profile, verb = .Enroll, pid = i32(posix.getpid()), auth_pid = i32(posix.getpid()),
		auth_port = account.port, user = "ada", direct = {port = managed.port, generation = 2, run = 7}}
	copy(r.direct.instance[:], "22222222222222222222222222222222")
	copy(r.direct.reference[:], SCRIPT_REF)
	when ODIN_TEST {
		if mode == .Cut {
			native_cut_counter = 0
			test_publication_cut = native_cut_second_index
		}
		defer test_publication_cut = nil
	}
	got := native_enroll(r, SCRIPT_ORIGIN, .Device, {}, {})
	testing.expect(t, got.error != .None && got.cleanup == .Unknown)
	testing.expect_value(t, intrinsics.atomic_load(&account.starts), 1)
	testing.expect_value(t, intrinsics.atomic_load(&account.polls), 1)
	logouts := 1 if mode == .Lost_Logout || mode == .Bad_Clearing_Cookie else 0
	testing.expect_value(t, intrinsics.atomic_load(&account.logouts), logouts)
	testing.expect_value(t, intrinsics.atomic_load(&account.violations), 0)
	testing.expect_value(t, intrinsics.atomic_load(&managed.violations), 0)
	session := fmt.tprintf("%s/session-%s", profile, SCRIPT_REF)
	if mode != .Cut {
		testing.expect(t, !os.exists(session) && !os.exists(fmt.tprintf("%s/client-index", profile)))
		return
	}
	when ODIN_TEST {test_publication_cut = nil}
	testing.expect(t, os.exists(fmt.tprintf("%s/client-pending", profile)))

	// Recover the published, unnamed binding. It must never become selected
	// as a side effect of recovery. Then cut the real removal after rename.
	list, current: Result
	base := Request{profile = profile, verb = .List, user = "ada"}
	if !testing.expect_value(t, native_remote(base, SCRIPT_ORIGIN, {}, &list), Error.None) {return}
	testing.expect(t, list.revision == 1 && list.count == 0 && os.exists(session))
	selection := base
	selection.verb, selection.selector = .Status, .Selected
	testing.expect_value(t, native_remote(selection, SCRIPT_ORIGIN, {}, &current, &list), Error.No_Selection)
	save := base
	save.verb, save.direct = .Save, r.direct
	save.name, _ = name_from_text("cut-case")
	if !testing.expect_value(t, native_remote(save, SCRIPT_ORIGIN, {}, &current, &list), Error.None) {return}
	use := save
	use.verb = .Use
	if !testing.expect_value(t, native_remote(use, SCRIPT_ORIGIN, {}, &list, &current), Error.None) {return}
	native_script_status_publication(t, selection, &list, &account, &managed)
	remove := use
	remove.verb = .Remove
	when ODIN_TEST {
		native_cut_counter = 1
		test_publication_cut = native_cut_second_index
	}
	testing.expect_value(t, native_remote(remove, SCRIPT_ORIGIN, {}, &current, &list), Error.Unsafe)
	when ODIN_TEST {test_publication_cut = nil}
	testing.expect(t, os.exists(fmt.tprintf("%s/client-pending", profile)))
	testing.expect_value(t, native_remote(base, SCRIPT_ORIGIN, {}, &list), Error.None)
	testing.expect(t, list.count == 0 && !os.exists(fmt.tprintf("%s/client-pending", profile)))
	testing.expect_value(t, native_remote(selection, SCRIPT_ORIGIN, {}, &current, &list), Error.No_Selection)
	bytes, issue := os.read_entire_file(session, context.temp_allocator)
	testing.expect(t, issue == nil && len(bytes) == 0 && os.exists(fmt.tprintf("%s/credentials/%s", profile, SCRIPT_REF)))
}

when ODIN_TEST {
	@(private, thread_local)
	native_cut_counter: int

	@(private)
	native_cut_second_index :: proc(name: cstring) -> bool {
		if name != INDEX_FILE {return false}
		native_cut_counter += 1
		return native_cut_counter == 2
	}
}

@(test)
native_device_discard_and_pending_faults :: proc(t: ^testing.T) {
	for mode in Native_Fault {native_script_requests(t, mode)}
}
