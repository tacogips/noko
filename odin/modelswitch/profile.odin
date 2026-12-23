package modelswitch

// Profile mode: a closed catalog of one to three authorized provider/model
// profiles for per-step launch selection. Pure value operations only; the
// shared desired_at, choose and effect classification in modelswitch.odin
// operate on catalog slots (Target) with a checked slot < catalog.count.
// Legacy propose keeps terminal-before-dedupe; propose_profile checks the
// exact retry row first.

import pm "../profilemodels"

MAX_PROFILES :: 3

Profile_ID :: enum u8 {
	None,
	Claude,
	Codex,
	Agy,
	// Explicit-model protocol routes. Appended: no earlier tag is renumbered.
	Pi_Rpc,
	Cursor_Acp,
	Kiro_Acp,
	OpenCode_Acp,
	Muse_Acp,
}

PROFILE_ID_LAST :: Profile_ID.Muse_Acp

// A raw tag is checked before it becomes an index or an enum value.
profile_id_known :: proc "contextless" (tag: u8) -> bool {
	return tag >= u8(Profile_ID.Claude) && tag <= u8(PROFILE_ID_LAST)
}

Adapter_Kind :: enum u8 {
	None,
	Claude_Code,
	Codex,
	Antigravity,
	Pi_Rpc,
	Cursor_Acp,
	Kiro_Acp,
	OpenCode_Acp,
	Muse_Acp,
}

Effort :: enum u8 {
	Unset,
	Medium,
}

// The one model each fixed profile launches. Saved evidence of another model
// never grants a launch of this one.
CLAUDE_PROFILE_MODEL :: pm.CLAUDE_PROFILE_MODEL
CODEX_PROFILE_MODEL :: pm.CODEX_PROFILE_MODEL
AGY_PROFILE_MODEL :: pm.AGY_PROFILE_MODEL

Profile_Spec :: struct {
	id:            string,
	adapter:        Adapter_Kind,
	model:          string, // "" for an explicit-model profile
	effort:         Effort,
	// True when the grant supplies the sole concrete model. There is no fixed
	// production model for these routes.
	explicit_model: bool,
}

// The only tuples that exist in profile mode (one authoritative table).
profile_spec :: proc "contextless" (id: Profile_ID) -> (Profile_Spec, bool) {
	switch id {
	case .Claude: return Profile_Spec{"claude", .Claude_Code, CLAUDE_PROFILE_MODEL, .Medium, false}, true
	case .Codex: return Profile_Spec{"codex", .Codex, CODEX_PROFILE_MODEL, .Medium, false}, true
	case .Agy: return Profile_Spec{"agy", .Antigravity, AGY_PROFILE_MODEL, .Unset, false}, true
	case .Pi_Rpc: return Profile_Spec{"pi-rpc", .Pi_Rpc, "", .Unset, true}, true
	case .Cursor_Acp: return Profile_Spec{"cursor-acp", .Cursor_Acp, "", .Unset, true}, true
	case .Kiro_Acp: return Profile_Spec{"kiro-acp", .Kiro_Acp, "", .Unset, true}, true
	case .OpenCode_Acp: return Profile_Spec{"opencode-acp", .OpenCode_Acp, "", .Unset, true}, true
	case .Muse_Acp: return Profile_Spec{"muse-acp", .Muse_Acp, "", .Unset, true}, true
	case .None:
	}
	return {}, false
}

profile_parse :: proc "contextless" (s: string) -> (Profile_ID, bool) {
	for v in 1 ..= int(PROFILE_ID_LAST) {
		spec, _ := profile_spec(Profile_ID(v))
		if spec.id == s {
			return Profile_ID(v), true
		}
	}
	return .None, false
}

// Canonical catalog: distinct IDs sorted by ID value; the default is a member.
Catalog :: struct {
	count:   u8,
	ids:     [MAX_PROFILES]Profile_ID,
	default: Profile_ID,
}

catalog_make :: proc "contextless" (ids: []Profile_ID, default: Profile_ID) -> (c: Catalog, ok: bool) {
	if len(ids) < 1 || len(ids) > MAX_PROFILES {
		return {}, false
	}
	present: [int(PROFILE_ID_LAST) + 1]bool
	for id in ids {
		if !profile_id_known(u8(id)) || present[u8(id)] {
			return {}, false
		}
		present[u8(id)] = true
	}
	if !profile_id_known(u8(default)) || !present[u8(default)] {
		return {}, false
	}
	for v in 1 ..= int(PROFILE_ID_LAST) {
		if present[v] {
			c.ids[c.count] = Profile_ID(v)
			c.count += 1
		}
	}
	c.default = default
	return c, true
}

catalog_valid :: proc "contextless" (c: Catalog) -> bool {
	if c.count < 1 || c.count > MAX_PROFILES {
		return false
	}
	prev := Profile_ID.None
	has_default := false
	for i in 0 ..< int(c.count) {
		if c.ids[i] <= prev || !profile_id_known(u8(c.ids[i])) {
			return false
		}
		prev = c.ids[i]
		if c.ids[i] == c.default {
			has_default = true
		}
	}
	return has_default
}

catalog_target :: proc "contextless" (c: Catalog, id: Profile_ID) -> (Target, bool) {
	for i in 0 ..< int(c.count) {
		if c.ids[i] == id {
			return Target(i), true
		}
	}
	return .Base, false
}

catalog_profile :: proc "contextless" (c: Catalog, t: Target) -> (Profile_ID, bool) {
	if int(t) >= int(c.count) {
		return .None, false
	}
	return c.ids[int(t)], true
}

// Fresh history for a catalog: every agent step starts on the default.
profile_history :: proc "contextless" (c: Catalog) -> (h: History, ok: bool) {
	if !catalog_valid(c) {
		return {}, false
	}
	t, found := catalog_target(c, c.default)
	if !found {
		return {}, false
	}
	h.default_target = t
	return h, true
}

// Profile-mode compare-and-set. Order: request validity (empty set, step
// outside the plan, target outside the catalog), then the row at index
// `expected` (an exact mask+target match returns its original result without
// writing, even after later rows, exhaustion or termination; any other
// match is Stale), then Future, Terminal, Exhausted, anchor order and the
// all-no-op check. Nothing is partly applied.
propose_profile :: proc "contextless" (
	h: History, c: Catalog, expected: u32, mask: Mask, target: Target,
	anchor_revision: u64, anchor_digest: [32]u8, plan_mask: Mask, terminal: bool,
) -> (History, Result) {
	if !catalog_valid(c) || int(target) >= int(c.count) || mask_empty(mask) || !mask_subset(mask, plan_mask) {
		return refuse(h, .Invalid)
	}
	if expected < h.count {
		row := h.rows[expected]
		if row.mask == mask && row.target == target {
			return h, Result{outcome = .Duplicate, revision = row.revision, changed = changed_mask(h, expected)}
		}
		return refuse(h, .Stale)
	}
	if expected > h.count {
		return refuse(h, .Future)
	}
	if terminal {
		return refuse(h, .Terminal)
	}
	if h.count >= MAX_REQUESTS {
		return refuse(h, .Exhausted)
	}
	if h.count > 0 && anchor_revision < h.rows[h.count - 1].anchor_revision {
		return refuse(h, .Invalid)
	}
	changed: Mask
	for step in u32(0) ..< MAX_STEPS {
		if mask_has(mask, step) && desired(h, step) != target {
			mask_set(&changed, step)
		}
	}
	if mask_empty(changed) {
		return refuse(h, .No_Op)
	}
	next := h
	next.rows[h.count] = Row {
		revision = h.count + 1, anchor_revision = anchor_revision, anchor_digest = anchor_digest,
		mask = mask, target = target,
	}
	next.count = h.count + 1
	return next, Result{outcome = .Appended, revision = next.count, changed = changed}
}
