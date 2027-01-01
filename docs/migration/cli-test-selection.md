# CLI production test selection

## Decision

Prepend exactly the bytes `#+test\n` to each of the 37 files below. There is
no Odin exception. This is sufficient for the source selection change.
**It cannot by itself preserve a passing browser launch gate.** That gate
pins the old production graph. Keep integration open for independent review
of that dependency change and the existing discrepancies below.

At `b3a41081556cb72e0e0ce1b00e2d5e1e68c36df1` the 37 diagnostics at the
end of `.riela/incoming/ivdeps92a.log` match
`.riela/incoming/ivtestpaths92.txt` in order. The reported compiler was
`dev-2026-12-nightly:709b1cf`. The log prints the root require line and
the diagnostics, without a final process status. Treat it as supplied
source-selection evidence only. The additional `--forbid-tests-under odin`
probe is distinct from `tests/voice/check.py`'s root `--require odin/voice`.
No voice change, new task, validation change or repository-wide cleanup.

For each path, target and existing define set, candidate selection must
equal old selection AND test build mode. All other selection rules stay
fixed. The suffix alone did not exclude these files from a production
compile. Presence in a compiler report does not establish execution or
linked code size. Follow `4dd6eede8` (deliverylocal metadata). Place the
new directive first, before any `#+build darwin`, comment or package.
Leave every subsequent byte, filename, mode and directory unchanged.

## Edit partitions and declaration inventory

Each row belongs to one independent edit partition. Paths are relative to
`odin/`. Append `_test.odin` to each stem, including stems ending in
`_darwin`. A star marks an existing explicit `#+build darwin` and is
not part of the stem. Keep all 10 explicit constraints, the other 20
Darwin suffixes and the seven unsuffixed stems exactly as found. Do not
infer a new platform constraint from the inspection host. Counts cover
only these files on Darwin, before any runner filter.

| Partition | Directory | Odin package | Stems | Test declarations |
|---|---|---|---|---:|
| A | cmd/noko | main | calendar_workflow_darwin★, connector_productivity_help_darwin, delegate_output_darwin★, events_relay_darwin★, gmail_draft_workflow_darwin, sheets_workflow_darwin★, subscription_cli_darwin★, subscription_view | 17 |
| A | guides | guides | connector_productivity | 1 |
| B | connectors/googleanalytics | googleanalytics | googleanalytics_selection | 2 |
| B | connectors/googledocs | connector_googledocs | sheets_saved | 2 |
| B | connectors/googlemarketing | googlemarketing | googlemarketing_prepare_darwin | 10 |
| B | connectors/webhooky | webhooky | stream | 2 |
| C | connectors/resend/account | resend_account | policy | 1 |
| C | connectors/resend/execution | resend_execution | account_darwin, writer_darwin | 3 |
| C | connectors/resend/model | resend_model | json | 2 |
| D | connectors/x | x | collect_darwin, collection_owner_darwin, contract_darwin, digest_native_darwin, execution_regression_darwin, execution_tls_darwin, integration_darwin, posts_coverage_darwin, reader_darwin, write_execute_darwin, write_graphql_darwin, write_reply_darwin, write_wire_darwin | 78 + 7 conditional |
| E | desktopjobs | desktopjobs | admission_darwin★, generation_darwin★, managed_darwin★ | 26 |
| E | runhost | runhost | desktop_preflight_darwin★, resend_darwin, x_contract_darwin | 8 |
| E | workerhost | workerhost | desktop_job_darwin★ | 4 |

Keep each package together. Edits can proceed independently. Combine them
before measuring the CLI graph or reviewing any manifest delta. Never
merge evidence from different partial trees.

## API and fixture ownership

No new typed API. Preserve all 163 `@(test)` declarations of type
`proc(t: ^testing.T)`, their names, visibility and order, including the
seven indented declarations gated by `#config(NOKO_X_EXECUTION_TLS_TEST, false)`.
The default inventory here is 156. No production caller was found for a
declaration supplied by these files. The relay and collect package variables
are fixture data. Google Marketing's `prepare_acl_libc` foreign block serves
the ACL tests. No production initializer or dispatch hook needs extraction.
Keep package APIs, allocator and descriptor ownership, borrowed argument
lifetimes, callback contexts, worker joins and cleanup unchanged. Existing
harnesses own their private roots, children and synthetic peers.

* Calendar, Sheets and the already tagged Drive test call Gmail's
  `gmail_draft_fixture_main :: proc(args: []string, adapter: rh.Native_Adapter) -> int`.
  Keep the whole main test package. `tests/native_completion/productivity.sh`
  uses test mode with `RUNHOST_DRIVER=true` for journeys. Its separate
  `tests/productivitynative/consumer/stage.py` copies the tree, patches
  transport and main and installs its own fixture. Its ordinary build
  needs no test helper. Retain the workflow argument, clock and cut
  inputs, Gmail publication consumers in `tests/flowproof`, and the
  separate named delegate send binary and `tests/completion_output/send.py`.
* `tests/inboxproof/check.py` checks ordered Gmail and relay declarations
  from `inventory.py` by stem and regex. The prefix preserves the matches.
  Keep `NOKO_INBOXPROOF=true`, custom attributes, relay peer, history,
  input seals and mutant sites. Recompute changed input receipts. A
  fixture returning early without its environment proves no journey.
* Keep X's shared execution helpers even where all local tests are
  conditional. `tests/native_completion/social/x.sh` and `matrix.json`
  select expiry plus the two collection owner, four execution TLS and
  one posts coverage conditional cases with the TLS define true. Preserve
  the individual scenario peers, decoder control and separate race driver
  flags. The matrix's peer hashes do not pin these 13 files.
* Preserve desktop admission's named selection and separate
  `DESKTOP_ADMISSION_FIXTURE` build. Deskproof private and transport
  staging exclude test suffixes and supply their own entries.
  `tests/native_completion/services/export.py:platform_file` already
  excludes trailing test stems. Keep snapshot validation. Preserve
  `tests/runhost_native.py`'s ordinary roster minus specialized names,
  flush policy and separate driver cases. Do not enable all defines
  together or strip tags in staged copies.

## Acceptance hazards

* **Production graph pin.** The tracked path search found all 37 in
  `tests/browser_account/launch.json` under both Darwin amd64 and arm64
  `odin/cmd/noko` graphs (`test: false`) and in `odinEdges`. These are
  selection and import records. No individual raw SHA-256 pin for the
  37 file bodies was found in tracked sources. `gate.py` pins the raw
  manifest with `MANIFEST_SHA256`, compares `selected_file` and
  `odin_graph` results in `check_graphs`, then checks the actual compiler
  closure. Its test graphs select tagged imports too. The old production
  expectation must disagree after insertion even if other drift exists.
  Separately review both graph deltas under `browser-launch-gate.md`
  against the same parent and candidate. Account for any imports reachable
  only through tests, retain edges still used by any graph and preserve
  all test graphs, witness rows and controls. An authorized manifest
  revision and matching digest pin require separate scope. No automatic
  refresh, bypass or gate edit here.
* **Existing counts.** `verify:help-guides` counts eight unfiltered
  guides tests. Source has eight in guides_test plus
  `productivity_help_preserves_exact_families_and_suffixes`. Both
  `verify:gdocs-read` and `verify:gdocs-write` expect 26 in googledocs.
  Darwin source has 17 + 1 + 8 + 2 = 28 including sheets_saved.
  Its test-only registry import should leave the production Docs closure,
  which already forbids registry. Compare parent and candidate under
  identical flags. Keep all nine and 28 names, the five selected main
  help cases, registry count, seeded guide controls and Docs mutants.
  Report any count conflict separately for owner resolution. Never hide
  tests to fit the old totals or change a count here.
* **Global scan.** `verify:packages` already calls
  `scripts/check-test-tags.py`. Nine other untagged suffix files remain
  outside this list in appscreens/flows, cmd/noko/subscriptionargs/consumer,
  connectors/x/reader_probe and the two quotaquery consumer directories.
  The strict CLI result cannot certify that scan. Keep unrelated failures
  visible, including prerequisites that prevent a downstream task running.

## Minimum evidence for the coordinator

1. Compare the exact candidate to the parent inventory. Require precisely
   those 37 Odin additions and byte equality after removing one initial
   directive. Freeze ordered file and package-qualified test names from
   the parent, including unaffected siblings and conditional branches.
   Use the same pinned compiler, target, prepared libraries, collections,
   attributes, defines and private fixture layout on both sides.
2. Use `odin check PKG -o:none -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access`
   with existing package flags and `-no-entry-point` for libraries.
   For production use the existing helper
   `python -B .agents/skills/odin-package-design/scripts/deps.py odin/cmd/noko --require odin/voice --forbid-tests-under odin`.
   Preserve the separate runhost requirement and Raven exclusion in
   `verify:packages`. Retain the source report via the equivalent
   `odin build odin/cmd/noko -o:none -build-mode:obj -no-entry-point -out:OBJ -export-dependencies:json -export-dependencies-file:REPORT`
   if needed since the helper uses temporary output. Check a nonempty
   checkout-rooted closure, all 37 absent, zero local test suffixes and
   every other loss explained by a removed test edge. Preserve the real
   linked CLI and offline dispatch checks.
3. Reuse one test build per package and flag set. Use
   `odin build PKG -build-mode:test -o:none -vet -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_LOG_STATE_CHANGES=true -out:BIN -export-dependencies:json -export-dependencies-file:REPORT`
   with the corresponding suite flags. Compare normalized selected source
   paths to the parent for that target, including exact membership of
   each row in its owning package and the 37 in the Darwin CLI test
   closure. Check both X configurations. Compare the full applicable
   package rosters and exact qualified terminal successes per selection
   using `tests/native_tests.py BIN COUNT CSV` or the existing fixture
   verdict. Reject unknown, substituted, duplicate, missing or failed
   names even on exit zero. Keep fixture-driven names in their harnesses.
   A source count, production check or imported test file alone cannot
   show a test ran.
4. Retain affected importer tests. Resend model/account feed execution,
   attachments, hook, reader, storage and writer. Execution and X feed
   runhost and the CLI. Runhost and workerhost feed desktopjobs and
   instanceexecution/local. Include desktoplaunch, instancehost,
   graphdoc/local, loopbaselinecli, noderun/host, pkgstore/local,
   planhost/cli and persist tests, tui, verification/question_replay,
   appscreens flows, instances, operations, runs, settings and timeline,
   cmd/noko-app and cmd/noko. Preserve existing consumer, driver, probe
   and replay coverage under tests, including expected compilation
   refusals. Use the existing completion productivity, social and desktop
   tasks (`verify:completion-*`), `verify:delegate-agents`, `verify:flowproof`,
   Inbox dispatch, `test:runhost`, the gates above, `verify:browser-launch`,
   `verify:packages` and `verify:safety`. Mutants must build and fail at
   their intended observations with clean controls intact.
5. Record revision, compiler, target, flags, exact selections, final
   status and complete log and report paths under private Raven evidence.
   Missing, skipped or incomplete evidence stays open. Coordinator owns
   scheduling, safety, existing formal checks and final integration
   `mise run test`. Keep optimization modes from the existing helpers.
   No new state machine, exact algorithm, proof or replay obligation.
   This design records source inspection only. No checks were executed.
