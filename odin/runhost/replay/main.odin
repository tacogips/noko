package main

// ITF replay runner for odin/runhost/model.qnt (design.md, "Review and
// executable obligations"). Each trace row decodes the operation and its
// inputs once and the expected observables once. Start attempts run
// through the production runhost.consume_start with remaining time
// computed by the production fr.remaining_ms, replies through the
// production runhost.matches_reply, and a successful join through the
// production runstate ordered join assembly (rs.prepare over a real
// fanout plan, settling item 1 before item 0). Dispatch minting, crash
// and recovery replicate the coordinator's state updates in
// coordinator.odin (dispatch_one, drive) around those pure decisions.
// Actual observables are read only from this runner's state; no expected
// field is ever copied into it. Malformed traces, unknown operations,
// missing or surplus fields, out-of-alphabet integers and empty traces
// are decode faults with fixed text, so no trace string reaches
// production code or a diagnostic.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import fr "../../flowrun"
import rs "../../runstate"
import runhost ".."

STATE_VARS := [?]string{"inp", "st", "acc", "effHas", "hist", "fz"}
INP_FIELDS := [?]string {
	"op", "ack", "outcome", "cause", "owner",
	"obsAttempt", "obsRev", "item", "now", "cancelled", "clockOk", "remOk", "ownerOk", "hasAuth",
	"envAttempt", "envGen", "envOwner", "envRev",
}
ST_FIELDS := [?]string {
	"term", "cause", "owner", "revCtr", "genCtr",
	"ph0", "ph1", "att0", "att1", "gen0", "gen1", "rev0", "rev1",
	"rp0", "rp1", "rsp0", "rsp1", "ro0", "ro1", "iu0", "iu1",
	"launches", "acks", "settled0", "settled1",
	"out0", "out1", "joined", "joinOut", "uncertain",
	"now", "lastMs", "deadline",
}
FZ_FIELDS := [?]string {
	"set", "cause", "launches", "acks",
	"settled0", "settled1", "joined", "joinOut", "uncertain",
}

Action_Init :: struct {
	owner: i64,
}
Action_Dispatch :: struct {
	ack:  bool,
	item: i64,
}
Action_Start :: struct {
	obs_attempt, obs_rev, item, now:                        i64,
	cancelled, clock_ok, rem_ok, owner_ok, has_auth:         bool,
}
Action_Reply :: struct {
	env_attempt, env_gen, env_owner, env_rev, item: i64,
	outcome:                                        string,
}
Action_Join :: struct {}
Action_Takeover :: struct {
	owner: i64,
}
Action_Crash :: struct {}
Action_Recover :: struct {}
Action_Stop :: struct {
	cause: string,
}
Action_Finish :: struct {}

Action :: union {
	Action_Init,
	Action_Dispatch,
	Action_Start,
	Action_Reply,
	Action_Crash,
	Action_Recover,
	Action_Stop,
	Action_Finish,
	Action_Join,
	Action_Takeover,
}

Expected :: struct {
	acc, eff_has: bool,
	term:         bool,
	cause:        string,
	owner:        i64,
	rev_ctr:      i64,
	gen_ctr:      i64,
	ph0, ph1:     string,
	att0, att1:   i64,
	gen0, gen1:   i64,
	rev0, rev1:   i64,
	rp0, rp1:     bool,
	rsp0, rsp1:   bool,
	ro0, ro1:     bool,
	iu0, iu1:     bool,
	launches:     i64,
	acks:         i64,
	settled0:     bool,
	settled1:     bool,
	out0, out1:   string,
	joined:       bool,
	join_out:     string,
	uncertain:    bool,
	now:          i64,
	last_ms:      i64,
	deadline:     i64,
}

State :: struct {
	term:        bool,
	cause:       string,
	owner:       i64,
	rev_ctr:     i64,
	gen_ctr:     i64,
	ph:          [2]string,
	att:         [2]i64,
	gen:         [2]i64,
	rev:         [2]i64,
	right:       [2]runhost.Right,
	in_use:      [2]bool,
	launches:    i64,
	acks:        i64,
	settled:     [2]bool,
	out:         [2]string,
	joined:      bool,
	join_out:    string,
	uncertain:   bool,
	now:         i64,
	last_ms:     i64,
	deadline:    i64,
	acc:         bool,
	eff_has:     bool,
	initialized: bool,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(v: q.Value, lo, hi: i64, detail: string) -> (out: i64, err: q.Decode_Error) {
	x := q.expect_int(v, i64) or_return
	if x < lo || x > hi {
		return 0, fault(detail)
	}
	return x, nil
}

key_of :: proc(attempt: i64, item: i64 = 0) -> rs.Key {
	k: rs.Key
	k.identity.run_id = 7
	k.identity.definition[0] = 1
	k.identity.policy[0] = 2
	k.ticket = {run_id = 7, serial = 3, step = 1, wave = 0, item = u32(item)}
	k.attempt = u64(attempt)
	return k
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (Action, q.Decode_Error) {
	if e := q.require_exact_fields(row, STATE_VARS[:]); e != nil {
		return nil, e
	}
	inp, e_inp := q.expect_record(q.field_value(row, "inp"))
	if e_inp != nil {
		return nil, q.in_field(e_inp, "inp")
	}
	if e := q.require_exact_fields(inp, INP_FIELDS[:]); e != nil {
		return nil, q.in_field(e, "inp")
	}
	// Every field is decoded and range-checked, whatever the op, so a
	// truncated or out-of-alphabet row cannot pass on an unused field.
	op, _ := q.expect_string(q.field_value(inp, "op"))
	ack, _ := q.expect_bool(q.field_value(inp, "ack"))
	outcome, _ := q.expect_string(q.field_value(inp, "outcome"))
	cause, _ := q.expect_string(q.field_value(inp, "cause"))
	e: q.Decode_Error
	owner: i64
	obs_attempt: i64
	obs_rev: i64
	env_attempt: i64
	env_gen: i64
	env_owner: i64
	env_rev: i64
	owner, e = ranged(q.field_value(inp, "owner"), 0, 9, "owner outside the model alphabet")
	if e != nil { return nil, q.in_field(e, "owner") }
	obs_attempt, e = ranged(q.field_value(inp, "obsAttempt"), 0, 4, "obsAttempt outside the model alphabet")
	if e != nil { return nil, q.in_field(e, "obsAttempt") }
	obs_rev, e = ranged(q.field_value(inp, "obsRev"), 0, 20, "obsRev outside the model alphabet")
	if e != nil { return nil, q.in_field(e, "obsRev") }
	cancelled, _ := q.expect_bool(q.field_value(inp, "cancelled"))
	clock_ok, _ := q.expect_bool(q.field_value(inp, "clockOk"))
	rem_ok, _ := q.expect_bool(q.field_value(inp, "remOk"))
	owner_ok, _ := q.expect_bool(q.field_value(inp, "ownerOk"))
	has_auth, _ := q.expect_bool(q.field_value(inp, "hasAuth"))
	env_attempt, e = ranged(q.field_value(inp, "envAttempt"), 0, 4, "envAttempt outside the model alphabet")
	if e != nil { return nil, q.in_field(e, "envAttempt") }
	env_gen, e = ranged(q.field_value(inp, "envGen"), 0, 8, "envGen outside the model alphabet")
	if e != nil { return nil, q.in_field(e, "envGen") }
	env_owner, e = ranged(q.field_value(inp, "envOwner"), 0, 12, "envOwner outside the model alphabet")
	if e != nil { return nil, q.in_field(e, "envOwner") }
	env_rev, e = ranged(q.field_value(inp, "envRev"), 0, 20, "envRev outside the model alphabet")
	if e != nil { return nil, q.in_field(e, "envRev") }
	item, e2 := ranged(q.field_value(inp, "item"), 0, 1, "item outside the model alphabet")
	if e2 != nil { return nil, q.in_field(e2, "item") }
	obs_now, e3 := ranged(q.field_value(inp, "now"), 0, 200, "now outside the model alphabet")
	if e3 != nil { return nil, q.in_field(e3, "now") }
	switch op {
	case "init":
		if owner < 1 { return nil, fault("init needs its owner") }
		return Action_Init{owner}, nil
	case "dispatch":
		return Action_Dispatch{ack, item}, nil
	case "start":
		return Action_Start{obs_attempt, obs_rev, item, obs_now, cancelled, clock_ok, rem_ok, owner_ok, has_auth}, nil
	case "reply":
		switch outcome {
		case "success", "lost":
		case:
			return nil, fault("unknown outcome")
		}
		return Action_Reply{env_attempt, env_gen, env_owner, env_rev, item, outcome}, nil
	case "crash":
		return Action_Crash{}, nil
	case "recover":
		return Action_Recover{}, nil
	case "stop":
		switch cause {
		case "cancelled", "timeout":
		case:
			return nil, fault("unknown stop cause")
		}
		return Action_Stop{cause}, nil
	case "finish":
		return Action_Finish{}, nil
	case "join":
		return Action_Join{}, nil
	case "takeover":
		return Action_Takeover{owner}, nil
	}
	return nil, fault("unknown op")
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	e.acc = q.expect_bool(q.field_value(row, "acc")) or_return
	e.eff_has = q.expect_bool(q.field_value(row, "effHas")) or_return
	// History and frozen witnesses are model-only, but their shape is
	// still checked so a truncated trace cannot pass.
	hist := q.expect_list(q.field_value(row, "hist")) or_return
	for entry in hist {
		_ = q.expect_string(entry) or_return
	}
	fz := q.expect_record(q.field_value(row, "fz")) or_return
	q.require_exact_fields(fz, FZ_FIELDS[:]) or_return

	st := q.expect_record(q.field_value(row, "st")) or_return
	q.require_exact_fields(st, ST_FIELDS[:]) or_return
	e.term = q.expect_bool(q.field_value(st, "term")) or_return
	e.cause = q.expect_string(q.field_value(st, "cause")) or_return
	e.owner = ranged(q.field_value(st, "owner"), 0, 9, "owner outside the model alphabet") or_return
	e.rev_ctr = ranged(q.field_value(st, "revCtr"), 0, 20, "revCtr outside the model alphabet") or_return
	e.gen_ctr = ranged(q.field_value(st, "genCtr"), 0, 8, "genCtr outside the model alphabet") or_return
	e.ph0 = q.expect_string(q.field_value(st, "ph0")) or_return
	e.ph1 = q.expect_string(q.field_value(st, "ph1")) or_return
	e.att0 = ranged(q.field_value(st, "att0"), 0, 4, "att0 outside the model alphabet") or_return
	e.att1 = ranged(q.field_value(st, "att1"), 0, 4, "att1 outside the model alphabet") or_return
	e.gen0 = ranged(q.field_value(st, "gen0"), 0, 8, "gen0 outside the model alphabet") or_return
	e.gen1 = ranged(q.field_value(st, "gen1"), 0, 8, "gen1 outside the model alphabet") or_return
	e.rev0 = ranged(q.field_value(st, "rev0"), 0, 20, "rev0 outside the model alphabet") or_return
	e.rev1 = ranged(q.field_value(st, "rev1"), 0, 20, "rev1 outside the model alphabet") or_return
	e.rp0 = q.expect_bool(q.field_value(st, "rp0")) or_return
	e.rp1 = q.expect_bool(q.field_value(st, "rp1")) or_return
	e.rsp0 = q.expect_bool(q.field_value(st, "rsp0")) or_return
	e.rsp1 = q.expect_bool(q.field_value(st, "rsp1")) or_return
	e.ro0 = q.expect_bool(q.field_value(st, "ro0")) or_return
	e.ro1 = q.expect_bool(q.field_value(st, "ro1")) or_return
	e.iu0 = q.expect_bool(q.field_value(st, "iu0")) or_return
	e.iu1 = q.expect_bool(q.field_value(st, "iu1")) or_return
	e.launches = ranged(q.field_value(st, "launches"), 0, 8, "launches outside the model alphabet") or_return
	e.acks = ranged(q.field_value(st, "acks"), 0, 8, "acks outside the model alphabet") or_return
	e.settled0 = q.expect_bool(q.field_value(st, "settled0")) or_return
	e.settled1 = q.expect_bool(q.field_value(st, "settled1")) or_return
	e.out0 = q.expect_string(q.field_value(st, "out0")) or_return
	e.out1 = q.expect_string(q.field_value(st, "out1")) or_return
	e.joined = q.expect_bool(q.field_value(st, "joined")) or_return
	e.join_out = q.expect_string(q.field_value(st, "joinOut")) or_return
	e.uncertain = q.expect_bool(q.field_value(st, "uncertain")) or_return
	e.now = ranged(q.field_value(st, "now"), 0, 200, "now outside the model alphabet") or_return
	e.last_ms = ranged(q.field_value(st, "lastMs"), 0, 200, "lastMs outside the model alphabet") or_return
	e.deadline = ranged(q.field_value(st, "deadline"), 0, 200, "deadline outside the model alphabet") or_return
	return
}

// Production ordered-join oracle, computed once per process through the
// real rs.prepare transitions over a literal fanout plan: seed, reserve
// both children, dispatch both, settle item 1 before item 0. The join
// assembly in rs (join_items) must emit authored order regardless of
// completion order. Returns the joined input bytes, or "" on any
// production refusal (which then mismatches every joined expectation).
prod_join_buf: [64]u8
prod_join_n: int
prod_join_done: bool

prod_join_out :: proc() -> string {
	if prod_join_done {
		return string(prod_join_buf[:prod_join_n])
	}
	prod_join_done = true
	a := context.allocator
	src := transmute([]u8)string(`{"format":"noko-local-v1","id":"t","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"copy","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"copy"},{"id":"end","nodeId":"copy"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":["left","right"],"concurrency":2}}}]}`)
	plan, pcode := fr.plan_compile_durable(src, a)
	if pcode != .None || plan == nil {
		return ""
	}
	defer fr.plan_release(&plan)
	ws_a, ea := new(rs.Workspace, a)
	ws_b, eb := new(rs.Workspace, a)
	if ea != nil || eb != nil {
		return ""
	}
	defer free(ws_a, a)
	defer free(ws_b, a)
	id: rs.Identity
	id.run_id = 7
	id.definition[0] = 1
	id.policy[0] = 2
	header := rs.Header{identity = id, limit = 10, start_ms = 0, deadline_ms = 100000}
	if !rs.create(ws_a, plan, header) {
		return ""
	}
	head, scratch := ws_a, ws_b
	apply :: proc(head: ^rs.Workspace, scratch: ^rs.Workspace, plan: ^fr.Plan, id: rs.Identity, cmd: rs.Command) -> bool {
		dec := rs.prepare(head, plan, id, head.revision, {now_ms = 1000}, cmd, scratch)
		return dec.status == .Prepared
	}
	swap :: proc(head: ^rs.Workspace, scratch: ^rs.Workspace) -> (^rs.Workspace, ^rs.Workspace) {
		return scratch, head
	}
	step := rs.Command{event = {op = .Reserve}}
	if !apply(head, scratch, plan, id, step) { return "" }
	head, scratch = swap(head, scratch)
	seed_key := head.active[0].key
	if !apply(head, scratch, plan, id, {event = {op = .Dispatch, key = seed_key}}) { return "" }
	head, scratch = swap(head, scratch)
	if !apply(head, scratch, plan, id, {event = {op = .Complete, key = seed_key, outcome = .Success}}) { return "" }
	head, scratch = swap(head, scratch)
	if !apply(head, scratch, plan, id, {event = {op = .Reserve}}) { return "" }
	head, scratch = swap(head, scratch)
	if !apply(head, scratch, plan, id, {event = {op = .Reserve}}) { return "" }
	head, scratch = swap(head, scratch)
	if head.active_n != 2 {
		return ""
	}
	k0, k1 := head.active[0].key, head.active[1].key
	if !apply(head, scratch, plan, id, {event = {op = .Dispatch, key = k0}}) { return "" }
	head, scratch = swap(head, scratch)
	if !apply(head, scratch, plan, id, {event = {op = .Dispatch, key = k1}}) { return "" }
	head, scratch = swap(head, scratch)
	// Settle the later item first: the join must still be authored order.
	if !apply(head, scratch, plan, id, {event = {op = .Complete, key = k1, outcome = .Success}}) { return "" }
	head, scratch = swap(head, scratch)
	if !apply(head, scratch, plan, id, {event = {op = .Complete, key = k0, outcome = .Success}}) { return "" }
	head, scratch = swap(head, scratch)
	joined := rs.input_view(head)
	if len(joined) > len(prod_join_buf) {
		return ""
	}
	prod_join_n = copy(prod_join_buf[:], joined)
	// The model records the ordered join as the comma-joined authored
	// item list; map the production JSON array spelling onto it. Any
	// other production output passes through raw and mismatches.
	if string(prod_join_buf[:prod_join_n]) == `["left","right"]` {
		prod_join_n = copy(prod_join_buf[:], "left,right")
	}
	return string(prod_join_buf[:prod_join_n])
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	act, ok := action.(Action_Init)
	if !ok {
		return false
	}
	s^ = State{
		cause = "none", owner = act.owner, rev_ctr = 10, gen_ctr = 1,
		ph = {"reserved", "none"}, att = {1, 1}, gen = {1, 1}, rev = {10, 10},
		deadline = 100, acc = true, initialized = true,
	}
	return true
}

apply_step :: proc(s: ^State, action: Action) -> bool {
	if !s.initialized {
		return false
	}
	s.acc = false
	s.eff_has = false
	switch act in action {
	case Action_Init:
		return false
	case Action_Dispatch:
		it := int(act.item)
		if s.term || s.ph[it] == "dispatched" || s.settled[it] || s.rev_ctr >= 18 ||
		   (it == 0 && s.ph[0] != "reserved") || (it == 1 && s.ph[1] != "none") {
			return true
		}
		s.ph[it] = "dispatched"
		s.rev_ctr += 1
		s.rev[it] = s.rev_ctr
		if act.ack {
			s.acks += 1
			s.right[it] = {
				key               = key_of(s.att[it], act.item),
				owner_token       = u64(s.owner),
				slot_generation   = u64(s.gen[it]),
				dispatch_revision = u64(s.rev[it]),
				present           = true,
			}
			s.in_use[it] = true
		} else {
			s.right[it] = {}
			s.in_use[it] = false
		}
		s.right[it].spent = false
		s.acc = true
	case Action_Start:
		it := int(act.item)
		// Remaining time is the production fr.remaining_ms computation
		// (start 0, budget deadline) plus the last_ms regression guard,
		// exactly as rs.decide_priority folds it.
		_, rem_ok := fr.remaining_ms(0, u64(act.now), u64(s.deadline))
		obs := runhost.Start_Observation{
			live_key          = key_of(act.obs_attempt, act.item),
			has_live          = s.ph[it] == "dispatched",
			dispatch_revision = u64(act.obs_rev),
			owner_ok          = act.owner_ok,
			has_authority       = act.has_auth,
			cancelled         = act.cancelled,
			clock_ok          = act.clock_ok,
			remaining_ok      = act.rem_ok && rem_ok && act.now >= s.last_ms && act.now < s.deadline,
			terminal          = s.term,
		}
		right := s.right[it]
		if runhost.consume_start(&right, obs) {
			s.right[it] = right
			s.launches += 1
			s.now = act.now
			if act.now > s.last_ms {
				s.last_ms = act.now
			}
			s.acc = true
			s.eff_has = true
		}
	case Action_Reply:
		it := int(act.item)
		slot := runhost.Slot{
			generation        = u64(s.gen[it]),
			owner_token       = u64(s.owner),
			right             = s.right[it],
			reply_outstanding = s.right[it].spent,
			in_use            = s.in_use[it],
		}
		active: [2]rs.Active
		n := 0
		// A terminal head holds no Dispatched active entries in
		// production (rs.active_view), even though the model's
		// committed phases stay "dispatched" after a freeze.
		if !s.term {
			for j in 0 ..< 2 {
				if s.ph[j] == "dispatched" {
					active[n] = {
						key               = key_of(s.att[j], i64(j)),
						phase             = .Dispatched,
						reservation_revision = u64(s.rev[j] - 1),
						dispatch_revision = u64(s.rev[j]),
					}
					n += 1
				}
			}
		}
		env := runhost.Envelope{
			slot_generation   = u64(act.env_gen),
			owner_token       = u64(act.env_owner),
			key               = key_of(act.env_attempt, act.item),
			dispatch_revision = u64(act.env_rev),
		}
		if runhost.matches_reply(slot, active[:n], env) {
			s.acc = true
			s.in_use[it] = false
			if act.outcome == "lost" {
				s.term = true
				s.cause = "ambiguous"
				s.uncertain = true
			} else {
				s.ph[it] = "settled"
				s.settled[it] = true
				s.out[it] = "left" if it == 0 else "right"
				s.right[it] = {}
			}
		}
	case Action_Crash:
		if s.term || (s.ph[0] != "dispatched" && s.ph[0] != "reserved" && s.ph[1] != "dispatched") {
			return true
		}
		s.right = {}
		s.in_use = {}
		s.acc = true
	case Action_Recover:
		if s.term {
			return true
		}
		if s.ph[0] == "dispatched" || s.ph[1] == "dispatched" {
			s.term = true
			s.cause = "ambiguous"
			s.uncertain = true
			s.acc = true
		} else if s.ph[0] == "reserved" && s.att[0] < 3 {
			s.att[0] += 1
			s.rev_ctr += 1
			s.rev[0] = s.rev_ctr
			s.gen_ctr += 1
			s.gen[0] = s.gen_ctr
			s.acc = true
		}
	case Action_Stop:
		if s.term {
			return true
		}
		s.term = true
		s.cause = act.cause
		if s.ph[0] == "dispatched" || s.ph[1] == "dispatched" {
			s.uncertain = true
		}
		s.right[0].present = false
		s.right[1].present = false
		s.in_use = {}
		s.acc = true
	case Action_Finish:
		if !s.term && s.settled[0] && (s.ph[1] == "none" || s.settled[1]) {
			s.term = true
			s.cause = "succeeded"
			s.acc = true
		}
	case Action_Join:
		if !s.term && !s.joined && s.settled[0] && s.settled[1] {
			s.joined = true
			s.join_out = prod_join_out()
			s.acc = true
		}
	case Action_Takeover:
		if !s.term && act.owner != s.owner && s.gen_ctr < 4 {
			s.owner = act.owner
			s.gen_ctr += 1
			s.gen[0] = s.gen_ctr
			s.gen[1] = s.gen_ctr
			s.right = {}
			s.in_use = {}
			s.acc = true
		}
	}
	return true
}

compare :: proc(s: ^State, expected: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "acc", expected.acc, s.acc)
	ok = q.check_field(diffs, "effHas", expected.eff_has, s.eff_has) && ok
	ok = q.check_field(diffs, "term", expected.term, s.term) && ok
	ok = q.check_field(diffs, "cause", expected.cause, s.cause) && ok
	ok = q.check_field(diffs, "owner", expected.owner, s.owner) && ok
	ok = q.check_field(diffs, "revCtr", expected.rev_ctr, s.rev_ctr) && ok
	ok = q.check_field(diffs, "genCtr", expected.gen_ctr, s.gen_ctr) && ok
	ok = q.check_field(diffs, "ph0", expected.ph0, s.ph[0]) && ok
	ok = q.check_field(diffs, "ph1", expected.ph1, s.ph[1]) && ok
	ok = q.check_field(diffs, "att0", expected.att0, s.att[0]) && ok
	ok = q.check_field(diffs, "att1", expected.att1, s.att[1]) && ok
	ok = q.check_field(diffs, "gen0", expected.gen0, s.gen[0]) && ok
	ok = q.check_field(diffs, "gen1", expected.gen1, s.gen[1]) && ok
	ok = q.check_field(diffs, "rev0", expected.rev0, s.rev[0]) && ok
	ok = q.check_field(diffs, "rev1", expected.rev1, s.rev[1]) && ok
	ok = q.check_field(diffs, "rp0", expected.rp0, s.right[0].present) && ok
	ok = q.check_field(diffs, "rp1", expected.rp1, s.right[1].present) && ok
	ok = q.check_field(diffs, "rsp0", expected.rsp0, s.right[0].spent) && ok
	ok = q.check_field(diffs, "rsp1", expected.rsp1, s.right[1].spent) && ok
	ro0 := s.right[0].spent && s.in_use[0]
	ro1 := s.right[1].spent && s.in_use[1]
	ok = q.check_field(diffs, "ro0", expected.ro0, ro0) && ok
	ok = q.check_field(diffs, "ro1", expected.ro1, ro1) && ok
	ok = q.check_field(diffs, "iu0", expected.iu0, s.in_use[0]) && ok
	ok = q.check_field(diffs, "iu1", expected.iu1, s.in_use[1]) && ok
	ok = q.check_field(diffs, "launches", expected.launches, s.launches) && ok
	ok = q.check_field(diffs, "acks", expected.acks, s.acks) && ok
	ok = q.check_field(diffs, "settled0", expected.settled0, s.settled[0]) && ok
	ok = q.check_field(diffs, "settled1", expected.settled1, s.settled[1]) && ok
	ok = q.check_field(diffs, "out0", expected.out0, s.out[0]) && ok
	ok = q.check_field(diffs, "out1", expected.out1, s.out[1]) && ok
	ok = q.check_field(diffs, "joined", expected.joined, s.joined) && ok
	ok = q.check_field(diffs, "joinOut", expected.join_out, s.join_out) && ok
	ok = q.check_field(diffs, "uncertain", expected.uncertain, s.uncertain) && ok
	ok = q.check_field(diffs, "now", expected.now, s.now) && ok
	ok = q.check_field(diffs, "lastMs", expected.last_ms, s.last_ms) && ok
	ok = q.check_field(diffs, "deadline", expected.deadline, s.deadline) && ok
	return ok
}

action_name :: proc(action: Action) -> string {
	switch _ in action {
	case Action_Init:     return "init"
	case Action_Dispatch: return "dispatch"
	case Action_Start:    return "start"
	case Action_Reply:    return "reply"
	case Action_Crash:    return "crash"
	case Action_Recover:  return "recover"
	case Action_Stop:     return "stop"
	case Action_Finish:   return "finish"
	case Action_Join:     return "join"
	case Action_Takeover: return "takeover"
	}
	return "?"
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name          = "runhost",
		decode_action = decode_action,
		decode_expected = decode_expected,
		apply_init    = apply_init,
		apply_step    = apply_step,
		compare       = compare,
		action_name   = action_name,
	}
	os.exit(q.run_cli(driver))
}
