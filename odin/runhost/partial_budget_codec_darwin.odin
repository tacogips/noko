#+build darwin
package runhost

// Fixed-size encoding of one RC5 receipt. A record holds the input event and
// the state it produced. Reopen replays the events through the pure transition
// and requires the same state bytes, so no stored state is trusted by itself.

import pb "../partialbudget"
import st "../runstore"

@(private)
PB_MAGIC :: u32(0x3142504e) // NPB1
@(private)
PB_HEADER_BYTES :: 80
@(private)
PB_EVENT_BYTES :: 97
@(private)
PB_STATE_BYTES :: 134
@(private)
PB_RECORD_BYTES :: PB_HEADER_BYTES + PB_EVENT_BYTES + PB_STATE_BYTES
@(private)
PB_HEAD_BYTES :: 44

@(private)
PB_Cursor :: struct {
	bytes: []u8,
	at:    int,
	bad:   bool,
}

@(private)
pb_put :: proc(c: ^PB_Cursor, value: u64, width: int) {
	if c.at + width > len(c.bytes) {
		c.bad = true
		return
	}
	put_le(c.bytes[c.at:c.at + width], value)
	c.at += width
}

@(private)
pb_get :: proc(c: ^PB_Cursor, width: int) -> (value: u64) {
	if c.at + width > len(c.bytes) {
		c.bad = true
		return 0
	}
	for i in 0 ..< width {
		value |= u64(c.bytes[c.at + i]) << uint(8 * i)
	}
	c.at += width
	return
}

@(private)
pb_copy :: proc(c: ^PB_Cursor, data: []u8) {
	if c.at + len(data) > len(c.bytes) {
		c.bad = true
		return
	}
	copy(c.bytes[c.at:], data)
	c.at += len(data)
}

@(private)
pb_take :: proc(c: ^PB_Cursor, out: []u8) {
	if c.at + len(out) > len(c.bytes) {
		c.bad = true
		return
	}
	copy(out, c.bytes[c.at:c.at + len(out)])
	c.at += len(out)
}

// A byte that must not exceed `last`.
@(private)
pb_tag :: proc(c: ^PB_Cursor, last: u64) -> u8 {
	v := pb_get(c, 1)
	if v > last {
		c.bad = true
		return 0
	}
	return u8(v)
}

@(private)
pb_event_put :: proc(c: ^PB_Cursor, e: pb.Event) {
	pb_put(c, u64(e.op), 1)
	pb_put(c, e.at.wall_ms, 8)
	pb_put(c, e.at.mono_ms, 8)
	pb_put(c, e.at.epoch, 8)
	pb_put(c, u64(e.at.ok), 1)
	pb_put(c, u64(e.cancelled), 1)
	pb_put(c, e.generation, 8)
	pb_put(c, u64(e.ordinal), 4)
	pb_put(c, u64(e.limit), 4)
	pb_put(c, e.budget_ms, 8)
	pb_put(c, e.parent_ms, 8)
	pb_put(c, e.max_budget_ms, 8)
	pb_put(c, e.backoff_ms, 8)
	pb_put(c, e.max_retry_after_ms, 8)
	pb_put(c, u64(e.kind), 1)
	pb_put(c, u64(e.applied), 1)
	pb_put(c, u64(e.retry), 1)
	pb_put(c, e.retry_after_ms, 8)
	pb_put(c, u64(e.cleanup_ok), 1)
	pb_put(c, u64(e.history_continuous), 1)
	pb_put(c, u64(e.cancel_continuous), 1)
}

@(private)
pb_event_get :: proc(c: ^PB_Cursor) -> (e: pb.Event) {
	e.op = pb.Op(pb_tag(c, u64(max(pb.Op))))
	e.at.wall_ms = pb_get(c, 8)
	e.at.mono_ms = pb_get(c, 8)
	e.at.epoch = pb_get(c, 8)
	e.at.ok = pb_tag(c, 1) != 0
	e.cancelled = pb_tag(c, 1) != 0
	e.generation = pb_get(c, 8)
	e.ordinal = u32(pb_get(c, 4))
	e.limit = u32(pb_get(c, 4))
	e.budget_ms = pb_get(c, 8)
	e.parent_ms = pb_get(c, 8)
	e.max_budget_ms = pb_get(c, 8)
	e.backoff_ms = pb_get(c, 8)
	e.max_retry_after_ms = pb_get(c, 8)
	e.kind = pb.Kind(pb_tag(c, u64(max(pb.Kind))))
	e.applied = u8(pb_get(c, 1))
	e.retry = pb.Retry_After(pb_tag(c, u64(max(pb.Retry_After))))
	e.retry_after_ms = pb_get(c, 8)
	e.cleanup_ok = pb_tag(c, 1) != 0
	e.history_continuous = pb_tag(c, 1) != 0
	e.cancel_continuous = pb_tag(c, 1) != 0
	return
}

@(private)
pb_state_put :: proc(c: ^PB_Cursor, s: pb.State) {
	pb_put(c, u64(s.phase), 1)
	pb_put(c, u64(s.effect), 1)
	pb_put(c, u64(s.stop), 1)
	pb_put(c, u64(s.limit), 4)
	pb_put(c, u64(s.spent), 4)
	pb_put(c, u64(s.ticket), 4)
	words := [12]u64{
		s.generation, s.epoch, s.budget_ms, s.start_wall_ms, s.start_mono_ms, s.expiry_wall_ms,
		s.last_wall_ms, s.last_mono_ms, s.debit_ms, s.backoff_ms, s.max_retry_after_ms, s.due_mono_ms,
	}
	for word in words {
		pb_put(c, word, 8)
	}
	pb_put(c, u64(s.seen), 1)
	pb_put(c, u64(s.seen_applied), 1)
	pb_put(c, u64(s.seen_retry), 1)
	pb_put(c, s.seen_retry_ms, 8)
	pb_put(c, s.seen_mono_ms, 8)
	pb_put(c, u64(s.conflicted), 1)
	pb_put(c, u64(s.applied), 1)
	pb_put(c, u64(s.joined), 1)
	pb_put(c, u64(s.accepted), 1)
}

@(private)
pb_record_encode :: proc(
	out: ^[PB_RECORD_BYTES]u8, revision: u64, previous, binding: st.Digest, e: pb.Event, s: pb.State,
) -> bool {
	previous, binding := previous, binding
	c := PB_Cursor{bytes = out[:]}
	pb_put(&c, u64(PB_MAGIC), 4)
	pb_put(&c, 1, 4)
	pb_put(&c, revision, 8)
	pb_copy(&c, previous[:])
	pb_copy(&c, binding[:])
	pb_event_put(&c, e)
	pb_state_put(&c, s)
	return !c.bad && c.at == PB_RECORD_BYTES
}
