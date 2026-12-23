package workboard

// R5 task handover. One signed history per board is the only source of truth.
// The per-task rights, generation, attempt and phase are derived from that
// history by one step procedure, used by the production apply and by load
// validation alike. No clock, filesystem or host import lives here. Signature
// and payload checks happen inside the decision, so no caller can supply a
// verification result.

import "core:crypto/ed25519"
import "core:crypto/sha2"
import "core:mem"

Key :: [32]u8
Digest :: [32]u8
Signature :: [64]u8

MAX_HISTORY :: 4096
REQUEST_MAGIC :: "NKWHREQ1"

Action :: enum u8 {
	None,
	Assign,
	Deliver,
	Reject,
	Retry,
	Supersede,
	Accept,
	Reopen,
	// Delegated tasks only. See delegation.odin.
	Renew,
	Suspend,
	Answer,
	Release,
	Cancel,
}

Phase :: enum u8 {
	Active,
	Pending,
	Returned,
	Accepted,
	Suspended, // waiting for the owner to answer
	Interrupted, // released, lease rights retired
	Cancelled,
}

// Every field below is covered by the signature. Payload and finding are
// borrowed by a request and copied into an Entry when it is committed.
Request :: struct {
	action:     Action,
	topic:      Topic_ID,
	task:       Task_ID,
	actor:      Key,
	nonce:      [16]u8,
	device:     u64,
	inode:      u64,
	version:    u64,
	revision:   u64,
	content:    Digest,
	generation: u64,
	attempt:    u64,
	prev:       Digest,
	worker:     Key,
	reviewer:   Key,
	ref_seq:    u64,
	ref:        Digest,
	payload:    []u8,
	finding:    string,
	delegation: Delegation,
}

Entry :: struct {
	req: Request,
	sig: Signature,
	at:  u64, // trusted commit second of a delegated entry, else zero
	id:  Digest, // SHA-256 over the canonical request, signature and any second
}

Managed :: struct {
	task:       Task_ID,
	owner:      Key,
	worker:     Key,
	reviewer:   Key,
	generation: u64,
	attempt:    u64,
	phase:      Phase,
	head:       Digest, // id of the last entry for this task
	delivery:   Digest, // evidence id of the current delivery, zero if none
	finding:    u64, // sequence of the last rejection
	// Set only for delegated tasks.
	delegated:    bool,
	topic:        Topic_ID,
	name:         Name,
	epoch:        u64,
	deadline:     u64,
	policy:       u64,
	bot:          u64,
	topic_device: u64,
	topic_inode:  u64,
	input_seq:    u64,
	question_seq: u64,
	question_id:  u64,
	choices:      Choices,
	base:         Digest, // input, operation and predecessors
	snapshot:     Digest, // base plus bound answers
}

Handover :: struct {
	bound:        bool,
	nonce:        [16]u8,
	device:       u64, // identity of the open directory, checked by the store
	inode:        u64,
	next_attempt: u64,
	last_at:      u64, // latest committed trusted second
	log:         [dynamic]Entry,
	tasks:        [dynamic]Managed, // ascending by task, derived from log
	sessions:     [dynamic]Session_Entry, // signed session history, oldest first
}

handover_release :: proc(h: ^Handover, allocator: mem.Allocator) {
	for &e in h.log {entry_release(&e, allocator)}
	delete(h.log)
	delete(h.tasks)
	for &e in h.sessions {session_entry_release(&e, allocator)}
	delete(h.sessions)
	h^ = {}
}

handover_clone :: proc(src, dst: ^Handover, allocator: mem.Allocator) -> bool {
	dst^ = {}
	dst.bound, dst.nonce, dst.device, dst.inode, dst.next_attempt = src.bound, src.nonce, src.device, src.inode, src.next_attempt
	dst.last_at = src.last_at
	context.allocator = allocator
	reserve(&dst.log, len(src.log))
	for e in src.log {
		c, ok := entry_make(e.req, e.sig, allocator, e.at)
		if !ok {
			handover_release(dst, allocator)
			return false
		}
		append(&dst.log, c)
	}
	_, err := append(&dst.tasks, ..src.tasks[:])
	if err != .None {
		handover_release(dst, allocator)
		return false
	}
	reserve(&dst.sessions, len(src.sessions))
	for e in src.sessions {
		c, ok := session_entry_make(e.intent, e.sig, e.at, allocator)
		if !ok {
			handover_release(dst, allocator)
			return false
		}
		append(&dst.sessions, c)
	}
	return true
}

entry_release :: proc(e: ^Entry, allocator: mem.Allocator) {
	if len(e.req.payload) > 0 {delete(e.req.payload, allocator)}
	if len(e.req.finding) > 0 {delete(e.req.finding, allocator)}
	e^ = {}
}

// Copy the borrowed parts of a request into allocator-owned memory.
entry_make :: proc(req: Request, sig: Signature, allocator: mem.Allocator, at: u64 = 0) -> (e: Entry, ok: bool) {
	e.req = req
	e.sig = sig
	e.at = at
	e.req.payload = nil
	e.req.finding = ""
	if len(req.payload) > 0 {
		b, err := mem.alloc_bytes(len(req.payload), 1, allocator)
		if err != .None {return {}, false}
		copy(b, req.payload)
		e.req.payload = b
	}
	if len(req.finding) > 0 {
		f, err := clone_string(req.finding, allocator)
		if err != .None {
			if len(e.req.payload) > 0 {delete(e.req.payload, allocator)}
			return {}, false
		}
		e.req.finding = f
	}
	e.id = entry_id(&e.req, e.sig, at)
	return e, true
}

// ---- canonical bytes -------------------------------------------------------

@(private)
put_le :: proc(out: ^[dynamic]u8, v: u64) {
	for i in 0 ..< 8 {append(out, u8(v >> (8 * u64(i))))}
}

@(private)
put_blob :: proc(out: ^[dynamic]u8, b: []u8) {
	n := u32(len(b))
	for i in 0 ..< 4 {append(out, u8(n >> (8 * u32(i))))}
	append(out, ..b)
}

// Length-delimited, versioned and unambiguous bytes that a signer signs.
request_canonical :: proc(req: ^Request, allocator := context.allocator) -> []u8 {
	out := make([dynamic]u8, 0, 512 + len(req.payload) + len(req.finding), allocator)
	append(&out, req.delegation.present ? DELEGATED_MAGIC : REQUEST_MAGIC)
	append(&out, u8(req.action))
	t := req.topic
	append(&out, t.n)
	append(&out, ..t.bytes[:t.n])
	put_le(&out, u64(req.task))
	append(&out, ..req.actor[:])
	append(&out, ..req.nonce[:])
	put_le(&out, req.device)
	put_le(&out, req.inode)
	put_le(&out, req.version)
	put_le(&out, req.revision)
	append(&out, ..req.content[:])
	put_le(&out, req.generation)
	put_le(&out, req.attempt)
	append(&out, ..req.prev[:])
	append(&out, ..req.worker[:])
	append(&out, ..req.reviewer[:])
	put_le(&out, req.ref_seq)
	append(&out, ..req.ref[:])
	put_blob(&out, req.payload)
	put_blob(&out, transmute([]u8)req.finding)
	if d := &req.delegation; d.present {
		append(&out, u8(d.route))
		append(&out, ..d.id[:])
		put_le(&out, d.bot)
		put_le(&out, d.topic_device)
		put_le(&out, d.topic_inode)
		put_le(&out, d.policy)
		put_le(&out, d.edit_version)
		append(&out, ..d.owner[:])
		append(&out, d.name.n)
		append(&out, ..d.name.bytes[:d.name.n])
		put_le(&out, d.epoch)
		put_le(&out, d.prior_deadline)
		put_le(&out, d.deadline)
		append(&out, ..d.snapshot[:])
		put_le(&out, d.question_id)
		append(&out, transmute(u8)d.choices, u8(d.choice))
	}
	return out[:]
}

@(private)
Cursor :: struct {
	data: []u8,
	at:   int,
	bad:  bool,
}

@(private)
cur_take :: proc(c: ^Cursor, n: int) -> []u8 {
	if c.bad || n < 0 || n > len(c.data) - c.at {
		c.bad = true
		return nil
	}
	out := c.data[c.at:c.at + n]
	c.at += n
	return out
}

@(private)
cur_u64 :: proc(c: ^Cursor) -> u64 {
	b := cur_take(c, 8)
	if b == nil {return 0}
	v: u64
	for i in 0 ..< 8 {v |= u64(b[i]) << (8 * u64(i))}
	return v
}

@(private)
cur_fixed :: proc(c: ^Cursor, dst: []u8) {
	b := cur_take(c, len(dst))
	if b != nil {copy(dst, b)}
}

// Strict inverse of request_canonical. The result borrows payload and finding
// from the input. Re-encoding must reproduce the input byte for byte.
request_parse :: proc(data: []u8) -> (req: Request, ok: bool) {
	c := Cursor{data = data}
	magic := cur_take(&c, len(REQUEST_MAGIC))
	if magic == nil {return {}, false}
	delegated := string(magic) == DELEGATED_MAGIC
	if !delegated && string(magic) != REQUEST_MAGIC {return {}, false}
	a := cur_take(&c, 1)
	last := delegated ? u8(Action.Cancel) : u8(Action.Reopen)
	if a == nil || a[0] == 0 || a[0] > last {return {}, false}
	req.action = Action(a[0])
	n := cur_take(&c, 1)
	if n == nil {return {}, false}
	tb := cur_take(&c, int(n[0]))
	if tb == nil && n[0] != 0 {return {}, false}
	topic, tok := topic_make(string(tb))
	if !tok {return {}, false}
	req.topic = topic
	req.task = Task_ID(cur_u64(&c))
	cur_fixed(&c, req.actor[:])
	cur_fixed(&c, req.nonce[:])
	req.device = cur_u64(&c)
	req.inode = cur_u64(&c)
	req.version = cur_u64(&c)
	req.revision = cur_u64(&c)
	cur_fixed(&c, req.content[:])
	req.generation = cur_u64(&c)
	req.attempt = cur_u64(&c)
	cur_fixed(&c, req.prev[:])
	cur_fixed(&c, req.worker[:])
	cur_fixed(&c, req.reviewer[:])
	req.ref_seq = cur_u64(&c)
	cur_fixed(&c, req.ref[:])
	for part in 0 ..< 2 {
		lb := cur_take(&c, 4)
		if lb == nil {return {}, false}
		l := int(u32(lb[0]) | u32(lb[1]) << 8 | u32(lb[2]) << 16 | u32(lb[3]) << 24)
		if l > MAX_TEXT {return {}, false}
		body := cur_take(&c, l)
		if c.bad {return {}, false}
		if part == 0 {req.payload = body} else {req.finding = string(body)}
	}
	if delegated && !delegation_parse(&c, &req.delegation) {return {}, false}
	if c.bad || c.at != len(data) {return {}, false}
	return req, true
}

@(private)
delegation_parse :: proc(c: ^Cursor, d: ^Delegation) -> bool {
	d.present = true
	route := cur_take(c, 1)
	if route == nil || route[0] == 0 || route[0] > u8(Route.Reopen) {return false}
	d.route = Route(route[0])
	cur_fixed(c, d.id[:])
	d.bot = cur_u64(c)
	d.topic_device = cur_u64(c)
	d.topic_inode = cur_u64(c)
	d.policy = cur_u64(c)
	d.edit_version = cur_u64(c)
	cur_fixed(c, d.owner[:])
	n := cur_take(c, 1)
	if n == nil {return false}
	text := cur_take(c, int(n[0]))
	if text == nil {return false}
	name, ok := name_make(string(text))
	if !ok {return false}
	d.name = name
	d.epoch = cur_u64(c)
	d.prior_deadline = cur_u64(c)
	d.deadline = cur_u64(c)
	cur_fixed(c, d.snapshot[:])
	d.question_id = cur_u64(c)
	tail := cur_take(c, 2)
	if tail == nil || tail[1] > u8(Choice.Stop) || tail[0] & ~u8(0b110) != 0 {return false}
	d.choices = transmute(Choices)tail[0]
	d.choice = Choice(tail[1])
	return true
}

entry_id :: proc(req: ^Request, sig: Signature, at: u64 = 0) -> (id: Digest) {
	canon := request_canonical(req, context.temp_allocator)
	defer delete(canon, context.temp_allocator)
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, canon)
	sig_copy := sig
	sha2.update(&ctx, sig_copy[:])
	if req.delegation.present {
		stamp: [8]u8
		for i in 0 ..< 8 {stamp[i] = u8(at >> (8 * u64(i)))}
		sha2.update(&ctx, stamp[:])
	}
	sha2.final(&ctx, id[:])
	return
}

// Digest of the task fields a signer sees. Any visible edit changes it.
task_content :: proc(t: ^Task) -> (d: Digest) {
	buf := make([dynamic]u8, 0, 128 + len(t.title), context.temp_allocator)
	defer delete(buf)
	put_le(&buf, u64(t.id))
	topic := t.topic
	append(&buf, topic.n)
	append(&buf, ..topic.bytes[:topic.n])
	append(&buf, u8(t.kind), u8(t.status))
	put_le(&buf, t.revision)
	put_le(&buf, t.edit_version)
	put_blob(&buf, transmute([]u8)t.title)
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, buf[:])
	sha2.final(&ctx, d[:])
	return
}

signature_ok :: proc(req: ^Request, sig: Signature) -> bool {
	pub: ed25519.Public_Key
	actor := req.actor
	if !ed25519.public_key_set_bytes(&pub, actor[:]) {return false}
	canon := request_canonical(req, context.temp_allocator)
	defer delete(canon, context.temp_allocator)
	s := sig
	return ed25519.verify(&pub, canon, s[:])
}

// ---- derived state ---------------------------------------------------------

managed_index :: proc(h: ^Handover, id: Task_ID) -> int {
	for m, i in h.tasks {
		if m.task == id {return i}
	}
	return -1
}

is_managed :: proc(s: ^State, id: Task_ID) -> bool {
	return managed_index(&s.handover, id) >= 0
}

@(private)
distinct_keys :: proc(a, b, c: Key) -> bool {
	return a != b && a != c && b != c
}

@(private)
zero_key :: proc(k: Key) -> bool {
	return k == Key{}
}

// The status a phase requires.
phase_status :: proc(p: Phase) -> Status {
	switch p {
	case .Active: return .In_Progress
	case .Pending: return .Pending_Review
	case .Returned: return .Todo
	case .Accepted: return .Done
	case .Suspended: return .Waiting_User
	case .Interrupted: return .Blocked
	case .Cancelled: return .Cancelled
	}
	return .Todo
}

// One step of the per-task machine. It checks the role, state and every fence
// that lives in the history and mutates only `m` and `next_attempt` on
// success. `have` is false for the first assignment. `delivery_ok` reports
// that the current delivery evidence was found and verified by the caller.
@(private)
machine_step :: proc(m: ^Managed, have: bool, req: ^Request, seq: u64, delivery_ok: bool, next_attempt: ^u64) -> Reason {
	if req.action == .Assign {
		if have {return .Illegal_Transition}
		if req.generation != 0 || req.attempt != 0 || req.prev != (Digest{}) {return .Stale_Generation}
		if !distinct_keys(req.actor, req.worker, req.reviewer) || zero_key(req.worker) || zero_key(req.reviewer) {return .Not_Authorized}
		if next_attempt^ == max(u64) {return .Overflow}
		m^ = Managed {
			task       = req.task,
			owner      = req.actor,
			worker     = req.worker,
			reviewer   = req.reviewer,
			generation = 1,
			attempt    = next_attempt^,
			phase      = .Active,
		}
		next_attempt^ += 1
		return .None
	}
	if !have {return .Illegal_Transition}
	if req.generation != m.generation {return .Stale_Generation}
	if req.attempt != m.attempt {return .Stale_Attempt}
	if req.prev != m.head {return .Stale_History}
	switch req.action {
	case .None, .Assign: return .Invalid
	case .Deliver:
		if req.actor != m.worker {return .Not_Authorized}
		if m.phase != .Active {return .Illegal_Transition}
		if len(req.payload) == 0 || len(req.payload) > MAX_TEXT {return .Bad_Evidence}
		m.phase = .Pending
		m.delivery = {}
	case .Reject:
		if req.actor != m.reviewer {return .Not_Authorized}
		if m.phase != .Pending {return .Illegal_Transition}
		if req.ref != m.delivery || !delivery_ok {return .Bad_Evidence}
		if !text_valid(req.finding) {return .Invalid_Text}
		m.phase = .Returned
		m.finding = seq
	case .Retry:
		if req.actor != m.worker {return .Not_Authorized}
		if m.phase != .Returned {return .Illegal_Transition}
		if req.ref_seq != m.finding || m.finding == 0 {return .Stale_History}
		if m.generation == max(u64) || next_attempt^ == max(u64) {return .Overflow}
		m.generation += 1
		m.attempt = next_attempt^
		next_attempt^ += 1
		m.phase = .Active
		m.delivery = {}
		m.finding = 0
	case .Supersede:
		if req.actor != m.owner {return .Not_Authorized}
		if m.phase == .Accepted {return .Illegal_Transition}
		if .Cancelled == m.phase {return .Illegal_Transition}
		if !distinct_keys(m.owner, req.worker, req.reviewer) || zero_key(req.worker) || zero_key(req.reviewer) {return .Not_Authorized}
		if m.generation == max(u64) || next_attempt^ == max(u64) {return .Overflow}
		m.worker, m.reviewer = req.worker, req.reviewer
		m.generation += 1
		m.attempt = next_attempt^
		next_attempt^ += 1
		m.phase = .Active
		m.delivery = {}
		m.finding = 0
	case .Accept:
		if req.actor != m.reviewer {return .Not_Authorized}
		if m.phase != .Pending {return .Illegal_Transition}
		if req.ref != m.delivery || !delivery_ok {return .Bad_Evidence}
		m.phase = .Accepted
	case .Reopen:
		if req.actor != m.owner {return .Not_Authorized}
		if m.phase != .Accepted {return .Illegal_Transition}
		if !distinct_keys(m.owner, req.worker, req.reviewer) || zero_key(req.worker) || zero_key(req.reviewer) {return .Not_Authorized}
		if m.generation == max(u64) || next_attempt^ == max(u64) {return .Overflow}
		m.worker, m.reviewer = req.worker, req.reviewer
		m.generation += 1
		m.attempt = next_attempt^
		next_attempt^ += 1
		m.phase = .Active
		m.delivery = {}
		m.finding = 0
	case .Renew:
		if m.worker != req.actor {return .Not_Authorized}
		if .Active != m.phase {return .Illegal_Transition}
	case .Suspend:
		d := &req.delegation
		if m.worker != req.actor {return .Not_Authorized}
		if .Active != m.phase {return .Illegal_Transition}
		if d.question_id == 0 || d.choices == {} || !text_valid(string(req.payload)) {return .Invalid_Text}
		m.phase = .Suspended
		m.question_id = d.question_id
		m.choices = d.choices
	case .Release:
		if m.worker != req.actor {return .Not_Authorized}
		if .Active != m.phase {return .Illegal_Transition}
		m.phase = .Interrupted
	case .Answer:
		d := &req.delegation
		if m.owner != req.actor {return .Not_Authorized}
		when MUTANT != "lease_double_answer" {
			if m.phase != .Suspended {return .Illegal_Transition}
		}
		if d.question_id != m.question_id || d.choice not_in m.choices {return .Stale_History}
		if d.choice == .Stop {
			m.phase = .Cancelled
		} else {
			if m.generation == max(u64) || next_attempt^ == max(u64) {return .Overflow}
			m.generation = m.generation + 1
			m.attempt = next_attempt^
			next_attempt^ = next_attempt^ + 1
			m.phase = .Active
		}
	case .Cancel:
		if m.owner != req.actor {return .Not_Authorized}
		if .Accepted == m.phase || .Returned == m.phase || .Cancelled == m.phase {return .Illegal_Transition}
		m.phase = .Cancelled
		m.delivery = Digest{}
	}
	return .None
}

// Check that the delivery named by `m` is in the log, signed, bound to the
// same scope and attempt, and that its stored bytes still hash to its id.
@(private)
delivery_verified :: proc(h: ^Handover, m: ^Managed) -> bool {
	if m.delivery == (Digest{}) {return false}
	for &e in h.log {
		if e.id != m.delivery {continue}
		r := &e.req
		if r.action != .Deliver || r.task != m.task || r.generation != m.generation || r.attempt != m.attempt {return false}
		if r.actor != m.worker || len(r.payload) == 0 {return false}
		return entry_id(r, e.sig, e.at) == e.id && signature_ok(r, e.sig)
	}
	return false
}

// Expected store identity for the open directory. The store sets it after it
// has checked the descriptor. A zero identity never matches a request.
handover_identity :: proc(s: ^State) -> (device, inode: u64) {
	return s.handover.device, s.handover.inode
}

// Replay one verified entry into a handover value. Used by load validation.
// Only the history facts are checked here. Board fences were checked when the
// entry was first committed.
@(private)
replay_entry :: proc(h: ^Handover, e: ^Entry, seq: u64) -> Reason {
	r := &e.req
	if entry_id(r, e.sig, e.at) != e.id || !signature_ok(r, e.sig) {return .Bad_Signature}
	if !r.delegation.present && e.at != 0 {return .Invalid}
	idx := managed_index(h, r.task)
	have := idx >= 0
	m: Managed
	if have {m = h.tasks[idx]}
	ok := false
	if have {ok = delivery_verified(h, &m)}
	// Lease checks read only the entries before the one being replayed.
	if why := scope_check(h, h.log[:seq - 1], &m, have, r, e.at); why != .None {return why}
	high: u64
	if r.delegation.present {high = name_epoch(h, r.topic, r.delegation.name)}
	why := machine_step(&m, have, r, seq, ok, &h.next_attempt)
	if why != .None {return why}
	m.head = e.id
	if r.delegation.present {
		scope_commit(&m, r, seq, e.at, high)
		h.last_at = e.at
	}
	if r.action == .Deliver {m.delivery = e.id}
	if have {
		h.tasks[idx] = m
	} else {
		// Keep the table ascending by task identifier.
		pos := len(h.tasks)
		for t, i in h.tasks {
			if t.task > m.task {pos = i;break}
		}
		if _, err := inject_at(&h.tasks, pos, m); err != nil {return .Out_Of_Memory}
	}
	return .None
}

// Rebuild the derived table from the log and check that the board projection
// agrees. Returns Corrupt on any broken chain, signature, order or status.
handover_validate :: proc(s: ^State) -> Reason {
	h := &s.handover
	if len(h.log) > MAX_HISTORY {return .Corrupt}
	if !h.bound {
		if len(h.log) != 0 || len(h.sessions) != 0 {return .Corrupt}
		return .None
	}
	clear(&h.tasks)
	h.next_attempt = 1
	h.last_at = 0
	for &e, i in h.log {
		if e.req.nonce != h.nonce || e.req.device != h.device || e.req.inode != h.inode {return .Corrupt}
		if e.req.topic == (Topic_ID{}) {return .Corrupt}
		if why := replay_entry(h, &e, u64(i + 1)); why != .None {
			if why == .Out_Of_Memory {return why}
			return .Corrupt
		}
	}
	for m in h.tasks {
		ti := find_task(s, m.task)
		if ti < 0 || s.tasks[ti].kind != .Task || s.tasks[ti].status != phase_status(m.phase) {return .Corrupt}
	}
	return session_validate(s)
}

// ---- commit ----------------------------------------------------------------

// Apply one signed handover request. The outer version is compared first.
// Every reason other than None leaves the state untouched. The signature is
// checked before any other detail of the request is trusted.
handover_apply :: proc(s: ^State, expected_version: u64, req: Request, sig: Signature) -> (r: Result) {
	// Delegated requests need the policy and clock of the guarded entry.
	if req.delegation.present || req.action > .Reopen {
		r.version = s.version
		r.reason = .Invalid
		return
	}
	return apply_signed(s, expected_version, req, sig, 0)
}

@(private)
apply_signed :: proc(s: ^State, expected_version: u64, req: Request, sig: Signature, at: u64) -> (r: Result) {
	r.version = s.version
	context.allocator = s.allocator
	h := &s.handover
	if expected_version != s.version {r.reason = .Stale_Version;return}
	if s.version == max(u64) {r.reason = .Overflow;return}
	if req.action == .None || req.action > .Cancel {r.reason = .Invalid;return}
	if ok, why := graph_ok(s); !ok {
		r.reason = why != .None ? why : .Corrupt_Graph
		return
	}
	req_copy := req
	if !signature_ok(&req_copy, sig) {r.reason = .Bad_Signature;return}
	if req.version != expected_version {r.reason = .Stale_Version;return}
	ti := find_task(s, req.task)
	if ti < 0 {r.reason = .Missing_Task;return}
	t := &s.tasks[ti]
	if t.kind != .Task || t.topic != req.topic {r.reason = .Scope_Mismatch;return}
	// Store identity. A request signed for another directory or nonce fails.
	if h.device == 0 || h.inode == 0 || req.device != h.device || req.inode != h.inode {r.reason = .Foreign_Store;return}
	if h.bound {
		if req.nonce != h.nonce {r.reason = .Foreign_Store;return}
	} else {
		if req.action != .Assign {r.reason = .Illegal_Transition;return}
		if req.nonce == (Nonce_Zero) {r.reason = .Foreign_Store;return}
	}
	if req.revision != t.revision || req.content != task_content(t) {r.reason = .Stale_Revision;return}
	if len(h.log) >= MAX_HISTORY {r.reason = .Table_Full;return}
	if t.revision == max(u64) {r.reason = .Overflow;return}
	if len(req.payload) > MAX_TEXT || len(req.finding) > MAX_TEXT {r.reason = .Invalid_Text;return}

	idx := managed_index(h, req.task)
	have := idx >= 0
	m: Managed
	if have {m = h.tasks[idx]}
	if !have && req.action == .Assign && t.status != .Todo {r.reason = .Illegal_Transition;return}
	delivery_ok := have && delivery_verified(h, &m)
	next_attempt := h.next_attempt
	if !h.bound {next_attempt = 1}
	if why := scope_check(h, h.log[:], &m, have, &req_copy, at); why != .None {
		r.reason = why
		return
	}
	high: u64
	if req.delegation.present {high = name_epoch(h, req.topic, req.delegation.name)}
	if why := machine_step(&m, have, &req_copy, u64(len(h.log) + 1), delivery_ok, &next_attempt); why != .None {
		r.reason = why
		return
	}
	if req.delegation.present {
		if why := graph_check(s, &req_copy); why != .None {
			r.reason = why
			return
		}
		scope_commit(&m, &req_copy, u64(len(h.log) + 1), at, high)
	}
	// The same readiness predicate as ordinary status. Delivery and rejection
	// start nothing and stay open. Replay never calls this.
	if action_gated(req.action) {
		if why := dependency_gate(s, req.task); why != .None {
			r.reason = why
			return
		}
	}
	entry, eok := entry_make(req, sig, s.allocator, at)
	if !eok {r.reason = .Out_Of_Memory;return}
	if err := reserve(&h.log, len(h.log) + 1); err != .None {
		entry_release(&entry, s.allocator)
		r.reason = .Out_Of_Memory
		return
	}
	if !have {
		if err := reserve(&h.tasks, len(h.tasks) + 1); err != .None {
			entry_release(&entry, s.allocator)
			r.reason = .Out_Of_Memory
			return
		}
	}
	m.head = entry.id
	if req.action == .Deliver {m.delivery = entry.id}
	if !h.bound {
		h.bound = true
		h.nonce = req.nonce
	}
	h.next_attempt = next_attempt
	if req.delegation.present {h.last_at = at}
	append(&h.log, entry)
	if have {
		h.tasks[idx] = m
	} else {
		pos := len(h.tasks)
		for x, i in h.tasks {
			if x.task > m.task {pos = i;break}
		}
		_, _ = inject_at(&h.tasks, pos, m)
	}
	t.status = phase_status(m.phase)
	touch(s, ti, &r)
	s.version += 1
	r.version = s.version
	return
}

@(private)
Nonce_Zero :: [16]u8{}

@(private)
action_gated :: proc(a: Action) -> bool {
	#partial switch a {
	case .Assign, .Retry, .Supersede, .Reopen: return true
	case .Accept:
		when MUTANT == "skip_accept_guard" {return false} else {return true}
	}
	return false
}

// Reject an ordinary edit that would bypass the signed table.
@(private)
managed_blocked :: proc(s: ^State, id: Task_ID) -> bool {
	return is_managed(s, id)
}
