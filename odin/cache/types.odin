// Typed public values of the durable cache. Results own one arena made from the
// caller allocator and are released by their destroy procedure.
package cache

import policy "../cachepolicy"
import "core:mem"

Policy :: policy.Policy
MAXIMUM_FRAME_BYTES :: policy.MAXIMUM_FRAME_BYTES

Error :: enum u8 {
	None,
	Invalid,
	Foreign_Database,
	Protected_Capacity,
	Revision_Conflict,
	Busy,
	Oversized,
	Io,
}

message :: proc(e: Error) -> string {
	switch e {
	case .None:
		return ""
	case .Invalid:
		return "invalid cache input"
	case .Foreign_Database:
		return "foreign or unsupported cache database"
	case .Protected_Capacity:
		return "cache capacity cannot accommodate protected entries"
	case .Revision_Conflict:
		return "cache revision conflict"
	case .Busy:
		return "cache is busy"
	case .Oversized:
		return "cache frame exceeds its budget"
	case .Io:
		return "cache io failed"
	}
	return "cache io failed"
}

// Process cut points. Only builds with CACHE_FAULTS honor them.
Fault :: enum u8 {
	None,
	Before_Publish,
	Before_Commit,
	// Refuse the first or second scratch array of put, delete_entries and protect.
	Refuse_First_Array,
	Refuse_Second_Array,
}

CACHE_FAULTS :: #config(CACHE_FAULTS, false)

// Root is borrowed and chosen by the trusted host.
Store :: struct {
	root:  string,
	fault: Fault,
}

// payload is one JSON document.
Put :: struct {
	key:        string,
	fetched_at: string,
	payload:    string,
	protect:    bool,
}

Reference :: struct {
	key:      string,
	revision: string,
}

Protection :: struct {
	key:      string,
	revision: string,
	protect:  bool,
}

Entry :: struct {
	key:        string,
	scope:      string,
	revision:   string,
	fetched_at: string,
	expires_at: string,
	payload:    string, // canonical JSON, empty unless requested
	byte_count: i64,
	protect:    bool,
}

Lookup :: struct {
	key:       string,
	status:    string,
	reason:    string, // empty when absent
	has_entry: bool,
	entry:     Entry,
}

Stats :: struct {
	entry_count:          i64,
	byte_count:           i64,
	expired_count:        i64,
	evicted_count:        i64,
	protected_byte_count: i64,
	policy:               Policy,
}

Arena :: struct {
	inner:  mem.Dynamic_Arena,
	parent: mem.Allocator,
}

Result :: struct {
	results:       []Lookup,
	deleted_count: i64,
	stats:         Stats,
	arena:         ^Arena,
}

Keys :: struct {
	keys:  []string,
	arena: ^Arena,
}

Maintenance :: struct {
	status:               string,
	cache_count:          i64,
	failed_cache_count:   i64,
	failed_cache_ids:     []string,
	deferred_cache_count: i64,
	skipped_cache_count:  i64,
	entry_count:          i64,
	byte_count:           i64,
	protected_byte_count: i64,
	expired_entry_count:  i64,
	evicted_entry_count:  i64,
	arena:                ^Arena,
}

@(private)
arena_make :: proc(parent: mem.Allocator) -> ^Arena {
	a := new(Arena, parent)
	if a == nil {
		return nil
	}
	a.parent = parent
	mem.dynamic_arena_init(&a.inner, parent, parent)
	return a
}

@(private)
arena_allocator :: proc(a: ^Arena) -> mem.Allocator {
	return mem.dynamic_arena_allocator(&a.inner)
}

@(private)
arena_destroy :: proc(a: ^Arena) {
	if a == nil {
		return
	}
	mem.dynamic_arena_destroy(&a.inner)
	free(a, a.parent)
}

destroy_result :: proc(r: ^Result) {
	arena_destroy(r.arena)
	r^ = {}
}

destroy_keys :: proc(k: ^Keys) {
	arena_destroy(k.arena)
	k^ = {}
}

destroy_maintenance :: proc(m: ^Maintenance) {
	arena_destroy(m.arena)
	m^ = {}
}
