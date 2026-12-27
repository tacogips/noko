#+test
package taskcommand

import "core:mem"
import "core:strings"
import "core:testing"
import ds "../datastep"

@(private = "file")
SELECT_HEADER :: `{"id":"p","kind":"plugin","pluginId":"noko/array-select","version":"1","config":`
@(private = "file")
COMPOSE_NODE :: `{"id":"p","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{}}}`

@(private = "file")
select_definition :: proc(body: string, arena: mem.Allocator) -> string {
	return strings.concatenate({`{"id":"w","nodes":[`, body, `],"steps":[{"id":"s","nodeId":"p"}]}`}, arena)
}

@(private = "file")
test_select :: proc(config: string, arena: mem.Allocator) -> (Workflow, bool) {
	return workflow_parse("w", select_definition(strings.concatenate({SELECT_HEADER, config, "}"}, arena), arena), "{}", arena)
}

@(private = "file")
select_variables :: proc(rows: string, arena: mem.Allocator) -> Variables {
	value, _ := json_parse(rows, arena)
	v := Variables{keys = make([dynamic]string, arena), items = make([dynamic]Json, arena)}
	variables_set(&v, "rows", value)
	variables_set(&v, "items", {kind = .String, text = "old"})
	return v
}

@(test)
registered_select :: proc(t: ^testing.T) {
	storage: mem.Dynamic_Arena
	mem.dynamic_arena_init(&storage)
	defer mem.dynamic_arena_destroy(&storage)
	arena := mem.dynamic_arena_allocator(&storage)
	config := `{"items":"{{rows}}","limit":1}`
	buffer: [1024]u8
	n, reason := ds.evaluate({op = .Select, config = config, input = `{"rows":[1,2]}`, input_as = .Json}, buffer[:], context.allocator)
	testing.expect(t, ds.check_config(.Select, config, context.allocator) == .None && reason == .None)
	testing.expect_value(t, string(buffer[:n]), `{"inputCount":2,"items":[1],"matchedCount":2}`)
	for body, i in ([]string{COMPOSE_NODE, SELECT_HEADER + `{"items":"{{rows}}","limit":1}}`,
	                        `{"id":"p","kind":"plugin","pluginId":"noko/array-select","version":"2","config":{"items":[]}}`}) {
		flow, ok := workflow_parse("w", select_definition(body, arena), "{}", arena)
		testing.expect_value(t, ok, i < 2)
		testing.expect_value(t, flow.has_select, i == 1)
	}
}

@(test)
selector_preflight_rejects_unpinned_or_ambiguous_nodes :: proc(t: ^testing.T) {
	storage: mem.Dynamic_Arena
	mem.dynamic_arena_init(&storage)
	defer mem.dynamic_arena_destroy(&storage)
	arena := mem.dynamic_arena_allocator(&storage)
	body :: SELECT_HEADER + `{"items":[]}}`
	reference := `{"id":"p","nodeFile":"nodes/\u0070.json"}`
	definition := select_definition(reference, arena)
	payload := strings.concatenate({`{"nodes/p.json":`, body, "}"}, arena)
	flow, ok := workflow_parse("w", definition, payload, arena)
	testing.expect(t, ok && flow.has_select && flow.steps[0].node.config == `{"items":[]}`)
	for fixture in ([?][2]string{
		{reference, "{}"},
		{reference, `{"nodes/p.json":` + SELECT_HEADER + `{"items":[],"items":[]}}}`},
		{reference, `{"nodes/p.json":` + body + `,"nodes/\u0070.json":` + body + `}`},
		{reference, `{"nodes/p.json":{"kind":"plugin","pluginId":"noko/array-select","version":"1","config":{"items":[]}}}`},
		{reference, `{"nodes/p.json":{"id":"other","kind":"plugin","pluginId":"noko/array-select","version":"1","config":{"items":[]}}}`},
		{`{"id":"p","nodeFile":"../p.json"}`, `{"../p.json":` + body + `}`},
		{`{"id":"p","nodeFile":"/p.json"}`, `{"/p.json":` + body + `}`},
		{`{"id":"p","nodeFile":"nodes/p.json","pluginId":"noko/array-select"}`, payload},
		{`{"id":"p","kind":"plugin","pluginId":"noko/array-select","version":1,"config":{"items":[]}}`, "{}"},
		{`{"id":"p","kind":"command","pluginId":"noko/array-select","version":"1","config":{"items":[]}}`, "{}"},
		{`{"id":"p","kind":"plugin","pluginId":"array-select","version":"1","config":{"items":[]}}`, "{}"},
		{SELECT_HEADER + "[]}", "{}"},
		{SELECT_HEADER + `{"items":1}}`, "{}"},
		{SELECT_HEADER + `{"items":"{{rows}}","limit":-1}}`, "{}"},
		{SELECT_HEADER + `{"items":[],"source":{}}}`, "{}"},
		{COMPOSE_NODE + `,{"id":"unused","kind":"plugin","pluginId":"noko/other","version":"1","config":{}}`, "{}"},
		{COMPOSE_NODE + `,{"id":"unused","kind":"plugin","pluginId":"noko/array-select","version":"1","config":{"itmes":[]}}`, "{}"},
	}) {
		refused, valid := workflow_parse("w", select_definition(fixture[0], arena), fixture[1], arena)
		testing.expect(t, !valid && refused.steps == nil, fixture[0])
	}
	_, zero_limit := test_select(`{"items":[],"limit":0}`, arena)
	testing.expect(t, zero_limit)
}

@(test)
selector_pins_config_and_publishes_only_committed_output :: proc(t: ^testing.T) {
	storage: mem.Dynamic_Arena
	mem.dynamic_arena_init(&storage)
	defer mem.dynamic_arena_destroy(&storage)
	arena := mem.dynamic_arena_allocator(&storage)
	config :: ` { "items" : "{{rows}}", "whereAll":[{"path":"/s","equals":"open"}], "sortBy":[{"path":"/n"}],"limit":2 }`
	source := select_definition(SELECT_HEADER + config + "}", arena)
	flow, ok := workflow_parse("w", source, "{}", arena)
	if !testing.expect(t, ok) {return}
	// Mutating the caller's definition cannot change a pinned config.
	for &c in transmute([]u8)source {c = 'x'}
	variables := select_variables(`[{"s":"open","n":"b","id":1},{"s":"done","n":"a","id":2},{"s":"open","n":"a","id":3},{"s":"open","n":"a","id":4}]`, arena)
	result, evaluated := select_array(flow.steps[0].node, &variables, {}, context.allocator, arena)
	if !testing.expect(t, evaluated) {return}
	testing.expect_value(t, result.canonical, `{"inputCount":4,"items":[{"id":3,"n":"a","s":"open"},{"id":4,"n":"a","s":"open"}],"matchedCount":3}`)
	staged, prepared := stage_selection(&variables, result, arena)
	if !testing.expect(t, prepared) {return}
	testing.expect(t, !publish_selection(&variables, &staged, true, .None, false))
	testing.expect(t, !publish_selection(&variables, &staged, true, .Lease_Lost, true))
	testing.expect(t, !publish_selection(&variables, &staged, true, .Cancellation_Pending, true))
	testing.expect(t, !publish_selection(&variables, &staged, false, .None, true))
	testing.expect_value(t, variables.items[1].text, "old")
	testing.expect(t, publish_selection(&variables, &staged, true, .None, true))
	template, _ := json_parse(`{"out":"{{items}}","matched":"{{matchedCount}}","count":"{{inputCount}}","rows":"{{rows}}"}`, arena)
	out, composed := compose(template, &variables, arena)
	testing.expect(t, composed && out.items[0].kind == .Array && len(out.items[0].items) == 2)
	testing.expect_value(t, out.items[1].text, "3")
	testing.expect_value(t, out.items[2].text, "4")
	testing.expect_value(t, len(out.items[3].items), 4)
	testing.expect_value(t, json_text(out.items[0], true, arena), `[{"id":3,"n":"a","s":"open"},{"id":4,"n":"a","s":"open"}]`)
}

@(private = "file")
Select_Poll :: struct {calls, stop_at: int}

@(private = "file")
select_poll :: proc(data: rawptr) -> bool {
	poll := cast(^Select_Poll)data
	poll.calls += 1
	return poll.calls >= poll.stop_at
}

@(test)
selector_bounds_and_stop :: proc(t: ^testing.T) {
	storage: mem.Dynamic_Arena
	mem.dynamic_arena_init(&storage)
	defer mem.dynamic_arena_destroy(&storage)
	arena := mem.dynamic_arena_allocator(&storage)
	for fixture in ([?]struct {config, rows, output: string}{
		{`{"items":"{{rows}}","limit":0}`, "[1,2]", `{"inputCount":2,"items":[],"matchedCount":2}`},
		{`{"items":"{{rows}}"}`, "[]", `{"inputCount":0,"items":[],"matchedCount":0}`},
		{`{"items":"{{rows}}"}`, "1", ""},
		{`{"items":"{{missing}}"}`, "[1,2]", ""},
		{`{"items":"{{rows}}","whereAll":[{"path":"/missing","equals":"open"}]}`, "[{}]", ""},
	}) {
		flow, ok := test_select(fixture.config, arena)
		if !testing.expect(t, ok, fixture.config) {return}
		variables := select_variables(fixture.rows, arena)
		result, evaluated := select_array(flow.steps[0].node, &variables, {}, context.allocator, arena)
		testing.expect_value(t, evaluated, fixture.output != "")
		testing.expect_value(t, result.canonical, fixture.output)
		testing.expect_value(t, variables.items[1].text, "old")
	}
	pad := make([]u8, ds.MAX_CONFIG_BYTES, arena)
	for &c in pad {c = ' '}
	for extra in 0 ..= 1 {
		head, tail := `{"items":[]`, "}"
		cfg := strings.concatenate({head, string(pad[:len(pad)-len(head)-len(tail)+extra]), tail}, arena)
		_, valid := test_select(cfg, arena)
		testing.expect_value(t, valid, extra == 0)
	}
	flow, ok := test_select(`{"items":"{{rows}}","limit":0}`, arena)
	if !testing.expect(t, ok) {return}
	node := flow.steps[0].node
	variables := select_variables("[]", arena)
	rows := make([]Json, ds.MAX_ROWS + 1, arena)
	for count in ds.MAX_ROWS ..= ds.MAX_ROWS + 1 {
		variables.items[0].items = rows[:count]
		result, evaluated := select_array(node, &variables, {}, context.allocator, arena)
		testing.expect_value(t, evaluated, count == ds.MAX_ROWS)
		if evaluated {testing.expect_value(t, result.canonical, `{"inputCount":10000,"items":[],"matchedCount":10000}`)}
	}
	variables.items[0].items = rows[:]
	// A short input polls on both encoding passes and evaluation entry.
	// The 10,000-row evaluation polls again before it can return.
	variables.items[0].items = rows[:ds.MAX_ROWS]
	for at in ([3]int{1, 23, 25}) {
		poll := Select_Poll{stop_at = at}
		result, evaluated := select_array(node, &variables, {ctx = &poll, check = select_poll}, context.allocator, arena)
		testing.expect(t, !evaluated && result.canonical == "" && poll.calls == at)
	}
	big := make([]u8, ds.MAX_VALUE_BYTES, arena)
	for &c in big {c = 'x'}
	variables.items[0].items = []Json{{kind = .String, text = string(big)}}
	result, evaluated := select_array(node, &variables, {}, context.allocator, arena)
	testing.expect(t, !evaluated && result.canonical == "")
}

@(private = "file")
Select_Failure :: struct {
	backing: mem.Allocator,
	calls, fail_at: int,
}

@(private = "file")
select_failing_allocator :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := cast(^Select_Failure)data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.calls += 1
		if f.calls == f.fail_at {return nil, .Out_Of_Memory}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
selector_allocations_fail_closed :: proc(t: ^testing.T) {
	storage: mem.Dynamic_Arena
	mem.dynamic_arena_init(&storage)
	defer mem.dynamic_arena_destroy(&storage)
	arena := mem.dynamic_arena_allocator(&storage)
	flow, ok := test_select(`{"items":"{{rows}}"}`, arena)
	if !testing.expect(t, ok) {return}
	definition := select_definition(SELECT_HEADER + `{"items":"{{rows}}"}}`, arena)
	for limit, calls := 0, 1; limit <= calls; limit += 1 {
		parse_storage: mem.Dynamic_Arena
		mem.dynamic_arena_init(&parse_storage)
		defer mem.dynamic_arena_destroy(&parse_storage)
		failed := Select_Failure{backing = mem.dynamic_arena_allocator(&parse_storage), fail_at = limit}
		a := mem.Allocator{select_failing_allocator, &failed}
		parsed, valid := workflow_parse("w", definition, "{}", a)
		if limit == 0 {
			calls = failed.calls
			testing.expect(t, valid && parsed.has_select)
		} else {
			testing.expect(t, !valid && parsed.steps == nil)
		}
	}
	variables := select_variables("[1,2]", arena)
	for limit, calls := 0, 1; limit <= calls; limit += 1 {
		result_storage: mem.Dynamic_Arena
		mem.dynamic_arena_init(&result_storage)
		defer mem.dynamic_arena_destroy(&result_storage)
		scratch := Select_Failure{backing = context.allocator}
		result := Select_Failure{backing = mem.dynamic_arena_allocator(&result_storage)}
		scratch_allocator := mem.Allocator{select_failing_allocator, &scratch}
		result_allocator := mem.Allocator{select_failing_allocator, &result}
		if limit != 0 {
			scratch.fail_at = limit
			// result allocations are tested in an independent pass below.
		}
		selected, evaluated := select_array(flow.steps[0].node, &variables, {}, scratch_allocator, result_allocator)
		if limit == 0 {
			calls = scratch.calls
			testing.expect(t, evaluated && calls >= 2)
		} else {
			if limit == calls {
				// Dynamic_Arena.reset can fail to cache a spare block during
				// teardown. It frees the block instead. Fatal bad memory checks
				// that fallback while the completed result stays valid.
				testing.expect(t, evaluated)
			} else {
				testing.expect(t, !evaluated && selected.canonical == "")
			}
		}
	}
	for limit, calls := 0, 1; limit <= calls; limit += 1 {
		result_storage: mem.Dynamic_Arena
		mem.dynamic_arena_init(&result_storage)
		defer mem.dynamic_arena_destroy(&result_storage)
		failed := Select_Failure{backing = mem.dynamic_arena_allocator(&result_storage), fail_at = limit}
		a := mem.Allocator{select_failing_allocator, &failed}
		selected, evaluated := select_array(flow.steps[0].node, &variables, {}, context.allocator, a)
		prepared := false
		if evaluated {_, prepared = stage_selection(&variables, selected, a)}
		if limit == 0 {
			calls = failed.calls
			testing.expect(t, evaluated && prepared)
		} else {
			testing.expect(t, !prepared)
		}
		testing.expect_value(t, variables.items[1].text, "old")
	}
}
