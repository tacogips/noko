# Reconcile migration ledger inputs after integration

## Baseline and verdict

Compare approved source A `3f077dc5c11203c40ebfe2eeb11d0f5958e11465` with clean integrated B `24993e5fd60711074fab2d6153cf2a120f04aaac`. Reuse the finished B reproduction recorded in
`/Users/taco/noko-recovery-20261227-0838.1rUWluyB/project/.raven/completion/integration-journeys.json`
(runner exit 1). Complete logs share the directory
`/Users/taco/noko-recovery-20261227-0838.1rUWluyB/raven/integration-journeys-0-24993e5f-0c76f230401f06b1/checks.nh_kjvpl/`.

| Log in that directory | Exit | Observation |
| --- | ---: | --- |
| verify-migration-ledger.log | 1 | 21 tests, one error, only `report.stale: report differs in groups: inputs`. The subsequent artifact command never ran. |
| verify-operation-check.log | 0 | 12 offline journeys passed, zero failed or unrun, including signed-out refusals, workflow reopen, PTY, loopback and offscreen controls. |
| verify-check-modes.log | 1 | Three R3 diagnostics, detailed below. |

The reviewed report is stale at `docs/migration/noko-p3-ledger-discrepancies.md:75`. The ledger check correctly rejects it. This failure gives no indication of a product fault. The unmodified copy in `scripts/migration/test_audit_ledger.py:289–290` must match before the service omission and prose mutations at 291–296 can run. In `scripts/migration/audit_ledger.py:779–790` selector discovery reads whole package files except test and replay suffixes. Lines 432–446 distinguish complete bytes from cited spans, 1780–1783 retain both input maps, 1832–1839 hash the canonical groups and 1842–1852 require exact equality including the findings prefix. Unchanged dispatch evidence can therefore coexist with changed input bytes.

## Reconstruction and stop rule

I intersected Git's A to B path changes with the checkout map from an in-memory B reconciliation. Of 739 checkout entries, 24 Odin files changed and five were added. One further modified entry is `mise.toml:97–117` (Raven checkout, preparation and bootstrap paths). The existing baseline excludes only that task file from the checkout digest. Its witness task candidates still compare equal under lines 1602–1628. Retain it in the artifact. There is no dependency repair here.

I replaced the modified entries in memory with SHA-256 of their A blobs and removed the five additions, retaining all 4,187 pinned Rust entries. The resulting 734 checkout entries reproduced line 75 exactly. This reverse comparison accounts for the whole difference, including possible removals. All 14 other computed groups matched, and the unedited findings prefix passed the B comparison. To repeat, use the same audit module's `reconcile()`, intersect `inputs.checkout` with `git diff --name-status A B`, inspect each `git diff A B -- PATH`, and compare `baseline` on the original and reconstructed maps. Require Git status A for additions. Never treat a failed blob read as proof of addition.

Outside the input map the only changed Odin path literally cited by the reconstructed data is `odin/runhost/session_darwin.odin`. The five comparisons are unchanged at 59 (latest/list, `f04e45092a6141c5`), 60 (prune/reconcile, `230bd4ad3b3c1486`) and 77 (status, `cc9d515137cde531`). The first edit is at 87. Historical tooling references to mise.toml do not assert current build behavior. Preserve the cursor assertions at `tests/definition_cli/check.py:180–184` and the original report references at lines 17–64.

## Consumer review

Paths below are relative to `odin/`. A plus marks a new file. Lines refer to B. Controls are source references for review, with Python paths relative to `tests/`. No execution result is inferred from their presence.

| Input and lines | Change and boundary | Matching control |
| --- | --- | --- |
| catalog/identity_darwin.odin 101–123 | Retry only ENOENT by opening an existing writer, retaining identity, lock and sync checks. | catalog/identity_darwin_test.odin catalog_open_respects_each_writer_lock, run_defaults/cli_check.py first_registrations |
| cmd/noko/records_owner_darwin.odin 689–711,837–858 | Publish READY after socket adoption, separate handshake failure from clean stop or drain. | cmd/noko/records_owner_darwin_test.odin ro_test_immediate_stop |
| memory/store/ops_darwin.odin 291–334 | Follow the expected version and parent, refuse holes or premature page end. | memory/cli_check.py paging_cases 178–218 |
| cmd/noko/notion_darwin.odin 363–432 | Keep the checkpoint root open, revalidate its identity and propagate close failure. | notion_write/checkpoint.py notion_chunk_reopen, notion_chunk_storage |
| cmd/noko/events_history_darwin.odin 71–164,216–229 | Validate an exact receipt ID only for list and route to the committed read. | event_reply_reads/check.py exact_receipts, receipt_read_reopen |
| cmd/noko/events_schedules_darwin.odin 25–26,108–184 | Reject cancel with either preview flag before mutation, keep list and inspect. | event_schedules/preview.py regression, inert, cli |
| eventsserve/args.odin 241,335–343 | Require the redispatch and retry key pair with explicit scope on emit. | eventsserve/redispatch_test.odin redispatch_argv |
| eventsserve/event.odin 155–435 | Encode paired lineage, validate derived child identity and loaded chains. | eventsserve/redispatch_test.odin redispatch_lineage_round_trip |
| + eventsserve/redispatch.odin 122,178,217–235 | Select original by source and ID, gate fresh issue on phase and authority. | eventsserve/redispatch_test.odin redispatch_exact_correction, events_emit_serve/check.py redispatch_discriminator |
| cmd/noko/events_emit_serve_darwin.odin 238–311,957 | Route explicit retry separately and support stable configuration reads. | events_emit_serve/check.py redispatch_changed_definition |
| cmd/noko/events_dispatch_darwin.odin 296–500 | Split preparation from local execution and constrain retained routes and grants. | events_emit_serve/check.py redispatch_denied_scope, redispatch_agent |
| cmd/noko/events_receipts_darwin.odin 194–373,651–793 | Recheck existing log identity and EOF, keep child receipts out of original indexing. | events_emit_serve/check.py redispatch_corruption, redispatch_append_and_output |
| + cmd/noko/events_redispatch_darwin.odin 584,645,674 | Serialize journal issue and settlement under lock, guard replay after interruption. | events_emit_serve/check.py redispatch_cuts, redispatch_contention |
| cmd/noko/task_run_darwin.odin 107 | Pass task placement to preflight. | task_command/data_process.py refusals |
| + cmd/noko/task_run_data_darwin.odin 7–29 | Poll signal and lease through selector evaluation and before returning output. | task_command/data_process.py failures, success |
| cmd/noko/task_run_service_darwin.odin 96–183,198–380 | Check call depth, source and placement, stage selection through loop and record before publication. | task_command/data_process.py cached_depth, loops, success, refusals |
| runhost/session_recovery_darwin.odin 368,419 | Refuse selector graphs on the unsupported recovery route. | task_command/data_process.py refusals and load_flow guard at 419, recovery parity remains open |
| flowrun/core.odin 95,103 | Expose dependency failure predicate and policy aliases. | dynamic_fanout/check.py case_dependency_policies |
| runhost/dynamic_host_darwin.odin 41–47 | Restrict new graph failure text to dependency source tickets. | dynamic_fanout/check.py case_dependency_refusals |
| runhost/command_host_darwin.odin 264–265 | Use that predicate when projecting failures. | dynamic_fanout/check.py case_dependency_refusals |
| runhost/coordinator.odin 311–316 | Driver-only cut before result sync for dependency work. | dynamic_fanout/check.py case_dependency_cuts, dependency_wave_reopen |
| cmd/noko/catalog_run_darwin.odin 44–129,183–197 | Share held owner, current head selection and revalidation. | graphql_launch/catalog_cases.py drift, parity |
| + cmd/noko/launch_catalog_darwin.odin 120,166,206,230 | Bind authority and roots, revalidate the selected material before execution. | cmd/noko/launch_catalog_darwin_test.odin catalog_launch_expiry_at_final_hook, catalog_launch_retained_owner_keeps_roots |
| cmd/noko/launch_serve_darwin.odin 56–113,177–225,288–329 | Separate snapshot mode from file parsing and enforce principal rights. | graphql_launch/catalog_cases.py refusals, execute_refuses_before_stdin |
| runhost/catalog_host.odin 73–131 | Compare coordinates, bounded source and admitted identity. | cmd/noko/launch_catalog_darwin_test.odin catalog_launch_selection_requires_expected_digest_pair |
| + runhost/launch_catalog_darwin.odin 71,102,156 | Bind launch request and admission to the selected snapshot and store before creation. | graphql_launch/catalog_cases.py catalog_launch_same_snapshot, drift |
| runhost/launch_darwin.odin 100–118,310–362 | Confirm launch against receipt, revision, snapshot and instance. | graphql_launch/catalog_cases.py parity, journal_matches |
| runhost/session_read_darwin.odin 51–86,146–176,286–329 | Opt into catalog verification and recheck snapshot and source stability. | graphql_launch/catalog_cases.py reopened, drift |
| runhost/session_darwin.odin 87–96 | Decode verified catalog bindings for status after the unchanged selectors. | graphql_launch/catalog_cases.py reopened at 161–167 |

Read historical citations as observations at their original revision. In particular `parity-cli.md:110–113` predates exact receipt reads, cancel preview refusal (E3) and explicit redispatch. Ordinary emit ambiguity still needs independent comparison. `parity-runtime.md:113,123,131–133,163,230` predates the separate catalog launch route (RT-01) and catalog status read. File-only execute remains distinct. The records and Notion leads in `parity-service.md:84,491` do not establish shutdown or remote publish parity. Keep all eight reports historical.

## Exact implementation and acceptance

Change only `docs/migration/noko-p3-ledger-discrepancies.md:75` after confirming this inventory and controls. Replace
`16e6f66fc793b0f022ea4cd519847f7f690f023656660a5148b2b3923ff12fc5`
with
`5b86dc6cbfa8a585b7553b010cc620136e1eb586e780c3e667cea26286634568`.
Keep the evidence rationale in this design so the findings prose and its digest stay byte-identical. If any input, reference, obligation, claim or other group differs from this review, stop and report the new delta before editing. Never regenerate the table wholesale. Preserve ledgers, fixtures, harnesses, central findings, audit, proofs and mutations.

The invariant is exact structural equality with every runtime status open. Keep all 2,315 records open, including D48 cursor paging, D49–56 GraphQL routes, D57–59 hook, model and provider spelling, ask races, installed app lifecycle and input, server 903 custody and plugin 1162 Gather recovery. Neither the 12 journeys nor a matching digest closes them.

The separate R3 failure belongs to `repair-app-modes` on the same B baseline. In `tests/app_instances/gate.py:32,180,655` direct import and bare calls, and in `tests/app_instances/mutants.py:59` a gate-qualified call, obscure the mode from `scripts/verify_check_modes.py:112–115,161,343–344`. The helper supplies the default at `scripts/check_modes.py:44–46`. The harness violates the recognized form. Its owner must use explicit `check_modes.tool()` at all three builds and retain replay, fault and mutant options. No scanner exemption or local harness change. The same R3 check must pass after that repair. If absent, record a failed gate and keep acceptance open.

Use inherited internal paths, private HOME for program runs, offline fixtures and unset ODIN_CHECK_RELEASE. For an implementation probe if needed use only

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:migration-ledger
```

On the sealed commit run once

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:migration-ledger verify:operation-check verify:check-modes
```

Require finished runner and task exits zero with complete log paths, all 21 controls including the former line 290 failure and subsequent negative cases, repeat-equal reconciliation and commit-bound audit.json path and hash, 12 of 12 offline journeys and clean mode scan. Keep the coordinator's integration --all gate. No exploratory full run.
