package main

// Replay of odin/tuicontrol/model.qnt. Only the recorded inputs drive the public
// production transition. Expected fields are decoded apart and never copied into
// the actual state. Every observable and the emitted effect are compared at init
// and at each step.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import tc "../../../odin/tuicontrol"

LIMIT :: 1_000_000

Action :: struct {
	name:  string, // one of the OPS constants
	init:  bool,
	event: tc.Event,
}

Replay_State :: struct {
	core: tc.State,
	fx:   tc.Effect,
}

OPS := [tc.Event_Kind]string {
	.Tick    = "tick",
	.Arm     = "arm",
	.Confirm = "confirm",
	.Back    = "back",
	.Refresh = "refresh",
	.Disturb = "disturb",
	.Quit    = "quit",
	.Drawn   = "drawn",
	.Hidden  = "hidden",
	.Reply   = "reply",
	.Lost    = "lost",
}

STATUSES := [tc.Status]string{.Ok = "ok", .Busy = "busy", .Refused = "refused", .Failed = "failed"}
LINKS := [tc.Link]string{.Recovering = "recovering", .Live = "live", .Offline = "offline"}
PHASES := [tc.Phase]string{.Idle = "idle", .Armed = "armed", .Ready = "ready", .Sending = "sending", .Verifying = "verifying"}
PENDINGS := [tc.Pending]string{.None = "none", .Read = "read", .Cancel = "cancel"}
EFFECTS := [tc.Effect_Kind]string{.None = "none", .Start = "start", .Read = "read", .Cancel = "cancel", .Retire = "retire"}

NOTICES := [tc.Notice]string {
	.None         = "none",
	.Stale        = "stale",
	.Mismatch     = "mismatch",
	.Disarmed     = "disarmed",
	.Not_Eligible = "notEligible",
	.Confirmed    = "confirmed",
	.Refused      = "refused",
	.Busy         = "busy",
	.Unknown      = "unknown",
	.Exhausted    = "exhausted",
}

// A model target or chain is one small number. Zero is the empty value.
target_of :: proc(n: u64) -> (t: tc.Target) {
	if n != 0 {t.pin[0], t.run_id = u8(n), 7}
	return
}

chain_of :: proc(n: u64) -> (chain: [32]u8) {
	chain[0] = u8(n)
	return
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

number :: proc(record: q.Record, field: string, hi: i64 = LIMIT) -> (out: u64, err: q.Decode_Error) {
	x := q.expect_int(q.field_value(record, field), i64) or_return
	if x < 0 || x > hi {return 0, fault("number outside the model bounds")}
	return u64(x), nil
}

text :: proc(record: q.Record, field: string) -> (string, q.Decode_Error) {
	return q.expect_string(q.field_value(record, field))
}

flag :: proc(record: q.Record, field: string) -> (bool, q.Decode_Error) {
	return q.expect_bool(q.field_value(record, field))
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (out: Action, err: q.Decode_Error) {
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	op := text(inp, "op") or_return
	if op == "init" {
		out.name, out.init = "init", true
		return
	}
	found := false
	for name, kind in OPS {
		if name == op {
			out.name, out.event.kind, found = name, kind, true
		}
	}
	if !found {return out, fault("unknown op")}
	status := text(inp, "status") or_return
	found = false
	for name, value in STATUSES {
		if name == status {
			out.event.status, found = value, true
		}
	}
	if !found {return out, fault("unknown status")}
	out.event.now = number(inp, "at") or_return
	out.event.generation = number(inp, "gen") or_return
	out.event.request = number(inp, "req") or_return
	target := number(inp, "target", 2) or_return
	out.event.target = target_of(target)
	out.event.head.revision = number(inp, "rev", 255) or_return
	chain := number(inp, "chain", 255) or_return
	out.event.head.chain = chain_of(chain)
	out.event.head.terminal = flag(inp, "terminal") or_return
	return
}

Expected :: struct {
	link, phase, pending, notice, fx_kind:                               string,
	closed, has_view, fresh, latched, v_term:                            bool,
	v_target, v_rev, v_chain, p_target, p_rev, l_target, l_rev:          u64,
	expected, gen, req, deadline, retry_at, poll_at, attempts, spent:    u64,
	fx_gen, fx_req, fx_target, fx_rev, fx_chain:                         u64,
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	st := q.expect_record(q.field_value(row, "st")) or_return
	fx := q.expect_record(q.field_value(row, "fx")) or_return
	e.link = text(st, "link") or_return
	e.phase = text(st, "phase") or_return
	e.pending = text(st, "pending") or_return
	e.notice = text(st, "notice") or_return
	e.closed = flag(st, "closed") or_return
	e.has_view = flag(st, "hasView") or_return
	e.fresh = flag(st, "fresh") or_return
	e.latched = flag(st, "latched") or_return
	e.v_term = flag(st, "vTerm") or_return
	e.v_target = number(st, "vTarget") or_return
	e.v_rev = number(st, "vRev") or_return
	e.v_chain = number(st, "vChain") or_return
	e.p_target = number(st, "pTarget") or_return
	e.p_rev = number(st, "pRev") or_return
	e.l_target = number(st, "lTarget") or_return
	e.l_rev = number(st, "lRev") or_return
	e.expected = number(st, "expected") or_return
	e.gen = number(st, "gen") or_return
	e.req = number(st, "req") or_return
	e.deadline = number(st, "deadline") or_return
	e.retry_at = number(st, "retryAt") or_return
	e.poll_at = number(st, "pollAt") or_return
	e.attempts = number(st, "attempts") or_return
	e.spent = number(st, "spent") or_return
	e.fx_kind = text(fx, "kind") or_return
	e.fx_gen = number(fx, "gen") or_return
	e.fx_req = number(fx, "req") or_return
	e.fx_target = number(fx, "target") or_return
	e.fx_rev = number(fx, "rev") or_return
	e.fx_chain = number(fx, "chain") or_return
	return
}

apply_init :: proc(s: ^Replay_State, a: Action) -> bool {
	if !a.init {return false}
	tc.start(&s.core, 0)
	s.fx = {}
	return true
}

apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
	if a.init {return false}
	s.fx = tc.step(&s.core, a.event)
	return true
}

compare :: proc(s: ^Replay_State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	c := &s.core
	f := &s.fx
	ok := q.check_field(diffs, "link", e.link, LINKS[c.link])
	ok = q.check_field(diffs, "phase", e.phase, PHASES[c.phase]) && ok
	ok = q.check_field(diffs, "pending", e.pending, PENDINGS[c.pending]) && ok
	ok = q.check_field(diffs, "notice", e.notice, NOTICES[c.notice]) && ok
	ok = q.check_field(diffs, "closed", e.closed, c.closed) && ok
	ok = q.check_field(diffs, "hasView", e.has_view, c.has_view) && ok
	ok = q.check_field(diffs, "fresh", e.fresh, c.fresh) && ok
	ok = q.check_field(diffs, "latched", e.latched, c.latched) && ok
	ok = q.check_field(diffs, "vTerm", e.v_term, c.view_head.terminal) && ok
	ok = q.check_field(diffs, "vTarget", e.v_target, u64(c.view_target.pin[0])) && ok
	ok = q.check_field(diffs, "vRev", e.v_rev, c.view_head.revision) && ok
	ok = q.check_field(diffs, "vChain", e.v_chain, u64(c.view_head.chain[0])) && ok
	ok = q.check_field(diffs, "pTarget", e.p_target, u64(c.proposal.target.pin[0])) && ok
	ok = q.check_field(diffs, "pRev", e.p_rev, c.proposal.head.revision) && ok
	ok = q.check_field(diffs, "lTarget", e.l_target, u64(c.latch.target.pin[0])) && ok
	ok = q.check_field(diffs, "lRev", e.l_rev, c.latch.head.revision) && ok
	ok = q.check_field(diffs, "expected", e.expected, c.expected) && ok
	ok = q.check_field(diffs, "gen", e.gen, c.generation) && ok
	ok = q.check_field(diffs, "req", e.req, c.request) && ok
	ok = q.check_field(diffs, "deadline", e.deadline, c.deadline) && ok
	ok = q.check_field(diffs, "retryAt", e.retry_at, c.retry_at) && ok
	ok = q.check_field(diffs, "pollAt", e.poll_at, c.poll_at) && ok
	ok = q.check_field(diffs, "attempts", e.attempts, c.attempts) && ok
	ok = q.check_field(diffs, "spent", e.spent, c.spent) && ok
	ok = q.check_field(diffs, "fxKind", e.fx_kind, EFFECTS[f.kind]) && ok
	ok = q.check_field(diffs, "fxGen", e.fx_gen, f.generation) && ok
	ok = q.check_field(diffs, "fxReq", e.fx_req, f.request) && ok
	ok = q.check_field(diffs, "fxTarget", e.fx_target, u64(f.target.pin[0])) && ok
	ok = q.check_field(diffs, "fxRev", e.fx_rev, f.revision) && ok
	ok = q.check_field(diffs, "fxChain", e.fx_chain, u64(f.chain[0])) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.name
}

main :: proc() {
	driver := q.Driver(Replay_State, Expected, Action) {
		name            = "terminalcontrol",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
