package main

// ITF replay for odin/flowrun/window.qnt (docs/migration/noko-fanout-window.md).
//
// This package only imports flowrun and uses its public window decisions
// (window_open, window_issue, window_start, window_stop, window_start_refused,
// window_settle, window_claim_join, window_close, window_committed and
// window_invariant). It never reaches private helpers.
//
// Each trace row is decoded twice. The `inp` record gives the operation and its
// inputs. The other variables give the expected observations. The operation
// runs through the production decisions on a Window that this runner owns.
// Observations are read only from that Window and from the few host values the
// runner keeps for the production binding, which are the credit counter, the
// committed result serials and the join array. No expected value is copied
// into the actual state. The initial row is compared like every other row.
//
// The host keeps only what the real runner keeps outside the kernel. The
// results array is written only after a Committed decision. The join array is
// built only after a Claimed decision, by reading the committed bits in input
// order. Replies that the kernel does not return are derived from observed
// changes, never from the trace. A refused start is Refused only when the
// live count dropped. A stop is Stopped only when the phase left Running.
//
// Malformed traces, unknown operations, missing or surplus fields and
// out-of-alphabet integers are decode faults with fixed text.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import q "../../../vendor/raven/quint-odin"
import flowrun ".."

MAXN :: 9
RUN :: 7
WORKER :: 5
JOIN :: 6
TICKET_MAX :: 300
SLOTS :: flowrun.MAX_CONCURRENCY

#assert(flowrun.MAX_CONCURRENCY == 2)

STATE_VARS := [?]string{"st", "rep", "inp"}
INP_FIELDS := [?]string{"op", "slot", "tk", "ok", "escaped", "cause", "n", "c", "limit", "used"}
TK_FIELDS := [?]string{"runId", "wave", "step", "serial", "item"}
SLOT_FIELDS := [?]string{"busy", "started", "tk"}
ST_FIELDS := [?]string {
	"phase", "cause", "runId", "wave", "worker", "joinStep", "n", "c", "next", "reserve", "spent",
	"base", "used", "limit", "bytes", "joined", "joins", "joinSerial", "slots", "status", "results",
	"commits", "out", "stopNext", "stopDone", "stopUsed", "stopJoins", "lastRel",
}
REPLIES := [?]string {
	"", "Source", "No_Source", "Opened", "Invalid", "Step_Limit", "Issued", "Not_Running",
	"Stopped", "Exhausted", "Full", "No_Credit", "Authorized", "Unknown", "Duplicate", "Noop",
	"Refused", "Ignored", "Drained", "Failed", "Limit", "Committed", "Claimed", "Not_Ready",
	"Closed", "Busy",
}
PHASES := [?]string{"idle", "running", "stopped", "closed"}
CAUSES := [?]string{"", "failed", "cancelled", "timeout", "limit", "oom"}

Op :: enum u8 {
	Init,
	Source,
	Open,
	Issue,
	Start,
	Stop,
	Refuse,
	Settle,
	Claim,
	Close,
}

Action :: struct {
	op:      Op,
	slot:    u32,
	tk:      flowrun.Ticket,
	success: bool,
	escaped: u32,
	cause:   flowrun.Window_Stop,
	n, c:    u32,
	limit:   u32,
	used:    u32,
}

Exp_Slot :: struct {
	busy, started: bool,
	t:             flowrun.Ticket,
}

Expected :: struct {
	reply, phase, cause:                                    string,
	run_id, wave, worker, join_step, n, c, next, reserve:   i64,
	spent, used, bytes, joins, join_serial:                 i64,
	stop_next, stop_done, stop_used, stop_joins:            i64,
	slots:                                                  [SLOTS]Exp_Slot,
	status, commits:                                        [MAXN]u8,
	results:                                                [MAXN]i64,
	out:                                                    []i64,
}

State :: struct {
	live:        bool,
	w:           flowrun.Window,
	used, limit: u32,
	results:     [MAXN]u32,
	out:         [MAXN]u32,
	out_len:     int,
	join_serial: u32,
	reply:       string,
}

inits, steps: int

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

// A model integer in lo through hi.
int_value :: proc(v: q.Value, lo, hi: i64) -> (x: i64, err: q.Decode_Error) {
	got, got_err := q.expect_int(v, i64)
	if got_err != nil {
		return 0, got_err
	}
	x = got
	if x < lo || x > hi {
		return 0, fault("outside the model alphabet")
	}
	return x, nil
}

ranged :: proc(r: q.Record, name: string, lo, hi: i64) -> (x: i64, err: q.Decode_Error) {
	x, err = int_value(q.field_value(r, name), lo, hi)
	if err != nil {
		return 0, q.in_field(err, name)
	}
	return x, nil
}

choice :: proc(v: q.Value, names: []string, detail: string) -> (s: string, err: q.Decode_Error) {
	got, got_err := q.expect_string(v)
	if got_err != nil {
		return "", got_err
	}
	s = got
	for n in names {
		if n == s {
			return s, nil
		}
	}
	return "", fault(detail)
}

decode_cause :: proc(name: string) -> (c: flowrun.Window_Stop, ok: bool) {
	switch name {
	case "":          return .None, true
	case "failed":    return .Failed, true
	case "cancelled": return .Cancelled, true
	case "timeout":   return .Timeout, true
	case "limit":     return .Limit, true
	case "oom":       return .Out_Of_Memory, true
	}
	return .None, false
}

cause_name :: proc(c: flowrun.Window_Stop) -> string {
	switch c {
	case .None:          return ""
	case .Failed:        return "failed"
	case .Cancelled:     return "cancelled"
	case .Timeout:       return "timeout"
	case .Limit:         return "limit"
	case .Out_Of_Memory: return "oom"
	case .Step_Limit:    return "step_limit"
	case .Internal:      return "internal"
	}
	return "?"
}

phase_name :: proc(p: flowrun.Window_Phase) -> string {
	switch p {
	case .Idle:    return "idle"
	case .Running: return "running"
	case .Stopped: return "stopped"
	case .Closed:  return "closed"
	}
	return "?"
}

op_name :: proc(op: Op) -> string {
	switch op {
	case .Init:   return "init"
	case .Source: return "source"
	case .Open:   return "open"
	case .Issue:  return "issue"
	case .Start:  return "start"
	case .Stop:   return "stop"
	case .Refuse: return "refuse"
	case .Settle: return "settle"
	case .Claim:  return "claim"
	case .Close:  return "close"
	}
	return "?"
}

decode_tk :: proc(v: q.Value) -> (t: flowrun.Ticket, err: q.Decode_Error) {
	r := q.expect_record(v) or_return
	q.require_exact_fields(r, TK_FIELDS[:]) or_return
	run := ranged(r, "runId", 0, TICKET_MAX) or_return
	wave := ranged(r, "wave", 0, TICKET_MAX) or_return
	step := ranged(r, "step", 0, TICKET_MAX) or_return
	serial := ranged(r, "serial", 0, TICKET_MAX) or_return
	item := ranged(r, "item", 0, MAXN + 1) or_return
	return flowrun.Ticket{run_id = u64(run), serial = u32(serial), step = u32(step), wave = u32(wave), item = u32(item)}, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	name := q.expect_string(q.field_value(inp, "op")) or_return
	switch name {
	case "init":   act.op = .Init
	case "source": act.op = .Source
	case "open":   act.op = .Open
	case "issue":  act.op = .Issue
	case "start":  act.op = .Start
	case "stop":   act.op = .Stop
	case "refuse": act.op = .Refuse
	case "settle": act.op = .Settle
	case "claim":  act.op = .Claim
	case "close":  act.op = .Close
	case:          return {}, fault("unknown op")
	}
	act.slot = u32(ranged(inp, "slot", 0, SLOTS - 1) or_return)
	act.tk = decode_tk(q.field_value(inp, "tk")) or_return
	act.success = q.expect_bool(q.field_value(inp, "ok")) or_return
	act.escaped = u32(ranged(inp, "escaped", 0, 24578) or_return)
	cause := q.expect_string(q.field_value(inp, "cause")) or_return
	known: bool
	act.cause, known = decode_cause(cause)
	if !known {
		return {}, fault("unknown cause")
	}
	act.n = u32(ranged(inp, "n", 0, MAXN) or_return)
	act.c = u32(ranged(inp, "c", 0, SLOTS) or_return)
	act.limit = u32(ranged(inp, "limit", 0, TICKET_MAX) or_return)
	act.used = u32(ranged(inp, "used", 0, TICKET_MAX) or_return)
	return act, nil
}

status_char :: proc(v: q.Value) -> (c: u8, err: q.Decode_Error) {
	s := q.expect_string(v) or_return
	switch s {
	case "pending":   return 'p', nil
	case "live":      return 'l', nil
	case "committed": return 'c', nil
	case "dropped":   return 'd', nil
	}
	return 0, fault("unknown index status")
}

// A model map keyed 0 through count-1, each key once.
map_key :: proc(entry: q.Map_Entry, seen: []bool) -> (k: int, err: q.Decode_Error) {
	x := q.expect_int(entry.key, i64) or_return
	if x < 0 || int(x) >= len(seen) || seen[x] {
		return 0, fault("bad map key")
	}
	seen[x] = true
	return int(x), nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	e.reply = choice(q.field_value(row, "rep"), REPLIES[:], "unknown reply") or_return
	st := q.expect_record(q.field_value(row, "st")) or_return
	q.require_exact_fields(st, ST_FIELDS[:]) or_return
	e.phase = choice(q.field_value(st, "phase"), PHASES[:], "unknown phase") or_return
	e.cause = choice(q.field_value(st, "cause"), CAUSES[:], "unknown cause") or_return
	e.run_id = ranged(st, "runId", 0, TICKET_MAX) or_return
	e.wave = ranged(st, "wave", 0, TICKET_MAX) or_return
	e.worker = ranged(st, "worker", 0, TICKET_MAX) or_return
	e.join_step = ranged(st, "joinStep", 0, TICKET_MAX) or_return
	e.n = ranged(st, "n", 0, MAXN) or_return
	e.c = ranged(st, "c", 0, SLOTS) or_return
	e.next = ranged(st, "next", 0, MAXN) or_return
	e.reserve = ranged(st, "reserve", 0, MAXN + 1) or_return
	e.spent = ranged(st, "spent", 0, MAXN + 1) or_return
	_ = ranged(st, "base", 0, TICKET_MAX) or_return
	e.used = ranged(st, "used", 0, TICKET_MAX) or_return
	_ = ranged(st, "limit", 0, TICKET_MAX) or_return
	e.bytes = ranged(st, "bytes", 0, flowrun.WINDOW_MAX_RESULT_BYTES) or_return
	joined := q.expect_bool(q.field_value(st, "joined")) or_return
	e.joins = ranged(st, "joins", 0, 1) or_return
	if joined != (e.joins == 1) {
		return e, fault("joined disagrees with joins")
	}
	e.join_serial = ranged(st, "joinSerial", 0, TICKET_MAX) or_return
	e.stop_next = ranged(st, "stopNext", 0, MAXN) or_return
	e.stop_done = ranged(st, "stopDone", 0, MAXN) or_return
	e.stop_used = ranged(st, "stopUsed", 0, TICKET_MAX) or_return
	e.stop_joins = ranged(st, "stopJoins", 0, 1) or_return
	_ = decode_tk(q.field_value(st, "lastRel")) or_return

	slots := q.expect_map(q.field_value(st, "slots")) or_return
	if len(slots) != SLOTS {
		return e, fault("slots need one entry per slot")
	}
	seen_slots: [SLOTS]bool
	for entry in slots {
		k := map_key(entry, seen_slots[:]) or_return
		rec := q.expect_record(entry.value) or_return
		q.require_exact_fields(rec, SLOT_FIELDS[:]) or_return
		e.slots[k].busy = q.expect_bool(q.field_value(rec, "busy")) or_return
		e.slots[k].started = q.expect_bool(q.field_value(rec, "started")) or_return
		e.slots[k].t = decode_tk(q.field_value(rec, "tk")) or_return
	}

	status := q.expect_map(q.field_value(st, "status")) or_return
	commits := q.expect_map(q.field_value(st, "commits")) or_return
	results := q.expect_map(q.field_value(st, "results")) or_return
	if len(status) != MAXN || len(commits) != MAXN || len(results) != MAXN {
		return e, fault("index maps need one entry per index")
	}
	seen_status, seen_commits, seen_results: [MAXN]bool
	for entry in status {
		k := map_key(entry, seen_status[:]) or_return
		e.status[k] = status_char(entry.value) or_return
	}
	for entry in commits {
		k := map_key(entry, seen_commits[:]) or_return
		bit := int_value(entry.value, 0, 1) or_return
		e.commits[k] = '1' if bit == 1 else '0'
	}
	for entry in results {
		k := map_key(entry, seen_results[:]) or_return
		e.results[k] = int_value(entry.value, 0, TICKET_MAX) or_return
	}

	out := q.expect_list(q.field_value(st, "out")) or_return
	if len(out) > MAXN {
		return e, fault("out is longer than the model bound")
	}
	e.out = q.alloc_slice(i64, len(out), a) or_return
	for entry, i in out {
		e.out[i] = int_value(entry, 0, TICKET_MAX) or_return
	}
	return e, nil
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != .Init || s.live {
		return false
	}
	s^ = State{live = true, used = a.used, limit = a.limit}
	inits += 1
	return true
}

reply_name :: proc(v: $T) -> string {
	return fmt.tprintf("%v", v)
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	if !s.live {
		return false
	}
	w := &s.w
	switch a.op {
	case .Init:
		return false
	case .Source:
		// An ordinary source step between waves debits one credit.
		between := w.phase == .Idle || w.phase == .Closed
		if between && s.used < min(s.limit, u32(flowrun.MAX_BUDGET)) {
			s.used += 1
			s.reply = "Source"
		} else {
			s.reply = "No_Source"
		}
	case .Open:
		r := flowrun.window_open(w, RUN, s.used, WORKER, JOIN, a.n, a.c, s.used, s.limit)
		s.reply = reply_name(r)
		if r == .Opened {
			s.results, s.out, s.out_len, s.join_serial = {}, {}, 0, 0
		}
	case .Issue:
		_, _, r := flowrun.window_issue(w, &s.used, s.limit)
		s.reply = reply_name(r)
	case .Start:
		s.reply = reply_name(flowrun.window_start(w, a.slot, a.tk))
	case .Stop:
		before := w.phase
		flowrun.window_stop(w, a.cause)
		s.reply = "Stopped" if before == .Running && w.phase == .Stopped else "Noop"
	case .Refuse:
		before := w.live
		flowrun.window_start_refused(w, a.slot, a.tk, a.cause)
		s.reply = "Refused" if w.live < before else "Unknown"
	case .Settle:
		r := flowrun.window_settle(w, a.slot, a.tk, a.success, a.escaped)
		s.reply = reply_name(r)
		if r == .Committed && int(a.tk.item) < MAXN {
			s.results[a.tk.item] = a.tk.serial
		}
	case .Claim:
		t, r := flowrun.window_claim_join(w, &s.used, s.limit)
		s.reply = reply_name(r)
		if r == .Claimed {
			if t.run_id != w.run_id || t.step != w.join || t.wave != w.id || t.item != 0 {
				return false
			}
			s.join_serial = t.serial
			s.out_len = int(w.n)
			for k in 0 ..< int(w.n) {
				s.out[k] = s.results[k] if flowrun.window_committed(w, u32(k)) else 0
			}
		}
	case .Close:
		s.reply = "Closed" if flowrun.window_close(w) else "Busy"
	}
	steps += 1
	return true
}

slot_text :: proc(busy, started: bool, t: flowrun.Ticket) -> string {
	if !busy {
		return "-"
	}
	return fmt.tprintf("%d.%d.%d.%d.%d%s", t.run_id, t.wave, t.step, t.serial, t.item, "s" if started else "u")
}

ints_text :: proc(xs: []i64) -> string {
	b := strings.builder_make(context.temp_allocator)
	for x, i in xs {
		if i > 0 {
			strings.write_byte(&b, ',')
		}
		strings.write_i64(&b, x)
	}
	return strings.to_string(b)
}

count_of :: proc(text: [MAXN]u8, c: u8) -> i64 {
	n: i64
	for x in text {
		if x == c {
			n += 1
		}
	}
	return n
}

// The index state as the production window shows it. A committed bit wins over
// a slot and an issued index with neither is dropped.
actual_status :: proc(w: ^flowrun.Window) -> (text: [MAXN]u8) {
	for k in 0 ..< MAXN {
		idx := u32(k)
		c: u8 = 'p'
		if idx < w.next {
			c = 'd'
		}
		for i in 0 ..< SLOTS {
			if w.slots[i].busy && w.slots[i].ticket.item == idx {
				c = 'l'
			}
		}
		if flowrun.window_committed(w, idx) {
			c = 'c'
		}
		text[k] = c
	}
	return
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	w := &s.w
	ok := q.check_field(diffs, "reply", e.reply, s.reply)
	ok = q.check_field(diffs, "phase", e.phase, phase_name(w.phase)) && ok
	ok = q.check_field(diffs, "cause", e.cause, cause_name(w.stop)) && ok
	ok = q.check_field(diffs, "used", e.used, i64(s.used)) && ok

	want_slots := fmt.tprintf("%s,%s",
		slot_text(e.slots[0].busy, e.slots[0].started, e.slots[0].t),
		slot_text(e.slots[1].busy, e.slots[1].started, e.slots[1].t))
	got_slots := fmt.tprintf("%s,%s",
		slot_text(w.slots[0].busy, w.slots[0].started, w.slots[0].ticket),
		slot_text(w.slots[1].busy, w.slots[1].started, w.slots[1].ticket))
	ok = q.check_field(diffs, "slots", want_slots, got_slots) && ok

	want_status := e.status
	got_status := actual_status(w)
	ok = q.check_field(diffs, "status", fmt.tprintf("%s", string(want_status[:])), fmt.tprintf("%s", string(got_status[:]))) && ok

	if e.phase == "running" || e.phase == "stopped" {
		joins: i64
		if w.joined {
			joins = 1
		}
		ok = q.check_field(diffs, "runId", e.run_id, i64(w.run_id)) && ok
		ok = q.check_field(diffs, "worker", e.worker, i64(w.worker)) && ok
		ok = q.check_field(diffs, "joinStep", e.join_step, i64(w.join)) && ok
		ok = q.check_field(diffs, "wave", e.wave, i64(w.id)) && ok
		ok = q.check_field(diffs, "n", e.n, i64(w.n)) && ok
		ok = q.check_field(diffs, "c", e.c, i64(w.c)) && ok
		ok = q.check_field(diffs, "next", e.next, i64(w.next)) && ok
		ok = q.check_field(diffs, "reserve", e.reserve, i64(w.reserve)) && ok
		ok = q.check_field(diffs, "spent", e.spent, i64(w.spent)) && ok
		ok = q.check_field(diffs, "bytes", e.bytes, i64(w.bytes)) && ok
		ok = q.check_field(diffs, "joins", e.joins, joins) && ok
		ok = q.check_field(diffs, "joinSerial", e.join_serial, i64(s.join_serial)) && ok
		ok = q.check_field(diffs, "done", count_of(want_status, 'c'), i64(w.done)) && ok
		ok = q.check_field(diffs, "live", count_of(want_status, 'l'), i64(w.live)) && ok
		ok = q.check_field(diffs, "dropped", count_of(want_status, 'd'), i64(w.dropped)) && ok

		want_results := e.results
		got_results: [MAXN]i64
		got_commits: [MAXN]u8
		for k in 0 ..< MAXN {
			got_results[k] = i64(s.results[k])
			got_commits[k] = '1' if flowrun.window_committed(w, u32(k)) else '0'
		}
		want_commits := e.commits
		ok = q.check_field(diffs, "results", ints_text(want_results[:]), ints_text(got_results[:])) && ok
		ok = q.check_field(diffs, "commits", fmt.tprintf("%s", string(want_commits[:])), fmt.tprintf("%s", string(got_commits[:]))) && ok
		got_out: [MAXN]i64
		for k in 0 ..< s.out_len {
			got_out[k] = i64(s.out[k])
		}
		ok = q.check_field(diffs, "out", ints_text(e.out), ints_text(got_out[:s.out_len])) && ok

		if e.phase == "stopped" {
			ok = q.check_field(diffs, "stopNext", e.stop_next, i64(w.next)) && ok
			ok = q.check_field(diffs, "stopDone", e.stop_done, i64(w.done)) && ok
			ok = q.check_field(diffs, "stopUsed", e.stop_used, i64(s.used)) && ok
			ok = q.check_field(diffs, "stopJoins", e.stop_joins, joins) && ok
		}
	}
	ok = q.check_field(diffs, "invariant", true, flowrun.window_invariant(w)) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return op_name(a.op)
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "window",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	if code := q.run_cli(driver); code != 0 {
		os.exit(code)
	}
	if inits == 0 || steps == 0 {
		os.exit(1)
	}
}
