#+test
package workflowconvert

// Expected documents are written here by hand, never taken from the converter.

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:testing"
import fp "../flowplan"

@(private)
File :: struct {
	source:     int,
	path, text: string,
}

@(private)
Table :: struct {
	files: []File,
	reads: int,
	kept:  int, // bytes copied into the converter's memory
}

@(private)
table_read :: proc(data: rawptr, source: int, path: string, limit: int, a: mem.Allocator) -> ([]u8, Read_Status) {
	table := (^Table)(data)
	table.reads += 1
	for file in table.files {
		if file.source != source || file.path != path {
			continue
		}
		if len(file.text) > limit {
			return nil, .Too_Large
		}
		bytes, err := make([]u8, len(file.text), a)
		if err != nil {
			return nil, .Out_Of_Memory
		}
		copy(bytes, file.text)
		table.kept += len(file.text)
		return bytes, .Ok
	}
	return nil, .Unreadable
}

@(private)
bundle :: proc(name: string, only_base := false) -> Source {
	return {name = name, bundle = true, only_base = only_base}
}

// Results live in the arena.
@(private)
run_table :: proc(t: ^testing.T, arena: ^virtual.Arena, sources: []Source, files: []File) -> []Result {
	table := Table{files = files}
	results, ok := convert(sources, {data = &table, read = table_read}, virtual.arena_allocator(arena), context.allocator)
	testing.expect(t, ok)
	return results
}

// One source with a definition and no other file.
@(private)
run_one :: proc(t: ^testing.T, arena: ^virtual.Arena, document: string) -> Result {
	results := run_table(t, arena, {bundle("/w")}, {{0, "", document}})
	if !testing.expect_value(t, len(results), 1) {
		return {}
	}
	return results[0]
}

@(private)
has :: proc(findings: [dynamic]Finding, code: Code, where_, field: string) -> bool {
	for finding in findings {
		if finding.code == code && finding.where_ == where_ && finding.field == field {
			return true
		}
	}
	return false
}

@(private)
has_code :: proc(findings: [dynamic]Finding, code: Code) -> bool {
	for finding in findings {
		if finding.code == code {
			return true
		}
	}
	return false
}

@(private)
contains :: proc(bytes: []u8, part: string) -> bool {
	return strings.contains(string(bytes), part)
}

@(private)
GOLDEN_WORKFLOW :: `{
  "workflowId": "worker-only-single-step",
  "description": "Minimal manager-less reference workflow that starts directly at one worker step through explicit entryStepId authoring.",
  "defaults": {
    "maxLoopIterations": 3,
    "nodeTimeoutMs": 120000
  },
  "prompts": {
    "workerSystemPromptTemplate": "Work only on the current node responsibility and return concise business JSON."
  },
  "entryStepId": "main-worker",
  "nodes": [
    {
      "id": "main-worker",
      "nodeFile": "nodes/node-main-worker.json"
    }
  ],
  "steps": [
    {
      "id": "main-worker",
      "nodeId": "main-worker",
      "role": "worker"
    }
  ]
}
`

@(private)
GOLDEN_PAYLOAD :: `{
  "id": "main-worker",
  "executionBackend": "codex-agent",
  "agentSandbox": "read-only",
  "model": "gpt-5.4-mini",
  "modelFreeze": false,
  "promptTemplateFile": "prompts/main-worker.md",
  "variables": {},
  "output": {
    "description": "Return a concise workflow completion summary with status, verification commands, and any residual risks."
  }
}
`

@(private)
GOLDEN_PROMPT :: "Complete the assigned workflow step for {{workflowId}}.\n\nSummarize the completion result as business JSON only.\n"

@(private)
golden_files :: proc() -> [3]File {
	return {
		{0, "", GOLDEN_WORKFLOW},
		{0, "nodes/node-main-worker.json", GOLDEN_PAYLOAD},
		{0, "prompts/main-worker.md", GOLDEN_PROMPT},
	}
}

@(private)
GOLDEN_OUTPUT :: `{
  "entryStepId": "input",
  "format": "noko-plan-1",
  "id": "worker-only-single-step",
  "nodes": [
    {
      "id": "input",
      "kind": "literal",
      "text": {
        "param": "workflowInput"
      }
    },
    {
      "agentSandbox": "read-only",
      "id": "main-worker",
      "kind": "agent"
    }
  ],
  "parameters": [
    {
      "default": "{}",
      "name": "workflowInput",
      "type": "text"
    }
  ],
  "steps": [
    {
      "id": "input",
      "nodeId": "input"
    },
    {
      "id": "main-worker",
      "input": {
        "kind": "prefix",
        "value": "Work only on the current node responsibility and return concise business JSON.\n\nComplete the assigned workflow step for worker-only-single-step.\n\nSummarize the completion result as business JSON only.\n\nInput:\n"
      },
      "nodeId": "main-worker"
    }
  ],
  "transitions": [
    {
      "fromStepId": "input",
      "target": {
        "kind": "local",
        "toStepId": "main-worker"
      }
    }
  ]
}
`

@(test)
single_step_folder_matches_the_written_document :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	files := golden_files()
	results := run_table(t, &arena, {bundle("/w")}, files[:])
	if !testing.expect_value(t, len(results), 1) {
		return
	}
	result := results[0]
	testing.expect_value(t, result.id, "worker-only-single-step")
	testing.expect_value(t, len(result.refusals), 0)
	testing.expect_value(t, string(result.bytes), GOLDEN_OUTPUT)
	expected := [7]Finding{
		{.Description_Not_Kept, "workflow", "description", ""},
		{.Limit_Not_Kept, "workflow", "defaults.maxLoopIterations", ""},
		{.Limit_Not_Kept, "workflow", "defaults.nodeTimeoutMs", ""},
		{.System_Prompt_Joined, "workflow", "prompts.workerSystemPromptTemplate", ""},
		{.Model_Not_Kept, "node main-worker", "executionBackend", ""},
		{.Model_Not_Kept, "node main-worker", "model", ""},
		{.Result_Limit, "workflow", "", ""},
	}
	if !testing.expect_value(t, len(result.notes), len(expected)) {
		return
	}
	for note, i in expected {
		testing.expect_value(t, result.notes[i], note)
	}
}

@(private)
CHAIN_OUTPUT :: `{
  "entryStepId": "input",
  "format": "noko-plan-1",
  "id": "chain",
  "nodes": [
    {
      "id": "input",
      "kind": "literal",
      "text": {
        "param": "workflowInput"
      }
    },
    {
      "id": "first",
      "kind": "agent"
    },
    {
      "id": "second",
      "kind": "agent"
    }
  ],
  "parameters": [
    {
      "default": "{}",
      "name": "workflowInput",
      "type": "text"
    }
  ],
  "steps": [
    {
      "id": "input",
      "nodeId": "input"
    },
    {
      "id": "first",
      "input": {
        "kind": "prefix",
        "value": "Draft first.\n\nInput:\n"
      },
      "nodeId": "first"
    },
    {
      "id": "second",
      "input": {
        "kind": "prefix",
        "value": "Check it.\n\nInput:\n"
      },
      "nodeId": "second"
    }
  ],
  "transitions": [
    {
      "fromStepId": "input",
      "target": {
        "kind": "local",
        "toStepId": "first"
      }
    },
    {
      "fromStepId": "first",
      "target": {
        "kind": "local",
        "toStepId": "second"
      }
    }
  ]
}
`

@(test)
chain_keeps_order_and_passes_results :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	// The steps are authored against the chain order.
	result := run_one(t, &arena, `{"workflowId":"chain","entryStepId":"first","nodes":[` +
		`{"id":"first","kind":"agent","prompt":"Draft {{nodeId}}."},{"id":"second","kind":"agent","prompt":"Check it."}],` +
		`"steps":[{"id":"second","nodeId":"second"},{"id":"first","nodeId":"first","transitions":[{"toStepId":"second"}]}]}`)
	testing.expect_value(t, len(result.refusals), 0)
	testing.expect_value(t, string(result.bytes), CHAIN_OUTPUT)
}

@(test)
constant_input_when_runtime_variables_are_off :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	results := run_table(t, &arena, {bundle("/w")}, {
		{0, "", `{"id":"w","nodes":[{"id":"n","nodeFile":"n.json"}]}`},
		{0, "n.json", `{"prompt":"Do it.","includeRuntimeVariablesInPrompt":false}`},
	})
	if !testing.expect_value(t, len(results), 1) {
		return
	}
	testing.expect_value(t, len(results[0].refusals), 0)
	testing.expect(t, contains(results[0].bytes, `"kind": "constant"`))
	testing.expect(t, contains(results[0].bytes, `"value": "Do it."`))
	testing.expect(t, !contains(results[0].bytes, "Input:"))
}

@(test)
nodes_without_steps_become_steps :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	result := run_one(t, &arena, `{"id":"solo","nodes":[{"id":"only","kind":"agent","prompt":"Go."}]}`)
	testing.expect_value(t, len(result.refusals), 0)
	testing.expect(t, contains(result.bytes, `"toStepId": "only"`))
}

@(test)
input_id_avoids_authored_ids :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	one := run_one(t, &arena, `{"id":"w","nodes":[{"id":"input","kind":"agent","prompt":"Go."}]}`)
	testing.expect(t, contains(one.bytes, `"entryStepId": "workflow-input",`))
	two := run_one(t, &arena, `{"id":"w","nodes":[{"id":"input","kind":"agent","prompt":"Go."},` +
		`{"id":"workflow-input","kind":"agent","prompt":"On."}],"steps":[` +
		`{"id":"input","nodeId":"input","transitions":[{"toStepId":"workflow-input"}]},` +
		`{"id":"workflow-input","nodeId":"workflow-input"}]}`)
	testing.expect_value(t, len(two.refusals), 0)
	testing.expect(t, contains(two.bytes, `"entryStepId": "workflow-input-2",`))
}

@(test)
id_rule_matches_the_compiler :: proc(t: ^testing.T) {
	long := strings.repeat("x", 128, context.temp_allocator)
	longer := strings.repeat("x", 129, context.temp_allocator)
	for id in ([]string{"a", "A.b-c_d", "0", "", ".a", "-a", "_a", "a..b", "a/b", "a b", long, longer}) {
		document := strings.concatenate({`{"format":"noko-local-v1","id":"`, id,
			`","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"t"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`},
			context.temp_allocator)
		plan, diagnostic := fp.compile(transmute([]u8)document, nil, context.allocator)
		testing.expect_value(t, diagnostic.code == .None, valid_id(id))
		fp.release(&plan)
	}
}

@(private)
Budget :: struct {
	backing: mem.Allocator,
	left:    ^int,
}

@(private = "file")
budget_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]u8, mem.Allocator_Error) {
	b := (^Budget)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if b.left^ == 0 {
			return nil, .Out_Of_Memory
		}
		b.left^ -= 1
	}
	return b.backing.procedure(b.backing.data, mode, size, alignment, old_memory, old_size, location)
}

@(test)
allocation_failure_publishes_nothing :: proc(t: ^testing.T) {
	files := golden_files()
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	refused := 0
	converted := false
	for budget in 0 ..< 8192 {
		arena: virtual.Arena
		left := budget
		results_memory := Budget{virtual.arena_allocator(&arena), &left}
		scratch_memory := Budget{mem.tracking_allocator(&track), &left}
		table := Table{files = files[:]}
		results, ok := convert({bundle("/w")}, {data = &table, read = table_read},
			{budget_proc, &results_memory}, {budget_proc, &scratch_memory})
		testing.expect_value(t, len(track.allocation_map), 0)
		if ok {
			converted = true
			testing.expect_value(t, len(results), 1)
			if len(results) == 1 {
				testing.expect_value(t, string(results[0].bytes), GOLDEN_OUTPUT)
			}
		} else {
			refused += 1
			testing.expect_value(t, len(results), 0)
		}
		virtual.arena_destroy(&arena)
		if ok {
			break
		}
	}
	testing.expect(t, converted, "conversion never succeeded")
	testing.expect(t, refused > 0)
}

@(test)
reads_are_bounded_before_bytes_are_kept :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	table := Table{files = {{0, "ten", "0123456789"}, {0, "eleven", "0123456789a"}, {0, "one", "1"}}}
	watched := Watched{backing = a}
	start := State{files = {data = &table, read = table_read}, a = a, watched = &watched, read_bytes = MAX_READ_BYTES - 10}

	exact := start
	bytes, code := read_file(&exact, 0, "ten")
	testing.expect_value(t, code, Code.None)
	testing.expect_value(t, len(bytes), 10)
	testing.expect_value(t, exact.read_bytes, MAX_READ_BYTES)
	testing.expect_value(t, table.kept, 10)
	// No byte is left: the host is not asked again, not even for an empty or a
	// missing file.
	table.files = {{0, "empty", ""}, {0, "one", "1"}}
	for name in ([]string{"empty", "missing", "one", "empty", "missing", "one"}) {
		data, refused := read_file(&exact, 0, name)
		testing.expect_value(t, refused, Code.Too_Large)
		testing.expect_value(t, len(data), 0)
	}
	testing.expect_value(t, table.reads, 1)
	testing.expect_value(t, exact.read_files, 1)
	testing.expect_value(t, table.kept, 10)
	testing.expect_value(t, exact.read_bytes, MAX_READ_BYTES)
	table.files = {{0, "ten", "0123456789"}, {0, "eleven", "0123456789a"}, {0, "one", "1"}}

	table.reads, table.kept = 0, 0
	over := start
	_, code = read_file(&over, 0, "eleven")
	testing.expect_value(t, code, Code.Too_Large)
	testing.expect_value(t, table.kept, 0)
	testing.expect_value(t, over.read_bytes, MAX_READ_BYTES - 10)
	// Exhausted: not even a file that would fit is asked for again.
	for _ in 0 ..< 100 {
		_, code = read_file(&over, 0, "one")
		testing.expect_value(t, code, Code.Too_Large)
	}
	testing.expect_value(t, table.reads, 1)
	testing.expect_value(t, table.kept, 0)

	// A file over the limit of one file does not end the reading of others.
	large := strings.repeat("x", MAX_FILE_BYTES + 1, context.temp_allocator)
	table.files = {{0, "large", large}, {0, "one", "1"}}
	fresh := State{files = {data = &table, read = table_read}, a = a, watched = &watched}
	_, code = read_file(&fresh, 0, "large")
	testing.expect_value(t, code, Code.Too_Large)
	_, code = read_file(&fresh, 0, "one")
	testing.expect_value(t, code, Code.None)
}

// count node entries naming one payload file, and one step on the first.
@(private = "file")
file_nodes :: proc(count: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"id":"base","nodes":[`)
	for i in 0 ..< count {
		if i > 0 {
			strings.write_byte(&b, ',')
		}
		fmt.sbprintf(&b, `{{"id":"n%d","nodeFile":"p.json"}`, i)
	}
	strings.write_string(&b, `],"steps":[{"id":"s","nodeId":"n0"}]}`)
	return strings.to_string(b)
}

@(test)
oversized_node_lists_read_no_payload :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	payload :: `{"prompt":"P"}`
	for c in ([]struct {
		count, reads: int,
	}{{512, 513}, {513, 1}}) {
		table := Table{files = {{0, "", file_nodes(c.count)}, {0, "p.json", payload}}}
		results, ok := convert({bundle("/w")}, {data = &table, read = table_read}, a, context.allocator)
		if !testing.expect(t, ok) || !testing.expect_value(t, len(results), 1) {
			continue
		}
		testing.expect_value(t, table.reads, c.reads)
		testing.expect_value(t, len(results[0].bytes) > 0, c.count == 512)
		testing.expect_value(t, has(results[0].refusals, .Too_Large, "workflow", "nodes"), c.count == 513)
	}
	// A patch still knows the nodes of an oversized parent.
	table := Table{files = {
		{0, "", `{"workflowId":"child","extends":{"workflowId":"base","nodePatch":{"n512":{"effort":"low"}}}}`},
		{1, "", file_nodes(513)},
		{1, "p.json", payload},
	}}
	results, ok := convert({bundle("/c"), bundle("/p", true)}, {data = &table, read = table_read}, a, context.allocator)
	if testing.expect(t, ok) && testing.expect_value(t, len(results), 1) {
		testing.expect_value(t, table.reads, 2)
		testing.expect(t, has(results[0].refusals, .Too_Large, "workflow", "nodes"))
		testing.expect(t, !has_code(results[0].refusals, .Inheritance))
	}
}

// Counts the bytes alive, refuses past limit and overwrites what is freed.
@(private)
Live :: struct {
	sizes:             map[rawptr]int,
	live, peak, limit: int,
	requests:          int, // allocations and resizes asked for
}

@(private)
live_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]u8, mem.Allocator_Error) {
	l := (^Live)(data)
	heap := runtime.heap_allocator()
	held := l.sizes[old_memory] if old_memory != nil else 0
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		l.requests += 1
		if size - held > l.limit - l.live {
			return nil, .Out_Of_Memory
		}
		bytes, err := heap.procedure(heap.data, mode, size, alignment, old_memory, old_size, location)
		if err == nil {
			delete_key(&l.sizes, old_memory)
			if raw_data(bytes) != nil {
				l.sizes[raw_data(bytes)] = size
			}
			l.live += size - held
			l.peak = max(l.peak, l.live)
		}
		return bytes, err
	case .Free:
		if old_memory != nil {
			mem.set(old_memory, 0xaa, held)
			delete_key(&l.sizes, old_memory)
			l.live -= held
		}
		return heap.procedure(heap.data, mode, size, alignment, old_memory, old_size, location)
	}
	return nil, .Mode_Not_Implemented
}

@(test)
missing_scratch_is_refused_before_any_work :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	table := Table{files = {{0, "", `{"id":"w","nodes":[{"id":"n","kind":"agent","prompt":"Go."}]}`}}}
	results, ok := convert({bundle("/w")}, {data = &table, read = table_read}, a, {})
	testing.expect(t, !ok)
	testing.expect_value(t, len(results), 0)
	testing.expect_value(t, table.reads, 0)

	results, ok = convert({bundle("/w")}, {data = &table, read = table_read}, a, context.allocator)
	testing.expect(t, ok)
	if testing.expect_value(t, len(results), 1) {
		testing.expect(t, len(results[0].bytes) > 0)
	}
}
