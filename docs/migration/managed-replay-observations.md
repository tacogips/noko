# Managed replay observations

**Invariant.** Every new effect requires the same live authority and exact independent evidence at its consuming cut. An idle write requires released custody and equality with the owner's retained installation and physical inventory, including verified absence. Only reviewed recovery after physical release can clear a discrepancy. Recovery never grants launch authority. Preserve the frozen session, fence, loss and effects until the next successful approval. This refines the observation boundary of [approved generation](desktop-approved-generation.md) and [generation.qnt](../../tests/desktop_delivery/managed/generation.qnt). It adds no transition or exact algorithm.

## Diagnosis and decision

The supplied `genrep1-gaps.json` reports 60/61 controls, 118/1,019 complete traces and 29,290/61,216 matching rows. Its grouped cases total 11,203 unsupported rows. The remaining 20,723 unmatched rows need comparison again from init. The empty failures list does not establish that all later differences are secondary. For example, in sim/0 row 17 a drifted input write succeeds and row 22 refuses needed recovery. A wrongly advanced install or uncleared drift changes many subsequent inputs. Even an unsupported row with no differences is a failure.

There are two independent defects.

* The rollback control requires native `Refused/Previous`. The model records **5** for different exact state with equal Current. Both are required. The fixture correctly changes Previous, sequence and transaction together. In `odin/desktopjobs/generation_darwin.odin`, `generation_approve` calls `generation_full_fault` before `generation_review_fault`. The former reaches `generation_status_fault`, where sequence precedes Previous. The review comparator already checks Previous first. Do not change the receipts or translate State to Previous in replay.
* In `managed/replay/driver_darwin.odin`, `status_carries` suppresses damage that a pair of `Generation_Status` values cannot express. The native guard sees matching status. Delivery can accept and idle reconciliation returns Recovery_Needed. Simply removing the filter would still discard names and images. Empty slots also skip sidecars and member comparisons or collapse a nonzero tree to Current. The current API cannot satisfy these expectations by fixture changes alone.

The source and approved abstraction can agree with the following small production additions. Keep the existing status-only interfaces and diagnostics. No model, ledger, wire, installer, launcher or expectation change is required for guard replay. Actual collection of physical evidence remains a separate native obligation.

## Approval diagnostic

Keep release, owner, session and deadline checks first. In the approval call only, give a different Previous bundle priority over a simultaneous sequence difference after clean result, cleanup, matching valid nonempty Current and matching valid root. One narrow implementation is to refine a returned State only when both sequences are nonzero, differ, roots match and have nonzero inode, and Previous differs. Return Previous from the guard in that case. Preserve the original rejection on every path and all comparisons on success. Leave the shared status comparator, review equality and all other consumers unchanged. Cover root mismatch plus Previous, sequence alone, transaction alone, Previous alone, and sequence plus transaction without Previous (the existing fresh-owner test requires State).

Use the fixed receipt table in [managed README](../../tests/desktop_delivery/managed/README.md). References 0 and 4 have neither slot, with sequence 0 and absent transaction versus sequence 4 and removal transaction. References 1, 2, 3 are A/absent, B/A, A/B with their own sequences and surviving transactions. Reuse A's exact tree and both images at 3. For the rollback control install through 3 without launching, then request 1 as owner 1. Keep the directed stale run with its earlier joined session too. The requested pin and historical review come from the selected record, the current observation from the independent installed inventory. Never update the selected record to make a comparison pass. Requiring full equality to the owner's current retained result remains mandatory at the real launcher. Refuse stale selections in both directions, including equal bytes. An empty installation can never approve.

## Native idle boundary

Add a focused Darwin file in `odin/desktopjobs`. Keep fixed-size values and a single stable guard. Proposed public signatures, with all pointers borrowed synchronously, are

~~~odin
Generation_Idle :: struct {
    complete: bool,
    physical: Generation_Observation,
}
generation_delivery_idle :: proc(g: ^Generation_Guard, baseline: ^Generation_Pin,
    before: ^Generation_Idle) -> Generation_Result
generation_reconcile_idle :: proc(g: ^Generation_Guard, baseline: ^Generation_Pin,
    before: ^Generation_Idle, recovered: ^Generation_Pin, after: ^Generation_Idle,
    review: ^Generation_Review, incumbent: Generation_Incumbent_Exit = {}) -> Generation_Result
~~~

`baseline` is the retained owner snapshot for the installation, independent of the possibly much older guard pin. `recovered` is the independently retained permitted surviving result of reviewed recovery, never derived from `after`. In this model it equals the baseline by value. Use separately constructed before and fresh after evidence. A complete negative observation can report interruption, a changed root, failed contention or unexpected inventory. Missing evidence, nil inputs, an untrusted baseline or an incomplete read cannot establish a qualifying discrepancy or a clean result. Reject with Status, preserving the veto order below. Require trusted collection under owner serialization, valid distinct root identities, install bound to receipt.root, coherent clean baseline status and occupied role paths, files and member bindings. Empty roles and trees in the baseline must be zero. No caller-supplied fault, drift number, permission bit or test-specific enum enters the guard.

Implement one private idle difference function. Reuse `generation_status_fault(..., false)`, `generation_roots_fault`, tree and image comparisons and factor the file portion of `generation_names_fault` for reuse. Check opened and named roots against the retained roots and require independent lease contention even without a session. Idle has no child channel or peer. Do not call the active names check with a fabricated owner or live channel. Compare both slots and sidecars, and for occupied Current compare directory IDs, named and held files including stable metadata, both resolved paths, device/inode and SHA. Held here means an independently inspected original identity or retained discrepancy evidence under owner custody. Never dereference a descriptor closed at join.

**Empty Current requires a negative inventory.** A clean empty status is valid for delivery. Keep status receipt and both slot trees canonical. Reuse `physical.names.tree/contents/macos` and the named and held role fields, `physical.app/cli`, and the ordered `physical.status.current.members` as evidence of unexpected objects or residual observations against explicit absence. For empty Current, classify unexpected IDs, path, SHA, metadata, held identity and member entries individually **before** generic absent-tree rejection. Check sidecars_ok even with neither slot occupied (verified consistency of the relevant inventory, no requirement to manufacture a stage record or remove unrelated valid stages). A residual member in a before sample makes that sample inconsistent with clean absence. Never publish it as a clean installer result. Require the ordinary unmodified status check as well before declaring equality. Reject any other unexpected nonzero data. A complete empty walk returns zero role and tree fields, with positive receipt, root, cleanup, inventory and custody checks as applicable. No fictitious installed A, borrowed old launch pin, or substitution of Interrupted for another comparison. The model describes independent inequalities, including combinations impossible as a coherent installed tree. Native collection must fail closed on uncertainty. A synthetic inequality does not prove a filesystem can produce that isolated sample.

Factor locked decision helpers in the existing guard file so both entry families share vetoes and publication. Acquire the guard mutex once per operation, with all IO complete. Never nest public locking calls.

* Delivery checks Held/Stopping → Custody, then unresolved fence or loss → Fence, then discrepancy → Refused with that fault. Otherwise return Accepted. This only admits the owner operation. Installation advances once on actual fixture commit below 4. At 4 the finite external installer refuses exhaustion without changing guard results or inventory. Keep guard admission and external operation result distinct. Input writes never advance, even at 4.
* Reconciliation checks Available or Joined_Fenced, then if attached requires gone and the exact valid incumbent PID/birth, then a measured before difference unless Joined_Fenced, then a nonzero independent review with selected = retained = recovered receipt and matching fresh receipt, then full clean after equality to recovered. Preserve Custody, Incumbent, Recovery_Needed, Recovery_Review and specific after failures respectively. A failed lease probe can establish earlier drift only with independent custody reestablished for recovery. Never repair a live install or authorize a write from a failed probe. Success returns Reconciled with the measured before fault, sets life Available and reconciled iff fenced with a session. Only success clears fixture drift. Keep old owner, pin, request, effects, attachment, lost, fenced and fresh. Idle recovery after clean join leaves reconciled false. A new approval alone starts another incarnation, fresh only for a distinct owner after fenced reconciliation.
* Preserve `generation_delivery`, `generation_status_difference`, `generation_reconcile` and the status-only driver entry `apply` for existing callers. In particular `generation_replay_idle_status_cannot_represent_held_role_description` must still get unsupported, Refused/Recovery_Needed and drift 23. Add an explicit full-evidence replay entry using the same dispatcher with a required inventory source. Main uses that entry uniformly for controls and traces. Test the identical prefix through both entries and require Reconciled/App_Inode through the complete one. No branch on test name, row identity, expected result or prior failure. Missing collection remains a reported failure.

## Complete discrepancy matrix

Counts are grouped by operation and native observation in the supplied cases. Each row defines three independent obligations. Paths below are relative to `Generation_Idle.physical`. Compare to the corresponding baseline roots, status, or role file/image. Use the same single-field mutations for every operation. For 20–22 use the names fields on empty and the existing status.current fields on occupied. Exercise each independently. For empty bytes use a nonzero synthetic digest, for empty path a bounded absolute unexpected path with length and terminator. Compare absence directly, without first demanding a valid executable. For 40 set sidecars_ok false. For 29 mutate only the ordered member record, leaving independent image evidence alone.

| Code and native fault | Field changed | install | inputWrite | reconcile |
|---|---|---:|---:|---:|
|7 Run|names.named.run.inode|253|269|259|
|8 Workspace|names.named.workspace.inode|233|217|233|
|9 Install|names.named.install.inode|263|307|285|
|10 Home|names.named.home.inode|259|293|247|
|18 Lease|names.lease_contended|210|191|181|
|20 Tree|names.tree or status.current.file inode|89|68|70|
|21 Contents|names.contents or status.current.contents inode|95|66|74|
|22 MacOS|names.macos or status.current.macos inode|56|67|53|
|23 App_Inode|names.app_named.id.inode|94|110|113|
|24 App_Bytes|app.sha|149|132|123|
|25 App_Metadata|names.app_held.metadata.generation|446|422|463|
|26 CLI_Inode|names.cli_named.id.inode|133|163|140|
|27 CLI_Bytes|cli.sha|109|123|109|
|28 CLI_Metadata|names.cli_held.metadata.generation|431|468|421|
|29 Members|status.current.members[3].digest|88|74|65|
|31 App_Path|app.path and valid path_len|484|493|483|
|34 Original_App|names.app_held.id.inode|8|5|10|
|40 Sidecar|status.sidecars_ok|96|84|81|
|41 Storage|status.current.members[5].digest|81|72|87|
|42 Icon|status.current.members[7].digest|88|88|79|
|43 Plist|status.current.members[1].digest|88|80|82|

Also handle **37 Original_CLI** symmetrically via names.cli_held.id.inode even though absent from these groups. A retained phase after join permits 34 and 37 during idle, including after later removal. Keep 2 Interrupted, 3 receipt.current.digest, 4 receipt.previous, 5 receipt.sequence and 6 receipt.transaction on the real status path. At zero sequence an unexpected Previous can also violate state validity. Keep the native status diagnostic and separate physical code, never fix up other receipt fields to hide the conflict.

## Deterministic inputs and legal cuts

Keep `generation_replay.py` as the independent oracle. Only op, arg and input cross the existing six-hex-character packet per row. No routing by digest, trace, expected state or outcome. Use a new zero guard per trace, a retained fixture inventory and independent sample, deterministic distinct owner identities, a fresh nonzero session per approval attempt and the actual returned request. Keep the fixture's fixed stamps, times, tickets and incumbent. Never assign actual state from delivery arg. Check it against the pre-operation inventory. Preserve strict ITF schema, metadata, hashes, exact inventories, 2–61 rows, packet and transcript limits and failure on unknowns. Validate the native stream against its own pre-state too. On divergence report the first mismatch and continue comparing the tail where possible, with no resynchronization or credit for missing rows.

Init occurs once at index zero. Unused fields are zero. Install/inputWrite take installed 0–4. Reviewed approval takes owner 1 or 2 and input 0–3, even while blocked. Unreviewed is idle with installed input including 4 (step uses owner 1). Untrusted entry always attempts Managed without handoff. Disturb requires life other than 3, no prior drift and code in 2–10,18,20–29,31,34,37,40–43. Require phase ≥2 for 34 and ≥4 for 37. Restore only the matching persistent 23/24 or 26/27 outside life 3, retaining changed metadata 25 or 28. Loss requires Held or Stopping and no previous loss. Drain requires Held. Join requires Stopping and arg 0–3 for Not_Stopped, Clean, Unacknowledged, Abnormal. Reconcile takes (reviewed,gone) = (0,0), (1,1) or (1,0) when attached. Allow attempted refusals. ObserveStart requires phase 10–19, Held or Stopping and no prior child start. Only phase 19 may succeed, including after loss. Do not inject an admitted shortcut.

Forward rows require Held or Stopping and the exact current cursor. Zero fault allows every argument below. A nonzero direct injection requires Held with zero drift. In ordinary step it uses Source for selection, complete for flush and zero otherwise. Keep all existing allowed argument bounds and directed controls. Let F = 2–10,18,20–30,40–43.

| Phase | Call in desktopjobs (generation_ prefix) and argument | Direct nonzero input |
|---|---|---|
|1|exec|F|
|2|challenge|7–19,30,31,34,38,39|
|3|election, 0 Elected / 1 Attached / 2 Refused|F + 34|
|4|sibling|F + 32,33,34,37|
|5|select, 1 Catalog / 2 Source|F + 34,37|
|6|job_check_full Catalog_Before_Reserve, Catalog only|F + 34,37|
|7|enqueue|35|
|8|job_check_full Before_Slot|F + 34,37|
|9|job_check_full Before_Spawn|F + 34,36,37|
|10,13,16|queue Intent, Prepared_Ack, Start_Ack respectively|25,28,36|
|11/12,14/15,17/18|flush same phases, 0 partial / 1 complete / 2 would block / 3 failed|25,28,36|

Direct fault legality does not restrict persistent drift. Carry the actual disturbed sample through challenge.full and send.full as well as names, even on a retry. Enqueue consumes only the synchronized veto and stamp. Preserve drift for beforeSlot. Use peer.uid, peer.parent.birth, spawned.birth, exact_frame, reply_session, now at deadline and now before issued for 11–17. Use names.channel_live for 19, status.cleanup_ok for 30, resolved_app for 31, selected CLI path and sealed for 32–33, stamp.selection_generation for 35, zero spawn time or send time at deadline for 36, Ambiguous entry and absent handoff for 38–39. Keep fast names and full samples consistent.

Record the pre-cut measurement separately from the native result. Approval summarizes missing review as 1, then drift, absent installed Current as 2, different Current as 3, different exact receipt as 5, else 0. Delivery, join and reconcile record pre-drift even on veto or recovery. Forward observation uses lost Channel 19, Fence 45, Custody 44 in that order, then persistent drift except at enqueue, otherwise injected input. Disturb/restore record the resulting discrepancy, loss 19, untrusted entry 39, init/drain/observeStart zero. Derive measurements from actual fixture changes and pre-view, never expected fields. Preserve verbatim fault checks including join without loss. Check exact idle faults additionally in native tests. A loss can independently invalidate the channel on join.

Project all state after every call from generation_view, generation_pin, generation_request_view and the fixture. Check full frozen pin, session, owner, receipt, request session/serial, route, ticket, partial and started. Track the 18 effect bits from successful operations and actual writer invocations. Source skips reservation. Attached stops fenced at 3 without election publication. Refused election stops without adding a fence on clean evidence. On stopped retries retain custody and latch newly detected drift. Each permitted flush calls the synchronous writer once with exact phase and ticket, veto calls it zero times. Partial sets bytes and retains the partial cursor, complete sets bytes and sent, would-block retains progress, failure stops fenced. Once Intent bytes exist denial is Indeterminate. Never roll back effects. Only complete Start delivery permits the separate child observation. Keep all 21 transcript columns, edge_contract, frozen checks, effect_mask comparison and unsupported failure handling.

## Control acceptance

Require the exact 61 unique omit_ names and unchanged healthy prefixes from control_inventory. Preserve separate Quint omission refutations. Native controls always exercise the intact guard. Check every prefix and target including unchanged effects, installed, phase, route, pin, owner, fresh, attachment, loss, drift and childStarted, no reconciliation and exact life/fence. Controls 1–43 use the exact Generation_Fault ordinal and name in FAULTS. History (1) refuses at idle, life 0 unfenced. All other base controls refuse from Held into life 2 fenced. Their targets are

| Pre-phase | Codes |
|---|---|
|1|2–10,18,20–22,24–25,28–30,40–43|
|2|11–17,19,31,34,38,39|
|4|23,27,32,33,37|
|7|35|
|8|26|
|9|36|

Five pending controls target phase 18 after a partial Start Ack. Disturb 23 or 26 then complete with input zero, or directly inject 25, 28 or 36 on completion. Require Indeterminate with the corresponding exact fault, life 2 fenced and no final write. The remaining thirteen require these results. All decisions are Refused except the two joins.

| Control suffix | Pre-phase/life | Native fault | Post-life/fenced |
|---|---|---|---|
|rollback_state|0/0|Previous|0/no|
|lost_owner|7/2|Channel|2/yes|
|fenced_advance|4/2|Fence|2/yes|
|fenced_approval|4/3|Fence|3/yes|
|unjoined_approval, unjoined_delivery|4/2|Custody|2/yes|
|delivery_drift|0/0|Status|0/no|
|join_fence|4/2|ReconcileRequired / None|3/yes|
|join_drift|4/2|ReconcileRequired / App_Inode|3/yes|
|reconcile_review|4/3|Recovery_Review|3/yes|
|reconcile_incumbent|3/3|Incumbent|3/yes|
|reconcile_clean_idle|0/0|Recovery_Needed|0/no|
|reconcile_unjoined|4/2|Custody|2/yes|

## Boundary for concurrent jobs wiring

The idle additions belong to owner admission only. In `odin/cmd/noko-app`, generation_open and generation_accept_handoff already establish the managed guard at Election. Borrow generation_handle's guard pointer and session, generation_observe for full samples, generation_observe_names for fast checks and generation_control for loss/stop. Keep the host stable through physical join, generation_finish and checked generation_close. Never copy the guard, recreate approval in Jobs or hold a jobs lock during owner IO.

Use generation_startup_check before election and first sibling resolution, then generation_election and generation_sibling with freshly checked results. Only Elected continues. The inspected desktop_jobs_start calls open_elected → open without a managed binding. Add a distinct managed elected entry taking the same owner/runtime/supervisor/allocator/hooks plus a required borrowed guard, session and observation callbacks. Validate before desktop_sibling and before Jobs publication. Keep loose callers separate. Use generation_preflight for non-worker checks, generation_select for a reviewed request, carry its session/serial through Catalog reservation or Source selection, Pending and Slot. In launch place generation_enqueue under publication locks before j.last_ticket or pending publication, after fallible preparation. Preserve existing ticket replay protection and cleanup. Use the full cuts above outside locks with fresh stamp, time and stop checks. Use generation_queue and generation_flush with generation_write_channel for each authority frame and retry. Only the bounded nonblocking writer runs under the guard mutex. Keep real Catalog/Reload Admitted semantics separate from the representative replay. Use generation_forget only after abandonment or settlement. Preserve cancellation, drain, NOT_STOPPED retention, reaping and all existing owner, grant and durable handoff checks. These wiring changes are separate work.

## Completion evidence still required

Add independent regressions for every matrix cell across empty, occupied, rollback and removed inventories where legal, plus 37, missing samples, stale owners, dirty after, invalid review, attachment and recovery followed by fresh approval. Exercise nonzero residue without counterfeit status, failed and successful recovery, and negative packet/cut mutations. Preserve all existing driver and Python tests. Require zero unsupported, zero differences, 61/61 native controls and 61,216/61,216 rows across the pinned 19 directed and 1,000 simulated traces. Keep the original failing evidence. The coordinator owns scoped checks, importers, safety, package and check-mode gates, applicable sanitizers, unchanged model and proof obligations, current replay, independent offline acceptance and final integration. Reuse only intact matching evidence and record complete log paths and final exits. This is source analysis only. No verification verdict is claimed.
