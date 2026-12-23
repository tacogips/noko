package records

import memory "../memory"
import "core:slice"
import "core:strings"

Entry :: struct {
	scope:    string,
	kind:     Kind,
	key:      string,
	value:    string, // compact JSON, empty for a tombstone
	revision: u64,
	live:     bool,
	created:  string,
	updated:  string,
}

// In-memory reference store. One instance models one private principal.
Store :: struct {
	entries: [dynamic]Entry,
}

destroy :: proc(s: ^Store) {
	for e in s.entries {
		delete(e.scope)
		delete(e.key)
		delete(e.value)
		delete(e.created)
		delete(e.updated)
	}
	delete(s.entries)
	s^ = {}
}

@(private)
find :: proc(s: ^Store, scope: string, kind: Kind, key: string) -> int {
	for e, i in s.entries {
		if e.scope == scope && e.kind == kind && e.key == key {
			return i
		}
	}
	return -1
}

head_of :: proc(s: ^Store, scope: string, kind: Kind, key: string) -> Head {
	i := find(s, scope, kind, key)
	if i < 0 {
		return {}
	}
	return {exists = true, live = s.entries[i].live, revision = s.entries[i].revision}
}

// A live read. A deleted or absent stream reads as a miss.
get :: proc(s: ^Store, scope: string, kind: Kind, key: string) -> (value: string, found: bool) {
	i := find(s, scope, kind, key)
	if i < 0 || !s.entries[i].live {
		return "", false
	}
	return s.entries[i].value, true
}

// Apply one checked call. The stored row changes only for Applied.
apply :: proc(
	s: ^Store,
	scope: string,
	kind: Kind,
	key: string,
	op: Op,
	expected: u64,
	value: string,
	now: string,
) -> (
	d: Decision,
	err: Error,
) {
	if !valid_scope(scope) {
		return {}, .Bad_Scope
	}
	if len(value) > MAX_JSON {
		return {}, .Too_Large
	}
	h := head_of(s, scope, kind, key)
	digest: memory.Digest
	if op == .Set {
		digest = memory.digest_of(transmute([]u8)value)
	}
	d = decide(op, h, expected, digest)
	when MUTANT == "stale_accept" {
		if d.verdict == .Conflict && op == .Set && h.revision != expected {
			d = {.Applied, h.revision + 1, !h.live}
		}
	}
	#partial switch d.verdict {
	case .Conflict:
		return d, .Conflict
	case .Overflow:
		return d, .Overflow
	case .Noop:
		return d, .None
	}
	when MUTANT == "tombstone_reset" {
		if op == .Set && h.exists && !h.live {
			d.revision = 1
		}
	}
	i := find(s, scope, kind, key)
	if i < 0 {
		append(&s.entries, Entry{scope = strings.clone(scope), kind = kind, key = strings.clone(key), created = strings.clone(now)})
		i = len(s.entries) - 1
	}
	e := &s.entries[i]
	delete(e.value)
	delete(e.updated)
	e.value = strings.clone(value) if op == .Set else ""
	e.updated = strings.clone(now)
	e.live = op == .Set
	e.revision = d.revision
	return d, .None
}

// Literal prefix, ascending binary order, limit and offset already admitted.
// The caller owns the returned slice but not the strings in it.
list :: proc(s: ^Store, scope: string, prefix: string, limit, offset: int, allocator := context.allocator) -> []string {
	keys := make([dynamic]string, context.temp_allocator)
	for e in s.entries {
		if e.scope == scope && e.kind == .Ordinary && e.live && has_prefix(e.key, prefix) {
			append(&keys, e.key)
		}
	}
	slice.sort_by(keys[:], proc(a, b: string) -> bool {return a < b})
	if offset >= len(keys) {
		return make([]string, 0, allocator)
	}
	end := min(len(keys), offset + limit)
	out := make([]string, end - offset, allocator)
	copy(out, keys[offset:end])
	return out
}

live_count :: proc(s: ^Store, scope: string, kind: Kind) -> int {
	n := 0
	for e in s.entries {
		if e.scope == scope && e.kind == kind && e.live {
			n += 1
		}
	}
	return n
}
