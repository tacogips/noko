package runstore

import rs "../runstate"
import fc "../flowcore"

// Fixed wire limits. The journal never stores runstate workspaces or payloads.
HEADER_BYTES :: 144
// Version one is the legacy header. Version two seals the monitored activation
// mode and admits the Replace_Reserve record. The body layout is unchanged.
HEADER_VERSION_MONITORED :: 2
// A run whose plan has a command step. NOKORUN1 and normal frames only.
HEADER_VERSION_COMMAND :: 4
// A command run whose plan fans out over items of a step result. Item indices and
// route counts then reach 254; frames do not change.
HEADER_VERSION_DYNAMIC :: 5
FRAME_BYTES :: 1088
SEAL_BYTES :: 80
MAX_IMAGE_BYTES :: 4455584

Digest :: [32]u8

// Durable framing contract. V1 is the original byte layout and is the zero
// value so every existing caller keeps it. V2 has its own header, frame and
// seal tags, allows the Reconcile record and keeps open dispatches uncertain.
// The contract is chosen at creation and read back from the hashed header.
// It is never inferred from argv or upgraded in place.
Contract :: enum u8 {V1, V2}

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

// Recovery tells the caller which workspace remains authoritative.
Recovery_Outcome :: enum u8 {Unresolved, Idle, Committed}
Recovery_Result :: struct {
	using commit: Commit_Result,
	outcome: Recovery_Outcome,
}

Summary :: struct {
	identity: rs.Identity,
	revision: u64,
	digest: Digest,
	terminal: rs.Terminal,
	mode: Image_Mode, // the image version, normal unless the header says window
	contract: Contract,
}

// Closes one descriptor and says whether that succeeded. Only the private read
// helpers take one, as a parameter; their public callers pass native_release.
@(private)
Release :: proc "contextless" (fd: i32, ctx: rawptr) -> bool

// The coordinator serializes all use. Tokens and cursors never cross processes.
Owner :: struct {
	self: ^Owner,
	pid: i32,
	generation, cursor: u64,
	root_fd, lock_fd: i32,
	root_device, root_inode: u64,
	root_uid: u32,
	live, poisoned, recovery_required: bool,
	// Set by rebuild when a version two journal holds an open dispatch from an
	// earlier owner. Only a stop, recovery or reconcile may commit until the
	// run is terminal.
	paused_uncertain: bool,
	active_stamp: Stamp,
	workspace: ^rs.Workspace,
	plan: ^fc.Plan,
	// The review cursor is exclusive with the ordinary one. A claim is
	// committed once per non terminal reopen before any recovery decision.
	review: ^rs.Review_Workspace,
	review_claimed: bool,
	// Set only beside the cursor of a definite window append, and cleared with it.
	verified: Verified_Tail,
	// A descriptor of a publication did not close. Kept until close, which
	// reports it; only a fresh acquisition clears it.
	cleanup_failed: bool,
	// Observes the releases through this owner in a test build; empty otherwise.
	release_probe: Release_Probe,
}

// What one window append established by reading its synced candidate back in
// full: the image its own cursor selected. Every record of it was decoded, by
// that append or by the earlier verification whose facts it extended. The next
// selection for that cursor still reads every byte and recomputes the chain and
// the seal; only when they end at this summary does it take these facts without
// decoding. It holds no record bodies.
@(private)
Verified_Tail :: struct {
	live: bool,
	stamp: Stamp, // generation and cursor of the append that installed it
	head: ^rs.Workspace, // lifetime: the caller's, only compared with the live cursor
	header: rs.Header,
	summary: Summary, // revision, digest, mode and contract of a nonterminal image
	pin: Window_Pin,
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

// Read-only observation of each validated frame of a selected journal:
// revision 1 reports the header digest with a nil record. The observer
// confers no cursor and must not reenter the store; callers use its data
// only when the surrounding read succeeds.
Observer :: proc(ctx: rawptr, revision: u64, digest: Digest, record: ^rs.Record)

// The caller retains the context for the duration of the operation. The
// callback only observes cancellation and must not reenter the owner.
Cancel_Check :: proc "contextless" (ctx: rawptr) -> bool
