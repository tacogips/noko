#+test
#+build darwin
package main

// The local instance commands over a real private store, the real engine and
// its journals. Run with ODIN_TEST_THREADS=1 and a private TMPDIR.

import app "../../appmodel"
import roots "../../approot"
import lc "../../localconfig"
import pv "../../providers"
import providers "../../providers/store"
import il "../../instanceexecution/local"
import host "../../instancehost"
import ins "../../instances"
import x "../../instanceexecution"
import rh "../../runhost"
import st "../../runstore"
import "core:c"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
EXEC_FIRST :: `{"format":"noko-local-v1","id":"report","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"synthetic"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
@(private = "file")
EXEC_SECOND :: `{"format":"noko-local-v1","id":"report","entryStepId":"s","nodes":[{"id":"n","kind":"fail"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

@(private = "file")
Exec_Fixture :: struct {
	target:     ins.Target,
	home:       string,
	definition: string,
}

@(private = "file")
exec_definition :: proc(t: ^testing.T, path, data: string) {
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	posix.unlink(cpath)
	fd := posix.open(cpath, {.WRONLY, .CREAT, .EXCL}, transmute(posix.mode_t)u16(0o600))
	testing.expect(t, fd >= 0)
	testing.expect_value(t, int(posix.write(fd, raw_data(data), c.size_t(len(data)))), len(data))
	posix.close(fd)
}

@(private = "file")
exec_fixture :: proc(t: ^testing.T, initial := EXEC_FIRST) -> Exec_Fixture {
	base := posix.getenv("TMPDIR")
	if base == nil { testing.fail_now(t, "TMPDIR is required") }
	resolved: [1024]u8
	if posix.realpath(base, raw_data(resolved[:])) == nil { testing.fail_now(t, "TMPDIR is unresolved") }
	buf: [1100]u8
	n := copy(buf[:len(buf) - 1], fmt.tprintf("%s/execution.XXXXXX", string(cstring(raw_data(resolved[:])))))
	if posix.mkdtemp(raw_data(buf[:])) == nil { testing.fail_now(t, "cannot create the private directory") }
	dir := strings.clone(string(buf[:n]), context.temp_allocator)
	f := Exec_Fixture{
		target = {fmt.tprintf("%s/store", dir), "local", .User},
		home = dir,
		definition = fmt.tprintf("%s/plan.json", dir),
	}
	root := strings.clone_to_cstring(f.target.root, context.temp_allocator)
	testing.expect(t, posix.mkdir(root, {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	exec_definition(t, f.definition, initial)
	r := ins.execute(f.target, {verb = .Create, identity = "nightly", workflow = "report", display_name = "Nightly", definition = f.definition})
	testing.expect_value(t, r.error, ins.Error.None)
	ins.result_release(&r)
	return f
}

// The exit code, the public failure name and the exact answer of one command.
@(private = "file")
exec_command :: proc(f: Exec_Fixture, verb: string, operands: []string, hooks := Instance_Hooks{}) -> (int, string, string) {
	request, ok := instance_execution_parse(instance_execution_verb(verb), operands)
	if !ok { return 2, "usage", "" }
	b := strings.builder_make(context.temp_allocator)
	code, failure := instance_execution(f.target, request, hooks, &b)
	return code, failure, strings.to_string(b)
}

@(private = "file")
exec_reload :: proc(f: Exec_Fixture, revision := "1") -> (int, string, string) {
	return exec_command(f, "reload", {"--identity", "nightly", "--if-revision", revision, "--definition", f.definition})
}

@(private = "file")
exec_run :: proc(f: Exec_Fixture, revision := "1", hooks := Instance_Hooks{}) -> (int, string, string) {
	return exec_command(f, "run", {"--identity", "nightly", "--if-revision", revision, "--wait"}, hooks)
}

@(private = "file")
exec_history :: proc(f: Exec_Fixture, limit := "100") -> (int, string, string) {
	return exec_command(f, "executions", {"--identity", "nightly", "--limit", limit})
}

@(test)
instance_execution_runs_the_saved_selection :: proc(t: ^testing.T) {
	f := exec_fixture(t)
	_, failure, _ := exec_run(f)
	testing.expect_value(t, failure, "Unselected")
	exec_definition(t, f.definition, EXEC_SECOND)
	_, failure, _ = exec_reload(f)
	testing.expect_value(t, failure, "SelectionMismatch")
	exec_definition(t, f.definition, EXEC_FIRST)
	code, why, answer := exec_reload(f)
	testing.expect(t, code == 0 && why == "" && strings.contains(answer, `"reloaded":true`))
	// A changed source file does not change what runs.
	exec_definition(t, f.definition, EXEC_SECOND)
	code, why, answer = exec_run(f)
	testing.expect(t, code == 0 && why == "")
	testing.expectf(t, strings.contains(answer, `"sessionId":"1"`) && strings.contains(answer, `"status":"completed"`), "%s", answer)
	code, why, _ = exec_reload(f)
	testing.expect(t, code == 0 && why == "")
	code, why, answer = exec_run(f)
	testing.expect(t, code == 1 && why == "")
	testing.expectf(t, strings.contains(answer, `"sessionId":"2"`) && strings.contains(answer, `"status":"failed"`), "%s", answer)
	_, _, third := exec_run(f)
	testing.expect(t, strings.contains(third, `"sessionId":"3"`))
	_, _, newest := exec_history(f, "2")
	testing.expect_value(t, newest, `[{"sessionId":"3","status":"failed","exitCode":1,"reason":null},{"sessionId":"2","status":"failed","exitCode":1,"reason":null}]` + "\n")
	_, _, all := exec_history(f)
	_, _, again := exec_history(f)
	testing.expect(t, all == again && strings.contains(all, `{"sessionId":"1","status":"completed","exitCode":0,"reason":null}`))
}

@(private = "file")
Exec_Probe :: struct {
	f:           Exec_Fixture,
	calls:       int,
	active:      string,
	second:      string,
	reloaded:    string,
	wrong:       string,
	cancelled:   string,
	cancel_code: int,
	// Journal reads of the one listing, by path.
	reads:       int,
	observes:    int,
}

@(private = "file")
exec_while_active :: proc(ctx: rawptr) {
	p := (^Exec_Probe)(ctx)
	p.calls += 1
	_, _, p.active = exec_history(p.f)
	_, p.second, _ = exec_run(p.f)
	_, p.reloaded, _ = exec_reload(p.f)
	_, p.wrong, _ = exec_command(p.f, "cancel", {"--identity", "nightly", "--if-revision", "1", "--session", "9"})
	p.cancel_code, _, p.cancelled = exec_command(p.f, "cancel",
		{"--identity", "nightly", "--if-revision", "1", "--session", "1", "--reason", "operator stop"})
}

@(test)
instance_execution_cancels_the_active_run_only :: proc(t: ^testing.T) {
	f := exec_fixture(t)
	_, failure, _ := exec_reload(f)
	testing.expect_value(t, failure, "")
	probe := Exec_Probe{f = f}
	code, why, answer := exec_run(f, "1", {ctx = &probe, journaled = exec_while_active})
	testing.expect_value(t, probe.calls, 1)
	testing.expect_value(t, probe.active, `[{"sessionId":"1","status":"running","exitCode":null,"reason":null}]` + "\n")
	testing.expect_value(t, probe.second, "Busy")
	testing.expect_value(t, probe.reloaded, "Busy")
	testing.expect_value(t, probe.wrong, "NotFound")
	testing.expect_value(t, probe.cancel_code, 0)
	testing.expect_value(t, probe.cancelled, `{"sessionId":"1","cancellationRequested":true,"status":"cancelling"}` + "\n")
	testing.expect(t, code == 1 && why == "")
	testing.expectf(t, strings.contains(answer, `"status":"cancelled"`), "%s", answer)
	_, _, rows := exec_history(f)
	testing.expect_value(t, rows, `[{"sessionId":"1","status":"cancelled","exitCode":1,"reason":"operator stop"}]` + "\n")
	_, why, _ = exec_command(f, "cancel", {"--identity", "nightly", "--if-revision", "1", "--session", "1"})
	testing.expect_value(t, why, "Settled")
	// A later session is untouched by the earlier cancellation.
	code, why, answer = exec_run(f)
	testing.expect(t, code == 0 && why == "" && strings.contains(answer, `"sessionId":"2"`))
}

@(private = "file")
Exec_Root_Move :: struct {
	t: ^testing.T,
	root, parked, run: string,
	before: rh.Receipt_Data,
	calls: int,
}

@(private = "file")
exec_move_root_after_receipt :: proc(ctx: rawptr) {
	p := (^Exec_Root_Move)(ctx)
	p.calls += 1
	receipt, reason := rh.session_read(p.run, 1)
	if !testing.expect_value(p.t, reason, st.Reason.None) {return}
	p.before = receipt
	root := strings.clone_to_cstring(p.root, context.temp_allocator)
	parked := strings.clone_to_cstring(p.parked, context.temp_allocator)
	if !testing.expect_value(p.t, posix.rename(root, parked), 0) {return}
	testing.expect(p.t, posix.mkdir(root, {.IRUSR, .IWUSR, .IXUSR}) == .OK)
}

@(test)
instance_execution_reopens_after_its_root_moves_at_journal_ready :: proc(t: ^testing.T) {
	f := exec_fixture(t)
	reloaded, failure, _ := exec_reload(f)
	if !testing.expect(t, reloaded == 0 && failure == "") {return}
	root := f.target.root
	p := Exec_Root_Move{
		t = t, root = root, parked = fmt.tprintf("%s.parked", root),
		run = fmt.tprintf("%s/run-1", root),
	}
	code, why, _ := exec_run(f, "1", {ctx = &p, journaled = exec_move_root_after_receipt})
	testing.expect_value(t, p.calls, 1)
	testing.expect(t, code == 1 && why == "Indeterminate")

	// Removing the empty replacement also proves it received no run data.
	root_path := strings.clone_to_cstring(root, context.temp_allocator)
	parked_path := strings.clone_to_cstring(p.parked, context.temp_allocator)
	if !testing.expect(t, posix.rmdir(root_path) == .OK && posix.rename(parked_path, root_path) == 0) {return}
	history_code, history_why, rows := exec_history(f)
	testing.expect(t, history_code == 0 && history_why == "")
	testing.expect_value(t, rows, `[{"sessionId":"1","status":"running","exitCode":null,"reason":null}]` + "\n")
	after, reason := rh.session_read(p.run, 1)
	testing.expect_value(t, reason, st.Reason.None)
	testing.expect_value(t, after, p.before)
	page, page_reason := rh.session_events(p.run, 1, p.before.revision, 1)
	testing.expect_value(t, page_reason, st.Reason.None)
	testing.expect(t, page.count == 0 && !page.has_more && page.next_after == p.before.revision)
	_, retry_why, _ := exec_run(f)
	testing.expect_value(t, retry_why, "Busy")
	cancel_code, cancel_why, _ := exec_command(f, "cancel",
		{"--identity", "nightly", "--if-revision", "1", "--session", "1", "--reason", "operator stop"})
	testing.expect(t, cancel_code == 0 && cancel_why == "")
	history_code, history_why, rows = exec_history(f)
	testing.expect(t, history_code == 0 && history_why == "")
	testing.expect_value(t, rows, `[{"sessionId":"1","status":"cancelled","exitCode":1,"reason":"operator stop"}]` + "\n")
}

@(test)
instance_execution_isolates_edits_and_recreation :: proc(t: ^testing.T) {
	f := exec_fixture(t)
	_, failure, _ := exec_reload(f)
	testing.expect_value(t, failure, "")
	code, _, _ := exec_run(f)
	testing.expect_value(t, code, 0)
	r := ins.execute(f.target, {verb = .Update, identity = "nightly", display_name = "Daily", expected = 1})
	testing.expect_value(t, r.error, ins.Error.None)
	ins.result_release(&r)
	_, failure, _ = exec_run(f, "1")
	testing.expect_value(t, failure, "Stale")
	_, failure, _ = exec_run(f, "2")
	testing.expect_value(t, failure, "Unselected")
	_, _, rows := exec_history(f)
	testing.expect(t, strings.contains(rows, `"sessionId":"1"`))
	r = ins.execute(f.target, {verb = .Remove, identity = "nightly", expected = 2})
	testing.expect_value(t, r.error, ins.Error.None)
	ins.result_release(&r)
	_, failure, _ = exec_history(f)
	testing.expect_value(t, failure, "NotFound")
	r = ins.execute(f.target, {verb = .Create, identity = "nightly", workflow = "report", display_name = "Again", definition = f.definition, expected = 3})
	testing.expect_value(t, r.error, ins.Error.None)
	ins.result_release(&r)
	_, _, rows = exec_history(f)
	testing.expect_value(t, rows, "[]\n")
	_, failure, _ = exec_run(f, "4")
	testing.expect_value(t, failure, "Unselected")
}

@(test)
instance_execution_rejects_unsupported_input :: proc(t: ^testing.T) {
	f := exec_fixture(t)
	for operands in ([][]string{
		{"--identity", "nightly", "--if-revision", "1", "--server", "x"},
		{"--identity", "nightly", "--if-revision", "01"},
		{"--identity", "nightly", "--if-revision", "1", "--wait", "--wait"},
	}) {
		code, _, _ := exec_command(f, "run", operands)
		testing.expectf(t, code == 2, "%v", operands)
	}
	code, _, _ := exec_command(f, "executions", {"--identity", "nightly", "--limit", "101"})
	testing.expect_value(t, code, 2)
	code, _, _ = exec_command(f, "cancel", {"--identity", "nightly", "--if-revision", "1", "--session", "0"})
	testing.expect_value(t, code, 2)
	// An agent plan is admitted but it is not the definition given to create.
	exec_definition(t, f.definition, `{"format":"noko-local-v1","id":"report","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"synthetic"},{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"n"},{"id":"x","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"x"}}]}`)
	_, failure, _ := exec_reload(f)
	testing.expect_value(t, failure, "SelectionMismatch")
	_, _, rows := exec_history(f)
	testing.expect_value(t, rows, "[]\n")
}

@(test)
instance_execution_rejects_malformed_definition :: proc(t: ^testing.T) {
	f := exec_fixture(t)
	// An agent cannot be the entry step, so compilation fails before admission.
	exec_definition(t, f.definition, `{"format":"noko-local-v1","id":"report","entryStepId":"s","nodes":[{"id":"n","kind":"agent"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`)
	_, failure, _ := exec_reload(f)
	testing.expect_value(t, failure, "InvalidDefinition")
	_, _, rows := exec_history(f)
	testing.expect_value(t, rows, "[]\n")
}

@(private = "file")
exec_missing :: proc(path: string) -> bool {
	st: posix.stat_t
	return posix.lstat(strings.clone_to_cstring(path, context.temp_allocator), &st) != .OK
}

@(private = "file")
exec_every_verb :: proc(t: ^testing.T, f: Exec_Fixture, want: string, loc := #caller_location) {
	code, why, answer := exec_reload(f)
	testing.expect(t, code == 1 && why == want && answer == "", why, loc = loc)
	code, why, answer = exec_run(f)
	testing.expect(t, code == 1 && why == want && answer == "", why, loc = loc)
	code, why, answer = exec_history(f)
	testing.expect(t, code == 1 && why == want && answer == "", why, loc = loc)
	code, why, answer = exec_command(f, "cancel", {"--identity", "nightly", "--if-revision", "1", "--session", "1"})
	testing.expect(t, code == 1 && why == want && answer == "", why, loc = loc)
}

@(test)
instance_execution_refuses_unsafe_and_foreign_targets :: proc(t: ^testing.T) {
	f := exec_fixture(t)
	_, failure, _ := exec_reload(f)
	testing.expect_value(t, failure, "")
	code, _, _ := exec_run(f)
	testing.expect_value(t, code, 0)
	_, _, before := exec_history(f)

	root := strings.clone_to_cstring(f.target.root, context.temp_allocator)
	testing.expect(t, posix.chmod(root, transmute(posix.mode_t)u16(0o750)) == .OK)
	exec_every_verb(t, f, "Unsafe")
	testing.expect(t, posix.chmod(root, transmute(posix.mode_t)u16(0o700)) == .OK)

	linked := f
	linked.target.root = fmt.tprintf("%s.link", f.target.root)
	testing.expect(t, posix.symlink(root, strings.clone_to_cstring(linked.target.root, context.temp_allocator)) == .OK)
	exec_every_verb(t, linked, "Unsafe")

	// Another profile or scope never reaches the key.
	other_profile := f
	other_profile.target.profile = "other"
	exec_every_verb(t, other_profile, "NotFound")
	other_scope := f
	other_scope.target.scope = .Project
	exec_every_verb(t, other_scope, "NotFound")

	testing.expect(t, exec_missing(fmt.tprintf("%s/run-2", f.target.root)))
	_, _, after := exec_history(f)
	testing.expect_value(t, after, before)
}

// SQLite stores user_version big endian at header offset 60.
@(private = "file")
exec_format :: proc(t: ^testing.T, f: Exec_Fixture) -> int {
	path := strings.clone_to_cstring(fmt.tprintf("%s/instances.img", f.target.root), context.temp_allocator)
	fd := posix.open(path, {})
	testing.expect(t, fd >= 0)
	defer posix.close(fd)
	header: [64]u8
	testing.expect_value(t, int(posix.read(fd, raw_data(header[:]), len(header))), len(header))
	return int(header[63])
}

@(test)
instance_execution_upgrades_only_on_write_and_keeps_crud :: proc(t: ^testing.T) {
	f := exec_fixture(t)
	r := ins.execute(f.target, {verb = .Create, identity = "weekly", workflow = "report", display_name = "Weekly", definition = f.definition})
	testing.expect_value(t, r.error, ins.Error.None)
	ins.result_release(&r)
	testing.expect_value(t, exec_format(t, f), 2)

	// Reads and refusals keep the older format.
	_, _, rows := exec_history(f)
	testing.expect_value(t, rows, "[]\n")
	_, failure, _ := exec_run(f)
	testing.expect_value(t, failure, "Unselected")
	exec_definition(t, f.definition, EXEC_SECOND)
	_, failure, _ = exec_reload(f)
	testing.expect_value(t, failure, "SelectionMismatch")
	testing.expect_value(t, exec_format(t, f), 2)

	exec_definition(t, f.definition, EXEC_FIRST)
	_, failure, _ = exec_reload(f)
	testing.expect_value(t, failure, "")
	testing.expect_value(t, exec_format(t, f), 3)
	code, _, _ := exec_run(f)
	testing.expect_value(t, code, 0)
	_, _, before := exec_history(f)

	// The other key stays unselected while ordinary CRUD runs on version 3.
	_, failure, _ = exec_command(f, "run", {"--identity", "weekly", "--if-revision", "1"})
	testing.expect_value(t, failure, "Unselected")
	r = ins.execute(f.target, {verb = .Update, identity = "weekly", display_name = "Renamed", expected = 1})
	testing.expect_value(t, r.error, ins.Error.None)
	ins.result_release(&r)
	r = ins.execute(f.target, {verb = .List})
	testing.expect(t, r.error == .None && len(r.items) == 2)
	ins.result_release(&r)
	r = ins.execute(f.target, {verb = .Remove, identity = "weekly", expected = 2})
	testing.expect_value(t, r.error, ins.Error.None)
	ins.result_release(&r)
	testing.expect_value(t, exec_format(t, f), 3)
	_, _, after := exec_history(f)
	testing.expect_value(t, after, before)
}

// One direct store write on the key, as a run in progress would make it.
@(private = "file")
Exec_Write :: struct {
	effect:  x.Effect,
	phase:   x.Phase,
	session: u64,
}

@(private = "file")
exec_visit_write :: proc(ctx: rawptr, p: ^ins.Key_View) -> ins.Change {
	w := (^Exec_Write)(ctx)
	if w.effect == .Reserve { w.session = p.next }
	return {effect = w.effect, record = {session = w.session, revision = 1, selected = p.selection.digests, phase = w.phase}}
}

@(private = "file")
exec_write :: proc(t: ^testing.T, f: Exec_Fixture, w: ^Exec_Write) {
	testing.expect_value(t, ins.execution_transact(f.target, "nightly", true, nil, w, exec_visit_write), ins.Error.None)
}

@(private = "file")
exec_image_path :: proc(f: Exec_Fixture) -> string {
	return fmt.tprintf("%s/instances.img", f.target.root)
}

// The whole store image, owned by the caller. ok is false, with nothing to
// release, when it could not be read.
@(private = "file")
exec_snapshot :: proc(path: string) -> (data: []u8, ok: bool) {
	read, err := os.read_entire_file(path, context.allocator)
	// A failed read leaves nothing allocated.
	if err != nil { return nil, false }
	return read, true
}

// Compare the image on disk with want. A failed read compares nothing.
@(private = "file")
exec_compare :: proc(path: string, want: []u8, comparisons: ^int) -> (same, read: bool) {
	now := exec_snapshot(path) or_return
	defer delete(now)
	comparisons^ += 1
	return slice.equal(now, want), true
}

@(private = "file")
exec_expect_image :: proc(t: ^testing.T, f: Exec_Fixture, want: []u8, equal: bool, loc := #caller_location) {
	comparisons := 0
	same, read := exec_compare(exec_image_path(f), want, &comparisons)
	if !testing.expect(t, read, "the image was not read", loc = loc) { return }
	testing.expect(t, same == equal, "the image comparison differs", loc = loc)
}

// A read that fails reaches no comparison, and one changed byte of an image of
// the same length is seen.
@(private = "file")
exec_comparison_is_real :: proc(t: ^testing.T, f: Exec_Fixture, image: []u8) {
	comparisons := 0
	_, read := exec_compare(fmt.tprintf("%s.absent", exec_image_path(f)), image, &comparisons)
	testing.expect(t, !read)
	testing.expect_value(t, comparisons, 0)
	if !testing.expect(t, len(image) > 0) { return }
	changed, err := slice.clone(image)
	if !testing.expect(t, err == nil) { return }
	defer delete(changed)
	changed[len(changed) - 1] ~= 1
	same, again := exec_compare(exec_image_path(f), changed, &comparisons)
	testing.expect(t, again && !same)
	testing.expect_value(t, comparisons, 1)
}

@(private = "file")
exec_newest_while_active :: proc(ctx: rawptr) {
	p := (^Exec_Probe)(ctx)
	p.calls += 1
	listing_reads, listing_observes = 0, 0
	_, _, p.active = exec_history(p.f, "1")
	p.reads, p.observes = listing_reads, listing_observes
}

@(test)
instance_executions_skip_a_reservation_without_a_journal :: proc(t: ^testing.T) {
	f := exec_fixture(t)
	_, failure, _ := exec_reload(f)
	testing.expect_value(t, failure, "")
	code, _, _ := exec_run(f)
	testing.expect_value(t, code, 0)
	prior := `[{"sessionId":"1","status":"completed","exitCode":0,"reason":null}]` + "\n"
	probe := Exec_Probe{f = f}
	code, _, _ = exec_run(f, "1", {ctx = &probe, journaled = exec_newest_while_active})
	testing.expect_value(t, code, 0)
	testing.expect_value(t, probe.calls, 1)
	testing.expect_value(t, probe.active, `[{"sessionId":"2","status":"running","exitCode":null,"reason":null}]` + "\n")
	// A healthy active row costs one journal read, not an observation and a read.
	testing.expect_value(t, probe.reads, 1)
	testing.expect_value(t, probe.observes, 0)
	prior = `[{"sessionId":"2","status":"completed","exitCode":0,"reason":null}]` + "\n"

	// Reserved, then started, with no journal: the prior run is still shown.
	w := Exec_Write{effect = .Reserve, phase = .Starting}
	exec_write(t, f, &w)
	testing.expect_value(t, w.session, u64(3))
	reserved, took := exec_snapshot(exec_image_path(f))
	if !testing.expect(t, took, "the reserved image was not read") { return }
	defer delete(reserved)
	exec_comparison_is_real(t, f, reserved)
	rows: string
	_, failure, rows = exec_history(f, "1")
	testing.expect(t, failure == "" && rows == prior, rows)
	w.effect, w.phase = .Update, .Running
	exec_write(t, f, &w)
	_, failure, rows = exec_history(f, "1")
	testing.expect(t, failure == "" && rows == prior, rows)
	_, busy, _ := exec_run(f)
	testing.expect_value(t, busy, "Busy")

	// A cancellation was accepted only with a journal: its loss is reported.
	w.phase = .Cancelling
	exec_write(t, f, &w)
	lost, kept := exec_snapshot(exec_image_path(f))
	if !testing.expect(t, kept, "the cancelling image was not read") { return }
	defer delete(lost)
	code, failure, _ = exec_history(f, "1")
	testing.expect_value(t, code, 1)
	testing.expect_value(t, failure, "Corrupt")
	_, busy, _ = exec_run(f)
	testing.expect_value(t, busy, "Busy")
	exec_expect_image(t, f, lost, true)

	// A settled row without its run is a failure.
	w.phase = .Completed
	exec_write(t, f, &w)
	_, failure, _ = exec_history(f, "1")
	testing.expect_value(t, failure, "Corrupt")
	w.phase = .Running
	exec_write(t, f, &w)
	exec_expect_image(t, f, reserved, false)
	started, stored := exec_snapshot(exec_image_path(f))
	if !testing.expect(t, stored, "the started image was not read") { return }
	defer delete(started)

	// The journal of another plan cannot confirm the reservation.
	root := fmt.tprintf("%s/run-3", f.target.root)
	testing.expect(t, posix.mkdir(strings.clone_to_cstring(root, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	second := EXEC_SECOND
	revision, instance, admitted := rh.pinned_digests(transmute([]u8)second, context.temp_allocator)
	testing.expect(t, admitted)
	end := rh.pinned_execute({root = root, run_id = 3, source = transmute([]u8)second, revision = revision, instance = instance}, context.temp_allocator)
	testing.expect_value(t, end, rh.Pinned_End.Failed)
	_, failure, _ = exec_history(f, "1")
	testing.expect_value(t, failure, "Corrupt")
	// Listing wrote, repaired and released nothing.
	exec_expect_image(t, f, started, true)
}

@(private = "file")
Desktop_Probe :: struct {
	f: Exec_Fixture,
	t: ^testing.T,
	home: string,
	prepared, reserved: int,
	deny_prepare, withhold_start: bool,
	pair_ok: bool,
	prepared_record: x.Record,
}

@(private = "file")
desktop_fixture_target :: proc(f: Exec_Fixture) -> il.Target {
	to := il.Target{root = f.target.root}
	to.binding.profile, _ = app.desktop_text(f.target.profile)
	to.binding.identity, _ = app.desktop_text("nightly")
	pin: ins.Root_Pin
	visit :: proc(ctx: rawptr, p: ^ins.Key_View) -> ins.Change {
		target := (^il.Target)(ctx)
		target.binding.revision = p.row.revision
		target.binding.birth = {p.row.binding.revision, p.row.binding.instance}
		target.binding.selected, target.binding.selection_revision = p.selection.present, p.selection.revision
		target.binding.digests = {p.selection.digests.revision, p.selection.digests.instance}
		return {}
	}
	if ins.execution_transact(f.target, "nightly", false, &pin, &to, visit) != .None {return {}}
	to.binding.root = {pin.device, pin.inode}
	return to
}

@(private = "file")
desktop_fixture_preview :: proc(t: ^testing.T, f: Exec_Fixture, mode: app.Desktop_Mode, operands: []string = nil) -> il.Review {
	target := desktop_fixture_target(f)
	slots: [40]string
	digits: [24]u8
	tail := il.command_tail(&target, mode, operands, &slots, &digits)
	review: il.Review
	testing.expect_value(t, il.preview(target, mode, operands, tail, &review), "")
	return review
}

@(private = "file")
desktop_fixture_run :: proc(probe: ^Desktop_Probe, choice: app.Desktop_Choice, operands: []string = nil,
	hooks: Instance_Hooks = {}) -> host.Result {
	target := il.Target{root = probe.f.target.root, binding = choice.instance}
	slots: [40]string
	digits: [24]u8
	tail := il.command_tail(&target, choice.mode, operands, &slots, &digits)
	d := Instance_Desktop_Run{
		choice = choice, home = probe.home, user = probe,
		alive = proc(user: rawptr) -> bool {return true},
		prepare = proc(user: rawptr, record: x.Record) -> bool {
			p := (^Desktop_Probe)(user)
			p.prepared += 1
			p.prepared_record = record
			run := fmt.tprintf("%s/run-%d", p.f.target.root, record.session)
			testing.expect(p.t, !rh.pinned_journaled(run, record.session))
			return !p.deny_prepare
		},
		reserved = proc(user: rawptr, record: x.Record) -> bool {
			p := (^Desktop_Probe)(user)
			p.reserved += 1
			p.pair_ok = record == p.prepared_record
			// Intervening ordinary CLI attempts already see the reservation.
			_, why, _ := exec_run(p.f)
			testing.expect_value(p.t, why, "Busy")
			target_before_start := desktop_fixture_target(p.f)
			args: [40]string
			decimal: [24]u8
			reload_tail := il.command_tail(&target_before_start, .Instance_Reload, {p.f.definition}, &args, &decimal)
			preview: il.Review
			testing.expect_value(p.t, il.preview(target_before_start, .Instance_Reload, {p.f.definition}, reload_tail, &preview), "Busy")
			root := fmt.tprintf("%s/run-%d", p.f.target.root, record.session)
			st: posix.stat_t
			path := strings.clone_to_cstring(root, context.temp_allocator)
			testing.expect(p.t, posix.lstat(path, &st) != .OK && posix.errno() == .ENOENT)
			return !p.withhold_start
		},
	}
	return instance_desktop_execute(probe.f.target, tail, &d, hooks)
}

@(private = "file")
desktop_ref :: proc(f: Exec_Fixture, record: x.Record) -> app.Instance_Run {
	binding := desktop_fixture_target(f).binding
	binding.revision, binding.selection_revision, binding.selected = record.revision, record.revision, true
	binding.digests = {record.selected.revision, record.selected.instance}
	return {binding, record.session}
}

@(test)
instance_desktop_barriers_preserve_the_exact_reservation :: proc(t: ^testing.T) {
	f := exec_fixture(t)
	reload := desktop_fixture_preview(t, f, .Instance_Reload, {f.definition})
	probe := Desktop_Probe{f = f, t = t}
	result := desktop_fixture_run(&probe, reload.choice, {f.definition})
	testing.expect_value(t, result.failure, "")
	testing.expect_value(t, probe.prepared + probe.reserved, 0)

	review := desktop_fixture_preview(t, f, .Instance_Run)
	probe.deny_prepare = true
	result = desktop_fixture_run(&probe, review.choice)
	testing.expect(t, !result.owned && result.failure == "AdmissionInterrupted")
	testing.expect(t, probe.prepared == 1 && probe.reserved == 0)
	probe.deny_prepare, probe.withhold_start = false, true
	result = desktop_fixture_run(&probe, review.choice)
	testing.expect(t, result.owned && result.failure == "Indeterminate" && result.record.session == 1)
	testing.expect(t, probe.prepared == 2 && probe.reserved == 1 && probe.pair_ok)
	ref := desktop_ref(f, result.record)
	_, state := il.observe_session(f.target.root, ref, nil, nil)
	testing.expect_value(t, state, il.Session_State.Pending)
	state = il.recover_session(f.target.root, ref, nil, nil)
	testing.expect_value(t, state, il.Session_State.Indeterminate)
	_, why, _ := exec_run(f)
	testing.expect_value(t, why, "Busy")

	proof := proc(user: rawptr, run: app.Instance_Run) -> bool {
		probe := (^Desktop_Probe)(user)
		return probe.reserved == 1 && run.session == probe.prepared_record.session
	}
	testing.expect_value(t, il.recover_session(f.target.root, ref, proof, &probe), il.Session_State.Settled)
	probe.withhold_start = false
	result = desktop_fixture_run(&probe, review.choice)
	testing.expect(t, !result.owned && result.failure == "Stale")
	next := desktop_fixture_preview(t, f, .Instance_Run)
	result = desktop_fixture_run(&probe, next.choice)
	testing.expect(t, result.owned && result.failure == "" && result.record.phase == .Completed && result.record.session == 2)
	ref = desktop_ref(f, result.record)
	_, state = il.observe_session(f.target.root, ref, nil, nil)
	testing.expect_value(t, state, il.Session_State.Ready)
	alien := ref
	alien.binding.profile, _ = app.desktop_text("other")
	_, state = il.observe_session(f.target.root, alien, nil, nil)
	testing.expect_value(t, state, il.Session_State.Stale)
	alien = ref
	alien.binding.digests.instance[0] ~= 1
	_, state = il.observe_session(f.target.root, alien, nil, nil)
	testing.expect_value(t, state, il.Session_State.Stale)
}

@(test)
instance_desktop_reload_refuses_a_swapped_file :: proc(t: ^testing.T) {
	f := exec_fixture(t)
	probe := Desktop_Probe{f = f, t = t}
	review := desktop_fixture_preview(t, f, .Instance_Reload, {f.definition})
	old := strings.clone_to_cstring(f.definition, context.temp_allocator)
	keep := strings.clone_to_cstring(fmt.tprintf("%s.kept", f.definition), context.temp_allocator)
	if !testing.expect(t, posix.rename(old, keep) == 0) {return}
	exec_definition(t, f.definition, EXEC_FIRST)
	result := desktop_fixture_run(&probe, review.choice, {f.definition})
	testing.expect_value(t, result.failure, "Stale")
	testing.expect(t, !desktop_fixture_target(f).binding.selected)
	_, why, _ := exec_run(f)
	testing.expect_value(t, why, "Unselected")
}

@(private = "file")
Overlap_Probe :: struct {
	f: Exec_Fixture,
	t: ^testing.T,
	first, second, third: x.Record,
}

@(private = "file")
desktop_while_third_runs :: proc(user: rawptr) {
	p := (^Overlap_Probe)(user)
	target := desktop_fixture_target(p.f)
	slots: [40]string
	digits: [24]u8
	tail := il.command_tail(&target, .Instance_Concurrent, nil, &slots, &digits)
	review: il.Review
	testing.expect_value(p.t, il.preview(target, .Instance_Concurrent, nil, tail, &review), "Busy")
}

@(private = "file")
desktop_while_second_runs :: proc(user: rawptr) {
	p := (^Overlap_Probe)(user)
	f, t := p.f, p.t
	probe := Desktop_Probe{f = f, t = t}
	old := desktop_fixture_target(f).binding.digests
	exec_definition(t, f.definition, EXEC_SECOND)
	review := desktop_fixture_preview(t, f, .Instance_Reload, {f.definition})
	testing.expect(t, review.choice.active_count == 2 && review.choice.active_sessions == [3]u64{1, 2, 0})
	reload := desktop_fixture_run(&probe, review.choice, {f.definition})
	testing.expect_value(t, reload.failure, "")
	bound := desktop_fixture_target(f).binding
	testing.expect(t, bound.revision == 1 && bound.digests != old)
	third := desktop_fixture_preview(t, f, .Instance_Concurrent)
	out := desktop_fixture_run(&probe, third.choice, hooks = {ctx = p, journaled = desktop_while_third_runs})
	testing.expect(t, out.owned && out.failure == "" && out.record.session == 3 && out.record.phase == .Failed)
	p.third = out.record
	ref := desktop_ref(f, p.first)
	testing.expect_value(t, il.stop_session(f.target.root, ref), il.Session_State.Requested)
	testing.expect_value(t, il.stop_session(f.target.root, ref), il.Session_State.Requested)
}

@(private = "file")
desktop_while_first_runs :: proc(user: rawptr) {
	p := (^Overlap_Probe)(user)
	probe := Desktop_Probe{f = p.f, t = p.t}
	_, why, _ := exec_run(p.f)
	testing.expect_value(p.t, why, "Busy")
	second := desktop_fixture_preview(p.t, p.f, .Instance_Concurrent)
	p.first = {session = 1, revision = 1,
		selected = {second.choice.instance.digests.revision, second.choice.instance.digests.instance},
		phase = .Running}
	out := desktop_fixture_run(&probe, second.choice, hooks = {ctx = p, journaled = desktop_while_second_runs})
	testing.expect(p.t, out.owned && out.failure == "" && out.record.session == 2 && out.record.phase == .Completed)
	p.second = out.record
}

@(test)
instance_desktop_overlaps_reload_and_stops_an_older_session :: proc(t: ^testing.T) {
	f := exec_fixture(t)
	_, why, _ := exec_reload(f)
	testing.expect_value(t, why, "")
	probe := Desktop_Probe{f = f, t = t}
	overlap := Overlap_Probe{f = f, t = t}
	review := desktop_fixture_preview(t, f, .Instance_Run)
	out := desktop_fixture_run(&probe, review.choice, hooks = {ctx = &overlap, journaled = desktop_while_first_runs})
	testing.expect(t, out.owned && out.failure == "" && out.record.session == 1 && out.record.phase == .Cancelled)
	testing.expect(t, out.record.selected == overlap.second.selected && out.record.selected != overlap.third.selected)
	for record in ([3]x.Record{out.record, overlap.second, overlap.third}) {
		ref := desktop_ref(f, record)
		read, state := il.observe_session(f.target.root, ref, nil, nil)
		testing.expect_value(t, state, il.Session_State.Ready)
		testing.expect_value(t, read, record)
		testing.expect_value(t, il.stop_session(f.target.root, ref), il.Session_State.Settled)
		testing.expect_value(t, il.request_session_stop(f.target.root, ref), il.Session_State.Settled)
		after, state_after := il.observe_session(f.target.root, ref, nil, nil)
		testing.expect_value(t, state_after, il.Session_State.Ready)
		testing.expect_value(t, after, record)
	}
}

@(private = "file")
DESKTOP_AGENT_PLAN :: `{"format":"noko-local-v1","id":"report","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"synthetic"},{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"n"},{"id":"t","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"t"}}]}`

@(private = "file")
desktop_fixture_profiles :: proc(t: ^testing.T, home: string, buf: ^[roots.MAX_PATH]u8) -> (string, bool) {
	if !testing.expect_value(t, roots.admit(home, .Profiles, true), roots.Status.Ready) {return "", false}
	path, located := roots.locate(home, .Profiles, buf[:])
	return path, testing.expect(t, located, "could not locate the admitted profiles root")
}

@(private = "file")
desktop_fixture_init_default :: proc(t: ^testing.T, profiles: string) -> bool {
	// At catalog revision zero the implicit default must already have settings.
	loc, resolved := lc.resolve(profiles, lc.CATALOG_DEFAULT_PROFILE)
	if !testing.expect_value(t, resolved, lc.Reason.None) {return false}
	_, initialized := lc.init(&loc)
	return testing.expect_value(t, initialized, lc.Reason.None)
}

@(test)
instance_desktop_catalog_requires_initialized_default :: proc(t: ^testing.T) {
	f := exec_fixture(t)
	profiles_buf: [roots.MAX_PATH]u8
	profiles, located := desktop_fixture_profiles(t, f.home, &profiles_buf)
	if !located {return}
	create := lc.Catalog_Input{.Create, 0, lc.CATALOG_DEFAULT_PROFILE, f.target.profile}
	catalog: lc.Catalog
	testing.expect_value(t, lc.catalog_change(profiles, create, &catalog), lc.Catalog_Reason.IO)
	if !desktop_fixture_init_default(t, profiles) {return}
	if !testing.expect_value(t, lc.catalog_observe(profiles, &catalog), lc.Catalog_Reason.None) {return}
	testing.expect_value(t, catalog.revision, i64(0))
	testing.expect_value(t, lc.name_string(&catalog.active), lc.CATALOG_DEFAULT_PROFILE)
	testing.expect_value(t, catalog.count, 1)
	if !testing.expect_value(t, lc.catalog_change(profiles, create, &catalog), lc.Catalog_Reason.None) {return}
	testing.expect_value(t, catalog.revision, i64(1))
	testing.expect_value(t, lc.name_string(&catalog.active), lc.CATALOG_DEFAULT_PROFILE)
	member, found := lc.catalog_locator(profiles, f.target.profile)
	if !testing.expect_value(t, found, lc.Catalog_Reason.None) {return}
	settings, inspected := lc.inspect(&member)
	testing.expect_value(t, inspected, lc.Reason.None)
	testing.expect_value(t, settings.revision, u64(1))
}

@(test)
instance_desktop_previews_grants_and_runs_offline_agent :: proc(t: ^testing.T) {
	f := exec_fixture(t, DESKTOP_AGENT_PLAN)
	_, why, _ := exec_reload(f)
	if !testing.expect_value(t, why, "") {return}
	home := f.home
	profiles_buf: [roots.MAX_PATH]u8
	profiles, located := desktop_fixture_profiles(t, home, &profiles_buf)
	if !located || !desktop_fixture_init_default(t, profiles) {return}
	catalog: lc.Catalog
	if !testing.expect_value(t, lc.catalog_change(profiles, {.Create, 0, "default", "local"}, &catalog), lc.Catalog_Reason.None) {return}
	loc, found := lc.catalog_locator(profiles, "local")
	if !testing.expect_value(t, found, lc.Catalog_Reason.None) {return}
	model := fmt.tprintf("offline-%d", posix.getpid())
	model_text, _ := pv.text_make(model)
	id, _ := pv.text_make("offline-agent")
	add := pv.Command{op = .Add, grant = {.Add}, id = id, driver = .Claude_Code, has_custom = true}
	add.custom.count, add.custom.items[0] = 1, model_text
	store, err := new(pv.Snapshot)
	if !testing.expect(t, err == nil) {return}
	defer free(store)
	if !testing.expect_value(t, providers.mutate(&loc, "local", &add, {}, store), pv.Reason.None) {return}

	executable := fmt.tprintf("%s/claude", home)
	// Double the JSON braces for fmt so the child emits literal stream-json.
	program := fmt.tprintf(`#!/bin/sh
IFS= read -r input || exit 1
printf 'invoked\n' >> "$0.calls"
printf '%%s\n' '{{"type":"system","subtype":"init","session_id":"fixture","model":"%s","permissionMode":"bypassPermissions"}}'
printf '%%s\n' '{{"type":"result","subtype":"success","is_error":false,"session_id":"fixture","result":"offline","total_cost_usd":0.5,"stop_reason":"end_turn","usage":{{"input_tokens":3,"output_tokens":2}}}}'
`, model)
	exec_definition(t, executable, program)
	ck := strings.clone_to_cstring(executable, context.temp_allocator)
	if !testing.expect(t, posix.chmod(ck, {.IRUSR, .IWUSR, .IXUSR}) == .OK) {return}
	work, private := fmt.tprintf("%s/work", home), fmt.tprintf("%s/private", home)
	for dir in ([2]string{work, private}) {
		name := strings.clone_to_cstring(dir, context.temp_allocator)
		if !testing.expect(t, posix.mkdir(name, {.IRUSR, .IWUSR, .IXUSR}) == .OK) {return}
	}
	probe := Desktop_Probe{f = f, t = t, home = home}
	grants := [2][]string{
		{"--authorize-launch", "--claude", executable, "--workdir", work, "--home", private, "--model", model},
		{"--authorize-launch", "--workdir", work, "--default-profile", "claude", "--profile", "claude", executable, private, "--grant-model", model},
	}
	for operands, i in grants {
		target := desktop_fixture_target(f)
		target.home = home
		slots: [40]string
		digits: [24]u8
		args := il.command_tail(&target, .Instance_Run, operands, &slots, &digits)
		review: il.Review
		if !testing.expect_value(t, il.preview(target, .Instance_Run, operands, args, &review), "") {return}
		testing.expect(t, review.count == 1 && review.access[0].access.source == .Default &&
			review.access[0].access.level == .Danger_Full_Access && review.profiles == 1)
		testing.expect_value(t, pv.text_of(&review.models[0].model), model)
		testing.expect(t, review.choice.grant != {} && review.choice.next_session == u64(i+1))
		if i == 0 {
			kept := strings.clone_to_cstring(fmt.tprintf("%s.keep", executable), context.temp_allocator)
			if !testing.expect(t, posix.rename(ck, kept) == 0) {return}
			exec_definition(t, executable, program)
			if !testing.expect(t, posix.chmod(ck, {.IRUSR, .IWUSR, .IXUSR}) == .OK) {return}
			stale := desktop_fixture_run(&probe, review.choice, operands)
			testing.expect(t, !stale.owned && stale.failure == "Stale" && probe.prepared == 0)
			if !testing.expect_value(t, il.preview(target, .Instance_Run, operands, args, &review), "") {return}
		}
		out := desktop_fixture_run(&probe, review.choice, operands)
		expected := u64(i + 1)
		if !out.owned || out.record.phase != .Completed || out.record.session != expected {
			grant := "direct" if i == 0 else "profile"
			root := fmt.tprintf("%s/run-%d", f.target.root, expected)
			digests := target.binding.digests
			terminal := rh.pinned_terminal(root, expected, digests.revision, digests.instance)
			testing.expectf(t, false,
				"%s grant expected completed session %d, got owned=%v session=%d phase=%v failure=%q journal=%v cause=%v revision=%d",
				grant, expected, out.owned, out.record.session, out.record.phase, out.failure, terminal.end, terminal.cause, terminal.revision)
		}
		ref := desktop_ref(f, out.record)
		record, state := il.observe_session(f.target.root, ref, nil, nil)
		testing.expect_value(t, state, il.Session_State.Ready)
		testing.expect_value(t, record, out.record)
	}
	calls := fmt.tprintf("%s.calls", executable)
	data, read_err := os.read_entire_file(calls, context.allocator)
	defer delete(data)
	testing.expect(t, read_err == nil)
	testing.expect_value(t, string(data), "invoked\ninvoked\n")
}
