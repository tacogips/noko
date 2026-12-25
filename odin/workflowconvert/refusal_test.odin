#+test
package workflowconvert

import "core:fmt"
import "core:mem/virtual"
import "core:strings"
import "core:testing"

@(private = "file")
NODE :: `"nodes":[{"id":"n","kind":"agent","prompt":"P"}]`

// One agent node with extra members on the workflow or on the node.
@(private = "file")
workflow :: proc(extra: string) -> string {
	return join(context.temp_allocator, `{"id":"w",`, extra, `,`, NODE, `}`)
}

@(private = "file")
node :: proc(extra: string) -> string {
	return join(context.temp_allocator, `{"id":"w","nodes":[{"id":"n","kind":"agent","prompt":"P",`, extra, `}]}`)
}

// Step s uses node n and has the given transitions, step t follows.
@(private = "file")
steps :: proc(transitions: string, s_extra := "", t_transitions := "") -> string {
	return join(context.temp_allocator, `{"id":"w",`, NODE, `,"steps":[{"id":"s","nodeId":"n",`, s_extra,
		`"transitions":[`, transitions, `]},{"id":"t","nodeId":"n","transitions":[`, t_transitions, `]}]}`)
}

@(private = "file")
Case :: struct {
	code:             Code,
	where_, field:    string,
	document:         string,
	unsupported:      bool,
}

@(test)
each_refusal_has_its_name :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	long := strings.repeat("x", 4088, context.temp_allocator)
	cases := []Case{
		{.Environment, "workflow", "requiredEnvironment", workflow(`"requiredEnvironment":["X"]`), false},
		{.Memory, "workflow", "memories", workflow(`"memories":[{"id":"m"}]`), false},
		{.Loop, "workflow", "loop", workflow(`"loop":{"a":1}`), false},
		{.Handover, "workflow", "handover", workflow(`"handover":{"a":1}`), false},
		{.Trigger_Defaults, "workflow", "triggerDefaults", workflow(`"triggerDefaults":{"a":1}`), false},
		{.Admission, "workflow", "admission", workflow(`"admission":{"a":1}`), false},
		{.Autonomous_Task, "workflow", "defaults.conflictZones", workflow(`"defaults":{"conflictZones":["z"]}`), false},
		{.Retry, "node n", "retry", node(`"retry":{"a":1}`), false},
		{.Input_Filter, "node n", "inputFilters", node(`"inputFilters":[1]`), false},
		{.Prompt_Variant, "step s", "stepFile", steps(`{"toStepId":"t"}`, `"stepFile":"x",`), false},
		{.Shared_Node, "node n", "nodeRef", node(`"nodeRef":"x"`), false},
		{.Step_Kind, "node n", "kind", `{"id":"w","nodes":[{"id":"n","kind":"command"}]}`, false},
		{.Output_Contract, "node n", "jsonSchemaFrom", node(`"jsonSchemaFrom":"x"`), false},
		{.Tool_Policy, "node n", "toolPolicy", node(`"toolPolicy":{"a":1}`), false},
		{.Sandbox, "node n", "agentSandbox", node(`"agentSandbox":"nope"`), false},
		{.Session_Reuse, "node n", "sessionPolicy.mode", node(`"sessionPolicy":{"mode":"reuse"}`), false},
		{.Placement, "node n", "placement", node(`"placement":"remote"`), false},
		{.Advisory_Failure, "step s", "failurePolicy", steps(`{"toStepId":"t"}`, `"failurePolicy":"advisory",`), false},
		{.File_Unreadable, "node n", "nodeFile", `{"id":"w","nodes":[{"id":"n","nodeFile":"../x.json"}]}`, false},
		{.Invalid_Json, "document", "", `{`, false},
		{.Prompt_Not_Text, "node n", "prompt", `{"id":"w","nodes":[{"id":"n","kind":"agent","prompt":"a\u0000b"}]}`, false},
		{.Yaml_Or_Toml, "document", "", ``, true},
		{.Invalid_Field, "workflow", "entryStepId", workflow(`"entryStepId":5`), false},
		{.Unknown_Field, "workflow", "bogus", workflow(`"bogus":1`), false},
		{.Missing_Reference, "workflow", "entryStepId", workflow(`"entryStepId":"zz"`), false},
		{.Duplicate_Id, "node n", "id", `{"id":"w","nodes":[{"id":"n","kind":"agent","prompt":"P"},{"id":"n","kind":"agent","prompt":"Q"}]}`, false},
		{.Inheritance, "workflow", "extends", workflow(`"extends":"none"`), false},
		{.Prompt_Missing, "step n", "prompt", `{"id":"w","nodes":[{"id":"n","kind":"agent"}]}`, false},
		{.Prompt_Placeholder, "node n", "prompt", `{"id":"w","nodes":[{"id":"n","kind":"agent","prompt":"{{zz}}"}]}`, false},
		{.Prompt_Too_Long, "step n", "prompt",
			join(context.temp_allocator, `{"id":"w","nodes":[{"id":"n","kind":"agent","prompt":"`, long, `"}]}`), false},
		{.Branch, "step s", "transitions", steps(`{"toStepId":"t"},{"toStepId":"t"}`), false},
		{.Branch, "step s", "label", steps(`{"toStepId":"t","label":"needs-work"}`), false},
		{.Branch, "step s", "condition", steps(`{"toStepId":"t","condition":"ok"}`), false},
		{.Fan_Out, "step s", "fanout", steps(`{"toStepId":"t","fanout":{"joinStepId":"t"}}`), false},
		{.Other_Workflow, "step s", "toWorkflowId", steps(`{"toStepId":"t","toWorkflowId":"o"}`), false},
		{.Dynamic_Workflow, "step s", "dynamicWorkflow", steps(`{"toStepId":"t","dynamicWorkflow":{"a":1}}`), false},
		{.Loop, "step s", "transitions", steps(`{"toStepId":"t"}`, "", `{"toStepId":"s"}`), false},
	}
	for c in cases {
		source := Source{name = "/w", bundle = true, unsupported = c.unsupported}
		results := run_table(t, &arena, {source}, {{0, "", c.document}})
		if !testing.expect_value(t, len(results), 1) {
			continue
		}
		testing.expect(t, has(results[0].refusals, c.code, c.where_, c.field), code_name(c.code))
		testing.expect_value(t, len(results[0].bytes), 0)
	}
}

@(test)
all_reasons_are_listed :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	result := run_one(t, &arena, `{"id":"w","memories":[{"id":"m"}],"nodes":[{"id":"n","kind":"agent","prompt":"P"},` +
		`{"id":"c","kind":"command"}],"steps":[{"id":"s","nodeId":"n","transitions":[{"toStepId":"c"},{"toStepId":"c"}]},` +
		`{"id":"c","nodeId":"c"}]}`)
	testing.expect(t, has(result.refusals, .Memory, "workflow", "memories"))
	testing.expect(t, has(result.refusals, .Step_Kind, "node c", "kind"))
	testing.expect(t, has(result.refusals, .Branch, "step s", "transitions"))
	testing.expect_value(t, len(result.bytes), 0)
}

@(test)
unknown_keys_are_refused_everywhere :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	Extra :: struct {
		where_, field, definition, payload: string,
	}
	file_node :: `{"id":"w","nodes":[{"id":"n","nodeFile":"n.json"}]}`
	plain :: `{"prompt":"P"}`
	for c in ([]Extra{
		{"workflow", "zz", workflow(`"zz":1`), plain},
		{"workflow", "prompts.zz", workflow(`"prompts":{"zz":1}`), plain},
		{"workflow", "defaults.zz", workflow(`"defaults":{"zz":1}`), plain},
		{"step s", "zz", steps(`{"toStepId":"t"}`, `"zz":1,`), plain},
		{"node n", "zz", `{"id":"w","nodes":[{"id":"n","nodeFile":"n.json","zz":1}]}`, plain},
		{"node n", "zz", node(`"zz":1`), plain},
		{"node n", "zz", file_node, `{"prompt":"P","zz":1}`},
		{"node n", "output.zz", file_node, `{"prompt":"P","output":{"zz":1}}`},
	}) {
		results := run_table(t, &arena, {bundle("/w")}, {{0, "", c.definition}, {0, "n.json", c.payload}})
		if testing.expect_value(t, len(results), 1) {
			testing.expect(t, has(results[0].refusals, .Unknown_Field, c.where_, c.field), c.field)
		}
	}
}

@(test)
empty_values_count_as_absent :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	results := run_table(t, &arena, {bundle("/w")}, {
		{0, "", `{"id":"w","memories":[],"loop":null,"handover":{},"description":"","nodes":[{"id":"n","nodeFile":"n.json","retry":false}]}`},
		{0, "n.json", `{"prompt":"P","agentSandbox":"read-only","modelFreeze":false,"memories":[],"model":""}`},
	})
	if !testing.expect_value(t, len(results), 1) {
		return
	}
	testing.expect_value(t, len(results[0].refusals), 0)
	if testing.expect_value(t, len(results[0].notes), 1) {
		testing.expect_value(t, results[0].notes[0].code, Code.Result_Limit)
	}
}

@(test)
unsafe_paths_never_reach_read :: proc(t: ^testing.T) {
	for path in ([]string{"/a", "../a", "a/../b", "a//b", `a\b`, "", ".", "./", "a/"}) {
		_, ok := clean_path(path)
		testing.expect(t, !ok, path)
	}
	cleaned, ok := clean_path("./a/b.json")
	testing.expect(t, ok)
	testing.expect_value(t, cleaned, "a/b.json")

	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	// The JSON spelling of each path. "" counts as absent and names no file.
	for path in ([]string{"/a", "../a", "a/../b", "a//b", `a\\b`, ""}) {
		definition := join(context.temp_allocator, `{"id":"w","nodes":[{"id":"n","nodeFile":"`, path, `"}]}`)
		table := Table{files = {{0, "", definition}}}
		results, converted := convert({bundle("/w")}, {data = &table, read = table_read},
			virtual.arena_allocator(&arena), context.allocator)
		testing.expect(t, converted)
		testing.expect_value(t, table.reads, 1)
		if testing.expect_value(t, len(results), 1) {
			code: Code = .Step_Kind if path == "" else .File_Unreadable
			testing.expect(t, has_code(results[0].refusals, code), path)
		}
	}
}

// count steps over one node, chained.
@(private = "file")
chain :: proc(count: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"id":"w","nodes":[{"id":"n","kind":"agent","prompt":"P"}],"steps":[`)
	for i in 0 ..< count {
		if i > 0 {
			strings.write_byte(&b, ',')
		}
		fmt.sbprintf(&b, `{{"id":"s%d","nodeId":"n"`, i)
		if i + 1 < count {
			fmt.sbprintf(&b, `,"transitions":[{{"toStepId":"s%d"}}]`, i + 1)
		}
		strings.write_byte(&b, '}')
	}
	strings.write_string(&b, `]}`)
	return strings.to_string(b)
}

@(private = "file")
many_nodes :: proc(count: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"id":"w","nodes":[`)
	for i in 0 ..< count {
		if i > 0 {
			strings.write_byte(&b, ',')
		}
		fmt.sbprintf(&b, `{{"id":"n%d","kind":"agent","prompt":"P"}`, i)
	}
	strings.write_string(&b, `]}`)
	return strings.to_string(b)
}

@(private = "file")
many_transitions :: proc(count: int) -> string {
	items := make([]string, count, context.temp_allocator)
	for &item in items {
		item = `{"toStepId":"t"}`
	}
	return steps(strings.join(items, ",", context.temp_allocator))
}

@(test)
limits_are_checked_before_work :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	fits := run_one(t, &arena, chain(127))
	testing.expect_value(t, len(fits.refusals), 0)
	testing.expect(t, len(fits.bytes) > 0)
	over := run_one(t, &arena, chain(128))
	testing.expect(t, has(over.refusals, .Too_Many_Steps, "workflow", "steps"))

	nodes := run_one(t, &arena, many_nodes(512))
	testing.expect_value(t, len(nodes.refusals), 0)
	too_many := run_one(t, &arena, many_nodes(513))
	testing.expect(t, has(too_many.refusals, .Too_Large, "workflow", "nodes"))

	edges := run_one(t, &arena, many_transitions(1024))
	testing.expect(t, !has_code(edges.refusals, .Too_Large))
	testing.expect(t, has_code(edges.refusals, .Branch))
	more := run_one(t, &arena, many_transitions(1025))
	testing.expect(t, has(more.refusals, .Too_Large, "workflow", "transitions"))

	// 4000 occurrences of an 8000 byte target exceed MAX_REPLACED.
	source := strings.repeat("q", 4000, context.temp_allocator)
	target := strings.repeat("b", 8000, context.temp_allocator)
	grown := run_table(t, &arena, {bundle("/c"), bundle("/p", true)}, {
		{0, "", join(context.temp_allocator, `{"workflowId":"child","extends":{"workflowId":"base","stringReplacements":{"q":"`, target, `"}}}`)},
		{1, "", join(context.temp_allocator, `{"workflowId":"base","nodes":[{"id":"n","kind":"agent","prompt":"`, source, `"}]}`)},
	})
	if testing.expect_value(t, len(grown), 1) {
		testing.expect(t, has(grown[0].refusals, .Too_Large, "workflow", "extends.stringReplacements"))
	}
}

@(test)
reports_are_exact_and_safe :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	sources := []Source{bundle("/w/a.json"), bundle("/w/b\n\x1b.json")}
	results := run_table(t, &arena, sources, {
		{0, "", `{"id":"ok","nodes":[{"id":"n","kind":"agent","agentSandbox":"read-only","prompt":"SENTINEL"}]}`},
		{1, "", `{"id":"no","memories":[{"id":"m"}],"nodes":[{"id":"n","kind":"agent","agentSandbox":"read-only","prompt":"SENTINEL"}]}`},
	})
	text, text_ok := format_text(sources, results, false, a)
	testing.expect(t, text_ok)
	testing.expect_value(t, text,
		"convertible ok\n  note result-limit: workflow\nrefused no (/w/b??.json)\n  refused memory: workflow, memories\n")
	json, json_ok := format_json(sources, results, a)
	testing.expect(t, json_ok)
	testing.expect_value(t, json,
		`{"converted":[{"file":null,"id":"ok","notes":[{"code":"result-limit","detail":"","field":"","where":"workflow"}],"source":"/w/a.json"}],` +
		`"refused":[{"id":"no","notes":[],"reasons":[{"code":"memory","detail":"","field":"memories","where":"workflow"}],"source":"/w/b\n\u001b.json"}]}` +
		"\n")
	testing.expect(t, !strings.contains(text, "SENTINEL") && !strings.contains(json, "SENTINEL"))
}

@(test)
code_names_are_unique :: proc(t: ^testing.T) {
	seen := make(map[string]bool, 64, context.temp_allocator)
	for code in Code {
		name := code_name(code)
		testing.expect(t, name != "")
		testing.expect(t, name not_in seen, name)
		seen[name] = true
	}
}
