#+build darwin
package sendcli

// The local producer and consumer. One call holds the exclusive host lock from
// enrollment selection to the last write, so a claim found by a later caller is
// abandoned. Live facts are read under the topic and board guards, in the order
// host, topic, board, inbox. The only execution path is the existing guarded
// S5 Run of the workboard store.

import instruction "../instruction"
import inbox "../instruction/store"
import tp "../topics"
import topicstore "../topics/store"
import wb "../workboard"
import wbstore "../workboard/store"
import workcli "../workcli"
import "base:intrinsics"
import "core:crypto"
import "core:crypto/ed25519"
import "core:slice"
import "core:strings"
import "core:sys/posix"

// Borrowed for one execute call. Nil interrupted reads the process signals and
// nil clock reads wall seconds. Options inject nothing by default.
Hooks :: struct {
	ctx:         rawptr,
	runner:      workcli.Literal_Runner,
	interrupted: proc(ctx: rawptr) -> bool,
	clock:       proc(ctx: rawptr) -> (seconds: u64, ok: bool),
	options:     inbox.Options,
}

@(private)
Job :: struct {
	q:          ^Request,
	hooks:      Hooks,
	out:        ^Reply,
	host:       i32,
	host_id:    Identity,
	db:         inbox.Store,
	db_open:    bool,
	slot:       int,
	file:       [instruction.MAX_GRANT]u8,
	file_n:     int,
	// The selected authorization. Its text and envelope borrow from file.
	grant:      instruction.Grant,
	body:       []u8,
	owner_sig:  []u8,
	req:        wb.Request,
	sig:        wb.Signature,
	run_key:    instruction.Digest,
	binding:    instruction.Digest,
	topics_fd:  i32,
	board:      ^wbstore.Store,
	// Evidence to verify, or the evidence located after a delivery.
	evidence:   instruction.Digest,
	digest:     instruction.Digest,
}

@(private)
Verdict :: struct {
	reason:    string,
	transient: bool, // the row may be tried again
}

@(private)
Check :: enum u8 {
	Start,
	Disclose,
}

@(private)
After :: proc(job: ^Job, state: ^wb.State) -> Verdict

@(private)
refuse :: proc(job: ^Job, reason: string) {
	job.out.kind = .Refused
	job.out.reason = reason
	job.out.output_n = 0
}

@(private)
interrupted :: proc(job: ^Job) -> bool {
	if job.hooks.interrupted != nil {return job.hooks.interrupted(job.hooks.ctx)}
	return intrinsics.atomic_load(&interrupt_flag) != 0
}

@(private)
clock_now :: proc(job: ^Job) -> (u64, bool) {
	if job.hooks.clock != nil {return job.hooks.clock(job.hooks.ctx)}
	t := posix.time(nil)
	if t <= 0 {return 0, false}
	return u64(t), true
}

@(private)
store_reason :: proc(why: inbox.Error) -> Verdict {
	#partial switch why {
	case .Busy: return {"busy", true}
	case .Unsafe: return {"unsafe_inbox", true}
	case .Corrupt, .Version: return {"corrupt_inbox", true}
	case .Conflict: return {"conflict", false}
	case .Indeterminate: return {"indeterminate", true}
	}
	return {"inbox_unavailable", true}
}

@(private)
board_reason :: proc(why: wb.Reason) -> Verdict {
	transient := why == .Busy || why == .IO || why == .Out_Of_Memory || why == .Indeterminate
	return {workcli.REASON_SLUGS[why], transient}
}

@(private)
decision_reason :: proc(why: instruction.Reason) -> string {
	#partial switch why {
	case .Terminal: return "terminal"
	case .Indeterminate: return "indeterminate"
	case .Consent: return "denied_consent"
	case .Binding: return "input_mismatch"
	case .Clock: return "clock_regressed"
	case .Expired: return "lease_expired"
	case .Cancelled: return "cancelled"
	}
	return "stale_claim"
}

@(private)
matches :: proc(job: ^Job, g: ^instruction.Grant) -> bool {
	q := job.q
	if q.command != .Submit {return g.drone == q.id}
	if g.text != q.text || !instruction.order_matches(g.after[:g.after_count], q.after[:q.after_count]) {return false}
	if q.has_topic && g.topic != string(q.topic.bytes[:q.topic.n]) {return false}
	return q.working_dir == "" || g.work_path == q.working_dir
}

// The signed Run must name exactly what the record binds.
@(private)
envelope_matches :: proc(job: ^Job) -> bool {
	g := &job.grant
	req, ok := wb.request_parse(g.envelope)
	if !ok {return false}
	canon := wb.request_canonical(&req, context.temp_allocator)
	if string(canon) != string(g.envelope) {return false}
	topic, tok := wb.topic_make(g.topic)
	d := &req.delegation
	if !tok || !d.present || d.route != .Run || req.topic != topic || u64(req.task) != g.task || d.bot != g.bot {return false}
	if string(req.payload) != g.text || req.generation != g.generation || req.attempt != g.attempt || d.epoch != g.epoch {return false}
	if req.device != g.board_device || req.inode != g.board_inode || d.topic_device != g.topics_device || d.topic_inode != g.topics_inode {return false}
	job.req = req
	job.sig = wb.Signature(g.worker_signature)
	return true
}

// Exactly one enrollment slot must match. Any unreadable or malformed slot
// refuses, since it cannot be ruled out as a candidate.
@(private)
select_grant :: proc(job: ^Job) -> string {
	scratch := make([]u8, instruction.MAX_GRANT, context.temp_allocator)
	count := 0
	for slot in 0 ..< SLOTS {
		n, status := read_slot(job.host, slot, scratch)
		if status == .Absent {continue}
		if status == .Bad {return "malformed_authorization"}
		candidate, _, _, decoded := instruction.grant_decode(scratch[:n])
		if !decoded {return "malformed_authorization"}
		if !matches(job, &candidate) {continue}
		count += 1
		job.file_n = copy(job.file[:], scratch[:n])
		job.slot = slot
	}
	if count == 0 {return "no_authorization"}
	if count > 1 {return "ambiguous_authorization"}
	g, body, signature, ok := instruction.grant_decode(job.file[:job.file_n])
	if !ok {return "malformed_authorization"}
	job.grant, job.body, job.owner_sig = g, body, signature
	if g.operation != wb.OPERATION_VERSION {return "unsupported_operation"}
	if !envelope_matches(job) {return "malformed_authorization"}
	if g.host_device != job.host_id.device || g.host_inode != job.host_id.inode {return "binding_changed"}
	job.binding = instruction.Digest(wb.sha256(body))
	run := make([dynamic]u8, 0, len(g.envelope) + len(job.sig), context.temp_allocator)
	append(&run, ..g.envelope)
	append(&run, ..job.sig[:])
	job.run_key = instruction.Digest(wb.sha256(run[:]))
	job.out.bot = g.bot
	job.out.topic_n = copy(job.out.topic[:], g.topic)
	job.out.has_id, job.out.id = true, g.drone
	return ""
}

@(private)
grant_current :: proc(job: ^Job) -> string {
	if job.grant.revoked {return "revoked"}
	now, ok := clock_now(job)
	if !ok {return "clock_regressed"}
	if now >= job.grant.expires {return "expired"}
	return ""
}

// Open the enrolled directories and require their recorded identities. No two
// of host, board, topics and work directory may be one directory.
@(private)
open_scope :: proc(job: ^Job) -> string {
	g := &job.grant
	board_fd, bok := open_dir(g.board_path)
	if !bok {return "board_unavailable"}
	defer posix.close(posix.FD(board_fd))
	topics_fd, tok := open_dir(g.topics_path)
	if !tok {return "topics_unavailable"}
	job.topics_fd = topics_fd
	work_fd, wok := open_dir(g.work_path)
	if !wok {return "working_dir_unavailable"}
	defer posix.close(posix.FD(work_fd))
	board, board_ok := private_dir(board_fd)
	topics, topics_ok := private_dir(topics_fd)
	work, work_ok := scope_dir(work_fd)
	if !board_ok || !topics_ok || !work_ok {return "unsafe_store"}
	if board.device != g.board_device || board.inode != g.board_inode {return "binding_changed"}
	if topics.device != g.topics_device || topics.inode != g.topics_inode {return "binding_changed"}
	if work.device != g.work_device || work.inode != g.work_inode {return "binding_changed"}
	all := [4]Identity{job.host_id, board, topics, work}
	for a, i in all {
		for b in all[i + 1:] {
			if a.device == b.device && a.inode == b.inode {return "aliased_store"}
		}
	}
	st, why := wbstore.open(board_fd, context.allocator)
	if why != .None {return workcli.REASON_SLUGS[why]}
	job.board = st
	return ""
}

@(private)
owner_signed :: proc(job: ^Job, owner: wb.Key) -> bool {
	bytes := owner
	pub: ed25519.Public_Key
	if !ed25519.public_key_set_bytes(&pub, bytes[:]) {return false}
	return ed25519.verify(&pub, job.body, job.owner_sig)
}

// Every incoming link of the task must be named, in the signed order, by a
// completed drone whose exact delivery the board still holds as accepted.
@(private)
dependencies :: proc(job: ^Job, state: ^wb.State) -> Verdict {
	g := &job.grant
	direct := make([dynamic]wb.Task_ID, 0, 16, context.temp_allocator)
	for l in state.links {
		if u64(l.to) == g.task && !slice.contains(direct[:], l.from) {append(&direct, l.from)}
	}
	if len(direct) != g.after_count {return {"dependency_mismatch", false}}
	if g.after_count == 0 {return {}}
	if !job.db_open {return {"dependency_missing", false}}
	used: [instruction.MAX_AFTER]wb.Task_ID
	for i in 0 ..< g.after_count {
		record, why := inbox.get(&job.db, g.after[i])
		if why == .Missing {return {"dependency_missing", false}}
		if why != .None {return store_reason(why)}
		if record.row.state != .Completed {return {"dependency_pending", false}}
		if inbox.record_topic(&record) != g.topic {return {"dependency_scope", false}}
		for k in 0 ..< record.after_count {
			if record.after[k] == g.drone {return {"dependency_cycle", false}}
		}
		task := wb.Task_ID(record.task)
		if !slice.contains(direct[:], task) || slice.contains(used[:i], task) {return {"dependency_mismatch", false}}
		used[i] = task
		at := wb.managed_index(&state.handover, task)
		if at < 0 || state.handover.tasks[at].phase != .Accepted || instruction.Digest(state.handover.tasks[at].delivery) != record.evidence {
			return {"dependency_unverified", false}
		}
	}
	return {}
}

// Runs under both guards. A Start check ends with a dry run of the production
// delegation decision on the borrowed state, which is discarded afterwards.
@(private)
verify :: proc(job: ^Job, state: ^wb.State, policy: topicstore.Scoped_Policy, kind: Check) -> Verdict {
	g := &job.grant
	if policy.device != g.topics_device || policy.inode != g.topics_inode {return {"binding_changed", false}}
	at := wb.managed_index(&state.handover, wb.Task_ID(g.task))
	if at < 0 {return {"not_delegated", false}}
	m := state.handover.tasks[at]
	if !owner_signed(job, m.owner) {return {"denied_consent", false}}
	if kind == .Start && m.phase == .Cancelled {return {"cancelled", false}}
	if !m.delegated || m.topic != job.req.topic || m.bot != g.bot {return {"binding_changed", false}}
	if policy.life != .Active {return {"inactive_policy", false}}
	if u64(policy.revision) != job.req.delegation.policy {return {"stale_policy", false}}
	if kind == .Disclose {return {}}
	if m.generation != g.generation || m.attempt != g.attempt || m.epoch != g.epoch {return {"stale_authorization", false}}
	input, found := wb.delegation_input(state, m.task)
	if !found || string(input) != g.text {return {"input_mismatch", false}}
	if blocked := dependencies(job, state); blocked.reason != "" {return blocked}
	now, ok := clock_now(job)
	if !ok || now < state.handover.last_at {return {"clock_regressed", false}}
	facts := wb.Policy_Facts{device = policy.device, inode = policy.inode, bot = g.bot, revision = u64(policy.revision), active = true}
	dry := wb.delegation_apply(state, job.req.version, job.req, job.sig, now, facts)
	if dry.replayed {return {"already_delivered", false}}
	if dry.reason != .None {return board_reason(dry.reason)}
	return {}
}

@(private)
Guard_Call :: struct {
	job:     ^Job,
	kind:    Check,
	after:   After,
	policy:  topicstore.Scoped_Policy,
	verdict: Verdict,
}

@(private)
guarded :: proc(job: ^Job, kind: Check, after: After = nil) -> Verdict {
	call := Guard_Call{job = job, kind = kind, after = after}
	under_topic :: proc(ctx: rawptr, policy: topicstore.Scoped_Policy) {
		c := cast(^Guard_Call)ctx
		c.policy = policy
		under_board :: proc(inner: rawptr, state: ^wb.State) {
			held := cast(^Guard_Call)inner
			held.verdict = verify(held.job, state, held.policy, held.kind)
			if held.verdict.reason == "" && held.after != nil {held.verdict = held.after(held.job, state)}
		}
		if why := wbstore.locked_state(c.job.board, c, under_board); why != .None {c.verdict = board_reason(why)}
	}
	why := topicstore.with_policy(job.topics_fd, tp.MainBot_ID(job.grant.bot), job.req.topic, &call, under_topic)
	#partial switch why {
	case .None: return call.verdict
	case .Busy: return {"busy", true}
	case .Missing: return {"missing_topic", false}
	case .Wrong_Bot: return {"wrong_bot", false}
	}
	return {"policy_unavailable", true}
}

@(private)
open_inbox :: proc(job: ^Job, create: bool) -> inbox.Error {
	if job.db_open {return .None}
	db, why := inbox.open(job.host, job.q.host, create, job.hooks.options)
	if why != .None {return why}
	job.db, job.db_open = db, true
	return .None
}

// The atomic intake, run while the topic and board guards are held.
@(private)
record_intake :: proc(job: ^Job, state: ^wb.State) -> Verdict {
	if why := open_inbox(job, true); why != .None {return store_reason(why)}
	g := &job.grant
	record: inbox.Record
	record.drone, record.run_key, record.binding = g.drone, job.run_key, job.binding
	record.task, record.generation, record.attempt, record.epoch = g.task, g.generation, g.attempt, g.epoch
	record.after, record.after_count = g.after, g.after_count
	record.topic_n = copy(record.topic_bytes[:], g.topic)
	record.text_n = copy(record.text_bytes[:], g.text)
	now, ok := clock_now(job)
	if !ok {return {"clock_regressed", false}}
	if why := inbox.intake(&job.db, &record, g.board_device, g.board_inode, now); why != .None {return store_reason(why)}
	return {}
}

// Locate the exact committed delivery of this signed Run.
@(private)
locate :: proc(ctx: rawptr, state: ^wb.State) {
	job := cast(^Job)ctx
	job.evidence, job.digest = {}, {}
	for &e in state.handover.log {
		if e.sig != job.sig {continue}
		canon := wb.request_canonical(&e.req, context.temp_allocator)
		if string(canon) != string(job.grant.envelope) {continue}
		job.evidence = instruction.Digest(e.id)
		job.digest = instruction.Digest(e.req.ref)
		return
	}
}

// Verify the recorded delivery again and copy its bytes for disclosure.
@(private)
collect :: proc(job: ^Job, state: ^wb.State) -> Verdict {
	for &e in state.handover.log {
		if instruction.Digest(e.id) != job.evidence {continue}
		canon := wb.request_canonical(&e.req, context.temp_allocator)
		if e.req.action != .Deliver || string(canon) != string(job.grant.envelope) || !wb.signature_ok(&e.req, e.sig) {break}
		if instruction.Digest(wb.sha256(e.req.payload)) != job.digest || len(e.req.payload) > len(job.out.output) {break}
		job.out.output_n = copy(job.out.output[:], e.req.payload)
		return {}
	}
	return {"evidence_mismatch", false}
}

@(private)
disclose :: proc(job: ^Job, record: ^inbox.Record) {
	job.evidence, job.digest = record.evidence, record.digest
	if v := guarded(job, .Disclose, collect); v.reason != "" {
		refuse(job, v.reason)
		return
	}
	job.out.kind = .Completed
	job.out.state = .Completed
}

@(private)
settle :: proc(job: ^Job, op: instruction.Op, owner, fence: u64) {
	_, _, _ = inbox.transition(&job.db, job.grant.drone, instruction.Event{op = op, owner = owner, fence = fence})
}

@(private)
Run_Call :: struct {
	job:          ^Job,
	owner, fence: u64,
	started:      bool,
	interrupted:  bool,
	uncertain:    bool, // the Started commit was not acknowledged
	refusal:      instruction.Reason,
}

@(private)
run_clock :: proc(ctx: rawptr) -> (u64, bool) {
	return clock_now((cast(^Run_Call)ctx).job)
}

// Called by the board store while it holds both guards. Started is durable
// before the runner is entered and only the winner of that update enters.
@(private)
run_literal :: proc(ctx: rawptr, input: []u8, out: []u8) -> (int, bool) {
	call := cast(^Run_Call)ctx
	job := call.job
	if interrupted(job) {
		call.interrupted = true
		return 0, false
	}
	now, ok := clock_now(job)
	if !ok {return 0, false}
	again := make([]u8, instruction.MAX_GRANT, context.temp_allocator)
	n, status := read_slot(job.host, job.slot, again)
	consent := status == .Ok && string(again[:n]) == string(job.file[:job.file_n])
	facts := instruction.Facts{
		consent = consent, policy = true, binding = string(input) == job.grant.text, order = true,
		now = now, deadline = min(job.grant.expires, job.req.delegation.prior_deadline),
	}
	_, refusal, why := inbox.transition(&job.db, job.grant.drone, instruction.Event{op = .Start, owner = call.owner, fence = call.fence, facts = facts})
	if why != .None {
		call.uncertain = true
		return 0, false
	}
	if refusal != .None {
		call.refusal = refusal
		return 0, false
	}
	call.started = true
	produced, result := job.hooks.runner(job.hooks.ctx, string(input), out)
	if interrupted(job) {
		call.interrupted = true
		return 0, false
	}
	return produced, result == .Ok
}

// Reconciliation never computes.
@(private)
refuse_literal :: proc(ctx: rawptr, input: []u8, out: []u8) -> (int, bool) {
	return 0, false
}

// Record a completion only after the durable matching board receipt.
@(private)
complete :: proc(job: ^Job, event: instruction.Event) {
	if held := wbstore.locked_state(job.board, job, locate); held != .None || job.evidence == (instruction.Digest{}) {
		refuse(job, "indeterminate")
		return
	}
	_, decision, why := inbox.transition(&job.db, job.grant.drone, event, job.evidence, job.digest)
	if decision != .None || why != .None {
		refuse(job, "indeterminate")
		return
	}
	record, got := inbox.get(&job.db, job.grant.drone)
	if got != .None {
		refuse(job, "indeterminate")
		return
	}
	disclose(job, &record)
}

// A row left Started by a dead process. Only the exact signed delivery, proven
// through the board durability barrier, completes it.
@(private)
reconcile :: proc(job: ^Job) {
	call := Run_Call{job = job}
	reply := wbstore.delegation_apply(job.board, job.topics_fd, job.req.version, job.req, job.sig, &call, run_clock, refuse_literal)
	if reply.policy != .None || reply.result.reason != .None || !reply.result.replayed {
		refuse(job, "indeterminate")
		return
	}
	complete(job, instruction.Event{op = .Reconcile, delivered = true})
}

@(private)
consume :: proc(job: ^Job, record: ^inbox.Record) {
	#partial switch record.row.state {
	case .Completed:
		disclose(job, record)
		return
	case .Denied, .Failed, .Cancelled:
		refuse(job, state_name(record.row.state))
		return
	case .Started:
		reconcile(job)
		return
	}
	bytes: [8]u8
	crypto.rand_bytes(bytes[:])
	owner: u64
	for b in bytes {owner = owner << 8 | u64(b)}
	owner = owner >> 1 | 1
	row, decision, why := inbox.transition(&job.db, job.grant.drone, instruction.Event{op = .Claim, owner = owner})
	if why != .None {
		refuse(job, store_reason(why).reason)
		return
	}
	if decision != .None {
		refuse(job, decision_reason(decision))
		return
	}
	fence := row.fence
	if interrupted(job) {
		settle(job, .Cancel, owner, fence)
		refuse(job, "cancelled")
		return
	}
	if v := guarded(job, .Start); v.reason != "" {
		settle(job, v.transient ? instruction.Op.Release : v.reason == "cancelled" ? instruction.Op.Cancel : instruction.Op.Deny, owner, fence)
		refuse(job, v.reason)
		return
	}
	call := Run_Call{job = job, owner = owner, fence = fence}
	reply := wbstore.delegation_apply(job.board, job.topics_fd, job.req.version, job.req, job.sig, &call, run_clock, run_literal)
	r := reply.result
	switch {
	case reply.policy == .Busy:
		settle(job, .Release, owner, fence)
		refuse(job, "busy")
	case reply.policy == .Missing || reply.policy == .Wrong_Bot:
		settle(job, .Deny, owner, fence)
		refuse(job, "denied_policy")
	case reply.policy != .None:
		settle(job, .Release, owner, fence)
		refuse(job, "policy_unavailable")
	case r.reason == .None && call.started:
		complete(job, instruction.Event{op = .Complete, owner = owner, fence = fence, delivered = true})
	case r.reason == .None:
		settle(job, .Deny, owner, fence)
		refuse(job, "already_delivered")
	case r.reason == .Indeterminate || call.uncertain:
		refuse(job, "indeterminate")
	case call.interrupted:
		settle(job, .Cancel, owner, fence)
		refuse(job, "cancelled")
	case call.started:
		// Every other refusal of the store leaves the old board image.
		settle(job, .Fail, owner, fence)
		refuse(job, workcli.REASON_SLUGS[r.reason])
	case call.refusal != .None:
		settle(job, .Deny, owner, fence)
		refuse(job, decision_reason(call.refusal))
	case:
		v := board_reason(r.reason)
		settle(job, v.transient ? instruction.Op.Release : instruction.Op.Deny, owner, fence)
		refuse(job, v.reason)
	}
}

@(private)
detached :: proc(job: ^Job) {
	job.out.kind = .Detached
	job.out.state = .Pending
}

@(private)
submit :: proc(job: ^Job) {
	q := job.q
	if why := select_grant(job); why != "" {refuse(job, why);return}
	if why := grant_current(job); why != "" {refuse(job, why);return}
	g := &job.grant
	allowed := false
	switch q.delivery {
	case .Ordinary: allowed = .Ordinary in g.modes
	case .Detach: allowed = .Detach in g.modes && .Resume in g.modes
	case .Immediate: allowed = .Immediate in g.modes
	}
	if !allowed {refuse(job, "denied_mode");return}
	if !((q.local ? instruction.Placement.Local : instruction.Placement.Default) in g.placement) {refuse(job, "denied_placement");return}
	if why := open_scope(job); why != "" {refuse(job, why);return}

	opened := open_inbox(job, false)
	if opened != .None && opened != .Missing {refuse(job, store_reason(opened).reason);return}
	if job.db_open {
		drone, found, ferr := inbox.find_run(&job.db, job.run_key)
		if ferr != .None {refuse(job, store_reason(ferr).reason);return}
		if found && drone != g.drone {refuse(job, "conflict");return}
		known, gerr := inbox.get(&job.db, g.drone)
		if gerr == .None {
			if known.run_key != job.run_key || known.binding != job.binding {refuse(job, "conflict");return}
			if q.delivery != .Detach {consume(job, &known);return}
			if shown := guarded(job, .Disclose); shown.reason != "" {refuse(job, shown.reason);return}
			detached(job)
			return
		}
		if gerr != .Missing {refuse(job, store_reason(gerr).reason);return}
	}
	v := guarded(job, .Start, record_intake)
	if v.reason != "" && v.reason != "indeterminate" {refuse(job, v.reason);return}
	if v.reason == "indeterminate" {
		// The acknowledgement was lost. Reopen and require the exact request.
		inbox.close(&job.db)
		job.db_open = false
		if open_inbox(job, false) != .None {refuse(job, "indeterminate");return}
	}
	record, got := inbox.get(&job.db, g.drone)
	if got != .None || record.run_key != job.run_key || record.binding != job.binding {
		refuse(job, "indeterminate")
		return
	}
	if q.delivery == .Detach {detached(job);return}
	consume(job, &record)
}

// Resume and status work from the stored request alone. Only resume may record
// a definitive denial.
@(private)
inspect :: proc(job: ^Job) {
	job.out.has_id, job.out.id = true, job.q.id
	if why := open_inbox(job, false); why != .None {
		refuse(job, why == .Missing ? "unknown_id" : store_reason(why).reason)
		return
	}
	record, got := inbox.get(&job.db, job.q.id)
	if got != .None {
		refuse(job, got == .Missing ? "unknown_id" : store_reason(got).reason)
		return
	}
	resume := job.q.command == .Resume
	problem := select_grant(job)
	// Revocation and expiry are named before the changed binding they imply.
	if problem == "" {problem = grant_current(job)}
	if problem == "" && job.binding != record.binding {problem = "stale_authorization"}
	if problem != "" {
		definitive := problem == "no_authorization" || problem == "stale_authorization" || problem == "revoked" || problem == "expired"
		if resume && definitive && (record.row.state == .Pending || record.row.state == .Claimed) {
			// The row is claimed only to record the denial, with the stored drone.
			row, decision, why := inbox.transition(&job.db, job.q.id, instruction.Event{op = .Claim, owner = 1})
			if decision == .None && why == .None {
				_, _, _ = inbox.transition(&job.db, job.q.id, instruction.Event{op = .Deny, owner = 1, fence = row.fence})
			}
		}
		refuse(job, problem)
		return
	}
	if resume && !(.Resume in job.grant.modes) {refuse(job, "denied_mode");return}
	if why := open_scope(job); why != "" {refuse(job, why);return}
	if resume {
		consume(job, &record)
		return
	}
	if record.row.state == .Completed {
		disclose(job, &record)
		if job.out.kind != .Completed {return}
		job.out.output_n = 0
	} else if v := guarded(job, .Disclose); v.reason != "" {
		refuse(job, v.reason)
		return
	}
	job.out.kind = .Status
	job.out.state = record.row.state
}

// Run one parsed request. Everything borrowed is released before return and the
// reply holds no heap memory.
execute :: proc(q: ^Request, hooks: Hooks, out: ^Reply) {
	out^ = {}
	if q.node != "" {out.reason = "placement_unavailable";return}
	if q.workflow != "" && q.workflow != WORKFLOW {out.reason = "unsupported_workflow";return}
	if hooks.runner == nil {out.reason = "no_runner";return}
	host, ok := open_dir(q.host)
	if !ok {out.reason = "host_unavailable";return}
	defer posix.close(posix.FD(host))
	identity, sound := private_dir(host)
	if !sound {out.reason = "unsafe_host";return}
	if sys_flock(host, 2 | 4) != 0 {
		out.reason = sys_errno()^ == EWOULDBLOCK ? "busy" : "host_unavailable"
		return
	}
	defer sys_flock(host, 8)
	job, err := new(Job)
	if err != .None {out.reason = "out_of_memory";return}
	defer free(job)
	job.q, job.hooks, job.out = q, hooks, out
	job.host, job.host_id = host, identity
	job.topics_fd = -1
	defer {
		if job.db_open {inbox.close(&job.db)}
		if job.board != nil {wbstore.close(job.board)}
		if job.topics_fd >= 0 {posix.close(posix.FD(job.topics_fd))}
	}
	if q.command == .Submit {submit(job)} else {inspect(job)}
}

@(private)
interrupt_flag: i32

@(private)
on_signal :: proc "c" (sig: posix.Signal) {
	intrinsics.atomic_store(&interrupt_flag, 1)
}

// args are the arguments after `send`.
process_main :: proc(args: []string, ctx: rawptr, runner: workcli.Literal_Runner) -> int {
	ignore := posix.SIG_IGN
	posix.signal(.SIGPIPE, cast(proc "c" (posix.Signal))ignore)
	if len(args) == 1 && (args[0] == "--help" || args[0] == "-h") {
		return write_fd(1, HELP) ? 0 : 1
	}
	q, ok := parse(args)
	if !ok {
		_ = write_fd(2, "noko: usage: invalid send arguments\nTry: noko send --help\n")
		return 2
	}
	posix.signal(.SIGINT, on_signal)
	posix.signal(.SIGTERM, on_signal)
	reply := new(Reply)
	defer free(reply)
	execute(&q, Hooks{ctx = ctx, runner = runner}, reply)
	out := strings.builder_make()
	err := strings.builder_make()
	defer strings.builder_destroy(&out)
	defer strings.builder_destroy(&err)
	code := render(reply, q.format, &out, &err)
	if !write_fd(1, strings.to_string(out)) || !write_fd(2, strings.to_string(err)) {
		_ = write_fd(2, "noko: error: writing the result failed\n")
		return 1
	}
	return code
}
