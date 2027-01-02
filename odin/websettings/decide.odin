// Pure transitions. A refusal returns the state unchanged.
package websettings

Code :: enum u8 {
	Ok,
	Created,
	Invalid,
	Capacity,
	Not_Found,
	Unavailable,
}

code_status := [Code]int {
	.Ok          = 200,
	.Created     = 201,
	.Invalid     = 400,
	.Capacity    = 409,
	.Not_Found   = 404,
	.Unavailable = 503,
}

// The exact refusal documents. Success codes have their own bodies.
code_body := [Code]string {
	.Ok          = "",
	.Created     = "",
	.Invalid     = `{"error":"invalid_settings_request"}`,
	.Capacity    = `{"error":"settings_capacity"}`,
	.Not_Found   = `{"error":"not_found"}`,
	.Unavailable = `{"error":"settings_unavailable"}`,
}

find_key :: proc(state: ^State, id: string) -> (index: int, found: bool) {
	for i in 0 ..< state.count {
		if text_of(&state.keys[i].record.id) == id {return i, true}
	}
	return 0, false
}

// Append one Client key. The caller supplies a fresh identifier and the digest
// of the token it minted. A collision refuses without mutating.
decide_issue :: proc(
	state: State,
	request: Issue_Request,
	now: i64,
	id: string,
	digest: [DIGEST_BYTES]u8,
) -> (
	next: State,
	record: Record,
	code: Code,
) {
	next = state
	if next.count < 0 || next.count >= MAX_KEYS {return next, {}, .Capacity}
	if !id_valid(id) {return next, {}, .Unavailable}
	for i in 0 ..< next.count {
		if text_of(&next.keys[i].record.id) == id || next.keys[i].digest == digest {return next, {}, .Unavailable}
	}
	stored_id, fits := text_make(ID_MAX, id)
	if !fits {return next, {}, .Unavailable}
	record = Record {
		id          = stored_id,
		name        = request.name,
		purpose     = .Client,
		scope       = request.scope,
		created_at  = now,
		has_expires = request.has_expires,
		expires_at  = request.expires_at,
		activation  = .Active,
	}
	next.keys[next.count] = {record, digest}
	next.count += 1
	next.revision += 1
	return next, record, .Created
}

// The revision moves only when the policy changes.
decide_policy :: proc(state: State, require: bool) -> (next: State, code: Code) {
	next = state
	if next.require_client_key != require {
		next.require_client_key = require
		next.revision += 1
	}
	return next, .Ok
}

// Revocation is terminal. A repeat keeps the original time.
decide_revoke :: proc(state: State, id: string, now: i64) -> (next: State, record: Record, code: Code) {
	next = state
	index, found := find_key(&next, id)
	if !found {return next, {}, .Not_Found}
	stored := &next.keys[index].record
	if !stored.has_revoked {
		stored.has_revoked = true
		stored.revoked_at = now
		stored.activation = .Revoked
		next.revision += 1
	}
	return next, stored^, .Ok
}

// Status of the already bound loopback host. Nothing is launched or changed.
Server_Status :: struct {
	enabled: bool,
	port:    u16,
}

project_server_open :: proc(body: []u8, enabled: bool, port: u16) -> (status: Server_Status, code: Code) {
	if !parse_empty(body) {return {}, .Invalid}
	if !enabled || port == 0 {return {}, .Unavailable}
	return {enabled, port}, .Ok
}
