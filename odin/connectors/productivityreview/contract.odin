// Private, authenticated saved-productivity approval and effect evidence.
package productivity_review

TTL :: 300
ID :: distinct [16]u8
Digest :: distinct [32]u8

Family :: enum u8 {Invalid, Docs, Sheets, Drive, Calendar, Gmail}

// The owner validates the operation, role, account, preview, and rights
// before constructing Subject. Operation is the exact qualified spelling.
// Binding frames local owner, account and login, directory identities, role,
// exact scopes, operation version and granted rights. Preview frames the
// catalog coordinate, compiled source and instance digests and step ID.
Subject :: struct {
	family: Family,
	operation: string,
	principal, binding, preview, request: Digest,
}

Frozen :: struct {
	body, upload: []u8,
}

Physical :: struct #packed {
	policy: Digest,
	device, inode, run: u64be,
	step, serial, wave, item: u32be,
}

State :: enum u8 {
	Unavailable, Ready, Expired, Unknown, Rejected, Accepted_Unread, Pending, Partial, Applied, Not_Sent,
}

// The only surviving effect data. IDs must be safe provider identifiers.
// Hosts supply a digest of complete output only when a complete result exists.
Receipt :: struct #packed {
	state: State,
	id: [128]u8,
	count, bytes: u64be,
	result: Digest,
}

Approval :: struct {
	id: ID,
	confirmation, commitment: Digest,
	issued, expires: i64,
}

// The foreground claim checks both predicates immediately before and after
// the durable fence. Reaching the deadline while syncing spends the approval.
Claim_Gate :: struct {
	ctx: rawptr,
	now: proc(ctx: rawptr) -> i64,
	active: proc(ctx: rawptr) -> bool,
}

// A status reader supplies only the selected operation and current authenticated
// owner/account identity. It cannot use this to recover frozen private input.
Status_Subject :: struct {
	family: Family,
	operation: string,
	principal: Digest,
}
