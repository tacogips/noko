package runstore

import rs "../runstate"

// Fixed wire limits. The journal never stores runstate workspaces or payloads.
HEADER_BYTES :: 144
FRAME_BYTES :: 1088
SEAL_BYTES :: 80
MAX_IMAGE_BYTES :: 4455584

Digest :: [32]u8

Reason :: enum u8 {
	None, Invalid, Busy, Ownership_Lost, Policy, Unsupported, Missing,
	Incomplete, Identity_Mismatch, Stale, Frozen, Limit, Corrupt,
	Missing_Result, Bad_Result, IO, Cancelled, Unknown_Commit,
}

Phase :: enum u8 {None, Acquire, Reserve, Read, Validate, Stage, Sync, Select, Acknowledge}

Status :: struct {
	reason: Reason,
	phase: Phase,
	revision, offset: u64,
}

// Unknown_Commit retains both candidate coordinates for resolution after reopen.
Commit_Result :: struct {
	status: Status,
	revision: u64,
	digest: Digest,
}

Summary :: struct {
	identity: rs.Identity,
	revision: u64,
	digest: Digest,
}

// The coordinator serializes all use. Tokens and cursors never cross processes.
Owner :: struct {
	self: ^Owner,
	pid: i32,
	generation, cursor: u64,
	root_fd, lock_fd: i32,
	root_device, root_inode: u64,
	root_uid: u32,
	live, poisoned: bool,
	active_stamp: Stamp,
	workspace: ^rs.Workspace,
}

Stamp :: struct {
	generation, cursor: u64,
	identity: rs.Identity,
	revision: u64,
	digest: Digest,
}

// Guard arithmetic before multiplying or subtracting untrusted revisions.
image_size :: proc "contextless" (revision: u64) -> (u64, bool) {
	if revision == 0 || revision > rs.MAX_REVISION {return 0, false}
	return HEADER_BYTES + SEAL_BYTES + (revision-1)*FRAME_BYTES, true
}

compare_head :: proc "contextless" (expected: Stamp, actual: Summary) -> Reason {
	if expected.identity != actual.identity {return .Identity_Mismatch}
	if expected.revision != actual.revision || expected.digest != actual.digest {return .Stale}
	return .None
}
