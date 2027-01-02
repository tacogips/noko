#+build darwin
package connector_host

// Lifecycle and invocation over an opened, locked store. Every function checks the whole
// request before target IO, recomputes admission under the lock and publishes at most one
// confirmed change. The lock is held by the caller for the whole operation.

import "base:runtime"
import "core:crypto"
import "core:math/rand"
import "core:sys/posix"
import catalog "../catalog"

@(private)
attempt_bits :: proc() -> (u64, u64) {
	return rand.uint64(crypto.random_generator()), rand.uint64(crypto.random_generator())
}

Env :: struct {
	ctx:       rawptr,
	now:       proc(ctx: rawptr) -> (u64, bool),
	cancelled: proc(ctx: rawptr) -> bool,
	allocator: runtime.Allocator,
}

Args :: struct {
	store_id:   Digest,
	generation: u64,
	pin:        Digest, // exact current pin, or the pin being installed
	release:    u32,
	new_pin:    Digest,
	dir, leaf:  string,
	content:    Digest, // expected content digest for activation
	expires:    u64,
	max_input:  u64, // 0 means the grant or release ceiling
	max_output: u64,
}

@(private)
cancel_of :: proc(env: Env) -> Cancel {
	return Cancel{ctx = env.ctx, test = env.cancelled}
}

@(private)
now_of :: proc(s: ^Store, env: Env) -> (u64, Reason) {
	now, ok := env.now(env.ctx)
	if !ok || now == 0 {return 0, .Clock}
	if now < s.img.header.watermark {return 0, .Clock} // observed rollback
	return now, .None
}

// Explicit creation of the first snapshot of an empty private directory.
op_create :: proc(path: string) -> (id: Digest, why: Reason) {
	s: Store
	if w := store_open(&s, path, true); w != .None {return {}, w}
	defer store_close(&s)
	return s.id, .None
}

// The clock of one resolve or invoke after its first trusted read: a later read
// that goes back is as unavailable as none. The first read passed the watermark,
// so every read that passes here does too.
@(private)
later_of :: proc(last: ^u64, env: Env) -> (u64, bool) {
	now, ok := env.now(env.ctx)
	if !ok || now < last^ {return 0, false}
	last^ = now
	return now, true
}

// One lifecycle change. Returns the slot after the confirmed change.
op_change :: proc(s: ^Store, kind: Change, route: int, a: Args, env: Env) -> (Slot, Reason) {
	if s.mode != .Ready {return {}, .Unknown_Write}
	if route < 0 || route >= ROUTES {return {}, .Invalid_Request}
	if a.store_id != s.id {return {}, .Wrong_Store}
	now, nw := now_of(s, env)
	if nw != .None {return {}, nw}
	slot := s.img.slots[route]
	req := Change_Request {
		kind                = kind,
		expected_generation = a.generation,
		expected_pin        = a.pin,
		now                 = now,
	}
	if kind == .Install || kind == .Upgrade {
		// The operator pin must name the linked revision; compare before any state change.
		lp, lw := verified_pin(route_id(route), a.release)
		if lw != .None {return {}, lw}
		req.release = a.release
		req.new_pin = a.new_pin
		req.linked_pin = lp
		if kind == .Install {
			// Install names the pin being installed. The slot is absent, so the current pin is zero.
			req.new_pin = a.pin
			req.expected_pin = {}
		}
	}
	snap: Snapshot
	defer snapshot_release(&snap)
	if kind == .Activate {
		if slot.state != .Inactive && slot.state != .Revoked {return slot, .Bad_State}
		if a.generation != slot.generation {return slot, .Stale}
		if a.pin != slot.pin {return slot, .Substituted}
		if now >= a.expires {return slot, .Expired}
		lp, lw := verified_pin(route_id(route), slot.release)
		if lw != .None {return slot, lw}
		if lp != slot.pin {return slot, .Substituted}
		ce, cok := ceilings_of(route, slot.release)
		if !cok {return slot, .Unsupported}
		g := Grant {
			owner      = u32(posix.geteuid()),
			store      = s.id,
			expiry     = a.expires,
			input_cap  = a.max_input if a.max_input != 0 else ce.input,
			output_cap = a.max_output if a.max_output != 0 else ce.output,
		}
		if g.input_cap > ce.input || g.output_cap > ce.output {return slot, .Limit}
		w: Reason
		// The grant's own limit, so a narrower activation reads no more than it grants.
		snap, w = input_snapshot(a.dir, a.leaf, g.input_cap, s, cancel_of(env), env.allocator)
		if w != .None {return slot, w}
		if snap.digest != a.content {return slot, .Target_Changed}
		g.target = snap.target
		req.grant = g
		req.ceilings = ce
	}
	next, aw := apply(slot, req)
	if aw != .None {return slot, aw}
	image := s.img
	image.slots[route] = next
	image.header.watermark = max(image.header.watermark, now)
	cell := Cell{slot = slot, mode = s.mode}
	pub, pw := publish(s, image, false)
	_, _, confirmed := publish_result(cell, next, pub)
	if pub == .Ambiguous {
		// Settle the handle by a locked reopen. No success is claimed either way.
		_, _ = store_reopen(s)
		if !confirmed {return slot, .Unknown_Write}
	}
	if !confirmed {
		if pw != .None {return slot, pw}
		return slot, .IO
	}
	return next, .None
}

Inspection :: struct {
	slot:     Slot,
	now:      u64,
	live:     bool, // active with unexpired authority
	verified: bool, // linked pin matches the immutable table and the stored pin
}

op_inspect :: proc(s: ^Store, route: int, expected: Digest, env: Env) -> (Inspection, Reason) {
	if s.mode != .Ready {return {}, .Unknown_Write}
	if route < 0 || route >= ROUTES {return {}, .Invalid_Request}
	if expected != s.id {return {}, .Wrong_Store}
	now, nw := now_of(s, env)
	if nw != .None {return {}, nw}
	slot := s.img.slots[route]
	r := Inspection{slot = slot, now = now}
	r.live = slot.state == .Active && now >= slot.grant.issued && now < slot.grant.expiry
	if slot.state != .Absent {
		lp, lw := verified_pin(route_id(route), slot.release)
		r.verified = lw == .None && lp == slot.pin
	}
	return r, .None
}

Prepared :: struct {
	slot:    Slot,
	ceil:    Ceilings,
	req:     Request,
	snap:    Snapshot,
	handler: catalog.Handler,
	now:     u64, // the trusted time this was prepared at
}

// `a` keeps the earlier call form; see snapshot_release.
prepared_release :: proc(p: ^Prepared, a: runtime.Allocator = {}) {
	snapshot_release(&p.snap)
}

// Everything that can refuse without touching the target, then the target snapshot.
@(private)
prepare :: proc(s: ^Store, route: int, a: Args, env: Env) -> (p: Prepared, why: Reason) {
	if s.mode != .Ready {return {}, .Unknown_Write}
	if route < 0 || route >= ROUTES {return {}, .Invalid_Request}
	if a.store_id != s.id {return {}, .Wrong_Store}
	if env.cancelled(env.ctx) {return {}, .Cancelled}
	now, nw := now_of(s, env)
	if nw != .None {return {}, nw}
	slot := s.img.slots[route]
	if slot.state != .Active {return {}, .Not_Active}
	if a.generation != slot.generation || slot.grant.generation != slot.generation {return {}, .Stale}
	if a.pin != slot.pin {return {}, .Substituted}
	if now >= slot.grant.expiry {return {}, .Expired}
	lp, lw := verified_pin(route_id(route), slot.release)
	if lw != .None {return {}, lw}
	if lp != slot.pin {return {}, .Substituted}
	ce, cok := ceilings_of(route, slot.release)
	if !cok {return {}, .Unsupported}
	input_cap := slot.grant.input_cap
	output_cap := slot.grant.output_cap
	if a.max_input != 0 {input_cap = a.max_input}
	if a.max_output != 0 {output_cap = a.max_output}
	if input_cap > slot.grant.input_cap || output_cap > slot.grant.output_cap {return {}, .Limit}
	reg, rok := catalog.registration_lookup(route_id(route), slot.release)
	if !rok {return {}, .Unsupported}
	snap, sw := input_snapshot(a.dir, a.leaf, input_cap, s, cancel_of(env), env.allocator)
	if sw != .None {return {}, sw}
	p.now = now
	p.slot = slot
	p.ceil = ce
	p.snap = snap
	p.handler = reg.handler
	p.req = Request {
		owner      = u32(posix.geteuid()),
		store      = s.id,
		route      = slot.route,
		release    = slot.release,
		pin        = a.pin,
		generation = a.generation,
		target     = snap.target,
		input_size = snap.size,
		input_cap  = input_cap,
		output_cap = output_cap,
	}
	return p, .None
}

Resolution :: struct {
	slot:       Slot,
	input_size: u64,
	input_cap:  u64,
	output_cap: u64,
}

// Metadata only. Never dispatches.
op_resolve :: proc(s: ^Store, route: int, a: Args, env: Env) -> (Resolution, Reason) {
	p, why := prepare(s, route, a, env)
	if why != .None {return {}, why}
	defer prepared_release(&p)
	ctx := Invoke_Ctx {
		env  = env,
		last = p.now,
	}
	hooks := Hooks {
		ctx       = &ctx,
		now       = hook_now,
		cancelled = hook_cancelled,
	}
	if w := decide_resolve(p.slot, p.ceil, p.req, s.mode, hooks); w != .None {return {}, w}
	return Resolution{slot = p.slot, input_size = p.req.input_size, input_cap = p.req.input_cap, output_cap = p.req.output_cap}, .None
}

@(private)
Invoke_Ctx :: struct {
	env:     Env,
	last:    u64, // the latest trusted time of this operation
	handler: catalog.Handler,
	release: u32,
	leaf:    string,
	input:   []u8,
	out_cap: u64,
	result:  Handler_Result,
}

@(private)
hook_now :: proc(ctx: rawptr) -> (u64, bool) {
	c := (^Invoke_Ctx)(ctx)
	return later_of(&c.last, c.env)
}

@(private)
hook_cancelled :: proc(ctx: rawptr) -> bool {
	c := (^Invoke_Ctx)(ctx)
	return c.env.cancelled(c.env.ctx)
}

@(private)
hook_dispatch :: proc(ctx: rawptr) -> Dispatch_Status {
	c := (^Invoke_Ctx)(ctx)
	if c.release == 1 {
		c.result = adapter_r1(c.handler, c.leaf, c.input, c.out_cap, c.env.allocator)
	} else {
		c.result = adapter_r2(c.handler, c.leaf, c.input, c.out_cap, c.env.allocator)
	}
	return c.result.status
}

Invocation :: struct {
	outcome:  Outcome,
	envelope: []u8, // a view of owner, only when confirmed
	owner:    []u8, // the whole allocation, released by invocation_release
	alloc:    runtime.Allocator, // owner's
}

// `a` keeps the earlier call form; see snapshot_release.
invocation_release :: proc(i: ^Invocation, a: runtime.Allocator = {}) {
	if i.owner != nil {delete(i.owner, i.alloc)}
	i^ = {}
}

// Recompute resolution under the lock, dispatch once and confirm. The envelope carries
// the result object and a confirmed receipt. It is never produced for a refused,
// cancelled, failed or uncertain attempt.
op_invoke :: proc(s: ^Store, route: int, a: Args, env: Env) -> (inv: Invocation, why: Reason) {
	p, pw := prepare(s, route, a, env)
	if pw != .None {return {}, pw}
	defer prepared_release(&p)
	ctx := Invoke_Ctx {
		env     = env,
		last    = p.now,
		handler = p.handler,
		release = p.slot.release,
		leaf    = a.leaf,
		input   = p.snap.bytes,
		out_cap = p.req.output_cap,
	}
	defer result_release(&ctx.result)
	hooks := Hooks {
		ctx       = &ctx,
		now       = hook_now,
		cancelled = hook_cancelled,
		dispatch  = hook_dispatch,
	}
	inv.outcome = decide_invoke(p.slot, p.ceil, p.req, s.mode, hooks)
	if !inv.outcome.confirmed {
		if inv.outcome.reason != .None {return inv, inv.outcome.reason}
		return inv, .Handler
	}
	body := ctx.result.body
	rd := sha256(body)
	attempt: [16]u8
	{
		x, y := attempt_bits()
		for i in 0 ..< 8 {
			attempt[i] = u8((x >> uint(8 * i)) & 255)
			attempt[8 + i] = u8((y >> uint(8 * i)) & 255)
		}
	}
	buf, err := make([]u8, len(body) + 1536, env.allocator)
	if err != nil {
		inv.outcome.confirmed = false
		return inv, .Allocation
	}
	o := out_make(buf)
	id := route_id(route)
	out_put(&o, `{"schema":"noko.connector.invoke/1","operation":"`)
	out_put(&o, id)
	out_put(&o, `","release":`)
	out_u64(&o, u64(p.slot.release))
	out_put(&o, `,"result":`)
	out_put(&o, string(body))
	out_put(&o, `,"receipt":{"status":"confirmed","attempt":"`)
	for b in attempt {
		out_byte(&o, hex_digit(b >> 4))
		out_byte(&o, hex_digit(b & 15))
	}
	out_put(&o, `","owner":`)
	out_u64(&o, u64(p.req.owner))
	out_put(&o, `,"store":"`)
	out_hex(&o, s.id)
	out_put(&o, `","generation":`)
	out_u64(&o, p.slot.generation)
	out_put(&o, `,"operation":"`)
	out_put(&o, id)
	out_put(&o, `","release":`)
	out_u64(&o, u64(p.slot.release))
	out_put(&o, `,"pin":"`)
	out_hex(&o, p.slot.pin)
	out_put(&o, `","inputDigest":"`)
	out_hex(&o, p.snap.digest)
	out_put(&o, `","resultDigest":"`)
	out_hex(&o, rd)
	out_put(&o, `","resultBytes":`)
	out_u64(&o, u64(len(body)))
	out_put(&o, "}}\n")
	if !o.ok || u64(o.n) > catalog.ENCODED_OUTPUT_BYTES {
		delete(buf, env.allocator)
		inv.outcome.confirmed = false
		return inv, .Limit
	}
	inv.owner = buf
	inv.alloc = env.allocator
	inv.envelope = buf[:o.n]
	return inv, .None
}
