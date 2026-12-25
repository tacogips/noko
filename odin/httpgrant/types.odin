package httpgrant

// Bridge from the pure agentpolicy decisions to one HTTP Turn of httpturns
// (docs/migration/noko-workflow-http-grants.md, Gate A). It holds no credential,
// prompt copy, file, socket or global state. All strings are borrowed from the
// trusted host and must stay immutable until the entry they bind is settled.

import "core:sync"
import "../adapter"
import policy "../agentpolicy"
import "../httpturns"
import agent "../../vendor/miko/agent"

// Fixed capacity of one run ledger. A full ledger denies and never evicts, so
// no settled or fenced key can be forgotten.
MAX_ATTEMPTS :: 64

// The full identity of one logical agent attempt. Every id is nonzero. The
// indices are carried beside the ids, so a projection never stands in for them.
Identity :: struct {
	run, plan, owner_epoch, execution, step, node:   u64,
	execution_index, step_index, node_index:         u32,
	slot_generation, attempt_ordinal:                u64,
	dispatch_revision, serial:                       u64,
}

// The logical attempt. It survives owner changes: a fresh serial, slot or
// owner epoch can never reopen a key that already exists in the ledger.
Key :: struct {
	run, plan, execution, step, node, ordinal: u64,
}

// Borrowed display names for adapter.Step_Identity. The execution index comes
// from Identity.
Names :: struct {
	execution, step, node: string,
}

// An opaque broker reference. It carries no secret.
Handle :: struct {
	issuer, id, generation: u64,
}

// What a trusted broker attests about one handle without reading a credential.
Lease :: struct {
	handle:                      Handle,
	identity:                    Identity,
	provider, model, endpoint:   string,
	clock_id:                    u64,
	// Absolute end on the shared monotonic clock.
	end_ms:                      u64,
}

// Credential scope of one redemption. Valid only inside the call.
Redeem_Use :: #type proc(user: rawptr, credential: string)

// The trusted broker. `lease` must not read or return a credential. `redeem`
// calls `use` exactly once on success and must wipe its scratch before it
// returns. A broker that cannot do so returns false without calling `use`. The
// ledger redeems one attempt once. A handle may name one attempt or, with
// `attest`, one node of one run whose steps can repeat.
Broker :: struct {
	ctx:    rawptr,
	issuer: u64,
	lease:  proc(ctx: rawptr, handle: Handle) -> (lease: Lease, ok: bool),
	redeem: proc(ctx: rawptr, handle: Handle, use: Redeem_Use, user: rawptr) -> bool,
	// Optional. When set it answers instead of `lease` and sees the full identity
	// of the attempt, for a broker whose handle names a node, not one attempt.
	attest: proc(ctx: rawptr, handle: Handle, id: Identity) -> (lease: Lease, ok: bool),
}

// Bounded progress metadata. The callback must not retain its arguments.
Progress :: struct {
	ticket:  policy.Ticket,
	ordinal: u32,
	kind:    agent.Event_Kind,
	bytes:   u64,
}
Progress_Sink :: struct {
	ctx:  rawptr,
	emit: proc(ctx: rawptr, record: Progress) -> bool,
}

Entry_State :: enum u8 {
	Empty,
	Issued,
	Held,
	Dispatched,
	Settled,
	// Recovered from a durable record with no conclusive settlement.
	Fenced,
}

// Immutable nonsecret outcome. Counts and codes only.
Outcome :: struct {
	verdict:        policy.Verdict,
	cause:          policy.Stop_Cause,
	reason:         adapter.Reason,
	category:       adapter.Category,
	latch:          httpturns.Latch,
	// The admission verdict of the transport table checked before charging.
	binding:        httpturns.Verdict,
	status:         u16,
	attempts:       u32,
	events:         u32,
	bytes:          u64,
	redeems, runs:  u32,
	charged:        bool,
	published:      bool,
	usage_present:  bool,
	// A charged attempt without conclusive settlement. No retry is allowed.
	unresolved:     bool,
	// Delivery could not be ruled out.
	uncertain:      bool,
}

Entry :: struct {
	state:    Entry_State,
	key:      Key,
	identity: Identity,
	grant:    policy.Grant,
	life:     policy.Lifecycle,
	control:  policy.Control,
	handle:   Handle,
	start_ms: u64,
	end_ms:   u64,
	outcome:  Outcome,
}

// One ledger per run. A trusted single writer owns it. It carries a mutex and a
// self address, so a copy is detected and refused by every entry point. The
// ledger must stay at one address from init until its last entry settles.
Ledger :: struct {
	self:                                      ^Ledger,
	mu:                                        sync.Mutex,
	run, plan, epoch, clock_id, run_end_ms:    u64,
	last_ms:                                   u64,
	count:                                     int,
	closed, quarantined:                       bool,
	entries:                                   [MAX_ATTEMPTS]Entry,
}

attempt_of :: proc "contextless" (id: Identity) -> policy.Attempt {
	return {run = id.run, generation = id.slot_generation, owner = id.owner_epoch, execution = id.execution, step = id.step, node = id.node}
}

ticket_of :: proc "contextless" (id: Identity) -> policy.Ticket {
	return {attempt_of(id), id.serial}
}

key_of :: proc "contextless" (id: Identity) -> Key {
	return {id.run, id.plan, id.execution, id.step, id.node, id.attempt_ordinal}
}

// Every id is nonzero. The execution index is 1 based like the adapter's.
identity_valid :: proc(id: Identity, names: Names) -> bool {
	if id.run == 0 || id.plan == 0 || id.owner_epoch == 0 || id.execution == 0 || id.step == 0 || id.node == 0 {
		return false
	}
	if id.slot_generation == 0 || id.attempt_ordinal == 0 || id.dispatch_revision == 0 || id.serial == 0 {
		return false
	}
	return adapter.identity_valid(step_identity(id, names))
}

step_identity :: proc "contextless" (id: Identity, names: Names) -> adapter.Step_Identity {
	return {workflow_execution_id = names.execution, step_id = names.step, node_id = names.node, execution_index = id.execution_index}
}
