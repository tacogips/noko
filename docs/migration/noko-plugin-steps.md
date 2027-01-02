# Noko plugin steps: an installed plugin action as a workflow step

Base: `b675884bb6dcc1808d993139c33a7830db2e21be`. Slice N27. Status: **implemented and type checked, not built or run** (section 17). Statements about
code in sections 1 to 16 come from reading source at the base commit.

## 1. Decision and scope

A durable workflow run gets the node kind `plugin`. It runs one action of an installed plugin, confined
by `odin/sandbox`, with the step input as JSON on stdin and one JSON value from stdout as the result.

| Question | Decision |
|---|---|
| Plan language | One more kind, `plugin`, inside `noko-plan-2`. Tag 8, reserved in `noko-data-steps.md` 4.1 |
| Which plugin | Already installed and enabled, found in the store of `HOME` and of one project directory |
| Consent | A new selector `--plugins DIR` beside `--authorize-launch`. DIR is the project directory |
| What is sealed | DIR and the exact target of every plugin node: version, manifest digest, executable digest, arguments |
| Confinement | Always. No network, plugin root read-only, only the plugin's config and state folders writable |
| Records | Journal header version 4 and the command binding, as for data steps. No new stored bytes |
| Lost attempt | `ambiguous`, unless the node says `"repeatable": true` |
| Result | At most 65,536 bytes, or 4096 as a fan-out worker |
| Process owner | A guard: noko itself under `__plugin-guard`. It outlives a killed noko only long enough to stop the plugin |

Agents run with full access by default. A plugin is not an agent: it is third-party code that Rust also
always confines, so this kind has no `agentSandbox` member.

Left out on purpose: section 14.

## 2. Verified current gap

| Fact | Where |
|---|---|
| No plugin kind in either compiler | `odin/flowplan/graph.odin:8`, `odin/flowrun/plan.odin:24` |
| Kind names are a closed list, so `"kind":"plugin"` is refused | `odin/flowplan/kinds.odin:32` |
| The worker switch knows command, sleep and data | `odin/runhost/step_host_darwin.odin:24` |
| Plugin actions run only from `noko plugin action`, outside any run | `odin/pluginexec/local/ops_darwin.odin`, `plugin_action` |
| That command starts the program unconfined | `odin/pluginexec/local/launch_darwin.odin:4`, `run_child` |
| Resolve, digest check and trust check are private to that package | same package, `load_stores`, `admit`, `pinned_executable`, `launch_facts` |
| `sandbox` and `timeout_seconds` of an action are accepted but not read | `odin/pluginexec/manifest.odin`, `decode_manifest` |
| The command guard keeps 8193 output bytes and stops one process group | `odin/commandrun/wire.odin`, `odin/commandrun/guard_darwin.odin` |
| `sandbox.run` puts the program in a group of its own | `odin/sandbox/run_darwin.odin`, `spawn` |

The last two rows are why the command guard is not reused: killing its group would leave the plugin alive.

Rust reference, all in `3c7ee38`:

| Topic | File |
|---|---|
| Step dispatch, exact target check | `crates/core/noko-runner/src/dispatch/plugin.rs` |
| Id matching and commitments | `crates/core/noko-workflow/src/plugin.rs`, `bind_plugin` |
| Admission again at dispatch | `crates/services/noko-adapter/src/workflow_plugin.rs` |
| stdin and stdout protocol | `src/composition/execution/standalone_policy.rs` |
| Limits, environment, private copy | `crates/services/noko-plugin/src/launcher.rs` |

## 3. User journey

```json
{"format":"noko-plan-2","id":"report","entryStepId":"ask",
 "nodes":[
  {"id":"ask","kind":"literal","text":"{\"city\":\"Oslo\"}"},
  {"id":"look","kind":"plugin","plugin":{"id":"weather/lookup","timeoutMs":20000}}],
 "steps":[{"id":"ask","nodeId":"ask"},{"id":"look","nodeId":"look"}],
 "transitions":[{"fromStepId":"ask","target":{"kind":"local","toStepId":"look"}}]}
```

1. `noko node install weather --source ./weather` installs the plugin (exists today).
2. `noko workflow validate plan.json` lists the node under `stepKinds`:
   `{"node":"look","kind":"plugin","op":"weather/lookup"}`. It does not read any plugin store.
3. `noko workflow run --store "$S" --run-id 7 --authorize-launch --plugins "$PWD" plan.json`.
4. The plugin reads `{"city":"Oslo"}` and prints `{"temp":3}`. The next step gets `{"temp":3}`.
5. If the plugin exits with 3, the run fails and `status` shows
   `"stepFailures":[{"key":…,"result":{"status":"failed","plugin":"weather/lookup","reason":"exit","exitCode":3}}]`.
6. If noko is killed during the step, the plugin is stopped. `workflow resume` with the same flags ends
   as `ambiguous`, or runs the step again if it is `repeatable`.
7. If the plugin was updated in between, `resume` with the flags is refused as `denied` and changes
   nothing. `status` and `cancel` still work without flags.

`--plugins` can stand beside `--claude …` and `--commands DIR`. The help texts do not change, because
`odin/runhost/tests/check.py:258` pins them. The selector is described here, as `--commands` is in its document.

## 4. Plan language

`plugin` is an object with only these members:

| Member | Rule |
|---|---|
| `id` | Required. `name` or `name/name`; each name 1–63 bytes of `a-z 0-9 -`, starting with a letter or digit |
| `version` | Optional text, 1–256 bytes. Must equal the installed version |
| `integrityDigest` | Optional, 64 lowercase hex digits. Must equal the manifest digest |
| `timeoutMs` | Optional, 1–3,600,000. It can only shorten the action's own limit |
| `inputAs` | `"json"` (default) or `"text"`, as for data steps |
| `repeatable` | Optional boolean, default false. The author promises that running twice is harmless |

* The node takes an input projection and may be a fan-out worker or join. A join receives the engine's
  join text, a JSON array of strings.
* The kind is gated: `Capabilities.kinds` must name it. Bound: 65,536.
* `agentSandbox` and `text` on it are refused by the existing rules in `schema_node`.
* No parameters inside `plugin`: an id chosen by input would be authority chosen by input.

### Matching an id

An action matches when the id equals its action name, or `PLUGIN/ACTION`, or one of its `workflow_ids`
whose namespace is not `noko`, `riela`, `vemna`, `kaiba` or `apple`.

| Situation | Answer |
|---|---|
| Id starts with `kaiba/` | `plugin_missing` |
| An enabled record of either store has a changed or unreadable manifest | `plugin_changed`. It could hide an ambiguity |
| More than one enabled action matches after the commitments | `plugin_ambiguous` |
| None matches, but a disabled one does | `plugin_disabled` |
| None matches the commitments, but one matches the id | `plugin_version` |
| None matches | `plugin_missing` |

An action without `workflow_ids` never matches, as in Rust.

### Input and result

* `inputAs: "json"`: the input text must be one JSON value. The plugin gets it compact, with keys sorted
  by their bytes and no newline. `"text"`: it gets the text as one JSON string.
* stdout must be exactly one JSON value, white space around it allowed, at most 1 MiB. It is stored
  compact with sorted keys, and that text must fit the result limit.
* stderr is dropped. No output of the plugin appears in an error or report.

### Failure text

Fixed words only, at most 192 bytes:
`{"status":"failed","plugin":"PLUGIN/ACTION","reason":"WORD"}`, plus `,"exitCode":N` or `,"signal":N`.

| Reason | Meaning | Did the program run? |
|---|---|---|
| `input` | The input is not JSON | No |
| `changed` | The target is no longer the sealed one | No |
| `refused` | The sandbox, the private copy or a storage folder was refused | No |
| `exit`, `signal` | Nonzero exit status, or ended by a signal | Yes |
| `timeout` | The time limit passed | Yes |
| `output_limit` | More than 1 MiB on stdout, or output lost | Yes |
| `result` | stdout is not one JSON value | Yes |
| `result_limit` | The stored form is too long | Yes |

Longest case: 29 bytes of head, 127 of name, 12, `exit` 4, and 17 make 189 bytes.

## 5. Differences from Rust

| Rust | Here | Why |
|---|---|---|
| Members `pluginId`, `version`, `integrityDigest` on the node | One object `plugin` | The pattern of `noko-plan-2` |
| Bound at preflight, no flag | `--authorize-launch --plugins DIR` | Every Odin run states its launch consent |
| Result up to 1 MiB | 1 MiB raw, 65,536 stored | Fixed result buffers of the engine |
| Duplicate object keys: the last one wins | Refused | The parser of `odin/datastep`. Two readers could disagree on the value |
| Numbers are rewritten by `serde_json` | Spelling kept | No loss of digits |
| One action with two workflow ids is ambiguous by its action name | Matches once | It is one target |
| A disabled plugin is "not installed" | `plugin_disabled` | The user can act on it |
| Host scopes work through the plugin host API | Refused, `plugin_scopes` | Odin has no such API. Rust also refuses without it |
| `sandbox` may name `bubblewrap` or `container` | Refused, `plugin_sandbox` | Neither exists here on macOS. Never a silent change of confinement |
| Unknown failure detail in logs | Reason words above | No child output is kept, as in Rust |

The same as in Rust: fixed manifest arguments only, at most 256 arguments and 64 KiB of argument bytes, stdin at most
8 MiB, default limit 120 s, at most 3600 s, a private copy of the pinned executable, trust tier `Read`
needed when there are no scopes, no network.

## 6. Invariants

| # | Invariant |
|---|---|
| I1 | No plugin program starts without `--plugins`, a matching sealed fingerprint and a spent launch right |
| I2 | The program that runs has exactly the SHA-256 sealed at creation |
| I3 | A changed target never runs, neither on resume nor in the middle of a run |
| I4 | The program always runs under `sandbox.run`. There is no unconfined fallback |
| I5 | A lost attempt runs again only when `repeatable`. Cancel and deadline outrank a repeat |
| I6 | A success needs a complete end frame, exit 0, complete output and a reaped guard |
| I7 | After any death of noko, SIGKILL included, the guard stops the program and removes its folders |
| I8 | Refusals before the run leave no store entry. A refused resume commits nothing |
| I9 | Plans without a plugin node keep their fingerprints and bytes |
| I10 | No text of the plugin's output appears in a report, error or evidence |

I7 has two limits. A program that even SIGKILL does not end within the sandbox's limits is reported as Not_Stopped: the
attempt is lost and the sandbox folder stays. And I7 needs a living guard. If the guard itself is killed with SIGKILL, the plugin can live on, still
confined. Its folders then stay on disk, as after a killed `noko sandbox run`. The attempt is reported
as lost. The program has a pipe without a reader and no network.

## 7. Packages and public API

```
runhost ──> pluginrun ──> sandbox, approot, vendor/miko/process
   │
   ├──────> pluginexec/local ──> pluginexec ──> pluginregistry
   └──────> datastep
```

`pluginrun` knows nothing of plugins, plans or stores. `pluginexec` stays free of effects. None of them
may import `runhost`, `flowplan`, `flowrun` or `cmd`.

### 7.1 `odin/pluginexec` (new file `step.odin`, one line in `manifest.odin`)

```odin
MAX_STEP_ARGS      :: 256
MAX_STEP_ARG_BYTES :: 64 * 1024
DEFAULT_STEP_MS    :: 120_000
MAX_STEP_SECONDS   :: 3600

// The members "sandbox" and "timeout_seconds" of an action. valid is false for
// a wrong type, word or range. Only a step refuses it; the older commands go on.
Confine :: struct {backend: Backend, timeout_seconds: int, valid: bool} // 0 seconds: not stated
Backend :: enum u8 {Auto, Seatbelt, Bubblewrap, Container}

// Borrowed from the plan.
Step_Want :: struct {id, version, integrity: string} // "" : not stated

Step_Refusal :: enum u8 {
	None, Memory, Store, Missing, Ambiguous, Disabled, Version,
	Changed, Untrusted, Scopes, Sandbox, Arguments,
}
step_refusal_code :: proc(r: Step_Refusal) -> string // "", "out_of_memory", "plugin_store", "plugin_missing", …

step_id_ok        :: proc(id: string) -> bool
step_matches      :: proc(want: string, plugin: string, action: ^Action) -> bool
step_admit        :: proc(action: ^Action, facts: Launch_Facts) -> Step_Refusal
step_timeout_ms   :: proc(stated_ms: u32, seconds: int) -> u64

// Everything that decides what will run.
Step_Facts :: struct {
	store, plugin, action, version, root, executable: string,
	manifest_digest, executable_digest: string, // lowercase hex
	args: []string,
	timeout_seconds: int,
}
step_digest :: proc(f: Step_Facts) -> [32]u8
```

`Action` gets one field `confine: Confine`. `step_digest` is SHA-256 over the tag `noko-plugin-target-1`,
then each text as u32 little-endian length and bytes, in field order, then the argument count and
arguments the same way, then the seconds as u32.

`step_admit` order: `Changed` (drift facts), `Disabled`, `Untrusted`, `Scopes` (any scope), `Sandbox`,
`Arguments`. It calls `decide_launch`, so there is one trust rule.

### 7.2 `odin/pluginexec/local` (new file `step_darwin.odin`)

```odin
// Zero holds nothing. Do not copy. Release with destroy_step_target.
Step_Target :: struct {
	facts:             px.Step_Facts,
	program:           string, // the installed file
	config, state:     string, // STORE/config/PLUGIN and STORE/state/PLUGIN
	digest:            [32]u8,
	// lifetime: every string and slice above lives in arena.
	arena:             ^mem.Dynamic_Arena, // allocated with allocator, its blocks too
	allocator:         mem.Allocator,
}

// Reads both stores and creates nothing. env.cwd is the project directory.
// After a refusal target is zero.
resolve_step :: proc(env: Env, want: px.Step_Want, target: ^Step_Target, allocator: mem.Allocator) -> px.Step_Refusal
// Destroys the arena, frees it with t.allocator and zeroes t^. Safe on a zero target.
destroy_step_target :: proc(t: ^Step_Target)

// Creates the two private folders when absent. Only for a start.
prepare_step_storage :: proc(t: ^Step_Target) -> bool
```

`resolve_step` uses two arenas, because the existing private helpers do not check their allocations:

| Arena | Holds | Backed by | Ends |
|---|---|---|---|
| Scratch, a local `virtual.Arena` | Everything the helpers allocate: store indexes, manifests, the executable's bytes (up to 32 MiB) | The system, as in `operate` | Before `resolve_step` returns, on every path |
| Target, `^mem.Dynamic_Arena` | Only the texts and the argument list that `Step_Target` keeps | `allocator`, for blocks and arrays | `destroy_step_target` |

* `context.allocator` is the scratch arena for the whole call. `destroy_manifest` frees with `context.allocator`, so it
  runs before the scratch arena ends.
* The caller's `allocator` never reaches a helper. With a failing allocator, `load_store` could take a failed text for an
  absent store and hide an ambiguity, and `parse_manifest` would use a nil arena.
* The target is built in a local value: `new` with `allocator`, `mem.dynamic_arena_init(arena, allocator, allocator,
  block_size = 4096, out_band_size = 1024)`, then checked `make` and `strings.clone` calls. The default block of 64 KiB would cost
  8 MiB for 128 nodes. An empty text stays `""` without a clone. On the first error the local value is destroyed and the
  answer is `Memory`. `target^` is assigned once, after the last clone.
* If the scratch arena cannot be opened, the answer is `Memory`. If the system refuses it more pages later, the helpers
  behave as they do for `noko plugin action` today. This slice does not change them.

No global is touched, so pool workers may call it at the same time.

### 7.3 New package `odin/pluginrun`

One confined program with bounded output, owned through a guard process.

```odin
GUARD_VERB :: "__plugin-guard"
MAX_OUTPUT :: 1024 * 1024
MAX_INPUT  :: 8 * 1024 * 1024
MAX_PROGRAM :: 32 * 1024 * 1024

Env_Entry :: struct {name, value: string}
Request :: struct { // borrowed for the call
	home:        string, // owner's HOME, for the app root and the sandbox
	program:     string, // installed file
	digest:      [32]u8, // its expected SHA-256
	args:        []string,
	working_dir: string, // readable
	writes:      []string,
	env:         []Env_Entry, // host variables
	input:       []u8,
	timeout_ms:  u64,
}

End_Kind :: enum u8 {Refused, Exited, Signalled, Timed_Out, Output_Limit, Cancelled, Not_Stopped}
End :: struct {kind: End_Kind, code: i32}

// Zero is Lost, so a forgotten assignment is never a success.
Status :: enum u8 {Lost, Not_Started, Refused, Cancelled, Ended}

// What the owner saw. Pure.
Seen :: struct {
	launched, sent, started, ended, eof, reaped, stop_asked: bool,
	end: End,
}
verdict :: proc "contextless" (s: Seen) -> Status

// What the guard reports for one sandbox result. Pure. The table is in section 8.
guard_end :: proc "contextless" (r: sandbox.Result, over: bool) -> End

Cancel_Check :: #type proc(ctx: rawptr) -> bool
// output is allocated with a, and only for Ended with Exited and code 0. The caller deletes it.
run :: proc(guard: string, r: Request, cancelled: Cancel_Check, ctx: rawptr, a: mem.Allocator) -> (output: []u8, end: End, status: Status)

self_path  :: proc(buf: ^[1100]u8) -> string
guard_main :: proc() -> int
```

| File | Content |
|---|---|
| `types.odin` | The types, `verdict` and `guard_end` |
| `wire.odin` | Encode and decode of the messages. Pure |
| `run_darwin.odin` | `run`, `self_path` |
| `guard_darwin.odin` | `guard_main` and its helper thread |
| `pin_darwin.odin` | The private folder with the program copy and the input file |

`MUTANT :: #config(PLUGINRUN_MUTANT, "")` is not used. The controls edit a staged copy.

### 7.4 `odin/datastep` (new file `normalize.odin`)

```odin
// The compact, key-sorted form of one JSON text, or of text as a JSON string.
// n is 0 unless reason is None. A form longer than out is Limit.
normalize :: proc(text: string, input_as: Input_As, out: []u8, a: mem.Allocator, stop: Stop = {}) -> (n: int, reason: Reason)
```

It opens a `Work`, calls `parse_json` or, for text, `valid_utf8` and `mk_string`, checks `value_bytes`, and calls
`write_value`. This keeps one strict JSON parser in the engine.

### 7.5 `odin/flowplan` (new file `plugin.odin`)

```odin
Plugin_View :: struct {
	id, version, integrity: string, // borrow the plan; "" when not stated
	timeout_ms: u32,                // 0 when not stated
	input_as:   ds.Input_As,
	repeatable: bool,
}
plugin :: proc(p: ^Plan, i: Node_Index) -> (Plugin_View, bool)
```

`Backing` gets `plugins: [128]Plugin_Record` with three `Span`s and three small fields, about 5 KiB. The size
assertion stays. `flowplan` checks the id's form itself and does not import `pluginexec`.
`Summary` gets `plugins: u32`, counted per step like `commands`.

### 7.6 `odin/flowrun`

`Node_Kind.Plugin = 8`, `Plan.plugins: int`, and the trait row
`{input = true, recorded = true, evidence = true, versioned = true, repeat = .Declared, limit = MAX_RESULT_BYTES}`.
`plan_repeatable`, `effect_pool_begin_command` and the journal need no change.

### 7.7 `odin/runhost`

Pure, new file `plugin_grant.odin`:

```odin
PLUGIN_GRANT_TAG :: "noko-plugin-grant-1"
strip_plugins :: proc(rest: []string, buf: ^[32]string) -> (out: []string, dir: string, found, ok: bool)
plugin_fingerprint :: proc(base: [32]u8, dir: string, targets: [][32]u8) -> [32]u8
```

* `strip_plugins` runs before `strip_commands`. It removes `--plugins DIR`. If neither `--claude` nor
  `--commands` remains, exactly one `--authorize-launch` must remain and is removed too. Otherwise that
  token stays for the next parser. DIR obeys `root_spelling_ok`.
* `base` is `command_fingerprint(...)` with `--commands`, else `grant_fingerprint(...)`. The new value is
  SHA-256 of tag, base, u32 length and DIR, u32 count, and one digest per plugin **node** in node order.
* `Request` gets `plugins: bool, plugin_dir: string`, with the same excluded combinations as `commands`.

New file `plugin_host_darwin.odin`:

```odin
Plugin_Session :: struct {
	granted: bool,
	home:    string,                        // owned by s.a
	targets: [fr.MAX_NODES]^pxl.Step_Target, // owned by s.a; nil for other nodes
}
plugin_resolve :: proc(s: ^Session, out: ^Report) -> bool  // fills targets; sets the report on refusal
plugin_grant_fingerprint :: proc(s: ^Session, base: [32]u8) -> [32]u8
plugin_prepare :: proc(s: ^Session, slot: int, ticket: fr.Ticket) -> bool
plugin_work    :: proc(ctx: rawptr, job: ^fr.Job)
plugin_release :: proc(s: ^Session)
```

A refusal prints like a missing secret: `noko: workflow run: plugin_missing node=look name=weather/lookup`.
Its fields are the existing `Command_Detail`.

## 8. Processes, ownership and failure paths

```
noko: pool worker ──stdin/stdout pipes──> guard (own group)
                                             ├─ main: pin, prepare, sandbox.run
                                             ├─ helper thread: stop signal and output
                                             └─ sandbox-exec + plugin (own group)
```

### Messages

Each message is one tag byte, a u32 little-endian length and a body.

| Tag | Direction | Body |
|---|---|---|
| `H` | guard to noko | `noko-plugin-guard-1`, before it reads anything |
| `R` | noko to guard | The whole request, at most 9 MiB |
| `G` | guard to noko | Empty. Written just before `sandbox.run` |
| `E` | guard to noko | Kind u8, code i32, then the output |

There is no stop message. **Noko stops the plugin by closing the guard's stdin.** A death of noko does the
same, so both go through one tested path.

The output travels only inside `E`, after the program has ended, so a program cannot forge a frame.
If the write of `G` fails, the guard does not start the program. So an end of the stream without
`G` proves that nothing ran.

### Guard

1. Ignore SIGPIPE. Set SIGCHLD to its default. TERM, INT and HUP get a handler that only calls
   `sandbox.cancel` on a file-scope `Cancel`. Write `H`.
2. Read `R` with blocking reads. On a short read or a bad frame, exit 1.
3. `approot.open_explained(home, .App, true)`. Create `plugin-run-<16 hex>` in it, mode 0700.
4. Write the input to a file there, open it for reading and unlink it.
5. Read the program without following a link: regular, executable, at most 32 MiB. Compare SHA-256. Write the
   copy under its base name with O_EXCL, mode 0500. On any failure send `E` Refused.
6. `sandbox.prepare` with `reads = {folder}`, `working_dir` = plugin root, the two writable folders,
   `host_env`, `network = false`.
7. Make the capture pipe, close-on-exec, and start the helper thread. Write `G`. Call `sandbox.run` with the pipe as output
   and `/dev/null` as errors.
8. Close the pipe's write end, join the helper, `sandbox.destroy`, remove the folder, then send `E` and exit.

The helper polls two descriptors: stdin and the capture pipe. End of file or data on stdin calls
`sandbox.cancel` once, and stdin is then left out. Pipe bytes go to a buffer of 1 MiB. One byte more sets `over`, calls
`sandbox.cancel`, and the rest is read and dropped. It ends at end of file on the pipe. Only the guard's main thread
holds the write end, so step 8 always ends it.

The mapping to `E` is the pure procedure `guard_end`, first match wins:

| Sandbox result | `E` |
|---|---|
| Not_Stopped, whatever `over` and `output_lost` say | Not_Stopped |
| Not_Run, Launch_Failed | Refused |
| Timed_Out | Timed_Out |
| Cancelled with `over` | Output_Limit |
| Cancelled | Cancelled |
| Exited with `over` or `output_lost` | Output_Limit |
| Exited with a signal | Signalled, code = the signal |
| Exited | Exited, code = the exit status |

Not_Stopped comes first because `over` itself calls `sandbox.cancel`, and that stop can fail. A plugin that may still
live is a lost attempt, never an ordinary `output_limit` failure. Timed_Out goes by name because the sandbox fixes its
cause once (`odin/sandbox/machine.odin`): output after the time limit does not change why the plugin was stopped.

After Not_Stopped `sandbox.destroy` keeps the sandbox folder and returns false. The guard still removes its own
`plugin-run-*` folder and sends `E`. As for commands, `repeatable` then means that the step may run again while the
earlier attempt still lives (`noko-command-steps.md:500`).

### Owner side (`run`)

| Phase | Limit | On expiry or cancel |
|---|---|---|
| Wait for `H` | 10 s | Shut down |
| Write `R`, wait for `E` | `timeout_ms` + 30 s | Close stdin, go to the next row |
| After closing stdin | 10 s for `E` or end of file. The sandbox needs at most 2.7 s | Shut down |
| Shutdown | TERM, 10 s, KILL, 5 s | `process.shutdown` |

The stream is read up to `E` or its end before the shutdown, because the shutdown closes the pipe unread.

`verdict`, first match wins:

| Seen | Status |
|---|---|
| Not launched, or not `sent` | `Cancelled` if a stop was asked, else `Not_Started` |
| Guard not reaped | `Lost` |
| `E` Refused | `Refused` |
| `E` Not_Stopped | `Lost` |
| `E` Cancelled | `Cancelled` if a stop was asked, else `Lost` |
| Any other `E` with `G` before it | `Ended` |
| No `E`, end of file seen, no `G` | `Cancelled` if a stop was asked, else `Not_Started` |
| Anything else | `Lost` |

`sent` means that the last byte of `R` was written. A guard cannot act on a partial request.

### Worker (`plugin_work`)

1. `ds.normalize` the input. Refused → failure `input`. Out of memory → `job_command_lost(job, true)`.
2. `pxl.resolve_step` again into a local target and compare `digest` with the sealed one. Different or refused →
   failure `changed`. Then `prepare_step_storage`; false → `refused`.
3. `pr.run` with `fr.job_cancelled`.
4. `Lost` → `job_command_lost(job, false)`. `Not_Started` → `job_command_lost(job, true)`. `Cancelled` →
   `job_command_stopped`. `Refused` → failure `refused`. `Ended` → the reason table, or `ds.normalize` of the
   output into the slot buffer and `job_command_done`. Out of memory after the program ran is `Lost`, not a proven no-start.

### Owners

| Resource | Owner | Released |
|---|---|---|
| Resolved targets and `home` | `Session.plugin` | `plugin_release`, after `effect_pool_destroy`: `destroy_step_target`, then `free` of the struct, both with `s.a` |
| Slot with view, limit and result buffer | `Step_Hosts.plugins` | `step_hosts_release`, zeroed first |
| Second target, output | The worker's call | At its end, with the allocator given to `resolve_step` and `pr.run` |
| Guard process and pipes | `pr.run` | `process.shutdown`, exactly once |
| Private folder, sandbox folder, plugin process | The guard | Step 8, also after a cancel |
| Helper thread | The guard's main thread | Joined by `thread.destroy` before its buffer is freed |

The helper gets one pointer to a struct in `guard_main`'s frame. It needs `// lifetime:` and is
joined on every path. Fields `over` and `n` are read only after the join.

Environment of the plugin: `HOME` and the temporary folders come from the sandbox. Noko sets `PATH=/usr/bin:/bin`,
`LC_ALL=C`, `NOKO_BIN_PATH`, `NOKO_PLUGIN_ROOT`, `NOKO_PLUGIN_CONFIG_DIR`, `NOKO_PLUGIN_STATE_DIR`, `NOKO_PLUGIN_ID`.
Nothing of noko's own environment is passed on.

Two fan-out workers may run the same plugin at once and share its state folder, as in Rust.

## 9. Grants, records and other surfaces

> **Changed by `noko-step-union.md` section 4.** The separate plugin fingerprint described here no longer exists: every step
> authority is sealed by the one value of `odin/stepgrant`, and section 7 of that document gives the grants of a
> call tree. The options, refusal codes and step rules of this document stay.

**Create.** After the check `(plan.commands > 0) != req.commands` the same check follows for plugins:
`denied`. Then `plugin_resolve`, beside `command_secrets`, before `walk_root`. The fingerprint goes into the
binding where the command fingerprint goes today.

**Resume.** `--plugins` on a run without plugin steps is `denied`. With it, targets are resolved again, and the
fingerprint over them must equal the sealed one. A refusal to resolve prints its own code; a different target is `denied`.
Neither commits anything. A stop that is already due is still
committed without a grant, as for commands. `launches` becomes true for plans with plugin steps.

**Bytes.** The kind is versioned, so header version 4 and the command binding are used. Older binaries refuse the
source text of such a run, because they do not know the kind.

| Surface | Behaviour |
|---|---|
| `status`, `cancel`, session readers | Work without a grant. They never read a plugin store |
| Maintenance, rerun | Refused, as for every versioned run (`session_maintenance_darwin.odin:553`, `rerun_selection_darwin.odin:406`) |
| `--pause-uncertain`, progress, prompt repair, profiles, `--allow-model`, catalog, inputs, durable window, typed HTTP | Refused by the parser or `versioned_request_ok` |
| `noko node run plugin` | Unsupported. `builtin_of` must exclude the kind |
| Run without `--store`, web editor, call-step, windows | Refused by the existing defaults |

## 10. Files

New:

* `odin/pluginrun/{types,wire,run_darwin,guard_darwin,pin_darwin}.odin`, `pluginrun_test.odin`,
  `pluginrun_darwin_test.odin`
* `odin/pluginexec/step.odin`, `step_test.odin`; `odin/pluginexec/local/step_darwin.odin`, `step_darwin_test.odin`
* `odin/datastep/normalize.odin`, `normalize_test.odin`; `odin/flowplan/plugin.odin`, `plugin_test.odin`
* `odin/runhost/{plugin_grant,plugin_host_darwin}.odin`, `plugin_step_test.odin`, `plugin_step.qnt`,
  `plugin_replay/main.odin`
* `tests/plugin_steps/{names.py,check.py,mutations.py,consumer/main.odin}`

| Changed file | Change |
|---|---|
| The 18 places of `noko-data-steps.md` 4.2 | One line each, kind `plugin` |
| `flowplan/inspect.odin`, `flowplan/local/view.odin`, `flowrun/plan.odin` | The count `plugins` and `repeatable` |
| `pluginexec/manifest.odin` | Field `confine` and one line in the action loop. Slice `plugins` may touch the same loop |
| `noderun/plan.odin` | `builtin_of` also skips `.Plugin` |
| `runhost/{types,parse,execute,coordinator}.odin` | Instructions 12 to 14. `execute.odin` and `coordinator.odin` are over 1000 lines already, so new code goes to new files |
| `cmd/noko/main.odin:266`, `runhost/tests/driver/main.odin:10` | One line and one import for the guard verb |
| `tests/nodecatalog/check.py`, scripts that copy packages or compare import closures | Only where a list names `commandrun` or `datastep` beside `runhost`. Search `tests`, `scripts`, `odin/**/check.py` |
| `mise.toml` | The new task and one word in `[tasks.test]` |

`operator`, `connectors/catalog`, `odin/sandbox` and `odin/commandrun` do not change.

## 11. Lean and Quint

**Lean: none.** The only arithmetic is length checks against constants.

**Quint**, `odin/runhost/plugin_step.qnt`, in the style of `command_step.qnt`: a literal step, then one
plugin step. It is needed because three owners can die or be cancelled in any order.

State: `repeatable, rev, phase, attempt, high, cause, owner, right, reply, result, evidence, was, stopped,
accepted, accepts`, and:

* `guard` and `program`: the attempt whose process lives, or 0
* `told`: `G` was written
* `drift`: the installed plugin differs from the sealed one
* `ran`: the last attempt whose program started, `starts`: starts per attempt

Actions: `reserve, dispatch, start, greet` (guard writes `G` and starts the program), `finish(ok)`, `guard_dies`,
`complete, cancel, deadline, crash, stop_program` (guard sees the closed pipe), `update` (sets `drift`),
`recover(sampled cancel, grant)`.

| Invariant | Statement |
|---|---|
| `acceptedOnce` | At most one attempt is accepted, and it is the highest |
| `noSilentRepeat` | Not `repeatable` implies the sum of `starts` ≤ 1 |
| `startsOnce` | Every entry of `starts` ≤ 1 |
| `sealedOnly` | No program starts while `drift` holds |
| `stopsAreFinal` | No attempt is issued after cancel or deadline |
| `deadOwnerStops` | `owner == 0`, guard alive and `stop_program` done implies `program == 0` |
| `provenNoStart` | A result "not started" implies `ran != attempt` |

Named runs ending in `_run`: success, failure, crash after dispatch for both values of `repeatable`, crash
with drift, guard death before and after `G`, cancel against finish, deadline during recovery.

`plugin_replay` drives `rs.create`, `rs.prepare`, `rs.can_repeat`, `runhost.consume_start`,
`runhost.plugin_fingerprint` and `pluginrun.verdict`, and compares every field after every step.

Not covered: real signals, pipes and the kernel. The process checks cover those.

## 12. Acceptance tests

Expected values are written in the tests, or computed by Python that shares no code with the product. Every
product child gets its own `HOME`. No network and no real plugin store.

### 12.1 Units

| Package | Test |
|---|---|
| `pluginexec` | `step_ids_match_by_action_package_and_workflow_id`, with every reserved namespace |
| | `the_timeout_is_the_shorter_one`: (0,0)→120000, (5000,0)→5000, (200000,0)→120000, (0,600)→600000, (1000,600)→1000 |
| | `a_step_refuses_scopes_backends_and_long_arguments`: 256 and 257 arguments, 65,536 and 65,537 bytes |
| | `the_target_digest_changes_with_every_field`: change each field alone; one fixed digest comes from Python |
| `pluginexec/local` | `resolve_reads_two_stores_and_creates_nothing`, `resolve_refuses_every_drift` |
| | `resolve_releases_all_when_memory_fails`: an allocator other than `context.allocator` refuses its 1st, 2nd, … request until a call succeeds. Each refusal gives `Memory`, a zero target and no live block. The store has an action with 256 arguments and one argument over 1024 bytes, so the arena struct, a block and an out-of-band text each fail at least once. After the success `destroy_step_target`, called twice, leaves no live block |
| `pluginrun` | `verdict_is_the_whole_table`: all combinations of the 7 flags and 7 kinds against a second table in the test |
| | `the_guard_end_is_the_whole_table`: all 6 outcomes with every combination of `over`, `output_lost` and signal 0 or 9 against a second table in the test. Not_Stopped with `over` is Not_Stopped, and `verdict` of it is `Lost` |
| | `messages_survive_every_split_and_refuse_bad_lengths` |
| | `a_failed_allocation_starts_nothing` |
| `datastep` | `normalize_sorts_keys_and_keeps_numbers`: `{"b":1.50,"a":[ ]}` → `{"a":[],"b":1.50}`; duplicate key, two values and empty text are refused; exact and one-short buffer |
| `flowplan` | `plugin_nodes_have_a_closed_schema`, `plugin_nodes_are_gated`, `a_plugin_node_takes_no_agent_sandbox` |
| `flowrun` | `a_plugin_job_has_the_declared_repeat_and_both_limits` |
| `runhost` | `plugin_flags_leave_a_grant_for_the_next_parser`: a table of argument lists |
| | `the_plugin_fingerprint_covers_base_directory_and_targets`: compared with bytes from Python |
| | `plugin_requests_refuse_other_run_modes`: each field alone |
| | `the_longest_plugin_failure_fits`: 189 bytes, and each reason word |

### 12.2 Whole runs (`check.py`, driver and `noko`)

The harness is loaded from `tests/command_steps/check.py`. Plugins are shell scripts, installed with
`noko node install --source` where `noko` is at hand, else written as a store by the check.

Rules for the fixtures, from the code they meet:

* `source_uri` in a written store is a canonical file URL. The registry decoder refuses a raw space
  (`decode_file_url` in `odin/pluginregistry/values.odin`), and the build root of a developer may contain one.
* A plugin node reads its input as JSON by default. A step before it must give JSON, or the node says `"inputAs": "text"`.
  A fan-out worker gets the raw text of its item.
* A fan-out join is a `pass`, `agent`, `command`, `sleep`, `data` or `plugin` node, never a `literal`.
* The working folder of a direct `pluginrun.run` call must not contain the `HOME` of the call. The sandbox refuses a
  readable folder that covers a reserved place such as `HOME/.noko/web-auth`, even when that place does not exist.

| Case | Expectation |
|---|---|
| `value` | Input `{"b":1,"a":2}`; the plugin copies stdin into its state folder: exactly `{"a":2,"b":1}`. It prints ` {"z":1, "y":2}`; stored is `{"y":2,"z":1}` |
| `limits` | 65,536 stored bytes pass and 65,537 fail with `result_limit`; as worker 4096 and 4097. 1,048,577 raw bytes give `output_limit` |
| `failures` | Exit 3, SIGKILL on itself, `not json`, a limit of 300 ms: the exact evidence. A canary on stdout and stderr appears nowhere |
| `confined` | Writing to its own root, reading a file in the owner's `HOME` and connecting to a loopback listener of the check all fail. Writing to config and state works. The listener saw no connection |
| `environment` | The exact set of variable names, and none of noko's own |
| `refusals` | One row per code of section 4 and 7.1, and each wrong flag combination: right code, empty store |
| `drift` | Between a crash and `resume`, change the executable or the manifest: `plugin_changed`. Replace the plugin with another valid version: `denied`. Journal bytes unchanged, program not started |
| `drift_live` | A first plugin step waits while the check changes the second plugin: failure `changed`, second program never ran |
| `sigkill` | SIGKILL noko while the plugin and its child sleep. Both are gone within 10 s, and no `plugin-run-*` or `sandbox-run-*` folder is left |
| `crash_plain`, `crash_repeatable` | `ambiguous` with one start, or two starts and success. Starts are counted in the state folder |
| `cancel`, `deadline` | The cause is right and the process is gone |
| `guard_killed` | SIGKILL the guard: the run ends as `ambiguous`, never as a success. The check then ends the program itself |
| `mixed` | A plan with a command and a plugin step needs both flags. Either alone is `denied` |
| `ambiguous_store` | The same action in both stores is `plugin_ambiguous` |
| `unchanged` | A data plan and a command plan give the same binding bytes from this binary and the base binary, apart from the boot id, start time and final hash |
| `surfaces` (`noko`) | `validate` row; `node run plugin`, a run without `--store` and rerun are refused; `status` works with the plugin removed |

### 12.3 Mutation controls (`mutations.py`)

Each makes one small edit in a staged copy. The unedited copy must pass first.

| Control | Edit | Must fail |
|---|---|---|
| M1 every plugin repeats | trait `repeat = .Always` | `crash_plain` |
| M2 the seal omits the targets | `plugin_fingerprint` hashes no digest | `drift` |
| M3 no check at the start | the digest comparison in `plugin_work` is skipped | `drift_live` |
| M4 a closed pipe is ignored | the helper does not cancel at end of file | `sigkill` |
| M5 the copy is not compared | `pin_darwin.odin` accepts any digest | unit `a_changed_program_is_not_started` |
| M6 output has no limit | the tests for `over` are removed from `guard_end` | `limits` |
| M7 a missing `G` is ignored | `verdict` returns `Not_Started` without testing `eof` | unit `verdict_is_the_whole_table` |
| M8 a grant is not needed | `has_auth` stays true for the kind | unit `a_plugin_start_needs_its_grant` |
| M9 the model repeats silently | `recover` ignores `repeatable` | Quint run for a crash after dispatch |
| M10 a failed stop is hidden | `guard_end` tests `over` before Not_Stopped | unit `the_guard_end_is_the_whole_table` |

M5's test is in `pluginrun_darwin_test.odin` and calls the pin step directly. M8's test is in `plugin_step_test.odin`.

## 13. Mise task

Add `"verify:plugin-steps"` at the end of the `depends` list of `[tasks.test]`, and:

```toml
[tasks."verify:plugin-steps"]
description = "Plugin steps: plan grammar, id matching, sealed targets, guard messages and verdicts, Quint life cycle with production replay, confined runs, crash recovery, drift, refusals and mutation controls"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls", "build:noko-check"]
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
python -B "$deps" odin/pluginrun --require odin/sandbox --require odin/approot --require vendor/miko/process --forbid vendor/miko/agent --forbid odin/pluginexec --forbid odin/flowplan --forbid odin/flowrun --forbid odin/runhost --forbid odin/cmd --forbid vendor/raven
python -B "$deps" odin/pluginexec --require odin/pluginregistry --forbid odin/pluginexec/local --forbid odin/pluginrun --forbid odin/runhost --forbid odin/cmd --forbid vendor
python -B "$deps" odin/pluginexec/local --require odin/pluginexec --forbid odin/pluginrun --forbid odin/flowplan --forbid odin/runhost --forbid odin/cmd
python -B "$deps" odin/flowplan --require odin/datastep --forbid odin/pluginexec --forbid odin/flowrun --forbid odin/runhost --forbid vendor
python -B "$deps" odin/runhost --require odin/pluginrun --require odin/pluginexec/local --forbid odin/cmd --forbid vendor/raven
opts="-vet -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"
for mode in $check_modes; do
  mkdir "$work/$mode"
  for suite in pluginrun pluginexec pluginexec/local datastep flowplan flowplan/local; do
    odin test "odin/$suite" $opts -o:"$mode" -out:"$work/$mode/$(echo "$suite" | tr / -)-tests"
  done
  for row in flowrun:1 runhost:5; do
    package="${row%:*}"; count="${row#*:}"
    fixture=$(mktemp -d "$work/$mode/$package.XXXXXXXX")
    mkdir "$fixture/.raven"
    names=$(python -B tests/plugin_steps/names.py "$package" "$count")
    out=$(cd "$fixture" && odin test "$here/odin/$package" $opts -o:"$mode" -define:ODIN_TEST_NAMES="$names" -out:"$work/$mode/$package-tests" 2>&1) || { echo "$out"; exit 1; }
    echo "$out"
    echo "$out" | grep -Eq "Finished $count tests?"
  done
  odin build tests/plugin_steps/consumer -vet -vet-packages:main,pluginrun -o:"$mode" -out:"$work/$mode/consumer"
  odin build odin/runhost/tests/driver -vet -vet-packages:main,runhost,pluginrun -o:"$mode" -define:RUNHOST_DRIVER=true -out:"$work/$mode/driver"
done
# The guard has a second thread.
odin test odin/pluginrun $opts $check_plain -sanitize:thread -out:"$work/pluginrun-tsan"
model=odin/runhost/plugin_step.qnt
.raven/raven quint check "$model"
quint test "$model" --backend rust --match '_run$' --seed=12345
RAVEN_RUNNER=odin/runhost/plugin_replay .raven/raven quint test "$model" safe 1000 60 12345
python -B tests/plugin_steps/check.py pure "$work/none/consumer" "$scratch"
python -B tests/plugin_steps/check.py process "$work/none/driver" "$scratch"
if [ -n "$check_release" ]; then
  python -B tests/plugin_steps/check.py pure "$work/speed/consumer" "$scratch"
fi
python -B tests/plugin_steps/check.py process "$check_noko" "$scratch"
python -B tests/plugin_steps/check.py noko "$check_noko" "$work/none/driver" "$scratch"
python -B tests/plugin_steps/mutations.py "$scratch/mutations"
'''
```

`names.py` has the form of `tests/data_steps/names.py`: one test for `flowrun`, and for `runhost` the four of 12.1
and `a_plugin_start_needs_its_grant`. The consumer calls `pluginrun.run` with values from a JSON
file and also serves the guard verb.

## 14. Left open on purpose

| Item | Why |
|---|---|
| Actions with host scopes | Need a plugin host API in Odin |
| Network for a plugin | Rust's step gives none either. It needs its own consent |
| Built-in ids such as `noko/git-push` | Slices N25, N26 and N31 offer them as their own kinds |
| Author configuration and attachments of a node | The generic Rust action ignores the first. Odin runs have no attachments |
| Installing a missing plugin during a run | A run must not download code |
| An operation id for repeats | The generic Rust action gets none. `repeatable` puts the promise on the author |
| `noko plugin action` and `exec` in the sandbox | Slice `plugins` |
| Resume with an updated plugin | Needs a decision that a run may change its code. Start a new run instead |
| Folders left by a killed guard | They hold copies of installed files, no secrets. The sandbox has the same rest |

## Gekko gaps

None. This slice has no GPU or Metal code.

## 15. Implementation instructions

Read the shared `odin-safety` skill and sections 1, 2, 5, 7 and 10 of its guide first. The build-free phase allows only
`odin check` and the type check script. List every test, model and control as NOT RUN in the notes.

1. `datastep/normalize.odin`, as in 7.4, with its test.
2. `flowplan`: add `Plugin = 8`, the lines 1 to 8 of the registration table and `plugin.odin` with `schema_plugin`,
   `lower_plugin` and `plugin`. Follow `command.odin` for `timeoutMs`, `repeatable`, `token_span` and
   `material`, and `data.odin` for `inputAs`. `safe_field` gets `"plugin","version","integrityDigest"` where missing.
   Count `plugins` in `inspect.odin`.
3. `kind_rules`: `case .Plugin: return {input = true, join = true, gated = true, bound = 65536}`.
4. `flowrun`: the enum value, `Plan.plugins` and the trait row of 7.6.
5. `flowplan/local/view.odin`: copy `s.plugins`; `case .Plugin` sets the kind and `repeatable`.
6. `planhost.run_caps`: `caps.kinds += {.Plugin}`. `kind_views.odin`: kind `plugin`, op = the id. The id needs no escaping.
7. Spelling lines in `nodecatalog`, `noderun`, `web_console_darwin.odin`. Exclude the kind in `builtin_of`. Run a search for
   `.Data` over `odin/` and check each switch on `Node_Kind`.
8. `pluginexec/step.odin` and the `confine` line. A wrong value sets `valid = false` and does not fail the parse.
9. `pluginexec/local/step_darwin.odin`. Order: `kaiba/`, stores, every enabled record (`admit`, `digest_ok`), matches,
   commitments, `pinned_executable`, `launch_facts`, `step_admit`, then the clones. Use the two arenas of 7.2: helpers allocate in the
   scratch arena, the target keeps only checked clones in the arena backed by `allocator`. Destroy every parsed manifest,
   each has an arena of its own, before the scratch arena. A failed arena or clone returns `Memory` with a zero target.
10. `pluginrun`: `types.odin` with `verdict` and `guard_end` in the order of section 8, `wire.odin`, then the pin, guard and owner files as in section 8. Retry EINTR, handle short writes, close
    every descriptor on every path. The `Plan` of the sandbox stays in one frame and is never copied. `self_path` may repeat
    the few lines of `commandrun.self_path`; do not import that package.
11. `cmd/noko/main.odin` and the driver: one line for `pluginrun.GUARD_VERB`, before anything else reads the arguments.
12. `runhost/plugin_grant.odin`. In `parse.odin` call `strip_plugins` before `strip_commands`, with the same excluded options.
    Keep the check for `--allow-model`. In `validate_request` treat `plugins` like `commands`; both may be set. The 32-token buffers stay as they are.
13. `runhost/execute.odin`:
    * after line 551: the plugin grant check; after line 634: `s.plugin.granted = req.plugins`, then `plugin_resolve`
    * line 728: compute the base as today, then `plugin_grant_fingerprint` if `req.plugins`
    * line 1406: refuse `--plugins` on a plan without plugin steps, and `--commands` as today
    * line 1410: use one helper `launch_grant_matches` in `plugin_grant.odin` when the plan has commands **or** plugins. It resolves
      first. Each selector must be present exactly when its steps are
    * lines 1451 and 1467: `req.commands || req.plugins`; line 1462: `|| plan.plugins > 0`
    * line 1491: set `s.plugin.granted` the same way, never in a safety-only recovery
    * line 330: `plugin_release(s)` beside `command_release(s)`, after the pool is destroyed
14. `runhost/coordinator.odin:1148`: put the authority of the three cases in one helper
    `step_authority(s, kind, agent_ok)` in `plugin_grant.odin`, so that M8 has one line to edit.
15. `runhost/plugin_host_darwin.odin` and the four lines of `step_host_darwin.odin`. `HOME` is read once with
    `os.lookup_env_alloc`; unset or not `root_spelling_ok` is `plugin_store`. In `step_failure_text`, plugin evidence is shown
    whole, like data evidence.
16. Unit tests of 12.1, then `plugin_step.qnt` and `plugin_replay`, starting from the command files.
17. `tests/plugin_steps`. Load the harness of the command checks as `tests/data_steps/check.py:33` does. In `mutations.py`
    copy `scripts/check_modes.py` into the stage as the data controls do.
18. The task of section 13 and its name in `[tasks.test]`.
19. Search `tests`, `scripts` and `odin/**/check.py` for lists that copy `odin/commandrun` or `odin/datastep`, and add `odin/pluginrun`,
    `odin/sandbox`, `odin/approot`, `odin/pluginexec`, `odin/pluginregistry` and `odin/pluginpolicy` where `runhost` is compiled.
20. Run the safety checker with the base commit and the type check script. Write `notes/implementation.md` with everything not run.

Likely trouble in the first real run: stack size of the 64 KiB buffers on the worker, scripts that compile `runhost` without the
new imports or without the prepared TLS package, `-sanitize:thread` with `fork`-free spawns, and plugins whose interpreter is
outside the system folders the sandbox can read (`noko-sandbox.md`).

## 16. What was and was not checked

Done: the Rust and Odin sources named above were read. Not run: every build, test, model and program. The type check script passed on the tree
with only this document added, so it says nothing about the design. The timing limits of section 8 come from constants in `odin/sandbox/run_darwin.odin` (200 ms, 2 s, 500 ms), not from a measurement.

## 17. Implementation state

The code, tests, model, replay, checks and the `verify:plugin-steps` task are written. Only `odin check`,
the type check script and the safety checker have run. No test, Quint run, replay, process check or
mutation control has run, so this slice stays open.

Where the code differs from the text above:

| Point | Code | Reason |
|---|---|---|
| Failure text name | `PLUGIN/ACTION` is cut at 127 bytes | Action names have no length limit, and the text must fit 192 bytes |
| Memory failure when the worker resolves again | A lost attempt that never started, not `changed` | The plugin did not change |
| Output in the guard's `E` message | Sent only for exit status 0 | No other end has a result |
| Workflow ids without `/` | Match only as the action name | A workflow id is compared only in the `namespace/name` form |
| Model `update` action | Only while no guard lives | A change after the worker's check is covered by the pinned copy (`pin_program`) |

