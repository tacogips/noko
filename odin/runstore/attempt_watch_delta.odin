package runstore

import fc "../flowcore"
import rs "../runstate"

WATCH_DELTA_MAGIC :: "NOKOAWD1"
WATCH_CHANGE_BYTES :: 104 + 4 * 8 + 4 * 36 + 2 * 4
WATCH_DELTA_BYTES :: 8 + 2 * 8 + 3 * size_of(Digest) + 4 + fc.MAX_CONCURRENCY * WATCH_CHANGE_BYTES

// References select exact immutable files. Inputs contain typed replay
// scalars, and the optional accounting input owns the paired usage decision.
Watch_Change :: struct {
	key: rs.Key,
	epoch, sequence, engine_before, engine_after: u64,
	before, after, input, accounting: rs.Ref,
	decision, charge: u32,
}

Watch_Delta :: struct {
	revision, sample_ms: u64,
	previous, expected_head, record: Digest,
	count: u32,
	changes: [fc.MAX_CONCURRENCY]Watch_Change,
}

@(private)
watch_ref_valid :: proc(r: rs.Ref) -> bool {
	return r.size != 0 && r.size <= MONITOR_IMAGE_MAX && r.hash != {}
}

@(private)
watch_delta_matches :: proc(d: Watch_Delta, r: rs.Record, previous, head: Digest) -> bool {
	if d.revision < 2 || d.revision > rs.MAX_REVISION || d.revision != r.revision ||
	   r.expected != r.revision - 1 || d.sample_ms != r.now_ms ||
	   previous == {} || head == {} || d.previous != previous || d.expected_head != head ||
	   d.count > len(d.changes) {
		return false
	}
	body := write_record_body(r)
	if hash_bytes(body[:]) != d.record {return false}
	last: rs.Key
	for i in 0 ..< d.count {
		change := d.changes[i]
		k := change.key
		if k.identity != r.identity || k.ticket.run_id != r.identity.run_id ||
		   k.ticket.serial == 0 || k.attempt == 0 || change.epoch == 0 ||
		   k.ticket.serial < last.ticket.serial ||
		   (k.ticket.serial == last.ticket.serial && (k.ticket != last.ticket || k.attempt <= last.attempt)) ||
		   change.engine_after == 0 || change.engine_before > change.engine_after ||
		   change.charge > 1 || !watch_ref_valid(change.after) ||
		   (change.engine_before == 0 && change.before != {}) ||
		   (change.engine_before != 0 && !watch_ref_valid(change.before)) ||
		   (change.engine_before == change.engine_after && change.before != change.after) ||
		   (change.input != {} && !watch_ref_valid(change.input)) ||
		   (change.accounting != {} && (!watch_ref_valid(change.accounting) || change.input == {})) ||
		   (change.charge != 0 && change.input == {}) {
			return false
		}
		last = k
	}
	for i in int(d.count) ..< len(d.changes) {
		if d.changes[i] != {} {return false}
	}
	return true
}

@(private)
watch_put_change :: proc(w: ^Wire, c: Watch_Change) {
	write_key(w.buf[w.pos:][:104], c.key)
	w.pos += 104
	counters := [?]u64{c.epoch, c.sequence, c.engine_before, c.engine_after}
	for value in counters {wire_put(w, 8, value)}
	refs := [?]rs.Ref{c.before, c.after, c.input, c.accounting}
	for ref in refs {
		write_ref(w.buf[w.pos:][:36], ref)
		w.pos += 36
	}
	wire_put(w, 4, u64(c.decision))
	wire_put(w, 4, u64(c.charge))
}

@(private)
watch_get_change :: proc(w: ^Wire) -> (c: Watch_Change) {
	c.key = read_key(w.buf[w.pos:][:104])
	w.pos += 104
	c.epoch = wire_get(w, 8)
	c.sequence = wire_get(w, 8)
	c.engine_before = wire_get(w, 8)
	c.engine_after = wire_get(w, 8)
	c.before = read_ref(w.buf[w.pos:][:36])
	c.after = read_ref(w.buf[w.pos + 36:][:36])
	c.input = read_ref(w.buf[w.pos + 72:][:36])
	c.accounting = read_ref(w.buf[w.pos + 108:][:36])
	w.pos += 144
	c.decision = u32(wire_get(w, 4))
	c.charge = u32(wire_get(w, 4))
	return
}

// Bind the scheduler record before hashing this delta, with no dependency on
// the evidence extension of the frame that will select it.
encode_watch_delta :: proc(d: Watch_Delta, r: rs.Record) -> (bytes: [WATCH_DELTA_BYTES]u8, digest: Digest, ok: bool) {
	delta := d
	body := write_record_body(r)
	delta.record = hash_bytes(body[:])
	if !watch_delta_matches(delta, r, delta.previous, delta.expected_head) {return {}, {}, false}
	w := Wire{buf = bytes[:], pos = 8}
	copy(bytes[:8], WATCH_DELTA_MAGIC)
	wire_put(&w, 8, delta.revision)
	wire_put(&w, 8, delta.sample_ms)
	wire_put_digest(&w, delta.previous)
	wire_put_digest(&w, delta.expected_head)
	wire_put_digest(&w, delta.record)
	wire_put(&w, 4, u64(delta.count))
	for change in delta.changes {watch_put_change(&w, change)}
	if w.pos != len(bytes) {return {}, {}, false}
	return bytes, hash_bytes(bytes[:]), true
}

// The expected references come from the selected frame and the validated
// prefix, before looking up this row. A valid orphan can confer nothing.
decode_watch_delta :: proc(bytes: []u8, selected, previous, head: Digest, r: rs.Record) -> (Watch_Delta, bool) {
	if len(bytes) != WATCH_DELTA_BYTES || string(bytes[:8]) != WATCH_DELTA_MAGIC ||
	   selected == {} || hash_bytes(bytes) != selected {
		return {}, false
	}
	w := Wire{buf = bytes, pos = 8}
	delta: Watch_Delta
	delta.revision = wire_get(&w, 8)
	delta.sample_ms = wire_get(&w, 8)
	delta.previous = wire_get_digest(&w)
	delta.expected_head = wire_get_digest(&w)
	delta.record = wire_get_digest(&w)
	delta.count = u32(wire_get(&w, 4))
	for &change in delta.changes {change = watch_get_change(&w)}
	if !watch_delta_matches(delta, r, previous, head) {return {}, false}
	return delta, true
}
