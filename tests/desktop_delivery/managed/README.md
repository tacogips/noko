# Private desktop generation model

The reviewed contract is in [Approved generation for private desktop launches](../../../docs/migration/desktop-approved-generation.md). The model covers authority from independent owner approval through child start and physical release. The existing installer, owner-election and handoff models still cover their own obligations.

## Trace mapping

`s.installed` and `s.pin` reference this table. The sequence and committed receipt transaction are independent comparisons even though the nominal fixtures assign one transaction to each sequence.

| Reference | Sequence | Current | Previous | Committed receipt |
| --- | ---: | --- | --- | --- |
| 0 | 0 | absent | absent | absent |
| 1 | 1 | A | absent | A install |
| 2 | 2 | B | A | B upgrade |
| 3 | 3 | A | B | A rollback |
| 4 | 4 | absent | absent | removal |

A and B share the same protocol and differ in both role digests. For each role the nominal identity is the pinned object. An inode mismatch selects a second object with the original bytes. A byte mismatch supplies the other generation's bytes independently of object identity. Metadata mismatches leave the inode and digest comparisons matching. Tree, Contents and MacOS identities, held original descriptors and resolved names have separate comparisons. Owner 1 and owner 2 denote distinct launch identities. Each successful owner approval captures a fresh launch incarnation, even if an owner label recurs.

`last.op` identifies the action. `arg` and `input` carry its arguments. For approval those are owner and selected receipt, and `approveUnreviewed` carries the missing retained approval input. For forward cuts they are the cut argument and injected observation code. Election arguments are Elected (0), Attached (1) and Refused (2). Selection arguments are Catalog (1) and reviewed Source (2). The latter represents Instance Run, Concurrent, Reload and Settings, which use the same early generation check. Flush arguments are partial (0), complete (1), would block (2) and IO failure (3). For `disturb`, `arg` carries the persistent observation code. For `restoreNames`, it identifies the preceding image mismatch. For `join`, `arg` is NOT_STOPPED (0), confirmed physical join/reap and clean acknowledgement (1), joined without acknowledgement (2), or abnormal exit after join (3). For `reconcile`, the integers encode independently reviewed clean status and independent confirmation that an incumbent has left. Delivery carries the pre-operation installation reference. Other unused argument fields are zero.

`last.observed` is the pre-cut observation reference. A zero denotes exact evidence at that cut. `s.drift` retains a persistent mismatch, independently of its detection. The canonical observation is the nominal fixture with the indicated mismatch. For the stale rollback event, the expected and observed receipt references also retain the different Previous slot and transaction. A sequence-only fault is separately injectable while the current pin agrees.

| Codes | Independent expected observations in order |
| --- | --- |
| 1–6 | retained reviewed result, clean committed nonempty status, Current pin, Previous pin, exact state/sequence, surviving receipt transaction |
| 7–10 | run, workspace, install root, private home identity |
| 11–19 | caller/peer credentials, parent PID and birth, child PID and birth, exact versioned frame, nonce/challenge binding, startup deadline, monotonic clock, contended owner lease, live channel |
| 20–22 | Current tree, Contents, MacOS identity |
| 23–28 | app inode, app bytes, app stable metadata, CLI inode, CLI bytes, CLI stable metadata |
| 29–34 | ordered member evidence, successful status cleanup, resolved app path, selected CLI path, CLI seal, pre-exec app descriptor continuity |
| 35–40 | same-session queued stamp, job time, original CLI descriptor continuity, managed classification, required launch handoff, retained stage sidecars |
| 41–43 | storage, icon, plist |
| 44–45 | forward cut blocked by the custody phase or by the latched session fence |

`life` records available (0), held (1), stopping and still held (2), or joined awaiting reconciliation (3). A clean release requires affirmative join and acknowledgement, no attachment, no fence or loss, and no remaining drift. A NOT_STOPPED outcome retains custody. Reconciliation requires independent review, physical join or idle drift, and independent confirmation of incumbent release after attachment. `lost` and `fenced` stay latched in the old session through reconciliation. `reconciled` marks release of a previously fenced session and permits delivery or a newly approved launch without resuming that old session. Independent idle inspection can clear drift after a clean join without setting `reconciled`. `fresh` records a distinct owner approved after the prior owner's fence and reconciliation. `noFreshRestart` requires that new owner to complete a child start. `last.decision` records the cutoff result and `last.contract` is the independent pre/post edge obligation used by `safe`. A refusal after possible delivery is indeterminate. Receipt of a fully transmitted Start frame can be observed after loss.

`phase` is the successful prefix. `effects(s)` decodes one-bit counts for exec, election, sibling publication, selection, Catalog reservation, pending ticket, slot, spawn, Intent, both acknowledgements and each frame's first and last bytes. `childStarted` is a separate observation. Cut selection and Catalog reservation are independent, as are pending publication, taking a slot and process spawn. Durable Intent and child reservation ordering remain covered by the existing handoff model. A replay consumer must apply event arguments and independent fixture observations before comparing its actual decisions, frozen observations, custody and effects after init and every action.

The in-lock `enqueue` cut at phase 7 consumes the synchronized same-session veto and the queued stamp. Physical drift introduced after the early checks is retained in `s.drift`. If there is no synchronized veto or stamp mismatch, enqueue publishes Pending and the service-thread `beforeSlot` check consumes the drift at phase 8, before any Slot effect. A `loseOwner` event synchronously latches the veto, so loss before enqueue refuses pending publication even with matching files.

The comparison projection preserves the equality result for each guarded field, including one isolated failure per comparison. For simultaneous mismatches, a representative failing observation suffices for the authority decision because the guard requires all applicable comparisons and a detected failure latches the fence. A pre-detection name restoration with changed identity, metadata or generation retains a mismatch. The queue and flush cuts use the continued exclusive-custody and pinned-name observation from the reviewed design. They assume a detectable custody or pin change for persistent storage or installation drift between full status checks. Exercise failure of that physical assumption separately in the native fixture. Full status failure and cleanup failure are independently injectable at status cuts. Individual partial flushes remain interleavable with loss and substitution, but once any bytes have been written the exact byte count has no further effect on the generation decision. This model follows one representative job per launch, with repeating successful jobs projected onto the same admission and send cuts. It keeps no per-attempt history or clock counter. Native tests still need actual process and descriptor identity, repeated jobs and one-use review, IO and frame parsing, byte/clock bounds and positive loose-mode classification.

## Negative control cuts

The healthy prefix executes ordinary transitions. Each control bypasses one rejection at the target transition and must violate the unchanged `safe` contract there. The phase in the table is the pre-event phase.

| Omission | Cut and expected unsafe effect |
| --- | --- |
| `original_app` | Challenge at phase 2 after app exec. Accept a running app whose original descriptor fails pre-exec continuity. |
| `original_cli` | First sibling at phase 4. Accept a selected CLI whose original descriptor fails continuity before sibling publication. |
| `pending_app_inode`, `pending_cli_inode` | Final Start Ack flush at phase 18 after a partial send. Replace one named image with a byte-identical inode and incorrectly complete the frame. The existing metadata and job-time controls use the same flush cut with their own observations. |
| `lost_owner` | Enqueue at phase 7 after `loseOwner`. Ignore the synchronized owner-loss veto and publish Pending. |
| `fenced_advance` | First sibling at phase 4 after drain and NOT_STOPPED. Ignore the synchronized fence and publish the sibling. |
| `fenced_approval` | After loss and physical join, before reconciliation. Ignore the unresolved fence and approve a new session. |
| `unjoined_approval`, `unjoined_delivery` | After drain and NOT_STOPPED. Skip the physical-release veto and approve or change the install while it remains held. |
| `delivery_drift` | Between install A and launch. Accept install mutation despite drift during idle custody. |
| `join_fence`, `join_drift` | Confirmed join after NOT_STOPPED, or after clean drain followed by an app inode change. Treat the join as clean despite the fence or drift. |
| `reconcile_review` | After owner loss and physical join. Reconcile without independent review. |
| `reconcile_incumbent` | After attaching and reaping the attached process. Reconcile without confirming incumbent release. |
| `reconcile_clean_idle` | With a clean idle install and no recovery outstanding. Accept reconciliation with no qualifying observation. |
| `reconcile_unjoined` | After NOT_STOPPED with independent app inode drift. Reconcile before physical join. |

## Coordinator commands

Run from the checkout root with fresh, separate random and directed trace directories under `.raven`. The evidence wrapper checks shared Veil readiness for each search. Preserve the checked commit, evidence key, versions, options, final exit and complete log for each command.

```sh
set -e
model=tests/desktop_delivery/managed/generation.qnt
python3 -B scripts/migration/formal.py raven quint check "$model"
python3 -B scripts/migration/formal.py quint run "$model" --backend rust --invariant safe --max-samples 1000 --max-steps 60 --seed 12345 --n-traces 1000 --out-itf "$random/{seq}.itf.json"
# Select the directed run declarations. The omit_run action is a separate negative control.
runs=$(awk '$1 == "run" && $2 ~ /_run$/ { names = names sep $2; sep = "|"; count++ }
    END { if (count != 19) exit 1; print "^(" names ")$" }' "$model")
python3 -B scripts/migration/formal.py quint test "$model" --backend rust --match "$runs" --seed 12345 --out-itf "$directed/{test}.itf.json"
python3 -B scripts/migration/formal.py raven quint verify "$model" --invariant safe

for property in noApprovedStart noMixedFirstRefusal noAppOnlyReplacementRefusal \
  noQueuedCliReplacementRefusal noStaleRollbackRefusal noLostOwnerFence noFreshRestart
do
  python3 -B scripts/migration/formal.py raven quint refute "$model" "$property" || exit $?
done

for omission in history clean current previous state receipt run workspace install home \
  caller parent child frame nonce deadline clock lease channel tree contents macos \
  app_inode app_bytes app_metadata cli_inode cli_bytes cli_metadata members cleanup \
  app_path cli_path seal original_app stamp job_time original_cli classification handoff \
  sidecar storage icon plist \
  pending_app_inode pending_cli_inode pending_app_metadata pending_cli_metadata \
  pending_job_time rollback_state lost_owner fenced_advance fenced_approval \
  unjoined_approval unjoined_delivery delivery_drift join_fence join_drift \
  reconcile_review reconcile_incumbent reconcile_clean_idle reconcile_unjoined
do
  python3 -B scripts/migration/formal.py raven quint refute "$model" safe --step "omit_$omission" || exit $?
done
```

Require all 19 directed `run` traces and the full Rust simulation inventory before verification. Require exhaustive `safe` and actual counterexamples for all seven reachability properties and every omission, using Rust first for refutation. Compare each omission trace to its intended comparison and cut. A failed command, incomplete log or 180-second timeout leaves the corresponding obligation open. Keep replay and native acceptance separate. Run these model obligations before dependent Odin changes, then replay against the current native guard and exercise the approved offline acceptance cases.
