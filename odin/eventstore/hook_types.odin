package eventstore

// Plain data for the verified hook admit operation. The store defines these
// types and never imports the hook packages. A trusted local caller supplies a
// pure decision procedure. Every field is fixed size or borrowed for the span
// of one call. Nothing here holds a handle, a clock or a path.

HOOK_QUOTA_MAX :: 1 << 20
HOOK_DIGEST_LEN :: 32
HOOK_RELAY_LEN :: 64
HOOK_KEY_MAX :: 64
HOOK_PROFILE_MAX :: 1
HOOK_DEAD_REASON :: "unsupported_kind"

// One admit request. Strings and the payload borrow the caller. The store
// copies what it keeps before returning. The payload is empty exactly when
// supported is false, because the raw body of a dead letter is never kept.
Hook_Request :: struct {
	instance:      string,
	source:        string,
	scope:         string,
	kind:          string,
	profile:       u8,
	fingerprint:   [HOOK_DIGEST_LEN]u8,
	replay_key:    string,
	relay_id:      string,
	time:          i64,
	digest:        [HOOK_DIGEST_LEN]u8,
	supported:     bool,
	payload:       []u8,
	key_quota:     i64,
	outcome_quota: i64,
}

// A stored identity row found under the writer lock. kind borrows a buffer
// owned by the store call and is valid only inside the decision procedure.
Hook_Row :: struct {
	found:    bool,
	dead:     bool,
	seq:      i64,
	kind:     string,
	time:     i64,
	digest:   [HOOK_DIGEST_LEN]u8,
	position: i64,
}

Hook_Binding :: enum u8 {
	Unbound,
	Bound,
}

// Facts reloaded under the writer lock inside the transaction. Quotas are the
// larger of the stored and the requested values, so they never decrease.
Hook_Facts :: struct {
	binding:       Hook_Binding,
	replay:        Hook_Row,
	relay:         Hook_Row,
	keys:          i64,
	key_quota:     i64,
	outcomes:      i64,
	outcome_quota: i64,
	cursor:        i64,
	next_position: i64,
	unsettled:     bool,
	intake_seq:    i64,
	cancelled:     bool,
}

Hook_Outcome :: enum u8 {
	None,
	Pending,
	Dead,
}

Hook_Key_Role :: enum u8 {
	None,
	Original,
	Alias,
}

// The atomic writes a decision asks for. It carries no strings. The store
// derives every written value from its own request and checked facts, so a
// mutation cannot name an unrelated source or row.
Hook_Mutation :: struct {
	bind_source: bool,
	key:         Hook_Key_Role,
	intake:      Hook_Outcome,
	seq:         i64,
	position:    i64,
}

Hook_Resolve :: enum u8 {
	None,
	Replay,
	Relay,
}

// apply false applies nothing. A refusal or an exact retry sets resolve to
// name the stored outcome to report. code is returned unchanged.
Hook_Decision :: struct {
	apply:    bool,
	resolve:  Hook_Resolve,
	mutation: Hook_Mutation,
	code:     u8,
}

// Pure decision procedure. The store calls it once with copies of the request
// and facts. ctx is opaque and stays owned by the caller. The procedure gets no
// handle, clock or I/O and must not keep any borrowed field.
Hook_Decide :: #type proc(ctx: rawptr, req: Hook_Request, facts: Hook_Facts) -> Hook_Decision

// receipt is the intake sequence of the new or existing outcome, or zero.
// applied is true exactly when the call committed a mutation. An alias commits
// one key and no event.
Hook_Result :: struct {
	applied:  bool,
	code:     u8,
	receipt:  i64,
	dead:     bool,
	position: i64,
	repaired: bool,
}

// Read only view of the hook ledger for status and tests.
Hook_Summary :: struct {
	present:       bool,
	intake:        i64,
	keys:          i64,
	checkpoint:    i64,
	stale:         bool,
	key_quota:     i64,
	outcome_quota: i64,
}
