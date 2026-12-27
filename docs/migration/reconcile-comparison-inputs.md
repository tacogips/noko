# Reconcile comparison inputs after integration

## Failure and decision

Approved source A is `24993e5fd60711074fab2d6153cf2a120f04aaac`. Integrated B is
`ea54d07d07acd142febab83887cf5691df2a3fe5`. Use B's reviewed report.
The earlier reconciliation in `reconcile-ledger-inputs.md` already accounted for
A's inputs. The report in A itself still carries the preceding digest.

On clean B I ran

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:migration-ledger
```

Runner exit 1, task exit 1. Complete log
`/Users/taco/noko-recovery-20261227-0838.1rUWluyB/raven/r1-reconcile-comparison-inputs-93b6c794348bd4cc/checks.ze6rriji/verify-migration-ledger.log`.
21 tests ran with one error. In `scripts/migration/test_audit_ledger.py:283–296`,
`test_missing_stale_and_omitted_report` rejects the unedited report copy at
290 with `report.stale: report differs in groups: inputs`. This prevents the
subsequent service omission and prose mutations and stops `mise.toml:333–340`
before artifact generation.

The stale evidence is at `docs/migration/noko-p3-ledger-discrepancies.md:75`.
The check correctly detected changed source bytes. No product defect or faulty
assertion explains this failure. In `scripts/migration/audit_ledger.py:432–446`
a cited span retains its own digest while reading the complete file.
Lines 779–790 also read package files for selector discovery even when no
procedure in them becomes a citation. Lines 1780–1783 retain both source maps.
Lines 1832–1852 compare canonical groups plus the findings prefix, excluding
only mise.toml from the checkout digest. Line 1852 must continue to reject any
difference.

## Reconstruction invariant

Every cited assertion, ordered selector, historical relation, obligation,
finding and open status must survive unchanged. The sole difference allowed
is the exact seven-file change below. I intersected `git diff --name-status
24993e5 HEAD` (87 paths) with `reconcile()["inputs"]["checkout"]` and searched
the rest of the decoded report for changed paths. Only the four Python inputs
below occur there. Their twelve distinct spans retain the same bytes and
locations. No dependency pin changed.

To repeat before editing, compute `baseline` on B. In a separate in-memory
copy of the 740-entry checkout map substitute the SHA-256 of each of the six
modified A blobs read with `git show 24993e5:PATH` and remove only the Git
addition. Keep all 4,187 Rust entries. Treat a failed read as an error.
This gave 739 entries and `compare_report` accepted the reconstruction against
B's existing report, accounting for the complete old map. All 14 other computed
groups and the findings digest match. The table gives whole-file SHA-256
prefixes for attribution. Use full hashes for comparison.

| Path | A | B |
| --- | --- | --- |
| odin/runhost/change_evidence_darwin.odin | absent | 95770d64aee38ff5 |
| odin/runhost/command_grant.odin | 84ddb79936b93e1d | b25be245113df01f |
| odin/runhost/command_host_darwin.odin | c43952f3a9e25796 | c1c4782ec5b1081c |
| tests/agenthook/check.py | b84136ca0f3bb909 | cd5160ba5c2d403c |
| tests/data_steps/check.py | 8d93cfbdee89c86e | 9f3c5ce62d5bccbd |
| tests/graphql_document/check.py | dc451999d64f02ef | 0fc12b907d65be63 |
| tests/session_activity/check.py | 0502fd16878277f8 | 019dbdb5647094d3 |

## Consumer and citation review

Lines refer to B. The three runhost inputs match the reviewed
`retained-change-evidence` commit 9cd08c83. They entered alongside the
comparison work. Restoring only the hook would leave six differences.

* `command_grant.odin:7,54–60` adds the flowplan import and private grant.
  It requires command authority, valid non-root directory, full access and
  resolved tracking binding. `odin/runhost/command_test.odin:302–312` checks
  the worker and rejects missing, root and traversing grants.
* `command_host_darwin.odin:38–45,60–74,155–160,232–253` adds session table
  and slot ownership, clearing and release, preflight grant validation and
  tracked worker dispatch. Ordinary commands retain their existing branch.
  See `command_test.odin:315ff` for allocation refusals and
  `tests/command_steps/check.py:1107,1132` for refusals and dispositions.
* `change_evidence_darwin.odin:18–525` bounds private descriptor walks,
  excludes store overlap and rechecks identities. Lines 547–738 bind confirmed
  source bytes, wave, dispatched ticket and item input. Lines 742–804 pin the
  launch, distinguish cancellation and loss, and render masked observations.
  `change_evidence_darwin_test.odin:10,44,54` checks private roots, budgets
  and descriptor faults. `tests/command_steps/check.py:989,1033,1084,1153–1295`
  covers files, ordering, overflow, faults, sources, recovery, retry, stop
  and budgets. These private helpers add no CLI selector or evidence of
  exclusive authorship. Keep the flowplan, commandrun, replay, proof and
  mutation controls intact.

I read the coordinator's `project/.raven/completion/compare-results.json`
and all four referenced `checks.json` and `implementation-review.json` reports.
All four reviews approved with no findings. The six consumer files match their
respective reviewed commits. The exits below are from those sealed slice
reports on base f85d5200, separate from B verification.

| Slice and commit | Integrated change and matching control | Preserved references and limits |
| --- | --- | --- |
| compare-cli-outcomes dbd69fc1 | `tests/agenthook/check.py:471–500` appends and registers gemini_receipt. One redacted PreToolUse append, invalid payload exit 1, duplicate dry-run with open stdin exit 2 and recording off exit 0. Reopen bytes and private modes after each. `verify:agent-hook-events` exit 0, ledger 1. | 119–121, 157–158, 188–198 still check streams, receipt and strict refusal. See audit lines 999,1061–1064 and parity-cli.md:65. Vendor capture is distinct from intake. |
| compare-gather-reopen 8af6f21c | `tests/data_steps/check.py:345–458,480` adds driver-only case_gather_reopen. Cut after third commit with exit 42, read-only three-receipt prefix, resume to five matched closures, exact ordered sink and unchanged terminal status/resume. `verify:data-steps`, durable-window and fanout-window exit 0, ledger 1. | 222–235 remains the local ordering and rejection control (audit 1001). The separate sequential agent case formerly at 345 now starts at 461. No mixed grants or uncertain child settlement follows. |
| compare-gql-aliases f383b353 | `tests/graphql_document/check.py:663,678–729` adds alias_refusals for both prefixes, schema usage, document and execute grants, input errors, mutation denial and resolver envelopes. Retains no-dial, no-launch and unchanged tree checks at 666–675. `verify:graphql-document` exit 0, ledger 1. | 438–455, 458–470, 532–543, 647–654, 656–659 preserve usage, operands, closed output, success and SDL (audit 1029–1036,1043). Read parity-cli.md:46–53 and parity-runtime.md:161 as historical. |
| same GraphQL commit | `tests/session_activity/check.py:268,295–298,345,352–421` extends both prefixes and health/progress verbs to refusal categories, truncated manifest, bad options and exact JSON/text with bounded age. `verify:session-activity` exit 0. | 134–145, 146–154, 156–161 preserve health, progress and text (audit 1045–1050, parity-authority.md:122). CLI child selection refusal is separate from public tree reads. |

Two other comparison consumers are outside both the checkout map and direct
audit citations. Do not add them to the hash by hand.

* f383b353 also strengthens `tests/graphql_session_snapshot/check.py:285–298`
  from the last spelling to all six in all modes, checking the store or
  parent after every refusal and preventing missing-root creation. Lines
  403–411 separate damaged family, missing run and missing root.
  `verify:graphql-session-snapshot` exited 0. The single-spelling description
  in parity-cli.md:57 predates this. Audit lines 1039–1042 cite
  `tests/graphql_session_manager/e2e.py:505–523` instead.
* compare-server-custody 36c3f19f adds `takeover_after_settlement` at
  `tests/task_handover_packets/check.py:1401–1468`. A held competitor after
  settlement must return conflict with no grant and preserve packet, head,
  receipt, rows, journals and launches. Earlier live competition and placement
  checks cited by parity-service.md:285 and parity-cli.md:127 remain.
  `verify:task-handover-packets` and ledger both exited 0. Synthetic successor
  evidence cannot demonstrate execution of the resumed step.

Other integrations outside the map do not change these keys. In particular
the local conversation list (`tests/research/check.py:730`) advances the old
parity-topics.md:138 lead, and recorded editor launch/read
(`tests/web_editor/cli.py:399`) extends parity-clients.md:103. Neither proves
installed or remote behavior. Task seed controls (`tests/task_command/process.py:174`,
`tests/task_reconcile/process.py:178`), specialist SQLite fixtures, terminal
replay staging, app build modes and converter inventory controls are separate
harness changes. Preserve all eight historical reports as written.

## Scope and acceptance

After confirming the review above, edit only the inputs value at
`docs/migration/noko-p3-ledger-discrepancies.md:75` from
`5b86dc6cbfa8a585b7553b010cc620136e1eb586e780c3e667cea26286634568` to
`afa55d422e39952862f207d94eb0d6e74606800df669bb15e5a415e7a8a63c2d`.
Keep this rationale in this design. Stop and report any additional input,
semantic conflict, changed witness, status or group. Preserve all other
report bytes, ledgers, central findings, fixtures, audit, harnesses and gates.

Keep all 2,315 runtime comparisons open, including D48 cursor paging,
D49–56 GraphQL authority, stores and child scope, D57–59 hook, configured
model and guarded add/update versus save, ask races, installed app lifecycle
and input, server 903 admission through joined shutdown and successor execution,
and plugin 1162 independently granted mixed routes and recovery lineage.
The GraphQL slice separately recorded `verify:graphql-launch` exit 1 in
`/Users/taco/noko-recovery-20261227-0838.1rUWluyB/raven/r1-compare-gql-aliases-df14b65f2383153f/checks.6lxl015h/verify-graphql-launch.log`.
The native address test stages a second ASan marker at
`tests/graphql_launch/catalog_cases.py:485–487` alongside
`odin/connectors/webcollect/asan_darwin.odin:5–6`. Leave that harness issue
open for separate repair and rerun with one marker and sanitizer checks intact.

Use inherited internal paths, private HOME for program runs, offline fixtures,
no UI or real credentials and unset ODIN_CHECK_RELEASE. If a focused probe
is needed use the baseline command above. On the sealed commit run once

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:migration-ledger verify:operation-check verify:check-modes
```

Require final runner and task exits 0 with complete log paths and checked SHA.
Require all 21 controls including line 290 accepting the copy and lines
291–296 rejecting both mutations, repeat-equal audit with artifact path and
digest, 12 of 12 offline journeys with none skipped, and a clean mode scan.
Reserve `--all` for coordinator integration. None of these passes is claimed
by this design.
