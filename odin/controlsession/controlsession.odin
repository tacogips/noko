package controlsession

// The write authority of one `noko workflow serve --control` launch generation
// (docs/migration/noko-graphql-control.md). The transport lifecycle stays in
// odin/runtimesession. This package owns only the small value transitions of
// one confirmed mutation.
//
//   0 <= settlements <= admissions <= dispatches <= reserved <= 1
//   dispatches + observations <= reserved
//   replies <= settlements + observations
//
// An observation is a confirmed finished head answered without a write (see
// docs/migration/noko-graphql-session-mutations.md).
//
// Pure: no IO, no host, store, cmd or vendor import. Every transition returns
// whether it was accepted and leaves the whole value unchanged when refused.
// Retirement is monotone. A settlement that was already admitted may still be
// recorded after retirement, because cleanup must finish, but a reply is
// suppressed once the generation is retired.

// The three scopes of the one granted operation. None is never a valid grant.
Operation :: enum u8 {
	None,
	Cancel,
	Resume,
	Continue,
	Rerun, // the bounded rerun tuple of rerun.odin
}

// Revisions are positive u32 values. Ten decimal digits hold every one.
MAX_REVISION_DIGITS :: 10

Control :: struct {
	op:          Operation, // the bound operation, fixed at init
	generation:  u64, // nonzero identity of this launch generation
	revision:    u64, // the bound checked revision R, nonzero
	reserved:    u8,
	dispatches:  u8,
	admissions:  u8,
	settlements: u8, // confirmed settlements only
	replies:     u8,
	observations: u8, // finished heads answered instead of a dispatch
	closed:      bool, // a settlement of either kind was recorded
	retired:     bool,
}

cs_valid_operation :: proc "contextless" (op: Operation) -> bool {
	return op == .Cancel || op == .Resume || op == .Continue || op == .Rerun
}

// Bind a fresh generation. Rejects an invalid enum value, a zero generation and
// a zero or non-u32 revision.
cs_init :: proc "contextless" (c: ^Control, op: Operation, generation, revision: u64) -> bool {
	if c == nil || !cs_valid_operation(op) || generation == 0 || revision == 0 || revision > 0xffff_ffff { return false }
	c^ = Control{op = op, generation = generation, revision = revision}
	return true
}

@(private)
cs_live :: proc "contextless" (c: ^Control, generation: u64) -> bool {
	return c != nil && cs_valid_operation(c.op) && generation != 0 && generation == c.generation && !c.retired
}

// Reserve the one attempt. Transport framing, 401 and disconnect spend it too.
cs_reserve :: proc "contextless" (c: ^Control, generation: u64) -> bool {
	if !cs_live(c, generation) || c.reserved != 0 { return false }
	c.reserved = 1
	return true
}

// Spend the one dispatch immediately before entering runhost.
cs_dispatch :: proc "contextless" (c: ^Control, generation: u64) -> bool {
	if !cs_live(c, generation) || c.reserved != 1 || c.dispatches != 0 || c.observations != 0 { return false }
	c.dispatches = 1
	return true
}

// The scope and revision decision at the owner admission point. It is the
// production decision that the Quint replay drives. owner_exact says the
// owner-side checks of the exact head, receipt and question passed.
cs_admit_ok :: proc "contextless" (c: ^Control, generation: u64, op: Operation, revision: u64, owner_exact: bool) -> bool {
	if !cs_live(c, generation) || c.dispatches != 1 || c.admissions != 0 { return false }
	return owner_exact && op == c.op && revision == c.revision
}

// Record an owner admission. Needs a live generation, the bound scope, the bound
// revision and an exact owner head.
cs_admit :: proc "contextless" (c: ^Control, generation: u64, op: Operation, revision: u64, owner_exact: bool) -> bool {
	if !cs_admit_ok(c, generation, op, revision, owner_exact) { return false }
	c.admissions = 1
	return true
}

// Record how the one dispatch ended. A confirmed settlement needs an admission.
// A refusal before admission closes the attempt without a settlement. Allowed
// after retirement so that cleanup can finish. Never repeats.
cs_settle :: proc "contextless" (c: ^Control, generation: u64, confirmed: bool) -> bool {
	if c == nil || !cs_valid_operation(c.op) || generation == 0 || generation != c.generation { return false }
	if c.dispatches != 1 || c.closed { return false }
	if confirmed {
		if c.admissions != 1 { return false }
		c.settlements = 1
	}
	c.closed = true
	return true
}

// Record a confirmed finished head used instead of a dispatch. Only the resume
// scope may accept this way. The head must be exact at the bound revision.
cs_observe_terminal :: proc "contextless" (c: ^Control, generation, revision: u64, owner_exact: bool) -> bool {
	if !cs_live(c, generation) || c.op != .Resume || c.reserved != 1 || c.dispatches != 0 || c.observations != 0 { return false }
	if !owner_exact || revision != c.revision { return false }
	c.observations = 1
	return true
}

// The decision to hand a success to the transport. Late success is suppressed.
cs_reply :: proc "contextless" (c: ^Control, generation: u64) -> bool {
	if !cs_live(c, generation) || c.settlements + c.observations != 1 || c.replies != 0 { return false }
	c.replies = 1
	return true
}

// Expiry, stop or release retires the grant. Monotone, and a repeat is refused.
cs_retire :: proc "contextless" (c: ^Control) -> bool {
	if c == nil || c.retired { return false }
	c.retired = true
	return true
}

// A lost delivery never restores a right. This is only a probe for tests and
// the model. It never changes state.
cs_can_rearm :: proc "contextless" (c: ^Control) -> bool {
	return c != nil && c.reserved == 0 && !c.retired && cs_valid_operation(c.op)
}

cs_invariant :: proc "contextless" (c: ^Control) -> bool {
	if c == nil { return false }
	if c.reserved > 1 || c.dispatches > c.reserved || c.admissions > c.dispatches { return false }
	if c.settlements > c.admissions || c.replies > c.settlements + c.observations { return false }
	if c.observations > 1 || c.dispatches + c.observations > c.reserved { return false }
	if c.observations == 1 && c.op != .Resume { return false }
	if c.settlements == 1 && !c.closed { return false }
	if c.closed && c.dispatches != 1 { return false }
	if c.admissions == 1 && (!cs_valid_operation(c.op) || c.revision == 0 || c.generation == 0) { return false }
	return true
}

// Write v as canonical decimal digits followed by spaces into a slot of exactly
// MAX_REVISION_DIGITS + 2 bytes of the form `"` digits `"` and padding. The
// total length never changes, so a reserved response keeps its exact size.
// Returns false for a short slot or a value above u32.
cs_fill_slot :: proc "contextless" (slot: []u8, v: u64) -> bool {
	if len(slot) != MAX_REVISION_DIGITS + 2 || v > 0xffff_ffff { return false }
	digits: [MAX_REVISION_DIGITS]u8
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
