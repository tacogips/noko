package main

// Production ITF replay for odin/runstate/window.qnt
// (docs/migration/noko-window-durable.md, Required evidence).
//
// This package imports flowrun and runstate and uses only their public names.
// Each trace row is decoded twice. The `inp` record gives the operation and its
// inputs and the other variables give the expected observations. Records go
// through runstate.window_apply on a scratch copy of the cursor, which is
// swapped in only when the record is accepted, as live proposals do. A restart
// refolds the retained records through runstate.window_apply into a new cursor
// and continues from that cursor, never from the live one.
//
// Observations come from the production cursor and from a small host record the
// consumer keeps outside the kernel, as the real host does. The host counts
// starts per index, holds volatile rights, keeps result references and builds
// the ordered join array by reading committed bits in index order. Each is
// written only after the kernel accepted the record. Replay mints no right. No
// expected value is copied into the actual state. The initial row is compared
// like every other row.
//
// This is production evidence for the fold kernel and the decisions after a
// restart. It does not exercise prepare, the runstore image, runhost
// consume_start, the driver or the CLI, which are separate stages.
//
// Malformed traces, unknown operations, missing or surplus fields and
// out-of-alphabet integers are decode faults with fixed text.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import q "../../../vendor/raven/quint-odin"
import fr "../../../odin/flowrun"
import rs "../../../odin/runstate"

MAXN :: 9
RUN :: 7
WORKER :: 5
JOIN :: 6
SOURCE :: 1
TICKET_MAX :: 300
LIMIT_MAX :: 256
LOG_MAX :: 512
SLOTS :: fr.MAX_CONCURRENCY

#assert(fr.MAX_CONCURRENCY == 2)

STATE_VARS := [?]string{"st", "rep", "inp"}
INP_FIELDS := [?]string{"op", "slot", "tk", "ok", "escaped", "cause", "n", "c", "limit", "used"}
TK_FIELDS := [?]string{"runId", "wave", "step", "serial", "item"}
SLOT_FIELDS := [?]string{"busy", "started", "right", "tk"}
ST_FIELDS := [?]string {
	"phase", "cause", "wave", "n", "c", "next", "base", "used", "limit", "spent", "bytes", "joined",
	"claim", "slots", "status", "results", "escs", "starts", "out", "logLen", "acq", "nxt",
	"stopNext", "stopUsed", "stopDone", "stopJoined", "lastRel",
}
REPLIES := [?]string{"", "Applied", "Rejected", "Restarted"}
NEXTS := [?]string{"Open_Window", "Issue", "Claim_Join", "Join_Claimed", "Ambiguous", "Replace", "Stopped"}
PHASES := [?]string{"idle", "running", "stopped"}
CAUSES := [?]string{"", "failed", "cancelled", "timeout", "limit", "oom"}

Op :: enum u8 {
	Init,
	Open,
	Issue,
	Dispatch,
	Settle,
	Claim,
	Stop,
	Restart,
}

Action :: struct {
	op:      Op,
	slot:    u32,
	tk:      fr.Ticket,
	success: bool,
	escaped: u32,
	cause:   fr.Window_Stop,
	n, c:    u32,
	limit:   u32,
	used:    u32,
}

Exp_Slot :: struct {
	busy, started, right: bool,
	t:                    fr.Ticket,
}

Expected :: struct {
	reply, phase, cause, nxt:                     string,
	wave, n, c, next, used, limit, spent:         i64,
	bytes, claim, log_len, acq:                   i64,
	joined, stop_joined:                          bool,
	stop_next, stop_used, stop_done:              i64,
	slots:                                        [SLOTS]Exp_Slot,
	status:                                       [MAXN]u8,
	results, escs, starts:                        [MAXN]i64,
	out:                                          []i64,
}

// What the host keeps outside the kernel.
Host :: struct {
	results, escs, starts: [MAXN]u32,
	rights:                [SLOTS]bool,
	out:                   [MAXN]u32,
	out_len:               int,
	claim:                 u32,
}

State :: struct {
	live:                bool,
	init_used, init_lim: u32,
	cur:                 rs.Window_Cursor,
	host:                Host,
	log:                 [LOG_MAX]rs.Window_Event,
	log_n:               int,
	acq:                 u32,
	reply:               string,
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

decode_cause :: proc(name: string) -> (c: fr.Window_Stop, ok: bool) {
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

cause_name :: proc(c: fr.Window_Stop) -> string {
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

phase_name :: proc(p: fr.Window_Phase) -> string {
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
	case .Init:     return "init"
	case .Open:     return "open"
	case .Issue:    return "issue"
	case .Dispatch: return "dispatch"
	case .Settle:   return "settle"
	case .Claim:    return "claim"
	case .Stop:     return "stop"
	case .Restart:  return "restart"
	}
	return "?"
}

decode_tk :: proc(v: q.Value) -> (t: fr.Ticket, err: q.Decode_Error) {
	r := q.expect_record(v) or_return
	q.require_exact_fields(r, TK_FIELDS[:]) or_return
	run := ranged(r, "runId", 0, TICKET_MAX) or_return
	wave := ranged(r, "wave", 0, TICKET_MAX) or_return
	step := ranged(r, "step", 0, TICKET_MAX) or_return
	serial := ranged(r, "serial", 0, TICKET_MAX) or_return
	item := ranged(r, "item", 0, MAXN + 1) or_return
	return fr.Ticket{run_id = u64(run), serial = u32(serial), step = u32(step), wave = u32(wave), item = u32(item)}, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	name := q.expect_string(q.field_value(inp, "op")) or_return
	switch name {
	case "init":     act.op = .Init
	case "open":     act.op = .Open
	case "issue":    act.op = .Issue
	case "dispatch": act.op = .Dispatch
	case "settle":   act.op = .Settle
	case "claim":    act.op = .Claim
	case "stop":     act.op = .Stop
	case "restart":  act.op = .Restart
	case:            return {}, fault("unknown op")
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
	act.limit = u32(ranged(inp, "limit", 0, LIMIT_MAX) or_return)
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

// An index keyed integer map of exactly MAXN entries in 0 through hi.
index_ints :: proc(v: q.Value, hi: i64) -> (xs: [MAXN]i64, err: q.Decode_Error) {
	m := q.expect_map(v) or_return
	if len(m) != MAXN {
		return xs, fault("index maps need one entry per index")
	}
	seen: [MAXN]bool
	for entry in m {
		k := map_key(entry, seen[:]) or_return
		xs[k] = int_value(entry.value, 0, hi) or_return
	}
	return xs, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	e.reply = choice(q.field_value(row, "rep"), REPLIES[:], "unknown reply") or_return
	st := q.expect_record(q.field_value(row, "st")) or_return
	q.require_exact_fields(st, ST_FIELDS[:]) or_return
	e.phase = choice(q.field_value(st, "phase"), PHASES[:], "unknown phase") or_return
	e.cause = choice(q.field_value(st, "cause"), CAUSES[:], "unknown cause") or_return
	e.nxt = choice(q.field_value(st, "nxt"), NEXTS[:], "unknown decision") or_return
	e.wave = ranged(st, "wave", 0, TICKET_MAX) or_return
	e.n = ranged(st, "n", 0, MAXN) or_return
	e.c = ranged(st, "c", 0, SLOTS) or_return
	e.next = ranged(st, "next", 0, MAXN) or_return
	_ = ranged(st, "base", 0, TICKET_MAX) or_return
	e.used = ranged(st, "used", 0, TICKET_MAX) or_return
	e.limit = ranged(st, "limit", 0, LIMIT_MAX) or_return
	e.spent = ranged(st, "spent", 0, MAXN + 1) or_return
	e.bytes = ranged(st, "bytes", 0, fr.WINDOW_MAX_RESULT_BYTES) or_return
	e.joined = q.expect_bool(q.field_value(st, "joined")) or_return
	e.claim = ranged(st, "claim", 0, TICKET_MAX) or_return
	e.log_len = ranged(st, "logLen", 0, LOG_MAX) or_return
	e.acq = ranged(st, "acq", 0, LOG_MAX) or_return
	e.stop_next = ranged(st, "stopNext", 0, MAXN) or_return
	e.stop_used = ranged(st, "stopUsed", 0, TICKET_MAX) or_return
	e.stop_done = ranged(st, "stopDone", 0, MAXN) or_return
	e.stop_joined = q.expect_bool(q.field_value(st, "stopJoined")) or_return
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
		e.slots[k].right = q.expect_bool(q.field_value(rec, "right")) or_return
		e.slots[k].t = decode_tk(q.field_value(rec, "tk")) or_return
	}

	status := q.expect_map(q.field_value(st, "status")) or_return
	if len(status) != MAXN {
		return e, fault("index maps need one entry per index")
	}
	seen_status: [MAXN]bool
	for entry in status {
		k := map_key(entry, seen_status[:]) or_return
		e.status[k] = status_char(entry.value) or_return
	}
	e.results = index_ints(q.field_value(st, "results"), TICKET_MAX) or_return
	e.escs = index_ints(q.field_value(st, "escs"), 24578) or_return
	e.starts = index_ints(q.field_value(st, "starts"), 1) or_return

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
	s^ = State {
		live      = true,
		init_used = a.used,
		init_lim  = a.limit,
		cur       = rs.window_cursor_init(SOURCE, a.used, a.limit),
	}
	inits += 1
	return true
}

// Host effects of one record the kernel accepted. `mint` is true only for a
// fresh proposal in this acquisition and never for replay.
absorb :: proc(h: ^Host, before, after: ^rs.Window_Cursor, e: rs.Window_Event, mint: bool) {
	b, w := &before.window, &after.window
	switch e.op {
	case .Open:
		h^ = {}
	case .Issue:
	case .Dispatch:
		if int(e.ticket.item) < MAXN {
			h.starts[e.ticket.item] += 1
		}
		if mint && int(e.slot) < SLOTS {
			h.rights[e.slot] = true
		}
	case .Settle:
		if w.done > b.done && int(e.ticket.item) < MAXN {
			h.results[e.ticket.item] = e.ticket.serial
			h.escs[e.ticket.item] = e.escaped
		}
	case .Claim:
		h.claim = e.ticket.serial
		h.out_len = int(w.n)
		for k in 0 ..< int(w.n) {
			h.out[k] = h.results[k] if fr.window_committed(w, u32(k)) else 0
		}
	case .Stop:
	}
	for i in 0 ..< SLOTS {
		if !w.slots[i].busy {
			h.rights[i] = false
		}
	}
	if w.phase != .Running {
		h.rights = {}
	}
}

// Rebuilds the cursor and the host references from the retained records alone.
refold :: proc(s: ^State) -> bool {
	fresh := rs.window_cursor_init(SOURCE, s.init_used, s.init_lim)
	host: Host
	for k in 0 ..< s.log_n {
		before := fresh
		if rs.window_apply(&fresh, RUN, s.log[k]) != .Applied {
			return false
		}
		absorb(&host, &before, &fresh, s.log[k], false)
	}
	if fresh != s.cur {
		return false
	}
	same := host.results == s.host.results && host.escs == s.host.escs && host.starts == s.host.starts
	same = same && host.out == s.host.out && host.out_len == s.host.out_len && host.claim == s.host.claim
	if !same {
		return false
	}
	s.cur, s.host = fresh, host
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	if !s.live {
		return false
	}
	ev: rs.Window_Event
	switch a.op {
	case .Init:
		return false
	case .Open:
		ev = {op = .Open, n = a.n, c = a.c, worker = WORKER, join = JOIN}
	case .Issue:
		ev = {op = .Issue, ticket = a.tk, slot = a.slot}
	case .Dispatch:
		ev = {op = .Dispatch, ticket = a.tk, slot = a.slot}
	case .Settle:
		ev = {op = .Settle, ticket = a.tk, slot = a.slot, ok = a.success, escaped = a.escaped}
	case .Claim:
		ev = {op = .Claim, ticket = a.tk}
	case .Stop:
		ev = {op = .Stop, cause = a.cause}
	case .Restart:
		s.reply = "Restarted" if refold(s) else "Refold_Failed"
		s.acq += 1
		s.host.rights = {}
		steps += 1
		return true
	}
	if s.log_n >= LOG_MAX {
		return false
	}
	trial := s.cur
	if rs.window_apply(&trial, RUN, ev) == .Applied {
		absorb(&s.host, &s.cur, &trial, ev, true)
		s.cur = trial
		s.log[s.log_n] = ev
		s.log_n += 1
		s.reply = "Applied"
	} else {
		s.reply = "Rejected"
	}
	steps += 1
	return true
}

slot_text :: proc(busy, started, right: bool, t: fr.Ticket) -> string {
	if !busy {
		return "-"
	}
	return fmt.tprintf("%d.%d.%d.%d.%d%s%s", t.run_id, t.wave, t.step, t.serial, t.item,
		"s" if started else "u", "r" if right else "-")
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
actual_status :: proc(w: ^fr.Window) -> (text: [MAXN]u8) {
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
		if fr.window_committed(w, idx) {
			c = 'c'
		}
		text[k] = c
	}
	return
}

widen :: proc(xs: [MAXN]u32) -> (out: [MAXN]i64) {
	for x, i in xs {
		out[i] = i64(x)
	}
	return
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	w := &s.cur.window
	probe := s.cur
	ok := q.check_field(diffs, "reply", e.reply, s.reply)
	ok = q.check_field(diffs, "nxt", e.nxt, fmt.tprintf("%v", rs.window_next(&probe))) && ok
	ok = q.check_field(diffs, "phase", e.phase, phase_name(w.phase)) && ok
	ok = q.check_field(diffs, "cause", e.cause, cause_name(w.stop)) && ok
	ok = q.check_field(diffs, "used", e.used, i64(s.cur.used)) && ok
	ok = q.check_field(diffs, "limit", e.limit, i64(s.cur.limit)) && ok

	want_slots := fmt.tprintf("%s,%s",
		slot_text(e.slots[0].busy, e.slots[0].started, e.slots[0].right, e.slots[0].t),
		slot_text(e.slots[1].busy, e.slots[1].started, e.slots[1].right, e.slots[1].t))
	got_slots := fmt.tprintf("%s,%s",
		slot_text(w.slots[0].busy, w.slots[0].started, s.host.rights[0], w.slots[0].ticket),
		slot_text(w.slots[1].busy, w.slots[1].started, s.host.rights[1], w.slots[1].ticket))
	ok = q.check_field(diffs, "slots", want_slots, got_slots) && ok

	want_status := e.status
	got_status := actual_status(w)
	ok =q.check_field(diffs, "status", string(want_status[:]), string(got_status[:])) && ok

	if e.phase == "running" || e.phase == "stopped" {
		ok = q.check_field(diffs, "wave", e.wave, i64(w.id)) && ok
		ok = q.check_field(diffs, "n", e.n, i64(w.n)) && ok
		ok = q.check_field(diffs, "c", e.c, i64(w.c)) && ok
		ok = q.check_field(diffs, "next", e.next, i64(w.next)) && ok
		ok = q.check_field(diffs, "spent", e.spent, i64(w.spent)) && ok
		ok = q.check_field(diffs, "bytes", e.bytes, i64(w.bytes)) && ok
		ok = q.check_field(diffs, "joined", e.joined, w.joined) && ok
		ok = q.check_field(diffs, "claim", e.claim, i64(s.host.claim)) && ok
		ok = q.check_field(diffs, "done", count_of(want_status, 'c'), i64(w.done)) && ok
		ok = q.check_field(diffs, "live", count_of(want_status, 'l'), i64(w.live)) && ok
		ok = q.check_field(diffs, "dropped", count_of(want_status, 'd'), i64(w.dropped)) && ok
		want_results, want_escs, want_starts := e.results, e.escs, e.starts
		got_results, got_escs, got_starts := widen(s.host.results), widen(s.host.escs), widen(s.host.starts)
		ok = q.check_field(diffs, "results", ints_text(want_results[:]), ints_text(got_results[:])) && ok
		ok = q.check_field(diffs, "escs", ints_text(want_escs[:]), ints_text(got_escs[:])) && ok
		ok = q.check_field(diffs, "starts", ints_text(want_starts[:]), ints_text(got_starts[:])) && ok
		got_out: [MAXN]i64
		for k in 0 ..< s.host.out_len {
			got_out[k] = i64(s.host.out[k])
		}
		ok = q.check_field(diffs, "out", ints_text(e.out), ints_text(got_out[:s.host.out_len])) && ok
		if e.phase == "stopped" {
			ok = q.check_field(diffs, "stopNext", e.stop_next, i64(w.next)) && ok
			ok = q.check_field(diffs, "stopUsed", e.stop_used, i64(s.cur.used)) && ok
			ok = q.check_field(diffs, "stopDone", e.stop_done, i64(w.done)) && ok
			ok = q.check_field(diffs, "stopJoined", e.stop_joined, w.joined) && ok
		}
	}
	ok = q.check_field(diffs, "logLen", e.log_len, i64(s.log_n)) && ok
	ok = q.check_field(diffs, "acq", e.acq, i64(s.acq)) && ok
	ok = q.check_field(diffs, "invariant", true, fr.window_invariant(w)) && ok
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
