# Native integration observations on Darwin

These results cover the source through `466e4267` on 2026-12-31.
They describe focused checks before final integration. The migration and
the release gate remain open.

## X connector

The X package passed 83 native tests. With the execution fixtures enabled,
the separate offline group and the TLS groups for repost, durability,
validation, post coverage, collection ownership and subject refusal all
passed. The isolated owner, lookup, author and digest journeys also passed.
All provider traffic used private fixtures. The runhost suite passed 627
tests. The safety scan reported zero findings in 3,708 files and all
seven controls passed. The check-mode gate passed.

The subject-refusal group needs its own explicit fixture invocation.
Running the other collection group alone missed a failed copy. A nonempty
response can receive a zero-length allocation without an allocator error.
The reader now checks the returned length before copying. The caller sees
Unsent, one request and its actual byte debit, with no publish check.
A genuinely empty response still takes the decoder path.

The [remaining observations](socialnative-x-status-observation.md) concern
coverage of requested IDs, competing processes using one approval, and the
difference between a persisted resolution and a missing next claim. Keep
their original failure records separate from the focused successes above.

## Desktop replay

The owner companion processed all ten rows of the private ABA witness.
The three public preimages passed. The corresponding full and prefix
histories still diverged at the READY refresh because public service also
drains the mailbox. Other private histories need individual results.

The [handoff admission change](deskproof-handoff-current.md) passed
25 tests. The public serial ceiling and independent-ticket histories
completed. The two private expiry witnesses still differ at steps 9 and
10 respectively. Both expect a held key and observe a released key.
Keep the first differences even when a later transport error occurs.

The [approval clock](deskproof-approval-clock.md) checks and the
[custody controls](deskproof-custody-observation.md) do not establish
successful foreground replay. Verify actual command admission, all
required histories and the independent receipt and mutation checks
before using either as evidence of completion.

## Desktop replay after reservation and owner read changes

The following observations cover the changes through `0b72330e` on
2027-01-01. They supplement the earlier results. All three test modes
used the December 2026 nightly and the unoptimized check profile.

| Scope | Ordinary | AddressSanitizer | ThreadSanitizer |
| --- | ---: | ---: | ---: |
| Darwin handoff replay and transport | 29 | 29 | 29 |
| Staged appservice owner controls | 14 | 14 | 14 |

The handoff companion now records reservation effects on both sides
of each call. The public serial ceiling and independent ticket completed.
In the new run both private expiry witnesses first disagreed on
`keyHeld` at step 10. The native code had released the key. Keep the
earlier step 9 failure as well. A 21-row diagnostic prefix ended cleanly
before queueing. It gives no verdict on the remaining calls or the two
expiry witnesses.

The [owner read change](deskproof-owner-prior-observation.md) keeps the
logical terminal latch separate from physical calls. All 19 owner replay
tests passed. The earlier private rotation and prior-record histories
remain separate evidence. Acceptance requires their original inputs,
observed terminal streams and negative controls. A failed capture remains
part of the record after a repair.

The integrated safety scan found zero issues in 3,712 files and passed
all seven controls. The check-mode gate covered 1,079 files and 1,587
compile commands. Final integration and release checks remain open.

## Google Marketing and bounded search on 2027-01-01

At `d15a09a2b`, the Google Marketing CLI can prepare an offline login
packet and inspect the decision before creating the output. Preparation
uses the granted files. It neither opens a browser nor contacts Google.
A live OAuth exchange still requires a separate grant and user action.

The reviewed Google Marketing tree at `04947e6b` passed 10 package tests
and the two registry tests. In `gmp-gate2.log` the CLI, shared command
tests and driver unit passed. The offline server probe expected the wrong
synthetic client identity. After correcting that fixture alone, the probe
passed in `gmp-gate3.log`. These checks use local synthetic accounts.
They establish neither live credentials nor Google consent. The independent
review found no P0 or P1 issue in the preparation change.

A separate direct run of all 690 command tests failed 15 cases. That run
did not provide the dedicated process fixtures. The designated social,
relay, chat and event-origin harnesses subsequently passed their affected
cases. Private desktop command inventory, subscription setup and the
saved Instagram adapter remain separate from this preparation result.

The bounded driver at `20178147` uses the Raven producer pinned at
`9fb5bc05`. Its three deterministic groups passed 28, 36 and 21 cases.
On actual model inputs, the Rust simulator produced these required
counterexamples within eight transitions. The counts include the initial
state. The logs and input keys remain with the private run.

| Package | Rule and observed states | Evidence |
| --- | --- | --- |
| retrieval | neverReturn 7, neverRevoked 5, neverInterrupted 4, neverStale 8 | `bounded-ret2.log` |
| searchcli | neverBoth 9, neverBusy 7, neverDenied 3, neverStale 7, neverSource 9, neverInterrupted 6 | `bounded-cli2.log` |

The two earlier `neverPublish` runs retain their failed receipts.
An offline read of each original transcript found a nine-state witness
in `bnd-analysis1.log`. It grants no verification or replay credit.

For web collection the first run reported 28,381 states and exited zero.
It failed its input identity check. The before and after manifests
differed by one newly generated checker pair and two removed pairs.
The original rejection stands. With the changed full tool fingerprint,
`bounded-web3.log` recorded a separate accepted Veil result for `safe`
at 28,381 states, input key
`e801828bc2c5562ca1fefa8ce905fbc46ce252bc0d2888d8bf0cd16a125f430a`.
All remaining model, replay and final integration obligations stay open.

The integrated Odin safety scan covered 3,720 files with zero findings.
All seven safety controls passed. Check-mode validation covered 1,087
files and 1,587 compiler commands, with 16 contract cases and 32 controls.
