package recovery

import "core:crypto/sha2"
import rs "../runstate"

// A value-only projection of the decision state. It is a canonical image, not
// a storage claim: the host stores it with its runstore commit and restore
// authenticates it against that independent head, identity and commitment.
// A self-consistent image alone never establishes freshness. The image holds
// ids, counts, times and closed codes only, never prompts, credentials or
// freeform responses.
IMAGE_MAX :: 1 << 18
IMAGE_MAGIC :: u64(0x3130304743523352)

Restore_Status :: enum u8 {Ok, Malformed, Forged, Stale, Wrong_Identity, Bad_Target}

Restore_Expect :: struct {
	identity: rs.Identity,
	head_revision: u64,
	commitment: [32]u8,
}

@(private)
Cursor :: struct {
	buf: []u8,
	pos: int,
	write, ok: bool,
}

@(private)
c_u64 :: proc(c: ^Cursor, v: ^u64) {
	if !c.ok {return}
	if c.pos + 8 > len(c.buf) {
		c.ok = false
		return
	}
	if c.write {
		for i in 0 ..< 8 {c.buf[c.pos + i] = u8(v^ >> (8 * u64(i)))}
	} else {
		x: u64
		for i in 0 ..< 8 {x |= u64(c.buf[c.pos + i]) << (8 * u64(i))}
		v^ = x
	}
	c.pos += 8
}

@(private)
c_u32 :: proc(c: ^Cursor, v: ^u32) {
	x := u64(v^)
	c_u64(c, &x)
	if !c.write {
		if x > u64(max(u32)) {c.ok = false}
		v^ = u32(x)
	}
}

@(private)
c_bool :: proc(c: ^Cursor, v: ^bool) {
	x := u64(1 if v^ else 0)
	c_u64(c, &x)
	if !c.write {
		if x > 1 {c.ok = false}
		v^ = x == 1
	}
}

@(private)
c_enum :: proc(c: ^Cursor, p: rawptr, top: u8) {
	v := (^u8)(p)
	x := u64(v^)
	c_u64(c, &x)
	if !c.write {
		if x > u64(top) {c.ok = false}
		v^ = u8(x)
	}
}

@(private)
c_hash :: proc(c: ^Cursor, h: ^[32]u8) {
	for i in 0 ..< 4 {
		x: u64
		if c.write {
			for j in 0 ..< 8 {x |= u64(h[i * 8 + j]) << (8 * u64(j))}
		}
		c_u64(c, &x)
		if !c.write {
			for j in 0 ..< 8 {h[i * 8 + j] = u8(x >> (8 * u64(j)))}
		}
	}
}

@(private)
c_key :: proc(c: ^Cursor, k: ^rs.Key) {
	c_u64(c, &k.identity.run_id)
	c_hash(c, &k.identity.definition)
	c_hash(c, &k.identity.policy)
	c_u64(c, &k.ticket.run_id)
	c_u32(c, &k.ticket.serial)
	c_u32(c, &k.ticket.step)
	c_u32(c, &k.ticket.wave)
	c_u32(c, &k.ticket.item)
	c_u64(c, &k.attempt)
}

@(private)
c_auth :: proc(c: ^Cursor, a: ^Auth) {
	c_u64(c, &a.request)
	c_key(c, &a.key)
	c_u64(c, &a.input_rev)
	c_u32(c, &a.route)
	c_u64(c, &a.revision)
	c_u64(c, &a.grant_ref)
	c_u64(c, &a.charge_ref)
	c_u32(c, &a.units)
	c_u32(c, &a.limit)
}

@(private)
c_request :: proc(c: ^Cursor, r: ^Request) {
	c_u64(c, &r.id)
	c_enum(c, &r.op, u8(Op.Usage))
	c_key(c, &r.key)
	c_key(c, &r.parent)
	c_u64(c, &r.seq)
	c_u64(c, &r.input_rev)
	c_u64(c, &r.final_bytes)
	c_auth(c, &r.auth)
	c_enum(c, &r.progress, u8(Progress_Kind.Workspace))
	c_enum(c, &r.outcome, u8(Outcome.Refused))
	c_enum(c, &r.nudge, u8(Nudge_Result.Unknown))
	c_u32(c, &r.ordinal)
	c_bool(c, &r.cost.present)
	c_u64(c, &r.cost.units)
}

@(private)
c_effect :: proc(c: ^Cursor, f: ^Effect) {
	c_enum(c, &f.kind, u8(Effect_Kind.Stop_Attempt))
	c_key(c, &f.key)
	c_u32(c, &f.ordinal)
	c_enum(c, &f.mode, u8(Mode.Explicit))
	c_u64(c, &f.input_rev)
	c_u64(c, &f.final_bytes)
	c_enum(c, &f.reason, u8(Stop_Reason.Uncertain))
}

@(private)
c_receipt :: proc(c: ^Cursor, r: ^Receipt) {
	c_u64(c, &r.id)
	c_request(c, &r.intent)
	c_u64(c, &r.revision)
	c_enum(c, &r.status, u8(Status.Latched))
	c_enum(c, &r.reason, u8(Reason.Monitoring_Off))
	c_effect(c, &r.effect)
	c_u32(c, &r.attempt)
}

@(private)
c_nudge :: proc(c: ^Cursor, n: ^Nudge) {
	c_u32(c, &n.ordinal)
	c_enum(c, &n.state, u8(Nudge_State.Answered))
	c_u64(c, &n.claim_ms)
	c_u64(c, &n.delivery_ms)
	c_u64(c, &n.epoch)
	c_u64(c, &n.grant_ref)
	c_u64(c, &n.charge_ref)
}

@(private)
c_attempt :: proc(c: ^Cursor, a: ^Attempt) {
	c_key(c, &a.key)
	c_enum(c, &a.mode, u8(Mode.Explicit))
	c_enum(c, &a.phase, u8(Phase.Closed))
	c_enum(c, &a.result, u8(Result_Kind.Fenced))
	c_u64(c, &a.input_rev)
	c_u64(c, &a.final_bytes)
	c_u64(c, &a.grant_ref)
	c_u64(c, &a.charge_ref)
	c_u64(c, &a.claim_ms)
	c_u64(c, &a.start_ms)
	c_u64(c, &a.last_progress_ms)
	c_u64(c, &a.last_heartbeat_ms)
	c_u64(c, &a.last_seq)
	c_u64(c, &a.epoch)
	c_u32(c, &a.launches)
	c_u32(c, &a.nudges)
	c_u32(c, &a.late_results)
	c_enum(c, &a.stop, u8(Stop_Reason.Uncertain))
	c_enum(c, &a.plan, u8(Next.Explicit))
	c_enum(c, &a.usage, u8(Usage_State.Reported))
	c_u64(c, &a.units)
}

@(private)
c_engine :: proc(c: ^Cursor, e: ^Engine) {
	magic := IMAGE_MAGIC
	c_u64(c, &magic)
	if !c.write && magic != IMAGE_MAGIC {c.ok = false}
	c_bool(c, &e.ready)
	c_key(c, &e.first)
	c_u64(c, &e.header.identity.run_id)
	c_hash(c, &e.header.identity.definition)
	c_hash(c, &e.header.identity.policy)
	c_u32(c, &e.header.limit)
	c_u64(c, &e.header.start_ms)
	c_u64(c, &e.header.deadline_ms)
	c_u64(c, &e.header.stall_ms)
	c_bool(c, &e.policy.enabled)
	c_u64(c, &e.policy.check_ms)
	c_u64(c, &e.policy.stall_ms)
	c_u64(c, &e.policy.grace_ms)
	c_enum(c, &e.policy.strategy, u8(Strategy.Rerun))
	c_u32(c, &e.policy.max_nudges)
	c_u32(c, &e.policy.max_replacements)
	c_u64(c, &e.policy.final_limit)
	c_hash(c, &e.digest)
	c_u64(c, &e.revision)
	c_u64(c, &e.head)
	c_u64(c, &e.last_ms)
	c_enum(c, &e.cause, u8(Cause.Internal))
	c_enum(c, &e.next, u8(Next.Explicit))
	c_u32(c, &e.allowance_used)
	c_u32(c, &e.attempt_n)
	c_u32(c, &e.receipt_n)
	if !c.ok || e.attempt_n > MAX_ATTEMPTS || e.receipt_n > MAX_REQUESTS {
		c.ok = false
		return
	}
	for i in 0 ..< int(e.attempt_n) {
		c_attempt(c, &e.attempts[i])
		if !c.ok {return}
		if e.attempts[i].nudges > MAX_NUDGES {
			c.ok = false
			return
		}
		for j in 0 ..< int(e.attempts[i].nudges) {c_nudge(c, &e.nudges[i][j])}
	}
	for i in 0 ..< int(e.receipt_n) {c_receipt(c, &e.receipts[i])}
}

image_digest :: proc(data: []u8) -> (out: [32]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	sha2.final(&ctx, out[:])
	return
}

// Structural validation of a decoded or live state. Checks lengths, tags,
// uniqueness, links, phases, clock order, charges and counts.
validate :: proc(e: ^Engine) -> bool {
	if e == nil || !e.ready || e.revision == 0 || e.revision > MAX_REVISION || !rs.header_valid(e.header) ||
	   !policy_valid(e.policy) || e.digest != policy_digest(e.policy) {
		return false
	}
	if e.attempt_n > MAX_ATTEMPTS || e.receipt_n > MAX_REQUESTS || e.first.identity != e.header.identity ||
	   e.first.attempt == 0 || e.last_ms < e.header.start_ms {
		return false
	}
	live := 0
	charged: u32 = 0
	succeeded := 0
	prev: u64
	refs: [MAX_ATTEMPTS * (2 + 2 * MAX_NUDGES)]u64
	ref_n := 0
	for i in 0 ..< MAX_ATTEMPTS {
		for j in 0 ..< MAX_NUDGES {
			n := &e.nudges[i][j]
			if (i >= int(e.attempt_n) || j >= int(e.attempts[i].nudges)) &&
			   (n.state != .Free || n.ordinal != 0 || n.claim_ms != 0 || n.grant_ref != 0 || n.charge_ref != 0) {
				return false
			}
		}
		a := &e.attempts[i]
		if i >= int(e.attempt_n) && (a.phase != .None || a.key != (rs.Key{}) || a.launches != 0 || a.input_rev != 0 || a.nudges != 0) {
			return false
		}
	}
	for i in 0 ..< int(e.attempt_n) {
		a := &e.attempts[i]
		if a.key.identity != e.header.identity || a.key.ticket.run_id != e.header.identity.run_id ||
		   a.key.attempt == 0 || a.key.attempt <= prev || a.phase == .None || a.launches > 1 {
			return false
		}
		prev = a.key.attempt
		if (i == 0) != (a.mode == .Initial) || (i == 0 && a.key != e.first) {return false}
		if a.claim_ms > e.last_ms || a.start_ms > e.last_ms || a.last_progress_ms > a.last_heartbeat_ms ||
		   a.last_heartbeat_ms > e.last_ms || a.last_progress_ms < a.start_ms || (a.start_ms != 0 && a.start_ms < a.claim_ms) {
			return false
		}
		is_local := a.result == .Local_Overflow
		switch a.phase {
		case .None: return false
		case .Claimed:
			if a.result != .Pending || a.launches != 0 || a.last_seq != 0 {return false}
		case .Started:
			if a.result != .Pending || a.launches != 1 || a.last_seq == 0 {return false}
		case .Stopping:
			if a.result != .Pending || a.stop == .None {return false}
		case .Fenced:
			if (a.result != .Stalled && a.result != .Fenced) || a.stop == .None {return false}
		case .Closed:
			if a.result == .Pending || a.result == .Stalled || a.result == .Fenced {return false}
			if is_local != (a.launches == 0) {return false}
		}
		if a.phase == .Claimed || a.phase == .Started || a.phase == .Stopping {
			live += 1
			if i != int(e.attempt_n) - 1 {return false}
		}
		if is_local {
			if a.final_bytes <= e.policy.final_limit || a.phase != .Closed || a.grant_ref != 0 ||
			   a.charge_ref != 0 || a.usage != .Pending || a.nudges != 0 {
				return false
			}
		} else {
			if a.grant_ref == 0 || a.charge_ref == 0 || a.final_bytes == 0 || a.final_bytes > e.policy.final_limit ||
			   a.input_rev == 0 {
				return false
			}
			if a.mode != .Initial {charged += 1}
		}
		if a.result == .Succeeded {succeeded += 1}
		if (a.result == .Provider_Overflow || a.result == .Succeeded) && a.launches != 1 {return false}
		if a.usage != .Reported && a.units != 0 {return false}
		if a.usage != .Pending && a.launches != 1 {return false}
		if a.nudges > e.policy.max_nudges || (a.nudges > 0 && a.launches != 1) {return false}
		if !is_local {
			refs[ref_n] = a.grant_ref
			refs[ref_n + 1] = a.charge_ref
			ref_n += 2
		}
		for j in 0 ..< int(a.nudges) {
			n := &e.nudges[i][j]
			if n.ordinal != u32(j + 1) || n.state == .Free || n.claim_ms > e.last_ms || n.epoch > a.epoch ||
			   n.grant_ref == 0 || n.charge_ref == 0 || (j + 1 < int(a.nudges) && n.state != .Answered) {
				return false
			}
			if n.state == .Delivered && (n.delivery_ms < n.claim_ms || n.delivery_ms > e.last_ms) {return false}
			if n.state != .Delivered && n.delivery_ms != 0 && n.state != .Answered {return false}
			refs[ref_n] = n.grant_ref
			refs[ref_n + 1] = n.charge_ref
			ref_n += 2
		}
	}
	for i in 0 ..< ref_n {
		for j in i + 1 ..< ref_n {
			if refs[i] == refs[j] {return false}
		}
	}
	if live > 1 || charged != e.allowance_used || e.allowance_used > e.policy.max_replacements || succeeded > 1 {
		return false
	}
	if e.cause != .None && e.next != .None {return false}
	if e.next != .None && live != 0 {return false}
	if e.cause == .Succeeded && (succeeded != 1 || live != 0) {return false}
	if e.cause != .Succeeded && succeeded != 0 {return false}
	if e.cause == .None && live == 0 && e.next == .None && e.attempt_n != 0 {return false}
	if e.attempt_n > 0 {
		last := &e.attempts[e.attempt_n - 1]
		#partial switch e.next {
		case .Rerun, .Handover:
			if last.phase != .Fenced || last.result != .Stalled || last.plan != e.next {return false}
		case .Explicit:
			if last.phase != .Closed || (last.result != .Failed && last.result != .Local_Overflow &&
			   last.result != .Provider_Overflow) {
				return false
			}
		}
	} else if e.next != .None || e.allowance_used != 0 {
		return false
	}
	var_last_rev: u64 = 2
	for i in 0 ..< int(e.receipt_n) {
		r := &e.receipts[i]
		if r.id == 0 || r.intent.id != r.id || !canonical(r.intent) || r.revision < var_last_rev ||
		   r.revision > e.revision || r.attempt > e.attempt_n {
			return false
		}
		var_last_rev = r.revision
		for j in 0 ..< i {
			if e.receipts[j].id == r.id {return false}
		}
		if r.effect.kind == .Launch && (r.attempt == 0 || e.attempts[r.attempt - 1].key != r.effect.key) {return false}
	}
	return true
}

// Export a validated state. The commitment must be stored by the host with
// its runstore commit.
export :: proc(e: ^Engine, out: []u8) -> (n: int, commitment: [32]u8, ok: bool) {
	if e == nil || !validate(e) {return}
	c := Cursor{buf = out, write = true, ok = true}
	c_engine(&c, e)
	if !c.ok {return}
	return c.pos, image_digest(out[:c.pos]), true
}

// Restore into dst through tmp so a refusal never partially imports. Stale
// head is reported separately from malformed or forged data.
restore :: proc(dst, tmp: ^Engine, data: []u8, want: Restore_Expect) -> Restore_Status {
	if dst == nil || tmp == nil || dst == tmp {return .Bad_Target}
	if len(data) == 0 || len(data) > IMAGE_MAX {return .Malformed}
	tmp^ = {}
	c := Cursor{buf = data, ok = true}
	c_engine(&c, tmp)
	if !c.ok || c.pos != len(data) || !validate(tmp) {
		tmp^ = {}
		return .Malformed
	}
	if tmp.header.identity != want.identity {
		tmp^ = {}
		return .Wrong_Identity
	}
	if tmp.head < want.head_revision {
		tmp^ = {}
		return .Stale
	}
	if tmp.head > want.head_revision || image_digest(data) != want.commitment {
		tmp^ = {}
		return .Forged
	}
	dst^ = tmp^
	return .Ok
}
