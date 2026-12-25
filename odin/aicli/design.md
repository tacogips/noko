# aicli design

Status: reviewed and corrected in place by the design review (see
`design-review.md`, corrections R1–R7). The Lean contract is
`proofs/Aicli.lean`. No implementation or tests here.
Toolchain: Odin dev-2026-12, Quint 0.35.0, Lean 4.36.0 through `.raven/raven`.
Gates (coordinator owned): `mise run build:noko` builds `.raven/bin/noko` from
`odin/aicli/cmd`; `mise run test:aicli` compiles, proves, replays, tests the
package and runs `odin/aicli/tests/check.py <abs binary>` in debug and speed.

## 1. Purpose and scope

One command: `noko ai run`. It runs exactly one noninteractive, explicitly
authorized, tool-free, local Claude Code turn through
`adapter.run_claude_step` and prints the answer only after a verified
completion. It never retries. macOS only (the adapter's Claude path is
`#+build darwin`).

`aicli` composes two existing packages and adds no protocol and no process
code:

- `odin/cliargs` scans argv: option table, duplicates, unknown options,
  `--help`, remote rejection, opaque tail after `--`.
- `odin/adapter` owns admission, the single-use `Authorization`, the fixed
  Miko plan (no tools, no permissions, one attempt), deadline, cleanup and
  outcome classification.

`aicli` owns: command routing, the option table, consent, prompt acquisition,
the launch material (executable, workdir, environment), one total deadline,
signal cancellation, output and exit codes.

### 1.1 Workload comparison with Rust (3c7ee38)

Reference: `bins/noko-ai-agents/src/main.rs` and
`crates/ai-agents/noko-ai-agents/src/cli/{mod,client,commands}.rs`. The
nearest workload is `noko-ai-agents client --prompt TEXT` with the default
vendor `claude-code`.

| Rust `client` | `noko ai run` |
| --- | --- |
| Whole ambient environment handed to the agent (`std::env::vars()`) | Two constructed entries, `HOME` and `PATH`; the ambient environment is never read |
| Working directory from `PWD`, else `/` | Required `--workdir`, absolute |
| Executable found by vendor default or `PATH` search | Required `--claude`, absolute; no search |
| No consent step | Required `--authorize-launch` in the option region |
| `--prompt -` reads stdin without a size bound | `--prompt-stdin`, at most 1 048 576 bytes, never a terminal |
| Echoes every ACP JSON-RPC frame to stdout while running | Prints only the final answer, after verification |
| Exit 0 iff `stopReason == "end_turn"`; every failure is 1 | Fixed exit table (section 8) |
| stderr carries provider error text (`agent error {code}: {message}`) | Fixed literals, enum names and numbers only |
| No deadline option; 10 s close budget | `--deadline-ms`, one total budget, bounded cleanup |
| SIGINT, SIGTERM, SIGHUP cancel a token | Same three signals set one flag polled by Miko |

Dropped on purpose, with nothing hidden behind a flag:

- Commands `server`, `readiness`, `models`, `subscription-usage`,
  `transcribe`, `decide`.
- Vendors other than Claude Code (Codex, Cursor, Kiro, OpenCode, Muse, pi,
  HTTP providers) and `--agent` external ACP executables with `--` extra
  arguments.
- `--permissions ask`, `--permission allow|reject`: no tool or permission can
  be granted. A permission request from the child fails the run.
- `--prompt-blocks`, `--image`, `--image-data`, `--session-id`,
  `--acp-version`, system prompt, effort, MCP servers, web search.
- Streaming output. Text deltas are not shown; there is no event sink.
- Retries. `retry_safe` is reported, never acted on.
- API-key environment variables. The child's only credential source is the
  login stored under the `--home` directory (file or Keychain reached through
  `/usr/bin`). That is the deliberate grant made by `--home`.
- A configurable `PATH`. It is fixed to `/usr/bin:/bin`, so a `claude` that is
  a script needing an interpreter elsewhere (for example Homebrew `node`) will
  fail with `Process_Failed`. A self-contained executable works.
- Joining several prompt words. The literal prompt is exactly one argument.

Known gap inherited from Miko (`vendor/miko/claude/request.odin`): the fixed
argument vector is asserted against the offline fixture only; compatibility
with a real Claude Code release is unverified. This design does not claim it.

### 1.2 Terminal evidence (Riela `AgentGatewayACPV2Turn.swift`)

Riela decides a turn only from its terminal state: a missing or unrecognized
stop reason is "unknown, never success"; a cancellation caused by the deadline
is a timeout, not a cancel; a stream that ends without a terminal state is
invalid output. The adapter already encodes this (`Unverified`, `Timed_Out`
versus `Cancelled`, `ALL_EVIDENCE`). `aicli` does not trust `reason == .None`
alone: it re-checks the whole evidence set (section 7.4) before any byte of
the answer reaches stdout.

## 2. Layout and dependencies

```
odin/aicli/
  design.md            this file
  design-review.md     design review: line one APPROVED plus rationale
  proofs/Aicli.lean    design review only
  aicli.qnt            model, invariant `safe`, named `*_run` runs
  types.odin           value types, constants, fixed messages
  decide.odin          pure: routing, option tables, decoding
  machine.odin         pure: transitions and classification
  render.odin          pure: help, version and diagnostic lines into a caller buffer
  run.odin             effect shell `execute`, written against `Host`
  host_darwin.odin     #+build darwin: real Host and `process_main`
  *_test.odin          package tests
  cmd/main.odin        package main: `os.exit(aicli.process_main(os.args))`
  replay/main.odin     ITF replay, imports ../../../vendor/raven/quint-odin
  tests/check.py       offline executable tests, argv[1] = absolute CLI path
  tests/provider.py    offline Claude protocol fixture source used by check.py
  tests/*.itf.json     minimized failing traces kept as regressions
```

Imports of package `aicli`: `../cliargs`, `../adapter`,
`../../vendor/miko/agent` (types that the adapter's API exposes:
`Env_Entry`, `Cancel`, `Event_Sink`), `core:mem`, `core:fmt` (only `bprintf`
into a stack buffer), and in `host_darwin.odin` `core:sys/posix`,
`core:sync` or `base:intrinsics` for one atomic flag, `core:time`.
`aicli` never imports `vendor/miko/claude` or `vendor/miko/process`, never
spawns, and never calls an environment or file API. `cmd` imports only
`core:os` and `aicli`. No new dependency.

Suggested coordinator check: `deps.py odin/aicli --require odin/cliargs
--require odin/adapter`, plus a package test that scans the package sources
for forbidden imports (the transitive list contains Miko through the adapter,
so direct imports are checked by text).

All generated files go under `.raven/noko-aicli/`.

Implementer: confirm against the pinned toolchain that `core:sys/posix`
provides `sigaction` without `SA_RESTART`, `isatty`, `poll`, `read` and
`write` on darwin (the repository already uses `core:sys/posix` in
`cli/sys_posix.odin`). Record any difference in the implementation notes.

## 3. Syntax

`args` below is argv without the program name. `argv[0]` is never read.

```
noko ai run --authorize-launch --claude PATH --workdir DIR --home DIR
            [--model NAME] [--deadline-ms N] (--prompt-stdin | -- PROMPT)
noko --help | -h          also: noko ai --help, noko ai run --help
noko --version
```

### 3.1 Routing

Pure, byte-exact, no trimming:

1. If `len(args) >= 2 && args[0] == "ai" && args[1] == "run"`: the run
   command. `cliargs.parse(args[2:], RUN_SPEC, buf[:7])`.
2. Otherwise the top level: `cliargs.parse(args, TOP_SPEC, buf[:3])`.
   - `Reject`: usage error `Syntax`.
   - `Help`: help.
   - `Dispatch`: version iff `items` is exactly one `Flag` item of option
     `version` and `has_terminator` is false. Anything else, including empty
     `args`, `noko ai`, `noko --version ai run` and `noko -- ai run`, is
     `Unknown_Command`.

Options are accepted only after `ai run`. One help text serves every level.

### 3.2 Option tables

```odin
TOP_SPEC :: options {version: Flag}, remote = {}, max_positionals = 2

RUN_SPEC :: remote = {}, max_positionals = 0, options in this order:
  0 authorize-launch  Flag
  1 claude            Value
  2 workdir           Value
  3 home              Value
  4 model             Value
  5 deadline-ms       Value
  6 prompt-stdin      Flag
```

No short forms, no `multi`. Seven non-repeatable options and zero positionals
give at most 7 items, so `Too_Many_Items` is unreachable with a 7-item buffer.

Consequences taken from the actual `cliargs.parse`:

- `--remote`, `--remote=x`, `--all-remotes` are reserved names resolved before
  the table. With `remote = {}` they are rejected as `Remote_Unsupported`.
- Any repeated option is `Duplicate_Option`. Any unknown long or short option,
  including `--version` after `ai run`, is `Unknown_Option`.
- A separate value that starts with `-` and has length >= 2 is
  `Flag_Like_Value`. A bare `-` or any stray word is `Unexpected_Positional`.
- `--authorize-launch=yes`, `--prompt-stdin=1`, `--help=1` are
  `Unexpected_Value`.
- `Help` is returned only when the whole option region scans without error.
  `noko ai run --bogus --help` is a usage error; `noko ai run --help
  --claude relative` is help. Help wins over every check of section 5.
- After the first `--`, `rest` is a subslice of `args` and nothing in it is
  classified. `-- --help`, `-- --authorize-launch` are prompts.

### 3.3 Values

- `--claude`, `--workdir`, `--home`: must be nonempty and start with `/`.
- `--model`: must be nonempty. Character set and length are the adapter's
  (visible ASCII, not starting with `-`, at most 256 bytes).
- `--deadline-ms`: 1 to 8 ASCII digits, first digit not `0`, value at most
  `adapter.MAX_DEADLINE_MS` (86 399 000). No sign, space, or suffix. Eight
  digits cannot overflow `u64`. Default `DEFAULT_DEADLINE_MS :: 300_000`.
- Prompt: exactly one of `--prompt-stdin` or `--` followed by exactly one
  argument. At most `adapter.MAX_PROMPT_BYTES` (1 048 576) bytes. Bytes are
  delivered unchanged: no trimming, no newline stripping, no joining.

## 4. Types and API

Small value types; strings are borrowed slices of argv or of the stdin buffer.

```odin
package aicli

VERSION :: #config(NOKO_VERSION, "0.0.0-dev")
DEFAULT_DEADLINE_MS :: 300_000
CHILD_PATH :: "/usr/bin:/bin"
STDIN_SLICE_MS :: 20
RUN_ITEMS :: 7

Consent :: enum u8 { Absent = 0, Granted }
Prompt_Source :: enum u8 { None = 0, Literal, Stdin }

// Borrowed from argv. Valid only when Decision.kind == .Run.
Request :: struct {
    consent:     Consent,
    executable:  string,
    working_dir: string,
    home:        string,
    model:       string,        // "" when absent
    deadline_ms: u64,           // 1 ..= adapter.MAX_DEADLINE_MS
    source:      Prompt_Source,
    prompt:      string,        // Literal only; "" for Stdin until read
}

// Zero value is Usage with stop None: a forgotten decision never runs.
Decision_Kind :: enum u8 { Usage = 0, Help, Version, Run }
Decision :: struct {
    kind:    Decision_Kind,
    stop:    Stop,               // a usage stop when kind == .Usage
    diag:    cliargs.Diagnostic, // set only for stop == .Syntax
    offset:  i32,                // 0 top level, 2 run tail (for the argument number)
    request: Request,
}

Stop :: enum u8 {
    None = 0,
    Help, Version, Completed,
    // usage, decided from argv alone
    Syntax, Unknown_Command, Consent_Required,
    Executable_Required, Executable_Not_Absolute,
    Workdir_Required, Workdir_Not_Absolute,
    Home_Required, Home_Not_Absolute,
    Model_Empty, Deadline_Invalid,
    Prompt_Conflict, Prompt_Required, Prompt_Arity, Prompt_Too_Large,
    // stdin stage
    Stdin_Terminal, Stdin_Failed,
    // before or after dispatch
    Cancelled, Timed_Out,
    // after dispatch, from the adapter outcome
    Run_Rejected, Run_Blocked, Run_Failed, Unverified,
    // output and internal
    Output_Failed, Internal,
}

Phase :: enum u8 { Start, Need_Stdin, Ready, Running, Report, Done }
Stdout_Kind :: enum u8 { None = 0, Help, Version, Result }
Stdin_Status :: enum u8 { Ok, Terminal, Too_Large, Failed, Cancelled, Timed_Out }

Machine :: struct {
    phase:       Phase,
    stop:        Stop,
    consent:     Consent,
    source:      Prompt_Source,
    stdout:      Stdout_Kind,
    reason:      adapter.Reason, // adapter reason after dispatch, else .None
    stdin_reads: u8,             // incremented on each accepted stdin call; proved <= 1
    launches:    u8,             // incremented on each `go`; proved <= 1 (R2)
    faults:      u8,             // refused out-of-order calls, saturating
    limit_ms:    u64,            // deadline handed to the adapter, 0 before dispatch
}

// What the shell needs from a Step_Outcome. No text.
Outcome_View :: struct {
    reason:          adapter.Reason,
    stop:            adapter.Stop_Class,
    evidence_all:    bool, // outcome.evidence == adapter.ALL_EVIDENCE
    turn_completed:  bool,
    cleanup_failed:  bool,
    unknown_outcome: bool,
    text_bytes:      u64,
}

// pure
decide          :: proc(args: []string, buf: []cliargs.Item) -> Decision
parse_deadline  :: proc(s: string) -> (ms: u64, ok: bool)
remaining_ms    :: proc(budget_ms, elapsed_ms: u64) -> (ms: u64, ok: bool)
view_of         :: proc(o: adapter.Step_Outcome) -> Outcome_View
classify        :: proc(v: Outcome_View) -> Stop
exit_code       :: proc(s: Stop) -> int
stop_message    :: proc(s: Stop) -> string

machine_init    :: proc() -> Machine
machine_decide  :: proc(m: ^Machine, d: Decision) -> bool
machine_stdin   :: proc(m: ^Machine, status: Stdin_Status, bytes: u64) -> bool
machine_fail    :: proc(m: ^Machine) -> bool
machine_dispatch:: proc(m: ^Machine, cancelled: bool, budget_ms, elapsed_ms: u64) -> (limit_ms: u64, go: bool)
machine_outcome :: proc(m: ^Machine, v: Outcome_View, late_cancel: bool) -> bool
machine_written :: proc(m: ^Machine, stdout_ok: bool) -> bool
machine_exit    :: proc(m: ^Machine) -> (code: int, done: bool)

// effects
Stream :: enum u8 { Out, Err }
Read_Status :: enum u8 { Data, Again, Eof, Failed }
Run_Proc :: #type proc(ctx: rawptr, step: adapter.Step, auth: ^adapter.Authorization,
    launch: adapter.Launch, limits: adapter.Limits, cancel: agent.Cancel,
    a: mem.Allocator) -> adapter.Step_Outcome

Host :: struct {
    ctx:               rawptr,
    arm:               proc(ctx: rawptr) -> bool,  // install signal handlers
    disarm:            proc(ctx: rawptr),          // restore default dispositions
    cancel:            agent.Cancel,               // reads the signal flag
    now_ms:            proc(ctx: rawptr) -> u64,   // monotonic
    stdin_is_terminal: proc(ctx: rawptr) -> bool,
    read_stdin:        proc(ctx: rawptr, buf: []u8, wait_ms: u64) -> (n: int, status: Read_Status),
    write:             proc(ctx: rawptr, stream: Stream, data: string) -> bool, // all bytes or false
    run:               Run_Proc,
}

execute      :: proc(args: []string, host: Host, a: mem.Allocator) -> int
process_main :: proc(argv: []string) -> int   // darwin: real Host, args = argv[1:]
```

Production wiring exists in one place: `host_darwin.odin` sets `Host.run` to
a three-line procedure that calls `adapter.run_claude_step(step, auth, launch,
limits, {}, cancel, a)`. Package tests inject a counting stub or
`adapter.run_step` with `agent.scripted_driver`. There is no other caller of
`Host.run` than the dispatch branch of `execute`.

`launches` counts calls into the adapter (`Host.run`), not child processes.
Whether a process is spawned after a dispatch is decided by the adapter's own
admission, which spawns nothing on refusal (`counts.opens == 0`; adapter
`admission_spends`, `duplicate_zero_calls`). That is an assumption of this
design, proved in `odin/adapter`, not here.

Overflow: `stdin_reads`, `launches` are incremented, never assigned, and are
proved to stay at most 1 by the phase order (`at_most_one_dispatch`);
`faults` saturates at 255. `deadline_ms`, `limit_ms`, elapsed time are `u64`
milliseconds with `limit_ms <= deadline_ms <= 86 399 000`. Exit codes fit
`u8`. Argument numbers are `i32` and at most `cliargs.MAX_ARGS + 3`.

## 5. Validation order

`decide` is total and performs no effect. The first failure decides.

Run command, after `cliargs.parse(args[2:], RUN_SPEC, buf)`:

| # | Check | Stop |
| --- | --- | --- |
| 1 | parse outcome `Reject` | `Syntax` (carries `diag`) |
| 2 | parse outcome `Help` | decision `Help` |
| 3 | `target != .Local` (unreachable with `remote = {}`) | `Internal` |
| 4 | no `authorize-launch` item | `Consent_Required` |
| 5 | no `claude` item | `Executable_Required` |
| 6 | value empty or not starting with `/` | `Executable_Not_Absolute` |
| 7 | no `workdir` item | `Workdir_Required` |
| 8 | value empty or not starting with `/` | `Workdir_Not_Absolute` |
| 9 | no `home` item | `Home_Required` |
| 10 | value empty or not starting with `/` | `Home_Not_Absolute` |
| 11 | `model` item with empty value | `Model_Empty` |
| 12 | `deadline-ms` item and `parse_deadline` fails | `Deadline_Invalid` |
| 13 | `prompt-stdin` item and `has_terminator` | `Prompt_Conflict` |
| 14 | neither | `Prompt_Required` |
| 15 | `has_terminator` and `len(rest) != 1` | `Prompt_Arity` |
| 16 | literal prompt longer than `adapter.MAX_PROMPT_BYTES` | `Prompt_Too_Large` |

All sixteen pass: decision `Run` with `consent = .Granted`. `decide` is the
only code that writes `Consent.Granted`, and it reads only the parsed item of
option 0. `rest` and stdin never pass through `cliargs.parse`.

Later stages, each reached only if the previous one passed:

17. Stdin stage (source `Stdin` only): `Stdin_Terminal`, `Prompt_Too_Large`,
    `Stdin_Failed`, `Cancelled`, `Timed_Out` (section 6).
18. Dispatch gate: signal flag set gives `Cancelled`; elapsed >= budget gives
    `Timed_Out`. Cancel is checked first.
19. Adapter admission inside `run_claude_step`, in the adapter's own order
    (identity, authorization match, route, permission, tools, features,
    prompt nonblank UTF-8 without NUL, model, executable, working directory,
    environment names, environment, limits, cancel). The adapter is the single
    authority for these; `aicli` does not mirror them. A refusal here launches
    nothing (`counts.opens == 0`) and maps to `Run_Rejected`, `Run_Blocked`
    or `Cancelled`.

Stated consequence: in stdin mode a malformed `--model`, an over-long path or
an invalid UTF-8 prompt is reported after stdin reaches EOF. No process is
started in any of these cases. Syntax errors, help, version and checks 1 to
16 never read stdin and never launch.

## 6. Effects, authority and lifetimes

`execute(args, host, a)` is the only effect sequence. Every branch is taken
on the return value of a machine procedure.

```
1  m = machine_init(); buf: [RUN_ITEMS]cliargs.Item
   d = decide(args, buf[:]); machine_decide(&m, d)
2  if m.phase is Need_Stdin or Ready:
     if !host.arm(): machine_fail(&m)
     else:
       t0 = host.now_ms()
       if Need_Stdin: stdin stage -> machine_stdin(&m, status, bytes)
       if Ready:
         limit, go = machine_dispatch(&m, cancel poll, d.request.deadline_ms, now - t0)
         if go:
           auth = adapter.authorize(IDENTITY, .Claude_Code, .Deny_All)
           outcome = host.run(step, &auth, launch, {deadline_ms = limit}, host.cancel, a)
           host.disarm()                              // R1: disarm first,
           late = host.cancel.requested(ctx)          // then read the flag once
           machine_outcome(&m, view_of(outcome), late)
     host.disarm()                                    // idempotent
3  report (section 7), machine_written(&m, stdout_ok)
4  wipe and free the stdin buffer, adapter.free_step_outcome(&outcome, a)
   return machine_exit(&m)
```

Stdin stage. If `host.stdin_is_terminal` the status is `Terminal` and nothing
is read. Otherwise one buffer of exactly `MAX_PROMPT_BYTES + 1` bytes is
allocated from `a` (failure: `machine_fail`). Loop, in this order per pass:
cancel poll gives `Cancelled`; elapsed >= budget gives `Timed_Out`;
`host.read_stdin(free part, STDIN_SLICE_MS)`: `Data` advances, `Again`
repeats, `Eof` ends with `Ok`, `Failed` ends with `Failed`. As soon as the
count exceeds `MAX_PROMPT_BYTES` the status is `Too_Large`; the rest of stdin
is not drained. The real host waits with `poll` for at most the slice and
then reads once, so a signal is seen within one slice and never lost between
the check and a blocking read.

Authority, all explicit:

- Consent: `adapter.authorize` is called at exactly one place, inside the
  `go` branch. `go` is true only from `Ready`, and `machine_decide` enters
  `Need_Stdin` or `Ready` only with `Granted` consent (section 9, P5). The
  `Authorization` is a stack value passed once by pointer and never copied.
  It is `Spent` when the adapter returns.
- Step: fixed identity `{"noko-ai-run", "run", "cli", 1}`, route
  `.Claude_Code`, permission `.Deny_All`, `tools = .NoTools`,
  `requested = {}`, no system prompt, the model and prompt from the request.
- Launch: `executable`, `working_dir` from the request; environment is a
  stack array of exactly `{"HOME", request.home}` and `{"PATH", CHILD_PATH}`.
  Both names are in the adapter's allowlist. The process environment, the
  current directory, configuration files and `argv[0]` are never read.
- Limits: `deadline_ms = limit`, the other fields zero, which selects the
  adapter defaults (result 8 MiB, stream 32 MiB, 262 144 events). The Claude
  driver gets the adapter's fixed frame (8 MiB) and turn (64 MiB) caps and a
  backstop timeout one second after the deadline. A 1 MiB prompt escapes to at
  most 6 MiB of JSON, inside the frame cap.
- Sink: none. Cancel: `host.cancel`.
- The child (Miko `process.launch`): private process group, stdin and stdout
  pipes, stderr to `/dev/null`, default signal dispositions, no inherited
  descriptors. `noko`'s own stdin is never handed to the child.

Lifetimes and allocation:

- `Request` strings borrow argv, which lives for the process. The item buffer
  is a stack array of `execute`; `decide` copies string headers out of it.
- The stdin buffer is the only allocation `aicli` makes, at most one, exactly
  1 048 577 bytes, only in stdin mode. `Step.prompt` borrows it through the
  return of `host.run`. It is zeroed and freed in step 4.
- `Step_Outcome.result_text` is owned through `a` (moved out of Miko by the
  adapter). It is written, then released with `adapter.free_step_outcome`.
  Everything else Miko allocates from `a` is released before the adapter
  returns.
- Diagnostics are rendered into a 512-byte stack buffer. No heap.

## 7. Output

### 7.1 stdout

Written only in `Report`, only for `m.stdout`:

- `Help`: the constant `HELP_TEXT` (usage of section 3, one line per option,
  the authority statement "no tools, no permission prompts, only HOME and
  PATH=/usr/bin:/bin", the exit table). A package test checks that every long
  name of `RUN_SPEC` occurs in it.
- `Version`: `noko <VERSION> (odin)` and LF.
- `Result`: the bytes of `result_text` unchanged, then exactly one LF. A
  consumer recovers the exact answer by removing one final byte.

Nothing is streamed and nothing is written to stdout before the decision is
final. A failed or partial stdout write turns the run into `Output_Failed`
(exit 1); bytes already written cannot be recalled, which is stated here and
tested with a closed pipe.

### 7.2 stderr

Empty on exit 0. Otherwise fixed shapes, rendered from static text, enum
names and numbers only:

```
usage stops:
  noko: usage: <stop_message or cliargs.message(code)>[: --<name>][ (argument N)]
  noko: try 'noko ai run --help'
other stops:
  noko: error: <stop_message, or adapter.reason_message(reason) after dispatch>
after dispatch, second line:
  noko: detail: reason=<Reason> kind=<Error_Kind> code=<i64> unknown_outcome=<bool> retry_safe=<bool>
```

`<name>` is `RUN_SPEC.options[diag.option].long` or `version` (static text),
or `remote`, `all-remotes`, `help` for the `OPT_` constants; absent for
`OPT_NONE`. `N` is `diag.arg_index + offset + 1`, the 1-based position after
the program name. An unknown option is identified by position only.

Never written anywhere: argv bytes, the prompt, paths, the model name, the
`HOME` value, driver or provider message text, child stderr. A failed stderr
write is ignored.

### 7.3 Messages

`stop_message` returns one literal per `Stop`, for example
`Consent_Required` "launch not authorized: --authorize-launch is required",
`Prompt_Conflict` "choose --prompt-stdin or -- PROMPT, not both",
`Prompt_Arity` "exactly one prompt argument must follow --",
`Stdin_Terminal` "standard input is a terminal",
`Unverified` "completion could not be verified",
`Output_Failed` "writing the result failed". The implementer fixes the
remaining literals; none takes a parameter.

### 7.4 Verified terminal success

`classify(v)`:

```
v.reason == .None:
    Completed  iff  v.evidence_all && v.stop == .Completed && v.turn_completed
                    && !v.cleanup_failed && !v.unknown_outcome && v.text_bytes > 0
    otherwise Unverified
else by adapter.reason_category(v.reason):
    Invalid_Input             -> Run_Rejected
    Policy_Blocked            -> Run_Blocked
    Cancelled                 -> Cancelled
    Timeout                   -> Timed_Out
    Provider_Error, Invalid_Output -> Run_Failed
    Internal, None            -> Internal
```

`m.stdout = .Result` is set only by `machine_outcome` with `Completed`. The
category is recomputed from the reason; `outcome.category` is not trusted.

## 8. Exit codes

| Code | Stops |
| --- | --- |
| 0 | `Help`, `Version`, `Completed` |
| 1 | `Stdin_Failed`, `Run_Failed`, `Unverified`, `Output_Failed`, `Internal` |
| 2 | every usage stop of section 5 (1 to 16), `Stdin_Terminal`, `Run_Rejected` |
| 3 | `Run_Blocked` |
| 124 | `Timed_Out` |
| 130 | `Cancelled` |

`exit_code` is a total function of `Stop`; the unreachable `None` maps to 1
(R4). `machine_exit` reports `done = false` before `Done`; `execute` returns 1
in that unreachable case.

## 9. Machine

Any call in a phase not listed is refused: it returns false, changes nothing
except `faults` (saturating increment).

| Call | From | To and effect |
| --- | --- | --- |
| `machine_decide(d)` | `Start` | `Help`/`Version`: `Report`, stop and stdout of that kind. `Usage`: `Report`, `stop = d.stop` if `d.stop` is a usage stop (rows 1–16 of section 5 or `Internal`), otherwise `Internal` (R3: a forged usage decision can never carry `Help`, `Version` or `Completed` and exit 0). `Run`: copy consent and source; `Stdin` source gives `Need_Stdin`, `Literal` gives `Ready`; a `Run` without `Granted` consent or with source `None` gives `Report`/`Internal` |
| `machine_stdin(status, bytes)` | `Need_Stdin` | `stdin_reads += 1`. `Ok` with `bytes <= MAX_PROMPT_BYTES`: `Ready`. `Ok` above the cap or `Too_Large`: `Report`/`Prompt_Too_Large`. `Terminal`: `Report`/`Stdin_Terminal` with `stdin_reads` unchanged. `Failed`, `Cancelled`, `Timed_Out`: `Report` with that stop |
| `machine_fail()` | `Need_Stdin`, `Ready` | `Report`/`Internal` |
| `machine_dispatch(cancelled, budget, elapsed)` | `Ready` | `cancelled`: `Report`/`Cancelled`. Else `remaining_ms` not ok: `Report`/`Timed_Out`. Else `launches += 1`, `limit_ms = remaining`, `Running`, `go = true` |
| `machine_outcome(v, late)` | `Running` | `reason = v.reason`, `s = classify(v)`; if `late && s == Completed` then `s = Cancelled` (R1); `stop = s`, `stdout = .Result` iff `s == Completed`, `Report` |
| `machine_written(ok)` | `Report` | if `stdout != .None && !ok`: `stop = Output_Failed`. Then `Done` |

R2: the counters are incremented rather than set to 1, so "at most one
dispatch" and "at most one stdin read" are facts about the phase order, not
about an assignment. `launches` increments exactly when `go` is returned
(`step_launches`); `go` is the only branch that calls `adapter.authorize` and
`Host.run`.

`remaining_ms(budget, elapsed)` is ok iff `elapsed < budget` and then returns
`budget - elapsed`, so `1 <= limit_ms <= budget`.

## 10. Cancellation, timeout and cleanup

- Signals: `arm` installs one handler for SIGINT, SIGTERM and SIGHUP with
  `sigaction` and no `SA_RESTART`. The handler only stores `true` into one
  atomic flag. `host.cancel.requested` loads it. `process_main` sets SIGPIPE
  to ignore before anything else so a closed stdout is an `EPIPE` write
  failure, not a kill. The child is spawned with default dispositions (Miko
  `POSIX_SPAWN_SETSIGDEF`), so this does not leak.
- Handlers are armed only on the run path, after a `Run` decision. Help,
  version and usage paths keep default dispositions and do no blocking work
  except their one write.
- The child runs in its own process group and does not receive the terminal's
  signal. Cancellation reaches it only through the poll: the adapter's cancel
  wrapper consults `host.cancel`, Miko's pump polls it every 20 ms, then sends
  SIGTERM to the group, SIGKILL after the 500 ms grace, and reaps within
  2000 ms (Miko defaults; `run_claude_step` does not change them). A repeated
  signal changes nothing: the flag is already set and `noko` keeps running
  until the child is reaped. Result: `Cancelled`, exit 130, empty stdout.
- Deadline: one budget from `t0`. Stdin time is charged; the adapter receives
  the remainder and is the authority for the turn. Expiry gives `Timed_Out`,
  exit 124. Upper bound on wall time after `t0`: budget + 1 s driver backstop
  + 0.5 s grace + 2 s reap, plus the final write.
- A turn that finished while a cancel or the deadline was observed before the
  adapter returned is not a success (adapter rule); the answer is withheld.
- Late cancel (R1). The adapter polls the flag a last time before it returns,
  but a signal can still arrive between that poll and the return. Therefore,
  after `host.run` returns, `execute` first calls `disarm` (default
  dispositions), then reads the flag once and passes it to `machine_outcome`
  as `late`. A `Completed` classification with `late` set becomes `Cancelled`
  (exit 130, empty stdout); any other classification is kept, so a deadline
  stays `Timed_Out`. Because the flag is read after `disarm`, no signal is
  lost: one that arrived before `disarm` is in the flag, and one that arrives
  after `disarm` terminates `noko` by its default action before or during the
  write. The child is already reaped in both cases. The final write is not
  bounded by the deadline.
- Cleanup failure (`Cleanup_Failed`, `cleanup_failed`) is exit 1 with the
  detail line. `noko` never signals or waits for a process itself.
- Not handled: SIGKILL of `noko`. The child's pipes close and it is expected
  to exit, but nothing enforces it.

## 11. Invariants (model `aicli.qnt`, invariant `safe`)

The model is written from sections 3 to 10, not from the Odin code. One
operation per step; the post-state records `op` and all inputs. A command line
is abstracted as a record of facts, each 0/false when valid:

```
Cmd = { route: "run" | "top", fault: str, help: bool, version: bool,
        consent: bool, exe: int, wd: int, home: int,      // 0 ok, 1 missing, 2 not absolute
        model: int, deadline: int,                        // 0 absent, 1 ok, 2 invalid
        stdinFlag: bool, term: bool, rest: int,           // rest: arguments after --
        promptText: str }                                 // "plain" | "consent" | "help" | "marker"
```

`fault` is `"None"` or one syntax fault with a fixed expected `cliargs` code:
`unknown` (Unknown_Option), `duplicate` (Duplicate_Option), `remote`,
`allRemotes` (Remote_Unsupported), `missingValue` (Missing_Value),
`flagLike` (Flag_Like_Value), `flagValue`, `helpValue` (Unexpected_Value),
`stray` (Unexpected_Positional). The model computes the expected decision
with the order of section 5. `promptText` never influences it.

Operations: `init`, `decide(cmd)`, `stdin(status, bytes)`, `fail`,
`dispatch(cancelled, budget, elapsed)`, `outcome(view, late)`, `written(ok)`,
`reset` (a new process: fresh machine). Every operation is enabled in every
phase so refusals are explored. Budgets and times are small integers.

State (all compared by the replay): `op` and inputs, `phase`, `stop`, `exit`
(-1 before `Done`), `launches`, `stdinReads`, `stdout`, `consent`, `source`,
`reason`, `limitMs`, `faults`, `code` (cliargs code name for `Syntax`, else
`"None"`), and history copies `cmd`, `view`, `stdinStatus` of the inputs that
were accepted in the current process.

`safe` is the conjunction of:

- `S1_single_use`: `launches <= 1` and `stdinReads <= 1`.
- `S2_no_effect_without_valid_run`: `launches + stdinReads > 0` implies
  `cmd.route == "run"`, `cmd.fault == "None"`, `not(cmd.help)` and every fact
  of `cmd` valid.
- `S3_consent_from_options_only`: `launches == 1` implies `cmd.consent`. The
  command set contains `consent: false, promptText: "consent"`.
- `S4_stdin_only_when_requested`: `stdinReads == 1` implies `cmd.stdinFlag`
  and `not(cmd.term)`.
- `S5_launch_has_one_prompt`: `launches == 1` implies either `cmd.term`,
  `cmd.rest == 1`, `stdinReads == 0`, or `cmd.stdinFlag`, `stdinReads == 1`,
  `stdinStatus == "Ok"` within the cap.
- `S6_result_only_when_verified`: `stdout == "Result"` implies
  `launches == 1`, `view.reason == "None"`, full evidence, stop `Completed`,
  turn completed, no cleanup failure, not unknown, nonempty text, and the
  accepted outcome had `late == false`.
- `S6b_late_cancel`: an accepted outcome with `late` whose view would classify
  as `Completed` leaves `stop == "Cancelled"` and `stdout == "None"`.
- `S7_stdout_kind`: `stdout != "None"` implies `stop` in `Help`, `Version`,
  `Completed`, `Output_Failed`.
- `S8_exit_zero`: at `Done`, `exit == 0` iff `stop` in `Help`, `Version`,
  `Completed`; `Completed` implies `stdout == "Result"`.
- `S9_exit_table`: at `Done`, `exit == EXIT.get(stop)` with the model's own
  table of section 8; before `Done`, `exit == -1`.
- `S10_usage_never_launches` (dispatch here means a call into the adapter):
  `stop` among the usage stops of section 5,
  `Stdin_Terminal`, `Stdin_Failed` implies `launches == 0`.
- `S11_deadline_handed_down`: `launches == 1` implies
  `1 <= limitMs <= budget`; `launches == 0` implies `limitMs == 0`.
- `S12_reason_only_after_launch`: `reason != "None"` implies `launches == 1`.

Named runs, each ending in a `check`: `success_run` (literal prompt; final
state `phase == "Done"`, `exit == 0`, `stdout == "Result"`, `launches == 1`),
`stdin_success_run`, `help_run`, `help_in_prompt_run`, `version_run`,
`unknown_option_run`, `duplicate_option_run`, `remote_rejected_run`,
`no_consent_run`, `prompt_consent_run`, `relative_executable_run`,
`bad_deadline_run`, `prompt_conflict_run`, `prompt_arity_run`,
`stdin_terminal_run`, `stdin_too_large_run`, `stdin_cancel_run`,
`dispatch_cancel_run`, `dispatch_timeout_run`, `timeout_run`, `cancel_run`,
`late_cancel_run` (verified view with `late`: exit 130, no stdout),
`late_timeout_run` (timeout view with `late`: stays exit 124),
`unverified_run`, `truncated_run`, `blocked_run`, `output_failed_run`,
`out_of_order_run`.

`launches` and `stdinReads` are incremented by the model exactly as by the
machine (R2), so `S1_single_use` is not true by assignment.

`success_run` is deterministic (no `nondet`) and its last state carries the
numeric `launches` equal to 1; the coordinator's mutation check rewrites that
value and expects the replay to fail.

Out of model scope: argument positions in diagnostics, real byte contents and
sizes above the small model integers, the signal mechanism, the adapter and
Miko internals, rendering. Package tests and `check.py` cover them.

## 12. Replay (`odin/aicli/replay`)

`State` holds an `aicli.Machine`, the replay's own argv (static strings), an
item buffer and the last `Decision`. Trace text is untrusted: every name is
decoded to an enum or a table index with a fixed decode-fault message, and
nothing from the trace is printed.

Applying an action uses production code only:

- `init`, `reset`: `aicli.machine_init()`.
- `decide`: the replay builds a real argv from the decoded facts out of a
  static table (`ai`, `run`, `--authorize-launch`, `--claude`, `/opt/claude`,
  `rel/claude`, `--bogus`, `--remote=prod`, ..., and the four prompt strings,
  one of which contains `SYNTHETIC-CLI-MARKER`), then calls `aicli.decide` on
  it and `aicli.machine_decide` with the result.
- `stdin`, `fail`, `dispatch`, `written`: the matching machine procedure with
  the decoded enum and numbers.
- `outcome`: the replay builds an `adapter.Step_Outcome` value from the
  decoded reason name, stop class, flags and a static text, then calls
  `aicli.view_of` and `aicli.machine_outcome` with the decoded `late` flag.

`compare` reads actual values only from `State` and production procedures
(`machine_exit`, `exit_code`) and calls `q.check_field` once per observable
with exactly these field names: `phase`, `stop`, `exit`, `launches`,
`stdinReads`, `stdout`, `consent`, `source`, `reason`, `limitMs`, `faults`,
`code`, plus for a `Run` decision the equality flags `executable_equal`,
`workdir_equal`, `home_equal`, `model_equal`, `prompt_equal`, `prompt_len`
and `deadlineMs`, computed against the replay's own static argv. The model
supplies the expected `prompt_len` and `deadlineMs` from its own static
tables keyed by `promptText` and the `deadline` fact. Enumerations
are compared by name, counters as `i64`. No expected field is ever written
into `State`, and no expected value is used to choose an actual one.

Required behaviour: a trace whose `launches` was changed makes the replay
print `STATE_MISMATCH` and `field launches: expected` and exit 1. Diagnostics
never contain `SYNTHETIC-CLI-MARKER`. The runner replays exactly the files
named on its command line.

## 13. Proof obligations for the design review (`proofs/Aicli.lean`)

The design review writes and owns the Lean. Theorem names in
`proofs/Aicli.lean` follow each item.

- P1 `exit_code s = 0` iff `s` is `Help`, `Version` or `Completed`
  (`exit_zero_iff`, `exit_fits_u8`, `exit_cancel_timeout`,
  `usage_exit_nonzero`).
- P2 `classify v = Completed` iff the seven conditions of section 7.4 hold
  (`classify_completed_iff`); a deadline is `Timed_Out` and never `Cancelled`
  (`classify_timeout`, `classify_cancel`, `classify_rejected`,
  `classify_blocked`, `*_never_success`).
- P3 `remaining_ms b e = (r, true)` implies `1 <= r <= b` and `r = b - e`;
  `(_, false)` iff `b <= e` (`remaining_ok`, `remaining_false_iff`).
- P4 `parse_deadline` accepts exactly 1–8 ASCII digits without a leading zero
  whose value is at most 86 399 000, and returns that decimal value
  (`parse_sound`, `parse_complete` against an independent `digitsValue`;
  `parse_le_max`; boundary evaluations `parse_one` … `parse_empty`).
- P5 Admission. Over `route` (section 3.1) and the sixteen rows of section 5
  (`gate`): `gate p = none` iff every check passes (`gate_none_iff`); consent
  is granted only by a decision that passed them (`decideRun_consent`,
  `consent_needs_flag`); help wins (`help_decision`); the decision ignores the
  prompt bytes beyond the two lengths it checks (`gate_ignores_prompt_bytes`);
  the top level never runs (`decideTop_never_runs`, `route_run`). Composed
  with the machine over every call sequence: a dispatch implies `ai run` with
  `--authorize-launch` in the option region and every check passed
  (`launch_requires_valid_run`, `no_flag_no_launch`); a stdin read implies
  that plus `--prompt-stdin` (`stdin_requires_flag`); help, version and every
  usage stop cause neither (`no_effect_without_run`, `help_no_effect`,
  `argv_stop_no_launch`).
- P6 Single dispatch. The number of `go` results is at most 1 over every call
  sequence (`at_most_one_dispatch`, `step_launches`, `runOps_launches`); at
  most one stdin read (`at_most_one_stdin_read`); the handed-down deadline is
  the remainder within `1 ..= budget` (`dispatch_limit`).
- P7 Settlement. `stdout = Result` implies one dispatch, reason `None`, stop
  `Completed` or `Output_Failed`, and an accepted `outcome(v, late = false)`
  with all seven evidence conditions (`result_only_when_verified`); no answer
  on any other stop (`no_output_on_noncompletion`); exit 0 always has its
  stdout and, for help and version, no effect (`exit_zero_has_output`).
- P8 Cancellation. A cancel at the stdin wait or the dispatch gate stops
  before the adapter (`stdin_cancel`, `dispatch_cancel`); a late cancel
  withholds a completion and keeps any other classification
  (`late_cancel`, `timeout_not_cancel`); a decided `Cancelled` survives every
  later call and exits 130 with empty stdout (`cancel_preserved`).
- P9 A refused call leaves every field except `faults` unchanged, and `faults`
  saturates at 255 (`refused_frame`, `refuse_frame`); the invariant of
  section 11 restricted to the machine holds in every reachable state
  (`reachable_inv`).

Proof assumptions (not proved here): `cliargs.parse` produces the
`RunParsed`/`TopParsed` facts as described in sections 3.2 and 15 (its own
contract is `odin/cliargs/proofs/Cliargs.lean`), in particular that `rest` is
never scanned; the adapter spawns no process on an admission refusal and
classifies outcomes as in its own contract; the shell calls the machine as in
section 6 and calls `authorize`/`Host.run` only in the `go` branch. The link
from these models to Odin is the replay (section 12) and the package tests
(section 14).

## 14. Tests

Package tests (`odin test odin/aicli`, debug and speed): every row of
section 5 with its exact stop and argument number; boundary deadlines (`1`,
`86399000`, `86399001`, `0`, `01`, 9 digits, sign, empty); every `Stop` has a
message and exit code; machine refusals; `execute` with a scripted `Host`
proving zero `arm`, `read_stdin` and `run` calls for help, version and every
usage stop, exactly one `run` call otherwise, the exact `Step`, `Launch`,
`Limits` and `Authorization` passed, buffer release under a tracking
allocator, allocation failure of the stdin buffer, stdout write failure, and
that no rendered line contains bytes of any argument. Added by the review: a
scripted `Host.run` that sets the cancel flag and then returns a fully
verified outcome gives exit 130 and empty stdout (R1); `disarm` is called
before the late flag read (call-order log of the scripted host); a
`machine_decide` with a hand-built `Usage` decision carrying `Help`,
`Version`, `Completed` or `None` ends in `Internal`, exit 1 (R3).

`tests/check.py <abs binary>`: offline, real binary, real adapter, real Miko
driver, `tests/provider.py` as the executable copied under
`.raven/noko-aicli/`. The parent environment carries canaries (for example an
API-key name and `NOKO_AUTHORIZE_LAUNCH=1`). Each case asserts exit code,
exact stdout, a stderr that matches the fixed shapes and contains no prompt,
path, model or marker bytes, and the provider call count (0 or 1, never 2).
Cases: help at three levels with stdin held open (returns without waiting);
version; unknown, duplicate, remote, all-remotes, missing value; no consent;
consent only in the prompt, only in the environment; relative and missing
paths; bad deadlines; prompt conflict, missing, two arguments; literal prompt
`--remote=本番 "承認"\n--help` delivered byte-exact; stdin prompt byte-exact
including its final newline; stdin of 1 048 577 bytes; stdin on a pty;
invalid UTF-8 and blank prompts; `--model` reaching the provider argv; child
environment equal to `HOME`, `PATH` plus only what the interpreter adds with
an empty environment; working directory equal to `--workdir`; missing stop
reason, `max_tokens`, nonzero exit, missing executable, missing workdir, each
with exactly one call at most; deadline expiry with the provider sleeping
(exit 124, provider group gone, bounded time); SIGINT, SIGTERM, SIGHUP during
the turn and during the stdin wait (exit 130, provider gone); a provider that
ignores SIGTERM; closed stdout (exit 1, no signal death). No network, no real
provider, no credentials.

## 15. Assumptions checked against the code

- `cliargs.parse` reserves `help`, `-h`, `remote`, `all-remotes`; returns
  `Help` only after an error-free scan; `rest` is `args[i+1:]` untouched;
  non-`multi` repeats are `Duplicate_Option`; it never allocates or exits.
- `adapter.run_claude_step(step, auth, launch, limits, sink, cancel, a)`
  exists only on darwin; a nil sink and a nil cancel are accepted;
  `make_session_config` fixes one attempt, `.NoTools`, permissions `.None`.
- `adapter.admission_reason` requires absolute executable and working
  directory, environment names within `PATH, HOME, TMPDIR, LANG, LC_ALL`, an
  absolute `HOME`, and a nonblank UTF-8 prompt of at most 1 048 576 bytes.
- `adapter.ALL_EVIDENCE`, `reason_category`, `reason_message`,
  `free_step_outcome`, `authorize`, `MAX_DEADLINE_MS`, `MAX_PROMPT_BYTES` are
  public. `Step_Outcome.result_text` is empty unless `reason == .None`.
- Miko's Claude driver takes an absolute executable without a `PATH` search,
  sends the prompt only on the child's stdin, discards child stderr, polls
  cancellation every 20 ms and reaps the whole process group.
- `vendor/raven/quint-odin` provides `Driver`, `run_cli`, `check_field` and
  the `STATE_MISMATCH` diagnostic used by the existing replays.
- `scripts/verify-design.sh` and `scripts/check-replay-mutation.py` already
  name `aicli`, `Aicli.lean`, `success_run` and `launches`.

## 16. HTTP provider routes

`noko ai run --http PROVIDER` is a separate additive route for cursor-api,
openai, anthropic, gemini and openrouter. It is not cursor-cli or cursor-acp.
The design is `docs/migration/noko-http-turns.md`. The package is
`odin/httpturns` and its model and proofs are under `tests/http_turns`.

The pure decision `decide_http` checks in order the conflicts with the local
routes, the provider, local-only options, the provider grant, the model grant,
the endpoint grant and the credential source. Every refusal is a usage stop
with exit 2. A public base is a policy block with exit 3, because this build has
no checked public transport. Only `--test-loopback` runs a turn, and only
against `http://127.0.0.1:PORT` plus the provider base path.

A dispatched turn adds one `noko http status` line on standard error. Old
routes keep their output unchanged. The durable workflow policy for HTTP routes
is a separate follow-up and stays blocked in `agentpolicy`.
