# Public GraphQL session queries and child progress rollup

Design revision against base `87cbcbec` with the pinned Hako SQLite and `odin-graphql` dependencies and legacy Rust baseline `a5e62e1a`. Independent Neon approval is pending before implementation. No build, proof, replay or test result is claimed here.

## Consumer contract

`noko serve --graphql-public` with explicit `--graphql-runs ROOT` must answer all four historical session read operations on POST `/graphql` over one granted private session store. Queries may combine session roots with other granted public domains and use aliases and variables. Each included root field validates its arguments before spending one read slot and reading confirmed durable records.

Legacy Rust anchors at `a5e62e1a` are `crates/services/noko-graphql/src/session_views.rs` (`SessionViewQuery::workflow_sessions`, `workflow_session`, `session_health`, `session_progress`, `SessionListSource`, `SessionViewSource`), `src/composition/graphql_views/sessions.rs` (`Sessions::list`, `Sessions::view`, `ScopedLoader::load_snapshot`, `ScopedLoader::list_child_snapshots`, `noko_observe::summarize_snapshot`, `noko_observe::rollup`), `crates/core/noko-observe/src/digest.rs`, `crates/core/noko-observe/src/rollup.rs` and `crates/core/noko-session/src/model.rs`.

Current Odin anchors are `odin/cmd/noko/web_sessions_darwin.odin` (`web_session_list`, `web_session_snapshot`, `web_session_health`, `web_session_progress`), `odin/cmd/noko/session_directory_server_darwin.odin` (`directory_query_request`, `directory_project`), `odin/cmd/noko/snapshot_server_darwin.odin` (`snapshot_project`), `odin/cmd/noko/views_server_darwin.odin` (`progress_keys`, `progress_project`), `odin/cmd/noko/activity_server_darwin.odin` (`activity_project_health`, `activity_project_progress`), `odin/runhost/session_directory_darwin.odin`, `odin/runhost/session_snapshot_darwin.odin`, `odin/runhost/session_views_darwin.odin` and `odin/runhost/session_activity_darwin.odin`.

| Historical path | GraphQL root | Arguments | Public JSON result |
| --- | --- | --- | --- |
| `GraphQl.session.list` | `workflowSessions` | `workflow` String, `status` String, `limit` Int default 10 | Filtered array of confirmed session summaries |
| `GraphQl.session.status` | `workflowSession` | `sessionId` String! | Full confirmed session snapshot projection |
| `GraphQl.session.health` | `sessionHealth` | `sessionId` String! | `sessionId`, `backendActivity` and 18-field `progress` |
| `GraphQl.session.progress` | `sessionProgress` | `sessionId` String!, `includeChildren` Boolean! default false | 18-field progress projection plus `children` and `truncated` when requested |

### Legacy status filter mapping

`odin/sessiondirectory` keeps its four-value one-shot status grammar (`nonterminal`, `completed`, `cancelled`, `failed`) unchanged for `noko session list` and `--session-directory`. Public GraphQL session reads use a dedicated pure lifecycle classifier and status filter parser in `odin/publicsessions` mapped strictly against confirmed durable `runstate`.

| Durable runstate facts | Projected `status` | Accepted filter spellings |
| --- | --- | --- |
| `cause == .None` and `revision == 1` | `created` | `created`, `nonterminal` |
| `cause == .None`, `revision > 1` and `wait.phase == .Pending` | `paused` | `paused`, `suspended`, `nonterminal` |
| `cause == .None`, `revision > 1` and `wait.phase != .Pending` | `running` | `running`, `nonterminal` |
| `cause == .Succeeded` | `completed` | `completed` |
| `cause == .Cancelled` | `cancelled` | `cancelled` |
| Any other terminal `rs.Cause` | `failed` | `failed` |

Every other `status` string, including empty text, mixed case, whitespace or unknown names, is refused before `webdispatch.enter` runs so zero read slots are spent and zero store IO occurs. `workflow` must pass `sessiondirectory.workflow_ok`. `limit` must stay within `0..=sessiondirectory.MAX_PAGE` (64) with default 10. Ordering remains deterministic by boot bytes ascending, `start_ms` descending within one boot and `run_id` ascending.

### Full session snapshot projection

`workflowSession(sessionId)` returns a confirmed safe snapshot object rather than the four-key one-shot stub. The keys begin with `parentSessionId`, `rootSessionId` and `sessionId` in that order so existing prefix expectations remain intact, followed by `workflowId`, `status`, `failureKind`, `currentStepId`, `revision`, `executions` and `metadata`.

* `parentSessionId` is the canonical decimal parent run ID from a verified `NOKODRV1` lineage manifest, or `null` for a root run.
* `rootSessionId` is resolved by following confirmed `NOKODRV1` parent links inside the same pinned store root with cycle detection and a hard depth cap of 64. A self-parent, cycle, missing ancestor or depth overflow fails closed.
* `workflowId` comes from the verified frozen `source` admitted through the existing `runhost` workflow loader.
* `status` uses the pure lifecycle mapping above. `failureKind` maps terminal failure causes deterministically (`maxStepsExceeded`, `nodeTimeout`, `stalled`, `cancelled`, `adapterFailure`) and is `null` for nonterminal and succeeded runs.
* `currentStepId` names the active open step from the confirmed replayed `runstate` head and admitted plan, or `null` when none is open.
* `executions` lists confirmed dispatched attempts in first-dispatch order with `executionId`, `stepId`, `attempt` and `status` (`running`, `completed`, `failed`, `cancelled`).
* `metadata` carries safe durable scalars only (`revision`, `effectiveStepBudget`, `startMs`, `deadlineMs`, `monitored`, and `lineageRevision` when derived). Raw prompts, secrets, file paths, environment maps and raw journals are never serialized.

### Eighteen-field progress and health projection

`sessionProgress` and `sessionHealth.progress` always emit the exact 18 compatibility keys defined in `views_server_darwin.odin` in canonical order. `sessionProgress` reads both confirmed `NOKOHST4` monitored runs and confirmed non-monitored ordinary or `NOKODRV1` derived runs, setting `engine` and `latestBackendEventAgeMs` to `null` when unmonitored and populating them when monitored. `sessionHealth` reads confirmed `NOKOHST4` monitored runs and returns `sessionId`, `backendActivity` classified through `sessionview.activity_of` (`active` up to 30000 ms, `quiet` up to 180000 ms, `stalled-suspect` above 180000 ms, `unknown` when absent) and the 18-field `progress`.

For non-monitored runs, `sessionHealth` keeps the base `session_activity_read` refusal and returns no data. Historical Rust `a5e62e1a:src/composition/graphql_views/sessions.rs` (`Sessions::view` for `SessionViewAction::SessionHealth`), `a5e62e1a:src/commands/services/graphql/session.rs` (`LocalViews::view`) and `a5e62e1a:src/composition/graphql_views/tests.rs` (`session_providers_project_and_filter_persisted_snapshots`) returned `backendActivity` set to `unknown` for unmonitored snapshots. In this checkout, the retained acceptance suite `tests/graphql_dispatch/cli.py` creates unmonitored `literal_run` 7 and asserts no data for `sessionHealth(sessionId: "7")`, and that file lies outside the allowed implementation scope. Keeping the refusal on unmonitored `sessionHealth` preserves `verify:graphql-public-dispatch` without altering any retained test expectation while `sessionProgress` reads unmonitored runs in full.

| Key | Public durable source |
| --- | --- |
| `sessionId` | Canonical decimal run ID |
| `revision` | Canonical decimal confirmed head revision |
| `terminal` | Static terminal cause name or `null` |
| `status` | Lifecycle status from `publicsessions.lifecycle_status` |
| `engine` | Five-field `SessionProgressEngine` object for monitored runs or `null` |
| `latestBackendEventAgeMs` | Confirmed UTC age in milliseconds up to `TIME_MS_MAX` or `null` |
| `parentSessionId` | Canonical decimal parent ID from verified lineage manifest or `null` |
| `workflowId` | Verified workflow ID from confirmed `source` |
| `previousStatus` | `null` (not persisted separately in `runstore`) |
| `failureKind` | Mapped terminal failure kind or `null` |
| `currentStep` | Active open step ID from confirmed replayed head or `null` |
| `currentStage` | `null` (not persisted in `runstore`) |
| `newExecutionCount` | Integer count of confirmed dispatched executions |
| `effectiveStepBudget` | Confirmed positive step limit from binding header or `null` |
| `gateVisitCounts` | Confirmed gate visit object (`{}` when no gate counts are persisted) |
| `activeBackend` | `null` (not persisted per attempt in `runhost`) |
| `createdAt` | `null` (`start_ms` is boot-relative monotonic time, never fabricated as UTC) |
| `updatedAt` | `null` (no durable UTC session update timestamp is persisted) |

### Bounded child progress rollup

When `includeChildren` is `false`, `sessionProgress` returns the 18-field progress object alone. When `includeChildren` is `true`, `sessionProgress` checks the confirmed family view and refuses inline `run-child` family journals that hold an embedded child without a child session ID, preserving the existing refusal contract. For non-family runs, the public reader discovers confirmed `NOKODRV1` derived children inside the same pinned `--graphql-runs` root whose verified lineage manifest names the current session as `parent`.

Pure rollup traversal in `odin/publicsessions` follows legacy `noko_observe::rollup` semantics with explicit bounds.

* `ROLLUP_DEFAULT_LIMIT` is 1000 visited nodes and `ROLLUP_MAX_DEPTH` is 64 levels. A limit of 0 is rejected as invalid before traversal.
* A global visited set starts with the root session ID. Any child already in the visited set is skipped so cycles and repeated references terminate cleanly without duplicating nodes.
* Direct children of each node are sorted deterministically by boot bytes ascending, `start_ms` ascending and `run_id` ascending before traversal.
* When an unvisited child cannot be entered because the visited set reached the node limit or the child would exceed the depth cap, the current node sets `truncatedChildren` to `true`, the rollup sets `truncated` to `true` and traversal does not descend into that child.
* Each entry of `children` is an object with `digest` (the 18-field progress object), `children` (recursively rolled-up array) and `truncatedChildren` (boolean). The root progress object gains `children` and `truncated`.
* Any unreadable, corrupt, stale, symlinked or cross-root child inside the granted store fails the request closed rather than returning a partial tree.

## Package boundary and lifetime

Add one pure package `odin/publicsessions` containing lifecycle status classification, legacy status filter parsing, failure-kind mapping, snapshot and progress projection rules and bounded cycle-safe child rollup.

* `odin/publicsessions` imports no Darwin syscalls, no `odin/runstore`, no `odin/runhost`, no `vendor/odin-graphql` and no Hako SQLite bindings. This split removes all platform, storage and GraphQL dependencies so Lean proofs and headless Quint replay run directly against production transitions.
* `odin/runhost` keeps existing one-shot readers (`session_directory`, `session_snapshot_read`, `session_view_read`, `session_activity_read`) and their existing return contracts intact. Additive confirmed public readers live in `session_directory_darwin.odin`, `session_snapshot_darwin.odin`, `session_views_darwin.odin` and `session_activity_darwin.odin`, sharing the same `walk_root`, `NOFOLLOW` descriptor checks, `session_pair_verified`, `derived_manifest_open` and before/after confirmation rechecks. No Turso, no subprocesses and no direct agent bypass outside Miko.
* One-shot servers (`session_directory_server_darwin.odin`, `snapshot_server_darwin.odin`, `views_server_darwin.odin`, `activity_server_darwin.odin`) keep their existing schemas, projections and CLI contracts intact. Shared helpers such as `progress_keys` stay reusable without altering one-shot output.
* `odin/cmd/noko/web_sessions_darwin.odin` remains the single named public session domain adapter (`web_sessions_init`, `web_sessions_domain`). `Web_Session_Reads` keeps its four existing callback fields (`directory`, `snapshot`, `activity`, `family`) and adds optional public reader callbacks populated by `web_session_reads_native`. When optional callbacks are `nil`, resolvers fall back to the four base callbacks so untouched callers such as `web_dispatch_darwin_test.odin` keep identical behavior and call counts.
* All temporary buffers, workflow source buffers, execution slices and child lists allocated during a confirmed `runhost` read are explicitly wiped with `mem.zero_explicit` and released before return or via one explicit release procedure owned by the caller. Public JSON values are copied into the GraphQL request arena before releasing `runhost` results, and any allocation failure aborts projection with no partial data.

## Admission, authority and store confirmation

* Preserve `--graphql-public` opt-in, `--graphql-runs ROOT` explicit store grant, profile binding, Host/origin/loopback checks, bearer authentication and live publication verification without modifying `web_dispatch_darwin.odin` or `webhost`.
* Argument validation (canonical nonzero `sessionId`, `workflow` grammar, legacy `status` filter, `limit` range, non-null boolean `includeChildren`) runs before `webdispatch.enter(principal)`. Every rejected argument spends zero read slots and enters no store.
* Each admitted GraphQL root field spends exactly one read slot on `Graphql_Attempt` via `webdispatch.enter(principal)`. Child rollup inside one admitted `sessionProgress` call stays bounded by `ROLLUP_DEFAULT_LIMIT` and `ROLLUP_MAX_DEPTH` within that single field entry and never consumes extra top-level slots or escapes the pinned `--graphql-runs` root.
* Confirmed absence of a requested run in a valid store returns the fixed `SESSION_NOT_FOUND` payload (`ACTIVITY_NOT_FOUND`) on `workflowSession`, `sessionHealth` and `sessionProgress`. Corrupt bindings, tampered lineage manifests, stale revisions, symlinked roots and allocation failures return a plain resolver error with `data` null.

## Speed-mode comparator fix in `odin/workview`

Earlier verification passed Lean, Quint and replay mutants and stalled at `test-main-speed` because `odin/workview/public.odin` line 70 passed the ternary expression `whole ? by_public : by_placement` to `slice.sort_by`. Under `-o:speed`, that ternary comparator expression triggers a comparator type mismatch.

Replace that line with explicit branches calling `slice.sort_by(items[:], by_public)` when `whole` is true and `slice.sort_by(items[:], by_placement)` otherwise so each comparator has an unambiguous concrete type. Both ordering contracts and live outcomes remain intact. Keep the two existing tests in `odin/workview/public_test.odin` (`public_children_break_ties_by_update_then_public_identifier` and `public_time_is_rfc3339_utc`) unchanged without altering any expectation, and add coverage for the `whole` (`by_public`) ordering branch so both branches are verified in `-o:none` and `-o:speed` modes with bad memory fatal.

## Acceptance gates

* Add Lean proofs in `odin/publicsessions/proofs/` with compiled negative controls that fail when a required premise is removed. Prove by case analysis and induction that (1) every accepted status filter maps strictly to its durable `runstate` predicate and every unknown string is refused, and (2) bounded rollup terminates, never visits any session ID twice, keeps visited count within the positive limit and sets `truncated` true if and only if an unvisited child is skipped by the node or depth cap.
* Add a deterministic Quint model in `odin/publicsessions/` with production Odin replay from a separate replay package under `odin/publicsessions/replay/`. Replay initial state, transitions and inputs through production `odin/publicsessions` procedures and assert full state equality after every step across status filter cases, multi-level parent/child trees, cycles, truncation at cap and invalid-limit refusal. Include seeded filter and truncation mutants that must diverge on the expected step. Keep generated traces and artifacts under `.raven`.
* Run `deps.py` boundary checks verifying `odin/publicsessions` has no forbidden platform, store, SQLite or GraphQL imports and that `odin/cmd/noko` requires `odin/publicsessions`.
* Verify `odin/workview` in both `-o:none` and `-o:speed` modes with bad memory fatal, preserving both existing test cases and covering both explicit `by_public` and `by_placement` sort branches.
* Add counted native Odin tests in debug (checked) and speed (optimized) builds with bad memory fatal across `odin/publicsessions`, `odin/runhost` (`session_*_darwin_test.odin`) and `odin/cmd/noko` (`web_sessions_darwin_test.odin` and existing server tests), preserving every existing test name and count expectation. Cover active (`running`) and `created` status filtering, unmonitored `sessionHealth` refusal alongside unmonitored `sessionProgress` projection, list limit boundaries (`0`, page cap `64`, out-of-range refusal), lineage cycle refusal and bounded rollup cycle/truncation behavior through the real public readers and public GraphQL dispatch path.
* Add a foreground loopback HTTP acceptance suite under `tests/graphql_public_sessions/` using isolated build-root `HOME` and temp directories from `scripts/odin_paths.py` and synthetic multi-session stores containing real confirmed runs (created, running, paused, completed, failed, cancelled, monitored and multi-level `NOKODRV1` parent/child trees, plus corrupt, cycle and missing-run failure/recovery fixtures). Verify user-visible actions across `workflowSessions` filters (including non-empty `created`, `running`, `paused`, `suspended`, `nonterminal`, `completed`, `failed` and `cancelled` matches plus limit bounds `0`, `2`, `64` and `65` refusal) and ordering, `workflowSession` full snapshot fields and lineage (including cycle refusal), `sessionHealth` monitored activity thresholds and unmonitored refusal, `sessionProgress` 18-field projection and `includeChildren` rollup with bounded cycle and limit/depth behavior, alias queries, unknown-status zero-read refusal and origin/bearer/grant refusals against debug and speed binaries.
* Register `verify:graphql-public-sessions` in `mise.toml` and include it in the standard `test` aggregate `depends` list without changing unrelated task definitions. Full integration also runs `verify:graphql-public-dispatch`, `verify:graphql-web-host`, `verify:session-directory`, `verify:graphql-session-snapshot`, `verify:graphql-session-views`, `verify:session-activity` and `verify:packages`.

## Remaining gaps

* `sessionHealth` refuses non-monitored runs to preserve the retained `tests/graphql_dispatch/cli.py` acceptance check (`sessionHealth(sessionId: "7")` on unmonitored `literal_run` 7) outside this change. Historical Rust `a5e62e1a:src/composition/graphql_views/sessions.rs`, `a5e62e1a:src/commands/services/graphql/session.rs` and `a5e62e1a:src/composition/graphql_views/tests.rs` (`session_providers_project_and_filter_persisted_snapshots`) instead returned `backendActivity` set to `unknown` for unmonitored snapshots. `sessionProgress` reads unmonitored runs as designed.
* An inline `run-child` family keeps the four-key snapshot and the base progress and health reads. A family anywhere in the store fails the public list and child rollup closed, as the one-shot directory does.
* Arbitrary non-decimal Rust string session IDs remain outside the local `u64` canonical run ID contract.
* Multi-tenant remote owner ACLs (`ViewScope.owner` and `allow_all_owners`) remain outside the single-local-operator store contract.
* `previousStatus`, `currentStage`, `activeBackend`, `createdAt` and `updatedAt` have no durable backing fields in `runstore` and stay `null` rather than being fabricated.
* Inline `run-child` family journals embed no child session ID and remain refused for `includeChildren` rollup.
* Session mutations and subscriptions remain outside this read-only design.

## Allowed implementation scope

Changes are restricted to `docs/migration/noko-legacy-graphql-public-sessions.md`, `odin/publicsessions/`, `odin/runhost/session_directory_darwin.odin`, `odin/runhost/session_directory_darwin_test.odin`, `odin/runhost/session_snapshot_darwin.odin`, `odin/runhost/session_snapshot_darwin_test.odin`, `odin/runhost/session_views_darwin.odin`, `odin/runhost/session_views_darwin_test.odin`, `odin/runhost/session_activity_darwin.odin`, `odin/runhost/session_activity_darwin_test.odin`, `odin/cmd/noko/web_sessions_darwin.odin`, `odin/cmd/noko/web_sessions_darwin_test.odin`, `odin/cmd/noko/session_directory_server_darwin.odin`, `odin/cmd/noko/session_directory_server_darwin_test.odin`, `odin/cmd/noko/snapshot_server_darwin.odin`, `odin/cmd/noko/snapshot_server_darwin_test.odin`, `odin/cmd/noko/views_server_darwin.odin`, `odin/cmd/noko/views_server_darwin_test.odin`, `odin/cmd/noko/activity_server_darwin.odin`, `odin/cmd/noko/activity_server_darwin_test.odin`, `odin/workview/public.odin`, `odin/workview/public_test.odin`, `tests/graphql_public_sessions/` and the corresponding tasks in `mise.toml`.
