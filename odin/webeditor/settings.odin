package webeditor

// Graph facts, the only editable setting, guarded edits and revisions.

import "core:crypto/sha2"
import "core:mem"

STEPS_MAX :: 128

Kind :: enum u8 {
	Literal,
	Pass,
	Fail,
}

Successor :: enum u8 {
	Finish,
	Local,
	Branch,
}

// Strings borrow the plan the host compiled.
Graph_Step :: struct {
	id, node:     string,
	kind:         Kind,
	succ:         Successor,
	a, b:         int, // Local: a. Branch: a when equal, b otherwise
	text, equals: string,
}

Graph :: struct {
	workflow: string,
	entry:    int,
	count:    int,
	steps:    [STEPS_MAX]Graph_Step,
}

// A literal node used by exactly one step, and that step branches. The two
// choices are the original literal and the equality value.
editable :: proc(g: ^Graph, node: string) -> (step: int, ok: bool) {
	uses := 0
	for i in 0 ..< g.count {
		if g.steps[i].node == node {
			uses += 1
			step = i
		}
	}
	if uses != 1 {return 0, false}
	s := &g.steps[step]
	ok = s.kind == .Literal && s.succ == .Branch && public_id(s.text) && public_id(s.equals) && s.text != s.equals
	return step, ok
}

// Which immutable base choice the current literal is.
choice_of :: proc(base: ^Graph, step: int, current: string) -> (int, bool) {
	if current == base.steps[step].text {return 0, true}
	if current == base.steps[step].equals {return 1, true}
	return 0, false
}

Change_Kind :: enum u8 {
	Read,
	Choose,
	Restore,
}

Change :: struct {
	kind:   Change_Kind,
	choice: int,
}

guard_edit :: proc(expected_revision, revision, expected_asset, asset: string) -> Status {
	if expected_revision != revision {return .Conflict}
	if expected_asset != asset {return .Conflict}
	return .Ok
}

// No-ops and counter overflow are refused. Restore also advances the counter.
plan_change :: proc(current: int, counter: u64, change: Change) -> (choice: int, advanced: u64, status: Status) {
	choice = current
	switch change.kind {
	case .Read: return current, counter, .Ok
	case .Choose: choice = change.choice
	case .Restore: choice = 0
	}
	if choice < 0 || choice > 1 || choice == current {return current, counter, .Invalid}
	if !fits(counter, 1, max(u64)) {return current, counter, .Conflict}
	return choice, counter + 1, .Ok
}

Publication :: enum u8 {
	Staging_Failed, // nothing became visible
	Unsynced, // visible, durability unknown
	Durable,
}

publication_status :: proc(p: Publication) -> (status: Status, visible: bool) {
	switch p {
	case .Staging_Failed: return .Unavailable, false
	case .Unsynced: return .Uncertain, true
	case .Durable: return .Ok, true
	}
	return .Unavailable, false
}

@(private)
splice :: proc(doc: []u8, span: Span, token: []u8, allocator: mem.Allocator) -> ([]u8, bool) {
	size := len(doc) - (span.hi - span.lo) + len(token)
	out, err := make([]u8, size, allocator)
	if err != nil {return nil, false}
	n := copy(out, doc[:span.lo])
	n += copy(out[n:], token)
	copy(out[n:], doc[span.hi:])
	return out, true
}

// The token of current that a choice replaces, and the base token it takes.
@(private)
choice_spans :: proc(base, current: []u8, node, step: string, choice: int) -> (target, token: Span, ok: bool) {
	_, original, has_original := node_span(base, node)
	_, found, has_target := node_span(current, node)
	if !has_original || !has_target {return}
	token = original
	if choice == 1 {token = equals_span(base, step) or_return}
	return found, token, true
}

// Replace one node's text token in current with an immutable base token.
rewrite :: proc(base, current: []u8, node, step: string, choice: int, allocator: mem.Allocator) -> ([]u8, bool) {
	target, token, found := choice_spans(base, current, node, step, choice)
	if !found {return nil, false}
	return splice(current, target, base[token.lo:token.hi], allocator)
}

// What `derivation` established. The zero value is not a match.
Derivation :: enum u8 {
	Unavailable, // storage was refused, so nothing is known about current
	Mismatch,
	Match,
}

// Match when current is base with only editable tokens replaced by base
// choices. Every copy made here is released before the return.
derivation :: proc(base_graph: ^Graph, base, current: []u8, allocator: mem.Allocator) -> Derivation {
	expected, err := make([]u8, len(base), allocator)
	if err != nil {return .Unavailable}
	copy(expected, base)
	defer delete(expected, allocator)
	for i in 0 ..< base_graph.count {
		node := base_graph.steps[i].node
		step, ok := editable(base_graph, node)
		if !ok || step != i {continue}
		_, token, found := node_span(current, node)
		if !found {return .Mismatch}
		for choice in 0 ..= 1 {
			target, replacement, located := choice_spans(base, expected, node, base_graph.steps[i].id, choice)
			if !located {return .Mismatch}
			candidate, built := splice(expected, target, base[replacement.lo:replacement.hi], allocator)
			if !built {return .Unavailable}
			_, chosen, has := node_span(candidate, node)
			if has && string(candidate[chosen.lo:chosen.hi]) == string(current[token.lo:token.hi]) {
				delete(expected, allocator)
				expected = candidate
				break
			}
			delete(candidate, allocator)
		}
	}
	return .Match if string(expected) == string(current) else .Mismatch
}

// For a caller that need not tell a refused allocation from a mismatch.
derived_from :: proc(base_graph: ^Graph, base, current: []u8, allocator: mem.Allocator) -> bool {
	return derivation(base_graph, base, current, allocator) == .Match
}

Revision :: [REVISION_LEN]u8

// Lowercase SHA-256 over length-delimited parts.
@(private)
digest :: proc(parts: []string) -> (out: Revision) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	for part in parts {
		size := u64_bytes(u64(len(part)))
		sha2.update(&ctx, size[:])
		sha2.update(&ctx, transmute([]u8)part)
	}
	sum: [32]u8
	sha2.final(&ctx, sum[:])
	digits := "0123456789abcdef"
	for value, i in sum {
		out[2 * i] = digits[value >> 4]
		out[2 * i + 1] = digits[value & 15]
	}
	return out
}

source_revision :: proc(profile, source: string, base: []u8) -> Revision {
	return digest({"source", profile, source, string(base)})
}

copy_revision :: proc(profile, source: string, base: []u8, counter: u64, current: []u8) -> Revision {
	origin := source_revision(profile, source, base)
	number := u64_bytes(counter)
	return digest({"copy", string(origin[:]), string(number[:]), string(current)})
}

asset_revision :: proc(node: string, object: []u8) -> Revision {
	return digest({"asset", node, string(object)})
}
