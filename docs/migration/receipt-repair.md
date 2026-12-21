# R4-F2 confirmed receipt repair

First design for independent review. Verification is pending.

## Failure and invariant

Creation, coordinator append and committed recovery install the journal
before publishing `h-<id>/receipt`. A crash or publication error can leave
an absent or older projection. In `execute_reopen` a terminal rebuild
returns immediately and idle recovery only updates the stamp. Neither
guarantees publication. A subsequent ordinary commit can mask the idle gap.

For a validated head H define P(H) as the canonical v1 encoding of the
exact binding bytes, stamp revision and digest, run ID and complete terminal
record, all zero in the terminal field for a live run. Confirmation requires
the private named receipt to equal P(H) and the selected committed journal
to agree under the existing final read checks. CLI session status and the
runtime GraphQL read must use that same confirmed projection or return
unavailable. Neither may create, repair, launch or fall back to workflow
status. Workflow status retains its separate journal view even without a
receipt. Leave both session files and the separate GraphQL work untouched.

## Writer decision

Require the live exclusive owner, pinned private root and host, exact binding
and validated identity. On reopen retain manifest, source hash, plan,
result and full `st.rebuild` checks. Require the selected summary to agree
with the rebuilt stamp and head including terminal. Structural inspection
alone grants no authority. Fresh successful create, append and committed
recovery use their acknowledged workspace and successor stamp. Never publish
from a proposal, unknown commit, unresolved recovery or failed validation.

Use one guarded publication decision for ordinary writes and repair.
Read the destination with no link following, exact size, private file and
named descriptor checks as in `session_open_file`.

| Observation under the owner | Decision |
| --- | --- |
| Verified absent entry with ENOENT | Install P(H) |
| Exact current canonical bytes | Return unchanged without staging |
| Proven strict prefix | Replace with P(H) |
| Any other observation or uncertain check | Fail closed and preserve the entry |

A strict prefix must decode canonically, have identical binding and run ID,
zero terminal and revision r with 1 ≤ r < H.revision. Require
`st.inspect(owner, token, identity, r, receipt.chain)` to succeed and return
the same full head summary. Zero disables checkpoint checking. Runstore
rejects frames after a terminal, so every proper prefix is nonterminal.
Neither an intact checksum nor a lower revision establishes ancestry.

Keep the publisher's exclusive private staging, sync, readback, inode-bound
cleanup, rename and directory sync. Hold any old descriptor through the
decision. Immediately before installation revalidate owner and selected head,
root path and metadata, host name and privacy, binding, staging and the same
destination inode, size and bytes or continued absence. Use exclusive
no-replace installation for absence. Reject drift, links, directories and
unsafe metadata without removing them. Replacement relies on the existing
private directory and single cooperating writer assumption. Rename alone
cannot condition replacement on an inode against a racing same-user writer.

## Ordering and errors

* Bypass repair for status. On a rebuilt terminal head, resume and cancel
  ensure P(H) before returning the frozen view. Skip recovery and drive.
  Repair changes no journal bytes, result, keys, attempts, budget, launch
  permission or cancellation state. A second ensure performs no write.
* On live heads preserve grant denial, safety sampling, busy cancellation
  and marker handling. Keep recovery before publication. On idle ensure
  the unchanged head after adopting the returned stamp and before drive,
  including revision one. On committed recovery ensure the successor once.
  Keep clock loss and ordinary advances on the guarded append path.
  Only normal execution may advance work. Never retry a commit for repair.
* On publication failure stop before further dispatch or a success view.
  Preserve worker settlement and the committed head. Report a bounded
  acknowledgement error with exit 1 and empty stdout. Preserve
  `io_acknowledge` for directory obstruction. A sync failure after rename
  may leave current bytes visible. Do not roll back or promise durability
  on error. A later writer reclassifies the actual destination.
* Preserve `exit_for_report`. Cancel returns 0 only for cancelled and 1
  otherwise on terminal views. Resume returns 0 for success, 130 for
  cancelled, 124 for timeout and 1 for other failures.

## Acceptance

Extend the existing runhost suites in fresh isolated stores using the
built CLI in separate processes, crash driver and offline launch log.
Retain every original assertion, especially the untouched storage checks
for run 70, initial obstruction, completion failure and run 171's single
recovery commit before acknowledgement failure.

1. Save revision one at `after_create`, finish the same run and save its
   terminal bytes and workflow view. Separately restore that private earlier
   file or remove the receipt. Exercise resume and cancel on success,
   cancelled and ambiguous recovery heads, including a dispatched agent.
   Compare exit, full frozen view, original canonical receipt, journal,
   results, binding and exact launch log. Repeat both verbs and check stable
   inode, modification time and bytes. Require no extra launch or commit.
2. At `before_initial_receipt` require revision one, zero usage and no
   launches. Observe idle repair before any subsequent append with a driver
   cut or native barrier. Check grant refusal leaves storage untouched.
   Exercise resume and cancellation, recovery publication failure and retry
   after fixture obstruction removal. Check terminal repair failure reports
   no view and retry heals without execution.
3. Around each repair snapshot names, metadata, bytes and link targets
   across repeated workflow status and text and JSON session reads.
   Require no mutation. Without proof require session exit 1, empty stdout
   and the existing confirmed receipt unavailable diagnostic. After repair
   require exit 0 and matching identity, definition, policy, revision, digest
   and terminal. Compare the shared read result directly. GraphQL transport
   coverage belongs to the separate read suite.
4. Exercise writers against truncated, checksum-bad, foreign, zero, future,
   same-revision divergent, false-terminal and wrong-prefix receipts,
   including recomputed checksums. Cover symlink, hard link, directory,
   unsafe mode, host or binding drift, destination swap and invalid journal
   or result. Assert rejection, unchanged untrusted objects and targets,
   no staging leaks and no repair on validation failure.

## Executable checks

Keep approved `proofs/Runhost.lean`, design inputs and existing gates intact.
In `odin/runhost/check.py` require a separate Raven Lean proof and successful
axiom audit for the decision table, authorization, rejection, preservation
and idempotence. Add a focused Quint model with crash, read, recovery,
publication failure and retry traces. Check safety and replay recorded
inputs against the production Odin decision, comparing disposition, visibility,
head and launch counts. Include positive witnesses and pristine, mutated
and restored controls that catch read repair, unchecked ancestry, current
rewrite and repeated effects. Require intended mismatches and clean restores.
Filesystem assumptions need native and process tests. Preserve all existing
Quint runs, replay mutants, dependency checks and both optimization modes.

The verify step owns `git diff --check HEAD` and
`mise run --jobs 1 test:runhost`. Record final exits and complete log paths
under the isolated Raven work area. Missing checks or incomplete logs leave
acceptance open.
