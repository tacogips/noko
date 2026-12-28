package main

import "core:mem"
import "core:os"
import evs ".."
import q "../../../vendor/raven/quint-odin"

State :: struct { entries, prior: [2]Entry }
Entry :: struct {
	epoch, cursor: int,
	pending: bool,
	rules: [2]bool,
	receipts, launches: int,
	stopped, read_only: bool,
	suppressed: int,
}
Action :: struct {
	op: Op,
	source, rule, epoch: int,
	read_only: bool,
}
Op :: enum { Init, Offer, Hold, Settle, Interrupt, Reopen, Revoke, Commit }
OP := [Op]string{
	.Init = "init", .Offer = "offer", .Hold = "hold", .Settle = "settle",
	.Interrupt = "interrupt", .Reopen = "reopen", .Revoke = "revoke", .Commit = "commit",
}

fault :: proc(field: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, field, 0}
}

integer :: proc(row: q.Record, key: string) -> (int, q.Decode_Error) {
	return q.expect_int(q.field_value(row, key), int)
}

boolean :: proc(row: q.Record, key: string) -> (bool, q.Decode_Error) {
	return q.expect_bool(q.field_value(row, key))
}

action :: proc(row: q.Record, _: mem.Allocator) -> (a: Action, err: q.Decode_Error) {
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, {"op", "source", "rule", "epoch", "readonly"}) or_return
	op := q.expect_string(q.field_value(inp, "op")) or_return
	found := false
	for name, kind in OP {
		if op == name do a.op, found = kind, true
	}
	if !found do return {}, fault("op")
	a.source = integer(inp, "source") or_return
	a.rule = integer(inp, "rule") or_return
	a.epoch = integer(inp, "epoch") or_return
	a.read_only = boolean(inp, "readonly") or_return
	if a.source < 0 || a.source > 1 || a.rule < 0 || a.rule > 1 do return {}, fault("source or rule")
	return
}

expected :: proc(row: q.Record, _: mem.Allocator) -> (x: State, err: q.Decode_Error) {
	q.require_exact_fields(row, {"entries", "prior", "inp"}) or_return
	x.entries = decode_entries(row, "entries") or_return
	x.prior = decode_entries(row, "prior") or_return
	return
}

decode_entries :: proc(row: q.Record, field: string) -> (x: [2]Entry, err: q.Decode_Error) {
	entries := q.expect_list(q.field_value(row, field)) or_return
	if len(entries) != len(x) do return {}, fault(field)
	for item, i in entries {
		r := q.expect_record(item) or_return
		q.require_exact_fields(r, {"epoch", "cursor", "pending", "first", "second", "receipts", "launches",
			"stopped", "readonly", "suppressed"}) or_return
		entry := &x[i]
		entry.epoch = integer(r, "epoch") or_return
		entry.cursor = integer(r, "cursor") or_return
		entry.pending = boolean(r, "pending") or_return
		entry.rules[0] = boolean(r, "first") or_return
		entry.rules[1] = boolean(r, "second") or_return
		entry.receipts = integer(r, "receipts") or_return
		entry.launches = integer(r, "launches") or_return
		entry.stopped = boolean(r, "stopped") or_return
		entry.read_only = boolean(r, "readonly") or_return
		entry.suppressed = integer(r, "suppressed") or_return
	}
	return
}

init :: proc(s: ^State, a: Action) -> bool {
	if a.op != .Init do return false
	s.entries = {{epoch = 1}, {epoch = 1}}
	s.prior = s.entries
	return true
}

step :: proc(s: ^State, a: Action) -> bool {
	s.prior = s.entries
	e := &s.entries[a.source]
	current := evs.source_allowed(e.epoch == a.epoch, e.stopped)
	switch a.op {
	case .Init:
		return false
	case .Interrupt:
		e.stopped = true
	case .Reopen:
		e.stopped, e.read_only = false, a.read_only
	case .Revoke:
		e.epoch += 1
	case .Offer:
		if current {
			if e.read_only {
				e.suppressed += 1
			} else {
				e.pending = true
			}
		}
	case .Hold:
	case .Settle:
		if current && e.pending && !e.read_only {
			keys: [2]evs.Key
			for done, i in e.rules {
				if done do keys[i] = {"source", "head", "first" if i == 0 else "second"}
			}
			plan := evs.match_and_deduplicate(keys[:], {"source", "head", "first" if a.rule == 0 else "second"}, .Serve, e.read_only)
			if plan.step == .Dispatch {
				e.rules[a.rule] = true
				e.launches += 1
				if plan.append do e.receipts += 1
			}
		}
	case .Commit:
		remaining := int(!e.rules[0]) + int(!e.rules[1])
		if current && e.pending && !e.read_only && evs.source_commit_allowed(remaining, false) {
			s.entries[evs.source_checkpoint_slot(a.source)].cursor += 1
			e.pending, e.rules = false, {}
		}
	}
	return true
}

compare :: proc(s: ^State, x: State, diffs: ^[dynamic]q.Field_Diff) -> bool {
	prior := [2][10]string{
		{"prior.epoch[0]", "prior.cursor[0]", "prior.pending[0]", "prior.first[0]", "prior.second[0]",
		 "prior.receipts[0]", "prior.launches[0]", "prior.stopped[0]", "prior.readonly[0]", "prior.suppressed[0]"},
		{"prior.epoch[1]", "prior.cursor[1]", "prior.pending[1]", "prior.first[1]", "prior.second[1]",
		 "prior.receipts[1]", "prior.launches[1]", "prior.stopped[1]", "prior.readonly[1]", "prior.suppressed[1]"},
	}
	fields := [2][10]string{
		{"epoch[0]", "cursor[0]", "pending[0]", "first[0]", "second[0]", "receipts[0]", "launches[0]", "stopped[0]", "readonly[0]", "suppressed[0]"},
		{"epoch[1]", "cursor[1]", "pending[1]", "first[1]", "second[1]", "receipts[1]", "launches[1]", "stopped[1]", "readonly[1]", "suppressed[1]"},
	}
	ok := compare_entries(s.entries, x.entries, fields, diffs)
	return compare_entries(s.prior, x.prior, prior, diffs) && ok
}

compare_entries :: proc(s, x: [2]Entry, fields: [2][10]string, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := true
	for e, i in s {
		want, name := x[i], fields[i]
		ok = q.check_field(diffs, name[0], want.epoch, e.epoch) && ok
		ok = q.check_field(diffs, name[1], want.cursor, e.cursor) && ok
		ok = q.check_field(diffs, name[2], want.pending, e.pending) && ok
		ok = q.check_field(diffs, name[3], want.rules[0], e.rules[0]) && ok
		ok = q.check_field(diffs, name[4], want.rules[1], e.rules[1]) && ok
		ok = q.check_field(diffs, name[5], want.receipts, e.receipts) && ok
		ok = q.check_field(diffs, name[6], want.launches, e.launches) && ok
		ok = q.check_field(diffs, name[7], want.stopped, e.stopped) && ok
		ok = q.check_field(diffs, name[8], want.read_only, e.read_only) && ok
		ok = q.check_field(diffs, name[9], want.suppressed, e.suppressed) && ok
	}
	return ok
}

name :: proc(a: Action) -> string { return OP[a.op] }

main :: proc() {
	os.exit(q.run_cli(q.Driver(State, State, Action){
		name = "sources", decode_action = action, decode_expected = expected,
		apply_init = init, apply_step = step, compare = compare, action_name = name,
	}))
}
