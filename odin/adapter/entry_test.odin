#+test
#+build darwin
package adapter

// Entry authority and client deadline outcomes.
//
// scripts/check-noko.sh passes NOKO_PI_ROOT (the pinned Miko offline Pi peer),
// NOKO_CURSOR_ROOT (the offline launcher of tests/local_cursor/child with its
// three directories) and NOKO_ENTRY_TRACES (witnesses of entry.qnt). Without
// them the tests that need them fail rather than skip. No provider, credential
// or network is used.

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:testing"
import "core:time"
import acp "../../vendor/miko/acp"
import agent "../../vendor/miko/agent"
import pi_rpc "../../vendor/miko/pi_rpc"

PI_ROOT :: #config(NOKO_PI_ROOT, "")
CURSOR_ROOT :: #config(NOKO_CURSOR_ROOT, "")
ENTRY_TRACES :: #config(NOKO_ENTRY_TRACES, "")

@(private = "file")
ALL_ENTRIES :: [5]Entry{.Plain, .Antigravity, .Protocol, .Cursor, .HTTP}

@(private = "file")
ALL_ROUTES :: [15]Route {
	.Unspecified, .Claude_Code, .Codex, .Antigravity, .Pi_Rpc, .Cursor_Acp, .Kiro_Acp, .OpenCode_Acp,
	.Muse_Acp, .Cursor, .Cursor_Api, .OpenAi, .Anthropic, .Gemini, .OpenRouter,
}

@(private = "file")
entry_bad_env := [1]agent.Env_Entry{{"EVIL", "x"}}

@(private = "file")
entry_codex_env := [2]agent.Env_Entry{{"HOME", "/tmp/home"}, {"CODEX_HOME", "/tmp/home"}}

@(private = "file")
entry_always_cancel :: proc(ctx: rawptr) -> bool {
	return true
}

// One request that is valid for `route` on its owning entry. The grant strings
// are literals, so nothing here is freed.
@(private = "file")
entry_request :: proc(route: Route) -> Req {
	r := valid_req()
	r.step.route = route
	r.auth = authorize(test_identity(), route, .Deny_All)
	if route == .Codex {
		r.step.model = "gpt-5"
		r.launch = Launch{executable = "/bin/codex", working_dir = "/tmp", env = entry_codex_env[:], trusted_profile = true}
	} else if route == .Antigravity {
		r.step.model = NEON
		r.auth.model_grant = NEON
		r.launch = Launch{executable = "/opt/bin/agy", working_dir = "/work/a", scratch_root = "/scratch/s"}
	} else if is_protocol_route(route) {
		model := "openai/gpt-4o" if route == .Pi_Rpc else "gpt-4o"
		r.step.model = model
		r.auth.protocol = Protocol_Grant{route, "/odin/launcher", "/odin/work", "/odin/scratch", model, true}
		r.launch = Launch{executable = "/odin/launcher", working_dir = "/odin/work", scratch_root = "/odin/scratch"}
	} else if route == .Cursor {
		r.step.model = "composer-1"
		r.auth.cursor = Cursor_Grant{"/x/bin/launcher", "/x/work", "/x/home", "/x/tmp", "composer-1", true}
		r.launch = Launch {
			executable = "/x/bin/launcher", working_dir = "/x/work", home = "/x/home", tmp_dir = "/x/tmp",
			trusted_profile = true,
		}
	} else if is_http_route(route) {
		r.step.model = "gpt-4o"
		r.auth.http = Http_Grant{route, http_provider_name(route), "gpt-4o", "https://fixture.invalid", true}
		r.launch = Launch{}
	}
	return r
}

@(private = "file")
entry_fault :: proc(r: ^Req, fault: string) -> bool {
	route := r.step.route
	other := "openai/other" if route == .Pi_Rpc else "other-model"
	switch fault {
	case "none":
	case "foreign":
		if is_protocol_route(route) || is_http_route(route) || route == .Cursor {
			r.auth.model_grant = "foreign"
		} else {
			r.auth.cursor.owned = true
		}
	case "noPerm":
		r.step.permission = .Unspecified
	case "escalate":
		r.auth.permission = Permission(2)
	case "tools":
		r.step.tools = .WebSearch
	case "feature":
		r.step.requested = {.Mcp}
	case "badPrompt":
		r.step.prompt = ""
	case "badModel":
		r.step.model = "-bad"
	case "unequal":
		if route == .Antigravity {
			r.auth.model_grant = other
		} else if is_protocol_route(route) {
			r.auth.protocol.model = other
		} else if route == .Cursor {
			r.auth.cursor.model = other
		} else if is_http_route(route) {
			r.auth.http.model = other
		}
	case "env":
		r.launch.env = entry_bad_env[:]
	case "badLimits":
		r.limits.deadline_ms = MAX_DEADLINE_MS + 1
	case "cancel":
		r.cancel = agent.Cancel{requested = entry_always_cancel}
	case:
		return false
	}
	return true
}

// --- admission -------------------------------------------------------------------

@(test)
test_entry_flag_masks_against_every_route :: proc(t: ^testing.T) {
	for route in ALL_ROUTES {
		for mask in 0 ..< 16 {
			r := entry_request(route)
			flag_acp, flag_protocol := mask & 1 != 0, mask & 2 != 0
			flag_cursor, flag_http := mask & 4 != 0, mask & 8 != 0
			admitted := route == .Claude_Code || route == .Codex || (route == .Antigravity && flag_acp) ||
				(is_protocol_route(route) && flag_protocol) || (route == .Cursor && flag_cursor) ||
				(is_http_route(route) && flag_http)
			want := Reason.None if admitted else Reason.Unsupported_Route
			got := admission_reason(r.driver, r.step, &r.auth, r.launch, r.limits, r.cancel, flag_acp, flag_protocol, flag_cursor, flag_http)
			testing.expectf(t, got == want, "route %v mask %d: %v, want %v", route, mask, got, want)
		}
	}
}

@(test)
test_entry_eligibility_and_unknown_values :: proc(t: ^testing.T) {
	for route in ALL_ROUTES {
		testing.expectf(t, !entry_eligible(Entry(9), route), "unknown entry admits %v", route)
		testing.expectf(t, !entry_eligible(.Plain, Route(99)), "unknown route")
	}
	r := entry_request(.Claude_Code)
	testing.expect_value(t, entry_reason(Entry(9), r.driver, r.step, &r.auth, r.launch, r.limits, r.cancel), Reason.Unsupported_Route)
	// The caller-supplied HTTP entry never admits a local route with its empty launch.
	testing.expect_value(t, entry_reason(.HTTP, r.driver, r.step, &r.auth, Launch{}, r.limits, r.cancel), Reason.Invalid_Executable)
	// A cleared driver still wins over a wrong target.
	testing.expect_value(t, entry_reason(.Cursor, {}, r.step, &r.auth, r.launch, r.limits, r.cancel), Reason.Invalid_Driver)
}

@(test)
test_entry_competing_refusals_keep_their_order :: proc(t: ^testing.T) {
	Case :: struct {
		entry:  Entry,
		route:  Route,
		f1, f2: string,
		want:   Reason,
	}
	cases := []Case {
		{.Protocol, .Pi_Rpc, "foreign", "noPerm", .Authorization_Mismatch},
		{.Cursor, .Cursor, "escalate", "tools", .Permission_Escalation},
		{.Antigravity, .Antigravity, "badModel", "unequal", .Invalid_Model},
		{.HTTP, .OpenAi, "env", "badPrompt", .Environment_Not_Allowed},
		{.Protocol, .Muse_Acp, "env", "badPrompt", .Invalid_Prompt},
		{.Plain, .Claude_Code, "noPerm", "badLimits", .Permission_Required},
		{.Plain, .Claude_Code, "badLimits", "cancel", .Invalid_Limits},
		{.Cursor, .Cursor, "unequal", "cancel", .Authorization_Mismatch},
	}
	for c in cases {
		r := entry_request(c.route)
		testing.expect(t, entry_fault(&r, c.f1) && entry_fault(&r, c.f2))
		got := entry_reason(c.entry, r.driver, r.step, &r.auth, r.launch, r.limits, r.cancel)
		testing.expectf(t, got == c.want, "%v %s %s: %v, want %v", c.route, c.f1, c.f2, got, c.want)
	}
}

// --- deadline provenance ---------------------------------------------------------

@(test)
test_entry_local_expiry_needs_the_owned_pair :: proc(t: ^testing.T) {
	// The pinned concrete clients. Recheck provenance when the pin changes. The
	// Cursor constant is package private, so its stalled driver test checks it.
	testing.expect_value(t, i64(acp.TIMEOUT_CODE), CURSOR_TIMEOUT_CODE)
	testing.expect_value(t, i64(pi_rpc.TIMEOUT_CODE), CURSOR_TIMEOUT_CODE)
	for e in ([2]agent.Agent_Error{acp.timeout_error(), pi_rpc.timeout_error()}) {
		testing.expect_value(t, e.kind, agent.Error_Kind.Transport)
		testing.expect_value(t, i64(e.code), CURSOR_TIMEOUT_CODE)
	}
	for entry in ALL_ENTRIES {
		for route in ALL_ROUTES {
			owned := (entry == .Antigravity && route == .Antigravity) || (entry == .Protocol && is_protocol_route(route)) ||
				(entry == .Cursor && route == .Cursor)
			for kind in agent.Error_Kind {
				for code in ([6]i64{-1001, -1000, -1002, 1001, 0, 429}) {
					want := owned && kind == .Transport && code == -1001
					testing.expectf(t, local_expiry(entry, route, kind, code) == want, "%v %v %v %d", entry, route, kind, code)
				}
			}
		}
	}
}

@(private = "file")
entry_run :: proc(entry: Entry, route: Route, p: ^Probe, sink := agent.Event_Sink{}, limits := Limits{}) -> Reason {
	r := entry_request(route)
	out := run_step_core(
		agent.run_turn, probe_driver(p), r.step, &r.auth, r.launch, limits,
		Clock{ctx = p, now_ms = probe_now}, sink, agent.Cancel{ctx = p, requested = probe_cancelled},
		context.allocator, nil, nil, entry,
	)
	defer free_step_outcome(&out, context.allocator)
	return out.reason
}

@(private = "file")
entry_timeout :: proc() -> agent.Agent_Error {
	return agent.Agent_Error{kind = .Transport, code = CURSOR_TIMEOUT_CODE}
}

// A driver that observes the host cancel and still reports its own timeout.
@(private = "file")
entry_cancel_then_timeout :: proc(
	handle: rawptr,
	input: agent.Turn_Input,
	attempt: u32,
	sink: agent.Event_Sink,
	cancel: agent.Cancel,
	scratch: mem.Allocator,
) -> (
	result: agent.Turn_Result,
	err: agent.Agent_Error,
) {
	p := (^Probe)(handle)
	p.prompts += 1
	p.cancel_flag = true
	if cancel.requested != nil {
		_ = cancel.requested(cancel.ctx)
	}
	return {}, entry_timeout()
}

@(private = "file")
entry_run_cancel_then_timeout :: proc(p: ^Probe) -> Reason {
	r := entry_request(.Muse_Acp)
	driver := probe_driver(p)
	driver.prompt = entry_cancel_then_timeout
	out := run_step_core(
		agent.run_turn, driver, r.step, &r.auth, r.launch, Limits{},
		Clock{ctx = p, now_ms = probe_now}, agent.Event_Sink{}, agent.Cancel{ctx = p, requested = probe_cancelled},
		context.allocator, nil, nil, .Protocol,
	)
	defer free_step_outcome(&out, context.allocator)
	return out.reason
}

@(test)
test_entry_codex_errors_are_not_deadlines :: proc(t: ^testing.T) {
	transport := Probe{prompt_err = entry_timeout()}
	testing.expect_value(t, entry_run(.Plain, .Codex, &transport), Reason.Transport_Failed)
	// A peer RPC error that copies the client deadline code.
	peer := Probe{prompt_err = agent.Agent_Error{kind = .Codex, code = CURSOR_TIMEOUT_CODE}}
	testing.expect_value(t, entry_run(.Plain, .Codex, &peer), Reason.Protocol_Failed)
}

@(test)
test_entry_wrapped_prompt_deadline_outcomes :: proc(t: ^testing.T) {
	Case :: struct {
		entry: Entry,
		route: Route,
		want:  Reason,
	}
	cases := []Case {
		{.Antigravity, .Antigravity, .Timed_Out},
		{.Protocol, .Pi_Rpc, .Timed_Out},
		{.Protocol, .Cursor_Acp, .Timed_Out},
		{.Protocol, .Kiro_Acp, .Timed_Out},
		{.Protocol, .OpenCode_Acp, .Timed_Out},
		{.Protocol, .Muse_Acp, .Timed_Out},
		{.Cursor, .Cursor, .Timed_Out},
		{.Plain, .Claude_Code, .Transport_Failed},
		{.HTTP, .OpenAi, .Transport_Failed},
		{.HTTP, .OpenRouter, .Transport_Failed},
	}
	for c in cases {
		p := Probe{prompt_err = entry_timeout(), result = ok_result("x")}
		got := entry_run(c.entry, c.route, &p)
		testing.expectf(t, got == c.want, "%v: %v, want %v", c.route, got, c.want)
		testing.expect_value(t, p.prompts, 1)
		testing.expect_value(t, p.closes, 1)
	}
}

@(test)
test_entry_deadline_ordering_in_the_wrapper :: proc(t: ^testing.T) {
	denied := []agent.Event{{kind = .PermissionDenied}}
	two := []agent.Event{{kind = .TextDelta, text = "a"}, {kind = .TextDelta, text = "b"}}

	denial := Probe{events = denied, ignore_refusal = true, prompt_err = entry_timeout()}
	testing.expect_value(t, entry_run(.Protocol, .Pi_Rpc, &denial), Reason.Permission_Denied)

	cancelled := Probe{}
	testing.expect_value(t, entry_run_cancel_then_timeout(&cancelled), Reason.Cancelled)
	testing.expect_value(t, cancelled.prompts, 1)
	testing.expect_value(t, cancelled.closes, 1)

	c := Collector{refuse_at = 1}
	refused := Probe{events = two, ignore_cancel = true, ignore_refusal = true, prompt_err = entry_timeout()}
	testing.expect_value(t, entry_run(.Protocol, .Muse_Acp, &refused, collector_sink(&c)), Reason.Sink_Closed)

	limited := Probe{events = two, ignore_cancel = true, ignore_refusal = true, prompt_err = entry_timeout()}
	testing.expect_value(t, entry_run(.Antigravity, .Antigravity, &limited, limits = Limits{max_events = 1}), Reason.Output_Exceeded)

	stale := Probe{result = ok_result("x"), tick_in_close = 10_000_000}
	testing.expect_value(t, entry_run(.Protocol, .Pi_Rpc, &stale), Reason.None)

	open := Probe{open_err = entry_timeout()}
	testing.expect_value(t, entry_run(.Protocol, .Pi_Rpc, &open), Reason.Transport_Failed)

	closing := Probe{result = ok_result("x"), close_err = agent.Agent_Error{kind = .CloseTimeout}}
	testing.expect_value(t, entry_run(.Protocol, .Pi_Rpc, &closing), Reason.Cleanup_Failed)

	// The independent clock still decides at equality and not one tick earlier.
	adjacent := agent.Agent_Error{kind = .Transport, code = -1000}
	early := Probe{prompt_err = adjacent, tick_at_end = 99}
	testing.expect_value(t, entry_run(.Protocol, .Pi_Rpc, &early, limits = Limits{deadline_ms = 100}), Reason.Transport_Failed)
	due := Probe{prompt_err = adjacent, tick_at_end = 100}
	testing.expect_value(t, entry_run(.Protocol, .Pi_Rpc, &due, limits = Limits{deadline_ms = 100}), Reason.Timed_Out)
}

// --- concrete clients against stalled offline peers --------------------------------

// The adapter clock never moves, so only the client's own budget can expire.
@(private = "file")
entry_frozen_now :: proc(ctx: rawptr) -> u64 {
	return 0
}

@(private = "file")
entry_frozen_limits :: proc() -> Limits {
	return Limits{deadline_ms = 3000, clock = Clock{now_ms = entry_frozen_now}}
}

@(test)
test_entry_stalled_acp_client_times_out :: proc(t: ^testing.T) {
	c := acp_case("local", "hold", NEON)
	sink: Acp_Sink
	out, auth := acp_run(c, NEON, "neon-hello", &sink, entry_frozen_limits())
	defer free_step_outcome(&out, context.allocator)
	testing.expect_value(t, out.reason, Reason.Timed_Out)
	testing.expect_value(t, out.result_text, "")
	testing.expect_value(t, auth.state, Auth_State.Spent)
}

@(test)
test_entry_acp_peer_code_is_not_a_deadline :: proc(t: ^testing.T) {
	c := acp_case("local", "peer-timeout", NEON)
	sink: Acp_Sink
	out, auth := acp_run(c, NEON, "neon-hello", &sink)
	defer free_step_outcome(&out, context.allocator)
	testing.expect_value(t, out.reason, Reason.Protocol_Failed)
	testing.expect_value(t, auth.state, Auth_State.Spent)
}

@(private = "file")
entry_pi_run :: proc(t: ^testing.T, scenario: string, limits: Limits) -> Reason {
	testing.expect(t, PI_ROOT != "", "NOKO_PI_ROOT is required")
	work := fmt.tprintf("%s/cases/%s-%d", PI_ROOT, scenario, time.now()._nsec)
	_ = os.make_directory(work)
	_ = os.write_entire_file(fmt.tprintf("%s/scenario", work), scenario)
	auth, ok := authorize_protocol(
		test_identity(), .Pi_Rpc, fmt.tprintf("%s/fixture", PI_ROOT), work, fmt.tprintf("%s/scratch", PI_ROOT),
		"openrouter/pong", context.allocator,
	)
	testing.expect(t, ok)
	defer free_protocol_authorization(&auth, context.allocator)
	step := Step{identity = test_identity(), route = .Pi_Rpc, permission = .Deny_All, model = "openrouter/pong", prompt = "ping"}
	out := run_protocol_step(step, &auth, limits, agent.Event_Sink{}, agent.Cancel{}, context.allocator)
	defer free_step_outcome(&out, context.allocator)
	testing.expect(t, out.counts.prompts == 1, "the offline peer must receive the prompt")
	testing.expect_value(t, auth.state, Auth_State.Spent)
	return out.reason
}

@(test)
test_entry_stalled_pi_client_times_out :: proc(t: ^testing.T) {
	testing.expect_value(t, entry_pi_run(t, "cancel", entry_frozen_limits()), Reason.Timed_Out)
}

@(test)
test_entry_pi_provider_error_is_not_a_deadline :: proc(t: ^testing.T) {
	got := entry_pi_run(t, "error", Limits{})
	testing.expectf(t, got != .None && got != .Timed_Out, "provider failure: %v", got)
}

// The pinned Cursor driver against a launcher that never writes a record.
@(test)
test_entry_stalled_cursor_client_times_out :: proc(t: ^testing.T) {
	if !testing.expect(t, CURSOR_ROOT != "", "NOKO_CURSOR_ROOT is required") {
		return
	}
	launcher := fmt.tprintf("%s/bin/launcher", CURSOR_ROOT)
	work := fmt.tprintf("%s/work", CURSOR_ROOT)
	home := fmt.tprintf("%s/home", CURSOR_ROOT)
	tmp := fmt.tprintf("%s/tmp", CURSOR_ROOT)
	_ = os.write_entire_file(fmt.tprintf("%s.scenario", launcher), "silent")
	auth, ok := authorize_cursor(test_identity(), launcher, work, home, tmp, "composer-1", context.allocator)
	testing.expect(t, ok)
	defer free_cursor_authorization(&auth, context.allocator)
	step := Step{identity = test_identity(), route = .Cursor, permission = .Deny_All, model = "composer-1", prompt = "ping"}
	launch := Launch{executable = launcher, working_dir = work, home = home, tmp_dir = tmp, trusted_profile = true}
	out := run_cursor_step(step, &auth, launch, entry_frozen_limits(), agent.Event_Sink{}, agent.Cancel{}, context.allocator)
	defer free_step_outcome(&out, context.allocator)
	testing.expect_value(t, out.reason, Reason.Timed_Out)
	testing.expect_value(t, out.miko_kind, agent.Error_Kind.Transport)
	testing.expect_value(t, i64(out.code), CURSOR_TIMEOUT_CODE)
	testing.expect_value(t, out.counts.prompts, u32(1))
	testing.expect_value(t, auth.state, Auth_State.Spent)
}

// --- executable state replay ------------------------------------------------------

@(private = "file")
Big :: struct {
	text: string `json:"#bigint"`,
}

@(private = "file")
Entry_Inp :: struct {
	op, entry, route, f1, f2, kind: string,
	code:                           Big,
	flag:                           bool,
}

@(private = "file")
Entry_State :: struct {
	phase, cause, admission, innerErr, reason: string,
	events, late, prompts, closes:             Big,
	promptOk, violation:                       bool,
}

@(private = "file")
Entry_Row :: struct {
	inp: Entry_Inp,
	st:  Entry_State,
}

@(private = "file")
Entry_Trace :: struct {
	states: []Entry_Row,
}

// The production decisions, or one deliberately wrong stand-in.
@(private = "file")
Decisions :: struct {
	admit:  proc(entry: Entry, r: ^Req) -> Reason,
	expiry: proc "contextless" (entry: Entry, route: Route, kind: agent.Error_Kind, code: i64) -> bool,
	done:   proc(m: ^Machine, kind: agent.Error_Kind, expired: bool),
}

@(private = "file")
real_admit :: proc(entry: Entry, r: ^Req) -> Reason {
	return entry_reason(entry, r.driver, r.step, &r.auth, r.launch, r.limits, r.cancel)
}

@(private = "file")
real_decisions :: proc() -> Decisions {
	return Decisions{admit = real_admit, expiry = local_expiry, done = machine_prompt_done}
}

@(private = "file")
limits_first_admit :: proc(entry: Entry, r: ^Req) -> Reason {
	if _, ok := resolve_limits(r.limits); !ok {
		return .Invalid_Limits
	}
	return real_admit(entry, r)
}

@(private = "file")
any_entry_admit :: proc(entry: Entry, r: ^Req) -> Reason {
	return admission_reason(r.driver, r.step, &r.auth, r.launch, r.limits, r.cancel, true, true, true, true)
}

@(private = "file")
any_code_expiry :: proc "contextless" (entry: Entry, route: Route, kind: agent.Error_Kind, code: i64) -> bool {
	return local_expiry(entry, route, kind, CURSOR_TIMEOUT_CODE)
}

@(private = "file")
no_protocol_expiry :: proc "contextless" (entry: Entry, route: Route, kind: agent.Error_Kind, code: i64) -> bool {
	return entry != .Protocol && local_expiry(entry, route, kind, code)
}

@(private = "file")
overwriting_done :: proc(m: ^Machine, kind: agent.Error_Kind, expired: bool) {
	machine_prompt_done(m, kind, expired)
	if expired && kind != .None {
		m.cause = .Deadline
	}
}

@(private = "file")
success_expiring_done :: proc(m: ^Machine, kind: agent.Error_Kind, expired: bool) {
	machine_prompt_done(m, kind, expired)
	if expired && kind == .None {
		m.cause = .Deadline
	}
}

@(private = "file")
big_value :: proc(b: Big) -> (i64, bool) {
	return strconv.parse_i64(b.text)
}

@(private = "file")
enum_named :: proc($T: typeid, name: string) -> (value: T, ok: bool) {
	for v in T {
		if fmt.tprintf("%v", v) == name {
			return v, true
		}
	}
	return
}

@(private = "file")
Replay :: struct {
	m:    Machine,
	auth: Auth_State,
}

@(private = "file")
replay_apply :: proc(s: ^Replay, inp: Entry_Inp, d: Decisions) -> bool {
	m := &s.m
	if inp.op == "init" {
		s^ = Replay{m = machine_init(64, 1), auth = .Fresh}
		return true
	}
	entry := enum_named(Entry, inp.entry) or_return
	route := enum_named(Route, inp.route) or_return
	kind := enum_named(agent.Error_Kind, inp.kind) or_return
	code := big_value(inp.code) or_return
	switch inp.op {
	case "admit":
		r := entry_request(route)
		entry_fault(&r, inp.f1) or_return
		entry_fault(&r, inp.f2) or_return
		_ = machine_admit(m, &s.auth, d.admit(entry, &r))
	case "openStart":
		_ = machine_open_start(m)
	case "openDone":
		machine_open_done(m, kind)
	case "promptStart":
		_ = machine_prompt_start(m)
	case "delta":
		_ = machine_event(m, .TextDelta, 1)
	case "deny":
		_ = machine_event(m, .PermissionDenied, 0)
	case "clock":
		machine_clock(m, inp.flag)
	case "hostCancel":
		machine_cancel(m, .Host_Cancel)
	case "sinkRefuse":
		machine_delivered(m, false)
	case "promptDone":
		d.done(m, kind, inp.flag || d.expiry(entry, route, kind, code))
	case "closeStart":
		_ = machine_close_start(m)
	case "closeDone":
		machine_close_done(m, kind)
	case "finish":
		_ = machine_finish(m, &s.auth, Core_Report{err_kind = .None, attempts = 1, stop = .Completed, result_bytes = 5, result_cap = 100, result_utf8 = true})
	case:
		return false
	}
	return true
}

@(private = "file")
count_matches :: proc(b: Big, actual: u32) -> bool {
	v, ok := big_value(b)
	return ok && v == i64(actual)
}

// "" when every observable agrees from init onward, else the first wrong field.
// Expected values are only compared, never fed into a decision.
@(private = "file")
replay_trace :: proc(rows: []Entry_Row, d: Decisions) -> string {
	if len(rows) == 0 || rows[0].inp.op != "init" {
		return "DECODE"
	}
	s: Replay
	for row in rows {
		if !replay_apply(&s, row.inp, d) {
			return "DECODE"
		}
		m, want := &s.m, row.st
		reason := fmt.tprintf("%v", m.reason) if m.phase == .Done else "Pending"
		switch {
		case fmt.tprintf("%v", m.admission) != want.admission:
			return "admission"
		case fmt.tprintf("%v", m.phase) != want.phase:
			return "phase"
		case fmt.tprintf("%v", m.cause) != want.cause:
			return "cause"
		case fmt.tprintf("%v", m.inner_err) != want.innerErr:
			return "innerErr"
		case m.prompt_ok != want.promptOk:
			return "promptOk"
		case (m.violation || m.faults != 0) != want.violation:
			return "violation"
		case !count_matches(want.events, m.counts.events):
			return "events"
		case !count_matches(want.late, m.counts.late_events):
			return "late"
		case !count_matches(want.prompts, m.counts.prompts):
			return "prompts"
		case !count_matches(want.closes, m.counts.closes):
			return "closes"
		case reason != want.reason:
			return "reason"
		}
	}
	return ""
}

@(private = "file")
load_trace :: proc(t: ^testing.T, name: string) -> (trace: Entry_Trace) {
	path := fmt.tprintf("%s/%s.itf.json", ENTRY_TRACES, name)
	data, read_err := os.read_entire_file(path, context.temp_allocator)
	testing.expectf(t, read_err == nil, "missing witness %s", name)
	err := json.unmarshal(data, &trace, allocator = context.temp_allocator)
	testing.expectf(t, err == nil, "malformed witness %s", name)
	return
}

@(test)
test_entry_traces_replay_and_reject_mutants :: proc(t: ^testing.T) {
	testing.expect(t, ENTRY_TRACES != "", "NOKO_ENTRY_TRACES is required")
	names := []string {
		"mismatch_run", "competing_run", "http_order_run", "antigravity_local_run", "protocol_local_run",
		"cursor_local_run", "peer_run", "adjacent_run", "plain_run", "http_code_run", "denial_then_expiry_run",
		"expiry_then_denial_run", "outside_denial_run", "cancel_run", "success_stale_run", "sink_run", "limit_run",
	}
	for name in names {
		trace := load_trace(t, name)
		field := replay_trace(trace.states, real_decisions())
		testing.expectf(t, field == "", "%s: mismatch at %s", name, field)
	}

	Mutant :: struct {
		name, witness, field: string,
		decisions:            Decisions,
	}
	swapped, wrong, trusting, omitting, overwriting, expiring := real_decisions(), real_decisions(), real_decisions(), real_decisions(), real_decisions(), real_decisions()
	swapped.admit = limits_first_admit
	wrong.admit = any_entry_admit
	trusting.expiry = any_code_expiry
	omitting.expiry = no_protocol_expiry
	overwriting.done = overwriting_done
	expiring.done = success_expiring_done
	mutants := []Mutant {
		{"check order", "competing_run", "admission", swapped},
		{"wrong entry", "mismatch_run", "admission", wrong},
		{"any code", "adjacent_run", "cause", trusting},
		{"omitted ACP and Pi", "protocol_local_run", "cause", omitting},
		{"overwritten denial", "denial_then_expiry_run", "cause", overwriting},
		{"expired success", "success_stale_run", "cause", expiring},
	}
	for mutant in mutants {
		trace := load_trace(t, mutant.witness)
		field := replay_trace(trace.states, mutant.decisions)
		testing.expectf(t, field == mutant.field, "mutant %s: mismatch at %q, want %q", mutant.name, field, mutant.field)
	}

	// Malformed traces are rejected.
	bad := load_trace(t, "protocol_local_run")
	testing.expect(t, len(bad.states) > 1)
	if len(bad.states) > 1 {
		bad.states[1].inp.op = "bogus"
		testing.expect_value(t, replay_trace(bad.states, real_decisions()), "DECODE")
		testing.expect_value(t, replay_trace(bad.states[1:], real_decisions()), "DECODE")
	}
	truncated: Entry_Trace
	broken := "{\"states\": ["
	testing.expect(t, json.unmarshal(transmute([]u8)broken, &truncated, allocator = context.temp_allocator) != nil)
}
