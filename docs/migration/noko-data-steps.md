# Noko sleep and data steps, and the pattern for new step kinds

Base: `eb1e6b29315e051afce3d61a06a68795df273aed`. Slice N25. Status: **written, type-checked, not
built or run** (see "Implementation status" at the end). Statements about code as it was before this
slice come from reading source at the base commit.

## 1. Decision and scope

A durable workflow run gets two new node kinds: `sleep` waits, and `data` computes JSON from JSON
without starting a program.

| Question | Decision |
|---|---|
| Plan language | Two more kinds inside `noko-plan-2`. The older formats do not change |
| Operations | `noko/json-compose`, `noko/json-transform`, `noko/array-select`, `noko/array-batch`, `noko/array-gather`, spelled as in Rust |
| Execution | On the existing effect pool, as commands do, so cancel and the run deadline work while a step runs |
| Result | Stored once as a result blob, never recomputed on replay |
| Records | The existing journal header version 4 and command binding. Their flag now means "the plan has a versioned step kind" |
| Launch consent | None. Neither kind starts a program or opens a connection |
| Lost attempt | Always repeated by `workflow resume` |
| Result size | Up to 65,536 bytes, or 4096 as a fan-out worker |
| New step kinds | One trait row per kind, one new file per kind and package, reserved tag numbers (section 4) |

**Why results are stored.** Recomputing on replay would save a file, but a later fix in an evaluator
would then make old stores unreadable. Every later kind has effects and must store its result anyway,
so one rule serves all.

Not in scope: section 16.

## 2. Verified current gap

| Fact | Where |
|---|---|
| Five kinds in both compilers: literal, pass, fail, agent, command | `odin/flowplan/graph.odin:6`, `odin/flowrun/plan.odin:24` |
| Rust has `Sleep`, and runs the data operations as built-in `Plugin` ids | `3c7ee38:crates/core/noko-workflow/src/model/node.rs`, `NodeKind`; `3c7ee38:crates/services/noko-adapter/src/workflow_plugin/data.rs`, `execute_authored` |
| The kind list and node members are closed | `odin/flowplan/schema.odin`, `schema_node` |
| JSON compose exists only for `noko task run`, with `{{name}}` text replacement | `odin/taskcommand/run_workflow.odin:20` |
| `noko node run` knows only literal, pass and fail | `odin/noderun/plan.odin:137`, `builtin_of` |
| "Runs on the pool", "takes a projection" and "stores a result" are each spelled `kind == .Agent \|\| kind == .Command` in many places | Section 4.2 lists them |
| The repeat rule knows only commands | `odin/flowrun/plan.odin:119`, `plan_repeatable` |
| Every stored result is limited to 4096 bytes | `odin/flowrun/run.odin:412`, `odin/runhost/result.odin:34`, `odin/runstore/replay.odin:23`, `odin/runstore/replay_stream_darwin.odin:28`, `odin/runstore/validate_append.odin:23` |
| `header.commands` must equal `plan.commands > 0` | `odin/runstate/journal.odin:119`, `odin/runhost/execute.odin:1279` |
| No package offers JSON pointers, templates, canonical digests or canonical decomposition (NFD) | Search of `odin/`; `odin/cache/nfc_darwin.odin` is Darwin-only composition |
| `tests/nodecatalog/check.py:363` compares the kinds of both compilers with four fixed names. From reading, N02's `command` already breaks that comparison | `tests/nodecatalog/check.py:18`, `:363-373` |

Item N25 of the audit is therefore correct.

### Rust reference (`git show 3c7ee38:…`)

| Topic | File |
|---|---|
| Sleep | `crates/core/noko-runner/src/dispatch/sleep.rs`. The assignment names a different crate |
| Templates, compose, batch, limits | `crates/services/noko-adapter/src/workflow_plugin/data.rs` |
| Transform, select, pointers, number equality | `…/data/transform_select.rs` |
| Canonical bytes and digests | `…/data/canonical.rs` |
| Gather | `…/data/receipt.rs` (rules), `…/data/gather.rs` (who supplies the join) |
| Schema subset | `crates/core/noko-workflow/src/validate/schema.rs`, `crates/core/noko-session/src/outputschema/schema.rs` |
| Test vectors | `crates/services/noko-adapter/tests/integration/{data_transform_select,builtin_data_runtime}.rs` |

## 3. User journey

`triage.json` waits, sorts a list and gives an agent the first two rows:

```json
{"format":"noko-plan-2","id":"triage","entryStepId":"rows",
 "nodes":[
  {"id":"rows","kind":"literal","text":"{\"rows\":[{\"s\":\"open\",\"n\":\"b\"},{\"s\":\"open\",\"n\":\"a\"},{\"s\":\"done\",\"n\":\"c\"}]}"},
  {"id":"pick","kind":"data","data":{"op":"noko/array-select","config":{
     "items":"{{rows}}","whereAll":[{"path":"/s","equals":"open"}],"sortBy":[{"path":"/n"}],"limit":2}}},
  {"id":"work","kind":"agent"}],
 "steps":[{"id":"rows","nodeId":"rows"},{"id":"pick","nodeId":"pick"},{"id":"work","nodeId":"work"}],
 "transitions":[
  {"fromStepId":"rows","target":{"kind":"local","toStepId":"pick"}},
  {"fromStepId":"pick","target":{"kind":"local","toStepId":"work"}}]}
```

1. `noko workflow validate --file triage.json --check-agent` accepts it and adds
   `"stepKinds":[{"node":"pick","kind":"data","op":"noko/array-select"}]`.
2. A wrong `config`, such as a misspelled member or a bad pointer, is refused here, before any run exists.
3. In `noko workflow run --store S --run-id 7 …`, the agent receives
   `{"inputCount":3,"items":[{"n":"a","s":"open"},{"n":"b","s":"open"}],"matchedCount":2}`.
4. A plan with only literal, pass, fail, sleep and data nodes needs no launch option.
5. If noko is killed during a sleep or data step, `noko workflow resume` runs that step again.
6. A failing data step ends the run as `failed`. `run`, `status` and `resume` then show
   `"stepFailures":[{"key":[…],"result":{"status":"failed","op":"noko/array-select","reason":"missing"}}]`.
   The reason is a fixed word and never contains user data.
7. `noko node run noko/json-compose --config '{"payload":{"a":"{{x}}"}}' --variables '{"x":1}' --output json`
   prints `{"output":{"a":1},"sessionId":"…","status":"completed"}`.

## 4. The pattern for new step kinds

N26, N27, N28, N29, N30 and N31 follow this section in parallel branches.

### 4.1 Reserved tag numbers

Both enums get explicit values. A tag is never renumbered or reused.

```odin
Node_Kind :: enum u8 {
	Literal = 0,
	Pass    = 1,
	Fail    = 2,
	Agent   = 3,
	Command = 4,
	Sleep   = 5,
	Data    = 6,
}
```

| Number | Kind | Slice |
|---|---|---|
| 5, 6 | `Sleep`, `Data` | N25 |
| 7 | `Records` | N26 |
| 8 | `Plugin` | N27 |
| 9 | `Container` | N28 |
| none | Dynamic fan-out is an edge, not a kind | N29 |
| 10 | `Workflow` | N30 |
| 11 | `Git` | N31 |

No journal, binding or blob stores a kind number today. The kind comes from the frozen source text.
The numbers are fixed so that parallel branches merge without changing each other's values. Before
all branches are merged, the enum has gaps. Arrays indexed by it must therefore be `#sparse`.
Prefer a `switch`.

### 4.2 Registration lines

A slice adds **one line** at each place below. Everything else goes into new files.

| # | Place | Line |
|---|---|---|
| 1 | `flowplan/graph.odin` `Node_Kind` | The enum value |
| 2 | `flowplan/graph.odin` `node_kind` | `case "data": return .Data` |
| 3 | `flowplan/kinds.odin` `kind_rules` | One `case` with the plan rules |
| 4 | `flowplan/kinds.odin` `KIND_NAMES` | `"data",` |
| 5 | `flowplan/kinds.odin` `schema_kind_member` | `case "data": return schema_data(s, value)` |
| 6 | `flowplan/kinds.odin` `lower_kind` | `case .Data: return lower_data(p, b, node, obj)` |
| 7 | `flowplan/plan.odin` `Backing` | One field for the kind's records |
| 8 | `flowplan/diagnostic.odin` `safe_field` | One line with the new member names |
| 9 | `flowplan/local/view.odin` | `case .Data: p.nodes[i].kind = .Data` |
| 10 | `flowrun/plan.odin` `Node_Kind` | The enum value |
| 11 | `flowrun/kinds.odin` `kind_traits` | One `case` with the run rules |
| 12 | `planhost/planhost.odin` `run_caps` | `caps.kinds += {.Data}` |
| 13 | `planhost/cli/kind_views.odin` | One `case` for `stepKinds` |
| 14 | `runhost/step_host_darwin.odin` `Step_Hosts` | One field for the per-slot storage |
| 15 | same file, `step_worker` | `case .Data: return data_prepare(s, slot, step)` |
| 16 | same file, `step_hosts_release` | One release line |
| 17 | same file, `step_failure_text` | One `case`, if the kind stores failure evidence |
| 18 | `nodecatalog/catalog.odin` `kind_id`, `noderun/plan.odin` `kind_name`, `cmd/noko/web_console_darwin.odin:32` | The spelling |

**Refusing is the default.** Today each other surface lists the kinds it refuses. This slice turns those
lists into `#partial switch` with a refusing default, so a later kind is refused there without an
edit: `flowrun/run.odin` `dispatch`, `runstate/window_bridge.odin:297`,
`runhost/rerun_selection.odin:435`, `webhost/editor_darwin.odin:212` and `:528`,
`cmd/noko/call_step_darwin.odin:237`, `cmd/noko/direct_run_darwin.odin:525`,
`cmd/noko/console_inventory_darwin.odin:306`, `nodecatalog/catalog.odin:259`.

### 4.3 Trait rows

`odin/flowplan/kinds.odin`:

```odin
@(private)
Kind_Rules :: struct {
	input: bool, // a step may state an input projection
	join:  bool, // may be a fan-out join
	gated: bool, // Capabilities.kinds must name it
	bound: u32,  // largest result; Literal and Pass are computed by check_policy
}
@(private)
kind_rules :: proc "contextless" (k: Node_Kind) -> Kind_Rules {
	switch k {
	case .Literal, .Fail: return {}
	case .Pass:           return {join = true}
	case .Agent, .Command: return {input = true, join = true, bound = 4096}
	case .Sleep:          return {join = true, gated = true, bound = 2}
	case .Data:           return {input = true, join = true, gated = true, bound = 65536}
	}
	return {}
}
```

`odin/flowrun/kinds.odin`:

```odin
Repeat_Rule :: enum u8 {Never, Declared, Always}
Kind_Traits :: struct {
	input:     bool, // receives the flowplan projection
	recorded:  bool, // runs on the effect pool; its text is a result blob
	evidence:  bool, // a failure may store a text
	versioned: bool, // needs journal header version 4
	repeat:    Repeat_Rule,
	limit:     int,  // result bytes outside a fan-out wave
}
kind_traits :: proc "contextless" (k: Node_Kind) -> Kind_Traits {
	switch k {
	case .Literal, .Pass, .Fail: return {}
	case .Agent:   return {input = true, recorded = true, limit = MAX_TEXT_BYTES}
	case .Command: return {input = true, recorded = true, evidence = true, versioned = true, repeat = .Declared, limit = MAX_TEXT_BYTES}
	case .Sleep:   return {recorded = true, versioned = true, repeat = .Always, limit = MAX_TEXT_BYTES}
	case .Data:    return {input = true, recorded = true, evidence = true, versioned = true, repeat = .Always, limit = MAX_RESULT_BYTES}
	}
	return {}
}
MAX_RESULT_BYTES :: 65536
// A fan-out worker keeps 4096 bytes: item buffers and the join bound depend on it.
result_limit   :: proc "contextless" (k: Node_Kind, wave: u32) -> int
result_valid   :: proc(k: Node_Kind, wave: u32, t: []u8) -> bool // text_ok(t, result_limit(k, wave))
text_ok        :: proc(t: []u8, limit: int) -> bool              // text_valid is text_ok(t, MAX_TEXT_BYTES)
plan_versioned :: proc(p: ^Plan) -> bool                         // p.versioned > 0
```

Both switches are exhaustive on purpose. The compiler reports a kind without a row.

### 4.4 Rules for a new kind

1. **Launch consent.** A kind that starts a program, uses a credential or connects anywhere adds its own
   grant, as commands do (`plan.commands`, `command_fingerprint`). It sets `repeat = .Never` or
   `.Declared`. Only a step without any outside effect may use `.Always`.
2. **Records.** `versioned = true` is all a kind needs. It adds no journal version, no binding magic
   and no operation tag.
3. **Failure evidence** is one JSON object of at most 192 bytes once shown, without user data or secrets.
4. **Worker storage** belongs to the session and lives until the job is joined.
5. **Merging.** Keep every added line, order enum values and `case` lines by tag number, then run
   `odin check` on both `kinds.odin` packages. A conflict here is always "keep both".
6. `header.commands` keeps its name, because renaming it would conflict with every sibling. Its comment
   states the wider meaning.

## 5. Plan language

### Sleep

```json
{"id":"wait","kind":"sleep","sleep":{"durationMs":30000}}
```

`durationMs` is an integer from 1 to 86,399,000 (`fr.MAX_DEADLINE_MS`). The result is `{}`. A step's
`input` projection is refused on sleep, because sleep ignores its input. The run deadline still
applies: a longer sleep ends the run as `timeout`.

After a crash the whole duration starts again. The remaining time is not stored.

### Data

```json
{"id":"n","kind":"data","data":{"op":"noko/json-compose","config":{…},"inputAs":"json"}}
```

| Member | Rule |
|---|---|
| `op` | Required, one of the five ids |
| `config` | Required object, at most 262,144 source bytes. Literal: `{"param":…}` has no meaning inside. Duplicate keys are refused |
| `inputAs` | Optional. `json` (default): the incoming text must be one JSON value. `text`: the incoming text becomes a JSON string. Refused for gather |

`agentSandbox` and `text` are refused on both kinds. `role` may be `compute`. `placement` and
`requires` work as before. Under older formats both kinds stay unknown.

**Templates.** They follow Rust. A string in `config` that contains `{{` or `}}` must be, after
trimming, exactly one `{{ path }}` with characters `A-Z a-z 0-9 _ . -`. The first segment `input`
means the whole input. Any other first segment names a member of the input. Later segments go through
objects only. The value is inserted once and never rendered again. `jsonSchema` is never rendered.

**Graph.** Both kinds may be ordinary steps, fan-out workers or joins. The entry rule does not change.
A gather node must be a fan-out join, may not state `input`, and the step that fans out must be a data
step with `noko/array-batch`. Otherwise the plan is refused with `Role_Conflict` at that step.

### Result text

Every data result is one line of compact JSON with members in byte order of their names, as Rust's
`serde_json` map writes it. It uses the escapes `\" \\ \b \t \n \f \r` and `\u00xx` for other control
characters. A branch `equals` compares these exact bytes.

## 6. Operations

`X?` means optional. An unknown member is always refused. "Array" means at most 10,000 entries.

| Operation | Config | Result |
|---|---|---|
| compose | `payload` object, `jsonSchema?` | the payload |
| transform | `input`, `steps` (≤ 32), `jsonSchema?` | `{"value":…}` |
| select | `items`, `whereAll?` (≤ 16), `sortBy?` (≤ 16), `limit?` 0..10000, default 10000 | `{"inputCount","items","matchedCount"}` |
| batch | `items`, `size?` 1..10000, default 1; `minItems?` default 0; `maxItems?` default 10000; `uniqueBy?` 1..256 bytes; `context?`; `maxBatchBytes?` 2..8000000, default 8000000; `bindItems?`; `jsonSchema?` | `{"batchCount","itemCount","items"}` with `context`, or `receipt` when bound |
| gather | `groupId` 1..1024 bytes, `selectedIdsFrom?` pointer ≤ 1024, `allowPartial?`, `join?`, `jsonSchema?` | `{"context","itemCount","items","selectedCount"}`, plus `failedItemIds` and `failedBatchCount` with `allowPartial` |

**Pointers.** At most 4096 bytes and 64 segments, with `~0` and `~1`. An array index is canonical
decimal. Transform and gather match object keys by canonical equivalence (NFD). Select and `uniqueBy`
match bytes.

**Transform steps.** Each step is an object with one member:

* `pick`: pointer. A missing value is an error.
* `project`: ≤ 256 fields, nesting ≤ 16. A field is a pointer, `{"nonEmpty":ptr}`, `{"from","fields"}`
  or `{"from","mapValues"}`. Missing is left out, null stays null. `nonEmpty` is false for missing,
  null and empty, true for a filled array or object, and an error otherwise. The whole step may spend
  100,000 work ticks.
* `map`: ≤ 256 fields. A field is a pointer, `{"literal":v}` or `{"path","default"?}`. Missing gives the
  default, else null.
* `filter`: exactly `{"path","equals"}`. A missing value excludes the row.
* `unique`: pointer to a string or integer. The first row wins. Anything else is an error.
* `take`: 0..10000. `1.0` is accepted.

Keys of one object that become equal after NFD are refused anywhere in `input` and `steps`.

**Select.** Conditions are `{"path","equals"|"in"|"notIn"}` on strings. A sort entry is
`{"path","default"?,"rank"?}` with ≤ 256 unique ranks. An unknown value sorts after all ranks. The
default replaces only a missing value; null is an error. Every row, also an excluded one, must have
usable values. Equal rows keep their order.

**Batch.** Batches are filled in order. A batch closes when it has `size` items, or when the next item
would push its encoded size over `maxBatchBytes`. The size counts the brackets and commas. An item that
cannot fit alone is an error. With `bindItems` (needs `uniqueBy`) the receipt is
`{"batchDigests":[…],"context":ctx|null,"identityKey":key,"version":1}`. A digest is the lowercase
SHA-256 of the batch's canonical JSON, in which only 64-bit integers are legal numbers.

**Gather.** The rules of `receipt.rs` apply unchanged to this join object:

```
{"groupId":G,"allBranchesCompleted":B,"context":RECEIPT,
 "branches":[{"index":0,"status":"completed","item":[…],"output":…},…]}
```

As in Rust, **the runner builds the join**, and a plan cannot forge it. Odin builds it from its own records:

| Member | Source |
|---|---|
| `groupId` | Id of the step that fans out |
| `context` | `receipt` in the stored result of that step's latest success before this join |
| `item` | The fan-out item text, parsed as JSON |
| `output` | The worker text, parsed as JSON, or as a string when it is not JSON |
| `status`, `allBranchesCompleted` | `completed` and `true`. A failed worker ends the run before the join |

If `config.join` is stated, its canonical bytes must equal the runner's join. Templates see the join
as the input.

Until N29, fan-out items are literals in the plan. Gather therefore works only when their text equals
the batches computed by the source step. The digests prove it. N29 passes the real items through the same
`Join_Source` (section 8.1) and changes nothing else here. The pure gather function already supports
failed branches, so partial gather waits only for N29's failure policy.

N29 status ([noko-dynamic-fanout.md](noko-dynamic-fanout.md)): `itemsFrom` and the real items in `Join_Source` are
written and type checked. Its build, tests, model, proof and black box checks have **not been run**, so the item
stays open. Partial gather is not part of it: a dynamic fan-out is fail-fast only.

**Schema.** Accepted keywords: `$schema title description type properties required
additionalProperties items enum const minLength maxLength minimum maximum minItems maxItems uniqueItems
anyOf oneOf allOf`. Depth ≤ 128, and the root must allow an object. Lengths count grapheme clusters
(`utf8.grapheme_count`). `pattern` is refused (section 7).

## 7. Differences from Rust

| Rust | Odin | Why |
|---|---|---|
| Results up to 8,000,000 bytes | 65,536, or 4096 as a worker | A run keeps texts in fixed buffers, and a step input is at most 196,633 bytes. Intermediate values keep Rust's 8,000,000 and 8 MiB limits |
| One error text for everything | A fixed reason word | Easier to repair, still free of user data |
| Bad config fails when the step runs | Config parts without templates are checked when the plan compiles | Earlier and before any effect |
| Duplicate JSON keys: last one wins | Refused | Silent data loss |
| Numbers become 64-bit floats, so `1.50` prints `1.5` and large integers lose digits | The spelling is kept. Equality and order compare exact decimal values | No precision loss. Differs only for numbers a float cannot hold |
| `schema.pattern` works, with two regex engines and time limits | Refused at compile time as `schema` | Odin's `core:text/regex` accepts another syntax, so a pattern could silently mean something else |
| JSON nesting 128 | 64 for texts, 128 after rendering | Same limit as the plan reader |
| Compose with `{{input}}` drops `_rielaInput`, `upstream`, `runtime` | Keeps them | Nothing adds them here; dropping would lose user data |
| Sleep gets its deadline from the host | `durationMs` in the plan | The Odin host has no other source for it |

## 8. Packages and public API

### 8.1 New package `odin/datastep`

Pure: imports `core:*` only, no `core:os`, `core:time` or threads. `flowplan`, `runhost` and `noderun`
import it.

```odin
Op       :: enum u8 {Compose, Transform, Select, Batch, Gather}
Input_As :: enum u8 {Json, Text}
Reason   :: enum u8 {None, Config, Input, Template, Pointer, Missing, Shape, Identity, Receipt,
                     Join, Schema, Limit, Cancelled, Out_Of_Memory}

MAX_CONFIG_BYTES    :: 262_144
MAX_VALUE_BYTES     :: 8_000_000
MAX_TRANSFORM_BYTES :: 8 * 1024 * 1024
MAX_JOIN_BYTES      :: 16_000_000
MAX_ROWS  :: 10_000
MAX_NODES :: 1_000_000   // JSON values created by one evaluation
MAX_WORK  :: 50_000_000  // ticks of one evaluation

op_id        :: proc "contextless" (op: Op) -> string          // "noko/json-compose"
op_of        :: proc "contextless" (id: string) -> (Op, bool)
reason_name  :: proc "contextless" (r: Reason) -> string       // lowercase, words joined by '_'
check_config :: proc(op: Op, config: string, a: mem.Allocator) -> Reason

Stop        :: struct {ctx: rawptr, check: proc(ctx: rawptr) -> bool} // nil check: never stops
Join_Source :: struct {group, source: string, items: []string}        // source: stored text of the fan-out step
Request     :: struct {
	op:       Op,
	config:   string,
	input:    string, // for Gather the engine's join text: an array of strings
	input_as: Input_As,
	join:     Maybe(Join_Source), // required for Gather, refused otherwise
	stop:     Stop,
}
// Writes the result into out. n is 0 unless reason is None. A result longer than out is Limit.
evaluate       :: proc(r: Request, out: []u8, a: mem.Allocator) -> (n: int, reason: Reason)
render_failure :: proc(dst: []u8, op: Op, r: Reason) -> int
```

| File | Content |
|---|---|
| `types.odin` | The declarations above |
| `value.odin` | `Value`, strict parser, writer, encoded size. Object members sorted by bytes, lookup by binary search |
| `number.odin` | Exact decimal compare and integer test on the source spelling |
| `work.odin` | `Work`: ticks, node count, stop poll every 1024 ticks, arena |
| `template.odin`, `pointer.odin` | Rendering; pointers |
| `compose.odin`, `transform.odin`, `project.odin`, `select.odin`, `batch.odin`, `gather.odin` | One operation each |
| `canonical.odin` | Integer-only check and SHA-256 (`core:crypto/sha2`) |
| `schema.odin` | Definition check and validation |
| `nfd.odin`, `nfd_table.odin` | Canonical decomposition; the generated table |
| `evaluate.odin` | `check_config`, `evaluate`, the join object, `render_failure` |

Details that are easy to get wrong:

* **Values are immutable and shared.** Rendering, pick and map store pointers to existing values and
  copy nothing. Size limits are charged by encoded length as in Rust's `Budget`, so shared data still counts
  each time it appears.
* **Work.** Charge one tick per visited value or compared member, one per 64 bytes compared, normalized,
  hashed or encoded, and at least one per row. `uniqueItems` is quadratic and is bounded only by this.
* **Numbers.** Normalize a spelling to sign, digits without outer zeros, and exponent. A number is an
  *integer* when the exponent is not negative and the value fits i64. Two numbers are equal when their
  normal forms are. An exponent outside ±400 is `Input`. Canonical JSON accepts only the
  spelling `-?(0|[1-9][0-9]*)` in i64 range, and not `-0`.
* **NFD.** Fully expanded mappings for 2061 code points, 388 runs of combining classes, and
  Hangul by arithmetic. Marks are ordered stably by class. ASCII skips all of it.
  `tests/data_steps/nfd_table.py` writes the table from Python `unicodedata` 15.1.0 (the pinned Python) and
  records that version.
* **Memory.** `evaluate` and `check_config` each use one `mem.Dynamic_Arena` on `a` and destroy it before
  returning. Nothing they return points into it. Every allocation is checked and gives `Out_Of_Memory`.
* **Order of checks.** Stop, then config shape, then input, then the operation, then schema, then size.
* The batch split is a separate function without JSON, so the Lean theorem matches it:

```odin
// sizes[i]: encoded bytes of item i. ends[k]: index after the last item of batch k.
batch_plan :: proc(sizes: []int, size, limit: int, ends: []int) -> (n: int, ok: bool)
```

### 8.2 `odin/flowplan`, `odin/flowplan/local`, `odin/planhost`

New files `kinds.odin` (section 4), `sleep.odin`, `data.odin`:

```odin
Sleep_View :: struct {duration_ms: u32}
sleep :: proc(p: ^Plan, i: Node_Index) -> (Sleep_View, bool)

Data_View :: struct {op: ds.Op, input_as: ds.Input_As, config: string} // borrows the plan's source
data  :: proc(p: ^Plan, i: Node_Index) -> (Data_View, bool)
```

* `Backing` gains `sleeps: [128]u32` and `datas: [128]Data_Record`, where
  `Data_Record :: struct {op, input_as, start, end: u32}` are source offsets of the config object.
* `schema_data` checks members, types, the op id and the config size. `lower_data` calls
  `ds.check_config` with `p.allocator`. A failure is `{code=.Invalid_Value, phase=.Resolution}` at
  the `config` token itself, never at a user-named key inside it. `Out_Of_Memory` keeps its own code.
  Only the final merged node is checked, not an overridden base node.
* `check_data` runs after `resolve_graph` in `lower` and applies the gather rule of section 5.
* `Capabilities` gains `kinds: bit_set[Node_Kind; u16]`, default empty. `admit` walks the used steps
  and denies a `gated` kind that is missing with the appended `Denial.Kind`.
* `run_caps` adds both kinds. All other profiles stay empty and so refuse them.
* `local/view.odin` lowers both kinds and counts `Plan.versioned`, the steps whose traits say `versioned`.

### 8.3 `odin/flowrun`

* `kinds.odin` as above. `Plan.versioned: int`.
* `plan_repeatable`: a switch over `kind_traits(n.kind).repeat` with `case .Never: return false`,
  `case .Declared: return n.repeatable` and `case .Always: return true`. Step 24 relies on the middle line.
* `Job.out` grows to `MAX_RESULT_BYTES`. `job_complete` and `job_verified` use
  `result_limit(job.eff.kind, job.eff.ticket.wave)`. Agents and commands therefore keep 4096.
* `effect_pool_begin_command` accepts every recorded kind except Agent. Its name stays.
* New file `step_job.odin`:
  `job_now_ms :: proc(job: ^Job) -> (now: u64, ok: bool)` reads `job.owner.host.now_ms`, the clock of
  the run deadline. Tests can replace it through `effect_pool_create`.

### 8.4 `odin/runstate`, `odin/runstore`, `odin/sessiondiff`

* `create`: `header.commands != fr.plan_versioned(plan)` is refused.
* `record_payload`: a success needs a blob when the kind is recorded and is either Agent or
  `h.commands`. A failure may have one when the kind has `evidence` and `h.commands`.
* `settle` and `check_command` use the traits and `fr.result_valid(kind, wave, data)`. Failure evidence stays
  within `fr.text_valid`.
* The three replay buffers grow to `MAX_RESULT_BYTES`, and their text test becomes
  `fr.result_valid(kind, wave, payload)` for a success and `fr.text_valid` for evidence.
* `can_repeat`, `decide_priority`, `replacement_wave`, all codecs and `sessiondiff/fold.odin` do not change.
  They already work from the header flag and `plan_repeatable`.

### 8.5 `odin/runhost`

New files:

* `step_host_darwin.odin`: `Step_Hosts`, `step_worker`, `step_hosts_release`, `step_failure_text`.

  ```odin
  // ok is false when the step cannot start. The coordinator then completes it as Internal.
  step_worker :: proc(s: ^Session, slot: int, kind: fr.Node_Kind, step: u32) -> (w: fr.Command_Worker, ok: bool)
  // The one-line JSON shown for a failed step. dst is a View row.
  step_failure_text :: proc(kind: fr.Node_Kind, evidence: []u8, dst: []u8) -> (n: int, ok: bool)
  ```
* `sleep_host_darwin.odin`: `sleep_prepare`, `sleep_work`.
* `data_host_darwin.odin`: `data_prepare`, `data_work`, and `join_source`, which finds the source result.
* `versioned_run.odin` (pure): `versioned_request_ok :: proc(req: Request, typed: bool) -> bool`. It is
  false with `pause_uncertain`, progress, prompt, profile, snapshot, inputs, `allow_model`,
  `durable_window` or `typed`. These are the combinations that commands already refuse.

  `typed` means the run came through `execute_with_turns` (`s.typed != nil`). `Request` does not hold
  this, and `execute.odin:543` stops a typed run only when it has `--commands`. Without the argument, a
  typed plan with an agent and a data step would write the HTTP fingerprint into an ordinary binding,
  which no typed reopen accepts. The parameter has no default, so no caller can forget it.

  `durable_window` returns before this check (`execute.odin:457-466`) and a snapshot is admitted by the
  catalog profile. Both are refused there, by capabilities. The rule names them as a second barrier.

`execute.odin` must now separate two questions that commands had answered together:

| Question | Test |
|---|---|
| Does this run use version 4 records? | `fr.plan_versioned(plan)` on create, `header.commands` on reopen |
| Does this run need `--commands`? | `plan.commands > 0` |

## 9. Records and compatibility

No new bytes. A run with a sleep or data step writes journal header version 4 and the binding
`NOKOPLN1` with an embedded version-two header (`docs/migration/noko-command-steps.md` section 7).
Its fingerprint is the ordinary `grant_fingerprint`, unless the plan also has command steps; then it is
`command_fingerprint`.

| Reader | A store with a sleep or data step |
|---|---|
| Binary before N02 | `unsupported_validate`, writes nothing |
| Base binary (N02) | Knows the binding, then refuses the frozen source with `invalid_plan`, exit 1. Expected from reading `execute.odin:1249`; `check.py records` tests it |
| Older session maintenance | Skips the run as unsupported (`session_maintenance_darwin.odin:553`) |

A plan without a versioned kind writes the same bytes as before. Command runs also keep theirs.

## 10. Invariants

1. **Same input, same bytes.** A data result depends only on op, config, input and, for gather, the join.
2. **Nothing is recomputed on replay.** The stored blob is the result.
3. **A result is accepted once**, from the highest attempt, however often the step ran.
4. **Stops win.** Cancel is tested before a sleep's end and before every publication. A cancel or deadline is
   decided before a repeat.
5. **No launch right is created.** These kinds never make `has_grant` or `command.granted` true. A plan that
   also has agents or commands still needs their grant before a repeat.
6. **Bounded work.** Every evaluation ends within `MAX_WORK` ticks and polls for a stop.
7. **Templates are applied once.** Text from the input is never read as a template.
8. **A plan cannot forge a join.** Receipt, items and outputs come from the runner's records.
9. **No user data in errors.** Evidence holds only `status`, `op` and `reason`.
10. **Closed surfaces stay closed.** Every surface that does not name a new kind refuses it before any effect.
11. **Old bytes keep their meaning** (section 9).

## 11. Ownership and failure paths

```
coordinator: dispatch_one ─ step_worker ─ data_prepare fills Data_Slot ─ pool job starts
worker:      data_work reads Data_Slot and job.eff.input ─ evaluate ─ job_command_done
coordinator: effect_pool_join ─ deliver ─ stage_result ─ append Complete
```

```odin
@(private)
Data_Slot :: struct {
	a:       mem.Allocator,
	view:    fpl.Data_View, // lifetime: owned by s.admitted.handle, released after the pool is destroyed
	join:    bool,
	group:   string,        // lifetime: owned by s.plan
	items:   [fr.MAX_ITEMS]string, // lifetime: owned by s.plan
	n_items: int,
	source:  [fr.MAX_RESULT_BYTES]u8,
	source_n: int,
	limit:   int,
	out:     [fr.MAX_RESULT_BYTES]u8,
}
```

The session owns the slots. They are allocated once, zeroed on release, and released where `command_release` is
called today, after the pool is destroyed. No new thread is created: the pool's thread code is reused.

| Event | Journal | Run ends |
|---|---|---|
| `evaluate` gives a result | `Complete/Success` with the text | continues |
| Any reason except the next three | `Complete/Failed` with evidence | `failed` |
| `Out_Of_Memory` | `job_command_lost(job, true)`, so `Complete/Internal` | `internal` |
| `Cancelled`, or a stop during sleep | `job_command_stopped`; the coordinator's sample decides | `cancelled` or `timeout` |
| Slot or source result unavailable | Not started, `Complete/Internal` | `internal` |
| Sleep clock unavailable or `now + duration` overflows | `job_command_lost(job, true)` | `internal` |

**Sleep loop.** First test `job_cancelled`, then compare the clock, then `time.sleep` for the smaller of
20 ms and the rest. So a cancel wins even when the time is already over.

**Crash.** Before the Complete record is committed, `resume` issues a new attempt. A blob written before the crash
stays unused, because its name includes the attempt. After 32 replaced attempts beyond the step limit the
run ends `ambiguous`, as for commands.

**Resume without a grant** is allowed when the plan has neither agents nor commands.

## 12. Files

New: the files of section 8.1; `odin/flowplan/{kinds,sleep,data}.odin`; `odin/flowrun/{kinds,step_job}.odin`;
`odin/planhost/cli/kind_views.odin`;
`odin/runhost/{step_host_darwin,sleep_host_darwin,data_host_darwin,versioned_run}.odin`; `odin/noderun/data.odin`;
`odin/runhost/data_step.qnt`; `odin/runhost/data_replay/main.odin`; `odin/datastep/proofs/Batch.lean`;
`tests/data_steps/{names.py,check.py,mutations.py,nfd_table.py,consumer/main.odin,fixtures/}`; a `_test.odin`
file beside each new unit.

| Changed file | Change |
|---|---|
| `flowplan/{graph,schema,plan,execution,inspect,diagnostic}.odin` | Rows of section 4.2; trait tests in `check_policy`, `resolve_graph`, `project` |
| `flowplan/local/view.odin` | Two kinds, `versioned` |
| `flowrun/{plan,run,command}.odin` | Section 8.3. `run.odin` has 936 lines and must stay under 1000 |
| `runstate/{journal,transition,command_step,window_bridge}.odin`, `runstore/{replay,replay_stream_darwin,validate_append}.odin` | Section 8.4 |
| `runhost/{execute,coordinator,result,root_result_darwin,command_host_darwin,report,types,rerun_selection}.odin` | Section 14, steps 16 to 20 |
| `planhost/planhost.odin`, `planhost/cli/cli.odin` | `run_caps`; one call |
| `noderun/{plan,render}.odin`, `noderun/host/host_darwin.odin` | Section 14, step 22 |
| `nodecatalog/catalog.odin`, `webhost/editor_darwin.odin`, `cmd/noko/{call_step,direct_run,console_inventory,web_console}_darwin.odin` | One line each |
| `tests/nodecatalog/mutants.py`, `tests/single_node_execution/mutants.py`, `tests/workflow_description/check.py` (`:126` and `:245`), `odin/planhost/check.py` (`:313`), `odin/flowplan/tests/replay_controls.py` (`:67-71`) | They copy `flowplan` without its new import `datastep`. Add it |
| `odin/flowplan/tests/boundaries.py` | It compares the exact import closure. Add `odin/datastep` to both expected sets (`:58-59`) |
| `tests/nodecatalog/check.py` | Repair the kind comparison |
| `tests/command_steps/mutations.py` | Control M1 edits the line of `plan_repeatable` that this slice rewrites. Give it the new line |
| `mise.toml` | The new task and one word in `[tasks.test]` |

`cmd/noko/main.odin`, `operator` and `connectors/catalog` do not change.

## 13. Lean and Quint

**Lean**, `odin/datastep/proofs/Batch.lean`, because the byte arithmetic is easy to get wrong by one.
Model `plan (size limit : Nat) : List Nat → Option (List (List Nat))` with the greedy rule and
`cost b = 2 + b.sum + (b.length - 1)`. For `size ≥ 1` and `limit ≥ 2` prove:

1. `plan … xs = some bs → bs.flatten = xs`: no item is lost, added or moved.
2. `plan … xs = some bs → ∀ b ∈ bs, b ≠ [] ∧ b.length ≤ size ∧ cost b ≤ limit`.
3. `plan … xs = none ↔ ∃ x ∈ xs, x + 2 > limit`.

No `sorry`, no new axioms. `check.py pure` compares `batch_plan` with an independent Python version, which
connects the theorem to the code by testing only.

**Quint**, `odin/runhost/data_step.qnt`, copied in style from `command_step.qnt`. One literal step, then
one step that is always repeatable. State: `sleep, granted, needsGrant, rev, phase, attempt, high, cause,
owner, right, running, reply, due, accepted, stopped`. Actions: reserve, dispatch, start, finish(ok), due,
complete, cancel, deadline, crash, recover(sampled cancel, grant), late reply. Invariants:

* `acceptedOnce`: success names the highest attempt, and only one attempt is accepted.
* `crashNeverAmbiguous`: a recovery below the attempt cap never ends `ambiguous`.
* `stopsAreFinal`: after cancel or timeout no attempt is issued.
* `cancelBeatsDue`: a cancelled sleep never succeeds, even when `due` holds.
* `grantGate`: with `needsGrant`, a repeat happens only with `granted`.

`odin/runhost/data_replay` replays every trace against `rs.create`, `rs.prepare`, `rs.can_repeat` and
`runhost.consume_start` and compares every field. Runs: success, failure, crash in each phase, cancel
against due, cancel against repeat, late reply.

JSON handling, templates and schema get no proof. They are tested against an independent reference.

## 14. Implementation instructions

Work in this order. After each step run `odin check` on the packages you touched with `-vet`
(`-no-entry-point` for libraries). Only that and the type check script are allowed in this phase.

1. Read `noko-command-steps.md` sections 6 to 8, the safety `SKILL.md` and the sections of its `GUIDE.md`
   about threads, returned values, allocation and borrowed memory.
2. Create `odin/datastep/{types,work,value,number}.odin`. The parser accepts one value and white space only.
   It refuses depth over 64, duplicate keys, bad UTF-8 and lone surrogates. Provide `encoded_size`
   and `write` from one shared walk, so that they cannot disagree.
3. Create `nfd_table.py`, generate `nfd_table.odin` (under 1000 lines, 16 values per line) and write `nfd.odin`.
   Python may be run for this; it is not one of the forbidden tools. Give the generator a `--check FILE` mode.
4. Create `template.odin` and `pointer.odin`. Compile a pointer once and reuse it for every row.
5. Create `canonical.odin`, `batch.odin`, `compose.odin`, `select.odin`, `transform.odin`, `project.odin`,
   `gather.odin`, `schema.odin` from section 6 and the Rust files of section 2. Read the Rust text; this
   document does not repeat each check.
6. Create `evaluate.odin`. `check_config` parses the config, checks the member names and checks each member
   whose subtree holds no template with the same functions `evaluate` uses. It checks template syntax
   everywhere except in `jsonSchema`.
7. Write the unit tests of section 15.1, including one test per operation with an allocator that fails
   at the first, second and every later allocation.
8. `flowplan/graph.odin`: explicit enum values, two `node_kind` lines. Create `kinds.odin`. In
   `check_policy` replace the kind list by `case .Literal`, `case .Pass`, `case .Fail: continue`, and
   `case: bound = kind_rules(node.kind).bound`. Replace the join and `input` tests by the rules.
9. `flowplan/schema.odin` `schema_node`: replace the two literal lists. Accepted kinds are the first four
   names of `KIND_NAMES`, or all with `s.commands`. The member named like the kind is required for
   every kind from `command` on, and refused otherwise. `Fields.values` has 11 places and the
   node now has 10 members. Raise the array to 24 so that siblings do not collide there.
10. Create `sleep.odin` and `data.odin`; add the `Backing` fields, `lower_kind`, `check_data`, `kinds` in
    `Capabilities`, `Denial.Kind`, the upper bound in `format_diagnostic`, and the names `sleep`, `durationMs`,
    `data`, `op`, `config`, `inputAs` in `safe_field`. Keep the size asserts true.
11. `flowrun/plan.odin`: explicit enum values, `Plan.versioned`, `plan_repeatable`; move the text rule into
    `text_ok`. Create `kinds.odin` and `step_job.odin`.
12. `flowrun/run.odin`: `Job.out`, `job_complete`, `job_verified`, refusing default in `dispatch`.
    `command.odin`: the kind test in the begin procedure.
13. `flowplan/local/view.odin`: two `case` lines. After the step loop, count `versioned`.
14. `runstate`: section 8.4. In `settle`, handle recorded kinds before the switch and keep Literal, Pass and Fail
    in it. Update the comment of `Header.commands`.
15. `runstore`: the three buffers and text tests. The kind and wave come from
    `rec.event.key.ticket` and the plan. The window overflow branch keeps `fr.text_valid`.
16. `runhost/result.odin`: `result_reader` allows `min(len(dst), fr.MAX_RESULT_BYTES)` bytes and tests the text
    with `fr.text_ok`. `stage_result` does the same and uses a 64 KiB buffer. The buffer in
    `root_result_recheck` grows too. The exact limit per kind is enforced by runstate.
17. Create the four runhost files. `step_worker` contains the command case too, moved from
    `coordinator.odin:1242-1246`. `join_source` walks `s.head.receipts` down from the join's serial, takes the first
    `Success` of the source step with `wave == 0`, and reads its blob through `result_reader` with that receipt's
    ticket and attempt. The source step is the one whose successor is `.Fanout` with this join.
18. `coordinator.odin`: use the traits at `:373` (evidence), `:581` and `:769` (`result_limit`,
    `result_valid`), `:791` (recorded and not Agent), `:948` (input) and `:1194` (not recorded). Replace the
    command branch at `:1242` by one branch that calls `step_worker` for every recorded kind except Agent.
    `has_auth` needs no change.
19. `execute.odin`:
    * After `apply_access_rule(plan, s.rule)` in the create path, refuse
      `fr.plan_versioned(plan) && !versioned_request_ok(req, s.typed != nil)`. This must come before
      `prompt_run`. The code is `denied` when `plan.commands > 0`, as today, and `unsupported` otherwise.
      `http_typed_entry_refuses_a_command_grant` expects `denied` and must not change.
    * `header.commands = fr.plan_versioned(plan)`, and choose `build_binding_command` by `header.commands`.
    * Line 1279: compare with `fr.plan_versioned(plan)`.
    * Line 1398: refuse `req.commands` when `plan.commands == 0`. Line 1402: test `plan.commands > 0`.
    * Lines 543, 626, 720, 1454 and 1483 keep `plan.commands`: they are about consent.
    * Call `step_hosts_release` next to `command_release`.
20. Views: `Command_Failure` gains `kind`. `fill_command_failures` loops over failed receipts and calls
    `step_failure_text`. `report.odin` prints rows of kind Command under `commandFailures` exactly as now, and
    all others under `stepFailures`, after it.
21. Turn the lists of section 4.2 into refusing defaults. The message for other kinds is
    `this step kind needs a durable run`; the text for commands stays. `web_console_node_names` becomes `#sparse`.
22. `noko node run`: create `noderun/data.odin`. `builtin_of` accepts `sleep` and all data ops except gather.
    Generate a `noko-plan-2` plan with a literal `input` node (the canonical variables, at most 4096 bytes) and
    a `node` step. `--config` is the `sleep` object or the data config, written with `put_value`. `Prepared` gains
    `op: Maybe(ds.Op)`, and its buffer size follows the config size. Raise `MAX_OUTPUT_BYTES` to 128 KiB and
    `Capture.buf` to `fr.MAX_RESULT_BYTES`. Allocate the capture on the heap. `render` treats sleep and
    data like pass: the bytes must be an object and are written back with `put_value`.
23. `planhost/cli/kind_views.odin` writes `stepKinds` for gated kinds only; `cli.odin` calls it once after
    `commandSteps`.
24. Repair the test scripts named in section 12:
    * `boundaries.py`: add `DATASTEP = "odin/datastep"`. The expected sets become `{CORE, ACCESS, DATASTEP}` and
      `{CORE, REPLAY, RAVEN, ACCESS, DATASTEP}`. Keep the comparison exact.
    * `replay_controls.py`: copy the non-test sources of `odin/datastep` as it copies `odin/agentaccess`, and
      correct the comment "flowplan's one local import".
    * The other copying scripts: add `datastep` to each package list.
    * `tests/nodecatalog/check.py`: compare the spellings of both enums with each other, and `BUILTINS` with the
      kinds that `add_builtins` really adds.
    * `tests/command_steps/mutations.py` M1: replace `case .Declared: return n.repeatable` by
      `case .Declared: return true`. Its check and expected text stay.
    * Search `odin`, `tests` and `scripts` once more for scripts that copy single packages, and for mutation
      controls whose original text you changed.
25. Write the model, the replay, the proof, the checks, the mutation controls and the mise task. Append
    `"verify:data-steps"` to the end of `depends` in `[tasks.test]`.
26. Run the safety checker with `--base eb1e6b29315e051afce3d61a06a68795df273aed` and the type check script. Write
    `implementation.md` in the notes directory. List every test, model and proof as NOT RUN.

## 15. Acceptance tests

Expected values are written by hand, taken from the Rust tests, or computed by Python code in `check.py`
that shares nothing with the Odin code. No expected value may be copied from Odin output.

### 15.1 Units

| Area | Cases |
|---|---|
| Templates | `{{x}}`, `{{input.x.y}}`, surrounding spaces, `a{{x}}`, `{{x}}{{y}}`, `{{}}`, `{{x..y}}`, `{{list.0}}` refused; input text `{{secret}}` stays literal |
| Compose | Rust vectors; member order: `{"b":1,"a":2}` gives `{"a":2,"b":1}`; `1.50` stays `1.50` |
| Batch | `[1,2,3]`, size 3, 5 bytes gives `[[1,2],[3]]`; one byte less gives `[[1],[2],[3]]`; an item that needs one byte more than fits is refused; empty bound batch; duplicate id |
| Canonical | Digest of `[{"id":"a"}]` is `3f2d3382920cf76f6c108c87a501b0c6742601774c5db8bd3d71732299a9d852`; `1.5` and `-0` refused |
| Transform | Every vector of `data_transform_select.rs`, except the three with inputs over 196,633 bytes; those run with a smaller internal budget |
| Select | Rust vectors; null with a default; duplicate rank; unknown rank last; an excluded row without a sort key fails |
| Gather | Round trip, reordered branches, forged item, repeated index, foreign selected id, partial with `failedItemIds:["b"]`, `complete` that contradicts the failures |
| Schema | Each keyword accepted and rejected once; `pattern`, `not` and `multipleOf` refused; `maxLength:1` accepts `e` + U+0301 |
| Numbers | `1.0 == 1`, `9007199254740993 != 9007199254740992`, `1e400` accepted, `1e401` refused |
| Limits | Output exactly at and one over the buffer; depth 64 and 65; work limit; stop during a transform |
| Plan | Both kinds in `noko-plan-2`, refused in both older formats; every wrong member; gather that is not a join; denial by each other profile; diagnostics never hold a config key |
| Records | Version 4 header for a data-only plan; a header without the flag is refused; 65,536 bytes accepted, 65,537 refused; worker 4096 and 4097; agent and command still 4096 |

`[1,2]` encodes to 5 bytes, which is where the batch expectation comes from.

### 15.2 Whole runs (driver and `noko`)

| Case | Expected |
|---|---|
| Plan of section 3 with `pass` instead of the agent | The exact text of section 3, item 3 |
| Branch on a compose result | The step chosen by the exact text |
| Batch with receipt, two literal items, `pass` workers, gather | Items in batch order. After changing one literal: `failed`, reason `receipt` |
| Sleep 300 ms | Success after at least 300 ms |
| Sleep 60 s, cancel after start | `cancelled` within 5 s |
| Sleep 60 s, deadline 500 ms | `timeout` |
| SIGKILL during sleep, then resume without options | A second attempt, `succeeded` |
| Driver cut after the blob, before Complete | Resume succeeds. The result comes from the new attempt |
| Agent plus data step killed in the data step, resume without grant | `denied`, journal bytes unchanged |
| Data-only plan with `--commands DIR`, or with an agent grant | `denied`, store stays empty |
| Each refused combination of `versioned_request_ok` that the command line can state | Refused, store stays empty |
| Typed HTTP run of an agent plus a data step (unit test in `runhost`, through `execute_with_turns`) | `unsupported`; no lease, settlement or redemption; `status` then answers `missing_read` |
| Failing data step | `stepFailures` as in section 3; a marker string in the input appears nowhere in the output |
| Command fixtures of N02 | Same bytes and decisions as before |
| A data store with the base binary | Refused, no file changes |
| Every other surface of section 4.2 | Refused before any effect |
| `noko node run` for each op and sleep; gather | Exact output; gather is unsupported |

### 15.3 Mutation controls

Each edits one line of a staged copy. The unedited copy must pass first. The named check must then fail
for the stated reason.

| # | Mutation | Must be caught by |
|---|---|---|
| M1 | `batch_plan` counts no comma | Batch, 5-byte case |
| M2 | Rendered values are rendered again | Template, literal `{{secret}}` |
| M3 | Sleep compares the clock before the cancel | Cancel with an expired time (fake clock) |
| M4 | `.Data` repeat rule becomes `.Never` | SIGKILL then resume |
| M5 | `result_limit` ignores the wave | Worker with 4097 bytes |
| M6 | `step_failure_text` returns the input text | Marker string case |
| M7 | Gather skips the digest comparison | Changed literal case |
| M8 | `run_caps` kinds also added to `local_caps` | Run without a store must refuse |
| M9 | The model's cancel no longer beats `due` | Quint invariant `cancelBeatsDue` |

### 15.4 Mise task

Append after `[tasks."verify:command-steps"]`:

```toml
[tasks."verify:data-steps"]
description = "Sleep and data steps: JSON operations against an independent reference, plan grammar, versioned records with the base binary, batch proof, Quint life cycle with production replay, crash recovery, refusals on other surfaces, node run and mutation controls"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:noko-check"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
. scripts/check-modes.sh
root=$(python3 -B scripts/odin_paths.py)
scratch=$(mktemp -d "$root/run.XXXXXXXX")
trap 'chmod -R u+rwx "$scratch"; rm -rf "$scratch"' EXIT
# HOME stays for the pinned tool caches. Every product child gets its own HOME.
export TMPDIR="$scratch" TMP="$scratch" TEMP="$scratch"
here="$(pwd -P)"
work="$RAVEN_RUN_DIR"
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/datastep --forbid vendor --forbid odin/flowplan --forbid odin/flowrun --forbid odin/runstate --forbid odin/runhost --forbid odin/cmd
python -B "$deps" odin/flowplan --require odin/datastep --forbid odin/flowrun --forbid odin/runhost --forbid vendor
python -B "$deps" odin/runhost --require odin/datastep --forbid odin/cmd --forbid vendor/raven
python -B tests/data_steps/nfd_table.py --check odin/datastep/nfd_table.odin
opts="-vet -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"
for mode in $check_modes; do
  mkdir "$work/$mode"
  for suite in datastep flowplan flowplan/local runstate sessiondiff noderun; do
    odin test "odin/$suite" $opts -o:"$mode" -out:"$work/$mode/$(echo "$suite" | tr / -)-tests"
  done
  for row in flowrun:4 runstore:2 runhost:5; do
    package="${row%:*}"; count="${row#*:}"
    fixture=$(mktemp -d "$work/$mode/$package.XXXXXXXX")
    mkdir "$fixture/.raven"
    names=$(python -B tests/data_steps/names.py "$package" "$count")
    out=$(cd "$fixture" && odin test "$here/odin/$package" $opts -o:"$mode" -define:ODIN_TEST_NAMES="$names" -out:"$work/$mode/$package-tests" 2>&1) || { echo "$out"; exit 1; }
    echo "$out"
    echo "$out" | grep -Eq "Finished $count tests?"
  done
  odin build tests/data_steps/consumer -vet -vet-packages:main,datastep -o:"$mode" -out:"$work/$mode/consumer"
  odin build odin/runhost/tests/driver -vet -vet-packages:main,runhost,datastep -o:"$mode" -define:RUNHOST_DRIVER=true -out:"$work/$mode/driver"
done
.raven/raven lean prove odin/datastep/proofs/Batch.lean
model=odin/runhost/data_step.qnt
.raven/raven quint check "$model"
quint test "$model" --backend rust --match '_run$' --seed=12345
RAVEN_RUNNER=odin/runhost/data_replay .raven/raven quint test "$model" safe 1000 60 12345
python -B tests/data_steps/check.py pure "$work/none/consumer" "$scratch"
python -B tests/data_steps/check.py records "$work/none/driver" "$scratch"
python -B tests/data_steps/check.py process "$work/none/driver" "$scratch"
if [ -n "$check_release" ]; then
  python -B tests/data_steps/check.py pure "$work/speed/consumer" "$scratch"
fi
python -B tests/data_steps/check.py process "$check_noko" "$scratch"
python -B tests/data_steps/check.py noko "$check_noko" "$work/none/driver" "$scratch"
python -B tests/data_steps/mutations.py "$scratch/mutations"
'''
```

`names.py` has the form of `tests/command_steps/names.py` and holds exactly these tests:

| Package | Tests |
|---|---|
| `flowrun` | `kind_traits_keep_the_agent_and_command_rules`, `a_data_job_keeps_its_larger_result_only_outside_a_wave`, `the_pool_starts_every_recorded_kind_but_agent`, `job_clock_is_the_pool_clock` |
| `runstore` | `a_data_result_replays_at_its_limit_and_not_above`, `a_worker_result_keeps_the_small_limit` |
| `runhost` | `a_cancelled_sleep_never_succeeds`, `versioned_runs_refuse_other_run_modes` (each field and `typed` alone), `http_typed_entry_refuses_a_data_step`, `the_join_source_is_the_latest_success_of_the_fanout_step`, `step_failures_hold_no_input` |

## 16. Left open on purpose

| Item | Why |
|---|---|
| `noko/json-route` | Not named in this slice. A branch on a compose result covers its use |
| Schema `pattern` | Needs a regex engine with Rust's syntax (section 7) |
| Data and sleep steps in a run without `--store` | That scheduler has 4096-byte texts and no worker for injected kinds |
| Dynamic items in a run | N29: written, not yet built or tested ([noko-dynamic-fanout.md](noko-dynamic-fanout.md)) |
| Partial gather | Needs a failure policy that N29 leaves open |
| Results over 65,536 bytes | Need results outside the fixed buffers |
| Listing the new ops in `noko node list` | The catalog lists node kinds, not operations. `node run` accepts the ids |
| `noko task run` using these operations | Another command with its own stored format |
| Remaining sleep time after a crash | Section 5 |

Gekko gaps: none.

## 17. What was and was not checked

Done: read the Rust and Odin sources named above, and counted the Unicode data with the pinned Python
(`unicodedata` 15.1.0: 2061 mappings without Hangul, 388 class runs). The type check script passed on
the tree with only this document added, so it says nothing about the design itself.

Not run: every build, test, proof, model and program.

Most likely to need attention in the first real run:

1. Stack use. Replay contexts hold a 64 KiB buffer, and some readers run on server threads.
2. The base binary's exact refusal code for a data store (section 9).
3. Scripts that copy `odin/flowplan` without `odin/datastep`. Section 12 lists all that a search of `odin`,
   `tests` and `scripts` found. A list built in another way could have been missed.
4. Tests that pin the size of `Job` or `Runner`, the diagnostics, or the list of kinds.

## Implementation status (2026-12-26)

Written: `odin/datastep`, the `sleep` and `data` node kinds under `noko-plan-2`, their durable run,
resume, header version 4, failure reports, the refusals on other surfaces, `node run`, the Quint
model with its replay program, the batch proof, unit tests, `tests/data_steps` and the mise task
`verify:data-steps`.

Checked: the type check and the safety rules only. **No unit test, program check, mutation control,
model run, replay or proof has been run**, so audit item N25 stays open.

Differences from the design above:

* `step_worker` takes the dispatch ticket, not the step number.
* Rerun refuses a sleep or data run (`Unsupported_Carry`) in `rerun_selection_darwin.odin`, before
  any durable write. Without this the run would have reached rerun.
* There is no `tests/data_steps/fixtures/`: stored bytes can only be written by a built driver. The
  `records` check covers refusal by the base and older binaries only.
* `noderun` reads a data step's configuration to a depth of 64.
