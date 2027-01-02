# Events that start agent workflows

Slice `noko-events-agents`, base `a7b0d28`. Status: implemented. The type check passes with the generated TLS sources of the task `build:http-tls`, which a new checkout needs first. Nothing has been built, run, tested, model checked or proved yet, so N03 stays open. Statements in section 2 describe the code before this slice. Section 13 lists where the code differs from this design.

## 1. Decision and scope

An event may start a workflow that contains agents, but only when the operator gave a launch grant on the command line of `noko events serve` (or `noko events emit`). Agents keep their workflow level, which is full access when the workflow states none. The grant can carry a lower ceiling. Every new receipt records the level.

Rust reference: `git show 3c7ee38:src/composition/events_dispatch.rs`, `.../src/commands/services/events/operations.rs`.

In scope: the grant, agent admission, launch as a durable run, event values reaching the workflow, the receipt field, stop and limits.
Out of scope: see section 11.

## 2. Verified gap

| Fact | Where |
|---|---|
| Agent steps are never admitted: the runtime profile is `ph.runtime_caps(false, inputs)` | `odin/cmd/noko/events_emit_serve_darwin.odin:532` |
| The driver has no `start` or `join` callback | same file, `:540-541` |
| The option table has no grant | `odin/eventsserve/args.odin:52-75` |
| The receipt has no level | `odin/eventsserve/event.odin:263` |
| A dispatched receipt names `local-<hash>`, which no command can look up | `events_emit_serve_darwin.odin:553` |
| The receipt is written after the run. A crash during the run leaves no receipt, so a redelivered event runs again. For an agent with full access that is a repeated side effect | `:711-716` |
| The listener and the log lock are held for the whole run | `ees_process`, `ees_loop` |
| Only the four catalog variables select a catalog. With only `HOME` set, no event can dispatch | `:480` calls `catalog_read_root`; `catalog_cli_root` is in `default_catalog_darwin.odin` |
| **Event values cannot reach a workflow.** The catalog refuses a plan whose bound values differ from those stored at import | `odin/catalog/snapshot_darwin.odin:109`; same observation in `noko-run-defaults.md`, section 6.1 step 5 |

The last row corrects the audit: enabling agents alone would start them without the event's text. `tests/events_emit_serve/check.py` (`binding_fixtures`, case `bound`) already expects `p=hello` to dispatch against a stored `p=seed`. By reading, that case fails today with `workflow admission failed`. This slice repairs it.

What already exists and is reused:

* `catalog.registry_detail(with_source = true)` returns the live, hash-checked source without binding values (`odin/catalog/registry_darwin.odin`).
* `planhost.open_inputs` compiles bytes with values.
* `runhost.catalog_main` runs a catalog start through three caller-supplied callbacks (`odin/runhost/catalog_host.odin`). It checks the compiled digests against the pair that the callback returns, so the callback decides which values are bound.
* `runhome.reserve`, `root` and `inspect` own the default run folders.
* `flowplan/local.access_refusal` checks a level against the granted route.

`runhost.execute_catalog` and `native_platform` are private, and `catalog_main` writes the run view to stdout. The run therefore happens in a child process, not in a thread of the listener.

## 3. User journey

```
noko workflow register triage.json
noko events serve --authorize-launch --claude /abs/claude --workdir /abs/work --home /abs/agent-home
```

1. The server checks the grant before it binds. A missing model, executable or directory ends the command with exit 1 or 2 and no listener.
2. An event arrives at `POST /events/emit`. The rule's `input_template` binds `{{ event.payload.text }}` to the workflow parameter `text`.
3. The reply comes once the run is recorded, not when the agent has finished:

```json
{"receipts":[{"agent_access":"danger-full-access","duplicate":false,"envelope":{},"event_id":"e1",
  "outcome":{"kind":"dispatched","session_id":"12"},"receipt_id":"evt-…","rule_id":"r1"}],
 "remaining":null,"suppressed":false}
```

4. `noko session show 12` shows the run while it works and afterwards.
5. The same event again returns the stored receipt with `"duplicate":true`. No agent starts.
6. Without a grant the receipt is `failed` with reason `agent launch not granted`, and `agent_access` is `none`.
7. Ctrl-C or SIGTERM cancels the active runs, waits for them and prints `{"stopped":true}`.

`noko events emit` takes the same options. It prints the receipts and then waits for the runs it started, so no agent outlives a manual command. Ctrl-C or SIGTERM cancels those runs and the command exits 130.

## 4. Command line

New options for both verbs:

| Option | Rule |
|---|---|
| `--authorize-launch` | flag; required by all others below |
| `--claude PATH`, `--workdir DIR`, `--home DIR` | all three required with the flag; same rules as `noko run` |
| `--model NAME` | optional; otherwise the configured `claude-code` model. No name in code |
| `--max-agent-sandbox LEVEL` | `read-only`, `workspace-write` or `danger-full-access`; default `danger-full-access` |
| `--max-steps N` | 1 to 256, per run; default 256 |
| `--deadline-ms N` | 1 to 86399000, per run; default 300000 |

Usage errors (exit 2, before any storage or socket): a partial grant gives `incomplete launch grant`. A grant option without the flag gives the same. A bad level gives `invalid agent sandbox level`. A bad number gives `--max-steps must be between 1 and 256` or `--deadline-ms must be between 1 and 86399000`. A repeated flag `--authorize-launch` is `duplicate option`.

Only the Claude grant is accepted, exactly as for `noko run <workflow-id>`.

Help for both verbs gains the options and this text: `Event text reaches the agent. With danger-full-access, anyone who can post an event can direct an agent that runs commands as you.`

## 5. Differences from Rust

| Rust | Here | Reason |
|---|---|---|
| Any configured agent runs without a launch grant | Grant required at start | Owner decision |
| No level in the receipt | `agent_access` | Owner decision |
| `dispatched` means launched; session failures live in the session | Same for agent workflows. Workflows without agents keep the present in-process run and its `local-` identifier | Parity where a durable session exists |
| Receipt appended after the launch | Appended and synced before the launch, corrected if no run was recorded | At most one launch per event and rule across a crash |
| `{{a.b}}` alone keeps the JSON type; nested templates | Unchanged from today: flat text values | Workflow parameters are text |
| Unlimited concurrent runs | At most 4 active; then HTTP 503 `busy` | Bounded unattended work |
| Reaching `--limit` cancels the server | The listener closes, active runs finish | Cancelling the run that the last event started would be wrong |

Rust's persona router and chat reply grants belong to the chat slices (N47, N48).

## 6. Invariants

* **E1 grant.** No agent process starts unless this process parsed a complete grant from its own argv. Events, `events.json`, workflow files, HTTP requests and stdin frames cannot supply or widen it.
* **E2 ceiling.** The highest level of any agent node in the plan, taken branches or not, is at most the ceiling.
* **E3 recorded first.** A receipt naming the run is appended and synced before the child is spawned.
* **E4 once.** For one `(source, event, rule)` at most one child is spawned over all processes and crashes. The exclusive log lock is held from the duplicate check until the receipt is settled.
* **E5 truthful correction.** A `failed` correction is appended only if the child was reaped, or never spawned, and the run folder is confirmed private without a journal. The journal precedes every agent start, so no agent ran. Any doubt keeps `dispatched`.
* **E6 last receipt wins.** The state of a key is its last line in the log.
* **E7 same inputs.** Parent and child compile the same source sequence with the same values. The child refuses a changed head.
* **E8 no leftovers.** Every spawned child is reaped before the command returns.
* **E9 no secrets in argv.** Event values reach the child through an unlinked private file on stdin.
* **E10 quiet modes.** `--read-only`, `--dry-run` and `--mock-scenario` never start an agent, grant or not.
* **E11 a stop loses no event.** A stop request that arrives before a rule ran or was recorded leaves no receipt, so a redelivery runs the rule. A `failed` receipt would suppress it for ever.

## 7. Packages and public API

### 7.1 `odin/eventsserve` (pure; imports `core:` and `base:` only)

`args.odin`: `Value_Option` gains `Claude`, `Workdir`, `Home`, `Model`, `Max_Agent_Sandbox`, `Max_Steps`, `Deadline_Ms`. `is_flag` also accepts `--authorize-launch`, so `claims` stays correct. `Options` gains:

```odin
Grant_Options :: struct {
	authorized:                   bool,
	claude, workdir, home, model: string, // borrowed from argv
	limit:                        Agent_Access, // Danger_Full_Access when absent
	max_steps:                    u32, // 256 when absent
	deadline_ms:                  u64, // 300000 when absent
}
grant: Grant_Options, // new last field of Options
```

`claims` also returns true for a tail that is exactly `{CHILD_VERB}`.

New `agents.odin`:

```odin
CHILD_VERB :: "__agent-run"
MAX_AGENT_RUNS :: 4

// Unstated: a receipt written before this field existed. The zero value never permits.
Agent_Access :: enum u8 {Unstated, None, Read_Only, Workspace_Write, Danger_Full_Access}

agent_access_name  :: proc "contextless" (a: Agent_Access) -> string // "", "none", "read-only", …
agent_access_parse :: proc "contextless" (text: string) -> (Agent_Access, bool) // "none" and the three levels
agent_level_parse  :: proc "contextless" (text: string) -> (Agent_Access, bool) // the three levels only

Agent_Facts :: struct {
	agents, mock, granted, route_ok: bool,
	level, limit:                    Agent_Access,
}
Agent_Verdict :: enum u8 {Refused, In_Process, Launch, Mock, Not_Granted, Above_Limit, Route}
agent_verdict :: proc "contextless" (f: Agent_Facts) -> Agent_Verdict
agent_verdict_reason :: proc "contextless" (v: Agent_Verdict) -> string

Launch_Phase :: enum u8 {Idle, Recorded, Started, Kept, Corrected}
Launch_Event :: enum u8 {Recorded, Spawned, Spawn_Failed, Confirmed, Absent, Uncertain}
// False leaves the phase unchanged and forbids the effect.
launch_step :: proc "contextless" (phase: ^Launch_Phase, event: Launch_Event) -> bool
```

`agent_verdict`, first match wins:

1. `!agents` → `In_Process`
2. `mock` → `Mock`
3. `!granted` → `Not_Granted`
4. `level` or `limit` below `Read_Only`, or out of range → `Refused`
5. `level > limit` → `Above_Limit`
6. `!route_ok` → `Route`
7. `Launch`

Reasons: `Refused` "workflow admission failed"; `Mock` "mock agent execution unavailable" (unchanged text); `Not_Granted` "agent launch not granted"; `Above_Limit` "agentSandbox exceeds the launch grant"; `Route` "agentSandbox not supported by the granted agent"; the other two are empty.

`launch_step`: `Idle` + `Recorded` → `Recorded`. `Recorded` + `Spawned` → `Started`. `Recorded` + `Spawn_Failed` → `Corrected`. `Started` + `Confirmed` or `Uncertain` → `Kept`. `Started` + `Absent` → `Corrected`. All else is refused.

New `agent_request.odin`, the frame between parent and child:

```odin
MAX_AGENT_REQUEST_BYTES :: 2 << 20 // 270336 value bytes, six bytes each when escaped, plus paths

Agent_Request :: struct {
	store, snapshot, claude, workdir, home, model: string,
	run_id, deadline_ms:                           u64,
	max_steps:                                     u32,
	inputs:                                        []Pair,
}
render_agent_request :: proc(out: ^[dynamic]u8, r: Agent_Request)
// Strings and the slice belong to allocator, an arena.
parse_agent_request :: proc(data: []u8, allocator: runtime.Allocator) -> (Agent_Request, bool)
```

Members are written in sorted order. `run_id` is a decimal string because it is a full `u64`; `deadline_ms` and `max_steps` are numbers. Parsing requires exactly the ten members, only text values in `inputs`, nonempty paths, and the ranges of section 4.

`event.odin`:

* `Receipt` gains a last field `agent_access: Agent_Access`.
* `render_receipt` writes `"agent_access":"…",` first, before `duplicate`, and only when it is not `Unstated`. Keys stay sorted.
* `parse_receipt` reads the member if present. A non-string or unknown value rejects the line. An absent member gives `Unstated`, so old logs still load.
* `match_and_deduplicate` returns the **last** matching index (E6).

### 7.2 `odin/cmd/noko`

`events_emit_serve_darwin.odin` has 1351 lines, over the project limit. Move the section "Local dispatch" to the new `events_dispatch_darwin.odin`, and put new code in new files. Helpers used across the files lose `@(private = "file")` and keep the `ees_` prefix: `Ees_Config`, `Ees_Rule`, `Ees_Run`, `ees_join`, `ees_env`, `ees_absolute`, `ees_open_directory`, `ees_read_fd`, `ees_write`. Nothing else changes visibility.

**`events_dispatch_darwin.odin`**

```odin
Ees_Dispatch :: struct {
	launch:  bool, // an agent run is prepared; nothing has started
	stopped: bool, // a stop arrived before anything ran: no receipt
	outcome: evs.Outcome, // when launch is false
	detail:  string,
	access:  evs.Agent_Access, // the requested level when launch is true, else None
	request: evs.Agent_Request, // store and run_id are still empty
}
ees_dispatch :: proc(run: ^Ees_Run, rule: Ees_Rule, events: ^evs.Doc, envelope: evs.Envelope,
                     receipt_id: string, allocator: mem.Allocator) -> Ees_Dispatch

// The live source of one workflow, compiled with the event's values.
Ees_Workflow :: struct {
	plan:     fp.Plan,
	bytes:    []u8, // heap, wiped on release
	token:    string, // allocator
}
Ees_Load :: enum u8 {Ok, Missing, Inactive, Refused}
ees_workflow_load    :: proc(owner: ^catalog.Owner, id: string, inputs: ph.Inputs, out: ^Ees_Workflow,
                             allocator: mem.Allocator) -> Ees_Load
ees_workflow_release :: proc(w: ^Ees_Workflow)

// catalog.open, waiting at most DEFAULT_CATALOG_WAIT while another command holds it.
ees_catalog_open :: proc(access: Catalog_Access) -> (catalog.Owner, catalog.Error)
```

`ees_dispatch` in order:

1. Render the template and fill the `Input_Set`, as now.
2. `catalog_cli_root(.Read, "noko: events: ")`. Not `Ready` gives "workflow admission failed". Check the scope, as now.
3. `ees_catalog_open`; if it fails and a stop was requested, return `stopped`. Then `ees_workflow_load`. It calls `registry_detail` with `{principal = "local", read = true, source = true}` and `with_source = true`, checks `active`, compiles with `ph.open_inputs(bytes, inputs, ph.runtime_caps(true, inputs), context.allocator)` and builds the token with `snapshot_token` from `owner.root.authority`, the ID and the sequence. Delete `detail.head.id`.
4. Close the catalog before anything runs. A failed close refuses.
5. Take the highest level over `fp.node(plan, i).access.level` where the kind is `.Agent`. `Locked` maps to `Unstated`, which the verdict refuses. `route_ok = !local.access_refusal(&plan, &grant).refused`, computed only with a grant.
6. `evs.agent_verdict`. `In_Process` runs the present `local.execute` path with `ph.runtime_caps(false, inputs)`. `Launch` fills `request` and returns. Every other verdict is `Failed` with its reason.

The present reasons "workflow not found" and "workflow deactivated" keep their meaning. `request.inputs` borrows the rendered pairs, which live in the request arena until the spawn returns.

This replaces `detail_inputs` plus `select_head_plan_inputs`. The catalog's equality rule on stored values stays as it is for all other commands. It is not needed here: `registry_detail` still verifies the source hash, and the run seals the digest of the values it really used. A retention pin is not needed because the bytes are owned in memory. `registry_detail` admits only user-owned heads; no production code creates another kind (`catalog/decision.odin:42`, `consolidate_decision.odin:63`).

**`events_agents_darwin.odin`** owns the grant, the slots and the child processes.

```odin
Ees_Slot :: struct {
	pid:    i32, // zero when free
	run_id: u64,
}
Ees_Agents :: struct {
	granted:     bool,
	grant:       fr.Grant, // strings: argv, or the command arena for the model
	limit:       evs.Agent_Access,
	max_steps:   u32,
	deadline_ms: u64,
	home:        string, // process HOME, command arena
	executable:  [approot.MAX_PATH]u8, // this program, NUL terminated
	slots:       [evs.MAX_AGENT_RUNS]Ees_Slot,
}
// "" on success. exit is 1 or 2.
ees_agents_prepare :: proc(a: ^Ees_Agents, opts: evs.Options, allocator: mem.Allocator) -> (reason: string, exit: int)
ees_agents_free    :: proc(a: ^Ees_Agents) -> int // index or -1
ees_agents_spawn   :: proc(a: ^Ees_Agents, slot: int, root_fd: i32, r: evs.Agent_Request, allocator: mem.Allocator) -> bool
ees_agents_confirm :: proc(a: ^Ees_Agents, slot: int) -> evs.Launch_Event // Confirmed, Absent or Uncertain
ees_agents_reap    :: proc(a: ^Ees_Agents, verb: evs.Verb) // WNOHANG, one stderr line per ended run
ees_agents_active  :: proc(a: ^Ees_Agents) -> int
ees_agents_finish  :: proc(a: ^Ees_Agents, verb: evs.Verb, cancel: bool)
```

`Ees_Run` gains `agents: Ees_Agents`. It holds pids, so it is never copied after `ees_agents_prepare`: construct it in place, in `Ees_Server.run` for serve and in one local for emit.

*Prepare.* Returns at once without a grant. Then: refuse `NOKO_CATALOG_CONFIG_FD` and `NOKO_CATALOG_STORE_FD` ("agent runs need catalog paths, not descriptors", exit 1), because the child closes all other descriptors. Take `--model`, or `configured_model(.Claude_Code, allocator)`, which prints its own error and exit status. Require `fr.grant_valid`, else "incomplete launch grant", exit 2. Check the paths by the rules of `runhost/catalog_preflight_darwin.odin`, which are private there: the executable is absolute, opened with `.NOFOLLOW`, regular, owned by the user, not writable by group or others and executable; both directories open. A failure is "the launch grant names an unusable path", exit 1. `runhost` repeats the check in the child for every run. Resolve this program with `_NSGetExecutablePath` and `realpath`. Install the stop handlers in emit too.

With `--read-only`, prepare still validates the grant, so a dry run finds a typo.

*Spawn.* Create the request file `.agent-run.<32 hex digits>` in the event root: `openat` on `root_fd` with `{.CREAT, .EXCL, .RDWR, .CLOEXEC, .NOFOLLOW}`, mode 0600, the digits from `crypto.rand_bytes`. Unlink it at once, before writing. Write everything, handling short writes and EINTR, then `lseek` to 0. A file avoids the pipe deadlock with a child that never reads. `posix_spawn` with:

* flags `POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP` (0x4000 | 0x0002), so a terminal Ctrl-C reaches only the parent, which then cancels in order;
* stdin from the file, stdout `/dev/null`, stderr kept with `adddup2(2, 2)`, which clears close-on-exec for that descriptor;
* argv `{executable, "events", CHILD_VERB}` and the parent's environment.

Follow the declarations in `topic_darwin.odin:18-45`. Close the file on every path.

*Confirm.* Poll every 20 ms for at most 15 s: first `waitpid(WNOHANG)`, then `runhome.inspect(home, run_id)`. A journal gives `Confirmed`. After an exit, inspect once more: `reason == .None && present && private && !journal` gives `Absent`; a journal gives `Confirmed`; anything else `Uncertain`. On a stop request or timeout, send SIGTERM and keep waiting for the exit, 60 s, then SIGKILL to the group, reap and inspect. Free the slot whenever the child was reaped here.

*Finish.* `cancel` sends SIGTERM to every active pid. Without it, wait until all have ended, and switch to cancelling when a stop request arrives. After 60 s of cancelling, SIGKILL the process group and write `noko: events serve: agent run N was killed; check for leftover agent processes`. Always reap.

*Reap line.* `noko: events serve: agent run 12 ended: completed; see: noko session show 12`. Exit 0 is `completed`, 124 `timed out`, 130 `cancelled`, others `failed`. A run that waits for an answer also exits 0, so the text for 0 is `completed or waiting`.

**`events_agent_child_darwin.odin`**, `events_agent_child_main :: proc() -> int`:

1. Read stdin to its end, at most `MAX_AGENT_REQUEST_BYTES`, into an arena; parse. Failure: exit 2.
2. Build the argv of a catalog start (`--store`, `--run-id`, `--catalog-snapshot`, `--max-steps`, `--deadline-ms`, `--authorize-launch`, `--claude`, `--workdir`, `--home`, `--model`) and call `runhost.parse_request("run", …)`. This keeps one grammar for grants. Add the values with `ph.input_add_binding(&req.inputs, …)`.
3. `catalog_cli_root(.Read)` and `catalog_run_roots_apart(root, req.root)`.
4. `runhost.catalog_main(req, &host)` with callbacks over:

```odin
// lifetime: on the stack of events_agent_child_main until catalog_main returned.
Ees_Child_State :: struct {
	access:   Catalog_Access,
	expected: catalog.Snapshot, // id borrows the request arena
	inputs:   ph.Inputs, // borrows req.inputs, which stays in place
	owner:    catalog.Owner,
	workflow: Ees_Workflow,
	opened:   bool,
}
```

* `begin`: `ees_catalog_open`, `ees_workflow_load`, then require the sequence and authority of `expected`, else `.Conflict`. Return the bytes and `fp.summary(&plan)` revision and instance. On failure release everything and leave `opened` false.
* `revalidate`: `registry_detail` without source; same sequence and active, else `.Conflict` or `.Missing`.
* `release`: once; `ees_workflow_release`, `catalog.close`.

`runhost` itself compiles the bytes with the values, checks both digests, requires the grant, checks the level against the route, seals the binding and handles SIGTERM.

The child verb gives no new right. Whoever can start it can already run `noko run … --authorize-launch`. It is absent from help.

### 7.3 `ees_process`

```odin
Ees_Done :: enum u8 {Ok, Log_Failed, Busy, Contended, Stopped}
```

It replaces the `ok` result. For a rule whose step is `.Dispatch`:

```
d := ees_dispatch(...)
if d.stopped → return Stopped (no receipt for this rule; also when a stop ended the log lock wait)
if !d.launch { receipt := outcome, detail, None; append as now }
else {
	if stop requested → return Stopped (before a run folder is reserved)
	slot := ees_agents_free(); if none → return Busy (no receipt for this rule)
	n, failure := runhome.reserve(home)          // failure: Failed "run folder unavailable"
	store := runhome.root(home, n)
	phase := Idle
	if !launch_may_record(phase, stop requested) → return Stopped (no line; the number stays unused)
	encode the whole line of {Dispatched, number, d.access}; failure → Log_Failed
	if !launch_may_record(phase, stop requested) → return Stopped (the last look, before the first byte)
	write and sync the line; failure → Log_Failed, nothing was started
	launch_step(&phase, .Recorded)
	event := .Spawned if ees_agents_spawn(...) else .Spawn_Failed
	launch_step(&phase, event)
	if phase == .Started { launch_step(&phase, ees_agents_confirm(...)) }
	if phase == .Corrected { append {Failed, "agent run was not recorded", None} }
}
```

Only the last receipt of a rule goes into the reply. If the correction cannot be appended, return `Log_Failed`: the log then says `dispatched` for a run that `session show` reports as not recorded. That is the safe direction, because the event is not run again.

`suppressed` becomes false when a rule reached `.Dispatch`, as now.

Limits of the log:

* Every line is encoded completely before it is written. An encoder or copy that cannot allocate fails the operation, and a child request that is not whole starts no child.
* The log never grows past the 64 MiB that are read again. A dispatch needs room for one worst case line before it, a launch for two (the receipt and its correction). Without room the event fails with `Log_Failed`; duplicates are still answered and no history is discarded.
* The wait for the log lock retries only contention and interruption, and reaps the children between attempts. A server answers `Contended` after one second (the sender or the schedule repeats it); a manual emit waits about six minutes and then fails with `Log_Failed`.
* `Busy` means that no run slot is free; `Contended` means that another writer held the log. Over HTTP both are the same 503 `busy`. A schedule keeps a `Busy` occurrence until a slot is free. It offers a `Contended` one again on a later pass whatever the slots are, because its rules may need none.
* A stop before the first byte of a line leaves no line. Once a byte is written, the line, the start and any correction are finished.
* The history lists and the reply are reserved once for all matching rules, before any effect.

Callers:

* Intake: `Busy` or `Contended` gives 503 `{"error":"busy","receipts":[…]}` with the receipts already settled, and does not count against `--limit`. The sender repeats the same event ID; finished rules answer as duplicates. When the sender gave no ID, it takes `event_id` from a returned receipt.
* Emit: `Busy` prints the settled receipts, waits for the active runs and exits 1 with "all agent runs are in use; run the same command again to start the rest". A repeat needs an event file with a stable ID.
* Intake: `Stopped` gives 503 `stopped` and does not count against `--limit`. The listener sends nothing after a stop request, so the sender normally sees a closed connection and repeats the event.
* Emit: `Stopped` prints the settled receipts, waits for the cancelled runs and exits 130 with "stopped; run the same command again to start the rest". Emit also exits 130 when a stop request arrived while it waited for its runs.
* `ees_reason` already covers 503.

### 7.4 Listener

`ees_loop` calls `ees_agents_reap` at the top of every pass. With no active slot that is a loop over four integers. After the loop, `ees_serve` closes the listener, then calls `ees_agents_finish(cancel = stop_requested() || !loop_ok)`, and only then prints `{"stopped":true}` or the failure.

`eventsServeStatus` gains `agentSandboxLimit: String` (null without a grant) and `agentRunsActive: Int!`. Resize `status_fields` to 7.

An event waits at most for one launch to be recorded, normally well under a second. While the server waits, `/healthz` waits too.

## 8. Ownership and failure

| Resource | Owner | Release |
|---|---|---|
| grant strings, model, home | argv or command arena | process end |
| `Ees_Slot.pid` | `Ees_Run.agents` | `waitpid` in confirm, reap or finish |
| request file | `ees_agents_spawn` | unlinked at creation, closed before return |
| `Ees_Workflow` | `ees_dispatch`, or `Ees_Child_State` | `ees_workflow_release` wipes the bytes, releases the plan |
| catalog root and owner | `ees_dispatch`, or the child | closed before the run in the parent, at `release` in the child |
| run folder N | kept, also when empty | never removed; `session list` shows `not_recorded` |

| Failure | Result |
|---|---|
| Server killed before the receipt | No receipt, nothing started. Redelivery runs it |
| Killed after the receipt, before spawn | `dispatched`, run not recorded, not repeated. The operator sees `not_recorded` |
| Killed after spawn | The child completes its own durable run |
| Child killed during the run | The journal remains; the resume rules of a catalog run apply. Its pinned instance needs the same event values, which the receipt envelope holds |
| Workflow edited between check and start | Child reports `conflict`, no journal, corrected to `failed` |
| Catalog busy | Parent and child each wait up to 10 s |
| Stop while the catalog is busy, or before a launch is recorded | No receipt, nothing started. Redelivery runs it |
| Stop between the receipt and the journal | The child is ended and the receipt corrected to `failed`. Not repeated |
| Log full or unwritable | 500, nothing started for that rule |

Accepted limits: the receipt log is parsed in full for each event, as today. A correction adds a second line for the key, and `noko events list` shows both.

## 9. Models and proofs

**Lean**, new `odin/eventsserve/proofs/EventsAgents.lean`, over `agent_verdict` and the log:

* `launch_needs_grant`: verdict `Launch` implies `granted`, not `mock` and `agents`.
* `launch_within_limit`: verdict `Launch` implies `Read_Only ≤ level ≤ limit`.
* `no_agents_in_process`: `In_Process` holds exactly when `agents` is false.
* `last_wins`: for a log with a correction appended, the last entry of the key is the correction, and the key is still a duplicate.

Print the axioms of each theorem. Use no `sorry`, `axiom` or `native_decide`.

**Quint**, new `odin/eventsserve/agents.qnt`, module `agents`. Two events, one rule, one server that may crash. Variables: `inp`, `st` (`phase`, `granted`, `mock`, `level`, `limit`, `verdict`), `log` (list of `{event, kind}`), `spawned` and `journaled` (sets of events). Actions: `configure`, `offer`, `record`, `spawn`, `spawnFailed`, `confirm`, `absent`, `uncertain`, `crash`. Count spawns in a map so that a second spawn is visible.

Invariant `safe`:

* spawns per event ≤ 1;
* a spawned event has a log entry;
* a spawn happened only with grant, no mock and `level ≤ limit`;
* a last entry `failed` that follows `dispatched` implies the event has no journal.

Named runs: `launch_run`, `ungranted_run`, `ceiling_run`, `mock_run`, `spawn_failed_run`, `absent_run`, `crash_before_spawn_run`, `crash_after_spawn_run`, `redelivery_run`. A second module `agents_spawn_first` spawns before recording, and must violate `safe`.

**Replay**, new `odin/eventsserve/agents_replay/`: the ITF driver form of `odin/eventsserve/replay/main.odin`, calling `agent_verdict`, `launch_step` and `match_and_deduplicate`.

Not modelled: file locks, process control, `runhost`.

## 10. Checks

### 10.1 Unit tests

`odin/eventsserve/agents_test.odin`. Expected values are typed from this document.

| Test | Expectation |
|---|---|
| U1 `grant_options_are_complete_or_refused` | full grant parses; each of the three paths missing, or any grant option without the flag, is `incomplete launch grant`; defaults are 256, 300000, `Danger_Full_Access` |
| U2 `grant_values_are_bounded` | steps 0 and 257, deadline 0 and 86400000, level `none`, `no-tools` and `full` refused; 256 and 86399000 accepted |
| U3 `claims_skips_grant_values` | `{"--claude","emit","validate"}` not claimed; `{"--authorize-launch","serve"}` claimed; `{"__agent-run"}` claimed; `{"__agent-run","x"}` not |
| U4 `verdict_table` | all 7 rules, plus `mock` beating a missing grant, and `Unstated` levels refused |
| U5 `verdict_never_exceeds_the_limit` | all 5 × 5 level pairs: `Launch` for exactly 6 of them (1 + 2 + 3) |
| U6 `launch_steps` | the 6 accepted pairs of 5 × 6; the other 24 leave the phase unchanged |
| U7 `receipt_carries_the_level` | exact line for `dispatched` with `danger-full-access`; round trip; old line gives `Unstated` and renders without the member; value `full` rejects the line |
| U8 `the_last_receipt_wins` | keys `{k, other, k}` give index 2 |
| U9 `agent_request_round_trip` | quotes, newline, non-ASCII, `max(u64)`; a missing, extra or duplicate member, a number in `inputs` and an empty path refused |

`odin/cmd/noko/events_agents_darwin_test.odin`:

| Test | Expectation |
|---|---|
| H1 `agent_grant_refusals_open_nothing` | `events_emit_serve_main` returns 2 for a partial grant and for a bad level |
| H2 `agent_slots_are_bounded` | four used slots give -1; freeing the third gives 2 |

### 10.2 Process tests, `tests/events_agents/check.py`

Real `noko` in private folders with only `HOME` set, and `tests/direct_run/fake_claude.py` as the agent. Its ledger has one line per start with prompt and argv. No network but owned loopback.

The workflow `triage` is `noko-plan-1` with a text parameter `text` and one agent node, whose step has `"input": {"kind": "prefix", "value": {"param": "text"}}` (form used in `tests/catalog_durable/process_check.py:149`). It is imported with `text=seed`.

| Case | Expectation |
|---|---|
| P1 launch | serve with grant, event text `disk full`: 200, `dispatched`, `agent_access` `danger-full-access`, `session_id` `1`. The ledger gets one line whose prompt contains `disk full` and not `seed`, and `--permission-mode bypassPermissions`. `noko session show 1` ends completed |
| P2 no grant | `failed`, `agent launch not granted`, `none`; empty ledger; no `runs` folder |
| P3 ceiling | `--max-agent-sandbox read-only` refuses `triage`; the same workflow with `agentSandbox: read-only` runs with `--permission-mode plan` and records `read-only` |
| P4 duplicate | the same event twice, then after a server restart: one ledger line, `duplicate` true, same session |
| P5 responsive | agent in `hold`: the reply and `/healthz` arrive while it runs; `agentRunsActive` is 1 |
| P6 busy | four held runs; the fifth event gives 503 `busy`, no receipt line and an unchanged `remaining` |
| P7 stop | SIGTERM with a held run: exit 0, `{"stopped":true}`, the recorded agent pid is gone, the run is cancelled |
| P8 limit | `--limit 1` with an agent that finishes: the run completes and is not cancelled |
| P9 quiet | `--dry-run` and `--mock-scenario` with a grant: empty ledger, no run folder |
| P10 not recorded | after the server is ready, `chmod 0777` on the launcher, so the child's check refuses it: the log has `dispatched` then `failed`; the reply shows `failed`; the resend is a duplicate of `failed`; empty ledger |
| P11 crash | SIGKILL the server while a run is held, restart, resend: still one ledger line |
| P12 emit | with grant: exit 0 after the agent ended, one receipt on stdout |
| P13 bad start | missing executable, missing model, partial grant: no ready line, exit 1, 2 and 2, no receipt log |
| P14 privacy | during a held run, `ps -axo args` contains neither the event text nor the bearer token, and the event root has no `.agent-run.` file |
| P15 two rules | one event, a literal and an agent rule: two receipts in rule order, `none` and `danger-full-access` |
| P16 stop loses nothing | another process holds the catalog lock; an event waits in dispatch; SIGTERM: exit 0, an empty receipt log and no run folder. Lock released, server restarted, same event: `dispatched`, `duplicate` false, one ledger line |
| P17 emit stopped | emit with a held agent, then SIGINT: exit 130, one `dispatched` receipt on stdout, the agent pid gone, the run `cancelled` |

Wait for ledger lines and process ends with a deadline, never for a fixed time.

### 10.3 Mutation controls

`MUTANT :: #config(EVENTS_AGENTS_MUTANT, "")` in `agents.odin`, with an `#assert` on the known names. The shipped build has the empty value.

| Mutant | Change | Must fail |
|---|---|---|
| `ignore_grant` | verdict skips rule 3 | U4, replay of `ungranted_run` |
| `ignore_limit` | verdict skips rule 5 | U5, replay of `ceiling_run` |
| `spawn_unrecorded` | `launch_step` accepts `Spawned` from `Idle` | U6 |
| `first_receipt` | duplicate search returns the first match | U8, P10 |

Also a Lean control: replace the comparison in the model's verdict with `true` and require `launch_within_limit` to fail.

### 10.4 Task

Add after `verify:events-emit-serve`, and append `"verify:events-agents"` to `[tasks.test] depends`:

```toml
[tasks."verify:events-agents"]
description = "Verify events that start agent workflows: launch grant and level ceiling, receipt before launch, event values, bounded runs, stop and crash, Lean, Quint replay, mutation controls and the real CLI with a fixture agent"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls", "build:noko-check"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/eventsserve --forbid odin/cmd --forbid odin/catalog --forbid odin/runhost --forbid odin/flowrun --forbid odin/agentaccess --forbid vendor
python -B "$deps" odin/cmd/noko --require odin/eventsserve --require odin/runhome
.raven/raven lean prove odin/eventsserve/proofs/EventsAgents.lean
.raven/raven quint check odin/eventsserve/agents.qnt
quint run odin/eventsserve/agents.qnt --main=agents --invariant=safe --max-samples=2000 --max-steps=16 --seed=12345 --backend rust --verbosity=1
python -B tests/events_agents/check.py
'''
```

`check.py` does the rest: axiom audit and Lean control, `agents_spawn_first` violation, named traces, replay, unit tests by exact count, mutants, and P1 to P17. It takes build modes only from `scripts/check_modes.py` and scratch from `RAVEN_RUN_DIR`, as `tests/run_defaults/check.py` does.

Update `tests/events_emit_serve/check.py`: `pure_names` must collect all `odin/eventsserve/*_test.odin`, because it requires an exact test count.

## 11. Left open

* **`noko events list` does not show the level.** `odin/eventhistory` drops unknown members, and that package belongs to another slice. The field is in `receipts.jsonl` and in every emit and serve reply. Needed there: one optional member in `admit_receipt` and `render_receipt` of `record.odin`.
* Codex, Antigravity and protocol agents for events, when `noko run <workflow-id>` accepts them.
* A durable session for workflows without agents. They keep the `local-` identifier.
* `--scope user` with the default catalog is refused, as `events validate` does.
* Cron, file, chat and webhooky sources (N04, N47 to N49). They should call `ees_process`.
* Persona router and reply grants.
* Reading the receipt log incrementally.

Gekko gaps: none. This slice has no user interface.

## 12. Implementation order

1. `odin/eventsserve/agents.odin` and `agent_request.odin` (7.1), with `agents_test.odin` U4 to U6 and U9.
2. `args.odin`: options, defaults, `is_flag`, `claims`. Check completeness last, after the existing duplicate check; `--help` still wins. Tests U1 to U3.
3. `event.odin`: receipt field, render, parse, last match. Tests U7 and U8. Existing tests must still hold by reading.
4. Move the dispatch section to `events_dispatch_darwin.odin` without a change, then type check. Next replace the catalog part with `ees_catalog_open` and `ees_workflow_load`, and return `Ees_Dispatch`.
5. `events_agents_darwin.odin`: declarations, prepare, spawn, confirm, reap, finish. Check every return value; retry `waitpid` on EINTR.
6. `events_agent_child_darwin.odin`. In `events_emit_serve_main`, before `parse_args`: `if len(args) == 1 && args[0] == evs.CHILD_VERB {return events_agent_child_main()}`.
7. `ees_process` (7.3), then intake, emit, serve, loop, schema and both usage texts. Update the file header, which says agents are never admitted, and the comment at `EES_LOCK_TRIES`.
8. Host tests H1 and H2.
9. `EventsAgents.lean`, `agents.qnt`, `agents_replay/`.
10. `tests/events_agents/check.py`; the change in `tests/events_emit_serve/check.py`.
11. `mise.toml`: the task and one `depends` entry. No other line. Do not edit `main.odin`, `odin/operator`, `events_darwin.odin`, `odin/catalog`, `odin/eventhistory`, `flowplan`, `flowrun`, `runhost`, `runstore` or `planhost`.
12. In `docs/migration/noko-legacy-events-emit-serve.md`, add one line under the title that points here for agent dispatch.
13. Run `odin check` on `odin/eventsserve`, `odin/eventsserve/agents_replay` and `odin/cmd/noko`, the whole type check and the safety checker. Write `notes/implementation.md` with every test, model and proof as NOT RUN.

Most likely to need attention in the build phase: stderr under `CLOEXEC_DEFAULT`, the timing in P5 to P8, and the unchanged checks in `tests/events_emit_serve/check.py` that now take the default catalog path.

## 13. Differences between this design and the code

* `events_emit_serve_darwin.odin` was still over 1,000 lines after the dispatch section moved. The receipt log, `ees_process` and `ees_launch` are in `events_receipts_darwin.odin`. The server state and its two queries are in `events_status_darwin.odin`.
* `Ees_Agents` stores the verb, so `ees_agents_reap` and `ees_agents_finish` take no verb. A child that ends during `ees_agents_confirm` is reported too. Its program path buffer is 1100 bytes, filled by the existing `records_owner_self_path`.
* The spawn-first control is the initial action `initSpawnFirst` of module `agents`, not a second module. Spawns and journals are lists, not a map and a set.
* The task does not depend on `build:noko-check`; `check.py` builds its own executables.

