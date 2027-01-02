package runhost

// Durable review host. One coordinator joins the immutable plan, the four role
// steps, the verifier contract digest, the workspace identity, the live owner,
// the fresh grant, the durable claim and the checked role evidence on the
// review journal of runstore. It owns no second scheduler. The ephemeral
// flowplan review runner is never started here. Driver and evidence callbacks
// are borrowed from the caller and never import a CLI. A physical start needs
// a one-use Right minted from an acknowledged Dispatch commit. Reviewer text
// never supplies proof. Tree and proof digests come from the hooks, and the
// journal stores digests and references only.

import fr "../flowrun"
import rp "../reviewpersist"
import rs "../runstate"
import st "../runstore"
import "core:mem"

REVIEW_VERB :: "review-run"
REVIEW_HEADER_FILE :: "review"
REVIEW_FINDINGS_TAG :: "noko-findings-1 "
REVIEW_WAIT_MS :: 20

#assert(len(REVIEW_FINDINGS_TAG) + 2*rp.MAX_SET_BYTES <= fr.MAX_JOINED_BYTES)

// First line of every typed request and reply, and the typed repair input.
REVIEW_TARGET_TAG :: "noko-target-2 "
REVIEW_TARGET_FINDINGS_TAG :: "noko-findings-2 "

#assert(len(REVIEW_TARGET_TAG) + len(REVIEW_TARGET_FINDINGS_TAG) + 2*len("implementation") + 2 + 2*rp.MAX_SET_BYTES <= fr.MAX_JOINED_BYTES)

// One dispatch. The grant and input borrow the host until join.
Review_Job :: struct {
	grant: fr.Grant,
	id: fr.Review_Identity,
	input: string,
	deadline_ms: u64,
}

Review_Completion :: struct {
	id: fr.Review_Identity,
	status: fr.Status,
	verdict: fr.Review_Verdict,
	n: int,
	bytes: [fr.MAX_TEXT_BYTES]u8,
}

// Borrowed leased driver. Hooks may not call back into the host. A started
// job goes through exactly one join.
Review_Driver :: struct {
	ctx: rawptr,
	device, inode: u64,
	now_ms: proc(ctx: rawptr) -> u64,
	cancelled: proc(ctx: rawptr) -> bool,
	lease: proc(ctx: rawptr, grant: fr.Grant, device, inode: u64) -> bool,
	start: proc(ctx: rawptr, job: ^Review_Job) -> bool,
	poll: proc(ctx: rawptr, job: ^Review_Job) -> bool,
	stop: proc(ctx: rawptr, job: ^Review_Job),
	join: proc(ctx: rawptr, job: ^Review_Job) -> Review_Completion,
	wait: proc(ctx: rawptr, ms: u64),
}

// Trusted local evidence. The tree digest covers the scoped source tree and
// the pins. The proof digest attests the verifier command run on that tree.
// Findings parse a rejecting reply into bounded tuples.
Review_Hooks :: struct {
	ctx: rawptr,
	tree: proc(ctx: rawptr) -> (digest: [32]u8, ok: bool),
	proof: proc(ctx: rawptr, tree: [32]u8) -> (digest: [32]u8, ok: bool),
	findings: proc(ctx: rawptr, reply: []u8, dst: []rp.Finding) -> (n: int, ok: bool),
	// Typed runs only. It checks the echoed gate and the whole reply. Only a
	// rejection yields findings and one agreed repair destination.
	targeted: proc(ctx: rawptr, reply: []u8, gate: rp.Target, rejected: bool, dst: []rp.Finding) -> (n: int, destination: rp.Target, ok: bool),
}

// Drive is the zero value and the existing behavior. Pause stops before the
// first clean Review is reserved. Skip commits one operator skip and starts
// nothing.
Review_Action :: enum u8 {Drive, Pause, Skip}

// What a Pause or Skip committed. None for every Drive request.
Review_Action_Outcome :: enum u8 {None, Paused, Skipped, Cap, Stopped}

// Strings borrow the caller. A create names the plan file and both limits.
// A resume names neither and repeats roles, contract and a fresh grant.
Review_Request :: struct {
	root: string,
	run_id: u64,
	resume: bool,
	file: string,
	max_steps: u32,
	deadline_ms: u64,
	steps: [4]u32,
	contract: [32]u8,
	// Resume only. When nonzero it must equal the sealed definition digest. The
	// CLI always sets it from the plan file it admitted. A create must leave it
	// zero because the host seals its own snapshot.
	definition: [32]u8,
	grant: fr.Grant,
	// The initial gate of a typed run. Invalid selects the legacy contract. A
	// resume repeats the value of the create, whatever gate is active now.
	target: rp.Target,
	action: Review_Action,
	// Skip only. The journal chain digest the operator last saw.
	head: st.Digest,
}

// Committed facts only. It carries no prompt, grant or reply text.
Review_Result :: struct {
	identity: rs.Identity,
	revision: u64,
	digest: st.Digest,
	view: rs.Review_View,
	has_view: bool,
	terminal: rs.Terminal,
	has_terminal: bool,
	accepted: bool,
	outcome: Review_Action_Outcome,
}

@(private)
Review_Host :: struct {
	s: ^Session,
	a: mem.Allocator,
	req: Review_Request,
	hooks: Review_Hooks,
	driver: Review_Driver,
	header: rs.Review_Header,
	head, scratch, rv_a, rv_b: ^rs.Review_Workspace,
	prompt, set, cmp: []u8,
	findings: [rp.MAX_FINDINGS]rp.Finding,
	job: Review_Job,
	outcome: Review_Action_Outcome,
}

@(private)
review_zero :: proc "contextless" (d: [32]u8) -> bool {
	return d == ([32]u8{})
}

@(private)
review_request_valid :: proc(req: Review_Request, hooks: Review_Hooks, d: Review_Driver) -> bool {
	g := req.grant
	if !root_spelling_ok(req.root) || req.run_id == 0 || !fr.grant_valid(&g) || review_zero(req.contract) {return false}
	for step, i in req.steps {
		if step >= fr.MAX_STEPS {return false}
		for prior in 0 ..< i {
			if step == req.steps[prior] {return false}
		}
	}
	if req.action > .Skip || (req.action == .Skip) != !review_zero(req.head) ||
	   (req.action == .Skip && !req.resume) {return false}
	if req.resume {
		if len(req.file) != 0 || req.max_steps != 0 || req.deadline_ms != 0 {return false}
		// Both new resume actions bind the admitted plan bytes.
		if req.action != .Drive && review_zero(req.definition) {return false}
	} else if !review_zero(req.definition) {
		return false
	} else if len(req.file) == 0 || !no_nul(req.file) || req.max_steps == 0 || req.max_steps > fr.MAX_BUDGET ||
	   req.deadline_ms == 0 || req.deadline_ms > fr.MAX_DEADLINE_MS {return false}
	if hooks.tree == nil || hooks.proof == nil || hooks.findings == nil {return false}
	if req.target > .Implementation || (req.target != .Invalid && hooks.targeted == nil) {return false}
	return d.now_ms != nil && d.cancelled != nil && d.lease != nil && d.start != nil && d.poll != nil &&
		d.stop != nil && d.join != nil && d.wait != nil && d.device != 0 && d.inode != 0
}

// The plan is one literal entry and four agent steps. Route order is checked
// by the caller with the flowplan shape check before any effect.
@(private)
review_plan_ok :: proc(p: ^fr.Plan, steps: [4]u32) -> bool {
	if p == nil || !p.admitted || p.n_steps != 5 || p.agents != 4 || int(p.entry) >= p.n_steps {return false}
	if fr.plan_node_kind(p, p.entry) != .Literal {return false}
	for step in steps {
		if int(step) >= p.n_steps || step == p.entry || fr.plan_node_kind(p, step) != .Agent {return false}
	}
	return true
}

// ---- Durable payload blobs --------------------------------------------------
// Role payloads and finding sets are binary and bounded by the set limit. They
// live beside the ordinary results under the same private name and are read
// back by reference and hash on every replay.

@(private)
review_blob_fail :: proc(dst: []u8, reason: st.Reason) -> (int, st.Reason) {
	if len(dst) > 0 {mem.zero_explicit(raw_data(dst), len(dst))}
	return 0, reason
}

@(private)
review_reader :: proc(ctx: rawptr, key: rs.Key, ref: rs.Ref, dst: []u8) -> (int, st.Reason) {
	c := cast(^Result_Ctx)ctx
	if c == nil || c.host_fd < 0 {return review_blob_fail(dst, .Missing_Result)}
	if key.identity != c.identity || ref.size == 0 || ref.size > rp.MAX_TARGETED_SET_BYTES || int(ref.size) > len(dst) ||
	   review_zero(ref.hash) {return review_blob_fail(dst, .Bad_Result)}
	name_arr := result_name(key, ref)
	n, reason := read_private_file(c.host_fd, string(name_arr[:]), dst, int(ref.size), c.device)
	#partial switch reason {
	case .None:
	case .Missing: return review_blob_fail(dst, .Missing_Result)
	case .Policy: return review_blob_fail(dst, .Policy)
	case .IO: return review_blob_fail(dst, .IO)
	case: return review_blob_fail(dst, .Bad_Result)
	}
	if n != int(ref.size) || st.review_payload_ref(dst[:n]) != ref {return review_blob_fail(dst, .Bad_Result)}
	return n, .None
}

// Stage one blob before append. Identical bytes already staged under the same
// name are accepted. Any other content under the name fails closed.
@(private)
review_stage :: proc(ctx: ^Result_Ctx, key: rs.Key, data, cmp: []u8) -> (ref: rs.Ref, reason: st.Reason) {
	if ctx == nil || ctx.host_fd < 0 {return {}, .IO}
	if len(data) == 0 || len(data) > rp.MAX_TARGETED_SET_BYTES || len(cmp) < len(data) {return {}, .Bad_Result}
	ref = st.review_payload_ref(data)
	name_arr := result_name(key, ref)
	name := string(name_arr[:])
	reason = write_immutable(ctx.host_fd, name, data, ctx.device)
	if reason == .Stale {
		n, read := read_private_file(ctx.host_fd, name, cmp, len(data), ctx.device)
		same := read == .None && n == len(data)
		if same {
			for i in 0 ..< n {
				if cmp[i] != data[i] {same = false}
			}
		}
		mem.zero_explicit(raw_data(cmp), len(cmp))
		reason = .None if same else .Bad_Result
	}
	if reason != .None {return {}, reason}
	return ref, .None
}

// ---- Proposal and publication ----------------------------------------------

@(private)
review_terminal :: proc(h: ^Review_Host) -> bool {
	return h.head != nil && h.head.terminal.cause != .None
}

@(private)
review_unknown :: proc(h: ^Review_Host, prev: st.Stamp, result: st.Commit_Result) {
	out := h.s.out
	out.has_unknown = true
	out.unknown_id = h.s.identity.run_id
	out.unknown_has_prev = prev.revision != 0
	out.unknown_prev_rev = prev.revision
	out.unknown_prev_digest = prev.digest
	out.unknown_prop_rev = result.revision
	out.unknown_prop_digest = result.digest
	out.has_resolution = false
	report_error(out, "unknown_commit")
}

@(private)
review_sample :: proc(h: ^Review_Host) -> (sample: rs.Sample, lost: bool) {
	sample, lost = current_sample(h.s)
	if h.driver.cancelled(h.driver.ctx) {sample.cancel = true}
	return
}

// Swap head and scratch only on a definite commit, then publish the receipt.
@(private)
review_finish :: proc(h: ^Review_Host, prev: st.Stamp, result: st.Commit_Result, successor: st.Stamp, op: rs.Review_Op) -> Adv {
	s := h.s
	if result.status.reason == .None {
		h.head, h.scratch = h.scratch, h.head
		s.review = h.head
		s.stamp = successor
		if reason := publish_receipt(s); reason != .None {
			set_store_error(s.out, reason, .Acknowledge)
			return .Error
		}
		#partial switch op {
		case .Reserve: hit_barrier(s, .After_Reserve)
		case .Dispatch: hit_barrier(s, .After_Dispatch)
		case .Complete: hit_barrier(s, .After_Receipt_Commit)
		}
		return .Committed
	}
	if result.status.reason == .Unknown_Commit {
		review_unknown(h, prev, result)
		return .Unknown
	}
	set_store_error(s.out, result.status.reason, result.status.phase)
	return .Error
}

// Propose from the live head and publish it. Clock loss is folded into the
// explicit stop so every record the store validates is the recorded one.
@(private)
review_commit :: proc(h: ^Review_Host, sample: rs.Sample, command: rs.Review_Command) -> Adv {
	s := h.s
	d := rs.review_prepare(h.head, s.plan, s.identity, h.head.revision, sample, command, h.scratch)
	switch d.status {
	case .Idle: return .Idle
	case .Frozen: return .Frozen
	case .Stale, .Invalid: return .Stale
	case .Rejected_Identity:
		report_error(s.out, "identity_mismatch_validate")
		return .Error
	case .Rejected_Revision:
		report_error(s.out, "stale_validate")
		return .Error
	case .Prepared:
	}
	prev := s.stamp
	result, successor := st.review_append(&s.owner, s.token, s.stamp, h.head, s.plan, sample, command, review_reader, &s.result_ctx, h.scratch)
	return review_finish(h, prev, result, successor, d.record.event.op)
}

@(private)
review_advance :: proc(h: ^Review_Host, command_in: rs.Review_Command) -> Adv {
	sample, lost := review_sample(h)
	command := command_in
	if lost {
		sample = pin_clock_sample(sample, h.head.last_ms)
		if command.op != .Stop {command = rs.Review_Command{event = {op = .Stop, reason = .Clock_Lost}}}
	}
	return review_commit(h, sample, command)
}

// ---- Role input and evidence ------------------------------------------------

// Seed text for every role except Repair. Repair receives the stored finding
// set of the last rejecting review as bounded hex. Raw replies are never kept.
@(private)
review_input :: proc(h: ^Review_Host, role: fr.Review_Role) -> (n: int, ok: bool) {
	if h.head.target != .Invalid {return review_target_input(h, role)}
	buf := h.prompt
	mem.zero_explicit(raw_data(buf), len(buf))
	plan := h.s.plan
	if role != .Repair {
		seed := fr.plan_literal(plan, plan.entry)
		if len(seed) == 0 || len(seed) > len(buf) {return 0, false}
		return copy(buf, transmute([]u8)seed), true
	}
	head := h.head
	used := head.scheduler.used
	if used < 2 || head.findings.size == 0 || int(head.findings.size) > len(h.set) {return 0, false}
	prior := head.receipts[used-2]
	if prior.disposition != .Success || prior.ticket.serial != used-1 {return 0, false}
	key := rs.Key{identity = h.s.identity, ticket = prior.ticket, attempt = prior.attempt}
	got, reason := review_reader(&h.s.result_ctx, key, head.findings, h.set)
	if reason != .None || got != int(head.findings.size) {return 0, false}
	tag := REVIEW_FINDINGS_TAG
	n = copy(buf, transmute([]u8)tag)
	n += hex_lower(buf[n:], h.set[:got])
	mem.zero_explicit(raw_data(h.set), len(h.set))
	return n, true
}

@(private)
review_put :: proc(buf: []u8, n: ^int, text: string) -> bool {
	if len(text) > len(buf) - n^ {return false}
	n^ += copy(buf[n^:], text)
	return true
}

// Typed input. The gate line comes first. Repair then carries only the stored
// set of the pending target, read back from its originating receipt.
@(private)
review_target_input :: proc(h: ^Review_Host, role: fr.Review_Role) -> (n: int, ok: bool) {
	buf := h.prompt
	mem.zero_explicit(raw_data(buf), len(buf))
	head := h.head
	gate := rp.target_name(head.target)
	if !review_put(buf, &n, REVIEW_TARGET_TAG) || !review_put(buf, &n, gate) || !review_put(buf, &n, "\n") {return 0, false}
	if role != .Repair {
		seed := fr.plan_literal(h.s.plan, h.s.plan.entry)
		if len(seed) == 0 || !review_put(buf, &n, seed) {return 0, false}
		return n, true
	}
	stored := head.sets[head.target]
	if stored.origin == 0 || stored.origin > head.scheduler.used || stored.ref.size == 0 || int(stored.ref.size) > len(h.set) {return 0, false}
	prior := head.receipts[stored.origin-1]
	if prior.disposition != .Success || prior.ticket.serial != stored.origin {return 0, false}
	key := rs.Key{identity = h.s.identity, ticket = prior.ticket, attempt = prior.attempt}
	got, reason := review_reader(&h.s.result_ctx, key, stored.ref, h.set)
	if reason != .None || got != int(stored.ref.size) {return 0, false}
	defer mem.zero_explicit(raw_data(h.set), len(h.set))
	set, _, valid := rp.tagged_set_valid(h.set[:got], head.target)
	if !valid {return 0, false}
	if !review_put(buf, &n, REVIEW_TARGET_FINDINGS_TAG) || !review_put(buf, &n, gate) || !review_put(buf, &n, " ") {return 0, false}
	if 2*len(set) > len(buf) - n {return 0, false}
	n += hex_lower(buf[n:], set)
	return n, true
}

// Build the successful completion for one joined role. A false answer means
// the host retires the work as a failure and never approves it.
@(private)
review_success :: proc(h: ^Review_Host, key: rs.Key, role: fr.Review_Role, claim, content: u64, input: [32]u8, c: ^Review_Completion) -> (command: rs.Review_Command, ok: bool) {
	head := h.head
	hooks := h.hooks
	e := rs.Review_Evidence{input = input, gate = head.target}
	verdict := c.verdict
	if c.n < 0 || c.n > len(c.bytes) {return}
	// A typed reply is checked whole before any verifier run or staged byte.
	typed := head.target != .Invalid
	count: int
	destination: rp.Target
	if typed {
		parsed: bool
		count, destination, parsed = hooks.targeted(hooks.ctx, c.bytes[:c.n], head.target, verdict == .Rejected, h.findings[:])
		if !parsed {return}
	}
	switch role {
	case .Verify:
		if verdict != .Passed {return}
		tree, tree_ok := hooks.tree(hooks.ctx)
		if !tree_ok || review_zero(tree) {return}
		proof, proof_ok := hooks.proof(hooks.ctx, tree)
		if !proof_ok || review_zero(proof) {return}
		after, after_ok := hooks.tree(hooks.ctx)
		if !after_ok || after != tree {return}
		e.tree, e.proof = tree, proof
		if typed {e.proof = rp.target_proof_digest(head.target, proof)}
	case .Review:
		if (verdict != .Passed && verdict != .Rejected) || !head.verify.present {return}
		now, now_ok := hooks.tree(hooks.ctx)
		if !now_ok || now != head.verify.tree {return}
		e.tree, e.proof = head.verify.tree, head.verify.proof
		if verdict == .Rejected {
			if !typed {
				found: bool
				count, found = hooks.findings(hooks.ctx, c.bytes[:c.n], h.findings[:])
				if !found {return}
			}
			if count < 1 || count > len(h.findings) {return}
			set, digest, err := rp.canonical_set(h.findings[:count], h.a)
			if err != .None {return}
			defer {
				mem.zero_explicit(raw_data(set), len(set))
				delete(set, h.a)
			}
			if typed {
				blob := rp.tagged_set(destination, set, h.a)
				if blob == nil {return}
				defer {
					mem.zero_explicit(raw_data(blob), len(blob))
					delete(blob, h.a)
				}
				ref, reason := review_stage(&h.s.result_ctx, key, blob, h.cmp)
				if reason != .None {return}
				e.findings, e.findings_ref = rp.target_set_digest(destination, set), ref
				e.destination = destination
			} else {
				ref, reason := review_stage(&h.s.result_ctx, key, set, h.cmp)
				if reason != .None {return}
				e.findings, e.findings_ref = digest, ref
			}
		}
	case .Repair:
		if verdict != .Repaired {return}
		tree, tree_ok := hooks.tree(hooks.ctx)
		if !tree_ok || review_zero(tree) {return}
		e.tree = tree
	case .Accept:
		if verdict != .Accepted || !head.approval.present {return}
		now, now_ok := hooks.tree(hooks.ctx)
		if !now_ok || now != head.approval.tree {return}
		e.tree, e.proof = head.approval.tree, head.approval.proof
	}
	payload := st.encode_review_payload(role, verdict, key, claim, content, e)
	output, reason := review_stage(&h.s.result_ctx, key, payload[:], h.cmp)
	if reason != .None {return}
	hit_barrier(h.s, .After_Result_Sync)
	command = rs.Review_Command{
		event = {op = .Complete, key = key, claim = claim, content = content, outcome = .Success, verdict = verdict},
		evidence = e, output = output,
	}
	return command, true
}

@(private)
review_status_outcome :: proc "contextless" (status: fr.Status) -> rs.Outcome {
	switch status {
	case .Ok: return .Success
	case .Failed: return .Failed
	case .Cancelled: return .Cancelled
	case .Timed_Out: return .Timeout
	case .Out_Of_Memory: return .Out_Of_Memory
	case .Internal: return .Internal
	}
	return .Internal
}

// Commit one joined result. Cancellation, expiry and lease loss are sampled by
// the proposal itself, so they outrank a success that arrives too late.
@(private)
review_settle_job :: proc(h: ^Review_Host, key: rs.Key, role: fr.Review_Role, claim, content: u64, input: [32]u8, id: fr.Review_Identity, c: ^Review_Completion, leased: bool) -> bool {
	outcome := rs.Outcome.Failed
	if leased && c.id == id {outcome = review_status_outcome(c.status)}
	if outcome == .Success {
		command, built := review_success(h, key, role, claim, content, input, c)
		if built {
			adv := review_advance(h, command)
			return adv != .Error && adv != .Unknown
		}
		outcome = .Failed
	}
	event := rs.Review_Event{op = .Complete, key = key, claim = claim, content = content, outcome = outcome}
	adv := review_advance(h, rs.Review_Command{event = event})
	return adv != .Error && adv != .Unknown
}

@(private)
review_wipe_job :: proc(h: ^Review_Host) {
	h.job = {}
	mem.zero_explicit(raw_data(h.prompt), len(h.prompt))
}

// ---- Dispatch ---------------------------------------------------------------

// Commit Dispatch for one Reserved key and, only by consuming the minted
// Right, carry out that one effect. Returns false when execution must stop.
@(private)
review_dispatch :: proc(h: ^Review_Host, key: rs.Key) -> bool {
	s := h.s
	out := s.out
	role, claim, content, live := rs.review_reservation(h.head, key)
	if !live {
		report_error(out, "internal")
		return false
	}
	n, input_ok := review_input(h, role)
	if !input_ok {
		report_error(out, "internal_validate")
		return false
	}
	input := sha256(h.prompt[:n])
	adv := review_advance(h, rs.Review_Command{event = {op = .Dispatch, key = key, claim = claim}})
	if adv == .Error || adv == .Unknown {return false}
	if review_terminal(h) {return true}
	if adv != .Committed {
		report_error(out, "internal")
		return false
	}
	entry: rs.Active
	found := false
	for e in rs.review_active_view(h.head) {
		if e.key == key && e.phase == .Dispatched {
			entry, found = e, true
			break
		}
	}
	if !found {
		report_error(out, "internal")
		return false
	}
	gen, gen_ok := next_generation(s)
	if !gen_ok {
		report_error(out, "limit")
		return false
	}
	right := Right{key = key, owner_token = s.token, slot_generation = gen, dispatch_revision = entry.dispatch_revision, present = true}
	// Pre-start ownership, then one fresh sample immediately before consuming.
	found_head, ist := st.review_inspect(&s.owner, s.token, s.identity.run_id)
	summary := st.Summary{identity = found_head.identity, revision = found_head.revision, digest = found_head.digest, terminal = found_head.terminal}
	owner_ok := ist.reason == .None && st.compare_head(s.stamp, summary) == .None && summary.revision == h.head.revision
	binding_ok := receipt_recheck_binding(s)
	sample, lost := review_sample(h)
	base := h.head.header.base
	_, rem_ok := fr.remaining_ms(base.start_ms, sample.now_ms, base.deadline_ms)
	rem_ok = rem_ok && sample.now_ms >= h.head.last_ms
	grant := h.req.grant
	leased := h.driver.lease(h.driver.ctx, grant, h.driver.device, h.driver.inode)
	has_auth := fr.grant_valid(&grant) && leased
	obs := Start_Observation{
		live_key = key, has_live = true, dispatch_revision = entry.dispatch_revision,
		owner_ok = owner_ok && binding_ok, has_authority = has_auth, cancelled = sample.cancel,
		clock_ok = !lost, remaining_ok = rem_ok, terminal = review_terminal(h),
	}
	if !consume_start(&right, obs) {
		if !owner_ok || !binding_ok {
			set_store_error(out, .Ownership_Lost, .Validate)
			return false
		}
		// Withheld. Commit the stop from the exact refusing sample. A dispatched
		// ticket never relaunches, and recovery freezes it as uncertain.
		refused := rs.Review_Command{event = {op = .Poll}}
		used := sample
		if lost {
			refused = rs.Review_Command{event = {op = .Stop, reason = .Clock_Lost}}
			used = pin_clock_sample(sample, h.head.last_ms)
		}
		adv_refused := review_commit(h, used, refused)
		if adv_refused == .Error || adv_refused == .Unknown {return false}
		if !review_terminal(h) {
			report_error(out, "denied" if !has_auth else "internal")
			return false
		}
		return true
	}
	id := fr.Review_Identity{ticket = key.ticket, role = role, device = h.driver.device, inode = h.driver.inode, revision = content}
	h.job = Review_Job{grant = grant, id = id, input = string(h.prompt[:n]), deadline_ms = base.start_ms + base.deadline_ms}
	if !h.driver.start(h.driver.ctx, &h.job) {
		review_wipe_job(h)
		// A definite no start consumes the ticket as Internal and never retries.
		failed := review_advance(h, rs.Review_Command{event = {op = .Complete, key = key, claim = claim, content = content, outcome = .Internal}})
		return failed != .Error && failed != .Unknown
	}
	for !h.driver.poll(h.driver.ctx, &h.job) {
		polled := review_advance(h, rs.Review_Command{event = {op = .Poll}})
		if polled != .Idle {
			// A committed stop wins. Drain the job, never settle it.
			h.driver.stop(h.driver.ctx, &h.job)
			drained := h.driver.join(h.driver.ctx, &h.job)
			mem.zero_explicit(&drained, size_of(drained))
			review_wipe_job(h)
			return polled == .Committed || polled == .Frozen
		}
		h.driver.wait(h.driver.ctx, REVIEW_WAIT_MS)
	}
	completion := h.driver.join(h.driver.ctx, &h.job)
	defer mem.zero_explicit(&completion, size_of(completion))
	review_wipe_job(h)
	leased_after := h.driver.lease(h.driver.ctx, grant, h.driver.device, h.driver.inode)
	return review_settle_job(h, key, role, claim, content, input, id, &completion, leased_after)
}

// ---- Coordinator loop -------------------------------------------------------

// A changed tree under a proof stops the run. It never reuses old approval.
@(private)
review_guard_tree :: proc(h: ^Review_Host) -> bool {
	out := h.s.out
	known := h.head.tree
	if review_zero(known) {return true}
	now, ok := h.hooks.tree(h.hooks.ctx)
	command: rs.Review_Command
	if !ok {
		command = rs.Review_Command{event = {op = .Stop, reason = .Internal}}
	} else if now != known {
		command = rs.Review_Command{event = {op = .Invalidate}, evidence = {tree = now}}
	} else {
		return true
	}
	adv := review_advance(h, command)
	if adv == .Error || adv == .Unknown {return false}
	if !review_terminal(h) && out.kind != .Error {report_error(out, "internal")}
	return review_terminal(h)
}

@(private)
review_drive :: proc(h: ^Review_Host) {
	out := h.s.out
	// The guard ran just before the Reserve that committed. One guard per cycle.
	guarded := false
	for {
		if out.kind == .Error || review_terminal(h) {return}
		if !guarded && !review_guard_tree(h) {
			if out.kind != .Error && !review_terminal(h) {report_error(out, "internal")}
			return
		}
		guarded = false
		if review_terminal(h) {return}
		entries := rs.review_active_view(h.head)
		if h.req.action == .Pause && len(entries) == 0 && h.head.gate.pending == .Review {
			review_pause(h)
			return
		}
		if len(entries) == 1 && entries[0].phase == .Reserved {
			if !review_dispatch(h, entries[0].key) {return}
			continue
		}
		if len(entries) != 0 {
			// A dispatched ticket cannot be live here. Freeze, never relaunch.
			_ = review_advance(h, rs.Review_Command{event = {op = .Stop, reason = .Internal}})
			if out.kind != .Error && !review_terminal(h) {report_error(out, "internal")}
			return
		}
		adv := review_advance(h, rs.Review_Command{event = {op = .Reserve}})
		#partial switch adv {
		case .Committed:
			guarded = true
			continue
		case .Error, .Unknown: return
		case .Idle:
			stopped := review_advance(h, rs.Review_Command{event = {op = .Stop, reason = .Internal}})
			if stopped == .Error || stopped == .Unknown {return}
		}
		if out.kind != .Error && !review_terminal(h) {report_error(out, "internal")}
		return
	}
}

// Commit the durable claim, then the existing recovery rules at the new
// generation. A terminal head never claims. Recovery never grants a launch.
@(private)
review_reopen :: proc(h: ^Review_Host) -> bool {
	s := h.s
	out := s.out
	if review_terminal(h) {
		if reason := ensure_receipt(s); reason != .None {
			set_store_error(out, reason, .Acknowledge)
		}
		return false
	}
	sample, lost := review_sample(h)
	if lost {sample = pin_clock_sample(sample, h.head.last_ms)}
	prev := s.stamp
	claimed, successor := st.review_claim(&s.owner, s.token, s.stamp, h.head, s.plan, sample, h.scratch)
	if review_finish(h, prev, claimed, successor, .Claim) != .Committed {return false}
	if review_terminal(h) {return false}
	if lost {
		adv := review_advance(h, rs.Review_Command{event = {op = .Stop, reason = .Clock_Lost}})
		if adv != .Error && adv != .Unknown && !review_terminal(h) && out.kind != .Error {report_error(out, "internal")}
		return false
	}
	sample2, lost2 := review_sample(h)
	if lost2 {sample2 = pin_clock_sample(sample2, h.head.last_ms)}
	prev = s.stamp
	rec, next := st.review_recover(&s.owner, s.token, s.stamp, h.head, s.plan, sample2, h.scratch)
	if rec.status.reason == .Unknown_Commit {
		review_unknown(h, prev, rec.commit)
		return false
	}
	if rec.status.reason != .None {
		set_store_error(out, rec.status.reason, rec.status.phase)
		return false
	}
	switch rec.outcome {
	case .Committed:
		if review_finish(h, prev, rec.commit, next, .Recover) != .Committed {return false}
	case .Idle:
		s.stamp = next
		if reason := ensure_receipt(s); reason != .None {
			set_store_error(out, reason, .Acknowledge)
			return false
		}
	case .Unresolved:
		report_error(out, "internal_validate")
		return false
	}
	return !review_terminal(h)
}

// ---- Operator pause and skip ------------------------------------------------

// Report paused only after one fresh sample leaves the boundary open. A stop
// that the sample commits wins and is reported instead.
@(private)
review_pause :: proc(h: ^Review_Host) {
	adv := review_advance(h, rs.Review_Command{event = {op = .Poll}})
	if adv == .Idle && !review_terminal(h) {
		h.outcome = .Paused
		return
	}
	if adv != .Error && adv != .Unknown && !review_terminal(h) && h.s.out.kind != .Error {
		report_error(h.s.out, "internal")
	}
}

@(private)
review_skip_boundary :: proc(w: ^rs.Review_Workspace) -> bool {
	// The view counts the active gate of a typed run or the one legacy history.
	view, ok := rs.review_view(w)
	return ok && w.terminal.cause == .None && w.active_n == 0 && view.pending == .Review &&
		view.verified && !view.approved && view.visits < rp.MAX_VISITS && view.streak < rp.MAX_EQUAL
}

@(private)
review_leased :: proc(h: ^Review_Host) -> bool {
	grant := h.req.grant
	return fr.grant_valid(&grant) && h.driver.lease(h.driver.ctx, grant, h.driver.device, h.driver.inode)
}

// Commit at most one Skip for the head the operator saw. It never drives the
// loop, so no worker and no verifier command can start on any path.
@(private)
review_skip :: proc(h: ^Review_Host) {
	s := h.s
	out := s.out
	if h.req.head != s.stamp.digest {
		set_store_error(out, .Stale, .Validate)
		return
	}
	if !review_skip_boundary(h.head) || !review_leased(h) {
		report_error(out, "denied")
		return
	}
	revision, claim, content, target := h.head.revision, h.head.conv.claim, h.head.gate.revision, h.head.target
	if !review_reopen(h) {
		// The claim or recovery rules stopped the run. No Skip is recorded.
		if out.kind != .Error && review_terminal(h) {h.outcome = .Stopped}
		return
	}
	// Exactly the next claim and revision over the same eligible gate and content.
	if h.head.revision != revision + 1 || h.head.conv.claim != claim + 1 ||
	   h.head.gate.revision != content || h.head.target != target || !review_skip_boundary(h.head) {
		report_error(out, "internal")
		return
	}
	if !review_guard_tree(h) {
		if out.kind != .Error {report_error(out, "internal")}
		return
	}
	if out.kind == .Error {return}
	if review_terminal(h) {
		h.outcome = .Stopped
		return
	}
	if !review_leased(h) {
		report_error(out, "denied")
		return
	}
	before, viewed := rs.review_view(h.head)
	if !viewed {
		report_error(out, "internal")
		return
	}
	command := rs.Review_Command{
		event = {op = .Skip, claim = h.head.conv.claim, content = content},
		evidence = {tree = h.head.verify.tree, proof = h.head.verify.proof},
	}
	adv := review_advance(h, command)
	// A selected commit that fails its receipt is never reported as success.
	if adv == .Error || adv == .Unknown {return}
	after, reviewed := rs.review_view(h.head)
	switch {
	case adv == .Committed && reviewed && after.visits == before.visits + 1:
		h.outcome = .Cap if review_terminal(h) else .Skipped
	case review_terminal(h): h.outcome = .Stopped
	case: report_error(out, "internal")
	}
}

// ---- Create and resume ------------------------------------------------------

@(private)
review_arm :: proc(h: ^Review_Host) -> bool {
	s := h.s
	if s.platform.arm == nil {return true}
	if !s.platform.arm(s.platform.ctx) {
		report_error(s.out, "io")
		return false
	}
	s.armed = true
	return true
}

@(private)
review_open_root :: proc(h: ^Review_Host) -> bool {
	s := h.s
	root_fd, device, inode, reason := walk_root(h.req.root)
	if reason != .None {
		set_store_error(s.out, reason, .Acquire)
		return false
	}
	s.root_fd, s.device, s.inode = root_fd, device, inode
	return true
}

@(private)
review_host_name :: proc(run_id: u64) -> (name: [18]u8) {
	idname := id_hex(run_id)
	copy(name[:2], "h-")
	copy(name[2:], idname[:])
	return
}

@(private)
review_create_run :: proc(h: ^Review_Host) {
	s := h.s
	out := s.out
	req := h.req
	if s.platform.snapshot == nil {
		report_error(out, "internal")
		return
	}
	snap := s.platform.snapshot(s.platform.ctx, req.file, s.a)
	switch snap.status {
	case .Ok:
	case .Io:
		report_error(out, "io")
		return
	case .Limit:
		report_error(out, "limit")
		return
	case .Out_Of_Memory:
		report_error(out, "out_of_memory")
		return
	}
	s.source, s.source_backing = snap.bytes, snap.backing
	plan, code := fr.plan_compile(snap.bytes, s.a)
	if code != .None {
		report_error(out, fr.code_text(code))
		return
	}
	s.plan = plan
	s.rule = ACCESS_CREATE_RULE
	if !review_plan_ok(plan, req.steps) {
		report_error(out, "usage")
		return
	}
	// The controller protocol has no field for a level: a stated one is refused.
	if refused := fr.turns_access_check(plan); refused.refused {
		refused.route = "review-controller"
		report_access(out, refused)
		return
	}
	if !review_open_root(h) || !review_arm(h) {return}
	now, now_ok := now_of(s.platform)
	boot, boot_ok := boot_of(s.platform)
	if !now_ok || !boot_ok {
		report_error(out, "clock")
		return
	}
	s.boot = boot
	if ist := acquire_owner(s); ist.reason != .None {
		set_store_error(out, ist.reason, ist.phase)
		return
	}
	idname := id_hex(req.run_id)
	hname_arr := review_host_name(req.run_id)
	if exists, uncertain := entry_exists(s.root_fd, string(hname_arr[:])); exists || uncertain {
		set_store_error(out, .Stale, .Reserve)
		return
	}
	if exists, uncertain := entry_exists(s.root_fd, string(idname[:])); exists || uncertain {
		set_store_error(out, .Stale, .Reserve)
		return
	}
	host_fd, made := make_host_dir(s.root_fd, string(hname_arr[:]))
	if made != .None {
		set_store_error(out, made, .Reserve)
		return
	}
	s.host_fd = host_fd
	fp := grant_fingerprint(true, req.grant)
	s.binding_fp = fp
	s.identity = {run_id = req.run_id, definition = sha256(s.source), policy = policy_digest(fp, boot, req.max_steps, now, req.deadline_ms, 0, ACCESS_CREATE_RULE)}
	base := rs.Header{identity = s.identity, limit = req.max_steps, start_ms = now, deadline_ms = req.deadline_ms}
	h.header = rs.Review_Header{
		base = base, steps = req.steps, contract = req.contract,
		max_visits = rp.MAX_VISITS, max_equal = rp.MAX_EQUAL,
		device = h.driver.device, inode = h.driver.inode,
		initial = req.target,
	}
	if !rs.header_valid(base) || !rs.review_header_valid(h.header) {
		report_error(out, "invalid_validate")
		return
	}
	s.header = base
	s.result_ctx = {host_fd = host_fd, device = s.device, identity = s.identity}
	encoded, encoded_ok := st.encode_review_header(h.header)
	binding, binding_ok := build_binding_review(base, boot, fp)
	if !encoded_ok || !binding_ok {
		report_error(out, "internal_validate")
		return
	}
	s.binding_bytes = binding
	if r := write_immutable(host_fd, "source", s.source, s.device); r != .None {
		set_store_error(out, r, .Stage)
		return
	}
	if r := write_immutable(host_fd, REVIEW_HEADER_FILE, encoded[:], s.device); r != .None {
		set_store_error(out, r, .Stage)
		return
	}
	if r := write_immutable(host_fd, "binding", binding[:], s.device); r != .None {
		set_store_error(out, r, .Stage)
		return
	}
	// The frozen source is staged. Release the snapshot backing now.
	mem.zero_explicit(raw_data(s.source_backing), len(s.source_backing))
	delete(s.source_backing, s.a)
	s.source_backing = nil
	s.source = nil
	result, stamp := st.review_create(&s.owner, s.token, h.header, plan, h.rv_a)
	if result.status.reason == .Unknown_Commit {
		review_unknown(h, {}, result)
		return
	}
	if result.status.reason != .None {
		set_store_error(out, result.status.reason, result.status.phase)
		return
	}
	h.head, h.scratch = h.rv_a, h.rv_b
	s.review, s.stamp = h.head, stamp
	hit_barrier(s, .Before_Initial_Receipt)
	if reason := publish_receipt(s); reason != .None {
		set_store_error(out, reason, .Acknowledge)
		return
	}
	hit_barrier(s, .After_Create)
	review_drive(h)
}

// Resume needs an existing review run, the same definition, roles, contract,
// policy and workspace identity, and a fresh grant that matches the sealed one.
@(private)
review_resume_run :: proc(h: ^Review_Host) {
	s := h.s
	out := s.out
	req := h.req
	if !review_open_root(h) {return}
	if ist := acquire_owner(s); ist.reason != .None {
		set_store_error(out, ist.reason, ist.phase)
		return
	}
	if !review_arm(h) {return}
	hname_arr := review_host_name(req.run_id)
	host_fd, opened := open_named_dir(s.root_fd, string(hname_arr[:]))
	if opened != .None {
		set_store_error(out, opened, .Read)
		return
	}
	s.host_fd = host_fd
	binding_buf: [BINDING_BYTES]u8
	n, read := read_private_file(host_fd, "binding", binding_buf[:], BINDING_BYTES, s.device)
	if read != .None || n != BINDING_BYTES {
		set_store_error(out, read if read != .None else .Corrupt, .Read)
		return
	}
	base, boot, fp, decoded := decode_binding_review(binding_buf[:])
	if !decoded || base.identity.run_id != req.run_id {
		set_store_error(out, .Corrupt, .Validate)
		return
	}
	if !review_zero(req.definition) && req.definition != base.identity.definition {
		set_store_error(out, .Identity_Mismatch, .Validate)
		return
	}
	_, matched := policy_rule(base.identity.policy, fp, boot, base.limit, base.start_ms, base.deadline_ms, base.stall_ms)
	if !matched ||
	   grant_fingerprint(true, req.grant) != fp {
		report_error(out, "denied")
		return
	}
	s.boot, s.binding_fp, s.binding_bytes = boot, fp, binding_buf
	s.identity, s.header = base.identity, base
	s.result_ctx = {host_fd = host_fd, device = s.device, identity = s.identity}
	header_buf: [st.REVIEW_HEADER_BYTES]u8
	hn, hread := read_private_file(host_fd, REVIEW_HEADER_FILE, header_buf[:], st.REVIEW_HEADER_BYTES, s.device)
	if hread != .None || hn != st.REVIEW_HEADER_BYTES {
		set_store_error(out, hread if hread != .None else .Corrupt, .Read)
		return
	}
	stored, stored_ok := st.decode_review_header(header_buf[:])
	if !stored_ok || stored.base != base || stored.steps != req.steps || stored.contract != req.contract ||
	   stored.device != h.driver.device || stored.inode != h.driver.inode || stored.initial != req.target {
		set_store_error(out, .Identity_Mismatch, .Validate)
		return
	}
	h.header = stored
	kind, classified := st.classify_run(&s.owner, s.token, req.run_id)
	if classified.reason != .None {
		set_store_error(out, classified.reason, classified.phase)
		return
	}
	if kind != .Review {
		set_store_error(out, .Corrupt, .Validate)
		return
	}
	source_buf, err := make([]u8, fr.MAX_INPUT_BYTES, s.a)
	if err != nil {
		report_error(out, "out_of_memory")
		return
	}
	sn, sreason := read_private_file(host_fd, "source", source_buf, 0, s.device)
	if sreason != .None || sha256(source_buf[:sn]) != s.identity.definition {
		mem.zero_explicit(raw_data(source_buf), len(source_buf))
		delete(source_buf, s.a)
		set_store_error(out, sreason if sreason != .None else .Corrupt, .Validate)
		return
	}
	plan, code := fr.plan_compile(source_buf[:sn], s.a)
	mem.zero_explicit(raw_data(source_buf), len(source_buf))
	delete(source_buf, s.a)
	if code != .None {
		report_error(out, fr.code_text(code))
		return
	}
	s.plan = plan
	if !review_plan_ok(plan, req.steps) {
		report_error(out, "usage")
		return
	}
	head, stamp, opened_journal := st.review_open(&s.owner, s.token, h.header, plan, review_reader, &s.result_ctx, h.rv_a, h.rv_b)
	if opened_journal.reason != .None {
		set_store_error(out, opened_journal.reason, opened_journal.phase)
		return
	}
	h.head = head
	h.scratch = h.rv_b if head == h.rv_a else h.rv_a
	s.review, s.stamp = head, stamp
	switch req.action {
	case .Drive:
	case .Pause:
		// Refuse before the claim so an ineligible head stays byte identical.
		if head.terminal.cause != .None || head.gate.pending == .Accept ||
		   (head.gate.pending == .Review && head.active_n != 0) {
			report_error(out, "denied")
			return
		}
	case .Skip:
		review_skip(h)
		return
	}
	if !review_reopen(h) {return}
	review_drive(h)
}

// ---- Entry ------------------------------------------------------------------

@(private)
review_fill :: proc(h: ^Review_Host, result: ^Review_Result) {
	head := h.head
	if head == nil || head.revision == 0 {return}
	result.identity = head.header.base.identity
	result.revision = head.revision
	result.digest = h.s.stamp.digest
	result.view, result.has_view = rs.review_view(head)
	result.terminal, result.has_terminal = rs.review_terminal_view(head)
	result.accepted = result.has_terminal && result.terminal.cause == .Succeeded && head.gate.accepted
}

// False when the session of the review did not release everything.
@(private)
review_release :: proc(h: ^Review_Host) -> (released: bool) {
	a := h.a
	released = h.s == nil || cleanup_session(h.s)
	for ws in ([2]^rs.Review_Workspace{0 = h.rv_a, 1 = h.rv_b}) {
		if ws != nil {
			mem.zero_explicit(ws, size_of(rs.Review_Workspace))
			free(ws, a)
		}
	}
	for buf in ([3][]u8{0 = h.prompt, 1 = h.set, 2 = h.cmp}) {
		if buf != nil {
			mem.zero_explicit(raw_data(buf), len(buf))
			delete(buf, a)
		}
	}
	mem.zero_explicit(h, size_of(Review_Host))
	free(h, a)
	return
}

// Run or resume one durable review. Exit 2 is usage, 1 is any operational
// failure or non accepted terminal, and 0 is committed acceptance only. The
// result and report never carry prompts, grants or reply text.
review_execute :: proc(req: Review_Request, hooks: Review_Hooks, driver: Review_Driver, platform: Platform, a: mem.Allocator, out: ^Report, result: ^Review_Result) -> int {
	if out == nil || result == nil {return 2}
	out^ = {}
	result^ = {}
	out.kind = .None
	out.verb = REVIEW_VERB
	out.op = .Run
	if !review_request_valid(req, hooks, driver) {
		report_error(out, "usage")
		return 2
	}
	h, err := new(Review_Host, a)
	if err != nil || h == nil {
		report_error(out, "out_of_memory")
		return 1
	}
	h.a, h.req, h.hooks, h.driver = a, req, hooks, driver
	s: ^Session
	s, err = new(Session, a)
	if err != nil || s == nil {
		free(h, a)
		report_error(out, "out_of_memory")
		return 1
	}
	s.a, s.platform, s.out = a, platform, out
	s.req.root = req.root
	s.root_fd, s.host_fd, s.lock_fd = -1, -1, -1
	s.clock_ctx = {platform = platform}
	s.result_ctx.host_fd = -1
	h.s = s
	review_session(h, out, result)
	// The result is copied out, so it stands whatever the release reports.
	if !review_release(h) {out.cleanup_failed = true}
	if out.kind == .Error {
		return 2 if report_code(out) == "usage" else 1
	}
	return 0 if result.accepted && !out.cleanup_failed else 1
}

@(private = "file")
review_session :: proc(h: ^Review_Host, out: ^Report, result: ^Review_Result) {
	a, req := h.a, h.req
	err: mem.Allocator_Error
	h.rv_a, err = new(rs.Review_Workspace, a)
	if err != nil {
		report_error(out, "out_of_memory")
		return
	}
	h.rv_b, err = new(rs.Review_Workspace, a)
	if err != nil {
		report_error(out, "out_of_memory")
		return
	}
	h.prompt, err = make([]u8, fr.MAX_JOINED_BYTES, a)
	if err != nil {
		report_error(out, "out_of_memory")
		return
	}
	h.set, err = make([]u8, rp.MAX_TARGETED_SET_BYTES, a)
	if err != nil {
		report_error(out, "out_of_memory")
		return
	}
	h.cmp, err = make([]u8, rp.MAX_TARGETED_SET_BYTES, a)
	if err != nil {
		report_error(out, "out_of_memory")
		return
	}
	if req.resume {
		review_resume_run(h)
	} else {
		review_create_run(h)
	}
	review_fill(h, result)
	// A stop reached by a Pause request is never reported as paused.
	if req.action == .Pause && h.outcome == .None && review_terminal(h) {h.outcome = .Stopped}
	result.outcome = h.outcome
}
