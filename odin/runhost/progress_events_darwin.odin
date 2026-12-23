#+build darwin
package runhost

// Backend event companion of one logged evidence entry
// (docs/migration/noko-stored-session-log-events.md). It holds only closed
// event classes, the owning key and the commitments that select it. No text,
// length, provider identifier or raw event is ever written. The file is
// immutable and is read only through the entry that commits to it.

import fr "../flowrun"
import rs "../runstate"
import st "../runstore"
import sr "../sessionreport"

EVENTS_MAGIC :: "NOKOLOG1"
EVENTS_VERSION :: 1
EVENTS_NAME_PREFIX :: "l-"

// Magic, version, reserved, revision, journal digest, evidence commitment,
// owning key, last callback sequence, count and the fixed class slots.
EVENTS_BODY :: 8 + 2 + 2 + 8 + 32 + 32 + 104 + 8 + 4 + sr.RECENT_EVENT_LIMIT
EVENTS_BYTES :: EVENTS_BODY + 32

@(private)
Events_Record :: struct {
	revision:          u64,
	journal, evidence: st.Digest,
	batch:             Event_Batch,
}

@(private)
events_encode :: proc(r: Events_Record) -> (out: [EVENTS_BYTES]u8) {
	journal, evidence := r.journal, r.evidence
	items := r.batch.recent.items
	copy(out[:8], EVENTS_MAGIC)
	put_le(out[8:10], EVENTS_VERSION)
	put_le(out[12:20], r.revision)
	copy(out[20:52], journal[:])
	copy(out[52:84], evidence[:])
	receipt_write_key(out[84:188], r.batch.key)
	put_le(out[188:196], r.batch.last)
	put_le(out[196:200], u64(r.batch.recent.n))
	for i in 0 ..< r.batch.recent.n {out[200 + i] = u8(items[i])}
	sum := sha256(out[:EVENTS_BODY])
	copy(out[EVENTS_BODY:], sum[:])
	return
}

// Exact bytes only. Unknown tags, nonzero slack and impossible counts fail.
@(private)
events_decode :: proc(bytes: []u8) -> (r: Events_Record, ok: bool) {
	if len(bytes) != EVENTS_BYTES || string(bytes[:8]) != EVENTS_MAGIC {return {}, false}
	sum := sha256(bytes[:EVENTS_BODY])
	for b, i in sum {
		if b != bytes[EVENTS_BODY + i] {return {}, false}
	}
	if receipt_get_le(bytes[8:10]) != EVENTS_VERSION || receipt_get_le(bytes[10:12]) != 0 {return {}, false}
	r.revision = receipt_get_le(bytes[12:20])
	copy(r.journal[:], bytes[20:52])
	copy(r.evidence[:], bytes[52:84])
	r.batch.key = receipt_read_key(bytes[84:188])
	r.batch.last = receipt_get_le(bytes[188:196])
	count := receipt_get_le(bytes[196:200])
	if count < 1 || count > sr.RECENT_EVENT_LIMIT || r.batch.last < count {return {}, false}
	for i in 0 ..< sr.RECENT_EVENT_LIMIT {
		tag := bytes[200 + i]
		if u64(i) >= count {
			if tag != 0 {return {}, false}
			continue
		}
		if tag < u8(sr.Event_Class.Output) || tag > u8(max(sr.Event_Class)) {return {}, false}
		sr.recent_push(&r.batch.recent, sr.Event_Class(tag))
	}
	return r, true
}

// The name is fixed by the full evidence commitment, the outer one for a pair.
@(private)
events_name :: proc(buf: ^[PROGRESS_NAME_BYTES]u8, commit: st.Digest) -> string {
	d := commit
	n := copy(buf[:], EVENTS_NAME_PREFIX)
	n += hex_lower(buf[n:], d[:])
	return string(buf[:n])
}

// Publish the frozen batch before the entry that requires it. An existing file
// is accepted only with identical bytes.
@(private)
progress_write_events :: proc(s: ^Session, e: st.Evidence, commit: st.Digest) -> st.Reason {
	m := s.mon
	if !m.events_frozen || m.events_digest != e.digest || m.events.recent.n == 0 {
		return .Invalid
	}
	bytes := events_encode({revision = e.revision, journal = e.digest, evidence = commit, batch = m.events})
	nbuf: [PROGRESS_NAME_BYTES]u8
	name := events_name(&nbuf, commit)
	return progress_write_same(s.host_fd, name, bytes[:], m.scratch[:], s.device)
}

@(private)
Events_Attempt :: struct {
	key:    rs.Key,
	last:   u64,
	recent: sr.Recent,
	closed: bool,
}

// Joins companions to the committed records of one confirmed read.
@(private)
Events_Join :: struct {
	ops:      [st.MONITOR_MAX_REVISION + 1]rs.Operation,
	keys:     [st.MONITOR_MAX_REVISION + 1]rs.Key,
	attempts: [REPORT_MAX_ATTEMPTS]Events_Attempt,
	n:        int,
	tip:      st.Digest, // chain tip of the walked entries
	commits:  st.Digest, // running commitment of the companions in order
}

@(private)
events_join_observe :: proc(j: ^Events_Join, revision: u64, record: ^rs.Record) {
	if revision > st.MONITOR_MAX_REVISION {return} // the progress observer reports overflow
	j.ops[revision] = record.event.op
	j.keys[revision] = record.event.key
}

@(private)
events_attempt :: proc(j: ^Events_Join, ticket: fr.Ticket, attempt: u64) -> ^Events_Attempt {
	for i in 0 ..< j.n {
		if j.attempts[i].key.ticket == ticket && j.attempts[i].key.attempt == attempt {return &j.attempts[i]}
	}
	return nil
}

// One accepted entry in revision order. A logged entry needs its companion, and
// the companion must name this entry and an attempt that is dispatched and not
// yet closed. The record that closes an attempt may still own its last batch.
@(private)
events_join_entry :: proc(dir: i32, device: u64, j: ^Events_Join, e: st.Evidence, commit, journal: st.Digest, revision: u64) -> st.Reason {
	op, key := j.ops[revision], j.keys[revision]
	if op == .Dispatch {
		if events_attempt(j, key.ticket, key.attempt) != nil {return .Corrupt}
		if j.n >= len(j.attempts) {return .Limit}
		j.attempts[j.n] = {key = key}
		j.n += 1
	}
	if e.logged {
		bytes: [EVENTS_BYTES]u8
		nbuf: [PROGRESS_NAME_BYTES]u8
		_, r := read_private_file(dir, events_name(&nbuf, commit), bytes[:], EVENTS_BYTES, device)
		if r == .Missing {return .Incomplete}
		if r != .None {return r}
		record, ok := events_decode(bytes[:])
		if !ok {return .Corrupt}
		owner := key if op == .Replace_Reserve else e.key
		if record.revision != revision || record.journal != journal || record.evidence != commit ||
		   owner == (rs.Key{}) || record.batch.key != owner {
			return .Identity_Mismatch
		}
		at := events_attempt(j, owner.ticket, owner.attempt)
		if op == .Reserve || op == .Dispatch || at == nil || at.key != owner || at.closed ||
		   !sr.batch_follows(at.last, record.batch.last, record.batch.recent.n) {
			return .Corrupt
		}
		at.last = record.batch.last
		sr.recent_fold(&at.recent, record.batch.recent)
		chain: [64]u8
		copy(chain[:32], j.commits[:])
		copy(chain[32:], bytes[EVENTS_BODY:])
		j.commits = sha256(chain[:])
	}
	if op == .Complete || op == .Replace_Reserve {
		if at := events_attempt(j, key.ticket, key.attempt); at != nil {at.closed = true}
	}
	return .None
}
