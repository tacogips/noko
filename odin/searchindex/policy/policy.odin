// Package policy holds the pure publication, visibility and cleanup decisions
// of the persistent search index. odin/searchindex calls exactly these
// procedures. proofs/Policy.lean states the same rules and replay/ drives them
// from model.qnt traces. No IO, allocation, clock or provider import.
package searchindex_policy

// Test-only seeded defects for the negative controls. Empty in production.
MUTANT :: #config(SEARCHINDEX_MUTANT, "")

SOURCES :: 2 // 0 board, 1 notes

// What an index generation was built from, and what a reader sees now.
Vector :: struct {
	present:   [SOURCES]bool,
	version:   [SOURCES]u64,
	image:     [SOURCES][32]u8,
	principal: u64,
	epoch:     u64,
}

Head :: struct {
	exists:     bool,
	generation: u64,
	vector:     Vector,
}

// --- publication ---------------------------------------------------------------

// Facts read under the publication lock just before the head rename.
Publish_Check :: struct {
	literal_done: bool, // literal file closed, flushed and verified
	word_done:    bool, // word file closed, flushed and verified
	verified:     bool, // reopened inventory equals the target
	pins_same:    bool, // source pins, versions and images still equal the capture
	grant_same:   bool, // principal, grant and epoch still equal the capture
	base_same:    bool, // the head is still the expected base
	cancelled:    bool,
}

Publish_Verdict :: enum u8 {
	Publish,
	Incomplete,
	Pins,
	Grant,
	Base,
	Cancelled,
}

publish_verdict :: proc "contextless" (c: Publish_Check) -> Publish_Verdict {
	if c.cancelled {return .Cancelled}
	when MUTANT == "partial_swap" {
		// Seeded defect: one finished mode is enough to swap the head.
		if !(c.literal_done || c.word_done) || !c.verified {return .Incomplete}
	} else when MUTANT == "early_advance" {
		// Seeded defect: unfinished work still passes this guard.
	} else {
		if !(c.literal_done && c.word_done && c.verified) {return .Incomplete}
	}
	if !c.pins_same {return .Pins}
	if !c.grant_same {return .Grant}
	if !c.base_same {return .Base}
	return .Publish
}

// The head after one publication attempt. Only a Publish verdict moves it.
next_head :: proc "contextless" (base: Head, generation: u64, target: Vector, v: Publish_Verdict) -> Head {
	when MUTANT == "early_advance" {
		// Seeded defect: attempted work advances the watermark.
		return Head{exists = true, generation = generation, vector = target}
	} else {
		if v != .Publish {return base}
		return Head{exists = true, generation = generation, vector = target}
	}
}

// Only an installed and flushed head can be acknowledged.
acknowledge_install :: proc "contextless" (flushed: bool) -> bool {
	return flushed
}

// Generation IDs and versions never wrap.
next_generation :: proc "contextless" (previous: u64) -> (u64, bool) {
	if previous == max(u64) {return 0, false}
	return previous + 1, true
}

// --- sync ----------------------------------------------------------------------

Sync_Verdict :: enum u8 {
	Apply,
	Missing_Base,
	Bad_Format,
	Bad_Binding,
	Regression,
	Changed_Image,
}

sync_verdict :: proc "contextless" (base: Head, format_ok, same_binding: bool, target: Vector) -> Sync_Verdict {
	if !base.exists {return .Missing_Base}
	if !format_ok {return .Bad_Format}
	if !same_binding || base.vector.present != target.present || base.vector.principal != target.principal {
		return .Bad_Binding
	}
	for i in 0 ..< SOURCES {
		if !target.present[i] {continue}
		if target.version[i] < base.vector.version[i] {return .Regression}
		if target.version[i] == base.vector.version[i] && target.image[i] != base.vector.image[i] {return .Changed_Image}
	}
	if target.epoch < base.vector.epoch {return .Regression}
	return .Apply
}

// A key stays live exactly when the complete authorized walk still lists it.
live_after :: proc "contextless" (in_base, in_target: bool) -> bool {
	when MUTANT == "ignored_tombstone" {
		return in_base || in_target // seeded defect: a deleted key keeps postings
	} else {
		return in_target
	}
}

// --- visibility ----------------------------------------------------------------

Read_Verdict :: enum u8 {
	Allow,
	Missing, // no head
	Widening, // the request needs a source the generation never indexed
	Revoked, // the principal is no longer active
	Stale, // a requested source or the grant moved
}

// Checked before ranking and again before release. want names the sources the
// request reads. Unrequested sources are never compared.
read_verdict :: proc "contextless" (head: Head, now: Vector, want: [SOURCES]bool, active: bool) -> Read_Verdict {
	if !head.exists {return .Missing}
	for i in 0 ..< SOURCES {
		if want[i] && !head.vector.present[i] {return .Widening}
	}
	if !active {return .Revoked}
	when MUTANT == "skip_grant" {
		// Seeded defect: a changed principal or epoch is not rechecked.
	} else {
		if head.vector.principal != now.principal || head.vector.epoch != now.epoch {return .Stale}
	}
	for i in 0 ..< SOURCES {
		if !want[i] {continue}
		if !now.present[i] || head.vector.version[i] != now.version[i] || head.vector.image[i] != now.image[i] {return .Stale}
	}
	return .Allow
}

// A hit key may be released only when the pinned inventory holds its exact
// current fingerprint and the projection of this request still lists it.
hit_allowed :: proc "contextless" (in_inventory, same_fingerprint, in_request: bool) -> bool {
	return in_inventory && same_fingerprint && in_request
}

// --- cleanup -------------------------------------------------------------------

// Retire a generation only when it is owned, not the head and not pinned.
retire_verdict :: proc "contextless" (owned, is_head, pinned: bool) -> bool {
	if !owned || is_head {return false}
	when MUTANT == "premature_reclaim" {
		return true // seeded defect: a pinned old reader loses its files
	} else {
		return !pinned
	}
}
