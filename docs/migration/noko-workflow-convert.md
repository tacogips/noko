# Convert Rust workflow folders (`noko workflow convert`)

Item N10 of `noko-remaining`. Base commit `a7b0d28b`. Rust reference: commit `3c7ee38`, read with `git show`.

Status: the code, unit tests, proofs, model, gate script and tasks of this design are written. The type check covers the
checked Odin sources, test sources included, parses the Python files and `mise.toml`, and runs the safety scan. Lean and
Quint files were neither parsed nor run, and no unit test, proof, model check, mutant, CLI case or mise task has been
run, so N10 stays open until the build phase.
Every expected value below was worked out by hand from the Rust source and the current Odin schema.

Where the code differs from the sections below:

- section 3: paths in the text report are cut at 4096 bytes, not 256, so a written file can be found.
- section 7: the detail of `output-exists` and `write-failed` is the file name `ID.json`.
- section 3: a folder that holds only `workflow.yaml`, `workflow.yml` or `workflow.toml` is reported as
  `yaml-or-toml` and not skipped.
- section 5: `refuse_result` returns `false` when the refusal could not be recorded.

## 1. Gap in the current code

| Fact | Evidence |
| --- | --- |
| The Odin schema accepts only `noko-local-v1` and `noko-plan-1`, and refuses any unknown root key. | `odin/flowplan/schema.odin`, `schema_check` |
| No Odin source reads `nodeFile`, `nodeRegistry` or `promptTemplateFile`. | search of `odin/` |
| `noko workflow import` refuses a folder with anything beside `workflow.json`: "the catalog cannot store 'NAME'". | `odin/cmd/noko/workflow_transfer_darwin.odin`, `bundle_refusal` |
| It also refuses YAML and TOML: "only JSON workflow definitions are supported". | same file, `NOT_JSON`; `odin/workflowcli/transfer.odin:73` |
| `noko workflow convert` is unknown. It reaches `flowgraph.process_main`, which prints usage and exits 2. | `odin/cmd/noko/main.odin`, last `workflow` route (about line 621) |
| Rust stored such folders in its database, including assets, YAML, TOML and parents. | `src/commands/workflow/import.rs`, `src/composition/execution/build/db_stage.rs:397` |

The current format differs from the Rust one in ways that decide the scope:

- An agent step has no separate prompt, system prompt or model. Its prompt is the step input:
  `prefix` = authored text + the previous result, `constant` = authored text only.
- An authored text is 1 to 4096 bytes, not blank, without NUL (`odin/flowplan/bindings.odin:63`). An agent result is at most 4096 bytes.
- The entry node must be a literal or `fail`. A run gets text through parameters.
- A branch compares the whole previous result with a text. Rust evaluated expressions over JSON fields.

## 2. Scope

One pass delivers a converter for **straight chains of agent steps written in JSON**, with string and object `extends`.
Everything else is refused by name, or converted with a note when only a setting is lost.

Left open on purpose, each refused by name today:

- branches on labels or conditions, loops, fan-out, cross-workflow and dynamic steps
- command nodes. They need `noko-plan-2`, which the slice noko-command-steps adds
- container, plugin, projection and sleep nodes
- shared nodes (`nodeRef`), prompt variants, `stepFile`
- session reuse, memories, handover, tool policy, retry, input filters, required environment
- run-input placeholders inside a prompt, prompts above the text limit, advisory failure
- YAML and TOML (decided: never)

Gekko gaps: none. This slice has no UI.

## 3. User journey

```
noko workflow convert PATH... [--base PATH]... [--dir DIR] [--output text|json]
noko workflow convert --help
```

1. `noko workflow convert ./workflows` reports what converts and what does not. It writes nothing.
2. `noko workflow convert ./workflows --dir ./converted` also writes `converted/ID.json` for each workflow that converts.
3. `noko workflow import ./converted` stores them (at most 8 per call, a limit of import).
4. The run input is the parameter `workflowInput`, default `{}`: `--param workflowInput=TEXT` where a run accepts parameters.

`PATH` is a JSON file, a folder with `workflow.json`, or a folder scanned one level deep in byte order, as in Rust.
`--base` takes the same forms. Its workflows serve only as parents and are not reported.

Exit codes: 0 when every workflow converted, 1 when any was refused or any read or write failed, 2 for a wrong command line.
Exit 2 is decided before any effect.

Text output, one block per workflow in source order:

```
converted worker-only-single-step -> /abs/converted/worker-only-single-step.json
  note model-not-kept: node main-worker, model
refused review-loop (/abs/workflows/review-loop)
  refused branch: step review, label
```

Without `--dir` the first line is `convertible ID`. A line is `  note|refused CODE: WHERE, FIELD[: DETAIL]`.
An unknown id prints as `(unknown)`.

JSON output is one compact line plus newline, keys in this order (already sorted by bytes):

```
{"converted":[{"file":F,"id":I,"notes":[N...],"source":S}],"refused":[{"id":I,"notes":[N...],"reasons":[N...],"source":S}]}
```

`N` is `{"code":C,"detail":D,"field":K,"where":W}`. `file` is `null` without `--dir`. All other values are strings, empty when unknown.

## 4. Invariants

1. Every offered result compiles with `flowplan.compile` and no bindings, and keeps the id of its source.
2. Every authored item that does not reach the result is a note or a refusal, except the silent list in section 7.
3. A refused workflow is never written, and one refusal does not stop the others.
4. All reachable steps are judged, so one run lists every reason, not only the first.
5. Existing files are never replaced. Source folders are never changed.
6. Reads stay inside the source folder: no absolute path, no `..`, no link in any component.
7. Reports never contain prompt text. They name the node, field and placeholder only.
8. The same input gives the same bytes. Order is author order, never map or directory order.
9. When memory runs out, nothing is published: `convert` returns `ok = false` and no file is written.
10. The command opens neither the catalog nor `~/.noko`, and starts no agent.

**Independent checks.** The check on a result is the production compiler (invariant 1). Two others cover the arithmetic
and the order of effects; neither runs the Odin code, and neither has been run yet.

- `odin/workflowconvert/proofs/Report.lean`: the report capacity bounds every combination of publication outcomes,
  including the commas between JSON entries, and is reached by one of them; the admission of a report size; and the read
  and search allowances of `load.odin` and `derive.odin`. It says nothing about allocators, the host or the file system.
- `odin/workflowconvert/publish.qnt`: the order of effects of `--dir` (walk, preparation, mkdir, parent sync for a new
  directory, stage, rename or removal, one directory sync, report, close of the destination). A failed close is a late
  failure, distinct from a refusal before publication, and its blind variant must violate `safe`. It assumes that no process of the same user replaces
  the stage between the identity comparison and the rename or removal, that a successful `fsync` persists what it names,
  and two results. Its blind variants and the skipped parent sync must violate `safe`.

## 5. Packages and public API

### `odin/workflowconvert` (new, pure)

Imports `core:*`, `../workflowcli` (JSON tree, `import_name`) and `../flowplan` (`compile`, `release`).
No OS, catalog, cmd, runhost or vendor import.

```odin
package workflowconvert

MAX_SOURCES      :: 256      // PATH and --base together
MAX_FILE_BYTES   :: 1048576
MAX_READ_FILES   :: 4096     // per call
MAX_READ_BYTES   :: 67108864 // per call
MAX_STEPS        :: 127      // reachable. One more is the input step
MAX_NODES        :: 512
MAX_TRANSITIONS  :: 1024
MAX_DEPTH        :: 16       // parents
MAX_REPLACEMENTS :: 256
MAX_REPLACED     :: 16777216 // bytes of replaced strings in one workflow
MAX_TEXT         :: 4096     // one authored text of the current format
MAX_SCANNED      :: 1073741824 // bytes searched for replacements per call

Command :: struct {
	paths, bases: []string, // borrow args
	dir:          string,   // "" = report only
	json, help:   bool,
}
// diagnostic is "" on success. a is an arena.
parse_args :: proc(args: []string, a: mem.Allocator) -> (command: Command, diagnostic: string)

Source :: struct {
	name:        string, // absolute path shown in reports. Borrowed
	bundle:      bool,   // false for a single file, which has no other files
	unsupported: bool,   // YAML or TOML
	only_base:   bool,
}

Read_Status :: enum u8 {Ok, Unreadable, Out_Of_Memory, Too_Large}
Files :: struct {
	data: rawptr,
	// path is "" for the definition itself, else a checked relative path.
	// The bytes belong to a.
	read: proc(data: rawptr, source: int, path: string, limit: int, a: mem.Allocator) -> ([]u8, Read_Status),
}

Finding :: struct {
	code:                 Code,
	where_, field, detail: string,
}

Result :: struct {
	source:   int,    // index into sources
	id:       string, // "" when unknown
	notes:    [dynamic]Finding,
	refusals: [dynamic]Finding, // empty means converted
	bytes:    []u8,             // the noko-plan-1 document. nil when refused
	file:     string,           // set by the host after a successful write
}

// lifetime: everything reachable from results belongs to a, which must be an
// arena that outlives them. sources and files are borrowed for the call.
// scratch holds the work of one workflow at a time, its steps' own memory and the
// compiler's; it is empty again on return.
convert :: proc(sources: []Source, files: Files, a, scratch: mem.Allocator) -> (results: []Result, ok: bool)

// Used by the host for output-exists and write-failed. Clears bytes. false when the
// refusal could not be recorded.
refuse_result :: proc(r: ^Result, code: Code, detail: string) -> bool
code_name     :: proc "contextless" (code: Code) -> string
format_text   :: proc(sources: []Source, results: []Result, written: bool, a: mem.Allocator) -> (string, bool)
format_json   :: proc(sources: []Source, results: []Result, a: mem.Allocator) -> (string, bool)
```

`Code` is one enum for notes and refusals. `code_name` holds the stable names of section 7 in a complete `switch`.

### `odin/workflowcli/json.odin` (changed)

Remove `@(private)` from `Kind`, `Node`, `read_document`, `write_string` and `write_value`. Nothing else changes.
A comment on `write_value` says that it sorts object members in place, so callers that still need author order pass a copy.

### `odin/cmd/noko`

- New `workflow_convert_darwin.odin` with `workflow_convert_main :: proc(args: []string) -> int`.
- `workflow_transfer_darwin.odin`: `current_directory`, `open_leaf_parent`, `entry_names` and `entry_mode` change from
  `@(private = "file")` to `@(private)`. The bodies stay as they are.
- `main.odin`: one route before the `workflowcli.claims` route.

`flowplan`, `flowrun`, `runhost`, `runstore`, `planhost`, `operator` and `connectors` are not edited.

## 6. How a workflow is resolved

**Loading.** Each source is read once and kept as a `Loaded` record: JSON tree, id, payload list, findings.
The tree reader refuses duplicate keys and bad UTF-8 (`invalid-json`). The id is `id` or `workflowId`. If both exist they must be equal.
It must match the id rule of `flowplan.valid_id`: 1 to 128 of `[A-Za-z0-9._-]`, first alphanumeric, no `..`. That proc is private, so
`load.odin` has its own copy and a test that compares both through `compile`.

**Null and empty.** `null`, `false`, `""`, `[]` and `{}` count as absent in every table of section 7.

**Payloads.** For each entry of `nodes`, then `nodeRegistry`, with a `nodeFile`: read it from the folder of the layer that declares it.
Its root must be an object, and its `id`, when present, must equal the node id. `promptTemplateFile`, `systemPromptTemplateFile` and
`sessionStartPromptTemplateFile` are read the same way. The text replaces `promptTemplate`, `systemPromptTemplate` or
`sessionStartPromptTemplate` in the payload tree. Bytes that are not UTF-8, or contain NUL, are `prompt-not-text`.
A failed read is stored on the payload and reported only when a reachable step uses that node, because a child may replace the node.
A single-file source has no other files, as in Rust, so its `nodeFile` is `file-unreadable` with the detail `pass the folder`.

**Relative paths.** Non-empty, at most 4096 bytes, no leading `/`, no NUL or backslash, and no part that is empty, `.` or `..`.
One leading `./` is removed. Anything else is `file-unreadable` without calling `read`.

**String `extends`** (`inherit.rs`). Resolve the parent first, then:

- the child id wins. `description`, `loop`, `handover` and `admission` replace the parent value when present
- `defaults`, `attributes` and `triggerDefaults` merge as deep maps. `requiredEnvironment` is a union
- `nodes`, `nodeRegistry`, `memories` and `steps` replace the parent entry with the same id in its place, else append
- `transitions` append. `tags` stay those of the parent. Any other present key replaces
- a repeated id inside one layer is `duplicate-id`

A replaced node also replaces its payload.

**Object `extends`** (`inherit/riela.rs`):

- root keys are only `workflowId`, `description`, `extends`. Keys of `extends` are only `workflowId`, `stringReplacements`,
  `agentNodePatch`, `nodePatch`. Both ids match `[A-Za-z0-9][A-Za-z0-9_-]*`. A present `description` must be a non-blank string
- replacements run in order, longest source first, then byte order. Each one runs over the result of the previous one
- they change every string value of the resolved tree and payloads, never a key. Payload node ids are changed too, and two equal ids
  after that are `duplicate-id`
- values under these keys stay unchanged, also inside arrays: `nodeFile`, `stepFile`, `promptTemplateFile`, `systemPromptTemplateFile`,
  `sessionStartPromptTemplateFile`, `executable`, `workingDirectory`, `scriptPath`, `containerfilePath`, `contextPath`
- then the derived id and description are set
- `agentNodePatch` applies to every file-backed agent payload. `nodePatch` is merged over it per node
- patch keys: `executionBackend`, `agentSandbox`, `sandbox`, `model`, `effort`, and `kaibaInstanceId`, which has no effect
- refused as `inheritance`: another key, `null` (except `kaibaInstanceId`), an empty `model`, an unknown node, or a different `model` for a
  payload with `modelFreeze: true`
- a patch to an `official/*` backend without `agentSandbox` removes `agentSandbox` from the payload

The size after a replacement is `len(text) + count * (len(target) - len(source))`. It is computed and checked before anything is allocated.

Limits on work that keeps nothing:

- `Files.read` takes the most bytes it may copy, `min(MAX_FILE_BYTES, what is left of MAX_READ_BYTES)`, and answers
  `Too_Large` without copying a longer file. After the first file that did not fit what was left, no further file is read
  in that call: each is `too-large`. Once exactly `MAX_READ_BYTES` were read, the reader is not called again, since a
  host reads a file before it compares: each further file is `too-large`, empty or missing ones too.
- A source whose `nodes` and `nodeRegistry` hold more than `MAX_NODES` entries has no payload file read.
- Every search for a replacement costs one more than the bytes it searches, whether it finds anything or not, and is
  charged to `MAX_SCANNED` before it runs, over the whole call. A workflow that needs more is `too-large`, also when
  the refused search belongs to one of its parents: that is not reported as `inheritance`.

Each workflow is resolved and judged in memory taken from `scratch` and returned before the next; its findings and
document are copied into `a`. The variables of a node file are classified once per resolved workflow, at the first use of
one. A prompt is counted exactly while at most `MAX_TEXT` bytes of it are kept.

Parents are looked up by id among all sources. Missing, ambiguous, cyclic, deeper than `MAX_DEPTH`, or itself unusable: `inheritance`.
Each layer works on a deep copy, since one parent can serve many children.

**Steps.** Without `steps`, each entry of `nodes` is a step with the same id. The first step is `entryStepId`, else `managerStepId`, else the first.
`nodeId` is looked up in `nodes`, then `nodeRegistry`. An id in both is `duplicate-id`.
Reachability follows every step name in a transition (`toStepId`, `targetStepId`, `joinStepId`, `resumeStepId`, `entryStepId` only for the own workflow), also of refused kinds.
An unreachable step is the note `step-not-reached`, an unused node the note `node-not-used`. Neither is judged further.

**Transitions** come from the root list, then from step-level `transitions`, in author order. Unconditional means no `condition`, and a
`label` that is absent, `always` or `true`. A condition, any other
label, or more than one outgoing transition is `branch`. Target kinds: `crossWorkflow`, `toWorkflowId` is `other-workflow`, `dynamicWorkflow` is
`dynamic-workflow`, `fanout` is `fan-out`. An unknown target kind is `invalid-field`, an unknown step or node id `missing-reference`.
A cycle among the local transitions of reachable steps is `loop`. With at most one way out of each step and no cycle, the reachable steps form a chain.

## 7. Field tables and codes

`judge.odin` holds one constant table per object: `Rule{key: string, action: enum{Use, Silent, Note, Refuse}, code: Code}`.
A key that is in no table is `unknown-field`. A used key with the wrong JSON type is `invalid-field`.

| Object | Use | Silent | Note | Refuse |
| --- | --- | --- | --- | --- |
| workflow | id, workflowId, extends, nodes, nodeRegistry, steps, transitions, entryStepId, managerStepId, prompts, defaults | metadata, attributes | description, tags: `description-not-kept`; maxLoopIterations: `limit-not-kept` | requiredEnvironment: `environment`; memories: `memory`; loop: `loop`; handover: `handover`; triggerDefaults: `trigger-defaults`; admission: `admission` |
| prompts | workerSystemPromptTemplate | | rielaPromptTemplate, chatFailureMessageTemplate: `prompt-not-used` | |
| defaults | sessionPolicy, placement, maxAttempts | containerRuntime | maxLoopIterations, nodeTimeoutMs, timeoutMs, fanoutConcurrency, agentPromptMaxBytes: `limit-not-kept`; backend: `model-not-kept`; stallRecovery, monitorInstance, supervision: `supervision-not-kept` | autonomousPool, conflictZones, maxMergeFailures: `autonomous-task`; retry: `retry`; handover: `handover`; inputFilters: `input-filter`; memories: `memory` |
| step | id, nodeId, transitions, sessionPolicy, placement, maxAttempts, failurePolicy | role | description: `description-not-kept`; timeoutMs, deadlineMs, stallTimeoutMs: `limit-not-kept`; backend: `model-not-kept`; stallRecovery, monitorInstance: `supervision-not-kept` | stepFile, promptVariant: `prompt-variant`; loop: `loop`; conflictZones, maxMergeFailures: `autonomous-task`; retry: `retry`; handover: `handover`; inputFilters: `input-filter`; memories: `memory` |
| node entry with `nodeFile` | id, kind, nodeFile, placement, sessionPolicy | role, description, metadata | timeoutMs: `limit-not-kept`; backend: `model-not-kept` | nodeRef: `shared-node`; plugin, addon, execution: `step-kind`; repeat: `loop`; requiredEnvironment: `environment`; retry, handover, inputFilters, memories as above |
| inline agent node | id, kind, prompt, agentSandbox, placement, sessionPolicy | role, description, metadata | timeoutMs: `limit-not-kept`; backend: `model-not-kept`; jsonSchema, outputSchema, nativeStructuredOutput: `output-check-not-kept` | jsonSchemaFrom: `output-contract`; agentToolPolicy, toolPolicy: `tool-policy`; sandbox, container: `sandbox`; the rest as in the row above |
| payload (node file) | id, nodeType, the prompt keys, includeRuntimeVariablesInPrompt, sessionPolicy, agentSandbox, variables, output | description | executionBackend, model, modelFreeze, effort, backendPolicy, baseURL, apiKeyEnvironment: `model-not-kept`; timeoutMs, promptMaxBytes: `limit-not-kept`; input: `input-check-not-kept` | command, container, sleep: `step-kind`; requiredEnvironment, agentEnvironment: `environment`; agentToolPolicy: `tool-policy`; sandbox: `sandbox`; memories: `memory`; promptVariants: `prompt-variant` |
| payload `output` | jsonSchema | description | maxValidationAttempts, nativeStructuredOutput: `output-check-not-kept` | jsonSchemaFrom, projection, deliverables: `output-contract` |

Checks on used values:

- `kind`: absent, `task`, `branch-judge`, `loop-judge`, `input` or `output` with a `nodeFile`, or `agent`. `nodeType`: absent or `agent`. Else `step-kind`
- `sessionPolicy`: `mode` absent or `new`, and no `inheritFromStepId`. Else `session-reuse`
- `placement`: `"local"`. Else `placement`. `maxAttempts`: `1`. Else `retry`
- `failurePolicy`: `"fail"`. Else `advisory-failure`
- `agentSandbox`: `read-only`, `workspace-write` or `danger-full-access`, copied. Else `sandbox`.
  Absent: nothing is written and the note `full-access` is added, because noko then runs the agent with full access
- `payload.input`: only `description` is silent. Any other member is the note above
- `output.jsonSchema`, also inline: the schema goes into the prompt and the note `output-check-not-kept` is added

Further refusal codes: `file-unreadable`, `invalid-json`, `prompt-not-text`, `yaml-or-toml`, `invalid-field`, `unknown-field`,
`missing-reference`, `duplicate-id`, `inheritance`, `prompt-missing`, `prompt-placeholder`, `prompt-too-long`, `branch`, `fan-out`,
`other-workflow`, `dynamic-workflow`, `too-large`, `too-many-steps`, `output-exists`, `write-failed`, `plan-refused`.

`plan-refused` means the compiler refused our own result. Its detail is the `flowplan` code. No known input reaches it.

Further note codes: `system-prompt-joined`, `variable-fixed`, `step-not-reached`, `node-not-used`,
`result-limit` (once per converted workflow: each result is limited to 4096 bytes).

Finding order: document, workflow keys in author order with `prompts` and `defaults` expanded in place, used nodes in author order (entry, then
payload), steps in author order, transitions, prompts, compile, `result-limit`. An equal finding is reported once.

`where_` is `workflow`, `node ID`, `step ID` or `document`. `field` is a dotted key such as `defaults.nodeTimeoutMs`.

## 8. Prompt text

For each reachable step, non-empty parts are joined with `"\n\n"`. Each part is rendered, then trimmed:

1. `prompts.workerSystemPromptTemplate`
2. `systemPrompt`, else `systemPromptTemplate`
3. `Return only a JSON value matching this schema: ` + the compact schema with sorted keys, when there is one
4. `sessionStartPromptTemplate`
5. `prompt`, else `promptTemplate`, else the step description, else the workflow description. None: `prompt-missing`

Note `system-prompt-joined` when part 1 or 2 is present, since noko has one prompt per step.

The step input is `prefix` with the text + `"\n\nInput:\n"` (9 bytes), so the text may have 4087 bytes.
With `includeRuntimeVariablesInPrompt: false` it is `constant` with the text alone, up to 4096 bytes. More is `prompt-too-long`
with the size and limit as detail. Text is never cut.

**Placeholders.** Rust uses `\{\{\s*([a-zA-Z0-9_.-]+)\s*\}\}`. Try a match at each byte: at `{{`, skip Unicode white space, take a
non-empty run of name bytes, skip white space, require `}}`. On a match go on after it, else copy one byte. So `{{{a}}` is `{` + the value,
and `{{ }}` or `{{a b}}` stay as text. An inserted value is not scanned again.

| Name | Value |
| --- | --- |
| `workflowId` | workflow id |
| `workflowDescription` | workflow description, or empty |
| `nodeId`, `_rielaInput.stepId` | step id |
| `nodeKind` | step `role`, else `task` |
| `availableMemories` | `{"node":[],"workflow":[]}` |
| `memoryCommandHelp` | empty |
| a direct key of payload `variables` with a string, plain integer or boolean | that value, with the note `variable-fixed`: a run could override it in Rust, and cannot now |
| anything else | `prompt-placeholder`, detail = the name, at most 128 bytes |

The fixed names win over `variables`. Rust renders an unknown name as empty text. The converter refuses it, because the usual cause is a
value from the run input, and an agent would silently get an incomplete task.

## 9. Emitted document

A tree written by `workflowcli.write_value(pretty = true)` plus one newline: two spaces, object keys sorted by bytes, arrays in the order
input step, then chain order.

- `parameters`: `workflowInput`, `text`, default `{}`
- a literal node and step with text `{"param":"workflowInput"}`. Id `input`, or the first of `workflow-input`, `workflow-input-2`, … that no used node or step has
- one agent node per used Rust node, in order of first use, and one step per reachable step
- one `local` transition from each step to the next

For `testdata/golden/interop/f-filecompat/workflow` the whole file is:

```json
{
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
```

The `value` has 78 + 2 + 120 + 9 = 209 bytes. Its notes, in order: `description-not-kept` (description), `limit-not-kept`
(defaults.maxLoopIterations), `limit-not-kept` (defaults.nodeTimeoutMs), `system-prompt-joined`
(prompts.workerSystemPromptTemplate, reported in place), `model-not-kept` (executionBackend), `model-not-kept` (model), `result-limit`.

## 10. Ownership and failure

- **Library memory.** `convert` wraps `a` in a `Watched` allocator, itself allocated in `a`, so its address stays valid for
  as long as anything built with it. The wrapper forwards every call and sets `failed` when an allocating call returns an
  error. `convert` tests `failed` after each source and each workflow and once before it returns, then sets the
  `allocator` field of each `[dynamic]` in `results` back to `a`. No missing `scratch` or reader reaches any work.
- **Work memory** (`scratch.odin`). One workflow is resolved, judged and emitted on its own `Scratch` over `scratch`,
  released before the next one. Its findings and document are copied into `a` (equal texts once); only a result with
  bytes gets a spare refusal slot. A step that needs its own memory (the written schema, the noted variable names) uses a
  second `Scratch`, released with the step; a literal step asks nothing of it.
- **Scratch blocks.** A request reaches the backing allocator once; a header of six words (48 bytes on 64-bit targets,
  rounded up to the alignment) sits in front of the bytes. A block is in a list, for constant time unlink and linear
  release, and in a digital search tree rooted in the `Scratch`, one address bit for each level. Free and resize find a
  pointer in that tree and read only headers of live blocks. Each walk of the tree, to find a pointer, to add a block or
  to descend to the leaf that replaces a removed one, reads at most 61 headers however many blocks are live. A pointer
  that is not found is only compared: a free does nothing, and a resize copies into a new block and leaves the input with
  its owner. The copy is apart from the walks: it takes min(old size, new size) bytes, for an owned block also no more
  than that block holds. A failed resize leaves the old block valid. Each block returns once to the allocator that made it, with its own base and size.
- **Result watches.** A failed allocation on the work memory or a step's memory sets `failed` on the workflow's watch, and
  from there on the call's: every exit of a step does so, also the early return of a part above the file limit. A failed
  call publishes no result.
- **Compile memory.** `flowplan.compile` uses `scratch` directly, and `release` follows at once on success.
  `.Out_Of_Memory` sets `failed`.
- **Host memory.** One growing virtual arena, destroyed at the end. Children never receive it. `catalog.read_input_file`
  takes 1 MiB for each read, so it never reads into the arena.
- **Discovery.** The three source lists are reserved at their maximum before the first registration. Discovery allocates
  through a watch and looks at it right after each shared helper, before the leaf or the list of names is used. A failed
  full path or C name of an entry ends the walk with `not enough memory` before that entry is looked up, opened or
  registered. A scanned folder is read through a stream of its own and judged entry by entry, so no list of its names
  exists and an ignored entry keeps nothing. One buffer holds `path/name` for the entry at hand. Of the sources it keeps
  copies of the first ones in byte order, as many as the call still takes and one more, in a pool allocated once per
  call for 257 names; with the first failing entry in byte order they decide the refusal, so a link before the 257th
  source wins and one after it does not. A `--base` that repeats a `PATH` takes no place and still keeps its folder
  from being empty. A failed read or stream release refuses the folder. Registered and definition paths are copied from
  the pool once the whole folder was judged; a failed copy ends the walk. Each entry costs one `fstatat`, and a child
  folder one `openat`, up to four `fstatat` and one close; a `--base` candidate is also compared with the registered
  definitions, at most 256. A directory whose path to it could not be walked ends the call
  without building a diagnostic. Other diagnostics fall back to the same text. Only absolute paths are registered or
  read.
- **Read memory.** The read callback joins the folder and the relative path in `convert`'s memory, reads with
  `catalog.read_input_file` into `runtime.heap_allocator()`, checks the length against the limit before copying into the
  caller's allocator, and wipes and frees the heap bytes on every exit after a successful read. Its result tells apart
  out of memory, unreadable and too large. The host passes `context.allocator` to `convert` as `scratch`.
- **Handles.** For each argument, discovery holds the parent that `open_leaf_parent` returned and, for a folder, the
  scanned directory, both until the argument is done. Each child directory is closed before the next one is opened.
  One descriptor for `/` is held during conversion. The destination's parent, and the directory when it exists, stay
  held from the walk until the report is written. The root is closed after conversion, before the first effect.
- **Threads.** None, and the host is synchronous: `Files.data` points to a host struct in the frame of the call, which
  outlives `convert`.
- **Publication barriers.** A directory the command made is confirmed by one `fsync` of its parent before the first
  stage file. Each stage is synced before its exclusive rename. One `fsync` of the directory follows the last rename,
  when any rename committed.

One call runs in this order:

1. Preparation: every path is made absolute, and an invalid `--dir` ends the call.
2. Discovery: the sources in order, with the identity of every source folder.
3. With `--dir`, the walk to the destination, which is held and must lie outside every source folder. Nothing is made.
4. `/` is opened for reading, and `convert` runs synchronously.
5. Preallocation: output names, diagnostics, and the report buffer for the longest possible report.
6. With `--dir`, a missing directory is made (and its parent synced), the held directory is checked again, and the
   results are published.
7. The report is written, then the directory and its parent are closed, in that order.

A close of a discovery handle, of the root or of a directory on the destination walk that fails stops the call there,
after every other handle it holds was closed once; an earlier refusal stays the message.

| Failure | Result |
| --- | --- |
| argument path missing, a link, or neither file nor folder | message on stderr, exit 1, nothing converted or written |
| a link in a scanned folder | same, as in Rust |
| a link or `..` in a `nodeFile` path | that workflow is refused with `file-unreadable` |
| `DIR/ID.json` exists | `output-exists`, the others go on |
| `DIR` missing | created with 0700 when its parent exists. Else stderr, exit 1, before the first write |
| the parent of a new `DIR` cannot be synced | stderr `cannot confirm the new directory DIR`, exit 1, no stage file |
| `DIR` equal to or inside a source folder | exit 2 before any effect |
| `DIR` not owned by the caller, writable by group or others, or with any ACL | stderr `workflow convert: --dir must be owned by you, ...`, exit 1, no file written |
| the stage name no longer holds the created file, or cannot be read | `write-failed`; that entry is neither renamed nor removed |
| disk full or write error | the staged file is removed, `write-failed`, the others go on |
| killed during a write | at most one `.noko-convert-*` file remains. `workflow import` ignores it, since it has no `.json` ending |
| a source folder, a scanned folder or `/` cannot be closed | stderr `cannot close '...'` or `cannot close the file system root`, exit 1, nothing made or written |
| `DIR` or its parent cannot be closed after publication | stderr `cannot close the destination DIR`, exit 1. Written files and the report stay |
| `fsync` of `DIR` fails | stderr `cannot confirm the files in DIR`, exit 1. The report still lists the files |
| stdout closed | exit 1. Written files stay |
| out of memory | stderr `not enough memory`, exit 1, nothing written |

Writing one file: a stage file `.noko-convert-` + 16 random hex digits is created in `DIR` (0600, exclusive, no-follow).
At most four names are tried; a create that fails with `EEXIST` or `EINTR` moves to the next one. A call that never
creates a stage unlinks nothing and reports `write-failed`, also when every name was taken. A created stage is written,
synced and closed, then renamed with `RENAME_EXCL`. A final name that already exists (`EEXIST` from the rename) is
`output-exists`; a stage collision is not. After a failure that follows the create, removal of the stage name is
attempted.

Files are written only into a directory the caller alone can change. This is checked on the held directory after it is
opened or made (also when somebody else made it first), before the first stage. A deny-only ACL, as macOS sets on
`~/Desktop` itself, is refused too, since ACL entries are not read; a subdirectory made there does not inherit it. The
identity of the created file is taken from its descriptor and compared with the name before the rename and before a
removal. A rename goes by name, so this comparison cannot be atomic with it: **processes of the same user are assumed not
to replace the stage during a publication.** If any rename committed, one sync of `DIR` is attempted after the last one.

### Destination, publication and report bounds

- Before anything is converted, `DIR` is walked from `/` one component at a time without following links. Every directory
  held on the way is compared by device and inode with every source folder. A source folder or a path below one is exit 2.
  Any open or identity that cannot be verified is exit 1. Only a missing last component is accepted; it is made after
  conversion below the held parent and checked again, also when somebody else made it first.
- Names, stage storage, refusal slots, diagnostics and the report buffer are prepared before the first effect. Nothing is
  allocated afterwards.
- The report has at most 16 MiB (`MAX_REPORT_BYTES`), bounded over every combination of publication outcomes and
  counting only bytes that combination writes, separators included. A larger one fails the call before anything is
  written; no finding is left out.
- `--dir`, every PATH and every `--base` are made absolute before anything is looked at. A failed allocation there is
  `not enough memory`, exit 1; no partial path is used.
- The host tests of the publication and of `workflow checkout|create` run from one test binary in
  `verify:documents-host`, which `verify:workflow-convert` and `verify:workflow-copy` depend on.
- A node or step id longer than 128 bytes is shown as a UTF-8 prefix of at most 128 bytes that ends on a rune boundary,
  followed by `…[`, 32 lowercase hex digits (the first 16 bytes of the SHA-256 of the whole id) and `]`.

## 11. Differences from Rust

| Rust | Here | Reason |
| --- | --- | --- |
| `workflow import` reads the folder into the database | a converter writes files, and import stays separate | decided: no direct support of old files |
| all or nothing for a batch | judged per workflow | a list of what cannot be converted is the purpose |
| `--overwrite` | never overwrites | the files may have been edited after conversion |
| JSON, YAML, TOML | JSON | decided |
| 16 MiB per bundle | 1 MiB per file, 64 MiB per call | same file limit as every other definition read |
| a parent may come from the database | only from `PATH` or `--base` | the command opens no store |
| backend and model per node | dropped with a note | the route is chosen when a run starts, and no model name is hardcoded |
| system prompt sent separately | first part of the prompt | the format has one text |
| schema checked after each answer, with retries | schema only in the prompt, with a note | the format has no output check |
| all upstream data as a JSON block | only the previous result, as text | the format passes text |
| unknown placeholder is empty text | refused | section 8 |
| no `agentSandbox` = vendor default | full access, with a note | owner rule for agents |
| links inside a bundle resolved below its root | refused | one contained read path for all definitions |

## 12. Files

| File | Change |
| --- | --- |
| `odin/workflowconvert/types.odin` | new: limits, types, `Code`, `code_name`, `Watched` |
| `odin/workflowconvert/args.odin` | new: `parse_args`, usage text |
| `odin/workflowconvert/load.odin` | new: reading, id and path rules, payloads, tree helpers |
| `odin/workflowconvert/inherit.odin` | new: string `extends`, parent lookup |
| `odin/workflowconvert/derive.odin` | new: object `extends` |
| `odin/workflowconvert/judge.odin` | new: field tables, steps, transitions, reachability |
| `odin/workflowconvert/prompt.odin` | new: placeholders and prompt text |
| `odin/workflowconvert/emit.odin` | new: result tree, compile, `convert` |
| `odin/workflowconvert/report.odin` | new: text and JSON reports |
| `odin/workflowconvert/scratch.odin` | new: memory returned per workflow and per step |
| `odin/workflowconvert/*_test.odin` | new: `convert_test`, `inherit_test`, `prompt_test`, `refusal_test`, `args_test`, `scratch_test` |
| `odin/workflowconvert/proofs/Report.lean`, `publish.qnt` | the checks of section 4 |
| `odin/cmd/noko/workflow_convert_publish_darwin.odin` | the effects of `--dir` |
| `odin/cmd/noko/documents_host_darwin_test.odin`, `tests/documents_host/check.py` | host tests of the publication and discovery |
| `odin/workflowcli/json.odin` | five names public, one comment |
| `odin/cmd/noko/workflow_convert_darwin.odin` | new: host |
| `odin/cmd/noko/workflow_transfer_darwin.odin` | four attributes |
| `odin/cmd/noko/main.odin` | one route |
| `tests/workflow_convert/check.py`, `tests/workflow_convert/fixtures/` | new gate and synthetic folders |
| `mise.toml` | new task, one entry in `[tasks.test]` |

Each production file stays below 1000 lines.

## 13. Acceptance tests

Unit tests use an in-memory `Files` over a table of `{source, path, text}`. Expected bytes are literals in the test, never output of the converter.

| Test | Expectation |
| --- | --- |
| `single_step_folder_matches_the_written_document` | the bytes and the seven notes of section 9 |
| `chain_keeps_order_and_passes_results` | `first` with `Draft {{nodeId}}.` and `second` with `Check it.` give `Draft first.\n\nInput:\n` and `Check it.\n\nInput:\n`, transitions input→first→second |
| `constant_input_when_runtime_variables_are_off` | kind `constant`, value without the `Input:` suffix |
| `nodes_without_steps_become_steps` | one node, no `steps`: converts with the node id as step id |
| `input_id_avoids_authored_ids` | a step `input` gives `workflow-input`. With both used, `workflow-input-2` |
| `string_extends_merges_by_id` | a child that replaces node `a` and appends step `c`. The parent file for `a` is missing and not reported |
| `string_extends_refuses_missing_cycle_and_ambiguous` | `inheritance` three times |
| `replacements_run_longest_first` | text `aab` with `{"b":"c","aa":"b"}` gives `cc`. Shortest first would give `bc` |
| `replacements_keep_file_names_and_keys` | `nodeFile` and object keys unchanged, node ids changed |
| `patches_apply_and_refuse` | sandbox changed by `nodePatch` over `agentNodePatch`. Unknown node, `null` and a frozen model are `inheritance` |
| `parent_is_unchanged_by_its_children` | a parent converted after a derived child has its own text |
| `placeholder_edges` | `{{{a}}`, `{{ }}`, `{{a b}}`, `{{ a }}`, `{{a}`, a value that contains `{{b}}`, white space U+00A0 |
| `unknown_placeholder_is_refused_by_name` | `prompt-placeholder`, detail `workflowInput.topic` |
| `prompt_limits` | text of 4087 converts and 4088 is `prompt-too-long`. With `constant`, 4096 and 4097 |
| `each_refusal_has_its_name` | table: one minimal document per refusal code that the library can produce, exact `where_` and `field` |
| `all_reasons_are_listed` | a document with a branch, a memory and a command node reports all three, `bytes == nil` |
| `unknown_keys_are_refused_everywhere` | an extra key in each of the eight objects |
| `empty_values_count_as_absent` | `"memories":[]`, `"loop":null`, `"modelFreeze":false` give nothing |
| `unsafe_paths_never_reach_read` | `/a`, `../a`, `a/../b`, `a//b`, `a\b`, `""` with a `read` that counts calls |
| `limits_are_checked_before_work` | 127 and 128 steps, 512 and 513 nodes, 1024 and 1025 transitions, replacement growth beyond `MAX_REPLACED` |
| `reports_are_exact_and_safe` | text and JSON literals. A path with newline and ESC prints as `?` in text and escaped in JSON. A sentinel in the prompt appears in neither |
| `code_names_are_unique` | all codes have a distinct non-empty name |
| `allocation_failure_publishes_nothing` | fail each allocation in turn (`Failing` pattern of `odin/webcli/session_test.odin`) until success: `ok == false` before that, no leak in `scratch` |
| `arguments` | repeated `--dir` or `--output`, missing value, unknown flag, no `PATH`, `--` before a path, `--help` |

Host tests in `check.py`, in a private HOME, with real processes:

1. Report only: exit 0, exact JSON, and no file in the working directory or HOME.
2. `--dir` with a missing leaf: folder mode 0700, file mode 0600, bytes equal to a literal in `check.py`.
3. The result passes `noko workflow validate --check-agent --file FILE`, then `noko workflow import DIR` into a private catalog,
   and `noko workflow show ID` finds it.
4. A second run leaves bytes and modification time unchanged, reports `output-exists`, exits 1.
5. A folder with one good and one branching workflow: exit 1, one file, `branch` named.
6. A linked prompt file, a linked folder in a path, a `nodeFile` with `..`: `file-unreadable`, and the sentinel in the target is not printed.
7. A linked argument and a link in a scanned folder: exit 1, nothing written.
8. YAML and TOML files: `yaml-or-toml`.
9. `--base` supplies a parent and is not in the report.
10. `--dir` inside a source folder: exit 2, source tree digest unchanged. The digest is also compared after every other case.
11. Read-only `DIR`: `write-failed`, no `.noko-convert-*` left.
12. Closed stdout: exit 1, not a signal.

**Mutation controls.** Each edits a private copy of `odin/workflowconvert` with what it imports (`odin/workflowcli`,
`odin/flowplan`, and its `odin/datastep` and `odin/agentaccess`), after checking that every relative import of the copy
leads to sources; a copy without `datastep` must fail that check. It checks that the text occurs exactly once, builds
the copy, and requires the named unit test, selected at run time, to fail. At most two run at a time. Before anything is
compiled, the same code runs against a recording launcher that must refuse a wrong count, a missing name, a build
error and a timeout. The clean unit run uses an unchanged private copy.

| Mutant | Must fail |
| --- | --- |
| more than one outgoing transition is no longer refused | `each_refusal_has_its_name` |
| replacements sorted shortest first | `replacements_run_longest_first` |
| `MAX_TEXT :: 4097` | `prompt_limits`: 4088 would give `plan-refused`, not `prompt-too-long` |
| an unknown placeholder renders as empty text | `unknown_placeholder_is_refused_by_name` |
| the final test of `failed` is dropped | `allocation_failure_publishes_nothing` |

## 14. mise tasks

`verify:workflow-convert` depends on `verify:documents-host`, which builds one test binary of `odin/cmd/noko` for the
host tests of conversion, checkout and create. After the gate script it proves `Report.lean` and checks, tests and
simulates `publish.qnt`. As written in `mise.toml`:

```toml
[tasks."verify:workflow-convert"]
description = "Verify noko workflow convert: boundaries, unit tests with hand-written documents, source mutants, and real CLI processes over private folders and catalogs"
depends = ["noko:raven", "verify:packages", "verify:documents-host", "build:hako-sqlite", "build:noko-check"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
. scripts/check-modes.sh
root=$(python3 -B scripts/odin_paths.py)
scratch=$(mktemp -d "$root/run.XXXXXXXX")
trap 'chmod -R u+rwx "$scratch"; rm -rf "$scratch"' EXIT
# HOME stays for the pinned tool caches. Every product child gets its own HOME.
export TMPDIR="$scratch" TMP="$scratch" TEMP="$scratch"
python -B tests/workflow_convert/check.py $check_noko
RAVEN_LEAN_SRC="${RAVEN_LEAN_SRC:-$PWD}" .raven/raven lean prove odin/workflowconvert/proofs/Report.lean
.raven/raven quint check odin/workflowconvert/publish.qnt
quint test odin/workflowconvert/publish.qnt --match '_run$' --backend rust --seed=12345
quint run odin/workflowconvert/publish.qnt --invariant=safe --max-samples=2000 --max-steps=12 --seed=12345 --backend rust --verbosity=1
'''
```

`[tasks.test]` depends on `verify:workflow-convert`. None of these has been run.

`check.py` checks the boundaries with:

```
deps.py odin/workflowconvert --require odin/flowplan --require odin/workflowcli --forbid odin/catalog --forbid odin/cmd --forbid odin/runhost --forbid vendor
deps.py odin/workflowcli --forbid odin/catalog --forbid odin/cmd --forbid odin/flowplan --forbid vendor
deps.py odin/cmd/noko --require odin/workflowconvert
```

## 15. Implementation instructions

This phase is build-free. Allowed: `odin check PACKAGE -vet -no-entry-point` and the whole type check of the brief.
Write everything else and list it as NOT RUN in the notes file `implementation.md`. Read the shared `odin-safety` guide first.

1. `odin/workflowcli/json.odin`: remove `@(private)` from the five names of section 5. Add the comment on `write_value`. Check the package.
2. `types.odin`: section 5 as written. `Watched :: struct {backing: mem.Allocator, failed: bool}` with an allocator proc that sets `failed` when
   `Alloc`, `Alloc_Non_Zeroed`, `Resize` or `Resize_Non_Zeroed` returns an error, and passes all other modes through.
   Add `add_note` and `add_refusal`, which skip an equal finding.
3. `args.odin`: a plain loop. A token that starts with `--` is a flag until a single `--`. Values are the next token or after `=`.
   `--dir` and `--output` at most once. `--help` alone prints the usage. Diagnostics start with `workflow convert: `.
4. `load.odin`: `member(node, key) -> ^Node`, `is_absent(node)`, `copy_tree`, `set_member`, `valid_id`, `clean_path`, then `load_source`.
   All reads go through one `read_file` that counts files and bytes and gives `too-large` above a limit.
5. `inherit.odin`: `resolve(state, index, depth) -> (Workflow, bool)` with a stack of ids for cycles. `Workflow` is `{root: Node, payloads: [dynamic]Payload}`,
   `Payload` is `{node: string, file_backed: bool, tree: Node, code: Code, field, detail: string}`. Merge as in section 6. Always start from `copy_tree`.
6. `derive.odin`: parse and check the declaration completely before changing anything. Then sort, measure, replace, set id, patch.
   Use `strings.count` for the size and skip a source that does not occur, since `strings.replace_all` returns its input in that case.
7. `judge.odin`: the tables of section 7 as constants, and one proc `apply_rules(object, table, where_, prefix)`. Check the counts of nodes, steps and
   transitions before any nested loop. Build the edge list, mark reachable steps with a work list, then judge the reachable ones.
   After the refusals of section 6, the chain is the walk from the first step.
8. `prompt.odin`: `render(text, values) -> (string, missing_name)` and `compose(step)`. Copy the schema with `copy_tree` before `write_value`, which sorts in place.
9. `emit.odin`: build the tree, write it, compile it in `scratch`, release the plan. Compile only when there is no refusal.
   A document above 1 MiB is `too-large`. Two reported sources with one id are both `duplicate-id`. `convert` ends with the test of `failed`.
10. `report.odin`: one `Sink` counts and writes, so a report's size is known before its buffer exists. Text replaces bytes
    below 0x20 and 0x7F with `?` and cuts on a rune boundary: source and output paths at 4096 bytes, ids and finding
    fields at 256. JSON uses `put_json`, which escapes as `workflowcli.write_string` does for its builder, and cuts
    nothing. `format_text` and `format_json` return `false` out of memory or past `MAX_REPORT_BYTES`.
11. `workflow_transfer_darwin.odin`: the four attributes of section 5.
12. `workflow_convert_darwin.odin`: `fr.native_ignore_sigpipe()`, arena, `parse_args`, help, working directory, then the
    order, handles, read memory and publication barriers of section 10.
    - Discovery is its own proc, `convert_discover`, because `discover` applies the import rule for extra files. It appends
      each source with its definition path and folder. A `--base` with the same definition as a `PATH` is dropped. More
      than `MAX_SOURCES` is an error. An optional observer is told the lookup of each inspected entry, the open
      of each scanned directory, and the acquisition and release of the descriptors discovery holds itself. The lookups for
      the refused definition formats and the handles the shared helpers open and close have no event.
    - Print with `pdfcli.write_all(.Out, …)`. A failed write is exit 1.
13. `main.odin`, before the `workflowcli.claims` route:

    ```odin
    // Convert Rust workflow folders into current definitions. Opens no store.
    if len(args) >= 3 && args[1] == "workflow" && args[2] == "convert" {
    	os.exit(workflow_convert_main(args[3:]))
    }
    ```

14. Unit tests of section 13. Every file starts with `#+test`.
15. `tests/workflow_convert/check.py`: its own run directory. Take `Fixture`, `DEPS` and `MEMORY` from `tests/workflow_fixture.py` and the
    launcher from `tests/workflow_process.py`; do not load another gate. Modes from `check_modes.select(("none", "speed"))`, mutants with `check_modes.plain()`.
    The expected count of `Finished N tests` is the number of `@(test)` lines in the package, and at least 24.
    For a private copy take `odin/workflowconvert`, `odin/workflowcli`, `odin/flowplan`, `odin/datastep` and `odin/agentaccess`.
    Require a successful build, exit 1, one finished test, its name in the output and the failed assertion of the mutated rule.
16. `mise.toml`: section 14.
17. Run the package checks (`odin check PACKAGE -vet`, with `-no-entry-point` for a library), the whole type check, and `odin-safety/check.py --base a7b0d28bbd318f084929d665c3460d527815c80e`.
    Repair each finding on a changed line or explain it with `// safety:`.
18. In `implementation.md` list each unit test, host case and mutant as NOT RUN. Name what needs attention at the first run:
    the literal document of section 9, the allocation test, and the import and `show` step of host case 3.
