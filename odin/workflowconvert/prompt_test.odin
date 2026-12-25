#+test
package workflowconvert

import "core:mem/virtual"
import "core:strings"
import "core:testing"
import cli "../workflowcli"

@(test)
placeholder_edges :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	variables, ok := cli.read_document(`{"a":"V","c":"{{b}}"}`, a)
	testing.expect(t, ok)
	state := State{a = a}
	report := report_make(a)
	by_name := make(map[string]Node, 8, a)
	for variable in variables.children {
		by_name[variable.key] = variable
	}
	noted := make(map[string]bool, 8, a)
	values := Values{step_id = "s", variables = by_name, noted = &noted}
	Case :: struct {
		text, expected: string,
	}
	for c in ([]Case{
		{"{{{a}}", "{V"},
		{"{{ }}", "{{ }}"},
		{"{{a b}}", "{{a b}}"},
		{"{{ a }}", "V"},
		{"{{a}", "{{a}"},
		{"{{c}}", "{{b}}"},
		{"{{\u00a0a\u00a0}}", "V"},
		{"{{nodeId}}", "s"},
	}) {
		result, too_long := render(Judge{&state, &report}, values, c.text, "node n", "prompt")
		testing.expect(t, !too_long)
		testing.expect_value(t, result, c.expected)
	}
	testing.expect_value(t, len(report.refusals), 0)
}

@(test)
unknown_placeholder_is_refused_by_name :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	result := run_one(t, &arena, `{"id":"w","nodes":[{"id":"n","kind":"agent","prompt":"Use {{workflowInput.topic}}."}]}`)
	testing.expect_value(t, len(result.bytes), 0)
	if testing.expect_value(t, len(result.refusals), 1) {
		testing.expect_value(t, result.refusals[0], Finding{.Prompt_Placeholder, "node n", "prompt", "workflowInput.topic"})
	}
}

// A workflow with one node whose prompt has size bytes.
@(private = "file")
sized :: proc(t: ^testing.T, arena: ^virtual.Arena, size: int, constant: bool) -> Result {
	prompt := strings.repeat("x", size, context.temp_allocator)
	flag := `,"includeRuntimeVariablesInPrompt":false` if constant else ""
	payload := join(context.temp_allocator, `{"prompt":"`, prompt, `"`, flag, `}`)
	results := run_table(t, arena, {bundle("/w")}, {
		{0, "", `{"id":"w","nodes":[{"id":"n","nodeFile":"n.json"}]}`},
		{0, "n.json", payload},
	})
	if !testing.expect_value(t, len(results), 1) {
		return {}
	}
	return results[0]
}

@(test)
prompt_limits :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	// 4087 + the 9 bytes of "\n\nInput:\n" is the 4096 of one authored text.
	Case :: struct {
		size:     int,
		constant: bool,
		fits:     bool,
	}
	for c in ([]Case{{4087, false, true}, {4088, false, false}, {4096, true, true}, {4097, true, false}}) {
		result := sized(t, &arena, c.size, c.constant)
		testing.expect_value(t, len(result.bytes) > 0, c.fits)
		testing.expect_value(t, has_code(result.refusals, .Prompt_Too_Long), !c.fits)
		testing.expect(t, !has_code(result.refusals, .Plan_Refused))
	}
}
