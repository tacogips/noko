# Implementation report: durable local workflow commands

Implements the approved design in `design.md` (review `design-review.md`,
proofs `proofs/Runhost.lean`; none edited). Acceptance is **not** claimed
here: the designated command gate and an independent review must still
pass. This report records what was built, the fresh verification observed,
and the exact remaining gaps.

## Contract delivered

`noko workflow run --store ROOT --run-id ID [GRANT] FILE`, `status`,
`cancel` and `resume` (exact branch in `odin/cmd/noko/main.odin` before
the workflow fallback; every `run` without a leading `--store`, including
`run --help` and malformed standalone tails, stays on the existing
standalone path). The durable prefix is parsed purely
(`odin/runhost/parse.odin`): canonical decimal run ID `1..max(u64)`
(leading zeros rejected), absolute private root spelling, grant grammar
delegated to `fr.decide` for both the run suffix and grant-only resume
parsing (with a fixed dummy operand that is never opened). Sole `--help`
per verb and `run --store --help` print usage with LF and touch no store;
a `--help` after the durable prefix on `run` is usage.

Production code by file:

| File | Role |
|---|---|
| `types.odin` | `Request`, `Report`, `View`, `Right`, `Envelope`, `Slot`, `Platform`, report/error plumbing |
| `parse.odin` | Pure durable-prefix parsing over `fr.decide` |
| `pure.odin` | `consume_start`, `matches_reply`, grant fingerprint, policy digest (129-byte preimage; see Correction below), 140-byte result-hash input / 66-byte blob name, `NOKOHST1` binding build/decode |
| `fs_darwin.odin` | Componentwise no-follow root walk (root exact 0700, effective-UID), exclusive synced immutable writes for `h-IDHEX/{source,binding,cancel,r-*}` |
| `result.odin` | `Result_Reader` (key identity, bounds, name, hash, text, exact EOF; destination zeroed on failure) and idempotent-only-for-identical staging |
| `coordinator.odin` | Serialized `advance` (`rs.prepare` + `st.append` with `cancel = nil`), `deliver` settlement, `drive` loop, one-use dispatch consumption after inspect/compare + binding recheck + resample |
| `execute.odin` | Session provisioning before any durable creation, create path (permanent `h-IDHEX` + IDHEX reservation pair, never reused), reopen path (binding decode → inspect → source verify/recompile → rebuild; structural fallback preserves `st.Summary`), takeover recovery (clock-loss `Stop` fence exception or one `st.recover`), busy-cancel marker + 50×20 ms retry, unknown-commit resolution after reacquire |
| `report.odin` | Compact LF JSON views (fixed field order, decimal strings, lowercase hex/snake enums), structural variant, `{"cancel":"requested"}` pending form, `noko: workflow VERB: CODE` errors with unknown-commit coordinates, exit mapping (status 0 on verified views; run/resume 130/124; cancel 0 only confirmed `Cancelled`) |
| `main_darwin.odin` | `process_main(verb, tail)`: SIGPIPE ignored, pure parse, native platform, execute + render |

`odin/flowrun` gained only the reviewed host sharing surface, standalone
behavior preserved: `Effect_Pool` (`pool_darwin.odin`, stable Runner
backing, sole adapter caller `agent_job`, fresh per-job authorization,
copied inputs, `take_ready` lowest-item, join-once retire, drain),
native helpers (snapshot/write/arm/signalled/now/wait/boot-UUID via
`kern.bootsessionuuid` with fail-closed parse), one durable `verified`
evidence bit on `Job` (set by `job_complete` only on in-bounds `Ok`,
cleared otherwise; hosts still require `text_valid`), pool clock
separation (`Real_Ctx.now_fn/now_ctx` so workers and coordinator share
the caller's timeline), and a public `grant_valid`.

## Corrections to reviewed constants

* The Lean `POLICY_TAG_BYTES = 51` miscounts the design's ASCII tag
  `noko-local-v1/runhost-1/claude-code/deny-all/no-tools`, which is 53
  bytes; the policy preimage is therefore 129 bytes, not 127. The proof's
  arithmetic over its own constants is unaffected; the design string is
  authoritative and is what `pure.odin` hashes. Recorded here rather than
  editing the approved proof.
* Busy-cancel race outcome: when the coordinator observes the marker and
  freezes `Cancelled` inside the cancel CLI's 50×20 ms retry window, the
  cancel operation acquires the lock and returns the confirmed cancelled
  view with exit 0 instead of the pending request form. Both outcomes are
  the defined ones in design §Live cancellation; the fixture accepts
  either and asserts the frozen terminal equality.

## Verification observed (this tree)

Gate: `python3 -B odin/runhost/check.py` — exit 0, all stages passed.
Latest complete summary: `.raven/runhost/check-t2na0sxd/summary.log`
(per-stage logs beside it in the same directory). Stages: design proof
(`scripts/verify-design.sh runhost check`, axiom audit ok: 843
declarations, 384 theorems), dependency check (`deps.py odin/runhost`
requires flowrun/runstate/runstore, forbids flowapi/cmd; transitive
flowgraph/adapter/miko arrive only through flowrun), native tests in
both modes (7/7, `-vet`, tracking allocator with
`ODIN_TEST_FAIL_ON_BAD_MEMORY=true`), debug and speed CLI builds, CLI
fixtures in both modes (62 checks, 0 failures), and the standalone
flowrun CLI suite against the same debug binary (1175 checks, 0
failures). Separately observed: `odin test odin/flowrun` 39/39 and
`odin test odin/runstate` 14/14 (threads=1).

Process fixtures (`odin/runhost/tests/check.py`, real binary, scripted
Claude fixture, rendezvous synchronization, launch records and SHA-256
oracles computed independently of the code under test):

- **A Admission:** standalone goldens unchanged; durable literal fanout;
  both agent branch arms (`green`/`stop` sinks); agent plan without
  grant and agent-free plan with grant denied before any launch;
  malformed input `invalid_json`; file edited after create, resume keeps
  the pinned definition hash; run-ID reuse refused (`stale`).
- **B/C Reservation & ambiguity:** SIGKILL after acknowledged dispatch
  (gated launch) → status shows the live `dispatched` entry → resume
  freezes `ambiguous` with exactly one uncertain key and zero additional
  launches, frozen across a second reopen. Stale/duplicate-reply and
  every-field fencing are covered at the pure-decision level by
  `matches_reply_fences_every_field` / `consume_start_is_one_use`
  (mutating generation, owner, key attempt, dispatch revision, spent
  bit, reply-outstanding, phase, terminal each rejects).
- **D Ordered fanout:** width-2 agent fanout with both children gated,
  released in reverse order; journal-growth rendezvous proves the right
  sibling settled first while the run stayed blocked; final sink is
  `["left-out","right-out"]` in authored order, one launch per item.
- **E Cancellation:** busy status refused; busy cancel places the empty
  0600 marker and resolves pending-or-confirmed; gated success then
  freezes `cancelled` at the settlement boundary (uncertain receipt,
  exit 130), confirmed cancel idempotent afterwards; SIGINT to the owner
  freezes `cancelled` the same way.
- **F Storage & time:** ID reuse, missing-run lookup refusal, usage
  errors touching no store (no `owner.lock` created), and a 4000 ms
  deadline expiring during a gated agent (exit 124, `timeout` terminal,
  child joined by drain, exactly one launch).
- **G Lifetime:** tracking-allocator native tests in both modes; pool
  drain joins every started worker on terminal, error, timeout and
  unknown-commit paths before any borrowed storage is released.

## Migration position

Evidence mapping follows `design.md` §Migration evidence and
`design-review.md` (references.tsv/riela.tsv rows resolved under
`.raven/durable/evidence.9sl63on6/{noko,riela}/`, archived plans treated
as evidence only). Replacement decisions, observable outcomes and
remaining gaps per row are recorded there and unchanged here. No
excluded ID is inherited: the five relevant exclusions
(`vemna-feature:cli-4.md:Part B…`, `vemna-feature:cli-4.md:Part D…`,
`vemna-feature:core-b.md:Detail: workflow model and validation
(components 7-11)`, `vemna-feature:app-web.md:S6…`, `desktop:run-detail`)
remain open with their named consumers (catalog/GraphQL fanout reload,
shared validation/diagnostics, web/desktop reload of uncertain keys).

Recovery cases RC1–RC7: package checks cited in `design.md` remain the
package-level evidence; this stage adds the CLI consumers for RC1
(permanent names, reuse refusal), RC2 (sibling preservation, no question
support in this dialect), RC3 (expiry/ambiguity refusal to retry), RC4
(single-owner contention, busy diagnostics), RC5 (kill/cancel/elapsed
cuts), RC6 (resume without replacing accepted work). None closes here:
question waiting/redisplay, connector partial writes, timed-out read
retries, derived provenance, timer-transfer and review-convergence
consumers stay open as recorded in `design.md`.

P6 service gates: `service.tsv:63` (server line 903 before corrections
905–909/969–971) and `service.tsv:111` (plugin line 1162 before
1171–1174/1221–1223) map to `dispatch`; this stage evidences reserve-
before-start, custody through drain, and the `Unlaunched` vs `Uncertain`
distinction at the local CLI only. Records rows 77/91/101/102/109 inform
the pinned-handle and sync-barrier discipline already in runstore.
No service owner, authenticated GraphQL entry, catalog, provider,
replay or release gate is accepted here; package tests remain distinct
from CLI/GraphQL/restart coverage, of which only the local CLI restart
surfaces above are evidenced.

## Remaining gaps (stage stays open)

- **Quint model + replay + differential mutants**: built by the
  independent test stage (see the addendum below); `model.qnt`,
  `replay/`, `tests.md`, the differential goldens and the
  allocation-failure test are now part of `check.py`.
- **Crash cuts at finer boundaries** than dispatch: kill after create,
  after Reserve, and between result-sync and Complete are not externally
  deterministic in the fixture; reserve-replacement and stale-reply
  fencing are evidenced by runstate/runstore package tests plus the
  pure `matches_reply` vectors, not by a process kill at those instants.
- **Storage/time negatives** beyond the fixtures above: corrupt frames,
  swapped blobs, ACL/symlink/hardlink/FIFO/alias roots, short I/O, full
  disk, failed sync, EPIPE, boot change and clock regression are covered
  by runstore/runstate package tests and the fail-closed readers, not
  re-exercised end-to-end here; fake-clock expiry equality is at the
  `remaining_ms` level in flowrun/runstate tests.
- **Repository-wide suite:** `mise run test` completed exit 0 in this
  tree after the runhost gate above; it is regression evidence, not
  acceptance. The independent review gate (`verify-design.sh runhost
  record` and final review) is pending its owner.

## Independent test-stage addendum

The test stage re-ran the implementer's gate from scratch (exit 0;
summary `.raven/runhost/check-q0tj6m0s/summary.log`), then added the
§Review obligations that were missing, without editing
`design.md`, `design-review.md` or `proofs/Runhost.lean`:

- `model.qnt` — pure-decision model (acknowledged-dispatch minting,
  one-use start, full-field reply fencing, crash/recovery cuts,
  expiry/cancel refusal, terminal absorption) with `init`/`step`, an
  independent `safe` over recorded history/frozen witnesses, and 9
  directed `_run` tests. One model bug was found by simulation and
  fixed in the model (a settled reply must retire the right).
- `replay/main.odin` — Quint ITF replay through the production
  `consume_start`/`matches_reply`; 9 directed + 120 seeded random
  traces replay clean in debug and speed (`leaks=0 bad_frees=0`).
- `check.py` now also runs quint check/test/run, random traces,
  replay coverage, pristine-before-mutant semantic controls plus
  malformed-trace controls, Lean/Odin differential SHA-256 goldens
  (Python preimages vs Odin `differential_golden_hashes`), and a
  dedicated allocation-failure stage (`allocation_failure_is_clean`
  injects each provisioning failure inside `execute`). Native suite
  is now 9 tests. Full record: `tests.md`.
- Independent CLI probes (corrupt binding, garbage cancel marker on a
  terminal run, non-0700 and symlinked roots, usage matrix, u64
  bounds, standalone preservation) all behaved as designed; log
  `.raven/runhost-probe/probe.log`, exit 0.

Acceptance still rests with the command/review gates; the finer
crash cuts and storage/time negatives listed above remain open.

Retry (session-6 implement): no production defect found. Fresh gate
`mise exec -- python3 -B odin/runhost/check.py` exit 0, summary
`.raven/runhost/check-qfzc2bbi/summary.log`, complete log
`.raven/runhost-session6-fresh.log` (all stages passed, including
real-CLI fixtures in debug/speed and the standalone flowrun CLI suite).
Regressions: `odin/flowrun` 39/39 exit 0
(`.raven/runhost-session6-flowrun-test.log`), `odin/runstate` 14/14
exit 0 (`.raven/runhost-session6-runstate-test.log`). Design, proofs
and gates unchanged; finer crash cuts and storage/time negatives
above remain open, so acceptance stays with the independent gates.
Repository-wide `mise run test` was re-run by the test stage in its
sandbox and exited 1 only at `[test:aicli]`: the sandbox denies
writes under the resolved `ODIN_BUILD_ROOT` scratch (and, on a
retry with workspace scratch, PTY allocation), so the untouched
aicli process stage could not start; every runhost/flowrun/
runstate/runstore stage before it passed. Log:
`.raven/runhost-probe/mise-test.log`. This is recorded as an
environment limit of the test sandbox, not as a pass.

Retry (session-6 test, independent): no production defect found and
no production code changed. Fresh gate
`mise exec -- python3 -B odin/runhost/check.py` exit 0, summary
`.raven/runhost/check-qrk_a046/summary.log`, complete outer log
`.raven/runhost-test-fresh3.log` (all stages passed: design proof,
deps, quint check/test/run, 120 random traces, replay directed+random
in debug/speed with pristine-before-mutant and malformed controls,
Lean/Odin differential goldens, allocation-failure stage, native
9/9 in both modes, CLI fixtures 62/62 in both modes, standalone
flowrun CLI suite 1175/1175). Regressions: `odin/flowrun` 39/39
exit 0 (`.raven/runhost-test-flowrun.log`) and `odin/runstate` 14/14
exit 0 (`.raven/runhost-test-runstate.log`). Independent CLI probes
against the gate-built debug binary (standalone `run --help`
preserved, durable `run --store --help`, u64 max accepted then
missing-acquire, overflow and leading-zero IDs refused as usage,
no store created) are in `.raven/runhost-test-probe.log`, exit 0.
Environment note: in this sandbox the checkout-hashed build root
and Odin temp fallback under `/var/tmp` are denied, so two first
attempts failed only at Odin temp-dir creation (exit 1,
`.raven/runhost/check-l72b2gpu`, `.raven/runhost/check-uhsemrl7`);
the passing run pointed only TMPDIR/TMP/TEMP at a private mktemp
directory while every artifact stayed under `.raven/runhost/`.
Finer crash cuts and storage/time negatives above remain open;
acceptance stays with the independent command/review gates.

Retry (session-6 implement, Muse Ember): no production defect found;
no production code changed in this retry. Fresh gate
`mise exec -- python3 -B odin/runhost/check.py` exit 0, summary
`.raven/runhost/check-b1in1cqb/summary.log`, complete outer log
`.raven/runhost-session6-retry/check2.log` (all stages passed).
Regressions: `odin/flowrun` 39/39 exit 0 and `odin/runstate` 14/14
exit 0 in `-o:none` tracking mode (`.raven/runhost-session6-retry/
flowrun.log`, `runstate.log`). The first attempt in this sandbox
failed only at temp-dir creation under the checkout-hashed build
root (exit 1, `.raven/runhost/check-_b0noyjk`); the passing run
pointed TMPDIR/TMP/TEMP at `.raven/runhost-session6-retry/tmp/`.
Finer crash cuts and storage/time negatives remain open; acceptance
stays with the independent command/review gates.

Retry (session-6 test, independent, second): no production defect found
and no production code changed. Fresh gate
`mise exec -- python3 -B odin/runhost/check.py` exit 0, summary
`.raven/runhost/check-a40ww927/summary.log` (56 stages ok, no FAILED),
complete outer log `.raven/runhost-test-retry2/check.log` (all stages
passed: design proof with axiom audit 843 declarations/384 theorems,
deps, quint check/test/run, 120 random traces, replay directed+random
in debug/speed with pristine-before-mutant and malformed controls,
Lean/Odin differential goldens, allocation-failure stage, native 9/9
in both modes, CLI fixtures `checked=62 failures=0` in both modes,
standalone flowrun CLI suite 1175/1175). Regressions:
`odin/flowrun` 39/39 exit 0 (`.raven/runhost-test-retry2/flowrun.log`)
and `odin/runstate` 14/14 exit 0
(`.raven/runhost-test-retry2/runstate.log`). Independent CLI probes
against the gate-built debug binary
(`.raven/runhost-test-retry2/probe.py`, exit 0,
`.raven/runhost-test-retry2/probe.log`): standalone `run --help`
preserved, exact durable `run --store --help` and sole `status --help`
exit 0 touching no store, `--help` after the full durable prefix is
usage exit 2, overflow/leading-zero/zero run IDs and a relative store
root refused as usage with no store created, and u64-max ID
parse-accepted against an existing 0700 absolute store
(`missing_read`, exit 1). Two earlier probe drafts failed only on the
probe's own wrong assumptions (help placed after a store path; a
relative store path) and were corrected against `parse.odin`/design
before the passing run; no production behavior changed. TMPDIR/TMP/TEMP
pointed at `.raven/runhost-test-retry2/tmp/`. Finer crash cuts and
storage/time negatives above remain open; acceptance stays with the
independent command/review gates.

Retry (session-6 implement, Muse Ember 1.1, fresh): no production
defect found and no production code changed in this retry; reviewed
`coordinator.odin`/`execute.odin`/`parse.odin` against design-review
notes 1–6 (cancel=nil linearized appends, post-staging resample,
canonical run-id, grant/safety-only gate, verified-bit settlement).
Fresh gate `mise exec -- python3 -B odin/runhost/check.py` exit 0,
summary `.raven/runhost/check-bbrcz_vn/summary.log`, complete outer
log `.raven/runhost-session6-retry2/check.log` (all stages passed:
design proof, deps, quint check/test/run, 120 random traces, replay
directed+random in debug/speed with pristine-before-mutant and
malformed controls, Lean/Odin differential goldens, allocation-failure
stage, native 9/9 in both modes, CLI fixtures 62/62 in both modes,
standalone flowrun CLI suite against the same debug binary).
Regressions: `odin/flowrun` 39/39 exit 0
(`.raven/runhost-session6-retry2/flowrun.log`) and `odin/runstate`
14/14 exit 0 (`.raven/runhost-session6-retry2/runstate.log`).
Independent CLI probes against the gate-built debug binary
(`.raven/runhost-session6-retry2/probe.py`, exit 0,
`.raven/runhost-session6-retry2/probe.log`): standalone `run --help`
preserved, durable `run --store --help` and sole `status --help`
exit 0, `--help` after the full durable prefix is usage exit 2,
zero/leading-zero/overflow run IDs and a relative root refused as
usage with no store created, and u64-max ID parse-accepted
(`missing_read`, exit 1). The first probe draft failed only on its
own wrong assumption that a legitimate `status` creates no
`owner.lock`; corrected against design (status acquires) before the
passing run, with no production change. TMPDIR/TMP/TEMP pointed at
`.raven/runhost-session6-retry2/tmp/`. Finer crash cuts and
storage/time negatives above remain open; acceptance stays with the
independent command/review gates.

Retry (session-6 test, independent, third): one production defect
found and fixed in the shared effect pool. `Effect_Pool` held a single
`grant_copy` and pointed `Runner.grant` at it on every
`effect_pool_begin`; beginning a second effect overwrote the authority
struct while the first live worker was still reading it through
`agent_job` (benign only because runhost reuses one identical grant for
every step, but a data race and wrong authority for distinct grants).
Fix: per-slot grant copies in `pool_darwin.odin`, a per-job `Job.grant`
pointer in `run.odin` preferred by `agent_job` in `host_darwin.odin`
(standalone still falls back to `Runner.grant`), cleared on failed
start. New regression test `pool_per_job_grant_isolation` in
`odin/flowrun/pool_test.odin` begins two effects with different models
and requires distinct, unchanged per-job grants and an unset shared
`Runner.grant`. Pre-fix gate exit 0
(`.raven/runhost/check-kq41ujbj/summary.log`, outer log
`.raven/runhost-test-retry3/check.log`); post-fix gate
`mise exec -- python3 -B odin/runhost/check.py` exit 0, summary
`.raven/runhost/check-1dy7qyik/summary.log`, outer log
`.raven/runhost-test-retry3/check2.log` (all stages passed, CLI
fixtures 62/62 in both modes, standalone flowrun CLI suite against the
same debug binary). Regressions post-fix: `odin/flowrun` 40/40 exit 0
in debug and speed (`.raven/runhost-test-retry3/flowrun-fixed.log`,
`flowrun-fixed-speed.log`; one extra test over the previous 39) and
`odin/runstate` 14/14 exit 0 (`.raven/runhost-test-retry3/runstate-fixed.log`).
Independent probes against the post-fix gate-built debug binary
(`.raven/runhost-test-retry3/probe.py`, exit 0, 37 checks,
`.raven/runhost-test-retry3/probe3.log`): standalone help preserved,
durable helps touching no store, a 13-case usage matrix with no store
created, u64-max parse-accepted as `missing_read`, cancel of a missing
run creating no `h-` directory, cancel on a succeeded terminal exiting
1 with the identical view, grant-free resume of that terminal returning
the frozen view without launching, a garbage cancel marker on a
terminal having no effect, same-length source corruption and result
blob corruption each yielding the structural report (exit 1,
`corrupt_validate` / `bad_result`) with byte-identical views after
restore, corrupt binding refused with empty stdout, and non-0700,
symlinked and `/` roots refused. One probe draft first failed on the
probe's own `write_text(bytes)` bug under Python 3.9 and was corrected
before the passing runs. TMPDIR/TMP/TEMP pointed at
`.raven/runhost-test-retry3/tmp/`. Finer crash cuts and storage/time
negatives above remain open; acceptance stays with the independent
command/review gates.
Repository-wide `mise run test` was also re-run post-fix and exited 1
only at `[test:aicli]`: its `tempfile.TemporaryDirectory` under the
sandbox TMPDIR scratch is denied (`PermissionError` on
`$(python3 -B scripts/odin_paths.py)/ai-check-*`), the
same untouched-stage environment limit recorded above; every preceding
stage including the runhost/flowrun consumers passed. Log:
`.raven/runhost-test-retry3/mise-test.log`. This is recorded as an
environment limit, not as a pass.

Retry (session-6 implement, Muse Ember 1.1, verifier-trace fix): one
replay-harness defect found by the verifier's 1000-sample quint run
(seed 12345, trace 315 step 32) and fixed. Root cause: after `recover`
froze a dispatched entry ambiguous (step 10), the model keeps
`phase="dispatched"` with the spent right outstanding, and a later
perfect reply is correctly refused for the terminal head. The replay
runner in `replay/main.odin` synthesized a live Dispatched active
entry from the phase alone, ignoring `term`, so production
`matches_reply` accepted a reply that production `deliver` can never
settle (a terminal head has no Dispatched entry in
`rs.active_view`, and `advance`/`rs.prepare` freezes it). Fix: the
runner offers the active entry only when `!s.term`; no production
decision changed. Evidence: trace 315 failed replay pre-fix
(`STATE_MISMATCH` at step 32, exit 1) and passes post-fix; all 1000
traces of the original verifier set (`.raven/traces.4728434144/`) and
all 1000 freshly simulated seed-12345 traces
(`.raven/traces.4202297306/`) replay clean (`Replayed 1000 traces
(runhost) leaks=0 bad_frees=0`, exit 0). Fresh gate
`mise exec -- python3 -B odin/runhost/check.py` exit 0, summary
`.raven/runhost/check-lyn7deq3/summary.log` (0 FAILED), complete outer
log `.raven/runhost-session6-retry4/check.log`. Regressions:
`odin/flowrun` 40/40 exit 0 and `odin/runstate` 14/14 exit 0
(`.raven/runhost-session6-retry4/flowrun.log`, `runstate.log`).
TMPDIR/TMP/TEMP pointed at `.raven/runhost-session6-retry4/tmp/`.
Design, proofs and gates unchanged; finer crash cuts and
storage/time negatives above remain open, so acceptance stays with
the independent command/review gates.

Retry (session-6 implement, Muse Ember 1.1, review findings 1–6):
all six blocking findings from the latest review are addressed.
(1) Settlement staging in `coordinator.odin` `advance` now gates on
the canonical `record.event` (`Complete`/`Success` agent) instead of
the requested command, so a cancel/timeout/clock-loss record
(`Stop`/`Poll` with zeroed outputs) never stages; new CLI fixtures
cover cancel-at-settlement with one and with two dispatched agents
(exit 130, both keys uncertain, no `bad_result_stage` /
`internal_validate`). (2) `fs_darwin.odin` host barriers now apply
the file's own device (no self-comparison), verify 0700/UID/device/
extended-ACL absence (`acl_get_fd_np`) and exact `F_GETPATH`
spelling/basename in `walk_root`, `open_named_dir`, `make_host_dir`,
`write_immutable`, `read_private_file` and the cancel marker,
revalidate descriptor and name after I/O, map `ELOOP`/`ENOTDIR`/
`EACCES` to `Policy`, and accept a concurrent cancel marker only
when it verifies as an identical valid marker; CLI fixtures cover a
0755 host directory, an extended ACL on the binding, and a
case-aliased store root. (3) `dispatch_one` commits `Poll` or
`Stop(Clock_Lost)` when `consume_start` refuses and revalidates the
pinned host directory; clock-lost samples are pinned to
`head.last_ms` before proposal (covering the cancel-also-applies
case) and `session_clock_now` honours `ok == false`; structural
fallback emits `"terminal":null` when non-terminal; `execute`
performs typed `Request` validation (`validate_request`, usage
exit 2) for non-argv callers; an explicitly mismatched resume grant
is denied even on the safety-only path (grant-free safety-only
recovery remains the only exception, journal unchanged under a
wrong grant — fixture updated accordingly). (4) Internal helpers
in `coordinator/execute/fs_darwin/result/report.odin` are now
`@(private)` (package-internal); the public surface is
`process_main` plus the two pure decisions, enforced by an external
probe stage in `check.py` (a probe naming `advance`/`walk_root`/
`Session` must fail to compile). (5) `model.qnt` now models two
fanout items settling in either order behind an ordered `join`, a
competing-owner `takeover` that drops unspent rights, and a computed
sample clock (`lastMs <= now < deadline`, so expiry equality at
`now == deadline` refuses); revision advances per dispatch with no
fixed constant, and `replay/main.odin` mirrors these through the
production `consume_start`/`matches_reply` (including the item in
the key). `check.py` adds pristine/single-mutant/restored semantic
controls for missing acknowledgement, stale attempt, double
consume, reordered join and expiry equality. (6) `check.py` adds
the `deps.py odin/cmd/noko` closure stage and an `odin test
odin/flowrun` stage; CLI fixtures add the two-agent
cancel-at-settlement and host-privacy cases above, plus exact
launch-record checks, lost/bad-protocol/cleanup-failure agent
replies, SIGTERM/SIGHUP, duplicate markers and crash-after-marker,
width-1 crash-after-child-0, faster-failure-vs-held-sibling,
repeated equal items, 8-admitted/9-refused fanout declarations,
and corrupt-frame/swapped-blob/symlink/FIFO/hardlink storage
negatives, batch-budget-below-width and 256-charge exhaustion,
and crash-driver cuts at create/Reserve/Dispatch/result-sync/
receipt-commit plus boot-change/clock-regression/exact-expiry
takeover (166 checks per mode, both modes green in the gate
below; the crash driver is a test-only `-define:RUNHOST_DRIVER=true`
build whose barriers/fake clock are compiled out of production). Fresh gate `mise exec -- python odin/runhost/check.py` exit 0,
summary `.raven/runhost/check-uw7eydyz/summary.log`, complete outer
log `.raven/runhost/check-full4.log` (79 stages ok, no FAILED:
design proof, deps-runhost + deps-noko, external visibility probes,
quint check/test/run, 120 random traces, replay directed+random in
debug/speed, replay-negative and the five semantic controls,
differential goldens, allocation-failure stage, flowrun native
stage, runstore native stage, native 13/13 in both modes, CLI
fixtures (166 checks) in both modes, crash-driver builds in both
modes,
standalone flowrun CLI suite against the same debug binary).
Repository-wide `mise run test` exited 1 only at `[test:aicli]`:
its `tempfile.TemporaryDirectory` under the sandbox
`ODIN_BUILD_ROOT` scratch is denied (`PermissionError` on
`$(python3 -B scripts/odin_paths.py)/ai-check-*`),
the same untouched-stage environment limit recorded in earlier
retries; every preceding stage passed and later stages were not
reached in that invocation (log `.raven/runhost/mise-test.log`).
The runhost gate above was run separately to completion.
Remaining open items are narrower than the original Finding 6
list: Unknown_Commit resolution on both sides of rename including
create is evidenced by the runstore package cuts tests, now run
inside this gate as `runstore-native` (no process-level rename
fault injection exists); descriptor/thread-count equality is
evidenced by pool join-once tests rather than counted directly.
All other listed cuts (create/Reserve/Dispatch/result-sync/
receipt-commit crashes, competing-owner resume race, stale/duplicate
reply injection into `deliver`, lost/bad-protocol/cleanup-failure
replies, width-1 and dispatched-sibling fanout, faster-failure race,
batch budget, 8/9 items, 256 charges, SIGINT/SIGTERM/SIGHUP,
duplicate markers, crash-after-marker, cancel at settlement,
corrupt frame/swapped blob/symlink/FIFO/hardlink/ACL/alias storage
negatives, EPIPE, boot change, clock regression, exact expiry) now
have process or package fixtures in the gate. Acceptance still
rests with the independent command/review gates.

Retry (session-6 test, independent, fourth): no production defect
found and no production code changed. The verifier-trace replay fix
in `replay/main.odin` (offer the Dispatched active entry only when
`!s.term`, matching the model's `replyOk` `not(s.term)` guard and
production `deliver`, which settles only against `rs.active_view`
of a non-terminal head) was re-audited against `model.qnt`,
`pure.odin` `matches_reply`/`consume_start`, and
`coordinator.odin` `deliver`. Fresh gate
`mise exec -- python3 -B odin/runhost/check.py` exit 0, summary
`.raven/runhost/check-af4xt4wh/summary.log` (0 FAILED, all stages
ok: design proof with axiom audit 843 declarations/384 theorems,
deps, quint check/test/run, 120 random traces, replay
directed+random in debug/speed with pristine-before-mutant and
malformed controls, Lean/Odin differential goldens,
allocation-failure stage, native 9/9 in both modes, CLI fixtures
`checked=62 failures=0` in both modes, standalone flowrun CLI suite
1175 checks 0 failures), complete outer log
`.raven/runhost-test-retry5/check.log`. Independently, the
gate-built replay binary replayed trace 315 alone and both
1000-trace verifier sets clean (`Replayed 1000 traces (runhost)
leaks=0 bad_frees=0`, exit 0;
`.raven/runhost-test-retry5/trace315.log`, `replay1000a.log`,
`replay1000b.log`). Regressions: `odin/flowrun` 40/40 exit 0
(`.raven/runhost-test-retry5/flowrun.log`) and `odin/runstate`
14/14 exit 0 (`.raven/runhost-test-retry5/runstate.log`).
Independent probes against the gate-built debug binary
(`.raven/runhost-test-retry5/probe.py`, exit 0, 37 checks,
`.raven/runhost-test-retry5/probe.log`): standalone help preserved,
durable helps touching no store, a 13-case usage matrix with no
store created, u64-max parse-accepted as `missing_read`, cancel of
a missing run creating no `h-` directory, a durable agent run
succeeding with exactly one launch, cancel/resume on the succeeded
terminal returning the identical frozen view with no relaunch, a
garbage cancel marker on the terminal having no effect, same-length
source corruption and result-blob corruption each yielding the
structural report (exit 1) with byte-identical views after restore,
corrupt binding refused with empty stdout, and non-0700, symlinked
and `/` roots refused. TMPDIR/TMP/TEMP pointed at
`.raven/runhost-test-retry5/tmp/`. Repository-wide `mise run test`
was not re-run in this retry; the sandbox `test:aicli` environment
limit recorded above stands. Finer crash cuts and storage/time
negatives above remain open; acceptance stays with the independent
command/review gates.

Retry (session-6 test, independent, findings re-verification): no
production defect found and no production code changed. All six
review findings were re-audited in source and re-run fresh. Fresh
gate `mise exec -- python3 -B odin/runhost/check.py` exit 0, summary
`.raven/runhost/check-2mmg0t4d/summary.log` (79 stages ok, 0 FAILED:
design proof, deps-runhost + deps-noko, visibility probes, quint
check/test/run with 12 directed runs, 120 random traces replayed
debug+speed, replay-negative and five semantic controls, differential
goldens, allocation-failure stage, runstore-native + flowrun-native,
native 13/13 in both modes, CLI fixtures `checked=166 failures=0` in
both modes, crash-driver builds in both modes, standalone flowrun CLI
suite against the same debug binary), complete outer log
`.raven/runhost-test-findings/check.log`. Regressions:
`odin/flowrun` 40/40 exit 0 and `odin/runstate` 14/14 exit 0
(`.raven/runhost-test-findings/flowrun.log`, `runstate.log`).
Independent probes against the gate-built debug binary
(`.raven/runhost-test-findings/probe.py`, exit 0, 8 checks,
`.raven/runhost-test-findings/probe.log`) reproduce the review's
three empirical Finding 2 defects — 0755 host directory, extended ACL
on `binding`, and case-aliased store root are now all refused
(`policy_read`/`policy_acquire`, exit 1, empty stdout; previously exit
0) — plus succeeded-terminal identity after restore and same-length
source corruption yielding the structural report with byte-identical
view after restore. String scan of the fresh production binary finds
none of the five crash-driver barrier names (driver binary contains
all five), confirming `-define:RUNHOST_DRIVER=true` code is absent
from production. Non-terminal `"terminal":null` structural fallback is
asserted by the native `report_goldens` test (13/13 in both modes);
cancel-at-settlement (one and two agents, exit 130), mismatched-grant
resume denial with unchanged journal, and the create/Reserve/Dispatch/
result-sync/receipt-commit crash cuts are asserted by the 166-check
CLI fixtures in both modes. TMPDIR/TMP/TEMP pointed at
`.raven/runhost-test-findings/tmp/`. Repository-wide `mise run test`
was not re-run in this retry; the sandbox `test:aicli` environment
limit recorded above stands. Remaining narrower gaps are those
recorded in the findings retry above (Unknown_Commit process-level
rename injection; direct descriptor/thread counts); acceptance stays
with the independent command/review gates.

Retry (session-6 implement, Muse Ember 1.1, review findings F1–F4):
all four blocking findings from the latest review are addressed.
F2: `place_cancel_marker` now requires same device plus
`marker_name_ok` (device, extended-ACL absence, and exact
`F_GETPATH` basename) on the pre-existing marker branch, matching
the concurrent-create branch; Darwin `ELOOP` is corrected to 62
and used by name in `read_private_file`; the remaining internal
constants/helpers in `fs_darwin.odin`, `main_darwin.odin`, and
`driver_darwin.odin` are `@(private)`, and the external visibility
probe now names all of them. Busy-cancel CLI fixtures cover the
APFS case-aliased marker and the extended-ACL marker, both refused
with `policy_stage` while the owner is stopped. F3: post-staging
`lost2` samples are pinned to `head.last_ms` before re-proposal;
`dispatch_one` requires `sample2.now_ms >= head.last_ms` and, on
`consume_start` refusal, commits the exact refusing
`(sample2, lost2)` as Poll/Stop(Clock_Lost), failing closed when
no terminal decision freezes; `execute_reopen` passes one sampled
`(sample, lost)` pair through `safety_only` into `st.recover`
(no TOCTOU re-sample). F1: `model.qnt` now models two items
dispatched concurrently with per-item phase/attempt/generation/
revision/rights, per-item receipts (`out0`/`out1`), and the
ordered join output; `replay/main.odin` drives production
`consume_start`/`matches_reply`, production `fr.remaining_ms`
for expiry, and production `rs.prepare` join assembly (settling
item 1 before item 0) for the join output. The five semantic
controls now mutate the actual decision steps: missing-ack at
the refused start in `noack_run`, stale-attempt at the
`envAttempt=1` reply in `crash_reserved_run`, double-consume at
the second start in `double_consume_run`, reordered-join at the
accepted join output in `fanout_overlap_run`, and
expiry-equality at `now == deadline` in `expiry_run`. F4: a
compile-time driver hook injects thirteen mutated envelopes into
`deliver()` (every key field, generation, owner, and revision)
on restart resume; native tests cover every-field mutation,
duplicate-after-settlement, slot reuse under a new generation,
`handle_unknown` formatting for both predecessor shapes,
`started == false` pool exhaustion, u64 clock extremes,
single-sample `safety_only`, and in-flight allocation failures
on both the run and reopen paths. CLI fixtures add the width-1
crash-after-child-0-commits/child-1-reserves resume, deterministic
pending cancel (owner SIGSTOP), cancel-before-Dispatch
(`Unlaunched`, no uncertain keys), cancel-after-success, exact
pinned argv/env/stdin launch records, malformed untaken edge,
unsupported question node, RC1 zero-prior-reads isolation with
retained-reservation reuse refusal, missing-blob terminal
structural fallback, and non-terminal `"terminal":null`
structural fallback. Fresh gate
`mise exec -- python3 -B odin/runhost/check.py` exit 0, summary
`.raven/runhost/check-nppqtglx/summary.log` (all stages passed:
design proof, deps-runhost + deps-noko, expanded visibility
probes, quint check/test with 13 directed runs, 1000-sample
quint run, 120 random traces replayed debug+speed,
replay-negative and the five corrected semantic controls,
differential goldens, allocation-failure stage, runstore-native
+ flowrun-native, native 17/17 in both modes, CLI fixtures
`checked=202 failures=0` in both modes, crash-driver builds in
both modes, standalone flowrun CLI suite against the same debug
binary), complete outer log `.raven/rh-retry/gate.log`.
Regressions: `odin/flowrun` 40/40 exit 0 in debug and speed and
`odin/runstate` 14/14 exit 0 (`.raven/rh-retry/flowrun.log`,
`flowrun-speed.log`, `runstate.log`). TMPDIR/TMP/TEMP pointed at
`.raven/rh-retry/tmp/`. Design, proofs and gates unchanged;
acceptance stays with the independent command/review gates.

Retry (session-6 test, independent, F1–F4 re-verification): no
production defect found and no production code changed. Fresh gate
`mise exec -- python3 -B odin/runhost/check.py` exit 0, summary
`.raven/runhost/check-g_h3qp5f/summary.log` (79 stages ok, 0 FAILED:
design proof with axiom audit 843 declarations/384 theorems,
deps-runhost + deps-noko, visibility probes including the expected
exit-1 leak probe, quint check/test/run with 13 directed runs
including `fanout_overlap_run` and `takeover_run`, 120 random traces
replayed debug+speed `Replayed 13/120 traces leaks=0 bad_frees=0`,
replay-negative and five semantic controls, differential goldens,
allocation-failure stage, runstore-native + flowrun-native, native
17/17 in both modes, CLI fixtures `checked=202 failures=0` in both
modes, crash-driver builds in both modes, standalone flowrun CLI
suite 1175 checks 0 failures), complete outer log
`.raven/runhost-test-current/check.log`. Regressions:
`odin/flowrun` 40/40 exit 0 in debug and speed and `odin/runstate`
14/14 exit 0 (`.raven/runhost-test-current/flowrun.log`,
`flowrun-speed.log`, `runstate.log`). Independent probes against
the gate-built debug binary (`.raven/runhost-test-current/probe.py`,
exit 0, 8 checks, `.raven/runhost-test-current/probe.log`): durable
agent run succeeds with exactly the succeeded terminal, 0755 host
directory and extended ACL on `binding` refused `policy_read`,
case-aliased root refused `policy_acquire`, restored and
source-restored views byte-identical, same-length source corruption
yielding the structural report. String scan: production binary
contains none of `after_create/after_reserve/after_dispatch/
after_result_sync/after_receipt_commit/RH_CRASH_POINT` (driver
binary contains each), confirming the crash driver is compiled out
of production. Source audit confirmed the F1–F4 mechanisms:
`place_cancel_marker` requires same device plus `marker_name_ok`
on both existing and concurrent-create branches
(`result.odin:128`), Darwin `ELOOP=62` (`fs_darwin.odin:37`),
`dispatch_one` pins `sample2`/`lost2` to the refusing pair and
requires `now_ms >= head.last_ms` (`coordinator.odin:638`),
single-sample `safety_only` (`execute.odin:611`), and per-item
fanout state in `model.qnt`. Only edit this retry: corrected stale
counts in `tests.md` (13 directed traces, native 17, CLI 202) to
match the gate. TMPDIR/TMP/TEMP pointed at
`.raven/runhost-test-current/tmp/`. Repository-wide `mise run test`
was not re-run; the sandbox `test:aicli` environment limit recorded
above stands. Remaining narrower gaps (Unknown_Commit process-level
rename injection; direct descriptor/thread counts) stay as recorded
above; acceptance stays with the independent command/review gates.
