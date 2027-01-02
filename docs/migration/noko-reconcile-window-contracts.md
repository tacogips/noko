# Reconciliation and durable windows

First design for 710bac71 plus c55061ef. Independent Neon design approval
is pending. Preserve [reconciliation](noko-run-reconcile.md),
[confirmed reads](noko-reconcile-reads.md) and [windows](noko-window-durable.md).
Only routing and validation change. Keep all wire bytes, commands, state
transitions, ownership, imports and proof obligations.

## One format per selected history

Runstore validates the tuple (contract, image mode, monitored) against
exactly these rows. Derive the row from the full checked header on read.
The requested binding, selected image and every subsequent pass must agree
on the same row. No fallback, upgrade or inference from argv or version alone.

| Contract | Mode | Monitored | Header magic / version | Frame magic / version | Seal |
| --- | --- | --- | --- | --- | --- |
| V1 | Normal | no | NOKORUN1 / 1 | NOKOREC1 / 1 | NOKOEND1 |
| V1 | Normal | yes | NOKORUN1 / 2 | NOKOREC1 / 1 | NOKOEND1 |
| V1 | Window | no | NOKORUN1 / 3 | NOKOREC1 / 3 | NOKOEND1 |
| V2 | Normal | no | NOKORUN2 / 2 | NOKOREC2 / 2 | NOKOEND2 |

Use one private checked selector in runstore. Reject unknown enum values
before defaults or switches. Preserve zero-value Normal/V1. Keep
`decode_header` strict (normal and monitored V1), `decode_header_any`
returning header, contract and success for non-window images, and
`decode_image_header` reporting mode for V1 only. Delegate to a full-row
decoder for shared image paths. Preserve default V1 and explicit Contract
arguments on header, frame and seal APIs. Give private numeric window
frame helpers distinct names and update their typed callers, including
fixtures. Never cast a version into a contract.

Validate exact lengths, bounds, reserved bytes, header digest and semantic
fields before returning a header. Chain from the exact header hash through
every frame including magic and version. Check seal hash, physical size,
revision and final digest. Reject truncation, trailing bytes and noncanonical
bodies. Keep both 256-byte tag oracles in `monitor_tag_test.odin` unchanged.
V1 body decoding accepts 0–9 and 12 only, V2 accepts 0–11 only. Preserve
Park and answers at 7–9, Reconcile at 10, Loss at 11 and Replace_Reserve
at 12. Enforce operation eligibility separately, including monitored-only
replacement and window-specific record validation.

## Authority and commit boundaries

* Check caller combinations before I/O or launch, including direct requests
  bypassing parsing and early window routes. Keep the exact creation-only
  `--pause-uncertain` grammar and ordinary legacy binding requirement.
  Reject combinations with windows, monitoring, typed question plans,
  model/profile grants, plan/derived bindings, seeds or review. Preserve
  existing V1 paths and standalone CLI refusals. Route both RUN magics
  through ordinary journal discovery where applicable. Keep NOKORVW1
  isolated. A prefix grants no authority.
* Keep `window_admit.decode_binding_any` (Binding_Mode) and all its existing
  callers: the window journal, window admission tests and `encode_receipt`
  in `receipt_darwin.odin`, which `decode_receipt` also reaches. It accepts
  NOKOWIN1 and, by delegating through `decode_binding`, V1, V2 and monitored
  bindings, requiring NOKOHST4 exactly when the header is monitored.
  NOKOWIN1 embeds a normal V1 header and pins a window image. Keep the
  review-binding fallback in `encode_receipt`; that file needs no edit.
  Rename only the incoming pure helper to `decode_binding_contract`
  (st.Contract). Update its callers: `decode_binding`, execute, model
  reopen, session reads and both reconcile test suites. Preserve the tested
  plain projection of a valid V2 binding. A projection cannot authorize a
  V1-only consumer. Check the embedded contract explicitly before legacy
  routing, including window selection, derived/rerun, busy cancel and worker
  recovery. Keep envelope decoding separate from policy rejection of
  rehashed model or profile V2 bindings.
* Carry mode and contract through Binding, Summary, owner and replay.
  Check create, initial stage, reopen, rebuild, append stage, selection,
  streaming and recovery against pinned bytes and expected head. Preserve
  lease token, epoch, stamp, active workspace, recovery and pause guards.
  Require the matching window validator and replay the committed source,
  worker, join, wave, count and capacity pin through the candidate.
  Keep expanded bounds exclusive to windows. Preserve cancellation,
  selection and sync failure outcomes, including already published writes.
* Recheck exact binding and receipt bytes, run ID, definition, policy,
  boot ID, source, worker pin, grants, fingerprint, key and attempt at
  their existing boundaries. Preserve pinned descriptors and final checks.
  Validate the complete stream on every status, events and diff pass,
  including off-page records and both sides. Compare contract, revision,
  digest, loss evidence and terminal. Copy borrowed data before expiry.
  Publish only confirmed results. Reads confer no mutation rights.
* Keep V1 Ambiguous and question/answer lease semantics. V2 Loss keeps
  the dispatch charged and blocks redispatch. Preserve the drain barrier
  and stable operation ID. Only authorized reconciliation of the matching
  sole uncertain dispatch may acknowledge failure, including recovery
  without explicit Loss. Preserve Failed terminal with Uncertain receipt,
  ordered closures, published outcomes and all terminal refusals.
* Keep Session_Lineage 97, Topic 98 and Serve_Generation 99. Append
  Workflow_Reconcile 100. Change only affected consumer, ordering and
  help assertions. Derive profile help from `ms.CLAUDE_PROFILE_MODEL`.

## Acceptance after approval

Add full-package `@(test)` cases in both files below. Pair each rejection
with a passing production control. Vary one condition and recompute outer
hashes, chains and seals where needed to isolate the intended check.

1. `odin/runstore/contract_matrix_test.odin` round-trips all four rows
   through real codecs and selected histories. Cross magic/version pairs,
   strict decoders, wrong seals, mixed later frames, tags 10–12, unknown
   values and damaged digests. Exercise window+V2, monitored+window,
   monitored+V2, wrong validator, stale epoch and changed pin through
   actual create/append/rebuild paths. Assert exact false/zero decoder
   results or existing reason and phase (invalid request versus corrupt
   bytes), unchanged selected bytes, head and workspace on precommit denial.
2. `odin/runhost/contract_matrix_test.odin` exercises both selectors,
   parser and unchecked requests, admission, reopen and confirmed reads.
   Swap valid same-number headers, rehash forbidden bindings, mismatch
   binding and journal, substitute boot, grant, worker pin or receipt,
   and corrupt a later frame beyond a requested page. Assert exact existing
   rejection and phase or CLI result, zero launches, no published rows or
   marker, no consumed grant, answer, lease or acknowledgment. Include
   valid window recovery, monitored V1 and paused V2 controls. Round-trip
   receipts for NOKOWIN1, monitored NOKOHST4 and paused V2 bindings, and
   reject NOKOHST4 with a non-monitored header and the reverse.

Riela owns the supplied exact scope and manifest-union guard, diff and vet
checks, full scoped debug and optimized suites, reconciliation and durable
window proofs and model replays, discovery, linked CLI, fault, wait,
session, control/answer, launch profile and operator checks. Keep
`mise.toml`, protected checks and every named oracle intact. Historical
counts are context only. Record each foreground exit status and complete
log path. Missing or incomplete evidence leaves the gate open. Independent
Neon final review must inspect compiled integration and preservation of
each row and authority boundary separately from proof results.
