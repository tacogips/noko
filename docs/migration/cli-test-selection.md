# CLI production test selection

## Decision

The scope is exactly the 48 paths in `.riela/incoming/ivtags93p.log` at
`b3a41081556cb72e0e0ce1b00e2d5e1e68c36df1`. Both supplied parent checks
failed (exit 1 each, statuses supplied by the coordinator). The strict
dependency query in `.riela/incoming/ivdeps92a.log` reports 37 CLI test
suffixes in the order of `.riela/incoming/ivtestpaths92.txt`. Its
`--forbid-tests-under odin` is additional to the voice root requirement.
The mandatory `scripts/check-test-tags.py` check in `verify:packages`
also covers files importing `core:testing`. Its supplemental log adds
nine suffixes outside the CLI graph and two nonsuffix files. Neither
failure is candidate evidence. The reported compiler was
`dev-2026-12-nightly:709b1cf`.

Prepend exactly `#+test\n` to 47 files. **Hold the reply fixture for
the declaration split below.** A prefix alone there would remove a
worker dependency. The global gate stays open until that case is resolved.
No other source, voice, task, validation or manifest edits are authorized.

For each pure test file, target and existing define set, candidate
selection must equal old selection AND test build mode. All other
selection rules stay fixed, including the worker's cuts-enabled transport.
The suffix alone did not exclude these files from a production
compile. Presence in a compiler report does not establish execution or
linked code size. Follow `4dd6eede8` (deliverylocal metadata). Place the
new directive first, before any `#+build darwin`, comment or package.
For the 47 pure files leave every subsequent byte, filename, mode and directory unchanged.

## Edit partitions and declaration inventory

Paths are relative to `odin/`. Append `_test.odin` to each stem except
the two complete filenames shown with `.odin`. A star marks an existing
explicit `#+build darwin` and is not part of the name. Preserve all 15
explicit constraints and every filename suffix. Infer no platform
constraint from the inspection host. Counts are Darwin declarations
before runner filters. A–E are the original 37 paths. F–H add ten
outside the CLI root. I is the remaining CLI source.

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
| F | appscreens/flows | flows_screen | desktop_inputs★ | 2 |
| F | connectors/x/reader_probe | reader_probe | fixture_darwin | 1 |
| G | cmd/noko/subscriptionargs/consumer | subscriptionargs_consumer | args | 2 |
| G | quotaquery/consumer | quotaquery_consumer | fence_darwin, fixture_darwin, process_darwin, query_darwin | 10 |
| H | quotaquery/local/consumer | quota_local_consumer | authority_darwin★, fixtures_darwin.odin★, query_darwin★ | 10 |
| I | cmd/noko | main | events_reply_fixture_darwin.odin★ | 1 conditional |

Keep packages together, including A and I for CLI acceptance. Compare one
combined candidate with one parent. Never merge partial-tree evidence.

## API and fixture ownership

Preserve the names, visibility, order and signatures of all 189
`@(test)` declarations (`proc(t: ^testing.T)`). The original 156 default
plus 25 additional default cases give 181. Seven more require
`NOKO_X_EXECUTION_TLS_TEST` and one requires `EES_REPLY_TEST_CUTS`, both
default false. These totals describe the listed files only. They are
neither a single runner selection nor a reason to combine defines.

### Mixed reply source (I)

`events_reply_worker_darwin.odin` owns the config and `ees_reply_test_cut`.
With cuts off, `ees_reply_send_once` passes nil to `ees_reply_exchange`.
With cuts on, even an ordinary build references `Ees_Reply_Test_Transport`,
`ees_reply_test_transport_open` and `ees_reply_test_transport_close` from
I. Preserve that branch independently of test mode. Do not tag the
worker, change the config, force test mode or silently fall back to nil.

Separate review is needed to move exactly those three declarations
unchanged under the same Darwin and cuts guards into a non-test sibling
in main, specifically `events_reply_worker_darwin.odin`, with only
the required cert_store, os and strconv imports added. That worker
is outside the 48. Keep those imports used for vet with cuts off
without executing any fixture code. Keep its existing path so staged
worker copies carry their dependencies.
Then tag I, keeping its import-use helper, reader state and callbacks,
and `main.events_reply_process_fixture` with their original conditions.
Keep vet clean for both settings. No duplication, exported API addition
or other extraction. Preserve the port range 1–65535, private CA, single
loopback grant, resolver, credential checks, client-before-store cleanup
and synchronous lifetime of setup, roots and grants.

Compare ordinary and test builds with cuts off and on separately.
Only the cuts-enabled test selection adds the named process fixture.
Preserve private HOME, TLS peer, stdin channel, limit one, serve and
preview (0), refused and preview-refused (1), and exit 86 at witnessed,
admitted, activated, fenced, response and projected with existing recovery
observations. Empty mode returns immediately and proves no journey.
The process harness is not present in this checkout subset. Its staged
file list and define use remain unconfirmed. Any staging that copies
worker sources must retain the guarded declarations when required.
A missing source or a script needing a test-only symbol in ordinary
mode leaves that gate open for separate review.

### Other consumers

The relay and collect variables are fixture data. Google Marketing's
`prepare_acl_libc` foreign block serves ACL tests. No production use of
the remaining test declarations was identified in the inspected sources.
Keep package APIs, allocator and descriptor ownership, borrowed argument
lifetimes, callback contexts, worker joins and cleanup unchanged. Existing
harnesses own their private roots, children and synthetic peers.

* In G the helper-only `fixture_darwin_test.odin` supplies the clock,
  synthetic executables, bindings, polls, fences and reaping checks to
  fence/process/query (5/2/3). Keep the executable-relative private
  directory and leave `asan_darwin.odin` untouched. H's nonsuffix
  `fixtures_darwin.odin` imports testing but declares no tests. Its
  private Fixture, bridge, file, pipe, frame, expiry, marker and cleanup
  helpers serve authority and query (5 each). Tag it with both callers.
  Neither helper belongs to the production quota packages. Preserve
  allocator failures, exhaustion, cancellation, join, descriptor,
  deadline, output and authority controls.
* Keep `tests/native_completion/services.sh` and `services/odin-tests.txt`
  exact selections (10, 10, 2, 4 main subscription, 4 webcli and all
  remaining rows), ordinary plan controls and test-mode builds. Separate
  ordinary `tests/quotaquery/consumer` and `tests/quotaquery/service_fixture`
  supply discovery and the immutable CLI/serve catalog. They are distinct
  from G/H. Their bodies are absent here, so staged dependencies remain
  open for confirmation. Do not add dummy sources to test-only consumers.
* F retains both editor tests including exact order, empty values, bad
  encodings, maxima, successor refusals and truncation. Preserve
  `verify:app-workflows` first-run counts (flows 33, canvas 10), driver,
  app and mutants. Report any parent count conflict separately. Keep
  `social/x.sh`'s one `reader_probe.reader_probe_installs_and_binds_reader_policy`
  test and separate ordinary reader driver and peer. The test calls
  `fixture_env` and `setup` in main. Both stay there for the driver.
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
  excludes trailing test stems but follows Darwin nonsuffix sources
  without interpreting `#+test`. It can still copy I and follow its
  imports. Preserve snapshot validation and separately review any changed
  digest. Staged bytes and compiler selection are different evidence. Preserve
  `tests/runhost_native.py`'s ordinary roster minus specialized names,
  flush policy and separate driver cases. Do not enable all defines
  together or strip tags in staged copies.

## Acceptance hazards

The browser, Inbox and productivity staging sources referenced below
are not all present in this checkout subset. Retain the prior design's
findings as review inputs. Do not infer compatibility from missing files.

* **Production graph pin.** The prior inventory found A–E in
  `tests/browser_account/launch.json` under both Darwin amd64 and arm64
  `odin/cmd/noko` graphs (`test: false`) and in `odinEdges`. These are
  selection and import records. No individual raw SHA-256 pin for the
  37 file bodies was found in tracked sources. `gate.py` pins the raw
  manifest with `MANIFEST_SHA256`, compares `selected_file` and
  `odin_graph` results in `check_graphs`, then checks the actual compiler
  closure. Its test graphs select tagged imports too. The old production
  expectation must disagree after insertion even if other drift exists.
  Include I in both Darwin production comparisons (38 expected removals
  among the 48). Confirm its parent membership from the full graph,
  since suffix diagnostics cannot establish it. Account separately for
  the changed worker import edges if reviewed, including test graphs. F–H are not
  CLI removals. The parent lists quotaquery, quotaquery/local and
  subscriptionargs, not their consumer subdirectories. Retain those
  production packages and the worker's chat, transport and events paths.
  Separately review both graph deltas under `browser-launch-gate.md`
  against the same parent and candidate. Account for any imports reachable
  only through tests, retain edges still used by any graph and preserve
  all test selections, witness rows and controls. An authorized manifest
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
* **Global scan.** Require zero findings from the unchanged tag checker
  including its controls for plain and target suffixes, aliased testing
  import, late tag, valid pre-package tag and plain source. A clean
  strict root query cannot substitute for it. Retain prerequisite failures.

## Minimum evidence for the coordinator

1. Compare the exact candidate to the parent inventory. Require precisely
   the 47 prefix-only changes with byte equality after removing the first
   directive. Reconcile I only against a separately reviewed split and
   verify identical declaration bodies and guards. No other delta.
   Freeze ordered file and package-qualified test names from
   the parent, including unaffected siblings and conditional branches.
   Use the same pinned compiler, target, prepared libraries, collections,
   attributes, defines and private fixture layout on both sides.
2. Use `odin check PKG -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access`
   with existing package flags and `-no-entry-point` for libraries.
   The pinned compiler rejects optimization flags on `odin check`.
   Omit them there. Use `-o:none` for ordinary builds and tests, retaining
   the existing release-only mode. Check test-only packages through
   their test builds. For production use the existing helper
   `python -B .agents/skills/odin-package-design/scripts/deps.py odin/cmd/noko --require odin/voice --forbid-tests-under odin`.
   Preserve the separate runhost requirement and Raven exclusion in
   `verify:packages`. Retain the source report via the equivalent
   `odin build odin/cmd/noko -o:none -build-mode:obj -no-entry-point -out:OBJ -export-dependencies:json -export-dependencies-file:REPORT`
   if needed since the helper uses temporary output. Check a nonempty
   checkout-rooted closure, all 48 absent, zero local test suffixes and
   every other loss explained by a removed test edge. Preserve the real
   linked CLI and offline dispatch checks. Compare flows and noko-app
   without desktop_inputs and the ordinary X probe without its fixture.
   Retain all required imports in each graph.
3. Reuse one test build per package and flag set. Use
   `odin build PKG -build-mode:test -o:none -vet -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_LOG_STATE_CHANGES=true -out:BIN -export-dependencies:json -export-dependencies-file:REPORT`
   with the corresponding suite flags. Compare normalized selected source
   paths to the parent for that target, accounting only for the reviewed
   split. Require each row in its owning test package and A–E plus I
   in the Darwin CLI test closure. Check both X configurations and
   the separate reply configurations. Compare the full applicable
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
