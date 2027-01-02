# Event source manual emit and bounded local event listener serve

Agent workflows: dispatch, the launch grant and the receipt field are specified in [noko-events-agents.md](noko-events-agents.md), which replaces what this document says about agent steps.

Design revision. Both operations remain open. Require explicit approval from an independent Neon design reviewer before implementation. Reviewers record findings and verdict only.

## Scope and historical anchors

Target only `Cli.events.emit` and `Cli.events.serve`. The base is independent candidate `87cbcbec` with the pinned Hako SQLite and `vendor/odin-graphql` dependencies. Noko uses SQLite and no Turso.

Historical behavior comes from Rust revision `a5e62e1a`.

* `crates/core/noko-surface/src/catalog_rows.rs` defines `events.emit` with `--event-file`, `--file`, `--mock-scenario`, `--dry-run`, `--output` and `events.serve` with `--read-only`, `--limit`, `--dry-run`, `--runtime-environment-channel`.
* `src/commands/services/events.rs` defines the shared `events` option scanner, value validation, duplicate option rejection, removed D39 path flag rejection, positional arity and output wrapping.
* `src/commands/services/events/operations.rs` defines `emit` source lookup, envelope construction and validation, `receipts.jsonl` duplicate detection, rule dispatch and append, plus `serve` with the `Limited` processed and suppressed countdown, `--read-only` and `--dry-run` temporary store isolation, `--runtime-environment-channel` validation and `{"stopped":true}` shutdown output.
* `src/composition/events_dispatch.rs` defines deterministic `receipt_id` hashing with SHA-256 over 8-byte big-endian length-prefixed `source_id`, `event_id` and `rule_id` formatted as `evt-` plus 32 lowercase hex digits, read-only skip outcomes (`read-only`) and local workflow dispatch.
* `crates/services/noko-events/src/{contract,validate,receipts}.rs` defines `EventEnvelope`, `EventRule`, `DispatchOutcome`, `EventReceipt`, the 1 MiB envelope limit and locked `receipts.jsonl` append and read.
* `tests/integration/cli_events.rs` and `tests/integration/chat_end_to_end.rs` pin dry-run, mock-scenario dispatch, cross-process duplicate suppression, `--limit` stop on `serve`, `--read-only` and `--dry-run` non-mutation and `--runtime-environment-channel stdin` JSON frames.

Restrict all edits for this feature to `docs/migration/noko-legacy-events-emit-serve.md`, `odin/cmd/noko/events_darwin.odin`, `odin/cmd/noko/events_darwin_test.odin`, `odin/cmd/noko/events_emit_serve_darwin.odin`, `odin/cmd/noko/events_emit_serve_darwin_test.odin`, `odin/eventsserve/`, `tests/events_emit_serve/` and the matching task entries in `mise.toml`. Do not alter `odin/eventstore`, `odin/eventvalidationcli`, `odin/eventhistory`, `odin/hookintake`, `odin/cmd/noko/main.odin`, `odin/operator` or `vendor/`.

## Source-verified package boundaries and refinements

Inspection of current Odin packages at `87cbcbec` refines the integration boundary before implementation.

* `odin/cmd/noko/main.odin` routes `noko events list` and `noko events replies` to `events_history_main` and all other `noko events` tails to `events_main` in `odin/cmd/noko/events_darwin.odin`.
* `odin/cmd/noko/events_darwin.odin` currently routes `schedules`, `--help`, `occurrence`, `eventvalidationcli.claims(args)` and `Ev_Leaf` (`init`, `receive`, `replay`, `deliver`, `ack`, `reconcile`). Insert one narrow branch `if eventsserve.claims(args) { return events_emit_serve_main(args) }` immediately after `eventvalidationcli.claims(args)`. Preserve `ev_help`, `ev_usage`, `schedules`, `occurrence`, `validate` and every `Ev_Leaf` behavior unchanged because existing schedule and delivery fixtures assert the exact `noko events --help` output.
* `odin/eventvalidationcli` keeps its internal config helpers `@(private)` and exposes only `claims` and `run`, where `run` writes diagnostics directly to stdout. Because `odin/eventvalidationcli` is outside the allowed edit scope and `emit` or `serve` must not write validation reports to stdout, `odin/cmd/noko/events_emit_serve_darwin.odin` reuses the exact same public validation packages that `odin/eventvalidationcli` calls (`odin/eventschedulefile.visit_bytes`, `odin/eventschedules.each_diagnostic`, `odin/eventschedules.root_admitted` and `odin/eventvalidation.scope_admitted`) along with the same private-root traversal and `config.toml` resolution rules. Because `odin/eventschedulefile.visit_bytes` only exposes flattened `Rule.templates ([]string)` rather than the structured `input_template` JSON object, a pure helper in `odin/eventsserve` parses each rule's `input_template` object from the already-loaded, size-bounded `events.json` bytes after `eventschedulefile.visit_bytes` and `eventschedules.each_diagnostic` succeed.
* Create pure package `odin/eventsserve` using only `base` and `core` imports (including `core:crypto/hash` for SHA-256 receipt IDs). Keep it completely free of `odin/eventstore`, `odin/cmd`, `odin/operator`, `odin/runhost`, `odin/runstore`, `odin/catalog`, `vendor/hako`, `vendor/miko` and `vendor/odin-graphql`. `odin/eventstore` import restrictions remain completely untouched.
* Place all host I/O, private file traversal, locked `receipts.jsonl` reads and appends, isolated loopback listener orchestration, temporary store isolation and local catalog and in-process workflow dispatch in `odin/cmd/noko/events_emit_serve_darwin.odin`.
* Respect the exact boundaries of unmodified `odin/hookintake` and `vendor/odin-graphql`. `odin/hookintake.frame_read` and `parse_head` are fixed to signed `POST /hooks/v1 HTTP/1.1` requests requiring `Hook-Timestamp` and `Hook-Signature` with a 32768-byte cap (`hookintake/policy.MAX_BODY_LIMIT`). `vendor/odin-graphql/graphql/transport.serve_one` accepts sockets directly via `net.accept_tcp` and rejects any target other than `POST /graphql` with HTTP 404. Therefore `events_emit_serve_darwin.odin` reuses `odin/hookintake` for verified IPv4 loopback listener management and async-signal-safe cancellation (`hookintake.listen`, `hookintake.listener_authority`, `hookintake.listener_close`, `hookintake.stop_request`, `hookintake.stop_requested`), owns one bounded HTTP/1.1 single-request framer supporting 1 MiB local event intake bodies, and executes `POST /graphql` requests directly through `vendor/odin-graphql/graphql` (`gql.mount` and `gql.execute_single_json`).

### Ownership and lifetime rules

* `odin/eventsserve` borrows argument slices, config views, envelope strings and prior receipt keys from the caller for the duration of each call. Any heap-allocated result takes an explicit caller allocator and provides a matching `destroy` procedure that clears the struct on return.
* `odin/cmd/noko/events_emit_serve_darwin.odin` owns all open file descriptors, advisory file locks, loopback sockets, temporary read-only store directories and scratch buffers. Every acquired resource is released via `defer` on success, refusal, allocation failure and signal cancellation.
* Avoid Odin reserved words `foreign` and `distinct` as identifiers. Avoid Quint builtins `head` and `next` as identifiers and use domain-specific names such as `first_entry`, `advance_event`, `limit_left`, `emit_step` and `serve_step`.

## CLI argument grammar

`eventsserve.claims(args)` scans options and their values in the same manner as `odin/eventvalidationcli.claims` and returns true only when the first positional operand is `emit` or `serve`. Option values named `emit` or `serve` passed to another verb (such as `noko events receive --event emit`) are never claimed.

`eventsserve.parse_args(args)` enforces the historical `events.rs` grammar.

* Accept bare boolean flags `--help`, `-h` (leaf help), `--read-only` and `--dry-run`.
* Accept value options in separate form (`--name value`) or non-empty attached form (`--name=value`) for `--scope`, `--output`, `--event-file`, `--file`, `--mock-scenario`, `--status`, `--limit` and `--runtime-environment-channel`.
* Reject empty attached values with `invalid option`, missing values with `option requires a value`, unknown flags with `unknown option --NAME` and duplicate value options with `duplicate option --NAME`. Keep removed D39 path flags (`--session-store`, `--artifact-root`, `--workflow-definition-dir`, `--event-root`, `--runtime-environment-file`) rejected as unknown options.
* Validate values before duplicate checks.
  * `--limit` parses as decimal unsigned 32-bit integer in `1..=1000` inclusive. Any syntax error, overflow or out-of-range value fails with `--limit must be between 1 and 1000`.
  * `--output` accepts `json`, `jsonl`, `text` or `table`, else `invalid output format`.
  * `--scope` accepts `project`, `user`, `all` or `auto`, else `invalid scope`.
  * `--status` accepts `dispatched`, `skipped` or `failed`, else `invalid event status`.
* Positional arity requires exactly one `<source_id>` for `emit` and zero extra positionals for `serve`. Any mismatch fails with `invalid event command arguments` and exit code 2 before any storage or socket I/O.
* Leaf help exits 0 with usage text on stdout before any storage or socket I/O.

## Event root resolution and file safety

Resolve the event root using the same order as `odin/eventvalidationcli`.

1. Inspect `XDG_CONFIG_HOME/noko/config.toml` when `XDG_CONFIG_HOME` is set and valid, else `HOME/.config/noko/config.toml`.
2. When `config.toml` exists under a private directory, read `paths.event_root` with the strict TOML subset parser. Refuse invalid paths or unsafe files.
3. Otherwise default to `HOME/.noko/nokoapp/events`.

Walk directories with `O_NOFOLLOW` and `O_CLOEXEC`, check `odin/eventschedules.root_admitted` ownership and permission rules, refuse symlink components and non-regular files and cap read sizes before allocating. Never leak file bytes, SQLite error strings or payload bytes in stderr diagnostics.

## Manual emit contract

`noko events emit <source_id>` runs synchronously in the foreground.

1. Load `events.json` from the verified event root, decode via `odin/eventschedulefile.visit_bytes` and validate via `odin/eventschedules.each_diagnostic`. Refuse any invalid configuration with exit 1 and empty stdout.
2. Verify `<source_id>` matches a source in the validated configuration. Otherwise fail with `source not found` and exit 1.
3. Require `--event-file` or `--file` (preferring `--event-file` when provided). Missing both fails with `--event-file is required`.
4. Read and parse the JSON payload file with strict UTF-8, nesting depth and size bounds. Malformed JSON fails with exit 1 before any dispatch or receipt write.
5. Build `EventEnvelope`. If the parsed JSON object has valid `source_id`, `event_id`, `payload` and integer `occurred_at`, use it as the envelope. Otherwise wrap the JSON value as `payload` with `source_id` set to `<source_id>`, `event_id` taken from non-empty string `payload.eventId` or a generated `evt-<pid>-<nanos>` identifier and `occurred_at` set to current Unix seconds.
6. Enforce `envelope.source_id == <source_id>`. A mismatch fails with `event source does not match` and exit 1 without dispatching or appending any receipt.
7. Validate the serialized envelope size against `MAX_ENVELOPE_BYTES` (1 MiB) and non-empty `event_id`. Failure exits 1 without state mutation.
8. Read existing `receipts.jsonl` under a shared file lock if present, validating every non-empty record against the `odin/eventhistory` receipt schema so emitted receipts remain readable by `noko events list`.
9. Iterate `config.rules` in configuration order where `rule.source == <source_id>`.
   * Call `eventsserve.match_and_deduplicate` with the prior receipts and `(source_id, event_id, rule_id)`.
   * When an existing receipt matches `(source_id, event_id, rule_id)`, emit that stored receipt with `"duplicate": true` and perform no dispatch and no append.
   * Otherwise compute `receipt_id` with `eventsserve.compute_receipt_id` (SHA-256 over 8-byte big-endian length-prefixed `source_id`, `event_id`, `rule_id`, taking the first 16 digest bytes as `evt-<32 hex>`).
   * When `--dry-run` or `--read-only` is set, produce outcome `{"kind":"skipped","reason":"read-only"}` and write no session, runstore or Hako SQLite state.
   * Otherwise resolve and dispatch the rule locally through the existing validated catalog and workflow interfaces defined in the local dispatch section below, honoring `--scope`, `input_template` bindings and `--mock-scenario` validation while keeping any agent execution strictly behind `vendor/miko`. Produce `{"kind":"dispatched","session_id":"..."}` on success or `{"kind":"failed","reason":"..."}` on dispatch failure.
   * Append the new `EventReceipt` JSON line (matching `odin/eventhistory` snake_case fields `receipt_id`, `event_id`, `envelope`, `rule_id`, `outcome`) to `receipts.jsonl` under an exclusive lock (`0o600`, `O_NOFOLLOW`, `fsync`).
   * Emit the receipt with `"duplicate": false`.
10. Render output with recursively sorted object keys and trailing LF. `--output jsonl` writes one JSON object per line (zero bytes when empty). All other formats write the JSON array. Exit 0 on completion and 1 on any error with stdout kept empty until serialization succeeds.

## Local workflow dispatch, input templates and mock-scenario contract

Both `events emit` and `events serve` share one deterministic local rule dispatch path in `odin/cmd/noko/events_emit_serve_darwin.odin` when `read_only` is false.

1. Structured `input_template` extraction and rendering run in pure `odin/eventsserve` before any catalog open or launch.
   * Extract each rule's `input_template` JSON object from the validated `events.json` bytes with strict nesting depth (`<= 32`).
   * Render top-level object string entries by substituting `{{ event.payload.<field> }}` and `{{ event.<field> }}` against the validated `EventEnvelope`. Populate `odin/planhost.Input_Set` through `planhost.input_add_binding`, enforcing `planhost.MAX_INPUT_BINDINGS` (64) and `planhost.MAX_INPUT_BYTES` (270336), and borrow the result via `planhost.input_view`.
   * Missing template placeholders, non-object `input_template` or `planhost` capacity overflows fail the rule cleanly with `{"kind":"failed","reason":"invalid input template"}` before any catalog open or launch.
2. Scope, live head resolution, selection and admission use the exact public, non-stdout-polluting Odin boundaries at `87cbcbec` (matching `catalog_run` in `odin/cmd/noko/catalog_darwin.odin`).
   * Open the verified catalog root via `catalog_read_root` and release it via `catalog_close_root` (reading `NOKO_CATALOG_CONFIG` and `NOKO_CATALOG_STORE` private `0700` directories).
   * Check `--scope` (`project`, `user`, `all`, `auto`) using `odin/eventvalidation.scope_admitted` against `root.config_device` and `root.config_inode` compared with the personal config directory and current project `.noko` directory, matching `odin/eventvalidationcli`.
   * Open the catalog via `catalog.open(root, .Existing, allocator)` with `caller := catalog.Caller{principal = "local", read = true}`.
   * Obtain the live head `catalog.Detail` via `catalog.detail_inputs(&owner, caller, rule.workflow, {}, false, inputs, allocator)` and release it via `defer catalog.release_detail(&detail)`. A `.Missing` error fails the rule with `"workflow not found"`, `!detail.current || !detail.active` fails with `"workflow deactivated"`, and any other error fails with `"workflow admission failed"`.
   * Construct `head_snapshot := catalog.Snapshot{authority = detail.authority, id = rule.workflow, sequence = detail.sequence}`, select the pinned plan via `catalog.select_head_plan_inputs(&owner, caller, head_snapshot, inputs, allocator)`, close `&owner` via `catalog.close(&owner)` and release the selection via `defer _ = catalog.finish(&selection)`.
   * Re-admit the selected plan under the independent runtime profile `runtime := planhost.runtime_caps(false, inputs)` via `catalog.admit_selection(&selection, inputs, runtime)`. If `d.code != .None`, do not launch and fail the rule with `"mock agent execution unavailable"` when `--mock-scenario` was supplied and admission denied agent syntax, or `"workflow admission failed"` otherwise.
3. In-process execution runs without writing to stdout or altering `events serve` signal handlers.
   * Execute `&selection.plan` synchronously via `odin/flowplan/local.execute(&selection.plan, runtime, cfg, driver, &observations, allocator)` using `cfg := flowrun.Run_Config{run_id = 1, max_steps = flowrun.MAX_BUDGET, deadline_ms = flowrun.DEFAULT_DEADLINE_MS}` and a `local.Driver` backed by `flowrun.darwin_wait`, `flowrun.darwin_now_ms`, cancellation bound to `hookintake.stop_requested()` and agent worker callbacks wired to `flowrun.start_agent_worker` and `flowrun.join_agent_worker`. Release the returned `flowrun.Run_Result` via `flowrun.run_result_release(&res)`.
   * Because `odin/flowplan/local.execute` returns `(flowrun.Run_Result, flowplan.Diagnostic)` directly to the caller, stdout is never polluted for either `events emit` JSON/JSONL output or `events serve` empty-until-stop output. Any agent execution stays strictly behind `vendor/miko` via `odin/flowrun` and never bypasses Miko or fabricates fake agent output.
4. `--mock-scenario PATH` is validated as a private regular JSON file (`O_NOFOLLOW`, `O_CLOEXEC`, `<= 1 MiB`, nesting depth `<= 32`) whenever the flag is provided, including under `--dry-run` and `--read-only`.
   * Required schema is a JSON object with `"mode"` equal to `"strict"` or `"lenient"` and `"nodes"` mapping non-empty node ID strings to arrays of response objects containing `"output"`. Malformed or unreadable scenario files exit 1 before any dispatch or receipt append.
   * Under `--dry-run` or `--read-only`, no user Hako SQLite database (`catalog.sqlite` or `runtime-message-log.sqlite`) or run store is created or modified.
   * Because unmodified `odin/catalog`, `odin/planhost`, `odin/flowplan/local` and `odin/flowrun` at `87cbcbec` do not provide a mock-agent step interceptor, non-dry-run dispatch runs the admitted catalog workflow in-process via `odin/flowplan/local.execute` for local deterministic workflows and returns `{"kind":"failed","reason":"mock agent execution unavailable"}` if a workflow requires live agent steps that have no authorized Miko backend. No fake success or Miko bypass is allowed.

## Bounded local event listener serve contract

`noko events serve` runs one isolated local loopback listener in the foreground until `--limit` is exhausted, a fatal stdin runtime environment frame arrives or cancellation arrives.

1. Load and validate `events.json` via `odin/eventschedulefile.visit_bytes` and `odin/eventschedules.each_diagnostic`. Validate `--mock-scenario` if provided.
2. Validate `--runtime-environment-channel`. Absent is allowed, `stdin` enables bounded runtime environment updates and any other value fails with `invalid runtime environment channel` (exit 1, empty stdout) before binding a socket.
3. Compute `read_only = flag("read-only") || flag("dry-run")`. When `read_only` is true, create a private `0700` temporary store directory beneath the run temp root and clean it up on exit. User Hako SQLite databases, `receipts.jsonl`, cursor files and user event root directories are never created or modified in `read_only` mode.
4. Install async-signal-safe `SIGINT` and `SIGTERM` handlers calling `hookintake.stop_request()` and ignore `SIGPIPE`.
5. Mint one 32-byte random `probe_token` via the OS CSPRNG encoded as 64 lowercase hex digits and wipe it on every exit with `mem.zero_explicit`.
6. Bind an isolated IPv4 loopback listener (`127.0.0.1:0`) via `hookintake.listen(0)` and release it via `hookintake.listener_close`. Verify `net.IP4_Loopback` and valid ephemeral port before accepting connections. Never bind non-loopback addresses or connect to external hosts.
7. Publish readiness before entering the poll loop by writing one bounded JSON line to `stderr` while keeping `stdout` completely empty until clean shutdown.
   * Format is `{"ready":true,"host":"127.0.0.1","port":PORT,"url":"http://127.0.0.1:PORT","probe_token":"<64 hex>"}\n`.
   * Using `stderr` for readiness works identically in normal and `--read-only`/`--dry-run` modes without writing any file into user directories and keeps `stdout` strictly reserved for `{"stopped":true}\n`.
8. Poll the listening socket and, when `--runtime-environment-channel stdin` is active, poll `stdin` in the same bounded `posix.poll` loop.
   * Stdin frames are newline-terminated (`\n`) UTF-8 JSON objects capped at 65536 bytes per line (`MAX_ENV_FRAME_BYTES`).
   * Each frame must contain exact keys `"generation"` (positive `u64` strictly greater than the last accepted generation, starting from 0) and `"values"` (JSON object with at most 256 non-empty ASCII keys mapped to string or `null` values).
   * Staged updates commit atomically only after the whole frame validates. On EOF on `stdin`, stop polling `stdin` and continue serving HTTP requests.
   * On any invalid frame (malformed JSON, invalid UTF-8, line over 65536 bytes, missing or unknown keys, non-monotonic generation or non-string/non-null value), apply no partial update, close the listener, remove any temporary store, leave `stdout` empty, write one bounded static error line to `stderr` without echoing raw stdin bytes and exit 1.
9. Serve bounded HTTP/1.1 requests over loopback using one host framer in `events_emit_serve_darwin.odin` (one request per accepted IPv4 loopback connection, `Connection: close`, no pipelining, headers capped at 8192 bytes, rejecting `Transfer-Encoding`, `Content-Encoding`, `Expect`, `Upgrade`, mismatched `Host` or duplicate/foreign `Origin`).
   * `GET /healthz` requires exact bound `Host: 127.0.0.1:<port>` and empty body, returning `200 OK` with `{"ok":true}` without authentication and without decrementing `--limit`.
   * `POST /events/emit` is the local event intake route. It requires exact bound `Host`, `Content-Type: application/json` (optional `; charset=utf-8`), `Content-Length` in `1..=1048576` (`MAX_ENVELOPE_BYTES`), constant-time `Authorization: Bearer <probe_token>` and absent or single exact `Origin: http://127.0.0.1:<port>`.
     * Body JSON is either a full `EventEnvelope` (`source_id`, `event_id`, `occurred_at`, `payload`) or a wrapper object (`source_id`, `payload`, optional `event_id`).
     * On valid admission, evaluate matching rules in order. Under `read_only`, suppress side effects and record no changes to user files or user Hako SQLite stores. Under normal mode, deduplicate against `receipts.jsonl`, dispatch matching rules locally and append new receipts.
     * Return `200 OK` with `{"receipts":[...],"suppressed":<bool>,"remaining":<int|null>}`.
     * Return `400 Bad Request` (`{"error":"bad_request"}`, `{"error":"unknown_source"}` or `{"error":"invalid_envelope"}`) for malformed framing, malformed JSON, unknown or mismatched `source_id` or empty `event_id`. Return `401 Unauthorized` (`{"error":"unauthorized"}`) for missing or wrong bearer token, `403 Forbidden` (`{"error":"forbidden"}`) for bad `Origin`, `413 Payload Too Large` (`{"error":"payload_too_large"}`) above 1 MiB, `415 Unsupported Media Type` (`{"error":"unsupported_media_type"}`) for wrong `Content-Type`, and `503 Service Unavailable` (`{"error":"stopped"}`) if already stopped. None of these error responses decrement `--limit` or mutate state.
   * `POST /graphql` enforces the same `Host`, `Content-Type`, `Authorization: Bearer <probe_token>` (`401`) and `Origin` (`403`) checks with a 65536-byte body cap (`413`), then executes synchronously via `vendor/odin-graphql/graphql` (`gql.mount` and `gql.execute_single_json`) against a fixed host principal and `authorize` callback.
     * Exposed read-only query surface consists of `eventsServeStatus` returning `{ readOnly, limitRemaining, processedCount, sourceCount, ruleCount }` and `eventSources` returning `[{ id, kind }]`.
     * Zero mutations are mounted. GraphQL queries never decrement `--limit` and never mutate storage. HTTP status mapping follows `vendor/odin-graphql/graphql/transport` (`200`, `400`, `401`, `403`, `413`, `415`, `500`).
   * Unknown paths return `404 Not Found` (`{"error":"not_found"}`) and wrong methods on known paths return `405 Method Not Allowed` with an `Allow` header (`{"error":"method_not_allowed"}`). Neither decrements `--limit`.
10. Enforce bounded `--limit` countdown through `eventsserve.Limit_Tracker`.
   * When `--limit N` is set (`1..=1000`), initialize `remaining = N`.
   * Every admitted event on `POST /events/emit` decrements `remaining` by 1, counting both dispatched events and suppressed events (including `read_only` skips and duplicate suppressions).
   * When `remaining` reaches 0, mark the tracker stopped, stop accepting further events, close the listener and temporary store cleanly, write `{"stopped":true}\n` to stdout and exit 0.
11. On `SIGINT` or `SIGTERM` cancellation, exit the poll loop cleanly, release the listener and temporary store, write `{"stopped":true}\n` to stdout and exit 0.

## Formal verification contracts

### Lean proof (`odin/eventsserve/proofs/EventsServe.lean`)

Keep the Lean file warning-free with no `sorry` and no custom axioms. Model the core pure decisions and prove the following theorems.

* `duplicate_emit_idempotent` shows that when `(source_id, event_id, rule_id)` is already in the receipt log, the emit transition returns `duplicate = true`, appends nothing and leaves the receipt log equal to its prior state.
* `emit_repeat_preserves_log` shows that running emit twice for the same valid event and rule produces the exact same receipt log as running it once.
* `limit_step_decrements_both` shows that both dispatched and suppressed outcomes decrement `remaining` by 1 whenever `remaining > 0`.
* `limit_exact_termination` proves by induction on `n` that starting from `remaining = n` (`1 <= n <= 1000`), after `n` processed events (any mix of dispatched and suppressed), `remaining = 0`, `stopped = true` and any subsequent event is refused with zero state change.
* `invalid_event_no_effect` proves that mismatched `source_id` or malformed/oversized payloads produce a rejection with unchanged receipt log and unchanged `remaining`.

Include a real failure control in the verification script that runs Lean on a deliberately broken conjecture or mutant and requires a non-zero exit.

### Quint model (`odin/eventsserve/model.qnt`) and replay

Model the combined emit and serve state machine in `odin/eventsserve/model.qnt` without using builtins `head` or `next`.

* State variables track mode (`emit` or `serve`), `read_only`, `limit_enabled`, `limit_left`, `stopped`, `receipts` (set/list of `(source_id, event_id, rule_id)`), `user_store_writes`, `last_outcome` and `last_error`.
* Safety invariants assert no duplicate `(source_id, event_id, rule_id)` entries ever appear in `receipts`, `limit_left >= 0`, `stopped` holds iff `limit_enabled and limit_left == 0` or cancelled, `read_only` implies `user_store_writes == 0` and invalid events never change `receipts`, `user_store_writes` or `limit_left`.
* Deterministic witnesses cover normal emit, duplicate emit suppression, mismatched `source_id` failure, malformed payload failure, serve with `--limit` counting mixed dispatched and suppressed events to exact stop, serve with `--read-only` leaving user store untouched and serve cancellation.
* Replay decoded witnesses from a separate replay package against the public production procedures of `odin/eventsserve`, checking initial state and every observable after each step.
* Compile targeted mutants (skipping duplicate suppression, not counting suppressed events against `--limit`, off-by-one stop and admitting mismatched `source_id`) and require every mutant to diverge on replay before restoring clean replay.

## Test and gate plan

Add `verify:events-emit-serve` to `mise.toml` and include it in `tasks.test.depends` while preserving every existing task unchanged. `tests/events_emit_serve/check.py` owns the focused gate and runs all commands in the foreground with private `0700` directories created via `python3 -B scripts/odin_paths.py` and `mktemp -d "$root/run.XXXXXXXX"`.

1. Package boundary checks via `.agents/skills/odin-package-design/scripts/deps.py` confirming `odin/eventsserve` has no forbidden imports and `odin/cmd/noko` links `odin/eventsserve`, `odin/eventstore` and `odin/hookintake`.
2. Lean proof check via `.raven/raven lean prove odin/eventsserve/proofs/EventsServe.lean` plus a negative failure control.
3. Quint check, witness generation, production Odin replay and compiled mutant divergence checks.
4. Native Odin unit tests for `odin/eventsserve`, `odin/cmd/noko/events_darwin_test.odin` and `odin/cmd/noko/events_emit_serve_darwin_test.odin` in both checked debug and `-o:speed` modes with bad memory fatal and tracking allocator leak checks.
5. Real `noko` debug and `-o:speed` CLI and loopback HTTP fixtures in `tests/events_emit_serve/check.py`.
   * `events emit` with valid `events.json`, `--event-file` and `--file`, `--dry-run`, `--mock-scenario` (valid and malformed fixture files), `--scope`, `input_template` binding and overflow checks, `--output jsonl`, cross-process duplicate `eventId` suppression, mismatched `source_id`, unknown source, malformed payload and `noko events list` interoperability on the appended `receipts.jsonl`.
   * `events serve` discovering the ephemeral port and `probe_token` from the stderr readiness line, exercising `GET /healthz`, `POST /events/emit` and `POST /graphql` (valid auth, missing/wrong bearer 401, foreign `Origin` 403, oversized body 413, bad JSON 400), `--limit` exact termination counting both dispatched and suppressed events with `{"stopped":true}\n` on stdout, `--read-only` and `--dry-run` byte-for-byte non-mutation of user Hako SQLite stores and `receipts.jsonl`, `--runtime-environment-channel stdin` valid monotonic updates and invalid frame exit 1 with empty stdout, and clean signal cancellation.
   * Regression probes confirming `noko events --help`, `validate`, `schedules`, `occurrence`, `list`, `replies` and ledger leaves (`init`, `receive`, `replay`, `deliver`, `ack`, `reconcile`) remain unchanged.

## Verification handoff

The workflow verification node owns these foreground commands and records the final exit status and complete log path for each.

```sh
git diff --check HEAD
mise run --jobs 1 --continue-on-error verify:events-emit-serve ::: verify:event-delivery ::: verify:event-validation ::: verify:event-reply-reads ::: verify:hook-intake ::: verify:packages
```

No builds, proofs or tests ran during this design step. Implementation begins only after independent Neon design review approves this document.

## Explicit non-goals and remaining boundaries

* No live remote providers, external network calls, real accounts, credentials or host configuration changes.
* No Turso dependency. All SQLite access uses pinned Hako SQLite.
* Live cron background schedulers, external chat gateways and remote webhooky polling remain outside this local offline emit and bounded loopback serve contract and are not claimed as parity.
