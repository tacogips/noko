// Pure decisions of the versioned local connector host. No filesystem, process,
// environment or clock access: every procedure is a function of values and is replayed
// by the Quint consumer and bounded by proofs/Admission.lean. A slot, a grant or a plan
// conveys no authority by itself. Admission recomputes everything it uses.
package connector_host

// Seeded defects for the negative controls in tests/connectorhost/check.py. Empty in
// every real build.
MUTANT :: #config(HOST_MUTANT, "")

DIGEST_BYTES :: 32
Digest :: [DIGEST_BYTES]u8

ROUTES :: 3

Reason :: enum u8 {
	None,
	Invalid_Request, // syntax or field rules, decided before any target IO
	Denied, // missing explicit grant or authority
	Stale, // generation fence
	Expired,
	Busy,
	Corrupt,
	Limit,
	Cancelled,
	Allocation,
	Handler,
	IO,
	Unknown_Write, // ambiguous publication, no success claimed
	Wrong_Owner,
	Wrong_Store,
	Substituted, // route, release or pin differs from the installed capability
	Target_Changed,
	Not_Active,
	Bad_State,
	Downgrade,
	Exhausted,
	Clock,
	Unsafe,
	Unsupported,
	Missing,
	Exists,
	Unverified, // linked build does not match the immutable pin table
}

Slot_State :: enum u8 {
	Absent,
	Inactive,
	Active,
	Revoked,
}

Grant :: struct {
	owner:      u32,
	store:      Digest,
	issued:     u64,
	expiry:     u64,
	generation: u64,
	target:     Digest,
	input_cap:  u64,
	output_cap: u64,
}

Slot :: struct {
	route:      u8,
	state:      Slot_State,
	generation: u64,
	release:    u32,
	floor:      u32, // highest release ever installed in this slot
	pin:        Digest,
	grant:      Grant,
}

Ceilings :: struct {
	input:  u64,
	output: u64,
}

Change :: enum u8 {
	Install,
	Activate,
	Revoke,
	Upgrade,
	Remove,
}

Change_Request :: struct {
	kind:                Change,
	expected_generation: u64,
	expected_pin:        Digest, // exact current pin, zero for an absent slot
	release:             u32, // install or upgrade
	new_pin:             Digest, // operator pin for install or upgrade
	linked_pin:          Digest, // pin of the linked revision for `release`
	grant:               Grant, // activate: owner, store, target, caps and expiry
	ceilings:            Ceilings, // linked ceilings of the slot release
	now:                 u64,
}

// One confirmed change. The input slot is returned unchanged on every refusal.
apply :: proc(s: Slot, r: Change_Request) -> (Slot, Reason) {
	if MUTANT != "drop_change_generation" && r.expected_generation != s.generation {return s, .Stale}
	if s.generation == max(u64) {return s, .Exhausted}
	if r.expected_pin != s.pin {return s, .Substituted}
	n := s
	n.generation = s.generation + 1
	switch r.kind {
	case .Install:
		if s.state != .Absent {return s, .Bad_State}
		if r.release == 0 || (MUTANT != "allow_downgrade" && r.release < s.floor) {return s, .Downgrade}
		if r.new_pin != r.linked_pin {return s, .Substituted}
		n.state = .Inactive
		n.release = r.release
		n.pin = r.linked_pin
		n.floor = max(s.floor, r.release)
		n.grant = {}
	case .Activate:
		if s.state != .Inactive && s.state != .Revoked {return s, .Bad_State}
		g := r.grant
		if g.input_cap == 0 || g.output_cap == 0 || g.input_cap > r.ceilings.input || g.output_cap > r.ceilings.output {return s, .Limit}
		if r.now >= g.expiry && !(MUTANT == "equal_expiry" && r.now == g.expiry) {return s, .Expired}
		n.state = .Active
		n.grant = g
		n.grant.issued = r.now
		n.grant.generation = n.generation
	case .Revoke:
		if s.state != .Active {return s, .Bad_State}
		n.state = .Revoked
		if MUTANT != "retain_grant" {n.grant = {}}
	case .Upgrade:
		if s.state == .Absent {return s, .Bad_State}
		if MUTANT != "allow_downgrade" && r.release <= s.release {return s, .Downgrade}
		if r.new_pin != r.linked_pin {return s, .Substituted}
		n.state = .Inactive
		n.release = r.release
		n.pin = r.linked_pin
		n.floor = max(s.floor, r.release)
		if MUTANT != "retain_grant" {n.grant = {}}
	case .Remove:
		if s.state == .Absent {return s, .Bad_State}
		n.state = .Absent
		n.floor = max(s.floor, s.release)
		n.release = 0
		n.pin = {}
		if MUTANT != "retain_grant" {n.grant = {}}
	}
	return n, .None
}

Request :: struct {
	owner:      u32,
	store:      Digest,
	route:      u8,
	release:    u32,
	pin:        Digest,
	generation: u64,
	target:     Digest,
	input_size: u64,
	input_cap:  u64,
	output_cap: u64,
	now:        u64,
}

// Successful admission implies exact owner, store, capability, target and generation
// equality, active state, strict expiry and every requested bound inside the grant and
// the linked ceilings. Lean: proofs/Admission.lean.
admit :: proc(s: Slot, c: Ceilings, r: Request) -> Reason {
	if s.state != .Active {return .Not_Active}
	g := s.grant
	if MUTANT != "drop_owner" && r.owner != g.owner {return .Wrong_Owner}
	if r.store != g.store {return .Wrong_Store}
	if MUTANT != "drop_generation" && (r.generation != s.generation || g.generation != s.generation) {return .Stale}
	if r.route != s.route || r.release != s.release {return .Substituted}
	if MUTANT != "drop_pin" && r.pin != s.pin {return .Substituted}
	if MUTANT != "drop_target" && r.target != g.target {return .Target_Changed}
	if r.now < g.issued {return .Clock}
	if r.now >= g.expiry && !(MUTANT == "equal_expiry" && r.now == g.expiry) {return .Expired}
	if r.input_cap > g.input_cap || g.input_cap > c.input || r.output_cap > g.output_cap || g.output_cap > c.output {return .Limit}
	if r.input_size > r.input_cap {return .Limit}
	return .None
}

// Publication state of one in-process store handle.
Mode :: enum u8 {
	Ready,
	Unknown, // an ambiguous publication is unresolved
}

Publish :: enum u8 {
	Done,
	Failed, // before the rename, the old head is preserved
	Ambiguous, // after the rename or on acknowledgement
}

Cell :: struct {
	slot:    Slot,
	mode:    Mode,
	pending: Slot,
}

// Fold one publication attempt. Only Done confirms.
publish_result :: proc(c: Cell, next: Slot, p: Publish) -> (n: Cell, r: Reason, confirmed: bool) {
	if c.mode != .Ready {return c, .Unknown_Write, false}
	n = c
	switch p {
	case .Done:
		n.slot = next
		return n, .None, true
	case .Failed:
		return c, .IO, false
	case .Ambiguous:
		n.mode = .Unknown
		n.pending = next
		return n, .Unknown_Write, MUTANT == "confirm_unknown"
	}
	return c, .IO, false
}

// One change against a cell: the mode guard, the pure decision, then the fold of the
// publication outcome. Production publishes between apply and publish_result with the
// same two procedures.
change_step :: proc(c: Cell, r: Change_Request, p: Publish) -> (n: Cell, why: Reason, confirmed: bool) {
	if c.mode != .Ready {return c, .Unknown_Write, false}
	next, aw := apply(c.slot, r)
	if aw != .None {return c, aw, false}
	return publish_result(c, next, p)
}

Observed :: enum u8 {
	Old,
	New,
	Other,
}

// Resolve an ambiguity from a locked reopen that validated the winning head.
reopen :: proc(c: Cell, o: Observed) -> (Cell, Reason) {
	if c.mode != .Unknown {return c, .Bad_State}
	n := c
	switch o {
	case .Old:
		n.mode = .Ready
		return n, .None
	case .New:
		n.slot = c.pending
		n.mode = .Ready
		return n, .None
	case .Other:
		return c, .Corrupt
	}
	return c, .Corrupt
}

// Resolution is metadata only and never dispatches. It shares the admission order of an
// invocation up to the dispatch edge.
decide_resolve :: proc(s: Slot, c: Ceilings, r: Request, mode: Mode, h: Hooks) -> Reason {
	if mode != .Ready {return .Unknown_Write}
	if h.cancelled(h.ctx) {return .Cancelled}
	now, ok := h.now(h.ctx)
	if !ok {return .Clock}
	req := r
	req.now = now
	return admit(s, c, req)
}

Dispatch_Status :: enum u8 {
	Ok,
	Handler_Failed,
	Limit,
	Allocation,
	Cancelled,
}

// Effects the invoke decision may use. Production wires real ones, replay wires counters.
Hooks :: struct {
	ctx:       rawptr,
	now:       proc(ctx: rawptr) -> (u64, bool),
	cancelled: proc(ctx: rawptr) -> bool,
	dispatch:  proc(ctx: rawptr) -> Dispatch_Status,
}

Outcome :: struct {
	reason:    Reason,
	calls:     u32, // handler calls actually made, at most one
	confirmed: bool,
}

// One invocation under the lock: admit, recheck at the dispatch edge, dispatch once, then
// admit again at completion. Cancellation latches and discards output. Confirmation
// requires a matching completion.
decide_invoke :: proc(s: Slot, c: Ceilings, r: Request, mode: Mode, h: Hooks) -> Outcome {
	if mode != .Ready {return {reason = .Unknown_Write}}
	if h.cancelled(h.ctx) {return {reason = .Cancelled}}
	req := r
	now, ok := h.now(h.ctx)
	if !ok {return {reason = .Clock}}
	req.now = now
	if why := admit(s, c, req); why != .None {return {reason = why}}
	if h.cancelled(h.ctx) {return {reason = .Cancelled}}
	now2, ok2 := h.now(h.ctx)
	if !ok2 || now2 < now {return {reason = .Clock}}
	req.now = now2
	if why := admit(s, c, req); why != .None {return {reason = why}}
	status := h.dispatch(h.ctx)
	out := Outcome{calls = 1}
	cancelled := status == .Cancelled || h.cancelled(h.ctx)
	switch status {
	case .Ok:
	case .Handler_Failed:
		out.reason = .Handler
		return out
	case .Limit:
		out.reason = .Limit
		return out
	case .Allocation:
		out.reason = .Allocation
		return out
	case .Cancelled:
	}
	if cancelled && MUTANT != "confirm_cancelled" {
		out.reason = .Cancelled
		return out
	}
	now3, ok3 := h.now(h.ctx)
	if !ok3 || now3 < now2 {
		out.reason = .Clock
		return out
	}
	req.now = now3
	if why := admit(s, c, req); why != .None {
		out.reason = why
		return out
	}
	out.confirmed = true
	return out
}
