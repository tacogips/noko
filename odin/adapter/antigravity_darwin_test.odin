#+test
#+build darwin
package adapter

// The Antigravity ACP path through the public Darwin entry and the real Miko
// ACP driver. scripts/check-noko.sh builds two offline peers named `agy` and
// passes the directory that holds them as NOKO_ACP_ROOT:
//   miko/agy   Miko's own ACP fixture (grants agy-granted and agy-other)
//   local/agy  odin/adapter/tests/agy (the Neon grant, interruptions, stops)
// Each scenario gets its own working directory under cases/. The shared private
// scratch root is scratch/. No live agent, credential or network is involved,
// and without the define these tests fail rather than skip.

import ctypes "core:c"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import acp "../../vendor/miko/acp"
import agent "../../vendor/miko/agent"

ACP_ROOT :: #config(NOKO_ACP_ROOT, "")
NEON :: "gemini-4-neon"

foreign import acp_libc "system:c"
@(default_calling_convention = "c")
foreign acp_libc {
	@(link_name = "setenv")
	acp_setenv :: proc(name, value: cstring, overwrite: ctypes.int) -> ctypes.int ---
}

acp_counter := 0
// The check runs this binary more than once against one root; a per-process
// token keeps every case directory (and its order/observed files) fresh.
acp_run_token := 0

Acp_Case :: struct {
	launch:  Launch,
	work:    string,
	scratch: string,
}

// kind is "miko" or "local". The mode file selects the peer scenario.
acp_case :: proc(kind, mode, model: string) -> Acp_Case {
	acp_counter += 1
	if acp_run_token == 0 {
		acp_run_token = int(time.now()._nsec & 0x7fffffffffff) | 1
	}
	work := fmt.tprintf("%s/cases/%d-%d", ACP_ROOT, acp_run_token, acp_counter)
	_ = os.make_directory(work)
	spec := mode if kind == "miko" else fmt.tprintf("%s %s", mode, model)
	_ = os.write_entire_file(fmt.tprintf("%s/agy.mode", work), spec)
	// The fixture appends; a reused root must not leak a previous run into this case.
	_ = os.write_entire_file(fmt.tprintf("%s/agy.order", work), "")
	_ = os.write_entire_file(fmt.tprintf("%s/agy.observed", work), "")
	scratch := fmt.tprintf("%s/scratch", ACP_ROOT)
	return Acp_Case {
		launch = Launch{executable = fmt.tprintf("%s/%s/agy", ACP_ROOT, kind), working_dir = work, scratch_root = scratch},
		work = work,
		scratch = scratch,
	}
}

acp_marker :: proc(work, name: string) -> bool {
	return os.exists(fmt.tprintf("%s/%s", work, name))
}

acp_file :: proc(work, name: string) -> string {
	data, err := os.read_entire_file(fmt.tprintf("%s/%s", work, name), context.temp_allocator)
	if err != nil {
		return ""
	}
	return string(data)
}

acp_value :: proc(text, key: string) -> string {
	rest := text
	for len(rest) > 0 {
		nl := strings.index_byte(rest, '\n')
		row := rest if nl < 0 else rest[:nl]
		rest = "" if nl < 0 else rest[nl + 1:]
		if len(row) > len(key) && strings.has_prefix(row, key) && row[len(key)] == '=' {
			return row[len(key) + 1:]
		}
	}
	return ""
}

Acp_Sink :: struct {
	events, deltas, snapshots: int,
	refuse_after:              int,
	cancel_after:              int,
	cancel_flag:               bool,
	leaked:                    bool,
	private_prefix:            string,
}

acp_emit :: proc(ctx: rawptr, event: agent.Event) -> bool {
	s := (^Acp_Sink)(ctx)
	s.events += 1
	if s.private_prefix != "" && strings.contains(event.text, s.private_prefix) {
		s.leaked = true
	}
	#partial switch event.kind {
	case .TextDelta:
		s.deltas += 1
	case .ResponseSnapshot:
		s.snapshots += 1
	}
	if s.cancel_after > 0 && s.events >= s.cancel_after {
		s.cancel_flag = true
	}
	return !(s.refuse_after > 0 && s.events >= s.refuse_after)
}

acp_cancel :: proc(ctx: rawptr) -> bool {
	return (^Acp_Sink)(ctx).cancel_flag
}

acp_step :: proc(model, prompt: string) -> Step {
	return Step{identity = test_identity(), route = .Antigravity, permission = .Deny_All, model = model, prompt = prompt}
}

acp_run :: proc(c: Acp_Case, grant, prompt: string, sink: ^Acp_Sink, limits := Limits{}) -> (out: Step_Outcome, auth: Authorization) {
	auth = authorize_antigravity(test_identity(), grant)
	out = run_antigravity_step(
		acp_step(grant, prompt), &auth, c.launch, limits,
		agent.Event_Sink{ctx = sink, emit = acp_emit}, agent.Cancel{ctx = sink, requested = acp_cancel},
		context.allocator, // the tracked caller allocator; freed only through free_step_outcome
	)
	return
}

acp_expect_refused :: proc(t: ^testing.T, out: Step_Outcome, auth: Authorization, what: string) {
	testing.expectf(t, out.reason != .None, "%s: must not succeed", what)
	testing.expectf(t, out.result_text == "", "%s: no result", what)
	testing.expectf(t, !out.retry_safe, "%s: ACP never advertises retry", what)
	testing.expectf(t, out.evidence != ALL_EVIDENCE, "%s: incomplete evidence", what)
	testing.expectf(t, auth.state == .Spent, "%s: authorization spent", what)
}

// --- success through Miko --------------------------------------------------------

@(test)
test_acp_neon_grant_completes_on_both_wire_versions :: proc(t: ^testing.T) {
	if !testing.expect(t, ACP_ROOT != "", "NOKO_ACP_ROOT must be set by scripts/check-noko.sh") {
		return
	}
	acp_setenv("NOKO_ACP_CANARY", "ambient", 1) // the child must never see it
	for mode in ([?]string{"ok", "ok-v1"}) {
		c := acp_case("local", mode, NEON)
		s := Acp_Sink{private_prefix = fmt.tprintf("%s/acp-", c.scratch)}
		out, auth := acp_run(c, NEON, "neon-hello", &s)
		defer free_step_outcome(&out, context.allocator)
		testing.expect_value(t, out.reason, Reason.None)
		testing.expect_value(t, out.evidence, ALL_EVIDENCE)
		testing.expect_value(t, out.result_text, "Hello")
		testing.expect_value(t, out.stop, Stop_Class.Completed)
		testing.expect_value(t, out.counts.opens, u32(1))
		testing.expect_value(t, out.counts.prompts, u32(1))
		testing.expect_value(t, out.counts.closes, u32(1))
		testing.expect_value(t, out.cleanup, Cleanup_State.Succeeded)
		testing.expect(t, !out.unknown_outcome && !out.retry_safe && !out.cleanup_failed, "flags")
		testing.expect_value(t, auth.state, Auth_State.Spent)
		testing.expect(t, .Input in out.usage.present && .Output in out.usage.present, "usage present")
		testing.expect_value(t, out.usage.input_tokens, u64(7))
		testing.expect_value(t, out.usage.output_tokens, u64(3))
		testing.expect_value(t, out.usage.context_used, u64(42))
		testing.expect_value(t, out.usage.context_window, u64(100))
		testing.expect(t, !s.leaked, "no private path in any event")

		// One launch, in the given directory, with an isolated environment under
		// the host's scratch root and not the ambient TMPDIR.
		seen := acp_file(c.work, "agy.observed")
		testing.expect_value(t, acp_value(seen, "argc"), "1")
		testing.expect(t, strings.has_suffix(acp_value(seen, "cwd"), fmt.tprintf("/cases/%d-%d", acp_run_token, acp_counter)), "cwd")
		prefix := fmt.tprintf("%s/acp-", c.scratch)
		for key in ([?]string{"home", "tmp", "tmpdir"}) {
			testing.expectf(t, strings.has_prefix(acp_value(seen, key), prefix), "%s is under the host scratch root", key)
		}
		testing.expect(t, !os.exists(acp_value(seen, "home")), "private directory removed after the turn")
		// Exact selection precedes the prompt.
		testing.expect_value(t, acp_file(c.work, "agy.order"), "set_model\nprompt\n")
	}
}

@(test)
test_acp_snapshot_replaces_text_and_keeps_usage :: proc(t: ^testing.T) {
	if !testing.expect(t, ACP_ROOT != "", "NOKO_ACP_ROOT must be set by scripts/check-noko.sh") {
		return
	}
	c := acp_case("local", "snapshot", NEON)
	s := Acp_Sink{}
	out, _ := acp_run(c, NEON, "neon-hello", &s)
	defer free_step_outcome(&out, context.allocator)
	testing.expect_value(t, out.reason, Reason.None)
	testing.expect_value(t, out.result_text, "new")
	testing.expect(t, s.snapshots >= 1, "a replacement snapshot was delivered")
	testing.expect_value(t, out.usage.input_tokens, u64(7))
}

@(test)
test_acp_miko_fixture_grants_and_stale_updates :: proc(t: ^testing.T) {
	if !testing.expect(t, ACP_ROOT != "", "NOKO_ACP_ROOT must be set by scripts/check-noko.sh") {
		return
	}
	// ok-b selects the model the peer already reports as current: it still needs an
	// acknowledged set_model. stale-updates carries old-session text that must not count.
	for entry in ([?]struct{ mode, grant: string }{{"ok", "agy-granted"}, {"ok-b", "agy-other"}, {"stale-updates", "agy-granted"}}) {
		c := acp_case("miko", entry.mode, "")
		s := Acp_Sink{}
		out, auth := acp_run(c, entry.grant, "agy-hello", &s)
		defer free_step_outcome(&out, context.allocator)
		testing.expectf(t, out.reason == .None, "%s: %v", entry.mode, out.reason)
		testing.expect_value(t, out.result_text, "Hello")
		testing.expect_value(t, auth.state, Auth_State.Spent)
		testing.expect(t, acp_marker(c.work, "agy.set-model-seen") && acp_marker(c.work, "agy.prompted"), "selected then prompted")
		testing.expect(t, !acp_marker(c.work, "agy.prompt-seen"), "no prompt before acknowledgement")
	}
}

// --- refusal before exposure ---------------------------------------------------------

@(test)
test_acp_selection_failures_end_before_the_prompt :: proc(t: ^testing.T) {
	if !testing.expect(t, ACP_ROOT != "", "NOKO_ACP_ROOT must be set by scripts/check-noko.sh") {
		return
	}
	modes := [?]string {
		"no-models", "empty-models", "current-only", "not-listed", "malformed-list", "duplicate-listing",
		"reject", "echo-model", "echo-session", "wrong-ack-id", "malformed-ack", "duplicate-ack",
		"early-reply", "eof",
	}
	for mode in modes {
		c := acp_case("miko", mode, "")
		s := Acp_Sink{}
		out, auth := acp_run(c, "agy-granted", "agy-hello", &s)
		defer free_step_outcome(&out, context.allocator)
		acp_expect_refused(t, out, auth, mode)
		testing.expectf(t, out.turn_ran, "%s: negotiation counts as the prompt callback", mode)
		testing.expectf(t, !out.unknown_outcome, "%s: refusal before exposure is known", mode)
		testing.expectf(t, !acp_marker(c.work, "agy.prompted") && !acp_marker(c.work, "agy.prompt-seen"), "%s: zero prompts", mode)
		testing.expectf(t, out.counts.closes == 1, "%s: joined and closed once", mode)
	}
}

// --- interruption after exposure --------------------------------------------------------

@(test)
test_acp_interruptions_after_the_prompt_are_uncertain :: proc(t: ^testing.T) {
	if !testing.expect(t, ACP_ROOT != "", "NOKO_ACP_ROOT must be set by scripts/check-noko.sh") {
		return
	}
	Scenario :: struct {
		mode:   string,
		sink:   Acp_Sink,
		limits: Limits,
		want:   Reason,
	}
	scenarios := [?]Scenario {
		{mode = "eof", want = .Protocol_Failed},
		{mode = "hold", sink = Acp_Sink{refuse_after = 1}, want = .Sink_Closed},
		{mode = "hold", sink = Acp_Sink{cancel_after = 1}, want = .Cancelled},
		{mode = "stall", limits = Limits{deadline_ms = 400}, want = .Timed_Out},
	}
	for sc in scenarios {
		c := acp_case("local", sc.mode, NEON)
		s := sc.sink
		started := time.tick_now()
		out, auth := acp_run(c, NEON, "neon-hello", &s, sc.limits)
		defer free_step_outcome(&out, context.allocator)
		elapsed := time.duration_milliseconds(time.tick_since(started))
		testing.expectf(t, elapsed < 6000, "%s: bounded exit (%v ms)", sc.mode, elapsed)
		acp_expect_refused(t, out, auth, sc.mode)
		testing.expect_value(t, out.reason, sc.want)
		testing.expectf(t, out.unknown_outcome, "%s: exposure without terminal evidence is uncertain", sc.mode)
		testing.expectf(t, !out.turn_completed, "%s: turn not completed", sc.mode)
		testing.expect_value(t, out.counts.closes, u32(1))
		testing.expect_value(t, out.counts.prompts, u32(1))
		testing.expect(t, acp_marker(c.work, "agy.launched"), "one launch")
	}
}

@(test)
test_acp_permission_denial_limits_and_invalid_stops :: proc(t: ^testing.T) {
	if !testing.expect(t, ACP_ROOT != "", "NOKO_ACP_ROOT must be set by scripts/check-noko.sh") {
		return
	}
	Scenario :: struct {
		mode:   string,
		limits: Limits,
		want:   Reason,
	}
	scenarios := [?]Scenario {
		{mode = "permission", want = .Permission_Denied},
		{mode = "long", limits = Limits{max_result_bytes = 8, max_stream_bytes = 16}, want = .Output_Exceeded},
		{mode = "empty", want = .Empty_Response},
		{mode = "stop:max_tokens", want = .Truncated},
		{mode = "stop:refusal", want = .Refused},
		{mode = "stop:max_turn_requests", want = .Unverified},
		{mode = "stop:tool_use", want = .Protocol_Failed},
		{mode = "stop:bogus", want = .Protocol_Failed},
	}
	for sc in scenarios {
		c := acp_case("local", sc.mode, NEON)
		s := Acp_Sink{}
		out, auth := acp_run(c, NEON, "neon-hello", &s, sc.limits)
		defer free_step_outcome(&out, context.allocator)
		acp_expect_refused(t, out, auth, sc.mode)
		testing.expect_value(t, out.reason, sc.want)
		testing.expectf(t, out.counts.closes == 1, "%s: closed once", sc.mode)
	}
}

@(test)
test_acp_split_private_path_is_redacted :: proc(t: ^testing.T) {
	if !testing.expect(t, ACP_ROOT != "", "NOKO_ACP_ROOT must be set by scripts/check-noko.sh") {
		return
	}
	c := acp_case("local", "redact", NEON)
	s := Acp_Sink{private_prefix = fmt.tprintf("%s/acp-", c.scratch)}
	out, _ := acp_run(c, NEON, "neon-hello", &s)
	defer free_step_outcome(&out, context.allocator)
	testing.expect(t, !s.leaked, "no event carries the private path, even split across events")
	testing.expect(t, !strings.contains(out.result_text, s.private_prefix), "the result carries no private path")
}

// --- caller allocator ownership ---------------------------------------------------------
//
// Every case runs against a private tracking allocator over the real heap, with no arena
// and no context override in the adapter. After the explicit free_step_outcome there must
// be no live allocation and no invalid free, and the case counter proves none was skipped.

acp_tracked_case :: proc(t: ^testing.T, mode: string, limits: Limits, want: Reason, text: string, uncertain: bool) -> bool {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	a := mem.tracking_allocator(&track)

	c := acp_case("local", mode, NEON)
	s := Acp_Sink{}
	auth := authorize_antigravity(test_identity(), NEON)
	out := run_antigravity_step(
		acp_step(NEON, "neon-hello"), &auth, c.launch, limits,
		agent.Event_Sink{ctx = &s, emit = acp_emit}, agent.Cancel{ctx = &s, requested = acp_cancel}, a,
	)
	testing.expectf(t, out.reason == want, "%s: reason %v, want %v", mode, out.reason, want)
	testing.expectf(t, out.result_text == text, "%s: result %q, want %q", mode, out.result_text, text)
	testing.expectf(t, out.unknown_outcome == uncertain, "%s: unknown_outcome %v", mode, out.unknown_outcome)
	testing.expectf(t, out.counts.closes == 1, "%s: closed once", mode)
	testing.expectf(t, auth.state == .Spent, "%s: authorization spent", mode)
	if text != "" {
		testing.expectf(t, track.total_allocation_count > 0, "%s: result bytes came from the caller allocator", mode)
	}
	free_step_outcome(&out, a)
	live := len(track.allocation_map)
	bad := len(track.bad_free_array)
	testing.expectf(t, live == 0, "%s: %d live allocations after free_step_outcome", mode, live)
	testing.expectf(t, bad == 0, "%s: %d invalid frees", mode, bad)
	return live == 0 && bad == 0
}

@(test)
test_acp_output_allocations_return_to_the_caller_allocator :: proc(t: ^testing.T) {
	if !testing.expect(t, ACP_ROOT != "", "NOKO_ACP_ROOT must be set by scripts/check-noko.sh") {
		return
	}
	Scenario :: struct {
		mode:      string,
		limits:    Limits,
		want:      Reason,
		text:      string,
		uncertain: bool,
	}
	scenarios := [?]Scenario {
		{mode = "ok", want = .None, text = "Hello"},
		{mode = "chunks", want = .None, text = "alpha beta gamma delta"},
		{mode = "snapshot", want = .None, text = "new"},
		{mode = "long", limits = Limits{max_result_bytes = 8, max_stream_bytes = 16}, want = .Output_Exceeded, uncertain = true},
		{mode = "stop:max_tokens", want = .Truncated},
		{mode = "stop:refusal", want = .Refused},
		{mode = "eof", want = .Protocol_Failed, uncertain = true},
		{mode = "empty", want = .Empty_Response},
	}
	passed := 0
	for sc in scenarios {
		if acp_tracked_case(t, sc.mode, sc.limits, sc.want, sc.text, sc.uncertain) {
			passed += 1
		}
	}
	testing.expect_value(t, passed, len(scenarios))
}

// --- zero launches ----------------------------------------------------------------------

acp_mutate :: proc(i: int, step: ^Step, auth: ^Authorization, launch: ^Launch, limits: ^Limits, c: Acp_Case) -> (want: Reason, ok: bool) {
	switch i {
	case 0:  launch.executable = "agy"; return .Invalid_Executable, true
	case 1:  launch.executable = "/opt/tool"; return .Invalid_Executable, true
	case 2:  launch.executable = "/opt/../opt/agy"; return .Invalid_Executable, true
	case 3:  launch.executable = "/opt/./agy"; return .Invalid_Executable, true
	case 4:  launch.executable = "/opt/agy/"; return .Invalid_Executable, true
	case 5:  launch.working_dir = "work"; return .Invalid_Working_Dir, true
	case 6:  launch.working_dir = fmt.tprintf("%s/../x", c.work); return .Invalid_Working_Dir, true
	case 7:  launch.scratch_root = ""; return .Invalid_Working_Dir, true
	case 8:  launch.scratch_root = "scratch"; return .Invalid_Working_Dir, true
	case 9:  launch.scratch_root = fmt.tprintf("%s/", c.scratch); return .Invalid_Working_Dir, true
	case 10: launch.scratch_root = c.work; return .Invalid_Working_Dir, true
	case 11: launch.scratch_root = fmt.tprintf("%s/inner", c.work); return .Invalid_Working_Dir, true
	case 12: launch.working_dir = fmt.tprintf("%s/w", c.scratch); return .Invalid_Working_Dir, true
	case 13: launch.env = TEST_ENV[:]; return .Environment_Not_Allowed, true
	case 14: step.model = ""; auth.model_grant = ""; return .Invalid_Model, true
	case 15: auth.model_grant = "other-model"; return .Authorization_Mismatch, true
	case 16: step.model = "bad model"; auth.model_grant = "bad model"; return .Invalid_Model, true
	case 17:
		long := strings.repeat("a", 257, context.temp_allocator)
		step.model = long
		auth.model_grant = long
		return .Invalid_Model, true
	case 18: step.effort = .Medium; return .Unsupported_Feature, true
	case 19: step.system_prompt = "system"; return .Unsupported_Feature, true
	case 20: step.tools = .WebSearch; return .Tools_Unavailable, true
	case 21: step.permission = .Unspecified; return .Permission_Required, true
	case 22: step.requested = {.Mcp}; return .Unsupported_Feature, true
	case 23: auth.identity.node_id = "other"; return .Authorization_Mismatch, true
	case 24: launch.trusted_profile = true; return .Unsupported_Feature, true
	case 25: limits.deadline_ms = max(u64); return .Invalid_Limits, true
	case 26: auth.route = .Claude_Code; return .Authorization_Mismatch, true
	case 27: step.model = " gemini-4-neon"; auth.model_grant = " gemini-4-neon"; return .Invalid_Model, true
	case 28: step.prompt = "  "; return .Invalid_Prompt, true
	case 29: launch.scratch_root = fmt.tprintf("%s/a\x01b", c.scratch); return .Invalid_Working_Dir, true
	case 30: auth.permission = .Unspecified; return .Permission_Required, true
	}
	return .None, false
}

@(test)
test_acp_invalid_requests_never_launch :: proc(t: ^testing.T) {
	if !testing.expect(t, ACP_ROOT != "", "NOKO_ACP_ROOT must be set by scripts/check-noko.sh") {
		return
	}
	c := acp_case("local", "ok", NEON)
	for i in 0 ..< 64 {
		step := acp_step(NEON, "neon-hello")
		auth := authorize_antigravity(test_identity(), NEON)
		launch := c.launch
		limits := Limits{}
		want, ok := acp_mutate(i, &step, &auth, &launch, &limits, c)
		if !ok {
			break
		}
		out := run_antigravity_step(step, &auth, launch, limits, agent.Event_Sink{}, agent.Cancel{}, context.allocator)
		defer free_step_outcome(&out, context.allocator)
		testing.expectf(t, out.reason == want, "mutation %d: got %v, want %v", i, out.reason, want)
		testing.expectf(t, out.counts == Counts{}, "mutation %d: no callback ran", i)
		testing.expectf(t, auth.state == .Spent, "mutation %d: authorization spent", i)
		testing.expectf(t, out.result_text == "" && !out.retry_safe, "mutation %d: no result, no retry", i)
	}
	testing.expect(t, !acp_marker(c.work, "agy.launched"), "no launch for any invalid request")
}

@(test)
test_acp_wrong_entry_points_and_generic_dispatch_are_refused :: proc(t: ^testing.T) {
	if !testing.expect(t, ACP_ROOT != "", "NOKO_ACP_ROOT must be set by scripts/check-noko.sh") {
		return
	}
	c := acp_case("local", "ok", NEON)
	step := acp_step(NEON, "neon-hello")

	// Another route's entry point never reaches ACP.
	auth := authorize_antigravity(test_identity(), NEON)
	out := run_claude_step(step, &auth, c.launch, Limits{}, agent.Event_Sink{}, agent.Cancel{}, context.allocator)
	testing.expect_value(t, out.reason, Reason.Invalid_Driver)
	testing.expect_value(t, out.counts, Counts{})
	free_step_outcome(&out, context.allocator)
	auth = authorize_antigravity(test_identity(), NEON)
	out = run_codex_step(step, &auth, c.launch, Limits{}, agent.Event_Sink{}, agent.Cancel{}, context.allocator)
	testing.expect_value(t, out.reason, Reason.Invalid_Driver)
	testing.expect_value(t, out.counts, Counts{})
	free_step_outcome(&out, context.allocator)

	// The ACP entry point refuses another route's step.
	claude_auth := authorize(test_identity(), .Claude_Code, .Deny_All)
	claude_step := Step{identity = test_identity(), route = .Claude_Code, permission = .Deny_All, prompt = "hello"}
	out = run_antigravity_step(claude_step, &claude_auth, c.launch, Limits{}, agent.Event_Sink{}, agent.Cancel{}, context.allocator)
	testing.expect_value(t, out.reason, Reason.Invalid_Driver)
	free_step_outcome(&out, context.allocator)

	// A generic injected driver cannot dispatch an Antigravity step around the policy.
	p := Probe{}
	auth = authorize_antigravity(test_identity(), NEON)
	driver := agent.Driver{ctx = &p, open = probe_open, prompt = probe_prompt, close = probe_close}
	out = run_step(driver, step, &auth, c.launch, Limits{}, Clock{}, agent.Event_Sink{}, agent.Cancel{}, context.allocator)
	testing.expect_value(t, out.reason, Reason.Unsupported_Route)
	testing.expect_value(t, p.opens + p.prompts + p.closes, 0)
	free_step_outcome(&out, context.allocator)
	testing.expect(t, !acp_marker(c.work, "agy.launched"), "no launch from any refused entry")
}

fixed_clock :: proc(ctx: rawptr) -> u64 {
	return (^u64)(ctx)^
}

@(test)
test_acp_reuse_cancel_and_expired_deadline_never_launch :: proc(t: ^testing.T) {
	if !testing.expect(t, ACP_ROOT != "", "NOKO_ACP_ROOT must be set by scripts/check-noko.sh") {
		return
	}
	// A spent authorization cannot dispatch again, on any workdir.
	first := acp_case("local", "ok", NEON)
	s := Acp_Sink{}
	out, auth := acp_run(first, NEON, "neon-hello", &s)
	testing.expect_value(t, out.reason, Reason.None)
	free_step_outcome(&out, context.allocator)
	second :=acp_case("local", "ok", NEON)
	out = run_antigravity_step(acp_step(NEON, "neon-hello"), &auth, second.launch, Limits{}, agent.Event_Sink{}, agent.Cancel{}, context.allocator)
	testing.expect_value(t, out.reason, Reason.Duplicate_Dispatch)
	testing.expect_value(t, out.counts, Counts{})
	testing.expect_value(t, auth.state, Auth_State.Spent)
	testing.expect(t, !acp_marker(second.work, "agy.launched"), "reuse never launches")
	free_step_outcome(&out, context.allocator)

	// Cancellation before admission completes.
	pre := acp_case("local", "ok", NEON)
	cancelled := Acp_Sink{cancel_flag = true}
	out, auth = acp_run(pre, NEON, "neon-hello", &cancelled)
	testing.expect_value(t, out.reason, Reason.Cancelled)
	testing.expect_value(t, out.counts, Counts{})
	testing.expect_value(t, auth.state, Auth_State.Spent)
	testing.expect(t, !acp_marker(pre.work, "agy.launched"), "pre-cancel never launches")
	free_step_outcome(&out, context.allocator)

	// A deadline that is already past never reaches the process.
	expired := acp_case("local", "ok", NEON)
	now := u64(10)
	s = Acp_Sink{}
	limits := Limits{absolute_deadline_ms = 5, clock = Clock{ctx = &now, now_ms = fixed_clock}}
	out, auth = acp_run(expired, NEON, "neon-hello", &s, limits)
	testing.expect_value(t, out.reason, Reason.Timed_Out)
	testing.expect_value(t, out.counts.prompts, u32(0))
	testing.expect_value(t, auth.state, Auth_State.Spent)
	testing.expect(t, !acp_marker(expired.work, "agy.launched"), "an expired deadline never launches")
	free_step_outcome(&out, context.allocator)
}

acp_fail_alloc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		return nil, .Out_Of_Memory
	}
	return nil, nil
}

@(test)
test_acp_allocation_failure_publishes_nothing :: proc(t: ^testing.T) {
	if !testing.expect(t, ACP_ROOT != "", "NOKO_ACP_ROOT must be set by scripts/check-noko.sh") {
		return
	}
	c := acp_case("local", "ok", NEON)
	auth := authorize_antigravity(test_identity(), NEON)
	failing := mem.Allocator{procedure = acp_fail_alloc, data = nil}
	out := run_antigravity_step(acp_step(NEON, "neon-hello"), &auth, c.launch, Limits{}, agent.Event_Sink{}, agent.Cancel{}, failing)
	testing.expect(t, out.reason != .None, "allocation failure is never success")
	testing.expect(t, out.result_text == "" && !out.retry_safe, "nothing published")
	testing.expect_value(t, auth.state, Auth_State.Spent)
	testing.expect(t, !acp_marker(c.work, "agy.prompted"), "no prompt was delivered")
	free_step_outcome(&out, failing)
}

// --- contract and plan (no process) ---------------------------------------------------

acp_req :: proc() -> Req {
	r := valid_req()
	r.step.route = .Antigravity
	r.step.model = NEON
	r.auth = authorize_antigravity(test_identity(), NEON)
	r.launch = Launch{executable = "/opt/bin/agy", working_dir = "/work/a", scratch_root = "/scratch/s"}
	return r
}

acp_req_reason :: proc(r: ^Req, acp_entry: bool) -> Reason {
	return admission_reason(r.driver, r.step, &r.auth, r.launch, r.limits, r.cancel, acp_entry)
}

@(test)
test_acp_missing_or_near_miss_grant_is_refused :: proc(t: ^testing.T) {
	r := acp_req()
	r.auth.model_grant = ""
	testing.expect_value(t, acp_req_reason(&r, true), Reason.Authorization_Mismatch)
	for near in ([?]string{"Gemini-4-Neon", "gemini-4-neon ", "gemini-4-neo", "gemini-4-neon-2"}) {
		r = acp_req()
		r.auth.model_grant = near
		testing.expectf(t, acp_req_reason(&r, true) != Reason.None, "grant %q must not admit model %q", near, r.step.model)
	}
}

@(test)
test_acp_route_grant_and_admission_contract :: proc(t: ^testing.T) {
	for id in ([?]string{"antigravity-agent"}) {
		route, ok := parse_route(id)
		testing.expect(t, ok && route == .Antigravity, "exact id")
	}
	for id in ([?]string{"", "antigravity", "Antigravity-agent", "antigravity-agent ", "agy", "antigravity-agent\x00"}) {
		_, ok := parse_route(id)
		testing.expectf(t, !ok, "%q is not a route", id)
	}
	auth := authorize_antigravity(test_identity(), NEON)
	testing.expect_value(t, auth.route, Route.Antigravity)
	testing.expect_value(t, auth.permission, Permission.Deny_All)
	testing.expect_value(t, auth.state, Auth_State.Fresh)
	testing.expect_value(t, auth.model_grant, NEON)
	testing.expect_value(t, authorize(test_identity(), .Claude_Code, .Deny_All).model_grant, "")

	r := acp_req()
	testing.expect_value(t, acp_req_reason(&r, true), Reason.None)
	testing.expect_value(t, acp_req_reason(&r, false), Reason.Unsupported_Route)

	// A grant belongs to Antigravity alone; scratch_root is refused elsewhere.
	r = valid_req()
	r.auth.model_grant = NEON
	testing.expect_value(t, req_reason(&r), Reason.Authorization_Mismatch)
	r = valid_req()
	r.launch.scratch_root = "/scratch/s"
	testing.expect_value(t, req_reason(&r), Reason.Unsupported_Feature)
	r = valid_req()
	r.step.route = .Codex
	r.auth = authorize(test_identity(), .Codex, .Deny_All)
	r.step.model = "gpt-test-1"
	r.launch.trusted_profile = true
	r.launch.env = []agent.Env_Entry{{"HOME", "/tmp/home"}, {"CODEX_HOME", "/tmp/home"}}
	testing.expect_value(t, req_reason(&r), Reason.None)
	r.launch.scratch_root = "/scratch/s"
	testing.expect_value(t, req_reason(&r), Reason.Unsupported_Feature)
}

@(test)
test_acp_plan_is_fixed_and_effort_is_never_dropped :: proc(t: ^testing.T) {
	step := acp_step(NEON, "neon-hello")
	launch := Launch{executable = "/opt/bin/agy", working_dir = "/work/a", scratch_root = "/scratch/s"}
	cfg := make_session_config(step, launch)
	testing.expect_value(t, cfg.vendor, agent.Vendor.Antigravity)
	testing.expect_value(t, cfg.model, NEON)
	testing.expect_value(t, len(cfg.env) + len(cfg.extra_env) + len(cfg.arguments), 0)
	testing.expect_value(t, cfg.effort, agent.Effort.Unset)
	testing.expect_value(t, cfg.system_prompt, "")
	testing.expect_value(t, cfg.retry.max_attempts, u32(1))
	testing.expect_value(t, cfg.tool_policy, agent.Tool_Policy.NoTools)
	testing.expect_value(t, cfg.permissions, agent.Permission_Mode.None)
	testing.expect(t, !cfg.web_search && !cfg.session_reuse && cfg.vendor_session_id == "", "no reuse, no web")

	// Claude carries an explicit Medium through Session_Config, Unset stays Unset.
	claude := Step{identity = test_identity(), route = .Claude_Code, permission = .Deny_All, prompt = "hello", model = "claude-test-1"}
	testing.expect_value(t, make_session_config(claude, launch).effort, agent.Effort.Unset)
	claude.effort = .Medium
	testing.expect_value(t, make_session_config(claude, launch).effort, agent.Effort.Medium)
	// Codex keeps Medium as its default and keeps an explicit value.
	codex := Step{identity = test_identity(), route = .Codex, permission = .Deny_All, prompt = "hello", model = "gpt-test-1"}
	testing.expect_value(t, make_session_config(codex, launch).effort, agent.Effort.Medium)
	codex.effort = .High
	testing.expect_value(t, make_session_config(codex, launch).effort, agent.Effort.High)
}

@(test)
test_acp_claude_effort_admission :: proc(t: ^testing.T) {
	r := valid_req()
	r.step.model = "claude-test-1"
	r.step.effort = .Medium
	testing.expect_value(t, req_reason(&r), Reason.None)
	r.step.model = ""
	testing.expect_value(t, req_reason(&r), Reason.Invalid_Model) // Medium needs a concrete model
	for effort in ([?]agent.Effort{.None, .Low, .High, .XHigh, .Max, agent.Effort(9)}) {
		r = valid_req()
		r.step.model = "claude-test-1"
		r.step.effort = effort
		testing.expectf(t, req_reason(&r) == .Unsupported_Feature, "%v is refused before launch", effort)
	}
	// ACP refuses every explicit effort, Medium included.
	for effort in ([?]agent.Effort{.None, .Low, .Medium, .High, .XHigh, .Max}) {
		r = acp_req()
		r.step.effort = effort
		testing.expectf(t, acp_req_reason(&r, true) == .Unsupported_Feature, "%v is refused for ACP", effort)
	}
}

@(test)
test_acp_budget_is_never_a_fresh_timeout :: proc(t: ^testing.T) {
	opts: acp.Options
	for c in ([?]struct{ remaining, want: u64 }{{0, 1}, {1, 1}, {300_000, 300_000}, {ACP_MAX_TURN_MS, ACP_MAX_TURN_MS}, {max(u64), ACP_MAX_TURN_MS}}) {
		configure_acp_budget(&opts, c.remaining)
		testing.expect_value(t, opts.turn_ms, c.want)
	}
}

// --- Claude: the exact medium pair on the wire -----------------------------------------------

@(test)
test_acp_claude_medium_emits_one_pair_and_unset_none :: proc(t: ^testing.T) {
	if !testing.expect(t, FIXTURE != "", "NOKO_ADAPTER_FIXTURE must be set by scripts/check-noko.sh") {
		return
	}
	// Miko's Claude fixture names its scenario after the working directory and exits 97
	// unless argv is exactly the expected one.
	for entry in ([?]struct{ dir: string, effort: agent.Effort }{{"effort_medium", .Medium}, {"model", .Unset}}) {
		work := fmt.tprintf("%s/%s", fixture_dir(), entry.dir)
		_ = os.make_directory(work)
		auth := authorize(test_identity(), .Claude_Code, .Deny_All)
		step := Step{identity = test_identity(), route = .Claude_Code, permission = .Deny_All, prompt = "hello", model = "claude-test-1", effort = entry.effort}
		launch := Launch{executable = FIXTURE, working_dir = work, env = claude_env[:]}
		out := run_claude_step(step, &auth, launch, Limits{}, agent.Event_Sink{}, agent.Cancel{}, context.allocator)
		defer free_step_outcome(&out, context.allocator)
		testing.expectf(t, out.reason == .None, "%s: %v", entry.dir, out.reason)
		testing.expect_value(t, out.result_text, "Hello")
	}
	// Unsupported effort and Medium without a model never reach a process.
	for effort in ([?]agent.Effort{.Low, .High}) {
		auth := authorize(test_identity(), .Claude_Code, .Deny_All)
		step := Step{identity = test_identity(), route = .Claude_Code, permission = .Deny_All, prompt = "hello", model = "claude-test-1", effort = effort}
		launch := Launch{executable = FIXTURE, working_dir = fmt.tprintf("%s/ok", fixture_dir()), env = claude_env[:]}
		out := run_claude_step(step, &auth, launch, Limits{}, agent.Event_Sink{}, agent.Cancel{}, context.allocator)
		testing.expect_value(t, out.reason, Reason.Unsupported_Feature)
		testing.expect_value(t, out.counts, Counts{})
		free_step_outcome(&out, context.allocator)
	}
}
