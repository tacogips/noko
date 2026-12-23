# Session oracle vectors

Companion of `Session.qnt` and `Session.lean`. Nothing here was executed by the
author of these files: Lean, Quint, replay and mutants are run by the
coordinator. No claim of success is made.

## ITF record

Every state carries `op` (operation name), `inp` (the complete input record),
`res` (expected result string) and `m` (every observable). The first state is
`op = "init"` with `inp.dest` and `inp.deadline` (the turn end in ticks). A
replay reads `op` and `inp` only, drives the production decisions, and compares
`res` and each field of `m` at init and at every step.

Time: one tick is one second, `now = tick * 1_000_000_000` ns. `start = 0`.
`inp.now` is the monotonic reading for that operation. Probes: `signal_cancel`
and `signal_revoke` make the host callbacks return true from then on, so the
replay sets `cancelled` and `revoked` from the model's state, not from inputs.

## Address ids (`inp.ids`, `inp.peer`)

| id | tuple | `addr_public` |
| --- | --- | --- |
| 1 | V4 8.8.8.8 | true |
| 2 | V4 1.1.1.1 | true |
| 3 | V6 2606:4700:4700::1111 | true |
| 4 | V4 10.0.0.1 | false |
| 5 | V4 127.0.0.1 | false |
| 6 | V6 ::ffff:8.8.8.8 | false |
| 7 | V4 169.254.169.254 | false |
| 8 | V6 2001:db8::1 | false |

The model treats ids 1 to 3 as public. A replay must assert that
`addr_public` agrees with this table before it uses it. Port is `inp.port`,
443 unless a vector says otherwise. `fam` 4 is the A answer, 6 the AAAA answer.
`n` counts records including repeats of the listed ids, so `n = 65` with
`ids = [1]` stands for 65 records. `last` marks a family complete, `err` a
resolver error for that family.

## Operations and production mapping

| `op` | Inputs used | Production decision |
| --- | --- | --- |
| init | dest, deadline | `session_new`, turn end |
| dial | row, shape, limit, now | `target_check` (row must equal dest, shape `exact`), `session_dial`, `dial_end`, `check` |
| answer | fam, ids, n, last, err | resolver event, no session effect before seal |
| seal | now | `answer_select`, `session_resolved` |
| connect | ok, now | `session_connected` |
| peer | peer, port, now | `session_peer_check` while connected |
| tls | tls, now | `session_tls`; `stall` has no production result and only advances the clock |
| handout | peer, port, limit, now | `session_peer_check` recheck, `head_end` |
| tick | now | `check` |
| write | req, sent, now | `check`, `write_guard` with `effective_end` |
| read | rkind, amount, now | `check`, `io_status` |
| set_deadline | deadline, now | `conn_set_deadline` |
| set_timeout | dur, now | `conn_set_timeout` |
| close | none | `conn_close` |
| release | none | `release` |
| reenter | kind | busy flag paths in `dial_proc`, `conn_enter`, `conn_close`, `release` |
| late | kind | ignored native callback after drain |

`shape` other than `exact` stands for explicit `:443`, case variant, trailing
dot, userinfo, alias, literal or embedded NUL. Each is a separate real target
for the replay and all must be denied by `target_check`.

Mapping of names: stages `Bound`, `Dialing`, `Resolved`, `Connected`,
`PeerVerified`, `Secure`, `Terminal`, `Released` are Odin `.Bound` through
`.Released` with `.Peer_Verified`. Faults `None`, `Policy`, `Resolution`,
`Connect`, `Peer`, `Tls_Validation`, `Tls_Protocol`, `Timeout`, `Cancelled`,
`Revoked` are the Odin `Fault` values. `dials`, `connects`, `resolverStarts`,
`writes`, `possible`, `pinSet` map to `Result`. `fired` and `clockFault` map to
`Facts.fired` and `Facts.clock`, `reentry` to `Facts.reentry`.

Known mapping differences a replay must handle:

* `resolverStarts` counts admission as `session_dial` does. `resolverLive`
  is the logical lifetime of the resolution, from the admitted dial to seal or
  the first teardown. The native resolver gives one reply per family port, so
  the outstanding native ports are the families with no delivery (`done4`,
  `done6` false) while `resolverLive` holds, and only those are cancelled at a
  teardown. `resolverCancels` counts the logical teardown once. The replay
  compares the native port counts and the cancelled set derived this way.
* The snapshot is the A records followed by the AAAA records (`acc`, `acc6`),
  whatever the order of the callbacks. A family with an error status or more
  than 64 records in one delivery fails the resolution at the next `seal` even
  when the other family has not delivered.
* A `write` of zero bytes is a failed send: the attempt is counted and the
  session stops with `Policy` and `ioFailed`.
* Exploration takes only steps that production can take: no seal outside
  `Dialing`, connect outside `Resolved`, peer check outside `Connected`, second
  hand-out, hand-out limit other than the dial limit (`dialLim`), unknown peer
  id, or `write`, `read`, `set_deadline` and `set_timeout` during the dial.
* `write` results `Ok` and `Partial` are both `.Ok` with `n > 0`. `Error` for
  `sent = 0` is `io_status` of zero progress. The attempt is still counted and
  `possible` is latched, because the latch precedes the send.
* `Out.res` names such as `Policy_Denied`, `Timeout` and `Failed` are the
  `http.Error` or `Op` results of the dial and conn procedures.
* The model's tick resolution replaces the 20 ms poll slice. Poll slicing is
  covered by the Lean `wait_slice_bounds` lemma only.

## Named runs

Deterministic runs in `Session.qnt`, all of which end in checks of `safe`
where the run name says so. Success: `success_run`. Refusals:
`policy_row_mismatch_run`, `policy_userinfo_run`, `none_destination_run`,
`repeated_dial_run`, `dial_reentry_run`, `mixed_answers_run`,
`mixed_answers_reversed_run`, `no_answers_run`, `too_many_records_run`,
`exactly_64_records_run` (accepted boundary), `resolver_error_run`,
`mixed_families_pin_first_run`, `incomplete_then_stall_run`,
`late_callbacks_run`, `cancel_in_resolution_run`, `revoke_before_phase_run`,
`turn_beats_revoke_run`, `cancel_beats_all_run`, `clock_regression_run`,
`dial_budget_equality_run`, `tighter_client_limit_run`,
`connect_failure_run`, `peer_port_mismatch_run`,
`peer_address_mismatch_run`, `tls_validation_run`, `tls_protocol_run`,
`stalled_trust_run`, `stalled_trust_cancel_run`, `rebind_before_handout_run`,
`head_timeout_and_trickle_run`, `turn_cap_on_head_run`,
`op_timeout_equality_run`, `set_timeout_nonpositive_run`,
`partial_then_revoke_run`, `decoded_progress_run`, `truncated_not_eof_run`,
`write_after_close_run`, `idempotent_teardown_run`, `reentry_run`,
`release_unused_run`, `release_mid_dial_refused_run`.

That list is the original 42 and is a retained minimum, not a cap. The count
is now 44. Two runs were added, `early_seal_family_failed_run` (one family
failed, the other outstanding, the early seal refuses and cancels only the
outstanding family) and `stalled_dial_write_reentry_run` (reentry during a
stalled dial, then a write after the timeout). The timeout-only
`incomplete_then_stall_run` stays as it was. The run names above use the
`_run` spelling, the model names end in `Test`.

The nondeterministic `step` explores boundaries (`-1, 0, 1, 9, 10` ticks after
the previous reading, turn ends 12 and 100). The invariant `safe` covers
single dial, connect and resolver admission, pin equals the first record of a
wholly public finite snapshot, connect to the pinned tuple, every write
preceded by peer, recheck, TLS, hand-out and a strict deadline, monotone stop
(writes frozen at the first fault), no write after release, descriptor,
resolver and TLS handle ownership with at most one close and one free, and
`phaseEnd <= turnEnd`.

## Mutants to supply (the coordinator builds them)

Each must compile and diverge on the named step. Compilation failure is no
witness.

| Mutant | Diverges at |
| --- | --- |
| accept a mixed set (skip the public check) | `seal` of `mixed_answers_run` |
| ignore the peer port or address | `peer` of `peer_port_mismatch_run` |
| ignore the trust result | `tls` of `tls_validation_run` |
| `now > end` instead of `now >= end` | `tick(10)` of `incomplete_then_stall_run`, `send` at 16 of `op_timeout_equality_run` |
| metadata bytes refresh the deadline | third `recv` of `head_timeout_and_trickle_run` |
| write guard skips the fault check | `send` of `partial_then_revoke_run` |
| second `close` closes the descriptor again | second `close` of `idempotent_teardown_run` |
| second `release` frees again | second `release` of `idempotent_teardown_run` |
| repeated dial spends a second connect | `dial` of `repeated_dial_run` |
| revocation checked before absolute expiry | `tick(5)` of `turn_beats_revoke_run` |

## Assumptions and what is not claimed

* The Lean theorem covers the pure session functions and the
  `session_peer_check` call. Probe order, deadlines and teardown are covered by
  the Quint model and the replay, not by Lean. The two models were written
  separately and share no generated code.
* Lean `Nat` counters do not wrap. `answer_select`, `addr_public` and the
  prefix table are abstracted as an arbitrary predicate in Lean and as the id
  table above in Quint.
* Native resolver, connect, `getpeername`, TLS, allocator, descriptor and
  callback drain behaviour are observations. Nothing here proves them, and
  nothing here establishes live DNS or provider behavior.
* `PUBLIC_TRANSPORT_READY` stays false and Gate A stays open until the
  replay, mutants, native, consumer and CLI evidence exist.
