package eventstore

// Public types of the RC4 local claim store. The operations live in
// claim_darwin.odin. Pure decisions live in odin/eventstore/policy.
//
// The admitting local host supplies the scope, the bindings, the grants and a
// trusted time sample. All times use one host unit. Request strings are
// borrowed for the duration of a call.

import "base:runtime"
import policy "./policy"

Claim_Route :: policy.Claim_Route

Claim_Error :: enum u8 {
	None,
	Invalid_Input,
	Missing_Store,
	Unsafe_Store,
	Wrong_Instance,
	Wrong_Authority,
	Unknown_Routine,
	Unknown_Binding,
	Unknown_Candidate,
	Routine_Exists,
	Request_Conflict,
	Not_Authorized,
	Remote_Only,
	Privilege_Expansion,
	Reused_Identity,
	Exhausted,
	Busy,
	Cancelled,
	Uncertain,
	Corrupt,
	Full,
	Out_Of_Memory,
	Storage,
}

claim_error_slug :: proc "contextless" (e: Claim_Error) -> string {
	switch e {
	case .None:
		return "ok"
	case .Invalid_Input:
		return "invalid_input"
	case .Missing_Store:
		return "missing_store"
	case .Unsafe_Store:
		return "unsafe_store"
	case .Wrong_Instance:
		return "wrong_instance"
	case .Wrong_Authority:
		return "wrong_authority"
	case .Unknown_Routine:
		return "unknown_routine"
	case .Unknown_Binding:
		return "unknown_binding"
	case .Unknown_Candidate:
		return "unknown_candidate"
	case .Routine_Exists:
		return "routine_exists"
	case .Request_Conflict:
		return "request_conflict"
	case .Not_Authorized:
		return "not_authorized"
	case .Remote_Only:
		return "remote_only"
	case .Privilege_Expansion:
		return "privilege_expansion"
	case .Reused_Identity:
		return "reused_identity"
	case .Exhausted:
		return "exhausted"
	case .Busy:
		return "busy"
	case .Cancelled:
		return "cancelled"
	case .Uncertain:
		return "uncertain"
	case .Corrupt:
		return "corrupt"
	case .Full:
		return "full"
	case .Out_Of_Memory:
		return "out_of_memory"
	case .Storage:
		return "storage_failure"
	}
	return "storage_failure"
}

// The generated authority and the instance of one claim store.
Claim_Scope :: struct {
	instance:  string,
	authority: [16]u8,
}

Claim_Binding :: struct {
	owner:      string,
	execution:  string,
	revision:   string,
	generation: i64,
	deadline:   i64,
	route:      Claim_Route,
}

Claim_Initialize_Request :: struct {
	request:   string,
	routine:   string,
	owner:     string,
	execution: string,
	revision:  string,
	deadline:  i64,
	route:     Claim_Route,
	now:       i64,
}

Claim_Enqueue_Request :: struct {
	request:    string,
	routine:    string,
	occurrence: string,
	expected:   Claim_Binding,
	now:        i64,
}

// authorized is the explicit host authorization of this one transfer.
Claim_Transfer_Request :: struct {
	request:    string,
	routine:    string,
	expected:   Claim_Binding,
	owner:      string,
	execution:  string,
	revision:   string,
	deadline:   i64,
	route:      Claim_Route,
	authorized: bool,
	now:        i64,
}

// local_grant comes from the admitting host. It cannot override a stored
// remote-only route.
Claim_Dispatch_Request :: struct {
	request:     string,
	routine:     string,
	occurrence:  string,
	candidate:   i64,
	expected:    Claim_Binding,
	local_grant: bool,
	now:         i64,
}

Claim_Outcome :: enum u8 {
	None,
	Initialized,
	Queued,
	Transferred,
	Claimed,
	Superseded,
	Skipped,
}

Claim_Reason :: enum u8 {
	None,
	Displaced,
	Expired,
	Already_Won,
}

// Caller-owned historical receipt. Strings point into backing. A replayed
// receipt grants no new effect or authority. A receipt that was never filled is
// safe to destroy.
Claim_Receipt :: struct {
	allocator:  runtime.Allocator,
	backing:    []u8,
	replayed:   bool,
	outcome:    Claim_Outcome,
	reason:     Claim_Reason,
	candidate:  i64,
	binding:    Claim_Binding,
	has_winner: bool,
	winner:     Claim_Binding,
}

// Caller-owned read-only view of one routine and occurrence.
Claim_View :: struct {
	allocator:        runtime.Allocator,
	backing:          []u8,
	current:          Claim_Binding,
	queued:           i64,
	has_winner:       bool,
	winner:           Claim_Binding,
	winner_candidate: i64,
	has_record:       bool,
	record_outcome:   Claim_Outcome,
	record_reason:    Claim_Reason,
	record_candidate: i64,
}

claim_receipt_destroy :: proc(r: ^Claim_Receipt) {
	if r.backing != nil {
		delete(r.backing, r.allocator)
	}
	r^ = {}
}

claim_view_destroy :: proc(v: ^Claim_View) {
	if v.backing != nil {
		delete(v.backing, v.allocator)
	}
	v^ = {}
}
