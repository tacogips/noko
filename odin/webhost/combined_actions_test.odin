#+build darwin
#+test
package webhost

// The route, method and admission boundaries between the console reads,
// instance writes, editor and worker settings. Requests go through the real
// admit_head and body processing over a local socket pair. No listener, network
// or execution is involved. Instance writes reach a recording callback.

import "base:intrinsics"
import "core:c"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"
import "../envlive"
import ins "../instances"
import lw "../localweb"
import wa "../webactions"
import ww "../webworkers"

foreign import combined_libc "system:c"

@(default_calling_convention = "c")
foreign combined_libc {
	@(private = "file", link_name = "socketpair")
	combined_socketpair :: proc(domain, kind, protocol: c.int, fds: ^[2]c.int) -> c.int ---
}

@(private = "file")
TOKEN :: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
@(private = "file")
PORT :: 4321

@(private = "file")
HOST :: "Host: 127.0.0.1:4321\r\n"
@(private = "file")
ORIGIN :: "Origin: http://127.0.0.1:4321\r\n"
@(private = "file")
CSRF :: "X-Noko-CSRF: " + TOKEN + "\r\n"
@(private = "file")
PROFILE :: "X-Noko-Profile: team\r\n"
@(private = "file")
JSON :: "Content-Type: application/json\r\n"
@(private = "file")
INTENT :: "X-Noko-Workers-Write: 1\r\n"
@(private = "file")
FULL :: HOST + ORIGIN + CSRF + PROFILE + JSON + INTENT
@(private = "file")
CHUNKED :: "Transfer-Encoding: chunked\r\n"

@(private = "file")
RUNS :: "/api/v1/instances/alpha/runs"
@(private = "file")
CANCEL :: "/api/v1/instances/alpha/executions/7/cancel"
@(private = "file")
DEFINITION :: "/api/v1/workflow-editor/definition"
@(private = "file")
COPY :: "/api/v1/workflows/sources/demo/editable-copy"
@(private = "file")
LAUNCHES :: "/api/v1/workflow-editor/launches"
@(private = "file")
SETTINGS :: "/api/v1/settings/workers"
@(private = "file")
START :: "/api/v1/settings/workers/start"
@(private = "file")
STOP :: "/api/v1/settings/workers/stop"

@(private = "file")
GENERATION :: `{"generation":"1"}`
@(private = "file")
SOURCE_VIEW :: `{"sourceId":"demo","view":"source"}`
@(private = "file")
SETTING :: `{"enabled":true,"count":1}`
@(private = "file")
UNKNOWN :: "Unknown API route"

// Independent startup grants of one host.
@(private = "file")
Grants :: struct {
	writes, editor, editor_write, workers, workers_write: bool,
}

@(private = "file")
ALL_GRANTS :: Grants{true, true, true, true, true}

@(private = "file")
Calls :: struct {
	count: int,
	last:  wa.Request,
}

@(private = "file")
Rig :: struct {
	host:       Host,
	control:    Control,
	project:    Project,
	calls:      Calls,
	record_buf: [lw.RECORD_BUF]u8,
	home:       [posix.PATH_MAX + 1]u8,
}

// Everything a request could change.
@(private = "file")
Mark :: struct {
	writes, sessions: int,
	copied:           bool,
	generation:       u64,
	enabled:          bool,
	count:            u8,
}

@(private = "file")
record_write :: proc(user: rawptr, request: ^wa.Request, out: []u8) -> (status: int, body: string) {
	calls := (^Calls)(user)
	calls.count += 1
	calls.last = request^
	return 200, `{"recorded":true}`
}

@(private = "file")
rig_open :: proc(t: ^testing.T, grants: Grants) -> ^Rig {
	r := new(Rig)
	base := string(posix.getenv("TMPDIR"))
	if base == "" {base = "/tmp"}
	template: [posix.PATH_MAX + 1]u8
	n := copy(template[:], base)
	copy(template[n:], "/combined.XXXXXX")
	testing.expect(t, posix.mkdtemp(raw_data(template[:])) != nil)
	testing.expect(t, posix.realpath(cstring(&template[0]), raw_data(r.home[:])) != nil)

	intrinsics.atomic_store(&stop_requested, 0)
	state := open_state_dir(string(cstring(&r.home[0])), true)
	testing.expect(t, state >= 0)
	r.host = Host{home = string(cstring(&r.home[0])), profile = "team", port = PORT, allocator = context.allocator, state = state}
	token := string(TOKEN)
	copy(r.host.csrf[:], token)
	if grants.writes {r.host.writes = {user = &r.calls, handle = record_write}}

	record := lw.render_record(r.record_buf[:], int(posix.getpid()), PORT, token)
	r.host.record = transmute([]u8)record
	testing.expect(t, publish(state, r.host.record))
	control_reset(&r.control)
	testing.expect(t, control_open(&r.control, state, "team"))
	r.control.state, r.control.record = state, r.host.record

	root := project_make(t, &r.project)
	if grants.editor {
		ok: bool
		r.host.editor, ok = editor_open({root, grants.editor_write}, "team", 7, context.allocator)
		testing.expect(t, ok)
	}
	r.host.workers = {config = {grants.workers, grants.workers_write}, control = &r.control}
	if grants.workers {
		ok: bool
		r.host.workers.pool, ok = ww.create({owner = WORKERS_OWNER}, context.allocator)
		testing.expect(t, ok)
	}
	return r
}

@(private = "file")
rig_close :: proc(r: ^Rig) {
	editor_close(r.host.editor)
	ww.destroy(&r.host.workers.pool)
	control_close(&r.control)
	envlive.destroy(&r.control.cache)
	delete(r.control.store.root)
	_ = unpublish(r.host.state, r.host.record)
	close_fd(r.host.state)
	project_remove(&r.project)
	_ = os.remove_all(string(cstring(&r.home[0])))
	free(r)
}

@(private = "file")
mark_of :: proc(r: ^Rig) -> Mark {
	view := ww.snapshot(r.host.workers.pool)
	mark := Mark{writes = r.calls.count, generation = view.generation, enabled = view.enabled, count = view.count}
	if r.host.editor != nil {mark.sessions = int(r.host.editor.registry.count)}
	info: posix.stat_t
	mark.copied = posix.fstatat(posix.FD(r.project.fd), "team/copies/demo.rec", &info, {.SYMLINK_NOFOLLOW}) == .OK
	return mark
}

@(private = "file")
drain_peer :: proc(peer: i32, into: ^strings.Builder) {
	buf: [4096]u8
	for {
		got := posix.recv(posix.FD(peer), raw_data(buf[:]), len(buf), {})
		if got <= 0 {return}
		strings.write_bytes(into, buf[:int(got)])
	}
}

@(private = "file")
send_part :: proc(t: ^testing.T, peer: i32, part: string) {
	sent := posix.send(posix.FD(peer), raw_data(part), uint(len(part)), {})
	testing.expect(t, int(sent) == len(part))
}

// One connection. The first part holds the whole head, later parts arrive as
// separate reads. With hang_up the client closes its side after the last part.
// status is 0 while the host still waits for input. At most one response is
// ever written.
@(private = "file")
converse :: proc(t: ^testing.T, r: ^Rig, parts: []string, hang_up := false, started: Maybe(time.Tick) = nil) -> (status: int, body: string) {
	fds: [2]c.int
	testing.expect(t, combined_socketpair(1, 1, 0, &fds) == 0) // AF_UNIX, SOCK_STREAM
	server, peer := i32(fds[0]), i32(fds[1])
	defer close_fd(peer)
	testing.expect(t, set_nonblocking(server) && set_nonblocking(peer))
	conn := new(Connection)
	conn.socket = net.TCP_Socket(server)
	conn.loopback = true
	conn.started = started.? or_else time.tick_now()
	defer release(conn, context.allocator)

	reply := strings.builder_make(context.temp_allocator)
	conn.used = copy(conn.buf[:], parts[0])
	end := head_end(conn.buf[:conn.used])
	testing.expect(t, end >= 0)
	if end < 0 {return 0, ""}
	done := admit_head(&r.host, conn, end)
	for part in parts[1:] {
		if done {break}
		drain_peer(peer, &reply)
		send_part(t, peer, part)
		done = advance(&r.host, conn)
	}
	if !done && hang_up {
		testing.expect(t, net.shutdown(net.TCP_Socket(peer), .Send) == nil)
		done = advance(&r.host, conn)
	}
	// A staged reply larger than the socket buffer drains over several turns.
	for !done && conn.phase == .Reply {
		drain_peer(peer, &reply)
		done = advance(&r.host, conn)
	}
	drain_peer(peer, &reply)

	text := strings.trim_prefix(strings.to_string(reply), "HTTP/1.1 100 Continue\r\n\r\n")
	if !done {
		testing.expectf(t, text == "", "answered before completion: %q", text)
		return 0, ""
	}
	testing.expectf(t, len(text) > 12 && strings.count(text, "HTTP/1.1 ") == 1, "not one response: %q", text)
	split := strings.index(text, "\r\n\r\n")
	if len(text) <= 12 || split < 0 {return 0, ""}
	status, _ = strconv.parse_int(text[9:12])
	return status, text[split + 4:]
}

@(private = "file")
message :: proc(method, target, body: string, headers := FULL) -> string {
	if body == "" {return fmt.tprintf("%s %s HTTP/1.1\r\n%s\r\n", method, target, headers)}
	return fmt.tprintf("%s %s HTTP/1.1\r\n%sContent-Length: %d\r\n\r\n%s", method, target, headers, len(body), body)
}

// One request with its exact outcome. Returns the reply body.
@(private = "file")
expect :: proc(
	t: ^testing.T,
	r: ^Rig,
	parts: []string,
	status: int,
	contains: string,
	hang_up := false,
	location := #caller_location,
) -> string {
	got, body := converse(t, r, parts, hang_up)
	testing.expectf(t, got == status && strings.contains(body, contains), "%q: %v %q", parts[0], got, body, loc = location)
	return body
}

// A refused or read-only request leaves every feature untouched.
@(private = "file")
untouched :: proc(
	t: ^testing.T,
	r: ^Rig,
	request: string,
	status: int,
	contains: string,
	location := #caller_location,
) {
	before := mark_of(r)
	_ = expect(t, r, {request}, status, contains, location = location)
	testing.expectf(t, mark_of(r) == before, "%q changed state", request, loc = location)
}

@(private = "file")
revision_in :: proc(body: string) -> string {
	KEY :: `"revision":"`
	at := strings.index(body, KEY)
	if at < 0 {return ""}
	rest := body[at + len(KEY):]
	return rest[:max(strings.index_byte(rest, '"'), 0)]
}

@(private = "file")
revision_body :: proc(t: ^testing.T, r: ^Rig, view: string) -> string {
	request := fmt.tprintf(`{{"sourceId":"demo","view":"%s"}}`, view)
	return revision_in(expect(t, r, {message("POST", DEFINITION, request)}, 200, `"revision":"`))
}

@(test)
combined_routes_select_one_operation :: proc(t: ^testing.T) {
	r := rig_open(t, ALL_GRANTS)
	defer rig_close(r)

	// Console reads, beside the mutating shapes that share their prefixes.
	untouched(t, r, message("GET", "/api/v1/workflows/sources", ""), 200, `"discovered":[]`)
	untouched(t, r, message("GET", "/api/v1/workflows/sources/demo/definition", ""), 404, "")
	untouched(t, r, message("GET", "/api/v1/instances/alpha/executions/7", ""), 404, "")
	untouched(t, r, message("GET", "/api/v1/instances/alpha/environment", ""), 409, "")

	// Other verbs, near paths, queries and escapes reach no operation.
	untouched(t, r, message("GET", CANCEL, ""), 404, UNKNOWN)
	untouched(t, r, message("POST", "/api/v1/instances/alpha/executions/7", GENERATION), 404, UNKNOWN)
	untouched(t, r, message("POST", "/api/v1/instances/alpha/runs/extra", GENERATION), 404, UNKNOWN)
	untouched(t, r, message("POST", "/api/v1/workflows/sources/demo/definition", SOURCE_VIEW), 404, UNKNOWN)
	untouched(t, r, message("GET", COPY, ""), 404, UNKNOWN)
	untouched(t, r, message("GET", START, ""), 404, UNKNOWN)
	untouched(t, r, message("POST", SETTINGS, SETTING), 404, UNKNOWN)
	untouched(t, r, message("POST", SETTINGS + "/starts", `{}`), 404, UNKNOWN)
	untouched(t, r, message("POST", START + "/", `{}`), 400, "invalid_path")
	untouched(t, r, message("POST", START + "?x=1", `{}`), 404, UNKNOWN)
	untouched(t, r, message("POST", "/api/v1/settings/workers/%73tart", `{}`), 404, UNKNOWN)
	untouched(t, r, message("POST", LAUNCHES + "?x=1", `{}`), 404, UNKNOWN)
	untouched(t, r, message("POST", RUNS + "?x=1", GENERATION), 400, "invalid_path")
	untouched(t, r, message("POST", "/api/v1/instances/alpha/%72uns", GENERATION), 400, "invalid_path")
	untouched(t, r, message("GET", "/api/v1/workflows/sources?x=1", ""), 400, "")
	untouched(t, r, message("GET", "/api/v1/workflows/%73ources", ""), 400, "")
	for target in ([]string{"/api/v1/workflows/sources", SETTINGS, LAUNCHES}) {
		untouched(t, r, message("HEAD", target, ""), 404, "")
	}

	// A match owns every later error, whatever the body resembles.
	untouched(t, r, message("POST", RUNS, SETTING), 400, "invalid_request_body")
	untouched(t, r, message("POST", START, GENERATION), 400, "invalid_worker_request")
	untouched(t, r, message("POST", COPY, GENERATION), 400, "invalid_request")
	untouched(t, r, message("GET", "/api/v1/workflows/sources", "{}"), 400, "")
	untouched(t, r, message("GET", "/api/v1/workflow-editor/launches/absent", ""), 404, "not_found")

	// Instance writes reach only the callback.
	before := mark_of(r)
	_ = expect(t, r, {message("POST", CANCEL, GENERATION)}, 200, "recorded")
	testing.expect(t, r.calls.last.op == .Cancel_Session && r.calls.last.session == 7)
	_ = expect(t, r, {message("POST", "/api/v1/instances", `{"identity":"alpha","workflow":"demo"}`)}, 200, "recorded")
	testing.expect(t, r.calls.last.op == .Create)
	_ = expect(t, r, {message("POST", "/api/v1/instances/alpha/actions", `{"generation":"1","action":"start"}`)}, 200, "recorded")
	testing.expect(t, r.calls.last.op == .Action)
	after := before
	after.writes += 3
	testing.expect(t, mark_of(r) == after)

	// The editor copies and launches without touching writes or workers.
	source := revision_body(t, r, "source")
	before = mark_of(r)
	_ = expect(t, r, {message("POST", COPY, fmt.tprintf(`{{"expectedRevision":"%s"}}`, source))}, 200, "")
	after = before
	after.copied = true
	testing.expect(t, mark_of(r) == after)
	copied := revision_body(t, r, "copy")
	before = mark_of(r)
	_ = expect(t, r, {message("POST", LAUNCHES, fmt.tprintf(`{{"sourceId":"demo","expectedRevision":"%s"}}`, copied))}, 202, "")
	after = before
	after.sessions += 1
	testing.expect(t, mark_of(r) == after)

	// Worker settings, start and stop change only the pool.
	before = mark_of(r)
	_ = expect(t, r, {message("PUT", SETTINGS, SETTING)}, 200, `"count":1`)
	_ = expect(t, r, {message("POST", START, `{}`)}, 202, `"generation":1`)
	_, stopped := converse(t, r, {message("POST", STOP, `{}`)})
	testing.expect(t, strings.contains(stopped, `"generation":1`))
	after = before
	after.enabled, after.count, after.generation = true, 1, 1
	testing.expect(t, mark_of(r) == after)
}

@(test)
combined_admission_refusals_reach_no_operation :: proc(t: ^testing.T) {
	// Each grant is independently absent and the others stay usable.
	{
		r := rig_open(t, {false, true, false, true, false})
		defer rig_close(r)
		untouched(t, r, message("POST", RUNS, GENERATION), 403, "writes_disabled")
		source := revision_body(t, r, "source")
		untouched(t, r, message("POST", COPY, fmt.tprintf(`{{"expectedRevision":"%s"}}`, source)), 403, "write_denied")
		untouched(t, r, message("GET", SETTINGS, ""), 200, `"phase":"stopped"`)
		untouched(t, r, message("PUT", SETTINGS, SETTING), 403, "worker_forbidden")
		untouched(t, r, message("POST", START, `{}`), 403, "worker_forbidden")
	}
	{
		r := rig_open(t, {true, false, false, false, false})
		defer rig_close(r)
		untouched(t, r, message("POST", COPY, GENERATION), 404, UNKNOWN)
		untouched(t, r, message("POST", LAUNCHES, GENERATION), 404, UNKNOWN)
		untouched(t, r, message("GET", SETTINGS, ""), 404, UNKNOWN)
		untouched(t, r, message("PUT", SETTINGS, SETTING), 404, UNKNOWN)
		_ = expect(t, r, {message("POST", RUNS, GENERATION)}, 200, "recorded")
		testing.expect_value(t, r.calls.count, 1)
	}

	r := rig_open(t, ALL_GRANTS)
	defer rig_close(r)
	Refusal :: struct {
		headers:                  string,
		status:                   int,
		instance, editor, worker: string,
	}
	refusals := []Refusal {
		{"Host: 127.0.0.1:9999\r\n" + ORIGIN + CSRF + PROFILE + JSON + INTENT, 403, "invalid_host", "invalid_host", "invalid_host"},
		{HOST + "Origin: http://localhost:4321\r\n" + CSRF + PROFILE + JSON + INTENT, 403, "invalid_origin", "invalid_origin", "invalid_origin"},
		{HOST + ORIGIN + "X-Noko-CSRF: stale\r\n" + PROFILE + JSON + INTENT, 403, "invalid_csrf", "invalid_csrf", "invalid_csrf"},
		{HOST + ORIGIN + CSRF + PROFILE + "Content-Type: text/plain\r\n" + INTENT, 415, "json_content_type_required", "json_content_type_required", "json_content_type_required"},
		{FULL + "X-Riela-Profile: team\r\n", 403, "invalid_profile", "invalid_profile", "invalid_profile"},
	}
	for refusal in refusals {
		untouched(t, r, message("POST", RUNS, GENERATION, refusal.headers), refusal.status, refusal.instance)
		untouched(t, r, message("POST", DEFINITION, SOURCE_VIEW, refusal.headers), refusal.status, refusal.editor)
		untouched(t, r, message("PUT", SETTINGS, SETTING, refusal.headers), refusal.status, refusal.worker)
	}

	// Without browser headers every mutation still has its own gate.
	bare := string(HOST + JSON)
	untouched(t, r, message("POST", RUNS, GENERATION, bare), 403, "invalid_origin")
	untouched(t, r, message("POST", DEFINITION, SOURCE_VIEW, bare), 403, "invalid_origin")
	untouched(t, r, message("POST", START, `{}`, bare), 403, "worker_forbidden")

	other := string(HOST + ORIGIN + CSRF + "X-Noko-Profile: other\r\n" + JSON + INTENT)
	untouched(t, r, message("GET", "/api/v1/workflows/sources", "", other), 409, "")
	untouched(t, r, message("POST", RUNS, GENERATION, other), 403, "invalid_profile")
	untouched(t, r, message("POST", DEFINITION, SOURCE_VIEW, other), 409, "conflict")
	untouched(t, r, message("GET", LAUNCHES + "/absent", "", other), 409, "conflict")
	untouched(t, r, message("GET", SETTINGS, "", other), 403, "worker_forbidden")

	no_intent := string(HOST + ORIGIN + CSRF + PROFILE + JSON)
	untouched(t, r, message("PUT", SETTINGS, SETTING, no_intent), 403, "worker_forbidden")
	untouched(t, r, message("GET", SETTINGS, "", FULL + "Cookie: a=b\r\n"), 403, "worker_forbidden")

	// Legacy aliases stay valid for instances and the editor, never for workers.
	legacy := string(HOST + ORIGIN + "X-Riela-CSRF: " + TOKEN + "\r\nX-Riela-Profile: team\r\n" + JSON + INTENT)
	_ = expect(t, r, {message("POST", RUNS, GENERATION, legacy)}, 200, "recorded")
	_ = expect(t, r, {message("POST", DEFINITION, SOURCE_VIEW, legacy)}, 200, `"revision":"`)
	untouched(t, r, message("PUT", SETTINGS, SETTING, legacy), 403, "worker_forbidden")
	_ = expect(t, r, {message("PUT", SETTINGS, SETTING)}, 200, `"count":1`)
}

@(private = "file")
as_chunk :: proc(body: string) -> string {
	return fmt.tprintf("%x\r\n%s\r\n", len(body), body)
}

@(private = "file")
head_of :: proc(method, target: string, length: int) -> string {
	return fmt.tprintf("%s %s HTTP/1.1\r\n%sContent-Length: %d\r\n\r\n", method, target, FULL, length)
}

// The injected clock reads before for the first `early` calls and after later.
@(private = "file")
Clock :: struct {
	start:         time.Tick,
	before, after: time.Duration,
	reads, early:  int,
}

@(private = "file", thread_local)
clock: Clock

@(private = "file")
scripted_clock :: proc() -> time.Tick {
	clock.reads += 1
	return time.tick_add(clock.start, clock.before if clock.reads <= clock.early else clock.after)
}

// The private team profile with one live alpha row in a real instance store, so
// that a reload reaches the real visitor. rig_close releases both.
@(private = "file")
control_serves :: proc(t: ^testing.T, r: ^Rig) -> bool {
	PLAN :: `{"format":"noko-local-v1","id":"report","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"synthetic"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
	home := string(cstring(&r.home[0]))
	root, joined := strings.concatenate({home, "/instances"}, context.allocator)
	if !testing.expect(t, joined == nil) {return false}
	r.control.store = {root = root, scope = .User}
	r.control.profile = "team"
	definition := fmt.tprintf("%s/plan.json", home)
	if !testing.expect(t, posix.mkdir(strings.clone_to_cstring(root, context.temp_allocator), transmute(posix.mode_t)u16(0o700)) == .OK) {return false}
	fd := posix.open(strings.clone_to_cstring(definition, context.temp_allocator), {.WRONLY, .CREAT, .EXCL}, transmute(posix.mode_t)u16(0o600))
	if !testing.expect(t, fd >= 0) {return false}
	plan := string(PLAN)
	written := posix.write(fd, raw_data(plan), len(plan))
	testing.expect(t, posix.close(fd) == .OK && written == len(plan))
	created := ins.execute({root, "team", .User}, {verb = .Create, identity = "alpha", workflow = "report", display_name = "Report", definition = definition})
	defer ins.result_release(&created)
	if !testing.expect_value(t, created.error, ins.Error.None) {return false}
	cached: bool
	r.control.cache, cached = envlive.create(4)
	return testing.expect(t, cached)
}

// Only a last read that ends before the deadline may change anything. The clock
// is read once before the read and once before the dispatch.
@(private = "file")
deadlines :: proc(t: ^testing.T, r: ^Rig) {
	LIMIT :: time.Duration(lw.READ_LIMIT_MS) * time.Millisecond
	JUST :: LIMIT - time.Nanosecond
	Case :: struct {
		before, after: time.Duration,
		status:        int,
	}
	payload: string = GENERATION
	half := len(payload) / 2
	head := head_of("POST", RUNS, len(GENERATION))
	if !control_serves(t, r) {return}
	for row in ([]Case {
			{JUST, JUST, 200},
			{LIMIT, LIMIT, 408},
			{LIMIT + time.Second, LIMIT + time.Second, 408},
			{JUST, LIMIT, 408},
		}) {
		start := time.tick_now()
		clock = {start = start, before = row.before, after = row.after, early = 1}
		test_clock = scripted_clock
		writes := r.calls.count
		// The first part does not complete the body, so only the last read counts.
		status, _ := converse(t, r, {fmt.tprintf("%s%s", head, payload[:half]), payload[half:]}, started = start)
		test_clock = nil
		testing.expect_value(t, status, row.status)
		testing.expect_value(t, r.calls.count, writes + (1 if row.status == 200 else 0))

		// The control slot: a complete request whose end arrives in the last read.
		control_limit := CONTROL_DEADLINE - (LIMIT - row.before)
		control_after := CONTROL_DEADLINE - (LIMIT - row.after)
		control_case(t, r, control_limit, control_after, row.status == 200)
	}
}

@(private = "file")
control_case :: proc(t: ^testing.T, r: ^Rig, before, after: time.Duration, answered: bool) {
	fds: [2]c.int
	testing.expect(t, combined_socketpair(1, 1, 0, &fds) == 0)
	server, peer := i32(fds[0]), i32(fds[1])
	defer close_fd(peer)
	testing.expect(t, set_nonblocking(server) && set_nonblocking(peer))
	start := time.tick_now()
	slot: Control_Slot
	slot.fd, slot.started = server, start
	defer control_release(&slot)
	frame: [512]u8
	n, ok := encode_request(frame[:], {.Reload, "team", "alpha"})
	testing.expect(t, ok)
	send_part(t, peer, string(frame[:n]))
	// The bytes arrive in time. The end of the request is the read under test.
	testing.expect(t, !control_advance(&r.control, &slot))
	testing.expect(t, net.shutdown(net.TCP_Socket(peer), .Send) == nil)
	held, _ := envlive.inspect(r.control.cache, "alpha")
	clock = {start = start, before = before, after = after, early = 1}
	test_clock = scripted_clock
	done := control_advance(&r.control, &slot)
	test_clock = nil
	testing.expect(t, done)
	reply: [CONTROL_MAX]u8
	got := posix.recv(posix.FD(peer), raw_data(reply[:]), len(reply), {})
	now, _ := envlive.inspect(r.control.cache, "alpha")
	if !answered {
		testing.expectf(t, got <= 0, "control answered after %v: %v bytes", after, got)
		testing.expect(t, now == held, "an expired request changed the cache")
		return
	}
	// An error frame is an answer too: only a decoded reload of alpha counts.
	decoded, ok_reply := decode_reply(reply[:max(int(got), 0)])
	testing.expectf(t, ok_reply && decoded.code == .Ok && decoded.identity == "alpha" && decoded.generation == held.generation + 1,
		"control reload after %v: %v bytes, %v", after, got, decoded.code)
	testing.expect_value(t, now.generation, held.generation + 1)
}

@(test)
combined_framing_is_bounded_and_recovers :: proc(t: ^testing.T) {
	r := rig_open(t, ALL_GRANTS)
	defer rig_close(r)
	END :: "0\r\n\r\n"

	// Split input dispatches only when complete, for every retaining feature.
	Split :: struct {
		method, target, body, reply: string,
	}
	for split in ([]Split {
			{"POST", RUNS, GENERATION, "recorded"},
			{"POST", DEFINITION, SOURCE_VIEW, `"revision":"`},
			{"PUT", SETTINGS, SETTING, `"count":1`},
		}) {
		half := len(split.body) / 2
		fixed := head_of(split.method, split.target, len(split.body))
		_ = expect(t, r, {fixed, split.body[:half]}, 0, "")
		_ = expect(t, r, {fixed, split.body[:half], split.body[half:]}, 200, split.reply)
		chunked := message(split.method, split.target, "", FULL + CHUNKED)
		_ = expect(t, r, {chunked, as_chunk(split.body[:half]), as_chunk(split.body[half:])}, 0, "")
		_ = expect(t, r, {chunked, as_chunk(split.body[:half]), as_chunk(split.body[half:]), END}, 200, split.reply)
		before := mark_of(r)
		_ = expect(t, r, {fixed, split.body[:half]}, 400, "invalid_request_body", hang_up = true)
		testing.expect(t, mark_of(r) == before)
	}
	testing.expect_value(t, r.calls.count, 2)

	// The worker cap is exact and smaller than the API cap.
	spaces := strings.repeat(" ", lw.WORKERS_BODY_MAX - len(SETTING), context.temp_allocator)
	padded := strings.concatenate({SETTING[:len(SETTING) - 1], spaces, "}"}, context.temp_allocator)
	testing.expect_value(t, len(padded), lw.WORKERS_BODY_MAX)
	_ = expect(t, r, {message("PUT", SETTINGS, padded)}, 200, `"count":1`)
	_ = expect(t, r, {message("PUT", SETTINGS, "", FULL + CHUNKED), as_chunk(padded), END}, 200, `"count":1`)
	untouched(t, r, head_of("PUT", SETTINGS, lw.WORKERS_BODY_MAX + 1), 413, "body_too_large")
	chunked_put := message("PUT", SETTINGS, "", FULL + CHUNKED)
	_ = expect(t, r, {chunked_put, fmt.tprintf("%x\r\n", lw.WORKERS_BODY_MAX + 1)}, 413, "body_too_large")
	for target in ([]string{RUNS, DEFINITION}) {
		untouched(t, r, head_of("POST", target, lw.API_BODY_MAX + 1), 413, "body_too_large")
		head := message("POST", target, "", FULL + CHUNKED)
		_ = expect(t, r, {head, fmt.tprintf("%x\r\n", lw.API_BODY_MAX + 1)}, 413, "body_too_large")
	}

	deadlines(t, r)
	testing.expect_value(t, r.calls.count, 3)

	// The editor refuses surplus and any GET body.
	untouched(t, r, fmt.tprintf("%sx", message("POST", DEFINITION, SOURCE_VIEW)), 400, "invalid_request_body")
	surplus := fmt.tprintf("%s%s%sx", message("POST", DEFINITION, "", FULL + CHUNKED), as_chunk(SOURCE_VIEW), END)
	untouched(t, r, surplus, 400, "invalid_request_body")
	evidence := "/api/v1/workflow-editor/runs/absent"
	untouched(t, r, message("GET", evidence, "{}"), 400, "invalid_request_body")
	untouched(t, r, message("GET", evidence, "", FULL + CHUNKED), 400, "invalid_request_body")
	untouched(t, r, fmt.tprintf("%sx", message("GET", evidence, "")), 400, "invalid_request_body")

	// Elsewhere surplus is never read, so a pipelined request cannot dispatch.
	before := mark_of(r)
	pipelined := fmt.tprintf("%s%s", message("POST", RUNS, GENERATION), message("POST", START, `{}`))
	_ = expect(t, r, {pipelined}, 200, "recorded")
	after := before
	after.writes += 1
	testing.expect(t, mark_of(r) == after)

	// The next valid request of each feature still succeeds.
	_ = expect(t, r, {message("GET", "/api/v1/workflows/sources", "")}, 200, `"discovered":[]`)
	_ = expect(t, r, {message("POST", RUNS, GENERATION)}, 200, "recorded")
	_ = expect(t, r, {message("POST", DEFINITION, SOURCE_VIEW)}, 200, `"revision":"`)
	_ = expect(t, r, {message("GET", SETTINGS, "")}, 200, `"count":1`)

	// Gates list the webhost tests by exact name, so these run here.
	record_publication_needs_a_clean_stage_close(t)
	record_publication_recovers_abandoned_stages(t)
}

// A private state folder below TMPDIR for the publication of the record.
@(private = "file")
State :: struct {
	path: [posix.PATH_MAX + 1]u8,
	fd:   i32,
}

@(private = "file")
STAGES := [4]cstring{".serve-web.0.tmp", ".serve-web.1.tmp", ".serve-web.2.tmp", ".serve-web.3.tmp"}

@(private = "file")
state_open :: proc(t: ^testing.T, s: ^State) -> bool {
	base := string(posix.getenv("TMPDIR"))
	if base == "" {base = "/tmp"}
	n := copy(s.path[:posix.PATH_MAX], base)
	copy(s.path[n:posix.PATH_MAX], "/publish.XXXXXX")
	s.fd = -1
	if !testing.expect(t, posix.mkdtemp(raw_data(s.path[:])) != nil) {return false}
	s.fd = i32(posix.open(cstring(&s.path[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	return testing.expect(t, s.fd >= 0)
}

@(private = "file")
state_close :: proc(s: ^State) {
	if s.fd < 0 {return}
	for name in STAGES {_ = posix.unlinkat(posix.FD(s.fd), name, {})}
	for name in ([]cstring{STATE_NAME, LOCK_NAME, "kept"}) {_ = posix.unlinkat(posix.FD(s.fd), name, {})}
	close_fd(s.fd)
	_ = posix.rmdir(cstring(&s.path[0]))
}

@(private = "file")
state_file :: proc(t: ^testing.T, s: ^State, name: cstring, text: string, mode: u16) {
	fd := i32(posix.openat(posix.FD(s.fd), name, {.WRONLY, .CREAT, .EXCL}, transmute(posix.mode_t)u16(0o600)))
	if !testing.expect(t, fd >= 0) {return}
	testing.expect(t, write_fd(fd, transmute([]u8)text))
	testing.expect(t, posix.fchmod(posix.FD(fd), transmute(posix.mode_t)mode) == .OK)
	close_fd(fd)
}

@(private = "file")
state_has :: proc(s: ^State, name: cstring) -> bool {
	st: posix.stat_t
	return posix.fstatat(posix.FD(s.fd), name, &st, {.SYMLINK_NOFOLLOW}) == .OK
}

@(private = "file")
state_holds :: proc(t: ^testing.T, s: ^State, want: string, loc := #caller_location) {
	// A new descriptor, as a reader that arrives later.
	fd := i32(posix.open(cstring(&s.path[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	testing.expect(t, fd >= 0, loc = loc)
	defer close_fd(fd)
	buf: [256]u8
	n, found := read_private(fd, STATE_NAME, buf[:])
	testing.expectf(t, found == .Safe && string(buf[:n]) == want, "%v %q", found, string(buf[:n]), loc = loc)
}

@(private = "file")
record_publication_needs_a_clean_stage_close :: proc(t: ^testing.T) {
	s: State
	if !state_open(t, &s) {return}
	defer state_close(&s)
	defer test_stage_close = {}
	older, newer := "older record", "newer record"
	testing.expect(t, publish(s.fd, transmute([]u8)older))
	test_stage_close = {fail_at = 1}
	testing.expect(t, !publish(s.fd, transmute([]u8)newer))
	testing.expect_value(t, test_stage_close.calls, 1)
	state_holds(t, &s, older)
	for name in STAGES {testing.expect(t, !state_has(&s, name))}
	test_stage_close = {}
	testing.expect(t, publish(s.fd, transmute([]u8)newer))
	state_holds(t, &s, newer)
}

@(private = "file")
record_publication_recovers_abandoned_stages :: proc(t: ^testing.T) {
	record, newer := "record", "newer record"

	// Four interrupted starts left every name behind.
	s: State
	if !state_open(t, &s) {return}
	defer state_close(&s)
	for name in STAGES {state_file(t, &s, name, "abandoned", 0o600)}
	testing.expect(t, publish(s.fd, transmute([]u8)record))
	state_holds(t, &s, record)
	for name in STAGES {testing.expect(t, !state_has(&s, name))}

	// The cleanup of an older publisher leaves a newer record.
	testing.expect(t, publish(s.fd, transmute([]u8)newer))
	testing.expect(t, unpublish(s.fd, transmute([]u8)record))
	state_holds(t, &s, newer)

	// A link, a second name of a file and a wrong mode are not ours to remove.
	odd: State
	if !state_open(t, &odd) {return}
	defer state_close(&odd)
	state_file(t, &odd, "kept", "kept", 0o600)
	testing.expect(t, posix.symlinkat("kept", posix.FD(odd.fd), STAGES[0]) == .OK)
	testing.expect(t, posix.linkat(posix.FD(odd.fd), "kept", posix.FD(odd.fd), STAGES[1], {}) == .OK)
	state_file(t, &odd, STAGES[2], "open", 0o644)
	state_file(t, &odd, STAGES[3], "abandoned", 0o600)
	testing.expect(t, publish(odd.fd, transmute([]u8)record))
	state_holds(t, &odd, record)
	for name in STAGES[:3] {testing.expect(t, state_has(&odd, name))}
	testing.expect(t, !state_has(&odd, STAGES[3]))
	// With no usable name nothing is published and the record stays.
	state_file(t, &odd, STAGES[3], "open", 0o644)
	testing.expect(t, !publish(odd.fd, transmute([]u8)newer))
	state_holds(t, &odd, record)
	for name in STAGES {testing.expect(t, state_has(&odd, name))}

	record_publication_refuses_an_unsafe_record(t)
}

@(private = "file")
state_links_to :: proc(t: ^testing.T, s: ^State, name: cstring, target: string, loc := #caller_location) {
	buf: [64]u8
	n := posix.readlinkat(posix.FD(s.fd), name, raw_data(buf[:]), len(buf))
	testing.expectf(t, n >= 0 && string(buf[:max(int(n), 0)]) == target, "link %v", n, loc = loc)
}

// An unsafe discovery record is never replaced. The last stage is free and the
// link points to an ordinary private file, so only the check of the record
// itself can refuse.
@(private = "file")
record_publication_refuses_an_unsafe_record :: proc(t: ^testing.T) {
	s: State
	if !state_open(t, &s) {return}
	defer state_close(&s)
	newer := "newer record"
	state_file(t, &s, "kept", "kept", 0o600)
	testing.expect(t, posix.symlinkat("kept", posix.FD(s.fd), STAGES[0]) == .OK)
	state_file(t, &s, STAGES[1], "open", 0o644)
	state_file(t, &s, STAGES[2], "open", 0o644)
	testing.expect(t, posix.symlinkat("kept", posix.FD(s.fd), STATE_NAME) == .OK)

	testing.expect(t, !publish(s.fd, transmute([]u8)newer))
	state_links_to(t, &s, STATE_NAME, "kept")
	state_links_to(t, &s, STAGES[0], "kept")
	buf: [64]u8
	n, found := read_private(s.fd, "kept", buf[:])
	testing.expectf(t, found == .Safe && string(buf[:n]) == "kept", "%v %q", found, string(buf[:n]))
	for name in STAGES[1:3] {testing.expect(t, state_has(&s, name))}
	testing.expect(t, !state_has(&s, STAGES[3]))
	testing.expect(t, state_has(&s, LOCK_NAME))

	// The same stages with a safe record publish.
	testing.expect(t, posix.unlinkat(posix.FD(s.fd), STATE_NAME, {}) == .OK)
	testing.expect(t, publish(s.fd, transmute([]u8)newer))
	state_holds(t, &s, newer)
	state_links_to(t, &s, STAGES[0], "kept")
	for name in STAGES[1:3] {testing.expect(t, state_has(&s, name))}
}
