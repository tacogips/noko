# Caller-visible workflow descriptions

First design only. Require explicit approval from independent read-only design review before implementation. No checks have run.

## Checked contract

At Rust `a5e62e1`, workflow routing sends `inspect` and `usage` to the same parser and execution path. Only `status` allows a deactivated row. This covers `Cli.workflow.usage`, its full inspect alias and `Cli.workflow.status`. Leave registrations alone.

Add one early hook in `odin/cmd/noko/main.odin` before the durable branch. Keep every original line in order. Match only exact workflow verbs. For status scan the whole tail first. Reserve either `--store` or `--run-id`, including attached values, anywhere for runhost. Preserve bare status and durable help. Only a complete definition grammar can open catalog storage. Reject unknown, partial and mixed forms before lookup. Never retry a failed route through the other reader.

### Inspect route

`noko workflow inspect` already ships as a local file reader in `flowgraph`. That route keeps its meaning, output, errors and exit codes. A catalog ID such as `linear.json` can also name a file. Choose the route from argv tokens alone. Never probe the file system or the catalog to choose. Apply these rules in order to the tail after `inspect`.

1. Any `--file` or `--check-agent` token, bare or with an attached `=` value, keeps the whole tail on `flowgraph`.
2. Otherwise the description reader claims the tail only when it holds a definition option. These are `--scope`, `--working-dir`, `--host`, `--strict-host`, `--output`, `--structure`, `--executable` and `--node-patch`, bare or with an attached `=` value.
3. Every other tail stays on `flowgraph`. This includes bare `inspect`, any single operand, two operands, `-x`, `--`, `--help` and unknown flags.

The predicate is pure and lives in `odin/workflowdescription`. A declined tail falls through to the unchanged `flowgraph.process_main` branch. A claimed tail never returns there. A claimed tail with a grammar error exits 2 without opening storage. `workflow usage` has no file meaning, so the description reader claims every `usage` tail. `usage ID` is the default form of the alias. `inspect ID --scope auto` is its `inspect` spelling.

### Description grammar

* A claimed tail requires one exact catalog ID. Accept options around it. Reject paths, snapshots, invalid IDs, extra operands, missing values, unknown flags and removed `--workflow-definition-dir`, `--session-store`, `--mutable` and `--exclude-mutable`. Follow inspect.rs for repeated options. Validate each occurrence, retain the last value and make switches idempotent.
* All three take `--scope auto|user|project`, `--working-dir DIR`, `--host HOST`, `--strict-host` and `--output text|json|jsonl`. Only inspect and usage take `--structure`, `--executable` and `--node-patch JSON`. Default to auto and text.
* Resolve DIR against invocation cwd for caller visibility only. An absolute DIR replaces cwd. Never change the process directory, configured catalog or principal. Per workflows/types.rs an unscoped mutable user row matches only omitted scope or auto. Explicit user selects user packages. Project packages also require an exact caller project store root match under auto or project. Neither explicit scope can expose a local mutable row. Do not reuse the activation command's scope rule.

## Authority and ownership

Keep parsing and the pure read decision in a small `odin/workflowdescription` package. Expose only request, decision and projection operations needed by the host and external consumers. Keep SQL, environment, CLI transport, providers and test code out. Flowplan owns admitted source syntax. Reuse its validation and keep token helpers private. Catalog owns durable admission, integrity, activation and handles.

Compose in cmd/noko using `catalog_read_root`, private configured descriptors and `catalog.open` in Existing mode. Bind the trusted local owner at the host. Require read and source for the internal authored validation on every route. Never accept a principal, root or rights from the request. Check rights and scope before revealing existence. A nonempty principal alone proves no ownership.

Call `catalog.detail_inputs` once with the exact ID, zero Snapshot, source enabled and empty inputs.

`detail_inputs` must validate the store inside its own read transaction. Add `check_layout(o.db, o.root.authority)` in `odin/catalog/detail_darwin.odin` after `BEGIN` and before the first `query_head` or snapshot load. Return its error unchanged, so an unrecognized or damaged layout is `.Corrupt`. Keep the current authorization and argument checks ahead of the transaction. Keep rollback and quarantine behavior. `catalog.open` already runs the same check, but in an earlier transaction. `query_head` alone reports active when both `activation_format` and `activation` are absent and never reads the marker row. Trust its activation bit and legacy default only after this check. `show` and `export` share this procedure and gain the same refusal. Healthy stores behave as before and existing catalog tests stay unchanged.

After that call require the bound authority, matching record and authored IDs, live user-owned current head and valid content. Use Detail.current and Detail.active from that same transaction. Reject delete, history, foreign ownership and integrity errors. Only the recognized legacy layout supplies its defined active default. Never infer activation from query failure. Do not select a launch plan, write, initialize, migrate, repair or fall back to files.

Borrow argv and source only within their owners' lifetimes. Clone payloads into bounded request storage. Check length arithmetic in int before unsigned conversion. Buffer the complete report with the caller allocator. Check rollback and owner close before publishing. Defer release_detail, root close and cleanup of all owned buffers on every path. Propagate allocation, cancellation, close and output errors. No success after uncertain cleanup.

## Projection and failures

Validate authored content and object payloads with valid node IDs even for status. Use decoded authored nodes in source order. For local inline nodes index their authored payload fields by decoded ID, excluding the identity field. Keep kind and operands intact. Preserve step attributes, array order, expressions and nested values. Never substitute the lowered graph, resolved inputs or raw source text. Apply authored.rs field names, defaults and omission rules where represented. Flatten node kind fields and keep registry kind spelling. Reject ambiguous decoded keys and invalid references.

1. Decode patches as a map of node IDs to strict objects. Accept only `executionBackend`, `agentSandbox`, `sandbox`, `model` and `effort`. Check historical enums, aliases and sandbox rules. Reject null fields and trim models before rejecting blanks. Apply atomically to cloned object payloads. Reject unknown nodes and changes to a frozen model. A non-CLI backend clears agentSandbox unless supplied. Preserve untouched fields and the original workflow.
2. Materialize for host checks or executable validation. With neither host nor strict, skip inventory. For local, localhost or strict alone check required environment names against presence only. Other hosts have unavailable inventory. Warn on stderr for missing names or unavailable inventory and fail under strict. Never contact a host. Executable additionally requires real offline executable validation of the materialized definition and effective payloads against trusted capabilities. Never run nodes or accept an unchecked patch.
3. Status emits exactly `id`, `name` equal to record ID, boolean `active`, numeric `revision` from head sequence, `digest` from hex Detail.revision, `sourceKind`, `sourceScope` and `sourcePackage`. Map only a verified mutable user head to `user` and two JSON nulls. Never use the instance digest or commit counter.
4. Structure emits only `id`, `nodes` and `steps` with absent steps null. It wins after patch and policy checks. Otherwise any supplied patch, even `{}`, emits `workflow` and `nodePayloads`. Without a patch emit the authored workflow alone. Recursively sort object keys by decoded UTF-8 bytes. Escape JSON correctly. Text uses two-space pretty JSON. JSON and JSONL use one compact line. End each report with one newline.

Return 0 on success, 2 for grammar or patch decoding errors and 1 for lookup, patch application, validation or operational failure. Keep stdout empty on refusal. Use bounded stderr without source, payload values, environment values, SQL or private paths. Hidden, wrong-scope and missing targets share one result. Report inactivity only after authorization.

### Gap ledger

Bare `inspect ID` cannot mean a catalog read because the shipped CLI already reads that operand as a file. It stays on `flowgraph`. With no such file it fails with `noko: workflow: io` and exit 1. With such a file it previews that file. Use `usage ID` or `inspect ID --scope auto` for the historical read. Test both the file and missing-file cases.

The current catalog admits local v1 and plan 1 sources. It lacks package provenance, project shadowing, separate Rust revision assets and installed plugin inventory. Refuse those dependencies, unavailable required bindings and any sandbox or patched executable combination without an equivalent validator. Never invent a payload for a reference or report validation based on the unpatched plan. Record each remaining unsupported combination and its refusal test here before acceptance. Keep these gaps open.

### Implemented refusals

These are the unsupported combinations after implementation. Each one has a refusal or boundary test.

| Combination | Result | Test |
| --- | --- | --- |
| Any `sandbox` patch field | Exit 1, `sandbox patches are unsupported`. The historical sandbox validator has no equivalent here | `refusals_follow_the_guard_order` and `check.py` |
| `--executable` with any set patch field | Exit 1, `executable validation of a patch is unsupported` | same |
| `--executable` with an agent node | Exit 1, `definition is not executable offline`. This reader trusts no agent driver | same |
| Explicit `--scope user` or `project` | Exit 1, `not found` | same |
| Remote host under `--strict-host` | Exit 1, `host inventory unavailable` | same |
| Source with required bindings or dependencies | Refused by the catalog load with its error name | existing catalog input tests only |

A frozen model cannot be authored in an admitted source. The refusal is tested on payload objects only. Admitted sources declare no environment names, so the local inventory never reports a missing name through the CLI. `--working-dir` is accepted and cannot change the result because no project package exists. Payloads index root inline nodes. A patch for a node declared only in `bases` is refused as unknown. Opening empty catalog directories may create the existing lock files. It initializes no database or authority.

## Acceptance after approval

* In `tests/workflow_description` build the actual pinned non-probe CLI in checked debug and `-o:speed` with established ODIN flags. Use independent subprocesses for catalog init, prepare through import, reads, update, deactivate, reactivate, delete and restore. Exercise two IDs and distinct private authorities with the same ID. Reopen between steps. Compare status with independent head, history and show evidence. Toggle without revision or digest drift. Require inactive status false and both aliases denied in their catalog forms. Require missing after tombstone and restored bytes and actual bit after restore.
* Prove route coexistence with both binaries. In one fixture cwd hold a file and a catalog entry that share the name `linear.json` with different topology. Require `inspect linear.json`, `inspect --file linear.json` and `inspect --check-agent --file linear.json` to return the file results. Require `inspect linear.json --scope auto` and `usage linear.json` to return the same catalog bytes. Require the same file results with the catalog absent and zero catalog opens. Pin exact bytes and exit codes for a missing path and for the `flowgraph` usage forms. Require a claimed grammar error to exit 2 with no open. Require `inspect --file F --output json` to stay a `flowgraph` usage error. Keep `test:flowgraph`, `test:planhost` and `verify:discovery` unchanged.
* Test the in-transaction layout check in the catalog package. Open a healthy owner first, then damage the store through that connection. Cover a dropped `activation_format` table over an inactive `heads.active` value, a deleted marker row and a foreign marker authority. Require `.Corrupt` from `detail_inputs`, then restore and require success. Removing the added check must make these cases fail. Also require the CLI to refuse the same damage at open.
* Reproduce the historical registered fixture read, copied ID, unchanged stored content after file edits, remote warning versus strict failure and delete then inspect failure using admitted equivalents. Compare exact bytes for both aliases in their catalog forms, status, every format, structure plus patch, empty and multi-node patches, nested escaped data and reordered keys. Vary IDs, text, sequence and digest to catch constants. Test executable success and failure, local inventory, relative and absolute working directories, both explicit scopes, missing rights and foreign roots.
* Exercise a real durable run and status with catalog unavailable. Exercise definition status without a run store. Probe reversed, truncated, attached, mixed and invalid durable arguments with a valid catalog decoy. Assert zero catalog opens on syntax or durable paths. Cover invalid references, bad output, null, unknown, frozen and partially valid patches, malformed source, mismatched digest and damaged activation. Restore each damaged fixture and require success. Compare directory entries, file contents and logical tables before and after successful and refused reads. Prove absent storage stays absent. Check both streams for private sentinels.
* Compile an independent Odin importer. Test denied grants, failed allocation, release and borrowed lifetimes with memory checks. Require private helper access to fail for the intended reason. Compare pinned deps.py source lists before and after and check final links. Keep Hako SQLite, no Turso, unchanged pins and Sonnet 5.6.
* Prove in runnable Lean 4.36 with warnings fatal that success is equivalent to authorized read and source, equal authority and IDs, matching scope, live current user head, valid data and policies, and active or status. Prove status preserves the stored bit, sequence and digest and every decision leaves state unchanged. Use the same equality and guard precedence as production. Include positive and negative evaluations and audit axioms. No placeholders. This covers pure comparisons only.
* Model two callers and IDs in Quint with prepare, publish, update, toggle, delete, restore, corruption and reads. Record init and every input, operation and outcome. Witness active alias parity, inactive status, masked denials, patch failure and recovery deterministically. Replay inputs alone through public production decisions from a separate importer. Compare refusal class, projection, bit, revision, digest and unchanged state at every step. Demand specific divergences for bypassed scope or rights, inverted active, stale digest, swapped shape and read mutation. Restore originals and replay cleanly. Retain seeds and minimize real failures under tests.

## Integration handoff

Add only `verify:workflow-description` once to the test dependencies. Preserve old task bodies and order, incoming gates, proofs, gitlinks, operator registrations, catalog help and its exact check.py fixture. Use pinned mise tools and fail closed on missing prerequisites. Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Use `mktemp -d "$root/run.XXXXXXXX"` for private temporary variables. Separate owned Raven build, trace and fixture directories under `.raven`. Confine synthetic HOME, XDG, databases and cwd there. Clean only owned scratch. Use bounded foreground processes. No live services, credentials, providers, real workspaces or UI.

Verification owns diff checks, CLI vet, the supplied joint manifest and proof audit and the serial scoped gate below. Record complete log paths and final exit codes. Incomplete evidence stays open. The coordinator runs `mise run test` on integrated sources.

```sh
mise run --jobs 1 verify:workflow-description ::: verify:catalog-lifecycle ::: verify:workflow-activation ::: verify:workflow-consolidation ::: verify:definition-edits ::: verify:catalog-admission ::: test:catalog
```
