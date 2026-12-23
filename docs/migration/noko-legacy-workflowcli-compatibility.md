# Direct workflow CLI compatibility

Design revision for independent Neon review. Wait for explicit approval before implementation. No checks have run.

## Checked contract

Historical Rust at `a5e62e1a` routes five direct `noko workflow` verbs in `src/commands/workflow.rs` to four command modules over the SQLite workflow catalog.

1. `list.rs` implements `Cli.workflow.list` as `noko workflow list [query] [--source user|package] [--package NAME] [--scope auto|user|project] [--activation active|deactivated] [--description TEXT] [--output text|json|jsonl|table]`.
2. `show.rs` implements `Cli.workflow.show` as `noko workflow show <id> [--compact] [--scope auto|user|project] [--output text|json]`.
3. `lifecycle.rs` implements `Cli.workflow.update` as `noko workflow update <id> <path|-> [--expected-revision N] [--scope auto|user|project] [--origin-id ID] [--output text|json]` and `Cli.workflow.delete` as `noko workflow delete <id> [--scope auto|user|project] [--origin-id ID] [--output text|json]`.
4. `versions.rs` implements `Cli.workflow.restore` as `noko workflow restore <id> <version> [--yes] [--output text|json]`.

All five verbs share removed-flag rejection from `db_helpers.rs` (`--workflow-definition-dir`, `--session-store`, `--mutable`, `--exclude-mutable`) with exit code 2 and `--scope auto|user|project` parsing.

### Routing and coexistence

Preserve every existing route in `odin/cmd/noko/main.odin` without altering its order or behavior.

* Add exactly one dispatch line in `odin/cmd/noko/main.odin` before the `flowgraph.process_main` fallback.

```odin
if len(args) >= 3 && args[1] == "workflow" && workflowcli.claims(args[2:]) {
	os.exit(workflow_cli_main(args[2:]))
}
```

* `workflowcli.claims` is a pure predicate in `odin/workflowcli/` that returns true only when `len(args) >= 1` and `args[0]` is one of `list`, `show`, `update`, or `delete`. Every other tail passes through unchanged.
* For `restore`, add `"restore"` to `lifecycle_selected` and `lifecycle_main` in `odin/cmd/noko/lifecycle_darwin.odin`, and add `case "restore"` calling `dc.parse_versions(args[0], args[1:], a)` in `definition_cli_main` in `odin/cmd/noko/definition_cli_darwin.odin`.
* Update `definition_cli_dispatch_claims_only_its_words` in `odin/cmd/noko/definition_cli_darwin_test.odin` so `{"restore"}` and `{"restore", "demo"}` are asserted true while `{"version"}` and `{"catalog", "versions"}` remain false. Preserve the test name and every other assertion.
* Leave `workflow catalog`, `workflow definition`, `import`, `export`, `activate`, `deactivate`, `consolidate`, `versions`, `version`, `manifest validate`, `checkout`, `create`, `inspect`, `usage`, `status`, GraphQL (`odin-graphql`), and `flowgraph` untouched.

### Grammar and argument rules

Parsing runs completely before opening any file, stdin, environment variable, or SQLite store. Any usage or removed-flag error prints a bounded diagnostic to stderr, leaves stdout empty, and exits with code 2.

* Removed flags `--workflow-definition-dir`, `--session-store`, `--mutable`, and `--exclude-mutable` (both separate and attached `=value` forms) are rejected immediately with exit code 2 and the historical message `--<flag> has been removed; configure paths in ~/.config/noko/config.toml and use DB-backed workflow commands`.
* `--scope` accepts only `auto`, `user`, or `project` and defaults to `auto`.
* `list` accepts at most one positional `query`, `--source user|package`, `--package NAME`, `--scope`, `--activation active|deactivated`, `--description TEXT`, and `--output text|json|jsonl|table` (default `text`).
* `show` requires one positional `<id>`, accepts `--compact` (boolean switch), `--scope`, and `--output text|json` (default `text`).
* `update` requires two positionals `<id>` and `<path|->`. Bare `-` is parsed as a positional selecting stdin and never rejected as a short flag. It accepts `--expected-revision N` (positive integer `>= 1`), `--scope`, `--origin-id ID` (accepted for caller compatibility and ignored for catalog lookup), and `--output text|json` (default `text`).
* `delete` requires one positional `<id>`, accepts `--scope`, `--origin-id ID`, and `--output text|json` (default `text`). It rejects `--expected-revision`.
* `restore` reuses `definitioncli.parse_versions("restore", ...)` and `run_versions` in `odin/cmd/noko/definition_cli_darwin.odin`, which already enforce removed-flag rejection, two positionals `<id>` and `<version>`, `--yes` consent (`restore requires --yes`), `--output text|json`, ownership check via `catalog.preview_publication` ahead of version lookup, durable history lookup, and `catalog.publish_definition_cli`.

### Visibility, filtering, and mutation rules

Pure admission and filtering decisions live in `odin/workflowcli/` and operate on typed `Request`, `Record_Meta`, and `Caller_Context` values.

* Visibility mirrors historical `WorkflowRecord::is_visible_to` in `crates/core/noko-store-sqlite/src/workflows/types.rs`.
  * A missing, tombstoned (`!live`), or foreign-authority record is never visible.
  * A user-owned record (`source_kind == .User`) is visible only when requested scope is `.Auto`.
  * A user-scoped package record (`source_kind == .Package`, `source_scope == .User`) is visible when requested scope is `.Auto` or `.User`.
  * A project-scoped package record (`source_kind == .Package`, `source_scope == .Project`) is visible when requested scope is `.Auto` or `.Project` and its `source_store_root` matches the caller's `project_store_root`.
* `list` filtering requires `caller.can_read` and, when `--description` is given, `caller.can_source`. A record matches when it is visible, satisfies `--source` exact kind match, satisfies `--package` exact package-name match, satisfies `--activation` (`active` or `deactivated`), satisfies positional `query` as an ASCII case-insensitive substring of `id`, and satisfies `--description` as a case-sensitive substring of the top-level JSON `"description"` string.
* `show` requires `caller.can_read` and `caller.can_source`. It allows deactivated workflows (`active == false`). Missing, tombstoned, and scope-hidden targets return a refusal masked as not found with exit code 1.
* `update` requires `caller.can_read`, `caller.can_source`, and `caller.can_author`. It checks authored workflow ID equality against the target `<id>` (`replacement workflow id '<authored>' does not match target '<id>'`), requires a live record under the bound authority, refuses non-user-owned or claimed rows with ownership conflict, and refuses when `--expected-revision` is given and does not equal the current head revision.
* `delete` requires `caller.can_read` and `caller.can_delete`. It requires a live record under the bound authority and refuses non-user-owned or claimed rows with ownership conflict.

### Output formats

All JSON outputs recursively sort object keys by UTF-8 byte order, escape strings per RFC 8259, and end with a single newline.

* `list`
  * `text` prints one workflow `id` per line.
  * `table` prints `NAME\tID\tSOURCE\tSCOPE\tACTIVE` followed by one tab-separated row per workflow where `NAME` equals `id` and `SCOPE` defaults to `user` when `sourceScope` is absent.
  * `json` prints `{"workflows":[...]}` where each item carries `active`, `digest`, `id`, `name`, `package`, `revision`, `scope`, `source`, `sourceKind`, `sourcePackage`, `sourceScope`, `sourceStoreRoot`, and `updatedAt`.
  * `jsonl` prints one compact sorted-key workflow item JSON object per line.
* `show`
  * `text` prints two-space pretty-printed definition JSON by default. With `--compact` it prints compact single-line definition JSON with no embedded newlines.
  * `json` prints a compact sorted-key object with `active`, `definition`, `digest`, `id`, `payloads`, `revision`, `sourceKind`, `sourcePackage`, `sourceScope`, `sourceStoreRoot`, and `updatedAt`.
* `update`
  * `text` prints `<id>`.
  * `json` prints `{"active":...,"digest":"...","id":"...","revision":...,"workflow_id":"..."}`.
* `delete`
  * `text` prints `<id>`.
  * `json` prints `{"deleted":true,"id":"...","workflow_id":"..."}`.
* `restore`
  * Reuses `run_versions` output (`id`, `workflow_id`, `revision`, `digest`, `version` in pretty JSON for `text` and compact JSON for `json`).

## Package boundaries and storage

Follow `odin-package-design` and keep pure CLI logic isolated from SQLite, filesystem, and process environment.

### Pure package `odin/workflowcli/`

* Owns argv claiming, argument parsing, removed-flag rejection, visibility and filter evaluation, update and delete admission decisions, pure JSON `"id"` and `"description"` extraction, and deterministic `text`, `json`, `jsonl`, and `table` formatting.
* Imports only `core:mem`, `core:strings`, `core:strconv`, and `core:encoding/json` (or private bounded JSON helpers). Zero imports of `core:os`, `core:sys/posix`, `odin/catalog`, `vendor/hako`, or `vendor/odin-graphql`.
* Request strings borrow `argv` for the duration of the command. Formatted output buffers are allocated with the caller-supplied allocator and released with `workflowcli.release_output`.
* Keep internal tokenizing and JSON escaping helpers `@(private)` or `@(private = "file")`.

### Read-only catalog extension in `odin/catalog/registry_darwin.odin`

* Keep existing `Registry_Head`, `Registry_Detail`, `registry_heads`, `registry_detail`, and `registry_publish` unchanged so GraphQL and existing catalog consumers keep exact compatibility.
* Add `Registry_Summary :: struct { head: Registry_Head, revision: Digest, bytes: []u8 }` and `release_registry_summaries`.
* Add `registry_summaries(o: ^Owner, caller: Caller, with_source: bool, a: mem.Allocator) -> ([]Registry_Summary, Error)`.
  * Requires `caller.read`, valid principal, and `caller.source` when `with_source` is true.
  * Runs inside one `BEGIN` read transaction with `sql_check_authority` and `check_layout`.
  * Queries live user-owned heads in `ORDER BY id COLLATE BINARY`, verifies each head via `query_head` and `read_snapshot` (which checks framing, length, and content SHA-256), fills `revision` from `snapshot.revision`, and retains `snapshot.bytes` only when `with_source` is true.
  * Rolls back cleanly and quarantines on rollback failure, matching `registry_heads` and `registry_detail`.
* Add unit tests in `odin/catalog/registry_darwin_test.odin` covering `registry_summaries` with and without `with_source`, unauthorized `with_source`, empty catalog, damaged snapshot detection, and preservation of all existing registry tests.

### Thin host `odin/cmd/noko/workflow_cli_darwin.odin`

* Ignores `SIGPIPE` via `flowrun.native_ignore_sigpipe()` so closed stdout reports a write error.
* Parses argv via `workflowcli.parse` before reading stdin, reading files, or calling `catalog_read_root`.
* Opens the catalog in `.Existing` mode using `catalog_read_root()` and `catalog.open(root, .Existing, allocator)`. Never initializes or repairs a catalog on direct verbs.
* Binds minimal per-verb `catalog.Caller` rights from the host (`read` for `list` plus `source` only when `--description` is set, `read` and `source` for `show`, `read` + `source` + `author` for `update`, `read` + `delete` for `delete`).
* For `update`, loads bounded source bytes from `<path>` (rejecting `..` traversal outside valid resolved paths and enforcing `<= catalog.default_limits().max_item_bytes`) or from stdin (`fd 0`) when `<path>` is `-`. Reads current head via `catalog.detail_inputs` and history via `catalog.definition_cli_history`, runs `workflowcli.decide_update`, and commits atomically via `catalog.publish_definition_cli` with `named_revision = req.has_expected_revision` and `revision = req.expected_revision` (when given) so both the pure decision and SQLite transaction enforce the expected-revision fence and record durable version history.
* For `delete`, reads current head via `catalog.detail_inputs`, runs `workflowcli.decide_delete`, and commits atomically via `catalog.apply` with `.Delete` intent, a fresh random `Request_ID`, and the observed head `Snapshot` fence.
* Checks `owner.quarantined` and `catalog.close(&owner)` before writing any stdout. Any write failure returns exit code 1.
* Add host unit tests in `odin/cmd/noko/workflow_cli_darwin_test.odin` covering claim boundaries, bounded file and stdin loading, and error mapping.

## Gap ledger

Do not claim parity where the current Odin SQLite catalog schema lacks historical columns or features. Keep these gaps explicit and covered by boundary tests.

* Package provenance (`source_kind = 'package'`, `source_scope`, `source_store_root`, `source_package`) is not yet stored in `catalog.sqlite`. Over the current store, `--source package`, `--package NAME`, and explicit `--scope user|project` return an empty list on `list` and masked not-found on `show`. The pure `workflowcli` decision layer, Lean theorem, and Quint model still cover and prove the complete user and package visibility rules.
* `heads` and `history` tables in `catalog.sqlite` do not store an `updated_at` column. `list` and `show` JSON emit `"updatedAt": null` rather than synthesizing wall-clock timestamps.
* `catalog.sqlite` enforces `length(bytes) <= 1048576` (`MAX_ITEM_BYTES` = 1 MiB), whereas historical Rust allowed up to 16 MiB. `update` enforces the 1 MiB catalog bound and rejects oversized inputs before opening SQLite.
* `update` admits local workflow JSON definitions accepted by `catalog.publish_definition_cli` (`noko-local-v1` and `plan-1`) rather than multi-file TOML or YAML bundle directories or external plugin registries.
* The admitted definition schema (`odin/flowplan/schema.odin`) has no `description` key, so no definition in the current catalog can carry one. `list --description` therefore returns an empty list over the current store. Matching is covered by pure unit tests and the Lean model. The end-to-end gate checks only the non-match. The schema is not widened.
* `--origin-id` is accepted on `update` and `delete` for CLI compatibility and ignored during lookup, matching historical `lifecycle.rs`.

## Formal proofs and verification plan

### Lean 4 proof in `odin/workflowcli/proofs/`

Write a runnable Lean 4 proof compiled with warnings fatal, zero `sorry` or custom axioms, axiom audit (`#print axioms`), and positive plus negative `#eval` checks matching production guard precedence.

* Theorem `removed_flag_rejected` proving every removed flag refuses with `Removed_Flag` before any catalog lookup.
* Theorem `visibility_iff` proving `isVisible` holds if and only if the record is live under the bound authority and matches the historical user, user-package, or project-package scope and store-root rule.
* Theorem `list_filter_sound` proving `matchesListFilter` holds if and only if the caller holds required rights, the record is visible, and every supplied source, package, activation, query, and description filter matches.
* Theorem `update_fence_and_ownership` proving `decideUpdate` succeeds if and only if the caller holds `read`, `source`, and `author`, the authored ID matches the target ID, the record is live, user-owned, and unclaimed, and any supplied `--expected-revision` equals the current revision.
* Theorem `delete_ownership` proving `decideDelete` succeeds if and only if the caller holds `read` and `delete` and the record is live, user-owned, and unclaimed.

### Quint model and production replay in `odin/workflowcli/` and `tests/workflow_cli/`

* Author a deterministic Quint model in `odin/workflowcli/workflowcli.qnt` (avoiding Odin and Quint reserved words) modeling two callers, two workflow IDs, user and package ownership, claimed state, activation state, revision numbers, and operations for `list`, `show`, `update` (fenced and unfenced), `delete`, `restore`, and removed-flag calls.
* Generate deterministic fixed-seed traces under `.raven` covering active and deactivated `list` and `show`, scope hiding, ownership conflict on `update` and `delete`, `--expected-revision` match and stale mismatch, delete tombstone hiding, and removed-flag refusal.
* Replay trace inputs from a separate Odin consumer package in `tests/workflow_cli/` directly through the public `odin/workflowcli` procedures, asserting exact refusal class, visibility, filter match, and unchanged state at every step.
* Include real negative-control source mutants (bypassed scope visibility check, bypassed removed-flag refusal, bypassed ownership conflict check, and bypassed `--expected-revision` fence), verify each mutant causes replay to fail with the expected divergence, and restore the clean source before finishing.

### Test suite and `verify:legacy-workflowcli` gate

Add `tests/workflow_cli/check.py` and register `verify:legacy-workflowcli` in `mise.toml` with `depends = ["noko:raven", "verify:packages", "build:hako-sqlite"]`, adding `"verify:legacy-workflowcli"` once to `[tasks.test].depends` without duplicating slow gates or altering existing task bodies.

`verify:legacy-workflowcli` must execute all of the following offline inside isolated private directories (`root=$(python3 -B scripts/odin_paths.py)` and `mktemp -d "$root/run.XXXXXXXX"` with scratch under `.raven`, synthetic `HOME`, `NOKO_CATALOG_CONFIG`, and `NOKO_CATALOG_STORE`) with zero network, zero real profile data, and zero third-party services.

1. Package boundary check via `.agents/skills/odin-package-design/scripts/deps.py` verifying `odin/workflowcli` does not import `odin/catalog`, `vendor/hako`, `vendor/odin-graphql`, or `core:os`.
2. Lean proof compilation with warnings fatal and axiom audit.
3. Odin native tests for `odin/workflowcli`, `odin/catalog` (`registry_darwin_test.odin`), and `odin/cmd/noko` (`workflow_cli_darwin_test.odin`, `definition_cli_darwin_test.odin`) in both checked debug (`-o:none`) and optimized (`-o:speed`) modes with bad memory fatal.
4. Deterministic Quint witness generation, production Odin replay, and negative-control mutant checks.
5. Real CLI end-to-end tests invoking both debug (`-o:none`) and optimized (`-o:speed`) `noko` binaries (built via `scripts/noko_artifact.py`) through the normal user entry point.
   * `list` across `text`, `json`, `jsonl`, and `table` formats, positional ASCII case-insensitive `query`, `--activation active|deactivated`, `--description` non-match (see the gap ledger), `--source user|package`, `--package`, and `--scope auto|user|project`.
   * `show` default pretty-printed `text`, `--compact` single-line `text`, `json` envelope with sorted keys, deactivated workflow visibility, and `--scope user|project` masked refusal.
   * `update` from a file and from stdin (`-`), verifying persistence across process restart, revision increment, digest update, durable visibility in `noko workflow versions`, `--expected-revision` success on current revision, `--expected-revision` refusal on stale revision leaving catalog unchanged, target-ID mismatch refusal, and ownership conflict refusal against a non-user-owned row.
   * `delete` in `text` and `json` formats, verifying tombstone persistence across restart (`list` omits it and `show` refuses), missing-ID refusal, and ownership conflict refusal against a non-user-owned row.
   * `restore` via direct `noko workflow restore <id> <version>` verifying refusal without `--yes` leaving head unchanged, success with `--yes` restoring prior revision content and advancing durable history, and ownership conflict refusal.
   * Removed flags (`--workflow-definition-dir`, `--session-store`, `--mutable`, `--exclude-mutable`) exiting with code 2 and empty stdout with no catalog directory present.
   * Coexistence check confirming `workflow catalog`, `workflow definition`, `workflow activate`, `workflow deactivate`, and `flowgraph` fallback keep their existing behavior.

## Integration handoff

Verification owns `git diff --check HEAD`, the joint checkout manifest check, and `mise run --jobs 1 --continue-on-error verify:legacy-workflowcli`. Existing gates `verify:workflow-definition-cli`, `verify:catalog-lifecycle`, `verify:workflow-activation`, and `test:catalog` remain intact and reachable through the coordinator's full `mise run test` aggregate.
