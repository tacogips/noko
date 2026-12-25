#+test
package workflowconvert

// Expected documents are written here by hand, never taken from the converter.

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
}

@(private)
table_read :: proc(data: rawptr, source: int, path: string, a: mem.Allocator) -> ([]u8, Read_Status) {
	table := (^Table)(data)
	table.reads += 1
	for file in table.files {
		if file.source != source || file.path != path {
			continue
		}
		bytes, err := make([]u8, len(file.text), a)
		if err != nil {
			return nil, .Out_Of_Memory
		}
		copy(bytes, file.text)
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
