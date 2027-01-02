# Session activity at one confirmed revision

First design against `000df58628b36e3c7571375d70e5c564da779f82`.
Implementation requires explicit approval from independent read-only design review.
Keep the [session views contract](noko-graphql-session-views.md) and
[monitored progress contract](noko-run-progress.md) in force.

## Compatibility boundary

Rust `a5e62e1aa6e2420f1a24de437dcba95ebf516340` lists
`Cli.session.health`, `GraphQl.session.health`, `Cli.graphql.session-health`
and `Cli.graphql.session-progress` in the surface catalog. The catalog also
lists `gql` as the alias for `graphql`. Restore these Darwin forms.

```text
noko session health N --store ROOT [--output json|text]
noko graphql session-health N --store ROOT [--output json|text]
noko gql session-progress N --store ROOT [--output json|text]
noko workflow serve --session-activity N --store ROOT --once --allow health
noko workflow serve --session-activity N --store ROOT --once --allow progress
```

Accept both prefixes for both GraphQL helpers. Use exact positional grammar.
Reuse status checks for absolute private ROOT and canonical positive decimal
u64 N. Rust took a positional string through `SessionId::new` and accepted
opaque examples such as `owner-a`. Only local numeric IDs resolve here.
Reject zero, signs, leading zeros, overflow, duplicate or extra arguments,
unknown options and missing operands before IO with exit 2. Standalone
verb help exits 0 offline. Default to JSON. Text prints one key and value
per line. Emit one complete field value on success and exit 0.

In `odin/cmd/noko` add only exact routing hooks to `main.odin` before
the relevant fallbacks. Use distinct `session_health_main` and
`graphql_session_report_main` entries and a separate activity serve parser.
Leave catalog precedence, directory verbs, document execution and every
other route alone. No generic GraphQL dispatcher. Each GraphQL helper runs
one fixed local query through the mounted executor under one command grant.
It opens no socket. Direct health calls the same typed read once.

## Fields and decisions

Rust session inspect, GraphQL session commands and composed session views
agree on the health JSON. Serve the scalar query
`query($id: String!) { sessionHealth(sessionId: $id) }` including literals
and aliases. Return exactly `sessionId`, `backendActivity` and `progress`.
Use the decimal ID string. The nested `session.sessionId` alias in Rust
run and status tests belongs to those commands only.

Health `progress` and the activity mode `SessionProgressView` are the same
object with the same 18 keys. The CLI progress helper prints the envelope
`view` object unchanged. The pinned GraphQL types are these.

| Keys | Pinned type | Value |
| --- | --- | --- |
| `sessionId`, `revision` | `String!` | decimal string |
| `terminal`, `status` | `String` | confirmed terminal cause or null |
| `engine` | `SessionProgressEngine` | current object or null |
| `latestBackendEventAgeMs` | `JSON` | non-negative integer or null |
| the 12 unavailable keys below | `JSON` | always null |

`engine` keeps `engineRevision`, `attempts`, `receipts`, `allowanceUsed` and
`allowanceLeft` as decimal `String!` values. The unavailable Rust digest
keys are `parentSessionId`, `workflowId`, `previousStatus`, `failureKind`,
`currentStep`, `currentStage`, `newExecutionCount`, `effectiveStepBudget`,
`gateVisitCounts`, `activeBackend`, `createdAt` and `updatedAt`. The fixed
helper query selects all 18 keys and all five engine members. Engine
attempts cannot establish a count excluding imports. Allowances cannot
establish workflow budgets or gate visits. Rust used persisted counts or
eligible executions and a running backend with fallback. Exclude those
metadata reconstructions, SQLite, raw snapshots, probes, follow, child
rollup and `--include-children`. Reject child selectors.

The age cannot use GraphQL `Int` because the pinned engine limits it to
signed 32 bits. The pinned `JSON` integer is signed 64-bit. Set
`TIME_MS_MAX = max(i64)` for event and clock milliseconds. The producer
records an out-of-range conversion as absent. The codec rejects a stored
time above the bound as corrupt. An out-of-range clock is a missing clock.
Every accepted age therefore fits. Projection still checks the bound before
the `i64` conversion and fails the resolver instead of wrapping.

Rust `noko-observe/src/digest.rs` took the maximum valid RFC3339 event
across executions, including strings and `timestamp`, `observedAt` or `at`
members. Apply that maximum rule to committed typed observations only.
Sample UTC once per report with an injectable clock. Represent presence
separately from u64 Unix milliseconds bounded by `TIME_MS_MAX`. Missing time gives null age and
`unknown`. Guard subtraction. A future maximum gives age zero.

| Age in ms | backendActivity |
| --- | --- |
| 0 through `ACTIVE_MAX_MS = 30000` | `active` |
| 30001 through `QUIET_MAX_MS = 180000` | `quiet` |
| Greater than 180000 | `stalled-suspect` |

Use these report branches even at exactly 180000 and for future events.
The separate Rust probe classifier differs on both points.

## Observation and confirmation

Keep pure maximum, age, classification and publication decisions in
`odin/sessionview` in a separate file. Use value types with no IO or heap.
`odin/runhost` owns descriptors, clock injection and the shared read.
`odin/runstore` owns the monitored evidence codec. Keep schema, transport
and rendering in the command host. Borrow argv and request values only
through synchronous use. Copy allowed scalars into the request arena.
Close descriptors and wipe and release scratch on every exit.

The pinned Miko `agent.Event` carries kind, text and usage. Flowrun
`evidence_emit` forwards class and length after token validation.
Neither structural session events nor monitored `sample_ms` supplies
backend UTC. Record the local UTC receipt instant of each real backend
callback in `progress_emit_evidence` before ring publication. This measures
event observation, with no claim about provider creation time. Use a
checked UTC conversion. Never derive time from dispatch, process elapsed
time, drain time, file metadata, status, reads or synthetic heartbeats.
No event text, tokens, prompts or bodies cross this boundary.

Carry optional time in the existing single producer ring entry. In
`mon_drain` fold the maximum only for current open key, generation and
accepted sequence after admission. Include accepted liveness and ignored
event classes without granting scheduler progress. Exclude stale, revoked,
closed and rejected events. Preserve sequence, loss and cancellation rules.
Discard an incomplete batch on loss or gap. Keep pending maxima per
attempt until its next matching publication. Drain accepted final events
before settlement and fence before reuse. Never transfer pending time to
a replacement or change recovery decisions to force a timestamp.

Extend only immutable monitored evidence with a versioned time suffix
inside the entry commitment. Bind presence and milliseconds to the same
key, record digest, revision and previous commitment. Keep exact v1
encoding for absent observations and old callers. Decode both exact sizes
in mixed chains. Reject invalid tags, lengths, trailing bytes and damaged
commitments. Keep manifest, ordinary and window journal bytes unchanged.
Use existing owner serialization, image then immutable entry then journal
publication. Freeze bytes across retry. Require identical retry content.
Advance only on confirmed append. Unselected debris has no effect.
Never overwrite conflicting evidence or trust an uncertain commit.

Extend `progress_view_read` internally. Derive `session_status` from its
verified receipt and fold times during `progress_load_chain`. Keep all
root, file, device, plan, binding, receipt, manifest, replacement, image
and committed history checks. Compare the fold too on final reload.
Publish only after identical selected revision, digest, chain, engine
and final pins. Never join a second status read. No owner open, repair,
creation, sync, launch, directory search or ambient metadata fallback.

Only a confirmed monitored snapshot can produce a report. A valid old
chain or pre-engine head without time succeeds with unknown activity.
Preserve `UNMONITORED` for a confirmed ordinary run. Missing monitored
manifest or evidence stays `MISSING`. Stray manifest stays `MIXED`.
Preserve every first reader refusal including stale, policy, corrupt,
unsupported, limit and IO. No retry, partial report or unknown success
on failure. Clear prior output on refusal.

## Authority and failure

Reuse the existing one-shot session views host with a distinct mode so
the old usage, grants, one-root limit, schema and errors stay identical.
Mount only the explicitly granted field with pinned `odin-graphql`.
Progress keeps its argument-free typed envelope and existing selections.
Add the age, status and unavailable keys only to the activity mode view.
The `--session-views` schema stays at four view fields. Keep engine and
envelope code semantics. Health alone takes required `String!` `sessionId`
and returns `JSON!`. Its embedded digest conveys no separate root grant.

Reuse non-tty bearer input, exact single Host, IPv4 loopback ephemeral
port, one bounded listener and attempt, deadlines, transport limits and
retirement. Keep 401 on identity failure and existing host exit codes.
Use whole-document validation and authorization before dispatch. Match
the live principal, reservation, root, grant, underlying field and frozen
ID again at resolution. Aliases never grant access. Reject multiple roots
including aliases under the existing raw root cap. Skipped selections read
nothing. Charge before IO. Require live settlement before publication.
Revocation or disconnect cannot restore the borrow.

One rule covers requested IDs. A `sessionId` that is not byte equal to the
canonical decimal of launch N is denied at authorization with no read. This
includes foreign, absent and malformed strings. The answer is the same for
each and discloses nothing about existence.

The pinned engine supplies only fixed extension codes. Custom Rust codes
are not on the wire. This is an intended exclusion.

| Condition | Wire result | Reads |
| --- | --- | --- |
| Bad or missing bearer | existing 401 `UNAUTHENTICATED` | 0 |
| Unmounted field, bad argument shape or type | engine validation or coercion code | 0 |
| Other `sessionId` or denied grant | `FORBIDDEN` | 0 |
| Health read refusal, including absent run | `RESOLVER` with null data | 1 |
| Projection or settlement failure | `RESOLVER` with null data | at most 1 |
| Confirmed progress read refusal | existing envelope `code` and null view | 1 |

The shared typed read returns the view, the `sessionview.Code` and an
`absent` flag. Set `absent` only when a valid store has no directory for
run N. Missing required evidence inside an existing run is damage. The host
keeps this outcome internally for the CLI and never serializes `absent`.

CLI stderr has one fixed category line. An invalid operand prints
`INVALID_SESSION_ID` with usage and exits 2. An absent run prints
`SESSION_NOT_FOUND`. Any other read refusal prints `SESSION_STORE_ERROR`
followed by the typed code name such as `UNMONITORED` or `CORRUPT`. Other
execution failures print the fixed wire code. Read, execution and write
failures exit 1. GraphQL helpers fail on errors or non-OK envelopes. The
CLI is the trusted local operator, so Rust `scope_insufficient` has no local
CLI case. Loopback scope denial is `FORBIDDEN`. Never echo raw inputs,
paths, evidence or store errors.

## Acceptance before integration

Add `verify:session-activity` under `tests/session_activity` in `mise.toml`
and the test aggregate. Retain `verify:graphql-session-views` unchanged.
Require pinned tools and all witnesses. Fail closed on missing prerequisites.

1. Prove in runnable Lean that folding present accepted times yields the
   maximum independent of order and that guarded age selects exactly the
   four ranges above. Check zero, `TIME_MS_MAX` and rejection above it
   without axioms or gaps.
   This proof covers pure arithmetic and folding only.
2. Model grant, observe, reject, commit, reopen, read, revoke and settle
   in Quint. Assert no publication without matching live confirmation,
   at most one read and no uncommitted freshness. Record inputs and op
   from init onward. Replay deterministic ITF witnesses from an external
   Odin consumer through production decisions. Compare all observables
   after each step against independent expectations. Require divergence
   for last-arrival, strict-boundary, future-unknown, zero-as-absent,
   premature commit, stale publication and grant bypass mutants.
3. Inject exact ages 0, 29999, 30000, 30001, 179999, 180000 and 180001,
   future, missing clock, missing event, duplicate and reversed times.
   Include ages 2147483647, 2147483648 and `TIME_MS_MAX`. Refuse larger
   stored times. Exercise real callback to ring to owner to reopened store.
   Cover
   legacy bytes, mixed chains, failed append, torn entry, conflicting
   retry, overflow, replacement, concurrent head change and final pin
   swap. Compare independent expected values and unchanged store trees.
4. Run real debug and `-o:speed` binaries on synthetic monitored and
   ordinary fixtures. Compare both aliases, direct JSON and text and
   authenticated loopback against reopened status and progress. Bound
   real elapsed age with before and after samples. Check missing and
   damaged stores, invalid IDs, roles, wrong or duplicate Host, bearer,
   denied grants, aliased multi-field documents, skipped roots, limits,
   the wire codes and CLI categories in the failure table, the 18 progress
   keys equal in health and progress output,
   revocation, no second connection, exit codes and redaction sentinels.
   Check zero reads on denial and one on success. Exercise allocation
   failure, leak tracking, descriptor cleanup and failed output.
5. Check public imports with positive consumer and private-access negative
   probes and pinned dependency checks. Keep sessionview independent of
   runhost, transport and providers. Change no gitlinks or operator tables.

Use only offline synthetic fixtures and owned child processes. Resolve
`root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Isolate
HOME and all three temp variables under `mktemp -d "$root/run.XXXXXXXX"`.
Separate build and trace directories under `.raven`. Clean only owned
scratch. Preserve complete logs, exit codes and failing seeds. Minimize
confirmed regression traces under tests. No live services or user data.

Verification owns `git diff --check HEAD` and
`mise run --jobs 1 verify:session-activity ::: verify:graphql-session-views`.
The coordinator runs `mise run test` after integration. All checks remain
pending at design time.
