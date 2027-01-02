package rerunevidence

// Pure decisions for deriving a new run at a selected step. This package has
// no filesystem, store, CLI, provider or UI imports. Callers feed it verified
// committed records in revision order and publish only what it accepts.

MAX_ATTEMPTS :: 4096
MAX_SLOTS :: 256
MAX_DEPTH :: 32

Outcome :: enum u8 {Open, Success, Failure, Revoked, Uncertain}

// Logical producer instance. It is independent of the attempt number.
Instance :: struct {
	step, wave, item: u32,
}

// One committed attempt record of a producer instance.
Attempt :: struct {
	revision:   u64,
	instance:   Instance,
	attempt:    u32,
	serial:     u32,
	outcome:    Outcome,
	ref_size:   u64,
	ref_digest: [32]u8,
}

// An accepted origin chosen for one ordered input slot.
Origin :: struct {
	slot:    u32,
	attempt: Attempt,
}

Reason :: enum u8 {
	None,
	No_Slots,
	Too_Many,
	Duplicate_Slot,
	Disordered,
	Missing,
	Latest_Failed,
	Latest_Open,
	Latest_Revoked,
	Latest_Uncertain,
	Bad_Depth,
}

Decision :: struct {
	ok:       bool,
	reason:   Reason,
	blocking: Instance,
	slot:     u32,
}

// Fresh delivery identity. It cites the origin and is unique per child,
// slot and instance. Equal bytes never merge two deliveries.
Delivery :: struct {
	child:  u64,
	source: u64,
	slot:   u32,
	origin: Origin,
}

Record_Kind :: enum u8 {Reserve, Dispatch, Accept, Import}

Record :: struct {
	kind:   Record_Kind,
	serial: u32,
}

Counts :: struct {
	reservations: u32,
	executed:     u32,
	accepted:     u32,
	imports:      u32,
}
