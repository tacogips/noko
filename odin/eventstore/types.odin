package eventstore

// Public types of the R5 local event ledger. The operations live in
// store_darwin.odin. Pure decisions live in odin/eventstore/policy.

import "base:runtime"
import policy "./policy"

Phase :: policy.Phase

ID_MAX :: policy.ID_MAX
PAYLOAD_MAX :: policy.PAYLOAD_MAX
TOKEN_LEN :: policy.TOKEN_LEN

// Canonical positive decimal that fits a signed 64-bit integer. Command
// parsers use this so the exact rule has one definition.
parse_cursor :: proc "contextless" (text: string) -> (value: i64, ok: bool) {
	return policy.parse_position(text)
}

// The one fixed local sink every event is bound to.
SINK_BINDING :: "local-sink-1"

Error :: enum u8 {
	None,
	Invalid_Input,
	Missing_Store,
	Unsafe_Store,
	Unsupported,
	Wrong_Instance,
	Unknown_Event,
	Bad_Envelope,
	Envelope_Mismatch,
	Wrong_Cursor,
	Wrong_Token,
	Conflict,
	Overlap,
	Gap,
	Exhausted,
	Busy,
	Cancelled,
	Uncertain,
	Not_Pending,
	Evidence_Missing,
	Evidence_Mismatch,
	Corrupt,
	Full,
	Out_Of_Memory,
	Storage,
	Rollback,
	// Appended for bound stores and hook admission so earlier values are unchanged.
	Unbound_Source,
	Stale_Revision,
	Wrong_Sink,
	Quarantined,
	Not_Head,
	Owner_Lost,
	Bad_Mutation,
	// The caller's time budget ran out before an effect.
	Expired,
}

// Stable bounded slug. It never contains payload bytes.
error_slug :: proc "contextless" (e: Error) -> string {
	switch e {
	case .None:
		return "ok"
	case .Invalid_Input:
		return "invalid_input"
	case .Missing_Store:
		return "missing_store"
	case .Unsafe_Store:
		return "unsafe_store"
	case .Unsupported:
		return "unsupported"
	case .Wrong_Instance:
		return "wrong_instance"
	case .Unknown_Event:
		return "unknown_event"
	case .Bad_Envelope:
		return "bad_envelope"
	case .Envelope_Mismatch:
		return "envelope_mismatch"
	case .Wrong_Cursor:
		return "wrong_cursor"
	case .Wrong_Token:
		return "wrong_token"
	case .Conflict:
		return "conflict"
	case .Overlap:
		return "overlap"
	case .Gap:
		return "gap"
	case .Exhausted:
		return "exhausted"
	case .Busy:
		return "busy"
	case .Cancelled:
		return "cancelled"
	case .Uncertain:
		return "uncertain"
	case .Not_Pending:
		return "not_issued"
	case .Evidence_Missing:
		return "evidence_missing"
	case .Evidence_Mismatch:
		return "evidence_mismatch"
	case .Corrupt:
		return "corrupt"
	case .Full:
		return "full"
	case .Out_Of_Memory:
		return "out_of_memory"
	case .Storage:
		return "storage_failure"
	case .Rollback:
		return "clock_rollback"
	case .Unbound_Source:
		return "unbound_source"
	case .Stale_Revision:
		return "stale_revision"
	case .Wrong_Sink:
		return "wrong_sink"
	case .Quarantined:
		return "quarantined"
	case .Not_Head:
		return "not_head"
	case .Owner_Lost:
		return "owner_lost"
	case .Expired:
		return "timeout"
	case .Bad_Mutation:
		return "bad_mutation"
	}
	return "storage_failure"
}

// Identity of one event. Strings are borrowed for the duration of a call.
Ident :: struct {
	instance: string,
	source:   string,
	event:    string,
}

// One receive request. file is a leaf name below the private inbox. It is
// never derived from an identifier.
Receive_Request :: struct {
	using ident: Ident,
	position:    i64,
	file:        string,
}

// A deliver or ack request carries the full identity, position and token.
Authority_Request :: struct {
	using ident: Ident,
	position:    i64,
	token:       string,
}

// Owned result. Every string and the payload are copied with `allocator`.
// snapshot_destroy releases all of them. A snapshot that was never filled is
// safe to destroy.
Snapshot :: struct {
	allocator:  runtime.Allocator,
	found:      bool,
	duplicate:  bool,
	instance:   string,
	source:     string,
	event:      string,
	position:   i64,
	committed:  i64,
	phase:      Phase,
	published:  bool,
	token:      string,
	receipt:    i64,
	has_receipt: bool,
	payload:    []u8,
	// Version 2 fields. All are zero for a version 1 store. sink is a static
	// literal and is never freed. fault is the first recorded failure.
	bound:          bool,
	sink:           string,
	revision:       i64,
	generation:     i64,
	armed:          bool,
	outcome:        Attempt_Outcome,
	fault:          Error,
	quarantined:    bool,
	waiting:        bool,
	reconciled:     bool,
	action:         Reconcile_Action,
	evidence:       Evidence,
	input_revision: i64,
	result_revision: i64,
}

// Outcome of the newest attempt of an event. None means no attempt exists.
Attempt_Outcome :: enum u8 {
	None,
	Open,
	Published,
	Uncertain,
}

Format :: policy.Format
Binding :: policy.Binding
Evidence :: policy.Evidence

BINDINGS_MAX :: policy.BINDINGS_MAX

// Parses one SOURCE=SINK,POLICY init entry. The text is borrowed and the
// result's source aliases it.
parse_binding :: proc "contextless" (text: string) -> (b: Binding, ok: bool) {
	return policy.parse_binding(text)
}

// Exact lowercase operator action names. Every other text is refused.
parse_action :: proc "contextless" (text: string) -> (a: Reconcile_Action, ok: bool) {
	switch text {
	case "retry":
		return .Retry, true
	case "quarantine":
		return .Quarantine, true
	}
	return .Retry, false
}

// A v2 deliver or ack carries the revision and sink the caller observed.
Bound_Request :: struct {
	using auth: Authority_Request,
	sink:       string,
	revision:   i64,
}

// Operator reconciliation of one uncertain event. revision is the event
// revision the caller observed. Only stores in the bound format can carry it.
Reconcile_Action :: policy.Reconcile_Action

Reconcile_Request :: struct {
	using auth: Authority_Request,
	sink:       string,
	revision:   i64,
	action:     Reconcile_Action,
}
