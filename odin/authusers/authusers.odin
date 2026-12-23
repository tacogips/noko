// Package authusers holds the pure decisions of local web user records
// (docs/migration/noko-local-user-management.md). It performs no filesystem,
// clock, entropy, environment or process effect. Callers own every string that
// a State borrows.
package authusers

import "core:slice"

MAX_USERS :: 1024
MAX_INVITATIONS :: 256
INVITE_TTL_SECONDS :: 900
INVITE_TTL_NS :: i64(INVITE_TTL_SECONDS) * 1_000_000_000

MAX_CREDENTIALS :: 32 // per user
MAX_CREDENTIAL_ID_BYTES :: 1023
MAX_CREDENTIAL_ID_TEXT :: 1364 // unpadded base64url of the byte limit
MAX_PUBLIC_KEY_BYTES :: 65
ED25519_KEY_BYTES :: 32
SEC1_UNCOMPRESSED :: 0x04

// COSE algorithm identifiers.
Key_Algorithm :: enum i32 {
	None    = 0,
	Es256   = -7,
	Ed25519 = -8,
}

Id :: distinct [16]u8
// Unpadded base64url text of a 32 byte value.
Digest :: distinct [43]u8

User :: struct {
	id:      Id,
	name:    string,
	enabled: bool,
}

Invitation :: struct {
	digest:  Digest,
	user:    Id,
	expires: i64, // Unix nanoseconds
}

// One enrolled passkey. The public key is the only key material.
Credential :: struct {
	id:              string,
	user:            Id,
	revoked:         bool,
	alg:             Key_Algorithm,
	public_key:      [MAX_PUBLIC_KEY_BYTES]u8,
	public_key_len:  u8,
	sign_count:      u32,
	backup_eligible: bool,
}

State :: struct {
	users:       [dynamic]User,
	invitations: [dynamic]Invitation,
	credentials: [dynamic]Credential,
}

Outcome :: enum u8 {
	Ok,
	Invalid_Request,
	Disabled,
	Missing,
	Capacity,
	Collision,
	Exhausted,
}

Change :: struct {
	outcome: Outcome,
	changed: bool,
}

// Release the arrays of a State. Borrowed strings are not touched.
destroy :: proc(state: ^State) {
	delete(state.users)
	delete(state.invitations)
	delete(state.credentials)
	state^ = {}
}

live :: proc "contextless" (expires, now: i64) -> bool {
	return now < expires
}

expiry_of :: proc "contextless" (now: i64) -> (i64, bool) {
	if now > max(i64) - INVITE_TTL_NS {return 0, false}
	return now + INVITE_TTL_NS, true
}

find_name :: proc(state: ^State, name: string) -> int {
	for user, i in state.users {
		if user.name == name {return i}
	}
	return -1
}

find_id :: proc(state: ^State, id: Id) -> int {
	for user, i in state.users {
		if user.id == id {return i}
	}
	return -1
}

// Insert one invitation. Every refusal leaves the state as it was, including
// the expired invitations that a success would prune. `new_id` is used only
// when the name has no record. The state borrows `raw_name`.
invite :: proc(state: ^State, raw_name: string, new_id: Id, digest: Digest, now: i64) -> Change {
	name := trim_name(raw_name)
	if !valid_name(name) {return {.Invalid_Request, false}}
	expires, fits := expiry_of(now)
	if !fits {return {.Invalid_Request, false}}
	survivors := 0
	collided := false
	for item in state.invitations {
		if !live(item.expires, now) {continue}
		survivors += 1
		if item.digest == digest {collided = true}
	}
	if survivors >= MAX_INVITATIONS {return {.Capacity, false}}
	if collided {return {.Collision, false}}
	index := find_name(state, name)
	user_id := new_id
	if index >= 0 {
		if !state.users[index].enabled {return {.Disabled, false}}
		user_id = state.users[index].id
	} else {
		if len(state.users) >= MAX_USERS {return {.Capacity, false}}
		if new_id == {} || find_id(state, new_id) >= 0 {return {.Collision, false}}
	}

	// Reserve before the first write so an allocation failure changes nothing.
	if reserve(&state.users, len(state.users) + 1) != nil {return {.Exhausted, false}}
	if reserve(&state.invitations, len(state.invitations) + 1) != nil {return {.Exhausted, false}}
	kept := 0
	for item in state.invitations {
		if live(item.expires, now) {
			state.invitations[kept] = item
			kept += 1
		}
	}
	resize(&state.invitations, kept)
	if index < 0 {append(&state.users, User{new_id, name, true})}
	append(&state.invitations, Invitation{digest, user_id, expires})
	return {.Ok, true}
}

// Disable one user by exact name and drop all invitations of that user.
revoke_user :: proc(state: ^State, name: string) -> Change {
	index := find_name(state, name)
	if index < 0 {return {.Missing, false}}
	id := state.users[index].id
	changed := state.users[index].enabled
	state.users[index].enabled = false
	kept := 0
	for item in state.invitations {
		if item.user != id {
			state.invitations[kept] = item
			kept += 1
		}
	}
	if kept != len(state.invitations) {changed = true}
	resize(&state.invitations, kept)
	return {.Ok, changed}
}

// Revoke one credential by exact ID. Only its revoked bit changes.
revoke_key :: proc(state: ^State, id: string) -> Change {
	for &item in state.credentials {
		if item.id != id {continue}
		changed := !item.revoked
		item.revoked = true
		return {.Ok, changed}
	}
	return {.Missing, false}
}

// Canonical unpadded base64url of exactly 32 bytes.
valid_digest :: proc "contextless" (text: string) -> bool {
	if len(text) != len(Digest) {return false}
	last := 0
	for i in 0 ..< len(text) {
		switch c := text[i]; c {
		case 'A' ..= 'Z':
			last = int(c - 'A')
		case 'a' ..= 'z':
			last = int(c - 'a') + 26
		case '0' ..= '9':
			last = int(c - '0') + 52
		case '-':
			last = 62
		case '_':
			last = 63
		case:
			return false
		}
	}
	// 43 characters carry 258 bits. The two spare bits must be zero.
	return last & 3 == 0
}

// Canonical unpadded base64url of 1 to MAX_CREDENTIAL_ID_BYTES bytes.
valid_credential_id :: proc "contextless" (text: string) -> bool {
	if len(text) < 2 || len(text) > MAX_CREDENTIAL_ID_TEXT || len(text) % 4 == 1 {return false}
	last := 0
	for i in 0 ..< len(text) {
		switch c := text[i]; c {
		case 'A' ..= 'Z':
			last = int(c - 'A')
		case 'a' ..= 'z':
			last = int(c - 'a') + 26
		case '0' ..= '9':
			last = int(c - '0') + 52
		case '-':
			last = 62
		case '_':
			last = 63
		case:
			return false
		}
	}
	// The spare bits of a short final group must be zero.
	switch len(text) % 4 {
	case 2:
		return last & 0x0F == 0
	case 3:
		return last & 0x03 == 0
	}
	return true
}

// The key length and shape match the algorithm.
valid_credential_key :: proc "contextless" (c: Credential) -> bool {
	switch c.alg {
	case .Es256:
		return int(c.public_key_len) == MAX_PUBLIC_KEY_BYTES && c.public_key[0] == SEC1_UNCOMPRESSED
	case .Ed25519:
		return int(c.public_key_len) == ED25519_KEY_BYTES
	case .None:
	}
	return false
}

// The relationships every stored state must satisfy.
valid_state :: proc(state: ^State) -> bool {
	if len(state.users) > MAX_USERS || len(state.invitations) > MAX_INVITATIONS {return false}
	for user, i in state.users {
		if user.id == {} || !valid_name(user.name) {return false}
		for other in state.users[:i] {
			if other.id == user.id || other.name == user.name {return false}
		}
	}
	for item, i in state.invitations {
		digest := item.digest
		if !valid_digest(string(digest[:])) {return false}
		for other in state.invitations[:i] {
			if other.digest == item.digest {return false}
		}
		owner := find_id(state, item.user)
		if owner < 0 || !state.users[owner].enabled {return false}
	}
	for item, i in state.credentials {
		if len(item.id) == 0 || find_id(state, item.user) < 0 {return false}
		owned := 1
		for other in state.credentials[:i] {
			if other.id == item.id {return false}
			if other.user == item.user {owned += 1}
		}
		if owned > MAX_CREDENTIALS {return false}
	}
	return true
}

// Order rows by exact name bytes.
sort_users :: proc(users: []User) {
	slice.sort_by(users, proc(a, b: User) -> bool {return a.name < b.name})
}
