# Noko command steps: a workflow step that runs a program

Base: `87ed07e355545334e789edacbd412ef755b715f1`. Slice N02. Status: **design only**, nothing
below is implemented. Statements about current code come from reading source. Section 14
lists the few things that were run and everything that stays unverified. Section 16 records the
corrections made after the first design review.

## 1. Decision and scope

A durable workflow run (`noko workflow run --store …`) can contain a node of kind `command`.
It runs one program from a stated argument list, without a shell. Its result is text that
the next step receives, exactly as an agent result is.

| Question | Decision |
|---|---|
| Plan language | New format name `noko-plan-2`: `noko-plan-1` plus the `command` kind. The older two formats keep their exact grammar and meaning |
| Journal | New `NOKORUN1` header version 4, used only by runs whose plan has a command step. Every other run writes the bytes it writes today |
| Binding | The reserved row `NOKOPLN1` + embedded version-two header, which today's binary already answers with `unsupported_validate` (section 7) |
| Launch consent | `--authorize-launch` as for agents, plus the route selector `--commands DIR` |
| Lost command | Frozen as `ambiguous`, never repeated, unless the node says `"repeatable":true` |
| Process ownership | A small guard process (noko itself) leads the group and kills it when noko disappears |
| Other run surfaces | Refuse a plan with a command step before any effect |

Not in scope: N25 to N31 (section 13), the standalone run, larger outputs, a sandbox.

## 2. Verified current gap

| Fact | Where |
|---|---|
| Four node kinds in both compilers | `odin/flowplan/graph.odin:6`, `odin/flowrun/plan.odin:24` |
| Rust has seven: Agent, Command, Container, Plugin, Projection, Sleep, Registry | `3c7ee38:crates/core/noko-workflow/src/model/node.rs:99` |
| The node grammar is closed; `kind:"command"` is refused | `odin/flowplan/schema.odin:137`, `:142` |
| Only `noko-local-v1` and `noko-plan-1` are accepted | `odin/flowplan/schema.odin:365`, `:370` |
| A step may state `input` only on an agent node | `odin/flowplan/graph.odin` `resolve_graph`, `odin/flowplan/execution.odin` `project` |
| Every non-agent kind settles inside the coordinator, with no effect | `odin/runhost/coordinator.odin` `dispatch_one`, `if kind != .Agent` |
| The effect pool runs only `agent_job` | `odin/flowrun/host_darwin.odin:348`, called at `:405` |
| A completion payload is legal only for an agent success | `odin/runstate/transition.odin:177`; five readers in section 6.4 |
| A failed receipt may not hold a result reference | `odin/runstore/image.odin:83`, `odin/sessiondiff/fold.odin:156` |
| Recovery replaces only reserved entries. Any dispatched entry freezes the run | `odin/runstate/admission.odin:98`, `:113` |
| Admission has one authority bit, `agent` | `odin/flowplan/plan.odin:10`, `odin/planhost/planhost.odin:13` |
| `vendor/miko/process` ends a whole group on shutdown, but nothing ends it when noko itself is killed | `vendor/miko/process/child.odin` `shutdown` |

Item N02 of the audit is therefore correct.

### Rust reference (`git show 3c7ee38:…`)

* `noko-adapter/src/command_result.rs`: absolute executable, argument list, listed
  environment with no inheritance, working directory inside allowed roots, timeout default
  120000 ms and maximum 7200000 ms, bounded stdout, whole-group termination. The result is
  JSON with a status; a nonzero exit is a result, a cancel is an error.
* `noko-adapter/src/stdio_framing.rs:115`: for a plain command *node*, a nonzero exit fails
  the step. The two rules differ. This design offers both through `accept`.
* `noko-adapter/src/native.rs:450`: captured stdout is redacted before publication.
* `noko-adapter/src/command_result/admitted.rs`: when shutdown cannot be proven, no further
  work runs.
* `noko-workflow/src/model/execution.rs`: execution locks and failure-diagnostic schemas.
  Left open (section 13).

## 3. User journey

`build.json`:

```json
{"format":"noko-plan-2","id":"build","entryStepId":"start",
 "nodes":[
  {"id":"start","kind":"literal","text":"go"},
  {"id":"make","kind":"command","command":{
    "argv":["/usr/bin/make","test"],"cwd":"app",
    "env":[{"name":"PATH","value":"/usr/bin:/bin"},{"name":"CI_TOKEN","secret":"MY_CI_TOKEN"}],
    "timeoutMs":600000,"output":"report","accept":"any","repeatable":true}},
  {"id":"explain","kind":"agent"}],
 "steps":[{"id":"start","nodeId":"start"},{"id":"make","nodeId":"make"},{"id":"explain","nodeId":"explain"}],
 "transitions":[
  {"fromStepId":"start","target":{"kind":"local","toStepId":"make"}},
  {"fromStepId":"make","target":{"kind":"local","toStepId":"explain"}}]}
```

1. `noko workflow validate --check-agent --file build.json` accepts it and adds
   `"commandSteps":[{"node":"make","output":"report","accept":"any","repeatable":true}]`.
2. `noko workflow run --store S --run-id 7 --authorize-launch --claude /…/claude --workdir W
   --home H --commands W build.json` runs `/usr/bin/make test` in `W/app`. The agent then
   receives, for example,
   `{"status":"exited","code":2,"stdoutBytes":812,"stdoutTruncated":false,"stdoutReplaced":false,"stdout":"…"}`.
3. A plan with only command steps needs `--authorize-launch --commands W` and nothing else.
4. Without `--commands` the run is refused with `denied`. The store stays empty.
5. If noko is killed while `make` runs, the `make` process group is killed. `noko workflow
   resume` with the same grant runs it again, because the plan says `repeatable`. Without
   that flag the run ends `ambiguous` and nothing is started.
6. A failed command step shows its reason in `run`, `status` and `resume` output:
   `"commandFailures":[{"key":["2","1","0","0","2"],"result":{"status":"exited","code":2,"stdoutBytes":812,"stdoutTruncated":false,"stdoutReplaced":false}}]`.

## 4. Plan language `noko-plan-2`

Everything `noko-plan-1` accepts, with the same meaning, plus `kind:"command"`. Under the older
formats the kind and the `command` key stay unknown and refused.

A command node has `id`, `kind`, `command` (all required), and may have `agentSandbox`,
`placement`, `role` (`compute` only) and `requires`. `text` is refused. On any other kind
`command` is refused. Members of `command`:

| Member | Rule |
|---|---|
| `argv` | Required, 1 to 64 entries. Entry 0 is literal text: an absolute path, at most 1023 bytes, no empty, `.` or `..` component. Other entries are text of 0 to 4096 bytes, UTF-8, no NUL, or `{"param":"id"}` |
| `cwd` | Optional, relative path of 1 to 1023 bytes, same component rule, no leading `/`. Joined to `DIR`. Absent means `DIR` |
| `env` | Optional, at most 32 entries, unique names. Exactly `{"name","value"}` or `{"name","secret"}`. `value` is literal text of 0 to 4096 bytes without NUL. `secret` names a variable of noko's own environment |
| `timeoutMs` | Optional, 1 to 7200000, default 120000 |
| `output` | Required: `"stdout"`, `"status"` or `"report"` |
| `accept` | Optional: `"success"` (default) or `"any"`. `"any"` with `"stdout"` is refused |
| `repeatable` | Optional boolean, default false |

Both environment names match `[A-Za-z_][A-Za-z0-9_]{0,127}`. The child-side `name` may not be
`IFS` or start with `NOKO_`, `RIELA_`, `LD_` or `DYLD_`. **`PATH` is allowed**, unlike in Rust:
argv[0] is absolute, so noko never uses it, and tools such as `make` need it. The environment
has exactly the stated entries. `HOME`, `PATH` and the rest are absent unless stated.

`agentSandbox` keeps its values and its inheritance rule (`node_access`, `odin/flowplan/plan.odin:130`):
the nearest layer that states a level for the same command node wins; silence never widens it;
the default is `danger-full-access`.

**Input.** The step's existing `input` projection (`incoming`, `constant`, `prefix`) becomes legal
for a command step. The projected bytes are the child's stdin, then end of file. Earlier results
reach a command only through stdin, never through argv or the environment. A program that does not
read stdin is not an error.

**Graph.** A command may be an ordinary step, a fan-out worker or a fan-out join. The entry must
still be `literal` or `fail`. Its output bound is 4096, as for an agent. `failurePolicy: advisory`
and the boolean question stay agent-only.

### Result text

| End of the command | `stdout` | `status` | `report` |
|---|---|---|---|
| Exit 0 | stdout minus one final LF | `exited:0` | report |
| Exit N | step fails | `exited:N` * | report * |
| Signal N | step fails | `signalled:N` * | report * |
| Could not start | step fails | `spawn_failed:STAGE:ERRNO` * | report * |
| `timeoutMs` reached | step fails | `timed_out` * | report * |

`*` only with `accept:"any"`. With `accept:"success"` the step fails. `stdout` also fails when the
text is blank, longer than 4096 bytes or not valid text. A silent command such as `mkdir` should
therefore use `status`.

A failing step always stores the report as evidence. The report is one line of JSON, members in
this order, at most 4096 bytes:

```
{"status":"exited","code":2,"stdoutBytes":812,"stdoutTruncated":false,"stdoutReplaced":false,"stdout":"…"}
{"status":"signalled","signal":9,"stdoutBytes":…
{"status":"spawn_failed","stage":"exec","errno":2,"stdoutBytes":0,…
{"status":"timed_out","timeoutMs":300,"stdoutBytes":…
```

* `stage` is `pipe`, `fork`, `chdir` or `exec`.
* `stdoutBytes` counts all bytes the command wrote, saturating at 2^64-1.
* `stdout` is the start of the output. `stdoutTruncated` is true when any byte is missing.
* Each byte that is not part of valid UTF-8 becomes U+FFFD and sets `stdoutReplaced`. An
  incomplete character at a cut is dropped and counts as truncation, not replacement.
* Escapes: `\"`, `\\`, `\n`, `\r`, `\t`, and lowercase `\u00xx` for other bytes below 0x20.
* The escaped `stdout` value may use 3936 bytes. The metadata needs at most 155. A character
  that does not fit whole is dropped with everything after it.

stderr goes to `/dev/null`, as in Rust `command_result.rs`. See section 13.

## 5. Invariants

1. **No start without a commit.** A guard is launched only after an acknowledged Dispatch
   consumed its one-use `Right`. The guard starts the program only after a complete, valid request.
2. **At most one start per attempt**, and at most one per ticket unless the node is `repeatable`.
3. **No automatic repeat.** Taking over a dispatched, non-repeatable command freezes the run as
   `ambiguous` with that key uncertain. Repeating a repeatable one is a launch: it needs the matching
   `--commands` grant before the first journal write.
4. **Stops win.** Cancel, deadline and clock loss are decided before a repeat is considered.
5. **The group ends** on normal end, cancel, step timeout, run deadline, and the death of noko by
   any signal. The guard never signals a group it does not lead.
6. **No unproven result.** A result is delivered only after a complete end frame, or a stop that
   noko itself decided, *and* a confirmed reap. Otherwise the attempt is lost.
7. **Levels never widen.** A command whose effective level is not `danger-full-access` is refused
   before any directory, store entry or process exists, because nothing can enforce less.
8. **Truncation is stated**, and a truncated output is never a successful `stdout` result.
9. **Secrets stay out.** A `secret` value is in no plan, binding, journal, result blob, argument
   list, log line or error. Its occurrences in stdout are masked before anything is stored.
10. **Old bytes keep old meaning.** A plan without a command step produces the same plan digests,
    binding, journal and view as the base commit.

## 6. Packages and public API

### 6.1 New package `odin/commandrun`

Imports `core:*` and `vendor/miko/process` only. The split keeps the guard and the text rules
free of the scheduler, the journal and the plan compiler. `flowplan` does not import it.

`command.odin` (pure):

```odin
KEEP_BYTES    :: 4097            // 4096 text bytes and one final LF
MAX_SECRET    :: 4096
CAPTURE_BYTES :: KEEP_BYTES + MAX_SECRET
RESULT_BYTES  :: 4096
ESCAPED_ROOM  :: 3936

Env_Entry :: struct {name, value: string}
Request   :: struct {argv: []string, cwd: string, env: []Env_Entry, stdin: []u8} // cwd absolute
End_Kind    :: enum u8 {Exited, Signalled, Spawn_Failed, Timed_Out}
Spawn_Stage :: enum u8 {None, Pipe, Fork, Chdir, Exec}
End  :: struct {kind: End_Kind, stage: Spawn_Stage, code: i32, timeout_ms: u64} // code: exit, signal or errno
Form :: enum u8 {Stdout, Status, Report}
Capture :: struct {data: [CAPTURE_BYTES]u8, n: int, total: u64}

capture_add     :: proc(c: ^Capture, data: []u8)                 // keeps the head, counts everything
mask_secrets    :: proc(c: ^Capture, secrets: []string)          // every match, found on the original bytes, becomes '*'
render_report   :: proc(dst: []u8, end: End, c: ^Capture) -> (n: int, ok: bool)
render_result   :: proc(dst: []u8, form: Form, accept_any: bool, end: End, c: ^Capture) -> (n: int, failed: bool, ok: bool)
report_metadata :: proc(report: []u8) -> (prefix: string, ok: bool) // the bytes before `,"stdout":`
```

`failed` means the step fails and `dst` holds the report. `mask_secrets` first marks all matches of
all secrets, then overwrites, so overlapping secrets are both covered. It keeps lengths. Because a
secret has at most `MAX_SECRET` bytes, one that starts inside `KEEP_BYTES` ends inside
`CAPTURE_BYTES`; no usable byte can belong to a match that was cut by the capture limit.
`render_*` read at most `KEEP_BYTES` bytes.

`wire.odin` (pure): the guard protocol. Every frame is a tag byte, a u32 little-endian length and
a payload.

| Direction | Frame |
|---|---|
| guard to noko | `H` + `NOKOGRD1`, once, first. `O` + 1 to 4096 stdout bytes. `X` + kind u8, stage u8, code i32, once, last |
| noko to guard | `R` + request, once, or `P` + probe request, once: a nonzero deadline (u64 little-endian, guard monotonic ms) and then the request. `T` with length 0: stop the command politely |

A probe guard that reads a whole `P` but will not start the program (its deadline passed, or its
clock was lost or went back) sends `X` with exactly `03 00 00 00 00 00`: `Timed_Out`, stage `None`,
code 0. `run` admits that payload only after it wrote the complete `P`, and ends as `Timed_Out` once
the guard is reaped. Anywhere else, and with any other stage or code, it is a bad frame.

`run` holds the guard to this order. Any byte after `H` that is read before the last write of the
request succeeded breaks the link: a failed write is no such success. A byte after `X` in the same
read, a whole frame or a part of one, breaks it too; `run` does not wait for the end of the stream.
A broken link gives no natural result. Immediately before each write of `R` or `P`, `run` looks again
for a cancellation, the command timeout and the budget; a stop seen there writes nothing more and no
`T`. A launched guard that is not reaped ends the attempt as `Lost`, also when no request byte was
sent.

```odin
MAX_REQUEST :: 1 << 20
request_size   :: proc(r: Request) -> (int, bool)
encode_request :: proc(dst: []u8, r: Request) -> (int, bool)
decode_request :: proc(src: []u8, a: mem.Allocator) -> (Request, bool)   // exact length, all limits, no trailing byte
Frame_Reader   :: struct {/* fixed 4101-byte buffer */}
frame_push     :: proc(r: ^Frame_Reader, data: []u8) -> (used: int, frame: Frame, status: Frame_Status) // Need_More, Ready, Bad

Guard_Phase  :: enum u8 {Reading, Running, Stopping, Done}
Guard_Event  :: enum u8 {Request_Ok, Request_Bad, Owner_Gone, Stop, Spawn_Failed, Grace_Over, Child_Ended}
Guard_Action :: enum u8 {None, Spawn, Term_Group, Kill_Group, Report, Exit}
guard_step   :: proc "contextless" (p: Guard_Phase, e: Guard_Event) -> (Guard_Phase, Guard_Action)
```

`guard_step`, complete table. Every other pair is `(Done, Kill_Group)`:

| Phase | Event | Next, action |
|---|---|---|
| Reading | Request_Ok | Running, Spawn |
| Reading | Request_Bad, Owner_Gone, Stop | Done, Exit |
| Running | Spawn_Failed, Child_Ended | Done, Report |
| Running | Stop | Stopping, Term_Group |
| Stopping | Child_Ended | Done, Report |
| Stopping | Stop | Stopping, None |
| Running, Stopping | Owner_Gone | Done, Kill_Group |
| Stopping | Grace_Over | Done, Kill_Group |

`guard_darwin.odin`: `GUARD_VERB :: "__command-guard"`, `guard_main :: proc() -> int`,
`self_path :: proc(buf: ^[1100]u8) -> string` (`_NSGetExecutablePath` and `realpath`, as in
`odin/cmd/noko/records_owner_darwin.odin:830`).

`run_darwin.odin`:

```odin
Run_Status :: enum u8 {Not_Launched, Ended, Cancelled, Lost}
// budget.left answers the milliseconds left, at least one, or false for good.
Budget     :: struct {left: proc(ctx: rawptr) -> (ms: u64, ok: bool), ctx: rawptr}
Limits     :: struct {timeout_ms, grace_ms, hello_ms: u64, budget: Budget}
DEFAULT_GRACE_MS :: 2000
DEFAULT_HELLO_MS :: 10000
Cancel_Check :: #type proc(ctx: rawptr) -> bool
run :: proc(guard: string, r: Request, l: Limits, cancelled: Cancel_Check, ctx: rawptr,
            out: ^Capture, a: mem.Allocator) -> (end: End, status: Run_Status)
```

### 6.2 `odin/flowplan`

`graph.odin`: append `Command` to `Node_Kind`. `schema.odin`: `Schema.commands: bool`, true only for
`noko-plan-2`, which also sets `extended`. `diagnostic.odin`: append `Command` to `Denial`, use it as
the new upper bound at `:178`, and add the nine new member names to `safe_field`. `plan.odin`:
`Capabilities.command: bool`, default false. `admit` denies a used command node with
`{code=.Denied, denial=.Command}` after the agent check. New file `command.odin`:

```odin
MAX_COMMAND_ARGS :: 64;  MAX_COMMAND_ENV :: 32
Command_Output :: enum u8 {Stdout, Status, Report}
Command_View :: struct {cwd: string, args, env: u32, timeout_ms: u32, output: Command_Output,
                        accept_any, repeatable: bool}
Command_Env  :: struct {name, value, secret: string, is_secret: bool}
command     :: proc(p: ^Plan, i: Node_Index) -> (Command_View, bool)
command_arg :: proc(p: ^Plan, i: Node_Index, k: u32) -> (string, bool)
command_env :: proc(p: ^Plan, i: Node_Index, k: u32) -> (Command_Env, bool)
```

`Summary` gains `commands: u32`. The sum over the plan is limited to 1024 arguments and 512
environment entries (`Count_Limit`). They live in flat span arrays in `Backing`, not in `Graph`,
whose size is asserted. A command's `Node_View.access` is filled like an agent's.

### 6.3 `odin/flowrun`, `odin/flowplan/local`, `odin/planhost`

* `flowrun/plan.odin`: append `Command` to `Node_Kind`; `Node.repeatable: bool`;
  `Plan.commands: int`; `plan_repeatable(p, step) -> bool`, true only for a repeatable command node.
  flowrun's own `noko-local-v1` compiler does not learn the kind.
* `flowrun/command.odin`:

  ```odin
  Command_Worker :: struct {ctx: rawptr, run: proc(ctx: rawptr, job: ^Job)}
  effect_pool_begin_command :: proc(pool: ^Effect_Pool, eff: Effect, w: Command_Worker) -> (^Job, bool)
  job_cancelled             :: proc(ctx: rawptr) -> bool   // ctx is a ^Job
  job_command_done          :: proc(job: ^Job, text: []u8, failed: bool)
  job_command_lost          :: proc(job: ^Job, nonlaunch: bool)
  ```

  The pool calls the injected worker, so flowrun does not import `commandrun`. `Job` gains
  `command: Command_Worker` and `command_failed: bool`. **Both existing begin procedures must clear
  them**, because slots are reused. The standalone scheduler settles a command ticket as `Internal`;
  admission already refuses such a plan.
* `flowplan/local/view.odin`: lower the kind, `repeatable`, access and the count.
* `planhost`: `run_caps :: proc(agent, command: bool) -> fp.Capabilities`. `local_caps`,
  `runtime_caps`, `definition_caps` and `review_caps` keep `command = false`. Only two callers pass
  true: runhost's ordinary durable path, and `validate --check-agent`, which launches nothing.

### 6.4 `odin/runstate`, `odin/runstore`, `odin/sessiondiff`

`Header` gains `commands: bool`. `header_valid` refuses it together with `monitored`,
`prompt_retry` or a nonzero `stall_ms`. `create` requires `header.commands == (plan.commands > 0)`.
`create_v2`, `create_derived` and the window path refuse `commands`.

```odin
// Whether replay must read a result blob for this record, and which reference.
record_payload :: proc(plan: ^fr.Plan, h: Header, r: Record) -> (ref: Ref, needed, ok: bool)
```

* agent `Complete/Success`: the existing single-closure rule.
* command `Complete/Success`: the same rule.
* command `Complete/Failed` whose single matching `Failure` receipt has a reference: that one.
* anything else: not needed.

Use it in `runstore/{replay,replay_stream_darwin,validate_append,candidate}.odin`. Keep the window
overflow branch in the stream reader ahead of it. `prompt_store_darwin.odin:89` stays agent-only.

`transition.odin`: `settle` treats a command success like an agent success. `check_command` also
accepts a nonempty valid text with `Failed` for a command step. The failure branch then stores its
reference in the receipt. The text does not become an input and is not a sink.

**Recover.** One exported, pure predicate in `runstate/command_step.odin` holds the repeat rule. The
transition and the grant gate (section 8) both call it, so they cannot disagree:

```odin
// True when a Recover that no stop wins would start a dispatched command again.
can_repeat :: proc(s: ^Workspace, plan: ^fr.Plan) -> bool
```

```
can_repeat := s != nil && header.commands && plan != nil     // tested in this order
              && at least one entry is Dispatched
              && every Dispatched entry is a repeatable command step (plan_repeatable)
              && highest_attempt + active_n <= limit + MAX_REPLACEMENTS
```

`header.commands` is tested before the plan is read: window sessions and an existing `safety_only`
test call the gate without a plan. In `propose`, before `decide_priority`:
`repeat := op == .Recover && can_repeat(current, plan)`.

When `repeat` holds, `decide_priority` gets `recovering = false`, so cancel and timeout still win but
the entry is not ambiguous. `replacement_wave` then receives a copy of the entries in which each
Dispatched one is `Reserved` with zero dispatch revision and progress time. `decide_priority` and
`replacement_wave` themselves do not change, so their proofs keep applying. One dispatched agent
beside a repeatable command freezes the whole run. The cap reuses `MAX_REPLACEMENTS` (32).

`runstore/codec.odin`: `HEADER_VERSION_COMMAND :: 4`, legal only with `NOKORUN1` and normal frames.
`format_valid` gains `commands := false` and every caller passes the header's value.
`encode_header_version` refuses `h.commands` for a window image, next to its `h.monitored` test, because
that branch does not call `format_valid` and would drop the flag. `decode_header_row` and
`decode_header_any` report the flag. **`decode_header` refuses it**: it stays the strict decoder for
versions 1 and 2, as `runstore/contract_matrix_test.odin` ("The strict decoders never widen") requires.
`image.odin`: a `Failure` receipt may hold a valid reference only when `header.commands`, the event is
`Complete/Failed` for that key, and it is the only closure of that key.
`sessiondiff/fold.odin`: the same exception in `close_row`, counted per key: the record of a failed
fan-out worker also closes its sibling, so a limit of one closure per record is wrong. `reissue` accepts a Dispatched row when
`header.commands` and resets it to Reserved.

### 6.5 `odin/runhost`

* `command_grant.odin` (pure): `strip_commands` removes the pair `--commands DIR`. If no `--claude`
  remains, exactly one `--authorize-launch` must remain and is removed too. `Request` gains
  `commands: bool, command_dir: string`. Legal for `run` and `resume` only. Together with
  `--pause-uncertain`, progress, prompt, profile, catalog, durable-window or `--allow-model` options
  it is `usage`. `DIR` follows `root_spelling_ok`.
  `command_fingerprint(dir, has_grant, grant)` is SHA-256 of `noko-command-grant-1`, the u32
  little-endian length of `DIR`, `DIR`, and the 32 bytes of `grant_fingerprint(has_grant, grant)`.
* `command_host_darwin.odin`: secrets, per-slot request storage, the worker, failure views.
* `binding_plan.odin`, `pure.odin`: section 7.
* `execute.odin`: the grant gate of section 8.
* `session_maintenance_darwin.odin`: `maint_load` returns `.Unsupported` when `info.header.commands`,
  in the test that already covers `monitored` and version two. Otherwise admission without the command
  right would return `.Failed`, and one command run would stop the maintenance of all later runs.
* `HELP_RUN` and `HELP_RESUME` **do not change**. `[GRANT]` already stands for every launch option
  (`--claude`, `--workdir`, `--home`, `--model`, `--profile`, `--allow-model`), and now also for
  `--commands DIR`. `runhost/tests/check.py:258` pins the exact `run` line.
* `Report` gains `command: Command_Detail` (node and variable *name*). `View` gains the
  failure metadata.

## 7. Versioned records

An older binary cannot be changed, so the new bytes are chosen to hit its clearest refusal. Each row
was tried against a driver built from the base commit:

| Binding bytes | Base binary, `status`, `resume` and `cancel` |
|---|---|
| New magic `NOKOCMD1` | `corrupt_validate`: reads as damage |
| `NOKOPLN1` with header version 4 | `corrupt_validate` |
| **`NOKOPLN1` with an embedded `NOKORUN2` version 2 header** | **`unsupported_validate`**, exit 1 |

The base reader checks the policy and then refuses the third row by rule
(`odin/runhost/execute.odin`, "Only the plain legacy binding may carry version two"), before it opens
the journal. No binary ever wrote that row. It now means *command run*:

* **Write**: `build_binding_command` clears `header.commands`, encodes the header with contract `V2`,
  and uses magic `NOKOPLN1`. The policy is the unchanged `plan_policy_digest(.Ordinary, …)`, with
  `command_fingerprint` as the fingerprint.
* **Read**: `decode_binding_contract` turns exactly `(NOKOPLN1, V2)` into `header.commands = true`,
  contract `V1`. Callers then see a normal version-one run with a flag. This rewrite is the only source
  of the flag in a binding; no embedded header may carry it:

  | Decoder | Rule for an embedded version-4 header |
  |---|---|
  | `decode_binding_envelope` | Refuses `h.commands` right after `st.decode_header_any`, so before the rewrite. Covers legacy, monitored, plan, derived and, through `decode_binding_body`, catalog magics |
  | `decode_window_binding`, `decode_binding_review` | Refused inside `st.decode_header`, their only header decoder (section 6.4) |
  | `encode_receipt`, `decode_receipt` | Refused, because they accept only what these decoders accept |

  `NOKOPLN2`, `NOKOPLN3` and the HTTP plan magic with `V2` are refused too, and `build_binding_magic`
  refuses a `commands` header. The `NOKOHST` magics with `V2` decode as today: `NOKOHST1` is the
  `--pause-uncertain` row, and an existing test reads `NOKOHST4` with `V2`.
* **Journal**: `NOKORUN1`, header version 4. Frames, record body, tags and seal are unchanged. The
  first frame chains from the header digest, so versions cannot be mixed.
* **Plan**: the base compiler answers `Schema Unsupported None $.format@11`; the durable command
  prints `invalid_plan` and creates nothing.

If the live run is still owned, the base binary's `cancel` may place the ordinary cancel marker
before it refuses. The marker has the same meaning in both, so this stops the run and nothing else.
An older binary that lists sessions reports such a run as unreadable.

## 8. Ownership and failure paths

```
noko (journal owner) ── stdin/stdout pipes ──> guard (group leader, = noko __command-guard)
                                                 └── program and its descendants (same group)
```

noko starts the guard with `process.launch`: private group, no inherited descriptors, empty
environment, `/` as directory. The request travels through the pipe, so a secret never appears in a
guard argument. noko holds the only write end of the guard's stdin. When noko dies for any reason,
the guard reads end of file and sends SIGKILL to its own group. The kernel closes the pipe, so this
also covers SIGKILL. A prototype confirmed it (section 14).

**Guard.** It first checks `getpgrp() == getpid()` and exits otherwise. It ignores TERM, INT, HUP,
QUIT and PIPE, writes `H`, reads one request, and forks. It is single threaded. The child restores
default signal handling and an empty mask, sets stdin and stdout pipes and `/dev/null` as stderr,
changes directory, closes other descriptors and calls `execve`. A close-on-exec status pipe returns
stage and errno, so "could not start" differs from "exit 127". The guard then polls its stdin, the
status pipe, the program's stdin and stdout, and checks the program with `waitpid(WNOHANG)` at most
every 20 ms. After the program ended it reads what is already in the pipe, at most 1 MiB, and does
not wait for descendants that still hold it. Then it writes `X` and exits.

**noko side (`run`).**

| Event | Result |
|---|---|
| The guard cannot be spawned, or sends no valid `H` within `hello_ms` | `Not_Launched`. The request was never sent, so the program certainly did not run |
| Cancel before `R` is sent | `Cancelled`, nothing ran |
| `X` received | Natural end. It wins over a timeout or cancel noticed later |
| Timeout or cancel first | Send `T`, keep reading for `grace_ms` + 1 s, then `shutdown`. End is `Timed_Out` or `Cancelled` |
| End of stream or a bad frame without `X`, not stopping | `Lost` |
| `shutdown` reports `lost` or `reap_failed`, or did not reap | `Lost`, whatever came before |

`shutdown` always runs. It kills what is left of the group, so background children of a command do
not survive it. Output is always read, also beyond the kept part, so a chatty program cannot block.

`process.shutdown` closes stdin first, and the guard answers that with SIGKILL. The polite `T` must
therefore come before `shutdown`.

**Coordinator mapping.**

| `run` | Journal |
|---|---|
| `Ended`, step text produced | `Complete/Success` with the text |
| `Ended`, step fails | `Complete/Failed` with the report; the run ends `failed` |
| `Not_Launched` | `Complete/Internal`, as a proven nonlaunch today |
| `Cancelled` | The coordinator's cancel sample decides; the run ends `cancelled` or `timeout` |
| `Lost` | `Complete/Lost`; the run ends `ambiguous` |

**Crash points.**

| noko dies | State | Resume, not repeatable | Resume, repeatable |
|---|---|---|---|
| Before the Dispatch commit | Reserved | New attempt | New attempt |
| After it, before the start | Dispatched | `ambiguous` | New attempt |
| While the program runs | Dispatched, group killed | `ambiguous` | New attempt |
| After the blob, before the Complete commit | Dispatched, unused blob | `ambiguous` | New attempt |
| After the Complete commit | Closed | Continues with the stored text | Same |

`repeatable` means "may run again, even while an earlier attempt is still being killed". The two can
overlap for the short time the guard needs to notice. The documentation must say so.

**Grant gate on resume.** `execute_reopen` calls `safety_only` before the gate. A true answer means:
recovery ends the run and starts nothing, so no grant is needed. Today it passes `recovering = true`,
which reports a dispatched repeatable command as `Ambiguous` although `propose` would reserve a new
attempt. The last argument must follow the same rule as `propose`:

```odin
g := rs.decide_priority(s.head.header, s.head.last_ms, rs.active_view(s.head), sample, false, !rs.can_repeat(s.head, s.plan))
```

| Head at `resume`, no `--commands` | Answer |
|---|---|
| Dispatched, repeatable, no stop | `denied`, exit 1; no journal write, no secret read, no start |
| Dispatched, repeatable, deadline passed, cancel marker or clock lost | The stop is committed without a grant |
| Dispatched, not repeatable, or over the repeat cap | `ambiguous` is committed without a grant |
| Reserved only | `denied`, as for an agent |

A supplied but different `--commands` or agent grant is `denied` in every row, also when recovery would
be safety-only. So is `--commands` on a run without the command flag. The sample that answered the gate
is the one `st.recover` uses, as today. `cancel` never repeats: `propose` lets the cancel win.
For a run without commands `can_repeat` is false, so its gate is unchanged, also in `window_session.odin`.

**Secrets.** Read from noko's environment after all plan and grant checks and before the first
directory (`run`) or journal write (`resume` that may launch). A missing variable is
`noko: workflow run: secret_missing node=ID name=VARIABLE`. A value outside 8 to 4096 bytes, or with
NUL, is `secret_invalid` with the same fields: a shorter one would mask ordinary text. Session copies
are zeroed on cleanup. The value is not in the grant fingerprint, so it may be rotated before a resume.
A literal `value` is part of the plan and is stored with it; it is not secret. Masking finds exact
bytes only, not an encoded or split form.

**Access.** `refuse_access` also checks command nodes: any level but `danger-full-access` gives
`access_unsupported node=ID route=command agentSandbox=LEVEL`.

**Other surfaces.** Standalone run, call-step, direct run, catalog, events, review, derived rerun,
family, HTTP turns, monitored, prompt, window and `--pause-uncertain` runs all refuse, because they
admit with `command = false` or because `--commands` is a usage error there.

## 9. Lean and Quint

**Lean: no new proof.** Recovery reuses `replacement_wave` and `decide_priority` unchanged, so the
existing `Runstate.lean` results cover attempt order and stop priority. The remaining arithmetic is
the secret window inequality (section 6.1), the repeat cap (section 6.4) and the report size bound. T3 checks the first and last at every boundary, and the runstate tests check the cap.
The existing proof checks must still pass.

**Quint: `odin/runhost/command_step.qnt`**, one literal step followed by one command step.

* State: `repeatable`, `rev`, `phase` (None, Reserved, Dispatched, Closed), `attempt`, `high`,
  `cause`, `owner` (up, down), `right` (attempt or 0), `guard` (a `Guard_Phase`, or Absent), `alive`
  (attempt whose program lives, or 0), `starts` (attempt to count), `reply`, `evidence`, `status`,
  `inp`.
* Actions: `init`, `reserve`, `dispatch`, `start`, `child_end(ok|fail)`, `complete`, `guard_lost`,
  `cancel`, `deadline`, `crash`, `owner_gone` (the guard sees end of file), `recover`, `late_reply`.
  `crash` and `cancel` are enabled in every phase.
* Invariants, written over the state and not copied from the actions:
  1. `starts(a) <= 1` for every attempt; the sum is at most 1 when not repeatable;
  2. `starts(a) > 0` implies that attempt `a` had a committed Dispatch;
  3. `alive != 0` implies the owner is up, or the guard has not yet seen end of file;
  4. a terminal cause other than `ambiguous` implies `alive == 0` once the slot is joined;
  5. a recovery from Dispatched without `repeatable` gives `ambiguous`;
  6. cancel and deadline are never followed by a new attempt;
  7. attempts strictly grow, and `succeeded` implies the accepted reply came from the last one.
* Witness runs: `success`, `failed_evidence`, `cancel_running`, `deadline_running`,
  `crash_reserved`, `crash_dispatched`, `crash_running`, `crash_running_repeat`,
  `cancel_beats_repeat`, `late_reply`, `guard_lost`.

**Replay: `odin/runhost/command_replay/main.odin`** compiles a real `noko-plan-2` source through
`flowplan` and `flowplan/local`, and drives the production `rs.create`, `rs.prepare`,
`rs.apply_record`, `runhost.consume_start`, `runhost.matches_reply` and `commandrun.guard_step`.
It owns no transition rule. It compares every state field after every step. `starts` grows only when
`consume_start` returns true and `guard_step` returns `Spawn`. Real processes are covered by T7 to T9.

## 10. Acceptance tests

Expected values are typed from this document or from POSIX, never read from the code under test. New
tests are in `tests/command_steps/` and in `*_test.odin` files with `#+test`.

| ID | Test | Independent expectation |
|---|---|---|
| T1 | Plan grammar: each rule of section 4 with an accepted neighbour; `command` under both older formats; parameter in `argv`; inheritance of a stated level | Table in the test, typed from section 4 |
| T2 | Old plans: `noko-local-v1` and `noko-plan-1` sources from the fixture | Revision is `hashlib.sha256` of the source; status output equals the stored base output byte for byte |
| T3 | Result text: all ends in all forms; escapes; output of 4095, 4096, 4097 and 4098 bytes; a split character; invalid bytes; the longest metadata; a secret at every offset from 4090 to 4100; overlapping secrets | Python `json.loads` of the report gives the values; expected truncation and masks are computed by a separate reference in `check.py` |
| T4 | Protocol: every prefix of a request, a trailing byte, each length one over its limit, split frames; all 28 `guard_step` pairs | Typed table |
| T5 | Records: header version 4 round trip; one flipped byte; versions mixed; a `Failure` reference without the flag; the `(NOKOPLN1,V2)` row and its forbidden neighbours; a rehashed version-4 header under every other binding magic (window, review, legacy, monitored, plan, derived, catalog) is refused by its decoder and by `encode_receipt`, with the version-1 header as passing control (version 2 for monitored); a window image with the flag is refused | Digests recomputed with `hashlib` |
| T6 | Stored fixtures (below) | Stored literals |
| T7 | Run through `.raven/bin/noko`: argv with spaces, `$HOME`, `;` and an empty argument; the environment is exactly the stated list; `cwd`; stdin from a previous step; a program that never reads 190 KB of stdin; branch on `exited:3`; two parallel workers and a join; exit 7, SIGKILL, ENOENT, EACCES and missing `cwd` | A recorder script writes argv, environment, directory and stdin digest. ENOENT is 2, EACCES is 13 |
| T8 | Stopping: step timeout, run deadline, `noko workflow cancel`, SIGINT, and SIGKILL of noko, each with a program that ignores TERM and has a grandchild holding stdout | No live process in the recorded group within 5 s |
| T9 | Crash and resume for each row of the crash table, both `repeatable` values, through `RH_CRASH_POINT` and real SIGKILL; 33rd attempt over the cap | The recorder counts starts: 1 or 2 as in the table |
| T10 | Refusals: no `--commands`; no `--authorize-launch`; changed `DIR` on resume; `--commands` without a command step; `read-only` stated by the node and by a base layer; missing and short secret; every surface in "Other surfaces" that has a CLI; every row of the grant-gate table, with a changed `DIR` as well; session maintenance over a store with a command run and a later plain run | For `denied` on resume: digest of every store file unchanged and no new start, then the same resume with the grant runs. Maintenance still reports the later run. Otherwise exact stderr from section 8, empty store, zero starts |
| T11 | Secret canary: the program prints it, gets it on failure, and noko is killed while it runs | The canary is in no file below the store, no output and no `ps` argument list |
| T12 | Quint model, witnesses, 1000 random traces, replay | Section 9 |

**Fixtures (T6).** `tests/command_steps/fixtures/legacy-stores.json` is a copy of
`legacy-stores.json` in the slice notes. It was written by the base driver and holds three complete
stores with their modes and the base `status` and `resume` output: a finished `noko-plan-1` run, an
agent run cut after Dispatch, and a version-two run cut after Dispatch. The new binary must give the
same bytes for `status`, and the same disposition, cause and exit code for `resume`.
`command-stores.json` holds three stores written by the new driver: finished, failed with evidence,
and dispatched. Later builds must open them with the stored output.

**Time in tests.** A deadline counts from admission, so a short one can end the run before the state a
test needs exists. A test that needs an expired or lost clock at `resume` creates the state with the
default deadline and uses the scripted clock of the driver (`RH_FAKE_NOW`, `RH_FAKE_STRICT=immediate`)
with its evidence file. Where the real binary must read the real clock, the limit is long enough for a
loaded machine (15 s or more) and the test waits for it. No test retries or accepts a second result.

**The older binary.** The test unpacks `git archive 87ed07e odin` into the work directory, links
`vendor`, builds `odin/runhost/tests/driver` there and runs it on the new plan and on each new store.
It must print `invalid_plan` and `unsupported_validate`, exit 1 and leave every file unchanged. This
build takes seconds. If the commit is not available the check fails; it never skips.

**Mutation controls.** `tests/command_steps/mutations.py` applies one edit to a staged copy, requires
the unmodified copy to pass, and requires the named test to fail for the stated reason. Unit controls
go through `scripts/mutation_unit.py`: one test binary per package, source state and mode, tests chosen
with `-tests:`, fatal memory diagnostics, and only the exact green run or the one named failing test
counts. `tests/command_steps/controls_check.py` checks the adapter and the stage without a compiler:

| Mutant | Must be caught by |
|---|---|
| M1 `plan_repeatable` always true | T9, two starts instead of one; Quint `crash_running` replay |
| M2 The guard kills its child instead of the group | T8, grandchild alive |
| M3 `Owner_Gone` in Running gives `None` | T4, and T8 with SIGKILL |
| M4 `stdoutTruncated` always false | T3 |
| M5 `CAPTURE_BYTES` equal to `KEEP_BYTES` | T3, secret at offset 4090 |
| M6 The command check removed from `refuse_access` | T10 `read-only` |
| M7 `decide_priority` skipped when `repeat` holds | T12 `cancel_beats_repeat` |
| M8 The binding written with the plain version-one header | T5, and the older-binary check |
| M9 `safety_only` passes `true` again | T10, a grant-free resume of a repeatable command writes the journal |
| M10 `decode_header` accepts the command flag | T5, window and review bindings |
| M11 `close_row` asks for a single closure again | `sessiondiff`, a failed command closes its sibling |

## 11. Mise task

Add to `mise.toml` after `verify:custom-models`, and add `"verify:command-steps"` to the `depends` of
`[tasks.test]` directly before `"verify:packages"`:

```toml
[tasks."verify:command-steps"]
description = "Command steps: plan grammar, result text, guard protocol, versioned records with stored fixtures and the base binary, Quint life cycle with production replay, real process groups, crash recovery, refusals, secrets and mutation controls"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:noko"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
root=$(python3 -B scripts/odin_paths.py)
scratch=$(mktemp -d "$root/run.XXXXXXXX")
trap 'chmod -R u+rwx "$scratch"; rm -rf "$scratch"' EXIT
# HOME stays for the pinned tool caches. Every product child gets its own HOME.
export TMPDIR="$scratch" TMP="$scratch" TEMP="$scratch"
here="$(pwd -P)"
work="$RAVEN_RUN_DIR"
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/commandrun --require vendor/miko/process --forbid vendor/miko/agent --forbid odin/flowrun --forbid odin/flowplan --forbid odin/runstate --forbid odin/runhost --forbid odin/cmd --forbid vendor/raven
python -B "$deps" odin/flowplan --require odin/agentaccess --forbid odin/commandrun --forbid odin/flowrun --forbid odin/runhost --forbid vendor
python -B "$deps" odin/flowrun --require odin/adapter --forbid odin/commandrun --forbid odin/runhost --forbid odin/cmd
python -B "$deps" odin/runhost --require odin/commandrun --require odin/runstate --forbid odin/cmd --forbid vendor/raven
opts="-vet -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"
for mode in none speed; do
  mkdir "$work/$mode"
  for suite in commandrun flowplan flowplan/local runstate sessiondiff; do
    odin test "odin/$suite" $opts -o:"$mode" -out:"$work/$mode/$(echo "$suite" | tr / -)-tests"
  done
  for row in flowrun:3 runstore:4 runhost:7; do
    package="${row%:*}"; count="${row#*:}"
    fixture=$(mktemp -d "$work/$mode/$package.XXXXXXXX")
    mkdir "$fixture/.raven"
    names=$(python -B tests/command_steps/names.py "$package" "$count")
    out=$(cd "$fixture" && odin test "$here/odin/$package" $opts -o:"$mode" -define:ODIN_TEST_NAMES="$names" -out:"$work/$mode/$package-tests" 2>&1) || { echo "$out"; exit 1; }
    echo "$out"
    echo "$out" | grep -Eq "Finished $count tests"
  done
  odin build tests/command_steps/consumer -vet -vet-packages:main,commandrun -o:"$mode" -out:"$work/$mode/consumer"
  odin build odin/runhost/tests/driver -vet -vet-packages:main,runhost,commandrun -o:"$mode" -define:RUNHOST_DRIVER=true -out:"$work/$mode/driver"
done
model=odin/runhost/command_step.qnt
.raven/raven quint check "$model"
quint test "$model" --backend rust --match '_run$' --seed=12345
RAVEN_RUNNER=odin/runhost/command_replay .raven/raven quint test "$model" safe 1000 60 12345
python -B tests/command_steps/check.py pure "$work/none/consumer" "$scratch"
python -B tests/command_steps/check.py records "$work/none/driver" "$scratch"
python -B tests/command_steps/check.py process "$work/none/driver" "$scratch"
python -B tests/command_steps/check.py pure "$work/speed/consumer" "$scratch"
python -B tests/command_steps/check.py process .raven/bin/noko "$scratch"
python -B tests/command_steps/mutations.py "$work/mutations"
'''
```

`names.py PACKAGE COUNT` prints the comma-separated `package.test` names from a literal table and
fails unless the table has `COUNT` rows. `check.py` prints `command_steps MODE: N checks, 0 failures`
and exits 1 on any failure. The counted test runs of this task and of the single-node,
container, state, workflow-call and step-combination tasks pass their whole log to
`names.py finished COUNT`, which accepts exactly one completion record of `COUNT` successful
tests; this replaces the `grep` shown above. In `process` mode it accepts both command shapes: the driver takes the
verb first, noko takes `workflow` first; the cut cases run only with the driver.

## 12. Files

New: `odin/commandrun/{command,wire,guard_darwin,run_darwin}.odin` and tests;
`odin/flowplan/{command,command_test}.odin`; `odin/flowrun/{command,command_test}.odin`;
`odin/runstate/{command_step,command_step_test}.odin` (`record_payload`, `repeat` rule);
`odin/runstore/command_test.odin`; `odin/runhost/{command_grant,command_host_darwin,command_test}.odin`;
`odin/runhost/command_step.qnt`; `odin/runhost/command_replay/main.odin`;
`tests/command_steps/{check,names,mutations}.py`, `consumer/main.odin`, `recorder.py`, `fixtures/`.

Changed for behaviour: `flowplan/{graph,schema,diagnostic,plan,inspect,execution}.odin`,
`flowplan/local/view.odin`, `flowrun/{plan,run,pool_darwin,turns_darwin,host_darwin}.odin`,
`planhost/planhost.odin`, `planhost/cli/cli.odin`, `runstate/{admission,journal,transition,derived}.odin`,
`runstore/{codec,image,replay,replay_stream_darwin,validate_append,candidate,create_darwin,append_darwin,rebuild_darwin,stage_initial_darwin,window_image}.odin`,
`sessiondiff/fold.odin`, `runhost/{types,parse,execute,coordinator,pure,binding_plan,admit,access_rule,report,session_maintenance_darwin}.odin`,
`runhost/tests/driver/main.odin`, `cmd/noko/main.odin` (three lines), `mise.toml`.

Changed only because a switch over the kind is exhaustive. Each new arm refuses, except the names:

| File | Arm |
|---|---|
| `flowrun/run.odin` `dispatch` | settle as `Internal` |
| `runstate/window_bridge.odin` `window_complete` | `return false` |
| `runhost/rerun_selection.odin:431` | `Unsupported_Carry` |
| `noderun/plan.odin` | name `"command"`; the plan builder returns `.Unsupported` |
| `nodecatalog/catalog.odin:86`, `cmd/noko/web_console_darwin.odin:32` | `"command"` |
| `cmd/noko/console_inventory_darwin.odin:302` | `return`, as for an agent |
| `cmd/noko/{direct_run,call_step}_darwin.odin` | `return fail_…(1, …, "command steps need a durable run")` |

`direct_run_darwin.odin` is near the parallel slice noko-run-defaults: change that one arm only.
`runhost/window_admit.odin` and `runhost/window_session.odin` need no edit: the first is closed by
`st.decode_header`, the second by `can_repeat`. T5 and the existing window tests check both.

The compiler finds any arm missing from this table. Give it a refusal and record it in the summary.

Do not edit the pinned `design.md`, `design-review.md` or `proofs/*.lean` of any package, `vendor/`,
`odin/approot`, `odin/directrun`, `odin/workcli`, `odin/sendcli` or `odin/connectors`.

## 13. Extension points and what stays open

N25 to N31 can build on these, and none is started here:

* **A kind is one enum value and one node member** holding its fields, as `command` does.
* **Payload kinds are listed once**, in `record_payload`.
* **`Command_Worker` is a general effect seam**: a sleep (N25), plugin action (N27) or container (N28)
  supplies another worker and keeps journal, recovery and stop handling.
* **`plan_repeatable` is the only repeat rule**; a sleep can simply answer true.
* **Capabilities take one bit per authority**, default false.
* A later kind that changes record meaning needs `noko-plan-3` or header version 5. Do not widen
  an existing version.

Open on purpose:

1. Output above 4096 bytes. The engine's text limit is unchanged; larger output needs an artifact store.
2. stderr. `process.launch` gives the guard no stderr. A plan can state `/bin/sh -c '… 2>&1'` itself.
3. Enforcing `read-only` or `workspace-write` for a command (a sandbox). Until then it is refused.
4. Command steps in the standalone run, catalog, HTTP, review, monitored, window, profile and
   `--pause-uncertain` runs, and in a rerun from a step.
5. Rust execution locks, stdout schemas, failure-diagnostic schemas and `{{…}}` argument templates.
6. A process that leaves the group with `setsid` or `setpgid` is not found.
7. A command as the entry step.
8. Linux. The guard is Darwin code, like the other hosts here.

## Gekko gaps

None. This slice has no GPU, window, text or input code, and no duplicate between Emaki and Bukko was
looked for or seen.

## 14. Evidence and unverified items

Run for this design, on this machine, with scratch files only:

* `odin build odin/runhost/tests/driver -o:none` from the checkout and from `git archive 87ed07e odin`
  with a linked `vendor`. Both succeeded.
* The older-binary table of section 7 (`old-binary-probe.py` in the notes) and the plan diagnostic.
* The three legacy stores (`legacy-stores.json` in the notes).
* A 40-line Odin prototype: an owner was killed with SIGKILL; the four processes of the guarded group,
  one ignoring TERM, were gone in 162 ms.

Not verified:

* Nothing of this design is implemented. No Quint model, mise task or package test was run.
  `mise run build:noko` was started and stopped before it finished, because the machine was loaded.
* Older binaries other than `87ed07e`.
* The session listing of the older binary on a new store. The text in section 7 follows from reading.
* Behaviour under sleep, low memory and full process tables.
* The bounds 20 ms, 2 s, 10 s and 1 MiB are choices, not measurements.

## 15. Implementation instructions

Follow the order. After each step run `odin check` or the package's tests with `-o:none`. Use at most
two parallel jobs, only foreground commands, private directories and fixture programs.

1. **Copy the fixture.** Copy `legacy-stores.json` from the notes directory to
   `tests/command_steps/fixtures/`. Do this first: it cannot be rebuilt from changed code.
2. **`odin/commandrun`, pure part.** Write `command.odin` and `wire.odin` exactly as in 6.1, then T3
   and T4 as package tests. `decode_request` allocates only after the declared counts and lengths
   passed their limits.
3. **Guard and runner.** Write `guard_darwin.odin` and `run_darwin.odin` from section 8. Take every
   decision from `guard_step`. Between `fork` and `execve` call only async-signal-safe functions and
   allocate nothing: build argv, environment and paths first. Prefix every guard signal with the
   `getpgrp() == getpid()` check. In `run`, use `process.launch`, `read_some`, `write_some`,
   `wait_ready` and `shutdown`; do not call `fork` in noko.
4. **Consumer.** `tests/command_steps/consumer/main.odin` calls `guard_main` for the guard verb and
   otherwise exposes `render_result`, `mask_secrets` and `run` to `check.py`. Prove T8 for the bare
   runner before touching the engine.
5. **`flowplan`.** Add the format, kind, `command.odin`, capability and denial. `Schema.commands` alone
   enables the kind and the key. `node_access` must compare the kind of the final record, so a base
   layer's level counts only when that node is also a command. Allow `input` in `resolve_graph` and
   `project`, allow a command join, and set the output bound to 4096. Write T1.
6. **`flowrun`, `flowplan/local`, `planhost`.** Section 6.3. Add the refusing arms of section 12 and
   make the whole tree compile: `odin check odin/cmd/noko`. Run the existing flowplan, flowrun and
   planhost tests; none may change.
7. **`runstate`.** Add the header flag, `record_payload`, the evidence branch, `can_repeat` and its use in
   `propose`.
   Do not edit `decide_priority` or `replacement_wave`. Tests: each row of the crash table at record
   level, cancel before repeat, a mixed wave, the cap, and `can_repeat` with a nil plan and no flag.
8. **`runstore`, `sessiondiff`.** Section 6.4, including the refusal in `decode_header`. Write the
   journal part of T5. Existing images must stay byte-identical.
9. **`runhost` grant and binding.** Write `command_grant.odin`. Hook `strip_commands` in
   `parse_request` before `contains_profile_flag`, and refuse the listed combinations there and in
   `validate_request`. Add `build_binding_command` and the reader rules of section 7, with
   the envelope refusal before the rewrite, and the binding part of T5. Leave every help text as it is.
   The existing version-4 case in `window_admit_test.odin` must pass unchanged.
10. **`execute_run`.** Order: snapshot; admission with `run_caps(req.has_grant, req.commands)`;
    `denied` when `plan.commands > 0` differs from `req.commands`; existing grant checks;
    `refuse_access`; secrets; then the root walk. A command run that is not an ordinary plan run is
    `usage`. Set `header.commands`, the command fingerprint and the command binding.
11. **`execute_reopen`.** Admit with `command = info.header.commands`, and answer `corrupt_validate`
    when the flag and the plan disagree. `grant_matches` for a command run compares
    `command_fingerprint` and is false without `--commands`. The existing "agents need a grant" tests
    become "agents or commands need a grant", and `supplied` includes `--commands`. Change `safety_only`
    as in section 8 in the same step, never later: without it the gate can be bypassed. Load secrets
    after the gate, before `st.recover`, and only when the grant matched and `safety` is false. `status` and `cancel`
    need neither grant nor secrets.
12. **Coordinator.** In `dispatch_one` project the input for a command as for an agent. `has_auth` for
    a command is the matched command grant. After `consume_start`, fill the slot's request and call
    `effect_pool_begin_command`. In `drive`, map a joined command job by the table in section 8;
    `verified` alone must not mean success. In `advance`, stage the blob for every record for which
    `record_payload` says one is needed. `deliver` passes a payload with `Failed` for a command.
13. **Views.** Fill `commandFailures` from the stored report with `report_metadata`, closing the
    object with `}`. Omit the member when the list is empty, so old views keep their bytes. Print
    `secret_missing` and `secret_invalid` with node and name only.
14. **Entry points.** In `cmd/noko/main.odin`, as the first test in `main`:
    `if len(args) == 2 && args[1] == commandrun.GUARD_VERB {os.exit(commandrun.guard_main())}`, plus
    the import. The same in `odin/runhost/tests/driver/main.odin`. The verb is internal: do not add it
    to the operator registry or to help.
15. **Validate.** `validate_body` uses `run_caps(check_agent, check_agent)` and prints `commandSteps`
    after `agentAccess`, only when the plan has a command.
16. **Quint and replay.** Section 9, following `odin/runstate/reconcile.qnt` and
    `odin/runstate/reconcile_replay`. Shrink any failing trace and store it under
    `tests/command_steps/regression/`.
17. **`check.py`.** T2, T6 to T11 and the older-binary check. Each case has its own private HOME and
    store. Record every process group a case creates and kill it in a `finally` block. Write
    `command-stores.json` once with the new driver, inspect it, and commit it as a literal.
18. **`mutations.py`**, M1 to M10, on staged copies. An edit whose old text is not found exactly once
    is an error.
19. **Mise task** from section 11. Adjust the counts in `names.py` and the task together if the final
    number of named tests differs.
20. **Run and report**: `build:noko`, `verify:packages`, `test:flowrun`, `test:planhost`,
    `verify:command-steps`. Then `test:flowplan`, `test:runstate`, `test:runstore` and `test:runhost`
    one at a time, because their packages changed. Report each exit code. Report what was not run.

## 16. Corrections after the first design review

Each finding was checked in the code. All three were correct.

| Finding | Evidence | Correction |
|---|---|---|
| P1-1: a grant-free resume could repeat a command | `runhost/execute.odin:1360` asks `safety_only` (`:1541`) before the gate, and that passes `recovering = true` | Shared `rs.can_repeat` (6.4), gate table (8), T10, M9, step 11 |
| P1-2: a changed help line breaks `test:runhost` | `runhost/tests/check.py:258` compares the whole line | Help texts stay as they are (6.5, step 9) |
| P1-3: window and review bindings would accept header version 4 | `runhost/window_admit.odin:120` and `runhost/pure.odin:271` call `st.decode_header`; the envelope calls `st.decode_header_any` | `decode_header` and the envelope refuse the flag (6.4, 7), T5, M10 |

For P1-3 the review asked for a check in each of the two decoders. The refusal is in `st.decode_header`
instead. Those two are its only production callers, so one rule closes both, and existing tests
already demand it: `runstore/contract_matrix_test.odin` allows the strict decoder versions 1 and 2 only,
and `runhost/window_admit_test.odin` lists version 4 as refused.

Found during the same check and also corrected: `encode_header_version` would have dropped the flag for a
window image (6.4), and one command run would have stopped session maintenance for later runs (6.5).
These corrections come from reading the code. No test was run for them.

## Implementation status (2026-12-25)

Implemented: the `noko-plan-2` format and `command` node, the guard and result text in
`odin/commandrun`, the durable run and resume with `--commands DIR`, header version 4 and the
command binding, recovery and repeat, the refusals, `validate` output, the Quint model with its
production replay, stored fixtures, the base-binary check, mutation controls and the mise task
`verify:command-steps`.

Audit row N02 (a workflow step can run a command) is **met for the durable run only**. The
`noko-workflow`, `noko-runner` row stays PARTIAL: projection and external fan-out are not built.
The durable run now has these step kinds: agent, command, sleep, data, records (key-value, page state,
cache, memory and routines), plugin, container, git and workflow call, plus fan-out over the items of a
step result. All but agent and command are written and not yet built or tested as one set, see
[the combined slice](noko-step-union.md), [N25](noko-data-steps.md#implementation-status-2026-12-26),
[N26](noko-state-steps.md#implementation-status-2026-12-26) and
[N30](noko-workflow-calls.md#implementation-status-2026-12-26).

Differences from the design above:

* After it reports an end, the guard kills its own group before it exits.
* `node list` does not list `command` as a built-in node, and `node run` refuses it: a command runs
  only inside a durable run.
* The image header reader of window journals refuses a command header, as the strict reader does.
* The focused test counts of the gate are flowrun 1, runstore 4 and runhost 5.
* `workflow rerun` from a command run refuses with `bad_result_validate`: rerun admits its source
  without the command capability. Nothing is created or started, but the message does not say why.
* The catalog takes no command plan, so catalog start, call-step and event start cannot reach one.
* The stored legacy stores have passed their deadlines, so an unfinished one is compared with the
  base binary on the same store instead of with the stored resume output.

Corrected after the first gate run:

* `close_row` accepts the report when the record closes more than one key, so `session diff` and
  `session events` read a failed worker with a live sibling.
* The typed HTTP entry refuses `commands`. Without this the mixed plan reached the run and ended
  `internal`.
* The optimized CLI build of `test:planhost` has 3000 s instead of 900 s.

Corrected after the second gate run (tests and one time limit only, no production change):

* The failures of `verify:command-steps` were races in the tests: a short deadline ended a run before
  the state under test existed. The expired deadline at `resume` now comes from the driver's scripted
  clock, and the limits that a started program must reach first are longer.
* The lost clock row of the grant gate is now tested.
* The limit of the planhost `stage_cli` stage is 4800 s. An earlier edit had raised another stage.

Not verified:

* HTTP turns have no CLI; their refusal is tested in the package only.
* A refusal of `resume` or `cancel` by a surface other than the durable run prefix.
* A SIGKILL of the guard itself, a child that leaves the process group with `setsid`, and Linux.
