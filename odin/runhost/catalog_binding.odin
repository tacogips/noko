package runhost

// Pure codec for the durable catalog binding (docs/migration/noko-catalog-durable.md).
// It knows no catalog package, SQLite or filesystem. The magics NOKOCAT1 to 3 are
// deliberately absent from binding_class, so every existing reader refuses them
// until its verified catalog arm lands. Refusal is the fail-closed default.

import rs "../runstate"

BINDING_MAGIC_CATALOG_NATIVE :: "NOKONAT1"
BINDING_MAGIC_CATALOG :: "NOKOCAT1"
BINDING_MAGIC_CATALOG_MODEL :: "NOKOCAT2"
BINDING_MAGIC_CATALOG_PROFILE :: "NOKOCAT3"
CATALOG_POLICY_TAG :: "noko-catalog-durable-1"
CATALOG_MAX_ID_BYTES :: 128
CATALOG_SNAPSHOT_MAX :: 16 + 1 + CATALOG_MAX_ID_BYTES + 8

// Exact selection coordinates. The ID is a borrowed view.
Catalog_Coord :: struct {
	authority: [16]u8,
	id:        string,
	sequence:  i64,
}

// Mirrors the catalog ID grammar without importing the catalog.
catalog_id_valid :: proc(id: string) -> bool {
	if len(id) == 0 || len(id) > CATALOG_MAX_ID_BYTES {
		return false
	}
	for i in 0 ..< len(id) {
		c := id[i]
		alnum := (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
		if !alnum && (i == 0 || (c != '.' && c != '_' && c != '-')) {
			return false
		}
		if c == '.' && i > 0 && id[i - 1] == '.' {
			return false
		}
	}
	return true
}

// 16 authority bytes, one length byte, the ID and a positive big-endian i64.
// Returns the used prefix length of buf.
catalog_snapshot_encode :: proc(c: Catalog_Coord, buf: ^[CATALOG_SNAPSHOT_MAX]u8) -> (n: int, ok: bool) {
	if !catalog_id_valid(c.id) || c.sequence <= 0 {
		return 0, false
	}
	// A by-value parameter is not addressable, so slice a stable local copy.
	authority := c.authority
	n = copy(buf[:], authority[:])
	buf[n] = u8(len(c.id))
	n += 1
	n += copy(buf[n:], c.id)
	seq := u64(c.sequence)
	for i in 0 ..< 8 {
		buf[n + i] = u8(seq >> u64(56 - 8 * i))
	}
	return n + 8, true
}

// Requires exact EOF. The returned ID aliases bytes.
catalog_snapshot_decode :: proc(bytes: []u8) -> (c: Catalog_Coord, ok: bool) {
	if len(bytes) < 16 + 1 + 1 + 8 || len(bytes) > CATALOG_SNAPSHOT_MAX {
		return {}, false
	}
	copy(c.authority[:], bytes[:16])
	l := int(bytes[16])
	if l == 0 || l > CATALOG_MAX_ID_BYTES || len(bytes) != 16 + 1 + l + 8 {
		return {}, false
	}
	c.id = string(bytes[17:17 + l])
	if !catalog_id_valid(c.id) {
		return {}, false
	}
	seq: u64
	for b in bytes[17 + l:] {
		seq = seq << 8 | u64(b)
	}
	if seq == 0 || seq > u64(max(i64)) {
		return {}, false
	}
	c.sequence = i64(seq)
	return c, true
}

@(private)
catalog_magic :: proc(kind: Binding_Kind) -> string {
	#partial switch kind {
	case .Ordinary: return BINDING_MAGIC_CATALOG
	case .Model: return BINDING_MAGIC_CATALOG_MODEL
	case .Profile: return BINDING_MAGIC_CATALOG_PROFILE
	}
	return ""
}

// Classifies a catalog binding by its magic alone. Other magics are invalid here.
catalog_binding_kind :: proc(bytes: []u8) -> Binding_Kind {
	if len(bytes) != BINDING_BYTES {
		return .Invalid
	}
	switch string(bytes[:8]) {
	case BINDING_MAGIC_CATALOG, BINDING_MAGIC_CATALOG_NATIVE: return .Ordinary
	case BINDING_MAGIC_CATALOG_MODEL: return .Model
	case BINDING_MAGIC_CATALOG_PROFILE: return .Profile
	}
	return .Invalid
}

@(private)
catalog_native_binding :: proc(bytes: []u8) -> bool {
	return len(bytes) == BINDING_BYTES && string(bytes[:8]) == BINDING_MAGIC_CATALOG_NATIVE
}

// Envelope decode of the three catalog magics only, with an unmonitored
// header. Every other magic has its own decoder. Decoding checks layout and
// checksum, never policy, and grants no right to execute.
decode_binding_catalog :: proc(bytes: []u8) -> (header: rs.Header, boot: [16]u8, fingerprint: [32]u8, ok: bool) {
	if catalog_binding_kind(bytes) == .Invalid {
		return {}, {}, {}, false
	}
	h, b, fp, dok := decode_binding_body(bytes)
	if !dok || h.monitored {
		return {}, {}, {}, false
	}
	if catalog_native_binding(bytes) {
		if h.dynamic_items {return {}, {}, {}, false}
		h.commands = true
		if !rs.header_valid(h) {return {}, {}, {}, false}
	}
	return h, b, fp, true
}

// Model and profile kind of any binding, catalog or not.
binding_kind_any :: proc(bytes: []u8) -> Binding_Kind {
	if kind, _ := binding_class(bytes); kind != .Invalid {
		return kind
	}
	return catalog_binding_kind(bytes)
}

// SHA-256 over the ASCII tag, magic, snapshot bytes, revision, instance and the
// underlying 32-byte route policy digest, in that order.
catalog_policy_digest :: proc(kind: Binding_Kind, c: Catalog_Coord, revision, instance, base: [32]u8, native := false) -> (out: [32]u8, ok: bool) {
	if native && kind != .Ordinary {return {}, false}
	magic := BINDING_MAGIC_CATALOG_NATIVE if native else catalog_magic(kind)
	if len(magic) != 8 {
		return {}, false
	}
	snap: [CATALOG_SNAPSHOT_MAX]u8
	sn, sok := catalog_snapshot_encode(c, &snap)
	if !sok {
		return {}, false
	}
	rv, iv, bv := revision, instance, base
	buf: [len(CATALOG_POLICY_TAG) + 8 + CATALOG_SNAPSHOT_MAX + 96]u8
	n := copy(buf[:], CATALOG_POLICY_TAG)
	n += copy(buf[n:], magic)
	n += copy(buf[n:], snap[:sn])
	n += copy(buf[n:], rv[:])
	n += copy(buf[n:], iv[:])
	n += copy(buf[n:], bv[:])
	return sha256(buf[:n]), true
}

// Same fixed layout as every other binding. The header policy must already be
// the catalog policy.
build_binding_catalog :: proc(kind: Binding_Kind, header: rs.Header, boot: [16]u8, fingerprint: [32]u8, native := false) -> ([BINDING_BYTES]u8, bool) {
	header := header
	if native {
		if kind != .Ordinary || !header.commands || header.monitored || header.dynamic_items || !rs.header_valid(header) {return {}, false}
		header.commands = false
	}
	magic := BINDING_MAGIC_CATALOG_NATIVE if native else catalog_magic(kind)
	if len(magic) != 8 {
		return {}, false
	}
	return build_binding_magic(magic, header, boot, fingerprint)
}

// Recomputes the policy from the stored snapshot, pin and route digest. The
// definition must equal SHA-256 of source and revision per the design, so the
// caller passes the revision it verified. Any changed coordinate fails.
catalog_binding_policy_ok :: proc(bytes: []u8, snapshot: []u8, revision, instance: [32]u8) -> bool {
	_, ok := catalog_binding_policy_rule(bytes, snapshot, revision, instance)
	return ok
}

catalog_binding_policy_rule :: proc(bytes: []u8, snapshot: []u8, revision, instance: [32]u8) -> (Access_Rule, bool) {
	kind := catalog_binding_kind(bytes)
	if kind == .Invalid {
		return {}, false
	}
	// decode_binding refuses these magics by design.
	h, boot, fp, ok := decode_binding_catalog(bytes)
	if !ok {
		return {}, false
	}
	c, cok := catalog_snapshot_decode(snapshot)
	if !cok || h.identity.definition != revision {
		return {}, false
	}
	for rule in ([2]Access_Rule{.Node_Access_V2, .Locked_V1}) {
		base := policy_digest(fp, boot, h.limit, h.start_ms, h.deadline_ms, h.stall_ms, rule)
		want, wok := catalog_policy_digest(kind, c, revision, instance, base, catalog_native_binding(bytes))
		if wok && want == h.identity.policy {
			return rule, true
		}
	}
	return {}, false
}
