// Private durable store for versioned memory on Hako SQLite.
//
// One call opens the caller-owned private directory, runs one transaction and
// closes every handle before returning. Results are owned by the caller
// allocator. Strings in requests are borrowed through return.
package memorystore

import memory ".."

DB_NAME :: "memory.sqlite"
APPLICATION_ID :: 0x4D454D31 // "MEM1"
SCHEMA_VERSION :: 1
// The scoped snapshot schema and the retention schema are two distinct version 2
// inventories. A store holding both is version 3.
SCHEMA_VERSION_SCOPED :: 2
SCHEMA_VERSION_RETENTION :: 2
SCHEMA_VERSION_COMBINED :: 3
BUSY_MS :: 1000

// Failure categories. Each maps to one fixed diagnostic in the CLI.
Error :: enum u8 {
	None,
	Not_Found, // no such store, stream or version, or a deleted read
	Conflict, // stale or reused delivery, nothing changed
	Invalid, // bad input, unsafe directory or file
	Resource, // allocation, disk or version space exhausted
	Busy, // lock contention beyond the bound
	Io, // other failure, possibly after commit
	Corrupt, // foreign format or inconsistent data
	Stale, // a derived index is absent, stale or damaged, rebuild it
}

// Test-only publication barriers. The hook exists only in builds that define
// MEMORY_FAULTS, so production code carries no fault flag.
FAULTS :: #config(MEMORY_FAULTS, false)

Fault_Point :: enum u8 {
	After_Blob,
	After_Row,
	After_Commit,
	After_Delete, // collection, after the first blob row is deleted
}

when FAULTS {
	// A non-None result aborts the call. A harness may also exit the process.
	hook: proc(point: Fault_Point) -> Error
}

@(private)
fault :: proc(point: Fault_Point) -> Error {
	when FAULTS {
		if hook != nil {
			return hook(point)
		}
	}
	return .None
}

destroy_bytes :: proc(b: []u8, allocator := context.allocator) {
	delete(b, allocator)
}

// One live head of the query projection. The key bytes live inline.
Key_Row :: struct {
	key:     [memory.MAX_NAME]u8,
	key_len: int,
	version: u64,
	digest:  memory.Digest,
}

key_of :: proc(r: ^Key_Row) -> string {
	return string(r.key[:r.key_len])
}

// A bounded collection scan. last is meaningful when scanned is not zero.
Gc_Plan :: struct {
	last:       memory.Digest,
	scanned:    int,
	candidates: []memory.Digest,
	checked:    u64,
	token:      memory.Digest,
	deleted:    int,
}

destroy_plan :: proc(p: Gc_Plan, allocator := context.allocator) {
	delete(p.candidates, allocator)
}

destroy_keys :: proc(r: []Key_Row, allocator := context.allocator) {
	delete(r, allocator)
}

destroy_rows :: proc(r: []memory.Revision, allocator := context.allocator) {
	delete(r, allocator)
}
