package main

// ITF replay runner for odin/servicekeys/servicekeys.qnt.
//
// A separate package over the public pure surface only. Trace text is untrusted
// data: names decode to enums and every integer is range checked. Each step
// calls the public transitions with decoded inputs. Expected fields are decoded
// on their own, compared, and never written into the state.
//
// A mutant build adds -define:SERVICEKEYS_MUTANT=NAME. The mutants are
// inclusive_expiry, lost_floor, cleared_revoke, ignored_identity,
// ignored_generation and scope_union.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import sk ".."

STATE_VARS := [?]string {
	"op", "inWall", "inG", "inHost", "inScopes", "inTtl", "inInst", "outcome", "floor", "highest", "host",
	"present", "gInst", "gGen", "gScopes", "issued", "expires", "active", "revoked", "mInst", "mGen",
	"mHost", "mCeiling", "effective", "dispatches", "wasDead", "lastFloor",
}

MUTANT :: #config(SERVICEKEYS_MUTANT, "")

MAX_VALUE :: 1000

Op :: enum u8 {
	Init,
	Issue,
	Activate,
	Revoke,
	Mount,
	Rival,
	Reopen,
	Admit,
}

// The tail matches sk.Decision in order.
Outcome :: enum u8 {
	Ok,
	Refused,
	Admit,
	Clock,
	Revoked,
	Pending,
	Not_Yet,
	Expired,
	Fenced,
	Wrong_Instance,
	Wrong_Generation,
	Wrong_Host,
	Scope,
}

State :: struct {
	ledger:     sk.Ledger,
	grant:      sk.Grant,
	present:    bool,
	mount:      sk.Mount,
	outcome:    Outcome,
	dispatches: int,
}

Action :: struct {
	op:                                  Op,
	wall, g, host, scopes, ttl, inst: int,
}

Expected :: struct {
	outcome:                    Outcome,
	floor, highest, host:       int,
	present, active, revoked:   bool,
	g_inst, g_gen, g_scopes:    int,
	issued, expires:            int,
	m_inst, m_gen, m_host:      int,
	m_ceiling, effective:       int,
	dispatches:                 int,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(row: q.Record, name: string, hi: int) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(q.field_value(row, name), int) or_return
	if x < 0 || x > hi {return 0, fault("integer outside the model alphabet")}
	return x, nil
}

decode_op :: proc(name: string) -> (Op, bool) {
	switch name {
	case "init":
		return .Init, true
	case "issue":
		return .Issue, true
	case "activate":
		return .Activate, true
	case "revoke":
		return .Revoke, true
	case "mount":
		return .Mount, true
	case "rival":
		return .Rival, true
	case "reopen":
		return .Reopen, true
	case "admit":
		return .Admit, true
	}
	return .Init, false
}

decode_outcome :: proc(name: string) -> (Outcome, bool) {
	names := [Outcome]string {
		.Ok               = "ok",
		.Refused          = "refused",
		.Admit            = "Admit",
		.Clock            = "Clock",
		.Revoked          = "Revoked",
		.Pending          = "Pending",
		.Not_Yet          = "Not_Yet",
		.Expired          = "Expired",
		.Fenced           = "Fenced",
		.Wrong_Instance   = "Wrong_Instance",
		.Wrong_Generation = "Wrong_Generation",
		.Wrong_Host       = "Wrong_Host",
		.Scope            = "Scope",
	}
	for text, outcome in names {
		if text == name {return outcome, true}
	}
	return .Ok, false
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (out: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	name := q.expect_string(q.field_value(row, "op")) or_return
	op, known := decode_op(name)
	if !known {return {}, fault("unknown op")}
	out.op = op
	out.wall = ranged(row, "inWall", MAX_VALUE) or_return
	out.g = ranged(row, "inG", MAX_VALUE) or_return
	out.host = ranged(row, "inHost", int(max(sk.Host))) or_return
	out.scopes = ranged(row, "inScopes", 31) or_return
	out.ttl = ranged(row, "inTtl", MAX_VALUE) or_return
	out.inst = ranged(row, "inInst", MAX_VALUE) or_return
	return out, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	name := q.expect_string(q.field_value(row, "outcome")) or_return
	outcome, known := decode_outcome(name)
	if !known {return {}, fault("unknown outcome")}
	r.outcome = outcome
	r.floor = ranged(row, "floor", MAX_VALUE) or_return
	r.highest = ranged(row, "highest", MAX_VALUE) or_return
	r.host = ranged(row, "host", int(max(sk.Host))) or_return
	r.present = q.expect_bool(q.field_value(row, "present")) or_return
	r.active = q.expect_bool(q.field_value(row, "active")) or_return
	r.revoked = q.expect_bool(q.field_value(row, "revoked")) or_return
	r.g_inst = ranged(row, "gInst", MAX_VALUE) or_return
	r.g_gen = ranged(row, "gGen", MAX_VALUE) or_return
	r.g_scopes = ranged(row, "gScopes", 31) or_return
	r.issued = ranged(row, "issued", MAX_VALUE) or_return
	r.expires = ranged(row, "expires", 2 * MAX_VALUE) or_return
	r.m_inst = ranged(row, "mInst", MAX_VALUE) or_return
	r.m_gen = ranged(row, "mGen", MAX_VALUE) or_return
	r.m_host = ranged(row, "mHost", int(max(sk.Host))) or_return
	r.m_ceiling = ranged(row, "mCeiling", 31) or_return
	r.effective = ranged(row, "effective", 31) or_return
	r.dispatches = ranged(row, "dispatches", MAX_VALUE) or_return
	return
}

scopes_of :: proc(bits: int) -> sk.Scopes {
	return transmute(sk.Scopes)u8(bits)
}

observe :: proc(s: ^State, wall: int) -> (trusted: bool) {
	when MUTANT == "lost_floor" {
		if wall != 0 {s.ledger.floor = u64(wall)}
		trusted = wall != 0
	} else {
		s.ledger.floor, trusted = sk.observe(s.ledger.floor, u64(wall), 0)
	}
	return
}

decide :: proc(s: ^State, trusted: bool, required: sk.Scopes) -> sk.Decision {
	l, g, m := s.ledger, s.grant, s.mount
	when MUTANT == "inclusive_expiry" {
		if l.floor == g.expires && l.floor > 0 {l.floor -= 1}
	}
	when MUTANT == "ignored_identity" {
		m.instance = g.instance
	}
	when MUTANT == "ignored_generation" {
		m.generation = g.generation
		l.highest = g.generation
	}
	decision := sk.admit(l, g, m, trusted, required)
	when MUTANT == "scope_union" {
		if decision == .Scope && required != {} && required <= (g.scopes | m.ceiling) {decision = .Admit}
	}
	return decision
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != .Init {return false}
	s^ = {}
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	switch a.op {
	case .Init:
		return false
	case .Issue:
		trusted := observe(s, a.wall)
		s.outcome = .Refused
		if !s.present && trusted {
			grant, ok := sk.issue(s.ledger, {u64(a.inst), 0}, u64(a.g), scopes_of(a.scopes), u64(a.ttl))
			if ok {
				s.grant, s.present, s.outcome = grant, true, .Ok
			}
		}
	case .Activate:
		trusted := observe(s, a.wall)
		s.outcome = .Refused
		if s.present && trusted {
			grant, ok := sk.activate(s.ledger, s.grant)
			if ok {
				s.grant, s.outcome = grant, .Ok
			}
		}
	case .Revoke:
		_ = observe(s, a.wall)
		s.outcome = .Refused
		if s.present {
			grant, ok := sk.revoke(s.grant)
			if ok {
				s.grant, s.outcome = grant, .Ok
			}
		}
	case .Mount, .Rival:
		ledger, ok := sk.claim(s.ledger, u64(a.g), sk.Host(a.host))
		s.outcome = .Refused
		if ok {
			s.ledger, s.outcome = ledger, .Ok
			if a.op == .Mount {
				s.mount = sk.Mount{instance = {u64(a.inst), 0}, generation = u64(a.g), host = sk.Host(a.host), ceiling = scopes_of(a.scopes)}
			}
		}
	case .Reopen:
		s.mount = {}
		s.outcome = .Ok
		when MUTANT == "cleared_revoke" {
			s.grant.revoked = false
		}
	case .Admit:
		trusted := observe(s, a.wall)
		decision := sk.Decision.Pending
		if s.present {decision = decide(s, trusted, scopes_of(a.scopes))}
		s.outcome = Outcome(int(Outcome.Admit) + int(decision))
		if decision == .Admit {s.dispatches += 1}
	}
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	l, g, m := s.ledger, s.grant, s.mount
	ok := q.check_field(diffs, "outcome", e.outcome, s.outcome)
	ok = q.check_field(diffs, "floor", e.floor, int(l.floor)) && ok
	ok = q.check_field(diffs, "highest", e.highest, int(l.highest)) && ok
	ok = q.check_field(diffs, "host", e.host, int(l.host)) && ok
	ok = q.check_field(diffs, "present", e.present, s.present) && ok
	ok = q.check_field(diffs, "active", e.active, g.active) && ok
	ok = q.check_field(diffs, "revoked", e.revoked, g.revoked) && ok
	ok = q.check_field(diffs, "gInst", e.g_inst, int(g.instance[0])) && ok
	ok = q.check_field(diffs, "gGen", e.g_gen, int(g.generation)) && ok
	ok = q.check_field(diffs, "gScopes", e.g_scopes, int(transmute(u8)g.scopes)) && ok
	ok = q.check_field(diffs, "issued", e.issued, int(g.issued)) && ok
	ok = q.check_field(diffs, "expires", e.expires, int(g.expires)) && ok
	ok = q.check_field(diffs, "mInst", e.m_inst, int(m.instance[0])) && ok
	ok = q.check_field(diffs, "mGen", e.m_gen, int(m.generation)) && ok
	ok = q.check_field(diffs, "mHost", e.m_host, int(m.host)) && ok
	ok = q.check_field(diffs, "mCeiling", e.m_ceiling, int(transmute(u8)m.ceiling)) && ok
	ok = q.check_field(diffs, "effective", e.effective, int(transmute(u8)sk.effective(g, m))) && ok
	ok = q.check_field(diffs, "dispatches", e.dispatches, s.dispatches) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	switch a.op {
	case .Init:
		return "init"
	case .Issue:
		return "issue"
	case .Activate:
		return "activate"
	case .Revoke:
		return "revoke"
	case .Mount:
		return "mount"
	case .Rival:
		return "rival"
	case .Reopen:
		return "reopen"
	case .Admit:
		return "admit"
	}
	return "?"
}

cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "servicekeys",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
		cleanup         = cleanup,
	}
	os.exit(q.run_cli(driver))
}
