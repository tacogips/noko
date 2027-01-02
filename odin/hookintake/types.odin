package hookintake

// Verified local hook intake. This package decodes a bounded registration,
// frames and parses one raw HTTP request, verifies the signature over the
// exact bytes with the standard library and decodes the strict JSON record.
// It performs no socket, file, clock or database access. The host owns the
// socket and the clock. The event store owns persistence.
//
// Ownership. Every Head string borrows the buffer given to frame_read. A
// Record owns only its canonical bytes, released by record_destroy. The
// Admit_Request borrows from its Record. Key material lives in fixed arrays
// inside Registration and is wiped by registration_wipe.

import "base:runtime"
import ev "../eventstore/policy"
import policy "./policy"

MAX_REGISTRATION_BYTES :: 4096
KEY_MIN :: 16
KEY_MAX :: 64
TAG_LEN :: 32
MAX_SIGNATURES :: 8
MAX_HOOK_ID :: 64
KEY_FIELD_MAX :: 128
DIGEST_LEN :: 32
HEX_LEN :: 64
MAX_AUTHORITY :: 21

Profile :: policy.Profile

Error :: enum u8 {
	None,
	Bad_Registration,
	Registration_Mismatch,
	Bad_Config,
	Bad_Request,
	Too_Large,
	Missing_Id,
	Forbidden_Id,
	Bad_Id,
	Bad_Timestamp,
	Bad_Signature_Header,
	Unauthorized,
	Stale,
	Time_Unavailable,
	Bad_Json,
	Forbidden,
	Cancelled,
	Out_Of_Memory,
}

// Stable bounded slug. It never contains request bytes.
error_slug :: proc "contextless" (e: Error) -> string {
	switch e {
	case .None:
		return "ok"
	case .Bad_Registration:
		return "bad_registration"
	case .Registration_Mismatch:
		return "registration_mismatch"
	case .Bad_Config:
		return "bad_config"
	case .Bad_Request:
		return "bad_request"
	case .Too_Large:
		return "too_large"
	case .Missing_Id:
		return "missing_id"
	case .Forbidden_Id:
		return "forbidden_id"
	case .Bad_Id:
		return "bad_id"
	case .Bad_Timestamp:
		return "bad_timestamp"
	case .Bad_Signature_Header:
		return "bad_signature_header"
	case .Unauthorized:
		return "unauthorized"
	case .Stale:
		return "stale"
	case .Time_Unavailable:
		return "time_unavailable"
	case .Bad_Json:
		return "bad_json"
	case .Forbidden:
		return "forbidden"
	case .Cancelled:
		return "cancelled"
	case .Out_Of_Memory:
		return "out_of_memory"
	}
	return "bad_request"
}

// HTTP status for a refused request. Cancellation closes without a reply, so
// the host ignores the status for that case.
error_status :: proc "contextless" (e: Error) -> policy.Status {
	switch e {
	case .None:
		return .Accepted
	case .Bad_Registration, .Registration_Mismatch, .Bad_Config, .Bad_Request, .Missing_Id, .Forbidden_Id, .Bad_Id, .Bad_Timestamp, .Bad_Signature_Header, .Bad_Json:
		return .Bad_Request
	case .Too_Large:
		return .Too_Large
	case .Unauthorized, .Stale:
		return .Unauthorized
	case .Forbidden:
		return .Forbidden
	case .Time_Unavailable, .Cancelled, .Out_Of_Memory:
		return .Unavailable
	}
	return .Bad_Request
}

// Bounded R5 identifier stored inline.
Name :: struct {
	buf: [ev.ID_MAX]u8,
	len: u8,
}

name_view :: proc(n: ^Name) -> string {
	return string(n.buf[:n.len])
}

@(private)
name_set :: proc(n: ^Name, s: []u8) -> bool {
	if !ev.valid_id(string(s)) {
		return false
	}
	n^ = {}
	copy(n.buf[:], s)
	n.len = u8(len(s))
	return true
}

@(private)
name_is :: proc(n: ^Name, s: string) -> bool {
	return name_view(n) == s
}

// Scoped delivery identity. The Svix delivery ID, or the lowercase hex digest
// of the signed timestamp-body encoding.
Replay_Key :: struct {
	buf: [HEX_LEN]u8,
	len: u8,
}

replay_key_view :: proc(k: ^Replay_Key) -> string {
	return string(k.buf[:k.len])
}

// The tuple the host requested. Registration must agree with it exactly.
Binding :: struct {
	instance: string,
	source:   string,
	scope:    string,
}

// A decoded synthetic registration. The key never leaves this struct.
Registration :: struct {
	instance:    Name,
	source:      Name,
	scope:       Name,
	kind:        Name,
	profile:     Profile,
	key:         [KEY_MAX]u8,
	key_len:     int,
	fingerprint: [DIGEST_LEN]u8,
}

// Parsed request head. Strings borrow the framed buffer.
Head :: struct {
	content_length: int,
	stamp:          i64,
	stamp_text:     string,
	id:             string,
	id_present:     bool,
	id_valid:       bool,
	tags:           [MAX_SIGNATURES][TAG_LEN]u8,
	tag_count:      int,
}

// Trusted Unix time sampled by the host at the call.
Clock :: struct {
	now: i64,
	ok:  bool,
}

// Authenticated and decoded record. Owns only `canonical`.
Record :: struct {
	allocator:      runtime.Allocator,
	instance:       Name,
	source:         Name,
	scope:          Name,
	kind:           Name,
	profile:        Profile,
	fingerprint:    [DIGEST_LEN]u8,
	replay_key:     Replay_Key,
	relay_id:       [HEX_LEN]u8,
	digest:         [DIGEST_LEN]u8,
	stamp:          i64,
	time:           i64,
	kind_supported: bool,
	drop:           bool,
	canonical:      []u8,
	payload:        []u8,
}

// Store handoff. Every string and slice borrows the Record. The store copies
// retained bytes before the Record is destroyed. `payload` is empty for a
// kind that will become a dead letter, because the raw body is never kept.
Admit_Request :: struct {
	instance:       string,
	source:         string,
	scope:          string,
	kind:           string,
	profile:        Profile,
	fingerprint:    [DIGEST_LEN]u8,
	replay_key:     string,
	relay_id:       string,
	time:           i64,
	digest:         [DIGEST_LEN]u8,
	kind_supported: bool,
	payload:        []u8,
}

// A stored identity row as the store reports it under its writer lock.
Stored_Row :: struct {
	found: bool,
	dead:  bool,
	kind:  string,
	time:  i64,
	digest: [DIGEST_LEN]u8,
}

// Counts and positions the store reloads under its writer lock.
Stored_State :: struct {
	keys:          i64,
	key_quota:     i64,
	outcomes:      i64,
	outcome_quota: i64,
	cursor:        i64,
	next_position: i64,
	unsettled:     bool,
	intake_seq:    i64,
}
