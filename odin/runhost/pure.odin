package runhost

// Pure coordinator decisions and canonical hashes. These value comparisons
// alone give no access to native starts or journal writes: a Right is
// minted only by the coordinator from an acknowledged Dispatch append, and
// a matching reply is honoured only through the sampled settlement path.

import fr "../flowrun"
import rs "../runstate"
import st "../runstore"
import "core:crypto/sha2"

@(private)
put_le :: proc "contextless" (dst: []u8, value: u64) {
	for i in 0 ..< len(dst) {
		dst[i] = u8((value >> uint(8 * i)) & 255)
	}
}

@(private)
sha256 :: proc(data: []u8) -> [32]u8 {
	ctx: sha2.Context_256
	out: [32]u8
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	sha2.final(&ctx, out[:])
	return out
}

@(private)
sha256_parts :: proc(a: []u8, b: []u8) -> [32]u8 {
	ctx: sha2.Context_256
	out: [32]u8
	sha2.init_256(&ctx)
	sha2.update(&ctx, a)
	sha2.update(&ctx, b)
	sha2.final(&ctx, out[:])
	return out
}

// Consume a one-use start right. Marked spent before returning true; on any
// refusal the caller discards the right. Never copies authority: the right
// must still match the live Dispatched slot at this dispatch revision.
consume_start :: proc(right: ^Right, obs: Start_Observation) -> bool {
	if right == nil || !right.present || right.spent {
		return false
	}
	if right.key != obs.live_key || !obs.has_live ||
	   right.dispatch_revision != obs.dispatch_revision ||
	   !obs.owner_ok || !obs.has_authority || obs.cancelled || !obs.clock_ok ||
	   !obs.remaining_ok || obs.terminal {
		return false
	}
	right.spent = true
	return true
}

// A reply matches only the spent start, in the same acquisition and slot
// generation, for a key still Dispatched. Stale deliveries change nothing.
matches_reply :: proc(slot: Slot, active: []rs.Active, env: Envelope) -> bool {
	if !slot.in_use || !slot.reply_outstanding || !slot.right.present || !slot.right.spent {
		return false
	}
	if env.slot_generation != slot.generation || env.owner_token != slot.owner_token ||
	   env.owner_token == 0 || env.key != slot.right.key ||
	   env.dispatch_revision != slot.right.dispatch_revision {
		return false
	}
	for entry in active {
		if entry.key == env.key && entry.phase == .Dispatched &&
		   entry.dispatch_revision == env.dispatch_revision {
			return true
		}
	}
	return false
}

// Grant fingerprint: presence byte, then executable, working directory,
// home and model in order, each a u32 little-endian length plus exact bytes.
// An absent group hashes only the zero byte. Grant strings are never stored.
grant_fingerprint :: proc(has_grant: bool, grant: fr.Grant) -> [32]u8 {
	ctx: sha2.Context_256
	out: [32]u8
	sha2.init_256(&ctx)
	if !has_grant {
		zero := [1]u8{0}
		sha2.update(&ctx, zero[:])
		sha2.final(&ctx, out[:])
		return out
	}
	sha2.update(&ctx, transmute([]u8)string("\x01"))
	fields := [4]string{grant.executable, grant.working_dir, grant.home, grant.model}
	for f in fields {
		lenb: [4]u8
		put_le(lenb[:], u64(u32(len(f))))
		sha2.update(&ctx, lenb[:])
		if len(f) > 0 {
			sha2.update(&ctx, transmute([]u8)f)
		}
	}
	sha2.final(&ctx, out[:])
	return out
}

// Policy preimage, exactly 129 bytes (53-byte ASCII tag plus 76 bytes of
// fingerprint, boot UUID and little-endian integers): fixed ASCII prefix,
// grant fingerprint, boot UUID, then limit u32 and start/deadline/stall
// u64 little-endian.
policy_digest :: proc(
	fingerprint: [32]u8, boot: [16]u8, limit: u32, start_ms: u64, deadline_ms: u64, stall_ms: u64,
	rule := Access_Rule.Locked_V1,
) -> [32]u8 {
	fp := fingerprint
	bt := boot
	buf: [129]u8
	prefix := POLICY_PREFIX_V2 if rule == .Node_Access_V2 else POLICY_PREFIX
	n := copy(buf[:], prefix)
	copy(buf[n:n + 32], fp[:])
	n += 32
	copy(buf[n:n + 16], bt[:])
	n += 16
	put_le(buf[n:n + 4], u64(limit))
	n += 4
	put_le(buf[n:n + 8], start_ms)
	n += 8
	put_le(buf[n:n + 8], deadline_ms)
	n += 8
	put_le(buf[n:n + 8], stall_ms)
	return sha256(buf[:])
}

// Which generation of policy_digest produced a committed digest, if either.
policy_rule :: proc(
	stored, fingerprint: [32]u8, boot: [16]u8, limit: u32, start_ms, deadline_ms, stall_ms: u64,
) -> (Access_Rule, bool) {
	for rule in ([2]Access_Rule{.Node_Access_V2, .Locked_V1}) {
		if policy_digest(fingerprint, boot, limit, start_ms, deadline_ms, stall_ms, rule) == stored {
			return rule, true
		}
	}
	return {}, false
}

// Canonical result-hash preimage, exactly 140 bytes: identity (run,
// definition, policy), ticket (run, serial/step/wave/item), attempt, and
// the output Ref (size, hash), integers little-endian.
result_hash_input :: proc(key: rs.Key, ref: rs.Ref) -> [140]u8 {
	kd := key.identity.definition
	kp := key.identity.policy
	rh := ref.hash
	buf: [140]u8
	n := 0
	put_le(buf[n:n + 8], key.identity.run_id)
	n += 8
	copy(buf[n:n + 32], kd[:])
	n += 32
	copy(buf[n:n + 32], kp[:])
	n += 32
	put_le(buf[n:n + 8], key.ticket.run_id)
	n += 8
	put_le(buf[n:n + 4], u64(key.ticket.serial))
	n += 4
	put_le(buf[n:n + 4], u64(key.ticket.step))
	n += 4
	put_le(buf[n:n + 4], u64(key.ticket.wave))
	n += 4
	put_le(buf[n:n + 4], u64(key.ticket.item))
	n += 4
	put_le(buf[n:n + 8], key.attempt)
	n += 8
	put_le(buf[n:n + 4], u64(ref.size))
	n += 4
	copy(buf[n:n + 32], rh[:])
	return buf
}

hex_lower :: proc(dst: []u8, src: []u8) -> int {
	digits := "0123456789abcdef"
	n := 0
	for b in src {
		if n + 2 > len(dst) {
			return n
		}
		dst[n] = digits[b >> 4]
		dst[n + 1] = digits[b & 15]
		n += 2
	}
	return n
}

// Result blob name: "r-" plus the lowercase hex SHA-256 of the canonical
// (key, ref) input, 66 bytes total.
result_name :: proc(key: rs.Key, ref: rs.Ref) -> (name: [66]u8) {
	input := result_hash_input(key, ref)
	digest := sha256(input[:])
	copy(name[:2], "r-")
	_ = hex_lower(name[2:], digest[:])
	return name
}

@(private)
id_hex :: proc(id: u64) -> (name: [16]u8) {
	digits := "0123456789abcdef"
	v := id
	for i in 0 ..< 16 {
		name[15 - i] = digits[int(v & 15)]
		v >>= 4
	}
	return name
}

// Binding, exactly 232 bytes: magic, the 144-byte runstore header, boot
// UUID, grant fingerprint, then SHA-256 of all preceding bytes.
build_binding :: proc(header: rs.Header, boot: [16]u8, fingerprint: [32]u8, contract := st.Contract.V1) -> ([BINDING_BYTES]u8, bool) {
	return build_binding_magic(BINDING_MAGIC, header, boot, fingerprint, contract)
}

// Model-switch runs use the dedicated binding version: identical layout, but
// the fingerprint field commits the sealed model manifest, never a bare grant.
build_binding_v2 :: proc(header: rs.Header, boot: [16]u8, commitment: [32]u8) -> ([BINDING_BYTES]u8, bool) {
	return build_binding_magic(BINDING_MAGIC_V2, header, boot, commitment)
}

binding_is_v2 :: proc(bytes: []u8) -> bool {
	kind, _ := binding_class(bytes)
	return kind == .Model
}

// Launch-profile runs: identical layout; the field commits the sealed profile
// manifest (catalog, default and every launch fingerprint).
build_binding_v3 :: proc(header: rs.Header, boot: [16]u8, commitment: [32]u8) -> ([BINDING_BYTES]u8, bool) {
	return build_binding_magic(BINDING_MAGIC_V3, header, boot, commitment)
}

binding_is_v3 :: proc(bytes: []u8) -> bool {
	kind, _ := binding_class(bytes)
	return kind == .Profile
}

// Derived children. The layout is identical and the fingerprint field holds the
// grant commitment. The lineage manifest and the seed are bound through the
// derived policy, so only derived_binding_check accepts this magic.
build_binding_derived :: proc(header: rs.Header, boot: [16]u8, grant: [32]u8) -> ([BINDING_BYTES]u8, bool) {
	return build_binding_magic(BINDING_MAGIC_DERIVED, header, boot, grant)
}

binding_is_derived :: proc(bytes: []u8) -> bool {
	return len(bytes) == BINDING_BYTES && string(bytes[:8]) == BINDING_MAGIC_DERIVED
}

// Review runs: identical layout under the dedicated review marker.
build_binding_review :: proc(header: rs.Header, boot: [16]u8, fingerprint: [32]u8) -> ([BINDING_BYTES]u8, bool) {
	return build_binding_magic(BINDING_MAGIC_REVIEW, header, boot, fingerprint)
}

binding_is_review :: proc(bytes: []u8) -> bool {
	return len(bytes) >= 8 && string(bytes[:8]) == BINDING_MAGIC_REVIEW
}

// Accepts only the review marker. Any other magic fails closed.
decode_binding_review :: proc(bytes: []u8) -> (header: rs.Header, boot: [16]u8, fingerprint: [32]u8, ok: bool) {
	if len(bytes) != BINDING_BYTES || !binding_is_review(bytes) {
		return {}, {}, {}, false
	}
	digest := sha256(bytes[:200])
	for b, i in digest {
		if b != bytes[200 + i] {
			return {}, {}, {}, false
		}
	}
	h, hok := st.decode_header(bytes[8:8 + st.HEADER_BYTES])
	if !hok {
		return {}, {}, {}, false
	}
	copy(boot[:], bytes[152:168])
	copy(fingerprint[:], bytes[168:200])
	return h, boot, fingerprint, true
}

@(private)
build_binding_magic :: proc(magic: string, header: rs.Header, boot: [16]u8, fingerprint: [32]u8, contract := st.Contract.V1) -> ([BINDING_BYTES]u8, bool) {
	// A command run has its own binding shape: build_binding_command.
	if header.commands {
		return {}, false
	}
	enc, ok := st.encode_header(header, contract)
	if !ok {
		return {}, false
	}
	bt := boot
	fpp := fingerprint
	out: [BINDING_BYTES]u8
	copy(out[:8], magic)
	copy(out[8:8 + st.HEADER_BYTES], enc[:])
	copy(out[152:168], bt[:])
	copy(out[168:200], fpp[:])
	digest := sha256(out[:200])
	copy(out[200:], digest[:])
	return out, true
}

decode_binding :: proc(bytes: []u8) -> (header: rs.Header, boot: [16]u8, fingerprint: [32]u8, ok: bool) {
	header, boot, fingerprint, _, ok = decode_binding_contract(bytes)
	return
}

// Same checks, and also reports the framing contract the embedded hashed
// header declares. A caller that opens a journal passes it on to the store.
// Argv never selects it. This is not the window selector decode_binding_any.
decode_binding_contract :: proc(bytes: []u8) -> (header: rs.Header, boot: [16]u8, fingerprint: [32]u8, contract: st.Contract, ok: bool) {
	// The envelope (layout and digest) is shared by plain, plan and derived
	// magics. Which policy the magic means is decided by the caller.
	if kind, _ := binding_class(bytes); kind == .Invalid && !binding_is_derived(bytes) {
		return {}, {}, {}, {}, false
	}
	header, boot, fingerprint, contract, ok = decode_binding_envelope(bytes)
	// A plan magic never carries the version two contract, except that exactly
	// NOKOPLN1 with it is the binding of a command run and NOKOHST2 with it that
	// of a dynamic fan-out run. An older binary refuses either before it writes.
	if ok && contract == .V2 {
		switch string(bytes[:8]) {
		case BINDING_MAGIC_PLAN:
			header.commands = true
			contract = .V1
		case BINDING_MAGIC_V2:
			header.commands, header.dynamic_items = true, true
			contract = .V1
		case BINDING_MAGIC_PLAN_MODEL, BINDING_MAGIC_PLAN_PROFILE, BINDING_MAGIC_HTTP:
			return {}, {}, {}, {}, false
		}
	}
	return
}

// Layout, checksum and header only. The caller has already classified the
// magic, so a catalog binding decodes here and never through decode_binding.
// A catalog binding only ever carries the version one contract.
@(private)
decode_binding_body :: proc(bytes: []u8) -> (header: rs.Header, boot: [16]u8, fingerprint: [32]u8, ok: bool) {
	h, b, fp, contract, valid := decode_binding_envelope(bytes)
	if !valid || contract != .V1 {
		return {}, {}, {}, false
	}
	return h, b, fp, true
}

@(private)
decode_binding_envelope :: proc(bytes: []u8) -> (header: rs.Header, boot: [16]u8, fingerprint: [32]u8, contract: st.Contract, ok: bool) {
	if len(bytes) != BINDING_BYTES {
		return {}, {}, {}, {}, false
	}
	digest := sha256(bytes[:200])
	for b, i in digest {
		if b != bytes[200 + i] {
			return {}, {}, {}, {}, false
		}
	}
	h, c, hok := st.decode_header_any(bytes[8:8 + st.HEADER_BYTES])
	// No binding embeds a command journal header.
	if !hok || h.commands {
		return {}, {}, {}, {}, false
	}
	copy(boot[:], bytes[152:168])
	copy(fingerprint[:], bytes[168:200])
	return h, boot, fingerprint, c, true
}

@(private)
ref_of :: proc(data: []u8) -> rs.Ref {
	return {size = u32(len(data)), hash = sha256(data)}
}
