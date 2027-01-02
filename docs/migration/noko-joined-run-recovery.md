# Joined run recovery

First design at `8560d038`. Independent Neon approval is pending. Preserve the
395 prepared paths and task union. Compare all 37 indexed edits in handoffs
1–3 with `git show HEAD:PATH`, including edits absent from conflict markers.
Resolve the 15 files below within the supplied allowlist. Keep one definition
and one arm per selector. Preserve automatic merges, tests and command owners.

## Checked invariant

One authenticated binding selects one history. After each accepted prefix,
live and closed tickets partition charged work. Each live ticket has one
current attempt. Only the original coordinator can consume a newly committed
Dispatch once. Replay, observation, reservation and failure confirmation
confer zero launch rights. A terminal closes every remaining ticket once in
serial order. No rejected proposal publishes state or evidence.

### runstate journal, transition and window_bridge

Keep Reserve, Dispatch, Progress, Complete, Stop, Poll, Recover at 0–6,
Park and true/false answers at 7–9, Reconcile 10, Loss 11, Replace_Reserve
12, Prompt_Reject 13 and Prompt_Retry 14. Check raw discriminants before
switches. Separate known operations from mode, shape and phase checks.
Reject malformed commands as Invalid and stale worker keys as Stale before
priority. Preserve identity, revision and frozen refusals. Keep cancellation,
clock/deadline, stall and exhaustion precedence for eligible commands.

* Recover rotates only eligible reservations with fresh attempts and unchanged
  charges. Preserve pending waits and answered leases. V1 open dispatches
  retain Ambiguous recovery. Monitored replacement requires the original
  watchdog evidence and joint entry. Keep both prompt state and loss bits.
* Only a sole dispatched root agent with definitive local overflow or joined
  provider refusal and no uncertain effect can park. Block recovery of the
  parked parent and reserved repair. Allow one explicitly authorized,
  charged successor on the same ticket with room to dispatch and settle.
  Fence the parent, settle a second refusal and never retry unknown effects.
* Windows admit only 0–6. Refuse every other byte before priority, scratch
  writes or cache copies even on cancellation or timeout. Stored rejection
  revokes unpublished scratch and its cache. Failed prefix replay revokes
  both temporary pairs. Swap head and cache together only on definite commit.

### runstore codec and image

Preserve these exact rows. Numbers after magic denote wire versions.

| History | Header | Frame | Width | Seal | Extra eligible tags beyond 0–6 |
| --- | --- | --- | --- | --- | --- |
| Ordinary V1 | NOKORUN1 / 1 | NOKOREC1 / 1 | 1088 | NOKOEND1 | 7–9 for questions |
| Monitored V1 | NOKORUN1 / 2 | NOKOREC1 / 1 | 1088 | NOKOEND1 | 12 |
| Window V1 | NOKORUN1 / 3 | NOKOREC1 / 3 | 1088 | NOKOEND1 | none |
| Pausable V2 | NOKORUN2 / 2 | NOKOREC2 / 2 | 1088 | NOKOEND2 | 10–11 |
| Prompt | NOKORUN1 / 3 | NOKOPRC1 / 1 | 3136 | NOKOEND1 | 13–14 |

Use existing named bounds. Match magic, width, version, hash, mode and
binding together even at revision one. Keep V1 body acceptance 0–9 and 12,
V2 0–11, then enforce semantic eligibility. Ordinary encoders reject
prompt_retry. Keep the dedicated prompt decoder and its Dispatch-shaped
key validation. Preserve separate family and review codecs. Never probe
another format after corruption or rewrite old history.

Check every frame against its predecessor, exact size, padding, unused
slots, key, attempt, outcome, reason, issuance, closures, payload references,
seal and EOF. Recompute each production transition from recorded inputs and
compare the whole record including terminal and progress. Reject unknown,
mixed, ambiguous or noncanonical bytes even with repaired outer hashes.
Retain valid historical reservation recovery and exact old encodings.

## Host composition

**types, parse, execute and coordinator** share one checked entry behind
the existing public and typed signatures. Preserve flowrun bounds, profile
constants, catalog coordinates, HTTP state, prompt owner and pending views.
Check direct requests and early routes as strictly as argv. Reject duplicate,
misplaced or mixed options before effects. Preserve usage versus denial,
unsupported mode versus corrupt evidence and specific store reason and phase.
Verify the authenticated mode before recovery, repair or busy cancel marker.

* Under exclusive ownership require both names absent by no-follow ENOENT
  and recheck owner before mkdir. Preserve exclusive creation, sync cuts
  and permanent singleton fences. Recheck pinned host, binding, source,
  grant, time and stop at launch. Drain and physically join before release.
  Resolve unknown commits under fresh ownership against only the exact
  predecessor or proposed successor. Never repeat an effect to repair a receipt.
* Creation-only pause requires plain ordinary legacy binding without
  questions, monitoring, model/profile, typed HTTP, catalog, seed or window.
  Orphan Dispatch pauses even before spawn. Loss/Lost keeps the dispatch
  charged, blocks late progress and completion and issues nothing. Drain
  siblings in ticket order, preserving verified results. Keep definite
  failure and proven nonlaunch as Complete. Report all pending Dispatch
  prefix digests from the same selected head.
* Require ordered reconcile coordinates, explicit failure consent, matching
  authority, fresh owner, epoch, stamp, binding, rebuilt head and exactly one
  unresolved dispatch with or without Loss. Match head and Dispatch revisions
  and digests and operation ID from initial header and full key. A winning
  Reconcile/Failed freezes Failed with that decisive Uncertain receipt,
  empty output and Unlaunched reservations. Reject stale, multiple, foreign
  or repeated decisions without append. Preserve winning stops.
* Pair NOKOHST4 with monitor evidence and NOKOHST5 with the prompt manifest.
  Rebuild every inline receipt including carry from manifest, prior chain,
  prior receipt, identity, revision, canonical record, engine image and
  request. Match frozen input and frame hashes, rejection and join facts,
  parked head, intent, grant, consent, limits, charge and successor. Compare
  the entire replayed receipt before publication. No loose image fallback.
* Retain nkdurableflow typed manifest checks before creation and on reopen
  and cancel. Preflight actual prompt and successors before Dispatch.
  Bind slot generation, attempt, dispatch revision, clock and revocation.
  Copy verified usage after join before reuse. Collect once only for the
  exact selected Complete success, discard unresolved snapshots. Reopen
  grants no HTTP launch. Keep local Miko and typed authority separate.
* Retain nkcatalogrepair snapshot grammar, inputs and grant preflight.
  CLI owns Hako SQLite selection through callbacks. Revalidate before
  journal publication, release once before receipt or drive and refuse
  launch on cleanup failure. Verify NOKOCAT1–3 against frozen snapshot,
  source, instance, policy and resupplied inputs without catalog reads.
  Report verified coordinates only. Keep runhost independent of Hako.

**window_admit and window_journal** retain NOKOWIN1 with ordinary V1
embedded header, worker and source pins, capacity, wave and join checks.
Keep implicit status and cancel, explicit matching window resume and run.
Exclude continue, reconcile, prompt, progress policy, catalog and typed
routes. Preserve supported Poll, Progress, Stop and Recover controls.

**session_read_darwin, session_events, rerun_cli_darwin and rerun_selection**
retain the sessionstatus alias, descriptor checks and distinct contract
and manifest validators. Check exact receipt, policy, header, mode, revision,
digest and terminal on every pass. Preserve typed Identity_Mismatch and
Stale before Bad_Result. Fold all ordinary records including off-page on
both diff sides with derived manifest and base usage. Reconstruct waits,
attempts, progress, loss and ordered closures. Loss remains Dispatched,
reconciliation becomes Uncertain. Keep monitored observation separate.
Copy borrowed rows before reuse and publish only after final checks.
Keep event names and keyed coordinates. Rerun cannot seed from unsupported
histories. Restrict historical Claude 5.5 final views to verified terminal
legacy profile CLI status or resume with exact receipt and existing lock.
Preserve separate model inspection. No historical repair or execution.

## Acceptance after approval

1. Add `#+test` and `@(test)` in `odin/runstate/combined_recovery_test.odin`.
   Drive public prepare, apply and rebuild across the same Dispatch prefix
   under each eligible mode. Cross-inject prompt, replacement, Loss,
   Reconcile and unknown tags. Assert exact refusals and unchanged live
   state. Compare parked and spent recovery, monitored replacement, V1
   ambiguity and V2 pause then single confirmation against real replay.
   Extend window sentinel checks to all excluded tags with a valid cancelling
   Poll control. Preserve scratch revocation on replay.
2. Retain both 256-byte oracles, historical fixtures, rehashed substitutions,
   crash cuts, stale owner, receipt and off-page corruption controls. Check
   start counts, charge and usage, no marker or partial views on refusal,
   allocation rollback and descriptor balance. Keep discovery through
   Worker_Inspect 118 then Workflow_Reconcile 119, all help and selectors,
   driver evidence and render exits. Keep graphql and gql under graphql_main
   with real odin-graphql fe4816f, Miko feda833, SQLite, Hako and doctor.
3. Preserve transport readiness restrictions. Require exact approved HTTPS
   origin and authority, port 443, complete DNS checks, one numeric connect,
   peer and hostname trust, deadline and revocation checks before each write.
   No proxy, redirects, retries or downgrade. Keep synthetic loopback TLS
   selfcheck and negative fixtures isolated from production authority.
4. Verification alone owns inventory and source guards, 32 preflights,
   linked CLI and driver checks, transport fixtures and 28 full targets.
   Require Lean proofs and vectors, Quint witnesses, independent mutants,
   public production replay from init, fatal memory checks and debug and
   speed builds. Record foreground exits and complete log paths. Missing
   evidence leaves acceptance open. Neon reviews the whole candidate for
   correctness, omissions, unexplained constants and readability.
