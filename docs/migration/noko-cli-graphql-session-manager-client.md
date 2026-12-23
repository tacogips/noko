# GraphQL session and manager commands

Revised design against the prepared 87cbcbec checkout. Acceptance is open.
Only Neon revises this document. A separate independent Neon reviewer
must approve the design before implementation.

## Reachability and scope

At a5e62e1a compare `src/commands/services/graphql.rs`, its `session.rs`,
`manager.rs` and `schema.rs` modules, `src/composition/session_store.rs`,
`crates/services/noko-graphql/src/manager.rs` and
`tests/integration/cli_graphql.rs`. Both `noko graphql` and `noko gql`
execute a local schema in process as the local owner. No URL, listener or
running daemon is required.

The audit's eight names cross two existing dispatch paths in
`odin/cmd/noko/main.odin`. Line 266 routes `session`, `inspect-session`
and `workflow-session` to `snapshot_cli_main` under both prefixes. Line
359 routes `session-health` and `session-progress` to
`graphql_session_report_main`. Only the five manager actions reach
`graphql_main` in `odin/cmd/noko/graphql_darwin.odin` and currently fail
there.

### In-scope deliverables

* Wire the five manager actions (`manager-session`, `send-manager-message`,
  `replay-communication`, `retry-communication` and
  `retry-communication-delivery`) through `odin/cmd/noko/graphql_darwin.odin`
  and the allowed GraphQL CLI packages under both `noko graphql` and
  `noko gql`.
* Keep `execute`, `document`, `schema`, top-level `graphql`/`gql` help and
  all other existing routes intact. Use the invoked prefix from argv for
  manager action help.
* Update superseded blanket refusals in `tests/graphql_document/check.py`
  while keeping its malformed controls, document execution and schema
  assertions intact.
* Verify the three already-wired explicit-store snapshot routes (`session`,
  `inspect-session` and `workflow-session`) as-is through real private CLI
  processes without modifying out-of-scope files.

### Out-of-scope routes and limitations

`odin/cmd/noko/main.odin`, `odin/cmd/noko/snapshot_cli_darwin.odin`,
`odin/cmd/noko/activity_cli_darwin.odin`,
`tests/graphql_session_snapshot/check.py` and
`tests/session_activity/check.py` are outside the permitted edit scope of
this checkout. Because `main.odin` claims the snapshot and activity names
before `graphql_main` runs and those tests pin their current explicit-store
refusals, changing those handlers or tests for default store lookup,
`--output jsonl` on `session-health` and `session-progress`, or
`--include-children` on `session-progress` is out of scope here. Never
intercept startup or add an unreachable second parser. Leave those routes
and pinned tests untouched and report them as documented remaining
limitations.

## Command contract

The contract below applies to the five in-scope manager actions under both
`noko graphql` and `noko gql`. Accept option and value pairs in any order
around the positional operand. Default to compact JSON plus newline. On
success print only the selected field and exit 0. Text prints one top-level
key per line, a colon and space, then the JSON value including quotes,
arrays, objects and null.

| Action | Input and selected result |
| --- | --- |
| `manager-session` | One positional manager session ID selects `managerSession(managerSessionId: $id)` with JSON leaves `session` and all ordered `messages`. Show `<manager-session-id>` in help. |
| `send-manager-message` | No positional. Require exactly one of `--message` and `--message-file`. Select `sendManagerMessage` with `accepted managerMessageId parsedIntent { kind } createdCommunicationIds queuedNodeIds rejectionReason workflowId workflowExecutionId managerSessionId`. |
| `replay-communication` | Select `replayCommunication` with `sourceCommunicationId workflowExecutionId replayedCommunicationId status`. |
| `retry-communication`, `retry-communication-delivery` | Both select `retryCommunicationDelivery` with `communicationId activeDeliveryAttemptId status`. |

* All five manager actions accept optional `--store ROOT` at most once in
  any order. Its value must be non-empty, must not start with `--` and must
  pass `runhost.root_spelling_ok`. Reject a missing value, duplicate
  `--store` or invalid root spelling with usage on stderr, exit 2, empty
  stdout and no I/O beyond diagnostics.
* Action help runs offline with exit 0 when `-h` or `--help` is the first
  argument after the manager action. Print the invoked prefix (`graphql` or
  `gql`), the action name, `<manager-session-id>` for `manager-session` and
  the action's `Options` line including `--store`. Keep top-level
  `graphql`/`gql` help and `execute`/`document`/`schema` help unchanged.
* All mutations require `--workflow` and `--execution` as workflowId and
  workflowExecutionId. Allow `--idempotency-key` and `--manager-session-id`.
  Requeues require exactly one positional communication ID or
  `--communication-id` and allow `--reason`. Send alone allows
  `--manager-node-exec-id`, `--actions` and `--attachments`. Preserve input
  presence. Read bounded UTF-8 files verbatim. The two JSON options take
  inline JSON or `@path`. Validate before dispatch. Only absent, null and
  empty arrays are supported by the resolver. Preserve empty array presence.
  Only inline `--message` may consume a value beginning with two dashes.
* Managers accept `--output json|text` only. Reject `--session-store`,
  extra operands, duplicate flags, unknown or incomplete options and
  invalid formats with usage on stderr, exit 2, empty stdout and no I/O
  beyond diagnostics.
* MissingTarget JSON applies only when zero arguments follow the action
  (`len(args) == 0`, matching a5e62e1a
  `src/commands/services/graphql/manager.rs`) for `send-manager-message`,
  `retry-communication` and `retry-communication-delivery`. It exits 1 with
  empty stderr and one sorted JSON object on stdout carrying `command`
  equal to the invoked action, `scope` equal to `graphql`, `exitCode` 1 and
  `error` equal to `graphql ACTION requires TARGET` with
  `a persisted session id` for send or `a target` for retry. When any
  argument follows the action, including `--store ROOT` alone, normal
  option parsing runs and missing required operands exit 2 with usage on
  stderr. Zero arguments to `replay-communication` or `manager-session`
  exit 2 with usage on stderr.
* Manager GraphQL errors exit 1 on stderr with the first `CODE:message`,
  defaulting to `GRAPHQL_ERROR` and `GraphQL request failed`. Null
  `managerSession` lookup gives `SESSION_NOT_FOUND:Session not found`.
  Valid opaque missing IDs such as `missing-session` must reach missing
  semantics. Local file, configuration, store resolution and execution
  failures exit 1 on stderr. Redact private input. Never emit partial data
  as success.
* The three already-wired snapshot routes (`session`, `inspect-session` and
  `workflow-session`) remain governed by `odin/cmd/noko/snapshot_cli_darwin.odin`
  and are verified as-is with explicit `N --store ROOT [--output json|jsonl|text]`,
  returning the `workflowSession(sessionId: $id)` object on exit 0 or the
  complete GraphQL error envelope on stdout with exit 1 for
  `SESSION_NOT_FOUND` and `SESSION_STORE_ERROR`.

## Authority and effects

Store resolution for the five manager commands is strictly fail-closed.

1. When explicit `--store ROOT` is passed, it takes exclusive precedence.
   Do not consult `HOME`, `XDG_CONFIG_HOME` or `config.toml`, and never
   fall back after refusal.
2. When `--store` is omitted, call
   `taskreconcile/local.resolve_database(HOME, XDG_CONFIG_HOME)` as in
   `task_reconcile_darwin.odin`. If it returns an error message, fail
   closed with exit 1 on stderr and no fallback.
3. Map only the canonical default database path
   `$HOME/.noko/nokoapp/sessions/runtime-message-log.sqlite` to its
   existing private parent directory `$HOME/.noko/nokoapp/sessions`. Verify
   that the directory exists and is a valid private directory before use.
   Refuse an absent, symlinked or otherwise invalid directory without
   creating it, exiting 1 on stderr with no fallback.
4. Whenever `[paths].database` overrides to any non-default path, including
   sibling databases sharing a parent directory, fail closed with exit 1 on
   stderr and no fallback.
5. Never initialize profiles, create directories, convert a Rust database,
   scan other stores or treat a ledger row as run authority.

Follow [snapshot](noko-graphql-session-snapshot.md) and
[manager operations](noko-graphql-manager-operations.md). Use
`manager_legacy_init` with `manager_perform`, its one-shot lifecycle,
principal, limits and pinned odin-graphql. Use fixed Rust documents and
typed variables with a checked codec in both directions. No handwritten
JSON, query matching, extra selection or change to RPCs. Lookup uses the
local owner read grant. For writes obtain the exact canonical run and
current revision from confirmed `runhost.manager_borrow` evidence, release
the borrow, then enforce that fence again at publication. Never take a
revision from an untrusted payload or retry a stale write.

Keep typed decisions in a pure CLI package without Darwin, SQLite or
providers. The host owns files, bounded buffers and request arena through
rendering. Borrow argv synchronously, copy retained data before release,
close and free once on every path. Reject overflow and allocation failure.
Keep ownership and Hako SQLite transactions in the existing manager path.
Fresh send publishes once. Replay copies a delivered source. Retry spends
one open delivery failure exactly once. Key hits return the original ID,
changed intent conflicts and unkeyed repeats are distinct. Preserve reason,
source links and refusal receipts across restart. Report queued only after
durable inbox acceptance. Never retry automatically after response loss.

Rust attempted resume even on receipt hits. Local inbox acceptance grants
no wake or execution authority. Native runs have bounded numeric IDs and
the confirmed snapshot exposes sessionId, rootSessionId, parentSessionId
and nullable status. Keep the manager projection and unavailableFields.
Remaining limitations are default store lookup for `session`,
`inspect-session`, `workflow-session`, `session-health` and
`session-progress`, `--output jsonl` for `session-health` and
`session-progress`, `--include-children` for `session-progress`, arbitrary
database-to-run-root binding for `[paths].database` overrides, full Rust
snapshots, child history without verified edges and automatic resume. Never
synthesize missing evidence.

## Acceptance after approval

1. Prove in Lean for every typed request and grant that dispatch occurs
   only for a valid, uniquely targeted matching action and bound store,
   writes additionally require the same confirmed execution and fence,
   and each invocation issues at most one owner operation. Help, invalid
   input, mismatch and a second dispatch issue none. Prove by induction
   over the consumed flag without admits or new axioms. This covers the
   decision, leaving parsing, storage and effects to native checks.
2. Record init and every input in deterministic Quint witnesses for all
   five manager actions, both retry spellings, conflicting sources, absent
   binding, stale fence and repeated dispatch. Replay inputs alone through
   the public production Odin decision from a separate consumer. Compare
   route, grant, target, effect count, consumed state and refusal after
   every step. Require a stale-fence mutant to diverge at the intended
   step. Missing traces, crashes and unrelated failures fail. Keep
   generated material in .raven and minimized regressions under tests.
3. Drive real private CLI processes for both `noko graphql` and `noko gql`
   in checked and optimized modes with bad memory fatal. Resolve the build
   root before changing HOME. Isolate HOME, XDG and temporary paths per
   AGENTS.md. Use synthetic confirmed parked runs, multiple owners, roots,
   siblings and more messages than one page. For the five manager commands,
   check explicit `--store ROOT` selection, canonical default store
   resolution, absent default directory refusal, `[paths].database`
   override refusal including sibling databases in a shared parent,
   zero-operand MissingTarget JSON versus `--store ROOT` alone usage
   refusal, option orders, alias help including `--store`, escaping, file
   inputs, json and text formats, exact keys, values, streams and exits
   against the Rust consumer cases. Verify the three already-wired
   explicit-store snapshot routes (`session`, `inspect-session` and
   `workflow-session`) as-is. Compare with real local GraphQL execution and
   reopened SQLite state.
4. Restart between send, duplicate, replay, refused delivery, retry and
   spent retry. Derive IDs from results. Assert ordered rows, payloads,
   receipts, inbox counts, unchanged run evidence and no cross-owner reads.
   Exercise missing records, wrong workflow or claim, malformed JSON,
   unsupported arrays, unsafe roots, absent default sessions directory,
   non-default `[paths].database` override, stale revision, terminal runs,
   busy store and lost reply. Check zero unintended effects. No response
   files, live providers, external services or Turso.
5. Add `verify:graphql-session-manager-cli` under normal mise test with
   shared CLI build dependencies. Preserve inherited commands, order,
   proofs, mutants, counts and package guards. In `tests/graphql_document`
   update only superseded blanket refusals to exact consumer assertions and
   retain malformed controls. Keep out-of-scope snapshot and activity
   handlers and their pinned tests untouched, with all remaining
   limitations documented above. Verification owns the supplied checks and
   five tasks in order, recording final exits and complete log paths. The
   coordinator owns integration. Independent Neon final review checks
   hardcoding, readability, product behavior, proofs and test integrity
   and reports remaining gaps separately.
