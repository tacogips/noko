#+test
package webeditor

import "core:mem"
import "core:strings"
import "core:testing"

DOC :: `{"format":"noko-local-v1","id":"w","entryStepId":"a","nodes":[{"id":"n","kind":"literal","te\u0078t":"lef\u0074"}],"steps":[],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b","equals":"right"}}]}`

@(test)
routes_match_only_the_exact_method_and_path :: proc(t: ^testing.T) {
	step := match("GET", "/api/v1/workflow-editor/runs/s1/steps/e1")
	testing.expect(t, step.op == .Step_Evidence && text(&step.a) == "s1" && text(&step.b) == "e1")
	made := match("POST", "/api/v1/workflows/sources/demo/editable-copy")
	testing.expect(t, made.op == .Editable_Copy && text(&made.a) == "demo")
	for target in ([]string{
		"/api/v1/workflow-editor/runs/s1?x=1",
		"/api/v1/workflow-editor/runs/s1/",
		"/api/v1/workflow-editor/runs/%73",
		"/api/v1/workflow-editor/runs/s1/steps/e1/x",
		"/api/v1/workflow-editor/launches/a.b",
		"/api/v1/workflow-editor/generations/1",
	}) {
		testing.expectf(t, match("GET", target).op == .None, "matched %v", target)
	}
	testing.expect(t, match("HEAD", "/api/v1/workflow-editor/runs/s1").op == .None)
	testing.expect(t, match("GET", "/api/v1/workflow-editor/definition").op == .None)
}

@(test)
requests_are_strict_flat_objects :: proc(t: ^testing.T) {
	allowed := Fields{.Source_Id, .View, .Choice, .Restore}
	good := `{"sourceId":"demo","vi\u0065w":"copy","choice":1}`
	request, ok := decode_request(transmute([]u8)string(good), allowed, {.Source_Id, .View})
	testing.expect(t, ok && text(&request.view) == "copy" && request.choice == 1)
	bad := []string {
		`{"sourceId":"a","source\u0049d":"a","view":"copy"}`,
		`{"sourceId":"a","view":null}`,
		`{"sourceId":"a","view":"copy","extra":"x"}`,
		`{"sourceId":"a","view":"copy","restore":false}`,
		`{"sourceId":"a","view":"copy","choice":2}`,
		`{"sourceId":"a","view":"copy","choice":10}`,
		`{"sourceId":"a","view":"copy",}`,
		`{"sourceId":"a","view":"copy"}{}`,
		`{"sourceId":"a"}`,
		`[]`,
		"{\"sourceId\":\"\xff\",\"view\":\"copy\"}",
	}
	for body in bad {
		_, accepted := decode_request(transmute([]u8)body, allowed, {.Source_Id, .View})
		testing.expectf(t, !accepted, "accepted %v", body)
	}
}

@(test)
bounds_and_changes_refuse_before_effects :: proc(t: ^testing.T) {
	testing.expect(t, fits(0, 0, 0) && fits(9, 1, 10) && !fits(10, 1, 10) && !fits(11, 0, 10))
	testing.expect(t, fits(max(u64) - 1, 1, max(u64)) && !fits(max(u64), 1, max(u64)))
	choice, counter, status := plan_change(0, 3, {kind = .Choose, choice = 1})
	testing.expect(t, choice == 1 && counter == 4 && status == .Ok)
	_, _, same := plan_change(0, 3, {kind = .Restore})
	_, _, full := plan_change(0, max(u64), {kind = .Choose, choice = 1})
	testing.expect(t, same == .Invalid && full == .Conflict)
	testing.expect(t, guard_edit("r", "r", "a", "b") == .Conflict && guard_edit("q", "r", "a", "a") == .Conflict)
	grant := Grant{profile = "p"}
	testing.expect(t, admit_request(grant, "", true, false) == .Conflict)
	testing.expect(t, admit_request(grant, "p", false, false) == .Unavailable)
	testing.expect(t, admit_request(grant, "p", true, true) == .Denied)
}

@(test)
tokens_are_replaced_and_restored_byte_for_byte :: proc(t: ^testing.T) {
	base := transmute([]u8)string(DOC)
	changed, ok := rewrite(base, base, "n", "a", 1, context.allocator)
	defer delete(changed)
	testing.expect(t, ok && string(changed) != DOC)
	_, token, found := node_span(changed, "n")
	testing.expect(t, found && string(changed[token.lo:token.hi]) == `"right"`)
	restored, again := rewrite(base, changed, "n", "a", 0, context.allocator)
	defer delete(restored)
	testing.expect(t, again && string(restored) == DOC)
	testing.expect(t, root_id_is(base, "w") && !root_id_is(base, "n"))
	derivations_tell_refused_storage_from_other_bytes(t, base, changed)
}

// Fails the fail_at-th allocation, counted from one, and counts what is live.
@(private = "file")
Refusing :: struct {
	fail_at, attempts, live: int,
}

@(private = "file")
refusing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int,
	location := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Refusing)(data)
	inner := context.allocator
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		f.attempts += 1
		if f.attempts == f.fail_at {return nil, .Out_Of_Memory}
		out, err := inner.procedure(inner.data, mode, size, alignment, old_memory, old_size, location)
		if err == nil && raw_data(out) != nil {f.live += 1}
		return out, err
	case .Free:
		if old_memory != nil {f.live -= 1}
		return inner.procedure(inner.data, mode, size, alignment, old_memory, old_size, location)
	}
	return nil, .Mode_Not_Implemented
}

// base is DOC and changed is DOC with the second choice.
@(private = "file")
derivations_tell_refused_storage_from_other_bytes :: proc(t: ^testing.T, base, changed: []u8) {
	graph := new(Graph)
	defer free(graph)
	graph.count = 1
	graph.steps[0] = {id = "a", node = "n", kind = .Literal, succ = .Branch, text = "left", equals = "right"}

	// The copy of base, then one splice per choice that is tried.
	Valid :: struct {
		current:     []u8,
		allocations: int,
	}
	for valid in ([]Valid{{base, 2}, {changed, 3}}) {
		for fail_at in 1 ..= valid.allocations + 1 {
			f := Refusing{fail_at = fail_at}
			got := derivation(graph, base, valid.current, mem.Allocator{refusing_proc, &f})
			want := Derivation.Unavailable if fail_at <= valid.allocations else .Match
			testing.expectf(t, got == want && f.live == 0, "refusal %d: %v, %d live", fail_at, got, f.live)
			testing.expect_value(t, f.attempts, min(fail_at, valid.allocations))
		}
		testing.expect(t, derived_from(graph, base, valid.current, context.allocator))
	}
	f := Refusing{fail_at = 1}
	testing.expect(t, !derived_from(graph, base, base, mem.Allocator{refusing_proc, &f}) && f.live == 0)

	// A space outside the token, and a document without the node.
	spaced, spaced_made := strings.replace(string(changed), `"entryStepId":"a",`, `"entryStepId":"a", `, 1)
	defer delete(spaced)
	absent, absent_made := strings.replace(string(base), `"id":"n"`, `"id":"m"`, 1)
	defer delete(absent)
	testing.expect(t, spaced_made && absent_made)
	for other in ([]string{spaced, absent}) {
		testing.expect_value(t, derivation(graph, base, transmute([]u8)other, context.allocator), Derivation.Mismatch)
		testing.expect(t, !derived_from(graph, base, transmute([]u8)other, context.allocator))
	}
}

@(test)
records_round_trip_and_reject_damage :: proc(t: ^testing.T) {
	record := Record{device = 1, inode = 2, counter = max(u64), profile = "p", source = "s", base = transmute([]u8)string("ab"), current = transmute([]u8)string("cd")}
	data, ok := encode_record(record, context.allocator)
	defer delete(data)
	testing.expect(t, ok)
	back, good := decode_record(data)
	testing.expect(t, good && back.counter == max(u64) && back.source == "s" && string(back.current) == "cd")
	_, short := decode_record(data[:len(data) - 1])
	testing.expect(t, !short)
}

@(test)
jobs_are_bounded_owned_and_frozen :: proc(t: ^testing.T) {
	r := new(Registry)
	defer free(r)
	registry_init(r, 7, 2)
	token :: proc(c: u8) -> (out: Token) {
		for &b in out {b = c}
		return out
	}
	a, first := reserve(r, token('a'), token('b'), "s", "w", {})
	b, second := reserve(r, token('c'), token('d'), "s", "w", {})
	_, third := reserve(r, token('e'), token('f'), "s", "w", {})
	testing.expect(t, first == .Accepted && second == .Accepted && third == .Unavailable && r.count == 2)
	one, issued := issue(r, a, token('1'), "x", "n")
	other, also := issue(r, b, token('2'), "x", "n")
	testing.expect(t, issued && also)
	testing.expect(t, !settle(r, {8, one.slot, one.serial}, true, true))
	testing.expect(t, !cancel(r, 8, token('b')) && cancel(r, 7, token('b')))
	testing.expect(t, !settle(r, one, true, true) && !cancel(r, 7, token('b')))
	testing.expect(t, r.sessions[a].state == .Cancelled && r.sessions[b].state == .Running)
	testing.expect(t, settle(r, other, true, true) && !settle(r, other, false, false))
	testing.expect(t, r.sessions[b].state == .Succeeded)
}
