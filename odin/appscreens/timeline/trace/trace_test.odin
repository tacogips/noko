#+test
package runtrace

import "core:testing"

import fr "../../../flowrun"
import rs "../../../runstate"

@(private = "file")
key :: proc(serial: u32, attempt: u64) -> rs.Key {
	return {ticket = fr.Ticket{run_id = 1, serial = serial, step = serial - 1}, attempt = attempt}
}

@(private = "file")
record :: proc(revision, now: u64, op: rs.Operation, k: rs.Key = {}) -> rs.Record {
	return rs.Record{revision = revision, now_ms = now, event = {op = op, key = k}}
}

@(private = "file")
issuing :: proc(r: rs.Record, keys: ..rs.Key) -> rs.Record {
	out := r
	for k, i in keys {out.issued[i] = k}
	out.issued_count = u32(len(keys))
	return out
}

@(private = "file")
closing :: proc(r: rs.Record, d: rs.Disposition, keys: ..rs.Key) -> rs.Record {
	out := r
	for k, i in keys {out.closed[i] = {ticket = k.ticket, attempt = k.attempt, disposition = d}}
	out.closed_count = u32(len(keys))
	return out
}

@(private = "file")
add :: proc(tr: ^Trace, r: rs.Record) -> u64 {
	copied := r
	return trace_add(tr, &copied)
}

@(private = "file")
begun :: proc(start: u64) -> ^Trace {
	tr := new(Trace)
	trace_begin(tr, start)
	return tr
}

@(test)
two_steps :: proc(t: ^testing.T) {
	tr := begun(1000)
	defer free(tr)
	add(tr, issuing(record(2, 1000, .Reserve), key(1, 1)))
	add(tr, record(3, 1000, .Dispatch, key(1, 1)))
	add(tr, closing(record(4, 1010, .Complete, key(1, 1)), .Success, key(1, 1)))
	add(tr, issuing(record(5, 1010, .Reserve), key(2, 2)))
	add(tr, record(6, 1020, .Dispatch, key(2, 2)))
	last := closing(record(7, 4020, .Complete, key(2, 2)), .Success, key(2, 2))
	last.terminal.cause = .Succeeded
	testing.expect_value(t, add(tr, last), u64(3020))
	testing.expect_value(t, tr.count, 2)
	a, b := tr.entries[0], tr.entries[1]
	testing.expect(t, a.issued == 0 && a.started == 0 && a.ended == 10 && a.phase == .Done)
	testing.expect(t, b.issued == 10 && b.started == 20 && b.ended == 3020 && b.phase == .Done)
	testing.expect_value(t, tr.ending, rs.Cause.Succeeded)
	testing.expect_value(t, tr.last, u64(3020))
	testing.expect(t, !trace_open(tr) && !tr.bad)
}

@(test)
recovered_unlaunched :: proc(t: ^testing.T) {
	tr := begun(1000)
	defer free(tr)
	add(tr, issuing(record(2, 1000, .Reserve), key(1, 1)))
	add(tr, issuing(record(3, 1500, .Recover), key(1, 2)))
	testing.expect_value(t, tr.count, 1)
	testing.expect_value(t, tr.entries[0].attempt, u64(2))
	testing.expect_value(t, tr.entries[0].issued, u64(0))
	testing.expect_value(t, tr.entries[0].phase, Phase.Reserved)
}

@(test)
repeated_command :: proc(t: ^testing.T) {
	tr := begun(1000)
	defer free(tr)
	add(tr, issuing(record(2, 1000, .Reserve), key(1, 1)))
	add(tr, record(3, 1000, .Dispatch, key(1, 1)))
	add(tr, issuing(record(4, 1500, .Recover), key(1, 2)))
	testing.expect_value(t, tr.count, 2)
	testing.expect_value(t, tr.replaced, 1)
	old, fresh := tr.entries[0], tr.entries[1]
	testing.expect(t, old.phase == .Replaced && old.closed && old.ended == 500)
	testing.expect(t, fresh.phase == .Reserved && !fresh.closed && fresh.issued == 500)
	latest, found := trace_find(tr, 1)
	testing.expect(t, found && latest.attempt == 2)
}

@(test)
waiting_answer :: proc(t: ^testing.T) {
	tr := begun(1000)
	defer free(tr)
	add(tr, issuing(record(2, 1000, .Reserve), key(1, 1)))
	add(tr, record(3, 1001, .Park, key(1, 1)))
	testing.expect_value(t, tr.entries[0].phase, Phase.Waiting)
	add(tr, record(4, 1002, .Answer_True, key(1, 1)))
	testing.expect_value(t, tr.entries[0].phase, Phase.Answered)
	add(tr, record(5, 1003, .Dispatch, key(1, 1)))
	testing.expect_value(t, tr.entries[0].phase, Phase.Running)
	testing.expect(t, trace_open(tr))
}

@(test)
stop_closes :: proc(t: ^testing.T) {
	tr := begun(1000)
	defer free(tr)
	add(tr, issuing(record(2, 1000, .Reserve), key(1, 1)))
	add(tr, issuing(record(3, 1000, .Reserve), key(2, 2)))
	add(tr, record(4, 1000, .Dispatch, key(1, 1)))
	add(tr, record(5, 1000, .Dispatch, key(2, 2)))
	stop := closing(record(6, 1700, .Stop), .Uncertain, key(1, 1), key(2, 2))
	stop.terminal.cause = .Cancelled
	add(tr, stop)
	for e in tr.entries[:tr.count] {
		testing.expect(t, e.phase == .Uncertain && e.ended == 700)
	}
	testing.expect_value(t, tr.count, 2)
	testing.expect(t, !trace_open(tr) && !tr.bad)
}

@(test)
replaced_bound :: proc(t: ^testing.T) {
	tr := begun(0)
	defer free(tr)
	add(tr, issuing(record(2, 0, .Reserve), key(1, 1)))
	for attempt in u64(1) ..= 300 {
		add(tr, record(attempt * 2 + 1, attempt, .Dispatch, key(1, attempt)))
		add(tr, issuing(record(attempt * 2 + 2, attempt, .Recover), key(1, attempt + 1)))
	}
	testing.expect_value(t, tr.count, MAX_REPLACED + 1)
	testing.expect_value(t, tr.omitted, 44)
	latest, found := trace_find(tr, 1)
	testing.expect(t, found && latest.attempt == 301)
	for e in tr.entries[:MAX_REPLACED] {
		testing.expect(t, e.closed && e.phase == .Replaced)
	}
	testing.expect(t, !tr.bad)
}

@(test)
clock :: proc(t: ^testing.T) {
	tr := begun(1000)
	defer free(tr)
	testing.expect_value(t, add(tr, record(2, 1000, .Poll)), u64(0))
	testing.expect_value(t, add(tr, record(3, 5000, .Poll)), u64(4000))
	testing.expect_value(t, add(tr, record(4, 3000, .Poll)), u64(4000))
}
