package workboard

// Local specialist delegation. A delegated task is an ordinary managed task
// whose signed entries also carry a Delegation block. The same signed log,
// per-task machine and load replay own the leases, so no second board, lease
// file or writer exists. This file is pure. Trusted time and topic policy
// facts arrive as values from the guarded store entry.

import "core:crypto/sha2"
import "core:slice"

MAX_NAME :: 32
MAX_TTL :: 600
// The only operation a delegated run can execute.
OPERATION_VERSION :: "noko.literal.v1"
DELEGATED_MAGIC :: "NKWHREQ2"

Route :: enum u8 {
	None,
	Delegate,
	Renew,
	Run,
	Handover,
	Release,
	Resume,
	Retry,
	Answer,
	Cancel,
	Accept,
	Reject,
	Supersede,
	Reopen,
	// Local Drone proposal resolution. It is never carried in a signed envelope
	// and stays after Reopen so earlier ordinals and handover bounds hold.
	Approve,
}

// A pending proposal older than this can no longer be resolved.
PROPOSAL_EXPIRY_SECONDS :: i64(24 * 60 * 60)
MAX_PROPOSAL_ID :: 128

Proposal_Status :: enum u8 {
	Pending,
	Approved,
	Rejected,
	Expired,
}

Proposal_Decision :: enum u8 {
	Approve,
	Reject,
}

Proposal_Error :: enum u8 {
	None,
	Not_Found,
	Already_Decided,
	Expired,
	Invalid_Proposal,
	Busy,
	Corrupt,
	Unsafe_Store,
	IO,
	Out_Of_Memory,
}

Proposal_Record :: struct {
	status:         Proposal_Status,
	created_at:     i64,
	decided_at:     i64,
	has_decided_at: bool,
}

// What a resolution may do. Only an approval issues a token and a continuation.
Proposal_Outcome :: struct {
	err:                  Proposal_Error,
	next_status:          Proposal_Status,
	enqueue_continuation: bool,
	issue_token:          bool,
	decided_at:           i64,
}

// ASCII letters, digits and - _ . : only. A leading -- is an option spelling.
proposal_id_valid :: proc(id: string) -> bool {
	if len(id) < 1 || len(id) > MAX_PROPOSAL_ID {return false}
	if len(id) >= 2 && id[0] == '-' && id[1] == '-' {return false}
	for c in transmute([]u8)id {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-', '_', '.', ':':
		case:
			return false
		}
	}
	return true
}

// Total single resolution decision. The caller supplies the stored row and time.
proposal_decide :: proc(found: bool, record: Proposal_Record, decision: Proposal_Decision, now_sec: i64) -> Proposal_Outcome {
	if !found {return {err = .Not_Found}}
	if record.status != .Pending {return {err = .Already_Decided, next_status = record.status}}
	// Unsigned wrapping subtraction is the exact difference once now is later.
	if now_sec >= record.created_at && u64(now_sec) - u64(record.created_at) >= u64(PROPOSAL_EXPIRY_SECONDS) {
		return {err = .Expired, next_status = .Expired, decided_at = now_sec}
	}
	switch decision {
	case .Approve:
		return {next_status = .Approved, enqueue_continuation = true, issue_token = true, decided_at = now_sec}
	case .Reject:
		return {next_status = .Rejected, decided_at = now_sec}
	}
	return {err = .Invalid_Proposal}
}

Choice :: enum u8 {
	None,
	Continue,
	Stop,
}

Choices :: bit_set[Choice;u8]

// A specialist name stored inline.
Name :: struct {
	n:     u8,
	bytes: [MAX_NAME]u8,
}

// Every field is covered by the signature.
Delegation :: struct {
	present:        bool,
	route:          Route,
	id:             [16]u8, // request identity used for exact repeats
	bot:            u64,
	topic_device:   u64,
	topic_inode:    u64,
	policy:         u64,
	edit_version:   u64,
	owner:          Key,
	name:           Name,
	epoch:          u64, // lease epoch the signer observed on this task
	prior_deadline: u64, // deadline the signer observed, zero if none
	deadline:       u64, // requested lease deadline, zero if no new lease
	snapshot:       Digest,
	question_id:    u64,
	choices:        Choices,
	choice:         Choice,
}

// Policy facts read from the bound topic instance under its shared lock.
Policy_Facts :: struct {
	device, inode, bot, revision: u64,
	active:                       bool,
}

name_make :: proc(text: string) -> (n: Name, ok: bool) {
	if len(text) < 1 || len(text) > MAX_NAME || text[0] < 'a' || text[0] > 'z' {return {}, false}
	for c in transmute([]u8)text {
		if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-') {return {}, false}
	}
	n.n = u8(len(text))
	copy(n.bytes[:], text)
	return n, true
}

name_string :: proc(n: ^Name) -> string {
	return string(n.bytes[:n.n])
}

route_action :: proc "contextless" (r: Route) -> Action {
	switch r {
	case .None: return .None
	case .Delegate: return .Assign
	case .Renew: return .Renew
	case .Run: return .Deliver
	case .Handover: return .Suspend
	case .Release: return .Release
	case .Resume, .Supersede: return .Supersede
	case .Retry: return .Retry
	case .Answer: return .Answer
	case .Cancel: return .Cancel
	case .Accept: return .Accept
	case .Reject: return .Reject
	case .Reopen: return .Reopen
	case .Approve: return .None
	}
	return .None
}

// Routes that issue a new lease, epoch and deadline.
@(private)
new_lease :: proc(d: ^Delegation) -> bool {
	#partial switch d.route {
	case .Delegate, .Resume, .Retry, .Supersede, .Reopen: return true
	case .Answer: return d.choice == .Continue
	}
	return false
}

// Live means strictly before the deadline.
lease_live :: proc(m: ^Managed, at: u64) -> bool {
	when MUTANT == "lease_inclusive" {
		return m.phase == .Active && at <= m.deadline
	} else {
		return m.phase == .Active && at < m.deadline
	}
}

// Highest epoch issued to one scoped name. Names are scoped by topic.
name_epoch :: proc(h: ^Handover, topic: Topic_ID, name: Name) -> (high: u64) {
	for &m in h.tasks {
		if m.delegated && m.topic == topic && m.name == name {high = max(high, m.epoch)}
	}
	return
}

@(private)
name_busy :: proc(h: ^Handover, topic: Topic_ID, name: Name, task: Task_ID, at: u64) -> bool {
	when MUTANT == "lease_name" {
		return false
	} else {
		for &m in h.tasks {
			if m.delegated && m.task != task && m.topic == topic && m.name == name && lease_live(&m, at) {return true}
		}
		return false
	}
}

// Every lease rule that lives in the history. Apply and load replay both call
// it before machine_step, so a stored entry is checked the same way.
@(private)
scope_check :: proc(h: ^Handover, prior: []Entry, m: ^Managed, have: bool, req: ^Request, at: u64) -> Reason {
	d := &req.delegation
	if !d.present {
		if have && m.delegated {return .Managed_Task}
		if req.action > .Reopen {return .Invalid}
		return .None
	}
	if have && !m.delegated {return .Managed_Task}
	if d.route == .None || route_action(d.route) != req.action {return .Invalid}
	if d.name.n == 0 || d.bot == 0 || d.topic_device == 0 || d.topic_inode == 0 || d.policy == 0 || d.id == ([16]u8{}) {return .Invalid}
	if at == 0 {return .Invalid}
	if at < h.last_at {return .Clock_Regressed}
	// The first delegation of a topic binds its policy instance and MainBot.
	for &e in prior {
		p := &e.req.delegation
		if !p.present || e.req.topic != req.topic {continue}
		if p.bot != d.bot || p.topic_device != d.topic_device || p.topic_inode != d.topic_inode {return .Foreign_Store}
		break
	}
	if !have {
		if d.route != .Delegate {return .Illegal_Transition}
		if d.owner != req.actor {return .Not_Authorized}
		if d.epoch != 0 || d.prior_deadline != 0 {return .Stale_Lease}
	} else {
		if d.route == .Delegate {return .Illegal_Transition}
		when MUTANT != "lease_owner" {
			if d.owner != m.owner {return .Not_Authorized}
		}
		if d.name != m.name {return .Scope_Mismatch}
		when MUTANT != "lease_epoch" {
			if d.epoch != m.epoch {return .Stale_Lease}
		}
		if d.prior_deadline != m.deadline {return .Stale_Lease}
		if d.route != .Supersede && d.route != .Reopen {
			when MUTANT != "lease_snapshot" {
				if d.snapshot != m.snapshot {return .Stale_Lease}
			}
		}
		#partial switch d.route {
		case .Renew, .Run, .Handover, .Retry, .Accept, .Reject:
			// A changed policy requires an explicit owner replacement first.
			if d.policy != m.policy {return .Stale_Policy}
		}
		#partial switch d.route {
		case .Renew, .Run, .Handover, .Release:
			if m.phase != .Active {return .Illegal_Transition}
			if !lease_live(m, at) {return .Lease_Expired}
		case .Resume:
			if m.phase != .Interrupted && !(m.phase == .Active && !lease_live(m, at)) {return .Not_Interrupted}
		}
	}
	switch {
	case new_lease(d):
		if at > max(u64) - MAX_TTL || d.deadline <= at || d.deadline > at + MAX_TTL {return .Invalid}
		if name_busy(h, req.topic, d.name, req.task, at) {return .Name_Busy}
		if name_epoch(h, req.topic, d.name) == max(u64) {return .Overflow}
	case d.route == .Renew:
		if at > max(u64) - MAX_TTL || d.deadline <= m.deadline || d.deadline > at + MAX_TTL {return .Invalid}
	case:
		if d.deadline != 0 {return .Invalid}
	}
	return .None
}

// Record the lease facts of an accepted entry. `m` already holds the result of
// machine_step and `high` is the name high water from before this entry.
@(private)
scope_commit :: proc(m: ^Managed, req: ^Request, seq, at, high: u64) {
	d := &req.delegation
	if d.route == .Delegate {
		m.delegated = true
		m.topic, m.name = req.topic, d.name
		m.bot, m.topic_device, m.topic_inode = d.bot, d.topic_device, d.topic_inode
		m.input_seq = seq
		m.base, m.snapshot = d.snapshot, d.snapshot
	}
	if new_lease(d) {
		m.epoch = high + 1
		m.deadline = d.deadline
		m.policy = d.policy
		m.question_seq = 0
	}
	#partial switch d.route {
	case .Supersede, .Reopen:
		m.base, m.snapshot = d.snapshot, d.snapshot
	case .Renew:
		m.deadline = d.deadline
	case .Run, .Release, .Cancel:
		m.deadline = 0
		m.question_seq = 0
	case .Handover:
		m.deadline = 0
		m.question_seq = seq
	case .Answer:
		if d.choice == .Continue {
			m.snapshot = answer_snapshot(m.snapshot, d.choice, req.payload)
		} else {
			m.deadline = 0
		}
		m.question_seq = 0
	}
}

sha256 :: proc(data: []u8) -> (d: Digest) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	sha2.final(&ctx, d[:])
	return
}

@(private)
answer_snapshot :: proc(prior: Digest, choice: Choice, text: []u8) -> (d: Digest) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	c := Canon{hash = &ctx}
	before := prior
	canon_text(&c, "NKANSW1")
	canon_bytes(&c, before[:])
	canon_u8(&c, u8(choice))
	put_blob(&c, text)
	sha2.final(&ctx, d[:])
	return
}

snapshot_digest :: proc(input: []u8, predecessors: Digest) -> (d: Digest) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	c := Canon{hash = &ctx}
	pre := predecessors
	canon_text(&c, "NKSNAP1")
	put_blob(&c, input)
	canon_text(&c, OPERATION_VERSION)
	canon_bytes(&c, pre[:])
	sha2.final(&ctx, d[:])
	return
}

// Incoming links are prerequisites. The whole reachable graph must be Done
// tasks of the same topic with verified accepted delivery.
predecessors :: proc(s: ^State, task: Task_ID) -> (d: Digest, why: Reason) {
	ti := find_task(s, task)
	if ti < 0 {return {}, .Missing_Task}
	topic := s.tasks[ti].topic
	seen := make([dynamic]Task_ID, 0, 16, context.temp_allocator)
	defer delete(seen)
	at := 0
	current := task
	for {
		for l in s.links {
			if l.to != current {continue}
			if l.from == task {return {}, .Bad_Predecessor}
			if !slice.contains(seen[:], l.from) {
				if len(seen) >= MAX_ROWS {return {}, .Bad_Predecessor}
				if _, err := append(&seen, l.from); err != .None {return {}, .Out_Of_Memory}
			}
		}
		if at >= len(seen) {break}
		current = seen[at]
		at += 1
	}
	slice.sort(seen[:])
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	c := Canon{hash = &ctx}
	canon_text(&c, "NKPRED1")
	for id in seen {
		i := find_task(s, id)
		if i < 0 || s.tasks[i].topic != topic || s.tasks[i].status != .Done {return {}, .Bad_Predecessor}
		mi := managed_index(&s.handover, id)
		if mi < 0 {return {}, .Bad_Predecessor}
		m := s.handover.tasks[mi]
		if m.phase != .Accepted || !delivery_verified(&s.handover, &m) {return {}, .Bad_Predecessor}
		put_le(&c, u64(id))
		put_le(&c, m.attempt)
		canon_bytes(&c, m.delivery[:])
		canon_bytes(&c, m.head[:])
	}
	sha2.final(&ctx, d[:])
	return d, .None
}

// The typed input saved at delegation. Borrowed from the state.
delegation_input :: proc(s: ^State, task: Task_ID) -> (input: []u8, ok: bool) {
	i := managed_index(&s.handover, task)
	if i < 0 {return nil, false}
	m := s.handover.tasks[i]
	if !m.delegated || m.input_seq == 0 || m.input_seq > u64(len(s.handover.log)) {return nil, false}
	return s.handover.log[m.input_seq - 1].req.payload, true
}

// Current snapshot of one stored input against the current dependency graph.
current_snapshot :: proc(s: ^State, task: Task_ID) -> (d: Digest, why: Reason) {
	input, ok := delegation_input(s, task)
	if !ok {return {}, .Missing_Task}
	pre := predecessors(s, task) or_return
	return snapshot_digest(input, pre), .None
}

@(private)
graph_check :: proc(s: ^State, req: ^Request) -> Reason {
	d := &req.delegation
	#partial switch d.route {
	case .Delegate:
		pre := predecessors(s, req.task) or_return
		if len(req.payload) == 0 || !text_valid(string(req.payload)) {return .Invalid_Text}
		if d.snapshot != snapshot_digest(req.payload, pre) {return .Stale_Lease}
	case .Supersede, .Reopen:
		now := current_snapshot(s, req.task) or_return
		if d.snapshot != now {return .Stale_Lease}
	case .Resume, .Run, .Accept, .Retry, .Answer:
		if d.route == .Answer && d.choice != .Continue {return .None}
		now := current_snapshot(s, req.task) or_return
		m := s.handover.tasks[managed_index(&s.handover, req.task)]
		// A plain condition keeps both locals used in the mutant build.
		if MUTANT != "lease_snapshot" && now != m.base {return .Bad_Predecessor}
	}
	return .None
}

@(private)
request_digest :: proc(req: ^Request) -> (d: Digest) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	c := Canon{hash = &ctx}
	request_emit(&c, req)
	sha2.final(&ctx, d[:])
	return
}

// The exact committed receipt of a repeated request identity, if any.
@(private)
repeated :: proc(s: ^State, req: ^Request, sig: Signature) -> (r: Result, found: bool) {
	when MUTANT == "lease_duplicate" {
		return {}, false
	} else {
		for &e in s.handover.log {
			p := &e.req.delegation
			if !p.present || e.req.topic != req.topic || p.id != req.delegation.id {continue}
			found = true
			r.version = s.version
			// Streamed digests of both complete requests: two refused
			// encodings can never compare equal.
			if request_digest(&e.req) != request_digest(req) || e.sig != sig {
				r.reason = .Conflict
				return
			}
			r.replayed = true
			r.version = e.req.version + 1
			r.task = e.req.task
			r.revision = e.req.revision + 1
			return
		}
		return
	}
}

// Apply one signed delegated request. `at` is the trusted second sampled under
// the writer lock and `policy` the facts read under the topic lock. A repeat of
// a committed request returns its receipt with replayed set and no new rights.
delegation_apply :: proc(s: ^State, expected_version: u64, req: Request, sig: Signature, at: u64, policy: Policy_Facts) -> (r: Result) {
	r.version = s.version
	context.allocator = s.allocator
	req_copy := req
	d := &req_copy.delegation
	if !d.present {r.reason = .Invalid;return}
	if !signature_ok(&req_copy, sig) {r.reason = .Bad_Signature;return}
	if d.topic_device != policy.device || d.topic_inode != policy.inode || d.bot != policy.bot {r.reason = .Foreign_Store;return}
	if s.handover.device == 0 || req.device != s.handover.device || req.inode != s.handover.inode || (s.handover.bound && req.nonce != s.handover.nonce) {
		r.reason = .Foreign_Store
		return
	}
	if old, found := repeated(s, &req_copy, sig); found {return old}
	if d.policy != policy.revision {r.reason = .Stale_Policy;return}
	revoking := d.route == .Release || d.route == .Cancel || (d.route == .Answer && d.choice == .Stop)
	if !policy.active && !revoking {r.reason = .Inactive_Policy;return}
	ti := find_task(s, req.task)
	if ti < 0 {r.reason = .Missing_Task;return}
	if d.edit_version != s.tasks[ti].edit_version {r.reason = .Stale_Revision;return}
	r = apply_signed(s, expected_version, req, sig, at)
	return
}
