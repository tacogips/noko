package connector_notion

import "core:crypto/sha2"
import "core:mem"
import auth "../auth"
import transport "../transport"

@(private)
CHECKPOINT_CHILDREN :: 10_000
@(private)
CHECKPOINT_CHUNKS :: 256
@(private)
CHECKPOINT_BYTES :: 2 * 1024 * 1024

// Only IO performed synchronously by cli_run may use these borrowed values.
// revalidate must confirm the named root still designates fd and is private.
Checkpoint_Root :: struct {
	present: bool,
	fd: i32,
	ctx: rawptr,
	revalidate: proc(ctx: rawptr, fd: i32) -> bool,
}

// Events for a synchronous observer borrowed through cli_run.
Checkpoint_Event :: enum {Issue_Synced, Response, Ack_Synced}

Checkpoint_Phase :: enum {Invalid, Ready, Issued, Done}
Checkpoint_Operation :: enum {Open, Close, Issue, Send, Ack}

checkpoint_initial :: proc "contextless" (chunks: int) -> Checkpoint_State {
	if chunks < 1 || chunks > CHECKPOINT_CHUNKS {return {}}
	return {phase = .Ready, chunks = chunks}
}

Checkpoint_State :: struct {
	phase: Checkpoint_Phase,
	ordinal, chunks, owner, issues, sends: int,
	live, sent: bool,
}

// Pure decisions over durable or externally observed inputs. Owner 0 means
// unlocked. durable applies to Issue and Ack, remote to Issue and Ack.
checkpoint_step :: proc "contextless" (state: ^Checkpoint_State, op: Checkpoint_Operation, owner: int,
	authorized, remote, durable, cancelled: bool) -> bool {
	if owner <= 0 || state.phase == .Invalid {return false}
	switch op {
	case .Open:
		if state.owner != 0 || !authorized || cancelled {return false}
		state.owner = owner
		when MUTANT == "checkpoint_reissue" {
			if state.phase == .Issued {state.live = true}
		}
		return true
	case .Close:
		if state.owner != owner {return false}
		state.owner, state.live, state.sent = 0, false, false
		return true
	case .Issue:
		if state.owner != owner || state.phase != .Ready || !authorized || !remote || !durable || cancelled {return false}
		state.phase = .Issued
		state.issues += 1
		state.live = true
		return true
	case .Send:
		if state.owner != owner || state.phase != .Issued || !state.live || state.sent || !authorized || cancelled {return false}
		state.live, state.sent = false, true
		state.sends += 1
		return true
	case .Ack:
		if state.owner != owner || state.phase != .Issued || !state.sent || !authorized || !remote || cancelled {return false}
		when MUTANT != "checkpoint_skip_ack" {
			if !durable {return false}
		}
		state.ordinal += 1
		state.phase = state.ordinal == state.chunks ? .Done : .Ready
		state.sent = false
		return true
	}
	return false
}

@(private)
Checkpoint_Digest :: [32]u8

@(private)
checkpoint_final :: proc(hash: ^sha2.Context_256) -> Checkpoint_Digest {
	digest: Checkpoint_Digest
	sha2.final(hash, digest[:])
	return digest
}

@(private)
checkpoint_hash :: proc(parts: ..string) -> Checkpoint_Digest {
	h: sha2.Context_256
	sha2.init_256(&h)
	for part in parts {
		width := u64be(len(part))
		sha2.update(&h, transmute([]u8)width_bytes(&width))
		sha2.update(&h, transmute([]u8)part)
	}
	return checkpoint_final(&h)
}

// Borrowed until width leaves scope.
@(private)
width_bytes :: proc(width: ^u64be) -> string {
	return string(mem.byte_slice(width, size_of(u64be)))
}

@(private)
checkpoint_uuid :: proc "contextless" (id: string) -> u128 {
	key: u128
	for c in transmute([]u8)id {
		if digit, ok := hex_value(c); ok {key = key << 4 | u128(digit)}
	}
	return key
}

@(private)
bind_checkpoint :: proc(bound: ^Bound, id: u128) -> Status {
	_, _, fresh, err := map_entry(bound, id)
	if err != nil {return .Memory}
	return fresh ? .Ok : .Bad_Response
}

@(private)
Checkpoint_Cut :: struct {
	end, bytes: int,
	body: Checkpoint_Digest,
}

@(private)
Checkpoint :: struct {
	page: Id, // canonical UUID
	target: u128,
	authority, plan, key: Checkpoint_Digest,
	journal: Checkpoint_Store,
	state: Checkpoint_State,
	cuts: [CHECKPOINT_CHUNKS]Checkpoint_Cut,
	blocks: []Block, // borrowed from Write_Plan
	bodies: []Checkpoint_Digest, // owned by this invocation
	rows: []Checkpoint_Row, // owned, fixed capacity for the whole history
	initial, receipts: int,
	bound: Bound,
}

// A valid pair comes from one acquire_with_summary call for s.account.
@(private)
checkpoint_lease :: proc(account: string, lease: ^auth.Lease, summary: ^auth.Summary) -> (Checkpoint_Digest, Status) {
	if summary.state != .Active || !auth.same_login(lease.login, summary.login) ||
	   lease.generation == 0 || lease.generation != summary.generation {return {}, .Store_Failed}
	if !scope_held(summary.scopes, "read") || !scope_held(summary.scopes, "write") {return {}, .Write_Not_Allowed}
	gen := u64be(lease.generation)
	return checkpoint_hash("noko.notion.authority/1", SERVICE, account, string(lease.login[:]), width_bytes(&gen)), .Ok
}

@(private)
checkpoint_authority :: proc(s: ^Session, c: ^Checkpoint, pin: bool) -> Fault {
	lease, summary, st := lease_for(s.env, s.account, 0)
	defer auth.lease_destroy(&lease)
	defer auth.summary_destroy(&summary)
	if st != .Ok {return lease_status(st, 0)}
	identity, lr := checkpoint_lease(s.account, &lease, &summary)
	if lr != .Ok {return fault_of(lr)}
	if pin {c.authority = identity}
	if c.authority != identity {return fault_of(.Checkpoint_Store)}
	return fault_of(.Ok)
}

@(private)
checkpoint_prepare :: proc(c: ^Checkpoint, p: ^Write_Plan) -> Fault {
	c.target = checkpoint_uuid(p.page)
	c.page.n = 36
	digits := c.target
	for i := 35; i >= 0; i -= 1 {
		switch i {
		case 8, 13, 18, 23: c.page.text[i] = '-'
		case:
			c.page.text[i] = HEX_LOWER[u8(digits & 15)]
			digits >>= 4
		}
	}
	c.key = p.checkpoint.key
	c.blocks = p.tree.jobs[0].list
	if len(c.blocks) < 1 || len(c.blocks) > CHECKPOINT_CHILDREN {return bad_argument("children")}
	bodies, bodies_err := make([]Checkpoint_Digest, len(c.blocks))
	if bodies_err != nil {return fault_of(.Memory)}
	c.bodies = bodies
	rows, rows_err := make([]Checkpoint_Row, CHECKPOINT_CHILDREN)
	if rows_err != nil {return fault_of(.Memory)}
	c.rows = rows
	if err := reserve(&c.bound, CHECKPOINT_CHILDREN + 1); err != nil {return fault_of(.Memory)}
	if st := bind_checkpoint(&c.bound, c.target); st != .Ok {return fault_of(st)}
	target := u128be(c.target)
	digest := checkpoint_hash("noko.notion.plan/1", VERSION, "take-and-put-append/1",
		string(mem.byte_slice(&target, size_of(target))), p.children)
	rendered: Sink
	defer sink_destroy(&rendered)
	start := 0
	for start < len(c.blocks) {
		i := c.state.chunks
		if i == len(c.cuts) {return fault_of(.Scan_Limit)}
		n := take(c.blocks[start:])
		if n <= 0 {return bad_argument("children")}
		end := start + n
		clear(&rendered.b.buf)
		put_append(&rendered, c.blocks[start:end])
		if rendered.failed {return fault_of(.Memory)}
		body := sink_text(&rendered)
		sum := checkpoint_hash("patch/1", body)
		c.cuts[i] = {end, len(body), sum}
		off, size := u64be(end), u64be(len(body))
		digest = checkpoint_hash("cut/1", string(digest[:]), width_bytes(&off), width_bytes(&size), string(sum[:]))
		c.state.chunks += 1

		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
		defer mem.dynamic_arena_destroy(&arena)
		allocator := mem.dynamic_arena_allocator(&arena)
		children, _ := member(body, "children")
		at := 1
		for index in start ..< end {
			block, more := elements_next(children, &at)
			if !more {return fault_of(.Bad_Response)}
			st: Status
			c.bodies[index], st = checkpoint_block(block, false, allocator)
			if st != .Ok {return fault_of(st)}
		}
		start = end
	}
	c.plan = digest
	c.state = checkpoint_initial(c.state.chunks)
	return fault_of(.Ok)
}

@(private)
checkpoint_note :: proc(s: ^Session, event: Checkpoint_Event, ordinal: int) {
	if s.env.checkpoint_observe != nil {s.env.checkpoint_observe(s.env.checkpoint_root.ctx, event, ordinal)}
}

// A cancellation observed at a local IO boundary retains the normal CLI exit.
@(private)
checkpoint_local_failure :: proc(env: ^Env) -> Fault {
	return fault_of(stopped(env) ? .Cancelled : .Checkpoint_Store)
}

@(private)
checkpoint_next :: proc(s: ^Session, c: ^Checkpoint, progress: ^Progress) -> Fault {
	i := c.state.ordinal
	start := i == 0 ? 0 : c.cuts[i-1].end
	cut := c.cuts[i]
	rendered, path: Sink
	defer sink_destroy(&rendered)
	defer sink_destroy(&path)
	put_append(&rendered, c.blocks[start:cut.end])
	put(&path, "blocks/", id_text(&c.page), "/children")
	if rendered.failed || path.failed {return fault_of(.Memory)}
	body := sink_text(&rendered)
	if len(body) != cut.bytes || checkpoint_hash("patch/1", body) != cut.body {return fault_of(.Checkpoint_Store)}
	if authority := checkpoint_authority(s, c, false); authority.status != .Ok {return authority}
	if stopped(s.env) {return fault_of(.Cancelled)}
	if c.state.phase == .Ready {
		if !checkpoint_append(s.env, c, .Issue, nil) {return checkpoint_local_failure(s.env)}
		if !checkpoint_step(&c.state, .Issue, 1, true, true, true, false) {return fault_of(.Checkpoint_Store)}
		checkpoint_note(s, .Issue_Synced, i)
	}
	resp, f := call(s, {http = .Patch, path = sink_text(&path), body = transmute([]u8)body})
	defer transport.response_destroy(&resp)
	if f.status != .Ok {return f}
	mark_changed(progress)
	progress.requests += 1
	progress.blocks += cut.end - start
	checkpoint_note(s, .Response, i)
	if st := checkpoint_receipt(c, resp.body, start, cut.end); st != .Ok {return lost_answer(st)}
	transport.response_destroy(&resp)
	if scan := checkpoint_scan(s, c, false); scan.status != .Ok {return scan}
	if authority := checkpoint_authority(s, c, false); authority.status != .Ok {return authority}
	if stopped(s.env) {return fault_of(.Cancelled)}
	persisted := false
	when MUTANT != "checkpoint_skip_ack" {
		persisted = checkpoint_append(s.env, c, .Ack, c.rows[c.initial+start:c.initial+cut.end])
	}
	if !checkpoint_step(&c.state, .Ack, 1, true, true, persisted, false) {return checkpoint_local_failure(s.env)}
	checkpoint_note(s, .Ack_Synced, i)
	if stopped(s.env) {return fault_of(.Cancelled)}
	return fault_of(.Ok)
}

@(private)
checkpoint_locked :: proc(s: ^Session, c: ^Checkpoint, resume: bool, progress: ^Progress) -> Fault {
	if authority := checkpoint_authority(s, c, false); authority.status != .Ok {return authority}
	if resume && !checkpoint_load(s.env, c) {return checkpoint_local_failure(s.env)}
	if !checkpoint_step(&c.state, .Open, 1, true, false, false, stopped(s.env)) {return fault_of(.Cancelled)}
	s.checkpoint = c
	defer s.checkpoint = nil
	// The record was admitted before any part of its progress can be exposed.
	progress.page = c.page
	progress.requests = c.state.ordinal
	progress.blocks = c.state.ordinal > 0 ? c.cuts[c.state.ordinal-1].end : 0
	if progress.blocks > 0 {mark_changed(progress)}
	if c.state.phase == .Issued && !c.state.live {
		f := fault_of(.Checkpoint_Pending)
		f.outcome = .Unknown
		return f
	}

	when MUTANT == "checkpoint_reissue" {
		if c.state.phase == .Issued {return checkpoint_next(s, c, progress)}
	}
	if f := checkpoint_scan(s, c, !resume); f.status != .Ok {return f}
	if !resume && !checkpoint_append(s.env, c, .Header, c.rows[:c.initial]) {return checkpoint_local_failure(s.env)}
	if c.state.phase == .Done {
		if authority := checkpoint_authority(s, c, false); authority.status != .Ok {return authority}
		if stopped(s.env) || !checkpoint_current(s.env, &c.journal) {return checkpoint_local_failure(s.env)}
		return fault_of(.Ok)
	}
	for c.state.phase != .Done {
		if f := checkpoint_next(s, c, progress); f.status != .Ok {return f}
	}
	return fault_of(.Ok)
}

@(private)
checkpoint_publish :: proc(s: ^Session, p: ^Write_Plan, progress: ^Progress) -> Fault {
	c: Checkpoint
	defer delete(c.bodies)
	defer delete(c.rows)
	defer delete(c.bound)
	if f := checkpoint_authority(s, &c, true); f.status != .Ok {return f}
	if f := checkpoint_prepare(&c, p); f.status != .Ok {return f}
	if stopped(s.env) {return fault_of(.Cancelled)}
	f := checkpoint_open(s.env, &c, p.checkpoint.resume)
	if f.status == .Ok {f = checkpoint_locked(s, &c, p.checkpoint.resume, progress)}
	if !checkpoint_close(&c.journal) && f.status == .Ok {f = fault_of(.Checkpoint_Store)}
	if c.state.phase == .Issued || f.status != .Ok && c.state.issues != 0 {
		f.retryable = false
		if f.outcome == .None {f.outcome = .Not_Sent}
	}
	return f
}
