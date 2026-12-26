#+test
#+build darwin
package main

// The local instance commands over a real private store, the real engine and
// its journals. Run with ODIN_TEST_THREADS=1 and a private TMPDIR.

import ins "../../instances"
import x "../../instanceexecution"
import rh "../../runhost"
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
exec_fixture :: proc(t: ^testing.T) -> Exec_Fixture {
	base := posix.getenv("TMPDIR")
	if base == nil { testing.fail_now(t, "TMPDIR is required") }
	resolved: [1024]u8
	if posix.realpath(base, raw_data(resolved[:])) == nil { testing.fail_now(t, "TMPDIR is unresolved") }
	buf: [1100]u8
	n := copy(buf[:len(buf) - 1], fmt.tprintf("%s/execution.XXXXXX", string(cstring(raw_data(resolved[:])))))
	if posix.mkdtemp(raw_data(buf[:])) == nil { testing.fail_now(t, "cannot create the private directory") }
	dir := strings.clone(string(buf[:n]), context.temp_allocator)
	f := Exec_Fixture{{fmt.tprintf("%s/store", dir), "local", .User}, fmt.tprintf("%s/plan.json", dir)}
	root := strings.clone_to_cstring(f.target.root, context.temp_allocator)
	testing.expect(t, posix.mkdir(root, {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	exec_definition(t, f.definition, EXEC_FIRST)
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
