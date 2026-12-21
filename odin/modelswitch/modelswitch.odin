package modelswitch

// Pure model-selection history for one durable run. No host, provider or
// storage imports: every function is a value transformation over bounded
// fixed arrays. A request selects only Base or Alternate (the two sealed
// models) for a set of step indices. Anchors are journal revisions the
// caller observed; a Dispatch at journal revision D uses the last request
// selecting its step whose anchor is strictly below D, otherwise Base.

MAX_STEPS    :: 128
MAX_REQUESTS :: 64

Mask :: [2]u64

// Legacy mode uses Base and Alternate only. Profile mode names catalog
// slots: Base is slot 0, Alternate slot 1 and Third slot 2 of the canonical
// catalog. Membership is always checked against the mode's own bound.
Target :: enum u8 {
	Base,
	Alternate,
	Third,
}

Row :: struct {
	revision:        u32, // 1-based model revision after this request
	anchor_revision: u64, // journal revision observed under the short lock
	anchor_digest:   [32]u8,
	mask:            Mask,
	target:          Target,
}

// default_target is the choice before any covering row. It is zero (Base)
// in legacy mode; profile mode sets it to the catalog slot of the explicit
// default profile.
History :: struct {
	count:          u32,
	default_target: Target,
	rows:           [MAX_REQUESTS]Row,
}

Refusal :: enum u8 {
	None,
	Terminal,
	Invalid, // empty mask, step outside the plan, or anchor moving backwards
	Stale, // expected revision names a different, already applied request
	Future, // expected revision beyond the current one
	Exhausted, // request budget used
	No_Op, // every selected step already desired
}

Outcome :: enum u8 {
	Appended,
	Duplicate,
	Refused,
}

Result :: struct {
	outcome:  Outcome,
	refusal:  Refusal,
	revision: u32, // revision of the request (Appended or Duplicate)
	changed:  Mask, // bits that changed desired assignment when first applied
}

Effect :: enum u8 {
	Pending,
	Dispatched,
	Superseded,
	Unchanged,
	Unused,
}

mask_has :: proc "contextless" (m: Mask, step: u32) -> bool {
	if step >= MAX_STEPS {
		return false
	}
	return (m[step >> 6] >> (step & 63)) & 1 == 1
}

mask_set :: proc "contextless" (m: ^Mask, step: u32) -> bool {
	if step >= MAX_STEPS {
		return false
	}
	m[step >> 6] |= u64(1) << (step & 63)
	return true
}

mask_empty :: proc "contextless" (m: Mask) -> bool {
	return m[0] == 0 && m[1] == 0
}

mask_subset :: proc "contextless" (m, of: Mask) -> bool {
	return m[0] & ~of[0] == 0 && m[1] & ~of[1] == 0
}

mask_count :: proc "contextless" (m: Mask) -> int {
	n := 0
	for step in u32(0) ..< MAX_STEPS {
		if mask_has(m, step) {
			n += 1
		}
	}
	return n
}

// Desired assignment of a step after the first `upto` requests.
desired_at :: proc "contextless" (h: History, step: u32, upto: u32) -> Target {
	t := h.default_target
	n := min(upto, h.count)
	for i in 0 ..< n {
		if mask_has(h.rows[i].mask, step) {
			t = h.rows[i].target
		}
	}
	return t
}

desired :: proc "contextless" (h: History, step: u32) -> Target {
	return desired_at(h, step, h.count)
}

// Bits of request i whose desired assignment actually changed.
changed_mask :: proc "contextless" (h: History, i: u32) -> Mask {
	out: Mask
	if i >= h.count {
		return out
	}
	for step in u32(0) ..< MAX_STEPS {
		if mask_has(h.rows[i].mask, step) && desired_at(h, step, i) != h.rows[i].target {
			mask_set(&out, step)
		}
	}
	return out
}

// Index of the request chosen for a Dispatch at journal revision d (strictly
// below), or -1 for the sealed base.
choose_index :: proc "contextless" (h: History, step: u32, d: u64) -> int {
	found := -1
	for i in 0 ..< int(h.count) {
		if mask_has(h.rows[i].mask, step) && h.rows[i].anchor_revision < d {
			found = i
		}
	}
	return found
}

choose :: proc "contextless" (h: History, step: u32, d: u64) -> Target {
	i := choose_index(h, step, d)
	if i < 0 {
		return h.default_target
	}
	return h.rows[i].target
}

refuse :: proc "contextless" (h: History, r: Refusal) -> (History, Result) {
	return h, Result{outcome = .Refused, refusal = r}
}

// Compare-and-set append. Terminal heads are refused before any
// deduplication. A retry is the same expected revision with the same
// canonical mask and target: it returns the original result even after
// later requests. Nothing is partly applied.
propose :: proc "contextless" (
	h: History, expected: u32, mask: Mask, target: Target,
	anchor_revision: u64, anchor_digest: [32]u8, plan_mask: Mask, terminal: bool,
) -> (History, Result) {
	if terminal {
		return refuse(h, .Terminal)
	}
	if mask_empty(mask) || !mask_subset(mask, plan_mask) || u8(target) > u8(Target.Alternate) {
		return refuse(h, .Invalid)
	}
	if expected > h.count {
		return refuse(h, .Future)
	}
	if expected < h.count {
		row := h.rows[expected]
		if row.mask == mask && row.target == target {
			return h, Result{outcome = .Duplicate, revision = row.revision, changed = changed_mask(h, expected)}
		}
		return refuse(h, .Stale)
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

// Effect of one selected step of request i. dispatches lists the journal
// revisions of that step's Dispatch records in ascending order. first is the
// first Dispatch strictly above the anchor, when one exists.
project :: proc "contextless" (
	h: History, i: u32, step: u32, dispatches: []u64, terminal: bool,
) -> (effect: Effect, first: u64, has_first: bool) {
	if i >= h.count || !mask_has(h.rows[i].mask, step) {
		return .Unchanged, 0, false
	}
	if !mask_has(changed_mask(h, i), step) {
		return .Unchanged, 0, false
	}
	anchor := h.rows[i].anchor_revision
	for d in dispatches {
		if d > anchor {
			for j in i + 1 ..< h.count {
				if h.rows[j].anchor_revision < d && mask_has(changed_mask(h, j), step) {
					return .Superseded, d, true
				}
			}
			return .Dispatched, d, true
		}
	}
	for j in i + 1 ..< h.count {
		if mask_has(changed_mask(h, j), step) {
			return .Superseded, 0, false
		}
	}
	if terminal {
		return .Unused, 0, false
	}
	return .Pending, 0, false
}
