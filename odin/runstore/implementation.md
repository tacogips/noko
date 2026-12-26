# Runstore implementation report

Scope: `odin/runstore` only. `odin/runstate` is consumed unchanged; its
state model is never forked. Acceptance is **not** claimed here: the
designated command gate (`.raven/noko-runstore-check.log`) predates the
current tree and must be re-run by its owner, and an independent review
must still pass. This report records the implementation and the fresh
verification observed for it.

## Contract delivered

A durable local single-writer run journal on Darwin implementing the
reviewed design in `design.md` (proofs in `proofs/Runstore.lean`, models
in `model.qnt` / `publication.qnt`, all preserved unchanged):

- Bounded sealed image: fixed-size header, framed `rs.Record`s chained by
  SHA-256 digests, terminal seal; oversized, truncated, spliced, corrupt,
  stale-checkpoint and unknown-tag images are rejected before allocation
  or with precise structural reasons.
- Exclusive ownership: pinned trusted root fd, store lock, per-acquisition
  generation token validated on every call; copied/recycled handles and
  stale tokens are rejected without harming the live owner.
- Compare-and-commit publication: whole-image copy-on-write through a
  private `pending` candidate, `fsync` + `F_FULLFSYNC`, same-directory
  `renameat`, directory sync; acknowledgement only after the commit is
  durable. At most one winner per predecessor revision.
- Crash recovery: abandoned candidates are never promoted implicitly;
  `resolve`/`resolve_initial` report `Selected`/`Not_Selected` from a real
  attempt, including a selection-barrier failure after rename. Recovery
  fences ordinary `append` until `recover` commits `Ambiguous` for
  uncertain dispatched work; uncertain effects are never relaunched.
- Replay: `rebuild` folds the selected history through `rs.rebuild` with
  a streaming reader, verifies the chain envelope per frame (the validation and
  staging loops read `FRAME_BLOCK` frames per call; a chain recheck without a
  cancel callback or observer reads twice as many, and such a carried copy
  also writes twice as many per call), and returns
  distinct `Missing_Result`/`Bad_Result`/`Cancelled` reasons.
  `inspect` exposes terminal metadata without reading agent blobs.
- Storage hygiene: non-local volumes rejected at `acquire` (`fstatfs`
  `MNT_LOCAL`); `F_FULLFSYNC` errno classified (`ENOTSUP`/`EOPNOTSUPP`/
  `EINVAL` → `Unsupported`, else `IO`); symlinked/FIFO/hardlinked entries
  and extended ACLs rejected as `Policy` without poisoning a live owner;
  only fixed metadata crosses the journal boundary (secret scan passes).
- Bounded append: three full-image passes (validate once, copy with
  inline chain verification, one post-sync candidate validation) and
  optional `Cancel_Check` sampled between frames and before publication
  on `append`, `create`, `recover`, `resolve`, `resolve_initial`.

The storage interface stays isolated behind `Owner`/`Stamp`/`Binding`:
the future catalog indexes committed runs through `inspect` summaries
keyed by (identity, revision, digest) and cannot authorize writes.

## Prior review dispositions

`review.md` (session-4, REJECTED) findings F1–F6 are addressed in
production code and fixtures; F7 (unreconciled diary reports) is addressed
by this report and `tests.md`. Non-blocking notes are also in: failure
receipts require a failure cause, explicit wire-tag bijections are
asserted for all v1 enums, and the `create` journal-absence check retries
on `EINTR`.

## Verification observed (this tree)

| Command | Result | Complete log |
| --- | --- | --- |
| `odin test odin/runstore -vet -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` (10 threads) | 130/130 exit 0, seed 154629366220312 | `.raven/runstore-fix1/pkg-none.log` |
| same `-o:speed -define:ODIN_TEST_THREADS=1` | 130/130 exit 0, seed 154734893635514 | `.raven/runstore-fix1/pkg-speed.log` |
| `python3 -B odin/runstore/check.py` | exit 0: deps, publication witnesses+samples, Lean compile, size vectors, consumer/replay builds both modes, two-process contention, loop-kill cuts, publication linkage incl. allocfail, 6 directed replays, controls, 3 mutations | `.raven/runstore-fix1/check.log`, evidence `.raven/runstore-check.hmxlog49` (first line of log) |
| `quint run odin/runstore/model.qnt --invariant safe --max-samples 1000 --seed 12345` | no violation, exit 0 | `.raven/runstore-fix1/quint-random.log` + `.raven/runstore-fix1/replay-1000.log` (direct replay of the generated 1,000 traces) |
| `mise run build:noko` | exit 0 | `.raven/runstore-fix1/build-noko.log` |

`mise run test` was not run: its flowapi task opens sockets outside this
stage's no-network scope.

## Fixture coverage (design T1–T6)

T1 format corpus/truncation/rehashed-malformed/4095–4096 boundary; T2
two-process contention, copied/forked handle rejection, stale-token and
late-completion rejection; T3 symlink/FIFO/ACL/mode privacy, short-write
and EINTR injection, secret scan, descriptor-leak accounting; T4
loop-kill cuts before/after acknowledgement, abandoned-candidate
non-promotion, injected sync/selection failures resolving
`Unknown_Commit` both ways; T5 public fanout including reverse-order
completion (`fanout_reverse_test.odin`), dispatch-takeover `Ambiguous`
freeze, deadline equality, clock regression, agent-blob
missing/tampered/invalid-UTF-8 vs. inspect metadata; T6 multi-run
isolation with corrupt neighbor and abandoned reservation.

## Remaining gaps (stage stays open)

- No VM/power-cut rig exists in this environment: power-loss durability
  rests on honored local `fsync`/`F_FULLFSYNC` (gated by `MNT_LOCAL` and
  errno classification) plus process-kill and seam-injected barrier
  faults. Process death is never claimed as power loss.
- `publication.qnt` is linked to production at fixture level
  (`tests/publication_link.py`); it is not a formal refinement proof.
- Consumer `allocfail` covers plan-compilation allocations under a
  tracking allocator; workspace allocation in the consumer still uses
  the default allocator.
- Catalog indexing, CLI, GraphQL and process-restart coverage are
  pending downstream consumer tests, not package tests.

## Migration position

Evidence mapping: `docs/migration/references.tsv` →
`.raven/durable/evidence.9sl63on6/noko/`, `docs/migration/riela.tsv` →
`.raven/durable/evidence.9sl63on6/riela/`. Archived plans were treated
as evidence only. Decisions (SQLite replaced by the sealed single-writer
journal; abandoned timeout threads replaced by owned synchronous I/O)
are recorded in `design.md`. Recovery cases RC1–RC7 remain open/partial;
none closes here. P6 `records`/`dispatch` gates remain open (historical
server line 903 before corrections 905/969–971; plugin line 1162 before
1171–1174/1221–1223), as do `GAP-P705C-01/03/04`. All 12 historical
exclusions in `replacements.tsv` remain unresolved with their named
consumers and fixtures; no exclusion is inherited.

## Session-5 review dispositions (findings 1–3)

1. **Public backdoor removed.** `append_internal`, `Select_Fn` and
   `Sync_Fn` are now `@(private)`; the only public write entry points are
   `create`, `append` and `recover`. Fault-injection seams live in
   package tests (`cuts_test.odin`), and `create` gained the same private
   `create_internal` seam for sync/selection faults. Replay and consumer
   no longer reference any seam (grep-verified; both build externally).
2. **Model invariant fixed and reachable.** `safe` now admits the
   `loseAckMiss` intermediate state (`Ready`, `lost`, `proposed == head+1`
   unselected) and the clearing `resolve -> Not_Selected` transition
   (meta-only change, durable fields unchanged), instead of masking both
   behind a final-state-only `.expect`. Every directed run checks
   `.expect(safe)` after each step. `action step` now emits `loseAckMiss`
   from `Ready` (202 occurrences in the 1,000 seed-12345 traces, up from
   0). Replay drives `beforeSelect`/`loseAckMiss` through public
   cancellation at the Select sample (genuine staged candidate and
   proposed digest, nothing selected), `loseAck` through a durable commit
   resolved `Selected` after reopen, and the full 1,000 generated traces
   replay clean (`Replayed 1000 traces (runstore) leaks=0 bad_frees=0`).
   The generic `.raven/raven quint test` wrapper reports a stale-runner
   mismatch at step 0; the freshly built `odin/runstore/replay` binary
   replays the same generated traces successfully, and that direct replay
   is the evidence recorded here.
3. **Fixture discrimination strengthened.** Fanout entries now return
   distinct per-item payloads (`left-out`/`right-out`, keyed by ticket
   item) and both the live and rebuilt heads assert
   `rs.terminal_result` joined text `["left-out","right-out"]`, so a
   swapped join fails. The wave is interrupted after one accepted sibling
   (owner loss, reacquire, rebuild, recover renewing only the reserved
   sibling with a fresh attempt; the prior attempt is `Stale`).
   `public_extended_acl_rejected_as_policy_without_poisoning_owner`
   covers journal and run-directory ACLs through public
   inspect/append/rebuild (`Policy`, owner live and usable after ACL
   removal). Create sync/selection faults (before and after rename) are
   injected in-package and resolved via `resolve_initial`
   (`Incomplete` fenced, resp. `Selected` + revision-1 replay). A real
   `rs.prepare` clock-regression record commits `Timeout` through public
   append and replays. Consumer `pubstage` now interrupts a real
   `store.append` at the Select sample (genuine sealed candidate,
   `pubcheck` asserts its exact revision-2 size) instead of hand-writing
   junk bytes. `cuts.py` kills at ack counts 1, 3, 9 and 30 (create,
   seed wave, pre-terminal), each requiring SIGKILL, the unbroken run of
   acknowledgements from 1 and two equal reopens in
   `[last_ack, last_ack+1]`. The cut at 30 pauses the writer there, so the
   kill cannot lose the race with its end. `check.py` runs `cuts.py` once per
   mode into its own log; `publication_link.py` judges that whole log and the
   witness log, and repeats neither run. It also judges the two rows of the
   mode's one `contention.py` log and `check.py` requires its whole ordered
   transcript. The sampled invariant needs one whole positive result line of
   the pinned `quint run` report.
