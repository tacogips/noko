# Loopback instance writes

Design for Noko 8560d038, approved by the Neon design review. The checks below
are acceptance requirements. No proof or test result is claimed here; the
verification step records them. See "Implementation notes and limits".

## Evidence and proposed wire contract

At Rust a5e62e1aa6e2420f1a24de437dcba95ebf516340,
`crates/core/noko-surface/src/catalog_rows.rs` and the six
`testdata/parity/features/console/feat-surface-console-instance-*.toml`
rows below agree on POST and path. The probes use JSON `{}`, loopback
Origin and missing IDs where applicable. Their authenticated mutation
and read-back remain pending. In `crates/services/noko-server/src`,
`application.rs` delegates additional handlers and `console.rs` publishes
complete, increasing snapshots with distinct bound controllers.
`src/composition/serve/control.rs` scopes instance commands to the profile.
`src/composition/instances/control.rs` counts starting and running as active,
matches cancellation by instance and session and validates reload after
optional interrupt or wait. These are owner precedents. The JSON fields,
action vocabulary and responses below are new local choices.

Use exactly `WebApi.console.instance-` plus the operation below, under
`/api/v1/instances`. Each row lists all required body keys. Use strings,
canonical public IDs and positive decimal u64 generation strings. A generation
is a process-local version of the target state, scoped by the live host token.

| Operation and fixture suffix | POST suffix | Keys | Effect |
|---|---|---|---|
| create 88564502 | empty | identity, workflow | Persist one birth binding and admit it stopped, or admit an existing row for the same workflow. Never overwrite a row. |
| action c8822100 | /{identity}/actions | generation, action | `start` opens admission on a validated plan. `stop` closes it only when idle. Neither launches work. |
| run 3698c18d | /{identity}/runs | generation | Reserve and launch exactly one session on an open idle instance. |
| cancel 2b7e39a1 | /{identity}/cancel | generation | Latch cancellation for the current owned execution only. |
| cancel-session 11c507cf | /{identity}/executions/{sessionId}/cancel | generation | Additionally require the exact session binding. |
| reload 579ad4d3 | /{identity}/reload | generation | Replace one idle host-held plan atomically, preserving admission and the stored row. Refuse active work without interrupting it. |

Return bounded no-store JSON with identity, generation, state and applicable
sessionId only. Use 201 for new creation, 202 for accepted asynchronous work
and 200 for applied or unchanged state. Acceptance never promises completion.
Keep original admission errors. Use stable error codes with 400 for invalid
input, 403 for missing authority, 404 for absent or foreign targets, 409 for
stale, conflicting, closed or busy state, 422 for rejected plans or application
input, 503 for unavailable owners or capacity and 500 for storage or internal
failure. Never echo bodies, paths, environment, diagnostics or foreign state.

## Authority and composition

* Proposed operator opt-in is exactly `NOKO_WEB_INSTANCE_WRITES=1` at serve
  startup with explicit store, scope and an operator-selected absolute
  `NOKO_WEB_INSTANCE_DEFINITION` for one local workflow. Default off.
  Writes also require an absolute `NOKO_WEB_INSTANCE_RUNS`, the run root
  described below. Keep help unchanged. Pin private root, definition location, profile, scope,
  process and live publication ownership. Reject unsafe links, substitution,
  lost ownership or ambiguous configuration. Recheck before effects. Only
  operator locations and owner-generated storage names may reach file APIs.
* Preserve the existing 127.0.0.1 listener, `parse_head`, `localweb.admit`,
  rejection order, limits and deadline. Refine only admitted Unknown_Api
  POSTs on these exact paths. Use the same once-decoded segments, require
  canonical spelling and no query. Require matching Origin, live CSRF, exact
  served profile and JSON even for clients without browser headers. Preserve
  existing alias and duplicate rules. Neither bearer syntax, bootstrap,
  environment control nor store selection grants writes. Leave authentication,
  bootstrap, reads, editor, workers and all other dispatch unchanged.
* Today `webhost.consume_body` discards bytes. Retain only selected bodies
  through complete fixed or chunked framing, including initial buffered data.
  Check streamed and announced limits before allocation or append. Reject
  incomplete framing, invalid UTF-8, duplicate decoded keys, unknown fields,
  wrong types, trailing data and invalid IDs before owner calls. Release
  connection storage on every exit. Copy retained inputs before scratch dies.
* `odin/webactions` owns exact matching, schema and pure typed transitions.
  No I/O, host, CLI, vendor or provider imports. Keep representations private.
  `webhost` owns transport and passes typed requests to a lifetime-bound
  callback composed in `webcli`. Keep `runhost` and `flowapi` out of webhost.
* No CLI forwarding, subprocess dispatch, simulated completion, automatic
  run, resume or unrelated restart. Keep HTTP responsive during execution.
  Own plan, allocator, cancellation and callback context through join. Drain
  owned work before host teardown and release exactly once.

## Stored binding and live plan

`instances` stores `{workflow, revision, instance}` once, at Create. The two
digests depend on the source bytes, and no operation rebinds them. They are
the row's **birth record**, not the revision of the plan this host runs.
`odin/instances` is unchanged.

* The host holds the **live plan**: owned definition bytes, compiled plan and
  digests. It is volatile. Only reload replaces it. Never compare the stored
  digests with the live plan after admission, and never rewrite them.
* At admission capture the row with locked `instances.project`. Before each
  launch or reload publication, project again and require the same profile,
  scope, identity, row revision and whole stored binding as captured, and a
  stored workflow name equal to the candidate's plan id. A removed or changed
  row is 409. Never retain the borrowed row or reenter the store in the visit.
* Create compiles the definition, then calls `instances.execute` Create
  (display name = identity) and releases the result. A new commit returns 201.
  Its stored digests must equal the candidate's, else the file changed between
  the two reads: return 409 without admission. On `Already_Exists` for a key
  not yet admitted here, project, require the same workflow name, admit the
  current definition stopped and return 200. An already admitted key returns
  its current state and keeps its live plan. A removed identity stays 409.
* Every definition read ends at the end of the file and then checks size,
  identity, mode, owner, links and ACL again on the same descriptor. A file that
  grew, shrank or changed one of these is unavailable and nothing is swapped. An
  edit of the same size is not detected. Interrupted reads are retried at most
  16 times over one definition, the end probe included. The file and its
  directory are each closed once before the bytes are used, and a close that
  reports an error makes the definition unavailable.
* Reload rereads the pinned definition path. An equal source digest is a
  no-op. A different one with the same workflow id swaps the live plan.
* After restart nothing is admitted. An explicit create admits the bytes then
  at the definition path, which may differ from both the birth record and the
  last reload. Reload history is not persisted. Each run records its own plan
  digest durably, so executions stay attributable.

## Execution and durable run root

`webcli` composes only the public APIs below. It does not call `runhost`,
`flowrun.run` or the effect pool and installs no signal handler, so webhost's
SIGINT and SIGTERM handlers stay in place. No process-global launch state.

* `flowplan.compile`, `flowplan.admit` with `{roles = {.Compute}}`,
  `flowplan.summary` and `flowplan/local.open_owner` turn the admitted bytes
  into the `flowrun.Plan`. Refuse agents, durable questions and advisory
  recovery with 422.
* `runstate.prepare` decides each transition. `runstore.acquire`, `create`,
  `append` and `close` persist it. The loop is Reserve, Dispatch, then
  Complete until terminal. A literal or pass node completes `.Success` and a
  fail node `.Failed`, without payload. Nothing else is dispatched and the
  result reader always refuses. The header is unmonitored, with `limit` from
  the plan's `max_issues`, a fixed finite deadline within
  `flowrun.MAX_DEADLINE_MS` and one monotonic clock. Clock loss commits
  `Stop(Clock_Lost)`.
* The session id is a random nonzero u64 run id. `Identity.definition` is the
  live plan's instance digest and `Identity.policy` the SHA-256 of
  `noko-web-compute-1`.
* One joinable thread per active session owns its plan copy, owner, workspaces
  and cancel latch. Start it before publishing the receipt. A start failure is
  503 with no change. It samples the latch into `Sample.cancel` before every
  transition. No other request or signal cancels that session directly.
* Shutdown latches every session, joins every thread and releases ownership
  before `serve` returns.

The run root is the operator-selected `NOKO_WEB_INSTANCE_RUNS`. It must be an
existing canonical absolute directory on a local volume, owned by the serving
user, mode 0700, without extra ACL or symlinked component. It must not equal,
contain or lie inside the `--store` root, and the definition file must lie
outside it. `runstore` allows one owner per root, so each instance gets its own
child `i-<hex>`, where hex is SHA-256 of the length-prefixed scope, profile and
identity. Request mode 0700 from `mkdirat`, open the child without following
links and check the owner, mode and type of what was opened. Launch never changes
the child's permissions: an opened child with unacceptable metadata, such as one
whose mode the umask reduced, is refused. These checks do not prove that it is
the directory `mkdirat` made, so a replacement that satisfies them is accepted.
Pass its descriptor, device and inode to `runstore.acquire`, which rechecks
privacy. Pin the run root's device and inode at startup and recheck before every
child open. That recheck includes the ACL of the pinned root descriptor, through
`runstore.acquire_existing`, so it creates no lock. A refusal is 500 `storage`
before the child is made. Never delete run data. Startup also refuses the run root when releasing its probe of the root owner fails.

The `--store` directory selected at startup is pinned too. A create is refused
with 500 `storage`, before any lock or write, when the directory then under that
path is another one. The later row reads are not yet bound to that identity.

`acquire` runs on the session thread. `Busy` is retried up to a fixed 10 s,
also while cancel is latched, so a cancellation can still be recorded. No retry
starts at or after the limit and an owner that arrives late is released unused.
On expiry the session ends unavailable with no durable run. `Unknown_Commit`
freezes that instance (500) until restart. A nonterminal run left by a crash is
never resumed. A release of the run lock that fails, on time or late, is not
retried and changes no result. After joining the session the serving thread tries
one fixed line on standard error without waiting: a full or interrupted
descriptor loses the line rather than delaying the next join.

Other standard output and error strings are written nonblocking within 5 s each,
counted to the end of the last write, and the descriptor flags are restored. An
interrupted restoration is tried at most four times; a restoration that fails
makes the write fail. An announcement that cannot be written whole
is the usual announce failure.

## Checked invariant

Serialize decisions per host with a bounded registry keyed by pinned store,
scope, profile and identity. At most one starting, running or cancelling
session per key. Reserve before dispatch. Pin the session until settlement.
Cancel racing run either sees no matching generation or latches once on
that session, including during startup. A late completion must match the
reservation and session. Never retarget a signal. Preserve terminal outcomes.

Advance generation on changed admission, plan or execution reservation.
Keep the reservation generation through cancellation and settlement. Compare
the expected generation under serialization. Exact repeats of the latest
accepted request return its receipt without redispatch, older stale requests
conflict. Repeated stop, start, unchanged reload and already latched cancel
have no extra effect. Never recycle versions on eviction. Refuse exhaustion.
After restart reacquire through an explicit create with fresh host authority.
Admission and receipts are volatile. No crash-spanning exactly-once guarantee.

Stage reload separately, then recheck ownership, idle state, stored row and
generation before one non-failing swap. Discard failed candidates. Refusal
preserves the old plan, sessions and durable rows. Admit a create only after a
definite commit or a locked read of the existing row. Preallocate publication
storage. Freeze uncertain commits pending owner reconciliation by reopen.
Record post-launch failure as a real outcome and never retry it implicitly.

In `odin/webactions/proofs/Bound.lean` prove over naturals that for
`0 ≤ g ≤ 2^64−1` and change bit `d ∈ {0,1}`, the production guard
`d ≤ (2^64−1) − g` iff `g + d ≤ 2^64−1`. Accepted changes strictly increase
the version, no-op and refused steps preserve it. Mirror subtraction before
addition in Odin. Check zero, max−1 and max natively. No admits, new axioms
or warnings. This proves arithmetic only.

## Acceptance before independent review

1. In `odin/webactions/model.qnt` independently model two contexts, two
   targets, bounded generations and sessions, authority, staging, launch,
   cancellation, completion and fault inputs. Check isolation, single flight,
   monotonicity, unchanged refusals and atomic publication. Record init and
   each operation with inputs in post-state. Avoid reserved `next` and `item`.
   In `tests/web_actions` replay seeded ITF and directed witnesses through
   the public production transition using only decoded inputs. Compare all
   states, outcomes, receipts and effects at init and every step. Require
   witnesses for all six successes, both race orders, stale completion,
   exhaustion and failed swap. Corrupt expected target, effect count and
   generation separately and require specific mismatches. Retain seed and
   minimize real divergences under tests.
2. Exercise the importing API, forbidden private access and transitive imports.
   Run debug and optimized native tests with allocation tracking, failure
   injection, cancellation and cleanup checks. Include malformed framing,
   split chunks, cap boundaries, duplicate fields, wrong methods, alias
   collisions, missing authority, wrong profile, stale process and unsafe paths.
3. Drive the real throwaway serve process over loopback HTTP with synthetic
   compute plans and its live admission values. Exercise every accepted POST
   and refusal with fixed and chunked coverage. Check actual execution output
   and durable outcomes independently of HTTP responses: `runstore.committed`
   on the instance's run directory, then `runstore.committed_replay` for
   identity, terminal cause and sink bytes. For deterministic active states
   the test itself takes that directory's `runstore` owner lock before POST
   run. While the session is held, check run, stop and reload refusal, both
   cancel forms and a foreign session, then release and require a durable
   cancelled terminal. Separately hold past the limit and require no new run.
   Add no production test hook. Test unknown, unavailable, duplicate, stale,
   application error, invalid reload and real disk failure. Compare pre/post
   owner snapshots, run directories and unrelated sentinels. Change the
   definition and require reload to succeed, the next run to record the new
   digest and the stored row to stay unchanged. Demonstrate the old plan
   still runs after failed reload. Restart, create again and require admission
   of the unchanged row. Send SIGTERM after a run and require clean exit and
   unpublication. Reject unsafe or overlapping run roots. No console read API
   as oracle, user files, accounts or providers.
4. Add only `verify:web-instance-actions` once to `test` in mise.toml.
   Keep all prior gates, pins and source paths. Restrict later edits to the
   four named Odin packages, tests/web_actions, tests/local_web and that task.
   Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME,
   use `mktemp -d "$root/run.XXXXXXXX"` for isolated HOME and TMPDIR/TMP/TEMP,
   clean only that run and keep generated traces and binaries in .raven.
   Fail on missing prerequisites or incomplete evidence. Riela owns foreground
   verification, baseline and diff checks, vetted cmd/webactions/webhost and
   serial feature, bootstrap and environment gates. Record final exit status
   and complete log path per command. Neon independently checks integration,
   correctness, hardcoded behavior and readability. Keep acceptance open
   until evidence and verdict are available.

## Implementation notes and limits

`odin/webactions` decides, `odin/webhost/writes_darwin.odin` transports and
`odin/webcli/{writes,session,paths}_darwin.odin` execute.
`verify:web-instance-actions` runs `tests/web_actions/check.py`. Besides the
acceptance above it proves the four theorems and five decisions on a checked
copy of the proof, refuses replay inputs outside the model, and runs
`tests/web_actions/oracle` with injected read, close, replay and allocation
faults over one finished run of the HTTP journey. The oracle's running form is
forced by a fault, not produced by an unfinished journal, and so is its refused
result read. Failure messages give statuses, byte counts and the private log
paths, never reply or report bytes, and a failed direct oracle stage shows no
tail of its log. Every reply the journey reads, a 404 included, needs a bare
`no-store` directive.

* The live plan is held as owned source bytes and digests. Each session
  compiles its own copy before its thread starts, so no compiled plan is kept
  between runs. An unchanged reload compares the bytes themselves.
* The admitted body limit stays the existing 2 MiB API cap.
* At most 32 instances are admitted per process. There is no eviction.
* Run directories are never deleted. A session whose owner lock stays busy for
  10 s ends without a durable run, and HTTP does not report that outcome.
* A crash leaves a nonterminal journal that is not resumed.
* Uncertain commits, clock loss and thread start failure have no native fault
  injection. Model and replay cover the pure freeze and failed-effect steps.
* The quint model uses 1000 for 2^64-1; replay maps it to the production bound.
