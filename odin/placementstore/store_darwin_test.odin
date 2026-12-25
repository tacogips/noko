#+test
package placementstore

import "core:testing"
import placement "../placement"

// These tests use an in-memory database. File mode, read-only inspection and
// damaged files are exercised against the real executable by the acceptance gate.

@(private = "file")
fresh :: proc(t: ^testing.T, heads: []Input) -> Store {
	s, err := open(":memory:", .Create)
	testing.expect_value(t, err, Error.None)
	image: placement.Digest
	image[0] = 7
	testing.expect_value(t, create(&s, "batch-1", image, heads, 1), Error.None)
	s.mode = .Write
	return s
}

@(private = "file")
two :: proc() -> [2]Input {
	return {Input{name = "a.csv", head = transmute([]u8)string("x,y")}, Input{name = "b.pdf", head = transmute([]u8)string("%PDF-1")}}
}

@(private = "file")
driver :: proc(t: ^testing.T, s: ^Store, now: u64) -> placement.Binding {
	d, e, b, err := apply(s, placement.Event{kind = .Schedule, now = now}, nil, -1)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, d, placement.Decision.Reserved)
	testing.expect_value(t, e, placement.Effect.Launch)
	d, _, _, err = apply(s, placement.Event{kind = .Ready, b = b}, nil, -1)
	testing.expect_value(t, d, placement.Decision.Accepted)
	d, e, _, err = apply(s, placement.Event{kind = .Authorize, b = b, now = now + 1}, nil, -1)
	testing.expect_value(t, d, placement.Decision.Authorized)
	testing.expect_value(t, e, placement.Effect.Send_Go)
	testing.expect_value(t, err, Error.None)
	return b
}

@(test)
create_records_inputs_and_an_open_batch :: proc(t: ^testing.T) {
	inputs := two()
	s := fresh(t, inputs[:])
	defer close(&s)
	snap, err := snapshot(&s)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, snap.state.n, 2)
	testing.expect_value(t, snap.meta.revision, 0)
	testing.expect_value(t, string(snap.meta.id[:snap.meta.id_len]), "batch-1")
	name: [MAX_NAME]u8
	head: [MAX_HEAD]u8
	nl, hl, sha, ierr := input(&s, 1, name[:], head[:])
	testing.expect_value(t, ierr, Error.None)
	testing.expect_value(t, string(name[:nl]), "b.pdf")
	testing.expect_value(t, string(head[:hl]), "%PDF-1")
	testing.expect(t, sha == sha256(head[:hl]))
	// A second batch in the same database is refused.
	s.mode = .Create
	testing.expect_value(t, create(&s, "again", placement.Digest{}, inputs[:], 1), Error.Invalid)
}

@(test)
create_refuses_unbounded_inputs :: proc(t: ^testing.T) {
	s, err := open(":memory:", .Create)
	testing.expect_value(t, err, Error.None)
	defer close(&s)
	testing.expect_value(t, create(&s, "x", {}, nil, 1), Error.Invalid)
	big: [MAX_HEAD + 1]u8
	testing.expect_value(t, create(&s, "x", {}, []Input{{name = "a", head = big[:]}}, 1), Error.Invalid)
	testing.expect_value(t, create(&s, "x", {}, []Input{{name = "", head = nil}}, 1), Error.Invalid)
}

@(test)
every_decision_is_durable_and_a_receipt_publishes_once :: proc(t: ^testing.T) {
	inputs := two()
	s := fresh(t, inputs[:])
	defer close(&s)
	b := driver(t, &s, 0)
	snap, _ := snapshot(&s)
	testing.expect_value(t, snap.meta.revision, 3)
	testing.expect_value(t, snap.state.charges, 1)

	bytes := transmute([]u8)string("fmt=csv failure=none")
	digest := sha256(bytes)
	ev := placement.Event{kind = .Result, b = b, now = 5, code = 1, digest = digest}
	// Bytes that do not match the digest are refused and change nothing.
	d, _, _, err := apply(&s, ev, transmute([]u8)string("other"), -1)
	testing.expect_value(t, err, Error.Invalid)
	snap, _ = snapshot(&s)
	testing.expect_value(t, snap.meta.revision, 3)
	testing.expect_value(t, snap.state.jobs[0].phase, placement.Phase.Charged)

	d, _, _, err = apply(&s, ev, bytes, 3)
	testing.expect_value(t, d, placement.Decision.Published)
	testing.expect_value(t, err, Error.None)
	// A stale expected revision is refused.
	_, _, _, err = apply(&s, ev, bytes, 3)
	testing.expect_value(t, err, Error.Stale)
	// A replay returns the same receipt without a new revision.
	d, _, _, err = apply(&s, ev, bytes, -1)
	testing.expect_value(t, d, placement.Decision.Duplicate)
	snap, _ = snapshot(&s)
	testing.expect_value(t, snap.meta.revision, 4)
	// A changed result for the same dispatch conflicts and is not stored.
	other := transmute([]u8)string("fmt=pdf failure=none")
	ev2 := placement.Event{kind = .Result, b = b, now = 6, code = 2, digest = sha256(other)}
	d, _, _, err = apply(&s, ev2, other, -1)
	testing.expect_value(t, d, placement.Decision.Conflict)
	out: [MAX_RESULT]u8
	n, rerr := receipt_bytes(&s, 0, out[:])
	testing.expect_value(t, rerr, Error.None)
	testing.expect_value(t, string(out[:n]), "fmt=csv failure=none")
	_, nerr := receipt_bytes(&s, 1, out[:])
	testing.expect_value(t, nerr, Error.Missing)
}

@(test)
outbox_keeps_cancellation_and_acknowledgement_until_disposed :: proc(t: ^testing.T) {
	inputs := two()
	s := fresh(t, inputs[:])
	defer close(&s)
	b := driver(t, &s, 0)
	bytes := transmute([]u8)string("ok")
	_, _, _, err := apply(&s, placement.Event{kind = .Result, b = b, now = 1, code = 1, digest = sha256(bytes)}, bytes, -1)
	testing.expect_value(t, err, Error.None)
	entries: [2 * MAX_OUTBOX]Outbox_Entry
	n, perr := outbox_pending(&s, entries[:])
	testing.expect_value(t, perr, Error.None)
	testing.expect_value(t, n, 1)
	testing.expect_value(t, entries[0].kind, Outbox_Kind.Ack)
	testing.expect_value(t, outbox_sent(&s, entries[0]), Error.None)
	n, _ = outbox_pending(&s, entries[:])
	testing.expect_value(t, entries[0].sends, 1)

	d, e, _, cerr := apply(&s, placement.Event{kind = .Cancel}, nil, -1)
	testing.expect_value(t, cerr, Error.None)
	testing.expect_value(t, d, placement.Decision.Cancel_Recorded)
	testing.expect_value(t, e, placement.Effect.Send_Stop)
	n, _ = outbox_pending(&s, entries[:])
	testing.expect_value(t, n, 2)
	// A verified stop disposes the stop entry. The acknowledgement stays outstanding.
	d, _, _, cerr = apply(&s, placement.Event{kind = .Stopped, b = b}, nil, -1)
	testing.expect_value(t, d, placement.Decision.Stop_Freed)
	n, _ = outbox_pending(&s, entries[:])
	testing.expect_value(t, n, 1)
	testing.expect_value(t, entries[0].kind, Outbox_Kind.Ack)
	testing.expect_value(t, outbox_dispose(&s, entries[0]), Error.None)
	n, _ = outbox_pending(&s, entries[:])
	testing.expect_value(t, n, 0)
	snap, _ := snapshot(&s)
	testing.expect_value(t, snap.pending_stop, 0)
	testing.expect_value(t, snap.pending_ack, 0)
}

@(test)
damaged_rows_are_corrupt_and_unreachable_states_are_refused :: proc(t: ^testing.T) {
	inputs := two()
	s := fresh(t, inputs[:])
	defer close(&s)
	_ = driver(t, &s, 0)
	// A job that claims a publication it never made is not a reachable state.
	testing.expect_value(t, run(s.db, "UPDATE job SET published=1 WHERE idx=0"), Error.None)
	_, err := snapshot(&s)
	testing.expect_value(t, err, Error.Corrupt)
	_, _, _, aerr := apply(&s, placement.Event{kind = .Cancel}, nil, -1)
	testing.expect_value(t, aerr, Error.Corrupt)
	testing.expect_value(t, run(s.db, "UPDATE job SET published=0 WHERE idx=0"), Error.None)
	testing.expect_value(t, run(s.db, "UPDATE job SET phase=99 WHERE idx=0"), Error.None)
	_, err = snapshot(&s)
	testing.expect_value(t, err, Error.Corrupt)
}

@(test)
read_mode_refuses_writes :: proc(t: ^testing.T) {
	inputs := two()
	s := fresh(t, inputs[:])
	defer close(&s)
	s.mode = .Read
	_, _, _, aerr := apply(&s, placement.Event{kind = .Cancel}, nil, -1)
	testing.expect_value(t, aerr, Error.Invalid)
	testing.expect_value(t, outbox_sent(&s, Outbox_Entry{}), Error.Invalid)
}
