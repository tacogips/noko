#+test
package workflowconvert

import "base:runtime"
import "core:fmt"
import "core:mem"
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
	index: Variables
	noted := make(map[string]bool, 8, a)
	values := Values{step_id = "s", declared = variables, variables = &index, noted = &noted}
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
		out: Candidate
		testing.expect(t, render(Judge{&state, &report}, values, c.text, "node n", "prompt", &out))
		testing.expect(t, candidate_finish(&out))
		testing.expect_value(t, string(out.kept[:out.total]), c.expected)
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

// count steps over one node whose file is payload.
@(private = "file")
chained :: proc(t: ^testing.T, arena: ^virtual.Arena, count: int, payload: string, stats: ^Stats = nil,
	scratch_limit := max(int)) -> Result {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"id":"w","nodes":[{"id":"n","nodeFile":"n.json"}],"steps":[`)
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
	table := Table{files = {{0, "", strings.to_string(b)}, {0, "n.json", payload}}}
	live := Live{sizes = make(map[rawptr]int, 16, runtime.heap_allocator()), limit = scratch_limit}
	defer delete(live.sizes)
	results, ok := convert_measured({bundle("/w")}, {data = &table, read = table_read},
		virtual.arena_allocator(arena), {live_proc, &live}, stats)
	testing.expect_value(t, live.live, 0)
	if !testing.expect(t, ok) || !testing.expect_value(t, len(results), 1) {
		return {}
	}
	return results[0]
}

@(test)
only_a_step_that_names_a_variable_takes_step_memory :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	// The compiler's own buffers are most of the peak.
	LIMIT :: 64 << 20
	for count in ([2]int{1, 127}) {
		stats: Stats
		result := chained(t, &arena, count, `{"prompt":"Go."}`, &stats, LIMIT)
		testing.expect_value(t, len(result.refusals), 0)
		testing.expect(t, len(result.bytes) > 0)
		testing.expect_value(t, stats.step_requests, 0)

		// The control: one map for each step, and nothing that grows with them.
		stats = {}
		result = chained(t, &arena, count, `{"prompt":"{{v}}","variables":{"v":"x"}}`, &stats, LIMIT)
		testing.expect_value(t, len(result.refusals), 0)
		testing.expect_value(t, stats.step_requests, count)
	}
}

// A payload with the given prompt and 1000 variables v0 to v999.
@(private = "file")
many_variables :: proc(prompt: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"prompt":"%s","variables":{{`, prompt)
	for i in 0 ..< 1000 {
		if i > 0 {
			strings.write_byte(&b, ',')
		}
		fmt.sbprintf(&b, `"v%d":"x%d"`, i, i)
	}
	strings.write_string(&b, `}}`)
	return strings.to_string(b)
}

@(test)
variables_are_indexed_once_and_only_on_use :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	for count in ([2]int{1, 127}) {
		for prompt in ([2]string{"Go.", "{{nodeKind}}"}) {
			stats: Stats
			result := chained(t, &arena, count, many_variables(prompt), &stats)
			testing.expect_value(t, len(result.refusals), 0)
			testing.expect_value(t, stats.index_builds, 0)
			testing.expect_value(t, stats.index_inserts, 0)
		}
		stats: Stats
		result := chained(t, &arena, count, many_variables("Use {{v7}} {{v7}}."), &stats)
		testing.expect_value(t, len(result.refusals), 0)
		testing.expect_value(t, stats.index_builds, 1)
		testing.expect_value(t, stats.index_inserts, 1000)
		testing.expect(t, contains(result.bytes, `"value": "Use x7 x7.\n\nInput:\n"`))
		fixed := 0
		for note in result.notes {
			if note.code == .Variable_Fixed {
				fixed += 1
				testing.expect_value(t, note, Finding{.Variable_Fixed, "node n", "variables.v7", ""})
			}
		}
		testing.expect_value(t, fixed, 1)
	}
}

@(test)
siblings_index_their_own_replacements :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	table := Table{files = {
		{0, "", `{"workflowId":"one","extends":{"workflowId":"base","stringReplacements":{"old":"first"}}}`},
		{1, "", `{"workflowId":"two","extends":{"workflowId":"base","stringReplacements":{"old":"second"}}}`},
		{2, "", `{"workflowId":"base","nodes":[{"id":"n","nodeFile":"n.json"}]}`},
		{2, "n.json", `{"prompt":"{{v}}","variables":{"v":"old"}}`},
	}}
	stats: Stats
	results, ok := convert_measured({bundle("/a"), bundle("/b"), bundle("/p", true)}, {data = &table, read = table_read},
		virtual.arena_allocator(&arena), context.allocator, &stats)
	if !testing.expect(t, ok) || !testing.expect_value(t, len(results), 2) {
		return
	}
	testing.expect_value(t, stats.index_builds, 2)
	testing.expect(t, contains(results[0].bytes, `"value": "first\n\nInput:\n"`))
	testing.expect(t, contains(results[1].bytes, `"value": "second\n\nInput:\n"`))
}

@(test)
scalar_variables_are_classified_once :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	digits := strings.repeat("1", 1000, context.temp_allocator)
	for uses in ([2]int{1, 100}) {
		text := strings.repeat("{{d}}", uses, context.temp_allocator)
		payload := join(context.temp_allocator, `{"prompt":"P `, text, `","sessionStartPromptTemplate":"`, text,
			`","variables":{"d":`, digits, `.0}}`)
		stats: Stats
		result := chained(t, &arena, 1, payload, &stats)
		testing.expect_value(t, stats.classified, 1)
		// Up to and including the point.
		testing.expect_value(t, stats.digits, 1001)
		testing.expect(t, has(result.refusals, .Prompt_Placeholder, "node n", "prompt"))
		testing.expect(t, has(result.refusals, .Prompt_Placeholder, "node n", "sessionStartPromptTemplate"))
		testing.expect_value(t, len(result.refusals), 2)
	}
	result := chained(t, &arena, 1,
		`{"prompt":"{{i}} {{b}} {{s}}","variables":{"i":-12,"b":true,"s":"{{i}}"}}`)
	testing.expect_value(t, len(result.refusals), 0)
	testing.expect(t, contains(result.bytes, `"value": "-12 true {{i}}\n\nInput:\n"`))
}

@(test)
oversized_prompts_are_counted_without_being_kept :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	// Far under one copy of the text per step.
	LIMIT :: 8 << 20
	long := strings.repeat("x", 900_000, context.temp_allocator)
	payload := join(context.temp_allocator, `{"prompt":"{{v}}","variables":{"v":"`, long, `"}}`)
	result := chained(t, &arena, 127, payload, scratch_limit = LIMIT)
	testing.expect_value(t, len(result.refusals), 127)
	for refusal in result.refusals {
		testing.expect_value(t, refusal.code, Code.Prompt_Too_Long)
		testing.expect_value(t, refusal.detail, "900000 bytes, limit 4087")
	}

	spaces := strings.repeat(" ", 900_000, context.temp_allocator)
	payload = join(context.temp_allocator, `{"prompt":"{{v}}","variables":{"v":"ok`, spaces, `"}}`)
	result = chained(t, &arena, 127, payload, scratch_limit = LIMIT)
	testing.expect_value(t, len(result.refusals), 0)
	testing.expect(t, contains(result.bytes, `"value": "ok\n\nInput:\n"`))

	// Space followed by text is interior and counts.
	inner := strings.repeat(" ", 4100, context.temp_allocator)
	result = chained(t, &arena, 1, join(context.temp_allocator, `{"prompt":"a`, inner, `b"}`))
	if testing.expect_value(t, len(result.refusals), 1) {
		testing.expect_value(t, result.refusals[0].detail, "4102 bytes, limit 4087")
	}

	// A later placeholder is still diagnosed past the text limit.
	payload = join(context.temp_allocator, `{"prompt":"{{v}} {{zz}}","variables":{"v":"`, long, `"}}`)
	result = chained(t, &arena, 1, payload)
	testing.expect(t, has(result.refusals, .Prompt_Placeholder, "node n", "prompt"))
	testing.expect(t, has(result.refusals, .Prompt_Too_Long, "step s0", "prompt"))

	// The guard of one part before trimming.
	payload = join(context.temp_allocator, `{"prompt":"{{v}}{{v}}","variables":{"v":"`, long, `"}}`)
	result = chained(t, &arena, 1, payload)
	if testing.expect_value(t, len(result.refusals), 1) {
		testing.expect_value(t, result.refusals[0].detail, "over 1048576 bytes, limit 4087")
	}

	// Each part is trimmed of any space rune and joined by one blank line.
	result = chained(t, &arena, 1, `{"systemPrompt":"  s  ","prompt":"\u3000{{v}}\u00a0","variables":{"v":"\u00a0p "}}`)
	testing.expect(t, contains(result.bytes, `"value": "s\n\np\n\nInput:\n"`))
}

// Fails one request only: the first one lookup itself makes of a step's own
// memory, the map of reported names.
@(private = "file")
One_Failure :: struct {
	backing: mem.Allocator,
	fired:   bool,
}

@(private = "file")
one_failure_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	f := (^One_Failure)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		if !f.fired && loc.procedure == "lookup" && strings.has_suffix(loc.file_path, "prompt.odin") {
			f.fired = true
			return nil, .Out_Of_Memory
		}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
a_failed_step_allocation_fails_the_call_past_the_file_limit :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	long := strings.repeat("x", 900_000, context.temp_allocator)
	files := []File{
		{0, "", `{"id":"big","nodes":[{"id":"n","nodeFile":"n.json"}]}`},
		{0, "n.json", join(context.temp_allocator, `{"prompt":"{{v}}{{v}}","variables":{"v":"`, long, `"}}`)},
		{1, "", `{"id":"ok","nodes":[{"id":"n","kind":"agent","prompt":"Go."}]}`},
	}
	sources := []Source{bundle("/big"), bundle("/ok")}

	results := run_table(t, &arena, sources, files)
	if testing.expect_value(t, len(results), 2) {
		if testing.expect_value(t, len(results[0].refusals), 1) {
			testing.expect_value(t, results[0].refusals[0].code, Code.Prompt_Too_Long)
			testing.expect_value(t, results[0].refusals[0].detail, "over 1048576 bytes, limit 4087")
		}
		testing.expect(t, len(results[1].bytes) > 0)
	}

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	failing := One_Failure{backing = mem.tracking_allocator(&track)}
	table := Table{files = files}
	faulted, ok := convert(sources, {data = &table, read = table_read},
		virtual.arena_allocator(&arena), {one_failure_proc, &failing})
	testing.expect(t, failing.fired, "the fault was not reached")
	testing.expect(t, !ok)
	testing.expect_value(t, len(faulted), 0)
	testing.expect_value(t, len(track.allocation_map), 0)
}
