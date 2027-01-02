// Private owner of the workflow records database.
//
// One owner serves one private principal store. It holds an exclusive process
// lock from before the database opens until final close, binds each channel
// to its workflow, permitted operations and shared scopes from trusted host
// state, and runs typed calls over pinned Hako SQLite. Nothing here accepts
// SQL, paths, identity or grants from a request. The pure decisions, key
// admission, query matcher and limits come from odin/records.
//
// Strings in requests are borrowed through return. Results are allocated by
// the allocator passed to the call and released with one destroy_result.
package recordsowner

import records ".."
import "base:intrinsics"
import "core:mem"

DB_NAME :: "records.sqlite"
LOCK_NAME :: "records.lock"
JOURNAL_NAME :: "records.sqlite-journal"
WAL_NAME :: "records.sqlite-wal"
SHM_NAME :: "records.sqlite-shm"

APPLICATION_ID :: 0x52454331 // "REC1"
SCHEMA_VERSION :: 1

MAX_PRINCIPAL :: 128
MAX_CHANNELS :: 64
MAX_SHARED :: 64
MAX_STAMP :: 64
MAX_ROOT :: 1024
DEFAULT_WAIT_MS :: 1000
POLL_MS :: 5
// Calls of the SQLite progress handler, one per 1000 virtual machine steps.
MAX_SQL_CALLS :: 20000
SQL_STEPS :: 1000

Error :: enum u8 {
	None,
	Invalid, // malformed trusted configuration or request shape
	Denied, // the channel grant does not allow the call
	Bad_Scope,
	Bad_Key,
	Reserved_Key,
	Bad_Page,
	Bad_Value, // not UTF-8 JSON within the nesting bound
	Bad_Pattern,
	Too_Large,
	Conflict, // stale or wrong expectation, nothing changed
	Overflow, // revision space exhausted, nothing changed
	Cancelled,
	Busy, // write lock not obtained within the bounded wait
	Work_Limit, // SQLite work bound reached
	Unknown_Outcome, // commit or reply uncertain, reconcile by a scoped read
	In_Use, // another owner holds the process lock
	Not_Found, // no store and creation was not requested
	Unsafe, // directory, alias, link or sibling file check failed
	Corrupt,
	Resource,
	Io,
	Closed,
}

Permission :: enum u8 {
	Get,
	List,
	Query,
	Set,
	Delete,
	Page, // typed page-state records of the internal kind
}

Permissions :: bit_set[Permission;u8]

// The trusted grant of one local client channel. Index in the slice given to
// open is the channel identity. The owner copies every string.
Channel :: struct {
	workflow: string, // default scope
	shared:   []string, // extra scopes this channel may name
	allowed:  Permissions,
}

Clock :: proc() -> string

// The device and inode of a directory the trusted host already holds. When set,
// the descriptor the owner pins must have exactly this identity, checked before
// the lock, the database or any write.
Pin :: struct {
	set:    bool,
	device: i32,
	inode:  u64,
}

Config :: struct {
	create:    bool, // initialize a fresh store when none exists
	wait_ms:   int, // bound on waiting for the write lock, zero means the default
	clock:     Clock, // RFC 3339 text, nil means the system clock
	allocator: mem.Allocator, // zero value means context.allocator
	pin:       Pin, // held identity of the root, unset means no binding
}

// Cancellation and a deterministic interruption seam. trip_after counts
// polls and cancels on the n-th one. Zero turns the seam off.
Cancel :: struct {
	flag:       u32,
	trip_after: int,
	polls:      int,
}

cancel :: proc(c: ^Cancel) {
	if c != nil {
		intrinsics.atomic_store(&c.flag, 1)
	}
}

@(private)
polled :: proc(c: ^Cancel) -> bool {
	if c == nil {
		return false
	}
	if c.trip_after > 0 {
		c.polls += 1
		if c.polls >= c.trip_after {
			intrinsics.atomic_store(&c.flag, 1)
		}
	}
	return intrinsics.atomic_load(&c.flag) != 0
}

Op :: enum u8 {
	Get,
	Head,
	List,
	Query,
	Set,
	Delete,
}

// One typed call. The channel number comes from the transport, never from
// authored data. An empty scope means the channel workflow.
Request :: struct {
	channel:  int,
	op:       Op,
	kind:     records.Kind,
	scope:    string,
	key:      string,
	prefix:   string, // List, literal
	pattern:  string, // Query
	value:    string, // Set, compact JSON
	expected: u64, // Set and Delete, pinned before the call
	limit:    int, // List, zero means the default
	offset:   int,
	cancel:   ^Cancel,
}

Entry :: struct {
	key:      string,
	value:    string,
	created:  string,
	updated:  string,
	revision: u64,
}

Result :: struct {
	// Stream head after the call. A deleted stream keeps exists true and
	// live false, and its revision is the fence for recreation.
	exists:   bool,
	live:     bool,
	revision: u64,
	applied:  bool, // Set or Delete advanced the head
	created:  bool, // Set made a new live incarnation
	entry:    Entry, // Get and Head
	entries:  []Entry, // List with values, Query with keys only
	more:     bool, // List has rows past the page
	complete: bool, // Query examined every live row
	reason:   records.Reason,
	visited:  int,
	scanned:  int,
	steps:    int,
	cost:     int, // stored cost of the returned rows
}

destroy_entry :: proc(e: ^Entry, allocator := context.allocator) {
	delete(e.key, allocator)
	delete(e.value, allocator)
	delete(e.created, allocator)
	delete(e.updated, allocator)
	e^ = {}
}

destroy_result :: proc(r: ^Result, allocator := context.allocator) {
	destroy_entry(&r.entry, allocator)
	for &e in r.entries {
		destroy_entry(&e, allocator)
	}
	delete(r.entries, allocator)
	r^ = {}
}

// Test-only publication barriers. The hook exists only in test builds or when
// RECORDS_FAULTS is defined, so production code carries no fault flag.
FAULTS :: #config(RECORDS_FAULTS, ODIN_TEST)

Fault_Point :: enum u8 {
	Before_Commit, // an error rolls back and is returned
	After_Commit, // an error is a lost reply, the change stays
}

when FAULTS {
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

@(private)
from_records :: proc(e: records.Error) -> Error {
	switch e {
	case .None:
		return .None
	case .Bad_Scope:
		return .Bad_Scope
	case .Bad_Key:
		return .Bad_Key
	case .Reserved_Key:
		return .Reserved_Key
	case .Conflict:
		return .Conflict
	case .Overflow:
		return .Overflow
	case .Too_Large:
		return .Too_Large
	case .Bad_Page:
		return .Bad_Page
	}
	return .Invalid
}
