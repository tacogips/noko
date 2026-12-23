package workdeliverables

// Pure deterministic projection of store references from one plugin output.
// It reads literal top-level keys only, never writes, never trusts a declared
// length and collects descriptive references. A reference proves nothing.

import "core:mem"
import "core:strings"

Declaration :: struct {
	store:          string,
	instance_field: Maybe(string),
	id_fields:      []string,
}

Ref :: struct {
	store:      string,
	instance:   Maybe(string),
	id:         string,
	local_only: bool,
}

refs_release :: proc(refs: []Ref, allocator: mem.Allocator) {
	for r in refs {
		delete(r.store, allocator)
		if i, ok := r.instance.?; ok {delete(i, allocator)}
		delete(r.id, allocator)
	}
	delete(refs, allocator)
}

@(private)
member :: proc(d: ^Doc, root: int, key: string) -> int {
	for k := 0; k < d.nodes[root].count; k += 2 {
		if node_str(d, child(d, root, k)) == key {return child(d, root, k + 1)}
	}
	return -1
}

@(private)
ref_less :: proc(a, b: Ref) -> bool {
	if a.store != b.store {return a.store < b.store}
	ai, a_has := a.instance.?
	bi, b_has := b.instance.?
	if a_has != b_has {return !a_has}
	if a_has && ai != bi {return ai < bi}
	if a.id != b.id {return a.id < b.id}
	return !a.local_only && b.local_only
}

@(private)
ref_equal :: proc(a, b: Ref) -> bool {
	return !ref_less(a, b) && !ref_less(b, a)
}

@(private)
push_candidate :: proc(c: ^[dynamic]Ref, r: Ref) -> Reason {
	if len(c) >= MAX_ENTRIES {return .Limit}
	if _, err := append(c, r); err != .None {return .Out_Of_Memory}
	return .None
}

@(private)
push_ids :: proc(d: ^Doc, v: int, store: string, instance: Maybe(string), local_only: bool, c: ^[dynamic]Ref) -> Reason {
	if v < 0 {return .None}
	switch d.nodes[v].kind {
	case .String:
		if d.nodes[v].len > 0 {return push_candidate(c, Ref{store, instance, node_str(d, v), local_only})}
	case .Array:
		for k in 0 ..< d.nodes[v].count {
			e := child(d, v, k)
			if d.nodes[e].kind == .String && d.nodes[e].len > 0 {
				if why := push_candidate(c, Ref{store, instance, node_str(d, e), local_only}); why != .None {return why}
			}
		}
	case .Null, .Number, .Object:
	}
	return .None
}

// Collect references from one plugin output. Output must be a JSON object, any
// other value yields no reference. Stores that start with kaiba/ are skipped.
// The result is sorted by store, instance (absent first), id and locality
// (false first), without duplicates. Strings are copied with the allocator.
collect :: proc(plugin: string, output: []u8, decls: []Declaration, allocator: mem.Allocator) -> (refs: []Ref, why: Reason) {
	if len(decls) > MAX_ENTRIES {return nil, .Limit}
	doc, root, perr := json_parse(output, MAX_PROJECTION_OUTPUT, allocator)
	if perr != .None {return nil, perr}
	defer doc_release(&doc)
	if doc.nodes[root].kind != .Object {return nil, .None}

	found := make([dynamic]Ref, 0, 8, allocator)
	defer delete(found)
	for dec in decls {
		if strings.has_prefix(dec.store, "kaiba/") {continue}
		instance: Maybe(string)
		if field, has := dec.instance_field.?; has {
			v := member(&doc, root, field)
			if v < 0 || doc.nodes[v].kind != .String {continue}
			instance = node_str(&doc, v)
		}
		for field in dec.id_fields {
			if why = push_ids(&doc, member(&doc, root, field), dec.store, instance, false, &found); why != .None {return nil, why}
		}
	}
	if strings.has_prefix(plugin, "noko/memory-") || strings.has_prefix(plugin, "noko/kv-") {
		for field in ([2]string{"id", "key"}) {
			if why = push_ids(&doc, member(&doc, root, field), plugin, nil, true, &found); why != .None {return nil, why}
		}
	}
	// Insertion sort keeps the order independent of declaration order.
	for i in 1 ..< len(found) {
		at := i
		for at > 0 && ref_less(found[at], found[at - 1]) {
			found[at], found[at - 1] = found[at - 1], found[at]
			at -= 1
		}
	}
	out := make([dynamic]Ref, 0, len(found), allocator)
	for r in found {
		if len(out) > 0 && ref_equal(out[len(out) - 1], r) {continue}
		copy_ref, ok := clone_ref(r, allocator)
		if !ok {
			refs_release(out[:], allocator)
			return nil, .Out_Of_Memory
		}
		append(&out, copy_ref)
	}
	return out[:], .None
}

@(private)
clone_ref :: proc(r: Ref, allocator: mem.Allocator) -> (c: Ref, ok: bool) {
	store, e1 := strings.clone(r.store, allocator)
	if e1 != .None {return {}, false}
	id, e2 := strings.clone(r.id, allocator)
	if e2 != .None {
		delete(store, allocator)
		return {}, false
	}
	c = Ref{store, nil, id, r.local_only}
	if i, has := r.instance.?; has {
		ic, e3 := strings.clone(i, allocator)
		if e3 != .None {
			delete(store, allocator)
			delete(id, allocator)
			return {}, false
		}
		c.instance = ic
	}
	return c, true
}
