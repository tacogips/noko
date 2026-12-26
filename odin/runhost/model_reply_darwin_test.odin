#+build darwin
#+test
package runhost

import "base:runtime"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import fr "../flowrun"
import ms "../modelswitch"
import rs "../runstate"
import st "../runstore"

// The reply of a model set exists before the history changes.

// Counts the reply buffers and refuses them on demand. Every other allocation
// passes through.
@(private = "file")
Reply_Alloc :: struct {
	refuse:        bool,
	refused, held: int,
}

@(private = "file")
reply_alloc :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old_memory: rawptr, old_size: int, loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	state := (^Reply_Alloc)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		if size == MODEL_REPLY_BYTES {
			if state.refuse {
				state.refused += 1
				return nil, .Out_Of_Memory
			}
			state.held += 1
		}
	case .Free:
		if old_size == MODEL_REPLY_BYTES {state.held -= 1}
	}
	return runtime.heap_allocator_proc(nil, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
refused_publish :: proc(dir: i32, device: u64, data: []u8) -> st.Reason {return .IO}

@(private = "file")
count_snapshot :: proc(ctx: rawptr, snap: ^Model_Snapshot) -> bool {
	(^int)(ctx)^ += 1
	return true
}

@(private = "file")
read_history :: proc(t: ^testing.T, path: string) -> string {
	data, err := os.read_entire_file(path, context.temp_allocator)
	testing.expectf(t, err == nil, "read %s", path)
	return string(data)
}

// A sealed run with two allowed models whose first receipt could not be
// written: the journal holds revision one, nothing launched, not terminal.
@(test)
a_model_set_changes_nothing_without_its_reply :: proc(t: ^testing.T) {
	tmpl, btmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-model-reply-XXXXXX")
	bin := fixture_store(t, &btmpl, "/rh-model-reply-bin-XXXXXX")
	exe := strings.concatenate({bin, "/claude"}, context.temp_allocator)
	script := "#!/bin/sh\nexit 0\n"
	if !testing.expect(t, os.write_entire_file(exe, transmute([]u8)script) == nil) {return}
	cexe := strings.clone_to_cstring(exe, context.temp_allocator)
	if !testing.expect_value(t, posix.chmod(cexe, {.IRUSR, .IWUSR, .IXUSR}), posix.result.OK) {return}

	c := Receipt_Failure_Ctx{root = root}
	platform := Platform{
		ctx = &c, write = bar_write, snapshot = rec_agent_snapshot, arm = fake_arm, disarm = fake_disarm,
		signalled = fake_signalled, wait_ms = fake_wait, now_ms = fake_now, boot_uuid = fake_boot,
		barrier = receipt_failure_barrier,
	}
	run, kind := parse_request("run", {
		"--store", root, "--run-id", "77", "--authorize-launch", "--claude", exe, "--workdir", bin,
		"--home", bin, "--model", "m-1", "--allow-model", "m-2", "wf.json",
	})
	if !testing.expect_value(t, kind, Parse_Kind.Ok) {return}
	ran: Report
	_ = execute(run, platform, context.allocator, &ran)
	if !testing.expectf(t, c.obstructed && report_code(&ran) == "io_acknowledge", "setup %s", report_code(&ran)) {return}
	history := strings.concatenate({root, "/h-000000000000004d/models.hist"}, context.temp_allocator)
	empty := read_history(t, history)

	set, skind := parse_model_request("set", {"--store", root, "--run-id", "77", "--if-revision", "0", "--step", "ask", "--model", "m-2"})
	if !testing.expect_value(t, skind, Parse_Kind.Ok) {return}
	state := Reply_Alloc{refuse = true}
	a := mem.Allocator{procedure = reply_alloc, data = &state}
	out: Report
	model_operation(set, a, &out)
	testing.expect_value(t, report_code(&out), "out_of_memory")
	testing.expect(t, out.kind == .Error && out.model_json == nil && state.refused == 1)
	testing.expect(t, read_history(t, history) == empty, "a refused reply published the history")

	// The healthy retry appends and the identical retry changes nothing more.
	state = {}
	out = {}
	model_operation(set, a, &out)
	if !testing.expectf(t, out.kind == .Model_Report && state.held == 1, "set %s", report_code(&out)) {return}
	delete(out.model_json, a)
	appended := read_history(t, history)
	testing.expect(t, appended != empty)
	out = {}
	model_operation(set, a, &out, publish = refused_publish) // a duplicate publishes nothing
	if !testing.expectf(t, out.kind == .Model_Report, "identical %s", report_code(&out)) {return}
	delete(out.model_json, a)
	testing.expect(t, read_history(t, history) == appended && state.held == 0)

	// The inspect sink needs no reply.
	inspect, ikind := parse_model_request("inspect", {"--store", root, "--run-id", "77"})
	if !testing.expect_value(t, ikind, Parse_Kind.Ok) {return}
	state = {refuse = true}
	seen: int
	out = {}
	model_operation(inspect, a, &out, count_snapshot, &seen)
	testing.expect(t, out.kind == .Model_Report && seen == 1 && state.refused == 0)

	// A failed publication releases the reply and reports no success.
	back, bkind := parse_model_request("set", {"--store", root, "--run-id", "77", "--if-revision", "1", "--step", "ask", "--model", "m-1"})
	if !testing.expect_value(t, bkind, Parse_Kind.Ok) {return}
	state = {}
	out = {}
	model_operation(back, a, &out, publish = refused_publish)
	testing.expect_value(t, report_code(&out), "unknown_model_request")
	testing.expect(t, out.kind == .Error && out.model_json == nil && state.held == 0)
	testing.expect(t, read_history(t, history) == appended)
}

// The same order for a profile history, at the reply itself.
@(test)
a_profile_set_changes_nothing_without_its_reply :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-profile-reply-XXXXXX")
	root_fd, device, _, walked := walk_root(root)
	if !testing.expect_value(t, walked, st_none()) {return}
	defer close_fd(root_fd)
	host, made := make_host_dir(root_fd, "h-0000000000000009")
	if !testing.expect_value(t, made, st_none()) {return}
	defer close_fd(host)

	plan, code := fr.plan_compile(transmute([]u8)string(REC_AGENT_PLAN), context.allocator)
	if !testing.expect(t, code == .None && plan != nil) {return}
	defer fr.plan_release(&plan)
	ctx, err := new(Model_Ctx)
	if !testing.expect(t, err == nil) {return}
	defer free(ctx)
	manifest, _ := all_manifest(.Claude)
	ctx.profile, ctx.pmanifest = true, manifest
	ok: bool
	ctx.hist, ok = ms.profile_history(manifest.catalog)
	target, found := ms.catalog_target(manifest.catalog, .Codex)
	if !testing.expect(t, ok && found) {return}
	identity := rs.Identity{run_id = 9, definition = {0 = 1}, policy = {0 = 2}}
	first: [HISTORY_MAX]u8
	first_n := profile_history_encode(identity, manifest.catalog, ctx.hist, first[:])
	if !testing.expect(t, first_n > 0) {return}
	if !testing.expect_value(t, write_immutable(host, MODEL_HISTORY_NAME, first[:first_n], device), st_none()) {return}

	pm := agent_mask(plan)
	digest: st.Digest
	next, res := ms.propose_profile(ctx.hist, manifest.catalog, 0, pm, target, 1, digest, pm, false)
	if !testing.expect_value(t, res.outcome, ms.Outcome.Appended) {return}
	enc: [HISTORY_MAX]u8
	en := profile_history_encode(identity, manifest.catalog, next, enc[:])
	if !testing.expect(t, en > 0) {return}
	ctx.has_result, ctx.result = true, res
	before := ctx.hist
	path := strings.concatenate({root, "/h-0000000000000009/models.hist"}, context.temp_allocator)
	change := Model_Change{host = host, device = device, next = next, encoded = enc[:en], publish = publish_history}

	state := Reply_Alloc{refuse = true}
	a := mem.Allocator{procedure = reply_alloc, data = &state}
	out: Report
	model_answer(ctx, plan, pm, identity.run_id, 1, digest, false, change, a, &out)
	testing.expect_value(t, report_code(&out), "out_of_memory")
	testing.expect(t, out.model_json == nil && state.refused == 1 && ctx.hist == before)
	testing.expect(t, read_history(t, path) == string(first[:first_n]))

	state = {}
	failed := change
	failed.publish = refused_publish
	out = {}
	model_answer(ctx, plan, pm, identity.run_id, 1, digest, false, failed, a, &out)
	testing.expect_value(t, report_code(&out), "unknown_model_request")
	testing.expect(t, out.model_json == nil && state.held == 0)
	testing.expect(t, read_history(t, path) == string(first[:first_n]))

	ctx.hist = before
	out = {}
	model_answer(ctx, plan, pm, identity.run_id, 1, digest, false, change, a, &out)
	if !testing.expectf(t, out.kind == .Model_Report && state.held == 1, "set %s", report_code(&out)) {return}
	delete(out.model_json, a)
	testing.expect(t, read_history(t, path) == string(enc[:en]) && state.held == 0)
}
