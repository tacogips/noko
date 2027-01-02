// Package webdevice holds the pure decisions of the legacy device authorization
// flow (docs/migration/noko-legacy-web-auth-device.md). It has no clock,
// entropy, transport or storage. The durable adapter in ./local and the bounded
// Table below apply the same decide_* procedures. The invariants are proved in
// proofs/DeviceAuth.lean and modelled in model.qnt.
package webdevice

import "core:crypto"
import "core:crypto/sha2"
import "core:unicode/utf8"

TOKEN_BYTES :: 32
TOKEN_LEN :: 43 // unpadded base64url of TOKEN_BYTES
CODE_LEN :: 8
DIGEST_BYTES :: 32
USER_MAX :: 100 // the longest passkey user name
TABLE_SLOTS :: 256 // largest pending capacity a policy may select
RATE_SLOTS :: 256 // largest start rate a policy may select
VERIFICATION_PATH :: "/#/auth/device/"

Digest :: [DIGEST_BYTES]u8

Policy :: struct {
	ttl_seconds:           i64,
	max_pending:           int,
	max_starts_per_minute: int,
	rate_window_seconds:   i64,
}

DEFAULT_POLICY :: Policy{
	ttl_seconds           = 300,
	max_pending           = 256,
	max_starts_per_minute = 60,
	rate_window_seconds   = 60,
}

// The numeric values are stored by the durable adapter.
Status :: enum u8 {
	Pending,
	Authorized,
	Consumed,
	Cancelled,
}

Error :: enum u8 {
	None,
	Capacity,
	Expired,
	Unauthorized,
	Invalid_Request,
	Store_Unavailable,
}

Poll_State :: enum u8 {
	Pending,
	Authorized,
}

// The facts every decision about one device reads.
Record :: struct {
	status:     Status,
	digest:     Digest,
	expires_at: i64,
	revoked:    bool,
}

policy_valid :: proc(p: Policy) -> bool {
	return p.ttl_seconds > 0 && p.rate_window_seconds > 0 &&
		p.max_pending > 0 && p.max_pending <= TABLE_SLOTS &&
		p.max_starts_per_minute > 0 && p.max_starts_per_minute <= RATE_SLOTS
}

// The clock never runs backwards.
clock_ok :: proc(last_now, now: i64) -> bool {
	return now >= 0 && now >= last_now
}

live :: proc(expires_at, now: i64) -> bool {
	return now < expires_at
}

open_status :: proc(status: Status) -> bool {
	return status == .Pending || status == .Authorized
}

// Whether a device counts against the pending capacity.
occupies :: proc(r: Record, now: i64) -> bool {
	return open_status(r.status) && live(r.expires_at, now)
}

in_window :: proc(p: Policy, started, now: i64) -> bool {
	return now - started < p.rate_window_seconds
}

// Admission of one start given the pruned counts. An expiry that cannot be
// represented fails closed.
decide_start :: proc(p: Policy, active, recent: int, now: i64) -> Error {
	if now > max(i64) - p.ttl_seconds {return .Store_Unavailable}
	if active >= p.max_pending || recent >= p.max_starts_per_minute {return .Capacity}
	return .None
}

valid_token :: proc(token: string) -> bool {
	if len(token) != TOKEN_LEN {return false}
	for i in 0 ..< len(token) {
		switch token[i] {
		case 'A' ..= 'Z', 'a' ..= 'z', '0' ..= '9', '-', '_':
		case: return false
		}
	}
	return true
}

valid_user :: proc(user: string) -> bool {
	if len(user) == 0 || len(user) > USER_MAX || !utf8.valid_string(user) {return false}
	for i in 0 ..< len(user) {
		if user[i] < 0x20 || user[i] == 0x7f {return false}
	}
	return true
}

hash_secret :: proc(secret: string) -> (digest: Digest) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)secret)
	sha2.final(&ctx, digest[:])
	return
}

secret_matches :: proc(stored: Digest, secret: string) -> bool {
	if !valid_token(secret) {return false}
	stored := stored
	presented := hash_secret(secret)
	return crypto.compare_constant_time(stored[:], presented[:]) == 1
}

// Browser information is shown only while the device is pending.
decide_info :: proc(r: Record, now: i64) -> Error {
	return .None if r.status == .Pending && live(r.expires_at, now) else .Expired
}

decide_approve :: proc(r: Record, user: string, now: i64) -> Error {
	if r.status != .Pending || !live(r.expires_at, now) {return .Expired}
	return .None if valid_user(user) else .Invalid_Request
}

decide_revoke :: proc(r: Record, now: i64) -> Error {
	return .None if r.status == .Authorized && live(r.expires_at, now) else .Expired
}

// An authorized device is consumed by its first successful poll. Every refusal
// leaves the status as it was. A revoked authorization is consumed too.
decide_poll :: proc(r: Record, secret: string, now: i64) -> (next: Status, state: Poll_State, err: Error) {
	if !secret_matches(r.digest, secret) || !live(r.expires_at, now) || !open_status(r.status) {
		return r.status, .Pending, .Expired
	}
	if r.status == .Pending {return .Pending, .Pending, .None}
	if r.revoked {return .Consumed, .Pending, .Unauthorized}
	return .Consumed, .Authorized, .None
}

decide_cancel :: proc(r: Record, secret: string, now: i64) -> (next: Status, err: Error) {
	if !secret_matches(r.digest, secret) || !live(r.expires_at, now) || !open_status(r.status) {
		return r.status, .Expired
	}
	return .Cancelled, .None
}

// What an admitted exchange does with the answer of its session store. Only a
// refused subject uses the device up without a sign-in.
decide_exchange :: proc(issued: Error) -> (next: Status, revoked: bool, err: Error) {
	#partial switch issued {
	case .None: return .Consumed, false, .None
	case .Unauthorized: return .Consumed, true, .Unauthorized
	case .Capacity: return .Authorized, false, .Capacity
	}
	return .Authorized, false, .Store_Unavailable
}

// An administrator refuses a waiting device, revokes an approval or ends the
// sign-in of a used device. A repeat succeeds.
decide_withdraw :: proc(r: Record, now: i64) -> (next: Status, revoked: bool, err: Error) {
	if r.status == .Consumed {return .Consumed, true, .None}
	if !open_status(r.status) || !live(r.expires_at, now) {return r.status, r.revoked, .Expired}
	if r.status == .Pending {return .Cancelled, r.revoked, .None}
	return .Authorized, true, .None
}

// origin + VERIFICATION_PATH + device_id in out, or empty when it does not fit.
verification_url :: proc(out: []u8, origin, device_id: string) -> string {
	if len(origin) + len(VERIFICATION_PATH) + len(device_id) > len(out) {return ""}
	n := copy(out, origin)
	n += copy(out[n:], VERIFICATION_PATH)
	n += copy(out[n:], device_id)
	return string(out[:n])
}
