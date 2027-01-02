package main

// ITF replay runner for odin/launchgate/launchgate.qnt.
//
// Trace text is untrusted data. Every operation name and phase decodes to an
// enum and every integer is range-checked against the model alphabet, so an
// unknown name or an out-of-range value is a decode fault with a fixed message.
//
// Applying an action calls the production lg_* procedures with decoded inputs
// only. The commit facts come from the recorded inputs, never from an expected
// field. Actual observables come from the production Gate. Expected fields are
// decoded on their own, compared, and never written into the state.
//
// The mutant controls build this runner with -define:LG_MUTANT=N, which swaps
// the commit step for one of the seeded defects in mutant.odin. Replaying a
// correct trace through any of them must diverge.

import "core:mem"
import "core:os"
import "core:reflect"
import q "../../../vendor/raven/quint-odin"
import lg ".."

STATE_VARS := [?]string {
	"op", "inOk", "inFacts", "inCatalog", "accepted", "phase", "rights", "published", "borrow", "authenticated",
	"admitted", "attempts", "stop", "claimed", "starts", "rivalStarts", "releases", "everCommitted",
	"everInvalidated",
}

MUTANT :: #config(LG_MUTANT, 0)

Op :: enum u8 {
	Init,
	Prepare,
	Publish,
	Begin,
	Identify,
	Admit,
	Commit,
	Catalog_Commit,
	Create,
	Rival,
	Invalidate,
	Stop,
	Finish,
	Settle,
	Release,
	Hard_Exit,
}

State :: struct {
	gate:     lg.Gate,
	accepted: bool, // the result of the last production call
}

Action :: struct {
	op:    Op,
	ok:    bool,
	facts: lg.Facts,
	catalog: lg.Catalog_Facts,
}

Expected :: struct {
	accepted:         bool,
	phase:            lg.Phase,
	rights:           int,
	published:        bool,
	borrow:           bool,
	authenticated:    bool,
	admitted:         bool,
	attempts:         int,
	stop:             bool,
	claimed:          bool,
	starts:           int,
	rival_starts:     int,
	releases:         int,
	ever_committed:   bool,
	ever_invalidated: bool,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(v: q.Value, lo, hi: int, detail: string) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(v, int) or_return
	if x < lo || x > hi { return 0, fault(detail) }
	return x, nil
}

decode_op :: proc(name: string) -> (Op, bool) {
	switch name {
	case "init":       return .Init, true
	case "prepare":    return .Prepare, true
	case "publish":    return .Publish, true
	case "begin":      return .Begin, true
	case "identify":   return .Identify, true
	case "admit":      return .Admit, true
	case "commit":     return .Commit, true
	case "catalogCommit": return .Catalog_Commit, true
	case "create":     return .Create, true
	case "rival":      return .Rival, true
	case "invalidate": return .Invalidate, true
	case "stop":       return .Stop, true
	case "finish":     return .Finish, true
	case "settle":     return .Settle, true
	case "release":    return .Release, true
	case "hardExit":   return .Hard_Exit, true
	}
	return .Init, false
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (Action, q.Decode_Error) {
	if e := q.require_exact_fields(row, STATE_VARS[:]); e != nil { return {}, e }
	name, e_op := q.expect_string(q.field_value(row, "op"))
	if e_op != nil { return {}, q.in_field(e_op, "op") }
	op, known := decode_op(name)
	if !known { return {}, fault("unknown op") }
	ok, e_ok := q.expect_bool(q.field_value(row, "inOk"))
	if e_ok != nil { return {}, q.in_field(e_ok, "inOk") }
	mask, e_mask := ranged(q.field_value(row, "inFacts"), 0, 15, "fact mask outside the model alphabet")
	if e_mask != nil { return {}, q.in_field(e_mask, "inFacts") }
	cat, e_cat := ranged(q.field_value(row, "inCatalog"), 0, 511, "catalog fact mask outside the model alphabet")
	if e_cat != nil { return {}, q.in_field(e_cat, "inCatalog") }
	if op != .Catalog_Commit && cat != 0 { return {}, fault("action carries catalog facts it does not take") }
	switch op {
	case .Prepare, .Publish, .Identify, .Admit:
		if mask != 0 { return {}, fault("action carries facts it does not take") }
	case .Commit, .Catalog_Commit:
		if ok { return {}, fault("action carries an input it does not take") }
	case .Init, .Begin, .Create, .Rival, .Invalidate, .Stop, .Finish, .Settle, .Release, .Hard_Exit:
		if ok || mask != 0 { return {}, fault("action carries an input it does not take") }
	}
	facts := lg.Facts{intent = mask & 1 != 0, owner = mask & 2 != 0, unused = mask & 4 != 0, live = mask & 8 != 0}
	catalog := lg.Catalog_Facts{
		read = cat & 1 != 0, source = cat & 2 != 0, launch = cat & 4 != 0,
		owner_pair = cat & 8 != 0, current_key = cat & 16 != 0, active = cat & 32 != 0,
		revision = cat & 64 != 0, instance = cat & 128 != 0, request = cat & 256 != 0,
	}
	return Action{op = op, ok = ok, facts = facts, catalog = catalog}, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	r.accepted = q.expect_bool(q.field_value(row, "accepted")) or_return
	phase := q.expect_string(q.field_value(row, "phase")) or_return
	ok: bool
	r.phase, ok = reflect.enum_from_name(lg.Phase, phase)
	if !ok { return r, fault("unknown phase") }
	r.rights = ranged(q.field_value(row, "rights"), 0, 8, "right count outside the model alphabet") or_return
	r.published = q.expect_bool(q.field_value(row, "published")) or_return
	r.borrow = q.expect_bool(q.field_value(row, "borrow")) or_return
	r.authenticated = q.expect_bool(q.field_value(row, "authenticated")) or_return
	r.admitted = q.expect_bool(q.field_value(row, "admitted")) or_return
	r.attempts = ranged(q.field_value(row, "attempts"), 0, 8, "attempt count outside the model alphabet") or_return
	r.stop = q.expect_bool(q.field_value(row, "stop")) or_return
	r.claimed = q.expect_bool(q.field_value(row, "claimed")) or_return
	r.starts = ranged(q.field_value(row, "starts"), 0, 8, "start count outside the model alphabet") or_return
	r.rival_starts = ranged(q.field_value(row, "rivalStarts"), 0, 8, "contender count outside the model alphabet") or_return
	r.releases = ranged(q.field_value(row, "releases"), 0, 8, "release count outside the model alphabet") or_return
	r.ever_committed = q.expect_bool(q.field_value(row, "everCommitted")) or_return
	r.ever_invalidated = q.expect_bool(q.field_value(row, "everInvalidated")) or_return
	return
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != .Init { return false }
	lg.lg_init(&s.gate)
	s.accepted = true
	return true
}

apply_step :: proc(s: ^State, action: Action) -> bool {
	g := &s.gate
	switch action.op {
	case .Init:       return false // init is only valid as the first state
	case .Prepare:    s.accepted = lg.lg_prepare(g, action.ok)
	case .Publish:    s.accepted = lg.lg_publish(g, action.ok)
	case .Begin:      s.accepted = lg.lg_begin(g)
	case .Identify:   s.accepted = lg.lg_identify(g, action.ok)
	case .Admit:      s.accepted = lg.lg_admit(g, action.ok)
	case .Commit:     s.accepted = commit(g, action.facts)
	case .Catalog_Commit:
		when MUTANT == 5 {
			s.accepted = mutant_catalog_commit(g, action.facts, action.catalog)
		} else {
			s.accepted = lg.lg_catalog_commit(g, action.facts, action.catalog)
		}
	case .Create:     s.accepted = lg.lg_create(g)
	case .Rival:      s.accepted = lg.lg_rival(g)
	case .Invalidate: s.accepted = lg.lg_invalidate(g)
	case .Stop:       s.accepted = lg.lg_stop(g)
	case .Finish:     s.accepted = lg.lg_finish(g)
	case .Settle:     s.accepted = lg.lg_settle(g)
	case .Release:    s.accepted = lg.lg_release(g)
	case .Hard_Exit:  s.accepted = lg.lg_hard_exit(g)
	}
	return true
}

commit :: proc(g: ^lg.Gate, f: lg.Facts) -> bool {
	when MUTANT != 0 {
		return mutant_commit(g, f, MUTANT)
	} else {
		return lg.lg_commit(g, f)
	}
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	x := &s.gate
	ok := q.check_field(diffs, "accepted", e.accepted, s.accepted)
	ok = q.check_field(diffs, "phase", e.phase, x.phase) && ok
	ok = q.check_field(diffs, "rights", e.rights, x.rights) && ok
	ok = q.check_field(diffs, "published", e.published, x.published) && ok
	ok = q.check_field(diffs, "borrow", e.borrow, x.borrow) && ok
	ok = q.check_field(diffs, "authenticated", e.authenticated, x.authenticated) && ok
	ok = q.check_field(diffs, "admitted", e.admitted, x.admitted) && ok
	ok = q.check_field(diffs, "attempts", e.attempts, x.attempts) && ok
	ok = q.check_field(diffs, "stop", e.stop, x.stop) && ok
	ok = q.check_field(diffs, "claimed", e.claimed, x.claimed) && ok
	ok = q.check_field(diffs, "starts", e.starts, x.starts) && ok
	ok = q.check_field(diffs, "rivalStarts", e.rival_starts, x.rival_starts) && ok
	ok = q.check_field(diffs, "releases", e.releases, x.releases) && ok
	ok = q.check_field(diffs, "everCommitted", e.ever_committed, x.ever_committed) && ok
	ok = q.check_field(diffs, "everInvalidated", e.ever_invalidated, x.ever_invalidated) && ok
	return ok
}

action_name :: proc(action: Action) -> string {
	switch action.op {
	case .Init:       return "init"
	case .Prepare:    return "prepare"
	case .Publish:    return "publish"
	case .Begin:      return "begin"
	case .Identify:   return "identify"
	case .Admit:      return "admit"
	case .Commit:     return "commit"
	case .Catalog_Commit: return "catalogCommit"
	case .Create:     return "create"
	case .Rival:      return "rival"
	case .Invalidate: return "invalidate"
	case .Stop:       return "stop"
	case .Finish:     return "finish"
	case .Settle:     return "settle"
	case .Release:    return "release"
	case .Hard_Exit:  return "hardExit"
	}
	return "?"
}

cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name            = "launchgate",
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
