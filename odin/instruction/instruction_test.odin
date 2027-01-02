#+test
package instruction

import "core:testing"

@(private = "file")
good :: proc(now, deadline: u64) -> Facts {
	return Facts{consent = true, policy = true, binding = true, order = true, now = now, deadline = deadline}
}

@(private = "file")
held :: proc() -> Row {
	return Row{state = .Claimed, owner = 7, fence = 1, last_time = 100}
}

@(private = "file")
start :: proc(r: Row, owner, fence: u64, f: Facts) -> (Row, Reason) {
	return step(r, Event{op = .Start, owner = owner, fence = fence, facts = f})
}

// The same vectors are proved in proofs/Instruction.lean.
@(test)
start_matches_the_lean_vectors :: proc(t: ^testing.T) {
	Vector :: struct {
		owner, fence, now, deadline: u64,
		want:                        Reason,
	}
	vectors := []Vector{
		{7, 1, 100, 101, .None},
		{7, 1, 100, 100, .Expired},
		{7, 1, 99, 101, .Clock},
		{7, 1, 101, 101, .Expired},
		{7, 1, 100, 0, .Expired},
		{7, 1, max(u64) - 1, max(u64), .None},
		{7, 1, max(u64), max(u64), .Expired},
		{8, 1, 100, 101, .Stale_Owner},
		{7, 2, 100, 101, .Stale_Owner},
	}
	for v in vectors {
		_, why := start(held(), v.owner, v.fence, good(v.now, v.deadline))
		testing.expect_value(t, why, v.want)
	}
	a, b: ID
	a[0], b[0] = 1, 2
	testing.expect(t, order_matches({a, b}, {a, b}))
	testing.expect(t, !order_matches({a, b}, {b, a}))
	testing.expect(t, !order_matches({a}, {a, b}))
}

@(test)
refusals_leave_the_row_unchanged :: proc(t: ^testing.T) {
	broken := [5]Facts{}
	for &f in broken {f = good(100, 101)}
	broken[0].consent = false
	broken[1].policy = false
	broken[2].cancelled = true
	broken[3].binding = false
	broken[4].order = false
	want := [5]Reason{.Consent, .Policy, .Cancelled, .Binding, .Order}
	for f, i in broken {
		after, why := start(held(), 7, 1, f)
		testing.expect_value(t, why, want[i])
		testing.expect_value(t, after, held())
	}
	full := Row{state = .Pending, fence = max(u64)}
	after, why := step(full, Event{op = .Claim, owner = 1})
	testing.expect_value(t, why, Reason.Overflow)
	testing.expect_value(t, after, full)
	recorded, repeat := step(held(), Event{op = .Intake, same = true})
	testing.expect_value(t, repeat, Reason.Repeat)
	testing.expect_value(t, recorded, held())
	_, conflict := step(held(), Event{op = .Intake})
	testing.expect_value(t, conflict, Reason.Conflict)
}

@(test)
a_spent_row_never_starts_again :: proc(t: ^testing.T) {
	row, why := start(held(), 7, 1, good(100, 101))
	testing.expect_value(t, why, Reason.None)
	for op in Op {
		for delivered in ([]bool{false, true}) {
			after, _ := step(row, Event{op = op, owner = 7, fence = 1, delivered = delivered, facts = good(100, 101)})
			testing.expect(t, after.state != .Pending && after.state != .Claimed && after.state != .Absent)
			_, again := start(after, 7, 1, good(100, 101))
			testing.expect(t, again != .None)
		}
	}
	missing, unproven := step(row, Event{op = .Reconcile})
	testing.expect_value(t, unproven, Reason.Indeterminate)
	testing.expect_value(t, missing, row)
}

@(private = "file")
sample :: proc() -> Grant {
	g := Grant{
		revision = 1, expires = 50, host_device = 1, host_inode = 2, board_device = 1, board_inode = 3,
		topics_device = 1, topics_inode = 4, work_device = 1, work_inode = 5, bot = 42, topic = "topic:alpha",
		operation = "noko.literal.v1", modes = {.Ordinary, .Resume}, placement = {.Default}, task = 2,
		generation = 1, attempt = 1, epoch = 1, board_path = "/b", topics_path = "/t", work_path = "/w",
		text = "one\ntwo \"q\"",
	}
	g.drone[6], g.drone[8] = 0x70, 0x80
	g.after[0] = g.drone
	g.after[0][15] = 1
	g.after_count = 1
	return g
}

@(test)
grant_records_round_trip_and_reject_damage :: proc(t: ^testing.T) {
	g := sample()
	envelope := [3]u8{1, 2, 3}
	g.envelope = envelope[:]
	file := make([]u8, MAX_GRANT, context.allocator)
	defer delete(file)
	n, ok := grant_encode(&g, file[:MAX_GRANT - SIGNATURE_BYTES])
	testing.expect(t, ok)
	whole := file[:n + SIGNATURE_BYTES]
	decoded, body, signature, good_file := grant_decode(whole)
	testing.expect(t, good_file)
	testing.expect_value(t, len(body), n)
	testing.expect_value(t, len(signature), SIGNATURE_BYTES)
	testing.expect_value(t, decoded.text, g.text)
	testing.expect_value(t, decoded.topic, g.topic)
	testing.expect_value(t, decoded.after[0], g.after[0])
	testing.expect_value(t, decoded.modes, g.modes)
	// One missing or one extra byte is refused.
	_, _, _, short := grant_decode(whole[:len(whole) - 1])
	testing.expect(t, !short)
	_, _, _, long := grant_decode(file[:len(whole) + 1])
	testing.expect(t, !long)
	// A self dependency, a repeated one and an empty instruction cannot be encoded.
	bad := g
	bad.after[0] = bad.drone
	_, self := grant_encode(&bad, file)
	testing.expect(t, !self)
	bad = g
	bad.after[1] = bad.after[0]
	bad.after_count = 2
	_, twice := grant_encode(&bad, file)
	testing.expect(t, !twice)
	bad = g
	bad.text = ""
	_, empty := grant_encode(&bad, file)
	testing.expect(t, !empty)
}

@(test)
identifiers_require_uuidv7_shape :: proc(t: ^testing.T) {
	text := "01890a5d-ac96-774b-bcce-b302099a8057"
	id, ok := id_parse(text)
	testing.expect(t, ok)
	out: [36]u8
	testing.expect_value(t, id_format(id, &out), text)
	for bad in ([]string{
		"01890a5d-ac96-474b-bcce-b302099a8057",
		"01890a5d-ac96-774b-3cce-b302099a8057",
		"01890A5D-ac96-774b-bcce-b302099a8057",
		"01890a5dac96-774b-bcce-b302099a8057x",
		"short",
	}) {
		_, accepted := id_parse(bad)
		testing.expect(t, !accepted, bad)
	}
}
