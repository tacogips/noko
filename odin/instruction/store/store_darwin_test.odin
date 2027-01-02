#+test
#+build darwin
package instruction_store

import instruction ".."
import "core:fmt"
import "core:sys/posix"
import "core:testing"

foreign import test_libc "system:c"

@(default_calling_convention = "c")
foreign test_libc {
	@(private = "file")
	mkdtemp :: proc(template: [^]u8) -> cstring ---
}

// A private synthetic directory below TMPDIR, removed by cleanup.
@(private = "file")
Host :: struct {
	path: [1024]u8,
	n:    int,
	fd:   i32,
}

@(private = "file")
make_host :: proc(t: ^testing.T) -> (h: Host) {
	base := posix.getenv("TMPDIR")
	testing.expect(t, base != nil)
	real: [1024]u8
	testing.expect(t, posix.realpath(base, &real[0]) != nil)
	text := fmt.bprintf(h.path[:], "%s/inbox.XXXXXX", cstring(&real[0]))
	h.n = len(text)
	testing.expect(t, mkdtemp(raw_data(h.path[:])) != nil)
	h.fd = i32(posix.open(cstring(&h.path[0]), {.DIRECTORY, .CLOEXEC}))
	testing.expect(t, h.fd >= 0)
	return
}

@(private = "file")
drop_host :: proc(h: ^Host) {
	_ = posix.unlinkat(posix.FD(h.fd), "inbox.db", {})
	posix.close(posix.FD(h.fd))
	_ = posix.rmdir(cstring(&h.path[0]))
}

@(private = "file")
open_host :: proc(t: ^testing.T, h: ^Host, cut := Cut.None) -> Store {
	s, why := open(h.fd, string(h.path[:h.n]), true, Options{cut = cut})
	testing.expect_value(t, why, Error.None)
	return s
}

@(private = "file")
sample :: proc(tag: u8, attempt: u64) -> (r: Record) {
	r.drone[6], r.drone[8], r.drone[15] = 0x70, 0x80, tag
	r.run_key[0], r.binding[0] = tag, tag
	r.task, r.generation, r.attempt, r.epoch = 2, 1, attempt, 1
	r.topic_n = copy(r.topic_bytes[:], "topic:alpha")
	r.text_n = copy(r.text_bytes[:], "hello")
	for i in 0 ..< 2 {
		r.after[i] = r.drone
		r.after[i][14] = u8(i + 1)
	}
	r.after_count = 2
	return
}

@(private = "file")
expect_rows :: proc(t: ^testing.T, s: ^Store, requests, edges, receipts: u64) {
	got_requests, got_edges, got_receipts, why := rows(s)
	testing.expect_value(t, why, Error.None)
	testing.expect_value(t, got_requests, requests)
	testing.expect_value(t, got_edges, edges)
	testing.expect_value(t, got_receipts, receipts)
}

@(test)
intake_is_atomic_and_a_lost_acknowledgement_is_indeterminate :: proc(t: ^testing.T) {
	h := make_host(t)
	defer drop_host(&h)
	record := sample(1, 1)
	for cut in ([]Cut{.Intake_Request, .Intake_Edges}) {
		s := open_host(t, &h, cut)
		testing.expect_value(t, intake(&s, &record, 1, 2, 10), Error.Write_Failed)
		expect_rows(t, &s, 0, 0, 0)
		close(&s)
	}
	s := open_host(t, &h, .Intake_Committed)
	testing.expect_value(t, intake(&s, &record, 1, 2, 10), Error.Indeterminate)
	close(&s)
	again := open_host(t, &h)
	defer close(&again)
	expect_rows(t, &again, 1, 2, 1)
	stored, why := get(&again, record.drone)
	testing.expect_value(t, why, Error.None)
	testing.expect_value(t, stored.row.state, instruction.State.Pending)
	testing.expect_value(t, record_text(&stored), "hello")
	testing.expect_value(t, stored.after[1], record.after[1])
	drone, found, ferr := find_run(&again, record.run_key)
	testing.expect_value(t, ferr, Error.None)
	testing.expect(t, found)
	testing.expect_value(t, drone, record.drone)
}

@(test)
one_drone_holds_one_run_and_one_lease :: proc(t: ^testing.T) {
	h := make_host(t)
	defer drop_host(&h)
	s := open_host(t, &h)
	defer close(&s)
	first := sample(1, 1)
	testing.expect_value(t, intake(&s, &first, 1, 2, 10), Error.None)
	testing.expect_value(t, intake(&s, &first, 1, 2, 10), Error.Conflict)
	same_lease := sample(2, 1)
	testing.expect_value(t, intake(&s, &same_lease, 1, 2, 10), Error.Conflict)
	same_run := sample(3, 3)
	same_run.run_key = first.run_key
	testing.expect_value(t, intake(&s, &same_run, 1, 2, 10), Error.Conflict)
	expect_rows(t, &s, 1, 2, 1)
}

@(test)
transitions_are_conditional_and_refusals_write_nothing :: proc(t: ^testing.T) {
	h := make_host(t)
	defer drop_host(&h)
	s := open_host(t, &h)
	defer close(&s)
	record := sample(1, 1)
	testing.expect_value(t, intake(&s, &record, 1, 2, 10), Error.None)
	row, reason, why := transition(&s, record.drone, instruction.Event{op = .Claim, owner = 5})
	testing.expect_value(t, why, Error.None)
	testing.expect_value(t, reason, instruction.Reason.None)
	testing.expect_value(t, row.fence, u64(1))
	facts := instruction.Facts{consent = true, policy = true, binding = true, order = true, now = 11, deadline = 20}
	_, stale, serr := transition(&s, record.drone, instruction.Event{op = .Start, owner = 5, fence = 2, facts = facts})
	testing.expect_value(t, serr, Error.None)
	testing.expect_value(t, stale, instruction.Reason.Stale_Owner)
	_, won, _ := transition(&s, record.drone, instruction.Event{op = .Start, owner = 5, fence = 1, facts = facts})
	testing.expect_value(t, won, instruction.Reason.None)
	_, twice, _ := transition(&s, record.drone, instruction.Event{op = .Start, owner = 5, fence = 1, facts = facts})
	testing.expect_value(t, twice, instruction.Reason.Not_Claimed)
	evidence, digest: instruction.Digest
	evidence[0], digest[0] = 9, 8
	_, done, derr := transition(&s, record.drone, instruction.Event{op = .Complete, owner = 5, fence = 1, delivered = true}, evidence, digest)
	testing.expect_value(t, derr, Error.None)
	testing.expect_value(t, done, instruction.Reason.None)
	stored, _ := get(&s, record.drone)
	testing.expect_value(t, stored.row.state, instruction.State.Completed)
	testing.expect_value(t, stored.evidence, evidence)
	testing.expect_value(t, stored.digest, digest)
}

@(test)
damaged_rows_are_corrupt_and_reads_create_nothing :: proc(t: ^testing.T) {
	h := make_host(t)
	defer drop_host(&h)
	_, missing := open(h.fd, string(h.path[:h.n]), false)
	testing.expect_value(t, missing, Error.Missing)
	st: posix.stat_t
	testing.expect(t, posix.fstatat(posix.FD(h.fd), "inbox.db", &st, {}) != .OK)
	s := open_host(t, &h)
	defer close(&s)
	record := sample(1, 1)
	testing.expect_value(t, intake(&s, &record, 1, 2, 10), Error.None)
	testing.expect_value(t, run(s.db, "DELETE FROM edge WHERE position=0"), Error.None)
	_, why := get(&s, record.drone)
	testing.expect_value(t, why, Error.Corrupt)
}
