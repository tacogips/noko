# Hook fixture lifetime and phase 3 decisions

Design at `0dd2b85dc2c5a6ece7ad1b7eab449c5600ba29c0`. Only this document changes at design time. Implementation changes [the process harness](../../tests/hook_intake/process/check.py) and [the central ledger](noko-open-findings.md). Keep controls in the harness or a sibling imported and called by it. No product, submodule, proof, parent driver, task or compile mode changes. No local review findings were present.

## SVC-S32

Confirmed check defect. The harness owns the objects. The hook command cannot remove references from its Python parent. At process/check.py:78–79,100–120,1728–1756 the only retirement is a matrix-wide sweep, repeated at exit. Even a successful wait or close leaves a strong reference. A final empty list proves nothing about peak retention.

### Reproduction

At the design base, load the unmodified module with runpy, give cli's globals a private WORK and BASE_ENV with private HOME, and repeat three times against a private IPv4 loopback listener. Run cli('/usr/bin/true'), open_client to the listener, accept and close the peer and close the client as exchange does. Inspect both lists before cleanup and fail on either nonempty list, with cleanup in finally. Each iteration added one exit-0 process and one socket with fileno −1. The last sample held three of each. Only fallback returned both to zero. Complete log `.raven/completion/s32-invariant.log`, exit **1**. This reproduces object retention even without a descriptor leak on success.

Separately connect with open_client to an ephemeral loopback socket bound without listen. The observed timeout left one registered socket with live fd 4 until cleanup. Complete log `.raven/completion/s32-refused.log`, diagnostic exit **0**. An earlier exploratory run (`.raven/completion/s32-before.log`, exit 0) queried the listener after close and got EBADF, so contributes no failed-connect evidence. All three logs are under this checkout's .raven. These are foreground Python observations, no gate result. For repeatable regression inject the connect exception instead of depending on OS timing.

### Ownership invariant and repair

Each acquisition has one responsible owner until retirement. LIVE and SOCKS index only outstanding obligations. For this matrix each count is at most two, independent of request count. The two-owner race has two children and up to two clients, queued-peer has one child and two clients, and ordinary exchanges are serial. Both registries must be empty between case/target invocations, even on exceptional unwind. A failed release must fail the run and remain actionable where recovery is possible. Preserve the original exception and report secondary errors.

* Centralize registration and retirement by object identity. Guard membership, removal, snapshots and peak measurements with one lock for the two client threads. Never hold it over blocking I/O, wait or join. Register immediately after acquisition, protect acquisition against failed registration, and check bounds at insertion. Keep strong references until release. Only the owner releases during normal execution. Make repeated retirement harmless. Keep cleanup as an independent fallback over snapshots after workers quiesce, including at exit before private directory removal. Never clear a whole registry to simulate release.
* At 314–324,380–427,624–637 and 1492–1547 protect every Popen from the moment it succeeds. Retire cli in finally and Intake on finish, failed start and close, including failed registration writes, malformed announcements, held stdin and timeouts. Move Fixture.run's start inside protection. Preserve communicate, exit status, pending bytes, report, elapsed timing and reply before retirement. On abort kill only a still-running owned child, wait with a bound (keep the 10 s fallback), and independently close every remaining parent pipe, even after a wait error. Never signal a reaped child. A completed communicate needs no second kill or actual reap. Detach the retired Intake.p after saving results. Keep the deliberate stdin shutdown, and report unexpected close failures. Never lose the handle on failed reap.
* At 283–309 wrap socket setup through connect and setsockopt in rollback. Transfer to the caller only on success. Pair close and unregister in exchange and all custom clients (1283–96,1388–94,1425–32,1442–49). Protect both direct sockets at 835–862 from creation, including bind/listen errors. Retire the probe before starting the requested-port child. Preserve the stopped-child cancellation and resume sequence.
* At 1496–1547 register independent cleanup for both raw pipe ends, the direct child and each accepted client as acquired, including partial setup. Use nested finally or ExitStack with one-shot ownership of write_end. Keep it open during the blocked-report assertion, close it once before reading EOF, and retain the early peer-release check. No one cleanup error may bypass the other closes or reap. Retire after communicate before later assertions. Raw fds are separate from Popen streams.
* At 1592–1624 track started threads, abort a broken barrier and stop unfinished owners on failure so clients unblock. Join every started client on all paths with bounded waits, including partial launch and first join failure. Retain all client errors, attempt both owner closes and fail on any survivor. Never sweep concurrently with registering clients or continue to another case on incomplete teardown. Keep thread-local socket release in finally.
* At 1732–1756 bracket **each** fn(path,label), including faults, in finally. Check zero on entry and on return or exception **before** emergency cleanup, record peaks, report residue as failure, drain outstanding resources and require zero again. Stop on failed cleanup. Retain ordinary failure aggregation, keep-going, selection and abort semantics. Keep outer finally and atexit as last resorts. Thus each local release subtracts its own acquisition and sequential iteration cannot accumulate past work.

### Discriminating tests

Invoke additive lifetime controls from the ordinary process gate after private setup, outside CASES and its counters. Use explicit failures active under Python optimization too. Run the same controls against the base helpers in private scratch and the repair. Measure actual objects independently of registry membership.

1. Repeat successful cli and loopback exchange at least three times within one case, checking zero after **each** operation before any sweep. Retain test handles to check child return, closed pipes and invalid socket fd. Use an event-driven bounded peer and join it. Exercise repeated finish/close cleanup without re-signalling. The old first iteration retains both objects. A case-only clear must fail.
2. Inject failure after socket creation, after spawn before announcement, during communication (timeout), and after opening the first queued client. Exercise a partial race start and a client exception. Use owned pipe-blocked helpers or real local fixtures, deterministic events, bounded waits and unconditional test teardown. Verify original error, child collected, streams and both raw ends closed, sockets closed, no surviving clients and zero registries before fallback. Force one cleanup operation to fail and verify the others still run and the failure is visible. Leave one deliberately tracked resource for an isolated fallback control and prove detection before cleanup and idempotent recovery. Check that omitting either removal or merely dropping handles fails.
3. Keep the ordered 15 bin registrations and sole fault-injection registration at 721–1629 exactly. Compare names, kinds and actual dispatch against the original inventory per selected mode. Full ordinary gate requires 15 debug runs and one fault run with no SKIP. Preserve both profiles, every matrix assertion and all fault scenarios at 1630–1684 (four crash points, three full, two precommit cancel, committed cancel, dead-letter and restart chain). Check the two-child and two-client peaks occur in their respective cases without requiring simultaneous race connections. Keep tests/hook_intake/check.py:242–251 and all preceding package, proof, replay, mutant, native, link and build requirements intact.

## Ledger evidence

At [lines 3–30](noko-open-findings.md#L3) the original table records claims without dispositions. This is missing reconciliation, no new product failure. Preserve the entire six-column table byte for byte, including original truncated locations. Add a short pointer above it and a separate Markdown **list**, one entry per phase3 ID in original order, outside the table. Use explicit verdict, current source location, reason, linked report and named check or diagnostic per entry. Include the accepted revision key below for each group. Keep classification as historical provenance. Do not add pipe rows or reclassify anything. The preliminary five-ledger patch (prepared, unaccepted) concerns a different inventory and supplies no verdict here.

I read the four accepted, merged records under `/Users/taco/gits/tacogips/noko/.raven/completion/round-1/p3audit-<group>.json` and each referenced checks.json and implementation-review.json. All match the commits below, passed with no missing or failed tasks, approved with no findings. Every changed file compared equal to this base using git diff from each checked commit restricted to its delta from 6464b7eb. These are **prior** results. Complete log directories below are relative to `/Volumes/NVME 4TB/builds/raven/`. Each listed task and verify:packages exited 0. Use the JSON log field for each filename.

* [Process](p3audit-process.md) `387e67d28b97b6f16ab8cbfbd214aab61e813e61` — `r1-p3audit-process-81069571a18f449f/checks.404rmhun/`. verify:configuration-admin, verify:graphql-models, verify:graphql-rerun, verify:sandbox-run, verify:verdicts.
* [Engine](p3audit-engine.md#implementation-and-regression-evidence) `a0c3a91d039f46138f815e5ecf9c9faef8740660` — `r1-p3audit-engine-dea8e2c91e706932/checks.ydt743ei/`. test:planhost, test:runhost, test:runstore, verify:safety.
* [System](p3audit-system.md#implementation-evidence) `a66d190d4a5158f39430cf9a293b61c7c5676aff` — `r1-p3audit-system-34b538f86aaeca93/checks.ogw70feb/`. verify:plugin-exec-acquire, verify:terminal-control, verify:safety.
* [Harness](p3audit-harness.md#audited-harness-claims) `fb55f4d7d71605532cad07225b57084522e41b5d` — `r1-p3audit-harness-503960db8cbe9b7a/checks._8i1eoly/`. test:flowgraph, test:window-quick, verify:app-shell, verify:app-topics, verify:graphql-diff, verify:web-editor, verify:worker-settings.

### Decisions to carry forward

Use each linked report's original line references, controls and implementation evidence. The following are check repairs unless qualified. Earlier repairs at `541cb378` refute a **present** defect while preserving the historical witness. Do not label a historical failure fictitious.

* APP-PLAN-124 — stale. app_shell/harness.py:36,39 and mise.toml:6663,6701 agree on 33/23. Harness comparisons reject 30/21. Shell admission only.
* REQ-services-10 — app_topics/cleanup.py:71 settle fences late launches and observes the directory lock even before logging. Five lifetime controls under app-topics.
* CONNECT-P18-020 — earlier repair. web_actions/http.py:131–144 closes the raw fd on fdopen failure. Harness comparisons give EBADF and preserve exception identity.
* DOC-R85 — earlier repair. web_editor/judgments.py:74–101 masks exact paths while retaining duplicate and memory rejection. Harness permutations and web-editor.
* DOC-R89 — earlier repair. flowgraph/tests/check.py:61,284 and diffgraph/check.py:52,214,250 use 1800 s and reject timeout as refusal. Harness allowances, flowgraph and GraphQL diff.
* ENG-R086 — runhost/prompt_issue_test.odin unwinds partially attached host and session. Runhost allocation sweep and early return.
* ENG-R093 — runstore/committed_test.odin and family_disk_test.odin refuse incomplete replay/singleton workspaces before create. Runstore prefix controls.
* ENG-R094 — runstore family_disk, review_store and reconcile test rigs check each acquisition. Runstore 9/5/4 refusal sweeps.
* ENG-R095 — runstore V2 tracks acquisition independently of fd value. Runstore isolated fd-zero and repeated-finish sentinel.
* ENG-R105 — runhost/gitfinal_proc_darwin_test.odin prepares checked input before launch. Runhost refusal and 500 ms partial-write controls.
* ENG-R108 — planhost/cli/cli_write_darwin_test.odin closes the alias on setup failure. Planhost dup, mode and join controls.
* ENG-R141 — stale. runstore/check.py:250–252 separates replay-unarmed-tree and replay-unarmed. Standalone layout probe and runstore refusal controls.
* ENG-R146 — runhost cancel, monitor and gitfinal release fixtures guard script and allocation failures before use. Runhost write, close and allocation controls.
* REQ-documents-07 — earlier repair. worker_settings/check.py:69–194 and web_settings/check.py:75–200 preserve 1800 s. Web scratch relocation since the audit changes no timeout. Harness allowances and worker-settings.
* SVC-D154 — original owner finally already repaired. graphql_models/check.py:333–368 additionally stops descendants and drains only owned processes before cleanup. Models v3 fault controls.
* SVC-D163 — owned.py:272 settle_all caps each stream at 1 MiB, drains excess and withholds both outputs on overflow. Verdicts, configuration-admin and rerun controls.
* SVC-S32 — confirmed, open here. Link this design and the actual before/after evidence. Record repair only with passing implementation evidence. Leave independent acceptance to the coordinator.
* REQ-engine-14 — stale. durable_window/unit_check.py:43–48 and window_verification/run.py:39–40 use 50/96. Quick gate and rejection of 49/51.
* SYS-B51 — sandbox_run/check.py:76,103,587 isolates sessions and verifies group ownership. Sandbox timeout and foreign-group controls.
* SYS-R155 — pluginexec/local/local_darwin_test.odin makes archive growth fallible. Plugin-exec-acquire short-write, padding and digest controls.
* SYS-R160 — tui/desk_darwin_test.odin guards positive child ownership and reaps on timeout. Terminal-control refused spawn and stolen wait.
* SYS-R174 — same desk fixture bounds overlapping waits and relinquishes lost status. Terminal-control interruption and lost-wait cases.
* SYS-R182 — pluginexec/local/recover_darwin_test.odin uses registry URI encoding. Plugin-exec-acquire special paths and negative controls in both scopes.

Separate unverified runtime scope explicitly. These four records do not certify full app-workflows, app-instances, web-instance-actions, web-settings, anydoc or pdf-write journeys. Refer gaps or conflicting later evidence to the planner. No conclusion about overall completion.

## Acceptance

Compare the ledger to git show of the design base. Require identical ordered pipe lines and six fields, 23 unique phase3 IDs, exact one-to-one ordered list coverage with nonempty reasons and resolving links, and unchanged other rows including 71 phase4. The original has zero such decisions. Check missing, duplicated and foreign IDs fail this comparison. Keep all evidence outside the table.

On the implemented revision run only the assigned focused gates in the foreground with private runner scratch and HOME. Keep ODIN_CHECK_RELEASE unset.

```sh
unset ODIN_CHECK_RELEASE
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/reconcile.json verify:hook-intake verify:check-modes
```

Retain final runner status, finished report, revision, individual exits and complete log paths including the process transcript and before/after controls. Require clean inputs, no missing task, no skip, and independent review of the checked commit. Neither gate was run for this design. A partial log or failure leaves the item open.
