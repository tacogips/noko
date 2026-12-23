package workboard

// Local task attempts on the committed board. The decisions live in
// odin/taskattempt. This file binds them to membership, revision and status.
// Every refusal leaves the state untouched.

import ta "../taskattempt"

Attempt_Op :: enum u8 {
	Take,
	Beat,
	Finish,
	Receipt,
}

Attempt_Command :: struct {
	op:               Attempt_Op,
	expected_version: u64,
	revision:         u64,
	topic:            Topic_ID,
	task:             Task_ID,
	device:           u64, // operator's expectation of the store directory
	inode:            u64,
	now_ms:           u64,
	binding:          ta.Binding,
	credential:       ta.Digest, // SHA-256 of the presented or newly issued token
	source:           ta.Source, // Take
	handover:         ta.Text, // Take, optional confirmation
	decision:         ta.Text, // Take
	evidence:         ta.Evidence, // Finish
	payload:          ta.Digest, // Finish and Receipt
}

Attempt_Result :: struct {
	board:   Reason, // graph, membership, identity and storage failures
	reason:  ta.Reason,
	changed: bool,
	version: u64,
	record:  ta.Record,
}

attempt_index :: proc(s: ^State, task: Task_ID) -> int {
	for &r, i in s.attempts {
		if r.source.task == u64(task) {return i}
	}
	return -1
}

attempt_running :: proc(s: ^State, task: Task_ID) -> bool {
	i := attempt_index(s, task)
	return i >= 0 && s.attempts[i].phase == .Authorized
}

attempt_apply :: proc(s: ^State, c: ^Attempt_Command) -> (r: Attempt_Result) {
	context.allocator = s.allocator
	r.version = s.version
	if ok, why := graph_ok(s); !ok {
		r.board = why != .None ? why : .Corrupt_Graph
		return
	}
	if s.handover.device == 0 || c.device != s.handover.device || c.inode != s.handover.inode {
		r.board = .Foreign_Store
		return
	}
	ti := find_task(s, c.task)
	if ti < 0 || s.tasks[ti].kind != .Task || s.tasks[ti].topic != c.topic {
		r.board = .Missing_Task
		return
	}
	if c.op == .Take {
		attempt_take(s, ti, c, &r)
		return
	}
	i := attempt_index(s, c.task)
	if i < 0 {
		r.reason = .Foreign_Binding
		return
	}
	rec := s.attempts[i]
	t := &s.tasks[ti]
	b := c.binding
	same := b.actor == rec.actor && b.host == rec.host && b.attempt == rec.attempt &&
		b.session == rec.session && b.generation == rec.generation
	// An exact retry is answered from the receipt before any fresh write check.
	// Unrelated version advances never matter. The original settle grant names
	// the revision before the commit and a receipt grant names the committed one.
	if c.op == .Receipt || (c.op == .Finish && rec.phase == .Settled) {
		rc := rec.receipt
		complete := rec.phase == .Settled && t.status == .Done && rc.disposition == ta.DISPOSITION_SUCCEEDED &&
			rc.old_fence < max(u64) && rc.successor == rc.old_fence + 1 && rec.fence == rc.successor &&
			rc.revision <= t.revision && rc.verifier != (ta.Digest{})
		expected := rc.revision
		if c.op == .Finish && expected > 0 {expected -= 1}
		// An unsettled record has no receipt revision and is refused as incomplete.
		if rec.phase != .Settled {expected = c.revision}
		r.reason = ta.retry_decide(ta.Retry_Facts{
			revision = expected, expected_revision = c.revision,
			complete = complete, bound = same && b.fence == rc.old_fence,
			credential = ta.digest_equal(rc.verifier, c.credential),
			payload = ta.digest_equal(rc.payload, c.payload),
			now = c.now_ms, expiry = rc.expiry_ms,
		})
		if r.reason == .None {r.record = rec}
		return
	}
	facts := ta.Live_Facts{
		version = s.version, expected_version = c.expected_version,
		revision = t.revision, expected_revision = c.revision,
		bound = same && b.fence == rec.fence, leased = rec.phase == .Authorized,
		credential = ta.digest_equal(rec.verifier, c.credential), running = t.status == .In_Progress,
		now = c.now_ms, expiry = rec.expiry_ms,
	}
	if c.op == .Beat {
		beat := ta.beat_decide(facts)
		r.reason = beat.reason
		if beat.reason != .None {return}
		if beat.changed {
			s.attempts[i].expiry_ms = beat.expiry
			s.version += 1
			r.version = s.version
			r.changed = true
		}
		r.record = s.attempts[i]
		return
	}
	evidence := c.evidence
	settle := ta.settle_decide(facts, ta.evidence_ok(&rec, &evidence), rec.fence)
	r.reason = settle.reason
	if settle.reason != .None {return}
	if why := dependency_gate(s, t.id); why != .None {
		r.board = why
		return
	}
	t.status = .Done
	touched: Result
	touch(s, ti, &touched)
	s.version += 1
	next := &s.attempts[i]
	next.receipt = ta.Receipt{
		verifier = rec.verifier, old_fence = rec.fence, expiry_ms = rec.expiry_ms,
		successor = settle.fence, revision = t.revision, disposition = ta.DISPOSITION_SUCCEEDED,
		payload = c.payload, settled_ms = c.now_ms,
	}
	next.phase = .Settled
	next.fence = settle.fence
	next.verifier = {}
	r.version = s.version
	r.changed = true
	r.record = next^
	return
}

@(private)
attempt_take :: proc(s: ^State, ti: int, c: ^Attempt_Command, r: ^Attempt_Result) {
	t := &s.tasks[ti]
	src := c.source
	topic := t.topic
	source_ok := ta.source_valid(&src) && !is_managed(s, t.id) &&
		ta.text_of(&src.topic) == topic_string(&topic) && src.task == u64(t.id) &&
		src.revision == t.revision && src.edit_version == t.edit_version &&
		src.content == ta.Digest(task_content(t)) &&
		src.device == s.handover.device && src.inode == s.handover.inode &&
		(c.handover.n == 0 || c.handover == src.handover)
	b := c.binding
	fresh := b.attempt.n > 0 && b.session.n > 0 && c.decision.n > 0 && b.actor.n > 0 && b.host.n > 0 &&
		b.attempt != b.session && b.attempt != c.decision && b.session != c.decision &&
		b.attempt != src.source_attempt && b.session != src.source_session
	consumed := attempt_index(s, t.id) >= 0
	for &other in s.attempts {
		if other.source.handover == src.handover || other.source.source_attempt == src.source_attempt ||
		   other.source.source_session == src.source_session || other.attempt == b.attempt || other.session == b.session {
			consumed = true
		}
	}
	claim := ta.claim_decide(ta.Claim_Facts{
		version = s.version, expected_version = c.expected_version,
		revision = t.revision, expected_revision = c.revision,
		waiting = t.status == .Waiting_User, source_ok = source_ok && fresh, consumed = consumed,
		generation = src.generation, fence = src.fence, now = c.now_ms,
	})
	r.reason = claim.reason
	if claim.reason != .None {return}
	if why := dependency_gate(s, t.id); why != .None {
		r.board = why
		return
	}
	if len(s.attempts) >= ta.MAX_ATTEMPTS {
		r.board = .Table_Full
		return
	}
	if err := reserve(&s.attempts, len(s.attempts) + 1); err != .None {
		r.board = .Out_Of_Memory
		return
	}
	rec := ta.Record{
		source = src, attempt = b.attempt, session = b.session, decision = c.decision,
		actor = b.actor, host = b.host, hops = claim.hops, generation = claim.generation,
		fence = claim.fence, phase = .Authorized, reserved_ms = c.now_ms, authorized_ms = c.now_ms,
		expiry_ms = claim.expiry, verifier = c.credential,
	}
	append(&s.attempts, rec)
	t.status = .In_Progress
	touched: Result
	touch(s, ti, &touched)
	s.version += 1
	r.version = s.version
	r.changed = true
	r.record = rec
}

// Load validation. A damaged or partial record fails the whole image.
attempts_validate :: proc(s: ^State) -> Reason {
	if len(s.attempts) > ta.MAX_ATTEMPTS {return .Corrupt}
	for i in 0 ..< len(s.attempts) {
		rec := s.attempts[i]
		ti := find_task(s, Task_ID(rec.source.task))
		if ti < 0 {return .Corrupt}
		t := &s.tasks[ti]
		topic := t.topic
		if t.kind != .Task || ta.text_of(&rec.source.topic) != topic_string(&topic) || is_managed(s, t.id) {return .Corrupt}
		if !ta.source_valid(&rec.source) || rec.hops != 1 || rec.source.fence >= max(u64) - 1 || rec.source.generation >= max(u64) {return .Corrupt}
		if rec.attempt.n == 0 || rec.session.n == 0 || rec.decision.n == 0 || rec.actor.n == 0 || rec.host.n == 0 {return .Corrupt}
		if rec.generation != rec.source.generation + 1 || rec.expiry_ms <= rec.authorized_ms {return .Corrupt}
		switch rec.phase {
		case .Authorized:
			if rec.fence != rec.source.fence + 1 || t.status != .In_Progress {return .Corrupt}
			if rec.verifier == (ta.Digest{}) || rec.receipt != (ta.Receipt{}) {return .Corrupt}
		case .Settled:
			rc := rec.receipt
			if t.status != .Done || rec.verifier != (ta.Digest{}) || rc.verifier == (ta.Digest{}) {return .Corrupt}
			if rc.old_fence != rec.source.fence + 1 || rc.successor != rc.old_fence + 1 || rec.fence != rc.successor {return .Corrupt}
			if rc.disposition != ta.DISPOSITION_SUCCEEDED || rc.revision > t.revision || rc.expiry_ms != rec.expiry_ms {return .Corrupt}
		}
		for j in 0 ..< i {
			o := s.attempts[j]
			if o.source.task == rec.source.task || o.attempt == rec.attempt || o.session == rec.session || o.source.handover == rec.source.handover {return .Corrupt}
		}
	}
	return .None
}
