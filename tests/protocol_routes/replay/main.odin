package main

// Replays Route.qnt traces through the production adapter decisions. Nothing is
// computed from the expected side: each step rebuilds a real Authorization with
// authorize_protocol and asks plan_protocol, machine_admit and acp_flags, using
// only the recorded input, then compares every observable.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"

import q "../../../vendor/raven/quint-odin"
import adapter "../../../odin/adapter"
import agent "../../../vendor/miko/agent"

Input :: struct {
	route, grant_route, model, grant_model, permission, tools, effort: string,
	feature, prompt:                                                   bool,
	paths:                                                             string,
	env, limits, cancelled, fresh:                                     bool,
	kind:                                                              string,
}

Action :: struct {
	op:    string,
	input: Input,
}

Observed :: struct {
	phase, decision, reason, vendor, driver, model: string,
	dispatches:                                     int,
	exposed, unknown:                               bool,
}

// Every string the state keeps across steps lives in a bounded inline slot with
// an explicit length. Nothing borrows from the authorization released inside
// admit, from context.temp_allocator, or from the per-step decode arena, and
// there is no heap storage to leak. State is replayed in place and never copied
// by value across steps, so the slices stay valid until it goes away.
SLOT_BYTES :: adapter.MAX_MODEL_BYTES

Slot :: struct {
	buf: [SLOT_BYTES]u8,
	n:   int,
}

State :: struct {
	actual:                        Observed,
	vendor, driver, model, reason: Slot,
}

// Copies s into the slot; false (slot cleared) when it cannot fit whole.
slot_set :: proc(slot: ^Slot, s: string) -> (string, bool) {
	slot.n = 0
	if len(s) > len(slot.buf) {
		return "", false
	}
	copy(slot.buf[:len(s)], s)
	slot.n = len(s)
	return string(slot.buf[:slot.n]), true
}

// Zeroes every lasting string so a stale view can never read old bytes.
state_clear :: proc(s: ^State) {
	s.actual = Observed{}
	s.vendor, s.driver, s.model, s.reason = {}, {}, {}, {}
}

// Printable ASCII only: control bytes, backslashes, quotes and every byte >= 0x80
// become \xHH, so untrusted bytes can never reach a log or terminal raw.
escape :: proc(s: string) -> string {
	b: strings.Builder
	strings.builder_init(&b, context.temp_allocator)
	for c in transmute([]u8)s {
		if c >= 0x20 && c < 0x7f && c != '\\' && c != '"' {
			strings.write_byte(&b, c)
		} else {
			fmt.sbprintf(&b, "\\x%02x", c)
		}
	}
	return strings.to_string(b)
}

// Churns the allocators the way a later step would: temp and heap blocks are
// taken and poisoned, so a dangling view shows up as a changed value instead of
// passing by luck.
churn :: proc() {
	for _ in 0 ..< 8 {
		t := make([]u8, 64, context.temp_allocator)
		for &c in t { c = 0xff }
		h := make([]u8, 64)
		for &c in h { c = 0xfe }
		delete(h)
	}
}

FIELDS := [?]string{"input", "op", "phase", "decision", "reason", "vendor", "driver", "model", "dispatches", "exposed", "unknown"}
INPUT_FIELDS := [?]string{
	"route", "grant_route", "model", "grant_model", "permission", "tools", "effort", "feature", "prompt", "paths",
	"env", "limits", "cancelled", "fresh", "kind",
}

str :: proc(r: q.Record, key: string) -> (string, q.Decode_Error) {
	return q.expect_string(q.field_value(r, key))
}

boolean :: proc(r: q.Record, key: string) -> (bool, q.Decode_Error) {
	return q.expect_bool(q.field_value(r, key))
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (x: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, FIELDS[:]) or_return
	x.op = str(row, "op") or_return
	r := q.expect_record(q.field_value(row, "input")) or_return
	q.require_exact_fields(r, INPUT_FIELDS[:]) or_return
	x.input.route = str(r, "route") or_return
	x.input.grant_route = str(r, "grant_route") or_return
	x.input.model = str(r, "model") or_return
	x.input.grant_model = str(r, "grant_model") or_return
	x.input.permission = str(r, "permission") or_return
	x.input.tools = str(r, "tools") or_return
	x.input.effort = str(r, "effort") or_return
	x.input.feature = boolean(r, "feature") or_return
	x.input.prompt = boolean(r, "prompt") or_return
	x.input.paths = str(r, "paths") or_return
	x.input.env = boolean(r, "env") or_return
	x.input.limits = boolean(r, "limits") or_return
	x.input.cancelled = boolean(r, "cancelled") or_return
	x.input.fresh = boolean(r, "fresh") or_return
	x.input.kind = str(r, "kind") or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (x: Observed, err: q.Decode_Error) {
	x.phase = str(row, "phase") or_return
	x.decision = str(row, "decision") or_return
	x.reason = str(row, "reason") or_return
	x.vendor = str(row, "vendor") or_return
	x.driver = str(row, "driver") or_return
	x.model = str(row, "model") or_return
	x.dispatches = q.expect_int(q.field_value(row, "dispatches"), int) or_return
	x.exposed = boolean(row, "exposed") or_return
	x.unknown = boolean(row, "unknown") or_return
	return
}

init :: proc(s: ^State, x: Action) -> bool {
	if x.op != "init" {
		return false
	}
	state_clear(s)
	s.actual = Observed{phase = "idle"}
	return true
}

cleanup :: proc(s: ^State) {
	state_clear(s)
}

// Names are the production enum spelling, lowercased, so no table can drift.
// The temporary text is copied into the slot before it goes away.
lower_into :: proc(slot: ^Slot, v: $T) -> (string, bool) {
	return slot_set(slot, strings.to_lower(fmt.tprintf("%v", v), context.temp_allocator))
}

cancel_flag: bool

cancel_now :: proc(ctx: rawptr) -> bool {
	return (^bool)(ctx)^
}

paths_of :: proc(kind: string) -> (exe, work, scratch: string) {
	exe, work, scratch = "/odin/launcher", "/odin/work", "/odin/scratch"
	switch kind {
	case "exe_inside":   exe = "/odin/work/launcher"
	case "exe_relative": exe = "launcher"
	case "dirs_overlap": scratch = "/odin/work/scratch"
	case "dir_relative": work = "work"
	}
	return
}

admit :: proc(s: ^State, i: Input) -> bool {
	route, route_known := adapter.parse_protocol_profile(i.route)
	if !route_known {
		if i.route != "claude" {
			return false
		}
		route = .Claude_Code
	}
	grant_route, grant_known := adapter.parse_protocol_profile(i.grant_route)
	if !grant_known {
		return false
	}
	exe, work, scratch := paths_of(i.paths)
	identity := adapter.Step_Identity{"replay", "step", "node", 1}
	auth, ok := adapter.authorize_protocol(identity, grant_route, exe, work, scratch, i.grant_model, context.allocator)
	if !ok {
		return false
	}
	defer adapter.free_protocol_authorization(&auth, context.allocator)
	if !i.fresh {
		auth.state = .Spent
	}

	permission := adapter.Permission.Deny_All
	switch i.permission {
	case "unspecified":
		permission = .Unspecified
	case "escalate":
		raw: u8 = 7
		permission = transmute(adapter.Permission)raw
	}
	tools := agent.Tool_Policy.NoTools
	if i.tools != "none" {
		tools = .WebSearch
	}
	effort := agent.Effort.Unset
	switch i.effort {
	case "none":   effort = .None
	case "medium": effort = .Medium
	}
	requested: bit_set[adapter.Feature;u16]
	if i.feature {
		requested = {.Mcp}
	}
	prompt := "hello" if i.prompt else "   "
	turn := adapter.Step {
		identity   = identity,
		route      = route,
		permission = permission,
		effort     = effort,
		model      = i.model,
		prompt     = prompt,
		tools      = tools,
		requested  = requested,
	}
	env_entries := [1]agent.Env_Entry{{"HOME", "/odin/home"}}
	launch := adapter.Launch{executable = exe, working_dir = work, scratch_root = scratch}
	if i.env {
		launch.env = env_entries[:]
	}
	limits := adapter.Limits{}
	if !i.limits {
		limits.deadline_ms = adapter.MAX_DEADLINE_MS + 1
	}
	cancel_flag = i.cancelled
	cancel := agent.Cancel{ctx = &cancel_flag, requested = cancel_now}

	m := adapter.machine_init(adapter.DEFAULT_STREAM_BYTES, adapter.DEFAULT_EVENTS)
	state := auth.state
	preflight := adapter.Reason.None
	plan: adapter.Protocol_Plan
	if state == .Fresh {
		plan = adapter.plan_protocol(turn, &auth, launch, limits, cancel)
		preflight = plan.reason
	}
	go := adapter.machine_admit(&m, &state, preflight)

	a := &s.actual
	a.decision, a.reason, a.vendor, a.driver, a.model = "refuse", "", "", "", ""
	s.vendor.n, s.driver.n, s.model.n, s.reason.n = 0, 0, 0, 0
	if go {
		// plan.model borrows from the authorization freed on return, and the
		// lowered names are temporaries: commit owned copies before returning.
		vendor, v_ok := lower_into(&s.vendor, plan.vendor)
		driver, d_ok := lower_into(&s.driver, plan.driver)
		model, m_ok := slot_set(&s.model, plan.model)
		if !(v_ok && d_ok && m_ok) {
			s.vendor.n, s.driver.n, s.model.n = 0, 0, 0
			return false
		}
		a.decision = "admit"
		a.vendor, a.driver, a.model = vendor, driver, model
		a.dispatches += 1
		if a.phase == "idle" {
			a.phase = "admitted"
		}
		return true
	}
	// A refusal names its admission reason; a consumed grant names the machine's.
	reason: string
	r_ok: bool
	if preflight != .None {
		reason, r_ok = lower_into(&s.reason, preflight)
	} else {
		reason, r_ok = lower_into(&s.reason, m.reason)
	}
	if !r_ok {
		s.reason.n = 0
		return false
	}
	a.reason = reason
	if a.phase == "idle" {
		a.phase = "refused"
	}
	return true
}

// The settlement decisions: the pure uncertainty rule the adapter applies to a
// finished protocol turn, driven with the facts each settlement kind implies.
settle :: proc(s: ^State, kind: string) -> bool {
	a := &s.actual
	if a.phase != "admitted" {
		return false
	}
	prompts: u32 = 1 if a.exposed else 0
	reason := adapter.Reason.None
	prompt_kind := agent.Error_Kind.None
	prompt_unknown := false
	switch kind {
	case "complete":
		if !a.exposed {
			return false
		}
	case "transport":
		reason, prompt_kind, prompt_unknown = .Transport_Failed, .Transport, a.exposed
	case "unverified":
		reason = .Unverified
	case "timeout":
		reason, prompt_kind, prompt_unknown = .Timed_Out, .Cancelled, a.exposed
	case "known_protocol":
		reason, prompt_kind = .Protocol_Failed, .Protocol
	case:
		return false
	}
	unknown, _ := adapter.acp_flags(reason, prompts, prompt_kind, prompt_unknown, false)
	a.unknown = unknown
	a.phase = "settled"
	return true
}

step :: proc(s: ^State, x: Action) -> bool {
	churn()
	defer churn()
	switch x.op {
	case "admit":
		if s.actual.phase != "idle" && x.input.fresh {
			return false
		}
		return admit(s, x.input)
	case "expose":
		if s.actual.phase != "admitted" || s.actual.exposed {
			return false
		}
		s.actual.exposed = true
		return true
	case "settle":
		return settle(s, x.input.kind)
	}
	return false
}

compare :: proc(s: ^State, e: Observed, diffs: ^[dynamic]q.Field_Diff) -> bool {
	a := s.actual
	// Strings are compared and reported escaped, so a mismatch names its field
	// without ever printing untrusted bytes raw.
	ok := q.check_field(diffs, "phase", escape(e.phase), escape(a.phase))
	ok = q.check_field(diffs, "decision", escape(e.decision), escape(a.decision)) && ok
	ok = q.check_field(diffs, "reason", escape(e.reason), escape(a.reason)) && ok
	ok = q.check_field(diffs, "vendor", escape(e.vendor), escape(a.vendor)) && ok
	ok = q.check_field(diffs, "driver", escape(e.driver), escape(a.driver)) && ok
	ok = q.check_field(diffs, "model", escape(e.model), escape(a.model)) && ok
	ok = q.check_field(diffs, "dispatches", e.dispatches, a.dispatches) && ok
	ok = q.check_field(diffs, "exposed", e.exposed, a.exposed) && ok
	ok = q.check_field(diffs, "unknown", e.unknown, a.unknown) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op
}

main :: proc() {
	os.exit(q.run_cli(q.Driver(State, Observed, Action){
		name            = "protocol-route",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = init,
		apply_step      = step,
		compare         = compare,
		cleanup         = cleanup,
		action_name     = action_name,
	}))
}
