#+test
package runhost

import "core:mem"
import "core:testing"
import fpl "../flowplan"
import fr "../flowrun"
import pr "../pluginrun"
import pxl "../pluginexec/local"
import px "../pluginexec"
import sg "../stepgrant"

@(private = "file")
RESOLVE_PLAN :: `{"format":"noko-plan-2","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"hi"},{"id":"p","kind":"plugin","plugin":{"id":"acme/send"}}],"steps":[{"id":"s","nodeId":"s"},{"id":"p","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"p"}}]}`

// A store whose target changes: every call after the first yields `later`.
@(private = "file")
Fake_Store :: struct {
	calls:        int,
	first, later: u8,
}

// The worker's own resolver and launch, which count what reaches them.
@(private = "file")
Fake_Worker :: struct {
	digest:   u8,
	resolves: int,
	launches: int,
	launched: [32]u8, // the program digest of the last launch
}

@(private = "file")
HEX_A :: "0a00000000000000000000000000000000000000000000000000000000000000"

@(private = "file")
worker_resolve :: proc(ctx: rawptr, env: pxl.Env, want: px.Step_Want, target: ^pxl.Step_Target, a: mem.Allocator) -> px.Step_Refusal {
	worker := (^Fake_Worker)(ctx)
	worker.resolves += 1
	// No arena: destroy_step_target then frees nothing. The texts are static.
	target^ = {allocator = a}
	target.digest[0] = worker.digest
	target.facts = {plugin = "acme/send", action = "run", root = "/nonexistent", executable_digest = HEX_A}
	return .None
}

@(private = "file")
worker_launch :: proc(ctx: rawptr, request: pr.Request, a: mem.Allocator) -> (output: []u8, end: pr.End, status: pr.Status) {
	worker := (^Fake_Worker)(ctx)
	worker.launches += 1
	worker.launched = request.digest
	out, err := make([]u8, 2, a)
	if err != nil {return nil, {}, .Not_Started}
	copy(out, "{}")
	return out, {kind = .Exited}, .Ended
}

@(private = "file")
fake_resolve :: proc(ctx: rawptr, env: pxl.Env, want: px.Step_Want, target: ^pxl.Step_Target, a: mem.Allocator) -> px.Step_Refusal {
	store := (^Fake_Store)(ctx)
	store.calls += 1
	target^ = {allocator = a}
	target.digest[0] = store.first if store.calls == 1 else store.later
	target.facts = {plugin = "acme/send", action = "run", root = "/nonexistent", executable_digest = HEX_A}
	return .None
}

// Where the setup of the fixture is refused.
@(private = "file")
Setup_Fault :: enum u8 {None, Session, Guard_Path}

@(private = "file")
no_guard_path :: proc(ctx: rawptr, buf: ^[1100]u8) -> string {
	return ""
}

@(private = "file")
refuse_memory :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old_memory: rawptr, old_size: int, loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	if mode == .Free || mode == .Free_All {return nil, nil}
	return nil, .Out_Of_Memory
}

// What a resume does: resolve, compare the values with the grant, run the
// preflight, fill the slot of the dispatched step and run its worker. `child` adds the subset
// check of a child session against the root's approved values.
@(private = "file")
resume_keeps_the_approved_target :: proc(t: ^testing.T, later: u8, child: bool, fault := Setup_Fault.None) {
	ad, code := admit_source(transmute([]u8)string(RESOLVE_PLAN), false, context.allocator)
	if !testing.expect_value(t, code, "") {return}
	sessions := context.allocator
	if fault == .Session {sessions = mem.Allocator{refuse_memory, nil}}
	s, session_err := new(Session, sessions)
	if session_err != nil {
		testing.expect_value(t, fault, Setup_Fault.Session)
		admitted_release(&ad)
		return
	}
	defer free(s, sessions)
	store := Fake_Store{first = 0xa, later = later}
	s.a = context.allocator
	s.admitted, ad = ad, {} // the Session is the one owner from here
	defer admitted_release(&s.admitted)
	s.plan = admitted_plan(&s.admitted)
	s.platform = {ctx = &store, resolve_plugin = fake_resolve}
	if fault == .Guard_Path {s.platform.plugin_guard = no_guard_path}
	s.req.plugin_dir = "/nonexistent"
	defer plugin_release(s)
	defer delete(s.targets)
	approved: [32]u8
	approved[0] = 0xa
	value := sg.target_value("acme/send", approved)
	values := [1][32]u8{value}
	tree := Call_Tree{targets = values[:]}
	frame: Call_Frame
	frame.tree = &tree
	if child {s.calls.frame = &frame}

	out: Report
	if !testing.expect(t, plugin_resolve(s, &out)) || !testing.expect(t, step_targets(s, &out)) {return}
	testing.expect(t, len(s.targets) == 1 && s.targets[0] == value)
	if !testing.expect(t, step_preflight(s, &out, true)) {return}
	testing.expect_value(t, store.calls, 1)
	at := -1
	for i in 0 ..< s.plan.n_nodes {
		if s.plugin.targets[i] != nil {at = i}
	}
	if !testing.expect(t, at >= 0) {return}
	testing.expect_value(t, s.plugin.targets[at].digest[0], u8(0xa))
	step := -1
	for i in 0 ..< 2 {
		sv, found := fpl.step(&s.admitted.handle, fpl.Step_Index(i))
		if found && int(sv.node) == at {step = i}
	}
	if !testing.expect(t, step >= 0) {return}
	// Before preparation: a refusal can leave the slot already filled.
	defer if s.steps.plugins[0] != nil {free(s.steps.plugins[0], s.a)}
	prepared := plugin_prepare(s, 0, {step = u32(step)})
	if fault == .Guard_Path {
		testing.expect(t, !prepared && s.steps.plugins[0] != nil)
		return
	}
	if !testing.expect(t, prepared) {return}
	slot := s.steps.plugins[0]
	testing.expect(t, slot.target == s.plugin.targets[at])

	// The production worker: it resolves once more and compares with the
	// approved target before anything is launched.
	worker := Fake_Worker{digest = later}
	slot.seam = {ctx = &worker, resolve = worker_resolve, launch = worker_launch}
	runner, runner_err := new(fr.Runner)
	if !testing.expect(t, runner_err == nil) {return}
	defer free(runner)
	job, job_err := new(fr.Job)
	if !testing.expect(t, job_err == nil) {return}
	defer free(job)
	// lifetime: the worker runs on this thread, so runner and job outlive it.
	job.owner = runner
	job.eff = {kind = .Plugin, input = "{}"}
	plugin_work(slot, job)

	testing.expect_value(t, store.calls, 1)
	testing.expect_value(t, worker.resolves, 1)
	text := string(job.out[:job.n])
	if later == 0xa {
		approved_program: [32]u8
		approved_program[0] = 0x0a
		testing.expect_value(t, worker.launches, 1)
		testing.expect_value(t, worker.launched, approved_program)
		testing.expect_value(t, job.status, fr.Status.Ok)
		testing.expect_value(t, text, "{}")
	} else {
		testing.expect_value(t, worker.launches, 0)
		testing.expect_value(t, job.status, fr.Status.Failed)
		testing.expectf(t, job.command_failed && text == `{"status":"failed","plugin":"acme/send/run","reason":"changed"}`, "%s", text)
	}
}

// Each refusal of the setup ends without a trap and with nothing left allocated.
@(test)
a_refused_plugin_setup_leaves_no_owner :: proc(t: ^testing.T) {
	for fault in ([2]Setup_Fault{.Session, .Guard_Path}) {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		{
			context.allocator = mem.tracking_allocator(&track)
			resume_keeps_the_approved_target(t, 0xa, false, fault)
		}
		testing.expectf(t, len(track.allocation_map) == 0, "%v leaves %d allocations", fault, len(track.allocation_map))
		testing.expectf(t, len(track.bad_free_array) == 0, "%v frees what it does not own", fault)
	}
}

@(test)
a_resume_keeps_the_targets_it_approved :: proc(t: ^testing.T) {
	for later in ([2]u8{0xb, 0xa}) {
		resume_keeps_the_approved_target(t, later, false)
		resume_keeps_the_approved_target(t, later, true)
	}
}

@(test)
plugin_flags_leave_a_grant_for_the_next_parser :: proc(t: ^testing.T) {
	Row :: struct {
		rest, out: []string,
		dir:       string,
		found, ok: bool,
	}
	rows := [?]Row {
		{rest = {}, out = {}, ok = true},
		{rest = {"--authorize-launch"}, out = {"--authorize-launch"}, ok = true},
		{rest = {"--plugins", "/p", "--authorize-launch"}, out = {}, dir = "/p", found = true, ok = true},
		{rest = {"--authorize-launch", "--x", "--plugins", "/p"}, out = {"--x"}, dir = "/p", found = true, ok = true},
		// Another grant keeps the authorization for its own parser.
		{rest = {"--plugins", "/p", "--commands", "/c", "--authorize-launch"}, out = {"--commands", "/c", "--authorize-launch"}, dir = "/p", found = true, ok = true},
		{rest = {"--claude", "/c", "--plugins", "/p", "--authorize-launch"}, out = {"--claude", "/c", "--authorize-launch"}, dir = "/p", found = true, ok = true},
		{rest = {"--plugins", "/p"}},
		{rest = {"--plugins", "/p", "--authorize-launch", "--authorize-launch"}},
		{rest = {"--authorize-launch", "--plugins"}},
		{rest = {"--plugins", "relative", "--authorize-launch"}},
		{rest = {"--plugins", "/p", "--plugins", "/q", "--authorize-launch"}},
	}
	for row, i in rows {
		buf: [32]string
		out, dir, found, ok := strip_plugins(row.rest, &buf)
		testing.expectf(t, ok == row.ok, "row %d ok", i)
		if !row.ok {continue}
		testing.expectf(t, found == row.found && dir == row.dir && len(out) == len(row.out), "row %d: %v %q %v", i, found, dir, out)
		if len(out) != len(row.out) {continue}
		for token, j in out {testing.expectf(t, token == row.out[j], "row %d token %d", i, j)}
	}
}

@(test)
the_plugin_fingerprint_covers_base_directory_and_targets :: proc(t: ^testing.T) {
	targets: [2][32]u8
	for &b in targets[0] {b = 0x11}
	for &b in targets[1] {b = 0x22}
	// Computed outside this code from section 4.1 of noko-step-union.md.
	want := [32]u8 {
		0xed, 0xb3, 0x34, 0x8a, 0x1a, 0x8b, 0x2b, 0xd4, 0x1e, 0x10, 0x88, 0x1b, 0x98, 0xe6, 0x04, 0xf5,
		0x93, 0x0b, 0xff, 0x38, 0xee, 0x02, 0xaf, 0x94, 0xa0, 0xb0, 0xe7, 0xf5, 0x04, 0xeb, 0xef, 0xe8,
	}
	req := Request{plugins = true, plugin_dir = "/p"}
	testing.expect_value(t, seal_of_request(req, "", targets[:]), want)

	// The other grants of the run are part of the same value.
	with_agent := req
	with_agent.has_grant, with_agent.grant = true, {model = "m"}
	testing.expect(t, seal_of_request(with_agent, "", targets[:]) != want)
	moved := req
	moved.plugin_dir = "/q"
	testing.expect(t, seal_of_request(moved, "", targets[:]) != want)
	testing.expect(t, seal_of_request(req, "", targets[:1]) != want)
	other := targets
	other[1][0] ~= 1
	testing.expect(t, seal_of_request(req, "", other[:]) != want)
	// An unsorted list is not canonical, so it seals to nothing.
	swapped := [2][32]u8{targets[1], targets[0]}
	scratch: Grant_Scratch
	grant := request_grant(&req, {.Plugin}, "", swapped[:], &scratch)
	_, sealed := sg.seal(&grant)
	testing.expect(t, !sealed)
}

@(test)
plugin_requests_refuse_other_run_modes :: proc(t: ^testing.T) {
	good := Request{op = .Run, plugins = true, plugin_dir = "/p"}
	testing.expect(t, plugin_request_ok(good))
	resume := good
	resume.op = .Resume
	testing.expect(t, plugin_request_ok(resume))
	both := good
	both.commands, both.command_dir = true, "/c"
	testing.expect(t, plugin_request_ok(both))
	testing.expect(t, plugin_request_ok({}))
	testing.expect(t, !plugin_request_ok({plugin_dir = "/p"}))

	bad: [14]Request
	for &r in bad {r = good}
	bad[0].op = .Status
	bad[1].pause_uncertain = true
	bad[2].profile_mode = true
	bad[3].progress.enabled = true
	bad[4].has_snapshot = true
	bad[5].inputs.n_pairs = 1
	bad[6].inputs.n_dependencies = 1
	bad[7].durable_window = true
	bad[8].prompt.has_limit = true
	bad[9].allow_model = "m"
	bad[10].plugin_dir = ""
	bad[11].plugin_dir = "relative"
	bad[12].op = .Cancel
	bad[13].op = .Model_Set
	for r, i in bad {testing.expectf(t, !plugin_request_ok(r), "row %d accepted", i)}
}

@(test)
the_longest_plugin_failure_fits :: proc(t: ^testing.T) {
	plugin := "p23456789012345678901234567890123456789012345678901234567890123"
	action := "a23456789012345678901234567890123456789012345678901234567890123"
	testing.expect(t, len(plugin) == 63 && len(action) == 63)
	row: [COMMAND_METADATA_BYTES]u8
	n := plugin_failure_text(row[:], plugin, action, .Exit, 255)
	testing.expect_value(t, n, 189)
	testing.expect_value(t, string(row[:n]),
		`{"status":"failed","plugin":"p23456789012345678901234567890123456789012345678901234567890123/a23456789012345678901234567890123456789012345678901234567890123","reason":"exit","exitCode":255}`)

	for reason in Plugin_Reason {
		n = plugin_failure_text(row[:], plugin, action, reason, 15)
		testing.expectf(t, n > 0, "%v does not fit", reason)
	}
	n = plugin_failure_text(row[:], "mail", "send", .Signal, 9)
	testing.expect_value(t, string(row[:n]), `{"status":"failed","plugin":"mail/send","reason":"signal","signal":9}`)
	n = plugin_failure_text(row[:], "mail", "send", .Changed, 9)
	testing.expect_value(t, string(row[:n]), `{"status":"failed","plugin":"mail/send","reason":"changed"}`)
	testing.expect_value(t, plugin_failure_text(row[:10], "mail", "send", .Exit, 1), 0)
}

@(test)
a_plugin_start_needs_its_grant :: proc(t: ^testing.T) {
	s := new(Session)
	defer free(s)
	testing.expect(t, !step_authority(s, .Plugin, 0, true))
	// The command grant is not a plugin grant.
	s.authority = {.Command}
	testing.expect(t, !step_authority(s, .Plugin, 0, true))
	s.authority = {.Plugin}
	testing.expect(t, step_authority(s, .Plugin, 0, false))
	testing.expect(t, !step_authority(s, .Command, 0, true))
}
