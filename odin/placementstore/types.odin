package placementstore

import placement "../placement"

// Durable authority of one placement batch (docs/migration/noko-worker-placement.md).
// One private SQLite file per batch root. It never opens a run journal and never
// modifies an existing catalog. Every state change is one rollback-journal
// transaction with full synchronization that runs the production placement
// `step` on the stored state, so the stored rows are always a reachable state.

Error :: enum u8 {
	None,
	Busy, // a lock or a hot journal blocks a consistent read
	Corrupt, // the stored state is damaged or unreachable
	Full,
	Out_Of_Memory,
	Invalid,
	Missing,
	Version,
	Write_Failed,
	Stale, // the expected revision is no longer current
}

Mode :: enum u8 {
	Create, // a fresh root, schema and batch are written
	Write, // an existing batch is changed
	Read, // read-only, never creates, never recovers a hot journal
}

MAX_NAME :: 64
MAX_HEAD :: 4096
MAX_RESULT :: 1024
MAX_OUTBOX :: 32
SCHEMA_VERSION :: 1

Meta :: struct {
	id:       [MAX_NAME]u8,
	id_len:   int,
	revision: i64,
	image:    placement.Digest, // SHA-256 of the pinned worker image
}

Input :: struct {
	name: string,
	head: []u8,
}

Outbox_Kind :: enum u8 {
	Stop = 1, // controller cancellation outbox
	Ack  = 2, // receipt acknowledgement owed to a worker
}

Outbox_Entry :: struct {
	idx:     u8,
	attempt: u8,
	gen:     u32,
	kind:    Outbox_Kind,
	sends:   u8,
}

Snapshot :: struct {
	meta:          Meta,
	state:         placement.State,
	pending_stop:  int,
	pending_ack:   int,
}

Store :: struct {
	db:   rawptr,
	mode: Mode,
}
