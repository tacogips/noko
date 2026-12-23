# Public GraphQL workflow catalog

Design revision on `87cbcbec` with the pinned Hako SQLite and `odin-graphql` dependencies. Independent Neon review is required before implementation. No source edits or verification runs occur in this step. Noko uses Hako SQLite and never Turso.

## Historical baseline and current gaps

Inspect the historical Rust contract at `a5e62e1a` in `testdata/contracts/graphql-full-serve-machine.sdl`, `crates/services/noko-graphql/src/registry/mod.rs`, `crates/services/noko-graphql/src/registry/input.rs`, `crates/services/noko-graphql/src/registry/output.rs`, `crates/services/noko-graphql/src/registry/provider.rs` and `crates/core/noko-registry/src/gqlprovider/provider.rs`.

All eight historical public workflow registry paths keep their exact names and semantics.

| Historical path | GraphQL root | Kind |
| --- | --- | --- |
| `GraphQl.workflow.list` | `workflows(filter: WorkflowFilter): WorkflowListPayload!` | Query |
| `GraphQl.workflow.inspect` | `workflow(target: WorkflowTargetInput!): WorkflowQueryPayload!` | Query |
| `GraphQl.workflow.register` | `registerMutableWorkflow(input: RegisterMutableWorkflowInput!): WorkflowMutationPayload!` | Mutation |
| `GraphQl.workflow.update` | `updateMutableWorkflow(input: UpdateMutableWorkflowInput!): WorkflowMutationPayload!` | Mutation |
| `GraphQl.workflow.delete` | `deleteMutableWorkflow(input: DeleteMutableWorkflowInput!): WorkflowMutationPayload!` | Mutation |
| `GraphQl.workflow.activate` | `activateWorkflow(input: SetWorkflowActivationInput!): WorkflowMutationPayload!` | Mutation |
| `GraphQl.workflow.deactivate` | `deactivateWorkflow(input: SetWorkflowActivationInput!): WorkflowMutationPayload!` | Mutation |
| `GraphQl.workflow.consolidate` | `consolidateWorkflows(input: ConsolidateWorkflowsInput!): WorkflowMutationPayload!` | Mutation |

Current code in `odin/cataloggraphql/`, `odin/cmd/noko/catalog_mutations_darwin.odin`, `odin/cmd/noko/catalog_server_activation_darwin.odin`, `odin/cmd/noko/consolidate_serve_darwin.odin` and `odin/cmd/noko/web_dispatch_darwin.odin` leaves these concrete gaps.

* The eight operations are split across standalone `--catalog`, `--activate`, `--deactivate` and `--consolidate` listeners and are not mounted on `noko serve --graphql-public`.
* Activation and consolidation listeners return 4-field entries instead of the full 15-field `WorkflowRegistryEntry` with `description`, `diagnostics`, `definitionRevision`, `packageName` and `packageVersion`.
* Current decoders force explicit `USER` scope and required `originId` and `expectedDefinitionRevision`. They reject `AUTO` and `PROJECT` resolution, `PACKAGE`, `IMMUTABLE` and `description` filters, `overwrite: true`, `LOCAL_PATH` and `MANAGED_REFERENCE` bundle inputs, agent node definitions, retained handles and `retireMode: DELETE`.
* Consolidation source limits are fixed at 2 to 7 without launch configuration.

## Unified GraphQL wire contract

Declare all eight roots and shared registry types once in `odin/cataloggraphql` while keeping `workflowExecution` available on the standalone `--catalog` host.

```graphql
type Query {
  workflows(filter: WorkflowFilter): WorkflowListPayload!
  workflow(target: WorkflowTargetInput!): WorkflowQueryPayload!
}

type Mutation {
  registerMutableWorkflow(input: RegisterMutableWorkflowInput!): WorkflowMutationPayload!
  updateMutableWorkflow(input: UpdateMutableWorkflowInput!): WorkflowMutationPayload!
  deleteMutableWorkflow(input: DeleteMutableWorkflowInput!): WorkflowMutationPayload!
  activateWorkflow(input: SetWorkflowActivationInput!): WorkflowMutationPayload!
  deactivateWorkflow(input: SetWorkflowActivationInput!): WorkflowMutationPayload!
  consolidateWorkflows(input: ConsolidateWorkflowsInput!): WorkflowMutationPayload!
}

input WorkflowFilter {
  query: String
  description: String
  scope: WorkflowRegistryScope
  sourceKind: WorkflowSourceKind
  provenance: WorkflowProvenance
  mutable: Boolean
  activationState: WorkflowActivationState
}

input WorkflowTargetInput {
  workflowId: String!
  scope: WorkflowRegistryScope = AUTO
  originId: String
}

input WorkflowBundleReferenceInput {
  kind: WorkflowBundleReferenceKind!
  value: String!
}

input RegisterMutableWorkflowInput {
  bundle: WorkflowBundleReferenceInput
  definition: JSONObject
  overwrite: Boolean = false
  activationState: WorkflowActivationState
}

input UpdateMutableWorkflowInput {
  target: WorkflowTargetInput!
  bundle: WorkflowBundleReferenceInput
  definition: JSONObject
  expectedDefinitionRevision: String
}

input DeleteMutableWorkflowInput {
  target: WorkflowTargetInput!
  expectedDefinitionRevision: String
}

input SetWorkflowActivationInput {
  target: WorkflowTargetInput!
  expectedDefinitionRevision: String
  expectedActivationState: WorkflowActivationState
}

input ConsolidateWorkflowsInput {
  sources: [WorkflowTargetInput!]!
  replacement: WorkflowBundleReferenceInput!
  retireMode: WorkflowRetireMode!
  activateReplacement: Boolean = true
}

enum WorkflowRegistryScope { AUTO PROJECT USER }
enum WorkflowSourceKind { WORKFLOW PACKAGE }
enum WorkflowProvenance { MUTABLE IMMUTABLE }
enum WorkflowActivationState { ACTIVE DEACTIVATED }
enum WorkflowRetireMode { DEACTIVATE DELETE }
enum WorkflowBundleReferenceKind { LOCAL_PATH MANAGED_REFERENCE }

type WorkflowRegistryDiagnostic {
  severity: String!
  path: String
  message: String!
}

type WorkflowRegistryEntry {
  originId: String!
  workflowId: String!
  name: String!
  description: String
  scope: WorkflowRegistryScope!
  sourceKind: WorkflowSourceKind!
  provenance: WorkflowProvenance!
  mutable: Boolean!
  activationState: WorkflowActivationState!
  valid: Boolean!
  packageName: String
  packageVersion: String
  definition: JSONObject
  definitionRevision: String
  diagnostics: [WorkflowRegistryDiagnostic!]!
}

type WorkflowRegistryError {
  code: WorkflowRegistryErrorCode!
  message: String!
  workflowId: String
  originId: String
}

enum WorkflowRegistryErrorCode {
  WORKFLOW_NOT_FOUND
  WORKFLOW_DEACTIVATED
  IMMUTABLE_WORKFLOW
  DUPLICATE_WORKFLOW
  INVALID_WORKFLOW
  INVALID_ORIGIN
  INVALID_FILTER
  INVALID_RETIRE_MODE
  UNSUPPORTED_BUNDLE_REFERENCE
  WORKFLOW_REGISTRY_UNAVAILABLE
  UNAUTHENTICATED
  FORBIDDEN
  REGISTRY_CONFLICT
  REGISTRY_IO_FAILURE
}

type WorkflowListPayload {
  workflows: [WorkflowRegistryEntry!]!
  errors: [WorkflowRegistryError!]!
}

type WorkflowQueryPayload {
  workflow: WorkflowRegistryEntry
  errors: [WorkflowRegistryError!]!
}

type WorkflowMutationPayload {
  accepted: Boolean!
  overwritten: Boolean!
  workflow: WorkflowRegistryEntry
  retiredWorkflows: [WorkflowRegistryEntry!]!
  errors: [WorkflowRegistryError!]!
}
```

Every query and mutation projects the full 15-field `WorkflowRegistryEntry` on `noko serve --graphql-public`, standalone `--catalog`, standalone `--activate` and `--deactivate`, and standalone `--consolidate`. On standalone `--consolidate`, `consolidate_serve_darwin.odin` executes through `odin/cataloggraphql` instead of `flowapi.consolidate_execute` using a standalone schema variant whose `ConsolidateWorkflowsInput` retains the optional `request` string idempotency key so existing retry callers in `verify:workflow-consolidation` remain compatible, while `noko serve --graphql-public` exposes the 4-field historical `ConsolidateWorkflowsInput`. Standalone `--activate` and `--deactivate` route through `odin/cataloggraphql` via `catalog_registry_execute` to return 15-field entries while preserving strict standalone validation and existing unit-tested helpers in `catalog_server_activation_darwin.odin`. List entries omit `definition` and `definitionRevision` as null while populating `description`, `scope`, `sourceKind`, `provenance`, `mutable`, `activationState`, `valid`, `packageName`, `packageVersion` and `diagnostics`. Detail and non-delete mutations populate `definitionRevision`, `description`, `packageName`, `packageVersion`, `diagnostics` and redacted `definition` when `Source` is granted. Delete returns `accepted` true, `overwritten` false, `workflow` null and empty `retiredWorkflows`. Consolidation returns the replacement entry in `workflow` and the retired entries in submitted order in `retiredWorkflows`, with `activationState` set to `DEACTIVATED` for `DEACTIVATE` and the pre-deletion metadata for `DELETE`.

## Domain semantics and invariants

All pure registry rules live in `odin/publiccatalog` and are shared across public GraphQL dispatch, standalone hosts and formal replay.

### Scope and target resolution

* `WorkflowTargetInput.scope` defaults to `AUTO` when omitted or null.
* `PROJECT` resolves only in the granted read-only project and package partition. `USER` resolves only in the granted user catalog partition. `AUTO` checks `PROJECT` first and then `USER` unless an explicit `originId` pins the exact partition.
* `originId` is optional on `WorkflowTargetInput`. When supplied it must be nonblank and match the resolved partition authority and `workflowId`, otherwise return `INVALID_ORIGIN`. When omitted or null, resolve by `workflowId` and `scope` precedence.
* Every mutation targets mutable `USER` workflows only. Targeting a `PROJECT`, `PACKAGE` or `IMMUTABLE` entry refuses with `IMMUTABLE_WORKFLOW` and performs zero writes. Targeting a foreign or malformed `originId` refuses with `INVALID_ORIGIN`. Absent targets refuse with `WORKFLOW_NOT_FOUND`.

### Filter semantics

* `workflows(filter)` reads all granted partitions in deterministic catalog order from one consistent read, including deactivated heads.
* `scope` filters by `PROJECT`, `USER` or both when `AUTO` or omitted. `sourceKind` filters `WORKFLOW` or `PACKAGE`. `provenance` filters `MUTABLE` or `IMMUTABLE`. `mutable` filters by boolean mutability. `activationState` filters `ACTIVE` or `DEACTIVATED`.
* `query` matches case-insensitive substrings against `workflowId`, `name` or safe redacted `description`. `description` matches case-insensitive substrings against safe redacted `description`. Entries with null description do not match a non-empty description filter.
* All present predicates combine by logical intersection. Blank-only invalid filter tokens or malformed values refuse with `INVALID_FILTER`.

### Authoring, overwrite and retained handles

* `registerMutableWorkflow` and `updateMutableWorkflow` require exactly one non-null `definition` or `bundle`. Both together or neither refuse with `INVALID_WORKFLOW`.
* Inline definitions must be JSON objects with valid UTF-8, no duplicate object keys, nesting depth at most 10 counting the root as one and compact sorted encoding at most 512 KiB.
* Both local `noko-local-v1` definitions and agent node workflow definitions are structurally validated with typed node and edge checks, producing structured `WorkflowRegistryDiagnostic` entries on validation issues. Agent execution and model calls stay strictly behind Miko and never run during registry operations.
* `overwrite` defaults to false. When `overwrite` is false, a live existing `workflowId` refuses with `DUPLICATE_WORKFLOW`. When `overwrite` is true, an existing live mutable `USER` workflow is atomically replaced under the writer lock and returns `accepted` true with `overwritten` true while preserving its current activation state. Requesting a different `activationState` on an overwrite refuses with zero writes rather than issuing a second non-atomic transaction. When no live or retired entry exists, `overwrite` true creates a new entry with `overwritten` false. Overwriting an immutable, project or package workflow refuses with `IMMUTABLE_WORKFLOW`.
* Previously deleted (tombstoned) workflow IDs remain permanently reserved in `odin/catalog` (`heads.live = 0`), which is outside edit scope. Registering a previously deleted `workflowId` refuses with `DUPLICATE_WORKFLOW` and zero writes for both `overwrite` false and `overwrite` true. Historical Rust `a5e62e1a` rejected `overwrite: true` altogether with `INVALID_WORKFLOW`, so live-head `overwrite: true` extends legacy behavior while retired-ID reservation keeps `odin/catalog` durability invariants intact.
* `PACKAGE` metadata matches historical Rust `a5e62e1a` (`crates/services/noko-graphql/src/registry/provider.rs`), where `WorkflowRegistryEntry` projects `sourceKind` as `PACKAGE` for package entries and leaves `packageName` and `packageVersion` null. `odin/publiccatalog` models `PACKAGE` entries, evaluates `WorkflowFilter.sourceKind` for both `WORKFLOW` and `PACKAGE`, and refuses mutations targeting `PACKAGE` entries with `IMMUTABLE_WORKFLOW`. Because uneditable `odin/catalog` SQLite stores currently hold `WORKFLOW` entries only without a package manifest loader, SQLite-backed queries project `packageName` and `packageVersion` as null and `sourceKind: PACKAGE` filters return an empty list until package storage is introduced.
* `expectedDefinitionRevision` is optional on `updateMutableWorkflow`, `deleteMutableWorkflow`, `activateWorkflow` and `deactivateWorkflow` on the public catalog surface. When supplied, it must be nonblank and equal the live head revision under the writer lock, otherwise return `REGISTRY_CONFLICT`. Supplying a blank string refuses with `INVALID_WORKFLOW`. When omitted on an inline update, delete or activation change, optimistic concurrency binds to the observed live head under the writer lock. Standalone strict routes keep their existing required-revision contracts intact.
* On `activateWorkflow` and `deactivateWorkflow`, `expectedActivationState` is checked before desired-state equality when supplied so stale requests refuse with `REGISTRY_CONFLICT` even if the desired state already holds.
* Retained handles `$nokoRetain` and `$rielaRetain` use HMAC-SHA256 from `core:crypto/hmac` and `core:crypto/sha2` keyed by a host-supplied non-empty secret that is zeroized on teardown. Projected definitions replace sensitive prompt or secret values with principal-bound and workflow-bound handles. Submissions containing retained handles verify the MAC, principal and workflow binding before rehydrating stored bytes. Forged, malformed or cross-principal handles refuse with `INVALID_WORKFLOW` or `FORBIDDEN` with zero writes.

### Bundle resolution

* `WorkflowBundleReferenceInput` rejects blank values or NUL bytes with `UNSUPPORTED_BUNDLE_REFERENCE`.
* `MANAGED_REFERENCE` resolves only through the explicit launch-registered handle table. Unregistered handles refuse with `UNSUPPORTED_BUNDLE_REFERENCE`. A client string is never opened as a path.
* `LOCAL_PATH` is admitted only when the host principal is `locally_trusted` and an explicit local bundle root is granted at launch. Path opening walks components relative to the pinned root descriptor with `O_NOFOLLOW`, refusing relative paths, `..` traversal, symlinks and paths outside the granted root with `UNSUPPORTED_BUNDLE_REFERENCE`.
* On `updateMutableWorkflow` with a `bundle`, supplying a client `expectedDefinitionRevision` refuses with `INVALID_WORKFLOW` and the resolver's observed revision governs concurrency.

### Consolidation and retirement

* `consolidateWorkflows` accepts `retireMode` `DEACTIVATE` or `DELETE` and `activateReplacement` defaulting to true.
* Source count must fall within the configured inclusive bounds `[min_sources, max_sources]`, defaulting to 2 through 7 and configurable at launch within 1 through 7 so every consolidation fits inside the fixed `receipt_items` position bound of 0 through 7 without altering `sqlite_master` DDL or uneditable `odin/catalog/`. Invalid launch bounds fail before listening.
* All sources must be distinct, mutable, live `USER` workflows with valid matching origins and must not overlap the replacement `workflowId`. Replacement must not collide with an existing workflow.
* `DEACTIVATE` requires `Author` and `Consolidate` grants. Requests with 2 through 7 sources delegate directly to `catalog.consolidate`. Requests with 1 source commit the replacement publication, source deactivation and single receipt in one `BEGIN IMMEDIATE` Hako SQLite transaction in `odin/publiccatalog/store` under the same authority, layout, fence and high-water checks.
* `DELETE` requires `Author`, `Consolidate` and `Delete` grants and commits the replacement publication, source deletions and single receipt in one `BEGIN IMMEDIATE` Hako SQLite transaction in `odin/publiccatalog/store`.
* `odin/publiccatalog/store` never fabricates `catalog.ACTIVATION_OWNER`, never escalates caller grants and never performs pre-transaction writes or activation toggles before `BEGIN IMMEDIATE`. When 1-source `DEACTIVATE` or `DELETE` with `activateReplacement` false targets a store without the `activation_format` marker, `retire_together` validates authority, layout, replacement uniqueness, capacity through `catalog.default_limits()`, every source head and revision, and exclusive pin fences inside the single `BEGIN IMMEDIATE` transaction first. Only after every check passes does it apply the exact `odin/catalog` toggle-layout upgrade inside that same transaction and update `owner.activation` only after `COMMIT` succeeds. Any refusal or storage error rolls back completely with zero partial retirements and zero schema or state leaks.

## Package boundaries and lifetime

Follow the Odin package design rules to keep pure decisions, GraphQL coercion, durable SQLite storage and host composition cleanly separated.

* `odin/publiccatalog` is a pure headless package with zero dependency on `odin/catalog`, `odin/cmd`, `vendor/hako`, `vendor/odin-graphql` or `vendor/miko`. It owns typed enums, scope and target resolution, filter matching, pure mutation and consolidation decisions, retained-handle HMAC verification, bundle reference admission and inline or agent-node definition validation.
* `odin/publiccatalog/store` is the Darwin durable storage adapter. It depends on `odin/publiccatalog`, `odin/catalog` and Hako SQLite (`vendor/hako/.raven/libhako_sqlite.a`) and forbids `odin/cmd`, `vendor/odin-graphql` and `vendor/miko`. It delegates standard mutable catalog operations to `odin/catalog` validated services (`registry_heads`, `registry_detail`, `registry_publish`, `set_activation`, `consolidate` for 2 through 7 source `DEACTIVATE`, `revision_facts`, `apply`), reads catalog capacity and source bounds exclusively through exported public APIs (`catalog.default_limits()`, `catalog.CONSOLIDATE_MIN_SOURCES`, `catalog.CONSOLIDATE_MAX_SOURCES`) without hardcoding private catalog constants, adds the atomic Hako SQLite 1-source `DEACTIVATE`, `DELETE`-mode consolidation (1 through 7 sources) and `overwrite` true replacement paths under the same authority, layout, fence, caller-control and high-water checks without pre-transaction state leaks, and projects full 15-field metadata including description, diagnostics and read-only project entries.
* `odin/cataloggraphql` depends on `vendor/odin-graphql` and `odin/publiccatalog`, and forbids `odin/catalog`, `odin/publiccatalog/store`, `odin/cmd`, `odin/runhost` and `vendor/hako`. It owns the complete GraphQL schema storage (including the standalone `--consolidate` variant with optional `request` idempotency key), the 8 public registry operation descriptors, input decoding, 15-field entry projection and the two-probe protected `definition` admission used by standalone `--catalog`. Existing `Entry` fields remain backward-compatible so `tests/graphql_catalog_roots/consumer` and standalone `--catalog` continue to work unchanged.
* `odin/webdispatch/registry.odin` increases `TYPES_MAX` from 64 to 96 and `ROOTS_MAX` from 32 to 48 so all 22 catalog types and 8 roots compose cleanly with `webProbe`, instances, sessions, configuration, providers and definition history without collisions. `JSONObject` is interned as a domain scalar type. `odin/webdispatch/dispatch.odin` remains untouched.
* `odin/webhost/graphql_darwin.odin` and `odin/webcli/webcli_darwin.odin` add explicit opt-in launch fields on `noko serve --graphql-public` for the public catalog registry while preserving every existing instance, session, configuration, provider and history flag and refusal. `--graphql-write` remains strictly coupled to the instance writer.
* `odin/cmd/noko/web_catalog_darwin.odin` exposes one named adapter entry point (`web_catalog_register` and `web_catalog_close`) with isolated typed `Web_Catalog` state owned by `Web_Public` in `odin/cmd/noko/web_dispatch_darwin.odin`. It pins private directory descriptors at startup, enforces disjointness against all sibling granted roots, allocates request values in the engine arena and releases handles and zeroizes retain keys on close.
* `odin/cmd/noko/catalog_mutations_darwin.odin`, `odin/cmd/noko/catalog_server_activation_darwin.odin` and `odin/cmd/noko/consolidate_serve_darwin.odin` keep their standalone CLI contracts and upgrade their response projections to the full 15-field `WorkflowRegistryEntry` by executing through `odin/cataloggraphql`.
* `odin/workview/public.odin` and `odin/workview/public_test.odin` are in scope only to fix the `-o:speed` comparator mismatch at `odin/workview/public.odin:70`. Replace `slice.sort_by(items[:], whole ? by_public : by_placement)` with explicit `if whole` and `else` branches calling `slice.sort_by(items[:], by_public)` and `slice.sort_by(items[:], by_placement)` separately so each comparator carries an unambiguous concrete type. Both ordering contracts and live outcomes stay intact, and no existing test expectation in `odin/workview/public_test.odin` is altered.

### Launch opt-ins on `noko serve --graphql-public`

Existing `--graphql-catalog STORE --graphql-catalog-config CONFIG` continues to mount read-only `workflowDefinitionHistory` by itself so prior history behavior is unchanged. Mounting the public workflow catalog domain requires explicit opt-in flags paired with `--graphql-catalog` and `--graphql-catalog-config`.

* `--graphql-catalog-registry` enables read-only `workflows` and `workflow` queries on the bound catalog store.
* `--graphql-catalog-source` adds the `Source` grant required to load and project protected `definition` fields.
* `--graphql-catalog-author` enables `registerMutableWorkflow` and `updateMutableWorkflow` independently of `--graphql-write`.
* `--graphql-catalog-delete` enables `deleteMutableWorkflow` and `retireMode` `DELETE` when paired with `--graphql-catalog-author`.
* `--graphql-catalog-activate` and `--graphql-catalog-deactivate` enable `activateWorkflow` and `deactivateWorkflow` independently of `--graphql-write`.
* `--graphql-catalog-consolidate` enables `consolidateWorkflows` when paired with `--graphql-catalog-author`.
* `--graphql-catalog-project STORE --graphql-catalog-project-config CONFIG` grants one separate private read-only project or package catalog for `PROJECT` and `AUTO` scope queries. `odin/catalog` opens a store only with its own authority directory, so both are required.
* `--graphql-catalog-bundle HANDLE=FILE` registers one bounded `MANAGED_REFERENCE` bundle mapping (up to 16).
* `--graphql-catalog-local-root ROOT` grants one separate private locally trusted bundle root for `LOCAL_PATH` references.
* `--graphql-catalog-consolidate-min N` and `--graphql-catalog-consolidate-max N` configure consolidation source bounds within 1 through 7.

Invalid combinations, duplicate flags, overlapping roots or non-private directories fail before listening. `--graphql-write` remains bound strictly to the instance writer so catalog-only mutation servers start without instance write configuration and existing instance opt-in refusals remain unchanged.

## Admission, dispatch and error handling

On `noko serve --graphql-public`, every granted public catalog root registers in `webdispatch.Dispatcher` with explicit per-root `authority` matching `web_config_darwin.odin` and `web_providers_darwin.odin`, plus a per-root `granted` predicate.

* Query roots (`workflows`, `workflow`) register with `scope` `.Read` and `authority = lw.Graphql_Authority{field = root.name, scope = .Read, write = false}`. They spend one `webdispatch.enter` read slot per included field.
* Mutation roots (`registerMutableWorkflow`, `updateMutableWorkflow`, `deleteMutableWorkflow`, `activateWorkflow`, `deactivateWorkflow`, `consolidateWorkflows`) register with `scope` `.Operate` and `authority = lw.Graphql_Authority{field = root.name, scope = .Operate, write = true}` so `webdispatch.enter` authorizes catalog writes via per-root authority without requiring `--graphql-write`.
* Protected `definition` admission on `noko serve --graphql-public` is gated directly on the `Source` grant (`--graphql-catalog-source`) inside `web_catalog_darwin.odin` because `odin/webdispatch/dispatch.odin` executes queries in a single pass and is outside edit scope. When `Source` is absent, `web_catalog_darwin.odin` never loads definition source bytes from storage and projects `definition` as null. When `Source` is present, detail and non-delete mutation resolvers load and project redacted definitions with retained handles, while `workflows` list entries always project `definition` as null. Standalone `--catalog` retains two-pass equal-size probing inside `odin/cataloggraphql` where `cataloggraphql.execute` controls all passes.
* Mutations follow the `webdispatch` two-pass sizing contract. During `webdispatch.sizing(principal)` the resolver decodes and validates inputs and returns a conservative maximum 15-field payload (including a conservative `definition` object only when `Source` is granted) with zero storage writes. On the second pass, `webdispatch.enter(principal)` consumes the single-use write slot immediately before calling `odin/publiccatalog/store`.
* Uncertain commits set the catalog store handle uncertain and return a transport-level indeterminate error rather than a false domain rejection. Domain errors return the exact 14 historical `WorkflowRegistryErrorCode` values and fixed messages with zero writes.

## Verification plan

Add `verify:graphql-public-catalog` in `mise.toml` and include it in `tasks.test.depends` without altering unrelated tasks.

1. Package boundary checks via `.agents/skills/odin-package-design/scripts/deps.py` for `odin/publiccatalog`, `odin/publiccatalog/store`, `odin/cataloggraphql`, `odin/webdispatch`, `tests/graphql_public_catalog/replay`, `tests/graphql_public_catalog/consumer` and `odin/cmd/noko`.
2. Lean proof in `tests/graphql_public_catalog/PublicCatalog.lean` proving scope resolution precedence, immutability and provenance refusal, authority and optimistic concurrency safety, atomic `DEACTIVATE` and `DELETE` retirement invariants and zero writes on every refusal.
3. Independent Quint model in `tests/graphql_public_catalog/public_catalog.qnt` (avoiding built-in identifiers like `head` or `next`, parenthesizing updates with disjunction and covering all state effects) with deterministic witness tests and seeded traces replayed through production `odin/publiccatalog` from `tests/graphql_public_catalog/replay`. Include compiled negative control mutants (such as bypassing immutable-target refusal or skipping the `Delete` grant on `retireMode: DELETE`) that must fail with `STATE_MISMATCH` at the expected step. Retain minimized regression traces under `tests/graphql_public_catalog/`.
4. Native `odin test` runs in both `-o:none` and `-o:speed` modes with `-vet`, `-thread-count:1`, `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` and `-define:ODIN_TEST_THREADS=1` covering `odin/workview`, `odin/publiccatalog`, `odin/publiccatalog/store`, `odin/cataloggraphql`, `odin/webdispatch`, `odin/webhost`, `odin/webcli`, `odin/cmd/noko` and an external importing consumer in `tests/graphql_public_catalog/consumer`. Store and public-entry tests use existing public APIs and verify caller control, zero state leaks on refusal and atomic rollback.
5. Loopback HTTP acceptance harness in `tests/graphql_public_catalog/check.py` running compiled debug and speed `noko` binaries against private synthetic Hako SQLite stores in isolated build-root temp directories through actual registered user-facing CLI and HTTP entry points with owned, reaped child processes. Exercise all eight operations on `noko serve --graphql-public` alongside sibling domains, verify full 15-field entries, `AUTO`/`PROJECT`/`USER` resolution, optional `originId`/`expectedDefinitionRevision`, all filters including `description`/`PACKAGE`/`IMMUTABLE`, `overwrite: true` on live entries and `DUPLICATE_WORKFLOW` refusal after deletion, `$nokoRetain`/`$rielaRetain` round trips and forgery refusal, `LOCAL_PATH` and `MANAGED_REFERENCE` bundles, agent node definitions, `retireMode: DEACTIVATE` and `retireMode: DELETE` with rollback verification, configurable consolidation limits, process restart durability, failure recovery and preserved standalone `--catalog`, `--activate`, `--deactivate` and `--consolidate` hosts.

## Remaining open boundaries

* Live remote registries, external package execution, real user accounts, host configuration mutations and external agent provider calls remain out of scope. Agent nodes are validated and stored as workflow definitions while runtime agent access stays behind Miko.
* Post-deletion re-registration of a previously deleted `workflowId` (even with `overwrite: true`) remains refused with `DUPLICATE_WORKFLOW` because uneditable `odin/catalog` permanently reserves retired IDs via `heads.live = 0` tombstones.
* Live `PACKAGE` workflow storage is not yet backed by `odin/catalog` SQLite stores. `WorkflowRegistryEntry` projects `packageName` and `packageVersion` as null (matching legacy Rust `a5e62e1a`) and `sourceKind: PACKAGE` filtering is supported in `odin/publiccatalog` and `odin/cataloggraphql` but matches zero SQLite rows until a read-only package catalog backend is added.
* Full `workflowExecution` summary field parity (`workflowName`, `workflowId`, `transitions`, `nodeExecutions`) remains tracked separately by `docs/migration/noko-graphql-catalog-roots.md`.
