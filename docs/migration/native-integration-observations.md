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
