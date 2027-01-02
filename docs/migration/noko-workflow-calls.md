# Calling another workflow from a step (`noko-workflow-calls`, N30)

Base: `5bb4574ca338ac2d722b1bfe825b0a6a620e38cd`. Rust evidence: `git show 3c7ee38:crates/…`.
Everything about today's code comes from reading source at the base commit. Nothing was built or run.
Section 17 says what was checked.

| Area | Decision |
|---|---|
| Plan language | `noko-plan-2` gets the node kind `workflow`, reserved tag 10. It is a step kind, so it also works as a fan-out worker or join |
| Child run | An ordinary durable run with its own journal, in a private store below the root run's host directory |
| Definitions | `--workflows DIR` on `run`. All reachable callees are checked and frozen before anything durable exists. `resume` never reads DIR |
| Limits | 16 definitions, 4 MiB of source, 8 calls deep, 4 fan-out calls on one chain, 16 live and 256 total child runs. Cycles are refused |
| Consent | One grant for the whole tree. Each child gets only the grants its own plan needs |
| Resume | The same step reopens the same child. The child applies its own recovery rules |
| Unknown outcome | A child that is not provably settled makes the parent `ambiguous` |
| Records | Journal header version 4 and the `NOKOPLN1` binding, unchanged. The base binary refuses such a run with `invalid_plan` |

## 1. Verified current gap

* `flowplan/graph.odin` `Node_Kind` ends at `Data = 6`, and `flowplan/kinds.odin` `KIND_NAMES` has seven names. A
  plan cannot name another workflow.
* `flowplan/graph.odin` `resolve_graph` resolves every target inside one plan. `extends` merges definitions at
  compile time and is not a call.
* `runhost/step_host_darwin.odin` `step_worker` has workers for command, sleep and data only.
* `runhost/execute.odin` `execute_run` admits one source without bindings (`admit_or_question`). A durable file run
  therefore cannot start a definition with a required parameter.
* `runhost/execute.odin` gates grants on the counts of the one plan (`plan.agents`, `plan.commands`).
* `noko workflow run-child` (`runhost/family_darwin.odin`) runs one fixed PARENT and CHILD pair from the command line.
  It is not a step and is not changed.
* `odin/callstep` runs one step of a catalog definition. It is a different command. It keeps refusing the new kind
  because its capabilities do not name it.

## 2. User journey

`flows/review.json` is a workflow with one parameter `file`. The main plan contains:

```json
{"id":"review","kind":"workflow","workflow":{"id":"review","inputAs":"text","parameter":"file"}}
```

An earlier step returns `{"files":["a.odin","b.odin"]}`. Its edge says `"itemsFrom":"/files"` and names the step above
as worker.

    noko workflow run --store S --run-id 7 --workflows /abs/flows --authorize-launch --claude … plan.json

One `review` run starts per file. The join gets their results in item order. The report lists the child runs under
`calls`. After a crash, `resume` with the same grant continues each unfinished child where it stopped. It does not need
`--workflows`. If a child fails, the report names the child run and a fixed reason, without quoting any content.

## 3. Rust reference and differences

Sources: `runner/execution/cross_workflow.rs`, `runner/fanout/external.rs`, `external_nested.rs`,
`noko-session/local_fanout.rs`, tests `execution/tests/cross_workflow/*`.

| Topic | Rust | Here | Reason |
|---|---|---|---|
| Form | A transition with a callee and a resume step | A step kind | Ordinary, worker and join steps need no second mechanism |
| Input | The handoff object becomes the callee's variables | The object's members become the callee's parameters. A text can be bound to one parameter | Parameters are what a plan here can read |
| Output | The callee's root output goes to the resume step | The callee's final text is the step's result | Same |
| Callee pin | Id, digest, authority, entry step | Exact source bytes, frozen with the run | Drift cannot happen |
| Admission | Whole static graph before a session exists | Same | |
| Cycles | A cross-workflow cycle runs until depth 8 | Refused before the run | The brief. Such a run can only fail later |
| Depth | 8 cross-workflow, 4 external fan-out | Same numbers, both counted over the whole chain | One rule |
| Child total | No total bound | 256 | The brief |
| Live children | Host setting | 16, computed from the plan | Each open run holds descriptors and about 2 MiB |
| Unsettled callee | Caller `failed`, `cross_workflow_child_unsettled_attempt` | Caller `ambiguous` | `failed` would claim to know the outcome |
| Rerun of the calling step | Starts a new callee | Not available. Versioned runs have no rerun | Section 16 |
| Callee entry step | Can be named | Always the callee's own entry | Section 16 |

## 4. Plan language

```
"workflow": {"id": ID, "inputAs": "object" | "text" | "none", "parameter": ID}
```

* The kind exists only in `noko-plan-2`. `id` is required and is a literal valid id, never a `param` reference.
* `inputAs` defaults to `"object"`. `parameter` is required with `"text"` and refused with the other two
  (`Unsupported` at that member).
* A step may state `input` like a command step. The projected input is what the call reads.
* The result limit is 65,536 bytes, and 4096 bytes as a fan-out worker (`fr.result_limit`).
* For `itemsFrom` waves a workflow worker counts as a writer. The callee is unknown when the plan is compiled. With
  concurrency 2 the plan must say `"writeOwnership":{"mode":"shared-workspace"}`. Static waves are not changed.

**Input rules**, applied by the worker before the child exists:

| `inputAs` | Rule |
|---|---|
| `object` | One JSON object with at most 64 members. Each member binds the parameter of that name. A string gives its decoded text. Any other value gives its compact JSON, the same rule as fan-out items |
| `text` | The whole input binds `parameter` |
| `none` | The input is not used |

Every bound value follows the parameter rule: 1 to 4096 bytes, not blank, no NUL. A repeated or unknown name, or a
missing required one, fails the step. Nothing is dropped silently.

## 5. Callee definitions: `--workflows DIR`

`DIR` is absolute and canonical (`root_spelling_ok`). The file of callee `X` is `DIR/X.json`, read through the
platform's bounded `snapshot`, like FILE. The source's own `id` must equal `X` byte for byte. This also catches a
case-insensitive volume.

The option is taken only by an ordinary durable `run`. It is a usage error with every mode that `--commands` excludes,
and with `resume`. A plan without calls is `denied` when the option is present. A plan with calls is `denied` without it.

**The closure check** runs after the root plan is admitted and before a directory, lock or pool exists:

1. Walk breadth first from the root plan. Read and admit each new callee once.
2. A callee needs values to compile. Bind the text `x` to the parameters the call will supply: every declared one for
   `object`, only `parameter` for `text`, none for `none`. A callee called in several ways is admitted once per
   distinct way.
3. Refuse a callee that asks a question. Nobody could answer it.
4. Collect the edges of the call graph and run `wc.graph_check` (section 7.1).
5. Compute the needs of the tree: does any plan have an agent step, does any have a command step.
6. With a grant present, check every callee's access levels (`fr.grant_access_check`, `command_access_check`). With
   `--commands`, check that every secret variable of every callee is usable.

| Code | Meaning |
|---|---|
| `call_missing` | `DIR/X.json` cannot be read |
| `call_invalid` | It does not compile or is not admitted |
| `call_id` | Its `id` is not `X` |
| `call_input` | `parameter` is not declared, a required parameter gets no value, or `object` is used for a callee without parameters |
| `call_question` | It contains a question |
| `call_cycle`, `call_depth`, `call_fanout`, `call_width` | Graph limits |
| `call_limit` | More than 16 definitions, more than 4 MiB, or a store path too long for a child store |

The error line gets ` workflow=X`. Refusals have exit code 1 and leave the store unchanged.

## 6. Invariants

| # | Invariant |
|---|---|
| C1 | One ticket has at most one published child run, over every crash and resume |
| C2 | A child is created only when no earlier try of that ticket has a journal. Uncertain evidence creates nothing |
| C3 | A parent step succeeds only with the final text of a `succeeded` child that was read under that child's owner |
| C4 | A child with an unknown outcome never gives a definite parent outcome, unless a stop of the parent wins |
| C5 | Every chain has at most 8 calls and at most 4 fan-out calls. No workflow reaches itself |
| C6 | At most 16 child runs are live and at most 256 are created per root run |
| C7 | The definitions of a run never change after creation. Their digest is part of the run's policy |
| C8 | No child launches anything unless the root's grant matched in this process |
| C9 | A child's deadline is never earlier than its parent's |
| C10 | Evidence, call rows and error lines hold ids, fixed words and numbers only |
| C11 | Runs without calls keep their bytes, gates and output |

C9 matters for the outcome. If a child reports `timeout`, the parent's next sample is also past its own deadline, and
`rs.decide_priority` ends the parent as `timeout`.

## 7. Packages and public API

```
workflowcall (new, pure) ◄── runhost
flowplan (workflow.odin) ◄── flowplan/local, planhost ◄── runhost
flowrun (kinds, call_input.odin) ◄── runhost
```

`runstate` and `runstore` get no code change. The traits row gives the kind its records, evidence and repeat rule.

### 7.1 `odin/workflowcall` (imports only `core:`)

```odin
package workflowcall

MAX_CALLEES :: 16;  MAX_DEPTH :: 8;  MAX_FANOUT_DEPTH :: 4;  MAX_LIVE :: 16
MAX_RUNS    :: 256; MAX_TRIES :: 4;  MAX_TREE_BYTES :: 4 << 20
MAX_ID :: 128;      EVIDENCE_BYTES :: 192

// graph.odin. Node 0 is the root plan, node k is callee k-1.
Edge :: struct {present, fanout: bool, width: u8} // width: concurrency of the wave, 1 or 2
Graph :: struct {n: int, edges: [MAX_CALLEES + 1][MAX_CALLEES + 1]Edge}
Graph_Refusal :: enum u8 {None, Invalid, Cycle, Depth, Fanout, Width}
graph_add   :: proc(g: ^Graph, from, to: int, fanout: bool, width: u8) -> bool // merges to the larger demand
graph_check :: proc(g: ^Graph) -> (why: Graph_Refusal, node: int)

// name.odin
Call_Name :: distinct [16]u8 // all zero: the root run
call_name  :: proc(parent: Call_Name, serial: u32, try: u8) -> (name: Call_Name, run_id: u64)
entry_name :: proc(prefix: u8, name: Call_Name, dst: ^[34]u8) -> string // 'c' or 'r', '-', 32 hex digits
entry_parse :: proc(leaf: string) -> (prefix: u8, name: Call_Name, ok: bool)

// record.odin: the reservation of one try
Record :: struct {parent: Call_Name, run_id: u64, serial, item, depth, callee: u32, step: [MAX_ID]u8, step_n: u32}
RECORD_BYTES :: 212
record_encode :: proc(name: Call_Name, r: Record) -> [RECORD_BYTES]u8
record_decode :: proc(name: Call_Name, data: []u8) -> (Record, bool)

// callees.odin: the frozen definitions
Callee :: struct {id: string, source: []u8, digest: [32]u8} // lifetime: slices of the file bytes
Callees :: struct {grant: [32]u8, max_steps: u32, agents, commands: bool, n: int, rows: [MAX_CALLEES]Callee}
callees_size   :: proc(c: ^Callees) -> (int, bool)
callees_encode :: proc(c: ^Callees, dst: []u8) -> (n: int, ok: bool)
callees_decode :: proc(data: []u8) -> (Callees, bool)

// decide.odin
Try_State :: enum u8 {Absent, Debris, Published, Uncertain}
Action    :: enum u8 {Create, Reopen, Refuse, Uncertain}
decide :: proc(tries: [MAX_TRIES]Try_State) -> (action: Action, try: int)
decide_call :: proc(tries: [MAX_TRIES]Try_State) -> (action: Action, try: int)

Child_End :: enum u8 {Succeeded, Failed, Step_Limit, Timeout, Cancelled, Exhausted, Internal, Uncertain}
Reason :: enum u8 {None, Child_Failed, Child_Step_Limit, Child_Timeout, Child_Cancelled, Child_Exhausted,
	Child_Internal, Child_Refused, Result_Size, Input_Json, Input_Object, Input_Count, Input_Name, Input_Value,
	Input_Unknown, Input_Missing, Call_Limit}
Outcome :: enum u8 {Done, Failed, Stopped, Lost}
settle :: proc(end: Child_End, parent_stopped: bool, size, limit: int) -> (Outcome, Reason)
render_failure :: proc(dst: ^[EVIDENCE_BYTES]u8, why: Reason, name: Call_Name) -> int
```

**`graph_check`.** First check `n`, the range of each width and that node 0 has no incoming edge (`Invalid`). Remove
nodes with no remaining outgoing edge, repeatedly. If a node remains, the answer is `Cycle` with the lowest one.
In removal order compute for each node `u`, over its edges `u → v`, with 0 for a node without calls:

    height(u) = max(1 + height(v))
    fan(u)    = max(f + fan(v))              f = 1 for a fan-out edge, else 0
    live(u)   = max(w * (1 + live(v)))       w = width

Then test `height(0) <= 8`, `fan(0) <= 4`, `live(0) <= 16`, in this order. `live` is right as a maximum, because one
run has either one ordinary step or one wave active. Saturate at 255.

`live` is needed because nested waves double. Three nested waves of width 2 keep 14 runs open and are allowed. Four
keep 30. Four waves below four plain calls keep 94, which is more descriptors than the usual limit of 256 permits.

**Names.** `digest = SHA-256("noko-call-1" ‖ parent[16] ‖ serial u32 LE ‖ try u8)`. The name is bytes 0 to 15.
`run_id` is bytes 16 to 23 as little-endian u64, and 1 if that is 0. The attempt is not an input, so a repeated
attempt finds the same child. Vectors (computed with Python `hashlib`):

| Parent | Serial | Try | Name | Run id |
|---|---|---|---|---|
| zero | 2 | 0 | `9f450463a06c500964f4226861a93425` | 4214984038338952030 |
| zero | 2 | 1 | `64fc02c3402ef626d30678069e338dfe` | 12873551595653398329 |
| zero | 3 | 0 | `3c3dbf2062fa2ce558efa41d10169b83` | 1646685680381919317 |
| first row | 2 | 0 | `bebc2ad101782ecb0dcbf8ad7021b683` | 10680060217408534978 |

**Record.** `NOKOCAL1`, parent 16, run id 8, serial 4, item 4, depth 4, callee 4, step length 4, step 128 (zero
filled), then SHA-256 over `name ‖ the 180 bytes before`. Integers are little-endian. 180 + 32 = 212.

**Callees file.** `NOKOCLS1`, grant 32, max steps u32, flags u8 (1 agents, 2 commands), count u8, then per callee: id
length u8, source length u32, id, source. The decoder wants the exact end, valid distinct ids, `1 <= n <= 16`,
`1 <= max_steps <= 256` and no unknown flag.

**`decide`.** Look at tries 0 to 3 in order: `Absent` gives `Create`, `Published` gives `Reopen`, `Uncertain` gives
`Uncertain`, `Debris` continues. After four debris tries the answer is `Refuse`.

**`decide_call`** is what the host acts on. It is `decide`, except that a `Create` with any later try that is not
`Absent` is `Uncertain`: tries are made in order, so such evidence means an earlier reservation was lost. The host
therefore probes past an absent try, up to the fourth, and stops only at a published or uncertain one.

**`settle`.** `Uncertain` gives `Lost`, also when the parent is stopped. The parent's own sample then still decides
first. `Succeeded` gives `Done` when `1 <= size <= limit`, else `Failed, Result_Size`. For any other end, a stopped
parent gives `Stopped`. Otherwise it is `Failed` with the matching `Child_*` reason.

**Evidence:** `{"status":"failed","op":"workflow","reason":"child_failed","call":"c-…"}`. The reason is the enum name
in lower snake case. The longest is 107 bytes. The `call` member is left out for a zero name.

### 7.2 `flowplan/workflow.odin`

```odin
Call_Input :: enum u8 {Object, Text, None}
Workflow_View :: struct {id: string, input_as: Call_Input, parameter: string} // lifetime: borrows the plan
workflow :: proc(p: ^Plan, i: Node_Index) -> (Workflow_View, bool)

Parameter_Name :: struct {text: [128]u8, n: int, required: bool}
// Reads the declarations of every layer without binding them. n is at most 64.
declared_parameters :: proc(source: []u8, out: ^[64]Parameter_Name, a: mem.Allocator) -> (n: int, code: Code)
```

`declared_parameters` is needed because a definition with a required parameter does not compile without a value, and
the diagnostic does not name the parameter.

### 7.3 `flowrun`

`Node_Kind.Workflow = 10`, `Plan.calls: int` (steps of the kind) and `call_input.odin`:

```odin
MAX_CALL_PARAMETERS :: 64
Call_Refusal :: enum u8 {None, Json, Object, Count, Name, Value}
Call_Row :: struct {name, value: Span} // into pool
// Decodes one JSON object into names and text values. pool needs len(text) bytes. Nothing is allocated.
call_object :: proc(text: []u8, rows: ^[MAX_CALL_PARAMETERS]Call_Row, pool: []u8) -> (n: int, why: Call_Refusal)
```

It uses `flowgraph.scan_json` and the private helpers of `dynamic.odin` (`value_space`, `value_end`, `string_end`,
`item_text`), as `items_find` does. A decoded text is never longer than its JSON form, so `len(text)` bytes suffice.
`Name` means a repeated name, or one that is empty or longer than 128 bytes. `Value` means `text_valid` failed.

### 7.4 `runhost` (private)

| File | Content |
|---|---|
| `workflow_grant.odin` | `strip_workflows(rest, buf) -> (out, dir, found, ok)`, `workflows_request_ok(req)` |
| `call_tree_darwin.odin` | `Call_Tree`, `calls_open`, `calls_stage`, `calls_reopen`, `tree_need`, `calls_grant_ok`, `calls_release`, `admit_bound` |
| `call_host_darwin.odin` | `Call_Slot`, `Call_Frame`, `call_prepare`, `call_work`, `call_probe`, `call_capture`, the child platform, `call_cut` |
| `call_view_darwin.odin` | `fill_calls`: the rows of the report |

```odin
// lifetime: owned by the root Session. Freed in step_hosts_release, after the pool joined every worker.
Call_Tree :: struct {
	a: mem.Allocator,
	req: ^Request,             // the root's request: grant and command directory
	file: []u8,                // the bytes of `callees`
	callees: wc.Callees,       // slices of file
	digest: [32]u8,            // SHA-256 of file
	calls_fd: i32, device: u64,
	root: [1024]u8, root_n: int, // ROOT/h-IDHEX/calls
	runs: u32,                 // atomic: try records in calls_fd
}
Call_Session :: struct {
	tree: ^Call_Tree,          // shared by every child session
	frame: ^Call_Frame,        // nil in the root session
	granted: bool,
}
// lifetime: part of a Call_Slot of the parent Session. Borrowed by one worker until its job is joined.
Call_Frame :: struct {
	tree: ^Call_Tree,
	parent: Platform, job: ^fr.Job,
	name: wc.Call_Name, callee: int, depth: u32,
	bindings: [64]fpl.Binding, n_bindings: int,
	end: wc.Child_End, has_end: bool,
	text: [fr.MAX_RESULT_BYTES]u8, text_n: int,
}
```

`execute_with_host` gets one more parameter, `call: ^Call_Frame = nil`. No other entry changes.

## 8. One call, from dispatch to result

1. `dispatch_one` consumes the start right as for every step. For this kind `has_auth` is `s.calls.granted`.
2. `call_prepare` (coordinator thread) copies into the slot: the callee index, the view, serial, item, step id, the
   parent's name and depth, the result limit and the parent's absolute end (`start_ms + deadline_ms`). It allocates
   the slot once, as `data_prepare` does.
3. `call_work` (worker thread) builds the bindings from `job.eff.input`. A refusal ends the job as failed with the
   evidence and creates nothing.
4. For tries 0 to 3, `call_probe` looks at `calls/`:

   | Found | State |
   |---|---|
   | No `r-NAME` | `Absent` |
   | `r-NAME` of the wrong size or checksum, or no `c-NAME`, or no run directory in it, or no `journal` in that | `Debris` |
   | A valid record that names another serial, callee or run id | `Uncertain` |
   | `journal` exists | `Published` |
   | Any other error | `Uncertain` |

   No journal proves that nothing was launched. `drive` runs only after `st.create` returned success.
5. `Create`: add 1 to `runs`. Above 256, subtract it again and fail with `call_limit`. Write `r-NAME`
   (`write_immutable`), make `c-NAME` (`make_host_dir`), then run the child with op `Run`.
   `Reopen`: run the child with op `Resume`. `Refuse`: `job_command_lost(job, true)`. `Uncertain`:
   `job_command_lost(job, false)`.
6. The child's request: root `calls/c-NAME`, the derived run id, `max_steps` of the callees file, `deadline_ms` = the
   parent's end minus now. If no time is left, the job is lost as not launched and the parent's sample gives
   `timeout`. `has_grant` and `commands` are set only if this callee's own plan has such steps.
7. `execute_with_host` runs it. Before its cleanup, `call_capture` copies the terminal cause and, for a success, the
   text of `rs.terminal_result(s.head)`.
8. The worker decides:

   | Child report | Job |
   |---|---|
   | Captured end | `wc.settle` |
   | Error `input_unknown` or `input_missing`, no journal | Failed with that reason |
   | Error `invalid_plan` or `limit` during admission, no journal | Failed, `child_refused` |
   | Any other error, and `call_probe` says `Debris` | Lost, not launched (`internal`) |
   | `has_unknown`, or any other case | Lost (`ambiguous`) |

   `busy` on a reopen (someone reads the child by hand) is retried every 20 ms for 5 s, unless the job is stopped.

**The child platform.** `ctx` is the frame. `signalled` is `fr.job_cancelled(frame.job)`. `now_ms`, `boot_uuid` and
`wait_ms` forward to the parent's platform with the parent's ctx. `snapshot` returns a copy of the frozen source and
ignores the path. `arm`, `disarm`, `before_create`, `barrier` and `write` are nil, and so is `after_create` outside
the driver build. Only the root arms signals.

**Admission of a child.** Both `execute_run` and `execute_reopen` call `admit_bound(source, bindings, a)` when a frame
is present: `ph.open` with `ph.run_caps(true, true, true)`, then `admit_finish`. On reopen the bindings are computed
again from the same stored input. It returns the code
`input_unknown` for `Unknown_Binding`, `input_missing` for `Missing_Binding`, and otherwise `admit_code_text`. Different values would change the plan instance, and `check_admitted_pin` would
refuse the run. The child's definition digest must equal the callee's digest.

**Stop.** A cancel or deadline commits the parent's terminal record first. `fill_calls` then drains the pool, so every
child has committed its own `cancelled` before the report is built. Without this the report would list a child as
unfinished that is ending at that moment.

**Threads.** A worker is created by the pool as for every step. The tree is read only while workers live, except
`runs`, which is atomic. The session allocator is thread safe already (`Data_Slot.a`). The child's `Report` is
allocated on the heap, because it is too large to add to a worker's stack.

## 9. Consent and gates

> **Changed by `noko-step-union.md` section 7.** The callee file holds the need bits of the tree and of every row
> instead of the two flags, a child gets exactly the needs of its row and never more than its parent, the consent
> rule is the one of that section, and a git step reachable below a fan-out is refused with `call_git`.

`tree_need(s) -> (agents, commands: bool)`: for the root of a run with calls, the flags of the callees file. In every
other session, the counts of its own plan. The gates of `execute.odin` use it instead of `plan.agents > 0` and
`plan.commands > 0`. For a run without calls both are equal, so nothing changes (C11).

* The binding's fingerprint field is `tree.digest` for every plan with calls, root or child. The file holds the grant
  fingerprint: `command_fingerprint(dir, has_grant, grant)` when commands are needed, else `grant_fingerprint(…)`.
* On `resume` the root computes that value from argv and compares it with the frozen one. `status` needs no grant,
  because the digest alone proves the file.
* `launches` is also true for a plan with calls. A run whose whole tree needs no grant resumes without one.
* The safety-only rule stays. A stop that has already won is committed without a grant, and no child is opened.
* A child that itself makes calls trusts the tree it was given. It checks `tree.digest` against its own binding.

## 10. Report

The view gets one member after `stepFailures`, only for a run with calls:

```json
"calls":{"total":"3","shown":[{"call":"c-…","parent":null,"step":"review","item":"0","workflow":"review","sessionId":"4214984038338952030","status":"succeeded"}]}
```

* `total` counts try records. `shown` has at most 16 rows, ordered by depth, parent, serial and try. A row has at most
  444 bytes, so the member needs at most 7,155 bytes. Reserve 8,192 in `View`.
* `status` comes from `session_read` on the child store: the cause name if terminal. A nonterminal child is
  `interrupted` when the root is terminal and `unfinished` otherwise. Without a journal it is `not_started`. An
  unreadable child is `unknown`.
* `sessionId` works with `noko session status --store ROOT/h-…/calls/c-…`. A child with bindings or calls cannot be
  resumed by hand: the bindings and the callees file are not in its store. It is refused before any write.
* A failed call also appears in `stepFailures` with its evidence, shown whole.

## 11. Records and compatibility

* No journal version, binding magic or operation tag is added. A dynamic fan-out in the plan still selects header
  version 5 by its own rule.
* The new names are inside the host directory `h-IDHEX`: the file `callees` and the directory `calls/`. Store listings
  read only the store root, and no existing command deletes host directories.
* The base binary reads the binding, then refuses the frozen source: `invalid_plan` for `status` and `resume`.
* `session` maintenance reports the root run as `protected`, as for every version 4 run (`info.header.commands`).
* Every other surface refuses a plan with calls: catalog, launch, instance, review, window, monitored, typed HTTP and
  standalone runs, `call-step`, `node run` and rerun. They pass no workflow capability or fail `versioned_request_ok`.

## 12. Failure paths and ownership

| Failure | Result | Owner and cleanup |
|---|---|---|
| Closure check refuses | Fixed code, store unchanged | `calls_open` releases each admitted callee at once. The tree is freed with the session |
| Crash before `r-NAME` | Resume uses try 0 | Nothing to clean |
| Crash after `r-NAME`, `c-NAME` or the child's host directory | Resume uses the next try. The old one stays as `not_started` | Debris counts against 256 |
| Crash while the child runs | Resume reopens it. An open command that may not repeat makes the child, and then the parent, `ambiguous` | flock dies with the process |
| Crash after the child ended | Resume reads its result. Nothing runs again | |
| Out of memory in `call_prepare` | Step `internal` | Slot stays nil |
| Out of memory in the child before its journal | Step `internal` | The child session frees itself |
| Child commit unknown | Parent `ambiguous` | |
| `callees` missing or changed | `corrupt_validate`, nothing is written | |
| Descriptor limit reached | Before the child's journal `internal`, after it `ambiguous` | C6 makes this unlikely |

Rules for the code, from the safety guide: every pointer field above keeps its `// lifetime:` comment. `calls_release`
closes `calls_fd` once and frees `file`. Zero the source bytes and slots before freeing them, as the neighbours do. No
`defer` changes a named result.

## 13. Files

| File | Change |
|---|---|
| `odin/workflowcall/{graph,name,record,callees,decide}.odin`, `workflowcall_test.odin` | New |
| `odin/workflowcall/proofs/CallGraph.lean`, `calls.qnt`, `replay/main.odin` | New |
| `odin/flowplan/workflow.odin`, `workflow_test.odin` | New |
| `odin/flowplan/graph.odin` | Enum tag, `node_kind` case |
| `odin/flowplan/kinds.odin` | One line in each of the four tables |
| `odin/flowplan/plan.odin` | `workflows: [128]Workflow_Record` in `Backing` |
| `odin/flowplan/dynamic.odin` | `\|\| kind == .Workflow` in `writes` |
| `odin/flowplan/diagnostic.odin` | `"workflow","parameter"` in `safe_field` |
| `odin/flowplan/local/view.odin` | Kind case and `p.calls` count |
| `odin/flowrun/{plan,kinds}.odin` | Enum tag, `calls: int`, traits row |
| `odin/flowrun/call_input.odin`, `call_input_test.odin` | New |
| `odin/planhost/planhost.odin` | `run_caps(agent, command: bool, workflow := false)` and one line |
| `odin/planhost/cli/cli.odin`, `cli/kind_views.odin` | `validate` passes `true`. `stepKinds` row `{"node":…,"kind":"workflow","workflow":ID}` |
| `odin/nodecatalog/catalog.odin`, `odin/noderun/plan.odin`, `odin/cmd/noko/web_console_darwin.odin` | Kind name. `noderun.builtin_of` also excludes `.Workflow` |
| `odin/runhost/{workflow_grant,call_tree_darwin,call_host_darwin,call_view_darwin}.odin`, `workflow_call_test.odin` | New |
| `odin/runhost/{types,parse,admit,binding_plan,execute,coordinator,step_host_darwin,report}.odin` | Single lines, section 14 |
| `odin/runhost/driver_darwin.odin` | `call_cut` names and the child barrier switch |
| `tests/workflow_calls/{check,names,mutations}.py` | New |
| `mise.toml` | Task `verify:workflow-calls`, one name in `[tasks.test]` |

## 14. Implementation instructions

Do the steps in order. After each package run `odin check PACKAGE -vet -no-entry-point`.

1. **`workflowcall`.** Write section 7.1 as stated. No allocation: callers pass buffers. Use `core:crypto/sha2` as
   `flowplan/bindings.odin` does. Write its tests (15.1).
2. **`flowplan`.** Add `Workflow = 10` to `Node_Kind` and `case "workflow"` to `node_kind`. In `kinds.odin`: rules
   `{input = true, join = true, gated = true, bound = 65536}`, name `"workflow"`, `schema_workflow`, `lower_workflow`.
   Do not renumber: 7, 8, 9 and 11 belong to sibling slices.
3. `schema_workflow`: `fields(s, i, {"id","inputAs","parameter"}, 1, &f)`, `id_field` on the id, `choice` on
   `inputAs`, then the `parameter` rule of section 4. Remember that token 0 is the root object: test an optional token
   before use. Store spans of the decoded pool in `Workflow_Record`.
4. `declared_parameters`: allocate a `Preparation`, scan and `schema_check` as `prepare` does, then walk
   `lookup_member(…, "parameters")` of `s.layers[:s.definitions]`. A missing `default` means required. Release it with
   `discard` on every path.
5. **`flowrun`.** Add the tag, `calls` and the traits row `{input = true, recorded = true, evidence = true, versioned = true,
   repeat = .Always, limit = MAX_RESULT_BYTES}`. Write `call_input.odin`. In `local/view.odin` add the kind case, and
   next to the `versioned` count add `if p.nodes[row.node].kind == .Workflow {p.calls += 1}`.
6. **`planhost`, name tables.** As listed in section 13. The compiler reports every exhaustive switch without the kind.
7. **`runhost` request.** `types.odin`: `Request.workflows: bool, workflow_dir: string`; `Report.call: Call_Detail`
   (`set`, `id: [128]u8`, `id_len`); `View.calls: [CALLS_JSON_MAX]u8, calls_n: int`. Do not change `HELP_RUN`:
   `runhost/tests/check.py` pins it, and `--commands` is not in it either.
8. `parse.odin`: directly before `strip_commands`, call `strip_workflows` for `.Run` and `.Resume`. Resume with the
   option is usage. Exclude the same modes with the same test as `--commands`. The option itself needs no
   `--authorize-launch`. `validate_request`: one line, `if !workflows_request_ok(req) {return false}`.
9. `admit.odin`: `admit_source(…, command := false, workflow := false)` calls
   `ph.run_caps(agent, command, command || workflow)`. `admit_or_question` passes `workflow` through. Reopen paths
   already pass `info.header.commands` as `command`, so they need no edit.
10. `execute.odin`, `Session`: add `calls: Call_Session`. `execute_with_host`: the parameter `call`; after
    `s.typed = typed` the line `if call != nil {s.calls = {tree = call.tree, frame = call}}`; before the final
    `return` the line `call_capture(s)`, which does nothing without a frame.
11. `execute_run`, in source order:
    a. Admission: a branch `else if s.calls.frame != nil {ad, acode = admit_bound(…)}`; the ordinary call gets
       `workflow = req.workflows`.
    b. After the `versioned_request_ok` gate: `if !calls_open(s, out) {return}`. It refuses `(plan.calls > 0) !=
       req.workflows` in a root session with `denied` and runs section 5 for a root. A child returns at once. It never
       sets `granted`: the gates that follow can still refuse the run.
    c. `need := tree_need(s)`. Replace the counts in the three gates (agent grant missing, agent grant superfluous,
       `plan.commands > 0 != req.commands`) by `need`.
    d. After the `command_fingerprint` line: `if plan.calls > 0 {fp = s.calls.tree.digest}`.
    e. Before `write_immutable(host_fd, "source", …)`: `calls_stage(s)`. For a root it writes `callees` and makes
       `calls/`. A child does nothing.
    f. After the grant, access and secret gates, directly behind the `command_secrets` block and before `walk_root`:
       `s.calls.granted = plan.calls > 0`. This is the only place that sets it on a create, for a root and for a
       child. Without it `dispatch_one` refuses the first call step and the run ends with `internal`.
12. `execute_reopen`, in source order:
    a. Admission: the same branch for a frame.
    b. After the `header.commands` check: `if !calls_reopen(s, out) {return}`. Root with calls: read `callees` with a
       buffer of `MAX_TREE_BYTES + 1`, compare its SHA-256 with `fp`, decode it, open `calls/`, count its `r-`
       entries into `runs`. Child: compare the callee digest with `s.identity.definition` and, for a plan with calls,
       `tree.digest` with `fp`. Anything else is `structural(s, out, "corrupt_validate")`.
    c. In the grant gate use `need`. Put `if plan.calls > 0 {grant_matches = calls_grant_ok(s)} else` before
       `if plan.commands > 0`. Add `|| plan.calls > 0` to `launches`.
    d. In `if grant_matches && launches`: `s.calls.granted = plan.calls > 0 && !safety`.
13. `coordinator.odin`: beside the command line, `if kind == .Workflow {has_auth = s.calls.granted}`. In `fill_view`
    before `out.view = v`: `fill_calls(s, &v)`, which returns at once in a child or without calls.
14. `step_host_darwin.odin`: `calls: [fr.MAX_CONCURRENCY]^Call_Slot` in `Step_Hosts`; a case in `step_worker`; release
    of the slots and then `calls_release(s)` in `step_hosts_release`; `.Workflow` beside `.Data` in
    `step_failure_text`. The tree must outlive the pool: `cleanup_session` already destroys the pool first.
15. `report.odin`: ` workflow=ID` in `write_error_line`, and the `calls` member after `render_failures`. Add
    `#assert(256*212 + ACCESS_JSON_MAX + CALLS_JSON_MAX < 1 << 17)`; 212 is the longest receipt row.
16. **Driver.** `call_cut(name)` calls `st.probe_cut(name)` under `RUNHOST_DRIVER` and is empty otherwise. Names:
    `call_record` (after `r-`), `call_dir` (after `c-`), `call_host` (the child's `after_create`), `call_child_done`
    (child ended, job not yet completed). With `RH_CALL_BARRIER=1` the child platform takes the parent's barrier.
17. Write the model, the proof, the replay, the Python checks and the mise task (sections 15 and 15.6).
18. Run the whole type check, `safety/check.py --base 5bb4574…` and `git diff --check`. List every test, model and
    proof as NOT RUN in the notes.

Keep `execute.odin` and `coordinator.odin` to these lines. All new logic goes into the new files.

## 15. Acceptance tests

Expected values are written by hand or computed in Python from the plan, never copied from noko's output.

### 15.1 Unit tests

| Package | Test | Expected, and why |
|---|---|---|
| workflowcall | `call_names_match_the_reference` | The four vectors of section 7.1, from Python |
| workflowcall | `graph_limits_are_exact` | Chain of 8 accepted, 9 `Depth`. Four fan-out edges of width 1 accepted, five `Fanout`. Three nested width 2 give 14 and are accepted, four give 30 and `Width`. A width 2 call above a chain of 7 gives 2·8 = 16 and is accepted |
| workflowcall | `every_cycle_is_refused` | Self call, two nodes, and a cycle behind an accepted chain |
| workflowcall | `a_shared_callee_is_no_cycle` | Diamond root→a, root→b, a→c, b→c: height 2 |
| workflowcall | `tries_are_taken_in_order` | All 4⁴ = 256 states against a second, table-driven rule in the test |
| workflowcall | `records_and_callees_refuse_every_changed_byte` | Each byte of a record is flipped once: refused. Each truncation of a callees file is refused |
| workflowcall | `an_uncertain_child_is_never_definite` | All ends × stopped × sizes 0, 1, limit, limit + 1 |
| flowplan | `workflow_nodes_are_closed` | Grammar of section 4, with offsets |
| flowplan | `declared_parameters_cover_every_layer` | Base with one, child with two, one with a default |
| flowplan | `a_called_workflow_counts_as_a_writer` | Concurrency 2 without ownership refused, with `shared-workspace` accepted, `read-only` refused |
| flowplan | `calls_need_the_capability` | `Denial.Kind` without it |
| flowplan/local | `calls_are_counted_and_versioned` | Two steps on one node: `calls == 2` |
| flowrun | `call_objects_bind_by_name` | `{"a":"x\u0041","b":[1, 2],"c":true}` gives `xA`, `[1,2]`, `true` |
| flowrun | `call_object_refusals_name_their_rule` | `[]`, `{`, 65 members, repeated name, `""`, 4097 bytes |
| runhost | `the_workflows_pair_is_removed_once_and_whole` | As for `--commands` |
| runhost | `other_run_modes_refuse_calls` | Every mode of `versioned_request_ok` |
| runhost | `a_child_gets_only_the_grants_it_needs` | Four combinations of agent and command steps |
| runhost | `the_child_deadline_is_not_before_the_parents` | Fixed clock: parent 1000 + 5000, now 1700: at least 4300 |

### 15.2 Process checks (`tests/workflow_calls/check.py process`)

Use `Home`, `grant` and the recorder of `tests/command_steps/check.py`. `starts` is the number of recorder starts.

| Case | Plan | Expected |
|---|---|---|
| values | `s → call(child) → pass`, child returns its parameter | Result bytes and hash of the input text |
| object | Two members, one a default override | Child result `A-B` built by hand |
| wave | `itemsFrom` with 3 items, worker calls a child | Join `["a","b","c"]`. `total` 3 |
| join | A call as the join, `inputAs` text | The child receives the array text |
| nested | Root → a → b | `total` 2. Row of b has a's call as parent. Names from a Python copy of section 7.1 |
| failure | Child has a `fail` step | Root `failed`, exit 1. `stepFailures` equals the hand-written object with the computed call name |
| size | The child ends in a data step with a 4097-byte result (a command is limited to 4096) | As a worker `result_size`. In an ordinary step `succeeded` |
| inputs | One case per `input_*` reason | Reason, `total` 0. For `input_unknown` and `input_missing` `total` 1, `not_started` |
| cancel | Child sleeps, SIGINT to the root | Root and child `cancelled`, exit 130, no process left |
| timeout | `--deadline-ms 1500`, child sleeps 60 s | Root `timeout`, exit 124, child `cancelled` or `timeout` |
| limit | A wave of 200 items with concurrency 1. Its callee makes one call, so 400 runs are asked for | Root `failed` with `child_failed`, the inner evidence is `call_limit`, or `call_limit` directly. `total` 256 |
| refusals | One case per code of section 5 | Code, ` workflow=X`, store unchanged |
| canary | Marker text in inputs, sources and results | Not in stdout, stderr, `r-*` or journals |

### 15.3 Crash checks (driver)

The child has one command. `R` means `"repeatable":true`.

| Cut | `starts` before | After `resume` | `total` |
|---|---|---|---|
| `RH_CRASH_POINT=after_dispatch:2` (the call step, no record yet) | 0 | `succeeded`, 1 | 1 |
| `RH_CUT_EXIT=call_record`, `call_dir`, `call_host` | 0 | `succeeded`, 1 | 2, one `not_started` |
| `RH_CUT_EXIT=call_child_done` | 1 | `succeeded`, 1 | 1 |
| SIGKILL while the command runs | 1 | `ambiguous`, 1 | 1 |
| SIGKILL while the command runs, R | 1 | `succeeded`, 2 | 1 |
| SIGKILL with two live workers, R | 2 | `succeeded`, 4, join in item order | 2 |

For each row also: `resume` without the grant is `denied` and changes no byte. `resume` succeeds after DIR was deleted
and after a callee file was replaced. A changed byte in `callees` gives `corrupt_validate`.

### 15.4 Records and surfaces

* `records`: new stores of plans without calls equal those of the base binary except clock, boot and digests that
  depend on them. The base binary refuses a store with calls with `invalid_plan` and changes nothing. Build the base
  binary as `tests/dynamic_fanout/check.py` does, with this slice's base commit.
* `noko`: `workflow validate` shows the `stepKinds` row. Every surface of section 11 refuses. `session status`, `list`
  and `result` read a root run with calls.

### 15.5 Mutation controls

| # | Edit | Must fail |
|---|---|---|
| M1 | `decide`: `Uncertain` treated as `Debris` | `tries_are_taken_in_order` |
| M2 | `decide`: `Published` continues like `Debris` | Crash case SIGKILL, R: `total` is 2 instead of 1 |
| M3 | `graph_check`: width factor removed | `graph_limits_are_exact` |
| M4 | `settle`: `Uncertain` gives `Failed` | `an_uncertain_child_is_never_definite` |
| M5 | `tree_need` returns the root plan's own counts | Case refusals: a missing grant is not refused |
| M6 | `fill_calls` without the drain | Case cancel: child row is not `cancelled` |
| M7 | `calls_reopen` skips the digest comparison | Case tampered `callees` |
| M8 | Model: `create` allowed after a published try | Named run `reopen_run` |
| M9 | `execute_run`: the consent for calls is not set | Case values: a fresh root run with one call succeeds |
| M12 | `decide_call`: an absent try hides later evidence | Case gap: a lost earlier reservation starts nothing |

### 15.6 Task `verify:workflow-calls`

Insert it after `[tasks."verify:dynamic-fanout"]` in `mise.toml` and append `"verify:workflow-calls"` to the end of
`depends` in `[tasks.test]`.

```toml
[tasks."verify:workflow-calls"]
description = "Workflow call steps: grammar, call graph limits with proof, frozen callees, one child per ticket with Quint and production replay, crash recovery, consent for the tree, refusals on other surfaces and mutation controls"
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
python -B "$deps" odin/workflowcall --forbid vendor --forbid odin/flowplan --forbid odin/flowrun --forbid odin/runstate --forbid odin/runhost --forbid odin/cmd
python -B "$deps" odin/flowplan --require odin/datastep --forbid odin/workflowcall --forbid odin/flowrun --forbid odin/runhost --forbid vendor
python -B "$deps" odin/flowrun --require odin/flowgraph --forbid odin/workflowcall --forbid odin/flowplan --forbid odin/runstate --forbid odin/runhost --forbid odin/cmd
python -B "$deps" odin/runhost --require odin/workflowcall --forbid odin/cmd --forbid vendor/raven
opts="-vet -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"
for mode in $check_modes; do
  mkdir "$work/$mode"
  for suite in workflowcall flowplan flowplan/local runstate noderun; do
    odin test "odin/$suite" $opts -o:"$mode" -out:"$work/$mode/$(echo "$suite" | tr / -)-tests"
  done
  for row in flowrun:2 runhost:4; do
    package="${row%:*}"; count="${row#*:}"
    fixture=$(mktemp -d "$work/$mode/$package.XXXXXXXX")
    mkdir "$fixture/.raven"
    names=$(python -B tests/workflow_calls/names.py "$package" "$count")
    out=$(cd "$fixture" && odin test "$here/odin/$package" $opts -o:"$mode" -define:ODIN_TEST_NAMES="$names" -out:"$work/$mode/$package-tests" 2>&1) || { echo "$out"; exit 1; }
    echo "$out"
    echo "$out" | grep -Eq "Finished $count tests?"
  done
  odin build odin/runhost/tests/driver -vet -vet-packages:main,runhost,workflowcall,flowrun -o:"$mode" -define:RUNHOST_DRIVER=true -out:"$work/$mode/driver"
done
.raven/raven lean prove odin/workflowcall/proofs/CallGraph.lean
model=odin/workflowcall/calls.qnt
.raven/raven quint check "$model"
quint test "$model" --backend rust --match '_run$' --seed=12345
RAVEN_RUNNER=odin/workflowcall/replay .raven/raven quint test "$model" safe 1000 60 12345
python -B tests/workflow_calls/check.py records "$work/none/driver" "$scratch"
python -B tests/workflow_calls/check.py process "$work/none/driver" "$scratch"
if [ -n "$check_release" ]; then
  python -B tests/workflow_calls/check.py process "$work/speed/driver" "$scratch"
fi
python -B tests/workflow_calls/check.py process "$check_noko" "$scratch"
python -B tests/workflow_calls/check.py noko "$check_noko" "$scratch"
python -B tests/workflow_calls/mutations.py "$scratch/mutations"
'''
```

`check.py process` skips the crash cuts when the binary is `noko`, as the fan-out check does.

### 15.7 Lean: the graph limits (`proofs/CallGraph.lean`)

The heights that `graph_check` computes are certificates. The proof shows that they bound every chain and every set of
live runs. It does not model the u8 saturation; the tests cover it.

```lean
namespace CallGraph
variable {V : Type}

/-- A chain of n calls, k of them from a fan-out. -/
inductive Path (E : V → V → Nat → Prop) : V → V → Nat → Nat → Prop
  | here (a : V) : Path E a a 0 0
  | step {a b c : V} {f n k : Nat} : E a b f → Path E b c n k → Path E a c (n + 1) (f + k)

theorem bounded {E : V → V → Nat → Prop} {d g : V → Nat}
    (h : ∀ a b f, E a b f → d b + 1 ≤ d a ∧ g b + f ≤ g a) {a b : V} {n k : Nat}
    (p : Path E a b n k) : n + d b ≤ d a ∧ k + g b ≤ g a := by
  induction p with
  | here a => simp
  | step e _ ih =>
    have s := h _ _ _ e
    omega

theorem acyclic {E : V → V → Nat → Prop} {d g : V → Nat}
    (h : ∀ a b f, E a b f → d b + 1 ≤ d a ∧ g b + f ≤ g a) {a : V} {n k : Nat}
    (p : Path E a a (n + 1) k) : False := by
  have b := bounded h p
  omega

/-- A run of `a` with m live runs below it. C a b w: a calls b with width w. -/
inductive Live (C : V → V → Nat → Prop) : V → Nat → Prop
  | idle (a : V) : Live C a 0
  | one {a b : V} {w m : Nat} : C a b w → w = 1 ∨ w = 2 → Live C b m → Live C a (1 + m)
  | two {a b : V} {m k : Nat} : C a b 2 → Live C b m → Live C b k → Live C a (2 + m + k)

theorem width {C : V → V → Nat → Prop} {W : V → Nat}
    (h : ∀ a b w, C a b w → w * (1 + W b) ≤ W a) {a : V} {m : Nat} (l : Live C a m) : m ≤ W a := by
  induction l with
  | idle a => exact Nat.zero_le _
  | one e hw _ ih =>
    have s := h _ _ _ e
    rcases hw with rfl | rfl <;> omega
  | two e _ _ ih1 ih2 =>
    have s := h _ _ _ e
    omega

end CallGraph
```

### 15.8 Quint: one child per ticket (`calls.qnt`)

State: `tries` (4 cells: 0 absent, 1 debris, 2 published), `up` (the owner lives), `step` (0 dispatched, 1 creating,
2 child open, 3 closed), `at` (the current try), `child` (0 none, 1 running, 2 succeeded, 3 failed, 4 uncertain),
`effect` (0 none, 1 open, 2 done), `starts`, `repeatable`, `stopped`, `outcome` (0 none, 1 success, 2 failed,
3 cancelled, 4 ambiguous).

Actions: `init` (both values of `repeatable`), `look` (applies `decide`), `reserve`, `publish`, `launch`, `effect_end`,
`child_end`, `settle`, `cancel`, `crash` (the owner and all workers die, stored cells stay), `forget` (a bare
reservation is lost while no owner lives) and `recover`. On reopen a
child with an open effect launches it again if it is repeatable and otherwise becomes uncertain.

`safe` is written over the state, not over the actions:

* at most one cell is published
* `starts <= 1` unless `repeatable`
* `outcome == 1` implies `child == 2`
* `child == 4` implies that `outcome` is not 1 or 2
* a closed step has no child running while the owner lives

Named runs: `plain_run`, `debris_run` (three crashes before publishing, then success at try 3), `reopen_run` (crash
after publishing, same try), `uncertain_run`, `cancel_run`, `gap_run` (two crashes, then the first reservation is lost
and nothing is created). `replay/main.odin` maps each state to `Try_State` and
`Child_End`, calls `wc.decide_call` and `wc.settle` and compares action, try and outcome, following `runhost/data_replay`.

## 16. Left open on purpose

| Item | Why |
|---|---|
| Callees from the catalog | Needs a selection held for several definitions |
| `workflow validate --workflows DIR` | `run` makes the same check before it writes anything. `validate` checks the one file |
| Rerun of a calling step, naming the callee's entry step | No versioned run has a rerun. An entry is always the callee's own |
| Questions inside a callee | Needs a pending state through several runs |
| Resuming a child by hand | It lacks bindings and callees. The root resumes it |
| `collect` failure policies | The fan-out slice left them open for every worker |
| Removing old runs with children | No command removes version 4 runs today |
| Live child rows while the root runs | `status` needs the root's owner lock, as for every run |
| Read-only callees in concurrent waves | The compiler cannot see the callee, so it asks for `shared-workspace` |

**Gekko gaps:** none. The slice uses no Metal, window or low-level system code that Gekko should own.

## 17. What was and was not checked

* Read at the base commit: the execution, coordinator, admission, report, parse, session read and maintenance code of
  `runhost`; `flowplan`, `flowrun` and `runstate` kind, projection and recovery code; `runstore` create, acquire and
  inspect; the sibling designs and their checks; the Rust files named in section 3.
* Computed with Python: the name vectors, the evidence, row and receipt sizes and the live-run numbers.
* **Not run:** no build, test, Lean, Quint or mise task. The Lean text above has not been checked by Lean.
* Most likely to need attention in the build phase: the stack use of a nested coordinator with `-o:none`; the order of
  the grant gates in `execute_reopen`; the timing of the cancel case; the run time of the `limit` case, which
  creates 256 stores with full syncs.

## Implementation status (2026-12-26)

**Written and type checked. Nothing has been built, run, tested, model checked or proved.** Every
test, the Lean proof, the Quint model with its replay, the three Python checks, the mutation
controls and `mise run verify:workflow-calls` are NOT RUN. N30 stays open until they pass.

Differences from the design above:

* The callees read buffer is `MAX_FILE_BYTES + 1`, not `MAX_TREE_BYTES + 1`: the header and the ids
  come on top of the 4 MiB of sources.
* A shown call row is at most 452 bytes, not 444 (section 10). `CALLS_JSON_MAX` stays 8,192.
* The digest of the callees file is computed by the closure check, because the run needs it before
  `calls_stage` writes the file.
* A callee that calls the root's own id is refused with `call_cycle`.
* A cycle among callees that the root reaches names the root in ` workflow=`, the lowest node that
  could not be ordered.
* A store path longer than 860 bytes is refused with `call_limit`.
* The object check of section 15.2 uses members that pick a parameter or a default, not `A-B`: a
  literal is one whole operand and cannot join two parameters.
* `child_deadline_ms` and `child_grants` are separate procedures so that unit tests reach them.

Not covered: everything in section 16.

