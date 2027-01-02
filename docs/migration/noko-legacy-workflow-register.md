# Workflow catalog registration and session-evidenced self-improvement CLI

Migration design for `Cli.workflow.register` (`noko workflow register`) and `Cli.workflow.self-improve` (`noko workflow self-improve`) on top of the `87cbcbec` base with pinned Hako SQLite and `odin-graphql`. Independent Neon design review must approve this document before implementation starts.

## Legacy anchors and current Odin contracts

Historical Rust references from `a5e62e1a` establish the command names, options, error exits and output shapes.

* `crates/core/noko-surface/src/catalog_rows.rs` binds `workflow.register` to `noko workflow register` with `--id`, `--overwrite` and `--output`, and binds `workflow.self-improve` to `noko workflow self-improve` with `--change-set-id`, `--expected-digest`, `--source-session-id`, `--proposal-id`, `--review-session-id`, `--yes`, `--dry-run` and `--reason`.
* `src/commands/workflow.rs` dispatches `register` and `self-improve` under `noko workflow`.
* `src/commands/workflow/register.rs` parses `<source>`, optional `--id`, `--overwrite` and `--output text|json`, rejects removed D39 flags (`--mutable`, `--workflow-definition-dir`, `--session-store`, `--exclude-mutable`), validates and admits the workflow into SQLite via `register_user_workflow`, and prints either `<id>` in text mode or a key-sorted JSON object containing `digest`, `id`, `revision` and `workflow_id`.
* `src/commands/workflow/self_improve.rs` and `crates/services/noko-server/src/workflow_ops/local_apply.rs` require `--source-session-id`, reject `--review-session-id` with exit 2, require mutually exclusive `--dry-run` or `--yes`, require `--change-set-id`, 64 lowercase hexadecimal `--expected-digest` and non-blank `--reason` when `--yes` is set, verify user ownership and admitted source-session evidence, preview without writing under `--dry-run`, apply under digest and base-revision fences under `--yes`, and print a key-sorted JSON outcome (`baseRevision`, `changeSetId`, `expectedDigest`, `operatorReason`, `proposalId`, `reason`, `replayed`, `sourceSessionId`, `status`).

Current Odin anchors at `87cbcbec` provide the host dispatch, durable Hako SQLite catalog and verified local session readers.

* `odin/cmd/noko/main.odin` routes `noko workflow <verb>` through `lifecycle_selected` and `lifecycle_main` in `odin/cmd/noko/lifecycle_darwin.odin`. `main.odin` stays untouched.
* `odin/cmd/noko/catalog_darwin.odin` provides host-configured private root verification (`catalog_read_root`, `catalog_close_root`, `catalog_project_directory`, `catalog_directory`) and `catalog_exit` / `hex_digest` helpers in `odin/cmd/noko/catalog_response.odin`.
* `odin/catalog/apply_darwin.odin`, `odin/catalog/detail_darwin.odin` and `odin/catalog/definition_darwin.odin` own Hako SQLite catalog admission (`catalog.apply` for `.Import` and `.Update`, `catalog.detail`, `catalog.read` for `.Lookup` receipt checks, `catalog.current_definition`, `catalog.preview_definition` and `catalog.edit_definition`). `odin/catalog/` stays untouched.
* `odin/runhost/session_read_darwin.odin` and `odin/runhost/root_result_darwin.odin` own verified local session receipt reads (`runhost.session_read`) and re-verified terminal root output extraction (`runhost.root_result_export`). `odin/runhost/` stays untouched.

## Scope and honest parity boundaries

Only these repository paths may change during implementation and verification.

* `docs/migration/noko-legacy-workflow-register.md`
* `odin/cmd/noko/lifecycle_darwin.odin` and `odin/cmd/noko/lifecycle_darwin_test.odin`
* `odin/cmd/noko/workflow_register_darwin.odin` and `odin/cmd/noko/workflow_register_darwin_test.odin`
* `odin/workflowregister/`
* `tests/workflow_register/`
* `mise.toml` (only adding `verify:workflow-register` and listing it in `tasks.test.depends`)

Honest boundaries against unavailable legacy Rust dependencies follow.

* Legacy Rust `noko/improve-workflow-context` and `noko/improve-workflow-apply` runtime plugins, `MutableRegistry`, and the Rust `definition_apply` table do not exist in the Odin base, and `odin/catalog/` and `odin/runhost/` are read-only in this task. We do not claim parity with those unavailable Rust runtime plugins.
* Instead, `noko workflow self-improve` reads confirmed terminal session evidence from the local `runhost` store (`runhost.session_read` plus `runhost.root_result_export`) and applies validated definition edits through the existing `odin/catalog` definition service (`catalog.current_definition`, `catalog.preview_definition`, `catalog.edit_definition`), which splices a root literal node text field under `flowplan` validation and Hako SQLite `BEGIN IMMEDIATE` durability.
* Legacy Rust `SqliteDefinitionStore` version backfill after `register` is unnecessary because `odin/catalog` already stores immutable history snapshots and revision sequences in the same Hako SQLite catalog database.
* Neither command opens live network endpoints, invokes external providers, spawns shell commands, reads user `~/.config` ambient paths, or touches Miko outside existing boundaries.

## Package architecture and ownership

The design separates pure parsing and state transitions from native host I/O.

1. `odin/workflowregister/` is a headless pure package with `core:*` imports only (`core:crypto/sha2`, `core:strings`, `core:unicode/utf8`). It forbids `odin/catalog`, `odin/runhost`, `odin/cmd`, `vendor/hako`, POSIX syscalls and transports.
   * All parsed string slices borrow `argv` or the caller's input buffer for the duration of the call. No heap allocations are required for parsing or decisions.
   * It owns CLI grammar parsing (`parse_register`, `parse_self_improve`), removed-flag rejection, canonical ID and 64-hex digest validation, deterministic SHA-256 derivation of `proposalId`, `changeSetId` and non-zero 16-byte `Request_ID` tokens, session evidence JSON envelope parsing, and the pure transition functions `decide_register` and `decide_self_improve`.
   * It hosts the Lean proof in `odin/workflowregister/proofs/WorkflowRegister.lean` and the Quint specification in `odin/workflowregister/model.qnt`.
2. `odin/cmd/noko/lifecycle_darwin.odin` extends `lifecycle_selected` and `lifecycle_main` for exact words `"register"` and `"self-improve"` only, forwarding to `workflow_register_main(args[1:])` and `workflow_self_improve_main(args[1:])` without modifying `main.odin` or changing any existing `activate`, `deactivate`, `consolidate` or `definition` path.
3. `odin/cmd/noko/workflow_register_darwin.odin` is the thin Darwin host adapter. It composes `odin/workflowregister`, `odin/workflowcopy`, `odin/catalog`, `odin/runhost`, `odin/flowrun` and `odin/pdfcli`. It owns all file descriptors, catalog owners and allocated byte slices, wiping and freeing every buffer (`mem.zero_slice` + `delete`) and closing every descriptor on every exit path.

## CLI contracts and host execution

### `noko workflow register`

Grammar and parsing rules follow.

```text
noko workflow register <SOURCE> [--id <ID>] [--overwrite] [--output text|json]
```

* Accept `--flag value` and `--flag=value` forms for value options. Reject duplicate flags, missing values, unknown flags, extra positional arguments and missing `<SOURCE>` with exit code `2`.
* Reject removed legacy flags `--mutable`, `--workflow-definition-dir`, `--session-store` and `--exclude-mutable` (both bare and `=` forms) with exit code `2` before reading any file or opening any store.
* Validate `--output` as strictly `"text"` (default) or `"json"`. Any other value exits `2`.
* Validate explicit `--id` against the catalog ID grammar (1 to 128 bytes, leading ASCII alphanumeric, remaining bytes `[A-Za-z0-9._-]`, no `".."`). Invalid `--id` exits `2`.

Host execution flow follows.

1. Ignore `SIGPIPE` via `flowrun.native_ignore_sigpipe()`. Parse `argv` with `workflowregister.parse_register`.
2. Read source bytes. If `<SOURCE>` is `"-"`, read bounded stdin up to `catalog.default_limits().max_item_bytes` (1 MiB) with explicit signed-length bounds checks and zero-progress / short-read guards. Otherwise open `NOKO_CATALOG_PROJECT` through `catalog_project_directory()` and read the relative path through `catalog.read_input_file` (regular file only, no symlink traversal, bounded to 1 MiB).
3. Determine the workflow ID and prepare candidate bytes. Extract the top-level string `"id"` (`source_id`) from the workflow JSON and require it to be a valid catalog ID. When `--id` is omitted, use `source_id` as the target ID and keep the unmodified source bytes. When `--id` is provided and differs from `source_id`, rewrite only the top-level `"id"` field in the candidate bytes using `workflowcopy.render(source_bytes, source_id, target_id, context.allocator)` and verify `workflowcopy.rename_is_confined(source_bytes, candidate_bytes, source_id, target_id)` before admission so `catalog.apply`'s `compile_candidate_inputs` check (`summary.id == item.id`) succeeds. If the source document has no valid top-level `"id"` or cannot be confined-rewritten (including missing, duplicate, malformed or legacy `"workflowId"` keys), fail closed with exit `1` without opening or writing the catalog.
4. Open the existing Hako SQLite catalog root via `catalog_read_root()` (`NOKO_CATALOG_CONFIG` and `NOKO_CATALOG_STORE`, or their `_FD` counterparts, verified owned mode `0700`) and `catalog.open(root, .Existing, context.allocator)`. Never auto-initialize a missing catalog.
5. Inspect the current workflow head with `catalog.detail(&owner, read_caller, id, {}, false, context.allocator)` using `Caller{principal = "local", read = true}`.
   * When `catalog.detail` returns `.Missing`, query `catalog.read(&owner, read_caller, Query{kind = .Versions, id = id, limit = 1}, context.allocator)` (releasing the reply on exit). Any read error fails closed via `catalog_exit`. If `reply.count > 0`, the workflow exists with a deleted head, so supply `exists = true` and `live = false` to `decide_register` so `.Deleted_Refused` fires with zero write attempt. If `reply.count == 0`, supply `exists = false` and `live = false`.
   * When `catalog.detail` returns `.None`, supply `exists = true`, `live = detail.kind != .Delete`, `user_owned = detail.current`, and `head_key = Snapshot{authority = detail.authority, id = id, sequence = detail.sequence}`.
   * Any other catalog error fails closed via `catalog_exit`.
6. Evaluate `workflowregister.decide_register`.
   * `.Duplicate_Refused`, `.Ownership_Conflict` and `.Deleted_Refused` write a clear error message to stderr and exit `1` without writing to SQLite.
   * `.Create` selects `catalog.Intent.Import` with zero `expected`.
   * `.Overwrite` selects `catalog.Intent.Update` with `expected = head_key`.
7. Derive a non-zero 16-byte `Request_ID` via SHA-256 over the authority, workflow ID, prior sequence, content digest and overwrite flag, and call `catalog.apply` with `Caller{principal = "local", author = true}` (author grant only) and reason `"workflow register"`. Concurrent duplicate or stale-head races fail closed under `catalog.apply`'s `BEGIN IMMEDIATE` transaction (`.Reserved` or `.Conflict`).
8. Read back the committed snapshot detail via `catalog.detail` to obtain the canonical 64-hex `revision` digest and integer `sequence`.
9. Render deterministic output.
   * Text mode writes `<id>\n`.
   * JSON mode writes key-sorted compact JSON `{"digest":"<hex64>","id":"<id>","revision":<seq>,"workflow_id":"<id>"}\n`.
10. Close the catalog owner cleanly and exit `0`.

### `noko workflow self-improve`

Grammar and parsing rules follow.

```text
noko workflow self-improve <WORKFLOW_REF> --source-session-id <SESSION_ID> (--dry-run | --yes) [--change-set-id <ID>] [--expected-digest <HEX64>] [--proposal-id <ID>] [--reason <TEXT>]
```

* Reject removed legacy flags (`--mutable`, `--workflow-definition-dir`, `--session-store`, `--exclude-mutable`) with exit `2`.
* Explicitly reject `--review-session-id` (with or without `=value`) with exit `2` and diagnostic stating that admitted source-session evidence replaces it.
* Require `<WORKFLOW_REF>` (valid catalog ID) and `--source-session-id` (canonical positive `u64` decimal string matching `runhost` run ID grammar, no leading zeros or sign).
* Require exactly one of `--dry-run` or `--yes`. Both set or neither set exits `2`.
* Whenever `--expected-digest` is present, require exactly 64 lowercase hexadecimal ASCII bytes (`0-9`, `a-f`), else exit `2`.
* When `--yes` is set, require non-empty `--change-set-id`, non-empty `--expected-digest` and non-blank `--reason` (after ASCII whitespace trim), else exit `2`.
* Whenever `--reason` is supplied (under `--yes` or `--dry-run`), validate that it is non-blank after ASCII whitespace trim, valid UTF-8, free of control characters (`< 32` or `127..=159`), and fits the combined catalog audit label budget `len(reason) + len(session_tag) <= 256` (`catalog.MAX_REASON_BYTES`, where `session_tag` is `"session:"` followed by `<SESSION_ID>`), else exit `2`. Under `--dry-run`, `--reason` may be omitted, leaving `operatorReason` as `null` in the JSON output.
* Reject duplicate flags, unknown flags, missing values and extra positionals with exit `2`.

Session evidence and host execution flow follow.

1. Ignore `SIGPIPE` and parse `argv` with `workflowregister.parse_self_improve`.
2. Resolve the private local session store directory from host environment variable `NOKO_SESSION_STORE` (absolute path, verified owned mode `0700` via `catalog_directory` and `runhost`'s `walk_root`, never a CLI flag). Missing or unsafe root fails closed with exit `1`.
3. Verify the source session via `runhost.session_read(session_root, source_session_id)`.
   * Require `reason == .None` and `receipt.terminal.cause == .Succeeded`. Missing, corrupt, non-terminal or failed sessions fail closed with exit `1` before opening the catalog for writes.
4. Extract confirmed session evidence via `runhost.root_result_export(session_root, source_session_id, capture_writer, &buf, context.allocator)`.
   * Require `.Written` with a bounded UTF-8 JSON evidence object containing `workflowId` (must equal `<WORKFLOW_REF>`), `baseDigest` (64 lowercase hex), `replacementText` (non-blank literal text within `flowplan.TEXT_EDIT_MAX_BYTES`), and optional `nodeId` (empty string or valid node ID). Reject malformed, oversized or mismatched evidence with exit `1`.
5. Compute deterministic evidence identifiers in `odin/workflowregister` using `core:crypto/sha2`.
   * `proposal_id` is `"prop-"` followed by the first 16 lowercase hex digits of `SHA-256("noko-self-improve-proposal-1" || session_id || receipt.chain || receipt.revision)`.
   * `change_set_id` is `"cs-"` followed by the first 32 lowercase hex digits of `SHA-256("noko-self-improve-cs-1" || session_id || proposal_id || evidence_sha256 || base_digest)`.
6. Open the existing Hako SQLite catalog root via `catalog_read_root()` and `catalog.open(root, .Existing, context.allocator)`.
7. Read workflow ownership, activation and head metadata via `catalog.detail` (`read = true`) and `catalog.current_definition` (`read = true, source = true`).
   * Require live user-owned active workflow (`detail.current && detail.active && detail.kind != .Delete`).
8. Check for prior durable settlement on retry. When `--yes` supplies a matching `change_set_id` and 64-hex `expected_digest`, derive `req_id = derive_self_improve_request_id(authority, workflow_id, change_set_id, expected_digest)` and query `catalog.read(&owner, read_caller, Query{kind = .Lookup, request = req_id}, allocator)`.
   * If found and the receipt's committed snapshot for `workflow_id` (loaded via `catalog.detail` with `source = true` at the receipt snapshot key) has source bytes whose SHA-256 equals `expected_digest`, mark `prior_settlement = .Applied` and set `derived_digest = expected_digest` (the verified settled snapshot digest). Skip Steps 9 and 10 and proceed directly to `decide_self_improve` in Step 11 (which still validates optional `--proposal-id`), so idempotent retries never call `catalog.preview_definition` and return `.Replayed_Applied` (`status = "applied"`, `replayed = true`) without writing.
9. When `prior_settlement == .None`, verify `hex_digest(detail.revision) == evidence.base_digest`. If the catalog head moved, set `base_revision_matches = false`, skip Step 10 (`catalog.preview_definition`), and proceed directly to `decide_self_improve` in Step 11 so it returns `.Definition_Conflict` (`status = "rejected"`, `reason = "definition_conflict"`, exit `1`, zero write).
10. Execute `catalog.preview_definition` only when `prior_settlement == .None` and `base_revision_matches` is true. Build `catalog.Definition_Request` (`action = .Update`, `id = workflow_id`, `version = current.version`, `revision = current.revision`, `node = evidence.node_id`, `text = evidence.replacement_text`, `reason = preview_reason`, `actor = "cli"`, `actor_kind = "self-improve"`, `evidence = session_tag`) and run read-only `catalog.preview_definition(&owner, edit_caller, def_req, allocator)` (`Caller{principal = "local", read = true, source = true, author = true}`).
    * Set `preview_reason` to the validated `--reason` when supplied, or to the non-blank preview-only literal `"self-improve dry-run"` when `--reason` is omitted under `--dry-run`, keeping `operatorReason` as `null` in the JSON output. Both `preview_reason` and `session_tag` satisfy `len(preview_reason) + len(session_tag) <= 256` (`catalog.MAX_REASON_BYTES`).
    * Compute `derived_digest = sha256_hex(preview.document)` (64 lowercase hex).
11. Evaluate `workflowregister.decide_self_improve` with all verified facts.
    * Under `--dry-run`, `decide_self_improve` returns `.Propose` (`mutates = false`). Emit sorted JSON with `status = "proposed"`, `changeSetId`, `expectedDigest = derived_digest`, `baseRevision = evidence.base_digest`, `proposalId`, `sourceSessionId`, `operatorReason` (`null` when `--reason` was omitted), `reason = null`, `replayed = false`, and exit `0`.
    * On `.Replayed_Applied` (`mutates = false`), emit sorted JSON with `status = "applied"`, `replayed = true`, `changeSetId`, `expectedDigest = derived_digest`, `baseRevision = evidence.base_digest`, `proposalId`, `sourceSessionId`, `operatorReason`, `reason = null`, and exit `0` with zero catalog write.
    * On `.Definition_Conflict` (`mutates = false`), emit sorted JSON with `status = "rejected"`, `reason = "definition_conflict"`, `replayed = false`, `changeSetId`, `expectedDigest`, `baseRevision = evidence.base_digest`, `proposalId`, `sourceSessionId`, `operatorReason`, and exit `1` with zero catalog write.
    * Under `--yes`, any other mismatch (`Change_Set_Mismatch`, `Proposal_Mismatch`, `Digest_Mismatch`, `Missing_Apply_Arguments`, `Session_Evidence_Missing`, `Workflow_Unavailable`) writes an error to stderr and exits `1` with zero catalog mutation.
    * Only when `decide_self_improve` returns `.Apply_Commit` (`mutates = true`), set `def_req.request = derive_self_improve_request_id(authority, workflow_id, change_set_id, derived_digest)` and call `catalog.edit_definition(&owner, edit_caller, def_req, allocator)`.
    * On `.Conflict` from a concurrent writer, report `status = "rejected"`, `reason = "definition_conflict"` and exit `1`.
    * On success, emit sorted JSON with `status = "applied"`, `replayed = edit_result.replayed`, `changeSetId`, `expectedDigest = derived_digest`, `baseRevision = evidence.base_digest`, `proposalId`, `sourceSessionId`, `operatorReason`, `reason = null`, and exit `0`.

## Formal verification and test obligations

### Lean proof (`odin/workflowregister/proofs/WorkflowRegister.lean`)

Model the abstract catalog workflow record and both `decide_register` and `decide_self_improve` transitions in Lean 4 without `sorry` or custom axioms, checked by `.raven/raven lean prove odin/workflowregister/proofs/WorkflowRegister.lean` and `#print axioms`.

1. **Dry-run immutability theorem** proves that whenever `mode = Mode.dryRun`, the transition returns `mutates = false` and leaves every field of the workflow state (`exists`, `live`, `userOwned`, `claimed`, `active`, `revision`, `digest`, `settled`) identical.
2. **Overwrite gating theorem** proves that `decide_register` on an existing workflow (`exists = true`) mutates state if and only if `overwrite = true ∧ userOwned = true ∧ live = true ∧ claimed = false`, and otherwise preserves the exact prior state.
3. **Digest-pinned apply theorem** proves that `decide_self_improve` with `mode = Mode.apply` mutates state only when `sessionConfirmed ∧ sessionSucceeded ∧ evidenceMatches ∧ changeSetMatches ∧ expectedDigest = derivedDigest ∧ reasonNonBlank ∧ baseRevisionMatches`, and on mutation sets `next.digest = expectedDigest` and `next.revision = prev.revision + 1`.

### Quint model and production replay (`odin/workflowregister/model.qnt`, `tests/workflow_register/replay/`)

* `odin/workflowregister/model.qnt` models registration, duplicate refusal, overwrite, ownership protection, dry-run proposal, missing-session refusal, digest-mismatch refusal, pinned apply, idempotent replay and base-revision conflict using domain-specific identifiers (avoiding Quint reserved or problematic names `head`, `next`, `item`, and avoiding `val` bindings after effects).
* Invariant `safe` verifies dry-run immutability, overwrite gating, digest-pinned apply and monotonic revision numbers across `.raven/raven quint check`, `quint test --match '_run$' --backend rust --seed=12345` and `quint run --invariant=safe --max-samples=1000 --max-steps=8 --seed=12345 --backend rust`.
* A separate consumer package `tests/workflow_register/replay/` imports only `odin/workflowregister` (verified via `deps.py`) and replays the deterministic Quint witnesses through the public Odin `decide_register` and `decide_self_improve` procedures, comparing outcome, mutation flag, revision and digest at every step.
* Four targeted failure controls (mutants) must diverge at the intended witness step when toggled in the replay harness.
  1. `allow_duplicate_without_overwrite` mutates on duplicate register when `overwrite = false`.
  2. `mutate_on_dry_run` mutates workflow revision or digest during `--dry-run`.
  3. `skip_digest_pin_check` commits apply when `expected_digest != derived_digest`.
  4. `skip_session_evidence_check` commits apply when `session_confirmed = false`.

### Native tests, CLI tests and mise gate (`tests/workflow_register/`, `mise.toml`)

* Run Odin unit tests for `odin/workflowregister`, `odin/cmd/noko/lifecycle_darwin_test.odin` and `odin/cmd/noko/workflow_register_darwin_test.odin` in both debug (`-o:none`) and optimized (`-o:speed`) modes with bad-memory-fatal and checked allocator assertions.
* Run real CLI integration tests in `tests/workflow_register/check.py` against both debug and optimized standalone `noko` binaries inside an isolated `run.XXXXXXXX` directory created beneath `python3 -B scripts/odin_paths.py` with private `HOME`, `TMPDIR`, `TMP` and `TEMP`.
  * Fresh `noko workflow register` in text and JSON output modes, plus `--id` override rewriting the root `"id"` via confined rename, verifying persisted catalog content via `noko workflow catalog show` and `export`.
  * Duplicate `noko workflow register` without `--overwrite` refused with exit `1` and unchanged catalog state, and deleted workflow ID refused with `.Deleted_Refused` and exit `1` without writing.
  * `noko workflow register --overwrite` accepted with exit `0`, revision incremented to `2` and updated digest persisted.
  * Removed legacy flags (`--mutable`, `--workflow-definition-dir`, `--session-store`, `--exclude-mutable`) rejected with exit `2` on both commands.
  * `noko workflow self-improve --dry-run` without `--reason` against a real succeeded `runhost` session returning `status = "proposed"`, `operatorReason = null`, `changeSetId` and 64-hex `expectedDigest`, with catalog bytes and revision unchanged.
  * `noko workflow self-improve --yes` with wrong `--expected-digest` refused with exit `1` and catalog unchanged.
  * `noko workflow self-improve --yes` with missing or failed session evidence refused with exit `1` and catalog unchanged.
  * `noko workflow self-improve` rejecting `--review-session-id`, `--dry-run --yes`, missing mode, missing `--change-set-id`, non-64-hex `--expected-digest`, blank `--reason` and oversized `--reason` exceeding the 256-byte combined audit label limit with exit `2`.
  * `noko workflow self-improve --yes` with matching pinned `--change-set-id`, `--expected-digest` and non-blank `--reason` succeeding with exit `0`, updating the catalog definition and persisting across reopen, followed by idempotent retry returning `replayed = true` without adding a new revision.
  * Stale base digest after an intervening catalog update refused with exit `1` and zero mutation.
* Add `[tasks."verify:workflow-register"]` in `mise.toml` (depending on `noko:raven`, `verify:packages`, `build:hako-sqlite`) executing `deps.py` boundary checks, Lean proof, Quint check/test/run, production replay with mutant controls, debug and speed checked unit tests, and `tests/workflow_register/check.py`. Add `"verify:workflow-register"` to `tasks.test.depends` while preserving all existing tasks.
