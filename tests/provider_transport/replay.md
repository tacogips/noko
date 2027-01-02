# Provider transport replay (Gate A)

`replay.py` replays `Session.qnt` through the compiled guarded consumer
(`consumer/main.odin` over `odin/providertransport/trace_adapter.odin`) and
then proves that named mutants of the production package are caught.

Nothing here was run by its author. The coordinator runs it. No claim of
success is made, and the findings below come from reading the code only.

## Run

```
python -B tests/provider_transport/replay.py [--work DIR] [--mode none|speed|both]
    [--baseline-only] [--seeds N,N] [--traces N] [--steps N]
```

Run it under `raven builds run` with `odin` and the `quint` pinned in
`mise.toml` on `PATH`. The replay checks the Quint version at startup.

* `--work` is a new or existing subdirectory of the checkout's `.raven`. Each
  run makes its own `run.XXXXXXXX` inside it, with a private `tmp` used for
  `TMPDIR`, `TMP` and `TEMP`. Without `--work` it uses `RAVEN_RUN_DIR` when that
  is inside `.raven`, else `.raven/provider-transport-replay`. A path outside
  `.raven` fails closed. Nothing is written elsewhere.
* `--mode` selects the build (`none` is `-o:none`, `speed` is `-o:speed`).
  Default `both`. `--baseline-only` replays the original package only (no
  mutants, no restored baseline), for fast iteration.
* `--seeds`, `--traces`, `--steps` size the seeded `quint run` traces
  (defaults 12345 and 5162887, 120 traces, 40 steps).
* Exit 0: everything agrees. 1: a mismatch, invariant breach, abnormal
  consumer, a step production cannot take, build failure, surviving mutant or
  harness error. 2: usage. No known failure is accepted and there is no exit
  code for one. Every step of every deterministic and seeded trace is sent and
  compared, none is cut, skipped or shortened.

## What it does

1. `quint typecheck`, then `quint test --match=Test$ --backend=rust` writes one
   ITF trace per deterministic witness. Names are discovered from `Session.qnt`
   and must equal 44. The 42 names the design lists are a retained minimum and
   not a cap, and two named witnesses were added, `early_seal_family_failedTest`
   and `stalled_dial_write_reentryTest`. `replay.py` fails if either is missing
   or the count differs. Nonvacuity: each witness has a step
   after `init`, the union covers every operation, stage and fault, and a
   witness that the replay would have to cut fails.
2. `quint run --init=init --step=step --invariant=safe --backend=rust` writes
   seeded traces for each seed. A violated model invariant fails the run.
3. The consumer is built per mode with `-define:PROVIDER_TRANSPORT_TRACE=true`
   from the original checkout.
4. Each ITF state is sent as `{"op":..., "inp":...}`. Nothing else leaves the
   replay: no `res`, no `m`, no earlier observation. The reply is compared in
   this order: row identity, `res` (through the README mapping), progress `n`,
   then every field of `m` in a fixed table (stage, fault, counters, latches,
   `fired`, clocks, `start prev turn_end phase_end op_end`, ownership, handed,
   closed, released, `late bytes rx`, `phase` exactly, pin, peer, `last_write`,
   `writes_at_fault`, `writes_at_release`, `frees`, and the native resolver
   counters `resolver_live ports_live port_cancels cancel_mask double_cancel`
   described below). The first difference is printed as
   `MISMATCH <trace> row N op X inp {...} field F: expected E observed O`.
5. Invariants of the observations alone (never read from the model): at most one
   dial, connect, resolver start, descriptor close and free, no stray close, no
   bad free, `possible_write == (writes > 0)`, writes frozen at the first fault,
   a latched fault never changes, no write after release, pin is a public
   address id, phase end within the turn, every write guarded by the pinned peer
   and a strict deadline, no native resolver port cancelled twice, the cancel
   count equal to the set of cancelled ports, and no port outstanding outside
   `Dialing` or after a cancel. The consumer's `end` record must report no leak.
6. A tamper control changes one expected `bytes` value of `successTest` and
   requires the replay to name that row and field.
7. Mutants (below) are built from disposable copies. After all mutants the
   checkout sources are re-hashed (they must be unchanged), the baseline is
   rebuilt and replayed again, and its verdict must equal the first one.

A reply with `skew` true is repeated up to three times, then reported abnormal.

## Mutants

Each mutant is a copy of `odin/providertransport` and `consumer` under the run
directory, with `vendor` linked to the original, so every relative import stays
as in the checkout. Each edit anchor must occur exactly once or the harness
fails. The consumer source is unchanged. A mutant counts as detected only when
it built, the process exited `0` or `1` (`1` is the consumer's own `end` leak
report) and printed a complete `end` record, and its replies diverge
semantically on the named witness. A build failure, protocol error (`2`),
signal, timeout, missing reply or an expected-call rewrite is never a
detection. A mutant that does not diverge on its witness is reported with any
other trace where it does diverge.

| Mutant | Edit | Witnesses |
| --- | --- | --- |
| mixed-set-accepted | `answer_select` skips `addr_public` | `mixed_answersTest`, `mixed_answers_reversedTest` |
| peer-ignored | `session_peer` skips the tuple compare | `peer_port_mismatchTest`, `peer_address_mismatchTest` |
| trust-result-ignored | `session_tls` accepts validation and protocol failure | `tls_validationTest`, `tls_protocolTest` |
| expiry-after-equality | `>` for `>=` in `check`, `clock_check`, `session_write` | `incomplete_then_stallTest`, `op_timeout_equalityTest` |
| metadata-refreshes-deadline | metadata read extends `phase_end` (adapter stand-in, see R3) | `head_timeout_and_trickleTest` |
| write-guard-skips-fault | `write_allowed` drops its fault test and the stage test that implies it, and `trace_write` asks `write_guard` after a stopped `check` (see R5) | `partial_then_revokeTest` |
| second-close-closes-again | `native_close` keeps `fd` after closing | `idempotent_teardownTest` |
| release-keeps-owner-handle | `release` does not clear the owner handle, so a later release reaches freed storage | `idempotent_teardownTest`, `release_unusedTest` |
| repeated-dial-admitted | `session_dial` admits a second dial | `repeated_dialTest` |
| revocation-before-expiry | `check` probes revocation before absolute expiry | `turn_beats_revokeTest` |

## Mapping between model and consumer

Per `consumer/README.md`. Applied by the replay, not weakened:

* Model stage `PeerVerified` is `Peer_Verified`. `clockFault` is `clock != None`.
  `trustPending` is Pending result in stage `PeerVerified`.
* Resolver lifetime has two parts, compared separately. The model's
  `resolverLive` is the logical lifetime, from the admitted dial to seal or the
  first teardown. The Darwin API gives one reply per family port, and a
  delivered port is consumed and must never be cancelled. The native
  outstanding set is therefore `resolverLive` minus the families that have a
  delivery (`done4`, `done6`). The replay derives from the model, per step:
  `ports_live` (outstanding count), `resolver_live` (`ports_live > 0`), and
  whenever `resolverCancels` grows, the ports that were outstanding at that
  step are added to the expected `cancel_mask`. `port_cancels` is its
  population count. All four are compared exactly with the observed values,
  and `double_cancel` must be false. `resolverCancels` itself stays a model
  fact for the logical teardown.
* Snapshot order is A records, then AAAA records, whatever the callback order,
  so the pin is the first A record when there is one. The model keeps `acc` for
  A and `acc6` for AAAA. A family delivery that fails (error status or more than
  64 records in one delivery) ends the wait at the next `seal` with
  `Resolution`, cancelling the other family if it has no delivery.
* A `write` that moves no bytes is a hard failure of the send. The attempt
  stays counted, `io_failed` is set and the session stops with `Policy`. `closed` is true
  also when the handle is released. `last_write` is compared fully only once
  `writes > 0`, its `end` always (`-1` before any write).
* `res`: `Partial` is `Ok`, `Peer` is `Policy_Denied`, `Policy_Denied` of an
  out of order `tls` may be `Tls_Protocol`. `Timeout` is `Timeout`. On a dial
  step `Cancelled` is `Cancelled`, `Revoked` is `Cancelled` with `prod_op
  Revoked`, `Clock` is `Invalid_Input` with `prod_op Clock`. On `write` and
  `read` (and `tick` after hand-out) `Cancelled`, `Revoked` and `Clock` are
  `Error` with that `prod_op` (`tick`: the name itself). After release every
  operation answers `Released`, `Noop`, `Ignored`, `False` or `Ok` as the
  adapter defines, and `init` with `dest 0` answers `Ok` in a `Terminal` session.
* Not observable, so not compared: `acc total done4 done6 resErr sealed
  targetOk connectTo peerOk tlsDone recheckOk eof tlsLive`.

### Steps production cannot take

The model's `step` action only explores steps that the production dial and the
pinned client can take, because the dial is one serialized procedure and the
client holds no connection before the hand-out. The replay checks this on every
trace, deterministic or seeded, and a trace holding such a step fails with
`ABNORMAL` (the step is still sent and compared). Nothing is cut:
`L1-connection-call-during-dial` (`write` or `read` while the dial runs is a
reentrant call that production answers with a `Policy` fault),
`L2-limit-setter-during-dial`, `L3-peer-id-outside-table`, `L4-second-handout`,
`L5-handout-limit-differs-from-dial` (against the model's `dialLim`),
`L6-peer-outside-connected`, `L7-seal-outside-dialing`,
`L8-connect-outside-resolved`, `L9-close-without-connection` (`close` before the
hand-out gave the client a connection; releasing an unused handle stays legal).
The model keeps the transitions of these steps defined, the exploration never
takes them.

## Repair tasks

R1, R2, R4 and R5 are repaired and no longer accepted anywhere.

* **R1 phase (repaired).** The consumer enters `Body` only through a
  successful `set_deadline` after a decoded head, as the pinned client does,
  and the replay compares `phase` exactly.
* **R2 `dial` row 0 (repaired).** `make_target` builds the empty row 0 target.
  `target_check` denies it for every destination, `.None` included, and the
  step is replayed like any other.

The rest are model or production changes that the coordinator decides. Each is
a gap of the monitor, not a pass.

* **R3 metadata and the HTTP client rule.** Production has no metadata
  concept: the deadline rule belongs to the pinned client and is computed in
  `client_end` of the consumer. The metadata mutant therefore edits the
  adapter's stand-in for `native_read`, not production. Repair: a production
  seam that takes read progress, or move the rule under test.
* **R4 exact clock at equality (repaired).** Trace builds pin `tick_ns` to the
  step's reading from `trace_begin` to `trace_finish`, so an end equal to now is
  exactly the reading and `>` for `>=` diverges. The skew bound still reads the
  real clock. Normal builds compile the branch out.
* **R5 redundant write defenses (repaired).** Every fault leaves `Secure`
  (`write_fault_clause_redundant_on_reachable` in `Session.lean`), so dropping
  only the fault clause of `write_allowed` is equivalent on reachable states,
  and `check` stops the write before `write_guard`. The unit test
  `write_allowed_denies_faulted_secure_session` covers the single clause at the
  predicate boundary. The replay mutant drops the fault and stage clauses and
  lets `trace_write` ask `write_guard` after a stopped `check`. That adapter
  edit alone changes nothing, because the unmutated guard denies. `replay.py`
  checks this in each mode: the adapter edit alone must agree on every trace.
* **R6 `release` shortcut.** `trace_release` and `trace_close` answer `Noop`
  from adapter state after release, so a second `release` never reaches
  production. The mutant instead keeps the owner handle, which the first
  release then reveals. Repair: let the consumer keep a copy of the handle.
* **R7 README items 1 to 9.** Stepping `dial_locked` (item 1) remains a
  production seam. The clock seam (item 2) is covered by R4. One-shot resolver
  deliveries and cancel counts (items 3 and 4) are mapped as above. `write` of zero bytes (item 6) is
  now in the model. Setters during the dial, per dial `Limits` and the
  unmapped peer, seal, connect and hand-out orders (items 7 to 9) are outside
  the explored steps and enforced by the legality check above.

## Findings for the coordinator

* `Session.lean` was not edited. It still has no `acc`, so it is unaffected by
  the split into `acc` and `acc6`. Its write transition for `sent = 0` should be
  compared with the new model, which counts the attempt and stops with `Policy`.
* The design says "first in snapshot order". The Darwin resolver builds the
  snapshot as A then AAAA, so `mixed_families_pin_firstTest` now expects the A
  record as the pin. If the design means callback order, production is wrong
  and the model change must be reverted.
* `stalled_trustTest` no longer sends during the stall. Production treats any
  connection call during the dial as reentry and latches `Policy`. The send now
  follows the timeout and still proves zero application bytes.
* `early_seal_family_failedTest` now covers the early `Resolution` of a seal
  with one failed and one outstanding family, with exactly one cancel of the
  outstanding family. `stalled_dial_write_reentryTest` covers reentry during a
  stalled dial and a write after its timeout. It sends no connection call
  during the dial, which production treats as reentry. The count rose from 42
  to 44. The 42 original witnesses and the timeout-only
  `incomplete_then_stallTest` are unchanged, and no per-step comparison,
  production assertion, trace execution or mutation control was weakened.
* `check_nonvacuous` builds its illegal-step message only for an illegal plan.
  It no longer reads the missing tuple of a valid one.

## Limits

* Darwin only, offline. Native resolver, connect, `getpeername`, TLS and trust
  evaluation are the adapter's stand-ins. Nothing here exercises live DNS, TLS
  or any provider.
* The 250 ms skew bound makes a slow host void a run, never pass it.
* `PUBLIC_TRANSPORT_READY` stays false and Gate A stays open until native,
  loopback TLS and CLI evidence also exist.
