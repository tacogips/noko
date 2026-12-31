#+build darwin
package overlap

import "core:fmt"
import "core:os"
import "core:testing"
import x "../../../../odin/instanceexecution"

@(private = "file")
ITF_HEADER :: `{"#meta":{"format":"ITF","format-description":"ITF","source":"tests/deskproof/overlap.qnt","status":"ok","description":"native fixture","timestamp":0},"vars":["c","frozen","fullSeen","last","raceSeen"],"states":[`
@(private = "file")
BASE :: `{"authorized":true,"count":{"#bigint":"0"},"held":{"#bigint":"0"},"live":true,"nextId":{"#bigint":"1"},"row":{"#bigint":"1"},"rows":[],"selected":{"#bigint":"1"},"selectedRev":{"#bigint":"1"}}`
@(private = "file")
INIT :: `{"#meta":{"index":0},"c":` + BASE + `,"frozen":{"#bigint":"0"},"fullSeen":false,"raceSeen":false,"last":{"arg":{"#bigint":"0"},"before":` + BASE + `,"effect":"None","first":false,"op":"init","physical":"None","reason":"None","target":{"#bigint":"0"}}}`
@(private = "file")
SLOT_PREFIX :: `,"last":{"arg":{"#bigint":"0"},"before":` + BASE + `,"effect":"Reserve","first":false,"op":"slotProbe","physical":"`
@(private = "file")
THREE_SLOTS :: `,{"#meta":{"index":1},"c":` + BASE + `,"frozen":{"#bigint":"0"},"fullSeen":false,"raceSeen":false` + SLOT_PREFIX + `Busy","reason":"None","target":{"#bigint":"3"}}}`
@(private = "file")
TWO_SLOTS :: `,{"#meta":{"index":2},"c":` + BASE + `,"frozen":{"#bigint":"0"},"fullSeen":false,"raceSeen":false` + SLOT_PREFIX + `Pending","reason":"None","target":{"#bigint":"2"}}}`

@(test)
overlap_itf_checks_physical_capacity_and_rejects_tampering :: proc(t: ^testing.T) {
	s := Site{"native ITF fixture", 0}
	buf: [4096]byte
	dir, ok := open_fixture(s, &buf)
	if !testing.expect(t, ok) {return}
	defer testing.expect(t, close_fixture(s, dir))
	path := fmt.tprintf("%s/overlap.itf.json", dir)
	valid :: ITF_HEADER + INIT + THREE_SLOTS + TWO_SLOTS + `]}`
	bad_row :: ITF_HEADER + INIT + THREE_SLOTS + `,{"#meta":{"index":2}}]}`
	bad_effect :: ITF_HEADER + INIT + THREE_SLOTS + `,{"#meta":{"index":2},"c":` + BASE +
		`,"frozen":{"#bigint":"0"},"fullSeen":false,"raceSeen":false` + SLOT_PREFIX +
		`Busy","reason":"None","target":{"#bigint":"2"}}}]}`
	for test_case in ([3]struct {text: string, ok: bool}{{valid, true}, {bad_row, false}, {bad_effect, false}}) {
		err := os.write_entire_file(path, test_case.text, {.Read_User, .Write_User})
		if !testing.expect(t, err == nil) {return}
		testing.expect_value(t, check_trace(path, context.allocator), test_case.ok)
	}
}

@(test)
overlap_frozen_next_loser_cannot_mutate_published_reservation :: proc(t: ^testing.T) {
	s := Site{"native frozen reservation", 0}
	buf: [4096]byte
	root, ok := open_fixture(s, &buf)
	if !testing.expect(t, ok) {return}
	defer testing.expect(t, close_fixture(s, root))
	store: Store
	if !testing.expect(t, init_store(s, &store, root)) {return}
	frozen, read := freeze(s, &store)
	if !testing.expect(t, read) {return}
	winner, admitted := run(s, &store, {op = .Run, target = 1, arg = 1}, frozen)
	if !testing.expect(t, admitted) {return}
	testing.expect_value(t, winner.effect, x.Effect.Reserve)
	testing.expect_value(t, winner.record.session, 1)
	before, observed := observe(s, &store)
	if !testing.expect(t, observed) {return}
	testing.expect_value(t, before.next, 2)
	testing.expect_value(t, before.rows[0].phase, x.Phase.Starting)

	loser, rejected := run(s, &store, {op = .Run, target = 1, arg = 1}, frozen)
	if !testing.expect(t, rejected) {return}
	testing.expect_value(t, loser.reason, x.Reason.Stale)
	testing.expect_value(t, loser.effect, x.Effect.None)
	reload, handled := change(s, &store, {op = .Reload, target = 2})
	if !testing.expect(t, handled) {return}
	testing.expect_value(t, reload.reason, x.Reason.Busy)
	after, reopened := observe(s, &store)
	if !testing.expect(t, reopened) {return}
	testing.expect(t, compare_projection(s, "c", before, after))
}

@(test)
overlap_cancel_and_terminal_retry_preserve_peer_and_first_label :: proc(t: ^testing.T) {
	s := Site{"native cancel and settle", 0}
	buf: [4096]byte
	root, ok := open_fixture(s, &buf)
	if !testing.expect(t, ok) {return}
	defer testing.expect(t, close_fixture(s, root))
	store: Store
	if !testing.expect(t, init_store(s, &store, root)) {return}
	for id in u64(1) ..= 2 {
		d, admitted := run(s, &store, {op = .Run, target = id}, {})
		if !testing.expect(t, admitted && d.effect == .Reserve) {return}
		started, applied := change(s, &store, {op = .Start, target = id})
		if !testing.expect(t, applied && started.effect == .Update) {return}
	}
	before, observed := observe(s, &store)
	if !testing.expect(t, observed) {return}
	controls := [?]struct {input: Input, reason: x.Reason, effect: x.Effect, first: bool}{
		{{.Cancel, 4, 1}, .Not_Found, .None, false},
		{{.Cancel, 1, 0}, .Unavailable, .None, false},
		{{.Cancel, 1, 1}, .None, .Update, true},
		{{.Cancel, 1, 1}, .None, .Signal, false},
		{{.Settle, 1, 1}, .None, .Update, false},
		{{.Cancel, 1, 1}, .Settled, .None, false},
		{{.Settle, 1, 1}, .None, .None, false},
		{{.Settle, 1, 2}, .Settled, .None, false},
	}
	for control, i in controls {
		s.step = i + 1
		d, applied := change(s, &store, control.input)
		if !testing.expect(t, applied) {return}
		testing.expect_value(t, d.reason, control.reason)
		testing.expect_value(t, d.effect, control.effect)
		testing.expect_value(t, d.first, control.first)
		after, reopened := observe(s, &store)
		if !testing.expect(t, reopened) {return}
		testing.expect(t, after.rows[1] == before.rows[1])
		testing.expect_value(t, after.held, 2)
		testing.expect_value(t, after.next, 3)
		testing.expect_value(t, after.count, 2 if i < 4 else 1)
		testing.expect_value(t, after.rows[0].label, 0 if i < 2 else 1)
		testing.expect_value(t, after.rows[0].phase,
			x.Phase.Running if i < 2 else .Cancelling if i < 4 else .Completed)
	}
}
