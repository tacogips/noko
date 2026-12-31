// The private credential store for service connectors. This file holds the
// types and the pure decision of what a caller may do with a record.
// odin/connectors/auth/refresh.qnt models the lock protocol around it.
package connector_auth

import secret "../secret"

// Empty in every shipped build. A value selects one seeded defect.
MUTANT :: #config(CONNECTOR_MUTANT, "")

Status :: enum u8 {
	Ok,
	Unsupported,
	Invalid,
	Absent,
	Revoked,
	Login_Required,
	Busy,
	Cancelled,
	Refresh_Failed,
	Remote_Revoke_Failed,
	Conflict,
	Unsafe,
	Corrupt,
	Too_New,
	Too_Large,
	IO,
	Ambiguous, // the rename happened but its durability is unknown
	Memory,
}

// Fixed text. Never carries names, paths or secrets.
status_text :: proc(s: Status) -> string {
	switch s {
	case .Ok:                   return "ok"
	case .Unsupported:          return "unsupported"
	case .Invalid:              return "invalid"
	case .Absent:               return "absent"
	case .Revoked:              return "revoked"
	case .Login_Required:       return "login required"
	case .Busy:                 return "busy"
	case .Cancelled:            return "cancelled"
	case .Refresh_Failed:       return "refresh failed"
	case .Remote_Revoke_Failed: return "remote revoke failed"
	case .Conflict:             return "conflict"
	case .Unsafe:               return "unsafe file or directory"
	case .Corrupt:              return "corrupt record"
	case .Too_New:              return "record from a newer version"
	case .Too_Large:            return "too large"
	case .IO:                   return "input or output failure"
	case .Ambiguous:            return "write result unknown"
	case .Memory:               return "out of memory"
	}
	return "failure"
}

// Input and callback view; everything is borrowed.
Grant :: struct {
	subject, scopes, client_id:          string, // not secret
	access, refresh_key, client_private: secret.Secret,
	expires_at:                          i64, // Unix seconds, 0 never expires
	policy:                              string, // canonical bytes from the family codec
}

State :: enum u8 {
	Absent,
	Active,
	Rejected,
	Revoked,
}

// One sign-in of an account. put chooses a fresh one; a refresh, a rejection and
// a revoke keep it. Not a secret. The zero value belongs to a record of the
// first format, which did not keep one, and it matches nothing.
Login :: distinct [16]u8

// True only for two records of the same known sign-in.
same_login :: proc "contextless" (a, b: Login) -> bool {
	return a != {} && a == b
}

// What a caller saw of a record, without its scopes. No record is .Absent with
// generation 0 and no login.
Observed :: struct {
	state:      State,
	generation: u64,
	login:      Login,
}

// True when both observations can be of one sign-in: there was no record either
// time, or both show one known login. A record without a login matches nothing,
// not even itself. State and generation are the caller's to compare.
same_sign_in :: proc "contextless" (seen, now: Observed) -> bool {
	if seen.state == .Absent || now.state == .Absent {return seen == Observed{} && now == Observed{}}
	return same_login(seen.login, now.login)
}

// Private inspection data. The strings belong to the caller.
Summary :: struct {
	state:           State,
	generation:      u64,
	login:           Login,
	expires_at:      i64,
	subject, scopes: string,
	policy:          string,
}

// The family borrows the validated subject and canonical policy for one call.
// Generation is the exact observed generation, including for a forced refresh.
Policy_Binding :: struct {
	subject, policy: string,
	login:           Login,
	generation:      u64,
}

// True only for the exact active snapshot authorized for dispatch.
matches_policy_binding :: proc "contextless" (binding: Policy_Binding, summary: Summary) -> bool {
	return summary.state == .Active && same_login(binding.login, summary.login) &&
	       binding.generation != 0 && binding.generation == summary.generation &&
	       binding.subject != "" && binding.subject == summary.subject &&
	       binding.policy != "" && binding.policy == summary.policy
}

// The store takes ownership; a nil refresh_key keeps the old one.
Refreshed :: struct {
	access, refresh_key: secret.Secret,
	expires_at:          i64,
}

Refresh_Result :: enum u8 {
	Ok,
	Rejected,
	Failed,
	Cancelled,
}

Refresh_Proc :: proc(ctx: rawptr, g: ^Grant, out: ^Refreshed) -> Refresh_Result
Revoke_Proc :: proc(ctx: rawptr, g: ^Grant) -> bool

Acquire :: struct {
	service, account: string,
	now:              proc(ctx: rawptr) -> i64, // Unix seconds; read again after the lock
	refresh:          Refresh_Proc,
	cancelled:        proc(ctx: rawptr) -> bool, // may be nil
	ctx:              rawptr,
	rejected:         u64, // generation the service answered 401 to, or 0
	wait:             i64, // nanoseconds to wait for the lock; 0 selects 30 s
	// When set, only this sign-in is used or refreshed: .Conflict otherwise.
	bound:            Maybe(Login),
	indexed_subject:  string, // exact role required by the nonsecret index, or empty
	// May be nil. Asked about the scopes of the record that is about to be used
	// or refreshed, also after the lock: .Conflict when it says no.
	allows:           proc(ctx: rawptr, scopes: string) -> bool,
	allows_ctx:       rawptr,
	// Forces one refresh for the sign-in of the record that this acquisition
	// reads first: rejected becomes its generation, and its known login becomes
	// bound unless the caller set one. A record without a login is held open
	// until the locked read, which must find that same file: .Conflict
	// otherwise, before anything is used, sent or written.
	force:            bool,
	// Required for a policy-bound record. For a Google profile, also supply
	// indexed_subject. This binding supplies the login for the index check.
	policy_binding:   Maybe(Policy_Binding),
	// Optional nonblocking host admission under the credential lock.
	active: proc(ctx: rawptr) -> bool,
}

Lease :: struct {
	access:     secret.Secret,
	generation: u64,
	expires_at: i64,
	login:      Login,
}

lease_destroy :: proc(l: ^Lease) {
	secret.destroy(&l.access)
	l^ = {}
}

View :: struct {
	state:       State,
	generation:  u64,
	expires_at:  i64,
	refreshable: bool,
}

Next :: enum u8 {
	Use,
	Lock,
	Refresh,
	Absent,
	Login_Required,
	Revoked,
}

// A token is replaced this long before it expires.
EXPIRY_MARGIN :: 60

decide :: proc "contextless" (v: View, now: i64, rejected: u64, locked: bool) -> Next {
	switch v.state {
	case .Absent:   return .Absent
	case .Rejected: return .Login_Required
	case .Revoked:  return .Revoked
	case .Active:
	}
	fresh := v.expires_at == 0 || (now <= max(i64) - EXPIRY_MARGIN && v.expires_at > now + EXPIRY_MARGIN)
	if fresh && !(rejected != 0 && rejected == v.generation) {return .Use}
	if !v.refreshable {return .Login_Required}
	return locked ? .Refresh : .Lock
}

// [a-z0-9][a-z0-9_-]{0,63}. Upper case is refused because the default macOS
// file system does not distinguish case.
valid_name :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 || len(s) > 64 {return false}
	for i in 0 ..< len(s) {
		c := s[i]
		if (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') {continue}
		if i > 0 && (c == '_' || c == '-') {continue}
		return false
	}
	return true
}


// Optional nonblocking check under the account lock, borrowed synchronously.
Admission :: struct {
	ctx: rawptr,
	active: proc(rawptr) -> bool,
}
@(private)
admitted :: proc(a: Admission) -> bool {
	return a.active == nil || a.active(a.ctx)
}
