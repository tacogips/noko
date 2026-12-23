package workboard

// Local session handover requests. A request records a future transfer. It never
// delivers evidence, changes a task phase or grants rights. The signed session
// history lives beside the handover history in one board image. No clock,
// filesystem or host import lives here. Run facts are plain values that the
// coordinator reads while it holds the run lock.

import "core:crypto/ed25519"
import "core:crypto/sha2"
import "core:mem"
import "core:unicode/utf8"

SESSION_MAGIC :: "NKWHSES1"
MAX_SESSION :: 4096
// Signed scope of every record. Only the local scope exists.
SESSION_SCOPE_LOCAL :: u8(1)

Request_ID :: [16]u8

Session_Action :: enum u8 {None, Bind, Request, Withdraw}

// Declaration order is the historical persisted order of sink kinds.
Sink :: enum u8 {Command, File, Git_Ref, Store}
Sinks :: bit_set[Sink; u8]

Run_Facts :: struct {
	device, inode, run_id: u64,
	definition, policy:    Digest,
	revision:              u64,
	digest:                Digest,
	terminal:              bool,
}

// Every field is covered by the signature. The reason is borrowed by a caller
// and copied into a committed entry.
Session_Intent :: struct {
	action:                Session_Action,
	topic:                 Topic_ID,
	task:                  Task_ID,
	actor:                 Key,
	nonce:                 [16]u8,
	device, inode:         u64, // board directory
	run_device, run_inode: u64, // run root directory
	version:               u64,
	revision:              u64,
	edit_version:          u64,
	content:               Digest,
	head:                  Digest,
	generation:            u64,
	attempt:               u64,
	run_id:                u64,
	definition, policy:    Digest,
	run_revision:          u64,
	run_digest:            Digest,
	sinks:                 Sinks,
	reason:                string,
	target:                Request_ID, // the request a withdrawal retires
}

Session_Entry :: struct {
	intent: Session_Intent,
	sig:    Signature,
	at:     u64, // trusted commit second
	id:     Digest,
}

Session_Reason :: enum u8 {
	None,
	Invalid,
	Stale_Version,
	Stale_Revision,
	Stale_Generation,
	Stale_Attempt,
	Stale_History,
	Stale_Run,
	Not_Authorized,
	Bad_Signature,
	Foreign_Store,
	Missing_Task,
	Scope_Mismatch,
	Unbound,
	Ambiguous,
	Wrong_Task,
	Already_Bound,
	Inactive,
	Delegated,
	Run_Mismatch,
	No_Pending,
	Table_Full,
	Overflow,
	Collision,
	Corrupt,
	Out_Of_Memory,
}

// The request admission comparisons. Production and both models use this order.
Session_Gate :: struct {
	bindings:  int,
	task_ok:   bool,
	authority: bool,
	identity:  bool,
	fences:    bool,
	active:    bool,
	pending:   int,
}

Session_Decision :: enum u8 {
	Refuse_Unbound,
	Refuse_Ambiguous,
	Refuse_Task,
	Refuse_Authority,
	Refuse_Identity,
	Refuse_Stale,
	Refuse_Inactive,
	Refuse_Corrupt,
	Create,
	Existing,
}

session_decide :: proc "contextless" (g: Session_Gate) -> Session_Decision {
	switch {
	case g.bindings <= 0: return .Refuse_Unbound
	case g.bindings > 1: return .Refuse_Ambiguous
	case !g.task_ok: return .Refuse_Task
	case !g.authority: return .Refuse_Authority
	case !g.identity: return .Refuse_Identity
	case !g.fences: return .Refuse_Stale
	case !g.active: return .Refuse_Inactive
	case g.pending == 0: return .Create
	case g.pending == 1: return .Existing
	}
	return .Refuse_Corrupt
}

Session_Result :: struct {
	reason:   Session_Reason,
	changed:  bool,
	replayed: bool, // the original signed bytes of a still current receipt
	version:  u64,
	index:    int, // entry that is the receipt, or -1
}

// ---- canonical bytes -------------------------------------------------------

session_canonical :: proc(in_: ^Session_Intent, allocator := context.allocator) -> []u8 {
	out := make([dynamic]u8, 0, 512 + len(in_.reason), allocator)
	append(&out, SESSION_MAGIC)
	append(&out, u8(in_.action), SESSION_SCOPE_LOCAL)
	append(&out, in_.topic.n)
	append(&out, ..in_.topic.bytes[:in_.topic.n])
	put_le(&out, u64(in_.task))
	append(&out, ..in_.actor[:])
	append(&out, ..in_.nonce[:])
	put_le(&out, in_.device)
	put_le(&out, in_.inode)
	put_le(&out, in_.run_device)
	put_le(&out, in_.run_inode)
	put_le(&out, in_.version)
	put_le(&out, in_.revision)
	put_le(&out, in_.edit_version)
	append(&out, ..in_.content[:])
	append(&out, ..in_.head[:])
	put_le(&out, in_.generation)
	put_le(&out, in_.attempt)
	put_le(&out, in_.run_id)
	append(&out, ..in_.definition[:])
	append(&out, ..in_.policy[:])
	put_le(&out, in_.run_revision)
	append(&out, ..in_.run_digest[:])
	append(&out, transmute(u8)in_.sinks)
	put_blob(&out, transmute([]u8)in_.reason)
	append(&out, ..in_.target[:])
	return out[:]
}

// Field shape that every signed record must have, independent of any state.
session_shape_ok :: proc(in_: ^Session_Intent) -> bool {
	if in_.action == .None || in_.action > .Withdraw {return false}
	if in_.task == 0 || in_.run_id == 0 || in_.run_inode == 0 || in_.topic.n == 0 {return false}
	if len(in_.reason) > MAX_TEXT || !utf8.valid_string(in_.reason) {return false}
	for b in transmute([]u8)in_.reason {
		if b == 0 {return false}
	}
	if transmute(u8)in_.sinks > 0x0f {return false}
	if in_.action != .Request && (in_.reason != "" || in_.sinks != {}) {return false}
	if (in_.action == .Withdraw) != (in_.target != Request_ID{}) {return false}
	return true
}

// Strict inverse of session_canonical. The result borrows the reason.
session_parse :: proc(data: []u8) -> (in_: Session_Intent, ok: bool) {
	c := Cursor{data = data}
	magic := cur_take(&c, len(SESSION_MAGIC))
	if magic == nil || string(magic) != SESSION_MAGIC {return {}, false}
	head := cur_take(&c, 3)
	if head == nil || head[0] == 0 || head[0] > u8(Session_Action.Withdraw) || head[1] != SESSION_SCOPE_LOCAL {return {}, false}
	in_.action = Session_Action(head[0])
	name := cur_take(&c, int(head[2]))
	if name == nil {return {}, false}
	topic, tok := topic_make(string(name))
	if !tok {return {}, false}
	in_.topic = topic
	in_.task = Task_ID(cur_u64(&c))
	cur_fixed(&c, in_.actor[:])
	cur_fixed(&c, in_.nonce[:])
	in_.device = cur_u64(&c)
	in_.inode = cur_u64(&c)
	in_.run_device = cur_u64(&c)
	in_.run_inode = cur_u64(&c)
	in_.version = cur_u64(&c)
	in_.revision = cur_u64(&c)
	in_.edit_version = cur_u64(&c)
	cur_fixed(&c, in_.content[:])
	cur_fixed(&c, in_.head[:])
	in_.generation = cur_u64(&c)
	in_.attempt = cur_u64(&c)
	in_.run_id = cur_u64(&c)
	cur_fixed(&c, in_.definition[:])
	cur_fixed(&c, in_.policy[:])
	in_.run_revision = cur_u64(&c)
	cur_fixed(&c, in_.run_digest[:])
	sinks := cur_take(&c, 1)
	if sinks == nil || sinks[0] > 0x0f {return {}, false}
	in_.sinks = transmute(Sinks)sinks[0]
	length := cur_take(&c, 4)
	if length == nil {return {}, false}
	l := int(u32(length[0]) | u32(length[1]) << 8 | u32(length[2]) << 16 | u32(length[3]) << 24)
	if l > MAX_TEXT {return {}, false}
	body := cur_take(&c, l)
	if c.bad {return {}, false}
	in_.reason = string(body)
	cur_fixed(&c, in_.target[:])
	if c.bad || c.at != len(data) || !session_shape_ok(&in_) {return {}, false}
	return in_, true
}

@(private)
session_hash :: proc(in_: ^Session_Intent, sig: Signature, stamp: u64, with_stamp: bool) -> (d: Digest) {
	canon := session_canonical(in_, context.temp_allocator)
	defer delete(canon, context.temp_allocator)
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, canon)
	sig_copy := sig
	sha2.update(&ctx, sig_copy[:])
	if with_stamp {
		raw: [8]u8
		for i in 0 ..< 8 {raw[i] = u8(stamp >> (8 * u64(i)))}
		sha2.update(&ctx, raw[:])
	}
	sha2.final(&ctx, d[:])
	return
}

// The request identifier is derived from the signed intent alone.
session_request_id :: proc(in_: ^Session_Intent, sig: Signature) -> (id: Request_ID) {
	d := session_hash(in_, sig, 0, false)
	copy(id[:], d[:16])
	return
}

session_signature_ok :: proc(in_: ^Session_Intent, sig: Signature) -> bool {
	pub: ed25519.Public_Key
	actor := in_.actor
	if !ed25519.public_key_set_bytes(&pub, actor[:]) {return false}
	canon := session_canonical(in_, context.temp_allocator)
	defer delete(canon, context.temp_allocator)
	s := sig
	return ed25519.verify(&pub, canon, s[:])
}

// Copy the borrowed reason into allocator-owned memory and seal the entry.
session_entry_make :: proc(in_: Session_Intent, sig: Signature, at: u64, allocator: mem.Allocator) -> (e: Session_Entry, ok: bool) {
	reason, err := clone_string(in_.reason, allocator)
	if err != .None {return {}, false}
	e.intent = in_
	e.intent.reason = reason
	e.sig = sig
	e.at = at
	e.id = session_hash(&e.intent, sig, at, true)
	return e, true
}

session_entry_release :: proc(e: ^Session_Entry, allocator: mem.Allocator) {
	if len(e.intent.reason) > 0 {delete(e.intent.reason, allocator)}
	e^ = {}
}

// ---- lookups ---------------------------------------------------------------

same_session :: proc "contextless" (a, b: ^Session_Intent) -> bool {
	return a.run_device == b.run_device && a.run_inode == b.run_inode && a.run_id == b.run_id &&
		a.definition == b.definition && a.policy == b.policy
}

@(private)
facts_identity :: proc "contextless" (in_: ^Session_Intent, run: ^Run_Facts) -> bool {
	return in_.run_device == run.device && in_.run_inode == run.inode && in_.run_id == run.run_id &&
		in_.definition == run.definition && in_.policy == run.policy
}

// Every binding of a run identifier across the board, before any task filter.
session_binding :: proc(h: ^Handover, run_id: u64) -> (count: int, index: int) {
	index = -1
	for &e, i in h.sessions {
		if e.intent.action == .Bind && e.intent.run_id == run_id {
			count += 1
			index = i
		}
	}
	return
}

// The structurally pending request of one bound session, or -1. A withdrawn
// request stays in the history as a tombstone.
session_outstanding :: proc(h: ^Handover, binding: ^Session_Intent, limit: int) -> (index: int, count: int) {
	index = -1
	for i in 0 ..< limit {
		e := &h.sessions[i]
		if !same_session(&e.intent, binding) {continue}
		#partial switch e.intent.action {
		case .Request:
			index = i
			count += 1
		case .Withdraw:
			if index >= 0 && session_request_id(&h.sessions[index].intent, h.sessions[index].sig) == e.intent.target {
				index = -1
				count -= 1
			}
		}
	}
	return
}

// Retirement is derived: a finished, failed, replaced or cancelled attempt or
// run can never become current again.
@(private)
session_live :: proc(s: ^State, binding: ^Session_Intent, run: ^Run_Facts) -> bool {
	mi := managed_index(&s.handover, binding.task)
	if mi < 0 || run.terminal {return false}
	m := &s.handover.tasks[mi]
	return !m.delegated && m.phase == .Active && m.attempt == binding.attempt && m.generation == binding.generation
}

// Read the receipt of one session. Index -1 with no reason is valid absence.
session_lookup :: proc(s: ^State, run: Run_Facts) -> (index: int, why: Session_Reason) {
	facts := run
	h := &s.handover
	count, b := session_binding(h, run.run_id)
	if count == 0 {return -1, .Unbound}
	if count > 1 {return -1, .Ambiguous}
	binding := &h.sessions[b].intent
	if !facts_identity(binding, &facts) {return -1, .Run_Mismatch}
	if !session_live(s, binding, &facts) {return -1, .None}
	pending, n := session_outstanding(h, binding, len(h.sessions))
	if n > 1 {return -1, .Corrupt}
	return pending, .None
}

// Is entry i still the current receipt of its session.
@(private)
session_current :: proc(s: ^State, i: int, run: ^Run_Facts) -> bool {
	h := &s.handover
	e := &h.sessions[i].intent
	if !facts_identity(e, run) || !session_live(s, e, run) {return false}
	switch e.action {
	case .None: return false
	case .Bind: return true
	case .Request:
		pending, _ := session_outstanding(h, e, len(h.sessions))
		return pending == i
	case .Withdraw:
		for j in i + 1 ..< len(h.sessions) {
			if same_session(&h.sessions[j].intent, e) {return false}
		}
		return true
	}
	return false
}

// ---- commit ----------------------------------------------------------------

@(private)
session_fences :: proc(s: ^State, expected: u64, in_: ^Session_Intent, ti: int, m: ^Managed, run: ^Run_Facts) -> Session_Reason {
	t := &s.tasks[ti]
	switch {
	case expected != s.version || in_.version != expected: return .Stale_Version
	case in_.revision != t.revision || in_.edit_version != t.edit_version || in_.content != task_content(t): return .Stale_Revision
	case in_.generation != m.generation: return .Stale_Generation
	case in_.attempt != m.attempt: return .Stale_Attempt
	case in_.head != m.head: return .Stale_History
	case in_.run_revision != run.revision || in_.run_digest != run.digest: return .Stale_Run
	}
	return .None
}

// Apply one signed session record. Every refusal leaves the state untouched. A
// request against an existing pending record returns that record unchanged.
session_apply :: proc(s: ^State, expected_version: u64, intent: Session_Intent, sig: Signature, run: Run_Facts, at: u64) -> (r: Session_Result) {
	r.version = s.version
	r.index = -1
	context.allocator = s.allocator
	h := &s.handover
	in_ := intent
	facts := run
	if !session_shape_ok(&in_) || at == 0 {r.reason = .Invalid;return}
	if !session_signature_ok(&in_, sig) {r.reason = .Bad_Signature;return}
	if !h.bound || in_.nonce != h.nonce || in_.device != h.device || in_.inode != h.inode {r.reason = .Foreign_Store;return}

	// Lost response: the same signed bytes of a still current receipt.
	request_id := session_request_id(&in_, sig)
	for &e, i in h.sessions {
		if e.sig != sig {continue}
		if session_request_id(&e.intent, e.sig) != request_id {continue}
		if !session_current(s, i, &facts) {r.reason = .Stale_Version;return}
		r.index, r.replayed = i, true
		return
	}

	ti := find_task(s, in_.task)
	if ti < 0 {r.reason = .Missing_Task;return}
	if s.tasks[ti].kind != .Task || s.tasks[ti].topic != in_.topic {r.reason = .Scope_Mismatch;return}

	count, b := session_binding(h, in_.run_id)
	binding: ^Session_Intent
	if count == 1 {binding = &h.sessions[b].intent}
	mi := managed_index(h, in_.task)
	m: Managed
	if mi >= 0 {m = h.tasks[mi]}
	authority := mi >= 0 && in_.actor == m.owner

	if in_.action == .Bind {
		if mi < 0 {r.reason = .Inactive;return}
		if !authority {r.reason = .Not_Authorized;return}
		if m.delegated {r.reason = .Delegated;return}
		if !facts_identity(&in_, &facts) {r.reason = .Run_Mismatch;return}
		if why := session_fences(s, expected_version, &in_, ti, &m, &facts); why != .None {r.reason = why;return}
		if m.phase != .Active || facts.terminal {r.reason = .Inactive;return}
		for &e in h.sessions {
			if e.intent.action != .Bind {continue}
			if (e.intent.task == in_.task && e.intent.attempt == in_.attempt) ||
			   (e.intent.run_device == in_.run_device && e.intent.run_inode == in_.run_inode && e.intent.run_id == in_.run_id) {
				r.reason = .Already_Bound
				return
			}
		}
	} else {
		if binding != nil && mi >= 0 && m.delegated {r.reason = .Delegated;return}
		gate := Session_Gate{bindings = count}
		fence := Session_Reason.None
		pending := -1
		if binding != nil {
			gate.task_ok = binding.task == in_.task
			gate.authority = authority
			gate.identity = same_session(binding, &in_) && facts_identity(&in_, &facts)
			if mi >= 0 {fence = session_fences(s, expected_version, &in_, ti, &m, &facts)}
			gate.fences = mi >= 0 && fence == .None
			gate.active = session_live(s, binding, &facts)
			pending, gate.pending = session_outstanding(h, binding, len(h.sessions))
		}
		switch session_decide(gate) {
		case .Refuse_Unbound: r.reason = .Unbound;return
		case .Refuse_Ambiguous: r.reason = .Ambiguous;return
		case .Refuse_Task: r.reason = .Wrong_Task;return
		case .Refuse_Authority: r.reason = .Not_Authorized;return
		case .Refuse_Identity: r.reason = .Run_Mismatch;return
		case .Refuse_Stale: r.reason = fence == .None ? .Inactive : fence;return
		case .Refuse_Inactive:
			r.reason = binding.attempt != m.attempt ? .Stale_Attempt : .Inactive
			return
		case .Refuse_Corrupt: r.reason = .Corrupt;return
		case .Create:
			if in_.action == .Withdraw {r.reason = .No_Pending;return}
			for &e in h.sessions {
				if e.intent.action == .Request && session_request_id(&e.intent, e.sig) == request_id {r.reason = .Collision;return}
			}
		case .Existing:
			if in_.action == .Request {
				r.index = pending
				return
			}
			if session_request_id(&h.sessions[pending].intent, h.sessions[pending].sig) != in_.target {r.reason = .No_Pending;return}
		}
	}

	if len(h.sessions) >= MAX_SESSION {r.reason = .Table_Full;return}
	if s.version == max(u64) {r.reason = .Overflow;return}
	entry, ok := session_entry_make(in_, sig, at, s.allocator)
	if !ok {r.reason = .Out_Of_Memory;return}
	if _, err := append(&h.sessions, entry); err != .None {
		session_entry_release(&entry, s.allocator)
		r.reason = .Out_Of_Memory
		return
	}
	s.version += 1
	r.version = s.version
	r.changed = true
	r.index = len(h.sessions) - 1
	return
}

// ---- load validation -------------------------------------------------------

// Check the signed session history against the handover history: signatures,
// identity, ordering, links, uniqueness and the fences that held at commit.
session_validate :: proc(s: ^State) -> Reason {
	h := &s.handover
	if len(h.sessions) == 0 {return .None}
	if !h.bound || len(h.sessions) > MAX_SESSION {return .Corrupt}
	context.allocator = s.allocator
	after, err := make([]Managed, len(h.log), s.allocator)
	if err != .None {return .Out_Of_Memory}
	defer delete(after, s.allocator)
	replay := Handover{bound = true, nonce = h.nonce, device = h.device, inode = h.inode, next_attempt = 1, log = h.log}
	defer delete(replay.tasks)
	for &e, i in h.log {
		if why := replay_entry(&replay, &e, u64(i + 1)); why != .None {
			return why == .Out_Of_Memory ? why : .Corrupt
		}
		after[i] = replay.tasks[managed_index(&replay, e.req.task)]
	}
	previous: u64
	for &e, i in h.sessions {
		in_ := &e.intent
		if !session_shape_ok(in_) || e.at == 0 || session_hash(in_, e.sig, e.at, true) != e.id {return .Corrupt}
		if !session_signature_ok(in_, e.sig) {return .Corrupt}
		if in_.nonce != h.nonce || in_.device != h.device || in_.inode != h.inode {return .Corrupt}
		if (i > 0 && in_.version <= previous) || in_.version >= s.version {return .Corrupt}
		previous = in_.version

		// The signed head must be the newest handover entry of the task then.
		head := -1
		for &x, j in h.log {
			if x.req.task != in_.task {continue}
			if x.req.version < in_.version {
				head = j
			} else if x.req.version == in_.version {
				return .Corrupt
			}
		}
		if head < 0 || h.log[head].id != in_.head || h.log[head].req.topic != in_.topic {return .Corrupt}
		m := &after[head]
		if m.delegated || m.phase != .Active || m.generation != in_.generation || m.attempt != in_.attempt || m.owner != in_.actor {
			return .Corrupt
		}

		bound: ^Session_Intent
		for j in 0 ..< i {
			other := &h.sessions[j].intent
			if other.action != .Bind {continue}
			same_run := other.run_device == in_.run_device && other.run_inode == in_.run_inode && other.run_id == in_.run_id
			if in_.action == .Bind {
				if same_run || (other.task == in_.task && other.attempt == in_.attempt) {return .Corrupt}
			} else if same_run {
				bound = other
			}
		}
		if in_.action == .Bind {continue}
		if bound == nil || !same_session(bound, in_) || bound.task != in_.task || bound.attempt != in_.attempt ||
		   bound.generation != in_.generation {
			return .Corrupt
		}
		pending, count := session_outstanding(h, bound, i)
		if in_.action == .Request {
			if count != 0 {return .Corrupt}
			id := session_request_id(in_, e.sig)
			for j in 0 ..< i {
				x := &h.sessions[j]
				if x.intent.action == .Request && session_request_id(&x.intent, x.sig) == id {return .Corrupt}
			}
		} else if count != 1 || session_request_id(&h.sessions[pending].intent, h.sessions[pending].sig) != in_.target {
			return .Corrupt
		}
	}
	return .None
}
