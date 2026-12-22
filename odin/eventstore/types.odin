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
}
