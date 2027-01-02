package main

// ITF replay for odin/agentusage/model.qnt. Each row is decoded twice:
// inputs drive the production agentusage ledger; expected observables are
// compared only against production snapshots/summary. No expected field
// is copied into the ledger. Owner codes mirror model.qnt exactly.

import "core:mem"
import "core:fmt"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import au ".."
import agent "../../../vendor/miko/agent"

STATE_VARS := [?]string{"inp", "st", "status", "prevChk", "histOwners", "acceptedEvents", "prevSlots", "reference"}
INP_FIELDS := [?]string{"op", "runId", "keyRun", "serial", "owner", "seq", "epoch", "kind", "disp", "mode", "sample"}
ST_FIELDS := [?]string{"initialized", "runId", "slots", "sum"}
SUM_FIELDS := [?]string{"pending", "sealed", "inSum", "inKnown", "inTotal", "costSum", "costKnown", "costTotal"}
SLOT_FIELDS := [?]string{"phase", "kOwner", "kRun", "kSerial", "epoch", "seq", "curAdd", "bankSum", "bankKnown", "curGauge", "disp", "last"}
LAST_FIELDS := [?]string{"present", "fin", "seq", "epoch", "kind", "disp", "mode", "sample"}

Action :: struct {
	op: string,
	run_id, key_run, serial, owner, seq, epoch, sample: i64,
	kind: string,
	disp: string,
	mode: string,
}

Last_Exp :: struct {
	present, fin: bool,
	seq, epoch: i64,
	kind, disp, mode: string,
	sample: i64, // preset index; -1 means the empty canonical sample
}

Slot_Exp :: struct {
	phase, disp: string,
	k_owner, k_run, k_serial, epoch, seq: i64,
	cur_add, bank_sum, bank_known: [6]i64,
	cur_gauge: [2]i64,
	last: Last_Exp,
}

Expected :: struct {
	status: string,
	accepted: [256]Action,
	accepted_count: int,
	ref_slots: [2]Slot_Exp,
	ref_rows: [2]Slot_Exp,
	ref_row_count: int,
	ref_summaries: [3]Summary_Ref,
	initialized: bool,
	run_id: i64,
	slots: [2]Slot_Exp,
	pending, sealed, in_sum, in_known, in_total, cost_sum, cost_known, cost_total: i64,
}

Field_Ref :: struct { sum, known, total, full_rows: i64, classification: string }
Summary_Ref :: struct { pending, sealed: i64, dispositions: [6]i64, fields: [6]Field_Ref }

State :: struct {
	ledger: ^au.Ledger,
	status: au.Status,
 accepted: [256]Action,
 accepted_count: int,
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

status_name :: proc(s: au.Status) -> string {
	switch s {
	case .Invalid: return "Invalid"
	case .Applied: return "Applied"
	case .Invalid_Argument: return "Invalid_Argument"
	case .Wrong_Run: return "Wrong_Run"
	case .Invalid_Key: return "Invalid_Key"
	case .Empty: return "Empty"
	case .Wrong_Owner: return "Wrong_Owner"
	case .Pending: return "Pending"
	case .Closed: return "Closed"
	case .Stale: return "Stale"
	case .Duplicate: return "Duplicate"
	case .Conflict: return "Conflict"
	case .Gap: return "Gap"
	case .Limit: return "Limit"
	case .Invalid_Event: return "Invalid_Event"
	case .Bad_Epoch: return "Bad_Epoch"
	case .Invalid_Usage: return "Invalid_Usage"
	case .Range: return "Range"
	case .Overflow: return "Overflow"
	case .Unpublished: return "Unpublished"
	case .Short_Buffer: return "Short_Buffer"
	}
	return "?"
}

kind_from_name :: proc(s: string) -> (au.Event_Kind, bool) {
	switch s {
	case "Patch": return .Patch, true
	case "Replace": return .Replace, true
	case "Reset": return .Reset, true
	case "Invalid": return .Invalid, true
	}
	return .Invalid, false
}

disp_from_name :: proc(s: string) -> (au.Disposition, bool) {
	switch s {
	case "Success": return .Success, true
	case "Failed": return .Failed, true
	case "Cancelled": return .Cancelled, true
	case "Timed_Out": return .Timed_Out, true
	case "Unknown": return .Unknown, true
	case "Invalid": return .Invalid, true
	}
	return .Invalid, false
}

mode_from_name :: proc(s: string) -> (au.Final_Mode, bool) {
	switch s {
	case "None": return .None, true
	case "Patch": return .Patch, true
	case "Replace": return .Replace, true
	case "Discard": return .Discard, true
	case "Invalid": return .Invalid, true
	}
	return .Invalid, false
}

kind_name :: proc(k: au.Event_Kind) -> string {
	switch k {
	case .Invalid: return "Invalid"
	case .Patch: return "Patch"
	case .Replace: return "Replace"
	case .Reset: return "Reset"
	}
	return "?"
}

disp_name :: proc(d: au.Disposition) -> string {
	switch d {
	case .Invalid: return "Invalid"
	case .Success: return "Success"
	case .Failed: return "Failed"
	case .Cancelled: return "Cancelled"
	case .Timed_Out: return "Timed_Out"
	case .Unknown: return "Unknown"
	}
	return "?"
}

mode_name :: proc(m: au.Final_Mode) -> string {
	switch m {
	case .Invalid: return "Invalid"
	case .None: return "None"
	case .Patch: return "Patch"
	case .Replace: return "Replace"
	case .Discard: return "Discard"
	}
	return "?"
}

phase_name :: proc(p: au.Phase) -> string {
	switch p {
	case .Empty: return "Empty"
	case .Open: return "Open"
	case .Sealed: return "Sealed"
	}
	return "?"
}

// Owner code -> production key (model.qnt mapping).
key_for_owner :: proc(owner: i64, run: u64, serial: u32) -> au.Key {
	k := au.Key{run = run, serial = serial, generation = 1, route_id = 1}
	switch owner {
	case 0:
		k.provider, k.transport = .Invalid, .Claude_Stream
	case 1:
		k.provider, k.transport = .Claude_Code, .Claude_Stream
	case 2:
		k.provider, k.transport = .Codex, .Codex_App_Server
	case 3:
		k.provider, k.transport = .Claude_Code, .Claude_Stream
		k.generation = 2
	case 4:
		k.provider, k.transport = .Claude_Code, .Codex_App_Server
	case 5:
		k.provider, k.transport = .Codex, .Codex_App_Server
		k.route_id, k.step, k.wave, k.item = 9, 3, 1, 1
	}
	return k
}

owner_code :: proc(k: au.Key) -> i64 {
	base_ok := k.step == 0 && k.wave == 0 && k.item == 0 && k.route_id == 1
	if base_ok && k.provider == .Claude_Code && k.transport == .Claude_Stream && k.generation == 1 { return 1 }
	if base_ok && k.provider == .Codex && k.transport == .Codex_App_Server && k.generation == 1 { return 2 }
	if base_ok && k.provider == .Claude_Code && k.transport == .Claude_Stream && k.generation == 2 { return 3 }
	if base_ok && k.provider == .Claude_Code && k.transport == .Codex_App_Server && k.generation == 1 { return 4 }
	if k.provider == .Codex && k.transport == .Codex_App_Server && k.generation == 1 &&
		k.route_id == 9 && k.step == 3 && k.wave == 1 && k.item == 1 { return 5 }
	if k.provider == .Invalid { return 0 }
	return -99
}

sample_usage :: proc(idx: i64) -> agent.Usage {
	switch idx {
	case 1: return agent.Usage{present = {.Input, .Cost_USD}, input_tokens = 10, cost_usd = 0.25}
	case 2: return agent.Usage{present = {.Input}, input_tokens = 7}
	case 3: return agent.Usage{present = {.Input, .Output}, input_tokens = 2, output_tokens = 0}
	case 4: return agent.Usage{present = {.Input, .Output, .Cost_USD}, input_tokens = 0, output_tokens = 0, cost_usd = 0}
	case 5: return agent.Usage{present = {.Input, .Cached_Input, .Cost_USD}, input_tokens = 4, cached_input_tokens = 3, cost_usd = 0}
	case 6: return agent.Usage{present = {.Context_Window}, context_window = 200000}
	case 7: return agent.Usage{present = {.Input, .Context_Used, .Context_Window}, input_tokens = 9, context_used = 5, context_window = 100}
	case 8: return agent.Usage{present = {.Input, .Output, .Cached_Input, .Total, .Reasoning_Output, .Cost_USD}, input_tokens = 10, output_tokens = 5, cached_input_tokens = 2, total_tokens = 15, reasoning_output_tokens = 3, cost_usd = 0.25}
	}
	return {}
}

// Canonical production sample for a model preset index (mirrors
// sample_usage above and model.qnt sampleAdd/sampleGauge). Index <= 0
// is the empty sample; -1 is the None/Discard terminal marker.
expected_sample :: proc(idx: i64) -> au.Sample {
	switch idx {
	case 1: return au.Sample{present = {.Input, .Cost_USD}, input_tokens = 10, cost_nano = 250000000}
	case 2: return au.Sample{present = {.Input}, input_tokens = 7}
	case 3: return au.Sample{present = {.Input, .Output}, input_tokens = 2, output_tokens = 0}
	case 4: return au.Sample{present = {.Input, .Output, .Cost_USD}, input_tokens = 0, output_tokens = 0, cost_nano = 0}
	case 5: return au.Sample{present = {.Input, .Cached_Input, .Cost_USD}, input_tokens = 4, cached_input_tokens = 3, cost_nano = 0}
	case 6: return au.Sample{present = {.Context_Window}, context_window = 200000}
	case 7: return au.Sample{present = {.Input, .Context_Used, .Context_Window}, input_tokens = 9, context_used = 5, context_window = 100}
	case 8: return au.Sample{present = {.Input, .Output, .Cached_Input, .Total, .Reasoning_Output, .Cost_USD}, input_tokens = 10, output_tokens = 5, cached_input_tokens = 2, total_tokens = 15, reasoning_output_tokens = 3, cost_nano = 250000000}
	}
	return {}
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	_ = a
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	return decode_input(q.field_value(row, "inp"))
}

decode_input :: proc(v: q.Value) -> (act: Action, err: q.Decode_Error) {
	inp, e := q.expect_record(v)
	if e != nil { return {}, q.in_field(e, "inp") }
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	op, e2 := q.expect_string(q.field_value(inp, "op"))
	if e2 != nil { return {}, q.in_field(e2, "op") }
	act.op = op
	act.run_id = ranged(q.field_value(inp, "runId"), 0, 2, "runId outside model alphabet") or_return
	act.key_run = ranged(q.field_value(inp, "keyRun"), 0, 2, "keyRun outside model alphabet") or_return
	act.serial = ranged(q.field_value(inp, "serial"), 0, 2, "serial outside model alphabet") or_return
	act.owner = ranged(q.field_value(inp, "owner"), 0, 5, "owner outside model alphabet") or_return
	act.seq = ranged(q.field_value(inp, "seq"), 0, 14, "seq outside model alphabet") or_return
	act.epoch = ranged(q.field_value(inp, "epoch"), 0, 14, "epoch outside model alphabet") or_return
	act.sample = ranged(q.field_value(inp, "sample"), 0, 8, "sample outside model alphabet") or_return
	act.kind = q.expect_string(q.field_value(inp, "kind")) or_return
	act.disp = q.expect_string(q.field_value(inp, "disp")) or_return
	act.mode = q.expect_string(q.field_value(inp, "mode")) or_return
	switch op {
	case "init":
		if act.run_id < 1 { return {}, fault("init needs runId") }
	case "reserve", "observe", "finish":
		if _, ok := kind_from_name(act.kind); !ok { return {}, fault("unknown kind") }
		if _, ok := disp_from_name(act.disp); !ok { return {}, fault("unknown disposition") }
		if _, ok := mode_from_name(act.mode); !ok { return {}, fault("unknown mode") }
	case:
		return {}, fault("unknown op")
	}
	return act, nil
}

decode_last :: proc(v: q.Value, out: ^Last_Exp) -> q.Decode_Error {
	rec := q.expect_record(v) or_return
	q.require_exact_fields(rec, LAST_FIELDS[:]) or_return
	out.present = q.expect_bool(q.field_value(rec, "present")) or_return
	out.fin = q.expect_bool(q.field_value(rec, "fin")) or_return
	out.seq = ranged(q.field_value(rec, "seq"), 0, 14, "last seq outside model alphabet") or_return
	out.epoch = ranged(q.field_value(rec, "epoch"), 0, 14, "last epoch outside model alphabet") or_return
	out.kind = q.expect_string(q.field_value(rec, "kind")) or_return
	if _, ok := kind_from_name(out.kind); !ok { return fault("unknown last kind") }
	out.disp = q.expect_string(q.field_value(rec, "disp")) or_return
	if _, ok := disp_from_name(out.disp); !ok { return fault("unknown last disposition") }
	out.mode = q.expect_string(q.field_value(rec, "mode")) or_return
	if _, ok := mode_from_name(out.mode); !ok { return fault("unknown last mode") }
	out.sample = ranged(q.field_value(rec, "sample"), -1, 8, "last sample outside model alphabet") or_return
	return nil
}

decode_slot :: proc(v: q.Value, out: ^Slot_Exp) -> q.Decode_Error {
	rec := q.expect_record(v) or_return
	q.require_exact_fields(rec, SLOT_FIELDS[:]) or_return
	out.phase = q.expect_string(q.field_value(rec, "phase")) or_return
	if out.phase != "Empty" && out.phase != "Open" && out.phase != "Sealed" {
		return fault("unknown phase")
	}
	out.k_owner = ranged(q.field_value(rec, "kOwner"), 0, 5, "kOwner outside model alphabet") or_return
	out.k_run = ranged(q.field_value(rec, "kRun"), 0, 2, "kRun outside model alphabet") or_return
	out.k_serial = ranged(q.field_value(rec, "kSerial"), 0, 2, "kSerial outside model alphabet") or_return
	out.epoch = ranged(q.field_value(rec, "epoch"), 0, 14, "epoch outside model alphabet") or_return
	out.seq = ranged(q.field_value(rec, "seq"), 0, 14, "seq outside model alphabet") or_return
	for item in ([3]struct{n: string, a: ^[6]i64, hi: i64}{
		{"curAdd", &out.cur_add, 250000000}, {"bankSum", &out.bank_sum, 1000000000},
		{"bankKnown", &out.bank_known, 5}}) {
		lst := q.expect_list(q.field_value(rec, item.n)) or_return
		if len(lst) != 6 { return fault("slot list must have six entries") }
		lo: i64 = -1 if item.n == "curAdd" else 0
		for e, i in lst { item.a[i] = ranged(e, lo, item.hi, "slot value outside model alphabet") or_return }
	}
	gauge := q.expect_list(q.field_value(rec, "curGauge")) or_return
	if len(gauge) != 2 { return fault("curGauge must have two entries") }
	for e, i in gauge { out.cur_gauge[i] = ranged(e, -1, 200000, "gauge outside model alphabet") or_return }
	out.disp = q.expect_string(q.field_value(rec, "disp")) or_return
	if _, ok := disp_from_name(out.disp); !ok { return fault("unknown slot disposition") }
	return decode_last(q.field_value(rec, "last"), &out.last)
}

decode_summary :: proc(v: q.Value, out: ^Summary_Ref) -> q.Decode_Error {
	r := q.expect_record(v) or_return
	q.require_exact_fields(r, []string{"pending", "sealed", "dispositions", "fields"}) or_return
	out.pending = ranged(q.field_value(r, "pending"), 0, 2, "pending") or_return
	out.sealed = ranged(q.field_value(r, "sealed"), 0, 2, "sealed") or_return
	d := q.expect_list(q.field_value(r, "dispositions")) or_return
	if len(d) != 6 { return fault("dispositions length") }
	for x, i in d { out.dispositions[i] = ranged(x, 0, 2, "disposition count") or_return }
	fields := q.expect_list(q.field_value(r, "fields")) or_return
	if len(fields) != 6 { return fault("fields length") }
	for x, i in fields {
		f := q.expect_record(x) or_return
		q.require_exact_fields(f, []string{"sum", "known", "total", "fullRows", "classification"}) or_return
		out.fields[i].sum = ranged(q.field_value(f, "sum"), 0, 2500000000, "sum") or_return
		out.fields[i].known = ranged(q.field_value(f, "known"), 0, 28, "known") or_return
		out.fields[i].total = ranged(q.field_value(f, "total"), 0, 28, "total") or_return
		out.fields[i].full_rows = ranged(q.field_value(f, "fullRows"), 0, 2, "fullRows") or_return
		out.fields[i].classification = q.expect_string(q.field_value(f, "classification")) or_return
		c := out.fields[i].classification
		if c != "Absent" && c != "Partial" && c != "Complete" { return fault("classification") }
	}
	return nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	_ = a
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	events := q.expect_list(q.field_value(row, "acceptedEvents")) or_return
	if len(events) > len(e.accepted) { return e, fault("acceptedEvents exceeds replay bound") }
	e.accepted_count = len(events)
	for event, i in events {
		e.accepted[i] = decode_input(event) or_return
		if e.accepted[i].op == "init" { return e, fault("init in acceptedEvents") }
	}
	previous := q.expect_list(q.field_value(row, "prevSlots")) or_return
	if len(previous) != 2 { return e, fault("prevSlots must have two entries") }
	for item in previous { slot: Slot_Exp; decode_slot(item, &slot) or_return }
	ref := q.expect_record(q.field_value(row, "reference")) or_return
	q.require_exact_fields(ref, []string{"slots", "rows", "allSummary", "claudeSummary", "codexSummary"}) or_return
	ref_slots := q.expect_list(q.field_value(ref, "slots")) or_return
	if len(ref_slots) != 2 { return e, fault("reference slots must have two entries") }
	for item, i in ref_slots { decode_slot(item, &e.ref_slots[i]) or_return }
	rows := q.expect_list(q.field_value(ref, "rows")) or_return
	if len(rows) > 2 { return e, fault("too many reference rows") }
	e.ref_row_count = len(rows)
	for item, i in rows { decode_slot(item, &e.ref_rows[i]) or_return }
	for name, i in ([]string{"allSummary", "claudeSummary", "codexSummary"}) {
		decode_summary(q.field_value(ref, name), &e.ref_summaries[i]) or_return
	}
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	// prevChk / histOwners: shape-checked witnesses, not compared.
	_ = ranged(q.field_value(row, "prevChk"), 0, 1000000006, "prevChk outside model alphabet") or_return
	ho := q.expect_list(q.field_value(row, "histOwners")) or_return
	if len(ho) != 2 { return e, fault("histOwners must have two entries") }
	for entry in ho { _ = ranged(entry, 0, 5, "histOwner outside model alphabet") or_return }

	st := q.expect_record(q.field_value(row, "st")) or_return
	q.require_exact_fields(st, ST_FIELDS[:]) or_return
	e.initialized = q.expect_bool(q.field_value(st, "initialized")) or_return
	e.run_id = ranged(q.field_value(st, "runId"), 0, 2, "runId outside model alphabet") or_return
	slots := q.expect_list(q.field_value(st, "slots")) or_return
	if len(slots) != 2 { return e, fault("slots must have two entries") }
	for entry, i in slots { decode_slot(entry, &e.slots[i]) or_return }
	sum := q.expect_record(q.field_value(st, "sum")) or_return
	q.require_exact_fields(sum, SUM_FIELDS[:]) or_return
	e.pending = ranged(q.field_value(sum, "pending"), 0, 2, "pending outside model alphabet") or_return
	e.sealed = ranged(q.field_value(sum, "sealed"), 0, 2, "sealed outside model alphabet") or_return
	e.in_sum = ranged(q.field_value(sum, "inSum"), 0, 100, "inSum outside model alphabet") or_return
	e.in_known = ranged(q.field_value(sum, "inKnown"), 0, 28, "inKnown outside model alphabet") or_return
	e.in_total = ranged(q.field_value(sum, "inTotal"), 0, 28, "inTotal outside model alphabet") or_return
	e.cost_sum = ranged(q.field_value(sum, "costSum"), 0, 2500000000, "costSum outside model alphabet") or_return
	e.cost_known = ranged(q.field_value(sum, "costKnown"), 0, 28, "costKnown outside model alphabet") or_return
	e.cost_total = ranged(q.field_value(sum, "costTotal"), 0, 28, "costTotal outside model alphabet") or_return
	return e, nil
}

apply_init :: proc(s: ^State, act: Action) -> bool {
	if act.op != "init" { return false }
	s.ledger = new(au.Ledger, context.allocator)
	s.status = au.init(s.ledger, u64(act.run_id))
	return s.status == .Applied
}

apply_step :: proc(s: ^State, act: Action) -> bool {
	if s.ledger == nil { return false }
	switch act.op {
	case "reserve":
		s.status = au.reserve(s.ledger, key_for_owner(act.owner, u64(act.key_run), u32(act.serial)))
	case "observe":
		kind, _ := kind_from_name(act.kind)
		s.status = au.observe(s.ledger, key_for_owner(act.owner, u64(act.key_run), u32(act.serial)),
			au.Event{sequence = u32(act.seq), epoch = u32(act.epoch), kind = kind, usage = sample_usage(act.sample)})
	case "finish":
		disp, _ := disp_from_name(act.disp)
		mode, _ := mode_from_name(act.mode)
		s.status = au.finish(s.ledger, key_for_owner(act.owner, u64(act.key_run), u32(act.serial)),
			au.Receipt{sequence = u32(act.seq), epoch = u32(act.epoch), disposition = disp, mode = mode, usage = sample_usage(act.sample)})
	case:
		return false
	}
	if s.status == .Applied {
		if s.accepted_count >= len(s.accepted) { return false }
		s.accepted[s.accepted_count] = act
		s.accepted_count += 1
	}
	return true
}

add_at :: proc(sm: au.Sample, f: au.Add_Field) -> i64 {
	switch f {
	case .Input: return i64(sm.input_tokens) if .Input in sm.present else -1
	case .Output: return i64(sm.output_tokens) if .Output in sm.present else -1
	case .Cached_Input: return i64(sm.cached_input_tokens) if .Cached_Input in sm.present else -1
	case .Total: return i64(sm.total_tokens) if .Total in sm.present else -1
	case .Reasoning_Output: return i64(sm.reasoning_output_tokens) if .Reasoning_Output in sm.present else -1
	case .Cost: return i64(sm.cost_nano) if .Cost_USD in sm.present else -1
	}
	return -1
}

compare_slot :: proc(s: ^State, idx: int, exp: Slot_Exp, diffs: ^[dynamic]q.Field_Diff) -> bool {
	snap, st := au.snapshot(s.ledger, u32(idx + 1))
	ok := q.check_field(diffs, "snapshotStatus", "Applied", status_name(st))
	ok = q.check_field(diffs, "s0.phase" if idx == 0 else "s1.phase", exp.phase, phase_name(snap.phase)) && ok
	if exp.phase != "Empty" {
		ok = q.check_field(diffs, fmt.tprintf("slots[%d].key", idx), key_for_owner(exp.k_owner, u64(exp.k_run), u32(exp.k_serial)), snap.key) && ok
	}
	owner: i64 = 0 if snap.phase == .Empty else owner_code(snap.key)
	ok = q.check_field(diffs, "kOwner", exp.k_owner, owner) && ok
	ok = q.check_field(diffs, "kRun", exp.k_run, i64(snap.key.run)) && ok
	ok = q.check_field(diffs, "kSerial", exp.k_serial, i64(snap.key.serial)) && ok
	ok = q.check_field(diffs, "epoch", exp.epoch, i64(snap.epoch)) && ok
	ok = q.check_field(diffs, "seq", exp.seq, i64(snap.sequence)) && ok
	fields := [?]au.Add_Field{.Input, .Output, .Cached_Input, .Total, .Reasoning_Output, .Cost}
	exp_last := expected_sample(exp.last.sample)
	for f, i in fields {
		ok = q.check_field(diffs, "curAdd", exp.cur_add[i], add_at(snap.cur, f)) && ok
		ok = q.check_field(diffs, "bankSum", exp.bank_sum[i], i64(snap.banked_sum[i])) && ok
		ok = q.check_field(diffs, "bankKnown", exp.bank_known[i], i64(snap.banked_known[i])) && ok
		ok = q.check_field(diffs, "lastAdd", add_at(exp_last, f), add_at(snap.last.sample, f)) && ok
	}
	used: i64 = i64(snap.cur.context_used) if .Context_Used in snap.cur.present else -1
	win: i64 = i64(snap.cur.context_window) if .Context_Window in snap.cur.present else -1
	ok = q.check_field(diffs, "curGauge", exp.cur_gauge[0], used) && ok
	ok = q.check_field(diffs, "curGauge", exp.cur_gauge[1], win) && ok
	ok = q.check_field(diffs, "disp", exp.disp, disp_name(snap.disposition)) && ok
	ok = q.check_field(diffs, "lastPresent", exp.last.present, snap.last.present) && ok
	ok = q.check_field(diffs, "lastFin", exp.last.fin, snap.last.is_finish) && ok
	ok = q.check_field(diffs, "lastSeq", exp.last.seq, i64(snap.last.sequence)) && ok
	ok = q.check_field(diffs, "lastEpoch", exp.last.epoch, i64(snap.last.epoch)) && ok
	ok = q.check_field(diffs, "lastKind", exp.last.kind, kind_name(snap.last.kind)) && ok
	ok = q.check_field(diffs, "lastDisp", exp.last.disp, disp_name(snap.last.disposition)) && ok
	ok = q.check_field(diffs, "lastMode", exp.last.mode, mode_name(snap.last.mode)) && ok
	lused: i64 = i64(snap.last.sample.context_used) if .Context_Used in snap.last.sample.present else -1
	lwin: i64 = i64(snap.last.sample.context_window) if .Context_Window in snap.last.sample.present else -1
	elused: i64 = i64(exp_last.context_used) if .Context_Used in exp_last.present else -1
	elwin: i64 = i64(exp_last.context_window) if .Context_Window in exp_last.present else -1
	ok = q.check_field(diffs, "lastGauge", elused, lused) && ok
	ok = q.check_field(diffs, "lastGauge", elwin, lwin) && ok
	return ok
}

compare :: proc(s: ^State, expected: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "status", expected.status, status_name(s.status))
	ok = q.check_field(diffs, "acceptedEvents.length", expected.accepted_count, s.accepted_count) && ok
	for i in 0 ..< min(expected.accepted_count, s.accepted_count) {
		ok = q.check_field(diffs, fmt.tprintf("acceptedEvents[%d]", i), expected.accepted[i], s.accepted[i]) && ok
	}
	row_index := 0
	for slot, i in expected.ref_slots {
		ok = compare_slot(s, i, slot, diffs) && ok
		row, rs := au.read(s.ledger, u32(i + 1))
		want_status := "Empty" if slot.phase == "Empty" else "Pending" if slot.phase == "Open" else "Applied"
		ok = q.check_field(diffs, fmt.tprintf("read[%d].status", i), want_status, status_name(rs)) && ok
		if slot.phase == "Open" {
			ok = q.check_field(diffs, fmt.tprintf("read[%d].empty", i), au.Row{}, row) && ok
		}
		if slot.phase == "Sealed" && row_index < expected.ref_row_count {
			r := expected.ref_rows[row_index]
			row_index += 1
			ok = q.check_field(diffs, fmt.tprintf("read[%d].key", i), key_for_owner(r.k_owner, u64(r.k_run), u32(r.k_serial)), row.key) && ok
			ok = q.check_field(diffs, fmt.tprintf("read[%d].epoch", i), r.epoch, i64(row.epoch)) && ok
			ok = q.check_field(diffs, fmt.tprintf("read[%d].disposition", i), r.disp, disp_name(row.disposition)) && ok
			for f in 0 ..< 6 {
				value := r.bank_sum[f]
				known := r.bank_known[f]
				if r.cur_add[f] >= 0 { value += r.cur_add[f]; known += 1 }
				ok = q.check_field(diffs, fmt.tprintf("read[%d].fields[%d].sum", i, f), u128(value), row.sums[f]) && ok
				ok = q.check_field(diffs, fmt.tprintf("read[%d].fields[%d].known", i, f), u32(known), row.known[f]) && ok
			}
			used := i64(row.context_used) if .Context_Used in row.gauge_present else -1
			window := i64(row.context_window) if .Context_Window in row.gauge_present else -1
			ok = q.check_field(diffs, fmt.tprintf("read[%d].contextUsed", i), r.cur_gauge[0], used) && ok
			ok = q.check_field(diffs, fmt.tprintf("read[%d].contextWindow", i), r.cur_gauge[1], window) && ok
		}
	}
	ok = q.check_field(diffs, "reference.rows.length", expected.ref_row_count, row_index) && ok
	ok = q.check_field(diffs, "initialized", expected.initialized, s.ledger != nil && s.ledger.initialized) && ok
	ok = q.check_field(diffs, "runId", expected.run_id, i64(s.ledger.run)) && ok
	for i in 0 ..< 2 {
		ok = compare_slot(s, i, expected.slots[i], diffs) && ok
	}
	sum, st := au.summary(s.ledger, .All)
	ok = q.check_field(diffs, "summaryStatus", "Applied", status_name(st)) && ok
	claude, claude_st := au.summary(s.ledger, .Claude_Code)
	codex, codex_st := au.summary(s.ledger, .Codex)
	ok = q.check_field(diffs, "claudeSummaryStatus", "Applied", status_name(claude_st)) && ok
	ok = q.check_field(diffs, "codexSummaryStatus", "Applied", status_name(codex_st)) && ok
	prefixes := [3]string{"allSummary", "claudeSummary", "codexSummary"}
	for actual, n in ([3]au.Summary{sum, claude, codex}) {
		ref := expected.ref_summaries[n]
		prefix := prefixes[n]
		ok = q.check_field(diffs, fmt.tprintf("%s.pending", prefix), ref.pending, i64(actual.pending)) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.sealed", prefix), ref.sealed, i64(actual.sealed)) && ok
		for count, i in ref.dispositions {
			ok = q.check_field(diffs, fmt.tprintf("%s.dispositions[%d]", prefix, i), count, i64(actual.disp_counts[i])) && ok
		}
		for field, i in ref.fields {
			a := actual.fields[i]
			name := fmt.tprintf("%s.fields[%d]", prefix, i)
			ok = q.check_field(diffs, fmt.tprintf("%s.sum", name), field.sum, i64(a.sum)) && ok
			ok = q.check_field(diffs, fmt.tprintf("%s.known", name), field.known, i64(a.known_intervals)) && ok
			ok = q.check_field(diffs, fmt.tprintf("%s.total", name), field.total, i64(a.total_intervals)) && ok
			ok = q.check_field(diffs, fmt.tprintf("%s.fullRows", name), field.full_rows, i64(a.full_rows)) && ok
			classification := au.classify_field(actual, au.Add_Field(i))
			ok = q.check_field(diffs, fmt.tprintf("%s.classification", name), field.classification, fmt.tprintf("%v", classification)) && ok
		}
		ok = q.check_field(diffs, fmt.tprintf("%s.invalidField", prefix), au.Completeness.Invalid, au.classify_field(actual, au.Add_Field(255))) && ok
	}
	// The model's slot ownership is independent of the production filter.
	// Partition checks alone cannot detect two swapped provider summaries.
	for provider in 1 ..= 2 {
		pending, sealed: i64
		for slot in expected.slots {
			belongs := (slot.k_owner == 1 || slot.k_owner == 3 || slot.k_owner == 4) if provider == 1 else (slot.k_owner == 2 || slot.k_owner == 5)
			if belongs {
				if slot.phase == "Open" { pending += 1 }
				if slot.phase == "Sealed" { sealed += 1 }
			}
		}
		actual := claude if provider == 1 else codex
		for i in 0 ..< au.ADD_COUNT {
			want_sum, known, total, full: i64
			for slot in expected.slots {
				belongs := (slot.k_owner == 1 || slot.k_owner == 3 || slot.k_owner == 4) if provider == 1 else (slot.k_owner == 2 || slot.k_owner == 5)
				if belongs && slot.phase == "Sealed" {
					row_known := slot.bank_known[i]
					want_sum += slot.bank_sum[i]
					if slot.cur_add[i] >= 0 {
						want_sum += slot.cur_add[i]
						row_known += 1
					}
					known += row_known
					total += slot.epoch
					if slot.epoch > 0 && row_known == slot.epoch { full += 1 }
				}
			}
			ok = q.check_field(diffs, "providerSum", want_sum, i64(actual.fields[i].sum)) && ok
			ok = q.check_field(diffs, "providerKnown", known, i64(actual.fields[i].known_intervals)) && ok
			ok = q.check_field(diffs, "providerTotal", total, i64(actual.fields[i].total_intervals)) && ok
			ok = q.check_field(diffs, "providerFullRows", full, i64(actual.fields[i].full_rows)) && ok
		}
		for disposition in au.Disposition {
			count: i64
			for slot in expected.slots {
				belongs := (slot.k_owner == 1 || slot.k_owner == 3 || slot.k_owner == 4) if provider == 1 else (slot.k_owner == 2 || slot.k_owner == 5)
				if belongs && slot.phase == "Sealed" && slot.disp == disp_name(disposition) { count += 1 }
			}
			ok = q.check_field(diffs, "providerDisposition", count, i64(actual.disp_counts[int(disposition)])) && ok
		}
		ok = q.check_field(diffs, "providerPending", pending, i64(actual.pending)) && ok
		ok = q.check_field(diffs, "providerSealed", sealed, i64(actual.sealed)) && ok
	}
	ok = q.check_field(diffs, "partitionPending", i64(sum.pending), i64(claude.pending) + i64(codex.pending)) && ok
	ok = q.check_field(diffs, "partitionSealed", i64(sum.sealed), i64(claude.sealed) + i64(codex.sealed)) && ok
	for i in 0 ..< au.ADD_COUNT {
		ok = q.check_field(diffs, "partitionSum", sum.fields[i].sum, claude.fields[i].sum + codex.fields[i].sum) && ok
		ok = q.check_field(diffs, "partitionKnown", sum.fields[i].known_intervals, claude.fields[i].known_intervals + codex.fields[i].known_intervals) && ok
		ok = q.check_field(diffs, "partitionTotal", sum.fields[i].total_intervals, claude.fields[i].total_intervals + codex.fields[i].total_intervals) && ok
		ok = q.check_field(diffs, "partitionFullRows", sum.fields[i].full_rows, claude.fields[i].full_rows + codex.fields[i].full_rows) && ok
	}
	for i in 0 ..< len(sum.disp_counts) {
		ok = q.check_field(diffs, "partitionDisposition", sum.disp_counts[i], claude.disp_counts[i] + codex.disp_counts[i]) && ok
	}
	ok = q.check_field(diffs, "pending", expected.pending, i64(sum.pending)) && ok
	ok = q.check_field(diffs, "sealed", expected.sealed, i64(sum.sealed)) && ok
	ok = q.check_field(diffs, "inSum", expected.in_sum, i64(sum.fields[int(au.Add_Field.Input)].sum)) && ok
	ok = q.check_field(diffs, "inKnown", expected.in_known, i64(sum.fields[int(au.Add_Field.Input)].known_intervals)) && ok
	ok = q.check_field(diffs, "inTotal", expected.in_total, i64(sum.fields[int(au.Add_Field.Input)].total_intervals)) && ok
	ok = q.check_field(diffs, "costSum", expected.cost_sum, i64(sum.fields[int(au.Add_Field.Cost)].sum)) && ok
	ok = q.check_field(diffs, "costKnown", expected.cost_known, i64(sum.fields[int(au.Add_Field.Cost)].known_intervals)) && ok
	ok = q.check_field(diffs, "costTotal", expected.cost_total, i64(sum.fields[int(au.Add_Field.Cost)].total_intervals)) && ok
	return ok
}

action_name :: proc(act: Action) -> string { return act.op }

cleanup :: proc(s: ^State) {
	if s.ledger != nil {
		free(s.ledger, context.allocator)
		s.ledger = nil
	}
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name = "agentusage",
		decode_action = decode_action,
		decode_expected = decode_expected,
		apply_init = apply_init,
		apply_step = apply_step,
		compare = compare,
		action_name = action_name,
		cleanup = cleanup,
	}
	os.exit(q.run_cli(driver))
}
