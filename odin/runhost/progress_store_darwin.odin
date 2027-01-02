package runhost

// Durable storage for monitored runs (R3-F1). Immutable files live beside the
// binding in the host directory: the sealed manifest, one engine image per
// distinct commitment and one evidence entry per committed journal record.
// An entry is named by its revision and the journal digest of the record that
// owns it, and is synced after its image and before the journal append. Reopen
// selects entries only through the selected committed history, never by a
// directory listing, so an orphan or an older valid image is never the head.

import fr "../flowrun"
import rc "../recovery"
import rp "../runprogress"
import rs "../runstate"
import st "../runstore"
import sr "../sessionreport"
import "core:mem"

@(private)
Progress_Ctx :: struct {
	digests:  [st.MONITOR_MAX_REVISION + 1]st.Digest,
	head:     u64,
	overflow: bool,
	// Replace_Reserve records by revision, so reopen replays the joint check.
	replace_slot: [st.MONITOR_MAX_REVISION + 1]u8,
	replaces:     [st.MONITOR_MAX_REPLACEMENTS]rs.Record,
	replace_n:    u8,
}

@(private)
observe_progress :: proc(ctx: rawptr, revision: u64, digest: st.Digest, record: ^rs.Record) {
	c := cast(^Progress_Ctx)ctx
	if revision == 0 || revision > st.MONITOR_MAX_REVISION {
		c.overflow = true
		return
	}
	c.digests[revision] = digest
	c.head = max(c.head, revision)
	if record != nil && record.event.op == .Replace_Reserve {
		if int(c.replace_n) >= len(c.replaces) {
			c.overflow = true
			return
		}
		c.replaces[c.replace_n] = record^
		c.replace_n += 1
		c.replace_slot[revision] = c.replace_n
	}
}

@(private)
progress_chain_reason :: proc(r: st.Chain_Reason) -> st.Reason {
	#partial switch r {
	case .None: return .None
	case .Replaced, .Gap: return .Stale
	case .Interrupted: return .Incomplete
	case .Bound, .Replacements, .Reserve: return .Limit
	}
	return .Corrupt
}

@(private)
progress_alloc :: proc(s: ^Session) -> bool {
	if s.mon != nil {
		return true
	}
	state, err := new(Progress_State, s.a)
	if err != nil || state == nil {
		return false
	}
	s.mon = state
	return true
}

@(private)
progress_release :: proc(s: ^Session) {
	if s.mon != nil {
		mem.zero_explicit(s.mon, size_of(Progress_State))
		free(s.mon, s.a)
		s.mon = nil
	}
	s.progress_on = false
}

// Stage the sealed manifest before anything else of the run is created.
@(private)
progress_stage :: proc(s: ^Session, bytes: []u8) -> st.Reason {
	return write_immutable(s.host_fd, PROGRESS_MANIFEST_NAME, bytes, s.device)
}

// Arm a created run. The manifest is already staged, so only the in-memory
// anchor and policy are installed.
@(private)
progress_arm :: proc(s: ^Session, m: st.Monitor_Manifest, bytes: []u8, p: rc.Policy) -> bool {
	decoded, commit, ok := st.monitor_decode(bytes)
	if !ok || decoded != m || !progress_alloc(s) {
		return false
	}
	s.mon.manifest = m
	s.mon.commit = commit
	s.mon.policy = p
	s.mon.chain = st.chain_start(m, s.mon.commit)
	s.progress_on = true
	return true
}

// Check the sealed manifest on every open, including busy cancel. A legacy
// binding must have no manifest and a monitored binding must have exactly one
// that reproduces the binding field, the header and the resolved policy.
@(private)
progress_open :: proc(s: ^Session, binding: []u8, field: [32]u8) -> st.Reason {
	exists, uncertain := entry_exists(s.host_fd, PROGRESS_MANIFEST_NAME)
	if uncertain {
		return .Policy
	}
	if !binding_is_v4(binding) {
		if exists {
			return .Corrupt // mixed generations fail closed
		}
		return .None
	}
	if !exists {
		return .Missing
	}
	buf: [st.MONITOR_MANIFEST_BYTES]u8
	n, r := read_private_file(s.host_fd, PROGRESS_MANIFEST_NAME, buf[:], st.MONITOR_MANIFEST_BYTES, s.device)
	if r != .None {
		return r
	}
	m, commit, ok := st.monitor_decode(buf[:n])
	if !ok || !st.monitor_valid(m, s.header) || !progress_manifest_binds(m, field) {
		return .Corrupt
	}
	// The policy is rebuilt from sealed values and must reproduce its digest.
	p, status := rp.request_policy(m.stall_ms / 1000, u64(m.max_replacements), m.deadline_ms)
	if m.stall_ms % 1000 != 0 || status != .Ok || rc.policy_digest(p) != m.policy ||
	   p.check_ms != m.check_ms || p.grace_ms != m.grace_ms {
		return .Corrupt
	}
	if !progress_alloc(s) {
		return .Limit
	}
	s.mon.manifest = m
	s.mon.commit = commit
	s.mon.policy = p
	s.mon.chain = st.chain_start(m, commit)
	s.progress_on = true
	return .None
}

// An image file must exist with its exact private size.
@(private)
progress_image_present :: proc(dir: i32, image: st.Digest, size: u32, device: u64) -> bool {
	nbuf: [PROGRESS_NAME_BYTES]u8
	name := progress_image_name(&nbuf, image)
	cbuf, ok := name_buffer(name)
	if !ok {
		return false
	}
	cname := cname_of(&cbuf)
	ndev, _, nlinks, nsize, nuid, nmode, nmok, found := named_meta(dir, cname)
	return found && nmok && nsize == u64(size) && file_meta_ok(nmode, nlinks, nuid, ndev, device)
}

// Walk revisions two through head by the digests of the selected history and
// accept each entry into the chain. Missing entries are an interrupted
// publication. A digest that differs from the entry's is a replacement.
@(private)
progress_load_chain :: proc(dir: i32, device: u64, mon: ^Progress_State, digests: []st.Digest, head: u64, observed: ^Progress_Ctx = nil, events: ^Events_Join = nil) -> st.Reason {
	mon.chain = st.chain_start(mon.manifest, mon.commit)
	mon.key = {}
	if head < 1 || head > u64(mon.manifest.max_revision) || u64(len(digests)) <= head {
		return .Limit
	}
	nbuf: [PROGRESS_NAME_BYTES]u8
	// Entries are single (untimed or timed) or paired. Each length is exact.
	ebuf: [max(st.EVIDENCE_TIMED_BYTES, st.PAIR_TIMED_BYTES)]u8
	for rev := u64(2); rev <= head; rev += 1 {
		name := progress_evidence_name(&nbuf, rev, digests[rev])
		n, r := read_private_file(dir, name, ebuf[:], 0, device)
		if r == .Missing {
			return .Incomplete
		}
		if r != .None {
			return r
		}
		e: st.Evidence
		commit: st.Digest
		ok: bool
		pair: st.Paired
		paired := n == st.PAIR_BYTES || n == st.PAIR_TIMED_BYTES
		if paired {
			pair, commit, ok = st.evidence_pair_decode(ebuf[:n])
			e = pair.primary
		} else if n == st.EVIDENCE_BYTES || n == st.EVIDENCE_TIMED_BYTES {
			e, commit, ok = st.evidence_decode(ebuf[:n])
		} else {
			return .Bad_Result
		}
		if !ok {
			return .Corrupt
		}
		fresh := e.engine_after != 0 && e.image != mon.chain.image
		cr: st.Chain_Reason
		if observed != nil && observed.replace_slot[rev] != 0 {
			// A journal replacement must be owned by a replacement entry.
			record := observed.replaces[observed.replace_slot[rev] - 1]
			if paired {
				cr = st.chain_accept_pair_replace(&mon.chain, pair, commit, digests[rev], record, rc.SETTLE_RESERVE)
			} else {
				cr = st.chain_accept_replace(&mon.chain, e, commit, digests[rev], record, rc.SETTLE_RESERVE)
			}
		} else if paired {
			cr = st.chain_accept_pair(&mon.chain, pair, commit, digests[rev])
		} else {
			cr = st.chain_accept(&mon.chain, e, commit, digests[rev])
		}
		if cr != .None {
			return progress_chain_reason(cr)
		}
		if fresh && !progress_image_present(dir, e.image, e.image_size, device) {
			return .Incomplete
		}
		if paired {
			if rr := progress_pair_replay(dir, device, mon, pair); rr != .None {
				return rr
			}
		}
		if e.key != (rs.Key{}) {
			mon.key = e.key
		}
		// Only the logs report joins companions to the accepted entries.
		if events != nil {
			if er := events_join_entry(dir, device, events, e, commit, digests[rev], rev); er != .None {
				return er
			}
		}
	}
	if cr := st.chain_finish(mon.chain, head); cr != .None {
		return progress_chain_reason(cr)
	}
	return .None
}

// Restore the head engine from the image bound by the selected head entry.
@(private)
progress_restore_head :: proc(dir: i32, device: u64, header: rs.Header, mon: ^Progress_State) -> st.Reason {
	if mon.chain.engine == 0 {
		return .None
	}
	nbuf: [PROGRESS_NAME_BYTES]u8
	name := progress_image_name(&nbuf, mon.chain.image)
	n, r := read_private_file(dir, name, mon.image[:], int(mon.chain.image_size), device)
	if r == .Missing {
		return .Incomplete
	}
	if r != .None {
		return r
	}
	want := rc.Restore_Expect{
		identity = mon.manifest.identity, head_revision = mon.chain.engine_head, commitment = mon.chain.image,
	}
	if rc.restore(&mon.cur, &mon.next, mon.image[:n], want) != .Ok {
		return .Corrupt
	}
	e := &mon.cur
	// The engine image keeps the shared header fields only. The runstate mode
	// flag is sealed by the journal header and checked there.
	want_header := header
	want_header.monitored = false
	if e.header != want_header || e.revision != mon.chain.engine || e.digest != mon.manifest.policy ||
	   e.policy != mon.policy {
		mem.zero_explicit(&mon.cur, size_of(rc.Engine))
		return .Corrupt
	}
	return .None
}

// Verify the evidence against the committed history that this owner rebuilt.
// Every open of a monitored run calls this before any decision.
@(private)
progress_verify :: proc(s: ^Session) -> st.Reason {
	if !s.progress_on {
		return .None
	}
	ctx := new(Progress_Ctx, s.a)
	if ctx == nil {
		return .Limit
	}
	defer free(ctx, s.a)
	cheader, summary, cstatus := st.committed(s.root_fd, s.identity.run_id, nil, nil, observe_progress, ctx)
	if cstatus.reason != .None {
		return cstatus.reason
	}
	if cheader != s.header || summary.identity != s.identity ||
	   summary.revision != s.head.revision || summary.digest != s.stamp.digest {
		return .Corrupt
	}
	if ctx.overflow || ctx.head != summary.revision {
		return .Limit
	}
	if r := progress_load_chain(s.host_fd, s.device, s.mon, ctx.digests[:], summary.revision, ctx); r != .None {
		return r
	}
	return progress_restore_head(s.host_fd, s.device, s.header, s.mon)
}

// Write an immutable file, or accept an existing one only when its bytes are
// identical. A different file under the same name is a replacement.
@(private)
progress_write_same :: proc(dir: i32, name: string, data: []u8, scratch: []u8, device: u64) -> st.Reason {
	r := write_immutable(dir, name, data, device)
	if r != .Stale {
		return r
	}
	n, rr := read_private_file(dir, name, scratch, len(data), device)
	if rr != .None {
		return rr
	}
	if n != len(data) {
		return .Corrupt
	}
	for i in 0 ..< n {
		if scratch[i] != data[i] {
			return .Corrupt
		}
	}
	return .None
}

// Publish the image and then the entry for the record that is about to be
// appended. The chain is not advanced here. A failure leaves inert debris and
// authorizes nothing, and a later identical decision reuses the same files.
@(private)
progress_publish :: proc(s: ^Session, e: st.Evidence, image: []u8) -> st.Reason {
	m := s.mon
	if m == nil || !s.progress_on {
		return .Invalid
	}
	if cr := st.chain_check(m.chain, e, e.digest); cr != .None {
		return progress_chain_reason(cr)
	}
	m.pending_replace = false
	m.pending_record = {}
	when RUNHOST_DRIVER {
		cut_point("cut_before_publish", cut.op, cut.attempt, cut.revision)
	}
	r := progress_write_entry(s, e, image)
	when RUNHOST_DRIVER {
		cut_point("cut_after_publish", cut.op, cut.attempt, cut.revision)
	}
	return r
}

// Publish the image and entry that own a Replace_Reserve record. The joint
// check binds the record, its fresh key, the replacement decision, one root
// charge, the attempt, the cap and the settlement reserve. The image must be
// the engine export after the committed Stop_Confirmed and successor
// reservation. The live bridge supplies it from recovery.
@(private)
progress_publish_replace :: proc(s: ^Session, e: st.Evidence, image: []u8, record: rs.Record) -> st.Reason {
	m := s.mon
	if m == nil || !s.progress_on || !s.header.monitored {
		return .Invalid
	}
	if len(image) == 0 || record.expected != s.stamp.revision || record.revision != e.revision {
		return .Invalid
	}
	if digest, ok := st.record_digest(s.stamp.digest, record); !ok || digest != e.digest {
		return .Invalid
	}
	if cr := st.chain_check_replace(m.chain, e, e.digest, record, rc.SETTLE_RESERVE); cr != .None {
		return progress_chain_reason(cr)
	}
	when RUNHOST_DRIVER {
		cut_point("cut_before_publish", cut.op, cut.attempt, cut.revision)
	}
	if r := progress_write_entry(s, e, image); r != .None {
		return r
	}
	when RUNHOST_DRIVER {
		cut_point("cut_after_publish", cut.op, cut.attempt, cut.revision)
	}
	m.pending_record = record
	m.pending_replace = true
	return .None
}

@(private)
progress_write_entry :: proc(s: ^Session, e: st.Evidence, image: []u8) -> st.Reason {
	m := s.mon
	nbuf: [PROGRESS_NAME_BYTES]u8
	if len(image) != 0 {
		if len(image) != int(e.image_size) || sha256(image) != e.image {
			return .Corrupt
		}
		name := progress_image_name(&nbuf, e.image)
		if r := progress_write_same(s.host_fd, name, image, m.scratch[:], s.device); r != .None {
			return r
		}
	}
	bytes: [st.EVIDENCE_TIMED_BYTES]u8
	size, commit := st.evidence_bytes(e, &bytes)
	if size == 0 {
		return .Invalid
	}
	if e.logged {
		if r := progress_write_events(s, e, commit); r != .None {
			return r
		}
	}
	name := progress_evidence_name(&nbuf, e.revision, e.digest)
	if r := progress_write_same(s.host_fd, name, bytes[:size], m.scratch[:], s.device); r != .None {
		return r
	}
	m.pending = e
	m.pending_paired = false
	m.pending_commit = commit
	m.has_pending = true
	return .None
}

// The engine belongs to the one agent turn. A literal, pass or fail ticket never
// starts it, so an agent claim always meets the key the engine was built for.
// Storage fixtures without a compiled plan start it at the first reservation.
@(private)
progress_engine_ticket :: proc(s: ^Session, key: rs.Key) -> bool {
	if s.plan == nil {
		return true
	}
	return fr.plan_node_kind(s.plan, key.ticket.step) == .Agent
}

// Prepare the entry that owns `record`. A reservation before any engine
// exists initializes the engine for that reservation. Every other record
// carries the engine forward unchanged. Recovery decisions are attached to
// their owning record by the live bridge through progress_publish.
@(private)
progress_pre_append :: proc(s: ^Session, sample: rs.Sample, record: rs.Record) -> st.Reason {
	m := s.mon
	if m == nil || !s.progress_on || s.stamp.revision == 0 || record.revision != s.stamp.revision + 1 {
		return .Invalid
	}
	if !st.chain_admits(m.chain, 0) {
		return .Limit // the sealed revision bound is a hard stop
	}
	digest, ok := st.record_digest(s.stamp.digest, record)
	if !ok {
		return .Invalid
	}
	// An attached engine decision is consumed exactly once. It owns the entry
	// only when the record is the very one it was prepared for. A record that
	// differs (cancel, expiry or clock loss won) leaves the engine unchanged.
	attach := m.attach
	m.attach = {}
	if attach.active && record.event.op == attach.op && record.event.key == attach.key &&
	   m.chain.engine != 0 && m.cur.ready {
		e := st.Evidence{
			revision = record.revision, digest = digest, previous = m.chain.commit,
			key = attach.engine_key,
			engine_before = m.chain.engine, engine_after = m.chain.engine + 1,
			engine_head = attach.engine_head, image_size = attach.image_size, image = attach.image,
			request = attach.request, sample_ms = record.now_ms, decision = attach.decision,
			charge = attach.charge, cancel = sample.cancel,
		}
		// The replacement takes its issued key first, so the old attempt's
		// uncommitted time never moves to it.
		if record.event.op == .Replace_Reserve {
			if record.issued_count != 1 {
				return .Invalid
			}
			e.key = record.issued[0]
		}
		progress_freeze_events(m, record, &e)
		progress_stamp_time(m, &e)
		if attach.paired {
			u := attach.usage
			u.engine_after = e.engine_after + 1
			return progress_publish_pair(s, {e, u}, m.image[:attach.image_size], m.usage_image[:u.image_size], record)
		}
		if record.event.op == .Replace_Reserve {
			return progress_publish_replace(s, e, m.image[:attach.image_size], record)
		}
		return progress_publish(s, e, m.image[:attach.image_size])
	}
	if record.event.op == .Replace_Reserve {
		// A replacement carries recovery evidence. Only a publication that
		// already owns this exact record can authorize it, never a host-only entry.
		if m.has_pending && m.pending_replace && m.pending_record == record {
			return .None
		}
		return .Unsupported
	}
	e := st.Evidence{
		revision = record.revision, digest = digest, previous = m.chain.commit,
		engine_before = m.chain.engine, engine_after = m.chain.engine, engine_head = m.chain.engine_head,
		image_size = m.chain.image_size, image = m.chain.image,
		sample_ms = record.now_ms, cancel = sample.cancel,
	}
	image: []u8
	switch {
	case m.chain.engine == 0 && record.event.op == .Reserve && record.issued_count > 0 &&
	     progress_engine_ticket(s, record.issued[0]):
		first := record.issued[0]
		if rc.init(&m.next, s.header, m.policy, first, s.stamp.revision, record.now_ms) != .Ok {
			return .Invalid
		}
		n, commit, exported := rc.export(&m.next, m.image[:])
		if !exported {
			return .Invalid
		}
		e.key = first
		e.engine_after = 1
		e.engine_head = s.stamp.revision
		e.image = commit
		e.image_size = u32(n)
		image = m.image[:n]
	case m.chain.engine == 0:
		// Before the first reservation there is no engine and no key.
	case:
		e.key = m.key
		if record.issued_count > 0 {
			e.key = record.issued[0]
		} else if record.event.key != (rs.Key{}) {
			e.key = record.event.key
		}
	}
	progress_freeze_events(m, record, &e)
	progress_stamp_time(m, &e)
	return progress_publish(s, e, image)
}

// Freeze the pending classes of the dispatched attempt with the exact record
// that owns them. A replacement record names the old key while its entry names
// the fresh one. A retry of the same record reuses the frozen batch, so its
// bytes stay identical. Pending classes never move to another key.
@(private)
progress_freeze_events :: proc(m: ^Progress_State, record: rs.Record, e: ^st.Evidence) {
	if !(m.events_frozen && m.events_digest == e.digest) {
		m.events_frozen, m.events_digest, m.events = true, e.digest, {}
		live := &m.live
		owner := record.event.key if record.event.op == .Replace_Reserve else e.key
		if record.event.op != .Reserve && record.event.op != .Dispatch &&
		   sr.batch_owned(live.bound.dispatched, owner != (rs.Key{}) && owner == live.env.key, live.pending_events.n) {
			m.events = {key = owner, last = live.pending_seq, recent = live.pending_events}
		}
	}
	e.logged = m.events.recent.n > 0
}

// Give the entry the pending observation of its own attempt. A retry of the
// same record reuses the frozen value, so its bytes stay identical. A pending
// time never moves to another key.
@(private)
progress_stamp_time :: proc(m: ^Progress_State, e: ^st.Evidence) {
	if m.frozen && m.frozen_digest == e.digest {
		e.observed, e.observed_ms = m.frozen_time.present, m.frozen_time.ms
		return
	}
	at := m.live.pending_at
	if at.present && e.key != (rs.Key{}) && e.key == m.live.env.key {
		e.observed, e.observed_ms = true, at.ms
	}
	m.frozen, m.frozen_digest = true, e.digest
	m.frozen_time = {present = e.observed, ms = e.observed_ms}
}

// After an acknowledged append the published entry becomes the chain head.
@(private)
progress_post_append :: proc(s: ^Session) -> st.Reason {
	m := s.mon
	if m == nil || !s.progress_on || !m.has_pending {
		return .Invalid
	}
	e := m.pending
	if s.stamp.revision != e.revision || s.stamp.digest != e.digest {
		return .Corrupt // the committed record is not the one that owns the entry
	}
	cr: st.Chain_Reason
	if m.pending_paired {
		pair := st.Paired{e, m.pending_usage}
		if m.pending_replace {
			cr = st.chain_accept_pair_replace(&m.chain, pair, m.pending_commit, e.digest, m.pending_record, rc.SETTLE_RESERVE)
		} else {
			cr = st.chain_accept_pair(&m.chain, pair, m.pending_commit, e.digest)
		}
	} else if m.pending_replace {
		cr = st.chain_accept_replace(&m.chain, e, m.pending_commit, e.digest, m.pending_record, rc.SETTLE_RESERVE)
	} else {
		cr = st.chain_accept(&m.chain, e, m.pending_commit, e.digest)
	}
	if cr != .None {
		return progress_chain_reason(cr)
	}
	m.pending_replace = false
	m.pending_record = {}
	m.frozen = false
	// The frozen batch is consumed once. Later classes stay pending.
	if e.logged && m.events.key == m.live.env.key {
		newer := m.live.pending_seq - m.events.last
		sr.recent_keep(&m.live.pending_events, int(min(newer, u64(sr.RECENT_EVENT_LIMIT))))
	}
	m.events_frozen, m.events = false, {}
	// A later observation that this entry does not carry stays pending.
	if e.observed && e.key == m.live.env.key && m.live.pending_at.ms <= e.observed_ms {
		m.live.pending_at = {}
	}
	if e.engine_after != e.engine_before {
		m.cur = m.next
	}
	if e.key != (rs.Key{}) {
		m.key = e.key
	}
	m.has_pending = false
	m.pending_paired = false
	return .None
}
