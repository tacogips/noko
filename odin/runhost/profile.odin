package runhost

// Sealed profile manifest and persisted selection history for per-step launch
// profiles. Pure encodings only. These are separate versioned formats from the
// legacy base/alternate manifest and history: a legacy file never decodes here
// and the reverse. Only public tuples and domain-separated commitments are
// stored; no path, environment or secret material appears in either format.

import fr "../flowrun"
import ms "../modelswitch"
import rs "../runstate"
import "core:crypto/sha2"

PROFILE_MANIFEST_MAGIC_V1 :: "NOKOPRF1"
// Version 2 stores the model of every slot and has no historical slots.
PROFILE_MANIFEST_MAGIC    :: "NOKOPRF2"
PROFILE_MANIFEST_VERSION  :: 2
PROFILE_MANIFEST_DOMAIN :: "noko-profile-manifest-v1"
PROFILE_FP_DOMAIN       :: "noko-launch-profile-v1"
PROFILE_ENTRY_MAX       :: 1 + 1 + 1 + 4 + fr.MAX_MODEL_BYTES + 32
PROFILE_MANIFEST_MAX    :: 8 + 1 + 1 + ms.MAX_PROFILES * PROFILE_ENTRY_MAX + 32
PROFILE_HISTORY_MAGIC   :: "NOKOPHS1"
PROFILE_HISTORY_MAX     :: HISTORY_HEAD + ms.MAX_REQUESTS * HISTORY_ROW + 32

Profile_Manifest :: struct {
	version:    u8,
	catalog:    ms.Catalog,
	fps:        [ms.MAX_PROFILES][32]u8, // aligned with catalog.ids
	// The sealed model of every slot, owned bytes with lengths.
	model_lens: [ms.MAX_PROFILES]u16,
	models:     [ms.MAX_PROFILES][fr.MAX_MODEL_BYTES]u8,
}

// The sealed model of one slot, read from the record. The result borrows `m`
// and is only valid until `m` moves or changes.
profile_manifest_model :: proc(m: ^Profile_Manifest, slot: int) -> (string, bool) {
	if slot < 0 || slot >= int(m.catalog.count) {
		return "", false
	}
	n := int(m.model_lens[slot])
	return string(m.models[slot][:n]), n > 0
}

// Inputs bound into one profile's launch fingerprint. Strings are borrowed.
// `model` is the concrete model of this launch.
Profile_Grant :: struct {
	id:           ms.Profile_ID,
	executable:   string,
	exe_digest:   [32]u8, // SHA-256 of the executable content
	working_dir:  string,
	private_root: string,
	model:        string,
}

@(private)
frame :: proc(ctx: ^sha2.Context_256, field: []u8) {
	lenb: [4]u8
	put_le(lenb[:], u64(u32(len(field))))
	sha2.update(ctx, lenb[:])
	if len(field) > 0 {
		sha2.update(ctx, field)
	}
}

// Domain-separated length-framed fingerprint: route, model, effort, fixed
// launch policy, executable path and content, workdir and private root.
profile_fingerprint :: proc(g: Profile_Grant) -> (fp: [32]u8, ok: bool) {
	spec, sok := ms.profile_spec(g.id)
	model, mok := profile_model_resolve(g.id, g.model)
	if !sok || !mok || len(g.executable) == 0 || len(g.working_dir) == 0 || len(g.private_root) == 0 {
		return {}, false
	}
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)string(PROFILE_FP_DOMAIN))
	route := [2]u8{u8(spec.adapter), u8(spec.effort)}
	frame(&ctx, route[:])
	frame(&ctx, transmute([]u8)model)
	frame(&ctx, transmute([]u8)spec.id)
	policy := "deny-all/no-tools/fresh-turn/private-child/empty-env"
	frame(&ctx, transmute([]u8)policy)
	frame(&ctx, transmute([]u8)g.executable)
	ed := g.exe_digest
	frame(&ctx, ed[:])
	frame(&ctx, transmute([]u8)g.working_dir)
	frame(&ctx, transmute([]u8)g.private_root)
	sha2.final(&ctx, fp[:])
	return fp, true
}

// `models` is aligned with the catalog slots, one concrete model each.
profile_manifest_make_models :: proc(
	c: ms.Catalog, fps: [][32]u8, models: []string,
) -> (m: Profile_Manifest, ok: bool) {
	if !ms.catalog_valid(c) || len(fps) != int(c.count) || len(models) != int(c.count) {
		return {}, false
	}
	m.version = PROFILE_MANIFEST_VERSION
	m.catalog = c
	for i in 0 ..< int(c.count) {
		m.fps[i] = fps[i]
		model, mok := profile_model_resolve(c.ids[i], models[i])
		if !mok {
			return {}, false
		}
		m.model_lens[i] = u16(len(model))
		copy(m.models[i][:], model)
	}
	return m, true
}

profile_manifest_encode :: proc(m: Profile_Manifest, out: []u8) -> int {
	if len(out) < PROFILE_MANIFEST_MAX || !ms.catalog_valid(m.catalog) {
		return 0
	}
	mm := m
	magic: string
	switch m.version {
	case 1: magic = PROFILE_MANIFEST_MAGIC_V1
	case PROFILE_MANIFEST_VERSION: magic = PROFILE_MANIFEST_MAGIC
	case: return 0
	}
	n := copy(out, magic)
	out[n] = m.catalog.count
	n += 1
	out[n] = u8(m.catalog.default)
	n += 1
	for i in 0 ..< int(m.catalog.count) {
		spec, _ := ms.profile_spec(m.catalog.ids[i])
		model, mok := profile_manifest_model(&mm, i)
		if !mok {
			return 0
		}
		out[n] = u8(m.catalog.ids[i])
		out[n + 1] = u8(spec.adapter)
		out[n + 2] = u8(spec.effort)
		n += 3
		put_le(out[n:n + 4], u64(len(model)))
		n += 4
		n += copy(out[n:], model)
		fp := m.fps[i]
		n += copy(out[n:], fp[:])
	}
	digest := sha256(out[:n])
	n += copy(out[n:], digest[:])
	return n
}

// The SHA-256 of the one earlier Claude model whose version 1 sealed bytes may
// still be read as history. A digest, so no model name is spelled here.
@(private)
HISTORICAL_CLAUDE_MODEL_SHA256 :: "c13e66682022f86247ee30b2336ba8d28a498e2b2f683b85dd5290315ceb7949"

// `pin` is always HISTORICAL_CLAUDE_MODEL_SHA256 in the product. Package tests
// pass the digest of a synthetic name, so no fixture spells the real one.
@(private)
historical_claude_model :: proc(model: []u8, pin: string) -> bool {
	digest := sha256(model)
	digits := "0123456789abcdef"
	for b, i in digest {
		hi := digits[b >> 4]
		lo := digits[b & 15]
		if pin[2 * i] != hi || pin[2 * i + 1] != lo {
			return false
		}
	}
	return true
}

// Read-only view of sealed bytes. `historical` marks a version 1 Claude slot
// that holds the earlier model. It is never launch authority. Its manifest must not reach
// encoding, grant construction, authorization or dispatch.
@(private)
Profile_Inspection :: struct {
	manifest:   Profile_Manifest,
	historical: [ms.MAX_PROFILES]bool,
}

// Strict decoding for every launch path. It re-derives every public tuple from
// the closed table: any drift in adapter or effort, ordering, duplication, a
// model the route rule refuses or a non-member default is refused, as is a bad
// trailing digest.
profile_manifest_decode :: proc(data: []u8) -> (m: Profile_Manifest, ok: bool) {
	parsed := profile_manifest_parse(data, false) or_return
	return parsed.manifest, true
}

// Inspection decoding. The same checks plus the one historical Claude tuple.
@(private)
profile_manifest_inspect :: proc(data: []u8) -> (Profile_Inspection, bool) {
	return profile_manifest_parse(data, true)
}

@(private)
profile_manifest_parse :: proc(
	data: []u8, allow_historical: bool, pin := HISTORICAL_CLAUDE_MODEL_SHA256,
) -> (out: Profile_Inspection, ok: bool) {
	m: Profile_Manifest
	if len(data) < 8 + 2 + 32 || len(data) > PROFILE_MANIFEST_MAX {
		return {}, false
	}
	switch string(data[:8]) {
	case PROFILE_MANIFEST_MAGIC_V1: m.version = 1
	case PROFILE_MANIFEST_MAGIC: m.version = PROFILE_MANIFEST_VERSION
	case: return {}, false
	}
	count := int(data[8])
	if count < 1 || count > ms.MAX_PROFILES {
		return {}, false
	}
	default := ms.Profile_ID(data[9])
	n := 10
	ids: [ms.MAX_PROFILES]ms.Profile_ID
	for i in 0 ..< count {
		if n + 3 + 4 > len(data) {
			return {}, false
		}
		if !ms.profile_id_known(data[n]) {
			return {}, false
		}
		id := ms.Profile_ID(data[n])
		spec, sok := ms.profile_spec(id)
		if !sok || data[n + 1] != u8(spec.adapter) || data[n + 2] != u8(spec.effort) {
			return {}, false
		}
		n += 3
		mlen := get_le(data[n:n + 4])
		n += 4
		if mlen > u64(fr.MAX_MODEL_BYTES) || n + int(mlen) + 32 > len(data) {
			return {}, false
		}
		ml := int(mlen)
		// Same rule as input: the route's syntax, never empty.
		if _, mok := profile_model_resolve(id, string(data[n:n + ml])); !mok {
			return {}, false
		}
		m.model_lens[i] = u16(ml)
		copy(m.models[i][:], data[n:n + ml])
		if m.version == 1 && id == .Claude && historical_claude_model(data[n:n + ml], pin) {
			if !allow_historical {
				return {}, false
			}
			out.historical[i] = true
		}
		n += ml
		copy(m.fps[i][:], data[n:n + 32])
		n += 32
		ids[i] = id
	}
	if n + 32 != len(data) {
		return {}, false
	}
	digest := sha256(data[:n])
	for b, i in digest {
		if data[n + i] != b {
			return {}, false
		}
	}
	c, cok := ms.catalog_make(ids[:count], default)
	if !cok {
		return {}, false
	}
	// catalog_make sorts; the stored order must already be canonical.
	for i in 0 ..< count {
		if c.ids[i] != ids[i] {
			return {}, false
		}
	}
	m.catalog = c
	out.manifest = m
	return out, true
}

@(private)
ms_explicit :: proc(id: ms.Profile_ID) -> bool {
	spec, ok := ms.profile_spec(id)
	return ok && spec.explicit_model
}

profile_manifest_commitment ::proc(encoded: []u8) -> [32]u8 {
	ctx: sha2.Context_256
	out: [32]u8
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)string(PROFILE_MANIFEST_DOMAIN))
	frame(&ctx, encoded)
	sha2.final(&ctx, out[:])
	return out
}

// Fresh authority on resume: the complete grant set must reproduce the sealed
// catalog and every fingerprint exactly. Missing, extra or changed entries fail.
profile_manifest_authorizes :: proc(m: ^Profile_Manifest, default: ms.Profile_ID, grants: []Profile_Grant) -> bool {
	if len(grants) != int(m.catalog.count) || default != m.catalog.default {
		return false
	}
	for i in 0 ..< int(m.catalog.count) {
		found := false
		for g in grants {
			if g.id == m.catalog.ids[i] {
				sealed, sok := profile_manifest_model(m, i)
				fp, ok := profile_fingerprint(g)
				if !ok || !sok || fp != m.fps[i] || g.model != sealed {
					return false
				}
				found = true
			}
		}
		if !found {
			return false
		}
	}
	return true
}

profile_history_encode :: proc(id: rs.Identity, c: ms.Catalog, h: ms.History, out: []u8) -> int {
	if len(out) < PROFILE_HISTORY_MAX || h.count > ms.MAX_REQUESTS || !ms.catalog_valid(c) {
		return 0
	}
	ident := id
	n := copy(out, PROFILE_HISTORY_MAGIC)
	put_le(out[n:n + 8], ident.run_id)
	n += 8
	n += copy(out[n:], ident.definition[:])
	n += copy(out[n:], ident.policy[:])
	put_le(out[n:n + 4], u64(h.count))
	n += 4
	for i in 0 ..< int(h.count) {
		row := h.rows[i]
		pid, pok := ms.catalog_profile(c, row.target)
		if !pok {
			return 0
		}
		put_le(out[n:n + 4], u64(row.revision))
		n += 4
		put_le(out[n:n + 8], row.anchor_revision)
		n += 8
		n += copy(out[n:], row.anchor_digest[:])
		put_le(out[n:n + 8], row.mask[0])
		n += 8
		put_le(out[n:n + 8], row.mask[1])
		n += 8
		out[n] = u8(pid)
		n += 1
	}
	digest := sha256(out[:n])
	n += copy(out[n:], digest[:])
	return n
}

// Everything knowable from the bytes: version, exact size, hash, identity,
// contiguous revisions, nondecreasing anchors, masks inside the plan's agent
// steps, targets inside the sealed catalog and no all-no-op rows.
profile_history_decode :: proc(
	data: []u8, id: rs.Identity, c: ms.Catalog, plan_mask: ms.Mask,
) -> (h: ms.History, ok: bool) {
	hist, hok := ms.profile_history(c)
	if !hok || len(data) < HISTORY_HEAD + 32 || len(data) > PROFILE_HISTORY_MAX ||
	   string(data[:8]) != PROFILE_HISTORY_MAGIC {
		return {}, false
	}
	h = hist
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
		target, tok := ms.catalog_target(c, ms.Profile_ID(data[n]))
		n += 1
		if !tok {
			return {}, false
		}
		row.target = target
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
