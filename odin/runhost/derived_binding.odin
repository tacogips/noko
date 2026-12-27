package runhost

// Immutable lineage manifest and the NOKODRV1 binding of a derived child.
// The manifest holds references only: run IDs, keys, sizes and digests. No
// agent text, input bytes, grant, path or workspace is serialized. Its digest
// and the grant commitment feed rs.derived_policy together with the seed
// commitment, so the journal policy covers all three. Every reader goes
// through derived_binding_check and never derives a policy of its own.
//
// Manifest layout, fixed LINEAGE_BYTES, integers little-endian:
//   magic NKOLIN01, child u64, parent u64, parent head revision u64,
//   parent chain digest, parent definition, child definition, boot UUID,
//   grant commitment, limit u32, start/deadline/stall u64, seed kind u8,
//   input form u8, base_used u32, step u32, origin count u32, input Ref,
//   seed commitment, eight origin slots (Key then Ref), SHA-256 of the
//   preceding bytes.

import fr "../flowrun"
import rs "../runstate"
import "core:crypto/sha2"

LINEAGE_MAGIC :: "NKOLIN01"
LINEAGE_MAGIC_V2 :: "NKOLIN02"
LINEAGE_DOMAIN_V2 :: "noko.runhost.lineage-manifest.v2"
LINEAGE_DOMAIN :: "noko.runhost.lineage-manifest.v1"
LINEAGE_KEY_BYTES :: 104
LINEAGE_REF_BYTES :: 36
LINEAGE_ORIGIN_BYTES :: LINEAGE_KEY_BYTES + LINEAGE_REF_BYTES
LINEAGE_FIXED_BYTES :: 286
LINEAGE_BYTES :: LINEAGE_FIXED_BYTES + fr.MAX_ITEMS * LINEAGE_ORIGIN_BYTES + 32

// How the seed input is formed from the ordered origins. Empty is an entry
// selection or a worker wave. Single carries the one predecessor text as is.
// Joined is the canonical compact JSON array of every origin text in order.
Input_Form :: enum u8 {Empty, Single, Joined}

// One immutable origin: the full key of the accepted agent success and the
// size and digest of its result text.
Origin_Ref :: struct {
	key: rs.Key,
	ref: rs.Ref,
}

Lineage :: struct {
	child, parent, revision:  u64,
	chain, parent_definition: [32]u8,
	definition:               [32]u8,
	boot:                     [16]u8,
	grant:                    [32]u8,
	limit:                    u32,
	start_ms, deadline_ms, stall_ms: u64,
	kind:                     rs.Seed_Kind,
	form:                     Input_Form,
	base_used, step, count:   u32,
	input:                    rs.Ref,
	commitment:               [32]u8,
	origins:                  [fr.MAX_ITEMS]Origin_Ref,
	prefix:                   Prefix_Lineage,
}

// NKOLIN02 uses the seven slots after the one input delivery. A zero value
// denotes the original NKOLIN01 format and keeps its bytes unchanged.
Prefix_Lineage :: struct {
	mode: rs.Derived_Mode,
	count: u8,
	family_parent, family_root, recovery_root: u64,
	source_policy, identity, ancestors, overlay: [32]u8,
	rows: [rs.DERIVED_PREFIX_MAX]rs.Imported_Closure,

}

// Distinct from binding_plan.odin Binding_Kind (the plan magic family). This
// one only says whether the shared hook accepted a plain or a derived binding.
Derived_Binding_Kind :: enum u8 {Plain, Derived}

// The closed result of the shared binding hook. Plain has base_used 0 and a
// zero manifest digest.
Binding_Check :: struct {
	kind:      Derived_Binding_Kind,
	base_used: u32,
	manifest:  [32]u8,
	rule:      Access_Rule,
}

@(private)
Lin_Cursor :: struct {
	buf: []u8,
	pos: int,
	ok:  bool,
}

@(private)
lin_put :: proc "contextless" (c: ^Lin_Cursor, value: u64, width: int) {
	if !c.ok || c.pos + width > len(c.buf) {
		c.ok = false
		return
	}
	put_le(c.buf[c.pos:c.pos + width], value)
	c.pos += width
}

@(private)
lin_put_bytes :: proc "contextless" (c: ^Lin_Cursor, src: []u8) {
	if !c.ok || c.pos + len(src) > len(c.buf) {
		c.ok = false
		return
	}
	copy(c.buf[c.pos:], src)
	c.pos += len(src)
}

@(private)
lin_get :: proc "contextless" (c: ^Lin_Cursor, width: int) -> u64 {
	if !c.ok || c.pos + width > len(c.buf) {
		c.ok = false
		return 0
	}
	v := get_le(c.buf[c.pos:c.pos + width])
	c.pos += width
	return v
}

@(private)
lin_get_bytes :: proc "contextless" (c: ^Lin_Cursor, dst: []u8) {
	if !c.ok || c.pos + len(dst) > len(c.buf) {
		c.ok = false
		return
	}
	copy(dst, c.buf[c.pos:c.pos + len(dst)])
	c.pos += len(dst)
}

@(private)
lin_put_ref :: proc "contextless" (c: ^Lin_Cursor, r: rs.Ref) {
	h := r.hash
	lin_put(c, u64(r.size), 4)
	lin_put_bytes(c, h[:])
}

@(private)
lin_get_ref :: proc "contextless" (c: ^Lin_Cursor) -> (r: rs.Ref) {
	r.size = u32(lin_get(c, 4))
	lin_get_bytes(c, r.hash[:])
	return
}

@(private)
lin_put_key :: proc "contextless" (c: ^Lin_Cursor, k: rs.Key) {
	d, p := k.identity.definition, k.identity.policy
	lin_put(c, k.identity.run_id, 8)
	lin_put_bytes(c, d[:])
	lin_put_bytes(c, p[:])
	lin_put(c, k.ticket.run_id, 8)
	lin_put(c, u64(k.ticket.serial), 4)
	lin_put(c, u64(k.ticket.step), 4)
	lin_put(c, u64(k.ticket.wave), 4)
	lin_put(c, u64(k.ticket.item), 4)
	lin_put(c, k.attempt, 8)
}

@(private)
lin_get_key :: proc "contextless" (c: ^Lin_Cursor) -> (k: rs.Key) {
	k.identity.run_id = lin_get(c, 8)
	lin_get_bytes(c, k.identity.definition[:])
	lin_get_bytes(c, k.identity.policy[:])
	k.ticket.run_id = lin_get(c, 8)
	k.ticket.serial = u32(lin_get(c, 4))
	k.ticket.step = u32(lin_get(c, 4))
	k.ticket.wave = u32(lin_get(c, 4))
	k.ticket.item = u32(lin_get(c, 4))
	k.attempt = lin_get(c, 8)
	return
}

@(private)
zero_digest :: proc "contextless" (d: [32]u8) -> bool {
	return d == [32]u8{}
}

@(private)
origin_valid :: proc "contextless" (o: Origin_Ref) -> bool {
	k, t := o.key, o.key.ticket
	return k.identity.run_id != 0 && !zero_digest(k.identity.definition) && !zero_digest(k.identity.policy) &&
		t.run_id == k.identity.run_id && t.serial != 0 && t.wave < t.serial && t.step < fr.MAX_STEPS &&
		t.item < fr.MAX_ITEMS && (t.wave != 0 || t.item == 0) && k.attempt != 0 &&
		o.ref.size >= 1 && o.ref.size <= fr.MAX_TEXT_BYTES && !zero_digest(o.ref.hash)
}

@(private)
lineage_prefix_valid :: proc "contextless" (l: ^Lineage) -> bool {
	p := &l.prefix
	if p.mode == .Invalid {return p^ == (Prefix_Lineage{})}
	if (p.mode != .Fresh && p.mode != .Preserve) || p.count > rs.DERIVED_PREFIX_MAX ||
	   (p.count == 0) != (p.mode == .Fresh) || l.kind != .Ready || l.form != .Single ||
	   l.parent_definition != l.definition || p.family_root == 0 || p.recovery_root == 0 ||
	   zero_digest(p.source_policy) || zero_digest(p.identity) || zero_digest(p.ancestors) ||
	   zero_digest(p.overlay) || p.family_parent == l.child {
		return false
	}
	if p.mode == .Preserve {
		if p.family_parent != l.parent || p.family_root == l.child {return false}
		last := p.rows[p.count - 1]
		if last.key != l.origins[0].key || last.output != l.input || last.receiving_step != l.step {return false}
	} else if (p.family_parent == 0) != (p.family_root == l.child) {
		return false
	}
	for row, i in p.rows {
		if i >= int(p.count) {
			if row != (rs.Imported_Closure{}) {return false}
			continue
		}
		if !rs.imported_closure_valid(row) || row.output != l.input ||
		   row.key.identity.run_id == l.child || row.key.identity.definition != l.definition {
			return false
		}
		if i > 0 {
			prior := p.rows[i - 1]
			if prior.receiving_step != row.key.ticket.step || prior.close_revision >= row.issue_revision {return false}
		}
		for j in 0 ..< i {
			if p.rows[j].key.ticket.step == row.key.ticket.step {return false}
		}
	}
	return true
}

@(private)
lin_put_origin :: proc "contextless" (c: ^Lin_Cursor, o: Origin_Ref) {
	lin_put_key(c, o.key)
	lin_put_ref(c, o.ref)
}

@(private)
lin_get_origin :: proc "contextless" (c: ^Lin_Cursor) -> Origin_Ref {
	key := lin_get_key(c)
	ref := lin_get_ref(c)
	return {key, ref}
}

@(private)
lin_put_prefix :: proc "contextless" (c: ^Lin_Cursor, p: ^Prefix_Lineage) {
	lin_put(c, u64(p.mode), 1)
	lin_put(c, u64(p.count), 1)
	lin_put(c, p.family_parent, 8)
	lin_put(c, p.family_root, 8)
	lin_put(c, p.recovery_root, 8)
	lin_put_bytes(c, p.source_policy[:])
	lin_put_bytes(c, p.identity[:])
	lin_put_bytes(c, p.ancestors[:])
	lin_put_bytes(c, p.overlay[:])
	for &row in p.rows {
		lin_put_origin(c, {row.key, row.output})
		lin_put(c, row.issue_revision, 8)
		lin_put(c, row.dispatch_revision, 8)
		lin_put(c, row.close_revision, 8)
		lin_put(c, row.head_revision, 8)
		lin_put_bytes(c, row.head_chain[:])
		lin_put_bytes(c, row.publisher[:])
		lin_put(c, u64(row.receiving_step), 4)
	}
}

@(private)
lin_get_prefix :: proc "contextless" (c: ^Lin_Cursor, p: ^Prefix_Lineage) {
	mode := lin_get(c, 1)
	if mode != u64(rs.Derived_Mode.Fresh) && mode != u64(rs.Derived_Mode.Preserve) {
		c.ok = false
		return
	}
	p.mode = rs.Derived_Mode(mode)
	p.count = u8(lin_get(c, 1))
	p.family_parent = lin_get(c, 8)
	p.family_root = lin_get(c, 8)
	p.recovery_root = lin_get(c, 8)
	lin_get_bytes(c, p.source_policy[:])
	lin_get_bytes(c, p.identity[:])
	lin_get_bytes(c, p.ancestors[:])
	lin_get_bytes(c, p.overlay[:])
	for &row in p.rows {
		origin := lin_get_origin(c)
		row.key, row.output = origin.key, origin.ref
		row.issue_revision = lin_get(c, 8)
		row.dispatch_revision = lin_get(c, 8)
		row.close_revision = lin_get(c, 8)
		row.head_revision = lin_get(c, 8)
		lin_get_bytes(c, row.head_chain[:])
		lin_get_bytes(c, row.publisher[:])
		row.receiving_step = u32(lin_get(c, 4))
	}
}

// Structural validity. It knows no store and no plan. The host checks the plan
// shape and every reference against evidence.
lineage_valid :: proc "contextless" (l: ^Lineage) -> bool {
	if l == nil || l.child == 0 || l.parent == 0 || l.child == l.parent || l.revision == 0 || l.revision > rs.MAX_REVISION ||
	   zero_digest(l.chain) || zero_digest(l.parent_definition) || zero_digest(l.definition) || zero_digest(l.grant) ||
	   zero_digest(l.commitment) || l.limit == 0 || l.limit > fr.MAX_BUDGET || l.deadline_ms == 0 ||
	   u8(l.kind) > u8(rs.Seed_Kind.Wave) || u8(l.form) > u8(Input_Form.Joined) || l.step >= fr.MAX_STEPS ||
	   l.base_used != rs.seed_base(l.kind) || l.base_used >= l.limit || l.count > fr.MAX_ITEMS {
		return false
	}
	switch l.form {
	case .Empty:
		if l.count != 0 || l.input != (rs.Ref{}) {return false}
	case .Single:
		if l.kind != .Ready || l.count != 1 || l.input != l.origins[0].ref {return false}
	case .Joined:
		if l.kind != .Ready || l.count < 1 || l.input.size < 2 || l.input.size > fr.MAX_JOINED_BYTES || zero_digest(l.input.hash) {return false}
	}
	if l.kind == .Wave && l.form != .Empty {return false}
	for i in 0 ..< fr.MAX_ITEMS {
		if i >= int(l.count) {
			if l.origins[i] != (Origin_Ref{}) {return false}
			continue
		}
		if !origin_valid(l.origins[i]) {return false}
		for j in 0 ..< i {
			if l.origins[j].key == l.origins[i].key {return false}
		}
	}
	return lineage_prefix_valid(l)
}

lineage_encode :: proc(l: Lineage) -> (out: [LINEAGE_BYTES]u8, ok: bool) {
	v := l
	if !lineage_valid(&v) {return {}, false}
	c := Lin_Cursor{buf = out[:LINEAGE_BYTES - 32], ok = true}
	v2 := v.prefix.mode != .Invalid
	magic := string(LINEAGE_MAGIC_V2) if v2 else string(LINEAGE_MAGIC)
	lin_put_bytes(&c, transmute([]u8)magic)
	lin_put(&c, v.child, 8)
	lin_put(&c, v.parent, 8)
	lin_put(&c, v.revision, 8)
	lin_put_bytes(&c, v.chain[:])
	lin_put_bytes(&c, v.parent_definition[:])
	lin_put_bytes(&c, v.definition[:])
	lin_put_bytes(&c, v.boot[:])
	lin_put_bytes(&c, v.grant[:])
	lin_put(&c, u64(v.limit), 4)
	lin_put(&c, v.start_ms, 8)
	lin_put(&c, v.deadline_ms, 8)
	lin_put(&c, v.stall_ms, 8)
	lin_put(&c, u64(v.kind), 1)
	lin_put(&c, u64(v.form), 1)
	lin_put(&c, u64(v.base_used), 4)
	lin_put(&c, u64(v.step), 4)
	lin_put(&c, u64(v.count), 4)
	lin_put_ref(&c, v.input)
	lin_put_bytes(&c, v.commitment[:])
	if v2 {
		lin_put_origin(&c, v.origins[0])
		lin_put_prefix(&c, &v.prefix)
	} else {
		for origin in v.origins {lin_put_origin(&c, origin)}
	}
	if !c.ok || (!v2 && c.pos != LINEAGE_BYTES - 32) {return {}, false}
	digest := sha256(out[:LINEAGE_BYTES - 32])
	copy(out[LINEAGE_BYTES - 32:], digest[:])
	return out, true
}

// Canonical decode. Anything but the exact bytes of lineage_encode is refused.
lineage_decode :: proc(data: []u8) -> (l: Lineage, ok: bool) {
	if len(data) != LINEAGE_BYTES {return {}, false}
	magic := string(data[:8])
	v2 := magic == LINEAGE_MAGIC_V2
	if !v2 && magic != LINEAGE_MAGIC {return {}, false}
	digest := sha256(data[:LINEAGE_BYTES - 32])
	for b, i in digest {
		if data[LINEAGE_BYTES - 32 + i] != b {return {}, false}
	}
	c := Lin_Cursor{buf = data[:LINEAGE_BYTES - 32], pos = 8, ok = true}
	l.child = lin_get(&c, 8)
	l.parent = lin_get(&c, 8)
	l.revision = lin_get(&c, 8)
	lin_get_bytes(&c, l.chain[:])
	lin_get_bytes(&c, l.parent_definition[:])
	lin_get_bytes(&c, l.definition[:])
	lin_get_bytes(&c, l.boot[:])
	lin_get_bytes(&c, l.grant[:])
	l.limit = u32(lin_get(&c, 4))
	l.start_ms = lin_get(&c, 8)
	l.deadline_ms = lin_get(&c, 8)
	l.stall_ms = lin_get(&c, 8)
	kind := lin_get(&c, 1)
	form := lin_get(&c, 1)
	if kind > u64(rs.Seed_Kind.Wave) || form > u64(Input_Form.Joined) {return {}, false}
	l.kind, l.form = rs.Seed_Kind(kind), Input_Form(form)
	l.base_used = u32(lin_get(&c, 4))
	l.step = u32(lin_get(&c, 4))
	l.count = u32(lin_get(&c, 4))
	l.input = lin_get_ref(&c)
	lin_get_bytes(&c, l.commitment[:])
	if v2 {
		l.origins[0] = lin_get_origin(&c)
		lin_get_prefix(&c, &l.prefix)
	} else {
		for &origin in l.origins {origin = lin_get_origin(&c)}
	}
	if !c.ok || (!v2 && c.pos != LINEAGE_BYTES - 32) || !lineage_valid(&l) {return {}, false}
	again, encoded := lineage_encode(l)
	if !encoded {return {}, false}
	for b, i in again {
		if data[i] != b {return {}, false}
	}
	return l, true
}

// Domain separated digest of the whole encoded manifest.
lineage_digest :: proc(data: []u8) -> [32]u8 {
	ctx: sha2.Context_256
	out: [32]u8
	sha2.init_256(&ctx)
	v2 := len(data) == LINEAGE_BYTES && string(data[:8]) == LINEAGE_MAGIC_V2
	domain := string(LINEAGE_DOMAIN_V2) if v2 else string(LINEAGE_DOMAIN)
	sha2.update(&ctx, transmute([]u8)domain)
	sha2.update(&ctx, data)
	sha2.final(&ctx, out[:])
	return out
}

// The seed borrows the input and ordered history from the manifest owner.
lineage_seed :: proc(l: ^Lineage, input: []u8) -> rs.Seed {
	seed := rs.Seed{kind = l.kind, step = l.step, input = input}
	if l.prefix.mode != .Invalid {
		seed.version, seed.mode, seed.provenance = 2, l.prefix.mode, l.prefix.overlay
		seed.history = l.prefix.rows[:l.prefix.count]
	}
	return seed
}

// Fill the seed derived fields. The input is borrowed for the call. Empty form
// requires no input. Single and joined forms record the input Ref. The seed
// commitment covers run, definition, kind, step, base and input. The digest
// of the finished manifest is only known after encoding, so it is not an input.
lineage_seal :: proc(l: ^Lineage, input: []u8) -> bool {
	if l == nil || u8(l.kind) > u8(rs.Seed_Kind.Wave) || u8(l.form) > u8(Input_Form.Joined) {return false}
	if (l.form == .Empty) != (len(input) == 0) || l.prefix.count > rs.DERIVED_PREFIX_MAX {return false}
	l.base_used = rs.seed_base(l.kind)
	l.input = ref_of(input) if l.form != .Empty else rs.Ref{}
	identity := rs.Identity{run_id = l.child, definition = l.definition}
	seed := lineage_seed(l, input)
	commitment, ok := rs.seed_commitment(identity, seed)
	if !ok {return false}
	l.commitment = commitment
	return lineage_valid(l)
}

// The child header for a sealed lineage and the manifest digest it commits.
// The policy is the one domain separated policy rs.derived_policy defines. A
// child takes its parent's access rule.
lineage_header :: proc(l: ^Lineage, manifest: []u8, rule := Access_Rule.Locked_V1) -> (header: rs.Header, ok: bool) {
	if l == nil || !lineage_valid(l) || len(manifest) != LINEAGE_BYTES {return {}, false}
	policy := rs.derived_policy(lineage_digest(manifest), l.grant, l.commitment, rule == .Node_Access_V2)
	header = rs.Header{
		identity = {run_id = l.child, definition = l.definition, policy = policy},
		limit = l.limit, start_ms = l.start_ms, deadline_ms = l.deadline_ms, stall_ms = l.stall_ms,
	}
	return header, rs.header_valid(header)
}

// Create the manifest and NOKODRV1 binding of a sealed lineage. The result is
// verified through the same hook the readers use before it is returned.
derived_binding_build :: proc(l: Lineage, rule := Access_Rule.Locked_V1) -> (binding: [BINDING_BYTES]u8, manifest: [LINEAGE_BYTES]u8, ok: bool) {
	v := l
	encoded: bool
	manifest, encoded = lineage_encode(v)
	if !encoded {return {}, {}, false}
	header, hok := lineage_header(&v, manifest[:], rule)
	if !hok {return {}, {}, false}
	built: bool
	binding, built = build_binding_derived(header, v.boot, v.grant)
	if !built {return {}, {}, false}
	_, checked := derived_binding_check(binding[:], manifest[:], v.definition, v.grant)
	if !checked {return {}, {}, false}
	return binding, manifest, true
}

// The one shared binding decision. Plain bindings (NOKOHST1 to NOKOHST3 only;
// NOKOPLN plan bindings are refused here) take
// the old policy check and must come with no manifest. A derived binding
// needs the exact manifest, the child definition and the current grant
// commitment, and its policy must be the derived policy of exactly those. It
// never falls back to the plain check. Any failure is the same refusal.
// Readers have no grant of their own and pass the commitment stored in the
// binding, which the manifest also records. Hosts that hold a grant pass it.
derived_binding_check :: proc(binding, manifest: []u8, definition, grant: [32]u8) -> (value: Binding_Check, ok: bool) {
	header, boot, fingerprint, decoded := decode_binding(binding)
	if !decoded {return {}, false}
	if !binding_is_derived(binding) {
		// Plain means a legacy NOKOHST1 to NOKOHST3 binding and nothing else. A
		// plan binding (NOKOPLN) needs its instance pin and is judged by
		// binding_policy_ok, never by the legacy digest here.
		if _, version := binding_class(binding); version != .Legacy {return {}, false}
		if len(manifest) != 0 {return {}, false}
		rule, matched := policy_rule(header.identity.policy, fingerprint, boot, header.limit, header.start_ms, header.deadline_ms, header.stall_ms)
		if !matched {
			return {}, false
		}
		return Binding_Check{rule = rule}, true
	}
	l, valid := lineage_decode(manifest)
	if !valid || !rs.header_valid(header) {return {}, false}
	if l.child != header.identity.run_id || l.definition != definition || l.definition != header.identity.definition ||
	   l.boot != boot || l.grant != grant || l.grant != fingerprint || l.limit != header.limit ||
	   l.start_ms != header.start_ms || l.deadline_ms != header.deadline_ms || l.stall_ms != header.stall_ms {
		return {}, false
	}
	digest := lineage_digest(manifest)
	for node_access in ([2]bool{true, false}) {
		if header.identity.policy == rs.derived_policy(digest, l.grant, l.commitment, node_access) {
			rule := Access_Rule.Node_Access_V2 if node_access else Access_Rule.Locked_V1
			return Binding_Check{kind = .Derived, base_used = l.base_used, manifest = digest, rule = rule}, true
		}
	}
	return {}, false
}
