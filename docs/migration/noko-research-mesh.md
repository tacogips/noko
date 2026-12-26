# Research drones, and mesh tasks run by an agent

Slice `noko-research-mesh`, base commit `a7b0d28`. Audit items N56 and N57. The
Rust reference is `3c7ee38`, read through `git show`. Status: implemented; the
code, tests, checks, model, proof changes and `verify:research-mesh` are written
and type-checked. Nothing has been built, tested, proved or simulated, so N56
and N57 stay open until that task passes.

One difference from section 7: the shared folder warning of a mesh drone says
`another drone may also write to DIR`. It does not name the other drone, as
`noko send` does, because `delegatehost` reports only a count.

The slice has two independent parts, both on `odin/delegate` (N05). Part A lets
`noko research` hand a question to a read-only drone. Part B lets `noko mesh
serve` run the tasks it accepts with an agent. They share one new package, which
owns a running drone.

## 1. Verified gap

| Fact | Where |
| --- | --- |
| An answer that asks for a drone is refused with `research drone execution is unavailable` | `odin/researchcli/agent_darwin.odin:64` |
| `ask` runs exactly one agent turn and always prints `"drone_refs":[]` | `odin/researchcli/run_darwin.odin`, `ask` |
| The stored format already has the `DroneRef` role: `drone` and `text` must both hold the same UUID. No code writes one | `odin/research/store/store_darwin.odin`, `read_turns`, `commit_ask` |
| `admit_append` admits a batch of 1 or 2 turns only; the Lean proof and the Quint model cover the same widths | `odin/research/decide.odin`, `odin/research/proofs/Research.lean`, `odin/research/research.qnt` |
| `mesh serve` stores an accepted task as `pending` and never changes it again | `odin/meshserve/store_darwin.odin`, `admit_task` |
| `POST /sub/launch` answers 503, because `process_main` never sets `Options.launcher` | `odin/meshserve/serve_darwin.odin`, `respond`; `odin/meshcli/run_darwin.odin`, `process_main` |
| The code that owns a running drone is file-private in the command | `odin/cmd/noko/delegate_darwin.odin`: `Slot`, `start_slot`, `tick_slot`, `settle`, `observe`, `open_home` |

The audit's two claims are correct. It does not mention two things:

* The loopback endpoint has no authentication. That was harmless while nothing
  ran. With an agent behind it, any local process, and any web page that can
  POST to `127.0.0.1`, could start a full-access agent. Section 6 closes this
  before the agent is connected.
* Rust ran research and mesh drones through a supervisor. In Rust a live
  structured turn was refused without a mock (`src/composition/drones/turn.rs`).
  Limits, order and output come from Rust; the launch comes from N05.

## 2. User journeys

**Research.**

```
$ noko research "How did the cache bug end?" --topic ops
Drone: 019b5f0e-…                 (stderr, as soon as a drone starts)
Thread: 019b5f0f-…                (stderr)
The fix landed in …               (stdout)
$ noko drone status 019b5f0e-…    the drone and its whole answer
```

No new option or variable. JSON output lists the drones in `drone_refs`, and
`research show` lists them as `DroneRef` turns.

**Mesh.**

```
$ export NOKO_MESH_LOCAL_BIND=127.0.0.1:4600
$ export NOKO_MESH_LOCAL_TOKEN=$(openssl rand -hex 32)
$ noko mesh serve --authorize-launch --agent claude-code \
    --executable /opt/bin/claude --home /Users/me/agents/claude --working-dir /Users/me/project
listening 127.0.0.1:4600
$ curl -H "Authorization: Bearer $NOKO_MESH_LOCAL_TOKEN" \
    -d '{"task_id":"t-1","topic":"topic:ops","payload":"Run the tests"}' \
    http://127.0.0.1:4600/sub/task
{"task_id":"t-1","status":"pending"}
$ curl -H "Authorization: Bearer …" http://127.0.0.1:4600/sub/task/t-1
```

`noko mesh serve` without options behaves exactly as today.

## 3. Invariants

Part A

* **A1** One question uses at most 3 answer turns and 2 drones. The third turn,
  or any turn after two drones, that still asks for a drone ends with
  `research round limit exceeded`.
* **A2** A research drone always runs with access `read-only`. No input changes it.
* **A3** A drone is recorded in the drone store before it is launched.
* **A4** Only the complete answer of a `Completed` drone is used. It is redacted
  first and then cut to 32768 bytes at a character boundary.
* **A5** The thread changes in one transaction or not at all: `User` (unless
  that question is already pending), then each `DroneRef`, then `Bot`.
* **A6** Topic policy is checked again before each launch and before the commit.

Part B

* **B1** A task is launched at most once, also when the server is killed at any
  point. "Cannot tell" never launches.
* **B2** `terminal` is final. A claimed task that ends has exactly one result
  record in the outbox, written in the transaction that ends it.
* **B3** With an agent, a task is accepted only while fewer than `--max-drones`
  tasks are not terminal.
* **B4** With an agent, every request except `GET /health` needs the bearer token.
* **B5** One agent server per drone folder.
* **B6** Without `--agent` and `--authorize-launch`, routes, replies and exit
  codes of `mesh serve` are unchanged.

## 4. Differences from Rust

| Rust | Here | Why |
| --- | --- | --- |
| A failed question leaves a thread marked `Failed` with its `User` and `DroneRef` turns | The thread stays unchanged. The drones stay in the drone store and their IDs were printed | The Odin store already promises that a refusal changes no thread (`noko-research-threads.md`) |
| The drone's output reference is a separate UUID | The reference is the drone ID | The drone store keeps exactly one answer per drone, keyed by that ID |
| Output is read up to 32 KiB and then redacted by a streaming redactor | The whole answer (at most 1 MiB) is redacted and then cut | Same guarantee at the cut, without a second redactor |
| The archetype has sandbox `read-only` and tool preset `none` | Level `read-only`, so the agent may read files | A second turn without tools would know nothing new. The level cannot write |
| The `web-research` archetype exists | Not offered. The Rust question path never used it | `rag.rs` passes `ReadonlyQa` only |
| A sub node takes a workflow bundle from an authenticated main node over the tailnet | It takes a text payload over loopback and runs one agent turn | Federation is still unavailable (`meshserve/admit.odin`) |
| Vendor, model and `max_concurrent_drones` come from `bot/persona.toml`; 1 drone without a persona | Options of `mesh serve`; `--max-drones` is 1 to 4, default 1 | Odin has no persona. 4 is `delegate.MAX_ACTIVE` |
| An overloaded node remembers the refused attempt for ever | The refusal is not stored | That record serves redispatch by a main node, which does not exist here |
| Terminal states `Completed`, `FailedStalled`, `FailedError`, `Cancelled` | The names of `delegate.state_name`, so also `Truncated` and `Unknown`, never `FailedStalled` | N05 separates "failed" from "cannot say" |

## 5. Part A: research

### Pure rules, `odin/research`

```odin
// types.odin
MAX_ROUNDS      :: 3
MAX_DRONES      :: 2
MAX_DRONE_BYTES :: 32768
MAX_BATCH       :: 2 + MAX_DRONES   // User, DroneRef per drone, Bot

// decide.odin
Round :: enum u8 {Answer, Launch, Limit}
// round counts from zero; drones is the number already run for this question.
decide_round :: proc(round, drones: int, needs_drone: bool) -> Round
```

`decide_round`: not `needs_drone` is `Answer`; else `round >= MAX_ROUNDS - 1` or
`drones >= MAX_DRONES` is `Limit`; else `Launch`. A negative count is `Limit`.
`admit_append` accepts widths 1 to `MAX_BATCH`. Its comparison does not change.

### Store, `odin/research/store`

`Ask_Commit` gets `drones: []string` (borrowed, oldest first). `commit_ask`:

* returns `.Invalid` before it opens the store when there are more than
  `rs.MAX_DRONES` or `rs.thread_ref_parse` refuses one;
* admits an existing thread with width `2 + len(a.drones)`;
* inserts `User` unless pending, then per drone a `DroneRef` turn with
  `text = id, drone = id`, then `Bot`.

No table, column or schema version changes. Old builds can read the rows.

### Command, `odin/researchcli`

New file `rounds_darwin.odin`:

```odin
@(private) Drone_Trail :: struct {
	ids:     [rs.MAX_DRONES]string, // owned
	outputs: [rs.MAX_DRONES]string, // owned, redacted and cut
	count:   int,
}
@(private) trail_release :: proc(d: ^Drone_Trail)
@(private) answer_rounds :: proc(b: ^Binding, request_id, question: string, topic: wb.Topic_ID,
	sources: []Source, trail: ^Drone_Trail) -> (out: Answer, problem: string)
@(private) run_drone :: proc(b: ^Binding, host: ^delegatehost.Host, topic: string, plan: string,
	trail: ^Drone_Trail) -> (problem: string)
@(private) drone_output :: proc(answer: string) -> (string, bool)  // redact, then cut
```

`decode_answer` returns a third form. Its signature becomes

```odin
decode_answer :: proc(text: string, sources: []Source) -> (out: Answer, plan: string, problem: string)
```

* All four fields must exist with their types, as now.
* With `needs_research_drone` true, only the plan counts, as in Rust: a blank
  `answer_markdown` and any citations are ignored. A plan that is blank or
  longer than `rs.MAX_TURN_BYTES` is `research agent returned an invalid answer`.
  The returned plan is an owned copy.
* Otherwise the rules are the present ones and `plan` is empty.

`run_agent` gets `round: int` and `outputs: []string`. It writes
`,"drone_outputs":[…]` after `snippets` in every round, `[]` in the first, as in
Rust. `execution_index` is `round + 1`. The worst case is
6 × (65536 + 32768 + 2 × 32768) = 983040 escaped bytes, below
`adapter.MAX_PROMPT_BYTES` (1048576). The new system prompt, exactly:

```
Answer the research question from the supplied snippets and drone_outputs only. Reply with exactly one JSON object and no other text. Fields: answer_markdown (string), cited_doc_keys (array of supplied doc_key strings), needs_research_drone (boolean), research_plan (string). If they are not enough, set needs_research_drone to true and write in research_plan the complete task for one read-only agent; its answer is then added to drone_outputs. At most two drones run per question. Otherwise research_plan is an empty string.
```

`answer_rounds`, for `round` from 0:

1. `run_agent`, then `rs.decide_round(round, trail.count, plan != "")`.
2. `Answer`: return it. `Limit`: `research round limit exceeded`.
3. `Launch`: if `interrupted`, `cancelled`. If the topic is no longer active,
   `research topic is not available`. Redact the plan. Open the host once, on
   the first launch only. Call `run_drone`.

`run_drone`:

1. `Spec`: agent `.Claude_Code`, access `{.Read_Only, .Stated}`, executable
   `b.agent`, home `b.dirs[.Agent_Home].path`, working folder
   `b.dirs[.Agent_Cwd].path`, model `b.model`, the topic, the plan as text,
   deadline `delegate.DEFAULT_DEADLINE_MS`.
2. `delegateagent.check` with these values. Not `.Ok`:
   `research drone execution is unavailable`.
3. `new_id`, `start`. Print `Drone: ID` on stderr, in every output format.
4. Every 100 ms: `tick(host, slot, interrupted)` until it reports the end.
5. If `interrupted`: `cancelled`. If the state is not `Completed`:
   `research drone failed: STATE` plus `: REASON` when there is one. A completed
   drone whose outcome the host could not store gives
   `research drone failed: its outcome could not be stored`; its answer is not used.
6. `drone_output(answer)`. Refused text (a NUL byte, for example):
   `research drone failed: invalid_output`. Then append to the trail.

HOME is read once, when the first drone is needed, with `posix.getenv` as
`meshcli.process_main` does. It is not part of the host binding, because
`noko drone` must find the drone in its own folder. A missing or unsafe HOME
gives `research drone execution is unavailable`. No other research command
reads it.

Problem texts may be temporary strings. They stay valid because nothing on this
path calls `free_all`: `ask` keeps temporary data for the whole command. Section 7 says how the loop stays bounded.

`ask` passes the trail to `commit_ask` and writes
`"drone_refs":["ID",…]` in the order the drones ran. `trail_release` runs on
every exit.

## 6. Part B: mesh

### Command

```
noko mesh serve
noko mesh serve --authorize-launch --agent PROFILE --executable EXE [--home DIR]
     [--model MODEL] [--access LEVEL] [--working-dir DIR] [--deadline-ms N] [--max-drones N]
```

* The second form is chosen when the arguments after `serve` contain `--agent`
  or `--authorize-launch`. Every other spelling goes to the present parser.
* The options, values and defaults are those of `noko send`: access defaults to
  `danger-full-access`, the working folder to the current one, the model to the
  stored default of the route. No model name appears in the code.
* `NOKO_MESH_LOCAL_TOKEN` is required: 32 to 256 bytes, each 0x21 to 0x7e.
  Without it: `noko: error: NOKO_MESH_LOCAL_TOKEN must hold 32 to 256 visible
  characters`, exit 1, before any store is opened. It is never printed, stored or
  given to the agent, whose environment is `HOME` and `PATH` only.
* `NOKO_MESH_LOCAL_BIND` and `NOKO_MESH_SERVE_MAX_REQUESTS` keep their meaning.
* Order of refusals: usage (2), model (2 or 1), token (1), launch paths (1),
  root (1), `admit_serve` (1), drone folder or second host (1), bind (1).
* The drones are stored in `ROOT/drones`. With the default root that is the
  folder of `noko send`, so `noko drone list`, `status` and `cancel` work on them.
  With an explicit `NOKO_MESH_ROOT` they are reachable through the routes only.

### Routes with an agent

| Request | Reply |
| --- | --- |
| `GET /health` | unchanged, no token |
| any other with no or a wrong `Authorization: Bearer TOKEN` | 401 `{"error":"unauthorized"}` |
| any request with two `Authorization` headers | 400, as for every malformed head |
| `GET /status` | the present fields, then `"active_drones":N,"max_drones":N` |
| `POST /sub/task` | 201 as now; 409 `sub task already exists`; 503 `sub node is overloaded` when full. 409 is decided first |
| `POST /sub/launch` | the same admission, then the launch in this request: 200 `{"task_id":…,"status":"launched"}`, or 502 `local drone launch failed` when the launch was refused |
| `GET /sub/task/ID` | 200, below; 404 `unknown sub task` |
| `POST /sub/cancel` with `{"task_id":ID}` | 200 `{"task_id":ID,"result":R}`; 404 `unknown sub task` |

A topic that is not `topic:slug` is 400 `invalid sub task`. `R` is Rust's
`CancelResult`: `cancel_ack` (with `"stopped_at_ms"`) for a pending task,
`cancel_pending` for a running one, `already_terminal`.

```json
{"task_id":"t-1","topic":"topic:ops","status":"terminal","attempt_id":1,"drone_id":"…",
 "terminal_status":"Completed","reason":"","output":"…","output_bytes":12,"truncated":false}
```

`drone_id`, `terminal_status` and `output` are null when there is none. The
object is one line. `output` comes from the drone store; if it cannot be read
the reply is 500 `sub task output is unavailable`, never an empty answer.

### Task states

Column `sub_tasks.status` holds the phase: `pending`, `running`, `cancelling`,
`terminal`. These are Rust's phases with `pending` for `queued`.

The partial index `sub_tasks_live` on `(status, created_at)` holds the rows that
are not `terminal`, unknown states included. The admission count, the idle count,
the claim and reconciliation read it, so ended history is not visited.
`prepare_sub_tasks` adds it to a store made without it and refuses another object
of that name. A reset drops the owned index before it renames `sub_tasks`.

```odin
// odin/meshserve/run.odin, pure and portable
Phase     :: enum u8 {Pending, Running, Cancelling, Terminal}
Run_Event :: enum u8 {Claim, Cancel, Not_Launched, Settle}
run_step   :: proc "contextless" (p: Phase, e: Run_Event) -> (next: Phase, ok: bool)
phase_name  :: proc "contextless" (p: Phase) -> string
phase_parse :: proc "contextless" (text: string) -> (Phase, bool)
has_room    :: proc "contextless" (not_terminal: i64, max_drones: int) -> bool
bearer_ok   :: proc(header, token: string) -> bool   // constant time over equal lengths
token_valid :: proc "contextless" (token: string) -> bool
```

| From | Claim | Cancel | Not_Launched | Settle |
| --- | --- | --- | --- | --- |
| `Pending` | `Running` | `Terminal` | refused | refused |
| `Running` | refused | `Cancelling` | `Pending` | `Terminal` |
| `Cancelling` | refused | `Cancelling` | `Terminal` | `Terminal` |
| `Terminal` | refused | refused | refused | refused |

### Two databases, one truth

`drones.db` decides what happened to a drone. `mesh.sqlite` decides what
happened to a task. They cannot commit together, so the order is fixed:

1. Claim: one mesh transaction sets `running` and stores a new drone ID.
2. `delegatehost.start` inserts the drone row, then launches.
3. The drone ends: `tick` settles `drones.db`.
4. Reconcile: read the drone, then one mesh transaction ends the task and queues
   the result.

Normal completion and recovery after a kill use the same step 4. For each task
that is `running` or `cancelling`:

| `inspect` of its drone | Action |
| --- | --- |
| `Absent` | It was never launched, because the row precedes the launch. `Not_Launched` |
| `Live` | Task `cancelling`: ask the drone to stop. Else nothing |
| `Settled` | `Settle` with its state, reason and answer |
| `Unknown` (the store cannot say) | nothing; try again later |

An active drone whose owner is gone becomes `Unknown`, `owner_lost` in
`inspect`, and the task ends with that state. It is not started again.

`Absent` is proof only while no other server can stand between steps 1 and 2.
Therefore the agent server holds `mesh.lock` in the drone folder (B5). A second
one exits 1 with `a mesh agent host is already running`. A server without an
agent may run beside it: it only adds pending tasks.

If `start` refuses before it wrote a drone row, the server settles the task at
once as `FailedError`, `drone_store_unavailable`. Only a crash leaves `Absent`.

### Stored format

A new table beside `sub_tasks`, made in the transaction of `prepare_sub_tasks`:

```sql
CREATE TABLE IF NOT EXISTS sub_runs (task_id TEXT PRIMARY KEY, attempt_id INTEGER NOT NULL,
 drone_id TEXT NOT NULL, terminal_status TEXT, reason TEXT NOT NULL, output_bytes INTEGER NOT NULL,
 output_total INTEGER NOT NULL, output_sha256 TEXT NOT NULL, updated_at INTEGER NOT NULL)
```

No foreign key. `meshstore.validate` accepts it: it checks only its own eight
tables and what refers to them. Older builds ignore it.

The result is an outbox row with key `sub-result:ID`, the enrolled main peer as
target (empty when there is none) and Rust's `ResultParams` as JSON:

```json
{"task_id":"t-1","attempt_id":1,"receipt":{"status":"Completed","exit_code":null,"steps_completed":1,"artifact_count":0},"output":{"purpose":"output","task_id":"t-1","attempt_id":1,"sha256":"…","byte_len":12,"media_type":"text/plain"},"patch":null,"epoch":0}
```

`steps_completed` is 1 for `Completed` and `Truncated`, else 0. `sha256` and
`byte_len` describe the stored answer, also when it is empty. `epoch` is 0
because there is no session. A pending task that is cancelled gets no result
record, as in Rust; its caller already has `cancel_ack`.

### Runner boundary

`meshserve` and `meshcli` must stay free of the adapter (their gates forbid it).
`Drone_Launcher`, `Options.launcher` and `launcher_ctx` are replaced:

```odin
// odin/meshserve/runner.odin, portable
Run_Task :: struct {task_id, drone_id, topic, payload: string}  // borrowed for the call
Drone_View :: enum u8 {Unknown, Absent, Live, Settled}          // the zero value proves nothing
Run_Result :: struct {
	state, reason, answer: string, // owned by allocator
	total:                 i64,    // bytes before the cut
	allocator:             mem.Allocator,
}
run_result_release :: proc(r: ^Run_Result)

Runner :: struct {
	ctx:        rawptr,
	max_drones: int,
	topic_ok:   proc(ctx: rawptr, topic: string) -> bool,
	start:      proc(ctx: rawptr, task: Run_Task) -> bool, // false: no drone row exists
	tick:       proc(ctx: rawptr, stop: bool) -> (live: int, finished: bool),
	cancel:     proc(ctx: rawptr, drone_id: string),
	inspect:    proc(ctx: rawptr, drone_id: string, out: ^Run_Result) -> Drone_View,
}

Agent_Host :: struct {
	ctx:   rawptr,
	open:  proc(ctx: rawptr, root: string, err_fd: i32) -> (runner: Runner, exit: int),
	close: proc(ctx: rawptr),   // stops and joins every drone, then releases
}
```

`Options` gets `agent: Maybe(Agent_Host)` and `token: string`. `serve_cli` calls
`open` after `prepare_sub_tasks` succeeded. `open` reports its own failure and
leaves nothing to close when `exit` is not 0. Otherwise `close` runs on every
later exit, by a `defer` in `serve_cli`.

### The loop

`agent_pass(s: ^Server, stop: bool) -> Pass` in the new file
`agent_loop_darwin.odin`:

1. `live, finished := tick(stop)`.
2. Work is due after a start, when `finished`, after a request that admitted or
   cancelled a task, or one second after the last look. If none is due, return.
   So an idle server opens the database once a second, not 20 times.
3. Reconcile all `running` and `cancelling` tasks.
4. Unless stopping: while `live < max_drones` and there is a pending task, claim
   the oldest (`ORDER BY created_at, rowid`) and start it.

The loop of `serve_loop` with an agent:

* A signal: stop accepting, pass `stop = true` until `live` is 0, reconcile once
  more, exit 0. Pending tasks stay pending.
* `NOKO_MESH_SERVE_MAX_REQUESTS` reached: stop accepting, run what was accepted
  until every task is terminal, exit 0. A signal still ends this.
* If the last reconcile fails, or three due passes in a row fail while draining:
  print the store message, exit 1. The next server repeats the reconcile.
* `free_all(context.temp_allocator)` at the end of each pass of the loop. Nothing
  temporary is kept across a pass. Without an agent the loop is the present one.

One slow client can delay a pass by at most `REQUEST_LIMIT` (5 s). The agents
run on their own threads meanwhile.

`parse_head` also returns `authorization: string`, borrowed from the buffer. A
second `Authorization` header is `.Bad`. The scheme is compared as `Bearer `
exactly.

## 7. Shared owner: `odin/delegate/host`

Package `delegatehost`, Darwin. It owns running drones of one drone folder.

```odin
Host :: struct {
	fd:    i32,
	path:  string, // owned
	store: dstore.Store,
	a:     mem.Allocator,
	ready: bool,
}
Spec :: struct { // borrowed for the call of start
	text, executable, home, model, working_dir, topic: string, // working_dir "" makes work-ID
	agent:       delegate.Agent,
	access:      agentaccess.Access,
	deadline_ms: i64,
}
Outcome :: struct {
	state:  delegate.State,
	reason: string, // static
	answer: string, // owned, already cut to delegate.MAX_ANSWER_BYTES
	total:  int,
	stored: bool,   // false: the outcome could not be recorded
}
Slot :: struct {
	used:    bool,
	shared:  int,    // other drones that may write to the same folder
	outcome: Outcome,
	// private: turn, worker, lock, clocks
}
Start :: enum u8 {Not_Recorded, Failed, Started} // Failed: recorded and settled, never run
View :: struct {
	found, live: bool,
	state:       delegate.State,
	reason, answer: string, // owned
	total:       i64,
}

open_home :: proc(h: ^Host, home: string, a: mem.Allocator) -> dstore.Status // HOME/.noko/nokoapp/drones
open_root :: proc(h: ^Host, root: string, a: mem.Allocator) -> dstore.Status // ROOT/drones
close     :: proc(h: ^Host)
new_id    :: proc(buffer: ^[36]u8) -> string
start     :: proc(h: ^Host, slot: ^Slot, id: string, spec: Spec) -> Start
tick      :: proc(h: ^Host, slot: ^Slot, stop: bool) -> (finished: bool)
slot_id   :: proc(slot: ^Slot) -> string
slot_release :: proc(h: ^Host, slot: ^Slot)
inspect   :: proc(h: ^Host, id: string, out: ^View) -> dstore.Status
view_release :: proc(h: ^Host, v: ^View)
```

The behaviour is that of `delegate_darwin.odin`: `open_home` (lines 76-115),
`start_slot`, `tick_slot`, `settle` and `observe`, including the three settle
tries, the counters once a second and `cancel_requested`. These are the
differences:

* `start` also takes the run lock and inserts the row as `Starting`, in that
  order, before it launches. Lock or insert failure is `Not_Recorded`.
* `tick` moves the answer into `slot.outcome` and keeps the ID until
  `slot_release`. `used` becomes false at the end of the drone.
* `inspect` reports `found = false` with status `.Ok` for a missing row. Every
  other store failure is returned. An active row with a `Free` lock is settled as
  lost first. `Held` or `Failed` is `live = true`.
* It prints nothing and never calls `free_all`. Every procedure starts with
  `runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()`, so a caller that polls for half
  an hour does not grow and a caller's temporary strings survive.

**Ownership.** A `Slot` holds heap copies of all turn strings and the run lock.
Its address is given to the worker, so a slot never moves: research keeps one in
the frame of `run_drone`, mesh keeps an array in one heap object. The thread call
has the comment `// lifetime: the slot stays in place; tick joins the worker
before it frees the turn`. Only the calling thread uses SQLite. `stop`, `events`
and `done` of the turn are atomic, as in `delegateagent`. `close` requires that
no slot is in use.

## 8. Package boundaries and files

```
odin/cmd/noko/mesh_agent_darwin.odin   model default, current folder, messages
  odin/meshagent        options and Runner over delegatehost
    odin/meshserve      routes, task states, loop, mesh.sqlite; no agent
    odin/delegate/host  running drones
odin/researchcli ------> odin/delegate/host
```

| Package | Must import | Must not reach |
| --- | --- | --- |
| `odin/delegate/host` | `odin/delegate/store`, `odin/delegate/agent`, `odin/approot` | `odin/cmd`, `odin/meshserve`, `odin/researchcli` |
| `odin/meshagent` | `odin/meshserve`, `odin/delegate/host` | `odin/cmd`, `odin/meshcli`, `odin/researchcli` |
| `odin/meshserve`, `odin/meshcli` | as now, plus `odin/specialistcli` (JSON text) in `meshserve` | `odin/adapter`, `odin/flowrun`, `odin/delegate`, `vendor/miko` |
| `odin/research` | as now | as now |

`odin/meshagent` (package `meshagent`):

```odin
Request :: struct {launch: delegate.Launch_Request, max_drones: int}
claims :: proc(args: []string) -> bool                              // argv after `mesh`
parse  :: proc(args: []string) -> (req: Request, problem: string)   // argv after `serve`
State  :: struct {...}   // lock, host, slots [delegate.MAX_ACTIVE]delegatehost.Slot, request
create  :: proc(req: Request, a: mem.Allocator) -> ^State           // owned copies of the strings
destroy :: proc(s: ^State)
agent_host :: proc(s: ^State) -> meshserve.Agent_Host
```

`parse` walks the arguments once. It takes `--max-drones` out, refuses every name
outside the list in section 6 with `invalid mesh option`, puts a placeholder text
in front and lets `delegate.parse_send` decide the rest. So there is one grammar
for agents. `parse` replaces the placeholder with "".

`meshcli` gets one exported procedure and no change to existing ones:

```odin
process_agent_serve :: proc(host: serve.Agent_Host, token: string) -> int
```

It chooses the root exactly as `process_main` and `run_default` do and calls
`serve_cli` with the two environment options and the agent.

`odin/cmd/noko/main.odin` gets one added line, in front of the present
`os.exit(meshcli.process_main(args[2:]))`:

```odin
if meshagent.claims(args[2:]) { os.exit(mesh_agent_main(args[3:])) }
```

plus one import. The gate of `verify:mesh-local` refuses a changed line there, so
none is changed. The research line also stays as it is.

**Duplication to remove later.** `delegate_darwin.odin` keeps its private copy of
the slot code, because the `delegate` slice owns that file now. Moving it onto
`delegatehost` is a follow-up. The same holds for its `current_dir`,
`model_route` and usage texts.

**Gekko gaps.** None. The slice has no user interface.

## 9. Failure paths

| Failure | Result |
| --- | --- |
| Research: HOME missing, unsafe, or the store is foreign | `research drone execution is unavailable`, exit 1, no launch, thread unchanged |
| Research: the drone fails, is lost, is truncated or is cancelled with `noko drone cancel` | `research drone failed: …`, exit 1, thread unchanged |
| Research: Ctrl-C while a drone runs | the drone is stopped and settled `Cancelled`; `cancelled`, exit 1 |
| Research: killed | the drone row becomes `Unknown` at the next look; the request stays Pending and reads as stopped |
| Research: the thread changed meanwhile | the present conflict text; the drones stay listed |
| Mesh: killed after the claim, before the drone row | the task is pending again and runs once |
| Mesh: killed while the agent works | `Unknown`, `owner_lost`; not run again |
| Mesh: killed after the drone settled | the next server stores the same result once |
| Mesh: `mesh.sqlite` busy at the end | the drone keeps the answer; the next due pass repeats |
| Mesh: thread or launch path refused | the drone settles `FailedError`; so does the task |
| Any allocation in `start` | copies are made before the row is inserted; failure is `Not_Recorded` and frees all |

## 10. Lean and Quint

**Lean**, `odin/research/proofs/Research.lean`. The bound arithmetic now covers
more widths, so `successors` gets the cases 3 and 4 and
`successors_ordered_in_range` the hypothesis
`r.width = 1 ∨ r.width = 2 ∨ r.width = 3 ∨ r.width = 4`. Add guards for width 4
at `limit - 4` (admitted) and `limit - 3` (refused). `decide_round` and
`run_step` are finite tables. Unit tests cover every cell, so they get no proof.

**Quint**, `odin/research/research.qnt`: `stepAsk` draws the width from 1 to 4.
`overflowRun` also asks with width 4 at `Limit - 3`. The replay needs no change.

**Quint**, new `tests/research_mesh/meshrun.qnt`, module `meshrun`: one task, its
drone row and a server that can be killed between any two steps. State: `inp`
(op, event), `phase`, `drone` (`absent`, `live`, `settled`), `mine`, `up`,
`stopping`, `launches`, `results`, `ended` (first terminal cause) and
`lastRefused`. Actions: `admit`, `claim`, `handOff`, `launch`, `finishDrone`,
`cancelTask`, `reconcile`, `signalStop`, `held`, `releaseClaim`, `kill` (a live
drone whose server is gone is later observed as settled) and `restart`.

A server that saw a stop signal claims and hands over nothing. It looks at the
signal before each claim, before a launch and again after the topic check,
immediately before the task is given to the runner. That is the handoff: the
runner writes the drone row first, and what was handed off completes even when a
signal arrives later. A claim that the signal overtook before the handoff goes
back to `pending`; a task with a drone row never does.

Invariant `safe`:

* `launches <= 1`, and `launches == 1` implies the drone row was written;
* `results <= 1`, and `results == 1` implies `phase == "terminal"`;
* once `terminal`, `ended` never changes;
* a task that was launched never returns to `pending`.

Witnesses: `completedTest`, `killedBeforeRowTest`, `killedWhileLiveTest`,
`killedAfterSettleTest`, `cancelPendingTest`, `cancelRunningTest`, `stoppedTest`
and `stoppedAfterHandoffTest`. `stoppedKeepsHandoffTest` and
`stoppedBeforeHandoffTest` expect their last action to be disabled. The replay
in `tests/research_mesh/replay` makes every phase change with
`meshserve.run_step`, asks `meshserve.may_start` at each claim and handoff, and
compares the phase and the stop signal with the model.
`tests/research_mesh/reject_stopping.py` is its negative control: a trace with
a stale stop signal must be rejected on `stopping`.

## 11. Acceptance tests

Expected values come from this document or from the fixture's own text, never
from the code under test.

**Unit tests** (all new unless marked)

| Package | Test | Expectation |
| --- | --- | --- |
| `research` | `rounds_stop_at_three_turns_and_two_drones` | all of round -1..3 × drones -1..3 × both flags against a typed table |
| `research` | `batches_of_one_to_four_turns_keep_the_exact_bound` | widths 1..4: `max(i64) - w` admitted, one more refused; widths 0 and 5 refused |
| `researchstore` | `drone_turns_commit_between_question_and_answer` | roles `User, DroneRef, DroneRef, Bot`, sequence 0..3, both drone columns; with a pending question no second `User` |
| `researchstore` | `bad_drone_ids_write_nothing` | three IDs, or a non-UUID, is `.Invalid`; no thread exists |
| `researchcli` | `a_drone_request_is_not_an_answer` | blank markdown with a plan gives the plan; a blank plan is invalid; false with a plan is an answer |
| `researchcli` | `drone_output_is_redacted_before_it_is_cut` | 32760 bytes `x`, a space and `sk-abcdefgh12345678`: at most 32768 bytes, no `sk-`; a three-byte character over the edge is dropped whole |
| `delegatehost` | `a_refused_launch_is_recorded_and_settled` | an executable that does not exist: `Started` or `Failed`, then a row `FailedError`; the lock file is gone |
| `delegatehost` | `a_lost_owner_is_unknown` | a `Starting` row without a lock: `inspect` gives `Unknown`, `owner_lost` |
| `delegatehost` | `inspect_tells_absent_from_failure` | no row: `.Ok` and not found; a closed host: not `.Ok` |
| `meshserve` | `run_steps_follow_the_table` | all 16 cells of section 6 |
| `meshserve` | `bearer_is_required_once_and_exact` | missing, other scheme, prefix, longer, repeated header, right one; token lengths 31, 32, 256, 257 |
| `meshserve` | `tasks_run_once_and_settle_with_one_result` | fake Runner, real private store: one start, `terminal`, one `sub-result:` row equal to the literal JSON |
| `meshserve` | `a_crash_between_the_stores_never_launches_twice` | claimed row with views `Absent`, `Unknown`, `Live`, `Settled`: 1, 0, 0, 0 starts |
| `meshserve` | `cancel_follows_the_phase` | replies and outbox rows for pending, running, terminal and unknown tasks |
| `meshserve` | `capacity_refuses_without_a_row` | limit 1: second task 503 and no row, repeated first task 409, accepted again after the end |
| `meshserve` | `launch_runs_only_behind_the_injected_launcher` (changed) | 503 without an agent as now; with a fake Runner 200, 400, 502 and the dial and route replies |
| `meshagent` | `serve_options_reuse_the_send_rules` | required and refused options, `--topic` and `--detach` refused, `--max-drones` 0, 1, 4, 5, default 1 and full access |
| `meshagent` | `claims_only_the_agent_form` | `serve`, `serve now`, `serve --bogus x`, `serve --agent x`, `init --agent x` |

**Command checks**, `tests/research_mesh/check.py RUN_DIR SEED BINARY…`. It uses
private folders, loopback, and the offline `odin/flowrun/tests/claude_fixture.py`,
which selects its reply by the exact prompt. A drone's prompt is the plan alone.

| Case | Check |
| --- | --- |
| R1 | One drone, then an answer. stdout, `Drone:` line, `drone_refs`, and `show` roles agree; the drone was launched with `--permission-mode plan`; the second request holds the findings in `drone_outputs`; `noko drone status ID --output json` has the same text |
| R2 | A fixture that always asks for a drone: 3 answer turns, 2 drones, `research round limit exceeded`, no thread |
| R3 | A failing drone: the message, exit 1, one drone row, no thread |
| R4 | Ctrl-C while the drone waits: exit 1, row `Cancelled`, the fixture's process group is gone |
| R5 | A `drones` folder with mode 0755: unavailable, no drone launch, no thread |
| M1 | A task runs: 201, later `terminal`, `Completed`, the fixture's text, one result row whose SHA-256 Python computes |
| M2 | Without, with a wrong and with a repeated token: 401, 401, 400, and no launch |
| M3 | SIGKILL while the agent waits, then a new server: `Unknown`, `owner_lost`, still one launch |
| M4 | Pending tasks stored by a server without an agent run in order under one with an agent, never two at once |
| M5 | Cancel of a running task: `cancel_pending`, then `Cancelled`; its process group is gone |
| M6 | A second agent server: exit 1 and its message; the first still answers |
| M7 | SIGTERM with a running task: exit 0, task `Cancelled` |
| M8 | `NOKO_MESH_SERVE_MAX_REQUESTS=1`: one task is accepted, completed and stored before exit 0 |
| M9 | A missing token, a short token and a missing model each refuse without creating a file |

Waiting is always for a row, file or reply with a time limit, never a fixed time.

**Mutation controls**, `tests/research_mesh/mutations.py`, in the form of
`tests/delegate_agents/mutations.py` (private copy, anchor found exactly once,
the mutant compiles, the named label fails):

| Mutant | Killed by |
| --- | --- |
| X1 `decide_round` allows a third drone and a fourth turn | `rounds_stop_…`, R2 |
| X2 the drone gets `.Danger_Full_Access` | R1 |
| X3 the output is cut before it is redacted | `drone_output_is_redacted_…` |
| X4 `Live` is treated as `Absent` | `a_crash_between_…` |
| X5 the token check returns true | `bearer_is_required_…`, M2 |
| X6 `has_room` uses `<=` | `capacity_refuses_…` |

**Existing tests that change**

* `tests/research/check.py`: `SYSTEM_PROMPT`; the request fields become
  `question`, `snippets`, `drone_outputs`, with `[]` in one-turn cases; the case
  `dict(text="x", drone=True)` now expects `research round limit exceeded`. That
  case launches drones, so its launch count is compared only where it already is.
* `tests/research/gate.py`: the two new `research` tests in `UNIT_TESTS`.
* `tests/mesh_drone_ops/check.py`: `odin/specialistcli` in `STAGED`.
* No expectation in `cli_check.py` of either mesh suite changes. That is the
  control for B6.

## 12. Mise task

Add to `mise.toml` after `verify:delegate-agents`, and add
`"verify:research-mesh"` at the end of `[tasks.test] depends`:

```toml
[tasks."verify:research-mesh"]
description = "Verify research drones and mesh tasks run by an agent: boundaries, Quint replay, unit tests, the debug and speed CLIs with fixture agents over loopback, and mutation controls"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls", "build:noko-check"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
. scripts/check-modes.sh
d="$RAVEN_RUN_DIR"
suite=tests/research_mesh
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/delegate/host --require odin/delegate/store --require odin/delegate/agent --require odin/approot --forbid odin/cmd --forbid odin/meshserve --forbid odin/researchcli
python -B "$deps" odin/meshagent --require odin/meshserve --require odin/delegate/host --forbid odin/cmd --forbid odin/meshcli --forbid odin/researchcli
python -B "$deps" odin/meshserve --require odin/meshstore --forbid odin/delegate --forbid odin/adapter --forbid odin/flowrun --forbid odin/cmd --forbid vendor/miko
python -B "$deps" odin/meshcli --require odin/meshserve --forbid odin/delegate --forbid odin/adapter --forbid odin/flowrun --forbid odin/cmd --forbid vendor/miko
python -B "$deps" odin/researchcli --require odin/delegate/host --forbid odin/cmd
proof=odin/research/proofs/Research.lean
if grep -nwE 'sorry|admit|native_decide|^axiom' "$proof"; then echo "proof hole or new axiom"; exit 1; fi
.raven/raven lean prove "$proof"
model="$suite/meshrun.qnt"
.raven/raven quint check "$model"
quint run "$model" --main=meshrun --invariant=safe --max-samples=5000 --max-steps=14 --seed=12345 --backend rust --verbosity=1
mkdir "$d/traces"
quint test "$model" --main=meshrun --match='Test$' --backend rust --seed=12345 --out-itf "$d/traces/{test}.itf.json"
odin build "$suite/replay" $check_plain -vet -out:"$d/replay"
for witness in completed killedBeforeRow killedWhileLive killedAfterSettle cancelPending cancelRunning; do
  test -s "$d/traces/${witness}Test.itf.json"
  "$d/replay" "$d/traces/${witness}Test.itf.json"
done
for mode in $check_modes; do
  mkdir "$d/$mode"
  while read -r package count names; do
    name="$(echo "$package" | tr / -)"
    out=$(odin test "odin/$package" -vet -o:"$mode" -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES="$names" -out:"$d/$mode/$name-tests" </dev/null 2>&1) || { echo "$out"; exit 1; }
    echo "$out"
    echo "$out" | grep -Eq "Finished $count tests"
  done <<'ROWS'
research 2 research.rounds_stop_at_three_turns_and_two_drones,research.batches_of_one_to_four_turns_keep_the_exact_bound
research/store 2 researchstore.drone_turns_commit_between_question_and_answer,researchstore.bad_drone_ids_write_nothing
researchcli 2 researchcli.a_drone_request_is_not_an_answer,researchcli.drone_output_is_redacted_before_it_is_cut
delegate/host 3 delegatehost.a_refused_launch_is_recorded_and_settled,delegatehost.a_lost_owner_is_unknown,delegatehost.inspect_tells_absent_from_failure
meshserve 7 meshserve.run_steps_follow_the_table,meshserve.bearer_is_required_once_and_exact,meshserve.tasks_run_once_and_settle_with_one_result,meshserve.a_crash_between_the_stores_never_launches_twice,meshserve.cancel_follows_the_phase,meshserve.capacity_refuses_without_a_row,meshserve.launch_runs_only_behind_the_injected_launcher
meshagent 2 meshagent.serve_options_reuse_the_send_rules,meshagent.claims_only_the_agent_form
ROWS
done
odin build tests/research/seed $check_plain -vet -out:"$d/seed"
packages=main,delegatehost,meshagent,meshserve,meshcli,research,researchcli,researchstore
odin build odin/cmd/noko -vet -vet-packages:$packages -debug -out:"$d/noko-debug"
if [ -n "$check_release" ]; then
  python -IB scripts/noko_artifact.py build -- odin build odin/cmd/noko -vet -vet-packages:$packages -o:speed -out:"$d/noko-speed"
fi
python -B "$suite/check.py" "$d/cli" "$d/seed" "$d/noko-debug" "${check_release:+$d/noko-speed}"
python -B "$suite/mutations.py" "$d/mutations" "$d/seed"
'''
```

## 13. Instructions for the implementation

Read the safety `SKILL.md` and `GUIDE.md` sections 1 to 5 first. After each step
run `odin check PACKAGE -vet -no-entry-point`. Do not build or run anything.

1. `odin/research`: the constants, `Round`, `decide_round` and the width range.
   Add the two tests to `research_test.odin`. Update `Research.lean` and
   `research.qnt` as section 10 says.
2. `odin/research/store`: `Ask_Commit.drones` and `commit_ask`. New
   `store_darwin_test.odin` with a private temporary folder made as in
   `odin/delegate/store/store_darwin_test.odin`, `fixture`. Read `open_conn` in
   `sqlite_darwin.odin` for the folder rules it checks.
3. `odin/delegate/host/host_darwin.odin` and its test. Start from the named
   procedures of `delegate_darwin.odin`. Make every string copy with a checked
   error before the insert. For `open_root`, open the root with `DIRECTORY`,
   `NOFOLLOW`, `CLOEXEC` and check `approot.component_private`; share the rest
   with `open_home`. `new_id` sets `context.random_generator` from `core:crypto`
   and uses `uuid.generate_v7` with the buffer form of `uuid.to_string`.
4. `odin/researchcli`: `rounds_darwin.odin`, then `decode_answer`, `run_agent`,
   `SYSTEM_PROMPT` and `ask`. `run_agent` keeps its one turn; the loop is in
   `answer_rounds`. Free the `Answer`, the plan and the trail on every path. Add
   `rounds_darwin_test.odin`.
5. `odin/meshserve`: `run.odin`, `runner.odin`; `authorization` in `Head`; in
   `store_darwin.odin` the table, `sqlite3_changes`, `sqlite3_column_text`,
   `sqlite3_column_bytes` and these procedures, each one transaction:
   * `admit_task` with an extra `max_drones: int` (0: no limit) and a result that
     separates created, duplicate and full. The duplicate is checked first.
   * `claim_oldest(root, drone_id, now)`, `claim_task(root, task_id, drone_id,
     now)`, `unsettled(root)`, `task_get(root, id)`, `cancel_task(root, id, now)`,
     `not_launched(root, id, target, now)` and `settle_task(root, id, target,
     Run_Result, now)`.
   * Each reads the phase, asks `run_step`, updates with
     `WHERE task_id=? AND status=?` and requires one changed row, else it rolls
     back and reports that nothing changed. Outbox and `sub_runs` rows go in the
     same transaction. `not_launched` queues a `Cancelled` result only when the
     task was `cancelling`.
   * Returned strings use the temporary allocator and are valid for the pass.
6. `odin/meshserve`: `agent_loop_darwin.odin` with `agent_pass` and the launch of
   one task, used by the pass and by `/sub/launch`. Then the routes, the 401
   reason phrase, `Options` and `serve_loop`. Check the token in `serve_one`
   before `respond`. Write JSON strings with `specialistcli.write_string`. Keep
   the code path without an agent byte for byte. Hash with `core:crypto/hash`.
   Update the launcher test and add the other six.
7. `odin/meshcli`: `process_agent_serve` in a new file `agent_darwin.odin`, and
   the two lines of `USAGE` for the agent form.
8. `odin/meshagent`: `parse.odin`, `runner_darwin.odin`, tests. `State` is one
   heap object, because workers hold pointers to its slots. `open` opens the
   host, then takes `mesh.lock` with `keep = true`; it undoes the first when the
   second fails. `tick` frees finished slots with `slot_release`. `cancel` marks
   the slot of that drone, and `tick` passes the mark as `stop`. `inspect` maps a
   store failure to `.Unknown`, a missing row to `.Absent`. `close` ticks with
   `stop = true` until no slot is used, then releases lock and host. When a slot
   reports `shared > 0`, print the warning text of `noko send`.
9. `odin/cmd/noko/mesh_agent_darwin.odin` with `mesh_agent_main`: SIGPIPE, parse,
   model (`mc.model_ok` for a given one, else `configured_model`), token, current
   folder, `delegateagent.check`, then `meshcli.process_agent_serve`. Add the
   import and the one line to `main.odin`.
10. `tests/research_mesh`: `meshrun.qnt`, `replay/main.odin`, `check.py`,
    `mutations.py`. For R1 take the first request text from an ordinary answer to
    the same question, put the findings into its `drone_outputs`, and use that
    text as the rule of the second turn. Give the fixture the interpreter header
    of `tests/delegate_agents/check.py`, `Agent`, since the path may have spaces.
    Reuse the folders of `tests/research/check.py`, `Env`.
11. Update the existing tests listed in section 11, then `mise.toml`.
12. In `docs/migration/noko-research-threads.md`, line 126 lists supervised
    read-only drones and drone requests as unsupported. Remove them from that
    list and point to this document. Set the status line here.
13. Run the whole type check and the safety check. Repair or explain every
    finding. Write `implementation.md` in the notes folder: every test, model and
    proof as NOT RUN, and what most likely needs attention in the build phase.

## 14. Left open on purpose

* Tailnet federation: dialling, handshake, delivery of the outbox, and with it
  `attempt_id` above 1, epochs and redispatch. Results wait in the outbox.
* Telemetry, quota and capability files of a sub node (`SubTelemetry`,
  `SubscriptionQuotaProbe`, `capabilities.toml` in `src/composition/mesh.rs`).
* Workflow bundles, workspaces and patches for mesh tasks. One text, one turn.
* Questions from a running mesh agent to the main node (`DroneAnswer`). N05
  agents ask nothing.
* Other agents than Claude Code for research. The host binding names a Claude
  launcher.
* An answer turn cannot see how many drones are left, except for the limit named
  in its instructions. As in Rust, one more request loses the work of the round.
* The process list of the same user can show `NOKO_MESH_LOCAL_TOKEN`. Such a user
  can already start agents.
* Moving `noko send` onto `odin/delegate/host` (section 8).
