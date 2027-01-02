#+test
package instancepatch

// Expected texts are written out by hand, never produced by the code under test.

import "core:strings"
import "core:testing"
import fp "../flowplan"

@(private = "file")
SOURCE :: `{"format":"noko-local-v1","id":"report","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"{\"id\":\"a\"}"},{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"n"},{"id":"t","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"t"}}]}`

@(private = "file")
TWO_AGENTS :: `{"format":"noko-local-v1","id":"report","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"},{"id":"a","kind":"agent"},{"id":"b","kind":"agent"}],"steps":[{"id":"s","nodeId":"n"},{"id":"t","nodeId":"a"},{"id":"u","nodeId":"b"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"t"}},{"fromStepId":"t","target":{"kind":"local","toStepId":"u"}}]}`

@(private = "file")
settings_of :: proc(t: ^testing.T, document: string) -> Settings {
	s, fault := decode(document, false, context.temp_allocator)
	testing.expect_value(t, fault, Fault.None)
	return s
}

@(private = "file")
compiled :: proc(t: ^testing.T, source: string) -> fp.Plan {
	input := make([]u8, len(source), context.temp_allocator)
	copy(input, source)
	plan, d := fp.compile(input, nil, context.allocator)
	testing.expectf(t, d.code == .None, "compile %v", d.code)
	return plan
}

@(private = "file")
applied_text :: proc(t: ^testing.T, source, document: string) -> (string, Fault) {
	s := settings_of(t, document)
	out, fault := apply_access(transmute([]u8)source, &s, context.temp_allocator)
	return string(out), fault
}

@(private = "file")
READ_ONLY_A :: `{"nodePatches":{"a":{"agentSandbox":"read-only"}}}`

@(test)
access_is_inserted_into_the_agent_record :: proc(t: ^testing.T) {
	out, fault := applied_text(t, SOURCE, READ_ONLY_A)
	testing.expect_value(t, fault, Fault.None)
	// The same text inside the literal is escaped there and stays unchanged.
	want, _ := strings.replace(SOURCE, `{"id":"a","kind":"agent"}`, `{"agentSandbox":"read-only","id":"a","kind":"agent"}`, 1, context.temp_allocator)
	testing.expect_value(t, out, want)
	testing.expect(t, strings.contains(out, `"text":"{\"id\":\"a\"}"`))
	s := settings_of(t, READ_ONLY_A)
	before := compiled(t, SOURCE)
	defer fp.release(&before)
	after := compiled(t, out)
	defer fp.release(&after)
	testing.expect_value(t, check_applied(&before, &after, &s), Fault.None)
	testing.expect_value(t, check_applied(&before, &before, &s), Fault.Not_Applied)
	// Without a sandbox patch the bytes are copied.
	plain, _ := applied_text(t, SOURCE, `{"nodePatches":{"a":{"model":"M"}}}`)
	testing.expect_value(t, plain, SOURCE)
}

@(test)
access_replaces_an_existing_value_once :: proc(t: ^testing.T) {
	source, _ := strings.replace(SOURCE, `{"id":"a","kind":"agent"}`, `{"id":"a","agentSandbox" : "danger-full-access","kind":"agent"}`, 1, context.temp_allocator)
	want, _ := strings.replace(SOURCE, `{"id":"a","kind":"agent"}`, `{"id":"a","agentSandbox" : "read-only","kind":"agent"}`, 1, context.temp_allocator)
	out, fault := applied_text(t, source, READ_ONLY_A)
	testing.expect_value(t, fault, Fault.None)
	testing.expect_value(t, out, want)
	again, _ := applied_text(t, out, READ_ONLY_A)
	testing.expect_value(t, again, want)
}

@(test)
access_reaches_every_layer :: proc(t: ^testing.T) {
	BASE :: `"bases":[{"id":"base","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"},{"id":"a","kind":"agent","agentSandbox":"workspace-write"}],"steps":[{"id":"s","nodeId":"n"},{"id":"t","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"t"}}]}]`
	BASE_PATCHED :: `"bases":[{"id":"base","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"},{"id":"a","kind":"agent","agentSandbox":"read-only"}],"steps":[{"id":"s","nodeId":"n"},{"id":"t","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"t"}}]}]`
	HEAD :: `{"format":"noko-plan-1","id":"report","extends":"base",`
	rows := [?]struct {
		source, want: string,
	} {
		// The level is stated in the root and in the base.
		{HEAD + `"nodes":[{"id":"a","kind":"agent","agentSandbox":"danger-full-access"}],` + BASE + `}`,
		 HEAD + `"nodes":[{"id":"a","kind":"agent","agentSandbox":"read-only"}],` + BASE_PATCHED + `}`},
		// The root is silent, so the base decides the compiled level.
		{HEAD + BASE + `}`, HEAD + BASE_PATCHED + `}`},
	}
	s := settings_of(t, READ_ONLY_A)
	for row in rows {
		out, fault := applied_text(t, row.source, READ_ONLY_A)
		testing.expect_value(t, fault, Fault.None)
		testing.expect_value(t, out, row.want)
		before := compiled(t, row.source)
		after := compiled(t, out)
		testing.expect_value(t, check_applied(&before, &after, &s), Fault.None)
		index, found := fp.find_node(&after, "a")
		testing.expect(t, found)
		view, ok := fp.node(&after, index)
		testing.expect(t, ok && view.access.level == .Read_Only && view.access.source == .Stated)
		fp.release(&before)
		fp.release(&after)
	}
}

@(test)
access_refuses_escapes_and_bad_text :: proc(t: ^testing.T) {
	escaped, _ := strings.replace(SOURCE, `{"id":"a","kind":"agent"}`, `{"\u0069d":"a","kind":"agent"}`, 1, context.temp_allocator)
	_, fault := applied_text(t, escaped, READ_ONLY_A)
	testing.expect_value(t, fault, Fault.Escaped)
	_, fault = applied_text(t, SOURCE[:len(SOURCE) - 5], READ_ONLY_A)
	testing.expect_value(t, fault, Fault.Corrupt)
	// Exactly the largest source has no room for the inserted member.
	HEAD :: `{"nodes":[{"id":"a","kind":"agent"}],"x":"`
	big := make([]u8, MAX_SOURCE, context.allocator)
	defer delete(big)
	for &c in big { c = 'a' }
	copy(big, HEAD)
	copy(big[MAX_SOURCE - 2:], `"}`)
	s := settings_of(t, READ_ONLY_A)
	out, too_large := apply_access(big, &s, context.allocator)
	testing.expect_value(t, too_large, Fault.Too_Large)
	testing.expect(t, out == nil)
}

@(test)
settings_decode_every_field :: proc(t: ^testing.T) {
	document := `{"defaultVariables":{"a":1,"n":null},"nodePatches":{"n":{"effort":"low","executionBackend":"muse-acp-agent","model":" m "}},"workingDirectory":"/synthetic"}`
	s := settings_of(t, document)
	testing.expect_value(t, s.unsupported, Fields{.Default_Variables, .Effort})
	testing.expect_value(t, s.working_directory, "/synthetic")
	testing.expect_value(t, s.count, 1)
	testing.expect_value(t, s.nodes[0], Node_Setting{id = "n", backend = "muse-acp-agent", model = "m", effort = "low"})
	testing.expect_value(t, settings_of(t, `{"defaultVariables":{}}`).unsupported, Fields{})
	testing.expect_value(t, settings_of(t, `{"environmentResolution":{}}`).unsupported, Fields{.Environment_Resolution})
	other := settings_of(t, `{"environmentFilePath":"/e","nodePatches":{"a":{"executionBackend":"cursor-cli-agent","sandbox":{}}}}`)
	testing.expect_value(t, other.unsupported, Fields{.Environment_File_Path, .Execution_Backend, .Sandbox})
	environment, fault := decode("", true, context.temp_allocator)
	testing.expect_value(t, fault, Fault.None)
	testing.expect_value(t, environment.unsupported, Fields{.Environment_Variables})
}

@(test)
settings_refuse_malformed_documents :: proc(t: ^testing.T) {
	for document in ([]string{
		`[]`,
		`{"nodePatches":"x"}`,
		`{"nodePatches":{"a":{"model":1}}}`,
		`{"nodePatches":{"a":{"model":"  "}}}`,
		`{"nodePatches":{"a":{"agentSandbox":"no-tools"}}}`,
		`{"other":1}`,
	}) {
		_, fault := decode(document, false, context.temp_allocator)
		testing.expectf(t, fault == .Corrupt, "%s gave %v", document, fault)
	}
}

@(test)
nodes_must_be_agents_of_the_plan :: proc(t: ^testing.T) {
	plan := compiled(t, SOURCE)
	defer fp.release(&plan)
	rows := [?]struct {
		document: string,
		want:     Fault,
	} {
		{`{"nodePatches":{"z":{}}}`, .Unknown_Node},
		{`{"nodePatches":{"n":{}}}`, .Not_Agent},
		{`{"nodePatches":{"a":{}}}`, .None},
	}
	for row in rows {
		s := settings_of(t, row.document)
		testing.expect_value(t, check_nodes(&plan, &s), row.want)
	}
}

@(test)
resolve_needs_one_answer_for_every_agent :: proc(t: ^testing.T) {
	plan := compiled(t, TWO_AGENTS)
	defer fp.release(&plan)
	legacy :: proc(model: string) -> Offer { return {"claude-code-agent", model, .Legacy_Claude} }
	codex := Offer{"codex-agent", "M", .Medium_Profile}
	agy := Offer{"antigravity-agent", "M", .Plain_Profile}
	A_MODEL :: `{"nodePatches":{"a":{"model":"M"}}}`
	BOTH_MODEL :: `{"nodePatches":{"a":{"model":"M"},"b":{"model":"M"}}}`
	A_EFFORT :: `{"nodePatches":{"a":{"effort":"medium"}}}`
	BOTH_EFFORT :: `{"nodePatches":{"a":{"effort":"medium"},"b":{"effort":"medium"}}}`
	rows := [?]struct {
		offer:    Offer,
		document: string,
		want:     Choice,
		fault:    Fault,
	} {
		{legacy(""), "", {"", false}, .None},
		{legacy(""), A_MODEL, {}, .Model_Conflict},
		{legacy(""), BOTH_MODEL, {"M", false}, .None},
		{legacy("M"), A_MODEL, {"M", false}, .None},
		{legacy("X"), BOTH_MODEL, {}, .Model_Conflict},
		{legacy("M"), BOTH_EFFORT, {"M", true}, .None},
		{legacy(""), BOTH_EFFORT, {}, .Effort_Needs_Model},
		{legacy("M"), A_EFFORT, {}, .Effort_Conflict},
		{codex, A_EFFORT, {"M", true}, .None},
		{agy, A_EFFORT, {}, .Effort_Conflict},
		{legacy("M"), `{"nodePatches":{"a":{"executionBackend":"codex-agent"}}}`, {}, .Backend_Conflict},
	}
	for row, i in rows {
		s := settings_of(t, row.document)
		got, fault := resolve(&plan, &s, row.offer)
		testing.expectf(t, fault == row.fault && got == row.want, "row %d: %v %v", i, got, fault)
	}
}
