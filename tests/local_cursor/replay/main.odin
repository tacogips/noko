package main

// Replays Route.qnt traces through the production decisions. Nothing is computed
// from the expected side. Each step rebuilds real values from the recorded input
// alone: aicli.decide selects the route, adapter.authorize_cursor and
// adapter.admission_reason with adapter.machine_admit admit, adapter.acp_flags
// settles uncertainty and the aicli machine decides stop and publication. Then
// every observable is compared.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"

import q "../../../vendor/raven/quint-odin"
import adapter "../../../odin/adapter"
import aicli "../../../odin/aicli"
import cliargs "../../../odin/cliargs"
import agent "../../../vendor/miko/agent"

Input :: struct {
	selector, step_route, model, grant_model, permission, tools: string,
	feature, trusted, prompt:                                    bool,
	paths:                                                       string,
	env, limits, cancelled, fresh, foreign_route:                bool,
	kind, write:                                                 string,
}

Action :: struct {
	op:    string,
	input: Input,
}

Observed :: struct {
	phase, route, stop, decision, reason, model, publication: string,
	dispatches:                                               int,
	exposed, unknown:                                         bool,
}

// Every string the state keeps across steps lives in a bounded inline slot with
// an explicit length, so nothing borrows from a released authorization or a
// temporary allocator. State is replayed in place and never copied across steps.
SLOT_BYTES :: adapter.MAX_MODEL_BYTES

Slot :: struct {
	buf: [SLOT_BYTES]u8,
	n:   int,
}

State :: struct {
	actual:                     Observed,
	machine:                    aicli.Machine,
	stop_slot, reason_slot, model_slot: Slot,
}

slot_set :: proc(slot: ^Slot, s: string) -> (string, bool) {
	slot.n = 0
	if len(s) > len(slot.buf) {
		return "", false
	}
	copy(slot.buf[:len(s)], s)
	slot.n = len(s)
	return string(slot.buf[:slot.n]), true
}

state_clear :: proc(s: ^State) {
	s.actual = Observed{}
	s.machine = {}
	s.stop_slot, s.reason_slot, s.model_slot = {}, {}, {}
}

// Printable ASCII only, so untrusted trace bytes never reach a log raw.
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

// Churns the allocators so a dangling view shows up as a changed value.
churn :: proc() {
	for _ in 0 ..< 8 {
		t := make([]u8, 64, context.temp_allocator)
		for &c in t { c = 0xff }
		h := make([]u8, 64)
		for &c in h { c = 0xfe }
		delete(h)
	}
}

FIELDS := [?]string{
	"input", "op", "phase", "route", "stop", "decision", "reason", "model", "dispatches", "exposed", "unknown",
	"publication",
}
INPUT_FIELDS := [?]string{
	"selector", "step_route", "model", "grant_model", "permission", "tools", "feature", "trusted", "prompt",
	"paths", "env", "limits", "cancelled", "fresh", "foreign", "kind", "write",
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
	x.input.selector = str(r, "selector") or_return
	x.input.step_route = str(r, "step_route") or_return
	x.input.model = str(r, "model") or_return
	x.input.grant_model = str(r, "grant_model") or_return
	x.input.permission = str(r, "permission") or_return
	x.input.tools = str(r, "tools") or_return
	x.input.feature = boolean(r, "feature") or_return
	x.input.trusted = boolean(r, "trusted") or_return
	x.input.prompt = boolean(r, "prompt") or_return
	x.input.paths = str(r, "paths") or_return
	x.input.env = boolean(r, "env") or_return
	x.input.limits = boolean(r, "limits") or_return
	x.input.cancelled = boolean(r, "cancelled") or_return
	x.input.fresh = boolean(r, "fresh") or_return
	x.input.foreign_route =boolean(r, "foreign") or_return
	x.input.kind = str(r, "kind") or_return
	x.input.write = str(r, "write") or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (x: Observed, err: q.Decode_Error) {
	x.phase = str(row, "phase") or_return
	x.route = str(row, "route") or_return
	x.stop = str(row, "stop") or_return
	x.decision = str(row, "decision") or_return
	x.reason = str(row, "reason") or_return
	x.model = str(row, "model") or_return
	x.publication = str(row, "publication") or_return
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
	s.actual = Observed{phase = "idle", route = "none", stop = "none", publication = "none"}
	return true
}

cleanup :: proc(s: ^State) {
	state_clear(s)
}

lower_into :: proc(slot: ^Slot, v: $T) -> (string, bool) {
	return slot_set(slot, strings.to_lower(fmt.tprintf("%v", v), context.temp_allocator))
}

// --- selection -------------------------------------------------------------------

// The real argv of each selector shape. Mixed shapes put a second route selector
// on the line, in either order. The strings are literals and stay valid.
argv_of :: proc(selector: string, out: []string) -> []string {
	n := 0
	put :: proc(out: []string, n: ^int, words: ..string) {
		for w in words {
			out[n^] = w
			n^ += 1
		}
	}
	cursor_tail :: proc(out: []string, n: ^int) {
		put(out, n, "--cursor", "/odin/launcher", "--trusted-profile", "--workdir", "/odin/work", "--home", "/odin/home")
		put(out, n, "--tmp-dir", "/odin/tmp", "--model", "gpt-5.5", "--grant-model", "gpt-5.5")
	}
	acp_tail :: proc(out: []string, n: ^int) {
		put(out, n, "--protocol", "cursor-acp", "--grant-launcher", "cursor-acp", "--executable", "/odin/launcher")
		put(out, n, "--workdir", "/odin/work", "--scratch-root", "/odin/scratch", "--model", "gpt-5.5", "--grant-model", "gpt-5.5")
	}
	put(out, &n, "ai", "run", "--authorize-launch")
	switch selector {
	case "cursor":
		cursor_tail(out, &n)
	case "cursor_acp":
		acp_tail(out, &n)
	case "mixed_cursor_acp":
		cursor_tail(out, &n)
		put(out, &n, "--protocol", "cursor-acp")
	case "mixed_acp_cursor":
		acp_tail(out, &n)
		put(out, &n, "--cursor", "/odin/launcher")
	case "mixed_claude":
		cursor_tail(out, &n)
		put(out, &n, "--claude", "/odin/launcher")
	case "tmp_stray":
		put(out, &n, "--claude", "/odin/launcher", "--workdir", "/odin/work", "--home", "/odin/home", "--tmp-dir", "/odin/tmp")
	case:
		return nil
	}
	put(out, &n, "--", "hello")
	return out[:n]
}

select_route :: proc(s: ^State, selector: string) -> bool {
	if s.actual.phase != "idle" {
		return false
	}
	words: [40]string
	argv := argv_of(selector, words[:])
	if argv == nil {
		return false
	}
	items: [aicli.RUN_ITEMS]cliargs.Item
	d := aicli.decide(argv, items[:])
	a := &s.actual
	a.route, a.stop = "none", "none"
	if d.kind == .Run {
		#partial switch d.request.route {
		case .Cursor:     a.route = "cursor"
		case .Cursor_Acp: a.route = "cursor_acp"
		case:             return false
		}
		a.phase = "selected"
		return true
	}
	stop, ok := lower_into(&s.stop_slot, d.stop)
	if !ok {
		return false
	}
	a.stop = stop
	a.phase = "refused"
	return true
}

// --- admission -------------------------------------------------------------------

dummy_open :: proc(ctx: rawptr, config: agent.Session_Config, cancel: agent.Cancel, scratch: mem.Allocator) -> (rawptr, agent.Agent_Error) {
	return nil, {}
}

dummy_prompt :: proc(handle: rawptr, input: agent.Turn_Input, attempt: u32, sink: agent.Event_Sink, cancel: agent.Cancel, scratch: mem.Allocator) -> (agent.Turn_Result, agent.Agent_Error) {
	return {}, {}
}

dummy_close :: proc(handle: rawptr, scratch: mem.Allocator) -> agent.Agent_Error {
	return {}
}

cancel_flag: bool

cancel_now :: proc(ctx: rawptr) -> bool {
	return (^bool)(ctx)^
}

paths_of :: proc(kind: string) -> (exe, work, home, tmp: string) {
	exe, work, home, tmp = "/odin/launcher", "/odin/work", "/odin/home", "/odin/tmp"
	switch kind {
	case "exe_inside":   exe = "/odin/work/launcher"
	case "exe_relative": exe = "launcher"
	case "dirs_overlap": tmp = "/odin/work/tmp"
	case "dir_relative": work = "work"
	}
	return
}

// A running host machine for one admitted turn, from the real decision of a
// valid Cursor command line.
start_machine :: proc(s: ^State) -> bool {
	words: [40]string
	argv := argv_of("cursor", words[:])
	items: [aicli.RUN_ITEMS]cliargs.Item
	d := aicli.decide(argv, items[:])
	if d.kind != .Run || d.request.route != .Cursor {
		return false
	}
	s.machine = aicli.machine_init()
	if !aicli.machine_decide(&s.machine, d) {
		return false
	}
	_, go := aicli.machine_dispatch(&s.machine, false, aicli.DEFAULT_DEADLINE_MS, 0)
	return go
}

admit :: proc(s: ^State, i: Input) -> bool {
	step_route := adapter.Route.Cursor
	switch i.step_route {
	case "cursor":
	case "cursor_acp": step_route = .Cursor_Acp
	case:              return false
	}
	exe, work, home, tmp := paths_of(i.paths)
	identity := adapter.Step_Identity{"replay", "step", "node", 1}
	auth, ok := adapter.authorize_cursor(identity, exe, work, home, tmp, i.grant_model, context.allocator)
	if !ok {
		return false
	}
	defer adapter.free_cursor_authorization(&auth, context.allocator)
	if !i.fresh {
		auth.state = .Spent
	}
	if i.foreign_route {
		auth.model_grant = "other"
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
	requested: bit_set[adapter.Feature;u16]
	if i.feature {
		requested = {.Mcp}
	}
	prompt := "hello" if i.prompt else "   "
	turn := adapter.Step {
		identity   = identity,
		route      = step_route,
		permission = permission,
		model      = i.model,
		prompt     = prompt,
		tools      = tools,
		requested  = requested,
	}
	env_entries := [1]agent.Env_Entry{{"HOME", "/odin/home"}}
	launch := adapter.Launch{
		executable = exe, working_dir = work, home = home, tmp_dir = tmp, trusted_profile = i.trusted,
	}
	if i.env {
		launch.env = env_entries[:]
	}
	limits := adapter.Limits{}
	if !i.limits {
		limits.deadline_ms = adapter.MAX_DEADLINE_MS + 1
	}
	cancel_flag = i.cancelled
	cancel := agent.Cancel{ctx = &cancel_flag, requested = cancel_now}
	driver := agent.Driver{open = dummy_open, prompt = dummy_prompt, close = dummy_close}

	m := adapter.machine_init(adapter.DEFAULT_STREAM_BYTES, adapter.DEFAULT_EVENTS)
	state := auth.state
	preflight := adapter.Reason.None
	if state == .Fresh {
		preflight = adapter.admission_reason(driver, turn, &auth, launch, limits, cancel, false, false, true)
	}
	go := adapter.machine_admit(&m, &state, preflight)

	a := &s.actual
	a.decision, a.reason, a.model = "refuse", "", ""
	s.reason_slot.n, s.model_slot.n = 0, 0
	if go {
		model, m_ok := slot_set(&s.model_slot, auth.cursor.model)
		if !m_ok || !start_machine(s) {
			s.model_slot.n = 0
			return false
		}
		a.decision = "admit"
		a.model = model
		a.dispatches += 1
		if a.phase == "selected" {
			a.phase = "admitted"
		}
		return true
	}
	reason: string
	r_ok: bool
	if preflight != .None {
		reason, r_ok = lower_into(&s.reason_slot, preflight)
	} else {
		reason, r_ok = lower_into(&s.reason_slot, m.reason)
	}
	if !r_ok {
		s.reason_slot.n = 0
		return false
	}
	a.reason = reason
	if a.phase == "selected" {
		a.phase = "refused"
	}
	return true
}

// --- settlement ------------------------------------------------------------------

// The pure uncertainty rule of the adapter and the host machine's stop and
// publication, driven with the facts each settlement kind implies.
settle :: proc(s: ^State, kind, write: string) -> bool {
	a := &s.actual
	if a.phase != "admitted" {
		return false
	}
	prompts: u32 = 1 if a.exposed else 0
	reason := adapter.Reason.None
	flag_reason := adapter.Reason.None
	prompt_kind := agent.Error_Kind.None
	prompt_unknown, core_unknown := false, false
	view := aicli.Outcome_View{stop = .Completed, evidence_all = true, turn_completed = true, text_bytes = 5}
	failed := proc(v: ^aicli.Outcome_View) {
		v.stop, v.evidence_all, v.turn_completed, v.text_bytes = .Absent, false, false, 0
	}
	switch kind {
	case "complete":
		if !a.exposed {
			return false
		}
	case "transport":
		reason, prompt_kind, prompt_unknown = .Transport_Failed, .Transport, a.exposed
		failed(&view)
	case "unverified":
		flag_reason = .Unverified
		failed(&view)
	case "timeout":
		reason, prompt_kind, prompt_unknown = .Timed_Out, .Cancelled, a.exposed
		failed(&view)
	case "known_protocol":
		reason, prompt_kind = .Protocol_Failed, .Protocol
		failed(&view)
	case "cancelled":
		reason, prompt_kind, prompt_unknown = .Cancelled, .Cancelled, a.exposed
		failed(&view)
	case "close_failed":
		reason, core_unknown = .Cleanup_Failed, a.exposed
		failed(&view)
		view.cleanup_failed = true
	case:
		return false
	}
	if flag_reason == .None {
		flag_reason = reason
	}
	view.reason = reason
	unknown, _ := adapter.acp_flags(flag_reason, prompts, prompt_kind, prompt_unknown, core_unknown)
	view.unknown_outcome = unknown
	m := &s.machine
	if !aicli.machine_outcome(m, view, false) {
		return false
	}
	publication := "none"
	if m.stdout == .Result {
		switch write {
		case "ok":      publication = "complete"
		case "partial": publication = "partial"
		case:           publication = "failed"
		}
	}
	if !aicli.machine_written(m, m.stdout == .None || write == "ok") {
		return false
	}
	stop, ok := lower_into(&s.stop_slot, m.stop)
	if !ok {
		s.stop_slot.n = 0
		return false
	}
	a.stop = stop
	a.publication = publication
	a.unknown = unknown
	a.phase = "settled"
	return true
}

step :: proc(s: ^State, x: Action) -> bool {
	churn()
	defer churn()
	switch x.op {
	case "select":
		return select_route(s, x.input.selector)
	case "admit":
		if s.actual.phase == "idle" {
			return false
		}
		if s.actual.phase != "selected" && x.input.fresh {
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
		return settle(s, x.input.kind, x.input.write)
	}
	return false
}

compare :: proc(s: ^State, e: Observed, diffs: ^[dynamic]q.Field_Diff) -> bool {
	a := s.actual
	ok := q.check_field(diffs, "phase", escape(e.phase), escape(a.phase))
	ok = q.check_field(diffs, "route", escape(e.route), escape(a.route)) && ok
	ok = q.check_field(diffs, "stop", escape(e.stop), escape(a.stop)) && ok
	ok = q.check_field(diffs, "decision", escape(e.decision), escape(a.decision)) && ok
	ok = q.check_field(diffs, "reason", escape(e.reason), escape(a.reason)) && ok
	ok = q.check_field(diffs, "model", escape(e.model), escape(a.model)) && ok
	ok = q.check_field(diffs, "publication", escape(e.publication), escape(a.publication)) && ok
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
		name            = "local-cursor",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = init,
		apply_step      = step,
		compare         = compare,
		cleanup         = cleanup,
		action_name     = action_name,
	}))
}
