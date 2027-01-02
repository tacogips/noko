package main

// ITF replay runner for odin/adapter/acp.qnt.
//
// Each trace row is decoded twice: once into the operation and its inputs, and
// once into the expected observables. The operation runs through the production
// procedures (admission_reason with the ACP entry enabled, machine_admit, the
// open/prompt/close transitions, machine_finish and acp_flags) on a State that
// this runner owns. Actual observables are read only from that State. No
// expected field is ever copied into it. Miko's exposure evidence is the recorded
// input `flag` of promptDone. A divergence reports field names and values of
// enumerations and counters, never text from a request.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:reflect"
import q "../../../vendor/raven/quint-odin"
import agent "../../../vendor/miko/agent"
import adapter ".."

STATE_VARS := [?]string {
	"inp", "phase", "auth", "admission", "cause", "held", "promptOk", "innerErr", "promptKind",
	"promptUnknown", "closeErr", "closeRan", "stop", "reason", "opens", "prompts", "closes",
	"unknown", "retrySafe", "published",
}
INP_FIELDS := [?]string{"op", "rq", "kind", "flag", "stop", "authIn"}

NEON :: "gemini-4-neon"

State :: struct {
	m:              adapter.Machine,
	auth:           adapter.Authorization,
	prompt_kind:    agent.Error_Kind,
	prompt_unknown: bool,
	unknown:        bool,
	retry_safe:     bool,
}

Action :: struct {
	op:      string,
	rq:      i64,
	kind:    string,
	flag:    bool,
	stop:    string,
	auth_in: string,
}

Expected :: struct {
	phase, auth, admission, cause:     string,
	held, prompt_ok:                   bool,
	inner_err, prompt_kind:            string,
	prompt_unknown:                    bool,
	close_err:                         string,
	close_ran:                         bool,
	stop, reason:                      string,
	opens, prompts, closes:            i64,
	unknown, retry_safe, published:    bool,
}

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
	act.rq = get_int(inp, "rq") or_return
	act.kind = get_str(inp, "kind") or_return
	act.flag = get_bool(inp, "flag") or_return
	act.stop = get_str(inp, "stop") or_return
	act.auth_in = get_str(inp, "authIn") or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	e.phase = get_str(row, "phase") or_return
	e.auth = get_str(row, "auth") or_return
	e.admission = get_str(row, "admission") or_return
	e.cause = get_str(row, "cause") or_return
	e.held = get_bool(row, "held") or_return
	e.prompt_ok = get_bool(row, "promptOk") or_return
	e.inner_err = get_str(row, "innerErr") or_return
	e.prompt_kind = get_str(row, "promptKind") or_return
	e.prompt_unknown = get_bool(row, "promptUnknown") or_return
	e.close_err = get_str(row, "closeErr") or_return
	e.close_ran = get_bool(row, "closeRan") or_return
	e.stop = get_str(row, "stop") or_return
	e.reason = get_str(row, "reason") or_return
	e.opens = get_int(row, "opens") or_return
	e.prompts = get_int(row, "prompts") or_return
	e.closes = get_int(row, "closes") or_return
	e.unknown = get_bool(row, "unknown") or_return
	e.retry_safe = get_bool(row, "retrySafe") or_return
	e.published = get_bool(row, "published") or_return
	return
}

base_identity :: proc() -> adapter.Step_Identity {
	return adapter.Step_Identity{
		workflow_execution_id = "wf",
		step_id               = "step",
		node_id               = "node",
		execution_index       = 1,
	}
}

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

always_cancel :: proc(ctx: rawptr) -> bool {
	return true
}

// The production ACP request equivalent to one model request code. Pure data.
do_admit :: proc(s: ^State, code: i64) -> bool {
	step := adapter.Step {
		identity   = base_identity(),
		route      = .Antigravity,
		permission = .Deny_All,
		model      = NEON,
		prompt     = "hello",
	}
	auth := adapter.authorize_antigravity(base_identity(), NEON)
	launch := adapter.Launch{executable = "/opt/bin/agy", working_dir = "/work/a", scratch_root = "/scratch/s"}
	driver := agent.Driver{open = stub_open, prompt = stub_prompt, close = stub_close}
	cancel := agent.Cancel{}
	acp := true
	env := [?]agent.Env_Entry{{"HOME", "/home/u"}}
	switch code {
	case 0:
	case 1:
		step.model = ""
		auth.model_grant = ""
	case 2:
		auth.model_grant = "other-model"
	case 3:
		step.effort = .Medium
	case 4:
		step.system_prompt = "system"
	case 5:
		launch.env = env[:]
	case 6:
		launch.scratch_root = "scratch"
	case 7:
		launch.scratch_root = "/work/a/inner"
	case 8:
		launch.executable = "/opt/bin/tool"
	case 9:
		acp = false
	case 10:
		step.route = .Claude_Code
		auth.route = .Claude_Code
		launch = adapter.Launch{executable = "/bin/claude", working_dir = "/tmp", env = env[:]}
	case 11:
		cancel = agent.Cancel{requested = always_cancel}
	case 12:
		step.tools = .WebSearch
	case:
		return false
	}
	preflight := adapter.Reason.None
	if s.auth.state == .Fresh {
		preflight = adapter.admission_reason(driver, step, &auth, launch, adapter.Limits{}, cancel, acp)
	}
	_ = adapter.machine_admit(&s.m, &s.auth.state, preflight)
	return true
}

do_init :: proc(s: ^State, a: Action) -> bool {
	state, ok := reflect.enum_from_name(adapter.Auth_State, a.auth_in)
	if !ok {
		return false
	}
	s^ = State{}
	s.m = adapter.machine_init(64, 4)
	s.auth = adapter.authorize_antigravity(base_identity(), NEON)
	s.auth.state = state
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
		return do_admit(s, a.rq)
	case "hostCancel":
		adapter.machine_cancel(m, .Host_Cancel)
	case "openStart":
		_ = adapter.machine_open_start(m)
	case "openDone":
		kind, ok := reflect.enum_from_name(agent.Error_Kind, a.kind)
		if !ok { return false }
		adapter.machine_open_done(m, kind)
	case "promptStart":
		_ = adapter.machine_prompt_start(m)
	case "promptDone":
		kind, ok := reflect.enum_from_name(agent.Error_Kind, a.kind)
		if !ok { return false }
		s.prompt_kind = kind
		s.prompt_unknown = a.flag
		adapter.machine_prompt_done(m, kind, false)
	case "closeStart":
		_ = adapter.machine_close_start(m)
	case "closeDone":
		kind, ok := reflect.enum_from_name(agent.Error_Kind, a.kind)
		if !ok { return false }
		adapter.machine_close_done(m, kind)
	case "finish":
		stop, ok := reflect.enum_from_name(adapter.Stop_Class, a.stop)
		if !ok { return false }
		report := adapter.Core_Report {
			err_kind     = .None,
			attempts     = 1,
			stop         = stop,
			result_bytes = 5,
			result_cap   = 100,
			result_utf8  = true,
		}
		reason := adapter.machine_finish(m, &s.auth.state, report)
		s.unknown, s.retry_safe = adapter.acp_flags(reason, m.counts.prompts, s.prompt_kind, s.prompt_unknown, false)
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

apply_step :: proc(s: ^State, a: Action) -> bool {
	return apply(s, a)
}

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
	published := m.phase == .Done && m.reason == .None

	ok := q.check_field(diffs, "phase", e.phase, name(m.phase))
	ok = q.check_field(diffs, "auth", e.auth, name(s.auth.state)) && ok
	ok = q.check_field(diffs, "admission", e.admission, name(m.admission)) && ok
	ok = q.check_field(diffs, "cause", e.cause, name(m.cause)) && ok
	ok = q.check_field(diffs, "held", e.held, m.held) && ok
	ok = q.check_field(diffs, "promptOk", e.prompt_ok, m.prompt_ok) && ok
	ok = q.check_field(diffs, "innerErr", e.inner_err, name(m.inner_err)) && ok
	ok = q.check_field(diffs, "promptKind", e.prompt_kind, name(s.prompt_kind)) && ok
	ok = q.check_field(diffs, "promptUnknown", e.prompt_unknown, s.prompt_unknown) && ok
	ok = q.check_field(diffs, "closeErr", e.close_err, name(m.close_err)) && ok
	ok = q.check_field(diffs, "closeRan", e.close_ran, m.close_ran) && ok
	ok = q.check_field(diffs, "stop", e.stop, name(m.core.stop)) && ok
	ok = q.check_field(diffs, "reason", e.reason, reason) && ok
	ok = q.check_field(diffs, "opens", e.opens, i64(c.opens)) && ok
	ok = q.check_field(diffs, "prompts", e.prompts, i64(c.prompts)) && ok
	ok = q.check_field(diffs, "closes", e.closes, i64(c.closes)) && ok
	ok = q.check_field(diffs, "unknown", e.unknown, s.unknown) && ok
	ok = q.check_field(diffs, "retrySafe", e.retry_safe, s.retry_safe) && ok
	ok = q.check_field(diffs, "published", e.published, published) && ok
	// The production invariant and the zero-fault discipline hold after every step.
	ok = q.check_field(diffs, "machine_safe", true, adapter.machine_safe(m)) && ok
	ok = q.check_field(diffs, "faults", i64(0), i64(m.faults)) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "acp",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
