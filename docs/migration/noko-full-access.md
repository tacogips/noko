# Noko full access: `agentSandbox` on workflow agent nodes

Base: `685771e181edb29461ff17d1a539972f4e7e6c91`. Status: design only. Every statement about
current code comes from reading source. The only check run was `deps.py`, which confirmed that
`odin/flowplan` depends on neither `vendor` nor `odin/adapter`. No build, test, proof or mise
task was run, and nothing below has been implemented.

## 1. Decision and scope

User decision, 2026-12-24: when workflow execution moves from Riela to Noko, an agent node
that does not state `agentSandbox` runs with `danger-full-access`.

The pinned Miko (`685771e`) already carries out a level given in `Session_Config.access`.
Noko never sets it, so every workflow agent runs locked. This slice does four things:

1. accepts and resolves the level in both workflow compilers;
2. carries it to the driver on every local route;
3. refuses, before launch, a route that cannot express it;
4. keeps records written before the change locked.

Miko's route table, which Noko copies as a pure check:

| Route | locked | read-only | workspace-write | danger-full-access |
|---|---|---|---|---|
| Claude Code, Codex | yes | yes | yes | yes |
| Cursor CLI, Pi RPC | yes | yes | refused | yes |
| Antigravity and every ACP profile | yes | refused | refused | yes |
| HTTP providers | yes | refused | refused | refused |

`locked` is Miko's zero value (`no-tools`). It is not a legal `agentSandbox` value. It is
used only by old records, HTTP turns and the callers that stay locked (section 9).

## 2. Verified current gap

| Fact | Where |
|---|---|
| The flowplan node grammar has no `agentSandbox`; an unknown key is refused | `odin/flowplan/schema.odin:135`, `:57` |
| The flowrun node grammar is `id`, `kind`, `text` only | `odin/flowrun/plan.odin:194`, `:550` |
| The compiled nodes hold no level | `odin/flowrun/plan.odin:43`, `odin/flowplan/graph.odin:26`, `odin/flowplan/inspect.odin:12` |
| Lowering flowplan to flowrun copies kind and text only | `odin/flowplan/local/view.odin:47` |
| `Effect`, the dispatch descriptor, holds no level | `odin/flowrun/run.odin:36` |
| The one local dispatch point hard-codes `.Deny_All` and `.NoTools` | `odin/flowrun/dispatch_darwin.odin:181`, `:264`, `:272` |
| The adapter knows only `Deny_All` and refuses anything else | `odin/adapter/types.odin:111`, `odin/adapter/plan.odin:244` |
| `make_session_config` never sets `access` | `odin/adapter/plan.odin:720` |
| Codex always gets `trusted_profile`, which Miko refuses at a tool level | `odin/adapter/codex_darwin.odin:24`, `vendor/miko/codex/options.odin:194` |
| Pi gets no `allowed_tools`, so Miko refuses every tool level | `odin/adapter/protocol_darwin.odin:56`, `vendor/miko/pi_rpc/options.odin:274` |
| Any `PermissionDenied` event stops the turn, although Miko lets a tool-level turn survive it | `odin/adapter/machine.odin:278` |
| `Turn_Result.tools` is dropped, so a turn that succeeded in the driver and then failed in the adapter is not marked unknown | `odin/adapter/run.odin` `wrap_prompt`, `build_outcome` |
| A monitored turn that finished while being stopped maps to `None_Outstanding`, which permits a replacement | `odin/runprogress/outcome.odin:27`, `odin/runhost/progress_drive_darwin.odin:528`, `:673` |
| The sealed policy says `deny-all/no-tools` | `odin/runhost/types.odin:86`, `odin/runhost/pure.odin:107` |
| **Reopen recompiles the sealed source.** With a new default, an old record would silently become full access | `odin/runhost/execute.odin:1198`, `window_admit.odin:369`, `prompt_host_darwin.odin:172` |
| The prompt route requires `Deny_All` in agentpolicy | `odin/runhost/prompt_issue.odin:48`, `odin/agentpolicy/admission.odin` `resolve` |
| Description patches already accept the three values and never widen on omission, but the effective level is not shown | `odin/workflowdescription/patch.odin:52`, `:112` |
| Instance configuration stores `nodePatches.agentSandbox`; no Odin run path reads node patches | `odin/instances/configuration.odin:84`, `:118` |

Already correct and kept: an ordinary or window durable turn without a verified result
settles as `.Lost` and is not retried (`odin/runhost/coordinator.odin:772`,
`window_driver.odin:342`). Standalone tickets are never retried (`odin/flowrun/run.odin:688`).

### Reference evidence

* Riela `WorkflowValidation.swift:232` requires a value on CLI backends and rejects one on
  other backends. Noko replaces "required" with the default and keeps the rejection.
* Rust `3c7ee38`, `dynamic.rs:89` and `:210`: a dynamically emitted agent node is
  overwritten with the emitting parent's sandbox.
* Rust `fanout_support.rs:101`, `fanout/external.rs:253`: an external callee fan-out with
  concurrency above one and no write ownership must prove `read-only` on every reachable node.
* **Odin has neither path.** Its grammar has no emitted workflow and no external callee.
  There is nothing to clamp today. Section 9 records the rule for whoever adds one.

## 3. User journey

```json
{"id":"fix","kind":"agent"}
{"id":"audit","kind":"agent","agentSandbox":"read-only"}
```

1. `noko workflow validate --file f.json --check-agent` prints, after `maxIssues`,
   `"agentAccess":[{"node":"fix","agentSandbox":"danger-full-access","source":"default"},{"node":"audit","agentSandbox":"read-only","source":"stated"}]`.
2. `noko workflow run --authorize-launch --claude … f.json` launches `fix` with
   `bypassPermissions` and `audit` with `plan`. Without the grant it is still `denied`.
3. With a Cursor ACP grant the same file is refused before any child or store exists:
   `noko: workflow run: access_unsupported node=audit route=cursor-acp agentSandbox=read-only`, exit 1.
4. A durable run reports `agentAccess` in `run`, `status` and `resume` views. A run created
   before this change reports `"agentSandbox":"no-tools","source":"legacy"` and resumes locked.
5. `"agentSandbox":"full"`, an empty string, a non-string, a duplicate key, or the key on a
   non-agent node is refused at compile time.

## 4. Invariants

* **A1 one default.** Only `agentaccess.resolve` maps "omitted" to a level. Both compilers call it.
* **A2 never widened.** A stated level reaches the driver unchanged. Patches and inherited
  definitions change it only by stating another value.
* **A3 zero is locked.** A zeroed node, effect, step or authorization cannot run a tool.
* **A4 agreement.** `Step.access == Authorization.access`, and `permission == .Deny_All`
  exactly when the level is `Locked`.
* **A5 refused early.** An inexpressible level is refused before a child, private directory,
  store entry or provider process exists. The adapter checks it again at admission.
* **A6 HTTP.** Omitted means no sandbox field, and Miko receives `Locked`. Stated is an error,
  including a stated `danger-full-access`.
* **A7 old records.** A record sealed under the old policy string runs every agent `Locked`,
  whatever its source compiles to now. A policy matching neither generation is refused.
* **A8 authority unchanged.** Grants, `--authorize-launch`, fingerprints and the
  revision/instance hashes do not change. A level is never a grant.
* **A9 unknown outcome.** If a tool started and the turn did not succeed, `unknown_outcome` is
  true and `retry_safe` is false. If a tool started at all, no automatic replacement or prompt
  repair may run.

## 5. Packages and public API

### 5.1 `odin/agentaccess` (new, imports nothing)

`odin/planhost` and `odin/catalog` depend on flowplan and forbid `vendor/miko` and
`odin/adapter` (`mise.toml:1075`), so the shared type cannot come from Miko.

```odin
package agentaccess

KEY :: "agentSandbox"

Level :: enum u8 {Locked, Read_Only, Workspace_Write, Danger_Full_Access}
Source :: enum u8 {None, Default, Stated, Legacy} // None: not an agent node

Access :: struct {level: Level, source: Source}

// "no-tools", "read-only", "workspace-write", "danger-full-access"; "" if out of range.
name :: proc "contextless" (l: Level) -> string
source_name :: proc "contextless" (s: Source) -> string // "", "default", "stated", "legacy"

// The three authored values only. "no-tools" and "" do not parse.
parse :: proc "contextless" (text: string) -> (Level, bool)

// THE default. present=false gives {Danger_Full_Access, Default}.
// present=true gives {parsed, Stated}, or ok=false with a zero Access.
resolve :: proc "contextless" (text: string, present: bool) -> (a: Access, ok: bool)

// What an agent node of a pre-change record runs with.
legacy :: proc "contextless" () -> Access // {Locked, Legacy}
```

### 5.2 `odin/flowplan`

* `schema_node`: names become `id, kind, text, agentSandbox, placement, role, requires`, sliced
  `[:7 if s.extended else 4]`. Reindex `placement`, `role` and `deps` to 4, 5 and 6. The key
  is legal only on `agent`; elsewhere `reject(value-1, .Unsupported)`. A value that `parse`
  refuses is `.Unsupported` at the value; a non-text value is `.Wrong_Type`.
* `Backing.access: [128]agentaccess.Access`, filled in `lower` for agent nodes.
* **Inheritance.** A derived layer replaces a whole node record (`inheritance.odin`
  `merge_records`). If the final row omits the key, walk `m.order[:m.depth]` from last (most
  derived) to first and use the nearest layer whose node with the same ID is an agent that
  states it. Only if no layer states it is `resolve("", false)` used. A base's `read-only` is
  therefore not widened by a derived node that is silent.
* `Node_View` gains a last field `access: agentaccess.Access`.
* New `Code.Unsupported_Access`, appended last, for the preflight in 5.5.
* Do not change `plan_hashes`. The level is a function of the source bytes, which are
  already hashed, and changing the hash would break every stored plan pin.
* **Closure checks.** The new import `../agentaccess` breaks scripts that state flowplan's
  closure or copy it package by package. Change them with the import:

| Script | Change | Run by |
|---|---|---|
| `odin/flowplan/tests/boundaries.py:51` | add `odin/agentaccess` to both expected sets (compiler and replay); `FORBID` stays as it is and the comparison stays exact | `test:flowplan` |
| `odin/flowplan/tests/replay_controls.py:62` | also copy the non-test `odin/agentaccess/*.odin` to `work/odin/agentaccess`, outside `originals`, which is relative to flowplan | `test:flowplan` |
| `odin/planhost/check.py:311` | add `agentaccess` to the copied packages | `test:planhost` |
| `tests/nodecatalog/mutants.py:50` | add `odin/agentaccess` to the copied directories | `verify:node-catalog` |
| `tests/single_node_execution/mutants.py:38` | add `agentaccess`; correct the "one local import" comment | `verify:single-node-execution` |
| `tests/workflow_description/check.py:118`, `:236` | add `agentaccess` to both package lists | `verify:workflow-description` |

### 5.3 `odin/flowrun`

```odin
// plan.odin
Node.access: agentaccess.Access                       // last field
plan_step_access :: proc(p: ^Plan, step: u32) -> agentaccess.Level
// Every agent node becomes agentaccess.legacy(). Called only for legacy records.
plan_lock_access :: proc(p: ^Plan)

// access.odin (new, pure)
Access_Refusal :: struct {refused: bool, node: string, route: string, level: agentaccess.Level}
route_expresses :: proc(route: Grant_Route, level: agentaccess.Level) -> bool
grant_access_check :: proc(plan: ^Plan, g: ^Grant) -> Access_Refusal     // every agent node
turns_access_check :: proc(plan: ^Plan) -> Access_Refusal                // HTTP: any .Stated
access_refusal_text :: proc(buf: []u8, r: Access_Refusal) -> string      // text after "VERB: "
```

* `NODE_KEYS` gains `"agentSandbox"` as index 3 (bit 8). Decode it into a `[24]u8` buffer; a
  longer value fails. After the loop `has_access := seen & 8 != 0`; it must imply
  `kind == .Agent`. Set `access` through `resolve` on agent nodes. Keep `has_text := seen & 4 != 0`.
* `Effect` gains a last field `access: agentaccess.Level`. Set it from `plan_step_access` at
  all three constructors: `run.odin:681`, `runhost/coordinator.odin:1183`,
  `runhost/window_driver.odin:483`. Every other path copies an `Effect`.
* `Job_Scalars` gains a last field `tools_ran: bool`. `clean_refusal` also requires `!o.tools_ran`.
* `Code.Access_Unsupported`, appended last: text `access_unsupported`, exit 1.
* `route_expresses` calls `adapter.access_supported` through `grant_adapter_route` and one
  exhaustive `Level → agent.Access_Level` switch in this file. That is the only conversion.

### 5.4 `odin/adapter`

```odin
Permission :: enum u8 {Unspecified, Deny_All, Node_Access}
Step.access, Authorization.access: agent.Access_Level // last fields, zero is Locked
Reason.Access_Unsupported                             // appended last
Step_Outcome.tools_ran: bool                          // last field

access_supported :: proc "contextless" (route: Route, level: agent.Access_Level) -> bool // section 1 table

// Raise a Fresh authorization to an exact tool level. False and unchanged for Locked, an
// out-of-range level, an unsupported route, or a value that is not Fresh.
authorize_access :: proc(auth: ^Authorization, level: agent.Access_Level) -> bool
```

The `authorize*` signatures stay, so callers outside workflows stay locked by construction.

* `permission_reason`, in this order: either side `.Unspecified` → `Permission_Required`;
  permissions or levels differ, or A4 is broken → `Permission_Escalation`; level unsupported by
  `step.route` → `Access_Unsupported`; `tools != .NoTools` → `Tools_Unavailable`.
  `tool_policy` stays `.NoTools` at every level, because Miko selects tools from `access`.
* `make_session_config`: set `access = step.access` in all five returns.
* Codex: the host attestation `launch.trusted_profile` stays required at every level
  (`local_reason`). The driver gets `trusted_profile = launch.trusted_profile && step.access == .Locked`.
* Pi: `allowed_tools` is empty at Locked, `{"find","grep","ls","read"}` at ReadOnly and
  `{"bash","edit","find","grep","ls","read","write"}` at DangerFullAccess.
* `Run.access`. In `wrap_inner_emit`, when the level is not Locked and the event is
  `.PermissionDenied`, charge the machine as `.Warning` and forward the original event. The
  machine, its Quint model and its Lean proof do not change. Locked behaviour is unchanged.
* `Run.tools_started`, copied from `inner_result.tools.started` in `wrap_prompt` on success.
  In `build_outcome`, on every return path:

  ```odin
  o.tools_ran = r.tools_started > 0 || (r.access != .Locked && r.prompt_diag.unknown)
  if o.tools_ran && reason != .None {o.unknown_outcome, o.retry_safe = true, false}
  ```

  Miko reports a failed turn whose tool started as `unknown_outcome` (its contract), which is
  why the second term is needed. Restructure the early returns so the rule runs last.

### 5.5 Dispatch and refusal

`run_grant_step` maps `eff.access` once, sets `step.access` and `step.permission`, and calls
`authorize_access` after each `authorize*` when the level is not Locked. If that returns
false, return `Step_Outcome{reason = .Access_Unsupported}, true`. This is the last guard; the
earlier checks give the user the message.

Limits at a tool level, only when `job.turn_ms == 0`: `max_events = 262_144` and
`max_stream_bytes = 33_554_432`. These are the adapter defaults (`types.odin`). The present
4096 events and 1 MiB were sized for a turn with no tool events. The result cap stays
`MAX_TEXT_BYTES`. A prompt-repair job (`turn_ms != 0`) keeps the present limits, because they
are the sealed agentpolicy ceiling.

| CLI route | Where the check goes |
|---|---|
| `workflow run`, catalog and instance runs, direct run, call step, single step | `odin/flowplan/local/preflight.odin`, after the grant checks |
| flowrun's own `execute` | `odin/flowrun/cli.odin`, after `has_grant`, before `arm` |
| durable run: ordinary, model, profile, monitored, question, catalog | `odin/runhost/execute.odin`, after the grants are resolved, before `walk_root` |
| durable resume, continue, rerun | after the generation is applied, before any recovery write or child create |
| durable window, prompt repair | before `make_host_dir` in each create path; after unseal on resume |
| typed HTTP, standalone and durable | `turns_access_check` before `turn_host_check` / `turn_prepare_at` |
| review and persisted review | see below |

* Profiles: check **every** sealed profile against every agent node. `model set` can later
  move a step to any of them, and refusing at create keeps the refusal before launch.
* `preflight` returns `{code=.Unsupported_Access, phase=.Admission}` with the node's location.
  Single step checks only the selected node. In planhost/cli, turn that diagnostic into
  `access_refusal_text` for both the strict and the plain form, and map it to
  `.Access_Unsupported` in `compact_fr_code`. Enlarge `run_line`'s buffer to 512 bytes.
* Durable: `Report` gains `access: fr.Access_Refusal` storage with an owned copy of the node
  ID. `write_error_line` appends the same ` node=… route=… agentSandbox=…`; buffer 512 bytes.
* **Review controller.** `review_controller` launches an operator-supplied program with Noko's
  own review protocol. It has no field for a level and Miko is not involved. Treat it like
  HTTP: an omitted value passes no level, a stated value is refused with
  `route=review-controller`. `review_begin` uses a review variant of the preflight. The
  persisted review checks the flowplan plan before `review_host_open`.

### 5.6 `odin/agentpolicy` (prompt repair only)

`Permission` gains `Node_Access`; `Request` gains a last field `access: agent.Access_Level`.
The package already imports only Miko `agent` and `turnprofile`, so its exact dependency
closure (`odin/agentpolicy/check.py`) does not change. `p.request == r` already binds the
level into the policy. `prompt_route` takes the effect's level and sets `Node_Access` when it
is not `Locked`.

Checks in `odin/agentpolicy/admission.odin`, keeping the present order of reasons:

| Line | Rule | Reason |
|---|---|---|
| `:110` | `r.permission > .Node_Access` or `r.access > .DangerFullAccess` | `Invalid_Request` |
| `:113`, not a `.Turn` | also `r.access != .Locked` | `Invalid_Request` |
| `:124`, local turn | accept only `Deny_All` with `Locked`, or `Node_Access` with a level other than `Locked` when `c.vendor == .ClaudeCode` | `Unsupported_Feature` |
| `:163`, `resolve_http` | still requires `Deny_All`; also `r.access != .Locked` is refused | `Unsupported_Feature` |

**The worker needs its own check.** `execute_with_clock` in
`odin/agentpolicy/worker/execute.odin` relies on `policy.resolve` (`:145`) and builds a
`Session_Config` without `access` (`:191`). Once `resolve` accepts `Node_Access`, the worker
would run such a request `Locked` without saying so. Directly after the `resolve` refusal and
before `controlled_begin`:

```odin
if request.permission != .Deny_All || request.access != .Locked {
 out.admission = .Rejected; out.reason = .Unsupported_Feature; return
}
```

Placed there, every refusal that already comes earlier, including `resolve`'s own reasons,
keeps its precedence, the grant stays `.Fresh` and the control stays unstarted. The worker's
`Session_Config` does not change.

### 5.7 `odin/runprogress`

Only `job_scalars` changes: `unknown_outcome = j.unknown_outcome || j.tools_ran`. A stopped turn
whose tool ran then maps to `Unknown`, `mon_stop_settle` ends it as `.Lost`, and no replacement
is reserved. A verified success is still a success, because `mon_outcome` tests `verified`
before effects. `map_outcome` and its proof do not change. Prompt repair is closed by
`clean_refusal`.

## 6. Durable records

### 6.1 Generation marker: the policy digest

Every record commits `Header.identity.policy`. For all agent-capable forms except the derived
child this is, or wraps, `policy_digest`, whose preimage begins with a version string. That
string is the record version to bump. No header, frame or binding layout changes.

```odin
Access_Rule :: enum u8 {Locked_V1, Node_Access_V2} // zero is the old generation

POLICY_PREFIX    :: "noko-local-v1/runhost-1/claude-code/deny-all/no-tools" // unchanged
POLICY_PREFIX_V2 :: "noko-local-v1/runhost-2/node-access/stated-or-default"
#assert(len(POLICY_PREFIX_V2) == len(POLICY_PREFIX)) // 53; the preimage stays 129 bytes

policy_digest :: proc(fingerprint, boot, limit, start_ms, deadline_ms, stall_ms,
                      rule := Access_Rule.Locked_V1) -> [32]u8
```

The default argument keeps existing golden tests as the check on old bytes. **Every production
create passes `.Node_Access_V2` explicitly.** Every production read tries V2 and then V1 and
returns the rule that matched:

| Form | Create | Read |
|---|---|---|
| ordinary, model, profile, monitored, V2 contract, plan, HTTP | `execute.odin:712` | `binding_policy_ok` → `binding_policy_rule(info, pin) -> (rule, ok)` |
| catalog | `execute.odin:722` | `catalog_binding_policy_ok`, same change |
| window | `window_admit.odin:336` | `window_unseal`, new `Window_Reopened.rule` |
| prompt repair | `prompt_binding.odin:115` | `prompt_open_policy`, new `Prompt_Policy.rule` |
| review | `review.odin:927` | `review.odin:1020`, `loop_read_darwin.odin:355` |
| session readers | none | `session_read_darwin.odin:192`, plain arm of `derived_binding_check` |

`Binding_Info` gains `rule`. Family runs admit no agent node (`family_darwin.odin:7`) and keep
their own policy. An old binary refuses a V2 record on every path that checks the policy; it
can only run agents locked, so there is no upgrade in either direction.

### 6.2 Derived reruns

`rs.derived_policy` hashes a domain string. Add `POLICY_DOMAIN_V2 ::
"noko.runstate.derived-policy.v2"` and a last argument `node_access := false`. `rs.Seed` gains a
last field `node_access: bool`, used by `seed_valid`. `lineage_header`, `derived_binding_build`,
`derived_binding_check` (returning the rule in `Binding_Check`), `verify_binding_any`,
`derived_seed_fill` and `gitfinal_darwin.odin:519` carry it. **A child takes its parent's rule.**
A child of a legacy run stays locked.

### 6.3 Applying the rule

Add `apply_access_rule(plan: ^fr.Plan, rule: Access_Rule)` in `runhost`: `.Locked_V1` calls
`fr.plan_lock_access`. Call it immediately after every reopen compile that can launch or report:
`execute.odin:1198` block, `rerun_derive_darwin.odin:297` block, the window owner plan, and
`prompt_host_darwin.odin` on open but not on create. The access check of 5.5 runs after it, so
a locked legacy record on an ACP grant still resumes.

### 6.4 Visibility

`View` gains `agent_access: [ACCESS_JSON_MAX]u8` and its length, rendered in `fill_view` from
the applied plan. `render_view_json` appends `,"agentAccess":[…]` as the last field when the
plan has agents. A typed HTTP run prints `"agentSandbox":null`. Size the buffer from
`fr.MAX_NODES` and the ID bound, and assert that it fits the `1 << 17` output buffer.

There is no separate access file. The record already seals the source bytes and the policy
version, and those two determine every level. A copied table could only disagree with them. A
later change of default must bump the policy string again.

## 7. Descriptions and patches

In `describe`, after `apply_patch`, fill the effective value into each agent node and each agent
payload that lacks `agentSandbox`, using `agentaccess.resolve("", false)`. Skip a payload whose
`executionBackend` is not a CLI backend, because there the field would be an error. Values from
the compiled plan (`fp.node(...).access`) are used for unpatched nodes so an inherited statement
shows correctly. `apply_patch` does not change:

| Payload | Patch | Result |
|---|---|---|
| `read-only` | `model` only | `read-only` |
| `read-only` | `danger-full-access` | `danger-full-access` |
| `read-only` | CLI backend, no sandbox | `read-only` |
| `read-only` | HTTP backend, no sandbox | field absent |

The last row can widen if a later patch returns the node to a CLI backend without stating a
level. One `describe` call applies one patch object, so this cannot happen inside a request.

## 8. Ownership and failure paths

* `agentaccess` owns no memory. `Access` values are plain copies. `Access_Refusal.node` borrows
  the plan; `Report` copies it because it outlives the session.
* An allocation failure while authorizing keeps its present result: nothing launched.
* A refused level consumes no ticket, creates no run entry and leaves no host directory.
* Cancellation, timeout, truncation, output cap, invalid result or cleanup failure after a tool
  started is unknown. Durable runs settle `.Lost`; the V2 contract pauses for `reconcile`.
* A tampered policy field matches neither rule and fails with the existing policy refusal. It
  never falls back to a rule.

## 9. Kept locked, and open on purpose

* **`noko ai run` stays locked and gains no option here.** Its help and authorization describe
  one turn without tools, and users did not choose the workflow default for it. An explicit
  option needs its own flag, help text and tests.
* Research agents, HTTP turns, the agentpolicy worker and replay programs stay locked.
* **Local concurrent fan-out.** Rust also requires a read-only chain for *local* fan-out with
  concurrency above one (`local_routes.rs:131`). The slice names only dynamic and external
  nodes, so omitted workers here follow the default. Two full-access workers can then write to
  one working directory at once. This needs a user decision.
* Dynamic and external fan-out: whoever adds them must overwrite emitted nodes with the parent's
  level and refuse an external callee that is not `read-only`. Neither may use `resolve`'s default.
* Applying instance `nodePatches` at execution. No run path does so today.
* A monitored turn whose tool is silent for the stall window is stopped and ends `.Lost`.
  Counting tool progress as liveness is separate work.
* Showing the level in the web consoles and GraphQL.
* No live provider was used. Real vendor behaviour at each level rests on Miko's own evidence.

## 10. Lean and Quint

None new. The route table, the resolver and the A4 agreement are finite and small enough to test
over their whole domain. No new state machine or arithmetic is added. The adapter machine,
`map_outcome`, the progress engine and the store codecs keep their code, so their existing proofs
and models must pass **unedited**. If an implementation needs to edit one of them, stop: it has
left this design.

## 11. Acceptance tests

New directory `tests/full_access/` with `consumer/main.odin`, `check.py`, `mutations.py` and
`expected.tsv`. Expectations come from the listed source, never from the code under test.

| ID | Test | Independent expectation |
|---|---|---|
| T1 | consumer: `resolve`/`parse` over the three values, omitted, `""`, `no-tools`, `readOnly`, `READ-ONLY`, trailing space | section 1, hand-written table |
| T2 | consumer: `adapter.access_supported` over every route and level | `expected.tsv`, typed from Miko's document table |
| T3 | consumer: Miko itself agrees. Open each driver offline with each level against a missing executable; "unsupported" must match T2 | the driver's error kind |
| T4 | consumer: both compilers give equal `Access` for each source in T1, and refuse the key on literal, pass and fail nodes | T1 |
| T5 | flowplan test: base states `read-only`, derived node is silent → `read-only`; derived states wider → wider | section 5.2 |
| T6 | adapter tests: every permission/level pair on Step and Authorization; only the A4 pairs reach the fake driver, with the exact `config.access` | A4 |
| T7 | adapter tests: tools started, then late cancel, truncation, empty result, output cap, cleanup failure → unknown, not retry safe; success → neither | A9 |
| T8 | adapter test: `PermissionDenied` stops at Locked and does not stop at each tool level | Miko contract |
| T9 | runprogress test: `job_scalars` with `tools_ran` over all reasons and cleanups never gives `None_Outstanding` | A9 |
| T10 | `check.py`: standalone and durable CLI runs with recording fake launchers for Claude, Codex, Pi and ACP. Compare argv or wire for omitted and each stated level | literals copied from Miko's document |
| T11 | `check.py`: each refused pair, standalone and durable: exact stderr, exit 1, launcher never started, store root still empty | section 3 |
| T12 | flowrun and runhost tests: HTTP omitted runs; HTTP stated is refused, including `danger-full-access` | Riela rule |
| T13 | `check.py`: legacy record (below) resumes with the old argv `--tools "" --permission-mode dontAsk` and reports `legacy` | argv in `odin/flowrun/tests/check.py` at base |
| T14 | `check.py`: recompute the V1 and V2 policy digests in Python from the binding bytes; new runs match V2, legacy match V1, one changed byte is refused | SHA-256 over the documented 129 bytes |
| T15 | runhost tests: one legacy and one new record per form in 6.1 and a derived child of each; compare the applied level | A7 |
| T16 | `check.py`: monitored run, tool starts, turn stalls: exactly one launch, final `.Lost` | A9 |
| T17 | workflowdescription tests: the table in section 7 | Rust `instance.rs:206`–`:231` |
| T18 | agentpolicy tests: every permission and level byte pair on a Claude, a Codex and an HTTP turn, and each level on Fetch and Decision, give the listed reason | table in 5.6 |
| T19 | worker test: a Claude request with a matching policy and grant, `Node_Access`, each tool level. `resolve` accepts it; the worker returns `.Rejected`, `.Unsupported_Feature`, with an equal grant and control, no clock call, no receipt and no text | 5.6 |

**Legacy records.** The create path takes its rule from `ACCESS_CREATE_RULE`, which is
`.Node_Access_V2` unless the build sets `-define:RUNHOST_LEGACY_ACCESS=true`; that is allowed only
together with `RUNHOST_DRIVER` (`#assert`). T13 creates a run with that driver build, kills it at
the existing `before_initial_receipt` barrier (`odin/runhost/driver_darwin.odin`), and resumes with the plain production binary.
T14 proves in Python that the bytes are the old format.

**Mutation controls.** `mutations.py` copies `odin/` and `tests/` to a scratch directory, links
`vendor`, and first requires the unmutated copy to pass. Each mutant replaces an anchor that must
occur exactly once, must compile, and must fail with the named label. It never edits the checkout.

| Mutant | Must fail |
|---|---|
| M1 the default in `resolve` becomes `Read_Only` | `T1-default` |
| M2 `apply_access_rule` does nothing | `T15-legacy-locked` |
| M3 the A9 line in `build_outcome` is removed | `T7-unknown` |
| M4 `access_supported` allows ACP `ReadOnly` | `T2-route` |
| M5 the inheritance walk is removed | `T5-inherit` |

## 12. Mise task

Add this task, and add `"verify:full-access"` to the `depends` list of `[tasks.test]`.

```toml
[tasks."verify:full-access"]
description = "Workflow agentSandbox: one default, exact driver levels, early refusals, HTTP rule, locked legacy records, unknown outcomes and mutation controls"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls", "build:noko-storage"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/agentaccess --forbid odin/adapter --forbid odin/flowrun --forbid odin/flowplan --forbid odin/runhost --forbid odin/cmd --forbid vendor
python -B "$deps" odin/flowplan --require odin/agentaccess --forbid odin/adapter --forbid odin/flowrun --forbid odin/runhost --forbid vendor
python -B "$deps" odin/flowrun --require odin/agentaccess --require odin/adapter --forbid odin/runhost --forbid odin/cmd
python -B "$deps" odin/adapter --require vendor/miko/agent --forbid odin/agentaccess --forbid odin/flowrun
work="$RAVEN_RUN_DIR"
for mode in none speed; do
  mkdir "$work/$mode" "$work/run-$mode"
  for suite in agentaccess adapter flowplan flowplan/local flowrun runprogress workflowdescription; do
    odin test "odin/$suite" -vet -o:"$mode" -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:"$work/$mode/$(echo "$suite" | tr / -)-tests"
  done
  odin build tests/full_access/consumer -vet -vet-packages:main -o:"$mode" -out:"$work/$mode/consumer"
  "$work/$mode/consumer" tests/full_access/expected.tsv
  python -IB scripts/noko_artifact.py build -- odin build odin/cmd/noko -vet -vet-packages:main,flowrun,runhost -o:"$mode" -out:"$work/$mode/noko"
  odin build odin/cmd/noko -vet -vet-packages:main,flowrun,runhost -o:"$mode" -define:RUNHOST_DRIVER=true -define:RUNHOST_LEGACY_ACCESS=true -out:"$work/$mode/noko-legacy"
  python -B tests/full_access/check.py "$work/$mode/noko" "$work/$mode/noko-legacy" "$work/run-$mode"
done
python -B tests/full_access/mutations.py "$work/mutations"
'''
```

The runhost native tests, including T12 and T15, run in `test:runhost`, which the gate runs; M2
runs only T15 by name inside its copy. T18 and T19 run in `test:agentpolicy`.

## 13. Files

* **Add:** `odin/agentaccess/{agentaccess,agentaccess_test}.odin`, `odin/flowrun/access.odin`,
  `odin/flowrun/access_test.odin`, `odin/adapter/access_test.odin`,
  `odin/runhost/access_rule.odin`, `odin/runhost/access_rule_test.odin`, `tests/full_access/*`.
* **Change, compile:** flowplan `schema`, `plan`, `inspect`, `diagnostic`; flowplan/local `view`,
  `preflight`, `single`, `review`; flowrun `plan`, `types`, `run`, `dispatch_darwin`,
  `turns_darwin`, `cli`.
* **Change, run:** adapter `types`, `plan`, `run`, `codex_darwin`, `protocol_darwin`;
  `runprogress/outcome`; `agentpolicy/admission`, `agentpolicy/worker/execute`.
* **Change, durable:** runhost `types`, `pure`, `execute`, `coordinator`, `report`,
  `binding_plan`, `catalog_binding`, `catalog_reopen_darwin`, `admit_pin_darwin`,
  `window_admit`, `window_host`, `window_driver`, `window_session`, `prompt_binding`,
  `prompt_host_darwin`, `prompt_drive_darwin`, `prompt_issue`, `review`, `loop_read_darwin`,
  `session_read_darwin`, `derived_binding`, `derived_host_darwin`, `rerun_derive_darwin`,
  `rerun_selection_darwin`, `gitfinal_darwin`; `runstate/derived`.
* **Change, surface:** planhost/cli `cli`, `decide`, `review_cli_darwin`,
  `review_persist_darwin`; `workflowdescription/describe`; `mise.toml`.
* **Change, tests of 5.6:** `odin/agentpolicy/admission_test.odin`,
  `odin/agentpolicy/admission_http_test.odin`, `odin/agentpolicy/worker/execute_test.odin`.
* **Change, closure checks (table in 5.2):** `odin/flowplan/tests/boundaries.py`,
  `odin/flowplan/tests/replay_controls.py`, `odin/planhost/check.py`,
  `tests/nodecatalog/mutants.py`, `tests/single_node_execution/mutants.py`,
  `tests/workflow_description/check.py`.
* **Existing expectations that legitimately move:** new-run argv or wire in
  `odin/flowrun/tests/check.py`, `odin/runhost/tests/check.py`, `tests/launch_profiles`,
  `tests/standalone_profiles`; the V1 prefix computed for new runs in `odin/runhost/check.py`,
  `tests/native_parity/durable.py`, `tests/catalog_durable/process_check.py`; description output
  for agent nodes. Keep `noko ai run` and `tests/codex_route` expectations if that route is
  `ai run`; check before editing.

## 14. Implementation instructions

Work in order. Do not edit `vendor/`, submodule pins, proofs or `.qnt` files. Do not delete a
test to make a step pass. Before starting, run the ten gate tasks once and record any failure
that already exists.

1. Add `odin/agentaccess` exactly as in 5.1, with T1 as its test. Run `odin test odin/agentaccess`.
2. **Adapter.** Append the enum values and fields of 5.4. Add `access_supported` and
   `authorize_access`. Rewrite `permission_reason` in the stated order. Extend
   `reason_category` and `reason_message` (`Access_Unsupported` has the category of
   `Unsupported_Feature`).
3. Set `access` in every return of `make_session_config`. Change the Codex and Pi options.
4. Add `Run.access` and `Run.tools_started`. Add the denial mapping and the A9 rule. Write T6 to
   T8. Run `mise run test:adapter`; the model and proof must pass unedited.
5. **flowplan.** Change `schema_node`, reindexing carefully; add the inheritance walk in `lower`
   as one helper `node_access(p, m, row)`; extend `Node_View`; append `Unsupported_Access` and
   its diagnostic text. Write T5. Search for positional `Node_View` literals. In the same step
   update the six closure checks of the 5.2 table: `boundaries.py` admits `odin/agentaccess` and
   nothing else, and the copying scripts stage it. Do not relax `FORBID` or the exact comparison.
   Run `mise run test:flowplan`.
6. **flowrun.** Change the parser, `Node`, `Effect`, `Job_Scalars`, `Code` and `code_text`. Add
   `access.odin`. Set `access` in `run.odin:681`.
7. In `view.odin`, copy `n.access` into `p.nodes[i].access`. Confirm that `isolate` keeps nodes.
8. Rewrite the authorization part of `run_grant_step` as in 5.5, for all four route groups, and
   select the limits. Delete the literals `.Deny_All` at `:248`, `:264` and `:272`.
9. Add the refusal checks for the standalone rows of the 5.5 table, the HTTP check and the review
   rule. Write T4, T11 (standalone) and T12. Run `test:flowplan`, `test:flowrun`,
   `test:adapter-consumer`.
10. `runprogress/outcome.odin`: change `job_scalars` only. Write T9.
11. **agentpolicy.** Add the enum value and field, then the four checks of the 5.6 table in
    `admission.odin`. In the same step add the `Deny_All`/`Locked` check to
    `worker/execute.odin`, before `controlled_begin`. Write T18 and T19; the T19 fixture must use
    `claude-code` with an empty `codex_home`, because `resolve` refuses the level for Codex before
    the worker check is reached. Run `mise run test:agentpolicy`; the closure list must not change.
12. **Durable policy.** Add `Access_Rule`, `POLICY_PREFIX_V2` and the `rule` argument. Convert the
    readers in 6.1 first, then the creates. Then `grep -rn 'policy_digest(' odin/runhost`: every
    production call must name a rule. Do the same for `window_policy_digest`.
13. Apply 6.2 to `runstate/derived.odin` and its callers. `grep -rn derived_policy odin` must show
    no production caller that omits the rule.
14. Add `apply_access_rule` and call it at the places in 6.3. Set `Effect.access` in
    `coordinator.odin:1183` and `window_driver.odin:483`. Pass the level to `prompt_route`.
15. Add the durable refusal checks and the `Report` detail. Confirm with T11 that a refused create
    leaves an empty store root.
16. Add `agentAccess` to the durable view and to `workflow validate`, whose 512-byte buffer must
    become an allocated one. Search for strict readers of these outputs with
    `grep -rn 'highest_attempt\|maxIssues' odin tests` and extend them.
17. Apply section 7. Write T17.
18. Add `ACCESS_CREATE_RULE` with its `#assert`. Write T15, one row per form.
19. Update only the moved expectations of section 13. For each, state in the commit notes why the
    run is a *new workflow run*. An expectation about an old record or `noko ai run` must not move.
20. Write `tests/full_access` and the mise task, and add it to `[tasks.test]`.
21. Run in the foreground, keeping logs and exit codes: `build:noko`, `test:adapter`,
    `test:adapter-consumer`, `test:codex-route`, `test:aicli`, `test:flowplan`, `test:flowrun`,
    `test:runhost`, `test:agentpolicy`, `verify:packages`, `verify:full-access`. Then the tasks
    whose files moved: `test:planhost`, `verify:node-catalog`, `verify:single-node-execution`,
    `verify:standalone-profiles`, `verify:catalog-durable`,
    `verify:prompt-route`, `verify:prompt-turns`, `verify:progress-cuts`, `verify:windows`,
    `verify:workflow-http`, `verify:rerun-evidence`, `verify:review-persist`,
    `verify:derived-finalize`, `verify:workflow-description`. Report any that did not run or failed.
