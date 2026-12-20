package main

// ITF replay runner for odin/adapter/adapter.qnt (design.md section 10).
//
// Each trace row is decoded twice: once into the operation and its inputs, and
// once into the expected observables. The operation runs through the production
// procedures (adapter.admission_reason, machine_admit, machine_event, ...) on a
// State that this runner owns. Actual observables are read only from that
// State. No expected field is ever copied into it. The runner replays exactly
// the traces named on its command line.
//
// Borrowed trace strings live in the step arena and expire when the step ends.
// Nothing here retains them: strings are only decoded into enum values or
// compared. A divergence reports field names and values of enumerations and
// counters, never prompt, path or environment text (the model has none).

import "core:fmt"
import "core:mem"
import "core:os"
import "core:reflect"
import q "../../../vendor/raven/quint-odin"
import agent "../../../vendor/miko/agent"
import adapter ".."

STATE_VARS := [?]string {
	"inp", "phase", "cause", "auth", "admission", "admitted", "held", "everHeld", "opened",
	"promptOk", "closeRan", "violation", "innerErr", "closeErr", "coreErr", "attempts", "stop",
	"resBytes", "resCap", "resUtf8", "reason", "faults", "opens", "prompts", "closes", "events",
	"late", "delivered", "bytes", "maxBytes", "maxEvents", "evidence", "turnCompleted",
	"cleanupFailed", "planTools", "planPerm", "deadlineLegal",
}
INP_FIELDS := [?]string{"op", "rq", "authIn", "maxB", "maxE", "kind", "flag", "evKind", "evBytes", "core"}
RQ_FIELDS := [?]string {
	"drv", "id", "mismatch", "route", "perm", "grant", "tools", "feat", "prompt", "model", "exe",
	"wd", "env", "lim", "cancel",
}
CORE_FIELDS := [?]string{"err", "attempts", "stop", "bytes", "cap", "utf8"}

// Fixed launch material for the admission requests of the model.
ENV_A := [?]agent.Env_Entry{{"PATH", "/usr/bin"}, {"HOME", "/home/u"}}
ENV_B := [?]agent.Env_Entry{{"FOO", "x"}, {"HOME", "/home/u"}}
ENV_C := [?]agent.Env_Entry{{"PATH", "/usr/bin"}, {"PATH", "/bin"}, {"HOME", "/home/u"}}
ENV_D := [?]agent.Env_Entry{{"HOME", "relative"}}

State :: struct {
	m:          adapter.Machine,
	auth:       adapter.Authorization,
	plan_tools: agent.Tool_Policy,
	plan_perm:  agent.Permission_Mode,
	// S10 observed on the production machine: true while every deadline latched
	// since init was latched by a legal transition (see deadline_latch_legal).
	deadline_legal: bool,
}

Rq :: struct {
	drv, id, mismatch, route, perm, grant, tools, feat, prompt, model, exe, wd, env, lim: i64,
	cancel:                                                                              bool,
}

Core_In :: struct {
	err:      string,
	attempts: i64,
	stop:     string,
	bytes:    i64,
	cap:      i64,
	utf8:     bool,
}

Action :: struct {
	op:       string,
	rq:       Rq,
	auth_in:  string,
	max_b:    i64,
	max_e:    i64,
	kind:     string,
	flag:     bool,
	ev_kind:  string,
	ev_bytes: i64,
	core:     Core_In,
}

Expected :: struct {
	phase, cause, auth, admission:                                         string,
	admitted, held, ever_held, opened, prompt_ok, close_ran, violation:    bool,
	inner_err, close_err, core_err:                                        string,
	attempts:                                                              i64,
	stop:                                                                  string,
	res_bytes, res_cap:                                                    i64,
	res_utf8:                                                              bool,
	reason:                                                                string,
	faults, opens, prompts, closes, events, late, delivered, bytes:        i64,
	max_bytes, max_events:                                                 i64,
	evidence:                                                              []string,
	turn_completed, cleanup_failed:                                        bool,
	plan_tools, plan_perm:                                                 string,
	deadline_legal:                                                        bool,
}

// --- decoding ---------------------------------------------------------------------

get_int :: proc(r: q.Record, name: string) -> (v: i64, err: q.Decode_Error) {
	n, e := q.expect_int(q.field_value(r, name), i64)
	if e != nil {
		return 0, q.in_field(e, name)
	}
	return n, nil
}

get_str :: proc(r: q.Record, name: string) -> (v: string, err: q.Decode_Error) {
	s, e := q.expect_string(q.field_value(r, name))
	if e != nil {
		return "", q.in_field(e, name)
	}
	return s, nil
}

get_bool :: proc(r: q.Record, name: string) -> (v: bool, err: q.Decode_Error) {
	b, e := q.expect_bool(q.field_value(r, name))
	if e != nil {
		return false, q.in_field(e, name)
	}
	return b, nil
}

get_record :: proc(r: q.Record, name: string) -> (v: q.Record, err: q.Decode_Error) {
	rec, e := q.expect_record(q.field_value(r, name))
	if e != nil {
		return nil, q.in_field(e, name)
	}
	return rec, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := get_record(row, "inp") or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	act.op = get_str(inp, "op") or_return
	act.auth_in = get_str(inp, "authIn") or_return
	act.max_b = get_int(inp, "maxB") or_return
	act.max_e = get_int(inp, "maxE") or_return
	act.kind = get_str(inp, "kind") or_return
	act.flag = get_bool(inp, "flag") or_return
	act.ev_kind = get_str(inp, "evKind") or_return
	act.ev_bytes = get_int(inp, "evBytes") or_return

	rq := get_record(inp, "rq") or_return
	q.require_exact_fields(rq, RQ_FIELDS[:]) or_return
	act.rq.drv = get_int(rq, "drv") or_return
	act.rq.id = get_int(rq, "id") or_return
	act.rq.mismatch = get_int(rq, "mismatch") or_return
	act.rq.route = get_int(rq, "route") or_return
	act.rq.perm = get_int(rq, "perm") or_return
	act.rq.grant = get_int(rq, "grant") or_return
	act.rq.tools = get_int(rq, "tools") or_return
	act.rq.feat = get_int(rq, "feat") or_return
	act.rq.prompt = get_int(rq, "prompt") or_return
	act.rq.model = get_int(rq, "model") or_return
	act.rq.exe = get_int(rq, "exe") or_return
	act.rq.wd = get_int(rq, "wd") or_return
	act.rq.env = get_int(rq, "env") or_return
	act.rq.lim = get_int(rq, "lim") or_return
	act.rq.cancel = get_bool(rq, "cancel") or_return

	core := get_record(inp, "core") or_return
	q.require_exact_fields(core, CORE_FIELDS[:]) or_return
	act.core.err = get_str(core, "err") or_return
	act.core.attempts = get_int(core, "attempts") or_return
	act.core.stop = get_str(core, "stop") or_return
	act.core.bytes = get_int(core, "bytes") or_return
	act.core.cap = get_int(core, "cap") or_return
	act.core.utf8 = get_bool(core, "utf8") or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	e.phase = get_str(row, "phase") or_return
	e.cause = get_str(row, "cause") or_return
	e.auth = get_str(row, "auth") or_return
	e.admission = get_str(row, "admission") or_return
	e.admitted = get_bool(row, "admitted") or_return
	e.held = get_bool(row, "held") or_return
	e.ever_held = get_bool(row, "everHeld") or_return
	e.opened = get_bool(row, "opened") or_return
	e.prompt_ok = get_bool(row, "promptOk") or_return
	e.close_ran = get_bool(row, "closeRan") or_return
	e.violation = get_bool(row, "violation") or_return
	e.inner_err = get_str(row, "innerErr") or_return
	e.close_err = get_str(row, "closeErr") or_return
	e.core_err = get_str(row, "coreErr") or_return
	e.attempts = get_int(row, "attempts") or_return
	e.stop = get_str(row, "stop") or_return
	e.res_bytes = get_int(row, "resBytes") or_return
	e.res_cap = get_int(row, "resCap") or_return
	e.res_utf8 = get_bool(row, "resUtf8") or_return
	e.reason = get_str(row, "reason") or_return
	e.faults = get_int(row, "faults") or_return
	e.opens = get_int(row, "opens") or_return
	e.prompts = get_int(row, "prompts") or_return
	e.closes = get_int(row, "closes") or_return
	e.events = get_int(row, "events") or_return
	e.late = get_int(row, "late") or_return
	e.delivered = get_int(row, "delivered") or_return
	e.bytes = get_int(row, "bytes") or_return
	e.max_bytes = get_int(row, "maxBytes") or_return
	e.max_events = get_int(row, "maxEvents") or_return
	e.turn_completed = get_bool(row, "turnCompleted") or_return
	e.cleanup_failed = get_bool(row, "cleanupFailed") or_return
	e.plan_tools = get_str(row, "planTools") or_return
	e.plan_perm = get_str(row, "planPerm") or_return
	e.deadline_legal = get_bool(row, "deadlineLegal") or_return

	set := q.expect_set(q.field_value(row, "evidence")) or_return
	e.evidence = q.alloc_slice(string, len(set), a) or_return
	for entry, k in set {
		e.evidence[k] = q.expect_string(entry) or_return
	}
	return
}

// --- admission requests -----------------------------------------------------------

stub_open :: proc(
	ctx: rawptr,
	config: agent.Session_Config,
	cancel: agent.Cancel,
	scratch: mem.Allocator,
) -> (
	handle: rawptr,
	err: agent.Agent_Error,
) {
	return nil, {}
}

stub_prompt :: proc(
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
	return {}, {}
}

stub_close :: proc(handle: rawptr, scratch: mem.Allocator) -> agent.Agent_Error {
	return {}
}

flag_cancel :: proc(ctx: rawptr) -> bool {
	return (^bool)(ctx)^
}

base_identity :: proc() -> adapter.Step_Identity {
	return adapter.Step_Identity{
		workflow_execution_id = "wf",
		step_id               = "step",
		node_id               = "node",
		execution_index       = 1,
	}
}

prompt_of :: proc(code: i64) -> string {
	switch code {
	case 1:  return " \t\n"
	case 2:  return " 　"
	case 3:  return "a\x00b"
	}
	return "hello"
}

env_of :: proc(code: i64) -> []agent.Env_Entry {
	switch code {
	case 1:  return ENV_B[:]
	case 2:  return ENV_C[:]
	case 3:  return ENV_D[:]
	}
	return ENV_A[:]
}

// The production request equivalent to one model request. Pure data.
build_request :: proc(rq: Rq) -> (step: adapter.Step, auth: adapter.Authorization, launch: adapter.Launch, limits: adapter.Limits, driver: agent.Driver) {
	// The legacy model uses 2 for an unsupported route; Codex now occupies 2.
	route_code := u8(rq.route)
	if route_code == 2 { route_code = 255 }
	route := adapter.Route(route_code)
	step = adapter.Step {
		identity   = base_identity(),
		route      = route,
		permission = adapter.Permission(u8(rq.perm)),
		prompt     = prompt_of(rq.prompt),
		tools      = agent.Tool_Policy(u8(rq.tools)),
	}
	if rq.id != 0 {
		step.identity.step_id = ""
	}
	if rq.feat != 0 {
		step.requested = {.Mcp}
	}
	if rq.model != 0 {
		step.model = "-bad"
	}
	auth = adapter.Authorization {
		identity   = base_identity(),
		route      = route,
		permission = adapter.Permission(u8(rq.grant)),
		state      = .Fresh,
	}
	if rq.mismatch != 0 {
		auth.identity.node_id = "other"
	}
	launch = adapter.Launch{executable = "/bin/claude", working_dir = "/tmp", env = env_of(rq.env)}
	if rq.exe != 0 {
		launch.executable = "claude"
	}
	if rq.wd != 0 {
		launch.working_dir = "tmp"
	}
	if rq.lim != 0 {
		limits = adapter.Limits{max_result_bytes = 10, max_stream_bytes = 19}
	}
	driver = agent.Driver{open = stub_open, prompt = stub_prompt, close = stub_close}
	if rq.drv != 0 {
		driver.open = nil
	}
	return
}

// --- applying operations ----------------------------------------------------------

do_init :: proc(s: ^State, a: Action) -> bool {
	auth_state, auth_ok := reflect.enum_from_name(adapter.Auth_State, a.auth_in)
	if !auth_ok || a.max_b < 0 || a.max_e < 0 || a.max_e > i64(max(u32)) {
		return false
	}
	s^ = State{}
	s.deadline_legal = true
	s.m = adapter.machine_init(u64(a.max_b), u32(a.max_e))
	s.auth = adapter.authorize(base_identity(), .Claude_Code, .Deny_All)
	s.auth.state = auth_state
	step, _, launch, _, _ := build_request(Rq{route = 1, perm = 1, grant = 1})
	record_plan(s, step, launch)
	return true
}

// The plan is built on every request, admitted or not (S8).
record_plan :: proc(s: ^State, step: adapter.Step, launch: adapter.Launch) {
	cfg := adapter.make_session_config(step, launch)
	s.plan_tools = cfg.tool_policy
	s.plan_perm = cfg.permissions
}

do_admit :: proc(s: ^State, a: Action) -> bool {
	step, auth, launch, limits, driver := build_request(a.rq)
	cancel_flag := a.rq.cancel
	cancel := agent.Cancel{ctx = &cancel_flag, requested = flag_cancel}
	preflight := adapter.Reason.None
	if s.auth.state == .Fresh {
		preflight = adapter.admission_reason(driver, step, &auth, launch, limits, cancel)
	}
	_ = adapter.machine_admit(&s.m, &s.auth.state, preflight)
	record_plan(s, step, launch)
	return true
}

apply :: proc(s: ^State, a: Action) -> bool {
	m := &s.m
	switch a.op {
	case "init", "restart":
		return do_init(s, a)
	case "check":
		return true
	case "admit":
		return do_admit(s, a)
	case "hostCancel":
		adapter.machine_cancel(m, .Host_Cancel)
	case "delivered":
		adapter.machine_delivered(m, a.flag)
	case "clock":
		adapter.machine_clock(m, a.flag)
	case "openStart":
		_ = adapter.machine_open_start(m)
	case "openDone":
		kind, ok := reflect.enum_from_name(agent.Error_Kind, a.kind)
		if !ok { return false }
		adapter.machine_open_done(m, kind)
	case "promptStart":
		_ = adapter.machine_prompt_start(m)
	case "event":
		ev, ok := reflect.enum_from_name(agent.Event_Kind, a.ev_kind)
		if !ok || a.ev_bytes < 0 { return false }
		_ = adapter.machine_event(m, ev, u64(a.ev_bytes))
	case "promptDone":
		kind, ok := reflect.enum_from_name(agent.Error_Kind, a.kind)
		if !ok { return false }
		adapter.machine_prompt_done(m, kind, a.flag)
	case "leak":
		adapter.machine_leak(m)
	case "closeStart":
		_ = adapter.machine_close_start(m)
	case "closeDone":
		kind, ok := reflect.enum_from_name(agent.Error_Kind, a.kind)
		if !ok { return false }
		adapter.machine_close_done(m, kind)
	case "finish":
		err_kind, ok_err := reflect.enum_from_name(agent.Error_Kind, a.core.err)
		stop, ok_stop := reflect.enum_from_name(adapter.Stop_Class, a.core.stop)
		if !ok_err || !ok_stop || a.core.attempts < 0 || a.core.bytes < 0 || a.core.cap < 0 {
			return false
		}
		report := adapter.Core_Report {
			err_kind     = err_kind,
			attempts     = u32(a.core.attempts),
			stop         = stop,
			result_bytes = u64(a.core.bytes),
			result_cap   = u64(a.core.cap),
			result_utf8  = a.core.utf8,
		}
		_ = adapter.machine_finish(m, &s.auth.state, report)
	case:
		return false
	}
	return true
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != "init" {
		return false
	}
	return do_init(s, a)
}

// The live window of S10, stated here from the design rather than read from the
// production procedure: Admitted, Opening, Ready, Prompting.
deadline_window :: proc(p: adapter.Phase) -> bool {
	return p == .Admitted || p == .Opening || p == .Ready || p == .Prompting
}

// S10 on production values. A deadline is NEWLY latched only by a clock tick
// inside the live window before any successful prompt, or by the return of a
// failed prompt. `before` is the machine before the operation, `after` is the
// production result. A deadline that was already latched may coexist with a
// later successful return.
deadline_latch_legal :: proc(before, after: adapter.Machine, a: Action) -> bool {
	if !(before.cause == .None && after.cause == .Deadline) {
		return true
	}
	switch a.op {
	case "clock":
		return deadline_window(before.phase) && !before.prompt_ok
	case "promptDone":
		return before.phase == .Prompting && a.kind != "None"
	}
	return false
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	before := s.m
	ok := apply(s, a)
	if a.op == "init" || a.op == "restart" {
		return ok
	}
	s.deadline_legal = s.deadline_legal && deadline_latch_legal(before, s.m, a)
	return ok
}

// --- comparison -------------------------------------------------------------------

name :: proc(v: $T) -> string {
	return fmt.tprintf("%v", v)
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	m := &s.m
	c := m.counts

	reason := "Pending"
	if m.phase == .Done {
		reason = name(m.reason)
	}
	bits := make([dynamic]string, context.temp_allocator)
	for ev in adapter.Evidence {
		if ev in adapter.machine_evidence(m) {
			append(&bits, name(ev))
		}
	}

	ok := q.check_field(diffs, "phase", e.phase, name(m.phase))
	ok = q.check_field(diffs, "cause", e.cause, name(m.cause)) && ok
	ok = q.check_field(diffs, "auth", e.auth, name(s.auth.state)) && ok
	ok = q.check_field(diffs, "admission", e.admission, name(m.admission)) && ok
	ok = q.check_field(diffs, "admitted", e.admitted, m.admitted) && ok
	ok = q.check_field(diffs, "held", e.held, m.held) && ok
	ok = q.check_field(diffs, "everHeld", e.ever_held, m.ever_held) && ok
	ok = q.check_field(diffs, "opened", e.opened, m.opened) && ok
	ok = q.check_field(diffs, "promptOk", e.prompt_ok, m.prompt_ok) && ok
	ok = q.check_field(diffs, "closeRan", e.close_ran, m.close_ran) && ok
	ok = q.check_field(diffs, "violation", e.violation, m.violation) && ok
	ok = q.check_field(diffs, "innerErr", e.inner_err, name(m.inner_err)) && ok
	ok = q.check_field(diffs, "closeErr", e.close_err, name(m.close_err)) && ok
	ok = q.check_field(diffs, "coreErr", e.core_err, name(m.core.err_kind)) && ok
	ok = q.check_field(diffs, "attempts", e.attempts, i64(m.core.attempts)) && ok
	ok = q.check_field(diffs, "stop", e.stop, name(m.core.stop)) && ok
	ok = q.check_field(diffs, "resBytes", e.res_bytes, i64(m.core.result_bytes)) && ok
	ok = q.check_field(diffs, "resCap", e.res_cap, i64(m.core.result_cap)) && ok
	ok = q.check_field(diffs, "resUtf8", e.res_utf8, m.core.result_utf8) && ok
	ok = q.check_field(diffs, "reason", e.reason, reason) && ok
	ok = q.check_field(diffs, "faults", e.faults, i64(m.faults)) && ok
	ok = q.check_field(diffs, "opens", e.opens, i64(c.opens)) && ok
	ok = q.check_field(diffs, "prompts", e.prompts, i64(c.prompts)) && ok
	ok = q.check_field(diffs, "closes", e.closes, i64(c.closes)) && ok
	ok = q.check_field(diffs, "events", e.events, i64(c.events)) && ok
	ok = q.check_field(diffs, "late", e.late, i64(c.late_events)) && ok
	ok = q.check_field(diffs, "delivered", e.delivered, i64(c.delivered)) && ok
	ok = q.check_field(diffs, "bytes", e.bytes, i64(c.stream_bytes)) && ok
	ok = q.check_field(diffs, "maxBytes", e.max_bytes, i64(m.max_stream_bytes)) && ok
	ok = q.check_field(diffs, "maxEvents", e.max_events, i64(m.max_events)) && ok
	ok = q.check_set(diffs, "evidence", e.evidence, bits[:]) && ok
	ok = q.check_field(diffs, "turnCompleted", e.turn_completed, adapter.machine_turn_completed(m)) && ok
	ok = q.check_field(diffs, "cleanupFailed", e.cleanup_failed, adapter.machine_cleanup_failed(m)) && ok
	ok = q.check_field(diffs, "planTools", e.plan_tools, name(s.plan_tools)) && ok
	ok = q.check_field(diffs, "planPerm", e.plan_perm, name(s.plan_perm)) && ok
	ok = q.check_field(diffs, "deadlineLegal", e.deadline_legal, s.deadline_legal) && ok
	// The production invariant must hold after every step as well.
	ok = q.check_field(diffs, "machine_safe", true, adapter.machine_safe(m)) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "adapter",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
