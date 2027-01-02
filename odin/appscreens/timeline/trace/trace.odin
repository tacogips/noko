// The attempts of one run, folded from its journal records. No IO.
package runtrace

import "core:slice"

import fr "../../../flowrun"
import rs "../../../runstate"

// Test only. Empty in every shipped build.
MUTANT :: #config(RUNTRACE_MUTANT, "")

MAX_TICKETS :: fr.MAX_BUDGET // 256
MAX_REPLACED :: 256
MAX_ATTEMPTS :: MAX_TICKETS + MAX_REPLACED

Phase :: enum u8 {
	Reserved, Running, Waiting, Answered, Rejected, // open
	Done, Failed, Unlaunched, Uncertain, Replaced, // ended
}

// Times are milliseconds from the start of the run.
Attempt :: struct {
	ticket:   fr.Ticket,
	attempt:  u64, // unique in a run
	issued:   u64,
	started:  u64,
	ended:    u64,
	launched: bool, // started is valid
	closed:   bool, // ended is valid
	lost:     bool, // the worker lost the result
	phase:    Phase,
	cause:    rs.Cause,
	output:   rs.Ref, // size 0: none
}

// About 60 KiB: keep it on the heap.
Trace :: struct {
	start:    u64,
	last:     u64, // offset of the latest record
	revision: u64,
	entries:  [MAX_ATTEMPTS]Attempt,
	count:    int,
	replaced: int, // replaced attempts kept in entries
	omitted:  int, // replaced attempts no longer kept
	ending:   rs.Cause, // None while the run is open
	bad:      bool,
	latest:   [MAX_TICKETS + 1]u16, // serial -> index + 1
}

trace_begin :: proc(t: ^Trace, start_ms: u64) {
	t^ = {}
	t.start = start_ms
}

// For a reader that learns the start only after the records: begin with 0 and
// rebase afterwards. The offsets are the same because saturating subtraction and
// max commute.
trace_rebase :: proc(t: ^Trace, start_ms: u64) {
	shift :: proc(v: u64, start: u64) -> u64 {return v - start if v >= start else 0}
	t.start = start_ms
	t.last = shift(t.last, start_ms)
	for &e in t.entries[:t.count] {
		e.issued = shift(e.issued, start_ms)
		if e.launched {e.started = shift(e.started, start_ms)}
		if e.closed {e.ended = shift(e.ended, start_ms)}
	}
}

@(private)
serial_ok :: proc(serial: u32) -> bool {
	return serial >= 1 && serial <= MAX_TICKETS
}

// The latest attempt of a ticket.
trace_find :: proc(t: ^Trace, serial: u32) -> (^Attempt, bool) {
	if !serial_ok(serial) || t.latest[serial] == 0 {return nil, false}
	return &t.entries[t.latest[serial] - 1], true
}

@(private)
matching :: proc(t: ^Trace, key: rs.Key) -> (^Attempt, bool) {
	if !serial_ok(key.ticket.serial) {
		t.bad = true
		return nil, false
	}
	e, ok := trace_find(t, key.ticket.serial)
	if !ok || e.attempt != key.attempt {return nil, false}
	return e, true
}

@(private)
issue :: proc(t: ^Trace, key: rs.Key, at: u64) {
	serial := key.ticket.serial
	if !serial_ok(serial) {
		t.bad = true
		return
	}
	fresh := Attempt{ticket = key.ticket, attempt = key.attempt, issued = at}
	index := int(t.latest[serial]) - 1
	if index >= 0 {
		e := &t.entries[index]
		if e.attempt == key.attempt {return}
		if !e.launched {
			// A recovered but unlaunched attempt is not a row of its own.
			fresh.issued = e.issued
			e^ = fresh
			return
		}
		when MUTANT != "keep_old_open" {
			if !e.closed {
				e.phase, e.ended, e.closed = .Replaced, at, true
			}
		}
		if t.replaced == MAX_REPLACED {
			e^ = fresh
			t.omitted += 1
			return
		}
		t.replaced += 1
	}
	if t.count >= MAX_ATTEMPTS {
		t.bad = true
		return
	}
	t.entries[t.count] = fresh
	t.count += 1
	t.latest[serial] = u16(t.count)
}

@(private)
close_attempt :: proc(t: ^Trace, r: rs.Receipt, at: u64) {
	e, ok := matching(t, rs.Key{ticket = r.ticket, attempt = r.attempt})
	if !ok {
		t.bad = true
		return
	}
	if !e.closed {
		e.ended = at
		e.closed = true
	}
	e.output = r.output
	e.cause = r.failure
	switch r.disposition {
	case .Success: e.phase = .Done
	case .Failure: e.phase = .Failed
	case .Unlaunched: e.phase = .Unlaunched
	case .Uncertain: e.phase = .Uncertain
	case .Absent: t.bad = true
	}
}

// Call in revision order. at is the offset of the record.
trace_add :: proc(t: ^Trace, r: ^rs.Record) -> (at: u64) {
	now := r.now_ms - t.start if r.now_ms >= t.start else 0
	// Time never runs backwards: a Clock_Lost stop repeats an old time.
	at = max(now, t.last)
	t.last = at
	t.revision = r.revision
	#partial switch r.event.op {
	case .Dispatch:
		if e, ok := matching(t, r.event.key); ok {
			e.started, e.launched, e.phase = at, true, .Running
		}
	case .Park:
		if e, ok := matching(t, r.event.key); ok {e.phase = .Waiting}
	case .Answer_True, .Answer_False:
		if e, ok := matching(t, r.event.key); ok {e.phase = .Answered}
	case .Loss:
		if e, ok := matching(t, r.event.key); ok {e.lost = true}
	case .Prompt_Reject:
		if e, ok := matching(t, r.event.key); ok {
			e.phase, e.ended, e.closed = .Rejected, at, true
		}
	}
	for i in 0 ..< min(int(r.issued_count), len(r.issued)) {
		issue(t, r.issued[i], at)
	}
	for i in 0 ..< min(int(r.closed_count), len(r.closed)) {
		close_attempt(t, r.closed[i], at)
	}
	if r.terminal.cause != .None {t.ending = r.terminal.cause}
	return
}

// A launched attempt has not ended and the run has not.
trace_open :: proc(t: ^Trace) -> bool {
	if t.ending != .None {return false}
	for i in 0 ..< t.count {
		if t.entries[i].launched && !t.entries[i].closed {return true}
	}
	return false
}

// Attempts in order of issue. An overwritten entry of a long run keeps its place
// in entries, so a reader that shows them sorts a copy.
trace_order :: proc(attempts: []Attempt) {
	slice.sort_by(attempts, proc(a, b: Attempt) -> bool {
		if a.issued != b.issued {return a.issued < b.issued}
		return a.attempt < b.attempt
	})
}
