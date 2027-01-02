# R4 Codex settlement and profile admission

First design, pending independent review. These are source observations and
proposed acceptance checks. No failure has yet been reproduced in this stage.

## F1 — Settle at prompt return

Apply `odin/adapter/design.md` §6 flags and the prompt-return deadline rule
(T3, S10) at the wrapper boundary. Keep `machine_prompt_done`, classification
order, authorization consumption and the single attempt unchanged.

* On an inner prompt error with no recorded stop, sample the adapter clock
  once on return. Pass `now >= deadline_ms` to the machine before leaving
  Prompting. Expiry records Deadline and normally yields Timed_Out (124).
  A transport code alone proves no expiry. Never sample for this purpose on
  success, open failure, later core polls or close.
* Keep the first recorded cause, including caller cancellation and sink stop.
  Preserve D2 violations, D3 causes and D4a (cause-free driver Cancelled over
  core OutOfMemory reports Out_Of_Memory). Keep deferred polling and the
  existing late caller check on otherwise successful Codex completion.
* For a failed step after a wrapped prompt started, unknown is true for
  Unverified or Contract_Violation, otherwise take the prompt error's unknown
  bit if present, else the core error's bit. Select one source even when its
  bit is false. Success and zero prompts always report false. A refused
  duplicate adds no prompt. Preserve completion, primary kind/code and
  separate cleanup evidence. Publish no failure output or usage.
* Never retry. Unknown implies retry_safe false. Keep the existing necessary
  conditions of Transport_Failed, explicit known retryable driver error and
  zero accepted events. The Codex driver never offers retry advice
  (`vendor/miko/codex/design.md` rule 6). A prompt count alone proves no
  write. Pre-write rejection, definitive rejection and matched failed or
  interrupted turns remain known. An unresolved write stays unknown through
  timeout, cancellation and cleanup.

### Counterexamples and regression plan

`wrap_prompt` excludes Codex from the error clock read. In
`test_codex_driver_boundary_stop_precedence`, Probe advances time **before**
return. The prompt, deadline, no-final-poll row expects Process_Failed at
101 ms against 100 ms. This conflicts with the requested return boundary.
Review this one expectation explicitly. Retain the row with Timed_Out and
all Process/17, uncertainty and count assertions. Keep Process_Failed at
99 ms and all open, unobserved cancel and final-poll controls. Do not
special-case an errno or infer that an unpolled cancel was observed.

1. With fresh matching Codex authorization, run Probe through real
   `agent.run_turn`. Independently return Transport/ETIMEDOUT without a final
   poll at 99, 100 and 101 ms. Expect Transport_Failed, Timed_Out, Timed_Out.
   The last two should fail on baseline. Check success across expiry and
   close, prior cancel then expiry, sink refusal, D4a and cleanup failure.
   Assert one open/prompt/close after entry, no second attempt and spent
   authorization. Check pre-open denial separately with zero calls.
2. `build_outcome` currently uses only the Codex prompt bit. Repeat the
   missing-stop result with real core and a fake driver. Expect Unverified,
   completed and unknown. Inject a core through `run_step_core` that actually
   opens, prompts and closes, then independently contradicts attempt count
   or reports unknown Transport after prompt success. Expect respectively
   Contract_Violation or Transport_Failed, both unknown and unsafe to retry.
   Contrast zero-prompt violation and known prompt error with conflicting
   core bit. Preserve known blank, close-only, failed and cancelled cases.
3. Real Miko copies prompt uncertainty on OOM and polls after prompt
   (`agent/session.odin`). The Codex pump normally polls again before
   Decide and success supplies end_turn (`codex/turn.odin`). Synthetic core
   contradictions and a skipped poll test wrapper resilience. They establish
   neither production clock skew nor a reachable malformed driver success.
   Keep real CLI fake-server checks for success, failed, interrupted,
   ignored interrupt, deadline interrupt, startup and publication failures.
   Check exit 0/1/130/124 as applicable, launch and turn/start counts,
   uncertainty, cleanup and no resend independently.

## F3 — Validate the shared workdir before publication

`execute_run` calls `profile_preflight` before sealing. Its non-strict
ownership check admits an owned 0755 directory. Codex placement only checks
the root prefix. Later `flowrun/dispatch_darwin.odin` validates the actual
child home and workdir after Dispatch. Zero launches alone cannot distinguish
this late loss from denial.

Require every validated Codex entry, even unused, to pass the workdir part
of `adapter.validate_codex_paths` at preflight (also resume) and again for
the selected Codex grant in `profile_slot_ok`. Require clean bounded absolute
canonical spelling, search access (X_OK), successful no-follow directory
open, effective ownership and directory type with no group/other bits on
the descriptor. Strict `dir_owned_ok` alone omits X_OK. The mask does not
require literal 0700. Keep existing checks for catalogs without Codex.
Preserve genuine catalog membership, explicit authorization, matching
grants, executable hashes, sealed fingerprints and root confinement.
Only the fresh child home must be empty. Keep final adapter validation.

* Run separate durable CLI cases with valid grants, Codex alone and an unused
  Codex alongside a Claude default. Change only the private fixture workdir
  to 0755. Require exit 1, exact `noko: workflow run: denied\n` on stderr,
  zero child records, no new home and empty store including hidden entries
  (no journal or Dispatch). Record baseline store and exit evidence. Pair
  with 0700 success for both and 0755 success without Codex. Retain missing
  authorization, malformed grant, replacement and resume drift controls.
* In a focused runhost test preflight and seal real fixture grants, verify
  the selected slot passes, then change only workdir mode. Require slot
  rejection and failed resume authorization with unchanged manifest. Restore
  and recheck. Exercise search denial where enforceable without privileges.
  The coordinator checks the slot after Dispatch before consuming the start
  right. Drift can withhold launch but cannot erase an existing commit.
  These checks cannot guarantee atomicity against later filesystem changes.

## Acceptance evidence

Independent review must trace each trigger and conflicting control before
edits. Capture deterministic baseline failures and fixed passes with identical
new assertions, distinguishing existing passing controls. Use only disposable
local fakes and fixture chmod in owned private trees. Keep frozen designs,
hashes, Lean and Quint gates intact. The new invariants concern wrapper
inputs, flags and grant observations. Existing proofs do not verify clock
sampling, filesystem IO or CLI ordering. Any modeled decision change needs
a separate narrow invariant or supplementary proof.

Verification owns `git diff --check HEAD` and
`mise run --jobs 1 test:adapter ::: test:codex-route ::: test:launch-profiles ::: test:aicli`.
Record final exit status and complete log path for each check. Leave missing
evidence open.
