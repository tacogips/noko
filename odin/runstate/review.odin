package runstate

import fc "../flowcore"
import rp "../reviewpersist"

// Pure durable review decisions. They reuse the flowcore review gate and one
// scheduler, and the reviewpersist convergence and claim kernels. Nothing here
// touches files, clocks or processes. A host commits each prepared record
// through the review journal and swaps only on a definite commit. A Workspace
// is never serialized and no stored decision flag is trusted. Replay computes
// every successor again and compares the whole record.

// Skip is one explicit operator decision at a clean verified Review boundary. It
// consumes a blocking visit and never approves, routes work or publishes.
Review_Op :: enum u8 {Claim, Reserve, Dispatch, Progress, Complete, Stop, Poll, Recover, Invalidate, Skip}

// A convergence stop is a failed run with a review reason. Tree_Changed is the
// stop for a snapshot that changed under a proof.
Review_Stop :: enum u8 {None, Cap, Repeat, Tree_Changed}

// Evidence identifiers are digests and references only. Raw prompts, grants
// and child logs never enter a record.
Review_Evidence :: struct {
	input, tree, proof, findings: [32]u8,
	findings_ref: Ref,
	// Typed runs only. The answering gate and the rejection destination.
	gate, destination: rp.Target,
}

Review_Event :: struct {
	op: Review_Op,
	key: Key,
	// claim and content bind the reply to a durable generation and revision.
	claim, content: u64,
	outcome: Outcome,
	reason: Stop_Reason,
	verdict: fc.Review_Verdict,
}

// The output reference is the stored bounded payload of a successful role.
Review_Command :: struct {
	using event: Review_Event,
	evidence: Review_Evidence,
	output: Ref,
}

Review_Header :: struct {
	base: Header,
	steps: [4]u32,
	contract: [32]u8,
	max_visits, max_equal: u32,
	device, inode: u64,
	// Invalid selects the legacy single gate contract.
	initial: rp.Target,
}

Review_Receipt :: struct {
	using receipt: Receipt,
	claim: u64,
}

Review_Proof :: struct {
	present: bool,
	gate: rp.Target,
	serial: u32,
	content: u64,
	proof, tree: [32]u8,
}

Review_Approval :: struct {
	present: bool,
	gate: rp.Target,
	verify_serial, serial: u32,
	proof, tree: [32]u8,
}

Review_Record :: struct {
	identity: Identity,
	expected, revision, now_ms: u64,
	event: Review_Event,
	evidence: Review_Evidence,
	issued: Key,
	has_issued: bool,
	closed: Receipt,
	has_closed: bool,
	closed_claim: u64,
	// The fields below are observables that replay recomputes and compares.
	claim, content: u64,
	pending: fc.Review_Role,
	visits, streak: u32,
	verified, approved: bool,
	stop: Review_Stop,
	terminal: Terminal,
	// The active gate after this record. Invalid in legacy journals.
	target: rp.Target,
}

Review_Decision :: struct {
	status: Status,
	record: Review_Record,
}

Review_Workspace :: struct {
	header: Review_Header,
	revision, last_ms, highest_attempt: u64,
	scheduler: fc.Sched,
	gate: fc.Review_Gate,
	conv: rp.Conv,
	active: [1]Active,
	active_n: int,
	active_claim: u64,
	receipts: [fc.MAX_BUDGET]Review_Receipt,
	verify: Review_Proof,
	approval: Review_Approval,
	tree: [32]u8,
	findings: Ref,
	input: [32]u8,
	stop: Review_Stop,
	terminal: Terminal,
	// Typed runs keep the active gate, two histories and one stored set per gate.
	// The conv value then holds only the run wide claim.
	target: rp.Target,
	paired: rp.Paired,
	sets: [rp.Target]Review_Set,
}

// The exact stored set of a gate and the ticket serial of its rejecting review.
Review_Set :: struct {
	ref: Ref,
	origin: u32,
}

#assert(size_of(Review_Workspace) <= 256*1024)
#assert(size_of(Review_Record) <= 2048)

// Small summary for host reports. It borrows nothing.
Review_View :: struct {
	pending: fc.Review_Role,
	content, claim: u64,
	visits, streak: u32,
	verified, approved, accepted: bool,
	stop: Review_Stop,
	used: u32,
	// The active gate and both histories of a typed run.
	target: rp.Target,
	design_visits, design_streak, implementation_visits, implementation_streak: u32,
}

// The history that a decision for one gate reads. Invalid is the legacy gate.
@(private)
review_history :: proc "contextless" (s: ^Review_Workspace, t: rp.Target) -> ^rp.Conv {
	if t == .Invalid {return &s.conv}
	return rp.paired_history(&s.paired, t)
}

review_header_valid :: proc "contextless" (h: Review_Header) -> bool {
	if !header_valid(h.base) || h.base.prompt_retry || h.contract == ([32]u8{}) || h.inode == 0 {return false}
	if h.max_visits != rp.MAX_VISITS || h.max_equal != rp.MAX_EQUAL || h.initial > .Implementation {return false}
	for step, i in h.steps {
		if step >= fc.MAX_STEPS {return false}
		for prior in 0..<i {
			if step == h.steps[prior] {return false}
		}
	}
	return true
}

// Admit the four distinct agent steps, seed Verify directly and start the
// durable claim at one. The plan must be the immutable admitted plan.
review_create :: proc(out: ^Review_Workspace, plan: ^fc.Plan, header: Review_Header) -> bool {
	if out == nil || plan == nil || !plan.admitted || !review_header_valid(header) {return false}
	for step in header.steps {
		if int(step) >= plan.n_steps || fc.plan_node_kind(plan, step) != .Agent {return false}
	}
	scheduler, ok := fc.sched_init(plan, header.base.identity.run_id, header.base.limit)
	if !ok {return false}
	gate: fc.Review_Gate
	if !fc.review_bind(&gate, header.steps) {return false}
	scheduler.ready = header.steps[int(gate.pending)]
	out^ = {
		header = header, revision = 1, last_ms = header.base.start_ms,
		scheduler = scheduler, gate = gate, conv = rp.conv_create(),
	}
	if header.initial != .Invalid {
		out.target = header.initial
		out.paired = rp.paired_create()
	}
	return true
}

@(private)
review_zero_digest :: proc "contextless" (d: [32]u8) -> bool {
	return d == ([32]u8{})
}

// The state must agree with itself before any decision. This is what makes a
// forged flag or a mismatched mirror fail closed.
review_valid :: proc(s: ^Review_Workspace) -> bool {
	if s == nil || s.revision == 0 || s.revision > MAX_REVISION || s.active_n < 0 || s.active_n > 1 {return false}
	g := &s.gate
	if !g.bound || g.steps != s.header.steps || !rp.conv_valid(s.conv) || g.live != (s.active_n == 1) {return false}
	if g.verified != s.verify.present || g.approved != s.approval.present {return false}
	if s.approval.present && !s.verify.present {return false}
	if s.header.initial == .Invalid {
		if s.target != .Invalid {return false}
	} else if !rp.target_valid(s.target) || !rp.paired_valid(s.paired) || s.conv.visits != 0 || s.conv.streak != 0 {
		return false
	}
	// A proof belongs to exactly the active gate.
	if s.verify.present && s.verify.gate != s.target {return false}
	if s.approval.present && s.approval.gate != s.target {return false}
	if s.verify.present {
		if s.verify.content != g.revision || s.verify.tree != s.tree || review_zero_digest(s.verify.proof) {return false}
	}
	if s.approval.present {
		if s.approval.verify_serial != s.verify.serial || s.approval.proof != s.verify.proof ||
		   s.approval.tree != s.verify.tree {return false}
	}
	if s.active_n == 1 && (s.active_claim == 0 || s.active_claim > s.conv.claim) {return false}
	return true
}

@(private)
review_scratch_reset :: proc(s: ^Review_Workspace) {
	s.revision = 0
}

@(private)
review_close :: proc(s: ^Review_Workspace, r: ^Review_Record, disposition: Disposition, output := Ref{}, failure := Cause.None) {
	key := s.active[0].key
	item := Receipt{key.ticket, key.attempt, r.revision, disposition, output, failure}
	s.receipts[key.ticket.serial-1] = {receipt = item, claim = s.active_claim}
	r.closed = item
	r.has_closed = true
	r.closed_claim = s.active_claim
	s.active = {}
	s.active_n = 0
	s.active_claim = 0
}

@(private)
review_freeze :: proc(s: ^Review_Workspace, r: ^Review_Record, cause: Cause, decisive := Key{}, sink := Ref{}) {
	fc.sched_stop(&s.scheduler, scheduler_cause(cause))
	end := Terminal{
		identity = s.header.base.identity, revision = r.revision, cause = cause,
		decisive = decisive, used = s.scheduler.used, highest_attempt = s.highest_attempt,
		sink = sink,
	}
	if s.active_n == 1 {
		if s.active[0].phase == .Dispatched {
			end.uncertain[0] = s.active[0].key
			end.uncertain_count = 1
			review_close(s, r, .Uncertain)
		} else {
			review_close(s, r, .Unlaunched)
		}
	}
	s.terminal = end
	r.terminal = end
}

@(private)
review_clear_proofs :: proc(s: ^Review_Workspace) {
	s.verify = {}
	s.approval = {}
}

@(private)
review_set_range :: proc "contextless" (ref: Ref, limit: u32) -> bool {
	return ref.size >= 1 && ref.size <= limit && ref.hash != ([32]u8{})
}

// Validate the role evidence before the gate sees the reply. A false answer
// means the host must retire the work as a failure, never approve it.
@(private)
review_evidence_ok :: proc(s: ^Review_Workspace, role: fc.Review_Role, verdict: fc.Review_Verdict, e: Review_Evidence) -> bool {
	if review_zero_digest(e.input) || e.gate != s.target {return false}
	redirect := s.target != .Invalid && role == .Review && verdict == .Rejected
	if redirect != (e.destination != .Invalid) || e.destination > .Implementation {return false}
	none := review_zero_digest(e.findings) && e.findings_ref == (Ref{})
	switch role {
	case .Verify:
		if verdict != .Passed || !none || review_zero_digest(e.tree) || review_zero_digest(e.proof) {return false}
		// A changed snapshot needs fresh verification through Invalidate.
		return review_zero_digest(s.tree) || e.tree == s.tree
	case .Review:
		if !s.verify.present || s.verify.gate != s.target || e.tree != s.verify.tree || e.proof != s.verify.proof {return false}
		if verdict == .Passed {return none}
		if verdict != .Rejected {return false}
		return !review_zero_digest(e.findings) && review_set_range(e.findings_ref, rp.MAX_SET_BYTES)
	case .Repair:
		// A typed repair needs the stored set of exactly the pending target.
		if s.target != .Invalid && s.sets[s.target].ref.size == 0 {return false}
		return verdict == .Repaired && none && !review_zero_digest(e.tree) && review_zero_digest(e.proof)
	case .Accept:
		if verdict != .Accepted || !none || !s.verify.present || !s.approval.present {return false}
		if s.verify.gate != s.target || s.approval.gate != s.target {return false}
		return e.tree == s.approval.tree && e.proof == s.approval.proof
	}
	return false
}

@(private)
review_settle :: proc(s: ^Review_Workspace, r: ^Review_Record, c: Review_Command) -> bool {
	key := c.key
	t := key.ticket
	role := s.gate.pending
	if c.outcome == .Lost {
		review_freeze(s, r, .Ambiguous, key)
		return true
	}
	if c.outcome != .Success {
		cause: Cause
		switch c.outcome {
		case .Failed: cause = .Failed
		case .Internal: cause = .Internal
		case .Out_Of_Memory: cause = .Out_Of_Memory
		case .Timeout: cause = .Timeout
		case .Cancelled: cause = .Cancelled
		case .Lost, .Success, .None: return false
		}
		joined := c.outcome == .Failed
		if !fc.review_fail(&s.gate, &s.scheduler, t, scheduler_cause(cause), joined) {return false}
		review_clear_proofs(s)
		review_close(s, r, .Failure, {}, cause)
		review_freeze(s, r, cause, key)
		return true
	}
	e := c.evidence
	if !review_set_range(c.output, fc.REVIEW_REPLY_BYTES) || !review_evidence_ok(s, role, c.verdict, e) {return false}
	next := rp.Next.Rejected_State
	switch role {
	case .Verify, .Repair, .Accept:
	case .Review:
		if c.verdict == .Passed {
			if !rp.conv_pass(review_history(s, s.target)) {return false}
		} else {
			// The legacy destination is Invalid and names the single history.
			next = rp.conv_reject(review_history(s, e.destination), e.findings)
			if next == .Rejected_State {return false}
		}
	}
	if !fc.review_settle(&s.gate, &s.scheduler, t, role, c.content, c.verdict) {return false}
	switch role {
	case .Verify:
		s.verify = {present = true, gate = s.target, serial = t.serial, content = s.gate.revision, proof = e.proof, tree = e.tree}
		s.tree = e.tree
	case .Review:
		if c.verdict == .Passed {
			s.approval = {present = true, gate = s.target, verify_serial = s.verify.serial, serial = t.serial, proof = e.proof, tree = e.tree}
			if s.target != .Invalid {s.sets[s.target] = {}}
		} else {
			review_clear_proofs(s)
			s.findings = e.findings_ref
			if s.target != .Invalid {
				s.target = e.destination
				s.sets[s.target] = {ref = e.findings_ref, origin = t.serial}
			}
		}
	case .Repair:
		s.tree = e.tree
	case .Accept:
	}
	s.input = e.input
	review_close(s, r, .Success, c.output)
	switch {
	case role == .Accept: review_freeze(s, r, .Succeeded, key, c.output)
	case next == .Stop_Cap:
		r.stop, s.stop = .Cap, .Cap
		review_freeze(s, r, .Failed, key)
	case next == .Stop_Repeat:
		r.stop, s.stop = .Repeat, .Repeat
		review_freeze(s, r, .Failed, key)
	}
	return true
}

// A clean verified Review boundary below both limits. Nothing is live, nothing
// is approved and the current Verify receipt backs the proof.
@(private)
review_skip_eligible :: proc "contextless" (s: ^Review_Workspace) -> bool {
	g := &s.gate
	sc := &s.scheduler
	if !g.bound || g.live || g.accepted || g.approved || !g.verified || g.pending != .Review {return false}
	if !sc.admitted || sc.phase != .Running || sc.has_wave || sc.live_n != 0 || s.active_n != 0 ||
	   !sc.has_ready || sc.ready != g.steps[int(fc.Review_Role.Review)] {return false}
	v := s.verify
	if !v.present || v.content != g.revision || v.tree != s.tree || v.serial == 0 || v.serial > sc.used ||
	   int(v.serial) > len(s.receipts) {return false}
	receipt := s.receipts[v.serial-1]
	if receipt.disposition != .Success || receipt.ticket.serial != v.serial ||
	   receipt.ticket.step != g.steps[int(fc.Review_Role.Verify)] {return false}
	if s.approval.present || s.stop != .None {return false}
	// The limits are those of the active gate. A legacy run has one history.
	history := review_history(s, s.target)
	return history != nil && !history.stopped && history.visits < rp.MAX_VISITS && history.streak < rp.MAX_EQUAL
}

// The Skip that spends the last visit stops the run for the cap.
@(private)
review_skip_cap :: proc(s: ^Review_Workspace, r: ^Review_Record) {
	r.stop, s.stop = .Cap, .Cap
	review_freeze(s, r, .Failed)
}

@(private)
review_check :: proc(s: ^Review_Workspace, c: Review_Command, replay: bool) -> (index: int, status: Status) {
	if u8(c.op) > u8(Review_Op.Skip) ||u8(c.outcome) > u8(Outcome.Lost) ||
	   u8(c.reason) > u8(Stop_Reason.Exhausted) || u8(c.verdict) > u8(fc.Review_Verdict.Accepted) {return 0, .Invalid}
	if (c.op == .Stop) != (c.reason != .None) || (c.op == .Complete) != (c.outcome != .None) ||
	   (c.reason == .Exhausted && (!replay || s.revision != MAX_REVISION-1)) {return 0, .Invalid}
	keyed := c.op == .Dispatch || c.op == .Progress || c.op == .Complete
	success := c.op == .Complete && c.outcome == .Success
	skip := c.op == .Skip
	if !keyed && (c.key != (Key{}) || (!skip && c.claim != 0)) {return 0, .Invalid}
	if c.op != .Complete && !skip && c.content != 0 {return 0, .Invalid}
	if !success && (c.verdict != .Invalid || c.output != (Ref{})) {return 0, .Invalid}
	if c.op == .Invalidate {
		e := c.evidence
		if review_zero_digest(e.tree) || e != (Review_Evidence{tree = e.tree}) {return 0, .Invalid}
	} else if skip {
		e := c.evidence
		if review_zero_digest(e.tree) || review_zero_digest(e.proof) ||
		   e != (Review_Evidence{tree = e.tree, proof = e.proof}) {return 0, .Invalid}
		// Another generation or content revision is stale and changes nothing.
		if c.claim != s.conv.claim || c.content != s.gate.revision {return 0, .Stale}
		if !review_skip_eligible(s) {return 0, .Invalid}
		if e.tree != s.verify.tree || e.proof != s.verify.proof {return 0, .Stale}
		return 0, .Prepared
	} else if !success && c.evidence != (Review_Evidence{}) {return 0, .Invalid}
	if !keyed {return 0, .Prepared}
	want := Active_Phase.Reserved if c.op == .Dispatch else Active_Phase.Dispatched
	i, ok := worker_slot(s.header.base, &s.scheduler, s.active[:s.active_n], c.key, want)
	// A reply from another generation or revision is stale and changes nothing.
	if !ok || c.claim != s.conv.claim || s.active_claim != s.conv.claim {return 0, .Stale}
	if c.op == .Complete && c.content != s.gate.revision {return 0, .Stale}
	if success && c.key.ticket.step != s.header.steps[int(s.gate.pending)] {return 0, .Invalid}
	return i, .Prepared
}

@(private)
review_seal :: proc(s: ^Review_Workspace, r: ^Review_Record) {
	r.claim, r.content, r.pending = s.conv.claim, s.gate.revision, s.gate.pending
	history := review_history(s, s.target)
	r.visits, r.streak = history.visits, history.streak
	r.target = s.target
	r.verified, r.approved = s.gate.verified, s.gate.approved
	r.stop = s.stop
}

// The caller keeps the workspace and scratch disjoint and the plan immutable.
// Only a definite matching durable commit permits swapping.
review_prepare :: proc(
	current: ^Review_Workspace, plan: ^fc.Plan, expected: Identity, revision: u64,
	sample: Sample, command: Review_Command, scratch: ^Review_Workspace,
) -> Review_Decision {
	return review_propose(current, plan, expected, revision, sample, command, scratch, false)
}

@(private)
review_propose :: proc(
	current: ^Review_Workspace, plan: ^fc.Plan, expected: Identity, revision: u64,
	sample: Sample, command: Review_Command, scratch: ^Review_Workspace, replay: bool,
) -> Review_Decision {
	if current == nil || scratch == nil || scratch == current || plan == nil || !plan.admitted ||
	   current.revision == 0 || current.revision > MAX_REVISION {return {}}
	h := current.header.base
	if h.identity != expected {return {status = .Rejected_Identity}}
	if revision != current.revision {return {status = .Rejected_Revision}}
	if current.terminal.cause != .None {return {status = .Frozen}}
	if revision >= MAX_REVISION || current.highest_attempt > 2*(revision-1) || !review_valid(current) {return {}}
	i, status := review_check(current, command, replay)
	if status != .Prepared {return {status = status}}
	tick := sample
	tick.cancel = tick.cancel || command.reason == .Cancel
	lost := command.reason == .Clock_Lost
	entries := current.active[:current.active_n]
	guard := decide_priority(h, current.last_ms, entries, tick, lost, command.op == .Recover)
	if guard.priority == .Proceed {
		if command.op == .Poll || (command.op == .Recover && len(entries) == 0) ||
		   (command.op == .Progress && tick.now_ms <= entries[i].last_progress_ms) {
			return {status = .Idle}
		}
	}
	r := Review_Record{identity = expected, expected = revision, revision = revision+1, now_ms = tick.now_ms, event = command.event, evidence = command.evidence}
	s := scratch
	s^ = current^
	switch guard.priority {
	case .Cancelled:
		r.evidence = {}
		r.event = {op = .Stop, reason = .Cancel}
		review_freeze(s, &r, .Cancelled)
	case .Timeout:
		r.evidence = {}
		r.event = {op = .Poll}
		if lost {
			r.now_ms = current.last_ms
			r.event = {op = .Stop, reason = .Clock_Lost}
		}
		review_freeze(s, &r, .Timeout)
	case .Stalled:
		r.evidence = {}
		r.event = {op = .Poll}
		review_freeze(s, &r, .Stalled, guard.decisive)
	case .Ambiguous: review_freeze(s, &r, .Ambiguous)
	case .Proceed:
		switch command.op {
		case .Claim:
			if _, ok := rp.claim_reopen(&s.conv, false); !ok {return {}}
		case .Reserve:
			t, issued := fc.review_issue(&s.gate, &s.scheduler, s.gate.pending)
			if !s.gate.verified {s.verify = {}}
			if !s.gate.approved {s.approval = {}}
			if issued {
				s.highest_attempt += 1
				key := Key{expected, t, s.highest_attempt}
				s.active[0] = {key = key, reservation_revision = r.revision}
				s.active_n = 1
				s.active_claim = s.conv.claim
				r.issued, r.has_issued = key, true
			} else if s.scheduler.cause == .Step_Limit {
				review_freeze(s, &r, .Step_Limit)
			} else {return {status = .Idle}}
		case .Recover:
			if revision < MAX_REVISION-1 {
				next, high, ok := replacement_wave(entries, revision, s.highest_attempt)
				if !ok {return {}}
				s.active[0], s.highest_attempt, s.active_claim = next[0], high, s.conv.claim
				r.issued, r.has_issued = next[0].key, true
			}
		case .Dispatch:
			s.active[i].phase = .Dispatched
			s.active[i].dispatch_revision = r.revision
			s.active[i].last_progress_ms = tick.now_ms
		case .Progress: s.active[i].last_progress_ms = tick.now_ms
		case .Complete:
			if !review_settle(s, &r, command) {return {}}
		case .Invalidate:
			if review_zero_digest(s.tree) || command.evidence.tree == s.tree {return {}}
			s.gate.verified, s.gate.approved = false, false
			review_clear_proofs(s)
			r.stop, s.stop = .Tree_Changed, .Tree_Changed
			review_freeze(s, &r, .Failed)
		case .Skip:
			// The kernel runs once on scratch. Below both limits Review stays due.
			// A repeat stop is impossible because Skip keeps the streak.
			// Only the active gate is debited. A typed run keeps the run wide
			// value for its claim alone, so those counters stay zero.
			if s.target == .Invalid {
				#partial switch rp.conv_skip(&s.conv) {
				case .Repair:
				case .Stop_Cap: review_skip_cap(s, &r)
				case: return {}
				}
			} else {
				#partial switch rp.conv_skip(review_history(s, s.target)) {
				case .Repair:
				case .Stop_Cap: review_skip_cap(s, &r)
				case: return {}
				}
			}
		case .Stop:
			switch command.reason {
			case .Internal: review_freeze(s, &r, .Internal)
			case .Out_Of_Memory: review_freeze(s, &r, .Out_Of_Memory)
			case .Exhausted: review_freeze(s, &r, .Exhausted)
			case .Watch_Budget: return {} // refused by review command validation
			case .None, .Cancel, .Clock_Lost: return {}
			}
		case .Poll: return {status = .Idle}
		}
	}
	if r.revision == MAX_REVISION && s.terminal.cause == .None {
		s^ = current^
		r = {identity = expected, expected = revision, revision = MAX_REVISION, now_ms = tick.now_ms,
		     event = {op = .Stop, reason = .Exhausted}}
		review_freeze(s, &r, .Exhausted)
	}
	review_seal(s, &r)
	s.revision = r.revision
	s.last_ms = max(current.last_ms, r.now_ms)
	return {status = .Prepared, record = r}
}

// Rebuild one successor without gaining launch authority. A mismatch revokes
// the scratch candidate and leaves current untouched.
review_apply_record :: proc(current: ^Review_Workspace, plan: ^fc.Plan, record: Review_Record, scratch: ^Review_Workspace) -> bool {
	output: Ref
	if record.has_closed && record.event.outcome == .Success {output = record.closed.output}
	c := Review_Command{event = record.event, evidence = record.evidence, output = output}
	d := review_propose(current, plan, record.identity, record.expected, {now_ms = record.now_ms}, c, scratch, true)
	if d.status == .Prepared && d.record == record {return true}
	if scratch != nil && scratch != current {review_scratch_reset(scratch)}
	return false
}

// The reader sees the workspace before the record is applied so it can check
// role bound payloads. It must return exactly one End.
Review_Read :: #type proc(ctx: rawptr, current: ^Review_Workspace) -> (record: Review_Record, status: Read_Status)

review_rebuild :: proc(
	a, b: ^Review_Workspace, plan: ^fc.Plan, header: Review_Header, expected: Identity,
	expected_revision: u64, read: Review_Read, ctx: rawptr,
) -> (head: ^Review_Workspace, ok: bool) {
	if a == nil || b == nil || a == b {return nil, false}
	defer if !ok {
		a.revision = 0
		b.revision = 0
	}
	if header.base.identity != expected || expected_revision < 1 || expected_revision > MAX_REVISION ||
	   read == nil || !review_create(a, plan, header) {return nil, false}
	current, scratch := a, b
	for current.revision < expected_revision {
		r, status := read(ctx, current)
		if status != .Next || !review_apply_record(current, plan, r, scratch) {return nil, false}
		current, scratch = scratch, current
	}
	_, end := read(ctx, current)
	if end != .End {return nil, false}
	scratch.revision = 0
	return current, true
}

// A receipt exists only for a closed ticket of this run.
review_receipt :: proc(s: ^Review_Workspace, ticket: fc.Ticket) -> (Review_Receipt, bool) {
	if s == nil || s.revision == 0 || ticket.serial == 0 || ticket.serial > s.scheduler.used || ticket.serial > len(s.receipts) {return {}, false}
	r := s.receipts[ticket.serial-1]
	if r.ticket != ticket || r.disposition == .Absent {return {}, false}
	return r, true
}

// Borrow only until workspace reuse. A view is never dispatch authority.
review_active_view :: proc(s: ^Review_Workspace) -> []Active {
	if s == nil || s.revision == 0 || s.active_n < 0 || s.active_n > 1 {return nil}
	return s.active[:s.active_n]
}

review_terminal_view :: proc(s: ^Review_Workspace) -> (Terminal, bool) {
	if s == nil || s.revision == 0 || s.terminal.cause == .None {return {}, false}
	return s.terminal, true
}

review_head_revision :: proc(s: ^Review_Workspace) -> u64 {
	if s == nil {return 0}
	return s.revision
}

review_view :: proc(s: ^Review_Workspace) -> (Review_View, bool) {
	if s == nil || s.revision == 0 {return {}, false}
	history := review_history(s, s.target)
	return {
		target = s.target,
		design_visits = s.paired.design.visits, design_streak = s.paired.design.streak,
		implementation_visits = s.paired.implementation.visits, implementation_streak = s.paired.implementation.streak,
		pending = s.gate.pending, content = s.gate.revision, claim = s.conv.claim,
		visits = history.visits, streak = history.streak, verified = s.gate.verified,
		approved = s.gate.approved, accepted = s.gate.accepted, stop = s.stop,
		used = s.scheduler.used,
	}, true
}

// The role of a live reservation, so a host can build a strict request frame.
// The returned claim and content revision must travel with the dispatch key.
review_reservation :: proc(s: ^Review_Workspace, key: Key) -> (role: fc.Review_Role, claim, content: u64, ok: bool) {
	if s == nil || s.revision == 0 || s.terminal.cause != .None || !review_valid(s) {return {}, 0, 0, false}
	_, live := worker_slot(s.header.base, &s.scheduler, s.active[:s.active_n], key, .Reserved)
	if !live || s.active_claim != s.conv.claim {return {}, 0, 0, false}
	return s.gate.pending, s.conv.claim, s.gate.revision, true
}
