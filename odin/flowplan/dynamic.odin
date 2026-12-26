package flowplan

// The dynamic form of a fan-out declaration (noko-plan-2,
// docs/migration/noko-dynamic-fanout.md section 4): `itemsFrom` instead of
// `items`. Its closed schema, lowering, writer rule, admission and accessor.

import "core:strings"
import ss "../statestep"

MAX_ITEMS_POINTER :: 1024
MAX_POINTER_SEGMENTS :: 64

// What a dynamic edge reads. pointer borrows the plan.
Items_Source :: struct {
	dynamic_items: bool,
	pointer:       string,
}

items_source :: proc(p: ^Plan, i: Edge_Index) -> (Items_Source, bool) {
	b := backing(p)
	if b == nil || u32(i) >= b.graph.n_edges {return {}, false}
	e := &b.graph.edges[i]
	if !e.dynamic_items {return {}, true}
	return {true, material(b.pool, e.pointer)}, true
}

@(private)
Write_Ownership :: enum u8 {Unstated, Read_Only, Shared_Workspace}

// RFC 6901: empty, or segments introduced by '/', with '~' only as "~0" or "~1".
@(private)
valid_items_pointer :: proc(value: string) -> bool {
	if len(value) > MAX_ITEMS_POINTER || strings.contains(value, "\x00") {return false}
	if len(value) > 0 && value[0] != '/' {return false}
	segments := 0
	for i := 0; i < len(value); i += 1 {
		switch value[i] {
		case '/':
			segments += 1
		case '~':
			if i + 1 >= len(value) || value[i + 1] != '0' && value[i + 1] != '1' {return false}
		}
	}
	return segments <= MAX_POINTER_SEGMENTS
}

@(private)
schema_dynamic :: proc(s: ^Schema, decl: u32) -> bool {
	f: Fields
	if !fields(s, decl, {"itemsFrom", "concurrency", "writeOwnership"}, 1, &f) {return false}
	// Copied out before f is used again for the ownership object.
	from, concurrency, ownership := f.values[0], f.values[1], f.values[2]
	if s.tape[from].kind != .Text {return reject(s, from, .Wrong_Type)}
	if !valid_items_pointer(decoded(s, from)) {return reject(s, from, .Invalid_Value)}
	if concurrency != 0 && !positive(s, concurrency, 2) {return false}
	if ownership == 0 {return true}
	if !fields(s, ownership, {"mode"}, 1, &f) {return false}
	return choice(s, f.values[0], {"read-only", "shared-workspace"})
}

// Lowers a checked declaration onto its edge. Token zero is the root object, so
// every optional token is tested before use.
@(private)
dynamic_edge :: proc(s: ^Schema, edge: ^Graph_Edge, decl: u32) {
	edge.dynamic_items = true
	edge.pointer = token_span(s.tape[lookup_member(s, decl, "itemsFrom")])
	edge.concurrency = 1
	if c := lookup_member(s, decl, "concurrency"); c != 0 {edge.concurrency = validated_uint(s, c)}
	if own := lookup_member(s, decl, "writeOwnership"); own != 0 {
		mode := lookup_member(s, own, "mode")
		edge.ownership = .Read_Only if decoded(s, mode) == "read-only" else .Shared_Workspace
	}
}

// A worker that can write (a command, a call, a plugin, or an agent above
// read-only) must not be declared read-only, and two of them need an explicit
// shared workspace. A records step that writes is refused under a read-only
// declaration, but two may run at once: its host locks per collection. A
// container mounts no host directory and a git step is never a worker.
// Static waves are not touched. Checked after inheritance with the effective level.
@(private)
check_dynamic :: proc(b: ^Backing) -> Diagnostic {
	g := &b.graph
	for &e in g.edges[:g.n_edges] {
		if !e.dynamic_items {continue}
		node := g.steps[e.destination].node
		kind := g.nodes[node].kind
		writes := kind == .Command || kind == .Workflow || kind == .Plugin ||
			kind == .Agent && b.access[node].level > .Read_Only
		if kind == .Records && e.ownership == .Read_Only {
			r := b.records[node]
			if ss.effect_of(ss.Op(r.op), r.load) != .Read {
				return {code = .Invalid_Policy, phase = .Graph, at = b.steps[e.source].at}
			}
		}
		if writes && (e.ownership == .Read_Only || e.concurrency > 1 && e.ownership == .Unstated) {
			return {code = .Invalid_Policy, phase = .Graph, at = b.steps[e.source].at}
		}
	}
	return {}
}

@(private)
admit_dynamic :: proc(b: ^Backing, caps: Capabilities) -> Diagnostic {
	if caps.dynamic_items {return {}}
	g := &b.graph
	for st, i in g.steps[:g.n_steps] {
		if st.route == .Fanout && g.edges[st.first].dynamic_items {
			return {code = .Denied, denial = .Dynamic_Items, phase = .Admission, at = b.steps[i].at}
		}
	}
	return {}
}
