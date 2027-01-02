# Monitored progress pairs and reopen sequencing

Revised design on base `87cbcbec` (with real Hako SQLite and odin-graphql pins,
no Turso) for execution history reopen and paired writes. Independent Neon
review is required before implementation. Keep the
[restart contract](noko-progress-restart-cuts.md),
[activity clock](noko-session-activity.md) and
[reconciliation and durable windows](noko-reconcile-window-contracts.md) in
force. Unrelated operator, CLI, GraphQL and SQLite ownership boundaries stay
unchanged.

## Two independent root causes

Eight native runhost tests fail from two separate issues.

1. `monitored_pairs_are_version_one_only` in `odin/runhost/reconcile_read_test.odin`
   expects `!dok` from `decode_binding_contract` on a forged `NOKOHST4` plus
   `NOKORUN2` binding after `encode_receipt` returns false. Production is
   already correct. `decode_binding_contract` in `odin/runhost/pure.odin` is
   intentionally envelope-only (verified by `contract_matrix_test.odin` and
   specified in `noko-reconcile-window-contracts.md`). `decode_binding_any` in
   `odin/runhost/window_admit.odin` and `decode_binding_info` in
   `odin/runhost/binding_plan.odin` enforce `binding_is_v4 == h.monitored`, and
   `encode_receipt`, `decode_receipt` and `session_pair_valid` reject the
   forged binding.
2. All seven tests in `odin/runhost/progress_pair_clock_test.odin` fail at
   `clock_prepare` with `Stale_Key` (and `Corrupt` on reopen) because
   `clock_start` prepares `.Start` right after `Reserve` (`rc.init` leaves
   `attempt_n == 0`) and skips `.Claim`. Production also lacks the timed paired
   codec (`PAIR_TIMED_VERSION` 2, `PAIR_TIMED_BYTES` 584), so
   `progress_pre_append` skips `progress_stamp_time` on paired entries.

## Binding decoder contract

Keep all production binding and receipt decoders unchanged. Do not alter
`decode_binding_contract`, `decode_binding_any`, `decode_binding_info`,
`encode_receipt`, `decode_receipt` or `session_pair_valid`.

Update `monitored_pairs_are_version_one_only` in
`odin/runhost/reconcile_read_test.odin` while keeping its passing V1 monitored
control and `!monitored_pair(.V2)` check intact. On the forged `NOKOHST4` plus
`NOKORUN2` binding, assert all of the following.

* `encode_receipt` returns false.
* `decode_binding_any` returns false.
* `decode_binding_info` returns false.
* A hand-framed `NKORCP01` receipt carrying the forged binding with a valid
  recomputed outer SHA-256 is refused by both `decode_receipt` and
  `session_pair_valid`, returning zero `Receipt_Data{}`.

## One selected record owns the whole transition

At every confirmed journal prefix, live and reopened state must agree on
revision, commitment, engine head and image, attempt, usage ledger and maximum
observed UTC time. One pair advances the journal once and the engine twice.
Neither a staged image nor a primary alone authorizes settlement or launch.

* In `odin/runhost/progress_store_darwin.odin`, size the `progress_load_chain`
  entry buffer to `max(st.EVIDENCE_TIMED_BYTES, st.PAIR_TIMED_BYTES)` and read
  with private file checks and variable size. Dispatch exact `st.PAIR_BYTES`
  and `st.PAIR_TIMED_BYTES` to `st.evidence_pair_decode` and exact
  `st.EVIDENCE_BYTES` and `st.EVIDENCE_TIMED_BYTES` to `st.evidence_decode`.
  Reject every other length with `.Bad_Result`. Check binding v4, manifest,
  journal digest, predecessor and replacement ownership. Restore both pair
  images and replay Usage to identical final bytes before exposing the head.
  Missing selected evidence is `.Incomplete`. Ignore unselected debris. Reads
  never repair or launch.
* Bind the joined report to owner, slot generation, job token, route and
  attempt before reuse. Consume the attachment once on its matching operation
  and key. If cancel, expiry or clock loss wins, preserve the winning record
  without the displaced decision. For `Replace_Reserve` require one issued key
  as primary and the old event key for Usage. Keep the joint cap, charge and
  settlement reserve checks for both paired and single replacements.
* In `progress_pre_append`, let `Replace_Reserve` take `record.issued[0]` as
  `e.key` first so the old attempt's uncommitted time never transfers to the
  fresh replacement key. Then call `progress_freeze_events` and
  `progress_stamp_time` before the `attach.paired` branch so both paired and
  single entries carry their owning attempt's frozen callback time. Route pairs
  through `progress_publish_pair`, single replacements through
  `progress_publish_replace` and other singles through `progress_publish`.
  Remove the duplicate `RUNHOST_DRIVER` cut hooks around `progress_publish_pair`
  in `progress_pre_append` because `progress_publish_pair` owns them after
  validation. Write immutable images then optional companion events then entry
  then journal. Advance only after matching acknowledgement. Uncertain append
  requires reopen and grants no launch right.

## Timed paired entry

The v1 pair embeds `evidence_encode` and drops `observed_ms`. Post-append
acceptance would fold a time that reopen cannot recover. A paired Complete can
be the only carrier of a turn's callback time, so refusing it would break
ordinary monitored runs. Extend `odin/runstore/monitor_pair.odin` with a
versioned timed pair while keeping durable v1 records and
`odin/runstore/monitor_pair_test.odin` unchanged.

| Primary | Pair version | Total length |
| --- | --- | --- |
| Unobserved | `PAIR_VERSION` 1 | `PAIR_BYTES` 572, bytes unchanged |
| Observed | `PAIR_TIMED_VERSION` 2 | `PAIR_TIMED_BYTES` 584 |

* Derive all pair sizes from named constants (`PAIR_HEADER_BYTES` 12,
  `PAIR_USAGE_BYTES` 196, `EVIDENCE_BYTES` 332, `EVIDENCE_TIMED_BYTES` 344 and
  32-byte commitment) with no hardcoded magic file lengths.
  `PAIR_BODY` equals `PAIR_HEADER_BYTES + EVIDENCE_BYTES + PAIR_USAGE_BYTES`
  (540) and `PAIR_BYTES` equals `PAIR_BODY + 32` (572).
  `PAIR_TIMED_BODY` equals
  `PAIR_HEADER_BYTES + EVIDENCE_TIMED_BYTES + PAIR_USAGE_BYTES` (552) and
  `PAIR_TIMED_BYTES` equals `PAIR_TIMED_BODY + 32` (584).
* Version 2 replaces only the embedded primary with the exact timed evidence
  bytes (344 bytes, covering both unlogged v2 and logged v4 timed primary).
  Magic, domain, Usage fields and trailing commitment keep their order.
* Update `pair_commit` to use a `[len(PAIR_DOMAIN) + PAIR_TIMED_BODY]u8` buffer
  and hash `buf[:n + len(body)]`. Version 1 hashes the exact original
  `len(PAIR_DOMAIN) + PAIR_BODY` bytes and version 2 hashes
  `len(PAIR_DOMAIN) + PAIR_TIMED_BODY` bytes.
* Add `evidence_pair_bytes(p, out)`, shaped like `evidence_bytes`, returning
  length and commitment. Zero `out`. When `!p.primary.observed`, delegate to
  `evidence_pair_encode` and return `PAIR_BYTES`. When `p.primary.observed`,
  return length zero and an empty digest if `p.primary.observed_ms > EVIDENCE_TIME_MAX`,
  otherwise encode `PAIR_TIMED_VERSION` 2 with `evidence_bytes` for the primary
  and return `PAIR_TIMED_BYTES`. Keep `evidence_pair_encode` as the v1 encoder
  for existing callers.
* Update `evidence_pair_decode` to accept exact `PAIR_BYTES` or exact
  `PAIR_TIMED_BYTES` only. Require `PAIR_VERSION` 1 with untimed primary for
  `PAIR_BYTES` and `PAIR_TIMED_VERSION` 2 with timed primary for
  `PAIR_TIMED_BYTES`. Reject nonzero reserved bytes, bad commitment, primary
  decode failure, `primary.observed != timed`, wrong cursor end or failing
  `pair_shape_ok`.
* In `odin/runhost/monitor_usage_darwin.odin`, update `progress_publish_pair`
  to encode with `evidence_pair_bytes` into `[st.PAIR_TIMED_BYTES]u8`, reject
  length zero with `.Invalid`, decode `bytes[:size]` and require
  `ok && decoded == p` before any write. Validate chain acceptance and both
  images before any write or cut hook. Write only `bytes[:size]`.
* Under `RUNHOST_DRIVER`, call `cut_before_publish` inside
  `progress_publish_pair` after pair, chain and image validation and before the
  first write. Call `cut_after_publish` only after the entry write succeeds.

## Observation rights and clock fixture repair

Drain final callbacks before settlement. Fold only admitted sequences of the
open generation and attempt, discarding damaged batches. Freeze
`progress_stamp_time` by digest against the final key. Preserve later pending
observations across retry. Never substitute a scheduler sample for callback
UTC. Complete and Stop_Confirmed keep the reporting key and carry its time. A
replacement entry has a fresh key, so the old attempt's uncommitted time is
never transferred to it and does not block replacement. Times already committed
stay in the chain maximum.

In `odin/runhost/progress_pair_clock_test.odin`, update `clock_start` to commit
a valid `.Claim` (`DECISION_CLAIM` with matching route, input revision, auth
references and limit) after `Reserve` and before `.Start`, matching production
`progress_drive_darwin.odin`. Keep all seven tests and assertions intact.

## Acceptance script updates

* In `tests/monitor_usage/check.py`, define named constants for both pair
  lengths (572 and 584) and both single lengths (332 and 344). Use both pair
  lengths for paired selection and for the no-pair negative control, and both
  single lengths for the mixed-history check. Keep the count of two pairs.
  Slice the Usage image digest from the end of the actual entry (`data[-64:-32]`).
  Keep the replay reader API unchanged.
* In `tests/session_activity/check.py`, permit only the four named wire lengths
  (332, 344, 572 and 584) and require at least one timed entry (344 or 584).
  Damage the committed time in either timed form at its derived offset (311 in
  a 344-byte single entry and 323 in a 584-byte timed pair, computed from the
  pair header and timed body constants). Retain every refusal.

## Formal checks and regression tests

* Add `odin/runstore/monitor_pair_timed_test.odin` testing untimed and timed
  pair round-trip through `evidence_pair_bytes` and `evidence_pair_decode`
  (including logged timed primary), every single-byte flip, truncation,
  trailing byte, version/length mismatch (v1 with 584 bytes and v2 with 572
  bytes), `observed_ms > EVIDENCE_TIME_MAX` refusal with length zero, and chain
  acceptance of timed pairs. Keep `odin/runstore/monitor_pair_test.odin`
  unchanged.
* Extend `odin/sessionview/proofs/SessionActivity.lean` (keeping every existing
  theorem intact, with no `sorry`, `admit`, `native_decide` or new axioms) to
  prove the exact version-to-length bijection for single and paired evidence
  (332, 344, 572, 584), rejection of mismatched version/length or times above
  `timeMax`, and live/reopen maximum equivalence over any confirmed prefix of
  single and paired entries.
* Preserve deterministic Quint witnesses, production replay and failure
  controls in `odin/runstore/model.qnt`, `odin/runhost/model.qnt` and the
  existing verification suites (`verify:monitor-usage`,
  `verify:session-activity`, `verify:progress-cuts`, `verify:run-reconcile`).

## Minimal implementation scope and verification

Limit implementation edits to the smallest required subset of the approved
paths and do not edit `mise.toml`.

| Path | Planned change |
| --- | --- |
| `odin/runstore/monitor_pair.odin` | Timed pair v2 constants, `pair_commit` slice hash, `evidence_pair_bytes` and v1/v2 decode |
| `odin/runstore/monitor_pair_timed_test.odin` | Timed pair round-trip, damage, mismatch, bound and chain tests |
| `odin/runhost/monitor_usage_darwin.odin` | Lossless `progress_publish_pair` and validated `RUNHOST_DRIVER` cut hooks |
| `odin/runhost/progress_store_darwin.odin` | 572/584 reopen decode, `progress_stamp_time` before pair branch, single cut ownership |
| `odin/runhost/progress_pair_clock_test.odin` | Commit `.Claim` before `.Start` in `clock_start` |
| `odin/runhost/reconcile_read_test.odin` | Assert admission and hand-framed receipt refusal on forged `NOKOHST4` plus `NOKORUN2` |
| `tests/monitor_usage/check.py` | Accept 572/584 pair sizes, 332/344 single sizes and tail-sliced Usage digest |
| `tests/session_activity/check.py` | Permit 332/344/572/584 sizes and derived time-damage offset for 344 or 584 |
| `odin/sessionview/proofs/SessionActivity.lean` | Version/length bijection and live/reopen paired clock maximum theorems |

Verification owns the eight focused runhost tests in `-o:none` and `-o:speed`
with `ODIN_TEST_FAIL_ON_BAD_MEMORY=true` under an isolated fixture directory
containing `.raven`, full `odin/runstore` and `odin/runhost` native suites in
both modes, Lean proofs (`Runstore.lean`, `Runhost.lean`, `RunhostRepair.lean`,
`Settlement.lean`, `SessionActivity.lean`), Quint typechecks and replays, and
the scoped acceptance gates.
