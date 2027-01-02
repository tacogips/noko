#+build darwin
package cache

// Bounded maintenance over explicitly named existing caches.

import policy "../cachepolicy"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:time"

MAXIMUM_MAINTENANCE_NS :: i64(3600) * 1_000_000_000

// Monotonic nanoseconds. A nil procedure selects the system clock.
Clock :: struct {
	data: rawptr,
	now:  proc(data: rawptr) -> i64,
}

@(private)
clock_now :: proc(clock: Clock, origin: time.Tick) -> i64 {
	if clock.now != nil {
		return clock.now(clock.data)
	}
	return i64(time.tick_since(origin))
}

@(private)
maintain_one :: proc(store: Store, id: string, arena: ^Arena, expected: Identity, now_ms: i64, out: ^Result) -> Error {
	conn := open_conn(store, id, true, expected) or_return
	defer close_conn(&conn)
	return publish(store, &conn, arena, apply_policy(conn.db, nil, now_ms, arena, out))
}

// A failed cache and, for the first of them, its id.
@(private)
record_failure :: proc(out: ^Maintenance, failed: ^[dynamic]string, id: string) {
	out.failed_cache_count += 1
	if len(failed) < 32 {
		append(failed, strings.clone(id))
	}
}

@(private)
run_maintenance :: proc(store: Store, ids: []string, now_ms, duration_ns: i64, clock: Clock, out: ^Maintenance) -> Error {
	sorted := slice.clone(ids)
	slice.sort(sorted)
	for id, i in sorted {
		if !policy.valid_id(id, true) || (i > 0 && sorted[i - 1] == id) {
			return .Invalid
		}
	}
	origin := time.tick_now()
	started := clock_now(clock, origin)
	failed: [dynamic]string
	for id in sorted {
		path := strings.concatenate({store.root, "/", id, ".cache.sqlite"})
		st: posix.stat_t
		found := posix.lstat(strings.clone_to_cstring(path), &st) == .OK
		// Only a missing name is skipped. Any other refusal is a failure.
		missing := !found && posix.errno() == .ENOENT
		when CACHE_FAULTS {
			if probe := store.probe; probe != nil && probe.fail_lookup != "" && strings.has_prefix(id, probe.fail_lookup) {
				probe.lookups_failed += 1
				found, missing = false, false
			}
		}
		if missing {
			out.skipped_cache_count += 1
			continue
		}
		if !found {
			record_failure(out, &failed, id)
			continue
		}
		info := info_of(st)
		if info.mode & 0o170000 != 0o100000 || info.links != 1 {
			out.skipped_cache_count += 1
			continue
		}
		if clock_now(clock, origin) - started >= duration_ns {
			out.deferred_cache_count += 1
			continue
		}
		one: Result
		#partial switch maintain_one(store, id, out.arena, info.identity, now_ms, &one) {
		case .None:
			out.cache_count += 1
			out.entry_count += one.stats.entry_count
			out.byte_count += one.stats.byte_count
			out.protected_byte_count += one.stats.protected_byte_count
			out.expired_entry_count += one.stats.expired_count
			out.evicted_entry_count += one.stats.evicted_count
		case .Foreign_Database:
			out.skipped_cache_count += 1
		case .Busy:
			out.deferred_cache_count += 1
		case:
			record_failure(out, &failed, id)
		}
	}
	out.failed_cache_ids = failed[:]
	out.status = "failed" if out.failed_cache_count > 0 else "deferred" if out.deferred_cache_count > 0 else "ok"
	return .None
}

maintain :: proc(store: Store, ids: []string, now_ms, duration_ns: i64, clock := Clock{}, allocator := context.allocator) -> (result: Maintenance, err: Error) {
	if len(ids) < 1 || len(ids) > policy.MAX_BATCH || duration_ns <= 0 || duration_ns > MAXIMUM_MAINTENANCE_NS || now_ms < 0 || !valid_root(store.root) {
		return {}, .Invalid
	}
	arena, scratch := start(store, allocator)
	if arena == nil {
		return {}, .Io
	}
	result.arena = arena
	context.allocator = scratch
	err = run_maintenance(store, ids, now_ms, duration_ns, clock, &result)
	err = settled(arena, err)
	if err != .None {
		destroy_maintenance(&result)
	}
	return
}
