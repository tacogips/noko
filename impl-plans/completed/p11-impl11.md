# IMPL-11 Closeout Implementation Plan

**Status**: Completed
Deferred to 1.1: voice segment-publication hook, operator remote end-to-end, plugin signing (D-OWNER-1.0-RESOLUTIONS item 3 / D-P11-IMPL11-CARRY); TRUSTB TTY/process-group/SIGINT and TRUST-EXEC terminal product path, storage server/media pre-dispatch and cancellation, persona authority, native restart reattachment, operator ownership and per-profile socket isolation (architect design-note deferrals under D-P11-IMPL11-CARRY, accepted in D-P11-IMPL11-ACCEPT, covered by D-OWNER-1-0-SIGNOFF); all Lima/Linux product-path verification (D-OWNER-LINUX-DEFER).
**Design Reference**: [CLI specification](../../design-docs/specs/command.md), [workflow runner](../../design-docs/specs/design-workflow-runner.md)
**Created**: 2026-12-04
**Last Updated**: 2026-12-11

## Scope

Close the deferred parity ledger after implementing and verifying the required carry-over work. Extension-wave gates remain open.

## Tasks

| Task | Status | Dependencies |
|------|--------|--------------|
| Carry-over implementation and regression tests | Completed (1.1 deferrals listed under Status) | Slice evidence and architect decisions |
| Catalog, specification and inventory reconciliation | Completed | Verified shipped behavior |
| Full verification and parity closeout | Completed | Carry-over implementation |

## Completion Criteria

- [ ] All required carry-over findings resolved and tested (deferred to 1.1: D-OWNER-1.0-RESOLUTIONS item 3, D-P11-IMPL11-CARRY/D-P11-IMPL11-ACCEPT, D-OWNER-LINUX-DEFER -- the non-deferred items are resolved: manager terminal replay/retry, shared-workspace annotation, nested cycle/depth, CSRF bearer, Seatbelt product denial (target/IMPL-07/evidence/P11-E5F-IMPL11/items.md FIXED+TEST); standalone linked plugins (P11-CLOSE-RUNPLUGIN accepted); takeover retry (D-P11-TAKEOVER-RETRY CLOSED); instance identity/paths/dotenv/save ordering (P11-CLOSE-INSTANCE, D-P11-APIKEY-RECOVERY); fanout changeTracking (crates/core/noko-runner/src/runner/execution/change_tracking.rs, tests/fanout_change_tracking.rs, D-P11-RIELA-FANOUT-ACCEPT); remaining items are the 1.1 deferrals listed under Status)
- [x] Inventory, ledger, catalog and specifications reflect verified contracts (evidence: P11-FX-PARITY-FINAL approved (impl-plans/records/p7-decisions.md:1527) with dispositions in testdata/parity/differences/p11-fx-parity-final.toml; catalog rows surface:storage.container / surface:voice.listen in testdata/parity/inventory/features.toml map to feat-impl11-* scenarios; noko-parity ledger_parse/coverage_negative tests pass in the final workspace run; residual coverage rows ratified by D-P11-PARITY-CLOSE and D-OWNER-1-0-SIGNOFF)
- [x] Workspace and parity gates pass with complete logs (evidence: D-FINAL-HEAD-NEXTEST 8827/8827, target/IMPL-07/evidence/FINAL-HEAD/nextest-workspace.log EXIT_STATUS=0; parity run 1796899154136421000-47328 in target/IMPL-07/evidence/P11-E6-SIGNOFF/parity-run-macos-3.log; parity:coverage residual rows owner-ratified per D-P11-E6-ACCEPT and D-OWNER-1-0-SIGNOFF)

## Progress Log

### Session: 2026-12-04
Closeout started; prior slice evidence follows. Presence of a path does not imply approval or a passing gate.

- `target/IMPL-07/evidence/P11-IMPL11-APPLE/`
- `target/IMPL-07/evidence/P11-IMPL11-BEFORESNAP/`
- `target/IMPL-07/evidence/P11-IMPL11-CANONICAL/`
- `target/IMPL-07/evidence/P11-IMPL11-CLOSE/`
- `target/IMPL-07/evidence/P11-IMPL11-CSRF/`
- `target/IMPL-07/evidence/P11-IMPL11-DEDUPE/`
- `target/IMPL-07/evidence/P11-IMPL11-DESIGN/`
- `target/IMPL-07/evidence/P11-IMPL11-FANOUTWO/`
- `target/IMPL-07/evidence/P11-IMPL11-INSTANCE/`
- `target/IMPL-07/evidence/P11-IMPL11-MANAGER/`
- `target/IMPL-07/evidence/P11-IMPL11-MEDIAA/`
- `target/IMPL-07/evidence/P11-IMPL11-MEDIAB/`
- `target/IMPL-07/evidence/P11-IMPL11-NATIVE/`
- `target/IMPL-07/evidence/P11-IMPL11-NATIVE2/`
- `target/IMPL-07/evidence/P11-IMPL11-NESTED/`
- `target/IMPL-07/evidence/P11-IMPL11-NESTED2/`
- `target/IMPL-07/evidence/P11-IMPL11-NESTED3/`
- `target/IMPL-07/evidence/P11-IMPL11-NODEWORKER/`
- `target/IMPL-07/evidence/P11-IMPL11-OPERATOR/`
- `target/IMPL-07/evidence/P11-IMPL11-PERSONA/`
- `target/IMPL-07/evidence/P11-IMPL11-SERVEFANOUT/`
- `target/IMPL-07/evidence/P11-IMPL11-SERVEFANOUT2/`
- `target/IMPL-07/evidence/P11-IMPL11-SPLIT/`
- `target/IMPL-07/evidence/P11-IMPL11-STORAGE/`
- `target/IMPL-07/evidence/P11-IMPL11-TAKEOVER/`
- `target/IMPL-07/evidence/P11-IMPL11-TRUSTA/`
- `target/IMPL-07/evidence/P11-IMPL11-TRUSTB/`
- `target/IMPL-07/evidence/P11-IMPL11-VOICE/`
- `target/IMPL-07/evidence/P11-TRUST-EXEC/`

The specialist reconcile flag table was corrected. The takeover retry and parity fixture fixes have focused verification in the closeout evidence directory. Parity coverage currently fails on missing inventory scenarios; the deferred ledger must remain open until the corresponding work and comparisons pass.

Focused takeover and surface checks passed. The parity fixture suite passed on rerun after an earlier concurrent-load timeout. Manager replay/retry terminal enforcement remains open in the store; streaming input still has sandbox and signed-manifest integration gaps. See the closeout evidence logs for exact commands and exits.

### Review repair: 2026-12-04

The reviewed closeout remains **in progress**. Specification text was updated to describe the current interfaces and identify incomplete enforcement; the five retained legacy ledger entries now name their extension-wave gate. The remaining ledger entries and inventory mappings are not closed: 13 parity comparisons and required product work remain unresolved. `repair-parity-coverage.log` records exit 1 and missing scenarios across the inventory.

Explicitly deferred from this repair pending implementation or evidence: fanout change tracking and evidence, pinned write admission and rejection fixtures; instance recovery identity, environment propagation, relative paths, scope validation, save ordering and crash resume; canonical plugin execution and reserved namespace checks; TRUSTB tty, cwd enforcement, process-group teardown and Lima product-path verification; the voice publication hook; operator ownership, profile isolation, timeout and remote end-to-end coverage; nested cycle/depth coverage; native lifecycle lease coverage; CSRF bearer mutation; and plugin signing. Manager terminal replay/retry and shared-workspace annotation require the owning store slice; storage pre-dispatch wiring requires the composition slice. See `target/IMPL-07/evidence/P11-IMPL11-CLOSE/unresolved.md` and the accepted review for details. The full workspace and aggregate parity gates remain open.

`repair-cli-serve.log` records 17 passing tests and exit 0; `repair-cli-plugin.log` records 13 passing tests and exit 0. The coverage log reports 661 missing-scenario references, including legacy rows in `inventory/plugins.toml` outside the named write set. The specification grep has remaining non-gated hits in `design-docs/specs/decisions.md` and the parity ledger test. Other repair gate results are recorded in the closeout evidence directory with their exact commands and exit statuses.

The repair workspace nextest run failed: `target/IMPL-07/evidence/P11-IMPL11-CLOSE/repair-workspace-nextest.log` records exit 100 after `noko-ai-agents::acp_external` test `unknown_initialization_response_is_protocol_error` timed out; 5,869 of 6,854 tests were not run. The 13 prior failed parity results are indexed in `target/IMPL-07/evidence/P11-IMPL11-CLOSE/e5-mismatches.md`; five are inconclusive rather than established product mismatches. Neither evidence file approves a difference.

### Review repair continuation: 2026-12-04

Deleted the nineteen superseded deferred ledger entries and retained the six extension-wave gates. Reconciled inventory rows for manager-session, replay, send, before-snapshot, container storage, and voice listen with the available narrow parity cases; these cases do not establish complete behavioral coverage. Added the corresponding inventory overlay and removed superseded references from the affected area overlays. The remaining manager retry and retry-delivery rows have no matching cases and still refer to the deleted legacy entry. Legacy references in `inventory/plugins.toml` remain outside this slice's write set; the ledger and inventory therefore remain inconsistent and coverage must not be considered closed. Further product carry-overs and the parity mismatches listed above remain open. Concurrent event dedupe and dispatch-before-receipt crash behavior are recorded in the closeout mismatches evidence.

The aggregate parity rerun has 8 mismatches and 5 inconclusive cases (`repair2-parity-all.log`, exit 1; `repair2-parity-report.log`, exit 0). The runs overlapped other work. Coverage parses the new `difference` comparison but remains failing (`repair3-parity-coverage.log`, exit 1): 626 missing scenario references, unassigned differences, and missing ledger references include in-scope manager retry rows and out-of-set plugin trace rows. Do not close either gate.

Parity tooling now accepts `comparison = "difference"` only when the difference references a case assigned to the row. The focused new validation test passes, as do package formatting and strict clippy, but the complete focused parity test run remains failing (13 passed, 1 failed) on the real inventory problems in `repair4-parity-nextest.log`; the failing assertion was retained. The workspace test was built before the final parity tooling edits, so it cannot verify the final source even if it passes.

The obsolete comparator fixture was updated to use retained DIFF-0032. All 24 comparison tests pass (`repair5-parity-compare.log`, exit 0); package clippy and formatting also pass (`repair5-parity-clippy.log` and `repair5-parity-fmt.log`, exit 0). The Linux Lima guest has `bwrap` but no available Cargo; the requested product-path cwd-grant test remains unrun (`repair2-lima-cwd.log`, exit 127).

The no-fail-fast workspace run completed all 6,854 tests: 6,842 passed and 12 failed (`repair2-workspace-nextest.log`, exit 100). It was built before the final parity schema and comparator fixes. The earlier ACP timeout passed in this run. Final-source parity coverage tests still have one failure (12 passed; `repair6-parity-coverage-tests.log`, exit 100), and the plugin event-stream deadline/cancellation test failed again in isolation (`repair6-plugin-event.log`, exit 100). The formal-harness failures are outside this slice. Full failure names and outputs are in the workspace log.

After the workspace run, the plugin lease test was repaired to use separate deadline and cancellation fixtures and atomically publish its token. The focused rerun, strict package clippy and package format checks pass (`repair6-plugin-event-nextest.log`, `repair6-plugin-clippy.log`, `repair6-plugin-fmt.log`, all exit 0). This does not convert the earlier workspace run into a final-source pass; the full gate and remaining parity and owner-slice work remain open.

### Review repair: inventory trace and coverage, 2026-12-05

Removed obsolete `trace:diff-*` rows for deleted ledger entries from `inventory/plugins.toml` as a mechanical out-of-write-set edit. Assigned the currently unassigned difference test cases to relevant existing inventory surfaces in `inventory/map/impl11.toml`; this association does not approve any difference or establish a passing comparison. The coverage validator now reports no unassigned difference tests or obsolete plugin trace ledger IDs (`repair7-parity-coverage.log`, exit 1). Four manager retry rows still refer to deleted DIFF-0041 and need purpose-built retry comparisons before their status can be truthfully resolved. Hundreds of other missing scenarios remain. `repair7-parity-negative.log` exits 100 solely on these four rows; the validator remains strict.

D32 in `design-docs/specs/decisions.md` is a historical decision, while production-path native lease and cleanup verification remains open with the native lifecycle owner. P7-ED1 through ED4 in `design-bot-drone-orchestration.md` remain open with the bot/drone orchestration owner; no extension-wave gate or completion is established here. Neither item is represented as closed. `repair7-hakari.log` records the post-edit hakari verification, exit 0.

Subsequently, the four manager retry inventory rows were mapped to two new usage cases and DIFF-I11-MANAGER-04/05. Direct invocation of the pinned Riela binary and the existing Noko release binary established the narrow missing-argument difference (`repair7-manager-retry-usage.log`, command exit statuses 1/2 for both commands, log exit 0). The Noko binary predates these inventory edits and may predate concurrent source edits; rebuild and rerun the cases before treating them as final-source evidence. These cases do not cover successful or terminal retry behavior.

After those mappings, the complete `coverage_negative` suite passed (13/13, `repair8-parity-negative.log`, exit 0). The full `parity:coverage` gate still fails (`repair8-parity-coverage.log`, exit 1) on 590 missing scenario references; the direct check found no missing-difference, invalid-deferred, or unassigned-difference diagnostics. All results were collected while other slices were active.

The two added manager retry usage cases ran against the previously built release binary. Both still report mismatches at the exit comparison despite their proposed differences (`repair8-manager-parity.log`, exit 1; `repair8-manager-report.log`, exit 0). They require parity owner reconciliation and a final-source rerun. A report of the earlier complete 44-case run was regenerated as `repair8-parity-report.log`, exit 0; its underlying results remain older and are not a final-source pass.

The workspace run caught missing decision-document paths on DIFF-I11-MANAGER-04/05. Corrected both references to `design-docs/specs/decisions.md#D15`; `repair9-ledger-nextest.log` records the ledger test passing, exit 0. The workspace run started before that correction and cannot itself prove the final ledger snapshot.

The no-fail-fast workspace run completed 6,863 tests: 6,853 passed, 10 failed, 73 skipped (`repair7-workspace-nextest.log`, exit 100). Failures include orchestration, formal harness, calendar mock, the subsequently corrected ledger reference, and three plugin tests. Focused reruns passed the ledger test (`repair9-ledger-nextest.log`, exit 0) and all 17 event-stream and launcher contract tests (`repair9-plugin-focused.log`, exit 0); these do not establish a final-source full workspace pass. The source file-size listing with target pruned recorded no files at or above 1,000 lines (`repair10-line-count.log`, exit 0). Full parity coverage and quiet-tree final-source parity evidence remain open.

### Review repair: stale instance scenario

Removed the obsolete `feat-difference-0039` workflow-run mapping, case, and `DIFF-P11-INSTANCE-OVERRIDE` overlay: the remaining `feat-impl11-instance-default-identity` mapping covers the shipped instance path. The obsolete case and overlay were mechanical edits outside the named write set. The ledger test passed (`repair11-ledger.log`, exit 0); coverage still fails (`repair11-parity-coverage.log`, exit 1), with the older inventory backlog tracked separately in `impl-plans/SCHEDULE.md`.

The formal failures in `repair7-workspace-nextest.log` identify stale `Plugins.Social.XCore` sidecar inputs, an absent `Plugins.Social.XReadGuards/cacheDeltaAllowed` registry entry, and Instagram `graphScheme` replay mismatches. These belong to the Social/X and Instagram owners; regenerating a manifest alone cannot establish those vectors as correct. Instance identity recovery fencing additionally requires the launch admission and recovery implementations in `crates/services/noko-graphql/src/execution/launch/` beyond the `instance_identity: None` call in `src/commands/run/execute.rs`. TRUSTB TTY support needs controlling-terminal process-group handling, not only inherited stdin; the current explicit TTY and write-grant rejections are in `crates/services/noko-plugin/src/launcher/command.rs`. These items remain open.

The subsequent aggregate parity run produced 21 passes, 2 intended differences, 8 proposed differences, 10 mismatches and 5 inconclusive cases (`repair11-parity-all.log`, exit 1; run-specific matrix `target/parity/runs/1796398558584256000-29526/SUMMARY.md`). Nested two-level, native-state cases and persona-ungranted passed. A later change implements scoped writable cwd grants in the CLI and plugin launcher, subject to focused verification; it supersedes the write-grant rejection noted above and makes the parity binary older than final Rust source. TTY, Seatbelt negative assertions, process-group SIGINT, standalone canonical plugin host wiring, and recovery fencing remain open. Their implementation requires coordinated terminal/sandbox, plugin host, or launch-recovery changes; they are not closed by the grant change.

Writable cwd grant focused verification passed 16 tests (`repair13-cwd-nextest.log`, exit 0), including declared writes and undeclared-write denial; strict clippy for `noko` and `noko-plugin` passed (`repair12-cwd-clippy.log`, exit 0, before an assertion-only test correction). These checks do not cover the missing TTY and process-group behavior or the requested Lima product-path run.

The final-source no-fail-fast workspace run completed 6,868 tests: 6,860 passed and 8 failed, with 73 skipped (`repair13-workspace-nextest.log`, exit 100). Five formal failures include unknown `PluginsMessaging` group/entries and Instagram replay discrepancies, requiring the Messaging and Social owners. Calendar reader, calendar writer, and parity loopback failures passed when rerun in isolation (`repair13-loopback-isolation.log`, exit 0); they are not a full-suite pass. The final-source surface suite passed (`repair13-surface-nextest.log`, exit 0). Other workspace activity was present during these checks.

Post-edit checks also passed: workspace strict clippy (`repair13-workspace-clippy.log`), touched-package formatting (`repair13-format-check.log`), Hakari (`repair13-hakari.log`), architecture tests (`repair13-archtest.log`) and the source line-count check (`repair13-lines.log`), each exit 0. All paths are under `target/IMPL-07/evidence/P11-IMPL11-CLOSE/`.

### Review repair continuation: 2026-12-05

The closeout remains in progress. The takeover CLI regression passed on the current tree (`target/IMPL-07/evidence/P11-IMPL11-CLOSE/repair14-takeover.log`, exit 0). Instance scope without an instance or save request now fails as a usage error; the focused test passed (`target/IMPL-07/evidence/P11-IMPL11-CLOSE/repair14-instance-scope.log`, exit 0). Instance identity pinning and recovery fencing still require the GraphQL admission/recovery and server admission owners; relative path and dotenv handling belong to the instance composition owner. The environment execution, save ordering, and real recovery tests remain open.

The MEDIAB fixture copy preserves source directory permissions in `crates/tooling/noko-parity/src/fixture.rs`, and `mise.toml` no longer contains `NOKO_MEDIA_SMOKE_CGROUPFS`; final parity evidence is still required. CLI event emit uses the payload `eventId` and checks existing receipts in `src/commands/services/events/operations.rs`, but the dedupe parity mismatch is unratified and concurrent/crash behavior remains open with the events owner. MEDIAA grant injection and the two proposed MEDIAA differences remain open with the media/parity owners. None of these observations alone establishes parity.

Remaining owner routes: manager terminal replay/retry and shared-workspace annotation to the SQLite store owner; storage pre-dispatch to the composition owner; fanout admission and change tracking to the runner and store owners; persona authority to the orchestrator owner; native lifecycle and Lima verification to the native/sandbox owners; CSRF bearer coverage to the server owner; signing and release execution to release tooling and orchestrator owners; operator isolation to the operator owner. Voice segment publication requires app-core and CLI coordination; live microphone testing and official signing-key provisioning remain owner opt-in. Full parity coverage, final aggregate parity, and a passing final workspace gate remain open.

The current coverage rerun (`target/IMPL-07/evidence/P11-IMPL11-CLOSE/repair14-parity-coverage.log`, exit 1) reports 562 missing-scenario references and three plugin overlays missing `expected_noko`. These are not passing coverage and cannot be repaired merely by deleting evidence requirements. The Lima guest Cargo probe (`target/IMPL-07/evidence/P11-IMPL11-CLOSE/repair14-lima-cargo.log`, exit 1) confirms that the guest product-path test remains blocked by its toolchain environment.

The snapshot-present takeover failure regression also passed (`target/IMPL-07/evidence/P11-IMPL11-CLOSE/repair15-takeover-snapshot.log`, exit 0). Canonical plugin namespace tests pass, but the linked custom-ID workflow CLI test currently fails with `EXECUTION_FAILED` (`target/IMPL-07/evidence/P11-IMPL11-CLOSE/canonical-repair-cli-nextest-final.log`, exit 100); canonical execution remains open until it passes.

The canonical CLI regression reaches execution, where sandbox preparation rejects a path component; it remains in the tree as a failing regression. The namespace and same-scope duplicate tests passed (`target/IMPL-07/evidence/P11-IMPL11-CLOSE/canonical-repair-plugin-nextest-final.log`, exit 0). Protected cwd errors now name the path and the focused check passed (`target/IMPL-07/evidence/P11-IMPL11-CLOSE/repair15-protected-cwd.log`, exit 0); TTY and process-group handling remain open. General mise test and clippy tasks now enable `voice-test-support`; `target/IMPL-07/evidence/P11-IMPL11-CLOSE/repair16-mise-voice-tasks.log` records configuration parsing, exit 0, not a feature-enabled test pass.

Feature-enabled voice helper integration passed four selected tests (`target/IMPL-07/evidence/P11-IMPL11-CLOSE/repair17-voice-nextest.log`, exit 0); feature-enabled `noko` strict clippy passed (`target/IMPL-07/evidence/P11-IMPL11-CLOSE/repair16-voice-clippy.log`, exit 0). The voice segment-publication hook remains open.

The release build passed (`target/IMPL-07/evidence/P11-IMPL11-CLOSE/repair15-parity-build.log`, exit 0), and the aggregate run returned ten mismatches and five inconclusive cases (`target/IMPL-07/evidence/P11-IMPL11-CLOSE/repair17-parity-all.log`, exit 1). Case ownership and the matrix path are recorded in `target/IMPL-07/evidence/P11-IMPL11-CLOSE/e5-mismatches.md`. The run overlapped workspace activity and predates the following source fix, so it is not final-source evidence. The full workspace run exposed an instance-scope diagnostic regression; the endpoint guard was corrected and its local and remote focused tests passed (`target/IMPL-07/evidence/P11-IMPL11-CLOSE/repair17-instance-remote-nextest.log`, exit 0).

The complete no-fail-fast workspace run (`target/IMPL-07/evidence/P11-IMPL11-CLOSE/repair15-workspace-nextest.log`, exit 100) ran 6,870 tests: 6,865 passed and five failed, with 73 skipped. The failures were the canonical CLI regression, the subsequently repaired remote diagnostic, two formal registry checks and formal vector replay. It predates the endpoint guard correction and is not a final-source pass. The aggregate report was regenerated for the exact run (`target/IMPL-07/evidence/P11-IMPL11-CLOSE/repair18-parity-report.log`, exit 0); report generation does not resolve its mismatches.

### Review repair continuation: pinned save documentation

The pinned Riela 0.3.13 help states that `--save-instance` saves the materialized temporary instance before the local run (`target/IMPL-07/evidence/P11-IMPL11-CLOSE/repair19-riela-save-help.log`, exit 0). This supports the current pre-launch placement but does not establish its ordering relative to admission; behavioral evidence remains open.

A fresh coverage check (`target/IMPL-07/evidence/P11-IMPL11-CLOSE/review-current-parity-coverage.log`, exit 1) finds no malformed overlays or IMPL-11 scenario diagnostics. Legacy missing scenarios remain, along with an unassigned `DIFF-P11-OTHER-B1-LIFECYCLE` entry owned by the other plugin slice. The full coverage gate remains open.

Canonical investigation: the linked plugin is resolved from the plugin store, but standalone execution does not start the authenticated plugin IPC listener. The failing session reports sandbox path preparation failure (`target/IMPL-07/evidence/P11-IMPL11-CLOSE/repair19-canonical-diagnosis.log`, inspection exit 0); implementing a safe listener and lifecycle requires coordination with the serve composition owner. This remains open.

Instance investigation: `InlineCatalogFactory::resolve` rejects a nonempty instance identity, so passing it through alone would break existing instance runs and does not implement the admission digest or recovery fence. The instance store does not expose the selected file path, and the environment parser is owned by instance composition. Identity persistence, fencing, path resolution and dotenv semantics remain open with those owners.

The subsequent no-fail-fast workspace gate ran 6,870 tests: 6,865 passed, five failed, and 73 were skipped (`target/IMPL-07/evidence/P11-IMPL11-CLOSE/review-current-workspace-nextest.log`, exit 100). Failures: canonical linked plugin; formal manifest current, mutation detection and tier1 replay (formal owner); and parity coverage-negative due to unassigned `DIFF-P11-OTHER-B1-LIFECYCLE` (other plugin owner). Concurrent workspace jobs ran during this gate, so it does not establish a quiet final-source result. The source-size check passed (`target/IMPL-07/evidence/P11-IMPL11-CLOSE/review-current-source-lines.log`, exit 0).

### P11-E5F-IMPL11 carry-over progress: 2026-12-07

The item-level disposition and current evidence are recorded in `target/IMPL-07/evidence/P11-E5F-IMPL11/items.md`. The remaining production paths are DEFERRED with design notes under D-P11-IMPL11-CARRY; final-source security verification passed. Fanout admission tests and the nested cycle/depth boundary passed; change tracking remains rejected. Native execution now constructs session-associated leases; restart reattachment is DEFERRED under D-P11-IMPL11-CARRY; see `items.md`. The voice publication hook, operator remote end-to-end, and plugin signing retain their architect-authorized post-1.0 deferrals. Other unresolved items must not be treated as complete merely because earlier helper tests passed.

P11-E5F-IMPL11 item progress: TRUSTB terminal/process groups deferred with a cross-subsystem design; macOS Seatbelt product denial assertions passed. Fanout admission and rejection fixtures passed, with durable change tracking deferred; local storage pre-dispatch passed, with server/media and cancellation design deferred. Manager terminal replay/retry and shared-workspace annotations, including empty waves, passed focused tests. Persona authority and native restart reattachment are deferred with design notes. Nested cycle/depth and CSRF bearer mutation passed focused tests. Operator timeout selection and in-memory profile-key isolation passed; authenticated ownership and concurrent profile sockets are DEFERRED under D-P11-IMPL11-CARRY; see `items.md`. TRUST-EXEC terminal product-path coverage is DEFERRED under D-P11-IMPL11-CARRY; see `items.md`. Voice publication, remote operator end-to-end and plugin signing are the explicitly authorized post-1.0 deferrals. See `items.md` for exact evidence and remaining details. The subsequent six-package protected-TMPDIR nextest gate passed; see the final repair checks below. The later CSRF security repair requires fresh focused verification.

Verification follow-up: fixture-owned HOME/state isolation was added to `tests/cli_voice.rs`; the focused feature-enabled voice suite passes (`voice-home-nextest.log`, EXIT_STATUS=0). Prior full test runs executed some pre-existing voice tests with inherited HOME; no safe full-suite conclusion is drawn from them. A per-test temporary-HOME target runner passed its probe and is used for the final full run. Confirmed short socket fixture repairs pass 25 integration tests and eight unit tests; sandbox-bound socket failures remain to be assessed by the full run. Final architecture gate `archtest-final2.log` passed 40 tests. Exact final dispositions and design notes are in the slice `items.md`.

Historical superseded verification: HOME-isolated nextest completed 1,998 passed, 17 failed, 10 skipped (`check-agent-nextest-isolated-home.log`, EXIT_STATUS=100). Formatting, strict clippy and architecture checks passed; see the item evidence for complete paths. The earlier unisolated suite invoked existing voice tests with inherited HOME; subsequent voice tests and the final full run used isolated HOME.

Review repair: All 17 prior failures, including `workflow_paths_match_catalog`, passed the targeted short-root retry (`target/IMPL-07/evidence/P11-E5F-IMPL11/nextest-short-root.log`, EXIT_STATUS=0). This retry used the review-requested `/private/tmp` TMPDIR, contrary to the general nextest TMPDIR restriction, and is not a compliant full-suite pass. That retry was superseded by the later compliant six-package pass. Hostile-Origin bearer admission was changed incorrectly and is being repaired; earlier and the final-source focused tests, server formatting and strict clippy passed; details and cleanup are in `target/IMPL-07/evidence/P11-E5F-IMPL11/items.md`.

Review repair follow-up: an earlier protected-TMPDIR run with short per-test HOME failed and was superseded by the later passing six-package run: 1,997 passed, 19 failed, 10 skipped (`target/IMPL-07/evidence/P11-E5F-IMPL11/nextest-review-full-final.log`, EXIT_STATUS=100). Several fixtures create socket paths under the long TMPDIR independently of HOME; two container tests report unavailable images, and grant assertions required further diagnosis. A product CSRF expectation was subsequently changed incorrectly and is being restored, and both product and server bearer/cookie checks passed (`csrf-product-review-final.log`, EXIT_STATUS=0). The full run predates that test change and is not final-source proof. Current package fmt, strict clippy and architecture checks passed; see `items.md` for logs and unresolved gate details.

Review repair in progress: socket-using test fixtures now use short private roots while preserving the required protected TMPDIR. The protected-TMPDIR six-package locked offline nextest gate passed 2,016 tests with 10 skipped (`target/IMPL-07/evidence/P11-E5F-IMPL11/nextest-repair-six-packages-final.log`, EXIT_STATUS=0). See `items.md` for the container probe diagnosis and remaining verification.

Final repair checks: six-package formatting and strict all-target clippy passed (`fmt-repair-six-packages.log`, `clippy-repair-six-packages.log`); architecture tests passed 40/40 (`archtest-repair-final.log`). Each log records EXIT_STATUS=0 under `target/IMPL-07/evidence/P11-E5F-IMPL11/`.

### Security review repair: 2026-12-07

Restored Origin, CSRF and JSON checks for all browser mutations, including bearer requests; native bearer and invalid bearer with cookie are covered. Focused server and CLI tests passed in `target/IMPL-07/evidence/P11-E5F-IMPL11/csrf-gate-repair-nextest.log` and formatting passed in `csrf-gate-repair-fmt.log` (EXIT_STATUS=0). The earlier six-package, fmt, clippy and architecture passes predate this repair; fresh final-source checks subsequently passed: `csrf-gate-full-nextest-rerun.log` (2,017 passed, 10 skipped), `csrf-gate-repair-clippy.log`, and `csrf-gate-repair-archtest.log` (all EXIT_STATUS=0). An earlier full run failed one cache test, which passed in isolation and in the full rerun; its initial cause is unknown. Cleanup passed in `csrf-gate-final-cleanup.log`. See `items.md` for dispositions and cleanup.

### Session: 2026-12-11 (bookkeeping reconciliation)

Reconciled the completion criteria against p7-decisions.md and the slice evidence. DONE 2, DEFERRED-1.1 1 (carry-over criterion; the non-deferred carry-overs are resolved, the rest are ruling-covered 1.1 deferrals), OPEN 0. CLOSE itself was closed by D-P11-CLOSE-SPLIT; its follow-ups landed in P11-CLOSE-RUNPLUGIN/TAKEOVER/INSTANCE, P11-E5F-IMPL11 (D-P11-IMPL11-ACCEPT), P11-FX-RIELA-FANOUT and P11-FX-PARITY-FINAL. Status set to Completed.
