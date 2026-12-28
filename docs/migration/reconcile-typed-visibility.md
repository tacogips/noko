# Migration evidence after workflow visibility and typed HTTP

## Decision and reproduction

The reviewed report at `80df730cc9aedefc3ccec7fea3aac14c4b84a4df` (A)
is stale on `b98a05771874dc7fba045790550c78cd38075222` (B). The check
correctly refuses a changed source set. This failure identifies no product
defect. After design review change only the inputs cell at
`docs/migration/noko-p3-ledger-discrepancies.md:75` from
`84ce0088864a68befc5658d69647a98c5a461d828c7048575c6583e03356042f`
to
`b5f7c33a1a1226136d17561a26a9959aefd6fc67e1262da4af7b9ecf34eecb38`.
This design and that report exhaust the file scope.

On B with the byte-identical A report I ran

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:migration-ledger
```

Runner and task exited 1. Complete log
`/Users/taco/noko-recovery-20261227-0838.1rUWluyB/raven/r7-reconcile-typed-visibility-67181719d7592eb7/checks.fpl2_gc2/verify-migration-ledger.log`.
Of 26 tests, only `test_missing_stale_and_omitted_report` errored.
At scripts/migration/test_audit_ledger.py:478 the unmodified copy fails
with `report.stale: report differs in groups: inputs`. This blocks the
subsequent service deletion and findings mutations at 479–484 and the
artifact step in mise.toml:339–346.

The invariant in scripts/migration/audit_ledger.py:432–446,885–895,
1888–1891,1940–1960 commits to every whole source read during selector
discovery or witness extraction, excluding only mise.toml from the
checkout baseline. A cited span has its own hash. A new package file
can therefore change inputs without changing dispatch. The findings
prefix and every other canonical group must continue to match A.

## Attribution

I inspected the coordinator's round-7 JSON records, including the
individual accepted merges and their referenced checks and reviews.
The plan describes 73ce3cfb. Session files supply no verdict and
results.json predates the typed HTTP merge. The earlier merges are
covered by reconcile-round-seven.md and approved 614e4357 merged at A.
Only two disjoint sets follow A. Comparing Git tree entries for every
changed path against the corresponding reviewed commit gave 23 matches
for workflow-copy-visibility (9af104c0) and 15 for noko-miko-typed-http
(1a0dc698). Both branch check sets failed only migration-ledger, on
their own bases. The latter branch started at 37fdfd64 before A.

The coordinator's visibility-postmerge.json covers only
`cbbcb562de9a95371bcf870806c7bae2e9b66544` (V). Runner and ledger exit 1,
complete ledger log
`/Users/taco/noko-recovery-20261227-0838.1rUWluyB/raven/project-55580ec126e22829/checks.c1h3g1jb/verify-migration-ledger.log`.
Its operation, safety, package and mode results cannot certify B.

I decoded reconcile() on B and compared both `git diff --name-status
80df730c cbbcb562` and `git diff --name-status cbbcb562 b98a0577`
with inputs.checkout. Of 774 entries, exactly the twelve below changed
from A, all in A to V. No V to B path enters the map. Searching the
remaining groups for all 38 paths found only the default-root CLI
witness path, twice. For each counted path I checked the full SHA-256
against the integrated Git blob. In memory, removing the two additions
and replacing the ten modified hashes with SHA-256 of the corresponding
`git show 80df730c:PATH` bytes recovered 772 entries and the old digest.
I left all 4,187 Rust inputs and all other data untouched. compare_report
accepted that reconstruction against A, including all 14 other groups
and findings. Thus the ordered 140 dispatch entries, 48 witnesses,
operator relations, reverse links and open statuses survive intact.

Recheck this attribution if inputs move. Stop and report any extra
difference, changed assertion, unreviewed behavior or unexpected digest.
Never regenerate the table wholesale or edit the audit, ledgers,
central findings, fixtures, proofs, harnesses or other baselines.

## Twelve counted files and controls

Follow workflow-copy-visibility.md and the revised local contract in
noko-workflow-new-and-checkout.md. Below C means odin/catalog and N means
odin/cmd/noko. Odin filenames omit .odin. Plus marks new files. Lines
refer to B. The controls named here also account for the other changed
visibility paths outside the source map.

| Input | Semantic change and control |
| --- | --- |
| C/authority_darwin:19–83,95–166 | Preserve project v1. Bind user v2 to canonical folder keys, database identity, nonzero authority, effective UID and local principal. Recheck reservation identity across reads and check publication close. C/authority_darwin_test:6,33,60 covers bounds, exclusive publication and malformed user records. |
| C/identity_darwin:129 and C/owner_darwin:25–116 | Acquire existing writer locks without waiting or creating them for copy. Check the stored record against the candidate and keep its role, UID and reservation identity. N/catalog_copy_visibility_darwin_test:109 onward exercises busy second open, retained close, release order and reopen. |
| C/published_darwin:56,90 and C/sqlite_darwin:227–262 | Share journal, WAL and SHM refusal. Copy opens read-only with deferred BEGIN. Preserve regular writer behavior. Keep catalog durability and lifecycle checks, C/copy_visibility_darwin_test:43 and the missing-lock/no-creation cases below. |
| C/definition_history_darwin:41–49 and C/+copy_visibility_darwin:16–164 | Require a completed scalar query, matching rights, role, locks, database and reservation. Check head against history and tombstones. User copies require local import, current and restore-chain receipts, including the matched revision for overwrite. C/copy_visibility_darwin_test:43,82 exercises revoked rights, changed reservation and damaged receipt chains. |
| N/catalog_darwin:87–90 and N/default_catalog_darwin:82–152 | Provision user authority on default init or first write only. Preserve explicit project creation and quiet read lookup. tests/default_root/cli_check.py:466 exercises both creation routes, reopen, read-only absence and named run refusal. |
| N/+catalog_copy_darwin:48–163 | Bind distinct project and user slots in order. Explicit configuration suppresses HOME discovery. Reject incomplete, mixed or aliased bindings and revalidate folder identities. Case Q and tests/workflow_copy/check.py:898 onward cover bad pairs and explicit selection. |
| N/workflow_copy_darwin:64–86,231–236,496–594,625–709 | Require unique live auto selection or the requested slot, then active matching content. Recheck origin and full evidence at publication and commit. Restrict overwrite history to that owner and unwind slots in reverse. Native fence test withdraws authority at both boundaries and verifies rollback. CLI tests at 898–972 distinguish collisions and inactive heads. |
| tests/default_root/cli_check.py:8,466–545 | Add Q to A–P. tests/default_root/check.py:130 now requires all 17. Line 143 still requires exact unknown-model stderr and exit 1. The D58 model-refuse span remains `66f99931d62f3976` at audit_ledger.py:1178,1213. No model parity follows. |

The new two-slot decision in odin/workflowcopy/policy.odin:218–240 is
covered by workflowcopy_test.odin:120–151 across all scopes and both
four-state inputs. Invalid auto evidence fails closed and two live matches
are ambiguous even with equal bytes. tests/catalog_admission/acceptance/flow.py:304–315
checks project bundle bytes, unchanged state, user refusal without a user
binding and no launch. odin/workflowcopy/check.py:273–285 adds the native
fence test while retaining the project-only workflowcopy.qnt user_scope_run,
replay and scope mutant. That model does not prove dual-store IO.

Keep odin/workflowcopy/proofs/WorkflowCopy.lean:35–164, especially
sameEvidence_iff, permission_iff, sameEntries_iff, refused_writes_nothing
and exchange_back_needs_both. Authority, ID, sequence, commit, revision
and instance must still agree. local/publish_darwin.odin:853–877 checks
the gate after Before_Publish and restoration on failed Before_Commit.
Keep the known-faults tools mutations M1–M5. Equal trees prove membership
in selected history only. Local cooperating writers and a controlled
publication namespace remain assumptions. Legacy workflowId conversion,
detached synthesis and general bundle execution remain open.

## Typed HTTP outside the map

The other 15 paths match noko-miko-typed-http.md. The vendor/miko
gitlink moved from `aba971423e23d4a69f88638491c5846391d8acf9` to
`b7e7cebe7f197f13efba92b4f289feca96e9c570`. No dependency repair is
needed. Preserve the reviewed offline httpturn tests and Noko test:miko.
In vendor/miko/httpturn see system_one.odin:360, extractions.odin:339
and decisions.odin:510. H below means odin/httpturns, T means
tests/http_turns. None of these changes authorizes a report edit.

* H/decision_request:98–102, decision_run:177–283 and decision_typed:174–208
  route TypeSafe decisions to system_one and OpenRouter extractions to
  extract. OpenRouter decisions retain decide. T/decision_cases.py:76–160
  checks exact POSTs including empty System One assets, no image header,
  native score 10/11 and choice 128/129 boundaries. The original native
  box request must fail before connection under text-only authority.
  Keep OpenRouter box success and sorted refusal with a text key named box.
* H/decision_transport:81–143 and transport:135–166,436–504,548–559
  bind operation, provider, loopback base and receiver, reject image
  opt-in, sample stops and retain uncertain writes. H/decision_test:35,
  84,122,147 covers allocation, Unicode scalar intervals, close and
  corrupted requests. T/decision_cases.py:320 onward checks stop paths.
* H/decision_native:104–169, decision_result:31–42,117–125,
  decision_typed:51–173 and extraction:10–99 replace generic output
  with route-specific checked projection. Preserve exact model, valid
  siblings before refusal, usage bounds, scalar spans and no reflection.
  T/decision_cases.py:173–226 covers nulls, reflected siblings and
  invalid offsets. T/consumer/main:30, consumer/decision:65 onward and
  consumer/check.py:52–112 drive three routes, denial, single receipt,
  spent grant, truncation, cleanup, stops and allocation failures.

Preserve T/Turn.lean:313,398–510 sameBinding_equal, unequal_leaves_fresh,
stopped_cannot_publish, terminal_absorbs, trace_safe, safe_remaining and
scalar_interval. Sends ≤ dispatches ≤ reservations ≤ 1. Publication
requires a matching live binding, complete clean 200, validated answer
and usage and no stop at commit. Native tests supply the physical facts.
Keep Turn.qnt, Decision.qnt, production replay and all mutants in
T/replay.py:168–188,225–233,280–286.

## Remaining evidence and acceptance

Keep all 2,315 historical runtime comparisons open, with 1,514 scenario
and 1,585 target occurrences separate. Preserve D2–47 exact joins,
D48 parent-only cursor behavior, D49–59 leaf gaps, ask confirmation
races and installed RielaApp lifecycle and input. Plugin 1162 needs
durable Gather recovery with separately granted mixed routes.

Server 903 still needs production authority. N/task_run_darwin:88 starts
foreground without a decider. N/task_run_host_darwin:76–88 and
N/task_run_successor_darwin:88–89,137–138 require a composed host,
issuer and explicit matching approval. The installation in
tests/catalog_lifecycle/catalog_work_darwin_test.odin:240 is a fixture.
Neither catalog rights nor a provider receipt grants repeat work.
Keep host composition, custody, takeover, late publication, repeat
authorization and joined shutdown open. Preserve both original service
keys independently of later notes.

The earlier typed-provider-decisions cancel_control missing SYNC streamed
failure recorded in reconcile-round-seven.md remains unexplained.
The 1a0dc698 branch recorded provider transport exit 0. Keep the original
assertion at tests/provider_transport/loopback_tls/check.py:598–601,629–630
and require integrated evidence. Escalate any recurrence separately.

Inspect the single-cell report diff. The sealed verify node runs the
following batch once with inherited internal roots, private HOME and
scratch, ODIN_CHECK_RELEASE unset and scripts/check_modes.py unchanged.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 \
  verify:migration-ledger verify:operation-check verify:check-modes \
  verify:safety verify:provider-transport verify:http-models \
  verify:workflow-http verify:workflow-copy
```

Require final zero exits and complete log paths for the sealed commit.
All 26 ledger tests must pass including the copy and both subsequent
rejections. Require independent repeat reads, open-record validation
and the keyed audit.json path and digest (audit_ledger.py:2006 onward).
Require 12 passed, zero failed and zero unrun in every retained operation
mode (tests/operation_check/check.py:828–882), using signed-out fixtures,
PTY, loopback and offscreen rendering only. No live or installed-client
conclusion follows. The coordinator owns --all at integration. No
post-edit result is claimed here.
