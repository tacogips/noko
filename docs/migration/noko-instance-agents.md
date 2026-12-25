# Instances run agent workflows and apply their node settings (N09)

Base: `a7b0d28`. Rust reference: `git show 3c7ee38:src/composition/instances/execution.rs`,
`.../control.rs` and `crates/core/noko-workflow/src/instance.rs`.

This design was written by reading only. No build, test, proof, model, replay or product run
was made. Every check below is **NOT RUN**. The implementer records them that way in
`notes/implementation.md` as well.

Implementation status (2026-12-25): written as designed, type checked only.
Unit tests, the Lean proof, the Quint model and replay, the process journeys and
the mutation controls are **NOT RUN**. Section 10 stays open.

## 1. Verified gap

| # | Fact in the current code | Where |
|---|---|---|
| G1 | Instance admission accepts compute roles only, so a workflow with an agent node is `DefinitionDenied` at create, reload and catalog admission. | `odin/instances/service_darwin.odin:24` |
| G2 | Reload and run compile through `rh.pinned_digests`, which refuses every plan with agents. Run executes with `rh.pinned_execute`, which has no grant. | `odin/cmd/noko/instance_execution_darwin.odin` (`reload_instance`, `visit_run`, `run_instance`), `odin/runhost/instance_darwin.odin:43,74` |
| G3 | `run` accepts only `--if-revision R [--wait]`. There is no way to name an agent executable. | `instance_execution_parse`, case `.Run` |
| G4 | The stored configuration document (`nodePatches`, `workingDirectory`, ...) is **silently ignored**. Reload and run look only at `row.env.count`. `instance_of` drops the document and `Key_View` has no field for it. | `visit_reload`, `visit_run`; `odin/instances/service_darwin.odin` `instance_of`; `odin/instances/execution_darwin.odin` `Key_View` |
| G5 | The help says that only literal plans run. | `odin/cmd/noko/instance_darwin.odin:14-37`, `instance_execution_darwin.odin:18-32` |

What already exists and is reused: document validation and canonical backend spellings
(`odin/instances/configuration.odin`), the reservation decision (`odin/instanceexecution`), one
private run store per session, `runhost`'s trusted launch (`launch_prepare`, `launch_execute`),
and `pinned_observe` / `pinned_cancel` / `pinned_journaled`, which accept any `Plan_1` binding
and therefore also an agent run.

An agent can never be the entry step: the compiler requires a literal or fail node there
(`odin/flowplan/graph.odin:391`). So `{"nodes":[{"id":"n","kind":"agent"}]}` with `n` as entry is
`InvalidDefinition`, before and after this change. Three existing assertions expect
`DefinitionDenied` for it and look stale already (section 9.4).

### Rust behaviour and where this design differs

| Rust | Here | Reason |
|---|---|---|
| Node patches `model`, `effort`, `executionBackend`, `agentSandbox` change the node payload. | `agentSandbox` is applied per node. `model`, `effort`, `executionBackend` are applied when one grant can satisfy every agent node. Otherwise the run is refused by name. | A durable run has one grant with one route, one model and one effort. A per-node grant needs a change in `runhost`, which this slice may not edit. |
| `effort` low, high, xhigh | Refused by name. `medium` works on Claude Code and Codex. | `fr.Grant` has only `effort_medium` (`odin/flowrun/run.odin:85`). |
| Server path refuses unsupported fields with `Unsupported instance configuration fields: a, b` and "never silently discards them". | Same rule and same wording, for the fields in section 3 I4. | Parity. |
| The executable is found by the server. | The operator names it with the existing launch grant. | Odin's rule for every launch: explicit `--authorize-launch`. |
| `working_dir = cwd.join(p)` | `workingDirectory` must equal the grant's `--workdir`. | The stored text is not authority to choose a folder. Equality never discards it and never widens the grant. |
| Patch on a non-agent node is stored in its payload. | Refused. | It would have no effect. |
| Last 100 settled runs, `allowOverlap`, async run | Unchanged from today: 100 listed, no overlap, foreground. | Outside this slice (section 10). |

## 2. User journey

```
noko instance create ... --identity nightly --workflow report --definition /p/report.json --display-name N --if-revision 0
#   report.json: literal step -> agent step. Row revision 1.
#   (GraphQL) updateWorkflowInstance ... configuration.nodePatches = {"a":{"agentSandbox":"read-only","model":"M"}}
#   Row revision 2.
noko instance reload ... --identity nightly --if-revision 2 --definition /p/report.json
noko instance run    ... --identity nightly --if-revision 2 --wait \
     --authorize-launch --claude /abs/claude --workdir /abs/work --home /abs/home
{"sessionId":"1","revision":"2","planInstance":"<64 hex>","status":"completed"}
noko instance executions ... --identity nightly
noko instance cancel ... --identity nightly --if-revision 2 --session 1     # from a second terminal
```

The agent runs with model `M` and at level `read-only`. An agent node that states no level and has
no patch keeps the workflow default, full access. Output fields and exit codes do not change:
0 completed, 1 failed, cancelled or refused, 2 usage.

`run` grammar (fixed order):

```
--identity I --if-revision R [--wait] [[--max-steps N] [--deadline-ms N] GRANT]
GRANT: exactly the grant of `noko workflow run --store`
  --authorize-launch --claude EXE --workdir WD --home H [--model M]
  --authorize-launch --workdir WD --default-profile ID (--profile ID EXE PRIVATE_ROOT --grant-model M){1,3}
```

The budget flags are valid only together with a grant, because `pinned_execute` has fixed budgets.

## 3. Invariants

- **I1 One admission.** Create, reload and catalog admission accept `Compute` and `Assistant`
  roles. Dependencies and the `Reviewer` role stay `DefinitionDenied`. Reload also refuses a plan
  with a question or an advisory step as `DefinitionDenied`.
- **I2 Birth.** The first reload compares the digests of the *authored* file with the row binding,
  as today. Patching never makes a foreign definition match.
- **I3 What is selected is what runs.** The selection stores the *applied* source (after
  `agentSandbox` patches) and its digests. The record, the run binding and `pinned_observe` all
  use those digests.
- **I4 Nothing is dropped silently.** Every present configuration field is applied or refused by
  name before a reservation. Refused as unsupported: `environmentFilePath`,
  `environmentResolution`, `environmentVariables` (non-empty), `defaultVariables` (non-empty),
  `nodePatches.sandbox`, `nodePatches.effort` other than `medium`, `nodePatches.executionBackend`
  with `cursor-cli-agent` or `official/*`, and `workingDirectory` for a plan without agents.
- **I5 Exact nodes.** Each patched key names an existing agent node, even when its patch is empty.
- **I6 Access.** After patching, every node with an `agentSandbox` patch has exactly that stated
  level; every other node keeps its access; workflow id, node, step, edge and agent counts are equal.
- **I7 One grant satisfies all.** The model, effort and route used for the run equal the
  requirement of every agent node. Otherwise there is no reservation, directory or process.
- **I8 Stale settings do not run.** A configuration update increments the row revision, so the old
  selection is `Unselected`. Run also re-applies the document to the saved source and needs
  identical bytes. This catches a selection made by an older binary that ignored patches.
- **I9 Consent.** A plan with agents needs a grant (`LaunchNotAuthorized`); a plan without agents
  refuses one (`LaunchNotNeeded`).
- **I10 Reservation.** Unchanged: at most one active run per key, settled only from confirmed
  saved state, and released only while no journal exists.
- **I11 Privacy.** Refusals contain fixed words, route names, level names and configuration field
  names. They never contain a patch key, a configured value or a path.

## 4. Packages and API

### 4.1 New pure package `odin/instancepatch`

Imports `core:*`, `odin/agentaccess` and `odin/flowplan` only. No SQLite, `runhost`, `flowrun`,
`adapter`, `instances`, `cmd` or `vendor`.

```odin
package instancepatch

MAX_NODES  :: 16                // instances.KEY_MAX
MAX_SOURCE :: 1024 * 1024       // instances.MAX_DEFINITION

Field :: enum u8 {
	Working_Directory, Environment_File_Path, Environment_Resolution, Environment_Variables,
	Default_Variables, Execution_Backend, Agent_Sandbox, Sandbox, Effort,
}
Fields :: bit_set[Field; u16]
field_names: [Field]string      // "workingDirectory", ..., "nodePatches.effort"

Node_Setting :: struct {
	id, backend, sandbox, model, effort: string, // empty when absent, borrow the arena
}

Settings :: struct {
	working_directory: string,
	unsupported:       Fields,
	nodes:             [MAX_NODES]Node_Setting,
	count:             int,
}

Fault :: enum u8 {
	None, Corrupt, Out_Of_Memory, Too_Large, Unknown_Node, Not_Agent, Escaped, Not_Applied,
	Model_Conflict, Effort_Conflict, Effort_Needs_Model, Backend_Conflict,
}

// document is the stored text, empty for none. Results borrow arena.
decode :: proc(document: string, has_environment: bool, arena: mem.Allocator) -> (Settings, Fault)

// Every key names an agent node of the compiled plan.
check_nodes :: proc(plan: ^fp.Plan, s: ^Settings) -> Fault

// Always returns a new buffer owned by the caller, also when nothing changes.
apply_access :: proc(source: []u8, s: ^Settings, allocator: mem.Allocator) -> (applied: []u8, fault: Fault)

// I6: compare the authored plan with the plan compiled from apply_access.
check_applied :: proc(before, after: ^fp.Plan, s: ^Settings) -> Fault

Grant_Kind :: enum u8 { Legacy_Claude, Medium_Profile, Plain_Profile }
Offer :: struct { backend, model: string, kind: Grant_Kind }  // model may be empty for Legacy_Claude
Choice :: struct { model: string, effort_medium: bool }       // borrows Offer or Settings

resolve :: proc(plan: ^fp.Plan, s: ^Settings, offer: Offer) -> (Choice, Fault)
```

`decode` parses with `core:encoding/json` into the arena. A non-object root, a non-object patch
map or entry, a non-string member, more than 16 nodes or an unknown member is `Corrupt`. It trims
the model with `strings.trim_space`; an empty model is `Corrupt`. `environmentResolution` counts
as present even when empty, as in Rust; empty `defaultVariables` does not.

`resolve`, over all agent nodes in plan order, with `patch(n)` the optional setting:

1. Backend: a stated backend must equal `offer.backend`, else `Backend_Conflict`.
2. Model: `need(n)` is the patched model, else `offer.model`. All `need(n)` must be equal, and
   equal to `offer.model` when that is not empty, else `Model_Conflict`. The result is that value.
   It may be empty: then the agent uses its own default, as in `noko workflow run --store`.
3. Effort: `Medium_Profile` always satisfies `medium` and returns `effort_medium = true`.
   `Plain_Profile` with any effort is `Effort_Conflict`. `Legacy_Claude`: no node states an effort
   gives false; all agent nodes state `medium` gives true, but an empty resolved model is
   `Effort_Needs_Model` (`odin/adapter/plan.odin:596`); a mixture is `Effort_Conflict`.

A run-level `--model` never overrides a different patch. Refusing is clearer than choosing, and a
user with several agent nodes and one patched node can pass `--model M` equal to the patch.

### 4.2 The access splice

The plan language has `agentSandbox` on agent nodes and no model, effort or backend member
(`odin/flowplan/schema.odin:136`). So only `agentSandbox` can be written into the source.

Input is source that `fp.compile` already accepted: valid JSON, no duplicate keys, known members.
The scanner needs one cursor and these helpers: skip whitespace; read a string token (honouring
`\`), giving raw contents without quotes and whether it has a backslash; skip one value (strings,
nested `{}`/`[]` with a string-aware depth count, or scalar up to `,`, `}`, `]` or whitespace).

1. Without any `sandbox` setting, copy the source.
2. In the root object find `nodes`, and `bases`. For each object of `bases` find its `nodes`.
   These are the only containers of node records.
3. In each node record collect the raw `id`, raw `kind`, the span of the `agentSandbox` value if
   present, and the offset just after `{`.
4. A backslash in any key read in steps 2 and 3, or in an `id` or `kind` value, is `Escaped`.
5. If `kind` is `agent` and `id` has a sandbox setting: replace the value token by
   `"<level>"`, or insert `"agentSandbox":"<level>",` just after `{`. A node record has at least
   `id` and `kind`, so the comma is always valid.
6. Any unexpected byte or end of input is `Corrupt`.

Every layer is edited because the effective level is that of the nearest layer that states one
(`odin/flowplan/plan.odin` `node_access`). Run the same walker twice: first to add up the output
length (refuse above `MAX_SOURCE` before allocating), then to write. The writer checks each copy
against the buffer and the final length equals the measured length, else `Corrupt`.
Applying it to its own output yields the same bytes.

### 4.3 `odin/instances`

- `admit_source_bytes` uses `fp.admit(&plan, {roles = {.Compute, .Assistant}, agent = true})`.
  Update its comment and the one of `admit_definition`.
- `Key_View` gains `configuration: string, // stored document, borrowed, empty for none`.
- `execution_transact`: after `db_from_image` and the row lookup, when a row was found and
  `has_configurations(version)`, read `db_document(db, &key_profile, target.scope, &want, allocator) or_return`.
  Move `key_profile` above it. The buffer is owned by `execution_transact`; a `defer` declared at
  once wipes it with `mem.zero_explicit` and deletes it with the same allocator (skip when empty).
- No format change. Selections keep their columns; `source` now holds the applied bytes.

### 4.4 `odin/instanceexecution`

`Request` gains `applied: Digests, // Reload: what the selection stores`. In `.Reload`, the birth
test keeps `r.candidate`; `next` uses `digests = r.applied`. Nothing else changes.

### 4.5 `odin/cmd/noko`

New file `instance_agents_darwin.odin`:

```odin
Instance_Applied :: struct {
	source:            []u8,    // owned by the caller
	authored, applied: x.Digests,
	agents:            u32,
}
// Compile, admit, check and patch one source. Compiled plans never leave it.
instance_apply_settings :: proc(source: []u8, document: string, has_environment: bool, allocator: mem.Allocator) -> (out: Instance_Applied, refusal: string)

// Pure argv decoding of everything after [--wait].
instance_launch_parse :: proc(rest: []string) -> (req: rh.Request, ok: bool)

// Match the applied plan with the grant and set the model and effort on launch.
instance_launch_fit :: proc(applied: []u8, document: string, launch: ^rh.Request, has_launch: bool, arena: mem.Allocator) -> (refusal: string)

// Run one reserved agent session. why explains a run that never started.
instance_launch_execute :: proc(store_root, run_root: string, session: u64, source: []u8, selected: x.Digests, launch: rh.Request) -> (end: rh.Pinned_End, why: string)
```

`Instance_Execution_Request` gains `launch: rh.Request` and `has_launch: bool`.

`instance_launch_parse`: refuse an empty tail, more than 27 tokens, and any token equal to
`--help`, `--store`, `--run-id`, `--allow-model` or `--wait`. Build
`{"--store", "/run", "--run-id", "1", rest..., "/plan.json"}` in a fixed array of 32 strings and call
`rh.parse("run", ...)`. Require `.Ok`, `op == .Run`, `file == "/plan.json"` and exactly one of
`has_grant` and `profile_mode`. Require zero values for `pause_uncertain`, `durable_window`,
`allow_model`, `progress.enabled`, `prompt`, `has_snapshot`, `inputs.n_pairs` and
`inputs.n_dependencies`. The strings borrow argv; the array may die. The placeholders are never
opened: root, run id and file are replaced before use.

`instance_launch_fit`: the offer is

| Grant | backend | kind | model |
|---|---|---|---|
| legacy | `claude-code-agent` | `Legacy_Claude` | `launch.grant.model` |
| default profile Claude | `claude-code-agent` | `Medium_Profile` | its `--grant-model` |
| default profile Codex | `codex-agent` | `Medium_Profile` | same |
| Agy | `antigravity-agent` | `Plain_Profile` | same |
| Pi_Rpc | `pi-rpc-agent` | `Plain_Profile` | same |
| Kiro_Acp, OpenCode_Acp, Muse_Acp | `kiro-acp-agent`, `opencode-acp-agent`, `muse-acp-agent` | `Plain_Profile` | same |
| Cursor_Acp | empty (no stored spelling names it) | `Plain_Profile` | same |

`cursor-cli-agent` is a different driver than the Cursor ACP profile, so it is not mapped to it.
The default profile is the entry of `launch.profiles` whose `id == launch.catalog.default`.
Then: `workingDirectory`, when present, must equal `grant.working_dir` or `launch.workdir`;
`resolve`; for the legacy grant write `grant.model` and `grant.effort_medium` and require
`fr.grant_valid`; build an `fr.Grant` with the route only and refuse through
`local.access_refusal`. For a profile nothing is written, because `resolve` proved equality.
A model written to the grant borrows the arena, so **clone it with `context.allocator`** into the
`Call` (`launch_model: string`, freed by `run_instance`) before the visitor returns.

## 5. Control flow

**Reload** (`reload_instance`). Read the file as today, without `rh.pinned_digests`. In
`visit_reload`, under the writer lock: check the row, then call
`instance_apply_settings(call.source, p.configuration, p.row.env.count > 0, ...)`. Keep the owned
`applied.source` in `call.applied`, freed by `reload_instance` after the transaction. Set
`candidate = authored`, `applied = applied`, then decide. `Change.source` is `call.applied`.
The printed `planInstance` is the applied one.
Keep the refusal order of today: `NotFound` and `Stale` come first. So in `visit_reload` and
`visit_run` test `p.live` and `p.row.revision == call.req.expected` before the settings.

`instance_apply_settings`: decode; refuse unsupported fields; compile; admit with Compute and
Assistant; refuse a question (`fp.question` not `.Absent`) and any step with `advisory_size > 0`;
`check_nodes`; refuse `workingDirectory` when `agents == 0`; `apply_access`; compile and admit
again; `check_applied`; return both digest pairs. For a plan without agents, also require
`rh.pinned_digests` to accept it with equal digests, as today. Release both plans with `defer`.

**Run** (`run_instance`). In `visit_run`:

1. live and revision; `decide(.Run)`; keep its refusal (`Busy`, `Unselected`, ...).
2. Compile check of `p.source`: `instance_apply_settings(p.source, ...)`. If its *authored* digests
   differ from the selection, answer `Corrupt`. If its applied bytes differ from `p.source`,
   answer `Unselected` (I8). Any other refusal is returned as is.
3. `agents > 0` without a grant: `LaunchNotAuthorized`. `agents == 0` with one: `LaunchNotNeeded`.
4. For agents, `instance_launch_fit`.
5. Copy the source and return the reservation.

After the visitor: mkdir `run-N`, Start, then `rh.pinned_execute` for a plan without agents (the
`journaled` hook stays) or `instance_launch_execute` for one with agents. Settlement and output
are shared. A failed launch uses `abandon(call, &pin, why)`.

**`instance_launch_execute`**

1. Path `<store_root>/run-<N>.json`. Open with `CREAT|EXCL|WRONLY|NOFOLLOW|CLOEXEC`, mode 0600.
   Write all bytes, retrying `EINTR`; check `close`. The store root is an owned 0700 folder, which
   `launch_prepare` requires. `defer` an `unlink`, registered only after a successful open.
2. Set `launch.root = run_root`, `run_id = session`, `file = path`.
3. `rh.launch_prepare`. A code gives `.Unstarted` with `LaunchRefused: <code>`. Require
   `!legacy`, `agents > 0`, `plan_revision` and `plan_instance` equal to `selected`; else
   `.Unstarted`, `Corrupt`.
4. `gate: lg.Gate`; `lg_init`, `lg_prepare(true)`, `lg_publish(true)`, `lg_begin`,
   `lg_identify(true)`, `lg_admit(true)`; every one must answer true.
5. `rh.launch_execute(&intent, &gate, nil, nil, context.allocator)`, then `lg_finish`, `lg_settle`
   and `lg_release`. `execute` arms the signals itself.
6. The answer is `rh.pinned_observe(run_root, session, selected.revision, selected.instance)`,
   never the report. When it is `.Unstarted`, `why` is `LaunchRefused: <report code>` made with
   `fmt.tprintf`, and `posix.rmdir(run_root)` is tried once; it only succeeds on an empty folder.

**Cancel, executions**: no change. They use the applied digests of the record.

## 6. Ownership and failure

| Value | Owner | Released |
|---|---|---|
| stored document | `execution_transact` | wiped and freed after the visitor |
| decoded settings | arena local to `instance_apply_settings` / `visit_run` | wiped and freed on return |
| applied source at reload | `Call.applied` | `reload_instance`, after the transaction |
| run source, chosen model | `Call.source`, `Call.launch_model` | `run_instance` by `defer` |
| compiled plans | the function that compiled them | `defer fp.release` |
| `run-N.json` | `instance_launch_execute` | unlink by `defer` |
| `Launch_Intent`, `lg.Gate` | locals of `instance_launch_execute` | live across the call to `launch_execute` |

`call.refusal` must be a constant or `context.temp_allocator` text, because `Call` is freed before
the text is printed. No new thread or foreign callback is added. Never assign a named result in a
`defer`.

| Failure | Result |
|---|---|
| any refusal in the visitor | store bytes unchanged, nothing launched |
| mkdir, file or Start fails | reservation released; the session number is not used again |
| executable missing, folder not private | `LaunchRefused: denied`, reservation released |
| agent fails | status `failed`, exit 1 |
| signal or cancel from another process | the engine drains; status `cancelled`, exit 1 |
| process dies after the journal exists | reservation kept; `instance cancel` settles it as today. `run-N.json` can remain in the 0700 store. It holds the same bytes as the image and is never read again |
| saved state not confirmed | `Indeterminate`, reservation kept |

New public refusals, after `noko: instance: `:

- `Unsupported instance configuration fields: a, b` (order of `Field`, replaces the bare `Unsupported` for the environment)
- `NodePatchUnknown`, `NodePatchNotAgent`
- `NodeSettingConflict: executionBackend|model|effort|workingDirectory`
- `NodeSettingNeedsModel`
- `LaunchNotAuthorized`, `LaunchNotNeeded`, `LaunchRefused: CODE`
- `AccessUnsupported: ROUTE LEVEL`

Faults map as follows: `Corrupt` and `Not_Applied` to `Corrupt`, `Out_Of_Memory` to `Resource`,
`Too_Large` to `Limit`, `Escaped` to `DefinitionDenied`.

## 7. Files

Add: `odin/instancepatch/{settings.odin,access.odin,resolve.odin,instancepatch_test.odin,proofs/Resolve.lean}`,
`odin/cmd/noko/instance_agents_darwin.odin`, `odin/cmd/noko/instance_agents_darwin_test.odin`,
`tests/instance_agents/{check.py,fake.py,mutations.py}`,
`tests/instance_agents/traces/patched_selection.itf.json`.

Change: `odin/instances/{service_darwin.odin,execution_darwin.odin,service_darwin_test.odin,check.py}`,
`odin/instanceexecution/{decision.odin,decision_test.odin,model.qnt,replay/main.odin}`,
`odin/cmd/noko/{instance_darwin.odin,instance_execution_darwin.odin,instance_execution_darwin_test.odin}`,
`tests/instance_execution/{check.py,traces/wrong_session.itf.json}`, `tests/instances/check.py`, `mise.toml`.

Do not edit: `flowplan`, `flowrun`, `runhost`, `runstore`, `planhost`, `vendor/`.

## 8. Lean and Quint

**Quint** (`odin/instanceexecution/model.qnt`): the reload input splits in two, which is a state
change worth modelling. Add `var inApplied: int`, set to 0 in `init` and `around`. `operate` gets a
parameter `applied` after `digest`. `mismatch` keeps `digest`. The no-change test and `selDigest'`
use `applied`. `reload(key, expected, digest)` passes `digest` twice; add
`reloadAs(key, expected, digest, applied)`. In `step` draw `nondet applied = 1.to(2).oneOf()`.
All other calls pass 0. New witness:

```
  run patched_selection_run = init
    .then(reloadAs(0, 1, 2, 1)).expect(why == "mismatch")
    .then(reloadAs(0, 1, 1, 2)).expect(fx == "select" and birth[0] == 1 and selDigest[0] == 2)
    .then(reloadAs(0, 1, 1, 2)).expect(fx == "none" and why == "none")
    .then(dispatch(0, 1)).expect(fx == "reserve" and history[0][0].digest == 2)
    .then(begin(0, 1)).expect(fx == "update" and safe)
```

The first step shows that an applied digest equal to birth does not rescue a foreign file (I2).
Replay: add `inApplied` to `STATE_VARS`, `Action` and `decode_action`; pass
`applied = digests(action.applied)`. Add the mutant `IE_MUTANT=authored`, which passes
`digests(action.digest)` instead. On the witness it stores 1 where the trace has 2, so it must
report `STATE_MISMATCH`.

**Lean** (`odin/instancepatch/proofs/Resolve.lean`): the model rule only, with 0 for "no model".

```lean
def need (base : Nat) (p : Option Nat) : Nat := p.getD base

def resolve (base : Nat) : List (Option Nat) → Option Nat
  | [] => none
  | p :: ps =>
    if (base = 0 ∨ need base p = base) ∧ ∀ q ∈ ps, need base q = need base p
    then some (need base p) else none
```

Prove `resolve_sound`: `resolve base ps = some m → ∀ p ∈ ps, need base p = m`;
`resolve_keeps_base`: `resolve base ps = some m → base ≠ 0 → m = base`; and
`resolve_complete`: `ps ≠ [] → (∀ p ∈ ps, need base p = m) → (base = 0 ∨ m = base) → resolve base ps = some m`.
No `sorry`, `admit`, `native_decide` or axiom. The reservation proof `Execution.lean` does not
mention digests and stays unchanged. The splice is checked by its postcondition at run time (I6)
and by tests; a proof would only restate the scanner.

## 9. Acceptance tests

Expected values are literals from this document or are computed in Python from the fixture's text,
never by calling the code under test.

### 9.1 Unit tests

`odin/instancepatch` (8 tests). `S` is
`{"format":"noko-local-v1","id":"report","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"{\"id\":\"a\"}"},{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"n"},{"id":"t","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"t"}}]}`.

| Test | Expectation |
|---|---|
| `access_is_inserted_into_the_agent_record` | `S` with `a: read-only` equals `S` with `{"id":"a","kind":"agent"}` spelled `{"agentSandbox":"read-only","id":"a","kind":"agent"}`. The same text inside the literal is unchanged. |
| `access_replaces_an_existing_value_once` | `{"id":"a","agentSandbox" : "danger-full-access","kind":"agent"}` keeps its spaces and gets `"read-only"`; applying again gives equal bytes. |
| `access_reaches_every_layer` | A `noko-plan-1` root that `extends` a base: with the level stated in root and base, both change; the compiled level is the patched one. |
| `access_refuses_escapes_and_bad_text` | A record with the key `"\u0069d"` is `Escaped`; a truncated source is `Corrupt`; a source of exactly 1 MiB needing an insert is `Too_Large`. |
| `settings_decode_every_field` | The document of `service_darwin_test.odin:136` has `effort` low and non-empty defaults, so `unsupported == {.Default_Variables, .Effort}` with `working_directory == "/synthetic"`. Empty default variables are absent; empty resolution is present. |
| `settings_refuse_malformed_documents` | Array root, string patch map, numeric model, blank model and an unknown member are each `Corrupt`. |
| `nodes_must_be_agents_of_the_plan` | Key `z` is `Unknown_Node`, `n` is `Not_Agent`, `a` with an empty patch is `None`. |
| `resolve_needs_one_answer_for_every_agent` | The table below. |

Two agent nodes `a` and `b`:

| Offer | Patches | Result |
|---|---|---|
| legacy, model empty | none | model empty, no effort |
| legacy, empty | a: M | `Model_Conflict` |
| legacy, empty | a: M, b: M | M |
| legacy, M | a: M | M |
| legacy, X | a: M, b: M | `Model_Conflict` |
| legacy, M | a, b: medium | M, medium |
| legacy, empty | a, b: medium | `Effort_Needs_Model` |
| legacy, M | a: medium | `Effort_Conflict` |
| Codex profile, M | a: medium | M, medium |
| Agy profile, M | a: medium | `Effort_Conflict` |
| legacy, M | a: codex-agent | `Backend_Conflict` |

`odin/instanceexecution` (+1): `execution_selection_stores_the_applied_digests`. Birth ONE,
candidate ONE, applied TWO gives `.Select` with digests TWO; candidate TWO, applied ONE gives `.Mismatch`.
Existing Reload requests in this file add `applied` equal to their `candidate`.

`odin/instances` (+2): `agent_definitions_are_admitted_without_dependencies` (`S` is created;
`S` as `noko-plan-1` with `"role":"reviewer"` on `a` is `Definition_Denied`) and
`key_view_carries_the_configuration` (after an update the visitor sees `"model":"m"`; an image of
version 3 gives the empty string).

`odin/cmd/noko/instance_agents_darwin_test.odin` (4 tests, no agent process):

| Test | Expectation |
|---|---|
| `instance_agents_parse_only_the_documented_grant` | Both grant forms parse. Usage (2) for: budget without grant, `--allow-model X`, a second `--wait`, `--store` in the tail, `--pause-uncertain`, a trailing word. |
| `instance_agents_need_consent` | Agent plan without grant: `LaunchNotAuthorized`; literal plan with grant: `LaunchNotNeeded`; `executions` stays `[]`. |
| `instance_agents_refuse_settings_by_name` | Default variables plus environment variables give `Unsupported instance configuration fields: environmentVariables, defaultVariables`; an unknown key gives `NodePatchUnknown` and the key text does not appear. |
| `instance_agents_missing_executable_releases_the_run` | A grant with an absent executable gives `LaunchRefused: denied`, history is `[]`, and `run-1.json` does not exist. |

### 9.2 Process journeys: `tests/instance_agents/check.py`

Arguments: an empty run folder, then one or more binaries; `NOKO_INSTANCE_CASES=A2,A4` selects
cases. Settings are written through the real public GraphQL server: reuse `Fixture`, `data` and
`UPDATE` of `tests/instance_graphql_legacy/journey.py` by `importlib`, as that file does with its
own host. Give the fixture catalog a workflow whose source is `S` where the update needs one, and
use profile `default`, scope `user`. `fake.py` is a copy of the Claude and Codex parts of
`tests/delegate_agents/fake.py` with a `stall` scenario; it records argv, `HOME` and stdin. Every
child gets a private `HOME`; there is no network except loopback and no real `~/.noko`.

| Case | Steps | Expectation |
|---|---|---|
| A1 | create, reload, run without settings | exit 0, `completed`; one launch; `--permission-mode bypassPermissions`; no `--model`; stdin contains the literal text |
| A2 | `agentSandbox: read-only` | one launch with `--permission-mode plan`. `planInstance` equals that of a second instance created from the text Python patched by hand, and differs from A1 |
| A3 | `model: fixture-m`, no `--model` | argv has `--model fixture-m`; stored defaults in `HOME` are not needed |
| A4 | same, with `--model other` | `NodeSettingConflict: model`; the image bytes and folder listing are unchanged; no launch |
| A5 | `executionBackend: codex-agent` with the Claude grant, then with a Codex profile whose `--grant-model` is the same model | first `NodeSettingConflict: executionBackend`; then `completed` by the Codex fixture |
| A6 | update after reload | old revision `Stale`; new revision `Unselected`; after reload it runs |
| A7 | `workingDirectory` equal and different | runs; `NodeSettingConflict: workingDirectory` |
| A8 | stalled agent, `cancel` from a second process | cancel answers `cancellationRequested` true; the run exits 1 with `cancelled`; history has the reason; the fixture's process group is gone |
| A9 | the agent reports an error | exit 1, `failed`; `executions` confirms it with `exitCode` 1 |
| A10 | selection of an older binary: edit a copy of the image with Python's `sqlite3`, replacing `selections.source` and both digests by the unpatched values from A1, then restore mode 0600 | `Unselected`; no launch |
| A11 | after all cases | no `run-*.json` in any store; no case printed a patch key, a configured value or a private path |

### 9.3 Mutation controls: `tests/instance_agents/mutations.py`

Same method as `tests/delegate_agents/mutations.py`: copy `odin/`, link `vendor/`, replace an anchor
that must occur exactly once, compile, expect a failure with the label. Fix the anchors after the
code exists and record them.

| Mutant | Change | Must fail |
|---|---|---|
| M1 | the walker ignores `bases` | unit `access_reaches_every_layer` |
| M2 | `resolve` returns `offer.model` without comparing | A3 and unit `resolve_needs_one_answer_for_every_agent` |
| M3 | the byte comparison of I8 is always true | A10 |
| M4 | the consent check of I9 is removed | unit `instance_agents_need_consent` |
| replay | `IE_MUTANT=authored` | `patched_selection` trace |

### 9.4 Existing checks that change

- An agent as entry step is a compile error: `odin/instances/service_darwin_test.odin:487`,
  `tests/instances/check.py:369` and `tests/instance_execution/check.py:170` change from
  `DefinitionDenied` to `InvalidDefinition`. By reading, the current code already answers that.
  Confirm it in the build phase before calling it an old failure.
- `odin/cmd/noko/instance_execution_darwin_test.odin:208`: the literal-to-agent plan is now
  admitted, but it is not the definition given to create. The answer becomes `SelectionMismatch`.
- `tests/instance_execution/check.py`: add `patched_selection` to `NAMED` and the new decision test
  to `DECISION_TESTS`. Replay `patched_selection.itf.json` as a second retained trace.
- `odin/instances/check.py`: add the two service tests to `SERVICE_TESTS`.
- `tests/instance_execution/traces/wrong_session.itf.json`: add `inApplied` to all five states,
  with the value of `inDigest` in the reload state and 0 elsewhere.
- `patched_selection.itf.json`: write it by hand in the format of the other trace (six states) from
  the witness above.

## 10. Left open on purpose

1. Different models, efforts or backends per node in one run, and efforts other than medium. They
   need a per-node grant in `runhost` (owner: noko-command-steps). Until then they are refused by name.
2. Environment variables and resolution, environment file, default variables and
   `nodePatches.sandbox`. Refused by name.
3. Overlapping and background runs, and `executeWorkflow` by instance identity on the server.
4. Agent runs from the web console. `odin/webhost/console_darwin.odin:147`,
   `odin/webcli/session_darwin.odin:49` and `console_inventory_darwin.odin:287` keep their own
   compute-only admission. An instance with an agent selection can be created and run from the CLI;
   the console overview does not describe its graph and answers unavailable, as it does today for
   any selection that differs from the controller's plan.
5. Setting the configuration from the CLI. Only the GraphQL surface writes it, as today.

**Gekko gaps**: none. This slice has no GUI, Metal or window code.

## 11. The mise task

Add at the end of `mise.toml`, and append `"verify:instance-agents"` to `[tasks.test] depends`.

```toml
[tasks."verify:instance-agents"]
description = "Verify agent workflows and node settings of noko instances: boundaries, Lean, Quint replay with a mutant, unit tests, the real CLI with fixture agents, and mutation controls"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls", "build:noko-check"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
. scripts/check-modes.sh
d="$RAVEN_RUN_DIR"
base=$(python3 -B scripts/odin_paths.py)
scratch=$(mktemp -d "$base/run.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
export TMPDIR="$scratch" TMP="$scratch" TEMP="$scratch"
suite=tests/instance_agents
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/instancepatch --require odin/flowplan --forbid odin/instances --forbid odin/flowrun --forbid odin/runhost --forbid odin/adapter --forbid odin/cmd --forbid vendor
python -B "$deps" odin/instances --forbid odin/instancepatch --forbid odin/runhost --forbid odin/adapter --forbid odin/cmd
python -B "$deps" odin/cmd/noko --require odin/instancepatch --require odin/launchgate
proof=odin/instancepatch/proofs/Resolve.lean
if grep -nwE 'sorry|admit|native_decide|^axiom' "$proof"; then echo "proof hole or new axiom"; exit 1; fi
.raven/raven lean prove "$proof"
model=odin/instanceexecution/model.qnt
.raven/raven quint check "$model"
quint run "$model" --invariant=safe --max-samples=1000 --max-steps=30 --seed=12345 --backend rust --verbosity=1
mkdir "$d/traces"
quint test "$model" --match='^patched_selection_run$' --backend rust --seed=12345 --out-itf "$d/traces/{test}.itf.json"
test -s "$d/traces/patched_selection_run.itf.json"
attr="-custom-attribute:raven_checked,raven_wrap"
odin build odin/instanceexecution/replay -vet -vet-packages:main,instanceexecution "$attr" $check_plain -out:"$d/replay"
"$d/replay" "$d/traces/patched_selection_run.itf.json" "$suite/traces/patched_selection.itf.json"
odin build odin/instanceexecution/replay -vet -vet-packages:main,instanceexecution "$attr" $check_plain -define:IE_MUTANT=authored -out:"$d/replay-authored"
if out=$("$d/replay-authored" "$suite/traces/patched_selection.itf.json" 2>&1); then echo "the authored mutant passed"; exit 1; fi
echo "$out" | grep -q STATE_MISMATCH
opts="-vet -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"
service=instances.agent_definitions_are_admitted_without_dependencies,instances.key_view_carries_the_configuration
decision=instanceexecution.execution_selection_stores_the_applied_digests
host=main.instance_agents_parse_only_the_documented_grant,main.instance_agents_need_consent,main.instance_agents_refuse_settings_by_name,main.instance_agents_missing_executable_releases_the_run
for mode in $check_modes; do
  mkdir "$d/$mode"
  out=$(odin test odin/instancepatch $opts -o:"$mode" -out:"$d/$mode/instancepatch-tests" 2>&1) || { echo "$out"; exit 1; }
  echo "$out"
  echo "$out" | grep -Eq "Finished 8 tests"
  for row in "instances:2:instances:$service" "instanceexecution:1:instanceexecution:$decision" "cmd/noko:4:main:$host"; do
    package="${row%%:*}"; rest="${row#*:}"
    count="${rest%%:*}"; rest="${rest#*:}"
    vet="${rest%%:*}"; names="${rest#*:}"
    out=$(odin test "odin/$package" $opts -vet-packages:"$vet" -o:"$mode" -define:ODIN_TEST_NAMES="$names" -out:"$d/$mode/$vet-tests" 2>&1) || { echo "$out"; exit 1; }
    echo "$out"
    echo "$out" | grep -Eq "Finished $count tests?"
  done
  python -IB scripts/noko_artifact.py build -- odin build odin/cmd/noko -vet -vet-packages:main,instances,instanceexecution,instancepatch -o:"$mode" -out:"$d/$mode/noko"
  mkdir "$scratch/cli-$mode"
  python -B "$suite/check.py" "$scratch/cli-$mode" "$d/$mode/noko"
done
python -B "$suite/mutations.py" "$scratch/mutations"
'''
```

Package names in `ODIN_TEST_NAMES` are the declared ones: `instances`, `instanceexecution`, `main`.

## 12. Implementation steps

Follow the build-free rule of the current phase: only `odin check` and the whole type check
(`typecheck.py`). Write tests, model, proof and fixtures anyway and trace each by hand. Read
`shared/odin-safety/SKILL.md` first.

1. Write `odin/instancepatch/settings.odin`: types, `field_names`, `decode`, `check_nodes`
   (`fp.find_node`, then `fp.node(...).kind == .Agent`).
2. Write `access.odin`: the walker of 4.2, `apply_access`, `check_applied`. Compare the access of
   nodes by index and by id; a patched node needs `source == .Stated` and the level that
   `agentaccess.parse` gives.
3. Write `resolve.odin`, `proofs/Resolve.lean` and the 8 tests.
4. `odin/instanceexecution`: add `applied` (4.4). Update tests, model, replay, the mutant and both traces.
5. `odin/instances`: widen the admission, add `Key_View.configuration`, the two tests, the stale
   assertion and `check.py`. Read `console_inventory_darwin.odin:258`: its visitor compiles unchanged
   and must not keep the new field.
6. Write `odin/cmd/noko/instance_agents_darwin.odin` (4.5, 5). Give each borrowed pointer a
   `// lifetime:` comment. Check `write`, `close`, `mkdir` and every allocation.
7. Change `instance_execution_darwin.odin`: the request fields, the `.Run` parser (`--wait`, then
   `instance_launch_parse` when tokens remain), `Call.applied` and `Call.launch_model`,
   `visit_reload`, `visit_run`, `reload_instance`, `run_instance`. Keep `end_phase`, `visit_owned`,
   `visit_cancel` and `list_instance` as they are. Keep the file below 1,000 lines.
8. Update the help: `INSTANCE_HELP` and `INSTANCE_HELP_CREATE` in `instance_darwin.odin`, and the
   reload and run help. Say: agent steps are accepted; dependencies are not; which node settings
   apply; that `run` needs a grant for them; both grant forms; and that an agent node has full
   access unless the workflow or a setting states a level.
9. Write the 4 host tests and change the assertion at `instance_execution_darwin_test.odin:208`.
10. Write `tests/instance_agents/{fake.py,check.py,mutations.py}` and update the existing checks of 9.4.
11. Add the mise task and its name in `[tasks.test] depends`. No other line of `mise.toml` changes,
    and `main.odin` needs no change.
12. Run `odin check` on each changed package, then the whole type check with base
    `a7b0d28bbd318f084929d665c3460d527815c80e`. Repair every safety finding or explain it with `// safety:`.
13. Write `notes/implementation.md`: each test, model, proof and mutant as NOT RUN. Name what most
    likely needs attention in the build phase: the Lean proofs, the hand-written trace, the `plan`
    and `bypassPermissions` spellings in A1 and A2, the timing of A8, the catalog workflow needed for
    the GraphQL update, and the three stale assertions.
