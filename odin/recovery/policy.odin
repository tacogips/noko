package recovery

import "core:crypto/sha2"
import fr "../flowrun"
import rs "../runstate"

// D18 defaults in seconds: check 30, stall 180, grace 90, Nudge, two nudges
// and two replacements.
DEFAULT_CHECK_S :: 30
DEFAULT_STALL_S :: 180
DEFAULT_GRACE_S :: 90
DEFAULT_NUDGES :: 2
DEFAULT_REPLACEMENTS :: 2

@(private)
first_set :: proc(f: [4]Field, def: u64) -> u64 {
	for x in f {
		if x.set {return x.value}
	}
	return def
}

@(private)
to_ms :: proc(seconds: u64) -> (u64, bool) {
	if seconds > max(u64) / 1000 {return 0, false}
	return seconds * 1000, true
}

// Resolve per field from request, step, node and workflow layers, in that
// descending priority, over the built-in defaults.
resolve_policy :: proc(layers: [4]Layer) -> (p: Policy, st: Policy_Status) {
	enabled := true
	for l in layers {
		if l.monitoring != .Unset {
			enabled = l.monitoring == .Enabled
			break
		}
	}
	check_s := first_set([4]Field{layers[0].check_s, layers[1].check_s, layers[2].check_s, layers[3].check_s}, DEFAULT_CHECK_S)
	stall_s := first_set([4]Field{layers[0].stall_s, layers[1].stall_s, layers[2].stall_s, layers[3].stall_s}, DEFAULT_STALL_S)
	grace_s := first_set([4]Field{layers[0].grace_s, layers[1].grace_s, layers[2].grace_s, layers[3].grace_s}, DEFAULT_GRACE_S)
	nudges := first_set([4]Field{layers[0].max_nudges, layers[1].max_nudges, layers[2].max_nudges, layers[3].max_nudges}, DEFAULT_NUDGES)
	repl := first_set([4]Field{layers[0].max_replacements, layers[1].max_replacements, layers[2].max_replacements, layers[3].max_replacements}, DEFAULT_REPLACEMENTS)
	limit := first_set([4]Field{layers[0].final_limit, layers[1].final_limit, layers[2].final_limit, layers[3].final_limit}, DEFAULT_FINAL_BYTES)
	strategy := Strategy.Nudge
	for l in layers {
		if l.strategy_set {
			strategy = l.strategy
			break
		}
	}
	if nudges > MAX_CAP || repl > MAX_CAP {return {}, .Cap_Too_Large}
	if limit == 0 || limit > MAX_FINAL_BYTES {return {}, .Bad_Limit}
	p = Policy{enabled = enabled, strategy = strategy, max_nudges = u32(nudges), max_replacements = u32(repl), final_limit = limit}
	if !enabled {return p, .Ok}
	if check_s == 0 || stall_s == 0 || grace_s == 0 {return {}, .Zero_Interval}
	if check_s > stall_s {return {}, .Check_After_Stall}
	ok1, ok2, ok3: bool
	p.check_ms, ok1 = to_ms(check_s)
	p.stall_ms, ok2 = to_ms(stall_s)
	p.grace_ms, ok3 = to_ms(grace_s)
	if !ok1 || !ok2 || !ok3 || p.stall_ms > fr.MAX_DEADLINE_MS || p.grace_ms > fr.MAX_DEADLINE_MS {
		return {}, .Overflow
	}
	return p, .Ok
}

policy_valid :: proc(p: Policy) -> bool {
	if p.max_nudges > MAX_CAP || p.max_replacements > MAX_CAP || p.final_limit == 0 ||
	   p.final_limit > MAX_FINAL_BYTES || u8(p.strategy) > u8(max(Strategy)) {
		return false
	}
	if !p.enabled {return p.check_ms == 0 && p.stall_ms == 0 && p.grace_ms == 0}
	return p.check_ms > 0 && p.stall_ms > 0 && p.grace_ms > 0 && p.check_ms <= p.stall_ms &&
	       p.stall_ms <= fr.MAX_DEADLINE_MS && p.grace_ms <= fr.MAX_DEADLINE_MS
}

@(private)
put_u64 :: proc(buf: []u8, n: ^int, v: u64) {
	for i in 0 ..< 8 {buf[n^ + i] = u8(v >> (8 * u64(i)))}
	n^ += 8
}

policy_digest :: proc(p: Policy) -> (out: [32]u8) {
	// Field order and little-endian encoding are part of the persisted digest.
	fields := [?]u64{
		p.enabled ? 1 : 0, p.check_ms, p.stall_ms, p.grace_ms,
		u64(p.strategy), u64(p.max_nudges), u64(p.max_replacements), p.final_limit,
	}
	buf: [size_of(fields)]u8
	n := 0
	for field in fields {
		put_u64(buf[:], &n, field)
	}
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, buf[:n])
	sha2.final(&ctx, out[:])
	return
}

// Bind a validated header, the first host reservation and the immutable
// resolved policy. Allocation free; the caller owns the Engine.
init :: proc(e: ^Engine, h: rs.Header, p: Policy, first: rs.Key, head_revision, now_ms: u64) -> Init_Status {
	if e == nil {return .Bad_Target}
	e^ = {}
	if !rs.header_valid(h) {return .Bad_Header}
	if !policy_valid(p) || (h.watch != .Off && (!p.enabled || p.stall_ms != h.stall_ms)) {return .Bad_Policy}
	if first.identity != h.identity || first.attempt == 0 || first.ticket.run_id != h.identity.run_id ||
	   first.ticket.serial == 0 {
		return .Bad_Key
	}
	if _, ok := fr.remaining_ms(h.start_ms, now_ms, h.deadline_ms); !ok {return .Bad_Time}
	e.ready = true
	e.header = h
	e.first = first
	e.policy = p
	e.digest = policy_digest(p)
	e.revision = INIT_REVISION
	e.head = head_revision
	e.last_ms = now_ms
	return .Ok
}
