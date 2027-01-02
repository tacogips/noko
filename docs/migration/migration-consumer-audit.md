# Integrated consumer audit

Compare a721a5c3 (A) with f8ed8bba3e96034086c9a870e95d0f830e59787d (B).
The range has 25 first-parent merges and 528 changed paths. No local
review or existing design was present. This is a proposed evidence repair.
The changed commands have independent consumers. Neither the new routes
nor their tests establish Rust runtime parity.

## Failures and invariants

The focused offline probe used `mise exec -- python -B -` with a private
home and temporary directory under the resolved internal Odin root.
Import scripts/migration/audit_ledger.py as audit, construct Sources,
call dispatch, evaluate witness for each WITNESSES entry independently
and call check_appended_dispatch. The diagnostic portion of the probe
is recorded here in docs/migration/migration-consumer-audit.md. Exit 1.

```text
143
stale witness: tests/data_steps/check.py:222–235 (local Gather orders receipts and rejects a changed item)
ValueError: registry.dispatch: serve root order or uniqueness changed
```

The uncaught error at audit_ledger.py:834 precedes the witness error
in reconcile at 1761 and 1853, reached by test_audit_ledger.py:27.
The check's coordinates are stale. Keep exact uniqueness, predicate,
exit and slice validation. At audit_ledger.py:827–830 change serve
32 → 34, worker 46 → 48 and service 130 → 133. Their main.odin spans
are now 403–404 #623c4c4e70b7f5cf, 453–454 #a1faebcec568e2ca and
719–720 #d804db35f2c6a7da. No service, key, client or lease body pin
changes. These are one-based exit positions, independent of Operation.

At audit_ledger.py:1106 change only gather-case 222–235 → 245–258.
Six import/setup lines and 17 pure-control lines were inserted above
case_gather. The 14 lines including newlines hash to
`45da07c10de476621290bda45d3c6bda7b73c3d9d1d22ecb1219b6357936ec7f`.
Keep the existing 16 digits, claim and task binding. Lines 249–253
require two batches, three items and successful a,b,c order. Lines
254–258 substitute d and require failed array-gather with reason receipt.
The process list at 499 retains the case, with reopen at 503 and
individual selection at 624. Keep gather-unit separate. This changes
only the cited candidate for the original plugin checkbox 1162 and
the corresponding witness coordinates.

## Dispatch proof

Compare `git diff -U0 a721a5c3 HEAD -- odin/cmd/noko/main.odin` with
the ordered exits extracted at audit_ledger.py:783–823. One import
disappears before main. Insert B23, B25 and B100. Map A1–22 unchanged
in order, A23 → B24, A24–97 → B26–99 and A98–140 → B101–143.
Exit lines change by −1, 0, +1 and +2 respectively. Removing the
three additions preserves every old predicate and spelling in order.
Only A27, A89 and A126 change exit expressions. In particular the
other runhost call at B:585 stays. Preserve final unguarded aicli at
758 and both hook paths. The following are exact B main spans including
the outer predicate. N means odin/cmd/noko. Test paths start under tests.

| B order | Lines and digest prefix | Binding and independent consumer |
|---|---|---|
|21,22|351–353 96e6ae99c07fa4a5, 355–357 7f6cc87211ba33ca|Store verbs still precede query claims in both forms. N/package_store_darwin passes the service to store operations. Keep package_store/cli.py and package_github/registry_checks.py:251,276,380 for directory preference, releases and raw pins.|
|23,24|361–363 5f3e46446f1f3e59, 361–364 fd7386cdfe237e5b|package with len ≥ 3 and pkgcli.claims(args[2]). Only the inner registry_grant_present(args[2:]) takes package_query_main(args[2:]). Otherwise pkgcli.process_main(args[2:]).|
|25,26|366–368 d1e2b32d413d1f7b, 366–369 c4da828fc4a6c5ff|workflow package with len ≥ 4 uses index 3 throughout. N/registry_acquisition_darwin:37–60 scans for exact --authorize-registry, installs and restores signal handling and gives the same parser a cancellable service. Presence alone grants no transfer. Preserve omitted grant, stale index and read/request controls in package_github/registry_checks.py:110–222.|
|29|380–381 0e063a2ab9ea4d1b|researchcli.process_main(args[2:], research_model, research_read_run). N/research_darwin:8–12 refuses failed reads and returns run identity, inode, revision, head, binding and size. Preserve cited/tool evidence, denial, limits and late cancellation in research/run_turns.py:54–380.|
|91|562–564 d92ac6adf560e819|Only workflow status, cancel, resume, continue and reconcile take public_workflow_process_main(args[2], args[3:]). N/public_workflow_darwin:23–138 supplies a scoped native adapter to rh.process_main with the same verb, tail and state_route_link(). Keep public_workflow/check.py:228–524 reopen, uncertainty, denied hops, limits, provider selection, revocation and stalled stop.|
|100,101|599–600 3c6bfc7e66898488, 599–601 7e92c19008c94cdc|workflow validate tests description.claims_validation(args[3:]) then sends args[2:] including validate to effective_validation_main. Otherwise phcli.validate_main gets args[3:]. odin/workflowdescription/request.odin:82–90 leaves empty and exact legacy file forms to the digest reader. Definition options or a valid ID select N/effective_validation_darwin:87–132 and checked inventory. Preserve workflow_description/check.py:788,943,1072,1121 for grammar, patched inventory, damage and package scope.|
|129|706–707 35163505fc0900d4|web_main(args[2:]) replaces direct web.process_main. N/web_model_darwin:22–34 attaches a host only for rest and strategy. Other verbs and web_model_other:8 forward unchanged. Preserve web_fetch/strategies.py:53,141,297,420,455 for authority, reopen, model grants, shipped behavior and controls.|

## Source accounting and controls

I reconstructed A in memory with Sources overrides from local Git blobs
for modified Odin, Python and TOML files and filtered new paths from the
old package glob. No paths were deleted. compare_report accepted A.
For B I substituted just the three orders and the witness range in
memory, ran reconcile and validate_results, compared decoded records
by key and checked every added or modified input hash against its B
blob. A separate calculation substituted the one-byte-shorter arguments
file and recovered B's digest by restoring its hash. Both comparisons
exited 0. These are design calculations, not verification runs.

Selectors.definitions and downstream (audit_ledger.py:885–979) scan
whole packages but follow only two procedure levels. A separate walk
over all CLI and difference commands gave 723 → 750 paths, no newly
read pre-existing file. B129 puts web_main before web.process_main.
The calls to transport.client_open/close in odin/connectors/web/cli.odin
move from A:170–172 at the second level to B:194–196 beyond it.
Exactly ten unchanged odin/connectors/transport files leave the map
(address, dial_darwin, endpoint, exact, file_darwin, pager, policy,
resolve_darwin, transport and transport_other, each .odin). Keep that
depth, both platform implementations and the transport tests. No
exclusion or new allowlist is warranted.

Full checkout inputs are 774 − 10 + 37 = 801. Of the retained paths
77 change, including mise.toml. All 4,187 Rust hashes match. For exact
membership intersect the added and modified paths of
`git diff --no-renames --name-status a721a5c3 f8ed8bba` with the B
checkout map. SHA-256 of audit.encode of the 114 sorted (path, full
blob SHA-256) pairs, before trimming arguments, is
`65be9cd98b2f1b3584a132cf360c44f67d3c56979ffaf57d1711aa818e99219b`.
The following counts partition those pairs. Only mise.toml is removed
by baseline at 1940–1948. Keep its raw hash and all audit_inputs.

| Odin directory or other input | Modified | Added | Consumer review and controls to keep |
|---|---:|---:|---|
|cmd/noko|26|15|The dispatch table above and caller review below cover package siblings even when they contribute no selector.|
|pkgcli, pkgstore/local|8 + 7|1 + 2|refresh, release and visible reads bind registry, digest and store identity across cache, sync, commit and reopen. Keep node_catalog, package_github and package_store refusal and race cases.|
|workflowdescription, workflowcli|3 + 1|2 + 0|effective and sandbox join patch/describe/request and scoped formatting. Keep workflow_description replay, mutation judgments and workflow_cli scope tests.|
|runhost|21|6|Preserve native grant, native host and public grant boundaries through admit, launch, reopen, stop and task evidence. Research, standalone plugin and topic permission adapters bind to the observed run. Keep public_workflow, run_defaults, task_transfer, node_policy, topic_permissions and research controls.|
|flowrun, pluginexec/local|4 + 1|0|Command result projection and stop propagation, strict snapshots and checked plugin targets feed runhost command, change, data and plugin workers. Keep command_steps, data_steps, plugin_steps, single_node_execution and state_steps transaction recovery and mutants.|
|routine/store|1|1|Bound completion with current revision, serialized grant and recovery. Keep routine/bound.py and replay_mutants.py.|
|memoryrecordcli, topicmemory|1|10|parse:501 and N/memory_records_darwin:11 select topic history. Preserve authority, redaction, history and search rebuild controls in topic_memory, memory_versions and searchindex.|
|tests and mise.toml|4|0|data_steps above, graphql_document/check.py:127–128 retains the failing private probe and symbol diagnostics using check, graphql_session_manager/e2e.py:527–541 adds absolute seed and tool_run_turn. Keep all task registrations, proof/replay dependencies and negative probes.|

Additional N callers, with Darwin suffixes implicit where applicable,
explain the integrated inputs outside the changed exits.

* catalog_run, catalog_run_driver, default_catalog, default_run,
  package_named_run, visible_workflow, workflow_cli and description
  combine scoped package and catalog visibility. Preserve caller checks,
  ambiguity refusal, held evidence and start-time revalidation. Keep
  package_store/cli.py, run_defaults/cli_check.py, workflow_cli/check.py
  and workflow_description/check.py:1121. node_catalog requires selected
  registry and refresh for authorization. Keep node_catalog/check.py.
* records_owner forwards to the shared private process implementation.
  Retain workflow_owner/check.py and state_steps/transaction_recovery.py
  for custody, refusal, interruption and recovery. web_console's kind
  names and runhost/data_host must agree on the new control actions.
  Preserve data_steps/control_vectors.py, control_workflows.py and the
  exact Unicode table regeneration at data_steps/check.py:155 onward.
* events, events_schedule, events_emit_serve, events_dispatch and
  events_agents connect topic_jobs and topic_jobs_serve to one scheduled
  offer, matching receipt and guarded spawn. topic and topic_permission
  install the settlement path. Keep topic_jobs generation and second
  decision traces, topic_permissions replay, topiccli and schedules.
  routine, routine_bound, routine_grant, routine_loopback and routine_serve
  require explicit revision-bound deactivation. Keep routine/bound.py.
* delegate:328,563,604, turn_proposal, tui_desk and work_control_serve
  and work_control_server bind review to the live proposal, principal
  and target. Keep turn_proposals/check.py:327,392,441,516 and mutations
  for decision races, stale review and recovery. model_defaults passes
  quiet resolution to research. Keep configured model refusal and the
  research manager fixture. apple enables signed effects. Keep apple_read
  and apple_effects fixture, fault and mutation tests.
* Outside these hashes preserve knowledge_handover sink refusal, calendar
  loopback retry, agentquota teardown and the compiler-only probe changes
  with their failing diagnostics. The nine guide edits (apple, gmail,
  node, package, research, routine, run, web, workflow) create no new
  root or operator. Keep tests/help_guides/check.py:120–131,205 onward,
  its independent vocabulary, skill/help byte comparisons and mutants.
  Preserve flowgraph's valid ID lookup versus malformed usage distinction
  in flowgraph-validation-contract.md and the planhost file controls.

## Exact report delta

The report is stale once the two structural failures are repaired.
At docs/migration/noko-p3-ledger-discrepancies.md change only these
seven digest cells after review. Preserve findings bytes. Before the
whitespace fix B's inputs digest was
`9b3cafc59dfbc9971dedc6a89e1a2bcdf32378566c4a444a915b10fe82d1d76b`.
Use the final values below. Stop for review on any other difference.

| Line | Group | Required SHA-256 |
|---|---|---|
|68|capabilities|d9c460bf7875f189b2ef2180752b81bdd4641ea20fcf0e6931eda7e1b99a382c|
|69|cli-differences|0703163a5a1c1d5ea4d653ab65bff23f091675f4ece81435164de62e0db1723b|
|72|dispatch|c2867a33815790226f7a7d7fc76cbbf49dd49ee468bfff66c09b665aa1180fba|
|75|inputs|bac6dc11faa39683bfe924e0bcb0d777a1883de01c1ec582bf082636a152c1f4|
|80|reverse|e101bae11cdbf78b2fe4a481a52244d9b0258e955f04b36918826760cc3e9dd8|
|81|service|c63ec5ade120ebf87cca577cf1d3457bed5e7d1848fbb8ec78e52c451682a550|
|83|witnesses|441ee31d73ddc6330425e7c5660996b77ae78f7f31f9f1a513e224afd1a24f9b|

Reconstruct by key, using audit.encode including its newline. Do not
copy a generated table. The structural checks and the following
independent projections bound what may change.

1. Of 140 retained exits only B24,26,29,91,101,129 change span hashes.
   Three fallback spans now include inner exits. Reverse command count
   stays 540. Apply the order mapping to dispatch arrays, inserting
   package [21,23,24], workflow package [22,25,26] and workflow validate
   [100,101] as the full arrays. Exactly 109 rows change. Preserve every
   original edge, registry ID, status and scenario occurrence.
2. Reapply the exact-or-space-delimited prefix rule at audit_ledger.py:
   1022–1031 for 242 changed capability branch_candidates and 17 changed
   CLI difference branch_candidates. Explicit branch citations move for
   11 capabilities (eight graphql leaves, worker, worker status, workflow
   versions) and 14 differences (both worker spellings and D48–59).
   Only the eight graphql leaves and workflow versions propagate branch
   citations into nine scenario consumers at 1824–1829. Keep all pinned
   scenario and assertion data.
3. Eight capability selector lists differ. Plugin action, download and
   exec move main:73 → 72 #7df38fb45c7e57af. Inspect, usage and status
   move request.odin:86–88 → 97–99 with identical hashes. Workflow
   validate and workflow manifest validate both acquire parse:100
   #75784b152c823661 through leaf matching. Only the former can enter
   B100. The latter takes main:632–635 to pkgcli.workflow_process_main.
   Neither candidate gains a positive assertion or explicit branch.
   Description claims at 555 precede durable status. Preserve that order.
4. Of 48 witnesses only gather-case moves, retaining verify:data-steps
   as an aggregate literal candidate. Only service 1162's candidates
   change. Keep server 903 separate. Preserve the eight parity partitions,
   obligations, frozen population, triage, replacements, deferred and counts.
   No operator, catalog projection, clispec constant, overlay or join source
   changed. Keep 157 ordinary (140 inline + 17 named), two projections at
   68–69, 159 ordered IDs, JOIN_FIRST 119 + 40, the 151-entry prefix
   digest and exact eight-row suffix, effects and grants. No ordinal,
   constant or historical allowlist change.

## Whitespace and acceptance

The complete initial `git diff --check a721a5c3 HEAD` diagnostic is
recorded below (exit 2, plus lines shown with spaces escaped).

```text
docs/migration/effective-plan-validation.md:39: trailing whitespace.
+\x20\x20\x20
docs/migration/effective-plan-validation.md:42: trailing whitespace.
+\x20\x20\x20
docs/migration/effective-plan-validation.md:46: trailing whitespace.
+\x20\x20\x20
odin/pkgstore/local/release_darwin_test.odin:69: new blank line at EOF.
odin/topicmemory/arguments.odin:37: new blank line at EOF.
```

Remove exactly three ASCII spaces on each listed Markdown line and
one final LF from each Odin file, retaining the LF after the brace.
These are formatting defects only. Require byte equality outside these
11 deletions and the following final SHA-256 values in diagnostic order.

```text
5a6a9fcf2081b75224553b2b601371cd78ba0ca49a9c586d3a43000b688760bf
191007fa484cf953d739001580042f447511d47ba413557e97a9ec1aea1aa036
802be090458f07859fde461ed728f5b278351032a3a71bfcae0d2abcd26329f8
```

In scripts/migration/test_audit_ledger.py beside :349 retain all 26
tests and add focused regressions. Assert 143 exits and the exact
ordered spans, predicates and expressions in the dispatch table,
including both fallback slices, the three unique roots and reverse
arrays. Assert the two validate candidates remain open and distinct
from direct evidence. Check gather-case coordinates, digest and service
link. Mutate its ordered payload and receipt reason separately via
Sources and require stale witness. Swap an inner package slice, bypass
claims_validation and redirect the public adapter separately, requiring
the exact route assertions or dispatch comparison to fail. Keep the
existing root mutations' specific diagnostics. The old setup fails
before these positives, then the old report fails the copy at :478.
Require clean positives and retain the service and findings mutations
at :479–484. Only this test file, the two structural edits in the audit,
the discrepancy report and the three whitespace files accompany this
design. No dependency repair, new runtime behavior or proof edit.

Inspect the staged diff against A with `git diff --cached --check a721a5c3`
and require `git diff --check a721a5c3 HEAD` exit 0 after commit.
The sealed verify node runs the following batch once in the foreground
with inherited internal roots, private HOME and scratch, ODIN_CHECK_RELEASE
unset and scripts/check_modes.py unchanged.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 \
  verify:migration-ledger verify:operation-check verify:check-modes \
  verify:safety verify:help-guides
```

Record runner and task final statuses and complete log paths against
that commit. Require all zero, independent repeat reads, keyed audit.json
path and printed hash, full help and safety controls and all 12 operations
with zero failures or unrun cases, including row probe sanitizers.
Use only signed-out, private, PTY, loopback and offscreen fixtures.
No formal gate ran during design. The coordinator owns --all at integration.

All 2,315 runtime comparisons stay open (1,692 capabilities, 394
replacements, 61 deferred, 110 service and 58 differences). Keep 1,375
frozen IDs, 292 frozen and 301 historical CLI identities, 46 exact,
one parent and 11 absent joins, 1,514 scenarios over 912 references
and 1,585 targets with both original relation hashes. Preserve D48
paging, D49–59 including provider save, ask confirmation races, installed
client lifecycle and input, server custody, takeover, repeat authority
and joined shutdown, and durable mixed-route Gather recovery. Local
proposal tests and public adapters do not settle those obligations.

## Focused diagnostic log

Complete output of the final offline diagnostic, stored here in
`docs/migration/migration-consumer-audit.md`. The probe caught and printed
both baseline exceptions, enumerated root matches and checked this
document's whitespace and digest lengths. Probe exit 0.

```text
dispatch registry.dispatch: serve root order or uniqueness changed
gather-case stale witness: tests/data_steps/check.py:222–235 (local Gather orders receipts and rejects a changed item)
root positions [('serve', [34]), ('worker', [48]), ('service', [133])]
design whitespace and seven digest lengths OK
```
