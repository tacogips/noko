# Runstore test report

130 native `@(test)` procedures in `odin/runstore`, plus the external
consumer, contention, cuts, publication-linkage, replay and mutation
fixtures driven by `check.py`. Acceptance is not claimed by this report:
the designated gate `.raven/noko-runstore-check.log` predates the current
tree and must be re-run by its owner.

## Commands observed (this tree)

| Command | Outcome | Complete log |
| --- | --- | --- |
| `odin test odin/runstore -vet -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` (10 threads) | 130/130, exit 0, seed 154629366220312 | `.raven/runstore-fix1/pkg-none.log` |
| same `-o:speed -define:ODIN_TEST_THREADS=1` | 130/130, exit 0, seed 154734893635514 | `.raven/runstore-fix1/pkg-speed.log` |
| `python3 -B odin/runstore/check.py` | exit 0; evidence `.raven/runstore-check.hmxlog49` | `.raven/runstore-fix1/check.log` |
| `quint run odin/runstore/model.qnt --invariant safe --max-samples 1000 --seed 12345` | no violation, exit 0 | `.raven/runstore-fix1/quint-random.log` + `.raven/runstore-fix1/replay-1000.log` (direct replay of the generated 1,000 traces) |
| `mise run build:noko` | exit 0 | `.raven/runstore-fix1/build-noko.log` |

`check.py` runs, in both `-o:none` and `-o:speed` where applicable:
package dependency checks via the odin-package-design helper, Lean
compilation and 4,102 `image_size` vectors, two-process
release/kill contention, loop-kill cuts (reopen equals last ack or next
complete image, verified twice), publication linkage
(before-rename/acknowledged/after-rename/stale-owner witnesses plus
tracking-clean `allocfail`), 6 directed Quint replays, replay controls,
and 3 mutation controls (pristine/mutant/restored).

`mise run test` was not run: its flowapi task opens sockets outside this
stage's no-network scope.

## Coverage by design fixture (T1–T6)

- **T1 format:** golden/structural corpus, truncation at every byte of a
  small image, rehashed malformed tags/counts/terminal/active fields,
  spliced/older-sealed rollback against checkpoints, FIFO/symlink
  journal rejection, wire-tag bijection asserts, public revision
  4095/4096 terminal boundary, public oversized (MAX+1) journal rejected
  by `inspect`/`rebuild` as `Policy` without poisoning, readable again
  after exact-size restoration (`oversized_public_test.odin`).
- **T2 contention:** standalone `fork-owner` consumer mode and
  two-process release/kill race in `check.py` (busy=1, one committed
  successor, stale loser, two reopens); copied-owner handle rejected
  without harming the live owner; late completion after `Recover`
  rejected as exactly `Frozen` with an unmoved head and unpoisoned owner.
- **T3 storage:** symlink/FIFO at journal, run directory and `pending`
  via public calls (policy rejection, referent unmodified, owner not
  poisoned), mode/uid/link privacy, short-write and EINTR helper
  injection at staging cuts, `F_FULLFSYNC` errno classification,
  `fstatfs` local-volume gate, journal secret scan, exact
  descriptor-leak accounting on rejected appends.
- **T4 cuts:** deterministic loop-kill cuts after 3 and 9 acks with
  double reopen; abandoned `pending` candidate observed unpromoted via
  consumer `pubstage`/`pubcheck`; selection failure before rename
  resolves `Not_Selected`, selection barrier failure after rename
  resolves `Selected`, both from real attempts through public calls;
  pre-selection cancellation preserves the head. Create sync/selection
  faults (package-private seams) resolve via `resolve_initial`
  (`Incomplete` fenced before rename, `Selected` after rename); consumer
  `pubstage` interrupts a real append at Select and `pubcheck` asserts
  the exact sealed candidate size; loop kills at acks 1/3/9/30 reopen in
  `[last_ack, last_ack+1]`. Public cancel-at-Select also drives replay
  `beforeSelect`/`loseAckMiss` with genuine proposed digests.
- **T5 replay:** production replay folds through `rs.rebuild`; public
  fanout Reserve→Dispatch→Complete→join→terminal including
  reverse-order completion of a concurrency-2 wave with distinct
  per-item payloads asserted through `rs.terminal_result` joined text on
  live and rebuilt heads (`fanout_reverse_test.odin`), interrupted after
  one accepted sibling with reservation-only renewal; a real
  `rs.prepare` clock-regression record commits/replays `Timeout`;
  dispatch→takeover→recover commits
  `Ambiguous` with one uncertain entry and freezes ordinary work;
  deadline equality commits `Timeout`, clock-regressed forged records
  rejected; agent blob missing/tampered/invalid-UTF-8 give
  `Missing_Result`/`Bad_Result` through `rebuild` while `inspect`
  retains terminal metadata.
- **T6 reservation/projection:** reservation fencing, empty-reservation
  `Incomplete`, `resolve_initial`/`resolve` prefix resolution,
  multi-run isolation (corrupt run 7, intact runs 8/10, abandoned
  reservation 9 `Incomplete`), consumer `inspect` refresh keyed by
  (identity, revision, digest).

## Recovery cases, service gates, exclusions

RC1 is partial (reservation, corruption, FIFO, abandoned candidate);
RC2–RC7 remain open, including catalog/CLI/GraphQL/restart consumer
coverage. The P6 `records`/`dispatch` gates and `GAP-P705C-01/03/04`
remain open. All 12 `replacements.tsv` exclusions remain unresolved
with their named consumers and fixtures; none is inherited or closed.

## Open items

Power-loss durability has no VM/power-cut rig in this environment
(process-kill cuts and seam-injected barrier faults only; honored local
fsync/`F_FULLFSYNC` remains an explicit assumption). `publication.qnt`
linkage is fixture-level, not a formal refinement proof. Consumer
`allocfail` covers plan-compilation allocations only. The designated
command gate must be re-run against this tree by its owner.

## Independent test-stage verification (this tree, fresh logs)

| Probe | Outcome | Log |
| --- | --- | --- |
| `odin test odin/runstore -vet -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` | 130/130, exit 0, seed 155560071814403 | `.raven/runstore-test-verify/pkg-none.log` |
| same `-o:speed -define:ODIN_TEST_THREADS=1` | 130/130, exit 0, seed 155624760431078 | `.raven/runstore-test-verify/pkg-speed.log` |
| `python3 -B odin/runstore/check.py` | exit 0, evidence `.raven/runstore-check.emx5bcgg`; cuts at acks 1/3/9/30 (`reopened == last_ack`), contention `busy=1 committed=1 stale=1`, 3 mutation controls killed/restored, 4 replay controls exit 1 + 2 exit 0 | `.raven/runstore-test-verify/check.log` |
| `quint run model.qnt --invariant safe --max-samples 1000 --seed 12345` + 6 directed | no violation, exit 0; 6 passing | `.raven/runstore-test-verify/quint-random.log`, `quint-directed.log` |
| 1,000 ITF traces (`--n-traces 1000`) replayed through fresh production `replay` binary | `Replayed 1000 traces (runstore) leaks=0 bad_frees=0`, exit 0; `loseAckMiss` occurred 199 times in 161 traces (implement stage reported 202; count differs this run, occurrence/replay confirmed) | `.raven/runstore-test-verify/replay-1000.log`, `itf1000/` |
| External probe importing `rs.Select_Fn`/`rs.Sync_Fn`/`rs.append_internal` | compile exit 1, all three `is not exported by 'rs'` — backdoor closed confirmed outside the package | `.raven/runstore-test-verify/probe-private.log` |
| `mise run build:noko` | exit 0 | `.raven/runstore-test-verify/build-noko.log` |

Acceptance remains **false**: `.raven/noko-runstore-check.log` (mtime
01:18:55) predates the current tree (`append_darwin.odin` 01:26:50,
`model.qnt` 01:27:31) and must be re-run by its owner; RC1 partial,
RC2–RC7, P6 gates, 12 replacements, power-loss rig, formal
`publication.qnt` refinement, and catalog/CLI/GraphQL/restart consumers
remain open as above. `mise run test` not run (socket tasks outside scope).
