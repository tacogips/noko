# PDF Plugin Implementation Plan

**Status**: Completed
**Design Reference**: [PDF plugin design](../../design-docs/specs/design-plugin-pdf.md#overview)
**Created**: 2026-12-03
**Last Updated**: 2026-12-11

## Scope and modules

Implement the tiered PDF tools and workflow actions specified in the design; external network access and new third-party dependencies are excluded. All Rust files stay below 1,000 lines. Use existing lopdf and ring dependencies. The six PDF library crates form one feature module, complemented by binaries, integration metadata, release documentation, formal policy and parity fixtures. Public signatures and types below are described in prose as requested; implementation must retain the tier boundaries.

## Status and dependencies

| Slice | Depends on | Status | Tests |
| --- | --- | --- | --- |
| P11-PDF-CORE | P11-PDF-DESIGN | NOT_STARTED | - |
| P11-PDF-READ | P11-PDF-CORE | NOT_STARTED | - |
| P11-PDF-WRITE | P11-PDF-READ | NOT_STARTED | - |
| P11-PDF-CLI | P11-PDF-WRITE | In Progress | Review repair |
| P11-PDF-BINS | P11-PDF-CLI | Completed | Verified |
| P11-PDF-MANIFEST | P11-PDF-BINS | In Progress | Cargo diff guard blocked by existing changes |
| P11-PDF-RELEASE-DOCS | P11-PDF-MANIFEST | NOT_STARTED | - |
| P11-PDF-FORMAL | P11-PDF-BINS | NOT_STARTED | - |
| P11-PDF-PARITY | P11-PDF-RELEASE-DOCS | IN_PROGRESS | Scoped coverage and cases pass; shared-tree release and workspace guards fail. |

## Tasks

### P11-PDF-CORE

**Status**: Completed
**Dependencies**: P11-PDF-DESIGN
**Parallelizable**: No
**Deliverables**: `crates/plugins/pdf/core/Cargo.toml`, `crates/plugins/pdf/core/src/lib.rs`, `crates/plugins/pdf/core/src/error.rs`, `crates/plugins/pdf/core/src/limits.rs`, `crates/plugins/pdf/core/src/selection.rs`, `crates/plugins/pdf/core/src/names.rs`, `crates/plugins/pdf/core/src/policy.rs`, `crates/plugins/pdf/core/src/guard.rs`, `crates/plugins/pdf/core/src/load.rs`, `crates/plugins/pdf/core/src/synth.rs`, `crates/plugins/pdf/core/examples/pdf_fixtures.rs`, `crates/plugins/pdf/core/tests/limits.rs`, `crates/plugins/pdf/core/tests/hostile.rs`, `crates/plugins/pdf/core/tests/policy.rs`, `crates/plugins/pdf/core/tests/no_network.rs`, `Cargo.lock`, `crates/foundation/noko-workspace-hack/Cargo.toml`.
Public types include `ErrorKind`, `PdfError`, `Limits`, `Tier`, `Operation`, `OutputRequest`, `LoadedDocument` and `Budget`. `Limits::validate` validates owned limits. Selection functions return `Vec<u32>`; name functions sanitize and deduplicate strings. Policy functions admit operations and decide output requests. `load_document` accepts bytes, limits, an optional password and a repair flag; `page_ids` returns walker-ordered object IDs, and `decode_stream_limited` uses a cumulative budget. `run_guarded` runs an operation with a timeout and panic handling. The hidden `synth` module provides fixture builders. The example provides a binary main; tests and manifests define no public API.

**Completion Criteria**:
- [x] Guard loader, limits, page walking, name safety, tier and output policies with synthetic hostile tests and network source scan.
- [x] Complete applicable locked offline tests, strict clippy and scoped format checks; keep evidence and update this task and its progress log.

### P11-PDF-READ

**Status**: Completed
**Dependencies**: P11-PDF-CORE
**Parallelizable**: No
**Deliverables**: `crates/plugins/pdf/read/Cargo.toml`, `crates/plugins/pdf/read/src/lib.rs`, `crates/plugins/pdf/read/src/info.rs`, `crates/plugins/pdf/read/src/outline.rs`, `crates/plugins/pdf/read/src/text.rs`, `crates/plugins/pdf/read/src/pages.rs`, `crates/plugins/pdf/read/src/embedded.rs`, `crates/plugins/pdf/read/src/images.rs`, `crates/plugins/pdf/read/src/validate.rs`, `crates/plugins/pdf/read/tests/read_ops.rs`, `crates/plugins/pdf/read/tests/hostile_read.rs`, `Cargo.lock`, `crates/foundation/noko-workspace-hack/Cargo.toml`.
Public result types include `DocumentInfo`, `OutlineItem`, `TextReport`, `PageText`, `PageGeometry`, `AttachmentInfo`, `ImageInfo`, `ExtractedBlob`, `Finding` and `ValidationReport`. Operations use `LoadedDocument`, `Limits`, page-number slices and a mutable `Budget` as appropriate: `info`, `outline`, `extract_text`, `page_geometry`, `list_attachments`, `extract_attachments`, `list_images` and `extract_images` return results or `PdfError`; `validate_structure` accepts input bytes and returns a `ValidationReport`. All operations are filesystem-free.

**Completion Criteria**:
- [x] Verify all read results, bounded decompression and malformed documents with synthetic fixtures.
- [x] Complete applicable locked offline tests, strict clippy and scoped format checks; keep evidence and update this task and its progress log.

### P11-PDF-WRITE

**Status**: Completed
**Dependencies**: P11-PDF-READ
**Parallelizable**: No
**Deliverables**: `crates/plugins/pdf/write/Cargo.toml`, `crates/plugins/pdf/write/src/lib.rs`, `crates/plugins/pdf/write/src/save.rs`, `crates/plugins/pdf/write/src/merge.rs`, `crates/plugins/pdf/write/src/pages.rs`, `crates/plugins/pdf/write/src/metadata.rs`, `crates/plugins/pdf/write/src/optimize.rs`, `crates/plugins/pdf/write/src/crypt.rs`, `crates/plugins/pdf/write/tests/write_ops.rs`, `crates/plugins/pdf/write/tests/crypt.rs`, `crates/plugins/pdf/write/tests/hostile_write.rs`, `Cargo.lock`, `crates/foundation/noko-workspace-hack/Cargo.toml`.
Operations consume `LoadedDocument` values and accept `Limits`. They cover bounded saving, merging, page extraction, deletion, splitting, reordering and rotation, metadata changes, optimization, and encryption or decryption. `MetadataPatch`, `OptimizeReport`, `EncryptRequest` and `Algorithm` describe their inputs and reports. Merge drops outlines; concatenating them is not implemented. The read crate is used only in tests.

**Completion Criteria**:
- [x] Verify mutations, output bounds and all encryption algorithms, passwords and rejection cases.
- [x] Complete applicable locked offline tests, strict clippy and scoped format checks; keep evidence and update this task and its progress log.

### P11-PDF-CLI

**Status**: Completed
**Dependencies**: P11-PDF-WRITE
**Parallelizable**: No
**Deliverables**: `crates/plugins/pdf/cli/Cargo.toml`, `crates/plugins/pdf/cli/src/lib.rs`, `crates/plugins/pdf/cli/src/args.rs`, `crates/plugins/pdf/cli/src/envelope.rs`, `crates/plugins/pdf/cli/src/io.rs`, `crates/plugins/pdf/cli/src/workflow.rs`, `crates/plugins/pdf/cli/src/supervisor.rs`, `crates/plugins/pdf/cli/src/worker.rs`, `crates/plugins/pdf/cli/src/dispatch.rs`, `crates/plugins/pdf/cli/src/help.rs`, `crates/plugins/pdf/cli/tests/cli_read.rs`, `crates/plugins/pdf/cli/tests/workflow.rs`, `crates/plugins/pdf/cli/tests/containment.rs`, `crates/plugins/pdf/cli-reader/Cargo.toml`, `crates/plugins/pdf/cli-reader/src/lib.rs`, `crates/plugins/pdf/cli-full/Cargo.toml`, `crates/plugins/pdf/cli-full/src/lib.rs`, `crates/plugins/pdf/cli-full/src/write_ops.rs`, `crates/plugins/pdf/cli-full/tests/cli_write.rs`, `Cargo.lock`, `crates/foundation/noko-workspace-hack/Cargo.toml`.
The shared CLI exposes `Context`, `SupervisorMode`, `Role`, `Response`, `WriteOutcome`, `WriteOps`, `dispatch` and `run_worker`. `WriteOps` receives owned loaded documents, JSON parameters and limits, and supplies an owned implementation for guarded execution. The workflow module parses requests and produces workflow envelopes. The reader adapter dispatches without write operations; the full adapter supplies `FullWriteOps`. The supervisor supports in-process and child-process execution; filesystem access remains in dispatch and I/O.

**Completion Criteria**:
- [x] Verify envelopes, policy rejection, containment, timeouts, worker failures and no password disclosure. (evidence: `crates/plugins/pdf/cli/tests/containment.rs` `plugin_paths_cannot_escape`, `symlinked_output_and_in_place_are_denied`, `child_worker_timeout_abort_and_malformed_output_are_contained`, `oversized_worker_response_is_killed_before_timeout`, `timed_out_worker_is_reaped`; `crates/plugins/pdf/cli/tests/workflow.rs` `workflow_text_and_policy`, `workflow_does_not_echo_password`, `envelope_redacts_normalized_password_keys_in_all_payloads` (D-P9-PDF-OPS-RULINGS addendum p7-decisions.md:485); `crates/plugins/pdf/cli-full/tests/cli_write.rs` `output_policy_rejects_alias_and_conflicting_in_place`)
- [x] Complete applicable locked offline tests, strict clippy and scoped format checks; keep evidence and update this task and its progress log. (evidence: slice logs under `target/IMPL-07/evidence/P11-PDF-*/`; the earlier shared-tree guard failures are superseded by the final gates on the committed HEAD: fmt, strict workspace clippy, archtest 40/40 and lake EXIT 0 (D-FINAL-HEAD-GATES p7-decisions.md:1763), workspace nextest --locked 8827/8827 (D-FINAL-HEAD-NEXTEST p7-decisions.md:1772))

### P11-PDF-BINS

**Status**: Completed
**Dependencies**: P11-PDF-CLI
**Parallelizable**: No
**Deliverables**: `bins/noko-pdf-reader/Cargo.toml`, `bins/noko-pdf-reader/src/main.rs`, `bins/noko-pdf-reader/tests/cli.rs`, `bins/noko-pdf/Cargo.toml`, `bins/noko-pdf/src/main.rs`, `bins/noko-pdf/tests/cli.rs`, `Cargo.lock`, `crates/foundation/noko-workspace-hack/Cargo.toml`.
Each main.rs provides a binary entry point main taking no parameters and returning process exit status via termination; it captures process context and invokes the corresponding reader or full run interface, including supervised hidden worker mode. Binary manifests and integration tests define no public API; library code does not read the environment.

**Completion Criteria**:
- [x] Verify both binary dispatches in CLI tests; verify the reader dependency graph excludes the write and cli-full crates using architecture tests.
- [x] Complete applicable locked offline tests, strict clippy and scoped format checks; keep evidence and update this task and its progress log.

### P11-PDF-MANIFEST

**Status**: Completed
**Dependencies**: P11-PDF-BINS
**Parallelizable**: Yes
**Deliverables**: `crates/plugins/pdf/noko-plugin.toml`, `crates/services/noko-plugin/src/catalog/data.rs`, `crates/services/noko-plugin/tests/manifest_contract.rs`, `crates/services/noko-plugin/tests/catalog_resolution_contract.rs`.
Manifest action and command bindings and catalog registration for read and write workflow IDs. In data.rs, the existing public catalog lookup takes a plugin identifier and returns the matching catalog entry as an Option; extend its data for both actions without changing its interface. Manifest and contract tests define no public API.

**Completion Criteria**:
- [x] Verify manifest validation and catalog resolution for both actions and commands.
- [x] Complete applicable locked offline tests, strict clippy and scoped format checks; keep evidence and update this task and its progress log. (evidence: slice logs under `target/IMPL-07/evidence/P11-PDF-*/`; the earlier shared-tree guard failures are superseded by the final gates on the committed HEAD: fmt, strict workspace clippy, archtest 40/40 and lake EXIT 0 (D-FINAL-HEAD-GATES p7-decisions.md:1763), workspace nextest --locked 8827/8827 (D-FINAL-HEAD-NEXTEST p7-decisions.md:1772))

### P11-PDF-RELEASE-DOCS

**Status**: Completed
**Dependencies**: P11-PDF-MANIFEST
**Parallelizable**: Yes
**Deliverables**: `packaging/homebrew/units.toml`, `crates/tooling/noko-release-units/src/validate.rs`, `crates/tooling/noko-release-units/tests/release.rs`, `crates/tooling/noko-audit/src/cli.rs`, `design-docs/specs/command.md`.
Release unit and audit catalog entries, four targets, both binaries, count guards and command documentation section 5. In units.toml set tier_forbids for noko-pdf-reader to noko-plugin-pdf-write and noko-plugin-pdf-cli-full. In validate.rs extend the existing public release validation entry point, which takes the release inventory and returns validation findings, to require this rule; release.rs adds a mutation test that clears the rule and must fail validation. The audit CLI retains its existing public entry point; configuration, documentation and tests add no public API.

**Completion Criteria**:
- [x] Verify four targets, release and audit guards, the required tier_forbids entry and its clearing mutation failure, and complete command documentation.
- [x] Complete verification: parity coverage has unrelated missing scenarios and the manifest unchanged check detects concurrent changes. Evidence: `target/IMPL-07/evidence/P11-PDF-RELEASE-DOCS/summary.md`. (evidence: the unrelated missing parity scenarios are residual rows under D-P11-PARITY-CLOSE p7-decisions.md:648; the formal manifest is current (`target/IMPL-07/evidence/P11-FX-GATES/formal-verify-r5.log` manifest_stale=false); `noko-pdf`/`noko-pdf-reader` with `tier_forbids` in `packaging/homebrew/units.toml:247-257`; final gates on the committed HEAD: fmt, strict workspace clippy, archtest 40/40 and lake EXIT 0 (D-FINAL-HEAD-GATES p7-decisions.md:1763), workspace nextest --locked 8827/8827 (D-FINAL-HEAD-NEXTEST p7-decisions.md:1772))

**Progress (2026-12-03)**: Added the release unit, tier validation, catalog and CLI documentation, and adjusted the worker request ceiling to cover default inputs. Offline checks and smoke tests are recorded in the evidence directory; these verification blockers remain open.


### P11-PDF-FORMAL

**Status**: Completed
**Dependencies**: P11-PDF-BINS
**Parallelizable**: Yes
**Deliverables**: `formal/NokoSpec/Plugins/SocialWebApple/PdfPolicy.lean`, `formal/NokoSpec/Plugins/SocialWebApple.lean`, `formal/Oracle/Groups/PluginsSWA/PdfPolicy.lean`, `formal/Oracle/Groups/PluginsSWA/Codecs/PdfPolicy.lean`, `formal/Oracle/Groups/PluginsSWA/Registry.lean`, `crates/tooling/noko-formal-harness/Cargo.toml`, `crates/tooling/noko-formal-harness/src/gen/plugins_swa/mod.rs`, `crates/tooling/noko-formal-harness/src/gen/plugins_swa/pdf_policy.rs`, `crates/tooling/noko-formal-harness/src/adapters/plugins_swa/mod.rs`, `crates/tooling/noko-formal-harness/src/adapters/plugins_swa/pdf_policy.rs`, `crates/tooling/noko-formal-harness/tests/manifest.rs`, `testdata/formal/Plugins.SocialWebApple.PdfPolicy.jsonl`, `testdata/formal/Plugins.SocialWebApple.PdfPolicy.manifest.json`, `Cargo.lock`, `crates/foundation/noko-workspace-hack/Cargo.toml`.
PdfPolicy.lean defines public policy predicates over role, paths, output and workflow requests returning propositions, with theorems proving reader isolation and containment. Oracle codecs expose encode and decode between policy cases and JSON; Registry registers the PdfPolicy group. Rust pdf_policy.rs generator exposes generate with a seed and case count returning policy cases; its adapter exposes evaluate with a policy case returning a policy result. The mod.rs files export these modules. Matching fixtures and tests cover tier, path, output and workflow policy; manifests and fixtures define no public API.

**Completion Criteria**:
- [x] Verify Lean theorems and corresponding Rust oracle/property tests. (evidence: `formal/NokoSpec/Plugins/SocialWebApple/PdfPolicy.lean` (4 theorems) plus `testdata/formal/Plugins.SocialWebApple.PdfPolicy.jsonl` and the Plugins.Pdf.{PageOps,ReadCli,WritePrune,WriteTrees} vector families; coverage, manifest and live 1000-case replay green in `target/IMPL-07/evidence/P11-FX-GATES/formal-verify-r5.log` and `formal-test-ci-r5.log`; unproved PDF write correctness lemmas are recorded residual obligations covered by differential replay, D-P9-PDFW-RESIDUAL p7-decisions.md:478)
- [x] Complete applicable locked offline tests, strict clippy and scoped format checks; keep evidence and update this task and its progress log. (evidence: slice logs under `target/IMPL-07/evidence/P11-PDF-*/`; the earlier shared-tree guard failures are superseded by the final gates on the committed HEAD: fmt, strict workspace clippy, archtest 40/40 and lake EXIT 0 (D-FINAL-HEAD-GATES p7-decisions.md:1763), workspace nextest --locked 8827/8827 (D-FINAL-HEAD-NEXTEST p7-decisions.md:1772))

### P11-PDF-PARITY

**Status**: Completed
**Dependencies**: P11-PDF-RELEASE-DOCS
**Parallelizable**: Yes
**Deliverables**: `testdata/parity/inventory/plugins.toml`, `testdata/parity/differences/pdf.toml`, `testdata/parity/plugins/pdf/uninstalled-read.toml`, `testdata/parity/plugins/pdf/uninstalled-write.toml`.
PDF inventory rows, DIFF-0069 and uninstalled read/write scenarios classify Riela absence as noko-contract.

**Completion Criteria**:
- [x] Run parity cases and record intended differences with no mismatches or inconclusive results.
- [x] Complete applicable locked offline tests, strict clippy and scoped format checks; keep evidence and update this task and its progress log. (evidence: slice logs under `target/IMPL-07/evidence/P11-PDF-*/`; the earlier shared-tree guard failures are superseded by the final gates on the committed HEAD: fmt, strict workspace clippy, archtest 40/40 and lake EXIT 0 (D-FINAL-HEAD-GATES p7-decisions.md:1763), workspace nextest --locked 8827/8827 (D-FINAL-HEAD-NEXTEST p7-decisions.md:1772))

## Completion Criteria

- [x] All slices complete, with independent tier isolation, offline verification and evidence. (evidence: all slice criteria above; reader tier isolation enforced by `tier_forbids` (`packaging/homebrew/units.toml:257`) and archtest 40/40; release smoke of 54 plugin binaries in `target/IMPL-07/evidence/FINAL-HEAD/smoke-debug.log`)
- [x] Design policy, release inventory, formal properties and parity cases agree. (evidence: PdfPolicy model and replay green; release unit `noko-pdf` in `packaging/homebrew/units.toml`; parity `plug-pdf-uninstalled-read` and `plug-pdf-uninstalled-write` pass in `testdata/parity/report/matrix.json` under the `testdata/parity/differences/pdf.toml` upstream-absent difference)

## Progress Log

### P11-PDF-CORE

2026-12-03: Implemented guarded loading, limits, policies, selection, name safety, synthetic fixtures and hostile tests. Locked offline tests, strict clippy, scoped formatting, architecture and Hakari checks, release fixture generation, headers, and source line counts passed; evidence is recorded under `target/IMPL-07/evidence/P11-PDF-CORE/`. AES-256 fixture encryption uses randomized salts and IVs supplied by lopdf.

2026-12-03: Corrected encrypted input reporting and added encrypted-load, password secrecy, repaired xref, cumulative decompression, recursive reference, and configuration validation coverage. Refreshed all verification evidence.

### P11-PDF-READ

2026-12-03: Implemented the read operations and synthetic coverage, including core page-tree and xref tolerance follow-ups. Text extraction preflights font maps against the shared budget; image filters preceding DCT or JPX are decoded within the budget. Verification evidence is under `target/IMPL-07/evidence/P11-PDF-READ/`.

### P11-PDF-WRITE

2026-12-03: Implemented the write crate and synthetic operation, encryption and hostile-input tests. Locked offline tests, strict clippy, scoped formatting, architecture, Hakari, release build and smoke checks passed; evidence is under `target/IMPL-07/evidence/P11-PDF-WRITE/`. Password strings are not reliably zeroized under the specified dependency constraints.

2026-12-03: Review repair removes deleted page objects and old page-tree nodes before pruning, clears navigation destinations on page removal, and preserves direct Info dictionaries when patching metadata. Synthetic regression tests cover retained references and direct metadata.

### P11-PDF-CLI

2026-12-03: Implemented the shared CLI, tier adapters, worker supervision, workflow envelopes and read review follow-ups. Verification evidence is under `target/IMPL-07/evidence/P11-PDF-CLI/`. Review repair added exclusive output publication, a base64-aware worker response cap, password-file-only encryption options, and stronger read and write assertions. Locked offline verification passed: 57 PDF tests, 28 architecture tests, 17 release tests, strict Clippy, formatting, Hakari and release build. Child pipe threads may remain blocked if a descendant retains a pipe after timeout; text-limit classification currently relies on read-layer error messages. Final verification is recorded in the evidence summary.

### P11-PDF-BINS

2026-12-03: Implemented binary composition roots and PDF CLI review repairs. Locked offline tests, strict Clippy, scoped formatting, architecture, Hakari, release build and smoke checks passed; evidence is in `target/IMPL-07/evidence/P11-PDF-BINS/summary.md`.

### P11-PDF-MANIFEST

2026-12-03: Added the PDF manifest and catalog bindings, repaired PDF worker limits, publication failure reporting and timeout reaping coverage. Offline plugin, PDF and architecture tests, scoped Clippy and formatting, and Hakari passed. Release build and smoke checks passed; the Cargo diff guard detects pre-existing workspace changes and remains unresolved. Evidence: `target/IMPL-07/evidence/P11-PDF-MANIFEST/`.

### P11-PDF-RELEASE-DOCS

2026-12-03: Added release and audit catalog updates and the PDF CLI contract; repaired request ceilings after review. Verification and remaining cross-slice failures are recorded in `target/IMPL-07/evidence/P11-PDF-RELEASE-DOCS/summary.md`.

### P11-PDF-FORMAL

2026-12-03: Implemented the Lean PDF policy model, four proofs, oracle entries, Rust adapters and boundary generators, and PDF replay vectors. Coverage and PDF fixture smoke pass. Closeout remains in progress: exact oracle smoke has a stale hard-coded registry count, the formal build task selects an unconfigured system toolchain, and the full Rust checks encounter unrelated concurrent Google replay and Meta Marketing lint failures. See `target/IMPL-07/evidence/P11-PDF-FORMAL/summary.md` for verification results.

### P11-PDF-PARITY

2026-12-03: Added PDF parity inventory, upstream-absent difference and uninstalled action cases. Scoped coverage passes for nine rows and both parity cases pass. Verification evidence is under `target/IMPL-07/evidence/P11-PDF-PARITY/`; final guards remain in progress.

2026-12-03: Refreshed parity verification: scoped coverage and both cases passed, as did targeted tests, architecture tests, Hakari, clippy, formatting and PDF smokes. Global coverage retains identical unrelated baseline diagnostics. The dependency snapshot differs from Git, while release build and workspace tests fail on missing concurrent `noko-ai-agents` modules. Smokes used existing release binaries. See `target/IMPL-07/evidence/P11-PDF-PARITY/summary.md`; final guards remain unresolved.

### Session: 2026-12-11 (bookkeeping reconciliation)

Checked the 9 unchecked criteria against code, tests, evidence and `impl-plans/records/p7-decisions.md`. Result: 9 DONE, 0 SUPERSEDED, 0 DEFERRED-1.1, 0 OPEN. The earlier verification blockers were shared-tree interference, which the final quiet-tree gates (D-FINAL-HEAD-GATES, D-FINAL-HEAD-NEXTEST) resolve, and unrelated residual parity rows (D-P11-PARITY-CLOSE). The per-task status lines were set to Completed; the dependency status table above is historical.
