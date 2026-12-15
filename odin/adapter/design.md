# Noko adapter: authorized worker step over Miko

Design for package `adapter` (`odin/adapter`), Odin dev-2026-12, macOS. It runs one
authorized Noko worker agent step through the shipped Miko packages
`../../vendor/miko/agent` (turn core, protocol `1.0`) and `../../vendor/miko/claude`
(Claude Code CLI driver). No backward compatibility with the Rust adapter. This
document specifies contracts, invariants, theorems and acceptance checks only. It
contains no implementation and no proofs, and claims no executed verification.

Roles: design (this file); design review, `design-review.md` and
`proofs/Adapter.lean` by the reviewer; implementation and tests by the implementer;
implementation review separately. Every change stays inside `odin/adapter/`.

## 1. Sources read

| Source | What this design takes from it |
|---|---|
| `vendor/miko/agent/{types,machine,session,retry,scripted,redact,catalog}.odin` | The actual `run_turn` behaviour described in §2. |
| `vendor/miko/claude/{options,session,request,frames,bounds,life,wipe,json}.odin`, `claude/design.md`, `claude/tests/fixture/main.odin` (pin `421561a`) | The actual Claude driver limits, argv, environment allowlist, failure kinds and the offline fixture in §2 and §10. |
| `.raven/reference/riela/AgentGatewayACPV2Turn.swift` | Acceptance is not completion. A turn without a recognized stop reason is unknown, never success. Cancellation observed by the caller wins even when the stream finished. A deadline turns a cancelled turn into a timeout, and a turn that finished normally is not failed by a deadline that passed afterwards. The watchdog is always released (`defer`). |
| `.raven/reference/crates/services/noko-adapter/src/worker_exec.rs` (workload only) | The step shape (identity, model, prompt, system prompt), the rejection of MCP, session resume and confinement-breaking environment, the 8 MiB output cap, the 1800 s default deadline and the failure categories. |
| `scripts/check-noko.sh`, `scripts/verify-design.sh` | Fixed file layout and gate commands in §10. |

## 2. Facts about shipped Miko that the design depends on

These were read from the code, not assumed from Miko's design text. The implementer
must re-check each one and stop if any no longer holds.

1. `agent.run_turn(driver, config, input, sink, cancel, a)` is synchronous. It calls
   `open` at most once, `close` exactly once after a successful open, and at most
   `clamp_retry(config.retry).max_attempts` prompts. `clamp_retry` forces
   `max_attempts >= 1`, and `retry_eligible` needs `attempts < max_attempts`, so
   `retry = {1, 0, 0}` gives exactly one prompt, no wait and no use of `driver.wait`.
2. `validate_request` rejects, before open, any `tool_policy != .NoTools`,
   `permissions != .None`, `web_search`, bad protocol version, duplicate or empty
   environment names, a blank prompt without images, and missing callbacks.
3. A false return from the host sink, or a true cancel poll, latches cancellation.
   The outcome is then `err.kind = .Cancelled` with an empty message and
   `unknown_outcome` copied from the driver's error. Miko does not say why it was
   cancelled. The adapter must record the cause itself.
4. Success means `outcome.err.kind == .None` and a nonblank `result.result_text`
   owned by `a`. `stop_reason` may be empty. The Claude driver copies it only when
   the result frame carries a nonempty string.
5. The core appends every `TextDelta` to its answer buffer before delivery and does
   not bound it. Only the Claude driver bounds raw stdout (`max_turn_bytes`). An
   injected driver is therefore unbounded unless the adapter refuses events before
   they reach the core.
6. A close failure does not change the primary outcome. It is returned in
   `close_error` and, when the sink is still live, as one `Warning` whose text is the
   driver's scrubbed close message.
7. Miko scrubs only values of `api_key_env`, `extra_env` and base `env` entries whose
   names contain KEY, TOKEN, SECRET or PASSWORD. With the environment this adapter
   allows (fact 9) that set is empty, so Miko performs no content scrubbing here and
   holds no text back.
8. `claude.driver(options)` stores the `^Options` in `Driver.ctx`. `open` snapshots
   it. Limits: times at most 86 400 000 ms, `max_frame_bytes <= max_turn_bytes <=
   67 108 864`. The request (prompt plus system prompt, JSON encoded, plus LF) must
   fit `max_frame_bytes` or the prompt fails `.InvalidParams` after open. JSON
   escaping expands a byte to at most six.
9. The Claude driver builds the child environment only from `PATH`, `HOME`, `TMPDIR`,
   `LANG` and `LC_ALL` found in `config.env`. Other base entries are silently not
   forwarded. It rejects any `arguments`, `provider_name`, `base_url`, `api_key_env`,
   resume id, reuse, effort other than `.Unset`, images, schema and effort override
   with `.UnsupportedCapability`. It resolves the bare name `claude` through `PATH`
   with `access(2)`. It never retries internally. Each prompt reaps its child before
   returning, so `close` has no live process.
10. The Claude driver emits `PermissionDenied` and fails `.UnsupportedCapability` on
    any control request, tool use, tool result or nonempty `permission_denials`. Its
    argv always carries `--tools ""`, `--permission-mode dontAsk`,
    `--strict-mcp-config` with an empty server map and `--no-session-persistence`.
11. The Claude driver is Darwin only (`sys_darwin.odin`). Real CLI compatibility is
    unverified upstream and stays unverified here.
12. Pin `421561a` (was `f7aadba`). `open` refuses, before copying anything, a
    `working_dir` of 1024 bytes or more (`PATH_MAX_BYTES`) and an environment or
    argument vector whose total storage passes 128 KiB (`ARG_ENV_BYTES_LIMIT`) or 256
    entries. The argv budget assumes the longest model (128 bytes). `open` then
    requires that the working directory exists, is a directory and is searchable.
    Each failure is `.InvalidParams`. A missing absolute executable is not checked
    at open: `posix_spawn` fails in `prompt` with `.Process`, code `ENOENT` (2).
    `Closed` is absorbing in the lifecycle (`life_step`): a second `close_session` or
    a `prompt` on a closed handle returns `.Internal`. stdout that ends inside a line
    at EOF, or that a descendant holds open behind a partial line after the leader
    exits, is `.Protocol` (`P_UNTERMINATED`). Output still arriving after the
    bounded drain is `.Protocol` (`P_OUTPUT_AFTER_EXIT`). A frame or field of the
    wrong JSON type is `.Protocol` (`P_BAD_FIELD`), including a non-string
    `stop_reason`. A null or missing `stop_reason` is absent, not an error. The
    post-exit drain polls cancel before each read (`poll_cancel`), and `decide`
    polls cancel before and after the final `ResponseSnapshot`, so a cancel seen
    there returns `.Cancelled`. Every one of these failures reaches the adapter as
    a Miko error kind or a recorded cause, never as success.
13. Core allocation failure while buffering an event (review round 3, F6).
    `core_emit` (`agent/session.odin`) appends every stream event to the answer
    buffer, guards and queue from `a`. When one of those allocations fails,
    `turn_fail_oom` sets `t.oom` and `core_emit` returns false. It records no
    cancellation and calls no host callback. The Claude driver reacts to any false
    emit with its first latch, `.Cancelled` "event sink stopped"
    (`claude/frames.odin` `emit`, `claude/session.odin` `decide`), and stops
    emitting. After the prompt returns, `turn_drive` tests `t.oom` before the
    driver's error and reports `fatal`. `machine_prompt_done` tests `fatal` before
    `cancelled`, so the verdict is `.Failure` and `agent.Outcome.err.kind` is
    `.OutOfMemory` with `attempts == 1`. The adapter therefore sees a wrapped
    prompt error `.Cancelled` with no recorded cause, and a core error
    `.OutOfMemory`. Every other reason for `core_emit` to refuse comes with an
    adapter cause: `t.cancelled` is set only by Miko's cancel poll (the adapter's
    cancel wrapper returns true only after it records a cause) or by a false host
    sink (the host-side wrapper records `Sink_Closed`). A refusal outside
    `Prompting` is a violation in the adapter's own machine first. So `t.oom` is
    the only cause-less refusal by the core. `sanitize_error`
    (`agent/redact.odin`) can also replace a `.Failure` error by `.OutOfMemory`
    when copying its message fails.

## 3. Scope

In scope: one fresh text turn for route `Claude_Code`, with an injected Miko driver
or the concrete Claude driver, mapped to one `Step_Outcome`, with cleanup complete
before return.

Rejected explicitly, never ignored: every other route, tools, MCP servers, web
search, session resume or reuse, output schema, images, effort, extra arguments,
base URL or provider overrides, authored environment, any permission level other
than deny-all.

Out of scope: command and plugin nodes, prompt template composition, output schema
validation, wire encoding of the worker reply, sandbox construction, credential
handling, model discovery, retries (the host decides, with a new authorization).

## 4. Public contract

Names and field order are the contract. Bodies are the implementer's.

```odin
package adapter

import "core:mem"
import agent  "../../vendor/miko/agent"
import claude "../../vendor/miko/claude"   // only in the darwin-tagged file

Route      :: enum u8 { Unspecified, Claude_Code }
Permission :: enum u8 { Unspecified, Deny_All }
Feature    :: enum u8 {
    Mcp, Web_Search, Session_Resume, Session_Reuse, Output_Schema,
    Images, Effort, Extra_Arguments, Provider_Override, Authored_Environment,
}
Auth_State :: enum u8 { Fresh, In_Flight, Spent }

Step_Identity :: struct {
    workflow_execution_id, step_id, node_id: string,
    execution_index: u32,
}

// Issued by the host for exactly one dispatch. The adapter alone changes `state`.
Authorization :: struct {
    identity:   Step_Identity,
    route:      Route,
    permission: Permission,      // ceiling granted by the host
    state:      Auth_State,
}
authorize :: proc(identity: Step_Identity, route: Route, permission: Permission) -> Authorization

// Authored, untrusted. Borrowed through return.
Step :: struct {
    identity:      Step_Identity,
    route:         Route,
    permission:    Permission,          // must be stated; zero value is rejected
    model:         string,              // optional
    prompt:        string,
    system_prompt: string,              // optional
    tools:         agent.Tool_Policy,   // zero value .NoTools is the only accepted one
    requested:     bit_set[Feature; u16], // set by the host decoder; must be empty
}

// Host-owned, trusted. Borrowed through return.
Launch :: struct {
    executable:  string,                // absolute path, never a bare name
    working_dir: string,                // absolute path
    env:         []agent.Env_Entry,     // explicit, nonempty
}

Limits :: struct {
    deadline_ms:      u64,   // 0 selects 1 800 000; valid 1 ..= 86 399 000
    max_result_bytes: u64,   // 0 selects 8 388 608; valid 1 ..= 33 554 432
    max_stream_bytes: u64,   // 0 selects 33 554 432; valid 1 ..= 67 108 864,
                             // and at least 2 * max_result_bytes (review R4)
    max_events:       u32,   // 0 selects 262 144; valid 1 ..= 16 777 216
}

Clock :: struct { ctx: rawptr, now_ms: proc(ctx: rawptr) -> u64 }  // monotonic; nil selects core:time ticks

Reason   :: enum u8 { /* §6, in that order */ }
Category :: enum u8 { None, Invalid_Input, Policy_Blocked, Cancelled, Timeout,
                      Provider_Error, Invalid_Output, Internal }
Stop_Class :: enum u8 { Absent, Completed, Truncated, Refused, Tool, Unrecognized }
Evidence :: enum u8 { Admitted, Opened, Prompt_Ok, Closed_Ok, Core_Ok, Stop_Ok,
                      Result_Ok, No_Violation, No_Cause }
Counts :: struct {
    opens, prompts, closes, events: u32,
    late_events, delivered: u32,      // saturating at max(u32), never wrap (review R7)
    stream_bytes: u64,
}

Step_Outcome :: struct {
    reason:      Reason,              // .None means completed
    category:    Category,
    miko_kind:   agent.Error_Kind,    // §6 "Diagnostic kind", else .None
    code:        i64,                 // that error's numeric code, else 0
    stop:        Stop_Class,
    unknown_outcome, retry_safe, cleanup_failed, turn_completed: bool,
    result_text: string,              // owned by `a`; empty unless reason == .None
    usage:       agent.Usage,         // zero unless reason == .None
    evidence:    bit_set[Evidence; u16],
    counts:      Counts,
}

run_step :: proc(driver: agent.Driver, step: Step, auth: ^Authorization, launch: Launch,
                 limits: Limits, clock: Clock, sink: agent.Event_Sink, cancel: agent.Cancel,
                 a: mem.Allocator) -> Step_Outcome

// Darwin only. Builds claude.Options on its own stack and calls run_step.
run_claude_step :: proc(step: Step, auth: ^Authorization, launch: Launch, limits: Limits,
                        sink: agent.Event_Sink, cancel: agent.Cancel,
                        a: mem.Allocator) -> Step_Outcome

free_step_outcome :: proc(outcome: ^Step_Outcome, a: mem.Allocator)

parse_route      :: proc(id: string) -> (Route, bool)   // exactly "claude-code-agent"
reason_category  :: proc(r: Reason) -> Category
reason_message   :: proc(r: Reason) -> string            // static literal
```

`run_claude_step` passes `claude.Options{timeout_ms = deadline_ms + 1000,
max_frame_bytes = 8 388 608, max_turn_bytes = 67 108 864}` and leaves grace and
reap at Miko's defaults. Review R5: the driver's turn budget counts raw stdout
JSON, including framing, escapes, partial-message deltas, assistant snapshots and
the result frame, each of which repeats the answer. It also counts the driver's
retained copies. Tying it to `max_stream_bytes` would fail realistic answers well
below `max_result_bytes` as `Protocol_Failed`. The driver cap is therefore Miko's
maximum, a memory backstop. The adapter's event-level stream and event budgets
stay authoritative for what reaches Miko's core. The driver timeout is a backstop for a
stalled loop. The adapter deadline is the authority (§7). The frame size guarantees
that an admitted prompt (at most 1 048 576 raw bytes with the system prompt, §5)
always fits after JSON escaping, so the request is never rejected after open.

The parameter list of `run_step` is long on purpose. Each argument has a different
owner, and a bundling struct would hide that. A reviewer may ask for a struct. That
is a naming change, not a semantic one.

## 5. Admission

Admission is pure and allocation free. It makes zero driver calls and zero sink
calls. Checks run in this order and the first failure decides the reason.

| # | Check | Reason on failure |
|---|---|---|
| 1 | `auth.state == .Fresh` | `Duplicate_Dispatch`. `auth.state` is left unchanged. |
| 2 | From here on `auth.state` becomes `.In_Flight` and ends `.Spent`, whatever happens. | |
| 3 | All three driver callbacks non-nil | `Invalid_Driver` |
| 4 | Identity: each string 1..=256 bytes, valid UTF-8, no byte below 0x20 and no 0x7F. `execution_index >= 1` | `Invalid_Identity` |
| 5 | `step.identity` equals `auth.identity` byte for byte, and `step.route == auth.route` | `Authorization_Mismatch` |
| 6 | `step.route == .Claude_Code` (enum value in range) | `Unsupported_Route` |
| 7 | `step.permission != .Unspecified` and `auth.permission != .Unspecified` | `Permission_Required` |
| 8 | `step.permission == .Deny_All`, in range, and not above `auth.permission` | `Permission_Escalation` |
| 9 | `step.tools == .NoTools` | `Tools_Unavailable` |
| 10 | `step.requested == {}` | `Unsupported_Feature` |
| 11 | Prompt nonblank under both Miko's ASCII `is_blank` and the Claude driver's Unicode `strings.trim_space` (allocation free), valid UTF-8, no NUL. `len(prompt) + len(system_prompt) <= 1 048 576`. System prompt valid UTF-8, no NUL | `Invalid_Prompt` |
| 12 | Model empty, or 1..=128 ASCII bytes matching `[A-Za-z0-9][A-Za-z0-9._:-]*` | `Invalid_Model` |
| 13 | Executable starts with `/`, at most 4096 bytes, valid UTF-8, no NUL | `Invalid_Executable` |
| 14 | Working directory starts with `/`, at most 1023 bytes (Miko fact 12), valid UTF-8, no NUL | `Invalid_Working_Dir` |
| 15 | Every `launch.env` name is one of `PATH`, `HOME`, `TMPDIR`, `LANG`, `LC_ALL` | `Environment_Not_Allowed` |
| 16 | Environment nonempty, names unique, values at most 4096 bytes, valid UTF-8, no NUL. `HOME` present and absolute | `Invalid_Environment` |
| 17 | Limits in range after defaults, and `max_stream_bytes >= 2 * max_result_bytes` | `Invalid_Limits` |
| 18 | Host cancel poll is false | `Cancelled` |

Decisions worth a reviewer's attention:

* An authorization is single use. A step that fails checks 3 to 18 still spends it.
  A retry, a corrected step and a re-run each need a new authorization. This is what
  makes "at most one dispatch per authorization" hold without a ledger or allocation.
* The adapter performs no file system access. It does not test that the executable
  or directory exists. The driver reports that.
* Check 15 exists because Miko silently drops other base names (fact 9). The adapter
  refuses instead of dropping.
* Checks 13, 14 and 16 keep every admitted launch inside Miko's open-time storage
  budget (fact 12): an executable of at most 4096 bytes, five entries of at most
  4096-byte values and the fixed argv with a 128-byte model total well under
  128 KiB and 256 entries. A working directory of 1024 bytes or more is refused here
  instead of becoming a `Driver_Rejected` after a dispatch.
* An `Authorization` is not thread safe. The host serializes use of one value. A
  re-entrant `run_step` on the same value (for example from a sink callback) sees
  `.In_Flight` and returns `Duplicate_Dispatch`.
* Single use is per `Authorization` value (by pointer). Odin cannot stop the host
  from copying a `.Fresh` value, and a copy is a second capability. The host must
  issue one value per dispatch and pass it only by pointer. It must never copy or
  re-create one for the same step identity. Without a ledger the adapter cannot
  detect a copy. This is a stated host obligation, not a proven property (review
  R8).
* `Reason` values produced by admission are a closed subset (the 16 admission
  reasons of §6 plus `Cancelled`). `machine_admit` takes that subset, never `.None`, so an
  admission refusal can never be read as success (Lean `AdmitReason`).

The plan handed to Miko on admission is fixed apart from borrowed strings:
`agent.default_config(.ClaudeCode)` with `model`, `system_prompt`, `working_dir`,
`executable`, `env = launch.env`, `retry = {1, 0, 0}`, and every other field zero
(`arguments`, `extra_env`, `base_url`, `provider_name`, `api_key_env`, `effort =
.Unset`, `tool_policy = .NoTools`, `permissions = .None`, `web_search = false`,
`vendor_session_id`, `session_reuse = false`). `Turn_Input` carries the prompt only.

## 6. Outcome mapping

`reason_message` returns a fixed literal per reason. No driver message, prompt,
environment value, path, model name or session id is ever copied into a
`Step_Outcome` or passed to the sink as diagnostic text. `miko_kind` and `code` are
the only driver-derived diagnostics.

| Reason | Category | Meaning |
|---|---|---|
| `None` | None | Completed with full evidence |
| `Duplicate_Dispatch`, `Authorization_Mismatch`, `Unsupported_Route`, `Permission_Required`, `Permission_Escalation`, `Tools_Unavailable`, `Unsupported_Feature`, `Environment_Not_Allowed` | Policy_Blocked | Admission refusal |
| `Invalid_Driver`, `Invalid_Identity`, `Invalid_Prompt`, `Invalid_Model`, `Invalid_Executable`, `Invalid_Working_Dir`, `Invalid_Environment`, `Invalid_Limits` | Invalid_Input | Admission refusal |
| `Cancelled`, `Sink_Closed` | Cancelled | Host cancel, or the host sink returned false |
| `Timed_Out` | Timeout | Adapter deadline |
| `Output_Exceeded` | Invalid_Output | Stream bytes, event count or result size over limit |
| `Permission_Denied` | Policy_Blocked | The driver reported a permission or tool request |
| `Driver_Rejected` | Invalid_Input | Miko `.UnsupportedProtocolVersion`, `.InvalidParams`, `.EnvNotProvided`, `.EnvConflict` |
| `Capability_Blocked` | Policy_Blocked | Miko `.UnsupportedCapability`, `.InterruptUnsupported` |
| `Process_Failed` | Provider_Error | Miko `.Process` |
| `Transport_Failed` | Provider_Error | Miko `.Transport` |
| `Driver_Cancelled` | Provider_Error | Miko `.Cancelled` with no cause recorded by the adapter, unless Miko's core reported `.OutOfMemory` (D4a) |
| `Driver_Internal` | Provider_Error | Miko `.Internal` |
| `Protocol_Failed` | Invalid_Output | Miko `.Protocol`, `.Codex` |
| `Empty_Response` | Invalid_Output | Miko `.EmptyResponse` |
| `Out_Of_Memory` | Internal | Miko `.OutOfMemory`, including a cause-less driver `.Cancelled` caused by Miko's core running out of memory (D4a) |
| `Cleanup_Failed` | Provider_Error | Miko `.CloseTimeout`, or close failed on an otherwise complete turn |
| `Truncated` | Invalid_Output | Stop reason `max_tokens` |
| `Refused` | Provider_Error | Stop reason `refusal` |
| `Tool_Stop` | Policy_Blocked | Stop reason `tool_use` or `pause_turn` |
| `Unverified` | Invalid_Output | Stop reason absent or not recognized |
| `Invalid_Result` | Invalid_Output | Result text is not valid UTF-8 |
| `Contract_Violation` | Internal | Miko or the driver broke a call-order rule (§7) |

Stop reasons are compared by exact bytes: `end_turn` and `stop_sequence` are
`Completed`, `max_tokens` is `Truncated`, `refusal` is `Refused`, `tool_use` and
`pause_turn` are `Tool`, the empty string is `Absent`, anything else is
`Unrecognized`.

### Terminal evidence

`reason == .None` holds exactly when all nine evidence bits are set:

| Bit | Set when |
|---|---|
| `Admitted` | §5 passed |
| `Opened` | the wrapped `open` returned `.None` with a non-nil handle |
| `Prompt_Ok` | the wrapped `prompt` returned `.None`, once, and no wrapped `open` or `prompt` returned an error |
| `Closed_Ok` | the wrapped `close` ran once and returned `.None` |
| `Core_Ok` | `agent.Outcome.err.kind == .None` and `agent.Outcome.attempts == 1` |
| `Stop_Ok` | stop class is `Completed` |
| `Result_Ok` | result text is valid UTF-8 and at most `max_result_bytes` |
| `No_Violation` | `faults == 0` and no violation flag (leak, refused out-of-order call, event outside `Prompting`) is set. It does not include the success counts (review R2) |
| `No_Cause` | no stop cause was recorded before `run_step` returns |

Opens, prompts and closes each equal to 1 follow from `Opened`, `Prompt_Ok`,
`Closed_Ok` and S1. They are not a separate bit.

### Decision list

`classify` is a pure total function of the recorded facts. The first matching row
wins.

| # | Condition | Reason |
|---|---|---|
| D1 | admission reason is set | that reason |
| D2 | `No_Violation` is clear | `Contract_Violation` |
| D3 | a cause is recorded | `Host_Cancel` gives `Cancelled`, `Sink_Closed` gives `Sink_Closed`, `Deadline` gives `Timed_Out`, `Output_Limit` and `Event_Limit` give `Output_Exceeded`, `Permission_Denied` gives `Permission_Denied` |
| D4a | the first wrapped open or prompt error is `.Cancelled` and `agent.Outcome.err.kind == .OutOfMemory` | `Out_Of_Memory` |
| D4 | open or prompt returned an error | mapped from its Miko kind |
| D5 | `agent.Outcome.err.kind != .None` | mapped from that kind |
| D6 | close failed | `Cleanup_Failed` |
| D7 | stop class is not `Completed` | `Truncated`, `Refused`, `Tool_Stop`, or `Unverified` for `Absent` and `Unrecognized` |
| D8 | result is oversized, or not UTF-8 | `Output_Exceeded`, `Invalid_Result` |
| D9 | opened, prompt ok, close ran and `attempts == 1` | `None` |
| D10 | otherwise (inconsistent facts, for example Miko success without an observed open, prompt or close) | `Contract_Violation` |

D2 tests only `No_Violation` as redefined above. An open failure (opens 1,
prompts 0) therefore reaches D4 and maps from its Miko kind. It is not a contract
violation (review R2). D10 makes `classify` total over the whole `Facts` domain
with `None` only under full evidence (Lean `classify_none_iff`).

D4a (review round 3, F6). With no recorded cause, a driver `.Cancelled` can only
be the driver's reaction to a cause-less refusal by Miko's core, or a cancellation
the driver decided on its own. Miko fact 13 shows that the only cause-less core
refusal is a local allocation failure, and that Miko then reports `.OutOfMemory`.
Without D4a the local fault was reported as `Driver_Cancelled`, category
`Provider_Error`, and blamed the provider. D4a is deliberately narrow:

* It sits after D1 to D3. Admission refusals, violations and every recorded cause
  (host cancel, sink closed, deadline, output and event limits, permission
  denial) still win (Lean `revision_only_cell`, `cause_beats_oom`).
* It needs exactly a driver `.Cancelled`. Any other driver error keeps its own D4
  mapping even when Miko's core also ran out of memory, because the driver
  reported a fault of its own (Lean `unrelated_inner_fault`).
* It needs exactly Miko `.OutOfMemory`. A cause-less driver `.Cancelled` with any
  other core error, including Miko `.Cancelled`, stays `Driver_Cancelled` (Lean
  `genuine_driver_cancel`).
* Outside that one cell, `classify` is unchanged from round 2 (Lean
  `revision_conservative`).
* A driver that returns `.None` after the refused event already reached D5 and
  `Out_Of_Memory` before this change. A core out-of-memory before open (Miko's
  secret collection) makes no wrapped call and also reaches D5.

Known imprecision, accepted: when a driver cancels on its own and Miko then fails
to copy that error's message (`sanitize_error`), Miko also reports
`.OutOfMemory`, and D4a gives `Out_Of_Memory`. A real local allocation failure
happened in that run, so the report is not false, and both reasons are non-success
and never retried. Telling the two apart would need a new recorded fact (a
cause-less core refusal). That is not worth a machine change.

### Diagnostic kind

`miko_kind` and `code` are chosen in this order:

1. When the first wrapped open or prompt error is `.Cancelled` and
   `agent.Outcome.err.kind == .OutOfMemory`: Miko's outcome error
   (`.OutOfMemory`, its code).
2. Otherwise the first wrapped open or prompt error.
3. Otherwise `agent.Outcome.err`.
4. Otherwise the close error.

So when D4a, D4 or D5 decides, the reason is exactly the mapping of `miko_kind`
(Lean `reason_matches_diag`). Rule 1 applies whatever the reason. Under a recorded
cause the reason still comes from D3, and `miko_kind` reports the allocation
failure.

Flags:

* `unknown_outcome` is true only when a prompt started, the reason is not `None`,
  and either the reason is `Unverified` or `Contract_Violation`, or the driver's
  error (as seen at the wrapped prompt, else in `agent.Outcome.err`) had
  `unknown_outcome` set.
* `retry_safe` is true only when the reason is `Transport_Failed`, the driver marked
  the error retryable with a known outcome, and no event was accepted. It is advice
  to the host. The adapter never retries.
* `cleanup_failed` is true whenever close returned an error, whatever the reason.
* `turn_completed` is true when the inner driver's `prompt` returned `.None`,
  whatever Miko did afterwards. A cancelled or unverified step can have completed
  work behind it, and the host must know. (Review R3: the earlier "`Prompt_Ok` and
  `Core_Ok`" was always false after a late cancel, because Miko's post-prompt poll
  turns that case into `.Cancelled`.)
* On every reason other than `None`, `result_text` is empty and `usage` is zero. The
  text Miko returned is freed, not exposed.
* Under D4a the flags follow the general rules: `retry_safe` is false (the reason
  is not `Transport_Failed`), `turn_completed` is false (the inner prompt returned
  `.Cancelled`), `unknown_outcome` follows the driver's flag on the wrapped prompt
  error, `cleanup_failed` follows the close, and no output is exposed (Lean
  `oom_rule_outcome`).

Consequence the owner should confirm: a real Claude Code build that reports a
successful result frame with a null or missing `stop_reason` yields `Unverified`,
not success. This follows the Riela rule literally. It cannot be checked offline.

## 7. Execution model

### Pure machine and effect shell

`machine.odin` and `plan.odin` hold pure procedures over plain values: no I/O, no
clock, no allocation, no callbacks, no Miko calls (they use Miko's enum types only).
`run.odin` is the effect shell. It owns one `Run` value on the stack of `run_step`,
and it is the only place that calls the driver, the sink, the cancel poll, the clock
and `agent.run_turn`. Every decision the shell acts on is the return value of a
machine procedure. Replay drives those same procedures.

```odin
Phase :: enum u8 { Idle, Admitted, Opening, Ready, Prompting, Prompted, Closing, Closed, Done }
Cause :: enum u8 { None, Host_Cancel, Sink_Closed, Deadline, Output_Limit, Event_Limit, Permission_Denied }

machine_init        :: proc(max_stream_bytes: u64, max_events: u32) -> Machine
machine_admit       :: proc(m: ^Machine, auth: ^Auth_State, preflight: Reason) -> bool
machine_cancel      :: proc(m: ^Machine, cause: Cause)           // first cause wins; no effect in Idle or Done
machine_stopping    :: proc(m: ^Machine) -> bool                 // a cause is recorded
machine_open_start  :: proc(m: ^Machine) -> bool
machine_open_done   :: proc(m: ^Machine, kind: agent.Error_Kind)
machine_prompt_start:: proc(m: ^Machine) -> bool
machine_event       :: proc(m: ^Machine, kind: agent.Event_Kind, bytes: u64) -> bool
machine_delivered   :: proc(m: ^Machine, accepted: bool)
machine_prompt_done :: proc(m: ^Machine, kind: agent.Error_Kind, deadline_expired: bool)
machine_close_start :: proc(m: ^Machine) -> bool
machine_close_done  :: proc(m: ^Machine, kind: agent.Error_Kind)
machine_leak        :: proc(m: ^Machine)                         // core returned while a handle was held
machine_finish      :: proc(m: ^Machine, auth: ^Auth_State, core: Core_Report) -> Reason
machine_safe        :: proc(m: ^Machine) -> bool
classify            :: proc(f: Facts) -> Reason
budget_accept       :: proc(used, n, cap: u64) -> (new_used: u64, ok: bool)
deadline_at         :: proc(start_ms, budget_ms: u64) -> u64     // saturating
deadline_expired    :: proc(deadline_ms, now_ms: u64) -> bool
```

Close obligation. The phase that holds the inner handle owns the obligation to
close it: `Ready`, `Prompting`, `Prompted` and `Closing` hold it, no other phase
does. `machine_close_start` moves `Ready` or `Prompted` to `Closing` and is the
moment the wrapped close is invoked. It does not change `closes`, and the handle is
still held in `Closing`, because the inner close has not returned. In `Closing`
`closes` is still 0. `machine_close_done` alone releases the handle, increments
`closes` to 1 and moves to `Closed`, whatever the close returned. So `held`
implies `closes == 0`, `Closing` implies `held`, and at most one close is invoked
(`machine_close_start` requires `closes == 0` and not `Closing`). `Closed` holds no
handle and is also where a refused admission (checks 3 to 18), a failed open and
an open refused after a cause wait for `machine_finish`. Lean names this phase
`released`. `Opening` holds no handle and has made no prompt and no close.

`Core_Report` holds `agent.Outcome.err.kind`, `attempts`, the stop class and the
result class. `Facts` is the scalar summary `classify` reads. An illegal call
changes nothing except a `faults` counter, as in Miko's machine. A nonzero `faults`
clears `No_Violation`.

### Interposition

The shell gives `agent.run_turn` its own driver, sink and cancel, each wrapping the
caller's:

* **Driver wrapper.** `open`, `prompt` and `close` ask the machine first. A refused
  call returns `.Internal` (not retryable) without reaching the inner driver. The
  handle Miko sees is the address of `Run`. The inner handle stays inside it. `wait`
  is nil. A second open, a second prompt (a retry Miko should never attempt with one
  attempt), a prompt without a handle and a second close are refused and recorded as
  violations. An open or prompt requested after a cause is recorded is refused
  without a violation (cancellation propagation, Lean `no_call_after_cause`). An
  inner open that returns `.None` with a nil handle is reported to Miko as
  `.Protocol` and leaves `Opened` clear. `closes` counts completed inner closes
  (incremented in `machine_close_done`, as in Miko's machine).
* **Driver-side sink** (between the inner driver and Miko's core). Each event goes
  to `machine_event` with its kind and text length before Miko sees it. A refused
  event is not forwarded and the wrapper returns false. Refusal happens when a cause
  is already recorded (counted in `late_events`), when `stream_bytes + bytes` would
  pass `max_stream_bytes` (`Output_Limit`), when the event count would pass
  `max_events` (`Event_Limit`), and for every `PermissionDenied` event
  (`Permission_Denied`). An event outside the `Prompting` phase is refused and is a
  violation. Every event kind is charged its text length, including the
  `ResponseSnapshot` that the Claude driver emits after the child exits with the
  whole chosen answer (`claude/session.odin` `decide`). The answer is therefore
  charged about twice, once as deltas and once as the snapshot. Check 17 requires
  `max_stream_bytes >= 2 * max_result_bytes` so that a result within its own cap is
  never refused by the stream cap through double counting alone (review R4).
  Thinking text still counts, so a step with heavy thinking needs a larger stream
  budget. `late_events` uses a saturating increment.
* **Host-side sink** (between Miko's core and the caller's sink). It replaces the
  text of `Warning` and `PermissionDenied` events with a fixed literal, forwards
  text, thinking, snapshot and usage events unchanged, counts `delivered`
  (saturating), and records `Sink_Closed` when the caller's sink returns false. A
  nil caller sink accepts everything.
* **Cancel wrapper.** Returns true once any cause is recorded. Otherwise it polls
  the caller's cancel (recording `Host_Cancel`). Then, only while the deadline is
  live, it reads the clock and records `Deadline` when `deadline_expired`. The
  deadline is live in phases `Admitted`, `Opening`, `Ready` and `Prompting`, and
  closes when the wrapped prompt returns (`machine_prompt_done` moves to
  `Prompted` before the wrapper returns to Miko). A nil caller poll never cancels.

  Review R1: without the live window the design contradicted itself. Miko polls
  the cancel immediately after every prompt returns (`turn_sync_cancel` in
  `agent/session.odin` `turn_drive`). A clock check there would turn a prompt that
  succeeded just after the deadline into `.Cancelled` and then `Timed_Out`. That
  breaks the Riela rule and the "Deadline" unit-test row. Inside the inner prompt,
  the Claude driver's own `decide` still polls cancel after the child exits. A
  deadline crossing there is a deadline before the prompt returned, so it is
  `Timed_Out`, consistent with Riela.

### Sequence

1. Read the clock once and compute `deadline_at`. Run admission. On refusal go to 6.
2. Call `agent.run_turn` with the plan of §5 and the three wrappers.
3. When the wrapped prompt returns an error and no cause is recorded, read the clock
   once. If the deadline has passed, record `Deadline`. A prompt that returns
   success is never failed by the deadline.
4. When `run_turn` returns while the machine still holds a handle, call
   `machine_leak`, then close the inner handle through the wrapper. Cleanup does not
   depend on Miko being correct.
5. Poll the caller's cancel one last time. If it is set and no cause is recorded,
   record `Host_Cancel`. As in Riela, cancellation seen before return wins over a
   finished turn. The first recorded cause wins. A deadline recorded before a host
   cancel gives `Timed_Out`, and a host cancel recorded first gives `Cancelled`.
   Riela orders these by the watchdog's flag instead. The difference is
   deliberate: first-cause-wins is deterministic and replayable.
6. `machine_finish` computes the reason and sets `auth.state = .Spent`. On `None`
   the shell moves `result_text` out of the `agent.Outcome`. It then calls
   `agent.free_outcome` on what remains and returns.

### Cancellation and join

Cancellation is cooperative and propagates by polling: the inner driver polls
Miko's cancel, which polls the wrapper, which polls the caller. `run_step` never
returns while the inner driver holds a session. It has no join timeout, no detached
worker and no abandon path. The time to return after a cause is recorded is bounded
by the driver, not by the adapter. For the Claude driver that is one 20 ms poll
slice plus grace plus reap under normal scheduling, and it is not a hard bound
(Miko keeps ownership until the kernel reports the exit). An injected driver that
never polls and never returns blocks `run_step`. That is a driver defect the adapter
does not mask.

The deadline covers admission to prompt return. It is cooperative for injected
drivers. `run_claude_step` adds the driver's own timeout as a backstop one second
later. If the backstop fires, step 3 records `Deadline`, so the reason is still
`Timed_Out`.

## 8. Invariants and theorems

Each statement names where it is checked. "Lean" means `proofs/Adapter.lean` over
natural numbers below 2^64, without `sorry`, admits or new axioms. "Quint" means
invariant `safe` in `adapter.qnt`. "Test" means `odin test odin/adapter`. Lean
statements cover arithmetic and the decision functions as mathematical models. They
say nothing about Odin compilation, memory safety, Miko or process behaviour. The
link from model to production is the boundary-vector and exhaustive tests named
here.

Arithmetic and decision theorems (Lean, mirrored by Test):

* **T1 budget.** For `used <= cap`: `budget_accept` succeeds iff `n <= cap - used`.
  On success the new value is `used + n <= cap`. On failure the value is unchanged.
  No intermediate exceeds 2^64 - 1.
* **T2 budget fold.** Folding `budget_accept` from 0 over any list, skipping
  failures, ends at most `cap` and equals the sum of the accepted elements.
* **T3 deadline.** `deadline_at = min(2^64 - 1, start + budget)`. For `now >= start`
  and `start + budget < 2^64`: `deadline_expired` iff `now - start >= budget`.
  Expiry is monotone in `now`.
* **T4 completion.** `classify f = None` iff every evidence bit of `f` is set.
* **T5 precedence.** `classify` is total, and each row of D1 to D9 holds as an
  implication given the negation of all earlier rows. In particular a clear
  `No_Violation` never yields `None`, and a recorded cause never yields `None`.
* **T5a out-of-memory rule (round 3).** After D1 to D3, a wrapped error decides
  `Out_Of_Memory` if it is `.Cancelled` and the core error is `.OutOfMemory`, and
  its own mapping otherwise. A cause-less driver `.Cancelled` over any other core
  error stays `Driver_Cancelled`. A driver error other than `.Cancelled` keeps its
  mapping whatever the core reported. A recorded cause still wins. The revised list
  equals the round-2 list everywhere except that one cell, where round 2 said
  `Driver_Cancelled`. Under D4a: category `Internal`, `miko_kind` `.OutOfMemory`,
  no output, no retry advice. Whenever D4a, D4 or D5 decides, the reason is the
  mapping of `miko_kind`.
* **T6 permission.** With levels as naturals (`Unspecified = 0`, `Deny_All = 1`),
  the admitted level is defined only when the request is 1 and the grant is at
  least 1, and it is then 1. For every request and grant, an admitted level is at
  most the grant and at most 1. No input produces a level above `Deny_All`.
* **T7 single use.** Over every finite sequence of admit and finish operations on
  one `Auth_State` starting at `Fresh`, at most one admit passes check 1, and the
  state never returns to `Fresh`.
* **T8 saturating counters.** `sat_inc` never exceeds `max(u32)`, equals `c + 1`
  below it and is monotone.
* **T9 shell machine.** A model of the §7 machine (phases, the op set of the
  `_run` scenarios, `faults` as a violation flag) whose reachable states all
  satisfy an inductive invariant (S1, S2, S3 shape, S5, plus the `Opening` and
  `Closing` facts of the close obligation in §7, so that `openDone` and `closeDone`
  are proved only from reachable pre-states). Derived theorems: at most
  one open and one prompt on every trace; budgets hold on every trace; join on
  `Done`; a recorded cause is never replaced; no inner call and no accepted event
  after a cause; the clock is inert once the prompt returned; close-then-finish
  settles with exactly one close whether the close succeeds or fails, from
  `Ready`/`Prompted` and from a cancelled `Prompting`; leak recovery settles with
  a violation; a non-fresh authorization makes zero inner calls on every trace; a
  refused admission still spends.

Lean names: `budget_*`, `fold_*`, `stream_bounded` (T1, T2); `deadline_*` (T3);
`classify_none_iff` (T4); `d1`–`d7` and the `*_never_success` corollaries (T5);
`d4a`, `d4_rule`, `genuine_driver_cancel`, `unrelated_inner_fault`,
`revision_conservative`, `revision_only_cell`, `revision_cell_values`,
`cause_beats_oom`, `reason_matches_diag`, `oom_rule_outcome`,
`genuine_cancel_outcome` (T5a);
`perm_*` (T6); `auth_*` (T7); `satInc_*` (T8); `reachable_inv`,
`at_most_one_dispatch`, `budgets_hold`, `join_on_done`, `cause_latched_run`,
`no_call_after_cause`, `deadline_closed_after_prompt`,
`prompt_success_not_timed_out`, `settle_*`, `leak_settles`,
`duplicate_zero_calls`, `admission_spends` (T9).

Test for T4, T5 and T5a is exhaustive over the whole finite `Facts` domain,
checking the properties directly. It must not be a second copy of `classify`. For
T5a it checks the D4a cell, genuine cancellation and unrelated driver faults
against their stated reasons, and checks that every other fact vector gets the
reason the round-2 rows give.

State invariants (Quint `safe`, and `machine_safe` in production):

* **S1** `opens <= 1`, `prompts <= 1`, `closes <= opens`, `prompts <= opens`.
* **S2** No inner call without admission: `opens > 0` implies admitted.
* **S3 join.** In `Done` no handle is held, and `closes` is 1 if a handle was ever
  acquired and 0 otherwise.
* **S4** `reason = None` implies all nine evidence bits.
* **S5** Events are accepted only in `Prompting` with no cause recorded.
  `stream_bytes <= max_stream_bytes` and `events <= max_events` always.
* **S6** A recorded cause is never replaced, and implies `reason != None` in `Done`.
* **S7** After `Done`, the authorization is `Spent` if it was `Fresh` at admission
  and unchanged otherwise. A duplicate makes zero inner calls.
* **S8** The planned permission is always none and the planned tool policy is
  always no tools, for every request and grant, admitted or not.
* **S9** `faults = 0` on every trace generated from legal shell behaviour. The
  violation runs set violation flags through defined operations, not faults.
* **S10 deadline window.** `Deadline` is recorded only in `Admitted`, `Opening`,
  `Ready` or `Prompting`, or by `machine_prompt_done` for a failed prompt. A
  successful prompt return closes the window.

Shell properties (Test, with recording, scripted and misbehaving drivers):

* **E1 plan.** The `Session_Config` and `Turn_Input` received by a recording driver
  equal §5 field for field, for generated admitted steps. `retry.max_attempts`
  arrives as 1.
* **E2 no ambient effects.** An admission refusal makes zero driver, sink and clock
  calls after the first clock read, and allocates nothing.
* **E3 diagnostics.** Synthetic markers placed in the prompt, system prompt,
  environment values, paths, model and driver error messages never appear in any
  `Step_Outcome` field other than `result_text`, nor in `Warning` text.
* **E4 allocation.** The adapter allocates nothing itself. The driver-side and
  host-side sink paths and all machine procedures run under a panicking allocator.
  The only memory a `Step_Outcome` owns is `result_text`, moved from Miko.
  `free_step_outcome` with the same allocator leaves a tracking allocator empty on
  every path, including Miko out-of-memory injected through a failing allocator.
  Each injected failure that Miko reports as `.OutOfMemory` with no recorded cause
  must end `Out_Of_Memory`, category `Internal`, `miko_kind` `.OutOfMemory`,
  `retry_safe` false, empty `result_text`, and exactly one close after an open. It
  must never end `Driver_Cancelled` (F6).
* **E5 bounded retention.** With an injected driver that streams without end, the
  bytes Miko is asked to retain never exceed `max_stream_bytes`, and the step ends
  `Output_Exceeded` with exactly one close.

Not claimed: thread safety, a hard time bound, protection against a hostile
executable or project configuration (Miko fact 10 is flags, not a sandbox), real
CLI compatibility, content scrubbing of agent output, and absence of retries hidden
inside an injected driver's own `prompt`.

## 9. Allocator ownership

* The caller owns `a`, the step, launch, limits, authorization, driver context, sink
  and cancel contexts through return. The adapter mutates only `auth.state`.
* `Run`, the machine, the plan and the Claude options live on the stack. The
  adapter never calls an allocator. Miko allocates from `a` (turn arena, answer
  buffer, outcome copies).
* Event text is borrowed for the duration of one callback. The adapter does not
  retain it. The host sink copies what it keeps.
* `Step_Outcome.result_text` is the string Miko allocated from `a`, moved. Pair
  every `run_step` with `free_step_outcome(outcome, a)`. It releases the text and
  zeroes the value. Calling it on a zero value is a no-op.
* Per event the adapter does constant work and zero allocation. Miko's per-event
  cost is an amortized append to the answer buffer (fact 5) and no queueing (fact
  7). Sizes use `u64` counters with `budget_accept`. No size is read from the wire.

## 10. Verification handoff

Fixed layout (from the gate scripts): `odin/adapter/design.md`,
`design-review.md` (line one `APPROVED` plus rationale), `proofs/Adapter.lean`,
`adapter.qnt`, `replay/` (package `main`, importing `adapter ".."` and
`q "../../../vendor/raven/quint-odin"`), tests as `*_test.odin` in the package,
minimized regression traces in `tests/*.itf.json`. `run_claude_step` lives in a file
tagged `#+build darwin`. Tests must pass with one test thread,
`ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, in `-debug` and `-o:speed`, under `-vet`.

### Quint

Write `safe` (S1 to S10) independently of the Odin code. Record `op = "init"`
initially, then each operation and all of its inputs in the post-state. Provide a
nondeterministic `step` for simulation (the gate simulates 100 traces of 60 steps
and replays all of them) and these fixed runs, whose names must end in `_run`:
`success_run`, `duplicate_run`, `reject_route_run`, `reject_permission_run`,
`precancel_run`, `open_failure_run`, `prompt_failure_run`, `cancel_mid_run`,
`cancel_after_completion_run`, `deadline_run`, `output_limit_run`, `event_limit_run`,
`denial_run`, `sink_closed_run`, `retry_refused_run`, `core_leak_run`,
`close_failure_run`, `unverified_stop_run`, `late_event_run`, plus the round-2
runs `deadline_late_success_run` and `deadline_after_success_run`, and the round-3
`core_oom_run`. The Quint decision list carries row D4a exactly as in §6.
`core_oom_run` is a prompt that fails `.Cancelled` with no cause, then close, then
finish with core `.OutOfMemory`, and must end `Out_Of_Memory`. In the same run or
a sibling, core `.Cancelled` must end `Driver_Cancelled`, and a recorded cause
before the same failure must end with that cause's reason.

### Replay

Decode each row twice: once into the operation and its inputs, once into expected
observables. Apply the operation through the production machine procedures of §7
and compare every modeled observable (phase, cause, authorization state, all
counters, flags, evidence bits, reason) after init and after each step. Never copy
an expected field into the machine. Copy borrowed trace values before the step
arena is released. A mutated expected counter must fail. The replay binary replays
exactly the traces named on its command line. `scripts/check-noko.sh` passes the
generated traces and then each `odin/adapter/tests/*.itf.json` one at a time, so the
binary must not scan that directory itself. Keep the failing ITF path and seed,
shrink, and replay the reduced trace before and after the fix.

### Unit tests

| Area | Stimulus | Required observation |
|---|---|---|
| Admission | One step per row of §5, each otherwise valid; out-of-range enum bytes; boundary lengths 0, limit, limit + 1 | The row's reason, zero driver and sink calls, authorization state per rows 1 and 2 |
| Plan | Generated admitted steps with a recording driver | E1 |
| Mapping | Scripted driver (`agent.scripted_driver`) failing with each Miko `Error_Kind` at open and at prompt; each stop reason string; blank and non-UTF-8 result | Reason, category, `miko_kind`, `code`, flags per §6 |
| Decision | Exhaustive `Facts` | T4, T5 |
| Arithmetic | 0, cap - 1, cap, cap + 1, 2^64 - 1 for T1 and T3 | Equal to the Lean equations |
| Cancellation | Cancel before admission, during open, after partial output, after prompt success, sink returning false | Reason per D3, one close after any open, no event after the cause, `turn_completed` correct |
| Deadline | Injected clock crossing the deadline during a delay, and after a successful prompt (including during Miko's post-prompt poll, flush and close) | `Timed_Out` in the first case, `None` in the second |
| Review regressions | Prompt of only U+00A0/U+3000; `max_stream_bytes = 2 * max_result_bytes - 1`; inner open returning `.None` with nil handle; open failing with each kind (must not be `Contract_Violation`); host cancel after a successful prompt; scripted driver emitting after a cause until `late_events` saturates | `Invalid_Prompt`; `Invalid_Limits`; `Protocol_Failed` with `Opened` clear and zero closes; D4 mapping; `Cancelled` with `turn_completed` true; no wrap |
| Core out of memory (F6) | Failing allocator from every allocation index through the first event (the coordinator's `fail_from` 0, 1, 2 on pin `421561a`); scripted driver returning `.Cancelled` with no cause over core `.OutOfMemory`, over core `.Cancelled`, and with a host cancel recorded first; driver returning `.Process` or `.Transport` after a refused event while the core is out of memory | `Out_Of_Memory`, `Internal`, `miko_kind` `.OutOfMemory`, no output, `retry_safe` false, one close; `Driver_Cancelled` with `miko_kind` `.Cancelled`; `Cancelled`; `Process_Failed` or `Transport_Failed` with `retry_safe` false (an event was accepted) |
| Limits | Stream of exactly cap and cap + 1 bytes; event count cap and cap + 1; result of cap and cap + 1 bytes | Accept at cap, `Output_Exceeded` above, E5 |
| Escalation | Driver emits `PermissionDenied` then returns success; step requests each `Feature`, each tool policy, each permission byte | `Permission_Denied` or the admission reason, never `None` |
| Violations | Driver wrappers called out of order by a test harness; a core stub that skips close; events outside the prompt | `Contract_Violation`, inner close still called once, S3 |
| Duplicates | Same authorization twice; re-entrant call from the sink | Second call `Duplicate_Dispatch`, zero inner calls |
| Ownership | Tracking, failing and panicking allocators; overwrite borrowed inputs after return | E4, stable outcome |
| Diagnostics | Marker strings everywhere | E3 |
| Claude path | `run_claude_step` with an absolute executable that does not exist under `.raven/noko-adapter/`, an existing empty working directory there, synthetic environment | The real `claude.driver` is used, no child exists afterwards, reason `Process_Failed`, `code` 2, counts 1/1/1, `unknown_outcome` false |

Fixture test (required). `scripts/check-noko.sh` builds the pinned Miko fixture
(`vendor/miko/claude/tests/fixture`, a fake `claude` that makes no network access
and reads no credentials), creates the directory `ok` beside it and passes
`-define:NOKO_ADAPTER_FIXTURE=<absolute path of the fixture binary>` to both the
`-debug` and `-o:speed` test builds. The fixture picks its scenario from the last
component of its working directory and exits 97, 96 or 95 if argv, environment or
stdin differ from what the shipped driver must send. The test reads the define
with `#config(NOKO_ADAPTER_FIXTURE, "")` and fails, not skips, when it is empty. It
calls `run_claude_step` with `executable` = the define, `working_dir` = its
directory plus `/ok`, `env` = `PATH=/usr/bin:/bin` and an absolute `HOME`, prompt
`hello`, empty model and system prompt, a fresh authorization with `Deny_All`, and
default limits. Required: reason `None`, all nine evidence bits, `result_text`
`Hello`, stop `Completed`, counts opens, prompts and closes 1/1/1 (`Core_Ok` carries `attempts == 1`),
`turn_completed` true, `cleanup_failed` false, and no child left. Any failed or
ambiguous fixture run must map to a non-`None` reason, never be retried and fail
the test. Further scenarios, if added, use directories the test creates under
`.raven/noko-adapter/`. No test contacts a provider, reads credentials or uses the
network.

### Reporting

Run every command in the foreground. Keep logs, traces and binaries under
`.raven/noko-adapter/`. Record the final exit status and complete log path of each
command. An incomplete log is not a pass. Report proof scope (T1 to T9) separately
from model coverage (backend, bounds, seed, sample and step counts) and from test
results.
