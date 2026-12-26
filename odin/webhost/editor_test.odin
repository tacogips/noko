#+test
#+build darwin
package webhost

// Native owner API journeys over a private synthetic project.

import "core:strings"
import "core:sys/posix"
import "core:testing"
import we "../webeditor"

@(private)
SOURCE ::`{"format":"noko-local-v1","id":"demo","entryStepId":"choose","nodes":[{"id":"pick","kind":"literal","text":"left"},{"id":"keep","kind":"pass"}],"steps":[{"id":"choose","nodeId":"pick"},{"id":"one","nodeId":"keep"},{"id":"two","nodeId":"keep"}],"transitions":[{"fromStepId":"choose","target":{"kind":"local","toStepId":"one","equals":"right"}},{"fromStepId":"choose","target":{"kind":"local","toStepId":"two","otherwise":true}}]}`

@(private)
Project :: struct {
	root: [posix.PATH_MAX + 1]u8,
	fd:   i32,
}

@(private)
make_dir ::proc(t: ^testing.T, parent: i32, name: cstring) -> i32 {
	testing.expect(t, posix.mkdirat(posix.FD(parent), name, transmute(posix.mode_t)u16(0o700)) == .OK)
	fd := open_dir(parent, string(name), false)
	testing.expect(t, fd >= 0)
	return fd
}

// ROOT/team/{sources/demo/workflow.json,copies} below TMPDIR.
@(private)
project_make ::proc(t: ^testing.T, p: ^Project) -> (root: string) {
	base := string(posix.getenv("TMPDIR"))
	if base == "" {base = "/tmp"}
	template: [posix.PATH_MAX + 1]u8
	n := copy(template[:], base)
	copy(template[n:], "/editor.XXXXXX")
	testing.expect(t, posix.mkdtemp(raw_data(template[:])) != nil)
	testing.expect(t, posix.realpath(cstring(&template[0]), raw_data(p.root[:])) != nil)
	root = string(cstring(&p.root[0]))
	p.fd = i32(posix.open(cstring(&p.root[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	team := make_dir(t, p.fd, "team")
	defer close_fd(team)
	sources := make_dir(t, team, "sources")
	defer close_fd(sources)
	demo := make_dir(t, sources, "demo")
	defer close_fd(demo)
	close_fd(make_dir(t, team, "copies"))
	file := i32(posix.openat(posix.FD(demo), "workflow.json", {.WRONLY, .CREAT, .EXCL}, transmute(posix.mode_t)u16(0o600)))
	testing.expect(t, file >= 0 && write_fd(file, transmute([]u8)string(SOURCE)))
	close_fd(file)
	return root
}

@(private)
project_remove ::proc(p: ^Project) {
	root := p.fd
	for path in ([]cstring{"team/sources/demo/workflow.json", "team/copies/demo.rec", "team/copies/demo.stage"}) {
		_ = posix.unlinkat(posix.FD(root), path, {})
	}
	for path in ([]cstring{"team/sources/demo", "team/sources", "team/copies", "team"}) {
		_ = posix.unlinkat(posix.FD(root), path, {.REMOVEDIR})
	}
	close_fd(root)
	_ = posix.rmdir(cstring(&p.root[0]))
}

@(private = "file")
call :: proc(t: ^testing.T, e: ^Editor, method, target, body: string, want: int) -> string {
	route := we.match(method, target)
	testing.expect(t, route.op != .None)
	out := strings.builder_make(context.temp_allocator)
	status := editor_handle(e, &route, "team", transmute([]u8)body, &out)
	testing.expectf(t, status == want, "%v %v: %v %v", method, target, status, strings.to_string(out))
	return strings.to_string(out)
}

@(private = "file")
field :: proc(reply, name: string) -> string {
	key := strings.concatenate({`"`, name, `":"`}, context.temp_allocator)
	at := strings.index(reply, key)
	if at < 0 {return ""}
	rest := reply[at + len(key):]
	return rest[:max(strings.index_byte(rest, '"'), 0)]
}

@(private = "file")
COPY_PATH :: "/api/v1/workflows/sources/demo/editable-copy"

@(private = "file")
revision_of :: proc(t: ^testing.T, e: ^Editor, view: string) -> string {
	body := strings.concatenate({`{"sourceId":"demo","view":"`, view, `"}`}, context.temp_allocator)
	return field(call(t, e, "POST", "/api/v1/workflow-editor/definition", body, 200), "revision")
}

@(private = "file")
source_unchanged :: proc(t: ^testing.T, e: ^Editor) {
	project, status := editor_lock(e)
	testing.expect(t, status == .Ok)
	defer close_fd(project)
	data, read := load_source(e, project, "demo")
	defer delete(data, e.allocator)
	testing.expect(t, read == .Ok && string(data) == SOURCE)
}

// A change whose stage does not close leaves the old copy, also for an editor
// that is opened afterwards. The retry then publishes.
@(private = "file")
copy_close_keeps_the_old_copy :: proc(t: ^testing.T, e: ^Editor, root: string, fd: i32) {
	RECORD :: "team/copies/demo.rec"
	before_buf, after_buf: [16384]u8
	before, found := read_private(fd, RECORD, before_buf[:])
	testing.expect_value(t, found, File_State.Safe)
	view := call(t, e, "POST", "/api/v1/workflow-editor/definition", `{"sourceId":"demo","view":"copy"}`, 200)
	revision := field(view, "revision")
	body := strings.concatenate({
		`{"sourceId":"demo","nodeId":"pick","expectedRevision":"`, revision,
		`","expectedAssetRevision":"`, field(view, "assetRevision"), `","choice":1}`,
	}, context.temp_allocator)

	test_stage_close = {fail_at = 1}
	refused := call(t, e, "POST", "/api/v1/workflow-editor/node-settings", body, 503)
	testing.expect(t, field(refused, "error") == "unavailable")
	testing.expect_value(t, test_stage_close.calls, 1)
	test_stage_close = {}
	stage: posix.stat_t
	testing.expect(t, posix.fstatat(posix.FD(fd), "team/copies/demo.stage", &stage, {.SYMLINK_NOFOLLOW}) != .OK)

	again, opened := editor_open({root, true}, "team", 2, context.allocator)
	if !testing.expect(t, opened) {return}
	defer editor_close(again)
	after, read := read_private(fd, RECORD, after_buf[:])
	testing.expect_value(t, read, File_State.Safe)
	testing.expect(t, string(after_buf[:after]) == string(before_buf[:before]), "the old copy changed")
	testing.expect(t, revision_of(t, again, "copy") == revision)

	_ = call(t, again, "POST", "/api/v1/workflow-editor/node-settings", body, 200)
	testing.expect(t, revision_of(t, again, "copy") != revision)
}

@(test)
editor_publication_failures_keep_source_and_recover :: proc(t: ^testing.T) {
	project: Project
	root := project_make(t, &project)
	defer project_remove(&project)
	e, ok := editor_open({root, true}, "team", 1, context.allocator)
	testing.expect(t, ok)
	if !ok {return}
	defer editor_close(e)
	body := strings.concatenate({`{"expectedRevision":"`, revision_of(t, e, "source"), `"}`}, context.temp_allocator)
	exists :: proc(fd: i32, path: cstring) -> bool {
		st: posix.stat_t
		return posix.fstatat(posix.FD(fd), path, &st, {.SYMLINK_NOFOLLOW}) == .OK
	}

	// A stage that does not close publishes no copy.
	defer test_stage_close = {}
	test_stage_close = {fail_at = 1}
	refused := call(t, e, "POST", COPY_PATH, body, 503)
	testing.expect(t, field(refused, "error") == "unavailable")
	testing.expect_value(t, test_stage_close.calls, 1)
	testing.expect(t, !exists(project.fd, "team/copies/demo.rec") && !exists(project.fd, "team/copies/demo.stage"))
	source_unchanged(t, e)
	test_stage_close = {}

	e.fault = .Fail_Staged
	_ = call(t, e, "POST", COPY_PATH, body, 503)
	testing.expect(t, !exists(project.fd, "team/copies/demo.rec") && !exists(project.fd, "team/copies/demo.stage"))
	source_unchanged(t, e)

	e.fault = .Stop_Staged
	_ = call(t, e, "POST", COPY_PATH, body, 503)
	testing.expect(t, !exists(project.fd, "team/copies/demo.rec") && exists(project.fd, "team/copies/demo.stage"))

	e.fault = .Stop_Published
	reply := call(t, e, "POST", COPY_PATH, body, 503)
	testing.expect(t, field(reply, "error") == "publication_uncertain")
	testing.expect(t, exists(project.fd, "team/copies/demo.rec") && !exists(project.fd, "team/copies/demo.stage"))

	// Read-back decides. The complete copy is there and a retry conflicts.
	e.fault = .None
	testing.expect(t, len(revision_of(t, e, "copy")) == we.REVISION_LEN)
	_ = call(t, e, "POST", COPY_PATH, body, 409)
	source_unchanged(t, e)
	copy_close_keeps_the_old_copy(t, e, root, project.fd)
	// Gates list the webhost tests by exact name, so the draft checks run here.
	check_drafts(t)
}

@(test)
editor_jobs_interleave_and_cancel_only_their_target :: proc(t: ^testing.T) {
	project: Project
	root := project_make(t, &project)
	defer project_remove(&project)
	e, ok := editor_open({root, true}, "team", 9, context.allocator)
	testing.expect(t, ok)
	if !ok {return}
	defer editor_close(e)
	_ = call(t, e, "POST", COPY_PATH, strings.concatenate({`{"expectedRevision":"`, revision_of(t, e, "source"), `"}`}, context.temp_allocator), 200)
	start := strings.concatenate({`{"sourceId":"demo","expectedRevision":"`, revision_of(t, e, "copy"), `"}`}, context.temp_allocator)
	first := call(t, e, "POST", "/api/v1/workflow-editor/launches", start, 202)
	second := call(t, e, "POST", "/api/v1/workflow-editor/launches", start, 202)
	testing.expect(t, field(first, "sessionId") != field(second, "sessionId"))
	testing.expect(t, editor_advance(e))
	a, b := &e.registry.sessions[0], &e.registry.sessions[1]
	testing.expect(t, a.state == .Running && b.state == .Running && a.count == 1 && b.count == 1)
	testing.expect(t, editor_cancel(e, a.session))
	// A late completion of the cancelled job changes nothing.
	testing.expect(t, !we.settle(e.registry, {9, 0, 1}, true, false))
	for editor_advance(e) {}
	testing.expect(t, a.state == .Cancelled && a.count == 1)
	testing.expect(t, b.state == .Succeeded && b.count == 2)
	testing.expect(t, we.text(&b.executions[1].step) == "two")
	testing.expect(t, !editor_cancel(e, b.session))
}
