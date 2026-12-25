// Package webeditor holds the pure decisions of the local workflow editor:
// route matching, strict request decoding, guarded edits, copy records, job
// evidence and fixed replies. There is no transport, filesystem, clock,
// entropy, CLI or provider here. See docs/migration/noko-web-editor.md.
package webeditor

ID_MAX :: 64
REVISION_LEN :: 64
TOKEN_LEN :: 32
SOURCE_MAX :: 1 << 20
REPLY_MAX :: 2 * 1024 * 1024

Status :: enum u8 {
	Ok,
	Accepted,
	Invalid,
	Unsupported,
	Denied,
	Missing,
	Conflict,
	Too_Large,
	Unavailable,
	Uncertain,
	Corrupt,
	No_Agent,
}

status_http :: proc(s: Status) -> (status: int, code: string) {
	switch s {
	case .Ok: return 200, "ok"
	case .Accepted: return 202, "accepted"
	case .Invalid: return 400, "invalid_request"
	case .Unsupported: return 400, "unsupported_workflow"
	case .Denied: return 403, "write_denied"
	case .Missing: return 404, "not_found"
	case .Conflict: return 409, "conflict"
	case .Too_Large: return 413, "body_too_large"
	case .Unavailable: return 503, "unavailable"
	case .Uncertain: return 503, "publication_uncertain"
	case .Corrupt: return 500, "corrupt_storage"
	case .No_Agent: return 503, "agent_unavailable"
	}
	return 500, "internal"
}

// Proven in proofs/Bound.lean. Guards every bounded append and increment.
fits :: proc(used, incoming, cap: u64) -> bool {
	return used <= cap && incoming <= cap - used
}

// An owned short string.
Small :: struct {
	buf: [ID_MAX]u8,
	n:   int,
}

small :: proc(s: string) -> (out: Small) {
	out.n = copy(out.buf[:], s)
	return out
}

text :: proc(s: ^Small) -> string {
	return string(s.buf[:s.n])
}

// One safe public component.
public_id :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > ID_MAX {return false}
	for i in 0 ..< len(s) {
		switch s[i] {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_', '-':
		case: return false
		}
	}
	return true
}

// What the host startup grant established. Requests never change it.
Grant :: struct {
	profile:  string,
	writable: bool,
}

// Order: exact profile, then owner, then write right. profile is the single
// admitted profile header, empty when absent.
admit_request :: proc(grant: Grant, profile: string, owner_available, writes: bool) -> Status {
	if profile != grant.profile {return .Conflict}
	if !owner_available {return .Unavailable}
	if writes && !grant.writable {return .Denied}
	return .Ok
}
