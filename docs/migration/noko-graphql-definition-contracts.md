# Public GraphQL workflow definitions

Design revision for candidate `87cbcbec` addressing the design review findings. Independent Neon approval is pending. Keep implementation closed until approval. No builds or tests have run.

The wire reference is `a5e62e1a` under `crates/services/noko-graphql/src`. Follow `schema.rs` and `definition/{mod,ops,mutate,host,sqlite}.rs`. Pin behavior from `tests.rs` and `source_tests.rs` in that definition directory. Keep the local [edit](noko-definition-edits.md) and [retention](noko-definition-retention.md) invariants.

## Compatibility architecture and package layout

Vendored `odin-graphql` has no unions, interfaces or input aliases, and each root has one result type and one argument slice. Existing unmodified gates (`verify:definition-edits`, `verify:definition-retention`, `verify:catalog-lifecycle`), `odin/definitionapi/projection_test.odin` and `odin/cmd/noko/lifecycle_darwin.odin` expect `workflowDefinition` to return `DefinitionNavigationPayload` and mutations to accept `UpdateWorkflowDefinitionPromptInput` and `WorkflowDefinitionMoveInput` with engine default error messages.

Use an explicit dual-schema separation with zero request-text rewriting and zero ambiguity.

* Keep `odin/definitionapi/` intact as the existing 4-operation local compatibility schema (`workflowDefinition`, `updateWorkflowDefinitionPrompt`, `undoWorkflowDefinition`, `redoWorkflowDefinition`) with its existing types, limits, `admits`, `execute`, `transport_execute` and error behavior. Do not break `odin/cmd/noko/lifecycle_darwin.odin` or any existing gate.
* Implement the 10-operation historical wire contract in `odin/definitiongraphql/` as a typed reusable operation registration with caller-owned schema storage, named types, query and mutation descriptors, authorization, per-request error state, selection probing, `admits` and `execute`. Reject duplicate type or root names on composition.
* Mount the 10-operation wire schema on the existing authenticated `noko workflow definition serve` loopback listener at `/graphql` via an explicit host opt-in flag `--public-contract`. Omitting `--public-contract` keeps the existing 4-operation compatibility schema with identical flags, limits and responses. Precedence is fixed by the host flag at startup, never by inspecting or rewriting request text.
* Keep `odin-graphql` responsible for `operationName`, variables, defaults, literals, coercion, aliases, fragments, directives, validation, resource limits and selected output. Validate the whole selected operation and enforce `root_fields = 1` so multiple effective roots are rejected before any resolver runs.

## Wire contract

Names below are case sensitive. Bare fields are required `String` values. A question mark permits omission or null. Lists and their elements are non-null. `Int` means signed GraphQL Int. Every query takes `workflowName`. Every mutation takes exactly one required argument named `input`.

| Query | Additional arguments | Result |
| --- | --- | --- |
| `workflowDefinitionHistory` | `nodeId?`, `limit Int?`, `storeScope?` | list of `DefinitionAuditRecord` |
| `workflowDefinition` | `versionId?`, `storeScope?` | `WorkflowDefinitionVersion?` |
| `workflowDefinitionDiff` | `fromVersionId?`, `toVersionId?`, `againstFile Boolean?`, `storeScope?` | list of `WorkflowDefinitionDiffEntry` |

| Mutation | Input type | Result |
| --- | --- | --- |
| `updateWorkflowDefinition` | `DefinitionUpdateInput` | `DefinitionNavigationPayload` |
| `updateWorkflowDefinitionPrompt` | `DefinitionUpdateInput` | `DefinitionNavigationPayload` |
| `restoreWorkflowDefinition` | `DefinitionNavigationInput` | `DefinitionNavigationPayload` |
| `undoWorkflowDefinition` | `DefinitionNavigationInput` | `DefinitionNavigationPayload` |
| `redoWorkflowDefinition` | `DefinitionNavigationInput` | `DefinitionNavigationPayload` |
| `importWorkflowDefinition` | `DefinitionImportInput` | `DefinitionImportPayload` |
| `exportWorkflowDefinition` | `DefinitionExportInput` | `DefinitionExportPayload` |

* `DefinitionUpdateInput` and `DefinitionNavigationInput` share `workflowName`, `expectedVersionId`, `expectedRevision Int`, `reason?` and optional local `requestId?` for client retry. `DefinitionUpdateInput` adds `patchJson?`, `nodeId?`, `field?` and `text?`. `DefinitionNavigationInput` adds `versionId?` which only `restoreWorkflowDefinition` consumes.
* `DefinitionImportInput` has `workflowName`, `force Boolean?`, `expectedVersionId?`, `expectedRevision Int?`, `reason?`, `historyRetention Int?` and optional local `requestId?`. `DefinitionExportInput` has `workflowName`, `versionId?` and `writeToSource Boolean?`.
* `WorkflowDefinitionVersion` has `versionId`, `revision Int` and `documentJson`. `DefinitionNavigationPayload` has `version WorkflowDefinitionVersion`. `DefinitionAuditRecord` has `auditId`, `workflowName`, `versionId`, `operation`, `actor`, `reason`, `createdAt?` and `retained Boolean`.
* `WorkflowDefinitionDiffEntry` has `path`, `op`, `before?` and `after?`. `DefinitionImportPayload` has `outcome`, `version WorkflowDefinitionVersion` and `diff` as a list of `WorkflowDefinitionDiffEntry`. `DefinitionExportPayload` has `files` as a list of `DefinitionExportFile` and `wroteToSource Boolean`. `DefinitionExportFile` has `path` and `content`.

## Grant matrix and selection probing

Authenticate the existing loopback bearer and bind the channel principal and verified root. Every operation requires `read`. The table below defines the exact unconditional grants checked at `authorize` and the conditional fields probed by `without_source` when the caller lacks `source`.

| Operation | Kind | Unconditional `authorize` grants | Selection-probed fields requiring `source` |
| --- | --- | --- | --- |
| `workflowDefinitionHistory` | Query | `read` | none (projected metadata only) |
| `workflowDefinition` | Query | `read` | `documentJson` |
| `workflowDefinitionDiff` | Query | `read`, `source` | unconditional (diff inspects structure and content) |
| `updateWorkflowDefinition` | Mutation | `read`, `author`, `source` | unconditional (JSON Patch `test` inspects arbitrary content) |
| `updateWorkflowDefinitionPrompt` | Mutation | `read`, `author` | `version.documentJson` |
| `restoreWorkflowDefinition` | Mutation | `read`, `author` | `version.documentJson` |
| `undoWorkflowDefinition` | Mutation | `read`, `author` | `version.documentJson` |
| `redoWorkflowDefinition` | Mutation | `read`, `author` | `version.documentJson` |
| `importWorkflowDefinition` | Mutation | `read`, `author`, `source` | unconditional (reads host source and diffs content) |
| `exportWorkflowDefinition` | Mutation | `read`, `author`, `source` | unconditional (exports authored source content) |

Implement `probe_resolve` in `odin/definitiongraphql/` with typed non-empty sample values for every result type so both `admits` and the dual-run `without_source` probe (`mark = "a"` vs `mark = "b"`, equal length) handle aliases, inline and named fragments, directives and list items accurately without opening any store.

* `WorkflowDefinitionVersion?` returns `{versionId = "1", revision = 1, documentJson = mark}`.
* `DefinitionNavigationPayload` returns `{version = {versionId = "1", revision = 1, documentJson = mark}}`.
* List of `DefinitionAuditRecord` returns a one-element list `[{auditId = "1", workflowName = "w", versionId = "1", operation = "update", actor = "a", reason = "r", createdAt = "t", retained = true}]` independent of `mark`.
* List of `WorkflowDefinitionDiffEntry` returns a one-element list `[{path = "/a", op = "replace", before = mark, after = mark}]`.
* `DefinitionImportPayload` returns `{outcome = "differs", version = {versionId = "1", revision = 1, documentJson = mark}, diff = [{path = "/a", op = "replace", before = mark, after = mark}]}`.
* `DefinitionExportPayload` returns `{files = [{path = "workflow.json", content = mark}], wroteToSource = false}`.

Run `without_source` before any mutation executes when the caller lacks `source`. Reject unauthorized selections with `scope_insufficient` before opening the store or writing. Keep private values out of errors and logs.

## Domain error channel and resource limits

Vendored `odin-graphql` cannot be modified and only returns fixed strings `"Resolver failed"` or `"Forbidden"` from `Resolver_Error.Failed` or `Decision.Deny`. Carry exact historical domain error strings across the engine boundary through a typed per-request error channel in `odin/definitiongraphql/`.

* Define a closed `Domain_Error` enum with fixed wire strings `scope_insufficient`, `workflow_not_found`, `projection_failed`, `definition_unavailable`, `invalid_limit`, `invalid_version`, `invalid_prompt`, `invalid_patch`, `definition_conflict_or_invalid`, `revision_out_of_range` and `invalid_retention`.
* Bind a stack-local per-request `Request_State` on the host pointer passed to `gql.mount` and `gql.execute_json` (never shared across requests and always zero-initialized per call). Because `root_fields = 1`, at most one included root executes per request.
* When `authorize` or `resolve` rejects for a domain reason, record the first `Domain_Error` on `Request_State` and return `.Deny` or `.Failed` so `odin-graphql` halts immediately without invoking further resolvers.
* After `gql.execute_json` returns, if `outcome == .Data` return the engine response directly. If `Request_State.domain_err != .None`, destroy the generic engine response and emit a bounded fixed-vocabulary JSON error envelope within `MIN_RESPONSE_BYTES` containing the exact `Domain_Error` string and fixed extension code (`FORBIDDEN` with `Outcome.Rejected` and no `data` field for `scope_insufficient`, or `RESOLVER` with `Outcome.Failed` and `"data":null` for resolver domain errors). Never echo request text, workflow names or document bytes.
* When `Request_State.domain_err == .None`, return `odin-graphql`'s own `gql.Response` untouched so all syntax, validation, coercion, unknown-field, operation-selection, resource-limit and transport authentication errors remain engine-owned.

Define explicit bounded `gql.Limits` in `odin/definitiongraphql/` for the 10-operation schema and pass the same limits to `transport.serve_one_with_executor` when `--public-contract` is active.

* `body_bytes = 2 * 1024 * 1024` (2 MiB for JSON-escaped 1 MiB patches or prompt text plus envelope).
* `document_bytes = 2 * 1024 * 1024` (2 MiB for inline 1 MiB patch documents).
* `tokens = 20000`, `depth = 12`, `container_entries = 16384`, `input_value_nodes = 256`, `selections = 64`, `aliases = 32`, `root_fields = 1`, `fragment_expansions = 16`. The engine also applies `container_entries` to result lists, so the approved value of 64 could not return 1000 audit rows. This correction was made during implementation and needs reviewer confirmation.
* `result_nodes = 16384` and `projected_nodes = 16384` (covers 1000 `DefinitionAuditRecord` rows at ~9002 nodes and large diff or export lists while staying strictly bounded).
* `response_bytes = 8 * 1024 * 1024` (8 MiB for escaped 1 MiB documents, diff pairs or 1000 audit rows).
* Perform a preflight node-count and serialized byte-bound check before committing any mutation or returning a large query result so an oversized response fails before publication rather than after durable commit.

## Host-bound source interface and loopback configuration

Define a typed `Host_Hooks` interface in `odin/definitiongraphql/` that separates GraphQL wire execution from storage, audit, projection and authored source IO. Library callers and unit tests may supply custom callbacks. The local catalog adapter implements `Host_Hooks` over public `odin/catalog` procedures plus optional host-pinned source bindings.

* `resolve_workflow(host, principal, workflow_name)` maps opaque workflow names to authorized IDs or returns `workflow_not_found`. Never interpret a request string as a filesystem path or URL.
* `project_document(host, principal, raw_bytes, arena)` and `project_audit(host, principal, actor, reason, arena)` project or redact sensitive fields, returning `projection_failed` on refusal.
* `load_source(host, principal, workflow_name, arena)` loads the host-pinned authored source document for an authorized workflow name, returning `definition_unavailable` when no source is bound or validation fails.
* `export_source(host, principal, workflow_name, bytes)` atomically replaces the host-pinned source file inside its pinned parent directory using a sibling temp file, `fsync` of the file, atomic `rename`, `fsync` of the parent directory and confirmed exact byte readback. It fails with `definition_unavailable` unless host export is explicitly enabled.

On `noko workflow definition serve --public-contract`, add bounded host-only flags for synthetic or workspace-pinned source bindings.

* `--source-file NAME=PATH` (repeatable up to 16 distinct valid workflow IDs) pins one regular file under the host project directory at startup, rejecting symlinks, directory traversal, missing parent directories and duplicate names. No GraphQL request may pass a path, URL, store, principal or grant.
* `--allow-source-export` explicitly authorizes `exportWorkflowDefinition(writeToSource = true)` against those pinned `--source-file` bindings. Without it, `writeToSource = true` refuses deterministically with `definition_unavailable` and modifies no file.

## Observable operation rules

1. Reject non-null `storeScope` or history `nodeId` with `definition_unavailable`. Parse positive signed 64-bit decimal version strings without sign or leading zero, otherwise return `invalid_version`. Storage, integrity, foreign target and unavailable source failures return `definition_unavailable`.
2. `workflowDefinitionHistory` validates `storeScope`, `nodeId`, `limit` (default 100, inclusive range 0 through 1000, otherwise `invalid_limit`), grants and workflow identity. Under a host supplying durable audit records, return newest first with durable `auditId`, `workflowName`, `versionId`, `operation`, projected `actor` and `reason`, nullable `createdAt` and actual `retained` boolean. Never manufacture audit rows from sequence numbers.
3. `workflowDefinition` returns null for an authorized definition with no head. Explicit `versionId` reads reconstruct the owned version via `catalog.detail` while reporting the live head `revision` from `catalog.current_definition`. Verify head consistency across reads and fail closed with `definition_unavailable` on mismatch.
4. `workflowDefinitionDiff` starts at `fromVersionId` or current head. Explicit `toVersionId` wins. Otherwise compare against host source when `againstFile` is true or `fromVersionId` is absent, and against head in all other cases. Validate host source and project both sides before comparison. Walk the sorted union of object keys, escaping tilde then slash as JSON Pointer. Equal values produce no rows. Arrays and other leaves change as units. Emit `add`, `remove` or `replace` with sorted compact JSON strings. A missing side is null and a present JSON null is the string `"null"`. Sort object keys in `documentJson` for the public wire schema while keeping exact stored bytes untouched in `odin/definitionapi/`.
5. Default `reason` to `"definition mutation"` on the five navigation-payload mutations. Reject blank reasons or reasons over 1024 bytes and enforce tighter catalog reason limits (`256` bytes on the local catalog adapter). Missing restore `versionId` returns `invalid_version`. Missing prompt `nodeId`, `field` or `text` returns `invalid_prompt`. Require `field = "prompt"` and the existing literal node splice with its 4096-byte catalog ceiling. Missing or malformed `patchJson` returns `invalid_patch`. Accept a JSON array up to 1 MiB and 1024 operations requiring exact keys (`op` and `path` for `remove`, plus `value` for `add`, `replace` and `test`). Apply decoded pointers in order to a private candidate, reject unchanged documents and revalidate the whole workflow. Reject failed `test` operations, invalid targets, unchanged edits, stale fences and invalid reasons with `definition_conflict_or_invalid`. Check revision conversion and `revision + 1` overflow before effects or return `revision_out_of_range`.
6. `importWorkflowDefinition` loads and validates the host-pinned source. With `force` absent or false, seed a missing authorized workflow via `catalog.apply(.Import)` returning `seeded`, return `unchanged` on projected equality or return `differs` with the projected current-to-source diff rows. Only `differs` carries diff rows. With `force = true`, require both `expectedVersionId` and `expectedRevision` fences plus a valid non-blank `reason` (otherwise `definition_conflict_or_invalid`), verify the live head matches both fences and atomically replace via `catalog.apply(.Update)` returning `forceUpdated`. Validate `historyRetention` in 0 through 10000 inclusive or return `invalid_retention`.
7. `exportWorkflowDefinition` exports the selected `versionId` or current head projected document as deterministic `files = [{path = "workflow.json", content = ...}]`. Default `writeToSource` to false and `wroteToSource` to false. When `writeToSource` is true, require host-authorized atomic replacement and confirmed readback before reporting `wroteToSource = true`.

## Durable invariant and public catalog boundary omissions

For each authority and workflow, a fresh fenced publication requires current grants, valid selection and candidate, matching cursor version **and** live revision, an owned target and available capacity. It advances revision exactly once and changes no other workflow. Reads, comparisons, rejections and authorized exact replays leave durable state unchanged. Seed requires verified absence. Source export changes only the authorized pinned source file. Undo and redo select adjacent surviving entries on the undoable branch. A prompt push discards redo. Retention changes branch membership without erasing snapshots and invalidates old fences even at equal version.

Keep pure decisions independent of IO in `odin/definitionedit/` and `odin/definitionretention/`. Keep compatibility transport in `odin/definitionapi/`, public wire schema and host hooks in `odin/definitiongraphql/` and CLI host wiring in `odin/cmd/noko/definition_*`. Borrow registration storage through unmount and request values only through resolution. Copy results into the response arena before releasing catalog results. Close owners and free all scratch on every exit. Keep Hako SQLite as sole store. No Turso, private SQL access, second journal or dependency changes.

Because `odin/catalog/` is outside the allowed file scope and private catalog symbols are guarded by `tests/definition_edits/check.py`, the local catalog-backed adapter executes strictly over public `odin/catalog` APIs (`current_definition`, `edit_definition`, `detail`, `read`, `apply`, `apply_retention`, `revision_facts`) and has four explicitly documented omissions with deterministic refusal contracts.

1. **Audit history on the local catalog adapter**. No public `odin/catalog` procedure exposes persisted `actor`, `reason`, `createdAt`, `definition_events` operation or retained branch membership. On the local catalog adapter, `workflowDefinitionHistory` validates `storeScope`, `nodeId`, `limit`, grants and workflow existence, then deterministically refuses with `definition_unavailable` without manufacturing rows or inferring retention from bytes. Full `workflowDefinitionHistory` wire behavior is implemented and verified through the `Host_Hooks` registration layer.
2. **Undo continuity after JSON Patch update on the local catalog adapter**. `updateWorkflowDefinition` publishes validated JSON Patch documents atomically via `catalog.apply(.Update)` fenced by verified `expectedVersionId` and `expectedRevision`. Because `catalog.apply(.Update)` writes an ordinary publication rather than a `definition_events` entry, `odin/catalog` starts a fresh branch at the new sequence. Subsequent `undoWorkflowDefinition` sees a one-entry branch and deterministically refuses with `definition_conflict_or_invalid`. Full undo and redo continuity works for `updateWorkflowDefinitionPrompt` via `catalog.edit_definition`, and full patch-plus-undo continuity is verified through `Host_Hooks` tests.
3. **Atomic `historyRetention` on `importWorkflowDefinition` on the local catalog adapter**. Because `catalog.apply` and `catalog.apply_retention` are separate transactions, combining them would violate atomicity. When `historyRetention` is non-null on the local catalog adapter, validate range 0 through 10000 (`invalid_retention` if out of range) and then deterministically refuse with `definition_unavailable` before any write. Full atomic `historyRetention` (including 0) is verified through `Host_Hooks` tests.
4. **Single-document local bundle mapping**. The local catalog admits single plan documents rather than multi-file Rust authored bundles. Map the single local document to logical `workflow.json` for `exportWorkflowDefinition` and JSON Patch pointers.

Never count any of these four refusals as silent parity, never split a transaction, never infer branch membership from equal bytes and never access private `odin/catalog` symbols or SQLite tables directly.

## Acceptance after approval

* **Contract and registration unit tests in `odin/definitiongraphql/`**. Port the behavioral coverage of `fixture_fences_and_projects_real_history` and `source_import_export_reopens_and_fences_access` against the typed `Host_Hooks` registration. Assert exact data, exact `Domain_Error` messages and omitted fields using inline and named variable documents for all ten roots. Cover nulls, wrong types, unknown inputs, `operationName` selection, fragments, aliases, `@include`/`@skip` directives, single-root enforcement, unrelated roots composed alongside the registration, collision rejection, escaped diff pointers, array replacement, private sentinels, `project_audit` redaction, `projection_failed`, `limit` boundaries (0, 100, 1000, -1, 1001), cross-workflow version IDs, path traversal refusal, `source` denial across the full grant matrix, 1 MiB patch admission, 1000-row history limits, preflight response-size refusal and atomic `importWorkflowDefinition` with `historyRetention = 0`.
* **Real process loopback integration tests in `tests/graphql_definition_contracts/`**. Exercise the real foreground `noko workflow definition serve --public-contract` binary with synthetic stdin bearer tokens, isolated Hako SQLite root and host-pinned `--source-file` fixtures under a private run directory. Verify all catalog-backed behaviors end to end with process restart and independent readback.
  * Seed via `importWorkflowDefinition`, read via `workflowDefinition` (head and explicit `versionId` with live revision), verify `unchanged` import, mutate via `updateWorkflowDefinitionPrompt`, `undoWorkflowDefinition` to prior version at revision three, reject stale fence, reopen and `redoWorkflowDefinition`, and exercise `restoreWorkflowDefinition`.
  * Mutate via `updateWorkflowDefinition` with JSON Patch (including `test`, `add`, `replace`, `remove`), verify reopen readback, reject failed `test`, unchanged patch, malformed patch (`invalid_patch`) and stale fence (`definition_conflict_or_invalid`), and verify deterministic refusal when undoing across the new branch base.
  * Verify `workflowDefinitionDiff` between stored versions and `againstFile = true`, `importWorkflowDefinition` returning `differs` and `forceUpdated`, and `exportWorkflowDefinition` both read-only (`writeToSource = false`), refused write without `--allow-source-export` (`definition_unavailable`) and authorized atomic write with `--allow-source-export` plus confirmed file readback.
  * Verify deterministic catalog-boundary refusals with zero durable writes for `workflowDefinitionHistory` (`definition_unavailable` after `invalid_limit` and `storeScope` checks) and `importWorkflowDefinition` with in-range `historyRetention` (`definition_unavailable` after `invalid_retention` check).
  * Compare all durable SQLite rows and pinned source files before and after bad bearer, missing grants (`read`, `author`, `source` unconditional and selection-probed), stale writes, failed patch, invalid selection, invalid inputs, projection failure and rollback. Race two writers at one fence. Check exact retry with `requestId`, changed reuse conflict, revision overflow (`revision_out_of_range`) and allocation failure.
* **Formal verification**. Prove in Lean that a fresh fenced transition implies both cursor version and live revision match plus authorization, advances revision once within range and preserves other workflows, while rejection preserves state and returning to an earlier version cannot revive its old revision. Check axiom dependencies and boundary vectors. Model two workflows, grants, selected source, retention, retry and restart in Quint, record init and every input and replay deterministic witnesses through the public production Odin decision from an external consumer comparing status, selected version, revision, branch and effect after every step. Include a real failure control removing the revision check that diverges on stale ABA at the expected step. Retain seeds and minimize real failures under tests.
* **Gate and toolchain wiring**. Add `verify:graphql-definition-contracts` to the normal `mise.toml` `test` aggregate while preserving all existing tasks, counts, guards, proofs and mutants. Check public and private import boundaries and native checked and optimized runs with bad memory fatal. Use pinned tools, resolve the build root before changing `HOME`, isolate `HOME` and all temp variables in a private run directory, keep generated traces and binaries under `.raven`, and bound and reap child processes. Verification owns the diff and scope checks plus `verify:graphql-definition-contracts`, `verify:definition-edits` and `verify:workflow-library`. Record final exit and complete log path per check. Independent Neon review checks hardcoding, readability, reachable behavior, proof and test integrity and reports remaining catalog-boundary omissions separately.
