package main

// ITF replay runner for odin/eventstore/policy/claim.qnt.
//
// Trace text is untrusted data. Every operation is decoded to an enum and every
// integer is range checked. The runner rebuilds each state from the recorded
// inputs alone and takes every decision through odin/eventstore/policy.
// Expected fields are decoded on their own and never written into the state.
//
// Targeted mutants build this runner with -define:CLAIM_MUTANT=NAME. Each swaps
// one production decision for a defective one in mutant.odin.

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import policy "../../../odin/eventstore/policy"

STATE_VARS := [?]string{"inp", "st"}
INP_FIELDS := [?]string{"op", "rid", "occ", "gen", "cand", "forged", "auth", "owner", "rev", "deadline", "route", "reuse", "now", "lost"}
ST_FIELDS := [?]string{"gen", "b1", "b2", "b3", "c1", "c2", "c3", "c4", "c5", "c6", "e1", "e2", "inserts", "r1", "r2", "r3", "r4", "r5", "r6", "r7", "r8", "res", "replayed"}
BINDING_FIELDS := [?]string{"owner", "rev", "deadline", "route"}
CAND_FIELDS := [?]string{"occ", "gen", "state"}
EFF_FIELDS := [?]string{"gen", "cand"}
REC_FIELDS := [?]string{"used", "args", "res", "cand"}
BINDING_NAMES := [?]string{"b1", "b2", "b3"}
CAND_NAMES := [?]string{"c1", "c2", "c3", "c4", "c5", "c6"}
EFF_NAMES := [?]string{"e1", "e2"}
REC_NAMES := [?]string{"r1", "r2", "r3", "r4", "r5", "r6", "r7", "r8"}
OCCURRENCES := [?]string{"", "occ-1", "occ-2"}

MAXG :: 3

Op :: enum u8 {
	Init,
	Enqueue,
	Transfer,
	Claim,
}

Action :: struct {
	op:                   Op,
	rid, occ, gen, cand:  int,
	forged, auth:         bool,
	owner, rev, deadline: int,
	route:                int,
	reuse:                bool,
	now:                  int,
	lost:                 bool,
}

Binding :: struct {
	owner, rev, deadline, route: int,
}
Cand :: struct {
	occ, gen, state: int,
}
Eff :: struct {
	gen, cand: int,
}
Rec :: struct {
	used: bool,
	res:  string,
	cand: int,
}

Obs :: struct {
	gen:      int,
	b:        [3]Binding,
	c:        [6]Cand,
	e:        [2]Eff,
	inserts:  int,
	r:        [8]Rec,
	res:      string,
	replayed: bool,
}

State :: struct {
	obs:  Obs,
	args: [8]Action,
}

Expected :: struct {
	obs: Obs,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(rec: q.Record, name: string, lo, hi: int) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(q.field_value(rec, name), int) or_return
	if x < lo || x > hi {
		return 0, fault("integer outside the model alphabet")
	}
	return x, nil
}

flag :: proc(rec: q.Record, name: string) -> (out: bool, err: q.Decode_Error) {
	out = q.expect_bool(q.field_value(rec, name)) or_return
	return
}

nested :: proc(rec: q.Record, name: string, fields: []string) -> (out: q.Record, err: q.Decode_Error) {
	out = q.expect_record(q.field_value(rec, name)) or_return
	q.require_exact_fields(out, fields) or_return
	return
}

decode_op :: proc(name: string) -> (Op, bool) {
	switch name {
	case "init":
		return .Init, true
	case "enqueue":
		return .Enqueue, true
	case "transfer":
		return .Transfer, true
	case "claim":
		return .Claim, true
	}
	return .Init, false
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (out: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := nested(row, "inp", INP_FIELDS[:]) or_return
	name := q.expect_string(q.field_value(inp, "op")) or_return
	op, known := decode_op(name)
	if !known {
		return {}, fault("unknown op")
	}
	out.op = op
	out.rid = ranged(inp, "rid", 0, 8) or_return
	out.occ = ranged(inp, "occ", 0, 2) or_return
	out.gen = ranged(inp, "gen", 0, MAXG) or_return
	out.cand = ranged(inp, "cand", 0, 6) or_return
	out.forged = flag(inp, "forged") or_return
	out.auth = flag(inp, "auth") or_return
	out.owner = ranged(inp, "owner", 0, 1) or_return
	out.rev = ranged(inp, "rev", 0, 2) or_return
	out.deadline = ranged(inp, "deadline", 0, 9) or_return
	out.route = ranged(inp, "route", 0, 1) or_return
	out.reuse = flag(inp, "reuse") or_return
	out.now = ranged(inp, "now", 0, 9) or_return
	out.lost = flag(inp, "lost") or_return
	if op != .Init && (out.rid < 1 || out.gen < 1 || (op != .Transfer && out.occ < 1)) {
		return {}, fault("request input outside its alphabet")
	}
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	st := nested(row, "st", ST_FIELDS[:]) or_return
	o := &r.obs
	o.gen = ranged(st, "gen", 1, MAXG) or_return
	for name, i in BINDING_NAMES {
		x := nested(st, name, BINDING_FIELDS[:]) or_return
		o.b[i].owner = ranged(x, "owner", 0, 1) or_return
		o.b[i].rev = ranged(x, "rev", 0, 2) or_return
		o.b[i].deadline = ranged(x, "deadline", 0, 9) or_return
		o.b[i].route = ranged(x, "route", 0, 1) or_return
	}
	for name, i in CAND_NAMES {
		x := nested(st, name, CAND_FIELDS[:]) or_return
		o.c[i].occ = ranged(x, "occ", 0, 2) or_return
		o.c[i].gen = ranged(x, "gen", 0, MAXG) or_return
		o.c[i].state = ranged(x, "state", 0, 3) or_return
	}
	for name, i in EFF_NAMES {
		x := nested(st, name, EFF_FIELDS[:]) or_return
		o.e[i].gen = ranged(x, "gen", 0, MAXG) or_return
		o.e[i].cand = ranged(x, "cand", 0, 6) or_return
	}
	o.inserts = ranged(st, "inserts", 0, 100) or_return
	for name, i in REC_NAMES {
		x := nested(st, name, REC_FIELDS[:]) or_return
		o.r[i].used = flag(x, "used") or_return
		o.r[i].res = q.expect_string(q.field_value(x, "res")) or_return
		o.r[i].cand = ranged(x, "cand", 0, 6) or_return
	}
	o.res = q.expect_string(q.field_value(st, "res")) or_return
	o.replayed = flag(st, "replayed") or_return
	return
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != .Init {
		return false
	}
	s^ = {}
	s.obs.gen = 1
	s.obs.b[0] = Binding{owner = 0, rev = 1, deadline = 5, route = 0}
	s.obs.res = "init"
	return true
}

// The model maximum is the production maximum.
production :: proc(g: int) -> i64 {
	return max(i64) - MAXG + i64(g)
}

refuse :: proc(s: ^State, why: string) {
	s.obs.res, s.obs.replayed = why, false
}

record :: proc(s: ^State, a: Action, res: string, cand: int) {
	s.obs.r[a.rid - 1] = Rec{used = true, res = res, cand = cand}
	exact := a
	exact.lost = false
	s.args[a.rid - 1] = exact
	s.obs.res = "uncertain" if a.lost else res
	s.obs.replayed = false
}

refusal_slug :: proc(v: policy.Claim_Verdict) -> string {
	#partial switch v {
	case .Unknown_Binding:
		return "unknown_binding"
	case .Not_Authorized:
		return "not_authorized"
	case .Remote_Only:
		return "remote_only"
	case .Privilege_Expansion:
		return "privilege_expansion"
	case .Reused_Identity:
		return "reused_identity"
	case .Exhausted:
		return "exhausted"
	}
	return "invalid_input"
}

// Records a superseded or skipped loser. Anything else is a refusal.
lose :: proc(s: ^State, a: Action, verdict: policy.Claim_Verdict, cand: int) {
	#partial switch verdict {
	case .Superseded:
		record(s, a, "superseded", cand)
	case .Skipped_Won:
		record(s, a, "skipped_won", cand)
	case .Skipped_Expired:
		record(s, a, "skipped_expired", cand)
	case:
		refuse(s, refusal_slug(verdict))
	}
}

won :: proc(s: ^State, occ: int) -> bool {
	effect := s.obs.e[occ - 1]
	if effect.gen == 0 {
		return false
	}
	return decide_won(s.obs.b[effect.gen - 1].rev, s.obs.b[s.obs.gen - 1].rev, occ)
}

step_enqueue :: proc(s: ^State, a: Action) {
	o := &s.obs
	bound := Binding{}
	known := !a.forged && a.gen <= o.gen
	if known {
		bound = o.b[a.gen - 1]
	}
	verdict := decide_enqueue(
		policy.Enqueue_Facts {
			known = known,
			generation = production(a.gen),
			current = production(o.gen),
			won = won(s, a.occ),
			now = i64(a.now),
			deadline = i64(bound.deadline),
		},
	)
	if verdict != .Accept {
		lose(s, a, verdict, 0)
		return
	}
	slot := -1
	for c, i in o.c {
		if c.occ == a.occ && c.gen == a.gen {
			slot = i
			break
		}
	}
	if slot < 0 {
		for c, i in o.c {
			if c.occ == 0 {
				slot = i
				break
			}
		}
		if slot < 0 {
			refuse(s, "model_capacity")
			return
		}
		o.c[slot] = Cand{occ = a.occ, gen = a.gen}
	}
	record(s, a, "queued", slot + 1)
}

step_transfer :: proc(s: ^State, a: Action) {
	o := &s.obs
	current := o.b[o.gen - 1]
	verdict := decide_transfer(
		policy.Transfer_Facts {
			authorized = a.auth,
			known = !a.forged && a.gen <= o.gen,
			generation = production(a.gen),
			current = production(o.gen),
			route = policy.Claim_Route(u8(current.route)),
			next_route = policy.Claim_Route(u8(a.route)),
			same_owner = a.owner == current.owner,
			execution_used = a.reuse,
			now = i64(a.now),
			next_deadline = i64(a.deadline),
		},
	)
	if verdict != .Accept {
		lose(s, a, verdict, 0)
		return
	}
	next, ok := policy.claim_next_generation(production(o.gen))
	if !ok {
		refuse(s, "exhausted")
		return
	}
	g := int(next - production(0))
	o.b[g - 1] = Binding{owner = a.owner, rev = a.rev, deadline = a.deadline, route = a.route}
	o.gen = g
	for &c in o.c {
		if c.occ > 0 && c.state == 0 {
			c.state = 2
		}
	}
	record(s, a, "transferred", 0)
}

step_claim :: proc(s: ^State, a: Action) {
	o := &s.obs
	if a.cand < 1 || o.c[a.cand - 1].occ == 0 || o.c[a.cand - 1].occ != a.occ {
		refuse(s, "unknown_candidate")
		return
	}
	c := &o.c[a.cand - 1]
	bound := o.b[c.gen - 1]
	verdict := decide_dispatch(
		policy.Dispatch_Facts {
			known = !a.forged && a.gen == c.gen,
			local_grant = a.auth,
			route = policy.Claim_Route(u8(bound.route)),
			generation = production(c.gen),
			current = production(o.gen),
			state = policy.Candidate_State(u8(c.state)),
			won = won(s, a.occ),
			now = i64(a.now),
			deadline = i64(bound.deadline),
		},
	)
	if verdict == .Accept {
		o.e[a.occ - 1] = Eff{gen = c.gen, cand = a.cand}
		c.state = 1
		o.inserts += 1
		record(s, a, "claimed", a.cand)
		return
	}
	if verdict == .Skipped_Expired {
		c.state = 3
	}
	lose(s, a, verdict, a.cand)
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	if a.op == .Init {
		return false
	}
	exact := a
	exact.lost = false
	previous := s.obs.r[a.rid - 1]
	switch decide_replay(previous.used, s.args[a.rid - 1] == exact) {
	case .Replay:
		s.obs.res, s.obs.replayed = previous.res, true
		return true
	case .Conflict:
		refuse(s, "request_conflict")
		return true
	case .Fresh:
	}
	switch a.op {
	case .Init:
		return false
	case .Enqueue:
		step_enqueue(s, a)
	case .Transfer:
		step_transfer(s, a)
	case .Claim:
		step_claim(s, a)
	}
	return true
}

compare :: proc(s: ^State, expected: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	want := expected
	a, e := &s.obs, &want.obs
	ok := q.check_field(diffs, "res", e.res, a.res)
	ok = q.check_field(diffs, "replayed", e.replayed, a.replayed) && ok
	ok = q.check_field(diffs, "gen", e.gen, a.gen) && ok
	ok = q.check_field(diffs, "inserts", e.inserts, a.inserts) && ok
	ok = q.check_field(diffs, "bindings", fmt.tprint(e.b), fmt.tprint(a.b)) && ok
	ok = q.check_field(diffs, "candidates", fmt.tprint(e.c), fmt.tprint(a.c)) && ok
	ok = q.check_field(diffs, "effects", fmt.tprint(e.e), fmt.tprint(a.e)) && ok
	ok = q.check_field(diffs, "receipts", fmt.tprint(e.r), fmt.tprint(a.r)) && ok
	return ok
}

action_name :: proc(action: Action) -> string {
	switch action.op {
	case .Init:
		return "init"
	case .Enqueue:
		return "enqueue"
	case .Transfer:
		return "transfer"
	case .Claim:
		return "claim"
	}
	return "?"
}

cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "claim",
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
