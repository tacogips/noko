package weblocal

// Sessions of an approved device (docs/migration/noko-device-approve.md). The
// session table is the passkey one, with a subject that names the device.

import wa ".."
import au "../../authusers"
import authlocal "../../authusers/local"
import "core:mem"
import "core:strings"

// Prefix of a device session's cred_id. A credential ID is base64url and never
// holds ':'.
DEVICE_SUBJECT :: "device:"

// How status asks whether the device of a session is still signed in. The zero
// value means no device store is mounted: such a session reads as signed out and
// its row is kept.
Device_Check :: struct {
	signed_in: proc(data: rawptr, device_id: string) -> (active, ok: bool),
	data:      rawptr, // lifetime: the caller of status keeps it for the call
}

@(private)
device_subject :: proc(cred_id: string) -> (device_id: string, ok: bool) {
	if !strings.has_prefix(cred_id, DEVICE_SUBJECT) {return "", false}
	return cred_id[len(DEVICE_SUBJECT):], true
}

// Record the session of a released token for the policy's session life from
// `now` in nanoseconds, replacing any earlier session of the device. token,
// device_id and user_name are borrowed for the call.
issue_device_session :: proc(service: ^Service, token, device_id, user_name: string, now: i64, allocator := context.allocator) -> wa.Error {
	if !au.valid_digest(token) || !au.valid_digest(device_id) {return .Invalid_Request}
	if now > max(i64) - service.runtime.policy.session_ttl_ns {return .Unavailable}
	user, find_err := authlocal.find_enabled_user(&service.users, user_name, allocator)
	#partial switch find_err {
	case .None:
	case .Missing, .Disabled: return .Unauthorized
	case: return .Unavailable
	}
	buffer: [len(DEVICE_SUBJECT) + wa.TOKEN_BYTES]u8
	n := copy(buffer[:], DEVICE_SUBJECT)
	copy(buffer[n:], device_id)
	hash := token_hash(token)
	defer mem.zero_explicit(raw_data(hash[:]), len(hash))
	if !sql_run(service.db, "BEGIN IMMEDIATE") {return .Unavailable}
	stored := replace_device_session(service, hash[:], user, string(buffer[:]), now)
	if stored == .None && sql_run(service.db, "COMMIT") {return .None}
	_ = sql_run(service.db, "ROLLBACK")
	return stored if stored != .None else .Unavailable
}

@(private)
replace_device_session :: proc(service: ^Service, hash: []u8, user: au.Id, subject: string, now: i64) -> wa.Error {
	if !sql_run(service.db, "DELETE FROM web_auth_sessions WHERE cred_id=?1", {subject}) {return .Unavailable}
	admit_session(service, now) or_return
	owner := user
	if !sql_run(
		service.db,
		"INSERT INTO web_auth_sessions (token_hash, user_id, cred_id, expires_at) VALUES (?1,?2,?3,?4)",
		{hash, owner[:], subject, now + service.runtime.policy.session_ttl_ns},
	) {return .Unavailable}
	return .None
}
