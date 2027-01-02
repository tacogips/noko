#+test
package flowplan

import "core:strings"
import "core:testing"

@(private = "file")
HEAD :: `{"format":"noko-plan-2","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"hi"},{"id":"w","kind":"workflow"`
@(private = "file")
TAIL :: `}],"steps":[{"id":"s","nodeId":"s"},{"id":"w","nodeId":"w"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"w"}}]}`

// A literal step followed by a workflow node with the given members.
@(private = "file")
call_source :: proc(member: string) -> string {
	return strings.concatenate({HEAD, member, TAIL}, context.temp_allocator)
}

@(private = "file")
diagnose :: proc(source: string) -> Diagnostic {
	plan, d := compile(transmute([]u8)source, nil, context.allocator)
	if d.code == .None {release(&plan)}
	return d
}

@(test)
workflow_nodes_are_closed :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	Good :: struct {member: string, input_as: Call_Input, parameter: string}
	good := [?]Good{
		{`{"id":"c"}`, .Object, ""},
		{`{"id":"c","inputAs":"object"}`, .Object, ""},
		{`{"id":"c","inputAs":"none"}`, .None, ""},
		{`{"id":"c","inputAs":"text","parameter":"p"}`, .Text, "p"},
	}
	for row in good {
		source := call_source(strings.concatenate({`,"workflow":`, row.member}, context.temp_allocator))
		plan, d := compile(transmute([]u8)source, nil, context.allocator)
		if !testing.expectf(t, d.code == .None, "%s: %v", row.member, d.code) {continue}
		view, ok := workflow(&plan, 1)
		testing.expect(t, ok && view.id == "c" && view.input_as == row.input_as && view.parameter == row.parameter)
		_, other := workflow(&plan, 0)
		testing.expect(t, !other)
		release(&plan)
	}

	// at is the byte of the named mark in the workflow object; "}" is its end.
	Bad :: struct {member: string, code: Code, mark: string}
	bad := [?]Bad{
		{`{}`, .Missing_Field, "}"},
		{`{"id":"a b"}`, .Invalid_Id, `"a b"`},
		{`{"id":"c","inputAs":"map"}`, .Unsupported, `"map"`},
		{`{"id":"c","inputAs":1}`, .Wrong_Type, `1`},
		{`{"id":"c","parameter":"p"}`, .Unsupported, `"parameter"`},
		{`{"id":"c","inputAs":"none","parameter":"p"}`, .Unsupported, `"parameter"`},
		{`{"id":"c","inputAs":"text"}`, .Missing_Field, "}"},
		{`{"id":"c","inputAs":"text","parameter":""}`, .Invalid_Id, `""`},
	}
	for row in bad {
		member := strings.concatenate({`,"workflow":`, row.member}, context.temp_allocator)
		source := call_source(member)
		d := diagnose(source)
		object := len(HEAD) + len(`,"workflow":`)
		at := object + len(row.member) - 1 if row.mark == "}" else object + strings.index(row.member, row.mark)
		testing.expectf(t, d.code == row.code && d.at.offset == u32(at), "%s: %v at %d, want %v at %d",
			row.member, d.code, d.at.offset, row.code, at)
	}
	for member in ([?]string{``, `,"workflow":"c"`, `,"workflow":{"id":"c","extra":1}`,
		`,"workflow":{"id":"c"},"text":"x"`}) {
		testing.expectf(t, diagnose(call_source(member)).code != .None, "accepted %s", member)
	}
	// The kind exists only in noko-plan-2.
	older, _ := strings.replace(call_source(`,"workflow":{"id":"c"}`), "noko-plan-2", "noko-plan-1", 1, context.temp_allocator)
	testing.expect(t, diagnose(older).code != .None)
}

@(test)
declared_parameters_cover_every_layer :: proc(t: ^testing.T) {
	source := `{"format":"noko-plan-2","id":"root","extends":"base","parameters":[{"name":"b","type":"text"},{"name":"c","type":"text","default":"x"}],"bases":[{"id":"base","entryStepId":"s","parameters":[{"name":"a","type":"text"}],"nodes":[{"id":"s","kind":"literal","text":"hi"}],"steps":[{"id":"s","nodeId":"s"}]}]}`
	rows: [64]Parameter_Name
	n, code := declared_parameters(transmute([]u8)source, &rows, context.allocator)
	testing.expect_value(t, code, Code.None)
	if !testing.expect_value(t, n, 3) {return}
	seen: bit_set[0 ..< 3]
	for &row in rows[:n] {
		switch string(row.text[:row.n]) {
		case "a": seen += {0}; testing.expect(t, row.required)
		case "b": seen += {1}; testing.expect(t, row.required)
		case "c": seen += {2}; testing.expect(t, !row.required)
		}
	}
	testing.expect_value(t, seen, bit_set[0 ..< 3]{0, 1, 2})
	_, empty := declared_parameters(nil, &rows, context.allocator)
	testing.expect_value(t, empty, Code.Invalid_Json)
	_, broken := declared_parameters(transmute([]u8)string("{"), &rows, context.allocator)
	testing.expect_value(t, broken, Code.Invalid_Json)
}

@(test)
a_called_workflow_counts_as_a_writer :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	wave :: proc(decl: string) -> Code {
		source := strings.concatenate({`{"format":"noko-plan-2","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"hi"},{"id":"w","kind":"workflow","workflow":{"id":"c"}},{"id":"j","kind":"pass"}],"steps":[{"id":"s","nodeId":"s"},{"id":"w","nodeId":"w"},{"id":"j","nodeId":"j"}],"transitions":[{"fromStepId":"s","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":`,
			decl, `}}]}`}, context.temp_allocator)
		return diagnose(source).code
	}
	testing.expect_value(t, wave(`{"itemsFrom":"","concurrency":1}`), Code.None)
	testing.expect(t, wave(`{"itemsFrom":"","concurrency":2}`) != .None)
	testing.expect_value(t, wave(`{"itemsFrom":"","concurrency":2,"writeOwnership":{"mode":"shared-workspace"}}`), Code.None)
	testing.expect(t, wave(`{"itemsFrom":"","concurrency":1,"writeOwnership":{"mode":"read-only"}}`) != .None)
}

@(test)
calls_need_the_capability :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	source := call_source(`,"workflow":{"id":"c"}`)
	plan, d := compile(transmute([]u8)source, nil, context.allocator)
	if !testing.expect_value(t, d.code, Code.None) {return}
	defer release(&plan)
	denied := admit(&plan, {roles = {.Compute}, agent = true, command = true})
	testing.expect(t, denied.code == .Denied && denied.denial == .Kind)
	testing.expect_value(t, admit(&plan, {roles = {.Compute}, kinds = {.Workflow}}).code, Code.None)
}
