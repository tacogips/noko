package runstore

// Paired monitored evidence (RC3). One journal record owns one entry. A paired
// entry embeds the unchanged primary evidence bytes and one trailing Usage step
// of the same engine. It never widens the generic chain. The primary is checked
// by the existing ordinary or joint replacement check on a chain copy and only
// then the copy moves one more engine step. This file is pure and knows nothing
// about recovery or agent usage.

import rs "../runstate"

PAIR_MAGIC :: "NOKOEVP1"
PAIR_VERSION :: 1
// A pair whose primary carries a callback time.
PAIR_TIMED_VERSION :: 2
PAIR_DOMAIN :: "noko-monitor-v1/runstore/usage-pair"
// Magic, version and reserved bytes, then the primary, then the Usage fields.
PAIR_HEADER_BYTES :: 8 + 2 + 2
PAIR_USAGE_BYTES :: 104 + 32 + 8 + 8 + 8 + 4 + 32
PAIR_BODY :: PAIR_HEADER_BYTES + EVIDENCE_BYTES + PAIR_USAGE_BYTES
PAIR_BYTES :: PAIR_BODY + 32
PAIR_TIMED_BODY :: PAIR_HEADER_BYTES + EVIDENCE_TIMED_BYTES + PAIR_USAGE_BYTES
PAIR_TIMED_BYTES :: PAIR_TIMED_BODY + 32

// Decision codes of the primary entries that may carry a Usage step. The host
// asserts that its own codes are equal to these.
PAIR_DECISION_STOP_CONFIRMED :: 5
PAIR_DECISION_COMPLETE :: 6

// The trailing Usage step. `key` is the launched attempt that reported.
Usage_Step :: struct {
	key: rs.Key,
	request: Digest,
	sample_ms, engine_head, engine_after: u64,
	image_size: u32,
	image: Digest,
}

Paired :: struct {
	primary: Evidence,
	usage: Usage_Step,
}

@(private)
pair_shape_ok :: proc(p: Paired) -> bool {
	e, u := p.primary, p.usage
	if e.decision != PAIR_DECISION_STOP_CONFIRMED && e.decision != PAIR_DECISION_COMPLETE &&
	   e.decision != DECISION_REPLACE {return false}
	if e.engine_before == 0 || e.engine_after != e.engine_before + 1 || e.engine_after == max(u64) {return false}
	if u.engine_after != e.engine_after + 1 || u.engine_head != e.engine_head || u.sample_ms > e.sample_ms {
		return false
	}
	if u.image_size == 0 || u.image_size > MONITOR_IMAGE_MAX || u.image == (Digest{}) || u.image == e.image ||
	   u.request == (Digest{}) {return false}
	if u.key.identity != e.key.identity || u.key.ticket.run_id != e.key.ticket.run_id || u.key.attempt == 0 {
		return false
	}
	if e.decision == DECISION_REPLACE {
		// The report belongs to the replaced attempt of the same ticket.
		return u.key.ticket == e.key.ticket && u.key.attempt < e.key.attempt
	}
	return u.key == e.key
}

@(private)
pair_commit :: proc(body: []u8) -> Digest {
	buf: [len(PAIR_DOMAIN) + PAIR_TIMED_BODY]u8
	n := copy(buf[:], PAIR_DOMAIN)
	copy(buf[n:], body)
	return hash_bytes(buf[:n + len(body)])
}

// Frame one pair around the exact primary bytes and append its commitment.
@(private)
pair_put :: proc(out: []u8, version: u64, primary: []u8, u: Usage_Step) -> (commit: Digest) {
	w := Wire{buf = out}
	copy(w.buf[:8], PAIR_MAGIC)
	w.pos = 8
	wire_put(&w, 2, version)
	wire_put(&w, 2, 0)
	copy(w.buf[w.pos:w.pos + len(primary)], primary)
	w.pos += len(primary)
	write_key(w.buf[w.pos:w.pos + 104], u.key)
	w.pos += 104
	wire_put_digest(&w, u.request)
	wire_put(&w, 8, u.sample_ms)
	wire_put(&w, 8, u.engine_head)
	wire_put(&w, 8, u.engine_after)
	wire_put(&w, 4, u64(u.image_size))
	wire_put_digest(&w, u.image)
	commit = pair_commit(out[:w.pos])
	copy(out[w.pos:], commit[:])
	return
}

// The version one pair. It carries no observation.
evidence_pair_encode :: proc(p: Paired) -> (out: [PAIR_BYTES]u8, commit: Digest) {
	primary, _ := evidence_encode(p.primary)
	commit = pair_put(out[:], PAIR_VERSION, primary[:], p.usage)
	return
}

// Encode the exact bytes of one pair: version one without an observation and
// version two with it. A time above the bound is refused with n zero.
evidence_pair_bytes :: proc(p: Paired, out: ^[PAIR_TIMED_BYTES]u8) -> (n: int, commit: Digest) {
	out^ = {}
	if !p.primary.observed {
		bytes, c := evidence_pair_encode(p)
		copy(out[:], bytes[:])
		return PAIR_BYTES, c
	}
	primary: [EVIDENCE_TIMED_BYTES]u8
	size, _ := evidence_bytes(p.primary, &primary)
	if size == 0 {return 0, {}}
	return PAIR_TIMED_BYTES, pair_put(out[:], PAIR_TIMED_VERSION, primary[:size], p.usage)
}

// Exact bytes only. Unknown tags, bad lengths, a version that does not match
// the length, trailing data and a malformed primary or pair are all rejected.
evidence_pair_decode :: proc(bytes: []u8) -> (p: Paired, commit: Digest, ok: bool) {
	timed := len(bytes) == PAIR_TIMED_BYTES
	if (len(bytes) != PAIR_BYTES && !timed) || string(bytes[:8]) != PAIR_MAGIC {return {}, {}, false}
	body := PAIR_TIMED_BODY if timed else PAIR_BODY
	sum := pair_commit(bytes[:body])
	for b, i in sum {
		if b != bytes[body + i] {return {}, {}, false}
	}
	w := Wire{buf = bytes, pos = 8}
	version := u64(PAIR_TIMED_VERSION if timed else PAIR_VERSION)
	if wire_get(&w, 2) != version || wire_get(&w, 2) != 0 {return {}, {}, false}
	primary_size := EVIDENCE_TIMED_BYTES if timed else EVIDENCE_BYTES
	primary, _, pok := evidence_decode(bytes[w.pos:w.pos + primary_size])
	if !pok || primary.observed != timed {return {}, {}, false}
	p.primary = primary
	w.pos += primary_size
	p.usage.key = read_key(bytes[w.pos:w.pos + 104])
	w.pos += 104
	p.usage.request = wire_get_digest(&w)
	p.usage.sample_ms = wire_get(&w, 8)
	p.usage.engine_head = wire_get(&w, 8)
	p.usage.engine_after = wire_get(&w, 8)
	p.usage.image_size = u32(wire_get(&w, 4))
	p.usage.image = wire_get_digest(&w)
	if w.pos != body || !pair_shape_ok(p) {return {}, {}, false}
	return p, sum, true
}

@(private)
chain_advance_usage :: proc(c: ^Chain, u: Usage_Step) {
	c.engine = u.engine_after
	c.engine_head = u.engine_head
	c.image = u.image
	c.image_size = u.image_size
}

// Accept a paired entry whose primary is a Complete or Stop_Confirmed step.
// Nothing changes unless the whole pair is accepted.
chain_accept_pair :: proc(c: ^Chain, p: Paired, commit, journal: Digest) -> Chain_Reason {
	if !pair_shape_ok(p) || p.primary.decision == DECISION_REPLACE {return .Malformed}
	next := c^
	if r := chain_accept(&next, p.primary, commit, journal); r != .None {return r}
	chain_advance_usage(&next, p.usage)
	c^ = next
	return .None
}

// Accept a paired entry whose primary owns a Replace_Reserve record. The joint
// check binds the record and the Usage key must be the record's old key.
chain_accept_pair_replace :: proc(
	c: ^Chain, p: Paired, commit, journal: Digest, record: rs.Record, reserve: u32,
) -> Chain_Reason {
	if !pair_shape_ok(p) || p.primary.decision != DECISION_REPLACE {return .Malformed}
	if p.usage.key != record.event.key {return .Key}
	next := c^
	if r := chain_accept_replace(&next, p.primary, commit, journal, record, reserve); r != .None {return r}
	chain_advance_usage(&next, p.usage)
	c^ = next
	return .None
}
