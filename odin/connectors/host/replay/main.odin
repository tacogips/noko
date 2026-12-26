// Replays Quint traces of odin/connectors/host/model.qnt through the public production
// decisions of the connector host: change_step (apply and publish_result), reopen,
// decide_resolve and decide_invoke with counting hooks. Expected values come only from the
// trace. Each row compares the current slot, the pending slot, the previous state, the
// refusal, the handler call count, the confirmation and the receipt counters field by
// field. Run with trace paths as arguments.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:reflect"
import q "../../../../vendor/raven/quint-odin"
import host ".."

Slot_View :: struct {
	state:   string,
	gen:     u64,
	release: u64,
	floor:   u64,
	grant:   bool,
	issued:  u64,
	expiry:  u64,
}

Expected_State :: struct {
	cur, pend:                           Slot_View,
	mode, reason:                        string,
	dispatches, receipts, calls:         u64,
	confirmed:                           bool,
}

Action :: struct {
	kind, cancel, handler, publish, observed: string,
	rel, gen, now, expiry, done:             u64,
	pinok, newpinok, capok, ownerok, storeok, targetok, sizeok: bool,
	gen0, floor0:                            u64, // initial slot, from the first state
}

Expected :: struct {
	st, prev: Expected_State,
	eff:      string,
}

Snapshot :: struct {
	cell:                         host.Cell,
	dispatches, receipts, calls:  u64,
	reason:                       string,
	confirmed:                    bool,
}

Replay_State :: struct {
	now, before: Snapshot,
	eff:         string,
	started:     bool,
}

inits, steps: int

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

num :: proc(r: q.Record, field: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), u64)
}

decode_slot :: proc(v: q.Value) -> (s: Slot_View, err: q.Decode_Error) {
	r := q.expect_record(v) or_return
	q.require_exact_fields(r, {"state", "gen", "release", "floor", "grant", "issued", "expiry"}) or_return
	s.state = q.expect_string(q.field_value(r, "state")) or_return
	s.gen = num(r, "gen") or_return
	s.release = num(r, "release") or_return
	s.floor = num(r, "floor") or_return
	s.grant = q.expect_bool(q.field_value(r, "grant")) or_return
	s.issued = num(r, "issued") or_return
	s.expiry = num(r, "expiry") or_return
	return s, nil
}

decode_state :: proc(row: q.Record, name: string) -> (s: Expected_State, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, name)) or_return
	q.require_exact_fields(r, {"cur", "pend", "mode", "dispatches", "receipts", "reason", "calls", "confirmed"}) or_return
	s.cur = decode_slot(q.field_value(r, "cur")) or_return
	s.pend = decode_slot(q.field_value(r, "pend")) or_return
	s.mode = q.expect_string(q.field_value(r, "mode")) or_return
	s.reason = q.expect_string(q.field_value(r, "reason")) or_return
	s.dispatches = num(r, "dispatches") or_return
	s.receipts = num(r, "receipts") or_return
	s.calls = num(r, "calls") or_return
	s.confirmed = q.expect_bool(q.field_value(r, "confirmed")) or_return
	return s, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"st", "prev", "inp", "eff"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"kind", "rel", "gen", "pinok", "newpinok", "capok", "now", "expiry", "ownerok", "storeok", "targetok", "sizeok", "done", "cancel", "handler", "publish", "observed"}) or_return
	v.kind = q.expect_string(q.field_value(r, "kind")) or_return
	v.cancel = q.expect_string(q.field_value(r, "cancel")) or_return
	v.handler = q.expect_string(q.field_value(r, "handler")) or_return
	v.publish = q.expect_string(q.field_value(r, "publish")) or_return
	v.observed = q.expect_string(q.field_value(r, "observed")) or_return
	v.rel = num(r, "rel") or_return
	v.gen = num(r, "gen") or_return
	v.now = num(r, "now") or_return
	v.expiry = num(r, "expiry") or_return
	v.done = num(r, "done") or_return
	v.pinok = q.expect_bool(q.field_value(r, "pinok")) or_return
	v.newpinok = q.expect_bool(q.field_value(r, "newpinok")) or_return
	v.capok = q.expect_bool(q.field_value(r, "capok")) or_return
	v.ownerok = q.expect_bool(q.field_value(r, "ownerok")) or_return
	v.storeok = q.expect_bool(q.field_value(r, "storeok")) or_return
	v.targetok = q.expect_bool(q.field_value(r, "targetok")) or_return
	v.sizeok = q.expect_bool(q.field_value(r, "sizeok")) or_return
	if v.rel > 2 || v.gen > 64 || v.now > 1000 || v.done > 2000 {return {}, bad("input outside model")}
	if v.kind == "init" {
		st := decode_state(row, "st") or_return
		v.gen0, v.floor0 = st.cur.gen, st.cur.floor
	}
	return v, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	e.st = decode_state(row, "st") or_return
	e.prev = decode_state(row, "prev") or_return
	e.eff = q.expect_string(q.field_value(row, "eff")) or_return
	return e, nil
}

// ---- fixed identities ------------------------------------------------------------------

STORE :: host.Digest{0 = 7}
OTHER_STORE :: host.Digest{0 = 8}
TARGET :: host.Digest{0 = 9}
OTHER_TARGET :: host.Digest{0 = 10}
OWNER :: u32(501)
CEIL :: host.Ceilings{100, 50}

pin_of :: proc(rel: u64) -> host.Digest {
	d: host.Digest
	d[0] = u8(rel)
	d[1] = 0x5a
	return d
}

flip :: proc(d: host.Digest) -> host.Digest {
	n := d
	n[31] ~= 0x55
	return n
}

// ---- counting hooks ---------------------------------------------------------------------

Counting :: struct {
	reads:      [3]u64,
	n_reads:    int,
	cancel_at:  int, // cancelled() is true from this call on, 0 never
	n_cancel:   int,
	status:     host.Dispatch_Status,
	dispatched: u64,
}

counting_hooks :: proc(c: ^Counting) -> host.Hooks {
	return host.Hooks {
		ctx = c,
		now = proc(ctx: rawptr) -> (u64, bool) {
			x := (^Counting)(ctx)
			i := min(x.n_reads, len(x.reads) - 1)
			x.n_reads += 1
			return x.reads[i], true
		},
		cancelled = proc(ctx: rawptr) -> bool {
			x := (^Counting)(ctx)
			x.n_cancel += 1
			return x.cancel_at != 0 && x.n_cancel >= x.cancel_at
		},
		dispatch = proc(ctx: rawptr) -> host.Dispatch_Status {
			x := (^Counting)(ctx)
			x.dispatched += 1
			return x.status
		},
	}
}

request_of :: proc(s: host.Slot, a: Action) -> host.Request {
	r := host.Request {
		owner      = OWNER if a.ownerok else OWNER + 1,
		store      = STORE if a.storeok else OTHER_STORE,
		route      = s.route,
		release    = s.release,
		pin        = s.pin if a.pinok else flip(s.pin),
		generation = a.gen,
		target     = TARGET if a.targetok else OTHER_TARGET,
		input_size = 10 if a.sizeok else 101,
		input_cap  = 100,
		output_cap = 50,
	}
	return r
}

change_of :: proc(c: host.Cell, a: Action) -> (host.Change_Request, bool) {
	kind: host.Change
	switch a.kind {
	case "install": kind = .Install
	case "activate": kind = .Activate
	case "revoke": kind = .Revoke
	case "upgrade": kind = .Upgrade
	case "remove": kind = .Remove
	case: return {}, false
	}
	g := host.Grant {
		owner      = OWNER,
		store      = STORE,
		expiry     = a.expiry,
		target     = TARGET,
		input_cap  = 100 if a.capok else 101,
		output_cap = 50,
	}
	return host.Change_Request {
			kind                = kind,
			expected_generation = a.gen,
			expected_pin        = c.slot.pin if a.pinok else flip(c.slot.pin),
			release             = u32(a.rel),
			new_pin             = pin_of(a.rel) if a.newpinok else flip(pin_of(a.rel)),
			linked_pin          = pin_of(a.rel),
			grant               = g,
			ceilings            = CEIL,
			now                 = a.now,
		},
		true
}

apply_init :: proc(s: ^Replay_State, a: Action) -> bool {
	if a.kind != "init" {return false}
	s^ = {}
	slot := host.Slot {
		route      = 1,
		generation = a.gen0,
		floor      = u32(a.floor0),
	}
	s.now.cell = host.Cell {
		slot    = slot,
		pending = slot,
		mode    = .Ready,
	}
	s.now.reason = "None"
	s.before = s.now
	s.eff = "None"
	s.started = true
	inits += 1
	return true
}

publish_of :: proc(name: string) -> host.Publish {
	switch name {
	case "failed": return .Failed
	case "ambiguous": return .Ambiguous
	}
	return .Done
}

apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
	if !s.started {return false}
	s.before = s.now
	steps += 1
	n := &s.now
	switch a.kind {
	case "install", "activate", "revoke", "upgrade", "remove":
		req, ok := change_of(n.cell, a)
		if !ok {return false}
		cell, why, confirmed := host.change_step(n.cell, req, publish_of(a.publish))
		n.cell = cell
		n.reason = reflect.enum_string(why)
		n.calls, n.confirmed = 0, confirmed
		s.eff = "Refused"
		if confirmed {
			s.eff = "Confirmed"
		} else if why == .Unknown_Write && s.before.cell.mode == .Ready {
			s.eff = "Unknown"
		}
	case "resolve":
		c := Counting {
			reads     = {a.now, a.now, a.done},
			cancel_at = 1 if a.cancel == "before" else 0,
		}
		why := host.decide_resolve(n.cell.slot, CEIL, request_of(n.cell.slot, a), n.cell.mode, counting_hooks(&c))
		n.reason = reflect.enum_string(why)
		n.calls, n.confirmed = 0, false
		s.eff = "Resolved" if why == .None else "Refused"
		if c.dispatched != 0 {return false}
	case "invoke":
		c := Counting {
			reads = {a.now, a.now, a.done},
		}
		switch a.cancel {
		case "before": c.cancel_at = 1
		case "edge": c.cancel_at = 2
		case "during": c.cancel_at = 3
		}
		switch a.handler {
		case "fail": c.status = .Handler_Failed
		case "limit": c.status = .Limit
		case "alloc": c.status = .Allocation
		}
		out := host.decide_invoke(n.cell.slot, CEIL, request_of(n.cell.slot, a), n.cell.mode, counting_hooks(&c))
		n.reason = reflect.enum_string(out.reason)
		n.calls, n.confirmed = u64(out.calls), out.confirmed
		// The call count the decision reports must equal the handler calls actually made.
		if u64(out.calls) != c.dispatched {return false}
		n.dispatches += c.dispatched
		if out.confirmed {n.receipts += 1}
		s.eff = "Confirmed" if out.confirmed else "Refused"
	case "reopen":
		o: host.Observed
		switch a.observed {
		case "old": o = .Old
		case "new": o = .New
		case: o = .Other
		}
		cell, why := host.reopen(n.cell, o)
		n.cell = cell
		n.reason = reflect.enum_string(why)
		n.calls, n.confirmed = 0, false
		s.eff = "Reopened" if why == .None else "Refused"
	case:
		s.eff = "None"
	}
	return true
}

view_of :: proc(s: host.Slot) -> Slot_View {
	return Slot_View {
		state = reflect.enum_string(s.state),
		gen = s.generation,
		release = u64(s.release),
		floor = u64(s.floor),
		grant = s.grant != host.Grant{},
		issued = s.grant.issued,
		expiry = s.grant.expiry,
	}
}

cmp_slot :: proc(diffs: ^[dynamic]q.Field_Diff, label: string, want: Slot_View, got: Slot_View) -> bool {
	ok := q.check_field(diffs, fmt.tprintf("%s.state", label), want.state, got.state)
	ok = q.check_field(diffs, fmt.tprintf("%s.gen", label), want.gen, got.gen) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.release", label), want.release, got.release) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.floor", label), want.floor, got.floor) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.grant", label), want.grant, got.grant) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.issued", label), want.issued, got.issued) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.expiry", label), want.expiry, got.expiry) && ok
	return ok
}

cmp_state :: proc(diffs: ^[dynamic]q.Field_Diff, label: string, want: Expected_State, got: Snapshot) -> bool {
	ok := cmp_slot(diffs, fmt.tprintf("%s.cur", label), want.cur, view_of(got.cell.slot))
	ok = cmp_slot(diffs, fmt.tprintf("%s.pend", label), want.pend, view_of(got.cell.pending)) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.mode", label), want.mode, fmt.tprint(got.cell.mode)) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.reason", label), want.reason, got.reason) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.dispatches", label), want.dispatches, got.dispatches) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.receipts", label), want.receipts, got.receipts) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.calls", label), want.calls, got.calls) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.confirmed", label), want.confirmed, got.confirmed) && ok
	return ok
}

compare :: proc(s: ^Replay_State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := cmp_state(diffs, "st", e.st, s.now)
	ok = cmp_state(diffs, "prev", e.prev, s.before) && ok
	ok = q.check_field(diffs, "eff", e.eff, s.eff) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.kind}

cleanup :: proc(s: ^Replay_State) {
	s^ = {}
}

main :: proc() {
	driver := q.Driver(Replay_State, Expected, Action){
		name = "connectorhost", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if inits == 0 || steps == 0 {
		fmt.eprintln("connectorhost replay: no trace rows were replayed")
		os.exit(1)
	}
	fmt.printf("connectorhost replay ok: %d traces, %d steps\n", inits, steps)
}
