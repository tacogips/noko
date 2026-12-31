#+build darwin
package runhost

// Private hooks of RC3 monitored usage settlement and the typed read. The
// restored recovery engine is the only ledger. A receipt rides on the journal
// record that settles the worker, as one paired evidence entry.

import fr "../flowrun"
import rc "../recovery"
import rp "../runprogress"
import rs "../runstate"
import st "../runstore"
import "core:mem"

#assert(st.PAIR_DECISION_STOP_CONFIRMED == DECISION_STOP_CONFIRMED)
#assert(st.PAIR_DECISION_COMPLETE == DECISION_COMPLETE)

// The slot, owner generation, live token and envelope must all name the worker
// about to be joined. The join retires the token.
@(private)
mon_usage_bound :: proc(s: ^Session, slot_idx: int, job: ^fr.Job, env: Envelope) -> bool {
	live := &s.mon.live
	return s.slots[slot_idx].in_use && live.slot == slot_idx && live.job == job &&
		live.token == fr.job_token(job) && env.owner_token == s.token &&
		env.slot_generation == live.env.slot_generation && env.key == live.env.key
}

// Copy the report by value right after the join and before the slot is reused.
@(private)
mon_usage_capture :: proc(s: ^Session, job: ^fr.Job, env: Envelope, mapped: rp.Mapped, verified, bound: bool) {
	snap, copied := fr.job_usage_copy(job, env.key.ticket)
	report := Monitor_Report {
		snapshot = copied,
		required = !copied && verified && !fr.job_stop_requested(job),
		definite = mapped.effects == .None_Outstanding,
		usage = snap.usage,
	}
	cost, verdict := monitor_usage_decide(report)
	wrong := !bound || (copied && (!s.has_grant || snap.route != s.grant.route))
	s.mon.report = {
		armed = verdict == .Settle && !wrong,
		defect = wrong || verdict == .Missing_Report || verdict == .Bad_Cost,
		key = env.key,
		cost = cost,
	}
}

// A defect fails the settlement with a fixed code. Nothing is appended and no
// provider is ever retried for accounting.
@(private)
mon_usage_defect :: proc(s: ^Session) -> bool {
	if !s.mon.report.defect {
		return false
	}
	report_error(s.out, "internal_validate")
	return true
}

// Prepare the trailing Usage step on top of the armed primary decision. On
// success m.next is the final engine and the attachment names both images.
// False means the primary must not be published.
@(private)
mon_usage_pair :: proc(s: ^Session, sample: rs.Sample, decision: u32) -> bool {
	m := s.mon
	if !m.report.armed || (decision != DECISION_COMPLETE && decision != DECISION_STOP_CONFIRMED) {
		return true
	}
	i := mon_attempt(&m.next, m.report.key)
	if i < 0 || m.next.attempts[i].launches != 1 {
		return true // only an observed Start earns a receipt
	}
	if m.next.revision >= rc.MAX_REVISION {
		report_error(s.out, "limit")
		return false
	}
	req := rc.Request{id = m.next.revision + 1, op = .Usage, key = m.report.key, cost = m.report.cost}
	view := mon_view(s, {})
	result := rc.prepare(&m.next, &m.paired, m.next.revision, &view, sample, req)
	if result.status == .Idle {
		return true // an equal receipt is already settled
	}
	if result.status != .Applied || !result.committed || result.effect.kind != .None ||
	   m.paired.cause != m.next.cause || m.paired.next != m.next.next ||
	   m.paired.allowance_used != m.next.allowance_used {
		capacity := result.status == .Capacity || result.reason == .Usage_Overflow
		report_error(s.out, capacity ? "limit" : "internal_validate")
		return false
	}
	n, commit, exported := rc.export(&m.paired, m.usage_image[:])
	if !exported {
		report_error(s.out, "internal_validate")
		return false
	}
	m.attach.paired = true
	m.attach.usage = {
		key = m.report.key, request = request_commit(req), sample_ms = sample.now_ms,
		engine_head = m.paired.head, image_size = u32(n), image = commit,
	}
	m.next = m.paired
	return true
}

// Publish both images and the paired entry for the record about to be appended.
// The chain advances only after the append is acknowledged.
@(private)
progress_publish_pair :: proc(s: ^Session, p: st.Paired, image, final: []u8, record: rs.Record) -> st.Reason {
	m := s.mon
	if m == nil || !s.progress_on || len(image) == 0 || len(final) == 0 {
		return .Invalid
	}
	replace := record.event.op == .Replace_Reserve
	bytes: [st.PAIR_TIMED_BYTES]u8
	size, commit := st.evidence_pair_bytes(p, &bytes)
	if size == 0 {
		return .Invalid
	}
	if decoded, _, ok := st.evidence_pair_decode(bytes[:size]); !ok || decoded != p {
		return .Invalid
	}
	trial := m.chain
	cr: st.Chain_Reason
	if replace {
		if !s.header.monitored || record.expected != s.stamp.revision || record.revision != p.primary.revision {
			return .Invalid
		}
		if digest, ok := st.record_digest(s.stamp.digest, record); !ok || digest != p.primary.digest {
			return .Invalid
		}
		cr = st.chain_accept_pair_replace(&trial, p, commit, p.primary.digest, record, rc.SETTLE_RESERVE)
	} else {
		cr = st.chain_accept_pair(&trial, p, commit, p.primary.digest)
	}
	if cr != .None {
		return progress_chain_reason(cr)
	}
	if len(image) != int(p.primary.image_size) || sha256(image) != p.primary.image ||
	   len(final) != int(p.usage.image_size) || sha256(final) != p.usage.image {
		return .Corrupt
	}
	when RUNHOST_DRIVER {
		cut_point("cut_before_publish", cut.op, cut.attempt, cut.revision)
	}
	nbuf: [PROGRESS_NAME_BYTES]u8
	name := progress_image_name(&nbuf, p.primary.image)
	if r := progress_write_same(s.host_fd, name, image, m.scratch[:], s.device); r != .None {
		return r
	}
	name = progress_image_name(&nbuf, p.usage.image)
	if r := progress_write_same(s.host_fd, name, final, m.scratch[:], s.device); r != .None {
		return r
	}
	if p.primary.logged {
		if r := progress_write_events(s, p.primary, commit); r != .None {
			return r
		}
	}
	name = progress_evidence_name(&nbuf, p.primary.revision, p.primary.digest)
	if r := progress_write_same(s.host_fd, name, bytes[:size], m.scratch[:], s.device); r != .None {
		return r
	}
	when RUNHOST_DRIVER {
		cut_point("cut_after_publish", cut.op, cut.attempt, cut.revision)
	}
	m.pending = p.primary
	m.pending_usage = p.usage
	m.pending_paired = true
	m.pending_commit = commit
	m.pending_record = replace ? record : rs.Record{}
	m.pending_replace = replace
	m.has_pending = true
	return .None
}

// Reopen check of one selected pair. Restore both images, find the Usage request
// in the final image, apply it again to the primary and require the very same
// final bytes. Uses the session engines as scratch.
@(private)
progress_pair_replay :: proc(dir: i32, device: u64, mon: ^Progress_State, p: st.Paired) -> st.Reason {
	nbuf: [PROGRESS_NAME_BYTES]u8
	name := progress_image_name(&nbuf, p.primary.image)
	n, r := read_private_file(dir, name, mon.image[:], int(p.primary.image_size), device)
	if r != .None {
		return r == .Missing ? st.Reason.Incomplete : r
	}
	name = progress_image_name(&nbuf, p.usage.image)
	k, kr := read_private_file(dir, name, mon.usage_image[:], int(p.usage.image_size), device)
	if kr != .None {
		return kr == .Missing ? st.Reason.Incomplete : kr
	}
	identity := mon.manifest.identity
	if rc.restore(&mon.cur, &mon.next, mon.image[:n], {identity, p.primary.engine_head, p.primary.image}) != .Ok ||
	   rc.restore(&mon.paired, &mon.next, mon.usage_image[:k], {identity, p.usage.engine_head, p.usage.image}) != .Ok {
		return .Corrupt
	}
	if mon.cur.revision != p.primary.engine_after || mon.paired.revision != p.usage.engine_after ||
	   mon.paired.receipt_n == 0 {
		return .Corrupt
	}
	req := mon.paired.receipts[mon.paired.receipt_n - 1].intent
	if req.op != .Usage || req.key != p.usage.key || request_commit(req) != p.usage.request {
		return .Corrupt
	}
	view := rc.View{identity = identity, head_revision = p.usage.engine_head}
	result := rc.prepare(&mon.cur, &mon.next, mon.cur.revision, &view, {now_ms = p.usage.sample_ms}, req)
	if result.status != .Applied || !result.committed || result.effect.kind != .None {
		return .Corrupt
	}
	size, commit, exported := rc.export(&mon.next, mon.scratch[:])
	if !exported || u32(size) != p.usage.image_size || commit != p.usage.image {
		return .Corrupt
	}
	return .None
}

// Totals of one monitored run. Zero is a subset of reported. Complete needs at
// least one launch and a report for every launch.
Monitor_Usage :: struct {
	launched, pending, unreported, reported, zero: u32,
	units_nano: u64,
	complete: bool,
}

Monitor_Usage_Status :: enum u8 {Ok, Unsupported, Unavailable, Corrupt}

@(private)
monitor_usage_failure :: proc(code: string) -> Monitor_Usage_Status {
	switch code {
	case "missing_read", "missing_acquire", "out_of_memory", "usage":
		return .Unavailable
	}
	for prefix in ([]string{"busy", "io", "policy", "ownership_lost"}) {
		if len(code) >= len(prefix) && code[:len(prefix)] == prefix {
			return .Unavailable
		}
	}
	return .Corrupt
}

// Read-only value through the monitored open and verification path. It writes
// nothing and launches nothing. A legacy run is Unsupported, never empty.
monitor_usage :: proc(root: string, run_id: u64, a: mem.Allocator) -> (totals: Monitor_Usage, status: Monitor_Usage_Status) {
	return monitor_usage_released(root, run_id, a, {})
}

// monitor_usage with the releases of its session observed by probe.
@(private)
monitor_usage_released :: proc(
	root: string, run_id: u64, a: mem.Allocator, probe: st.Release_Probe,
) -> (totals: Monitor_Usage, status: Monitor_Usage_Status) {
	req := Request{op = .Status, verb = "status", root = root, run_id = run_id}
	if !validate_request(req) {
		return {}, .Unavailable
	}
	s, serr := new(Session, a)
	if serr != nil || s == nil {
		return {}, .Unavailable
	}
	out, oerr := new(Report, a)
	if oerr != nil || out == nil {
		free(s, a)
		return {}, .Unavailable
	}
	defer free(out, a)
	s.a = a
	s.platform.release_probe = probe
	s.req = req
	s.out = out
	s.root_fd = -1
	s.host_fd = -1
	s.lock_fd = -1
	s.result_ctx.host_fd = -1
	// The totals are copied while the session is live. A read that could not be
	// released reports none of them.
	totals, status = monitor_usage_totals(s, out)
	if !cleanup_session(s) && status == .Ok {return {}, .Unavailable}
	return
}

@(private)
monitor_usage_totals :: proc(s: ^Session, out: ^Report) -> (totals: Monitor_Usage, status: Monitor_Usage_Status) {
	a := s.a
	aerr, berr, ierr: mem.Allocator_Error
	s.ws_a, aerr = new(rs.Workspace, a)
	s.ws_b, berr = new(rs.Workspace, a)
	s.input_copy, ierr = make([]u8, fr.MAX_JOINED_BYTES, a)
	if aerr != nil || berr != nil || ierr != nil {
		return {}, .Unavailable
	}
	execute_reopen(s, out, existing_only = true)
	if out.kind == .Error {
		return {}, monitor_usage_failure(report_code(out))
	}
	if out.kind != .View_Report {
		return {}, .Corrupt
	}
	t: rc.Totals
	if s.watch_read {
		t = s.watch_totals
	} else if s.progress_on {
		t = rc.inspect(&s.mon.cur).totals
	} else {
		return {}, .Unsupported
	}
	if t.overflow {
		return {}, .Corrupt
	}
	return monitor_usage_project(t), .Ok
}

@(private)
monitor_usage_project :: proc(t: rc.Totals) -> Monitor_Usage {
	return {
		launched = t.launches, pending = t.pending_n, unreported = t.unreported_n,
		reported = t.reported_n, zero = t.zero_n, units_nano = t.units,
		complete = t.launches > 0 && t.reported_n == t.launches,
	}
}
