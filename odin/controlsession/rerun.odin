package controlsession

// The bounded rerun decision of `noko workflow serve --rerun`
// (docs/migration/noko-graphql-rerun.md). Pure values only, no IO.
//
// Three tuples name the same derive. The requested tuple is what the one
// GraphQL call was coerced to. The authorized tuple is what the launch bound.
// The observed tuple is what the owner read under its exclusive token. The
// decision admits only when all three agree byte for byte and every owner side
// fact holds. The counts of the generation stay those of Control.

RERUN_GRANT_BYTES :: 32
RERUN_MAX_STEP_BYTES :: 256

Rerun_Tuple :: struct {
	parent:   u64,
	child:    u64,
	revision: u64,
	step:     string, // borrowed for the call
	grant:    [RERUN_GRANT_BYTES]u8, // fingerprint of the fixture grant
}

// Facts the owner established under its exclusive token. Each is an assumption
// of this package and is checked by the host.
Rerun_Facts :: struct {
	source_verified: bool, // settled, confirmed parent with verified pins
	child_free:      bool, // both child names absent
	authority_live:  bool, // the principal and generation are still live
}

cs_rerun_tuple_valid :: proc "contextless" (t: Rerun_Tuple) -> bool {
	return t.parent != 0 && t.child != 0 && t.parent != t.child && t.revision != 0 && t.revision <= 0xffff_ffff &&
		len(t.step) != 0 && len(t.step) <= RERUN_MAX_STEP_BYTES
}

cs_rerun_tuple_equal :: proc "contextless" (a, b: Rerun_Tuple) -> bool {
	return a.parent == b.parent && a.child == b.child && a.revision == b.revision && a.step == b.step && a.grant == b.grant
}

// Pure decision. True only for three equal valid tuples and all facts.
cs_rerun_decide :: proc "contextless" (requested, authorized, observed: Rerun_Tuple, f: Rerun_Facts) -> bool {
	if !cs_rerun_tuple_valid(authorized) { return false }
	if !cs_rerun_tuple_equal(requested, authorized) || !cs_rerun_tuple_equal(authorized, observed) { return false }
	return f.source_verified && f.child_free && f.authority_live
}

// Bind a fresh generation to the authorized tuple. The revision of the control
// value is the revision of the tuple.
cs_rerun_init :: proc "contextless" (c: ^Control, generation: u64, authorized: Rerun_Tuple) -> bool {
	if !cs_rerun_tuple_valid(authorized) { return false }
	return cs_init(c, .Rerun, generation, authorized.revision)
}

// The owner admission of one rerun. Refused transitions leave c unchanged.
cs_rerun_admit :: proc "contextless" (c: ^Control, generation: u64, requested, authorized, observed: Rerun_Tuple, f: Rerun_Facts) -> bool {
	if c == nil || c.op != .Rerun { return false }
	if !cs_rerun_decide(requested, authorized, observed, f) { return false }
	return cs_admit(c, generation, .Rerun, observed.revision, true)
}

// Record how the one derive ended. A child that is published but not confirmed
// is an ambiguous settlement. It closes the attempt with no settlement, so
// there is no reply and no retry.
cs_rerun_settle :: proc "contextless" (c: ^Control, generation: u64, confirmed, published: bool) -> bool {
	return cs_settle(c, generation, confirmed && published)
}

// A child ID is written as a quoted decimal into a slot of exactly
// RERUN_ID_SLOT bytes, padded with spaces, so the reserved size never changes.
RERUN_ID_DIGITS :: 20
RERUN_ID_SLOT :: RERUN_ID_DIGITS + 2

cs_fill_id_slot :: proc "contextless" (slot: []u8, v: u64) -> bool {
	if len(slot) != RERUN_ID_SLOT || v == 0 { return false }
	digits: [RERUN_ID_DIGITS]u8
	i := len(digits)
	x := v
	for {
		i -= 1
		digits[i] = u8('0' + x % 10)
		x /= 10
		if x == 0 { break }
	}
	n := len(digits) - i
	slot[0] = '"'
	copy(slot[1:], digits[i:])
	slot[1 + n] = '"'
	for k in 2 + n ..< len(slot) { slot[k] = ' ' }
	return true
}
