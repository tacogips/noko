// Typed public values of the durable cache. Results own one arena made from the
// caller allocator and are released by their destroy procedure.
package cache

import policy "../cachepolicy"
import "core:mem"
import "core:strings"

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

// The releases of the admission copies that a CACHE_FAULTS build can report as
// failed, after the descriptor was closed.
Close_Site :: enum u8 {
	None,
	Header,
	Copy_Source,
	Copy_Target,
}

// Synchronous inspection cut points, honored only with CACHE_FAULTS.
Probe_Step :: enum u8 {
	After_Pin,
	Before_Handoff,
	Before_Cleanup,
}

// Counts the allocations and SQL text conversions of one operation and refuses
// the chosen one, counted from 1; 0 refuses none. refuse_in additionally refuses
// the refuse_nth-th allocation made by that procedure and records its sizes, so
// the growth of one list can be chosen. Only CACHE_FAULTS builds honor it. The
// caller owns it and keeps it until the operation returns.
Probe :: struct {
	refuse_allocation: int,
	refuse_conversion: int,
	allocations:       int,
	conversions:       int,
	refuse_in:         string, // borrowed, "" for none
	refuse_nth:        int,
	matched:           int, // allocations made by refuse_in
	refused_size:      int,
	refused_old_size:  int,
	bytes:             int, // total size of every allocation request
	// Capacity eviction: rows checked once, rows read into pages, and a failure
	// after the chosen provisional deletion, counted from 1; 0 fails none.
	ranked:             int,
	walked:             int,
	deleted:            int,
	fail_after_delete:  int,
	failed_after_delete: bool,
	// What a refused COMMIT left: whether the transaction was still active and
	// how many rows the connection had changed.
	commit_refused:    bool,
	commit_active:     bool,
	commit_changes:    int,
	// Protection updates of a reconcile, and a failure after the chosen one,
	// counted from 1; 0 fails none.
	updated:             int,
	fail_after_update:   int,
	failed_after_update: bool,
	// Admission releases by site, and the site whose releases report failure.
	releases:          [Close_Site]int,
	fail_close:        Close_Site,
	// Borrowed until the operation returns. Stage is borrowed during the callback.
	// Honored only in CACHE_FAULTS builds.
	on_probe_step:    proc(data: rawptr, at: Probe_Step, stage: string),
	probe_step_data:  rawptr,
	// Maintenance lookups of ids with this prefix fail with an IO error, "" for
	// none. Borrowed. lookups_failed counts them.
	fail_lookup:       string,
	lookups_failed:    int,
	inner:             mem.Allocator, // set by the operation
}

@(private)
probe_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	p := (^Probe)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		p.allocations += 1
		p.bytes += size
		if p.allocations == p.refuse_allocation {
			return nil, .Out_Of_Memory
		}
		if p.refuse_in != "" && loc.procedure == p.refuse_in {
			p.matched += 1
			if p.matched == p.refuse_nth {
				p.refused_size, p.refused_old_size = size, old_size
				return nil, .Out_Of_Memory
			}
		}
	}
	return p.inner.procedure(p.inner.data, mode, size, alignment, old_memory, old_size, loc)
}

// Points of admission at which a CACHE_FAULTS build lets a test act on the files.
Admission_Step :: enum u8 {
	Seed_Synced, // the seed stage is durable and about to be installed
	Seed_Installed, // installed, so the stage name is free
	Inspected, // the existing files passed inspection, nothing changed yet
	Writable_Open, // about to open the database read-write
}

// Root is borrowed and chosen by the trusted host.
Store :: struct {
	root:      string,
	fault:     Fault,
	probe:     ^Probe,
	// Only CACHE_FAULTS builds call this. name is the stage or database leaf,
	// borrowed for the call. The caller keeps step_data until the operation returns.
	on_step:   proc(data: rawptr, at: Admission_Step, name: string),
	step_data: rawptr,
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
	// Remembers a failed allocation of the operation that fills this arena.
	// Nothing is published or returned once it failed.
	latch:  policy.Latch,
	// Eviction scratch, made by the first eviction over capacity and reused by
	// every later page and cache of the operation.
	page:   ^Eviction_Page,
	probe:  ^Probe, // borrowed from the Store, set only in fault builds
}

// Rows read from the LRU index before its statement ends and deletion starts.
EVICT_PAGE :: 64

// Each builder keeps its capacity, so eviction scratch follows the page size and
// the longest name, not the number of rows.
@(private)
Eviction_Page :: struct {
	ranks:  [EVICT_PAGE]policy.Row_Rank, // names borrow scopes and keys
	scopes: [EVICT_PAGE]strings.Builder,
	keys:   [EVICT_PAGE]strings.Builder,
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
