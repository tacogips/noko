package runhost

// Sealed model manifest and persisted request history for in-place model
// selection. Pure encodings only (no files). The manifest is immutable and
// committed into the binding fingerprint field; the history image is bound
// to the run identity, hashed and replaced atomically by the host.

import fr "../flowrun"
import ms "../modelswitch"
import rs "../runstate"
import "core:crypto/sha2"

MANIFEST_MAGIC   :: "NOKOMDL1"
MANIFEST_DOMAIN  :: "noko-model-manifest-v1"
MANIFEST_MAX     :: 8 + 1 + 4 + fr.MAX_MODEL_BYTES + 4 + fr.MAX_MODEL_BYTES + 32 + 32 + 32
ROUTE_CLAUDE     :: u8(1)
HISTORY_MAGIC    :: "NOKOMHS1"
HISTORY_ROW      :: 4 + 8 + 32 + 16 + 1
HISTORY_HEAD     :: 8 + 8 + 32 + 32 + 4
HISTORY_MAX      :: HISTORY_HEAD + ms.MAX_REQUESTS * HISTORY_ROW + 32

// Both bounded model names, the single route and both full grant
// fingerprints (each computed by varying only grant.model).
Manifest :: struct {
	base:     [fr.MAX_MODEL_BYTES]u8,
	base_len: int,
	alt:      [fr.MAX_MODEL_BYTES]u8,
	alt_len:  int,
	base_fp:  [32]u8,
	alt_fp:   [32]u8,
}

manifest_base :: proc(m: ^Manifest) -> string {
	return string(m.base[:m.base_len])
}

manifest_alt :: proc(m: ^Manifest) -> string {
	return string(m.alt[:m.alt_len])
}

manifest_model :: proc(m: ^Manifest, t: ms.Target) -> string {
	if t == .Alternate {
		return manifest_alt(m)
	}
	return manifest_base(m)
}

manifest_fp :: proc(m: ^Manifest, t: ms.Target) -> [32]u8 {
	if t == .Alternate {
		return m.alt_fp
	}
	return m.base_fp
}

// Build the manifest for a base grant and its single authorized alternate.
manifest_for :: proc(grant: fr.Grant, alt_model: string) -> (m: Manifest, ok: bool) {
	if len(grant.model) == 0 || len(alt_model) == 0 || alt_model == grant.model ||
	   len(grant.model) > fr.MAX_MODEL_BYTES || len(alt_model) > fr.MAX_MODEL_BYTES {
		return {}, false
	}
	alt := grant
	alt.model = alt_model
	g := grant
	if !fr.grant_valid(&g) || !fr.grant_valid(&alt) {
		return {}, false
	}
	copy(m.base[:], grant.model)
	m.base_len = len(grant.model)
	copy(m.alt[:], alt_model)
	m.alt_len = len(alt_model)
	m.base_fp = grant_fingerprint(true, grant)
	m.alt_fp = grant_fingerprint(true, alt)
	return m, true
}

manifest_encode :: proc(m: Manifest, out: []u8) -> int {
	if len(out) < MANIFEST_MAX || m.base_len < 1 || m.alt_len < 1 {
		return 0
	}
	mm := m
	n := copy(out, MANIFEST_MAGIC)
	out[n] = ROUTE_CLAUDE
	n += 1
	put_le(out[n:n + 4], u64(m.base_len))
	n += 4
	n += copy(out[n:], mm.base[:m.base_len])
	put_le(out[n:n + 4], u64(m.alt_len))
	n += 4
	n += copy(out[n:], mm.alt[:m.alt_len])
	n += copy(out[n:], mm.base_fp[:])
	n += copy(out[n:], mm.alt_fp[:])
	digest := sha256(out[:n])
	n += copy(out[n:], digest[:])
	return n
}

@(private)
get_le :: proc "contextless" (src: []u8) -> u64 {
	v: u64
	for i in 0 ..< len(src) {
		v |= u64(src[i]) << uint(8 * i)
	}
	return v
}

manifest_decode :: proc(data: []u8) -> (m: Manifest, ok: bool) {
	if len(data) < 8 + 1 + 4 + 1 + 4 + 1 + 64 + 32 || len(data) > MANIFEST_MAX ||
	   string(data[:8]) != MANIFEST_MAGIC || data[8] != ROUTE_CLAUDE {
		return {}, false
	}
	n := 9
	bl := int(get_le(data[n:n + 4]))
	n += 4
	if bl < 1 || bl > fr.MAX_MODEL_BYTES || n + bl + 4 > len(data) {
		return {}, false
	}
	copy(m.base[:], data[n:n + bl])
	m.base_len = bl
	n += bl
	al := int(get_le(data[n:n + 4]))
	n += 4
	if al < 1 || al > fr.MAX_MODEL_BYTES || n + al + 64 + 32 != len(data) {
		return {}, false
	}
	copy(m.alt[:], data[n:n + al])
	m.alt_len = al
	n += al
	copy(m.base_fp[:], data[n:n + 32])
	n += 32
	copy(m.alt_fp[:], data[n:n + 32])
	n += 32
	digest := sha256(data[:n])
	for b, i in digest {
		if data[n + i] != b {
			return {}, false
		}
	}
	if manifest_base(&m) == manifest_alt(&m) {
		return {}, false
	}
	// Token grammar is flowrun's: re-validate both names.
	probe := fr.Grant{executable = "/x", working_dir = "/x", home = "/x", model = manifest_base(&m)}
	if !fr.grant_valid(&probe) {
		return {}, false
	}
	probe.model = manifest_alt(&m)
	if !fr.grant_valid(&probe) {
		return {}, false
	}
	return m, true
}

// Canonical length-framed SHA-256 with a dedicated domain. The binding
// stores this value in its fingerprint field, so the policy digest commits
// to the whole manifest, including both models and both grant fingerprints.
manifest_commitment :: proc(encoded: []u8) -> [32]u8 {
	ctx: sha2.Context_256
	out: [32]u8
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)string(MANIFEST_DOMAIN))
	lenb: [4]u8
	put_le(lenb[:], u64(u32(len(encoded))))
	sha2.update(&ctx, lenb[:])
	sha2.update(&ctx, encoded)
	sha2.final(&ctx, out[:])
	return out
}

// Fresh authority on resume: the complete original group plus the one
// alternate must reproduce both sealed fingerprints and names exactly.
manifest_authorizes :: proc(m: ^Manifest, grant: fr.Grant, alt_model: string) -> bool {
	if len(alt_model) == 0 || grant.model != manifest_base(m) || alt_model != manifest_alt(m) {
		return false
	}
	alt := grant
	alt.model = alt_model
	return grant_fingerprint(true, grant) == m.base_fp && grant_fingerprint(true, alt) == m.alt_fp
}

history_encode :: proc(id: rs.Identity, h: ms.History, out: []u8) -> int {
	if len(out) < HISTORY_MAX || h.count > ms.MAX_REQUESTS {
		return 0
	}
	ident := id
	n := copy(out, HISTORY_MAGIC)
	put_le(out[n:n + 8], ident.run_id)
	n += 8
	n += copy(out[n:], ident.definition[:])
	n += copy(out[n:], ident.policy[:])
	put_le(out[n:n + 4], u64(h.count))
	n += 4
	for i in 0 ..< int(h.count) {
		row := h.rows[i]
		put_le(out[n:n + 4], u64(row.revision))
		n += 4
		put_le(out[n:n + 8], row.anchor_revision)
		n += 8
		n += copy(out[n:], row.anchor_digest[:])
		put_le(out[n:n + 8], row.mask[0])
		n += 8
		put_le(out[n:n + 8], row.mask[1])
		n += 8
		out[n] = u8(row.target)
		n += 1
	}
	digest := sha256(out[:n])
	n += copy(out[n:], digest[:])
	return n
}

// Validate everything knowable from the bytes, identity and plan: version,
// exact size, hash, identity, contiguous revisions, monotone anchors, masks
// inside the plan's agent steps, valid targets and no no-op rows.
history_decode :: proc(data: []u8, id: rs.Identity, plan_mask: ms.Mask) -> (h: ms.History, ok: bool) {
	if len(data) < HISTORY_HEAD + 32 || len(data) > HISTORY_MAX || string(data[:8]) != HISTORY_MAGIC {
		return {}, false
	}
	ident := id
	n := 8
	if get_le(data[n:n + 8]) != ident.run_id {
		return {}, false
	}
	n += 8
	for i in 0 ..< 32 {
		if data[n + i] != ident.definition[i] || data[n + 32 + i] != ident.policy[i] {
			return {}, false
		}
	}
	n += 64
	count := int(get_le(data[n:n + 4]))
	n += 4
	if count > ms.MAX_REQUESTS || len(data) != HISTORY_HEAD + count * HISTORY_ROW + 32 {
		return {}, false
	}
	prev_anchor: u64
	for i in 0 ..< count {
		row: ms.Row
		row.revision = u32(get_le(data[n:n + 4]))
		n += 4
		row.anchor_revision = get_le(data[n:n + 8])
		n += 8
		copy(row.anchor_digest[:], data[n:n + 32])
		n += 32
		row.mask[0] = get_le(data[n:n + 8])
		n += 8
		row.mask[1] = get_le(data[n:n + 8])
		n += 8
		tb := data[n]
		n += 1
		if tb > u8(ms.Target.Alternate) {
			return {}, false
		}
		row.target = ms.Target(tb)
		if row.revision != u32(i + 1) || row.anchor_revision < 1 || row.anchor_revision < prev_anchor ||
		   ms.mask_empty(row.mask) || !ms.mask_subset(row.mask, plan_mask) {
			return {}, false
		}
		prev_anchor = row.anchor_revision
		h.rows[i] = row
		h.count = u32(i + 1)
		if ms.mask_empty(ms.changed_mask(h, u32(i))) {
			return {}, false
		}
	}
	digest := sha256(data[:n])
	for b, i in digest {
		if data[n + i] != b {
			return {}, false
		}
	}
	return h, true
}
