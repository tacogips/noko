package runstore

// Versioned monitored journal extension (R3-F1). A monitored run keeps the
// legacy v1 journal bytes untouched and adds a sealed manifest plus one
// immutable evidence entry per committed journal record. Each entry binds the
// recovery engine image of its owning record by length and commitment, and the
// chain is checked against the selected committed history only. This file is
// pure: it owns no IO and never imports recovery. The host supplies the policy
// digest, the image commitment and the canonical request commitment.

import fc "../flowcore"
import rs "../runstate"

MONITOR_MAGIC :: "NOKOMON1"
EVIDENCE_MAGIC :: "NOKOEVD1"
MONITOR_VERSION :: 1

MONITOR_MANIFEST_BODY :: 236
MONITOR_MANIFEST_BYTES :: MONITOR_MANIFEST_BODY + 32
EVIDENCE_BODY :: 300
EVIDENCE_BYTES :: EVIDENCE_BODY + 32

// The versioned time suffix of an observed entry. The body is the version one
// body followed by a presence tag and one Unix millisecond, inside the entry
// commitment. An entry without an observation keeps the version one bytes.
EVIDENCE_TIMED_VERSION :: 2
EVIDENCE_TIMED_BODY :: EVIDENCE_BODY + 12
EVIDENCE_TIMED_BYTES :: EVIDENCE_TIMED_BODY + 32
EVIDENCE_TIME_TAG :: 1
EVIDENCE_TIME_MAX :: u64(max(i64))

// Entries that own a backend event companion keep the plain and timed sizes
// under distinct versions. A legacy version never selects a companion.
EVIDENCE_LOGGED_VERSION :: 3
EVIDENCE_LOGGED_TIMED_VERSION :: 4

@(private)
evidence_version :: proc "contextless" (logged, timed: bool) -> u64 {
	if logged {return EVIDENCE_LOGGED_TIMED_VERSION if timed else EVIDENCE_LOGGED_VERSION}
	return EVIDENCE_TIMED_VERSION if timed else MONITOR_VERSION
}

// Bounds sealed by every monitored run. The image bound equals recovery.IMAGE_MAX
// and the host asserts that at compile time.
MONITOR_MAX_REVISION :: 512
MONITOR_MAX_REPLACEMENTS :: 32
MONITOR_IMAGE_MAX :: 1 << 18

// What the host seals beside the header. All commitments are opaque here.
Monitor_Policy :: struct {
	policy, grant: Digest,
	check_ms, stall_ms, grace_ms: u64,
	max_replacements, max_revision: u32,
}

Monitor_Manifest :: struct {
	identity: rs.Identity,
	header, policy, grant: Digest,
	start_ms, deadline_ms, check_ms, stall_ms, grace_ms: u64,
	max_replacements, max_attempts, max_revision, root_limit: u32,
}

// One entry per committed record after create. The engine image is bound by
// size and commitment. The request commitment covers the canonical request.
Evidence :: struct {
	revision: u64,
	digest, previous: Digest,
	key: rs.Key,
	engine_before, engine_after, engine_head: u64,
	image_size: u32,
	image, request: Digest,
	sample_ms: u64,
	decision, charge: u32,
	cancel: bool,
	// Local UTC receipt instant of the latest admitted backend event.
	observed: bool,
	observed_ms: u64,
	// The version of this entry requires its backend event companion.
	logged: bool,
}

// Decision code of an entry that owns a Replace_Reserve record. Only the joint
// replacement check below accepts it, and it accepts no other decision.
DECISION_REPLACE :: 16

// Replace_Shape: the record and entry do not describe one fresh successor.
// Replacements: the sealed replacement cap is spent. Reserve: no room would
// remain for settlement.
Chain_Reason :: enum u8 {
	None, Malformed, Gap, Replaced, Link, Engine, Charge, Bound, Key, Interrupted,
	Replace_Shape, Replacements, Reserve,
}

Chain :: struct {
	manifest: Monitor_Manifest,
	commit: Digest,
	revision, engine, engine_head, charged, attempt: u64,
	image: Digest,
	image_size: u32,
	count, replaced: u32,
	// Maximum observed time of the accepted entries.
	observed: bool,
	observed_ms: u64,
}

@(private)
Wire :: struct {
	buf: []u8,
	pos: int,
}

@(private)
wire_put :: proc "contextless" (w: ^Wire, width: int, v: u64) {
	put_le(w.buf[w.pos:w.pos + width], v)
	w.pos += width
}

@(private)
wire_get :: proc "contextless" (w: ^Wire, width: int) -> u64 {
	v := get_le(w.buf[w.pos:w.pos + width])
	w.pos += width
	return v
}

@(private)
wire_put_digest :: proc "contextless" (w: ^Wire, d: Digest) {
	src := d
	copy(w.buf[w.pos:w.pos + 32], src[:])
	w.pos += 32
}

@(private)
wire_get_digest :: proc "contextless" (w: ^Wire) -> (d: Digest) {
	copy(d[:], w.buf[w.pos:w.pos + 32])
	w.pos += 32
	return
}

// Header commitment: the seal digest stored in the encoded header.
header_commitment :: proc(h: rs.Header) -> (d: Digest, ok: bool) {
	enc, valid := encode_header(h)
	if !valid {return {}, false}
	copy(d[:], enc[112:144])
	return d, true
}

// Build the manifest for a validated header. Every bound must be nonzero and
// agree with the header.
monitor_manifest :: proc(h: rs.Header, p: Monitor_Policy) -> (m: Monitor_Manifest, ok: bool) {
	hc, valid := header_commitment(h)
	if !valid || p.max_replacements > MONITOR_MAX_REPLACEMENTS {return {}, false}
	m = {
		identity = h.identity, header = hc, policy = p.policy, grant = p.grant,
		start_ms = h.start_ms, deadline_ms = h.deadline_ms,
		check_ms = p.check_ms, stall_ms = p.stall_ms, grace_ms = p.grace_ms,
		max_replacements = p.max_replacements, max_attempts = p.max_replacements + 1,
		max_revision = p.max_revision, root_limit = h.limit,
	}
	if !monitor_valid(m, h) {return {}, false}
	return m, true
}

// A manifest is valid only against the header it was sealed with.
monitor_valid :: proc(m: Monitor_Manifest, h: rs.Header) -> bool {
	hc, ok := header_commitment(h)
	if !ok || m.identity != h.identity || m.header != hc {return false}
	if m.start_ms != h.start_ms || m.deadline_ms != h.deadline_ms || m.stall_ms != h.stall_ms ||
	   m.root_limit != h.limit {return false}
	if m.policy == (Digest{}) || m.grant == (Digest{}) {return false}
	if m.check_ms == 0 || m.stall_ms == 0 || m.grace_ms == 0 || m.check_ms > m.stall_ms ||
	   m.stall_ms >= m.deadline_ms || m.grace_ms > fc.MAX_DEADLINE_MS {return false}
	if m.max_replacements > MONITOR_MAX_REPLACEMENTS || m.max_attempts != m.max_replacements + 1 {return false}
	return m.max_revision >= 2 && m.max_revision <= MONITOR_MAX_REVISION
}

monitor_encode :: proc(m: Monitor_Manifest) -> (out: [MONITOR_MANIFEST_BYTES]u8) {
	w := Wire{buf = out[:]}
	copy(w.buf[:8], MONITOR_MAGIC)
	w.pos = 8
	wire_put(&w, 2, MONITOR_VERSION)
	wire_put(&w, 2, 0)
	write_identity(w.buf[w.pos:w.pos + 72], m.identity)
	w.pos += 72
	wire_put_digest(&w, m.header)
	wire_put_digest(&w, m.policy)
	wire_put_digest(&w, m.grant)
	wire_put(&w, 8, m.start_ms)
	wire_put(&w, 8, m.deadline_ms)
	wire_put(&w, 8, m.check_ms)
	wire_put(&w, 8, m.stall_ms)
	wire_put(&w, 8, m.grace_ms)
	wire_put(&w, 4, u64(m.max_replacements))
	wire_put(&w, 4, u64(m.max_attempts))
	wire_put(&w, 4, u64(m.max_revision))
	wire_put(&w, 4, u64(m.root_limit))
	sum := hash_bytes(out[:MONITOR_MANIFEST_BODY])
	copy(out[MONITOR_MANIFEST_BODY:], sum[:])
	return
}

// Exact bytes only. The returned commitment is the trailing digest. Semantic
// validity still needs monitor_valid against the committed header.
monitor_decode :: proc(bytes: []u8) -> (m: Monitor_Manifest, commit: Digest, ok: bool) {
	if len(bytes) != MONITOR_MANIFEST_BYTES || string(bytes[:8]) != MONITOR_MAGIC {return {}, {}, false}
	sum := hash_bytes(bytes[:MONITOR_MANIFEST_BODY])
	for b, i in sum {
		if b != bytes[MONITOR_MANIFEST_BODY + i] {return {}, {}, false}
	}
	w := Wire{buf = bytes, pos = 8}
	if wire_get(&w, 2) != MONITOR_VERSION || wire_get(&w, 2) != 0 {return {}, {}, false}
	m.identity = read_identity(bytes[w.pos:w.pos + 72])
	w.pos += 72
	m.header = wire_get_digest(&w)
	m.policy = wire_get_digest(&w)
	m.grant = wire_get_digest(&w)
	m.start_ms = wire_get(&w, 8)
	m.deadline_ms = wire_get(&w, 8)
	m.check_ms = wire_get(&w, 8)
	m.stall_ms = wire_get(&w, 8)
	m.grace_ms = wire_get(&w, 8)
	m.max_replacements = u32(wire_get(&w, 4))
	m.max_attempts = u32(wire_get(&w, 4))
	m.max_revision = u32(wire_get(&w, 4))
	m.root_limit = u32(wire_get(&w, 4))
	if w.pos != MONITOR_MANIFEST_BODY {return {}, {}, false}
	return m, sum, true
}

// Encode one version one entry. It carries no observation. The commitment is
// the trailing digest of its body.
evidence_encode :: proc(e: Evidence) -> (out: [EVIDENCE_BYTES]u8, commit: Digest) {
	w := Wire{buf = out[:]}
	evidence_put_body(&w, e, evidence_version(e.logged, false))
	commit = hash_bytes(out[:EVIDENCE_BODY])
	copy(out[EVIDENCE_BODY:], commit[:])
	return
}

// Encode the exact bytes of one entry: version one without an observation and
// version two with it. A time above the bound is refused with n zero.
evidence_bytes :: proc(e: Evidence, out: ^[EVIDENCE_TIMED_BYTES]u8) -> (n: int, commit: Digest) {
	out^ = {}
	if !e.observed {
		bytes, c := evidence_encode(e)
		copy(out[:], bytes[:])
		return EVIDENCE_BYTES, c
	}
	if e.observed_ms > EVIDENCE_TIME_MAX {return 0, {}}
	w := Wire{buf = out[:]}
	evidence_put_body(&w, e, evidence_version(e.logged, true))
	wire_put(&w, 4, EVIDENCE_TIME_TAG)
	wire_put(&w, 8, e.observed_ms)
	commit = hash_bytes(out[:EVIDENCE_TIMED_BODY])
	copy(out[EVIDENCE_TIMED_BODY:], commit[:])
	return EVIDENCE_TIMED_BYTES, commit
}

@(private)
evidence_put_body :: proc(w: ^Wire, e: Evidence, version: u64) {
	copy(w.buf[:8], EVIDENCE_MAGIC)
	w.pos = 8
	wire_put(w, 2, version)
	wire_put(w, 2, 0)
	wire_put(w, 8, e.revision)
	wire_put_digest(w, e.digest)
	wire_put_digest(w, e.previous)
	write_key(w.buf[w.pos:w.pos + 104], e.key)
	w.pos += 104
	wire_put(w, 8, e.engine_before)
	wire_put(w, 8, e.engine_after)
	wire_put(w, 8, e.engine_head)
	wire_put(w, 4, u64(e.image_size))
	wire_put_digest(w, e.image)
	wire_put_digest(w, e.request)
	wire_put(w, 8, e.sample_ms)
	wire_put(w, 4, u64(e.decision))
	wire_put(w, 4, u64(e.charge))
	wire_put(w, 4, e.cancel ? 1 : 0)
}

evidence_decode :: proc(bytes: []u8) -> (e: Evidence, commit: Digest, ok: bool) {
	timed := len(bytes) == EVIDENCE_TIMED_BYTES
	if (len(bytes) != EVIDENCE_BYTES && !timed) || string(bytes[:8]) != EVIDENCE_MAGIC {return {}, {}, false}
	body := EVIDENCE_TIMED_BODY if timed else EVIDENCE_BODY
	sum := hash_bytes(bytes[:body])
	for b, i in sum {
		if b != bytes[body + i] {return {}, {}, false}
	}
	w := Wire{buf = bytes, pos = 8}
	version := wire_get(&w, 2)
	e.logged = version == evidence_version(true, timed)
	if !e.logged && version != evidence_version(false, timed) {return {}, {}, false}
	if wire_get(&w, 2) != 0 {return {}, {}, false}
	e.revision = wire_get(&w, 8)
	e.digest = wire_get_digest(&w)
	e.previous = wire_get_digest(&w)
	e.key = read_key(bytes[w.pos:w.pos + 104])
	w.pos += 104
	e.engine_before = wire_get(&w, 8)
	e.engine_after = wire_get(&w, 8)
	e.engine_head = wire_get(&w, 8)
	e.image_size = u32(wire_get(&w, 4))
	e.image = wire_get_digest(&w)
	e.request = wire_get_digest(&w)
	e.sample_ms = wire_get(&w, 8)
	e.decision = u32(wire_get(&w, 4))
	e.charge = u32(wire_get(&w, 4))
	cancel := wire_get(&w, 4)
	if cancel > 1 || w.pos != EVIDENCE_BODY {return {}, {}, false}
	e.cancel = cancel == 1
	if timed {
		if wire_get(&w, 4) != EVIDENCE_TIME_TAG {return {}, {}, false}
		e.observed_ms = wire_get(&w, 8)
		if e.observed_ms > EVIDENCE_TIME_MAX {return {}, {}, false}
		e.observed = true
	}
	if e.revision < 2 || e.engine_after < e.engine_before || e.engine_head >= e.revision {return {}, {}, false}
	if e.engine_after == 0 {
		// Before the first reservation there is no engine and no image.
		if e.image_size != 0 || e.image != (Digest{}) || e.engine_head != 0 {return {}, {}, false}
	} else if e.image_size == 0 || e.image_size > MONITOR_IMAGE_MAX || e.image == (Digest{}) {
		return {}, {}, false
	}
	return e, sum, true
}

// Digest of the journal frame that `record` will have once appended after a
// head with digest `previous`. The host publishes evidence under this digest
// before the append, so an interrupted append leaves only an unselected entry.
record_digest :: proc(previous: Digest, record: rs.Record) -> (Digest, bool) {
	body := write_record_body(record)
	_, digest, ok := encode_frame_envelope(body[:], previous)
	return digest, ok
}

// Start a chain at the committed create record. Revision one has no entry.
chain_start :: proc(m: Monitor_Manifest, commit: Digest) -> Chain {
	return {manifest = m, commit = commit, revision = 1}
}

// Check the next entry against the chain and the journal digest of its
// revision. Nothing is changed. A stale or replaced publication fails here.
chain_check :: proc(c: Chain, e: Evidence, journal: Digest) -> Chain_Reason {
	// A replacement entry is admitted only together with its record.
	if e.decision == DECISION_REPLACE {return .Replace_Shape}
	return chain_check_base(c, e, journal)
}

@(private)
chain_check_base :: proc(c: Chain, e: Evidence, journal: Digest) -> Chain_Reason {
	m := c.manifest
	if c.revision == 0 || e.revision != c.revision + 1 {return .Gap}
	if e.revision > u64(m.max_revision) {return .Bound}
	if e.digest != journal {return .Replaced}
	if e.previous != c.commit {return .Link}
	if e.engine_after == 0 {
		if e.key != (rs.Key{}) {return .Key}
	} else if e.key.identity != m.identity || e.key.ticket.run_id != m.identity.run_id ||
	   e.key.attempt == 0 || e.key.attempt > u64(m.root_limit) + u64(m.max_replacements) {
		// Attempts are numbered across the run: one per ticket plus replacements.
		return .Key
	}
	if e.engine_before != c.engine || e.engine_after < e.engine_before || e.engine_after - e.engine_before > 1 {
		return .Engine
	}
	if e.engine_after == e.engine_before {
		// A host-only change carries the unchanged engine forward exactly.
		if e.engine_head != c.engine_head || e.image != c.image || e.image_size != c.image_size {return .Engine}
	} else if e.engine_head < c.engine_head || (e.engine_before == 0 && e.engine_after != 1) {
		return .Engine
	}
	if c.charged + u64(e.charge) > u64(m.root_limit) {return .Charge}
	return .None
}

chain_accept :: proc(c: ^Chain, e: Evidence, commit: Digest, journal: Digest) -> Chain_Reason {
	if r := chain_check(c^, e, journal); r != .None {return r}
	chain_apply(c, e, commit)
	return .None
}

// Joint check of a Replace_Reserve record and its entry. The record names the
// old key and issues the fresh one. The entry must carry the replacement
// decision, the fresh key, one root charge and exactly one engine step. The
// attempt must exceed every attempt seen, the replacement cap must have room
// and `reserve` revisions must stay free for settlement. Nothing is changed.
chain_check_replace :: proc(c: Chain, e: Evidence, journal: Digest, record: rs.Record, reserve: u32) -> Chain_Reason {
	if record.event.op != .Replace_Reserve || record.issued_count != 1 || e.decision != DECISION_REPLACE {
		return .Replace_Shape
	}
	old, fresh := record.event.key, record.issued[0]
	if e.key != fresh || fresh.identity != old.identity || fresh.ticket != old.ticket ||
	   fresh.attempt <= old.attempt || fresh.attempt <= c.attempt || e.charge != 1 ||
	   e.engine_after != e.engine_before + 1 || e.engine_before == 0 || record.revision != e.revision {
		return .Replace_Shape
	}
	if c.replaced >= c.manifest.max_replacements {return .Replacements}
	if !chain_admits(c, reserve) {return .Reserve}
	return chain_check_base(c, e, journal)
}

chain_accept_replace :: proc(c: ^Chain, e: Evidence, commit, journal: Digest, record: rs.Record, reserve: u32) -> Chain_Reason {
	if r := chain_check_replace(c^, e, journal, record, reserve); r != .None {return r}
	chain_apply(c, e, commit)
	c.replaced += 1
	return .None
}

@(private)
chain_apply :: proc(c: ^Chain, e: Evidence, commit: Digest) {
	c.attempt = max(c.attempt, e.key.attempt)
	c.commit = commit
	c.revision = e.revision
	c.engine = e.engine_after
	c.engine_head = e.engine_head
	c.charged += u64(e.charge)
	c.image = e.image
	c.image_size = e.image_size
	if e.observed {
		c.observed_ms = max(c.observed_ms, e.observed_ms) if c.observed else e.observed_ms
		c.observed = true
	}
	c.count += 1
}

// Room for another record while keeping `reserve` revisions for settlement.
// The reserve is the caller's; a zero reserve checks the hard sealed bound.
chain_admits :: proc(c: Chain, reserve: u32) -> bool {
	return c.revision + 1 + u64(reserve) <= u64(c.manifest.max_revision)
}

// The chain must end exactly at the selected head. A missing entry for the
// head is an interrupted publication and never a usable state.
chain_finish :: proc(c: Chain, head_revision: u64) -> Chain_Reason {
	if c.revision != head_revision {return .Interrupted}
	return .None
}
