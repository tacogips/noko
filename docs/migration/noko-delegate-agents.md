# `noko send` and `noko drone` run a real agent

Slice `noko-delegate-agents`, base commit `87ed07e`. Status: implemented with
fixture agents; section 15 records what was built, where it differs from the
design and what stays unverified. Sections 1 and 2 describe the base commit and
the intended journey.

Revision 1, after the design review: the finding on lock reuse was checked
against `odin/specialisthost/lifecycle_darwin.odin:57-77` and is correct in both
parts. Section 9 now has its own locks and an ownership rule for polling loops.
Sections 7, 11, 12 and 13 follow from that. No finding was rejected.

Audit item: N05, row 35 of the remaining-work list. The Rust reference is
`3c7ee38`, read through `git show`.

## 1. Verified gap

| Fact | Where |
| --- | --- |
| The runner behind `send`, `drone` and `specialist run` compiles a fixed plan with one literal node. The answer is the input text | `odin/cmd/noko/specialist.odin:43-60` |
| It is passed to all three commands | `odin/cmd/noko/main.odin:454`, `:474`, `:478` |
| The signed run executes while the topic and board locks are held, and its output must equal a payload signed beforehand, else `.Bad_Evidence` | `odin/workboard/store/delegation_darwin.odin`, `run_delegation` |
| `send` holds one exclusive host lock for the whole run, so two sends cannot overlap | `odin/sendcli/run_darwin.odin`, `execute` |
| `send` without `--host` is a usage error | `odin/sendcli/parse.odin`, `sendcli_test.odin`, `tests/instruction/check.py:258` |
| `drone list` without `--store` is a usage error | `tests/topicdelegation/check.py:589` |
| Help says providers and models are not supported | `odin/workcli/delegation.odin:306` |
| The workflow dispatch caps an answer at 4096 bytes. A longer one fails without text | `odin/flowrun/dispatch_darwin.odin`, `run_grant_step`, `max_result_bytes` |

Two consequences decide the design:

* A signed envelope fixes the answer before the run. It cannot carry an answer
  that is not known yet. The signed forms therefore stay as they are, and the
  agent forms are new and unsigned, with the Rust grammar.
* `flowrun.run_grant_step` cannot be the launch call, because of its answer cap.
  flowrun belongs to another slice. The new code calls the same
  `adapter.run_*_step` procedures that flowrun calls. It adds no adapter.

What Rust did and did not do:

* Rust refused live structured drone turns ("read-only drone sandbox enforcement
  is unavailable", `src/composition/drones/turn.rs`) unless a mock was given.
  Lifecycle, output and exit codes come from Rust. The launch comes from Noko.
* Rust `--detach` needs a running persistent host and otherwise fails with
  `detach requires a persistent host` (`src/commands/send.rs`).

## 2. User journey

```
$ cd ~/project
$ noko send "Fix the failing test" --authorize-launch \
    --agent claude-code --executable /opt/bin/claude --home /Users/me/agents/claude
Drone: 019b5f0e-…                      (stderr)
Progress: Starting                     (stderr)
Progress: Running                      (stderr)
The test failed because …              (stdout)
```

The model comes from `--model`, else from the stored default
(`configured_model`). With neither, the command prints the existing "needs a
model" message and exits 2. No model name appears in the code. Access is
`danger-full-access` unless `--access` says otherwise.

Not waiting:

```
$ noko send --serve                in a second terminal: the host, a foreground command
$ noko send "…" … --detach         prints the receipt and returns
$ noko drone status ID --follow    shows progress, then the answer
$ noko drone cancel ID
```

`--serve` is a normal foreground process. Noko never puts itself in the
background.

## 3. Command grammar

```
noko send TEXT --authorize-launch --agent PROFILE --executable EXE [--home DIR]
     [--model MODEL] [--access LEVEL] [--working-dir DIR] [--topic SLUG]
     [--deadline-ms N] [--local] [--detach] [--output text|json|jsonl]
noko send --serve [--once]
noko drone list [--topic SLUG] [--status STATUS] [--output text|json]
noko drone status ID [--follow] [--output text|json]
noko drone cancel ID [--output text|json]
```

* `PROFILE` is `claude-code`, `codex`, `antigravity`, `cursor`, `pi-rpc`,
  `cursor-acp`, `kiro-acp`, `opencode-acp` or `muse-acp`. These are the
  `modelconfig.route_name` spellings of every route with a local launcher.
  `openai`, `anthropic`, `gemini`, `openrouter` and `cursor-api` are refused
  with exit 2: an HTTP turn runs no tools, so it is not an agent that can take a
  task.
* `LEVEL` is `read-only`, `workspace-write` or `danger-full-access`, parsed by
  `agentaccess.resolve`.
* `--home` is required for `claude-code` and `codex` and refused elsewhere.
* `STATUS` is Rust's list plus `truncated` and `unknown`. `waiting`, `stalled`
  and `disconnected` are accepted and match nothing. `queued` also matches
  `Starting`, as in Rust.
* `TEXT` is the first argument and does not start with `-`. It must pass
  `adapter.prompt_valid` (UTF-8, no NUL, not blank, at most 1 MiB).
* `--deadline-ms` is 1 to 86399000, default 1800000.
* `--topic` accepts `slug` or `topic:slug`. The default is `topic:general`.
* An option given twice is a usage error. `--once` needs `--serve`.

**Which form is used.** One pure function decides per group. No signed command
changes its bytes or exit code.

| Input | Goes to |
| --- | --- |
| `send` with exactly one argument, `--help` or `-h` | `sendcli` (its help gains the new lines) |
| `send` with an argument equal to `--host`, `--resume` or `--status` | `sendcli`, unchanged |
| any other `send` | new code |
| `drone list`, `status` or `cancel` with neither `--store` nor `--topics`, and not `--help`/`-h` | new code |
| any other `drone` | `workcli`, unchanged |

`noko send x` still exits 2 with empty stdout, now because
`--authorize-launch` and an agent are missing. `noko drone list` with no options
changes from a usage error to an empty list. That is the one existing assertion
that must change (section 11).

Refused with exit 1 before any write, and named in the message: `--node`,
`--workflow` and `--after`. See section 14.

## 4. Invariants

1. **Record first.** The row is committed in state `Starting` before any child
   process, scratch folder or agent home exists.
2. **One launch.** A drone goes `Queued -> Starting` at most once. No transition
   leads back to `Queued` or `Starting`. Only the process that made that
   transition may call the launcher, and it calls it once.
3. **One settlement.** Settling is one conditional update that requires state
   `Starting` or `Running`. State, reason, answer, true length and usage are
   written in the same transaction. A terminal row never changes.
4. **A lost owner is not a retry.** An active row whose run lock is free becomes
   `Unknown` with reason `owner_lost`. Nothing launches it again. The user sends
   a new request if they want one.
5. **Truncated is not completed.** An answer over the limit has its own terminal
   state. No output calls it completed, and the exit code is 1.
6. **Cancel ends the group.** Cancel reaches the adapter's cancel poll, and Miko
   ends the process group. The row becomes `Cancelled` only after the adapter
   returned without a cleanup failure.
7. **Drones are independent.** Each has its own row, lock, thread and scratch
   folder. No lock is held across a turn except the drone's own.
8. **Refusals cost nothing.** Grammar, model, access and path refusals happen
   before a row is written.

## 5. States

Names shown to the user follow Rust's `{:?}` spelling.

| State | Terminal | Meaning |
| --- | --- | --- |
| `Queued` | no | stored for a host, never launched |
| `Starting` | no | claimed, the launch may have happened |
| `Running` | no | the first agent event arrived |
| `Completed` | yes | whole answer stored |
| `Truncated` | yes | the agent finished, only the first part is stored |
| `FailedError` | yes | the agent failed and no work is in doubt |
| `Cancelled` | yes | cancelled; work done before that is not undone |
| `Unknown` | yes | Noko cannot say what the agent did |

| From | Event | To |
| --- | --- | --- |
| `Queued` | `Claim` | `Starting` |
| `Queued` | `Withdraw` | `Cancelled` |
| `Starting` | `First_Event` | `Running` |
| `Starting`, `Running` | `Settle(result)` | the result's state |
| `Starting`, `Running` | `Owner_Lost` | `Unknown` |

Every other pair is refused and leaves the state unchanged. A cancel request on
an active drone sets the `cancel_requested` column. It is not a state.

**Result of a turn.** First match decides. It repeats the success rule of
flowrun's private `map_outcome` and adds the doubt rule.

| Adapter outcome | State | `reason` |
| --- | --- | --- |
| `cleanup_failed` | `Unknown` | `cleanup_failed` |
| reason `None`, evidence is `ALL_EVIDENCE`, answer at most the limit | `Completed` | empty |
| the same, longer answer | `Truncated` | `answer_truncated` |
| reason `Cancelled` | `Cancelled` | `cancelled` |
| `unknown_outcome`, or reason `None` without full evidence | `Unknown` | `outcome_unknown` |
| anything else | `FailedError` | the adapter reason in snake case |

* A cancel that arrives after the agent finished does not discard the answer.
* An agent that ran a tool and then failed is `Unknown`, because the adapter
  marks it so (`odin/adapter/run.odin`, end of `build_outcome`).
* `Timed_Out` with `unknown_outcome` is `Unknown`. The stored `detail` column
  keeps the adapter reason, so the user still sees `timed_out`.

## 6. Answer limit

* `MAX_ANSWER_BYTES` is 1048576. Rust kept 64 MiB and refused more
  (`output_ref.rs`). A drone answer is text for a person or a script, and it
  lives in one SQLite row.
* The adapter is asked for up to its maximum: `max_result_bytes` 33554432 and
  `max_stream_bytes` 67108864.
* `cut_answer(text, limit)` returns the longest prefix of at most `limit` bytes
  that does not split a UTF-8 character. For valid UTF-8 the result has at least
  `limit - 3` bytes when the text is longer than the limit.
* The row stores the prefix and the true length.
* An answer above the adapter's own limits has no text at all. It ends as
  `FailedError` or `Unknown` with detail `output_exceeded`. A single Claude Code
  frame is limited to 8 MiB, so that route can fail earlier with a protocol
  error. Neither is reported as completed.

## 7. Package boundaries and API

```
odin/cmd/noko/delegate_darwin.odin   HOME, signals, model default, loops, printing
odin/cmd/noko/delegate_serve_darwin.odin   the `send --serve` host loop
  odin/delegate          pure: grammar, states, decisions, cut, overlap, rendering
  odin/delegate/store    Darwin: one private SQLite file
  odin/delegate/agent    Darwin: one adapter turn
```

`sendcli` and `workcli` gain help text only. They do not import the new packages,
so their existing forbidden dependencies hold.

### `odin/delegate`

May import `core`, `odin/agentaccess`, `odin/workboard` (topic names) and
`odin/specialistcli` (`write_string`, the JSON text writer). Not the adapter,
flowrun, cmd or vendor.

```odin
MAX_ANSWER_BYTES :: 1_048_576
DEFAULT_DEADLINE_MS :: 1_800_000
MAX_DEADLINE_MS :: 86_399_000
MAX_ACTIVE :: 4

State  :: enum u8 {Queued, Starting, Running, Completed, Truncated, Failed_Error, Cancelled, Unknown}
Event  :: enum u8 {Claim, Withdraw, First_Event, Settle, Owner_Lost}
Agent  :: enum u8 {Claude_Code, Codex, Antigravity, Cursor, Pi_Rpc, Cursor_Acp, Kiro_Acp, OpenCode_Acp, Muse_Acp}
Format :: enum u8 {Text, Json, Jsonl}

// The facts of a finished turn, copied from adapter.Step_Outcome.
Turn_Facts :: struct {
	succeeded, full_evidence, cancelled, unknown_outcome, cleanup_failed: bool,
	answer_bytes: int,
}

terminal   :: proc "contextless" (s: State) -> bool
step       :: proc "contextless" (s: State, e: Event, result: State) -> (next: State, ok: bool)
result_of  :: proc "contextless" (f: Turn_Facts) -> State
cut_answer :: proc "contextless" (text: string, limit: int) -> (kept: string, truncated: bool)
overlaps   :: proc "contextless" (a, b: string) -> bool   // equal, or one inside the other
state_name :: proc "contextless" (s: State) -> string
agent_name :: proc "contextless" (a: Agent) -> string
agent_parse :: proc "contextless" (text: string) -> (Agent, bool)
exit_of    :: proc "contextless" (s: State) -> int        // 0 only for Completed

Launch_Request :: struct {
	text, executable, home, model, working_dir: string,
	agent:       Agent,
	access:      agentaccess.Access,
	topic:       string,   // canonical topic:slug
	deadline_ms: u64,
	detach:      bool,
	format:      Format,
}
Command :: union {Launch_Request, Serve_Request, List_Request, Status_Request, Cancel_Request}
Usage :: enum u8 {None, Invalid, Authorize_Required, Agent_Required, Unsupported_Agent, Home_Required, Home_Refused}
Unsupported :: enum u8 {None, Node, Workflow, After}

send_is_delegate  :: proc(args: []string) -> bool
drone_is_delegate :: proc(args: []string) -> bool
parse_send  :: proc(args: []string) -> (Command, Usage, Unsupported)
parse_drone :: proc(args: []string) -> (Command, Usage)
```

`step` ignores `result` unless the event is `Settle`, and refuses a `result`
that is not `Completed`, `Truncated`, `Failed_Error`, `Cancelled` or `Unknown`.
Renderers take a `^strings.Builder` and a `Record`. They do no IO.

### `odin/delegate/store`

May import `odin/delegate`, `core` and Hako's SQLite archive, bound as in
`odin/specialisthost/sqlite_darwin.odin`. Not the adapter, flowrun or cmd.

```odin
Status :: enum {Ok, Absent, Unsafe, Foreign, Busy, Io, Not_Found, Stale}
Access :: enum {Read, Write, Create}
Record :: struct {
	id, topic, working_dir, model, reason, detail, usage: string,
	created_at, updated_at: string,
	agent: delegate.Agent, access: agentaccess.Access, state: delegate.State,
	cancel_requested: bool,
	events, elapsed_ms, answer_total, started_ms, deadline_ms: i64,
}
Launch :: struct {text, executable, home: string}   // read only by the owner

open     :: proc(dir_fd: i32, dir_path: string, access: Access) -> (Store, Status)
close    :: proc(s: ^Store)
insert   :: proc(s: ^Store, r: Record, l: Launch, state: delegate.State) -> (shared: []string, status: Status)
claim    :: proc(s: ^Store, id: string, now_ms: i64) -> (Record, Launch, Status)
progress :: proc(s: ^Store, id: string, events, elapsed_ms: i64) -> Status
settle   :: proc(s: ^Store, id: string, result: delegate.State, reason, detail, usage, answer: string, total: i64) -> Status
lost     :: proc(s: ^Store, id: string) -> Status
withdraw :: proc(s: ^Store, id, reason: string) -> Status
request_cancel :: proc(s: ^Store, id: string) -> (delegate.State, Status)
get      :: proc(s: ^Store, id: string) -> (Record, Status)
answer   :: proc(s: ^Store, id: string) -> (string, Status)
list     :: proc(s: ^Store, topic: string) -> ([]Record, Status)
active   :: proc(s: ^Store) -> ([]string, Status)
oldest_queued :: proc(s: ^Store) -> (id: string, status: Status)

// Lock files in the store folder. Section 9 has the rules.
HOST_LOCK :: "host.lock"
Lock_State :: enum u8 {Free, Held, Failed}
Lock :: struct {
	fd:     i32,
	dir_fd: i32,        // borrowed, open for as long as the lock
	name:   [64]u8,     // NUL-terminated leaf, inside the struct
	keep:   bool,       // leave the file on release
	held:   bool,
}

run_lock_name :: proc(buffer: ^[64]u8, id: string) -> (name: string, ok: bool)   // run-ID.lock
lock_probe    :: proc(dir_fd: i32, name: string) -> Lock_State                   // changes nothing
lock_acquire  :: proc(l: ^Lock, dir_fd: i32, name: string, keep: bool) -> Lock_State // Free means acquired
lock_release  :: proc(l: ^Lock)
```

Returned data lives in `context.temp_allocator`, so it is valid only until the
caller's next `free_all`. A `Lock` holds no allocated memory. Every write uses
`BEGIN IMMEDIATE`, reads the state, asks `delegate.step`, updates with
`WHERE id=? AND state=?` and requires one changed row, else `Stale`.

One table `drones`, `application_id` 1313752132, `user_version` 1. Any other
identity is `Foreign` and is never repaired. The answer is a BLOB bound with its
length. `busy_timeout` is 2000 ms.

### `odin/delegate/agent`

May import `odin/delegate`, `odin/adapter`, `odin/flowrun` (only `create_child`,
`remove_child`, `miko_access`), `odin/agentusage` and `vendor/miko/agent`. Not
the store or cmd.

```odin
Turn :: struct {
	id, text, executable, home, model, working_dir, scratch: string,   // owned by the Slot
	agent: delegate.Agent, level: agentaccess.Level, deadline_ms: u64,
	stop:   bool,   // atomic, set by the coordinator
	events: u64,    // atomic, counted by the event sink
	done:   bool,   // atomic, stored last by the worker
	result: Result,
}
Result :: struct {
	facts:  delegate.Turn_Facts,
	answer: string,     // whole text, owned, "" unless succeeded
	reason: string,     // static snake case name
	usage:  string,     // owned rendered line, "" when unavailable
}
Check :: enum u8 {Ok, Access_Unsupported, Executable, Working_Dir, Home}

check   :: proc(agent: delegate.Agent, level: agentaccess.Level, executable, working_dir, home: string) -> Check
run     :: proc(t: ^Turn, a: mem.Allocator)          // blocking, one adapter call
release :: proc(r: ^Result, a: mem.Allocator)
```

## 8. Launch rules per agent

All paths are absolute, canonical (`realpath` equals the text) and stored that
way. The rules are those of the existing routes. None is relaxed.

| Agent | Call | Working folder | Home and scratch |
| --- | --- | --- | --- |
| `claude-code` | `authorize`, `run_claude_step` | any existing folder, default the current one | `--home` is used as given, as in `ai run` |
| `codex` | `authorize`, `run_codex_step`, `trusted_profile`, effort Medium | owned by the user with mode 0700 | `--home` is a 0700 folder inside the working folder. A fresh child of it is `HOME` and `CODEX_HOME` |
| `antigravity` | `authorize_antigravity`, `run_antigravity_step`; the file name is `agy` | owned, 0700 | fresh scratch folder |
| `pi-rpc` and the four ACP profiles | `authorize_protocol`, `run_protocol_step` | empty and 0700 | fresh scratch folder |
| `cursor` | `authorize_cursor`, `run_cursor_step`, `trusted_profile` | empty and 0700 | fresh scratch folder with `home` and `tmp` |

* Without `--working-dir`, the last two rows get a new folder `work-ID` in the
  drone store. It is kept, because the agent's files are in it, and its path is
  printed. The first three use the current folder.
* Scratch folders are `scratch-ID` in the drone store, made with
  `flowrun.create_child` and removed with `flowrun.remove_child` after the turn
  unless cleanup failed. The Codex child is made and removed the same way.
* Environment and step fields are copied from `run_grant_step` for the same
  route: `permission = .Node_Access`, `access = flowrun.miko_access(level)`,
  `tools = .NoTools`, then `adapter.authorize_access`. Claude Code gets `HOME`
  and `PATH=/usr/bin:/bin`.
* `check` calls `adapter.access_supported` first. The message is
  `noko: send: access_unsupported route=pi-rpc agentSandbox=workspace-write`,
  exit 1, as workflows report it.
* `check` runs before the row is written. The `validate_*_paths` procedures need
  the fresh folders, so `run` calls them again right before the launch. A failure
  there settles as `FailedError` with reason `launch_paths_refused`.
* Usage goes through `agentusage.vendor_provider`, `bind`, `init`,
  `settle_success` and `render`, as in `aicli.settle`. If it does not apply, the
  answer is kept and usage is empty. It is never estimated.

**Honest limit.** Only Claude Code works in an ordinary project folder. Codex and
Antigravity need a 0700 folder, and Codex starts with an empty home, so a real
Codex login is not available to it. Pi, the ACP profiles and Cursor work only in
an empty folder. Those are adapter rules of the current routes.

## 9. Ownership and failure paths

Store folder: `HOME/.noko/nokoapp/drones`, mode 0700. `approot.open(home, .App,
create)` walks to `nokoapp`. The command then opens or creates `drones` below
that descriptor with `mkdirat` and checks its
`fstat` facts with `approot.component_private`.
Reads create nothing: a missing store is an empty list or "drone not found".

**Locks.** `odin/delegate/store` has its own small lock helper, on the same
folder descriptor as the database. `specialisthost.hold_run` and `release_run`
are not used, for three reasons. Their path lives in `context.temp_allocator`,
which a polling loop resets. They report a missing file, an error and a held lock
as the same `false`. Asking whether a lock is held would take it exclusively,
create the file and remove it, so two askers would see each other as an owner.

| Procedure | Rule |
| --- | --- |
| `lock_probe` | `openat` with `RDONLY`, `NOFOLLOW`, `CLOEXEC`, `NONBLOCK`, never `CREAT`. `ENOENT` is `Free`. The file must be regular and owned by the user, else `Failed`. Its link count is not checked, because the owner may be removing it. `flock(LOCK_SH \| LOCK_NB)`: success is `Free`, `EWOULDBLOCK` is `Held`, anything else is `Failed`. Closes the descriptor. Never creates, writes or removes a file |
| `lock_acquire` | `openat` with `RDWR`, `CREAT`, `NOFOLLOW`, `CLOEXEC`, `NONBLOCK`, mode 0600, the same file checks, then `flock(LOCK_EX \| LOCK_NB)`. Then `fstat` and `fstatat` (no symlink follow) must name the same file, because the last holder may have removed it. `EWOULDBLOCK` or a removed file: close, wait 5 ms, open again, at most 40 attempts (about 200 ms), then `Held`. Any other error is `Failed` |
| `lock_release` | removes the file unless `keep`, then closes the descriptor, in that order. Does nothing if not held |

* All calls repeat on `EINTR`. A name that does not fit in `Lock.name` is
  `Failed`.
* The attempts are needed because a shared probe blocks an exclusive lock for the
  moment it lasts. Two probes never block each other.
* `host.lock` is taken with `keep = true` and is never removed. Only `--serve`
  takes it. `send`, `--detach` and waiting senders only probe it.
* `run-ID.lock` is taken with `keep = false`, by the owner, or by an observer
  that is about to settle a lost drone. `list`, `status` and `cancel` probe it
  first.
* `Failed` is never read as `Free`. For a drone, the row stays as it is and is not
  settled as lost. For the host lock, the command exits 1 with
  `drone store unavailable` and does not launch or queue.
* A missing store folder means that no host runs. `send --detach` then prints
  `detach requires a persistent host` and creates nothing.

The kernel drops a lock when the process dies. Miko closes other descriptors in
children (`CLOEXEC_DEFAULT`), so an agent cannot keep a dead owner's lock alive.

**Memory in polling loops.** The direct send, waiting sends, `--follow`, the
cancel wait and `--serve` call `free_all(context.temp_allocator)` once at the end
of every pass. Without that, `--serve` would grow without limit.

* Nothing from the temporary allocator is kept across a pass. What `claim`, `get`
  and `active` return is used within the pass or copied.
* Each `Slot` owns heap copies of all `Turn` strings, made before its worker
  starts and freed after the join and the settlement. Its `Lock` is a value in the
  slot. Slots are not moved while their worker runs, since the worker holds a
  pointer to `Turn`.
* Strings needed after the loop (ID, paths, resolved model) are heap copies too.
  `configured_model` gets `context.allocator`.
* The worker is started without an `init_context`, so it has its own temporary
  allocator. The `Result` uses the heap allocator given to `agent.run`.

**Waiting, no host.** The sender owns the drone.
1. Parse, resolve model and access, run `check`.
2. Make the ID (UUID version 7, as in Rust) and take its run lock.
3. Insert as `Starting`. Print the ID and any warning.
4. Arm signals and start one worker thread running `agent.run`.
5. Every 100 ms: read the cancel column, read the signal flag, write progress if
   it changed (at most once a second). The first event moves the row to `Running`.
6. Join the worker, settle, release the lock, print, exit.

**Which way.** `lock_probe(HOST_LOCK)` decides once per send: `Free` means the
sender owns the drone, `Held` means a host is running. `--local` skips the probe.

**Waiting, host running.** Insert as `Queued` and poll. If the probe of the host
lock says `Free` and the row is still `Queued`, withdraw it with reason
`host_stopped`, exit 1.

**`--detach`.** Needs a running host, else exit 1 with
`detach requires a persistent host` and no row. Inserts `Queued`, prints the
receipt, exits 0.

**`--serve`.** Holds `host.lock` through `lock_acquire`. If that is `Held` after
all attempts, a second host exits 1 with `a send host is already running`. Each pass settles lost drones, then claims
queued ones, oldest first, while fewer than 4 are active. For each: take the run
lock, `claim`, copy the request into the slot, start a worker. If the run lock is
not acquired, the row stays `Queued` for the next pass. Only the main thread uses SQLite. A signal stops
claiming, cancels active turns, settles them and exits 0. Queued drones stay
queued; they were never launched. `--once` exits when nothing is queued or active.

| Failure | Result |
| --- | --- |
| Insert fails | no launch, exit 1 |
| Owner is killed in `Starting` or `Running` | the next `list`, `status`, `cancel`, `send` or `--serve` finds the lock free and settles `Unknown`, `owner_lost` |
| Owner is killed before a claim | the row stays `Queued`; it was never launched |
| Two hosts or observers race | the lock and the conditional update let one win; the other sees `Stale` and reads again |
| Settle fails | three tries 200 ms apart, then `noko: send: drone ID: the outcome could not be recorded`, exit 1. The row later becomes `Unknown`. The answer is not printed as completed |
| Thread cannot start | settle `FailedError`, `thread_unavailable` |
| Cancel of a queued drone | `Cancelled` at once, no launch |
| Cancel of an active drone | sets the column, waits up to 15 s for a terminal state |

`list` and `status` open the store read-only and probe the run lock of each active
row, which changes nothing on disk. Only when the probe says `Free` do they reopen
the store for writing, take the lock with `lock_acquire`, read the row again, call
`lost` if it is still active, and release the lock. If another observer has the
lock, they read the row again and print what it says.

**What a killed owner leaves behind.** Miko starts each agent in its own process
group (`vendor/miko/process/sys_darwin.odin:282`) and ends that group on cancel
with TERM, then KILL (`child.odin`, `shutdown`). If Noko itself is killed with
SIGKILL, nobody sends that signal. The agent's stdin closes, but it may keep
working. The adapter does not expose the process ID, so Noko cannot end it later.
The message for `owner_lost` says so:
`the owner stopped; the agent may still be running or may have finished`.

**Shared folder.** Inside the insert transaction the store collects other drones
whose access is not `read-only` and whose folder overlaps, and that are active,
or `Unknown` with `owner_lost` and `started_ms + deadline_ms` still ahead. If the
new drone can also write, the user gets one line per match on stderr:
`noko: warning: drone ID may also write to PATH`. The send continues.

## 10. Output and exit codes against Rust

Object keys are sorted, as in Rust.

| Case | Rust | Odin |
| --- | --- | --- |
| Usage error | stderr, exit 2 | same |
| `send`, text | stderr `Drone: ID`, `Progress: STATE` on change; stdout answer | same bytes; no newline is added to the answer |
| `send`, json | stderr `Drone: ID`; stdout `{"drone_id","output"}` | same |
| `send`, jsonl | frames `routing`, `progress`, `output`, `completed` | same types; `progress` also has `elapsed_ms` and `events` |
| routing data and detached receipt | `bot_id`, `topic`, `drone_id`, `placement_node` | `drone_id`, `placement_node` (`local`), `topic`. There is no bot |
| detached, text | `key: value` lines, exit 0 | same without `bot_id` |
| detached, jsonl | `{"data":…,"type":"detached"}` | same |
| `--detach` without host | `detach requires a persistent host`, 1 | same |
| Drone ended otherwise | `drone ID ended: STATE`, 1; jsonl adds `{"message","type":"error"}` | same, followed by `: REASON` |
| Answer over the limit | refused as too large | stored part on stdout; stderr `noko: drone ID: answer truncated: N of TOTAL bytes stored`; exit 1. json has `"truncated":true,"total_bytes":TOTAL`. jsonl has a `truncated` frame and **no** `completed` frame |
| Interrupt, own drone | cancels, `interrupted; drone ID`, 1 | same, after the row is settled |
| Interrupt, host's drone | detached receipt, 0 | same |
| `drone list`, text | `ID STATE TOPIC` | same |
| `drone list`, json | `{"drones":[…]}` | same shape, record below |
| `drone status`, text | `Drone`, `Topic`, `Status`, `Attempt`, `Pending escalations`, `Output` | the first five (`Attempt: 1`, `Pending escalations: 0`), then `Agent`, `Model`, `Access`, `Working directory`, `Reason`, `Usage`, `Answer: N of TOTAL bytes` when they apply |
| `drone status`, json | `latest_progress`, `output_ref`, `pending_escalations`, `receipt`, `record` | `latest_progress` (`elapsed_ms`, `events`, or null), `output`, `pending_escalations` (`[]`), `record` |
| `status --follow` | silent until the end, then the answer; exit 0 even for a failed drone | progress on stderr, then the answer. **Exit 0 only for `Completed`**, else the ended line and 1 |
| `status`, no `--follow` | 0 | 0 for every state |
| `drone cancel` | nothing on stdout, 0; needs a host | `Status: STATE`; 0 when `Cancelled`, else 1. No host needed |
| Unknown ID | `drone not found`, 1 | same |

Record keys: `access`, `access_source`, `agent`, `answer_bytes`,
`answer_total_bytes`, `attempt`, `cancel_requested`, `created_at`, `detail`,
`id`, `model`, `reason`, `state`, `topic`, `truncated`, `updated_at`, `usage`,
`working_dir`. The task text, executable and home are never printed.

The intended differences are bold or follow from having no bot. `--follow` returns
1 for a failed drone, because a script that reads 0 would take a truncated or
failed answer as complete.

## 11. Files

New:

* `odin/delegate/{delegate,parse,render}.odin`, `delegate_test.odin`,
  `proofs/Delegate.lean`
* `odin/delegate/store/{store_darwin,sqlite_darwin,lock_darwin}.odin`, `store_darwin_test.odin`
* `odin/delegate/agent/agent_darwin.odin`, `agent_darwin_test.odin`
* `odin/cmd/noko/delegate_darwin.odin`, and `delegate_other.odin`
  (`#+build !darwin`, prints `noko: send: agent launch is available only on
  macOS`, returns 1) if `odin/cmd/noko` is checked for another target
* `tests/delegate_agents/{check,fake,mutations}.py`, `delegate.qnt`,
  `replay/main.odin`

Changed:

* `odin/cmd/noko/main.odin`: two short branches (section 13, step 8)
* `odin/sendcli/parse.odin`: `HELP` only. It still starts with `noko send:`
* `odin/workcli/delegation.odin`: `delegation_help` for group `drone` prints the
  three unsigned forms. The line starting `Remote workers` stays, because
  `tests/topicdelegation/check.py` looks for it, and is limited to the signed
  forms
* `tests/topicdelegation/check.py:589`: replace `["drone", "list"]` with
  `["drone", "monitor"]`, and assert that `drone list` exits 0 with empty output
  and creates nothing
* `mise.toml`: the new task and one name in `[tasks.test] depends`

Not changed: `vendor/`, `odin/flowrun`, `odin/adapter`, `odin/approot`,
`odin/operator`, `odin/instruction`, the signed flows.

## 12. Proof, model and tests

**Lean**, `odin/delegate/proofs/Delegate.lean`, no `sorry`, no new axiom:

* `terminal_absorbs`: no event leaves a terminal state.
* `claim_only_from_queued`, and `never_requeued`: no step ends in `Queued`; a
  step into `Starting` starts in `Queued`. Together: at most one claim.
* `completed_needs_whole_answer`: `result_of f = Completed` implies success, full
  evidence, no cleanup failure and `answer_bytes <= limit`.
* `cut_bounds`: with the cut moved back over at most three continuation bytes,
  `limit - 3 <= cut <= limit` for `limit >= 3`.

**Quint**, `tests/delegate_agents/delegate.qnt`: one drone, two possible owners,
an observer and a user who cancels. Actions: enqueue, insert as started, take
lock, claim, launch, first event, settle, crash of the lock holder, observe a free
lock, request cancel, withdraw. Invariants: `launches <= 1`; `launches == 1`
implies the row left `Queued`; settlements `<= 1`; a terminal state never
changes; after a crash no launch follows. Witness runs: `completedTest`,
`lostTest`, `cancelQueuedTest`, `cancelRunningTest`, `raceTest`. The replay feeds
each trace to `delegate.step` and compares states, following
`tests/session_commands/replay`.

**Unit tests.** Expected values are written by hand from sections 3 to 6, not
computed by the code under test.

* `delegate`, 8 tests: full state and event table; `result_of` table of section
  5; cut at 1, 2, 3 and 4 byte characters on both sides of the limit; overlap
  (`/a/b` and `/a/bc` do not overlap); form selection table; `send` grammar;
  `drone` grammar; rendering of every state in the three formats.
* `delegate/store`, 8 tests: read creates nothing; one claim out of two; second
  settle is `Stale`; settle from `Queued` is refused; answer with quotes, NUL and
  the exact limit round-trips; shared-folder rule with read-only and lost rows; and two for the locks:
  * probing. A missing file is `Free`, and the folder listing is unchanged. While
    the test holds `LOCK_SH` on its own descriptor, which is what a concurrent
    probe does, `lock_probe` is still `Free`. While an acquired lock exists it is
    `Held`, also from the same process. A symlink or a folder with that name is
    `Failed`. Four threads that probe a free lock 1000 times each see only `Free`.
  * acquiring. A second acquire is `Held`. A shared lock that another thread drops
    after 15 ms does not make the acquire fail. After `free_all` of the temporary
    allocator and new temporary allocations, release removes exactly its own file.
    With `keep` the file stays and can be taken again.
* `delegate/agent`, 3 tests: access table for the nine agents and three levels;
  path refusals per agent; usage unavailable keeps the answer.

**Command tests**, `tests/delegate_agents/check.py`, against the debug and speed
`noko`. Isolated `HOME`, private folders, fixture agents, no network. `fake.py`
extends the approach of `tests/full_access/fake.py`: it records argv, stdin, its
process ID and group, and plays `ok`, `long`, `fail`, `tool_then_fail`, `stall`
and `stall_with_child`. A stalled fixture ends itself after 40 s, and the check
kills every recorded group at the end and asserts that none remains.

| ID | Check | Expected, from outside the code |
| --- | --- | --- |
| D1 | each of the nine agents answers | the fixture's own text, one launch, the given model on the wire |
| D2 | access default and stated | the argv and wire literals already listed in `tests/full_access/check.py` |
| D3 | no `--model` with and without a stored default | the stored name reaches the fixture; without one, exit 2 and no store |
| D4 | record before launch | the fixture reads the SQLite file with Python's `sqlite3` when it starts and finds its row in `Starting` |
| D5 | text, json, jsonl bytes | literals written in the test; JSON also parsed by Python |
| D6 | fail, tool then fail | `FailedError` and `Unknown`, exit 1 |
| D7 | 1048576 bytes, one more byte, and a 3-byte character across the limit | `Completed`; `Truncated` with 1048576 of 1048577; stored length computed by Python from the text |
| D8 | SIGKILL of the sender during `stall` | status `Unknown`, `owner_lost`; a host with `--once` and a second `status` leave the launch count at 1 |
| D9 | cancel from another process, and Ctrl-C, with `stall_with_child` | `Cancelled`; `os.killpg(group, 0)` raises `ProcessLookupError` |
| D10 | detach without host, with host, follow, host stopped by a signal | section 10 |
| D11 | two stalled drones at once, one cancelled | both `Running` together; the other still completes |
| D12 | same, nested and sibling folders; one read-only | warning, warning, none, none |
| D13 | refusals: HTTP agent, `--node`, `--workflow`, `--after`, unsupported access, unsafe paths | exit code, empty stdout, no store folder, no launch |
| D14 | signed forms | `tests/instruction/check.py` and `tests/topicdelegation/check.py` still pass (their own tasks) |
| D15 | four direct sends started together without a host; four `--detach` calls together on a fresh `HOME` | all four complete with one launch each, none ends as `host_stopped`; all four exit 1 with `detach requires a persistent host` and no store folder exists |
| D16 | `--serve` started and stopped by a signal 10 times while two processes repeat `send --detach`; a second `--serve` while one runs; then `--serve --once` | no start says `a send host is already running`; the second one does, exit 1. No drone is launched twice, and none is `Queued` after `--once` |

**Mutation controls**, `tests/delegate_agents/mutations.py`, with the copy, one
anchor and named label method of `tests/full_access/mutations.py`:

| ID | Change | Must fail |
| --- | --- | --- |
| M1 | the insert for a direct send happens after the turn has returned | D4 (no row while the agent runs, on every run) |
| M2 | `Owner_Lost` returns the row to `Queued` | D8 (second launch) and the state table |
| M3 | `result_of` ignores the length | D7 |
| M4 | `settle` drops the state condition | store test, second settle |
| M5 | the cancel flag is not passed to the adapter | D9 |
| M6 | the overlap check compares for equality only | D12, nested folder |
| M7 | `lock_probe` asks for `LOCK_EX` instead of `LOCK_SH` | store test, probing while a shared lock is held |

M1, M2 and M5 need a mutated `noko` binary. Build it once per mutant with
`-o:none`.

### The mise task

```toml
[tasks."verify:delegate-agents"]
description = "Verify noko send and noko drone with real agent launches: boundaries, Lean, Quint replay, unit tests, the debug and speed CLIs with fixture agents, and mutation controls"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls", "build:noko-storage"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
d="$RAVEN_RUN_DIR"
suite=tests/delegate_agents
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/delegate --require odin/agentaccess --forbid odin/adapter --forbid odin/flowrun --forbid odin/cmd --forbid vendor
python -B "$deps" odin/delegate/store --require odin/delegate --forbid odin/specialisthost --forbid odin/adapter --forbid odin/flowrun --forbid odin/cmd --forbid vendor/miko
python -B "$deps" odin/delegate/agent --require odin/delegate --require odin/adapter --forbid odin/delegate/store --forbid odin/cmd
python -B "$deps" odin/sendcli --forbid odin/delegate --forbid odin/adapter --forbid odin/flowrun --forbid odin/cmd
python -B "$deps" odin/workcli --forbid odin/delegate --forbid odin/adapter --forbid odin/flowrun --forbid odin/cmd
proof=odin/delegate/proofs/Delegate.lean
if grep -nwE 'sorry|admit|native_decide|^axiom' "$proof"; then echo "proof hole or new axiom"; exit 1; fi
.raven/raven lean prove "$proof"
model="$suite/delegate.qnt"
.raven/raven quint check "$model"
quint run "$model" --main=delegate --invariant=safe --max-samples=5000 --max-steps=12 --seed=12345 --backend rust --verbosity=1
mkdir "$d/traces"
quint test "$model" --main=delegate --match='Test$' --backend rust --seed=12345 --out-itf "$d/traces/{test}.itf.json"
odin build "$suite/replay" -vet -out:"$d/replay"
for witness in completed lost cancelQueued cancelRunning race; do
  test -s "$d/traces/${witness}Test.itf.json"
  "$d/replay" "$d/traces/${witness}Test.itf.json"
done
for mode in none speed; do
  mkdir "$d/$mode"
  for row in delegate:8 delegate/store:8 delegate/agent:3; do
    package="${row%:*}"; count="${row#*:}"
    name="$(echo "$package" | tr / -)"
    out=$(odin test "odin/$package" -vet -o:"$mode" -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:"$d/$mode/$name-tests" 2>&1) || { echo "$out"; exit 1; }
    echo "$out"
    echo "$out" | grep -Eq "Finished $count tests"
  done
done
odin build odin/cmd/noko -vet -vet-packages:main,delegate -debug -out:"$d/noko-debug"
python -IB scripts/noko_artifact.py build -- odin build odin/cmd/noko -vet -vet-packages:main,delegate -o:speed -out:"$d/noko-speed"
python -B "$suite/check.py" "$d/cli" "$d/noko-debug" "$d/noko-speed"
python -B "$suite/mutations.py" "$d/mutations"
'''
```

In `[tasks.test] depends` (`mise.toml:51`) add `"verify:delegate-agents"` directly
after `"verify:custom-models"`. If tests are added, change the counts in the task.

## 13. Implementation instructions

1. Write `odin/delegate/delegate.odin`: enums, `terminal`, `step`, `result_of`,
   `cut_answer`, `overlaps`, names, `exit_of`. Use exhaustive switches without a
   default case, so a new state fails to compile.
2. Write `parse.odin` and `render.odin` from sections 3 and 10. A usage error
   never repeats an argument.
3. Write `delegate_test.odin` with `#+test` above the package clause
   (`scripts/check-test-tags.py` checks it). Run it before going on.
4. Write `Delegate.lean` and `delegate.qnt`, then the replay.
5. Write `odin/delegate/store`. Copy the binding style of
   `odin/specialisthost/sqlite_darwin.odin`, not its schema. Check the database
   file as `check_leaf` there does: regular, owned, one link, no group or other
   bits. Write `lock_darwin.odin` from the table in section 9. Bind `flock` as
   `odin/catalog` does. Do not import `odin/specialisthost`.
6. Write `odin/delegate/agent`. Map `delegate.Agent` to `adapter.Route` and
   `agent.Vendor` in one exhaustive switch each. Set the limits of section 6. The
   event sink only increments `events` and returns true. The cancel poll only
   reads `stop`. Use atomic loads and stores for `stop`, `events` and `done`.
   Free the outcome with `adapter.free_step_outcome` after copying the answer.
7. Write `odin/cmd/noko/delegate_darwin.odin` with
   `delegate_send_main(args) -> int` and `delegate_drone_main(args) -> int`:
   * read `HOME` with the existing `process_home()`
   * an explicit model must pass `modelconfig.model_ok`, else exit 2 with
     `modelconfig.model_rule_text`; an omitted one comes from `configured_model`
   * signals through `flowrun.darwin_arm`, `darwin_cancelled`, `darwin_disarm`,
     and `flowrun.native_ignore_sigpipe`
   * one `Slot` struct (turn, thread, lock, last progress) used by both the
     direct send and `--serve`, so there is one start path and one settle path.
     Follow "Memory in polling loops" in section 9 for its strings
8. In `main.odin`, inside the existing `drone` branch, before
   `workcli.delegation_main`:
   `if args[1] == "drone" && delegate.drone_is_delegate(args[2:]) { os.exit(delegate_drone_main(args[2:])) }`.
   Inside the existing `send` branch, before `sendcli.process_main`:
   `if delegate.send_is_delegate(args[2:]) { os.exit(delegate_send_main(args[2:])) }`.
   Do not write a second `args[1] == "send"`; `tests/instruction/gate.py:109`
   counts it.
9. Update the two help texts and the one line in `tests/topicdelegation/check.py`.
10. Write `fake.py`, `check.py` and `mutations.py`. Put the store path, scratch and
    fixtures below the run directory given as the first argument.
11. Add the mise task and the dependency.
12. Run in the foreground, one at a time: the unit tests, `verify:delegate-agents`,
    `build:noko`, `verify:packages`, `verify:instruction-inbox`,
    `verify:topic-delegation`, `verify:mesh-drone-ops`. Record each exit code
    and log path in this document. Report a failure that existed before the slice
    as such only after reproducing it on the base commit.

If time runs short, keep this order. Steps 1 to 9 with D1, D4, D7, D8 and D9 are
the core. Do not weaken an invariant to finish a later step.

## 14. Left open on purpose

* `--after`: Rust passes earlier answers to the new drone as files. It needs a
  rule for how each agent route receives them.
* `--node` and remote drones, `--workflow` other than one direct turn, workflow
  export, Rust's `approve` prompt before a send.
* `drone answer`: one agent turn cannot ask a question, so there is nothing to
  answer. The signed `drone answer` is unchanged.
* Stall detection and automatic restarts. Restarts would break invariant 2.
* Ending an agent whose Noko owner was killed. Miko would have to report the
  process group, and vendor code is out of scope here.
* Deleting old drones, their `work-ID` folders and scratch left by a killed owner.
* The agent launch switch exists in flowrun and in `odin/delegate/agent`. They can
  be merged when flowrun's answer limit becomes a parameter.
* An `odin/operator` entry for the unsigned forms. It changes entry counts in
  three test suites, and the operator package is limited to a few lines here.
* `noko specialist run` and the signed `send` still echo their literal input.
* Saving an agent, executable and home as a profile, so a send needs fewer
  options.

Unverified after this slice as well: real providers, real logins and any run
outside macOS. Fixture agents show Noko's side of the protocol only.

## 15. Implementation status

Built as designed: `odin/delegate`, `odin/delegate/store`, `odin/delegate/agent`,
`odin/cmd/noko/delegate_darwin.odin`, the two branches in `main.odin`, the two
help texts, the changed assertion in `tests/topicdelegation/check.py`,
`tests/delegate_agents/` and `verify:delegate-agents`.

Differences from the text above:

* The package names are `delegateagent` and `delegatestore`, because Odin package
  names must be unique in a build.
* `Record` is declared in `odin/delegate` (the renderers need it) and re-exported
  by the store.
* The store opens a database read-write for reads too, without creating one, so
  that a journal left by a killed writer can be rolled back.
* An agent that reports no usage field gets an empty usage line, not a line of
  `?` values.
* Progress is also printed for the final state, as Rust did.
* A queued drone of another sender counts in the shared-folder warning.
* There is no `delegate_other.odin`: `cmd/noko` is not checked for another target.
* M2, M3 and M6 also run as described; M3 and M6 build a mutated binary.

Parity row N05 (`send`, `drone`): `send` and `drone list|status|cancel` now reach
a real agent process and return its answer. Still open: everything in section 14,
`specialist run` and the signed `send`, which still echo their literal input.

Unverified: real providers, real logins and real agent binaries, any run outside
macOS, `send` in an interactive terminal (tests use pipes and signals), and the
behavior of a power loss during a write.

