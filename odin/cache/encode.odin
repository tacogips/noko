// Deterministic result encoding. Typed results keep field order. The sorted
// form serves configure and prune.
package cache

import policy "../cachepolicy"
import "core:mem"
import "core:strings"

@(private)
field_string :: proc(b: ^strings.Builder, lead, value: string) {
	strings.write_string(b, lead)
	policy.write_string(b, value)
}

@(private)
field_int :: proc(b: ^strings.Builder, lead: string, value: i64) {
	strings.write_string(b, lead)
	policy.write_int(b, value)
}

@(private)
field_bool :: proc(b: ^strings.Builder, lead: string, value: bool) {
	strings.write_string(b, lead)
	strings.write_string(b, "true" if value else "false")
}

@(private)
write_entry :: proc(b: ^strings.Builder, e: Entry) {
	field_string(b, `{"key":`, e.key)
	field_string(b, `,"scope":`, e.scope)
	field_string(b, `,"revision":`, e.revision)
	field_string(b, `,"fetchedAt":`, e.fetched_at)
	field_string(b, `,"expiresAt":`, e.expires_at)
	if e.payload != "" {
		strings.write_string(b, `,"payload":`)
		strings.write_string(b, e.payload)
	}
	field_int(b, `,"byteCount":`, e.byte_count)
	field_bool(b, `,"protectFromEviction":`, e.protect)
	strings.write_byte(b, '}')
}

@(private)
write_stats :: proc(b: ^strings.Builder, s: Stats) {
	field_int(b, `{"entryCount":`, s.entry_count)
	field_int(b, `,"byteCount":`, s.byte_count)
	field_int(b, `,"expiredCount":`, s.expired_count)
	field_int(b, `,"evictedCount":`, s.evicted_count)
	field_int(b, `,"protectedByteCount":`, s.protected_byte_count)
	field_int(b, `,"policy":{"ttlSeconds":`, s.policy.ttl_seconds)
	field_int(b, `,"maxBytes":`, s.policy.max_bytes)
	strings.write_string(b, "}}")
}

encode_result :: proc(r: Result, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"results":[`)
	for item, i in r.results {
		if i > 0 {
			strings.write_byte(&b, ',')
		}
		field_string(&b, `{"key":`, item.key)
		field_string(&b, `,"status":`, item.status)
		if item.reason != "" {
			field_string(&b, `,"reason":`, item.reason)
		}
		if item.has_entry {
			strings.write_string(&b, `,"entry":`)
			write_entry(&b, item.entry)
		}
		strings.write_byte(&b, '}')
	}
	field_int(&b, `],"deletedCount":`, r.deleted_count)
	strings.write_string(&b, `,"stats":`)
	write_stats(&b, r.stats)
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

// Recursively sorted envelope of a result without lookups.
encode_sorted_stats :: proc(r: Result, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	s := r.stats
	field_int(&b, `{"deletedCount":`, r.deleted_count)
	field_int(&b, `,"results":[],"stats":{"byteCount":`, s.byte_count)
	field_int(&b, `,"entryCount":`, s.entry_count)
	field_int(&b, `,"evictedCount":`, s.evicted_count)
	field_int(&b, `,"expiredCount":`, s.expired_count)
	field_int(&b, `,"policy":{"maxBytes":`, s.policy.max_bytes)
	field_int(&b, `,"ttlSeconds":`, s.policy.ttl_seconds)
	field_int(&b, `},"protectedByteCount":`, s.protected_byte_count)
	strings.write_string(&b, "}}")
	return strings.to_string(b)
}

encode_keys :: proc(k: Keys, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_byte(&b, '[')
	for key, i in k.keys {
		if i > 0 {
			strings.write_byte(&b, ',')
		}
		policy.write_string(&b, key)
	}
	strings.write_byte(&b, ']')
	return strings.to_string(b)
}

encode_maintenance :: proc(m: Maintenance, allocator: mem.Allocator = context.allocator) -> string {
	b := strings.builder_make(allocator)
	field_string(&b, `{"status":`, m.status)
	field_int(&b, `,"cacheCount":`, m.cache_count)
	field_int(&b, `,"failedCacheCount":`, m.failed_cache_count)
	strings.write_string(&b, `,"failedCacheIds":[`)
	for id, i in m.failed_cache_ids {
		if i > 0 {
			strings.write_byte(&b, ',')
		}
		policy.write_string(&b, id)
	}
	field_int(&b, `],"deferredCacheCount":`, m.deferred_cache_count)
	field_int(&b, `,"skippedCacheCount":`, m.skipped_cache_count)
	field_int(&b, `,"entryCount":`, m.entry_count)
	field_int(&b, `,"byteCount":`, m.byte_count)
	field_int(&b, `,"protectedByteCount":`, m.protected_byte_count)
	field_int(&b, `,"expiredEntryCount":`, m.expired_entry_count)
	field_int(&b, `,"evictedEntryCount":`, m.evicted_entry_count)
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}
