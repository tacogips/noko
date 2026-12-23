// Package webauth holds the pure decisions of passkey ceremonies, sessions and
// WebAuthn verification (docs/migration/noko-legacy-web-auth-accounts.md). Every
// decision receives the time and random bytes from its caller. It performs no
// filesystem, database, network, clock or entropy effect.
package webauth

import au "../authusers"
import "core:mem"

NS_PER_SECOND :: i64(1_000_000_000)
CEREMONY_TTL_SECONDS :: 300
SESSION_TTL_SECONDS :: 28800
MAX_PENDING_CEREMONIES :: 256
MAX_SESSIONS :: 1024
MAX_STARTS_PER_MINUTE :: 60
START_WINDOW_SECONDS :: 60
TOKEN_BYTES :: 43 // unpadded base64url text of a 32 byte secret
CHALLENGE_BYTES :: 32
BROWSER_SESSION_COOKIE :: "noko_session"
MAX_AUTHENTICATOR_BYTES :: 64 * 1024
MAX_CLIENT_DATA_BYTES :: 16 * 1024
MAX_SIGNATURE_BYTES :: 2048
MAX_CBOR_DEPTH :: 16
MAX_CBOR_ENTRIES :: 256

Policy :: struct {
	ceremony_ttl_ns:       i64,
	session_ttl_ns:        i64,
	start_window_ns:       i64,
	max_pending:           int,
	max_sessions:          int,
	max_starts_per_minute: int,
}

DEFAULT_POLICY :: Policy {
	ceremony_ttl_ns       = CEREMONY_TTL_SECONDS * NS_PER_SECOND,
	session_ttl_ns        = SESSION_TTL_SECONDS * NS_PER_SECOND,
	start_window_ns       = START_WINDOW_SECONDS * NS_PER_SECOND,
	max_pending           = MAX_PENDING_CEREMONIES,
	max_sessions          = MAX_SESSIONS,
	max_starts_per_minute = MAX_STARTS_PER_MINUTE,
}

Error :: enum u8 {
	None,
	Invalid_Request,
	Unauthorized,
	Not_Found,
	Expired,
	Capacity,
	Unavailable,
	Invalid_Origin,
}

auth_error_status :: proc "contextless" (err: Error) -> int {
	switch err {
	case .None:
		return 200
	case .Capacity:
		return 429
	case .Expired:
		return 410
	case .Unauthorized, .Not_Found:
		return 401
	case .Invalid_Request:
		return 400
	case .Unavailable, .Invalid_Origin:
		return 503
	}
	return 503
}

auth_error_code :: proc "contextless" (err: Error) -> string {
	switch err {
	case .None:
		return ""
	case .Capacity:
		return "capacity"
	case .Expired:
		return "expired"
	case .Unauthorized, .Not_Found:
		return "unauthorized"
	case .Invalid_Request:
		return "invalid_request"
	case .Unavailable, .Invalid_Origin:
		return "service_unavailable"
	}
	return "service_unavailable"
}

Ceremony_Kind :: enum u8 {
	Registration,
	Login,
}

Ceremony_Id :: [TOKEN_BYTES]u8

Ceremony :: struct {
	id:         Ceremony_Id,
	kind:       Ceremony_Kind,
	challenge:  [CHALLENGE_BYTES]u8,
	user:       au.Id, // registration only
	invitation: au.Digest, // registration only
	expires_at: i64,
}

// Pending ceremonies and recent start times of one host.
Runtime :: struct {
	policy:  Policy,
	pending: [dynamic]Ceremony,
	starts:  [dynamic]i64,
}

runtime_init :: proc(runtime: ^Runtime, policy := DEFAULT_POLICY, allocator := context.allocator) {
	runtime.policy = policy
	runtime.pending = make([dynamic]Ceremony, allocator)
	runtime.starts = make([dynamic]i64, allocator)
}

runtime_destroy :: proc(runtime: ^Runtime) {
	if len(runtime.pending) > 0 {
		mem.zero_explicit(raw_data(runtime.pending), len(runtime.pending) * size_of(Ceremony))
	}
	delete(runtime.pending)
	delete(runtime.starts)
	runtime^ = {}
}

// Admit one ceremony start and record it.
admit_start :: proc(runtime: ^Runtime, now: i64) -> Error {
	for i := len(runtime.pending) - 1; i >= 0; i -= 1 {
		if now >= runtime.pending[i].expires_at {unordered_remove(&runtime.pending, i)}
	}
	if len(runtime.pending) >= runtime.policy.max_pending {return .Capacity}
	for i := len(runtime.starts) - 1; i >= 0; i -= 1 {
		if now - runtime.starts[i] >= runtime.policy.start_window_ns {unordered_remove(&runtime.starts, i)}
	}
	if len(runtime.starts) >= runtime.policy.max_starts_per_minute {return .Capacity}
	if _, err := append(&runtime.starts, now); err != nil {return .Unavailable}
	return .None
}

@(private)
begin :: proc(runtime: ^Runtime, ceremony: Ceremony, now: i64) -> Error {
	if now > max(i64) - runtime.policy.ceremony_ttl_ns {return .Unavailable}
	for item in runtime.pending {
		if item.id == ceremony.id {return .Unavailable}
	}
	stored := ceremony
	stored.expires_at = now + runtime.policy.ceremony_ttl_ns
	if _, err := append(&runtime.pending, stored); err != nil {return .Unavailable}
	return .None
}

begin_registration :: proc(
	runtime: ^Runtime,
	id: Ceremony_Id,
	challenge: [CHALLENGE_BYTES]u8,
	user: au.Id,
	invitation: au.Digest,
	now: i64,
) -> Error {
	return begin(runtime, {id = id, kind = .Registration, challenge = challenge, user = user, invitation = invitation}, now)
}

begin_login :: proc(runtime: ^Runtime, id: Ceremony_Id, challenge: [CHALLENGE_BYTES]u8, now: i64) -> Error {
	return begin(runtime, {id = id, kind = .Login, challenge = challenge}, now)
}

// One use. A present ID is removed before expiry and kind are judged.
take_ceremony :: proc(runtime: ^Runtime, ceremony_id: string, expected_kind: Ceremony_Kind, now: i64) -> (Ceremony, Error) {
	if !au.valid_digest(ceremony_id) {return {}, .Expired}
	for item, i in runtime.pending {
		id := item.id
		if string(id[:]) != ceremony_id {continue}
		found := item
		unordered_remove(&runtime.pending, i)
		if now >= found.expires_at {return {}, .Expired}
		if found.kind != expected_kind {return {}, .Invalid_Request}
		return found, .None
	}
	return {}, .Expired
}

// Refuse at capacity. Active sessions are never evicted.
session_admit_decision :: proc "contextless" (active_sessions, max_sessions: int) -> Error {
	if active_sessions >= max_sessions {return .Capacity}
	return .None
}

subject_admit_decision :: proc "contextless" (user_exists, user_enabled, cred_exists, cred_revoked: bool) -> Error {
	if user_exists && user_enabled && cred_exists && !cred_revoked {return .None}
	return .Unauthorized
}

sign_count_admit :: proc "contextless" (stored, incoming: u32, stored_be, incoming_be: bool) -> bool {
	if stored_be != incoming_be {return false}
	if stored == 0 && incoming == 0 {return true}
	return incoming > stored
}
