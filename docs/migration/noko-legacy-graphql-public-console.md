# Public local GraphQL console queries

Design revision against `87cbcbec` with the real Hako SQLite and `odin-graphql` pins. Noko uses SQLite and never Turso. Independent Neon review is required before implementation. No build, proof, replay or test result is claimed here.

## Consumer contract

One authenticated loopback `noko serve` process must serve the three historical read-only console GraphQL roots on `POST /graphql` when explicitly granted, backed by durable Hako SQLite instance stores, validated local workflow sources and optional confirmed run stores.

At `a5e62e1a`, see `crates/services/noko-graphql/src/console.rs` and `crates/services/noko-server/src/console.rs`. The historical contract defines `ConsoleQuery`, `ConsoleProvider`, `ConsoleEnvironmentVariable`, `ConsoleRequiredEnvironment`, `ConsoleInstance`, `ConsoleInstances` (`ConsoleInstanceListPayload`), `ConsoleInstanceResult` (`ConsoleInstancePayload`), `OpsOverviewTransition`, `OpsOverviewStep`, `OpsOverviewNode`, `OpsOverviewWorkflow`, `OpsOverviewRun` and `OpsOverview` (`OpsOverviewPayload`). Unauthenticated requests fail with extension code `UNAUTHENTICATED` and message `authentication required`. Backend or store unavailability fails with extension code `CONSOLE_UNAVAILABLE` and message `console unavailable`.

| Legacy operation | GraphQL root | Arguments | Result type |
| --- | --- | --- | --- |
| `GraphQl.console.instances` | `consoleInstances` | none | `ConsoleInstanceListPayload!` |
| `GraphQl.console.instance` | `consoleInstance` | `identity` (`String!`) | `ConsoleInstancePayload!` |
| `GraphQl.console.ops-overview` | `opsOverview` | none | `OpsOverviewPayload!` |

In the current checkout, `odin/cmd/noko/console_server_darwin.odin` (`console_resolve`, `console_execute`, `console_read_view`) only serves `noko workflow serve --generation --console` through a parent launch frame and fd3 pipe, enforces the 32-item cap in `odin/consoleview/inventory.odin` (`MAX_KEYS = 32`) and returns generic `RESOLVER` errors. `odin/consolegraphql/consolegraphql.odin` already defines the 11-type schema and 3 query descriptors (`Version.V1` matching the 16 `ConsoleInstance` fields and 3 `ConsoleInstanceListPayload` fields of `a5e62e1a`, plus `Version.V2` for generation inventory), while `odin/cmd/noko/web_dispatch_darwin.odin` does not mount it.

This design mounts the `Version.V1` console schema into `Web_Public` through `webdispatch` while keeping `noko workflow serve --generation --console`, `odin/consolegraphql` `V1` and `V2` generation callers, `odin/webreads` REST console routes and all existing `--graphql-public` domains completely intact.

## Explicit launch grants in webcli and webhost

The `--graphql-public` switch grants nothing by itself. Adding public console GraphQL queries requires an explicit read-only launch opt-in in `odin/webcli/webcli_darwin.odin` and `odin/webhost/graphql_darwin.odin`.

* Add `--graphql-console` as a boolean flag in `webcli.parse`. Reject duplicate `--graphql-console`, reject attached values such as `--graphql-console=yes` and reject it on probe subcommands.
* Require `--graphql-public` and the paired `--store ROOT --scope user|project` instance store whenever `--graphql-console` is present. Without `--graphql-console`, `Web_Public` does not register console roots and earlier `--graphql-public` behavior stays unchanged.
* Reuse the explicit `--console-source FILE` grants (up to 16 validated private regular workflow files) for `opsOverview` workflows and the optional paired `--console-runs ROOT` and `--console-run N ID` grants (up to 16 confirmed run assignments) for `opsOverview` runs. Never require parent generation frames or fd3 pipes.
* Extend `webcli` path checks so that when `--graphql-console` is set, `--console-runs` (when present) and every `--console-source` parent directory are private, symlink-free and disjoint from `--store`, `--graphql-runs`, `--graphql-catalog`, `--graphql-catalog-config`, `--profile-dir`, `--editor-root` and writer roots.
* Add `console` (`bool`, default false) to `webhost.Graphql_Grants` and carry the borrowed read-only `console` (`Console_Config`) in `webhost.Graphql_Config` and `webhost.Graphql_Request`. `web_public_answer` must verify that the request `console` grant matches the mounted `Web_Public` context before dispatch. `webhost` imports no SQLite, `runstore` or GraphQL execution package.

## Package boundaries and composition

Follow `odin-package-design`. Separate pure decisions from IO, SQLite and HTTP transport.

* Create disjoint package `odin/publicconsole/` for pure public console decisions and data checks. It owns typed launch-grant state (`Grant_State`), query admission decisions, error classification (`Ok`, `Unauthenticated`, `Console_Unavailable`), snapshot revision calculation, unbounded instance slice rules and confirmed run-pin matching and ordering. It imports no `webhost`, `webcli`, `instances`, `runhost`, `runstore`, `flowplan`, `vendor/hako` or `vendor/odin-graphql` packages.
* Keep `odin/consolegraphql/consolegraphql.odin` as the single owner of the 11 GraphQL type definitions, query descriptors, `decode` and `project`. Only minimal additive helpers may be added there if needed by the public adapter, preserving all existing `V1` and `V2` behavior and tests.
* Add one named adapter `odin/cmd/noko/web_console_darwin.odin` with explicit entry points `web_console_register` and `web_console_close`, following the `web_history_register` pattern in `odin/cmd/noko/web_history_darwin.odin`.
* Mount `Web_Console` inside `Web_Public` in `odin/cmd/noko/web_dispatch_darwin.odin` when `config.grants.console` is true. Keep `Web_Console` at a stable address inside `Web_Public` from registration until `web_public_close`. Release all owned resources and descriptors on early open failure and exactly once on close, with no global mutable state.
* Register the three `cgql.Schema` queries into `webdispatch.Dispatcher` as domain key `publicConsole`, each with `scope = .Read` and `granted = web_console_granted`. Budget `web_console_limits()` for responses above 32 instances while staying within the outer `webhost` HTTP response cap.

## Durable Hako SQLite reads and overview projection

Every query runs inside a live authenticated request and calls `webdispatch.enter(principal)` after argument decoding and immediately before any store read. No denied, skipped, unselected or malformed field may enter a store or consume a `localweb` read slot.

* **Instance reads without the 32-item cap** Query the durable Hako SQLite store through the existing `ins.execute` service (`Web_Public_Reads.instance` so tests can inject doubles and faults while production uses `instance_execute_native`). Execute `{verb = .List, all = true}` on the launch `ins.Target` (or cursor-paged accumulation when bounded) in deterministic bytewise `(profile, scope, identity)` order, lifting the 32-item `cv.MAX_KEYS` launch-inventory cap. Immediately wipe every `ins.Instance` buffer with `mem.zero_explicit` before `ins.result_release` so secret environment values never linger.
* **Instance projection** Map each stored row to `cgql.Instance_View`. Set `id`, `workflowId`, optional `name` and sorted configured `environmentVariables` names with `isSet = true` and `masked = "********"`. Set `sourceId` when a granted local source matches the row workflow, `sourceKind = "directory"`, `isDefault = false` and `enabledAtLaunch = true`. Because standalone `noko serve` has no parent generation controller, report `status = "stopped"`, `statusDetail = "no active generation"`, `active = false`, `generation = null`, `admissionOpen = null`, `running = 0`, `queued = 0` and empty `requiredEnvironment`. Never fabricate active generations or running counts.
* **Snapshot revision and detail lookup** Compute snapshot `revision` deterministically as the maximum `row.revision` across the read partition rows, or `0` when the partition is empty. If any row revision exceeds `cv.MAX_REVISION` (`2147483647`), fail closed with `CONSOLE_UNAVAILABLE`. For `consoleInstance(identity)`, read the partition consistently so `profile` and `revision` match `consoleInstances`, returning `item` on exact identity match and `item = null` when absent.
* **Workflows in opsOverview** Require at least one validated `--console-source` grant for `opsOverview`. If zero sources were granted, `opsOverview` must fail with `CONSOLE_UNAVAILABLE` and never synthesize an empty workflow list. At launch, validate each source file with private, symlink-free, single-link, unchanged-read checks, compile with `flowplan.compile` and `flowplan.admit` (`roles = {.Compute}`), project `summary`, `node`, `step` and `edge` into `cv.Workflow`, validate with `cv.workflow_valid` and sort deterministically by `cv.workflow_key`. Refuse duplicate or invalid sources before publication.
* **Confirmed runs in opsOverview** When no `--console-runs` grant is present, return `runs = []` and `runsTruncated = false`. When `--console-runs` and `--console-run` are granted, pin the private symlink-free run root at launch and validate every assignment against the instance store and compiled sources. On each `opsOverview` request, re-read the confirmed receipts through the validated receipt reader, verify each assignment still matches the live instance row binding and revision, order deterministically by decreasing session ID and project `OpsOverviewRun`. If the run root is unreadable, a receipt fails confirmation or an instance row drifted, fail the entire `opsOverview` request with `CONSOLE_UNAVAILABLE`.

## Error mapping and authority preservation

* Preserve `webhost` and `localweb.graphql_admit` HTTP admission (loopback peer, `Host`, JSON media type, profile header and constant-time bearer check) and `webdispatch` `Read` scope and composite read-slot accounting (`GRAPHQL_READ_SLOTS = 16`). Unauthenticated or ungranted requests fail before store entry and never spend a read slot or return `CONSOLE_UNAVAILABLE`.
* Map every backend or store failure after `webdispatch.enter` (Hako SQLite error, corrupt or unsafe store, missing overview sources grant, run-store read error, receipt drift, revision overflow or projection failure) through `webdispatch.fail(principal, ...)` to a GraphQL error payload with `data: null`, `message: "console unavailable"` and `extensions.code: "CONSOLE_UNAVAILABLE"`. Never leak filesystem paths, SQLite messages or secret values, and never fall back to generic `RESOLVER` or fake empty data.

## Verification plan and mise integration

Add `verify:graphql-public-console` to `mise.toml` and include it in `tasks.test.depends` without altering unrelated tasks.

* **Package dependency guard** Run `.agents/skills/odin-package-design/scripts/deps.py` on `odin/publicconsole` forbidding `odin/webhost`, `odin/webcli`, `odin/instances`, `odin/runhost`, `odin/runstore`, `vendor/hako` and `vendor/odin-graphql`.
* **Lean proof** Add `odin/publicconsole/proofs/PublicConsole.lean` proving that every accepted query requires authenticated `Read` scope, live publication and a valid grant, that unauthenticated calls always return `Unauthenticated` without store entry, that backend, source, run-drift or revision-overflow failures always return `Console_Unavailable` rather than `Ok` or generic `Resolver` and that snapshot revision stays bounded and unbounded reads never truncate at 32 items. Include a compiled negative-control check that fails when a guard is removed.
* **Quint replay and negative-control mutants** Add `odin/publicconsole/publicconsole.qnt` avoiding built-in names such as `head` or `next`, parenthesizing disjunctive updates and covering all state effects. Replay deterministic witnesses from a separate package `odin/publicconsole/replay/` through the production `odin/publicconsole` decisions. Include real negative-control mutants (such as capping at 32 items, mapping store failure to empty `Ok` or generic `RESOLVER` or allowing `opsOverview` without sources) and assert each mutant diverges on the expected step. Keep generated material under `.raven`.
* **Native checked and optimized tests** Run debug and `-o:speed` tests with bad memory fatal across `odin/publicconsole`, `odin/consolegraphql`, `odin/webcli`, `odin/webhost` and `odin/cmd/noko` (`web_console_darwin_test.odin`, `web_dispatch_darwin_test.odin`), preserving all existing test names and assertions.
* **End-to-end debug and speed loopback harness** Add `tests/graphql_public_console/` using isolated private build-root `HOME` and temp directories via `scripts/odin_paths.py`, synthetic local fixtures and loopback HTTP only. Create 40 durable instances in a real Hako SQLite store, seed private workflow sources and confirmed run journals and verify `consoleInstances` (all 40 items, masked env vars, no 32-item cap), `consoleInstance` (present and `null`), `opsOverview` (40 instances, compiled workflows, confirmed runs), combined aliased queries with sibling `webProbe` and `workflowInstances`, `CONSOLE_UNAVAILABLE` on store failure, missing sources and drifted runs, `UNAUTHENTICATED` on bad credentials and preservation of `workflow serve --generation --console` and `/api/v1/workflows/sources`.

## Remaining gaps

* Live generation controller telemetry (`active = true`, live `generation`, `admissionOpen`, `running` and `queued`) is not owned by standalone `noko serve` and stays stopped until a live controller bridge is designed.
* Wall-clock `updatedAt` timestamps on `OpsOverviewRun` when `runstore` carries no wall-clock field use a deterministic RFC 3339 placeholder (`1970-01-01T00:00:00Z`) rather than fabricating host clock time.
* Host process `requiredEnvironment` resolution remains outside the read-only durable store contract.
* A missing or wrong bearer is refused by the HTTP admission with status 401 and `invalid_bearer`. The historical GraphQL code `UNAUTHENTICATED` is not reproduced on this listener.
* The sibling `workflowInstances` root keeps its page bound, so it cannot be combined with the console roots over more than 32 instances.
* A console reply over 4 MiB fails with the engine limit error and not with `CONSOLE_UNAVAILABLE`.
* A granted console raises the composite request budgets for every root of that listener, because the engine holds one set of limits.
