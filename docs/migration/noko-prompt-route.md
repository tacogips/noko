# Phase 5 · Whole-route prompt replay

**Proposed for independent design approval.** Freeze production at
`ae110eb5503a37ff3059dabc820379b4399355a2` with Miko
`feda8335aa81731321c7904432a8839ac8d07885`. Take phases 1–4 as accepted.
Keep the [admission plan](noko-prompt-retry-admission.md#acceptance-plan),
[receipt](noko-prompt-receipt.md) and [turn](noko-prompt-authorized-turns.md)
contracts and their gates. Park checks the state transition, receipt replays
paired storage with supplied observations, and turns tests issue with a
supplied acknowledgement. Here one trace must connect all three.

After approval add external checks under `tests/prompt_route/`, new
`odin/runprogress/prompt_route*` files only if necessary, and only
`verify:prompt-route` plus its trailing `test.depends` entry. Prefer zero
production edits. Preserve a minimized failure and report the first broken
contract before any correction outside approved scope. Leave CLI fixtures,
stress, submodules and intentionally pending `verify:prompt-admission` alone.
That restriction applied to the route lane. The
[assembly](noko-prompt-admission-assembly.md) has since replaced the admission
refusal with dependencies that include this gate. No result is claimed.

## Replay contract

Quint specifies a single monitored tool-free Claude agent, one parent and
at most one repair. Record `inp` at init and every transition. Include the
operation and all choices, including plan and byte corpus indices, bounds,
request ID and head, renewal, grant variant, key selector, clock, boot,
owner change, cancellation, cut and worker observations. Keep expected
state separate. Strictly decode ITF types, ranges and exact fields with
quint-odin. Reject unknown operations and malformed or truncated traces.
Copy retained inputs before borrowed rows expire. Only decoded inputs and
prior production results may enter the driver. No trace-name dispatch,
expected-state arguments, canned results or second transition engine.

1. Create a fresh private store via `prompt_host_create`. Drive the literal
   seed and actual agent reservation using returned records and projected
   input. Use `prompt_host_step` for individual commands. It runs
   `runstate.prepare`, pairs recovery requests through `recovery.prepare`
   and selects via `append_prompt`. Check the returned operation even on
   Prepared. Observe a substituted safety Stop as such.
2. Freeze `prompt_measure` output. Independently compute expected wire sizes
   from corpus bytes using the turns `record_bytes` oracle and check the
   Quint corpus against it. Include exactly one rejection-specific handover
   line with LF for repair, JSON escaping and the final record LF. Compare
   assembly bytes, pre-issue recount and selected frame sizes. Cover quotes,
   backslashes, short and six-byte escapes, multibyte UTF-8, handover alone
   crossing B and B one below, equal to and one above a fixed frame.
3. Require Claim over B to select local overflow with zero launches.
   Otherwise exercise Dispatch, issue, Start, join and exact refusal
   classification with production scalars and outcome mapping. Only joined
   Refused with terminal evidence, known safe effects and completed cleanup
   may park after one launch. Select Prompt_Reject separately. No repair
   before selection. Truncation, lost Start, late completion, uncertain
   teardown or conflicting evidence cannot create a safe parent.
4. Close and `prompt_host_open` under a new owner. Submit the actual
   `Prompt_Repair` to `prompt_host_repair`. Check authentication before
   repeat classification, then fresh head and admission. Prompt_Retry
   selects the same ticket at the checked next attempt with distinct grant
   and charge references and one extra debit. Preflight leaves the engine
   unchanged. Only the acknowledging owner can Dispatch the returned
   issued key with Retry, without another debit. Check request sequence
   independently of operator ID. A second refusal settles without parking.
5. Derive `prompt_gate` inputs from the acknowledged matching Dispatch,
   selected Launch effect, owner/stamp check, actual bound grant, frozen
   input, boot, clock and live cancellation or revocation observations.
   Check remaining original deadline capped at the policy turn bound.
   Exercise `prompt_route`, `prompt_issue_begin` and `prompt_issue_finish`
   on one retained issue per attempt. Re-issue while held and after spend
   must fail. Keep borrowed bytes alive through join, wipe owned buffers,
   close handles and release storage on all exits.
6. Crash by discarding live state and closing handles. Reopen and verify
   the selected prefix from disk. Exercise preselection failure and lost
   acknowledgement after selection at rejection, reservation and dispatch.
   Use real failed publication or drop the successful reply before use.
   Distinguish dropped replies from an actual Unknown_Commit. A selected
   rejection permits a fresh explicit repair. A selected reservation stays
   spent and blocked. An unresolved dispatch remains uncertain. No reopen,
   status, Recover or duplicate recreates a live right. Corrupt or missing
   selected evidence fails closed without fallback or writes.

Compare **at init and every step** the exact store reason, state status,
host denial, repair reason, retry class and recovery result where invoked,
phase, terminal cause, full keys, input identities and frame lengths,
head, park, retry and engine revisions, scheduler use, extra charge,
effective limit, allowance, intent, rights, blocked and uncertain state.
Use returned records, `prompt_host_view`, `runstate.prompt_view`, selected
receipts, restored recovery images and actual grant/lifecycle state.
Check digest and identity continuity against real bytes and prior snapshots.
For closed handles inspect selected history via a fresh reader. Check
failure without fabricating a view. Denials preserve the prefix unless
a recorded safety transition or uncertain selection requires reconciliation.

Keep engine launch totals separate from successful policy issues and
physical starts. The typed host starts no worker. For the two positive
routes also drive decoded requests through real noko with the unchanged
offline turns fixture and compare its independent start markers and stdin
through LF against replay at corresponding turn boundaries. Require local
0 then 1 and provider 1 then 2, unchanged on duplicates and reopen.

## Required witnesses and controls

Require named directed runs and observed outcomes for both successful
routes, every cut and denial above, explicit repair after a failed
selection, cancel, revoke before reservation and before issue, owner loss,
wrong key, boot or route, clock regression, stall and deadline equality.
Include missing consent, effort substitution preserving legacy fingerprint,
same body under new ID, changed equal frame, smaller raw but larger encoded
input, stale head, exact repeat after settlement, changed intent conflict
and consumed parent under another ID. Test absent, unused, equal, excessive,
insufficient and valid higher renewal, exhausted N despite renewal,
terminal Step_Limit, attempt, request, revision and settlement room edges.

For facts excluded upstream, run a separate decoded decision probe through
public `admit_repair` with measured candidate and actual prefix facts varied
by the specified input. Require the corresponding host refusal separately.
In particular the host authenticates before admission and derives safe
effects only for an already parked parent. Never credit a probe as a
journal transition. Exercise unreachable numeric extremes in vectors.

Pin each minimized ITF under `tests/prompt_route/regressions/` to its
directed model output and a manifest of exact zero-based step, operation,
field and expected/observed difference. Freeze indices from the minimized
action lists before running mutants. Require a clean original replay and
the specified first divergence on the same trace.

| Single production mutation | Required first mismatch |
| --- | --- |
| Omit repair handover in measurement | Measure repair, assembled bytes lack the selected line |
| Substitute raw length for framed count | Measure escaped parent, frame bytes equal raw length |
| Allow equal frames in input_deny | Probe equal fitting repair, Not_Smaller becomes None |
| Ignore supplied grant mismatch in authority_deny | Probe changed valid grant, Grant becomes None |
| Permit unknown effects in parent_deny | Probe otherwise clean refusal, Unsafe_Effects becomes None |
| Admit depleted U without renewal in charge_decision | Probe exhausted steps, Step_Limit becomes None |
| Reset spent issue before grant_issue | Second begin after finish, denied becomes issued |

Use seven separate temporary source copies, one uniquely matched edit each,
unchanged runner and oracle, and isolated builds. Require compilation,
successful unaffected control and a structured mismatch at the exact step.
Reject earlier failures, crashes, timeouts, generic exits and surviving
mutants. Check a deliberately wrong expected field and malformed input
produce distinct comparison and decode failures.

## Executable proof

Compile and import unchanged `odin/runprogress/proofs/PromptAdmission.lean`.
Extend under tests with executable equations expanding parent safety,
distinct nonzero commitments and revision, authority and checked bounds.
Relate acceptance to `allowed` with explicit machine range, sum overflow
and MAX_BUDGET guards. Prove both directions and zero limit on denial.
For every accepted input prove safe unconsumed parent, fresh matching
nonzero grant, consent, live owner, no revoke, cancellation or expiry,
distinct input, 0 < new < old and new ≤ B ≤ DEFAULT_FINAL_BYTES.

Let U be scheduler use plus committed extra charges. Prove unchanged L,
available attempt and revision room, allowance + 1 ≤ N and
U + 1 ≤ effective ≤ C. Below L require absent K and effective L.
At depletion require L < K ≤ C, U < K and effective K. Prove successful
reservation sets consumed and rules out another acceptance for that parent
even with changed request, and spending an issue precludes reissue.
Failure cannot mint rights. Audit theorem axioms, reject admits, new
axioms and missing declarations. Require a weakened strictness control to
fail at its theorem. Compare complete keyed Lean and production Odin
decision, limit and consumption vectors over both branches, each guard,
zero, equality, adjacent bounds, maxima and overflow. Require exact unique
row inventory and both outcomes. Proof assumes truthful observations.
Native replay checks provenance, persistence and policy behavior.

## Acceptance after approval

Use the focused tasks' Raven build shell and prerequisites. Resolve
`root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Use
`mktemp -d "$root/run.XXXXXXXX"` for private HOME, data, TMPDIR, TMP and
TEMP. Clean only this run. Keep generated copies, binaries, proof outputs,
traces and complete logs in distinct ignored resolved `.raven` lane paths.
Use offline pinned mise tools (Python 3.13.18, Odin dev-2026-12, Quint
0.35.0 Rust backend, Lean 4.36.0). Bound time, memory, trace sizes and
process counts, run serially with one compiler thread and reap all children.

* Run pinned `.agents/skills/odin-package-design/scripts/deps.py` before
  and after. Require exactly recovery, runstate and flowrun as direct
  runprogress imports. Exclude host and store from pure decisions and
  provider dependencies from agentpolicy. Require host, store, recovery,
  runstate, runprogress and quint-odin in external replay, exclude cmd.
  Compile and run public consumers. Probe private `parent_deny`,
  `prompt_pair` and `prompt_begin` separately with valid import controls
  and require the named visibility diagnostics.
* Check Quint, run all directed tests with ITF output and bounded seeded
  exploration (seed 12345, 100 samples, 24 steps). Replay generated
  directed and sampled traces. Report actual bounds, seed, traces, steps
  and witness counts. Require checked debug and `-o:speed` native tests,
  vectors and replay. Fail on leaks, bad frees or seeded scanner misses.
  Scan new durable bytes, diagnostics and logs for raw and escaped synthetic
  canaries with only the admission plan's exclusions.
* Require exact nonempty inventories for tools, tests, vectors, traces,
  witnesses and controls. Missing output, skipped cases, partial logs or
  unexpected diagnostics fail. Retain final exit and complete log path
  for each foreground check.

Riela owns the supplied base, vendor and parsed task equality assertions
and these commands after implementation.

```sh
git diff --check HEAD
mise exec -- odin check odin/cmd/noko -thread-count:1 -no-entry-point -vet
mise exec -- odin check odin/runhost -thread-count:1 -no-entry-point -vet
mise exec -- odin check odin/runstore -thread-count:1 -no-entry-point -vet
mise run --jobs 1 verify:prompt-route
```

Independent Neon design and final reviews report P0/P1 findings only,
including hardcoded outcomes, unreadable checks and false coverage.
Approval remains open. Phase 6 owns concurrent stress and exhaustive CLI
fault sweeps. The coordinator owns integration and aggregate verification.
