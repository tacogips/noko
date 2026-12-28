# Round seven migration evidence

## Decision

Compare approved A `48738602d5a56bf45b636e5bc152a8b6ea83f1d0` with integrated
B `37fdfd6405f30d7eab9dad17bd62a58a425484cd`. Only the reviewed source
commitment at `docs/migration/noko-p3-ledger-discrepancies.md:75` is stale.
The check is correct. No product change is indicated by this failure.

In `scripts/migration/audit_ledger.py:432–446,885–895`, selector discovery
reads whole production files even when they yield no cited branch. A witness
also retains a separate line-range hash. Lines 1888–1891 include both source
maps. Lines 1940–1960 exclude only mise.toml from the checkout commitment
and compare every canonical group plus the exact findings prefix.
The report predates the merged consumers. Changing a witness, excluding a
package or accepting arbitrary new hashes would lose the detection guarantee.

## Reproduction and invariant

On B the focused baseline command was

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:migration-ledger
```

Runner exit 1, ledger task failed, 26 tests with one error,
`report.stale: report differs in groups: inputs`. Complete log
`/Users/taco/noko-recovery-20261227-0838.1rUWluyB/raven/r7-reconcile-round-seven-955be23731670892/checks.bzz5_a40/verify-migration-ledger.log`.

The regression is the unmodified copy in
`scripts/migration/test_audit_ledger.py:471–484` at 478. Its rejection stops
the service deletion and prose mutations in that test and prevents the
second command in mise.toml:339–346 from writing the final audit.

I decoded reconcile() on B and intersected its checkout map with the 138
paths from `git diff --name-status 48738602 HEAD`. Of 772 checkout entries,
48 changed including mise.toml. The 47 counted paths below comprise 37
modifications and ten additions. Searching every other decoded group for
all changed paths found only the two Python witnesses below and references
to mise.toml. All 140 dispatch entries and 48 witnesses survive.

Reproduce the attribution before editing. In memory copy B's checkout map,
substitute the full SHA-256 of each modified A blob from `git show A:PATH`
and remove just the ten listed additions. Restore mise.toml too for the
raw map. Require Git status and blob reads to agree with the inventory.
Leave the 4,187 Rust inputs and every other value alone. The resulting 762
entries gave the following old inputs digest and compare_report accepted
the entire reconstruction. This checks the other 14 computed groups and
findings together, including ordered selectors, evidence locations, reverse
relations and open statuses. It does not infer equality from counts.

After independent review change only the inputs cell from
`a5ff16103b1201363aba8d36512629a90515721020b68301a94b8462301a0dfa`
to B's observed
`84ce0088864a68befc5658d69647a98c5a461d828c7048575c6583e03356042f`.
Stop and report any extra path, changed control, digest discrepancy or
semantic difference outside this inventory. Preserve the report prefix,
other cells, ledgers, fixtures, audit, harnesses and central findings.
This design and that one report are the entire change set.

## Integrated evidence

I used the individual accepted JSON records in the coordinator's
`project/.raven/completion/round-7`, their commit-matched checks and
implementation reviews, and the same-named designs in this directory.
The plan describes 73ce3cfb. The aggregate results.json records earlier
checkout failures. Session records alone establish no acceptance. The two
Raven slices and update-miko-main precede this comparison. Across the seven
merged changes, 136 paths match individual reviewed versions. Two combine
edits from multiple branches, identified below. Catalog, Miko, workflow
roundtrip and typed decisions reported ledger failures on different inputs.
Their results explain provenance only. No branch pass substitutes for B.

Paths in the tables omit the .odin suffix unless specified. A plus denotes
a new file. Line numbers refer to B.

### Catalog and workflow

`catalog-bundle-inventory.md` (9be6ade5) requires one immutable tree per
authority, ID and sequence, bound to revision and effective instance.
Inspection conveys no execution grant. In `odin/catalog/proofs/Catalog.lean:697–726`
restore preserves cursor content and an identical root cannot hide a changed
asset or format. Keep `odin/catalog/model.qnt:81–88` same_root_restore_run
with lost reply and replay. Native controls below cover IO beyond the model.
C refers to odin/catalog, N to odin/cmd/noko, BTest to C/bundle_darwin_test.

| Changed inputs | Difference and matching control |
| --- | --- |
| C/+bundle:111,221 and C/+bundle_input_darwin:228,293 | Parse canonical entries, validate bound frame and capture stable descriptor-relative sources. BTest:217 and tests/catalog_lifecycle/check.py:424,461 cover budget, replacement and damage. |
| C/types:56,97 and C/change:96 | Borrow and validate matching root/body, charge full size and bind request position and body. BTest:32,257 checks identity and atomic refusal. |
| C/candidate:47 and C/admission_darwin:35 | Resolve assets with flowplan/bundle and planhost inspection capabilities, expose stored pair. C/candidate_test, odin/flowplan/bundle_test, odin/planhost/planhost_test and tests/catalog_admission/acceptance/flow.py:208–304 check projection and no launch. |
| C/prepare_darwin:76–134 and C/import_batch_darwin:106–113 | Own both buffers, carry assets on update, compile and bound totals across parts. BTest:161,257 covers allocation and bad final member. |
| C/apply_darwin:56 and C/snapshot_darwin:26–215 | Persist framed tag 2 with commit, verify and own decoded bytes, preserve tag 1. tests/catalog_durable/process_check.py:1272,1304 checks cuts and reopen. |
| C/+inventory_darwin:27 and C/detail_darwin:67–72 | Require exact authorized pair for full inventory, refuse partial source export and return bound view. C/consumer/consumer_test and BTest:32,299 check foreign callers and stale bindings. |
| C/definition_cli_darwin:279 and C/definition_darwin:291–312 | Carry bundle through CLI edits, check current content, replace literal root or restore entire selection. C/definition_darwin_test and odin/flowplan/text cover preservation. |
| C/definition_history_darwin:222 and C/retention_darwin:319,535 | Compare full cursor content and restore selected body. C/definition_darwin_test and the three cursor lemmas above discriminate equal roots. |
| C/consolidate_darwin:159, C/durable_darwin:49 and C/selection_darwin:101 | Refuse lossy consolidation, durable pin and executable selection for bundles. BTest:104 and admission no-launch case. |
| C/durability_probe_darwin:34–38 | Resume only the controlled root-open probe on exact handshake. Lifecycle rename test at 424 and durable cuts retain fault paths. |
| C/registry_darwin:106–143, N/routine_darwin:413, N/events_dispatch_darwin:144 and N/workflow_transfer_darwin:786 | Require source permission and complete single file for these consumers, refuse bundle truncation. C/registry_darwin_test and admission flow exercise compatibility and refusal. |
| N/catalog_darwin:119–139 and N/workflow_register_darwin:74–94,146,186–196,251 | Capture selected source, account aggregate cost, bind renamed body in request and retain document check. tests/workflow_register/check.py:147,211 and admission flow. |
| N/workflow_cli_darwin:227 and odin/workflowcli/format:143 | Show stored revision with root-only compatibility projection. Format change is comment only. tests/workflow_copy/check.py:525 checks bundle show. |
| N/workflow_copy_darwin:106–255,264–282,497–591 | Verify complete inventory and history against one revision, confine rename, recheck head and retain owner through synchronous publication. tests/workflow_copy/check.py:601,741,818 and consumer_check.py cover reimport, corruption, limits and publication. |

The last change is `workflow-bundle-roundtrip.md` (f3c470d9), including
the corrected scope in noko-workflow-new-and-checkout.md. Follow
odin/workflowcopy/policy and local/{tree,publish}_darwin through the
consumer driver. Keep proofs/WorkflowCopy.lean:35–101,121–164 for evidence,
permission, entry equality, rename and exchange recovery. Keep the Quint
controls and tests/known_faults_tools/mutations.py M1–M5, especially the
missing final asset at 142. A union of historical trees cannot prove ownership.

### Event sources

`event-source-delivery.md` (d8f37046) binds each committed cursor to a
contiguous settled prefix. E denotes odin/eventsserve and T denotes
tests/events_emit_serve/check.py.

| Changed inputs | Difference and matching control |
| --- | --- |
| E/args:268,329 and E/inputs:135–161 | Explicit serve-only grant and frame visitor for revocation. T:309,684. |
| E/+recording:14–183 and E/+sources:50–123 | Bound framing, normalize chat and Matrix, compare semantic content and gate settlement. E/sources_test and T:438,501,570. |
| N/events_status_darwin:28 and N/events_emit_serve_darwin:46,86,731–816 | Server owns readers and drains control frames before effects. T:309,684 includes read-only and revocation cases. |
| N/+events_sources_darwin:234–591 | Bind grants, preflight all matching rules, fence stopped or stale work and advance only settled heads. T:570,620,684. |
| N/+events_checkpoint_darwin:1–259 and N/events_redispatch_darwin:31,85,97 | Lock, validate and sync checkpoint replacement, share stable snapshot, write and sync helpers. N/events_sources_darwin_test and T:620. |
| N/+events_recording_darwin:68–149 and N/+events_watch_darwin:1–298 | Check stable recording prefix and bounded file inventory across observation passes. T:309,438,501. |
| N/events_dispatch_darwin:525–535 and N/events_receipts_darwin:211,239,602,715–802 | Recheck authority, persist possible local start, avoid blocking on lock and clear only after evidence or no start. T:620 and tests/events_agents/check.py:577–593 check recovery and independent child permission. |

The merged dispatch file retains both the complete-file guard at 144
and the local-effect fence. Preserve E/proofs/EventSources.lean
(cursor_needs_both_receipts, marker_preserves_head, commit_preserves_other_source,
receipt_replay_idempotent), sources.qnt, sources_replay/main and T:1394–1421
prefix, isolation and revoke replays, simulations and three mutant refusals.
Recorded delivery establishes no live adapter or successful child completion.

### Task, Gmail and provider inputs

* `task-data-operators.md` (5bd42aa3). N/task_run_data_darwin:23–26
  evaluates tagged data under the stop poll. N/task_run_service_darwin:307–388
  stages canonical output and publishes only after recording. Keep
  odin/taskcommand/run_workflow and run_data closed to select, batch and
  transform on this route. run_data_test:212,294,352,419 and
  tests/task_command/{check.py,data_process.py:306,384,429,466} cover
  allocation, limits, refusal, pin drift, runtime failure and no continuation.
  tests/data_steps/check.py:552 adds a take-two transform to NODE_CASES
  consumed at 571. The cited Gather order and forged receipt refusal at
  222–235 still hash to prefix `45da07c10de47662`.
* `gmail-mailbox-operations.md` (8970d67c). N/gmail_darwin:107–132,167,197–204
  separates mailbox preparation, family lookup and publication from read
  and send. Check odin/connectors/{gmailcli,gmailwrite}/mailbox* and
  registry/family_gmail_mailbox against exact intent, target confirmation,
  literal scope and bound login. Retain the 13-operation state oracle in
  tests/gmail_write/mailbox.py:139–250,297,364,400 and gmail_read/driver/mailbox
  for refusal, replacement and single attempt even on uncertain delivery.
  Keep both guide and package tests. No live mailbox conclusion follows.
* `typed-provider-decisions.md` (b1c4fb53). odin/providers/+decision:13–34
  requires unique enabled configured selection, valid driver, revision
  and model. decision_test:8 checks selection. Follow odin/aicli decision
  args, run and host through agentpolicy decision and grant to httpturns
  decision request, native codec, extraction, socket, transport and result.
  Keep package and transition tests, tests/http_turns/decision_cases.py:24,
  consumer/decision and replay/decision. Turn.lean:313,398–510 binds equality,
  stopped refusal, terminal absorption and trace safety including at most
  one reservation, dispatch, send and publication. Decision.qnt and
  replay.py:225–233 retain six decision mutants alongside the Turn suite.
  The flowrun/pool_test input drain provides no extra authority.
  tests/help_guides/check.py:38 requires decide alongside run and quota
  against odin/guides/text/ai.md. The cited provider vocabulary at 70
  remains `11174efc7f099330` and still lacks save.
* The other combined file, mise.toml:1403,4100,4379,6441, adds the Decision
  check, enables the catalog durability probe on the driver and raises both
  provider counts from seven to eight for the added test. Retain all four
  changes. The raw manifest remains recorded despite the baseline exclusion.
* `miko-image-input.md` (4bb3719e) moves vendor/miko from
  `0eb088d98e0a5f8bd3921345e5ffad4d6bf1dc92` to
  `aba971423e23d4a69f88638491c5846391d8acf9`. Driver image capability
  and bounded validation do not authorize new Noko operations. Preserve
  dependency verify:image-input and Noko test:miko, provider, HTTP model,
  custom model, agent hook and transport checks. Neither gitlink nor design
  enters the audit map. No dependency repair belongs here.

## Remaining gaps

Keep all 2,315 historical records open, including the 1,514 scenario
occurrences and separate 1,585 target occurrences. Preserve exact versus
parent-only or absent CLI relations, D48 cursor behavior, D49–59 leaf
comparisons, ask confirmation races and installed RielaApp lifecycle and
input. Offline evidence cannot settle live or installed behavior.

* Server 903 still requires real host authority. In N/task_run_darwin:88
  foreground starts without a decider. N/task_run_host_darwin:76–88 and
  N/task_run_successor_darwin:88–89 require a composed host with an issuer
  and decision callback. The affirmative installation is in
  tests/catalog_lifecycle/catalog_work_darwin_test.odin:206. Ordinary serve,
  HTTP, board edits, receipts and reservations cannot grant repeat work.
  Keep production composition, custody, takeover, late publication, separate
  repeat authorization and joined shutdown open. Plugin 1162 still needs
  original durable Gather recovery with separately authorized mixed routes.
  Preserve both original checkbox identities independently of later notes.
* odin/workflowcopy/policy.odin:16–26 still refuses User. The roundtrip
  establishes no authenticated user visibility, same-name separation,
  unique automatic resolution or revocation behavior. Keep the plan's
  workflow-copy-visibility work separate.
* The typed slice's sealed checks.json records exit 1 at
  `/Users/taco/noko-recovery-20261227-0838.1rUWluyB/raven/r7-typed-provider-decisions-55e45778a20b62fd/checks.wr9z5fmc/verify-provider-transport.log`.
  62/63 steps passed. Its linked loopback_adapter-check.log reports
  cancel_control missing SYNC streamed (tests/provider_transport/loopback_tls/
  cases.json:67 and check.py:598–601,629–630). The earlier timing note
  refers to a different run. The cause of the missing synchronization
  remains unresolved. Keep Gate A open and the assertion intact. Neither
  transport source nor that test changed here. Escalate separately if
  integration still fails.

## Acceptance

Review the one-cell diff. Require all 26 ledger tests, including the
formerly failing copy and subsequent rejection controls. Require independent
repeat reads, validated open records and the keyed audit.json with sealed
commit and digest (audit_ledger.py:2006 onward). Run once in sealed verify
with inherited internal roots, private HOME and scratch, ODIN_CHECK_RELEASE
unset and existing compile modes.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 \
  --report .raven/completion/reconcile-round-seven-verify.json \
  verify:migration-ledger verify:operation-check verify:check-modes
```

Require zero final exits and complete log paths for each task. Retain all
12 offline journeys with zero failures and zero unrun in each retained
mode (tests/operation_check/check.py:828–882), signed-out fixtures,
loopback, PTY and offscreen app only. Keep every proof and mutation gate.
The coordinator owns --all at integration. No post-edit pass is claimed.
