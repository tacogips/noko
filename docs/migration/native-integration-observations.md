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

## Native X and affected CLI tests on 2027-01-01

The integrated source through `50c5bd8ee` retains separate results for
the ordinary journey, the isolated primitive and the model. A result in
one column cannot grant acceptance in another.

| Observation | Pinned work | Outcome |
| --- | --- | --- |
| Candidate journey | `b3152c8b`, `xgate3.log` | All ten selected X cases completed, including unrestricted contention, attached calls, framing, descriptor, oracle and audit checks. The earlier `xgate2` failure remains on record. |
| Darwin primitive | `e084071e`, `xphys3.log` | All 28 candidate pairs passed, including both orientations of the reversed holder and both removals before lookup. One of 24 original pairs failed. The aggregate process correctly exited 1. |
| Trace reader | `bb8bf397`, `xitf-native1.log` | The reader accepted 33 directed and 1,000 seeded traces, 12,981 post-states in all. Nine reader controls passed. Native replay against each corresponding observation is still required. |

In original pair 013, role 1 reported errno 2 from the original creation
operation. A failed open cannot establish Busy. The retained comparison
has result digest
`fe09abb14f09e469a195885fe36adcfbd5d18854d9b5dc32d18242bf3b72d491`.
The previous `xphys2` run also exposed a parent checkpoint comparison
between tuples of different lengths. The corrected parent checks all
three trailing zeros. Eight reader controls passed. The new comparison used the original four
helper images. Earlier artifacts remain unchanged. The independent
reviews accepted these scoped observations. Both original full searches
for X submission safety reached the time limit. They have no verdict.

The 15 failures in the earlier command run were checked at the applicable
boundaries. The event relay, input readers, origins and output sink
completed with their designated local harnesses in `gmpp-relay1.log`,
`gmpp-chat1.log`, `gmpp-origin1.log` and `gmpp-send1.log`.
The social CLI case passed in `gmp-gate2.log`. The private child now
has explicit tests for exact dispatch, refusal as a service name and
absence from public guides. The saved Instagram plan and subscription
fixtures now satisfy the same validation as their production inputs.
`cmd-cuts1.log` records all eight targeted tests at umask 022 and both
fixture tests again at umask 077 on one unchanged binary. The guide
source, CLI and mutation checks passed 3, 343 and 18 cases respectively.
The original aggregate failure remains recorded.

The owner experiments on the original `46f01677` generation retained
the first failing prefix and the last preimage independently. Case 31
failed at client.native_cut on row 18 and closed cleanly on the 17-row
preimage. Case 12 failed at rotation.publication on row 8 and closed on
the seven-row preimage. The two retained capture digests are
`3508d062a9d8170a55402265f8a28c69512fb9b9bdd0cceafe84bb0a31406dc5`
and
`e73f3f692b1c798b3d5852325c4cae88670de8a1bb9929264e266918b2e312a9`.
They document the original divergence. Neither grants authority for the
separate private failure experiments.

Safety checked 3,738 Odin files, found zero issues and passed seven
controls. Check-mode validation covered 1,111 files and 1,587 compiler
commands. Integrated verification, fresh native replay and the final
suite are still pending.

## Public browser launch and lock observations on 2027-01-01

The isolated browser launch was reviewed at
`2745b8eea503146ae7444dfd37da43879d10d63b`. It serves only public
requests. It grants no account or service access. The installed CLI test
used a relocated copy of the checked executable, SHA-256
`c4bb75f6602320aec02fdd0a9698b0086ca25f2bf4da64d741fa3506012a7453`.
The incomplete host at `d3e86f70e` timed out waiting for a control reply
in `ba-install1.log`. After wiring the listener and control transport,
`ba-install2.log` passed usage, unsafe roots, public routes, occupied
ports, authority loss including restoration, and ordinary launch.
No live credentials or external services were used.

| Observation | Retained local evidence | Result |
| --- | --- | --- |
| Canonical account port | `bport-lean2.log` | 66 declarations, 52 theorems, axiom audit passed |
| Launch model | `baccount2.json`, `baccountsafe1.log`, `baccountmut1.summary.json` | 2,789 reachable states, 10 required violations, 5 disabled actions checked separately |
| Native guard replay | `ba-replay1.log` | 351 rows across 37 named traces, 41,000 rows across 1,000 random traces, 10 first divergences over 90 mutant rows. Six reader and four Odin controls passed |
| Package tests | `balocal-unit1.log`, `bapre-opt2.log`, `ba-webunit2.log`, `ba-host1.log` | 25 local web, 8 account preflight suite, 30 CLI, 34 host including four account cases. The host total includes the ordinary 30 |
| Integrated checks | `safety58.log`, `modes58.log` | 3,751 Odin files, zero findings. 1,587 compile commands checked |

The port, model, replay and production evidence cover different source
sets. Preserve the original input digests when reusing them. The current
combined tree still needs its own final acceptance. Invitation redemption,
authenticated account reads and later account operations remain open.
See [the slice boundaries](browser-account-session.md).

The independent X primitive projection at `905ac56eb` used the original
four-helper manifest and the committed trace set. Sample 101 initially
failed because creation changed the observed Darwin parent directory link
count from two to three. The corrected comparison requires identical device,
inode, mode and owner, and the exact link delta for the independently
checked directory contents. The same retained evidence then matched 11
steps. Samples 102–104 matched 6, 5 and 7 steps respectively, covering
disappearance, symlink and unsafe mode. See `xmap-t2.log`,
`xmap-v1.log`, `xmap-v2.log` and `xmap-v3.log`. All four reports retain
`accepted=false` and enumerate missing steps and fields. Primitive
observations cannot establish full X submission or remote effects.

The independent search CLI safety run in `bounded-clisafe2.log` held
through depth eight over 58,816,207 states in 128.954 seconds. Its
accepted evidence key is
`99488e0d120e31319a9566b4b2b9f5dc080151178960bedba68cb27fcde2930b`.
The earlier run with changing verification inputs remains failed. This
does not settle the arbitrary-state induction for the search index.

## Search induction, browser bounds and suspended launch on 2027-01-01

At `6fed77f85`, the search-index kernel audit covered 1,291 declarations
and 548 theorems in `Anywhere.lean` (`idx-lean4.log`). This includes the
arbitrary integer step, the constructive weak-frame witness and the
projection from blank through eight steps. Source correspondence and a
native witness are separate obligations. At `4d8fc2986`, the account
bounds audit covered 104 declarations and 58 theorems (`bb-lean2.log`).
The two audits reported only propext, Classical.choice and Quot.sound.
The latter supports the reviewed [ceremony design](browser-ceremony-models.md).
It cannot establish socket behavior, locking or user authentication.

The launch model at `4aad0be3f` used Raven `9fb5bc05a`.
`hlaunch2.log` recorded 56 directed runs and 1,000 simulated traces
at depth 60. Veil reported that safe held over 40,705 states in
`hlaunch-pos1.log`. All 14 expected violations were observed
(`hlaunch-mut1.log`). The independent fixture oracle at `62a0a892c`
passed ten tests (`hfixture-t3.log`). The separate
[publication counterexample](companion-cleanup-counterexample.md)
remains a failed gate.

For the existing Apple effects helper at `a2328f55b`, Darwin denied a
group kill with only an exited leader left in the original run. Cleanup
of a rejected suspended leader must never resume it. The revised group
path also requires the matching terminal wait and proof that the group
is absent. The identity and suspended fixture groups passed in
`haprun2.log`, and `hapmut1.log` detected all three injected faults.
These local fixtures perform no live Apple operations. After a trailing
whitespace cleanup, `hap-check5.log` recorded the package check.
At `d33a56f13` the scanner found zero issues across 3,752 files and all
seven safety tests passed. The check-mode gate covered 1,587 compile
commands (`safety59b.log`, `modes59b.log`). The remaining package
journeys, full integration and distribution gates are still open.

## X acquisition, generation replay and Apple effects on 2027-01-01

At `8a6de0bba` the X [acquisition fragment](../../tests/socialproof/xlock/positive/README.md)
matched all 43,628 source bytes. The certificate contains 215,938 bytes.
The 180-second attempt was interrupted during the audit and has no
verdict. The isolated 360-second run completed in 241.985 seconds.
`xcert-lean5.log` records 1,455 declarations, 381 theorems and only
propext, Classical.choice and Quot.sound. The seven single-edit controls
in the fragment README each failed at the expected obligation. The
coordinator retained their nonzero exits, source and log hashes in
`xcert-checked.json` with `xc-<control>.log`. The proof covers selected
spans and acquisition obligations. Whole-module semantics, reachability,
the other safety clauses and native correspondence are open. The earlier
whole-model timeouts still have no verdict.

At `877d1a013` the managed generation model produced 19 directed and
1,000 simulated traces (`generation3a.log`). Veil reported safe over
2,751,136 states in `gpositive1.log`. The 61 fault controls and seven
reachability witnesses were observed in `gmut1.log`, `gmut2.log` and
`greach1.log`. At `6b0f533fc` the launcher passed 23 synthetic cases
and 30 bundle-record refusal controls, and the app adapter passed 12
tests (`gen-launch2.log`, `genapp-test5.log`).

The first native replay matched just 118 traces. The guard now requires
the independent idle inventory and the adapter carries it through
delivery and recovery. At `7b63af4c7` all 61 controls and all 61,216
rows in 1,019 traces matched, with no unsupported rows. See
`genrep2.log`, including nine consumer unit tests. The separate Python
driver passed eight tests in `genrep-py1.log`. After adding the managed
job binding, 26 package tests passed at `b897efef6` (`gj-unit1.log`).
The [native export procedure](managed-native-export.md) is still a plan.
Application wiring, paired physical builds and the independent offline
acceptance are separate gates.

At `a2328f55b` the remaining Apple effects groups passed in
`haprun3.log`, including plain, address and thread sanitizer units,
policy, attachments, notifications, revocation, consent, phone, loss and
dispatch barriers. These use a private fixture helper. At `6c5308457`
the safety check reported zero findings in 3,770 files, all seven
controls passed and the check-mode gate covered 1,587 compile commands
(`safety60.log`, `modes60.log`).

## Managed application and image model on 2027-01-01

At `81aebd4ab` the managed application passed independent review after
the launch buttons were exercised in actual views. The first attempt to
run the new Flows test failed to compile because two local names shadowed
outer bindings. After the test-only rename, the five affected packages
passed 121 tests in total (`gb-unit1.log`, `gb-flows2.log`). The settings
journey needed the check CLI. Once prepared, all 24 tests passed
(`expair1.log`, `gset-unit2.log`). See `gb-check1.log`, `gset-check1.log`,
`gw-check4.log` and the 17 application tests in `gapp-unit7.log`.

The launcher held both [incumbent lock paths](managed-incumbent.md)
to the same release policy. Its 13 new custody cases, 23 prior cases,
30 record controls and legacy and metadata refusals passed in
`inclaunch1.log`. Removing either lock probe independently triggered
the premature release assertion in `incmut1.log`. The current consumer
passed nine tests, rejected 61 faults and matched 61,216 rows across
1,019 traces in `genrep3.log`. An attachment without verified incumbent
identity still cannot authorize automatic release. Native staging,
fresh installation and full product acceptance remain separate.

At `f179be513` the [desktop image model](desktop-image-prestate.md)
retained all 84,620 decoded rows from 107 directed and 1,000 random
traces and the same six violation witnesses (`image3.log`,
`image-cmp1.log`, `image-negcmp1.log`). The previous compiler failure
is retained in `image-pos1.log`. Veil checked 15,507 states in
`image-pos2.log`. The alias checker passed nine tests in
`imgalias-t1.log`. The independent comparison covered 57 observations
in 29 families, using the emitted transition relation, raw values and
rendered observations. A direct duplicate completion used a different
keychain flag from the ordinary action. Both forms refused the event and
kept the pending request. See `img-lowering.json`, `imgcmp4.log` and
`imgvariant.log`. The model prerequisite passed independent review.
Native replay, production and release are still open.

At `81e1b4737` the integrated safety scanner found no issues across
3,771 files, all seven Odin controls passed and the check-mode gate
covered 1,587 commands (`safety61.log`, `modes61.log`).

## Private paired delivery and image replay on 2027-01-01

The sidecar evidence harness passed its nine fixtures (`exside2.log`).
In the physical checkout at `e0ecd89e2`, the first observation
correctly refused the group-writable ancestor of the external compiler
directory. The next used a private root with 922 byte-identical
compiler inputs. Neither volume permissions nor the refusal changed.
See `extool1-inventory.json`, `exobs2.log` and the independent review
of selector digest
`b4d68d5d65fa60451849420ffd472eeb6b5a696cf7a801ff07e67036144e688b`.

All eight commands in the approved offline run exited zero. The receipt
digest was `a95a90d95a77edaed5d3580430e63e53b4222015811ccab7aaf5a158653fa666`.
Independent inspection matched the six distinct binary digests and
lengths in the two unmodified 738-byte sidecars for 1.0.0 generation 1
and 1.1.0 generation 2. Private install, interrupted-copy recovery,
upgrade, rollback, return and uninstall reached sequence five with
profile data preserved. See `exrun1.log`, `exdigest1.log` and
`exreceipt1.json`. The reviewed run covers pre-election exits only.
Real managed launch and workflow execution remain open.

The desktop image state machine and Darwin source reader passed their
component tests. Compiler dependency inspection exposed test sources
in the production closure. After restricting seven sources to test
builds at `4dd6eede8`, both package checks passed (`ideps62c.log`,
`lsdeps62c.log`). The delivery, local reader, image and replay packages
passed 6, 29, 8 and 3 tests respectively (`imunit62.log`, `imprt3.log`).
The rebuilt consumer matched all five coordinates on 84,620 rows
in 107 directed and 1,000 simulated traces. Both input inventories
were unchanged (`imrun2.log`, `imgalias3.json`, `image3.json`).
The image producer, release verifier, final custody and distribution
gates remain open. The browser launch gate has a reviewed design only.

At `951632e56` the safety scan found zero issues in 3,783 files and
passed all seven controls. The check-mode audit covered 1,587 commands
(`safety62c.log`, `modes62c.log`). This is an integration checkpoint,
not a full test or release verdict.

## Manifest and invocation controls on 2027-01-01

The manifest and inventory implementation at `12e6faee3` passed all
15 desktop image tests, including the earlier transition controls
(`impdt2.log`). The Apple tool adapter at `69980ab43` passed six native
argument and response tests with offline fixtures (`imvtest1.log`).
Independent reviews covered the canonical records and the closed tool
requests separately. Compiler dependency checks for the pure and native
packages passed with test-only sources excluded (`ideps63a.log` and
`ideps63b.log`). These checks do not exercise an Apple identity, a live
submission, a mount or a distribution handoff.

The revised [offscreen acceptance design](managed-offscreen-acceptance.md)
separates the clean reference, test harness and test-only Desk revisions.
It requires independent process observations before any installed run can
earn credit. Neither acceptance revision is for distribution.

At `42b45e8c4`, the integrated safety scan found no issues across 3,798
files, all seven safety controls passed, and the check-mode audit covered
1,587 commands (`safety63a.log`, `modes63a.log`). The complete pre-merge
test and installed acceptance remain open.

## Notification reads, browser checks and release orchestration on 2027-01-01

The notification read fixture held each result after acceptance by the
private helper. At `d528a29d1` with the previous host, withdrawal still
returned the list (`apred1.log`). At `1010aefc5`, list and settings both
honoured withdrawal, generation change with equal rights, a new enrolled
pin and cancellation. Both unchanged grants returned their exact result,
including an OS denial for settings. The signed fixture, earlier cases
and three memory modes passed in `apgreen1.log` and `apextra1.log`.
`apmut2.log` records the six forbidden results with only the release
check removed and the three existing mutation failures.

At `724e479cd` the complete CLI fixture first stopped before the read
barrier on a volume with a group-writable ancestor (`apcli64.log`).
The same executable and helper bytes passed signature verification at
both locations. With that volume in the private HOME chain, the host
refused permission. With a private local HOME and the helper on that
volume it returned unavailable. Only the pair on the private local
filesystem reached settings (`apreloc64.log`). All ten read cases,
ordinary notifications and dismissal withdrawal passed there, and the
CLI mutant exposed the same six forbidden results (`apclicases64.log`,
`apmutcli64.log`). No device permission was requested. Keep the existing
ancestry checks and use a suitable private build root for these tests.

The browser launch gate is now a dependency of test. Its task and
release reachability passed seven negative controls (`bagwire1.log`).
Earlier arm64 observations covered 24 selected native tests, the replay,
ten compiled mutations and a relocated CLI. The formal inputs and logs
were reused (`bagob1.log`, `ba-replay1.log`, `bagroll1.log`).
The Apple import check identified two existing test sources on the
production path. Test-only headers removed just those two files from
both Darwin production lists. The two test lists containing them are
unchanged. At `724e479cd` the Apple dependency check, four spec tests,
eight gate controls, seven affected browser tests and six relocated CLI
scenarios passed (`ideps64ap4.log`, `spec64a.log`, `bagunit64.log`,
`bagpkg64.log`, `bagcli64.log`). These staged runs leave the complete
gate, release evidence and authenticated reader journey open.

The command grammar passed 21 tests at `7cd8c563a`. The independent
review of the release engine found unchecked final record bytes, lost
mount uncertainty and an inconsistent cleanup failure. At `873c747cf`
all 19 native package tests passed after repairs (`imeng5.log`).
The unmerged file and tree readers rejected macOS-created provenance
in their positive fixtures. The [metadata contract](desktop-image-metadata.md)
defines the independent creation evidence required to fix those failures.
Concrete observations, launcher, signing, image creation and distribution
remain open.

At `13e912469` the integrated safety check reported zero findings in
3,812 files. The mode check passed 1,588 compile commands
(`safety64b.log`, `modes64b.log`). Full integration is pending.

## Darwin image custody and independent reader on 2027-01-01

The file and tree observers now compare metadata against the creator's
retained evidence. Newly created nodes in the private Darwin fixture
had a provenance attribute. A blank baseline rejected the root at the
first comparison (`imtr1.log`). With separate capture at creation,
the independent Python reader passed all 14 controls at `bdbfcb01a`,
including a mismatched stamp (`imtr2.log`). These tests use disposable
inputs. They do not establish custody of a released app.

The common observer passed 23 tests at `a82634d19` after accounting for
the parent link change on APFS. Both observer proposals passed 34 tests
each with that common code (`imfile2.log`, `imwalk2.log`). The combined
package at `7077b3eab` passed 45 tests (`imcombined65a.log`).
At `2b2f469e5` the eleven files matched their independent reviews byte
for byte. The dependency closure was unchanged (`imjoin65.log`,
`ideps65a.log`). The safety scan found zero issues in 3,819 files and
the mode check covered 1,588 compiler commands (`safety65a.log`,
`modes65a.log`).

The [approval contract](desktop-image-approval.md) describes the separate
protocol obligations. The real file callback, complete tool and launcher
integration, read-only mount, signing, notarization and distribution
remain open. No release operation or complete suite ran in this increment.

## Desktop image file reads, records and output on 2027-01-01

The command tests originally used a 66-digit manifest digest. After
correcting the fixture and one loop syntax error, 27 tests passed at
`9fe679914`, including short and long digest refusals
(`imout1.log`, `imout2.log`, `imout3.log`). This covers pure output
projection and exit precedence.

The tree walker now calls the held file reader through the synchronous
adapter. Initially the replacement fixture attempted exclusive creation
under a finalized 0755 directory, and the allocator injected failures
on unsized frees while injection was disabled. The repaired controls
exercise an independently created same-byte replacement and count the
targeted release failures. All 50 package tests passed at `fd3fb009d`
(`imbr1.log`, `imbr2.log`).

The passive approval codecs passed 28 tests at `a8fa29326`, including
the pre-tagged reply opcode refusal (`imwire2.log`). The combined native
package at `1033a1982` passed 59 tests (`imcombined66a.log`).
The eight integrated files matched their reviews and the dependency
closure was unchanged (`imjoin66.log`, `ideps66a.log`). The safety scan
reported zero issues across 3,827 files, with seven controls passing.
Check modes passed for 1,588 compiler commands in 1,138 files
(`safety66a.log`, `modes66a.log`).

The [stage copy design](desktop-image-copy.md) was added at `493feab0f`.
Private copy, active authorization, supervised tools, launcher and all
external release evidence remain separate. No credential, signing,
publication or final suite operation was performed here.

## Locked release source and private copy on 2027-01-01

In the [copy design](desktop-image-copy.md), the first two increments
retain the original source witness across locked reads, create private
objects and contain only the objects with proven ownership. The original
test sources failed to compile at `36e2ce532`. Revised tests at
`750327bd3` passed all 30 local and 64 native tests (`imsrl2.log`,
`imsrn2.log`). The first copy fixture truncated its Mach-O bytes. Keeping
the full image in that fixture at `a0afa19a4` made all 67 native tests
pass without changing the image predicate (`imscopy2.log`).

Integration at `817560d4d` matched all eight independently reviewed
source files byte for byte. The two dependency closures were unchanged
(`imjoin67a.log`, `ideps67a.log`, `iloc67a.log`). All 72 combined native
tests passed with memory tracking (`imsource67a.log`). Safety reported
zero findings in 3,833 files and all seven controls passed. Check modes
passed for 1,588 compiler commands in 1,140 files (`safety67a.log`,
`modes67a.log`). The separate offline [final record reader](../../tests/desktop_image/offline_final_records.py)
at `5d9b319ac` passed 11 tests (`imfinal1.log`) for synthetic approved
inputs, complete manifest, checksum and cask bytes.

The [approval protocol](desktop-image-approval-protocol.md) is a design
for a separate model. This evidence gives no verdict on that protocol,
independent readback, supervised tool execution, active authorization,
binary-only installation, signing or the final integration suite.

## External manifest reader and private stage observation on 2027-01-01

The [standalone byte decoder](companion-manifest-decoder.md) and its
external importer at `d3d995945` passed seven test procedures, including
three frozen manifests, all truncations, refusal classes, live borrowed
spans and calls with both allocators set to panic (`kitdecoder3.log`).
The Apple rows are a proper prefix of the Both rows. Relabelling Apple
as Both reaches EOF before libexec. The test now requires Missing there
and Path for the other two selection mismatches. All three still refuse.
The original expectation and failure remain in `kitdecoder2.log`.
The ten frozen oracle tests at `62a0a892c` were reused by exact blob
identity (`hfixture-t3.log`, `kitprivate3.log`). External access to
valid_hex failed as required. Only the importer and companion package
appear in the dependency inventory (`kitdeps3.log`). All seven source
files matched review (`kitjoin68a.log`). The publication counterexample,
trust decisions, matching, installation and launch gates remain open.

The supervised Darwin child initially lost live byte counts in a legacy
cancellation callback. The unchanged test observed Timeout in place of
Cancelled at `4abbf811e` (`imchild1.log`). Publishing counts during
capture restored that observation. All 37 local tests passed at
`4c0cd762c` and 38 after integration at `b613fc04b` (`imchild2.log`,
`ilocal68a.log`, `icustjoin68a.log`).

The independent unsigned readback and callback composition at `44c4817c6`
passed all 80 native tests, including the deliberate stop after private
copy. Integration at `b1a897009` matched both files, kept the dependency
closure and passed all 80 with the updated delivery code (`imwalk67a.log`,
`imwalk68.log`, `imjoin68.log`). Safety reported zero findings in 3,844
files and seven passing controls. Check modes passed for 1,588 commands
in 1,140 files (`safety68b.log`, `modes68b.log`). The [creation evidence
design](desktop-image-creation-evidence.md) records the missing continuity
guarantees across processes. No real image production or signing ran.

## Held files, tool preflight and signal handling on 2027-01-01

The Darwin held-set reader at `64ddf64a3` passed 71 tests after the
fixture began capturing its pins after setting timestamps. The original
failure and negative observations remain in `imset1.log` and `imset2.log`.
All five files matched review at `ad528bc09`. All 92 integrated tests
passed and the package dependency closure stayed unchanged
(`imset69.log`, `imjoin69a.log`, `ideps69a.log`).

Tool preflight at `94b98c7ca` checks the held executable and operands,
Darwin filesystem identity and the original evidence for release parents.
The filesystem and parent-metadata failures are in `imtoolpre1.log` and
`imtoolpre2.log`. All 67 tests passed in `imtoolpre3.log`. Integration
at `89790d79f` matched the four reviewed files, kept the dependency
closure and passed 100 native tests (`imtools69.log`, `imjoin69b.log`,
`ideps69b.log`).

The signal decision at `787a0a34d` retained earlier cancellation and
timeout errors. The 102 passing tests in `imsigorder1.log` cover the
same package, dependency sources and settings as `9c7296703`. The two
files matched review (`isigjoin69.log`). Safety found no issues in 3,853
files with seven passing controls. Check modes covered 1,588 commands
in 1,140 files (`safety69b.log`, `modes69b.log`).

The [evidence transfer](desktop-image-evidence-binding.md) and
[bounded read](desktop-image-bounded-reads.md) designs leave their
approval and refinement obligations open. These checks provide no
authority to invoke live tools, create a release or sign an image.

## Tool acknowledgements and passive checks on 2027-01-01

The passive read controls at `47fa739d4` passed 110 native tests.
The private Darwin execution callback at `a7c156ca1` passed 104 and
the nonterminal Profile 2 codec at `d46774b9d` passed 106
(`imtick1.log`, `iminvoke1.log`, `improfile1.log`). The invocation
copy at `812c76348` uses the supplied allocator and refuses a claim of
no launch after argument mutation. Its 109 tests cover failed scratch
and record allocations separately (`immut2.log`).

The delivery inventory at `454382711` passed 43 local tests
(`imbaseline1.log`). The [work directory design](desktop-image-work-cuts.md)
specifies further proof and replay obligations. Fourteen source and
design files matched independent reviews at `ad21937c8` (`ijoin70d.log`).

The initial packaging fixture requested one byte beyond its array
(`imscan1.log`). The corrected fixture passed 16 tests. Review then
found a return sample after a local refusal. Stopping at the first
refusal and checking the callback order passed 17 tests at `8f282c6a6`
(`imscan2.log`, `imscan3.log`). At `9a50176ac` both reviewed files
matched, both dependency closures stayed unchanged and all 43 local
tests passed (`ijoin70e.log`, `ideps70.log`, `iloc70.log`, `ilocal70.log`).

Combining the signal change with the callback tests exposed two stale
expectations in one test (`imcombined70.log`). After clean transport
the callback acknowledges complete evidence. Interpreting it must still
fail with Bounds for overflow followed by a signal, Authority for grant
loss followed by a signal, and IO for independent signal death. The
test now checks both layers and distinguishes a conflicting deadline.
Only the test changed. All 129 tests passed on `90f613cca`
(`imack1.log`, `ijoin70f.log`). Safety found no issues in 3,862 files
and all seven controls passed. Check modes covered 1,588 commands in
1,140 files (`safety70f.log`, `modes70f.log`).

The test counts describe distinct snapshots with overlapping coverage.
No authority, live execution, signing, release or host acceptance follows
from these tests. The approval model, work cuts, passive read integration
and deployment gates remain open.

## Source inventory, interrupted reads and passive pins on 2027-01-01

Source admission at `4f0dade94` requires a separately inspected
baseline. The first, second and final reads compare against it before
using a result. The passive file and ticket checks at `9345e637c`
passed 119 tests (`imreadfile1.log`). Internal metadata polling and
real authority still need their own checks. The primitive Profile 2
codecs at `d1e1aaa21` handle the seven fixed-width pin records.

The earlier codec and source branches still had the signal expectation
failure (`impins1.log`, `imreadbaseline1.log`). On top of `90f613cca`
all nine reviewed files matched the combined inputs and 145 tests passed
at `300b9cc63` (`imcross71.log`, `imjoined71.log`). The same source
at `cfcac7cef` passed 145 tests each under the address and thread
sanitizers (`ijoin71c.log`, `imasan71.log`, `imtsan71.log`).
The later changes through `b73fefd05` preserved the Odin sources, test
settings, compiler pin and dependency closure (`ideps70.log`, `ideps71.log`).

The [private copy fixture](../../tests/desktop_image/private-copy-consumer.md)
now requires the mandatory inventory. Its independent Python observer
first passed 23 synthetic tests but assumed CPython on Darwin exposed
integer birth nanoseconds. The actual interpreter exposes only floating
birth seconds. The revised observer at `c28fb7341` reads seconds and
nanoseconds from native descriptor and no-follow name observations.
All 28 tests passed including private Darwin fixtures
(`imporacle1.log`, `imdarwinstat70.log`, `imporacle2.log`, `ijoin71d.log`).

The [child fixture design](../../tests/desktop_image/child-custody-fixture.md)
specifies separate checks for the observer, captures and cleanup
(`ijoin71e.log`). Safety found no issues in 3,866 files with seven
passing controls. Check modes covered 1,588 commands in 1,142 files
(`safety71e.log`, `modes71e.log`). The independent worker, full
controlled journeys and live host checks remain open.

## Passive image evidence and bounded reads on 2027-01-01

At `94cca76fb` all 18 files matched seven independently reviewed
revisions, including their modes. The dependencies of both packages
remained unchanged (`ival72b.log`, `ideps72b.log`, `iloc72b.log`).

* `07442339f` checks both rounds of nested file metadata observation.
  Its 143 tests passed. Directory creation and checked tree walks remain
  separate obligations.
* `0ecd4c31e` distinguishes a lingering device from a replaced mount
  point. All 137 tests passed after the fixture correction. These
  comparisons use supplied facts and cannot establish live ownership.
* `4a5400334` checks image component scans through the delivery progress
  callback. The last review added a forced check at the 16 MiB boundary.
  All 49 tests passed after correcting the fixture widths and the
  boundary case. Delivery callers still need to propagate that callback.
* `893a16f67`, `797c440fc` and `068a8b388` respectively cover the
  snapshot and revision, parent chain and stage values. Their package
  runs passed 152, 151 and 150 tests. These passive codecs confer no
  release authority.
* The synthetic child oracle at `92c74466b` passed. Its first log
  parser expected the plural test summary and failed after a successful
  run. Rechecking the original singular result required no rerun
  (`imcustor1.log`, `imcustorparse1.log`). After integration the
  changed overlay passed one test with its 65 inputs checked on both
  sides (`icustor72b.log`). Native observation and host qualification
  remain open.

The integrated image and delivery packages passed 176 and 49 tests.
The same counts passed under the address and thread sanitizers
(`imjoin72b.log`, `ilocal72b.log`, `imasan72b.log`, `imtsan72b.log`,
`ilasan72b.log`, `iltsan72b.log`). Safety found no issues in 3,881
files and all seven controls passed. Mode checks covered 1,588 commands
in 1,142 files (`safety72b.log`, `modes72b.log`). These results cover
only the stated packages and fixtures.

## Parent mutation model and passive checks on 2027-01-01

At `82eca7023` the integrated files matched 20 files in seven independent
reviews, including the [Case 1 wire](../../tests/desktop_image/private-copy-case-wire.md)
and the test-only child observer. Clang 21 accepted that observer under
strict warnings with syntax checking only (`imobserver1.log`). The
synthetic custody oracle passed against 68 verified overlay sources
(`icustor73c.log`). Live execution and host qualification remain open.

The checked delivery primitives at `b7fdd62cd` passed 57 tests. The same
result applies at integration because the relevant dependencies, options
and package files were unchanged (`imfileio1.log`, `isamelocal73.log`).
Checked directory creation, passive Terminal2 decoding and cleanup
comparisons passed 164, 182 and 180 tests respectively before integration.
The integrated image package passed 192. The same 192 image and 57
delivery tests passed with both the address and thread sanitizers
(`icheck73c.log`, `imjoin73c.log`, `imasan73c.log`, `imtsan73c.log`,
`ilasan73c.log`, `iltsan73c.log`). Safety covered 3,896 files without
findings and seven controls passed. Compilation mode checks covered
1,588 commands in 1,142 files (`safety73c.log`, `modes73c.log`).

### W evidence

The [model](../../specs/desktopimagework.qnt) at `0031f15b1` has
SHA-256 `f84fb66e31a4f6ed74b003be6a6b552d6186c516ab7b4400fb9a0d506ce39ff3`.
The integrated model, design, Raven pin `9fb5bc05a` and verification driver
are unchanged. The model has no imports. The independent review covered
the following [obligations](desktop-image-work-cuts.md#assurance-and-separate-replay).

* The first deterministic batch reached 762 files in 180 seconds without
  a verdict. With a documented 600 second limit for this batch, the same
  1,062 assertions passed and all 16,469 typed rows matched. The prior
  source check was reused (`worknom3-check.log`, `worknom4exec.log`,
  `workDcheck71.log`).
* Quint's JavaScript client exhausted its heap processing Rust output
  (`worknom4-sim.log`). The isolated recovery kept the Rust evaluator,
  model, seed 12345, 1,000 samples and 1,024 steps. A reviewed local
  reader streamed the large response. All 1,025,000 typed rows matched
  the original Rust response and the independent shape and range checks
  (`worknom5exec.log`, `workraw72.log`, `workranges72.log`).
* Veil exhausted 3,902 states in 38.3 seconds. Each of the ten refutations
  used seed 42 and limits of 20,000 samples and 1,024 steps. The Rust
  witnesses matched the intended first differences on the same operands
  as their ordinary counterparts (`workpos1.summary.json`,
  `workneg1.summary.json`, `workneg2.summary.json`, `workverify72.log`).
* The retained compiler input identified checker `edd91aa03ec00e48`.
  Its emitted assignments capture the old cursor before the four writes.
  Both choice arms and both invariant selectors were checked. The raw
  transitions and display matched 633 Rust rows over 37 selected paths,
  with all six predicates true on each row (`worklower72emitb.log`,
  `workpath73.log`, `workcmp73.log`).

The generic Raven listing discovers W with its default 60-step simulation
(`ireg73c.log`). Use the explicit W commands and bounds above for evidence.
The current Odin replay, concrete ownership evidence, exchange protocol,
cross-layer correspondence and operational gates remain separate.

## Delivery custody and held tree filesystem on 2027-01-01

The 16 changed files at `767b29054` match the reviewed revisions
(`ival74a.log`). The [work replay design](../../tests/desktop_image/work-replay.md)
at `cbfce872c` separates validation of retained inputs, partial observations
and a full match. It grants no replay credit.

The custody changes at `64fbb6140` cover workspace, root and independent
lock probes. The install reader at `580e9690b` checks listings, nodes,
metadata and bounded file reads. The filesystem changes at `814647c8a`
support checked held tree traversal, including directory scans, mount
inspection and a separate positional comparison. They leave the current
entry points and all authority requirements in place. Higher level walks,
release reading and bounded approval checks through active callers remain
open.

The individual package logs are `imrootpins1.log` (62), `iminstallscan1.log`
(63) and `imtreefs1.log` (190). On the joint sources the delivery package
passed 68 tests and the native image package passed 200. The same counts
passed with AddressSanitizer and ThreadSanitizer under the December 2026
nightly at `709b1cf`. See `ilocal74a.log`, `imjoin74a.log`, `ilasan74a.log`,
`iltsan74a.log`, `imasan74a.log` and `imtsan74a.log`. The independent
offline child oracle passed against 75 overlay sources (`icustor74a.log`).
Dependency boundaries (`ideps74a.log`, `iloc74a.log`), safety
(`safety74a.log`) and check modes (`modes74a.log`) passed. These are
intermediate checks. The final suite, live host gates, Q, L and acceptance
of the full chain remain open.

## Checked reads and first synthetic private copy on 2027-01-01

The 19 files at `e139c63c0` match the seven reviewed revisions
(`ival75a.log`). Held tree traversal (`d3b92eb83`) and its independent
file observer (`298673893`) accept a borrowed progress check. Staging
metadata inspection (`c02820652`) and release node inspection (`7ea378293`)
preserve separate primary and cleanup results. The original calls still
apply. Checked higher level callers and active approval remain open.

The W manifest and single row decoders (`b892955b4`, `12eb8a6eb`) passed
16 controls together (`iwjoin75a.log`). Complete retained trace validation
and comparison against native observations remain open.

The offline driver (`8d7dd93be`) binds each tool path by name, including
the archive and disk image paths that were reversed in the earlier
fixture. The five driver controls passed on the joint revision
(`idirectctrl75a.log`). The earlier 21 Python controls in `idirectpy2.log`
cover unchanged inputs. Independent wire and custody reviews covered
the joint sources before the synthetic run.

On Darwin arm64, direct case 1 matched in an isolated sandbox with
network access disabled, a disposable home and an empty PATH. The
coordinator compared the whole prefix of 1,090 events, including 560
worker records. There were 207 matched clock and custody samples, 40
member comparisons and 5,716 node observations. The descriptor count
stayed at seven. The driver reported zero leaked bytes and no bad
memory. See `idcasebuild3.log`, `idirecthost4.log` and
`idirectcasecheck2.log`. The case JSON SHA-256 is
`c6c1c740ce3797229f85d6ea275971e5edae3d61c29801ea0da4775126d026d9`.
This covers one direct synthetic operation. It grants no active approval,
engine, signing, release or installation credit.

The native image and delivery packages passed 212 and 81 tests each in
ordinary, AddressSanitizer and ThreadSanitizer modes with Odin nightly
`709b1cf`. See `imjoin75a.log`, `ilocal75a.log`, `imasan75a.log`,
`imtsan75a.log`, `ilasan75a.log` and `iltsan75a.log`. The independent
child oracle covered 79 overlay sources (`icustor75a.log`). Dependency
checks (`ideps75a.log`, `iloc75a.log`), safety (`safety75a.log`) and
check modes (`modes75a.log`) passed. Final integration remains open.

## Passive tree and trace checks on 2027-01-01

At `9efaf8bb6` the eleven files matched their reviewed revisions
(`ival76a.log`). The app and mount readers combine traversal and
independent file observation under one progress check (`2e4c85098`).
Checked stage inspection (`53e944e93`) retains the distinction between
absent evidence and a tree with creation provenance. Checked release
observations (`3748385ac`) retain the member and build comparisons.
W now validates a bounded ITF envelope, its digest, row order and audit
continuity (`62cf1d1e7`). None of these helpers initiates a release.

Initial failures included a zero size hint triggering the fixture's
cleanup fault, treating a missing evidence file as an attribute-free
tree, and synthetic rows exceeding the trace byte cap. The corrections
retain fault injection, check refusal when provenance requires evidence
and exercise the exact row and byte caps. See `imreadpair1.log`,
`imstagetree1.log`, `imwtrace1.log` and the corresponding corrected
logs `imreadpair2.log`, `imstagetree2.log` and `imwtrace2.log`.
All 22 W controls passed. Their inputs are unchanged on the joint
revision (`iwre76.log`). Held directory validation and native W
comparison are still open.

The joint revision passed 218 native image tests and 95 delivery tests
in each of the ordinary, AddressSanitizer and ThreadSanitizer runs.
See `imjoin76a.log`, `ilocal76a.log`, `imasan76a.log`, `imtsan76a.log`,
`ilasan76a.log` and `iltsan76a.log`. The isolated child oracle passed
with 83 files verified before and after (`icustor76a.log`). Dependency
checks (`ideps76a.log`, `iloc76a.log`), safety (`safety76a.log`) and
check modes (`modes76a.log`) passed. The direct copy measurement above
remains scoped to its own revision. Higher level checked release reads,
the active protocol and final integration still need separate evidence.

## Passive comparisons, release revalidation and W files on 2027-01-01

At `b1a7eb47e`, all eleven files match the reviewed revisions
(`ival77a.log`). The source checks preserve the validation before copying
(`7a7e173fd`) and comparisons against the retained snapshot (`0fd7d4844`).
Release revalidation covers reopening the stage through the held nodes
(`92e075ade`). The W reader validates a held trace directory against
the supplied inventory (`15e1e3991`). No new launch or publish path is
enabled. Binding a trusted W inventory and comparing native observations
are still open.

Individual results were 223, 225, 99 and 29 tests, respectively
(`imsrccopyv1.log`, `imsrccompare1.log`, `imrelstage1.log` and
`imwio1.log`). The delivery and W results carry over with their
dependencies unchanged (`ireuse77b.log`). On the combined revision,
230 native tests passed in each of `imjoin77a.log`, `imasan77a.log`
and `imtsan77a.log`. The isolated child oracle passed and verified 85
files before and after (`icustor77a.log`). The package dependency,
safety and check-mode checks passed (`ideps77a.log`, `iloc77a.log`,
`safety77a.log`, `modes77a.log`). These results cover the passive
readers only. The locked release read, active session and final
integration gates remain open.

## Independent locked reads and retained W inventory on 2027-01-01

The reviewed changes at `f33673f54` include the independent unsigned walk
scan (`49a1a581b`), private copy scan (`f77b53500`), locked delivery read
(`c02123d56`) and standalone W inventory (`c04c1f5e6`). All sixteen
files matched the reviewed versions (`ival78a.log`, `ival78b.log`).
The inventory checks evidence only. It consumes inherited directory
descriptors 3 and 4 for the manifest and corpus parents, respectively.
Use bare leaf names and the externally pinned digest. Candidate and
replay remain unavailable. An inventory match leaves `accepted=false`.

The original directed parent is the physical directory from the earlier
successful run. Its later symlink was refused with Identity, as required
(`winvexec77.log`). Without changing the executable, `winvexec77b.log`
records both original inventories and checked row shapes. Directed had
1,062 files and 16,469 rows. Seeded had 1,000 files and 1,025,000 rows.
No model execution was needed. These results do not compare native
behavior. The W field inventory and independent fixture are still open.

The stage refusal test originally omitted the directory inventory
vector and two owned names. The test now accounts for each allocation
before Pin refusal (`imrellock1.log`, `imrellock2.log`). The inventory
reader now checks for missing backing storage even on an allocator's
empty, error-free return (`imwcli1.log`, `imwcli2.log`).

All 243 native image, 105 local delivery and 36 W package tests passed
in ordinary, address and thread sanitizer configurations. The release
child oracle verified 87 files before and after. `ireuse78.log` checks
the evidence and dependency boundaries across these revisions. See
`imjoin78a.log`, `imrellock2.log`, `imwcli2.log`, `icustor78a.log`,
`ideps78a.log`, `iloc78a.log`, `safety78b.log` and `modes78b.log`.
The remaining higher level consumers, active session, physical checks
and final integration require separate evidence.

## Approval model and passive Consume inventory on 2027-01-01

At `0051e279e` the four files in this increment match their reviewed
versions (`ival79q.log`). The [model](../../specs/desktopimageapproval.qnt)
at `70305988e` has SHA-256
`ee03d7c4c1a7827beb266ac384b6be58180f797d04f1ac42ccea50bb317724f3`.
The existing Raven pin is `9fb5bc05a`. Coordinator receipts are local.
The original inventory, results and logs are indexed by `aprecord78.json`
(SHA-256 `210eb5ed306ea0fc121a3b33f0b2203029335fdbebe0b63c10d0606f05961b92`).
The byte check covered all 2,244 original ITFs and 129 supporting records.
Reuse these results only with their exact inputs, options and intact logs.

* `apready1.log`, `apmodel4.json` and the typed inventory logs cover
  readiness, checking, 1,184 directed tests and 60 separate continuations.
  The first simulation had no verdict at 180 seconds. The reviewed
  900-second budget used isolated stream handling. The Rust run
  (`apsim5.json`, seed 12345, 1,000 traces at 1,024 steps) completed
  in 298 seconds. `apraw74.log` compares the data with the retained ITFs.
* The first 180-second Veil search had no verdict. After review of the
  compile cost, the 3,600-second run finished in 332 seconds with
  `holds safe` and 2,216,671 states (`appos2.summary.json`).
  All 75 Rust-first negative controls produced the required violations
  (`apneg1exec.log`, `apneg2exec.log`). The separate lowering comparison
  (`apcmp75b.log`) checked initial values and ordinary successors across
  1,195,627 observed rows. It establishes inclusion for these samples only.
* The [witness audit](../../tests/desktop_image/approval-witness-audit.md)
  first timed out at 360 seconds with no verdict. At the separately
  reviewed 720-second budget it finished in 498 seconds (`awexecute77.log`).
  The 150 additional directed tests covered 16,230 rows in 75 pairs,
  including the 11 different prefixes. Each pair reached its intended
  first difference (`awassessment77.log`). Independent post-run review
  accepted this formal scope at `0e3b01315`.

The [link inventory](desktop-image-link.md) has one passive Consume
family. `alinkproof77.log` compares its 13 Q rows and linked audit values
against the retained witness. Five Odin cases cover the static comparison.
All 248 native tests passed in plain, address and thread runs
(`imjoin79q.log`, `im79qaddress.log`, `im79qthread.log`).
The release-boundary overlay, dependency comparison, safety and check
modes passed (`icustor79q.log`, `ideps79q.log`, `safety79q.log`,
`modes79q.log`). This leaves the other link families, current-consumer
replays, authenticated host and real release evidence open.

## Checked source, copied files and walk on 2027-01-01

At `73df30fff` the ten files in these slices match the independently
reviewed revisions (`ival80a.log`). They add private, passive checked
paths for locked source reads (`c5870c88c`), held copy observation and
reopening (`6e0ef8010`) and independent walk measurement (`59d850f69`).
The initial walk test compared a measured app to the enclosing tree
(`imwalkmeasure1.log`). Its correction uses independent descriptor stats
for all three directories and a separate no-follow named app lookup.
The production comparison was unchanged. The respective package logs
`imlockbridge1.log`, `imcopyobs1.log` and `imwalkmeasure2.log` cover 250,
246 and 249 tests on the isolated changes.

All 264 integrated tests passed in plain, address and thread runs
(`imjoin80a.log`, `im80aaddress.log`, `im80athread.log`). The dependency
closure matched the prior one and release-boundary controls, safety and
mode checks passed (`ideps80a.log`, `icustor80a.log`, `safety80a.log`,
`modes80a.log`). The three subsequent changes through `bf4fdd6c4` are
reviewed designs only (`ival80b.log`). They cover the [approval inventory](../../tests/desktop_image/approval-replay.md),
[static channel comparisons](desktop-image-channel.md) and
[first native W measurement](../../tests/desktop_image/work-measure.md).
They do not activate checked writes, grant authority or close a replay.

## Offline command, approval bindings and Q inventory on 2027-01-01

At `35a90255f` the 18 added files match their independent reviews
(`ival81q.log`, `ival81b.log`, `ival81c.log`). The Darwin image command
parses argv before accessing its environment or writing stdout. It
supports help and denies direct operations without an authenticated
external owner. Output failures include 16 interrupted writes for the
same payload, even with progress between interruptions. All eight command
tests passed at `3652157a9` (`imcmd80b.log`). An independent process
harness checked 67 invocations of the actual executable, including empty
dry flags, malformed input, held descriptors 3–6 and broken or missing
stdout (`icmd81bin.log`, `earlyentry81.log`). It did not attempt a
live grant, signing, launch of a payload or distribution.

Four private bindings compare Open, Call and Reply, time and Terminal2
against independent inputs. The isolated checks are `it800b.log`,
`it801b.log`, `it802.log` and `it803b.log`. Prior failures in the
Open, terminal reply and slot tests remain in the corresponding initial
logs. All 295 native tests passed on the combined changes in plain,
address and thread modes (`imjoin81c.log`, `im81caddress.log`,
`im81cthread.log`). The overlay, dependency, safety and mode checks
passed (`icustor81c.log`, `ideps81c.log`, `safety81c.log`,
`modes81c.log`).

The standalone approval inventory has manifest and row checks, plus
a test-only independent table for the 13-row Consume example and 208
single-field controls. All 19 tests passed at `ef3281826`
(`iqfields81a.log`). The checked command and inventory sources and
imports were unchanged in the combined tree (`ireuse81.log`).
The external inventory digest is
`ff55b75568841e9b64caf5bdfdc4d9bf60015174c1565be794d235453556fdac`.
After the first comparison reused a working set as its original directory
listing and failed, the corrected coordinator check preserved the
original listing. It compared 2,244 pairs of distinct held files across
both locations, rechecked metadata, streams, exits and cleanup
(`aqfreeze80.log`, `aqbind81b.log`). Full frame ingestion and actual
consumer replay remain separate. These comparisons create no authority,
perform no exchange and cannot close an operator or release gate.

## First three retained approval traces on 2027-01-01

At `2c997b686` the approval reader binds three independent inventory
keys, limits, digests, names and lengths. The declaration and sequence
tables match all 2,244 entries (`aqorder82.log`). The initial pilot expected
a plain program counter in edge.next. The model's frame law also includes
318 times the lane. The corrected independent reader used that full value.
The first test compilation lacked a packaging import in the isolated
test tree. With the original packaging files present, the pilot compared
every scalar against a separate JSON reading of three pinned originals
(`aqpilot82b.log`, `aqpilot82c.log`, consumer `e72877a04`).

| Corpus and position | Rows | Scalars | Additional check |
| --- | ---: | ---: | --- |
| Directed 11 | 13 | 208 | Complete literal 0012 Consume table |
| Continuation 0 | 25 | 400 | Retained right at 23 and spend at 24 |
| Seeded 0 | 1,025 | 16,400 | Final row and all adjacent links |

These observations establish wire agreement on three inputs only.
The held directory and file checks also passed. The first allocation
sweep counted two arena teardown attempts as required allocations.
The revised probe distinguishes the allocator's immediate free on
pooling failure and checks the decoded row and balanced ownership.
Required acquisitions still have to refuse (`iqheld82a.log`,
`iqheld83b.log`). All 38 integrated Q tests passed normally and with
address and thread sanitizers (`iqjoin83i.log`, `iqasan83i.log`,
`iqtsan83i.log`).

The five-file seed suite passed 18 tests and the reviewed W measurement
plan passed 42 package tests including six plan controls
(`iwseed81.log`, `iwplan82a.log`). Source comparisons are in
`ival82a.log`, `ival82p.log`, `ival83i.log`. The dependency, safety and
mode checks passed (`iwdeps83i.log`, `iqdeps83i.log`, `safety83i.log`,
`modes83i.log`). The full command, actual paired observations, projection
and operator acceptance remain separate obligations.

## Full passive approval inventory and private work probes on 2027-01-01

The Darwin command at `8706df8c7` consumed the held original manifest
and corpus parents. All three commands exited 0 with `inventoryMatched`
true, `accepted` false and zero native comparisons. The reviewed Q source
is `70305988e`, with Raven `9fb5bc05a`. The combined tree at `60b3d79af`
contains the same consumer sources. The report identity is the actual
compiled revision, not the model revision.

| Corpus | Files | Rows | ITF bytes | Seconds |
| --- | ---: | ---: | ---: | ---: |
| Directed | 1,184 | 162,512 | 72,872,851 | 3.278 |
| Continuation | 60 | 7,966 | 3,571,695 | 0.171 |
| Seeded | 1,000 | 1,025,000 | 459,331,356 | 19.528 |

The first run refused directed entry 7, row 9 (zero based). Q's
`siteOperand` uses the operation itself at exactly 29 sites. The independent
scan counted 29, 3 and 7 occurrences of the equal pairs in the three
corpora. The decoder now admits exactly these additional pairs. It keeps
the primitive, packed and symbolic checks. No model, witness or limit
changed. See `aqrun85a.log`, `qscan85.log`, `iqbuild85b.log`,
`iqmix85a.log` and `aqrun85b.log`. Wrong pin, traversal, aliased parents,
truncation, drift, symlinks and missing members failed. Broken output
and both unsupported commands exited 3. The full pipe test now compares
exact flags immediately before and after the command, after filling the
pipe changes the Darwin flags (`iqmain85a.log`, `iqmain85b.log`).

The work selector now retains the pinned name after checking complete
entry equality while the manifest bytes are still live. At `9948c0ae3`
an isolated probe checked the 1,062 directed inputs on both sides of
selection, every expected row of 0293, five seed files and cleanup.
The first probe used an unsupported test argument. The corrected
`-tests:` invocation and disabled control are in `wpilot85b.log`
and `wexec85b.log`.

The long-path record control initially used two stale hashes. Both pairs
of hashes were independently reproduced using the literal Python vectors
and record layouts (`iwrecords85a.log`, `wref85.log`, `iwrecords85b.log`).
A separate network-denied probe at `60b3d79af` checked 21 distinct
identities and all private export, directory and sentinel contents and
modes. Both snapshot hashes, the 2,728-byte build and 751-byte bundle
hashes and the tree hash matched the Python calculations on the actual
private paths (`wpilot86a.log`, `wexec86a.log`). No tool vector ran.

The 65 approval and 64 work package tests passed, including address and
thread sanitizer runs. See `iqmix85a.log`, `iwjoin86r.log`,
`iqasan86q.log`, `iqtsan86q.log`, `iwasan86q.log`, `iwtsan86q.log`.
Source, dependency and build policy checks are recorded in
`ival84a.log`, `ival84r.log`, `ival85w.log`, `ival85j.log`,
`ival86r.log`, `ival86q.log`, `iqdeps86q.log`, `iwdeps86q.log`,
`safety86q.log` and `modes86q.log`. The next steps include staging,
actual engine and authority observations and independent comparison.
No W or Q transition is credited by these probes.

## Directed approval observations and private fixture checks on 2027-01-01

At `d631c8ef7`, [the approval test](../../tests/desktop_image/approval-consume-observations.md)
exercises the packet writer, comparator and readers for the specific
Consume discrepancy in directed 0012. The independent held trace check
compared 208 scalars and 12 adjacent links with two literal tables.
It rejected 208 substitutions, four length or order changes and ten
pin changes (`lpilot87a.log`, `lexec87a.log`). The native side added
nine tests. Nine compiling one-site changes failed at the expected
boundary. The first comparator mutation failed to compile and received
no credit. Its corrected form failed at Compare as required
(`lmuts88a.log`, `lmuts88b.log`). All thirteen session sites are
still missing. The comparisons do not certify a native replay.

The [work fixture](../../tests/desktop_image/work-fixture.md) now has
shared types, descriptor-based listing and spelling checks, independently
owned file reads, raw metadata checks, record comparisons and seal and
baseline encoders. The scan, read and metadata files use the shorter
stems `measure_scan`, `measure_read` and `measure_meta`. The record
reader is `measure_fixture_check_records`. Independent synthetic vectors
cover all 558 seal and 7,482 baseline bytes for absent and alternating
provenance. The initial vector script lacked the template. The corrected
run is recorded in `wfv87b.log`.

Two tests at `b08c58b7a` expected a fresh object with no provenance
and assumed a successful attribute write applied the requested bytes.
A separate probe observed 11 bytes on both a new directory and a file
(`iwmeta88a.log`, `mprobe90.log`). At `154e2b624` independent raw reads
matched actual evidence. On this host the original bytes survived
four reported successful writes. Absence and requested lengths 0, 1,
4096 and 4097 remain synthetic coverage only (`iwmeta88b.log`).

| Package | Ordinary | AddressSanitizer | ThreadSanitizer |
| --- | ---: | ---: | ---: |
| desktopimage/native | 304 | 304 | 304 |
| approval_replay | 69 | 69 | 69 |
| work_replay | 97 | 97 | 97 |

See `ialnative87a.log`, `ialext87a.log`, `iwjoin91m.log`,
`imasan89a.log`, `imtsan89a.log`, `iqasan89a.log`, `iqtsan89a.log`,
`iwasan91m.log`, `iwtsan91m.log` and `exits91.log`. Reviewed source
matches are in `ival87f.log`, `ival88c.log`, `ival89a.log`,
`ival90s.log`, `ival91r.log` and `ival91m.log`. The first reuse
comparison rejected an older dependency list. The current dependency
record and unchanged inputs support reuse of the 105 delivery tests
and child oracle (`ireuse91b.log`). Safety and mode checks passed
(`safety91m.log`, `modes91m.log`).

The [descriptor ceiling](../../tests/desktop_image/work-census.md) is
not met on this host. Neither limits nor inheritance changed. Ordinary
component tests give no standalone startup, work execution, approval,
signing or release credit.

## Helper cleanup and offline comparisons on 2027-01-01

Darwin voice now retains shutdown failures and checks cancellation and
the device deadline after cleanup, before publishing the inventory. A
late error must leave earlier capture segments intact. At `ed483d52a`
all 31 package cases passed normally and under both sanitizers
(`ivunit94c.log`, `ivsan95a.log`, `ivsan95t.log`). Earlier fixture
errors and the unwired refusal case are in `ivunit94a.log` and
`ivunit94b.log`. The debug command passed 64 offline cases including
helper discovery and teardown. The ordinary check binaries passed the
synthetic endpoint and relocated artifact exercises. See `ivjs95a.log`
and `ivcap95.log`. No device, live provider or distribution identity
was used. The independent review noted that an early parent writer
close failure reports the launch reason without forwarding buffered
helper diagnostics.

All five dependency checks passed for voice with its test-source ban
(`ivdep95b.log`). The physical checkout also exposed 16 vendor directories
omitted by the earlier linked checkout. The stricter whole-CLI check on
the parent found 37 test suffixes. The mandatory tag scan found 48 files.
Keep both failures open separately (`ivdeps92a.log`, `ivtags93p.log`).

The private delivery comparison requires the empty changes array emitted
by the Odin command. A formatter probe with synthetic inputs caught the
earlier null assumption (`dout94a.log`). At `c02a3d642` all 19 cases
passed and the three independent literals matched the preserved output
including newlines (`idlc95a.log`). Actual build, stage and inspect
observations remain required. The comparator has no launch authority.

At `c7c4bf3de` the offline work fixture package passed 109 tests in each
of the three modes (`iwjoin93p.log`, `iwsa95a.log`, `iwst95t.log`).
All 16 census guard edits were detected (`wcmut92a.log`). This covers
bounded census components and the fixture plan. The descriptor ceiling
and full physical route qualification remain open. See `ival92z.log`,
`ival93p.log` and `ivdv96.log` for comparisons to reviewed files.
Safety and mode checks passed (`safetydv96.log`, `modesdv96.log`).
The integration suite remains pending.

## CLI source selection and guide text on 2027-01-01

The Darwin CLI now excludes 37 test files and the mixed reply fixture
from ordinary compilation. The live reply transport stays in the worker.
The compiler inventories changed from 3,054 to 3,016 production sources
on arm64 and amd64. The latter is compile-only. The test inventories
retained 4,244 sources with and without the reply cuts
(`tgraph96p.log`, `tgraph97c.log`, `tc971.log`, `tc972.log`).
The old launch lock rejected the intended change. The replacement
matched the reviewed 14 graph entries (`texact97.log`, `graph97t.log`).

The implementation review covers `e4fba7971`. The scoped package
comparison identified 878 distinct successes outside main, with the TLS
checks recorded separately. This includes the eight previously passing
guide tests. The ninth originally failed on the embedded text. After
repairing the AI and connector bodies all nine passed at `d60447baa`
(`tcver97.log`, `txnet96c.log`, `tguide96.log`). The event-reply process
and recovery controls passed (`treply97.log`).

All 57 changed files at `9103503f4` matched the reviewed source and mode
of their respective changes (`itv98.log`). The safety and mode gates
passed (`safeint98.log`). The check-mode CLI and storage worker built
at that revision passed the saved productivity harness through Gmail
actions, including its offline Docs, Sheets, Drive, Calendar, discovery
and consumer journeys. The separate delegated-send harness recorded
50 successes (`ibld98.log`, `iprod98.log`, `isend98.log`).

The package gate still rejects the Wrike dependency on vendor sources.
Connector source restrictions, selection-count routing, wider importer
checks, formal evidence and final integration remain open. These local
fixtures establish no live account, release or installation result.

### CLI task selection and connector edges

The combined change at `a3cea6ababd8fff6282b5c0c364d95889247f30b`
passed the independent P0/P1 composition review against `d79448de5`.
It includes registry routing, the first Wrike request extraction, the
public webcli selection and counted CLI selections with the shell matrix.
The last change repairs one check-mode test after its first refusal.

* The coordinator checked the four task deltas, 28 cumulative lock
  controls, all 14 compiler inventories and 20 independent drift controls.
  The ordinary CLI selects 3,015 sources on each Darwin target.
  arm64 was linked. amd64 was compiled to objects only.
* The help task passed with 343 command cases and 23 negative cases.
  Package safety passed for the unchanged Odin bytes. Mode checks passed
  after the repair across 1,149 files. The saved checks are scoped to
  their recorded inputs.
* The Docs and registry subgroup passed with 28 and 2 tests.
  Both Google Docs task runs stopped at the package boundary before
  completion. The saved execution path still reaches Gmail indirectly.
  The public catalog webhost run refused 30 of 34 selected tests.
  An isolated fixture-enabled run reached all 34 and webcli reached 33.
  The checked task still needs its own per-mode selection and cleanup.
  The enabled run cannot stand in for that task.

This checkpoint has no full-suite, proof, signing or release verdict.

## Connector ownership and native journeys on 2027-01-01

The changes at `cde6007ddd8fcbf49a205cbd4ceca7dae6545bd6` combine seven
independently reviewed changes. The 31 paths matched their reviewed blob
and mode exactly. The comparison covers the connector socket owner,
Calendar and Sheets, the Docs pair, Wrike document vectors and theorem,
two offline delivery record helpers and the public webhost selection.

* The integrated Odin safety scan covered 4,024 files with no findings.
  Mode checks passed on 1,153 files. All 14 browser inventory comparisons
  agreed. The remaining fixture references affect 18 connector-base
  files, 9 plugin files and 28 lines of the separate matrix scan.
  These counts measure source locations. They do not certify closure.
* The Docs importing probes passed 16 isolated executions. In seven
  other selections the frontend and the unit compiler both refused
  all three dedicated symbols. The original unfiltered webhost selection
  refused 30 of 34 tests. The new selection executed 34, with the same
  original 30 and four reviewed account cases. The missing-root,
  collision, cleanup and linked-root controls passed.
* The ordinary pair built on this revision. The completion launcher
  rejected the prepared compatibility symlink in its path check before
  dispatch. The coordinator verified both executable hashes and ran
  `tests/native_completion/productivity.sh` directly using the matching
  physical directory from `bin/raven home`. All 32 stage logs and the
  final status reported zero. Stages included Docs, Sheets, Drive,
  Calendar, consumer journeys and Gmail draft, collection, digest and
  action cases. This is a result for the scoped script. The official
  launcher still needs a fix and its own acceptance run.

The Wrike result covers generated document bytes only. The offline
delivery helpers do not authorize a live handoff. Other inventories,
formal checks, the full suite and release remain open.

## Instagram TLS and Threads refresh, 2027-01-01

The two reviewed inputs match the 17 changed files in
`49c25f7cca46b16ab63c6e6e02e351a77040d91e` in contents and modes.
The independent reviews covered `eff25fe6469d7dc4f923527ffc6493d7f81c3241`
and `aa70c56f6d333cc7511273bc8858ae8f49db7a46`. The integration safety and compile
mode gates passed. These were ordinary Darwin checks with
`dev-2026-12-nightly:709b1cf`. No formal verdict was generated here.

* Instagram preserves the existing TLS fixture boundary and pins the
  reviewed peer. The focused social invocation recorded four cases, seven
  successful commands, four unit tests, three saved-workflow tests,
  the real client probe and six TLS tests. It used the existing pair after
  rechecking both digests and the production inputs. The peer controls
  passed 11 tests. The social and inventory controls passed 20 and two.
  All 16 pinned entries matched. Ten synthetic discovery controls passed.
* Threads uses a caller-owned opener. An actual completed refresh HTTP
  401 with the default delivery tag previously reported Failed. It now
  reports Rejected. Transport and publication behavior retain separate
  checks. The 21 ordinary cases, the dedicated opener, independent address
  and thread sanitizer runs and the eight status probes passed. Four
  one-at-a-time behavioral changes failed their expected observations.
  Both architecture inventories retained the seven browser graphs.

Local evidence labels are `inreal106`, `inrc106`, `in104control`,
`ipcmp105`, `inher106`, `inven106`, `th105ordinary` (pre-fix),
`th106ordinary`, `th106provider`, `th106as`, `th106ts`, `thc106b`,
`thc106m`, `thg106`, `ivgi107`, `safetygi107` and `modesgi107`.
No live provider, unfiltered completion, release or full-suite acceptance
is claimed.

## Saved Wrike variable framing, 2027-01-01

The framing proof and the external Odin oracle are separate reviewed
increments, at `aedc7690e6693ec73628ba22a825e5792bfa20e2` and
`ff53871375ae72e24c8e45cfda18dd87a86fe2e8`. Integration
`a0e03ddfc24b9148610e3234a31339b0b721719d` matches all six reviewed
files and modes. The integrated safety and check mode gates passed.

The proof is conditional on the scalar observations described in
[the variable image](wrike-variable-image.md). Raven
`9fb5bc05a5e8e5299daec843e15e59b1f72c0258` checked the updated theorem
with a 180-second limit. The final declaration audit counted 534
declarations and 216 theorems. The content key is
`9d66ae53e0f25472b925a04ac5f5cf0a8d8df96738b271931526d3eca109b26a`.
The retained local evidence log is
`9d66ae53e0f2.k7qczn79/output.log` in the formal evidence store, digest
`10b07cbe632ca17ae3b813a2065d590a3aa732de8920e71b60b7afa0eb03d535`.
Eleven distinct one-sided proof edits were rejected. The first proof
attempt had elaboration errors and receives no credit.

The initial native run exposed an incorrect expected length in the
external oracle. The cursor literal's prefix and suffix together occupy
55 bytes. The corrected tests keep the 4095/4096/4097-byte cases and
verify the entire frame. All 12 tests passed. Eleven independent native
changes were rejected at the relevant assertion, including the cap,
scalar failure and sticky buffer behavior. The scratch harness stopped
after its first three detections on a source anchor typo. The remaining
eight ran after correcting that anchor. The reviewed production files
did not change.

Local receipts include `lw105b`, `lvm106s`, `lvm106x`, `iwvt107p`
(pre-fix), `iwvck107r`, `iwvt107r`, `mutwv107b`, `mutwv107c`,
`mv107r`, `ivwv108`, `safetywv108` and `modeswv108`. Scalar source
correspondence, the wire parser, GraphQL validation, later composition
and final acceptance remain separate.

## Prepared output in the native launcher

The reviewed launcher at `e81a6305f` resolved the physical output supplied
by Raven. It ran the ordinary, unfiltered `verify:completion-productivity`
task with the two prepared binaries from `cde6007dd`. Only launcher code,
its controls and the design had changed. The binaries matched the saved
SHA-256 values. All 32 steps including the Gmail actions ended with zero.
The private receipt recorded matching entry and exit revisions, tool and
input identities and terminal exit zero. Its SHA-256 was
`7d0db7296b6b04bdfa2ffb2cfc393f6e7b231a6e2bc8be9e239855f406aad7ce`.

The first 69 controls passed before the mode checker found an obsolete
path literal in the mismatch test. The corrected launcher group passed
all 35 controls and the mode check. After integration at `83ceba266`,
the four files matched the reviewed contents and modes. Safety and
check modes passed. Local logs include `lpctrl107`, `lpctrl107b`,
`lpprod108`, `lpevid109b`, `ilpcheck109`, `safetylp109` and `modeslp109`.
The earlier direct script receipt remains separate. The other launcher
tasks, the complete suite and any installed or live claim remain open.

## Wrike and Google Docs contracts, checkout prerequisites

At `1da166135` all 19 files from the three reviews matched in mode
and contents. The safety scan covered 4,036 files without findings,
its seven host tests passed and the mode check covered 1,592 commands.
Local receipts are `icjdc111`, `safetyjdc111` and `modesjdc111`.

* The scalar proof at `7ebbf8186` passed after the recorded first
  elaboration failures. The audit counted 838 declarations and 432
  theorems. A single negative Lean invocation checked eight isolated
  copies of changed writers against their original literals. Each gave
  a failed equality and a corresponding diagnostic at the proof term.
  The first parser expected only the latter. Both diagnostics were
  checked against the saved output without a rerun. See `ls109`,
  `lsmut109d`, `lsmr109` and `sc110ev`. Native correspondence and
  allocation behavior remain distinct gates.
* The reviewed combination at `2af3232e6` matched 12 donor files
  and all four source projections. The graph matrix covered 224
  comparisons on the two Darwin targets. The CLI reports agreed on
  3,017 checkout sources. Arm64 linked. AMD64 only compiled objects.
  The 28 Wrike and result tests passed. See `dgraw107b`, `dgproj107`,
  `dgmatrix107`, `dgguard108`, `dgexe108`, `dgg108` and `dgt109`.
  The launch checks on matching hosts and all independent restrictions
  remain in force.
* A disposable Git rehearsal at `2871b59a9` used local fixtures and
  denied network access. The initial harness expected a trailing
  description on an uninitialized module and an extra Odin directory
  in Gekko. The corrected harness used the exact module path and its
  tracked color source. It showed the missing inputs with a shallow
  history, absent submodules and missing nested checkouts. With full
  recursive checkout all 26 gitlinks matched. The legacy writer archive
  and three historical Raven references were available. See
  `cireh110`, `cireh110b` and `cireh110c`. The hosted job and final
  suite still require their own results.

## Document OCR on the shared transport

Three independent reviews covered the source at `19d4d0d4c`, its staged
consumers and the offline snapshot binding. The nine integrated files
at `c0fb20822` matched the reviewed contents and modes. The transport
tests passed. The saved OCR tests initially used an invalid entry.
The repaired fixture passed all eight cases and retains the invalid
graph as a refusal. Thirteen selector vectors had separate command and
test observations. All 14 browser source graphs retained their paths
and imports. Local logs include `ocx107`, `ocpin108`, `ocgraph107`,
`ocpkg108`, `ocfix108t`, `ocfocus107`, `ocdj108` and `ocmut108`.

The independent arm64 observation used a reviewed executable with 450
compiler inputs. The combined source had 3,231 files. The CLI consumed
both changed production files and the app consumed only the transport
change. Storage and the TLS root consumed neither. The initial negative
probe stopped on an invalid all-zero argument. With a syntactically valid
unused sentinel, the old source digest was rejected before toolchain
comparison or a child launch. See `edriver110`, `drv110v`, `ob110`,
`obr111`, `obng111`, `obng111b`, `iochk112`, `safetyio112`
and `modesio112`. This observation grants no delivery approval. The
combined snapshot changes again after integration. Other connector
boundaries, full journeys and platform gates remain open.

## Google Docs and Wrike after composition

The reviewed Docs composition at `71dc2b717` matched the seven source
blobs and two derived files. The archived projections recovered both
parents byte for byte. All seven source graphs per Darwin architecture
matched, with 3,310 distinct source keys across both. The complete
checkout resolved the path failure in a preparatory checkout that used
linked dependencies. Both stale helper combinations and the stale task
and graph baselines were refused. See `fdj113`, `fcga114`, `fcgm114` and
`fgraph114`. This covers source selection. Installed execution, real Lean
evaluation and the complete consumer gates still require their own logs.

The reviewed Wrike scalar tests at `646c157e4` passed all 20 cases
again after composition at `f75608f9f`. The safety check reported no
findings in 4,043 files. The mode policy flagged an invalid release value
written literally in the Docs test. A separate follow-up reads the same
invalid case from the existing fixture and requires a nonempty negative
set. All 17 Docs fixtures and the mode check passed on the tree shared
by `3878221d0` and `b44300bfa`. Local logs include `isw114`, `icfd114`,
`safetyi111`, `modesi111`, `fmfix114` and `icm115`.

## Docs execution and two public session boundaries

At `a2e7add7c`, the Docs write task passed with the prepared CLI and
storage binaries. The axiom audit counted 90 declarations and 31 theorems.
All 360 computed rows matched Odin. The two stored Lean results have keys
`f5239d35ba2448ed591c1f7b4612350c15a97554f9b2df54405f260c074916a0`
(proof) and
`dbee731f602e865336039330478d00586004ca8e984b5cfde8e4fbca9a486c55`
(vector evaluation). Their indexes retain the full streams and input
digests. The read-specific checks reused the identical package boundary
and 28 Docs and two registry test results after comparing both task
bodies. The read driver, CLI cases and six mutation controls passed.
The write task detected its seven mutants. Local logs are `cgwrite116`,
`cgr118` and `lr119`. This covers offline and loopback behavior.

The two additions at `c6f23b15f` test the exact 1,000-entry rollup and
the overflow at 1,001, plus confirmed reads from the same stored chain
with limits two and three. The seven public session cases passed on
one binary. The runhost binary included the changed public session test
source, so its earlier singleton result could not cover the composition.
All four selected runhost cases passed on the composed source. The source
inventories matched, the safety scan found no issues in 4,045 files and
the mode checks passed. See `dp118`, `dt118`, `dt119`, `dj119b`, `sdj118`
and `vc119`. These observations leave D55 open for the provider pin,
mounted results, CLI comparisons and the unchanged aggregate gates.

## Descendant progress on 2027-01-01

The provider reference is `5d798bf55b7e1a75a92e1d21e7cb6690c3e83d3f`
on odin-graphql's `integration/bounded-query-result-20270101` branch.
At `9f6193715`, the process comparison passed the 64/65-edge and
256/257-entry boundaries, restart and recovery, isolation, inline
families, sibling order and damaged stores. Both debug executables
selected 3,017 checkout files. The native compiler report and the
Darwin AMD64 object report each matched their expected file sets.
Only the ARM64 binaries ran. Logs include `ddriv129`, `ddrun129`,
`dobj129`, `dgraph129` and `dtweb125` for the six dispatch tests.

The first native run in `dm126` failed on three deep response reads in
one test. The standard JSON reader stops at 128 nested containers. The
fixture repair at `9858620f7` changed only that test source. The same ten
selected tests passed with fatal memory checks in `dm129`. The private
controls in `drctrl130b` accepted four equivalent representations,
rejected eight malformed inputs and caught eight changes to observed
values or relationships. The host limits and the expected trees stand.
Eight browser gate controls passed. The safety scan found no issues in
4,049 files. Mode checks passed. See `dgate130` and `dsafe130`.

The independent stage projections and actual ledger agree at
`fcb65bcb9`. The 31 tests passed. The audit retained all 2,315 historical
records and their open dispositions. The commit-specific result and its
digest are recorded in `ldcd130`. This checkpoint covers the debug
comparisons and projections above. Full GraphQL, installed browser,
remaining consumer and final integration gates are still open.

## App checks on the integrated Gekko and Emaki pins

On top of `db4168778`, the normal inventory now counts 13 appmodel,
20 shell, 35 Workflows and 27 Instances tests. The command has six
ordinary tests and a separate 17-test managed launch configuration.
The native runs include the stuck-process control. The private scratch
fallback for the Workflows catalog preserves the worker host's directory
checks. The first run on a group-writable volume failed. The same retained
binary passed all 35 tests with private scratch (`gflow135b`, `gfheld135`).
See `gcntapp134`, `gcmd134` and `gft135` for the package and harness runs.

The symlinked scratch regression failed in both modes in `hfail136`.
At `0651d0529`, 38 harness cases passed in `ht137`. The missing sparse
mutant helpers were then included and the remaining case passed in
both modes in `ht137b`. The independent review approved that commit.
The browser input digest changes cover the count edits only. All eight
browser controls passed (`hvr136`). This milestone leaves the independent
Darwin source boundary finding from `gcfix134` open. The full integration,
desktop and installed browser gates have not been accepted.

## Darwin shell and Settings boundary

The native bindings and the self-process test probe moved at
`ffe3349f6` relative to `0884e0b97`. Independent implementation review
found no P0 or P1 issue in this scope. The failing source check from
`gcfix134` passed on 159 files. The first alias failed to compile in
`gvet136`. The file-private correction passed in `gvet136b`. The later
merge added only the reviewed harness test and the previous checkpoint
note. Production and native test sources were identical.

The ordinary runs covered 20 shell, 23 Settings, 23 Runs, 27 Instances,
35 Workflows and 6 entry tests, followed by the stuck-process control and
17 managed entry tests (`gmac137`). The separate CLI-bound Settings
connection journey passed with a private account host and fake Desk
(`gjourney137`). No real passkey or user account was exercised.
The app was linked without opening it. The compiler and symbol reports
place the five native passkey functions in the app and the self probe
in the test. Both use the same Gekko checkout. See `gprod137`,
`gbefore137`, `gdeps134`, `gdep137` and `ginputs137c`. The first
comparison counted a command heading. The next expected a native
framework in the fake journey. Inspection of the linked symbols resolved
both errors. The production source list includes 74 dependency files
with test suffixes and no Noko test sources. The inspected source
checks, test tags, safety (4,053 files) and check modes passed in
`gscan137` and `gsafe137`. Full desktop source custody, distribution
and integration remain open.

## Workflow replies, transfers and the migration ledger

At `49c9831b7` the allocator probe reproduced incomplete success replies.
The same probe on the repair returned an empty reply on all 14 allocation
failures. A failed reply or closed stdout leaves an already committed
mutation in place. Import and export now check cleanup results before
claiming success. Local logs include `wmred138b`, `wmre140`, `wmcmd140b`,
`wtgate138` and `wtop140`. All 12 selected command tests and the directory
walk case passed, along with 164 catalog tests in `wcat140b`. The first
package visibility run used a symlinked source path. The no-follow check
refused it. Using the physical Raven directory and the same executable,
`wmpkg140b` passed the remaining visibility and flag checks.

An additional command wrapper at `a2c15f8e3` hid 50 catalog and 13 local
package inputs and the selector for `cli:workflow package`. Moving the
parser back to the command entry restored all 996 inputs and the original
candidate. Only the input digest changed. The independent projection and
the audit at `d04e7a5cc` agree on every row. All 31 ledger tests passed,
all 2,315 records retain their prior open status, and the safety check
found no issues in 4,053 files. See `wlproj140b`, `wlcheck140`,
`wlconfirm140` and `wsafe140`.

The two existing model simulations each used 1,000 samples, 12 steps
and seed 12345. The 12 witnesses replayed against the consumers and the
eight designated mutations diverged. Both Lean proofs and the axiom
checks for 11 theorems passed. Logs `wfm140`, `wtm140`, `wfl140` and
`wtl140` record the keys and original transcripts. The separate
workflowcli safe search in `wfv140` reached 180 seconds and process
cleanup raised a permission error. It has no verdict. Preserve the
interrupted receipt and do not repeat that search at the same limit.
Transfer verification remains separate. The converter dependency check
in `wconv140` still reaches the GraphQL vendor through the Wrike reader.
No exception was added. Full integration and release remain open.

## Named launch grant preflight

The old CLI reproduced both named-run gaps on 2027-01-01. In `nbase143`
the two explicit local JSON requests exited 2. A relative work directory
and an absent absolute one created two `not_recorded` rows without launching
an agent. The first valid launch then used number 3.

On `5996578dc` the ordinary CLI refused both invalid grants before
reservation, for a user workflow and a visible package workflow. Neither
refusal added a run directory, changed the session listing or started
the fixture. The first valid launch in each fresh home used number 1.
The separate pause driver caught a directory removed **after** preflight.
That late denial correctly kept reservation 1 without a journal. The
following successful launch used number 2. See `ngcli144`, case N,
with builds `ngb144` and `ngd144`. Both used the December nightly in
debug mode and reported duplicate library warnings at link time.

Cases I through L, O and P passed in `nga144` and `ngp144`.
`ngc144` passed the CLI check and safety scan of 4,053 files with
zero findings. `ngm144` passed the check-mode gate. The design and
implementation received independent scoped reviews. These results
cover the preflight change only. Explicit JSON, the complete package
and catalog gates and final integration remain open.

The separate Veil searches for `workflowcli.qnt` and `transfer.qnt`
both timed out with **no verdict** after 180 seconds. The original
records remain interrupted because process cleanup reported EPERM.
`wtimes143` cross-checks the original transcripts `wfv140` and
`wtv140` against their input keys
`bc12319c05e8f6a95d38a847cfae12a56590bc5de0130248e0fa37aa805b5d89`
and `fbc5206eca4f098ea57eba123d5a812a765f6aa4ecb0da2e2340278b746cfeff`.
Neither search was repeated or counted as passed.

## Noko workflow roles on 2027-01-01

The role policy at `887a257d6` passed independent P0/P1 review. The
seven migration bundles now select Claude Opus 5.6 for design review,
design revision and review. The completion slice selects it for both
reviews. This accounts for 23 local nodes. The editor still needs an
independent review. Astra and Sol keep their completion assignments with
both speed modes disabled. Local Riela definitions stay ignored.

The role checker verified both completion bundles, the seven migration
bundles and ten generated jobs. The 30 policy and proof-role tests and the
offline queue checks passed. Of 58 feature tests, 56 passed on the first
attempt. The two CLI tests refused the scratch checkout's physical output
directory under the Mac's external output policy. Those two passed with a
private default config in the same checkout. The shared settings did not
change. Actual independent reviews of the CLI encoder, this policy and
Wrike read-back all recorded provider `claude-code`, model
`claude-opus-5-6` and successful completion. Historical reviewer records
remain unchanged.

## Named runs and explicit JSON

Two independent Opus reviews at `5cfc8ca49` accepted the product
composition and process evidence for this increment. The default reply
stays a run number. Explicit JSON follows the acknowledged terminal
receipt. The same preflight covers direct and alias invocations, user
definitions and installed packages. A launch grant on a flow with no
agents is refused before allocating a number. The previous implementation
spent one number in each of six fresh homes. The same six requests now
leave each tree unchanged and start no child (`nzafter156`).

On Darwin with the December nightly, the ordinary and driver executables
passed CLI cases A through P across `nzmn156` and `nzremain157`, including
reopen races and a child soft descriptor limit of 48. The named JSON
portion of direct-run acceptance passed (`nzdir156`). Case M also passed
its ten native summary invocations before and after the altered Park
observer failed at the required journal projection assertion
(`nzms157`, `nzmm157`, `nzmrestore157`). The catalog suite passed 164
tests. The CLI type check, safety checks, run-defaults source rules and
check-mode controls passed. The summary builds reported four existing
deprecated calls and one large test workspace warning.

This checkpoint leaves the complete run-defaults and direct-run gates,
the independent browser source graph update and the final suite open.
An exploratory Linux type check of runhost failed on the existing
Darwin-only receipt type on both the base and candidate.

## Named dispatch and Darwin test isolation, 2027-01-01

The reviewed tree at 6dafa1a7e uses one retention exit for both the named
alias and the lazy ordinary dispatch. The selector comparison found all
569 commands and 235 literal matches intact. The ledger check passed its
31 tests with 2,315 records still open. The full reconciliation matched
the independently predicted artifact after three digest edits.

The Darwin dependency export excludes tests in production. The five
named-reply cases passed on both sides of the build-tag change. The
source inventory retains the previous 741 ordered test names and adds
five. That count includes conditional tests and is not an execution total.

Combined debug runs passed cases A through P, direct-run acceptance,
the reply-worker cut points and automatic retention. The retention
observations cover both JSON option orders, a closed output pipe, help,
refusal and resume. Type, safety and check-mode controls passed.
The browser launch manifest and full integration suite remain separate
gates.

## Browser source selection and offline operations, 2027-01-01

The reviewed manifest at 78d270ab1 differs from the prior lock by one
source identity, five ordinary CLI paths on both targets, five new edges
and one additional import. Reversing those edits recovers the original
bytes. All fourteen source comparisons, eight gate tests and sixteen
refusal controls passed. On Darwin arm64 the seven linked compiler
reports matched and all 24 selected native tests passed at -o:none.
Other architecture execution and the complete browser gate remain open.

At 68f5fa739, the checked CLI and storage worker passed nine private
offline scenarios. Both named commands returned the same typed object.
The literal stayed text. Reopening from new processes preserved the
sink hash and size. The installed agent without a grant returns denied
before the plan summary. The user workflow gives the launch instructions.
The initial probe expected the user diagnostic for both. The corrected
package-only probe passed, including exactly one permitted launch.
Package deactivation used a private database fixture.

The operation-check task body passed all 12 cases and both row-probe
sanitizers. Its runner used a checkout-local Raven directory and internal
scratch roots. The separate completion journey passed provider replacement
and then stopped at the native authoring driver's obsolete View literal.
No live account, visible desktop or release result is claimed.

## Native interaction checks, 2027-01-01

The authoring driver at d90d7f60d uses the shell's current view. Provider
replacement, both authoring runs, S3, Gather and the interrupted-attempt
journey passed before the Work refresh check stopped that run.

At f69a256bb the Work driver waits for a Topics read after refresh and
checks the presented frame. The stale-action checks passed. Closing a
prompt and immediately requesting Open exposed a second race. At 6e22ee2ce
the driver waits for a presented, ready, closed and idle frame without
a prompt before sending one Open click. The original Python journey
passed with the checked CLI, probe and new driver. The timeout limits and
negative assertions are unchanged. The safety and check-mode checks passed.

The mounted Settings journey passed. The separate Gmail workflow stopped
because stored run help lacked Gmail selectors. These are results from
individual stages. The combined task and final integration suite remain open.

## Stored Gmail selector help, 2027-01-01

At 7d3b2cdf5 the stored run help prints the four lines required by the
existing CLI check, including the Gmail read and draft grants. Only the
help text changed in production. Resume keeps its existing wording.
The offline Gmail workflow passed with 97 subprocess logs. The first
unit test compile exposed an incomplete array initializer. At d109143d1
the corrected test and all 647 runhost tests passed. The runhost CLI
reported 415 checks and the standalone CLI reported 1,179, both with
zero failures. The safety, compile mode and dependency checks for
runhost and cmd/noko passed. Independent review found no P0 or P1
in this change.

These results cover the stored run fix. The remaining importer tests,
formal gates, combined desktop journey and final suite remain open.

## Desktop and Emaki integration, 2027-01-01

On 9eacf33fd the prepared ordinary CLI and storage pair passed the five
offline control suites (35, 20, 4, 8 and 2 cases). The desktop launcher
closed with status zero. All 32 status entries including the final desktop
result reported zero. This covers simulated local peers, job refusals,
instance recovery, topic details and local operations. The separate
delivery custody and installation checks remain open.

At c8588fd96 the Emaki pin advances from 533cc991 to 0d4f3127, including
the published Odin scroll changes at f8a9924a. Its Gekko pin stays at
13ea0182. The launch inventory and its digest changed with the gitlink.
The inventory, task wiring, 14 static source graphs across Darwin arm64
and amd64, eight browser gate controls and the application type check
passed. Independent review found no P0 or P1. The desktop result above
predates this pin. No amd64 execution or complete-suite result is claimed.

## X reader oversized response, 2027-01-01

At 9eacf33fd the ordinary social run passed 52 of 53 cases. The oversized
sample in x-reader-probe reached the eight-second deadline. On the same
reader driver the old peer returned 1 0 Cancelled at 8.0097 and 8.0075
seconds. At 0f13153ea the peer batches writes for that response, preserving
the one-byte HTTP chunks, payload and deadline. Three private loopback
trials returned the required 1 0 Invalid in 0.4445, 0.4331 and 0.4508
seconds. Each trial ran the original probe assertions.

All 76 shared offline controls passed. Both focused ordinary cases,
x-reader-units and x-reader-probe, passed through the social runner.
Replacing the peer alone in a disposable copy made both plan and complete
reject the changed input. Restoring it restored both acceptances.
Independent review found no P0 or P1. These focused results leave unfiltered
social and final integration open. Release mode was not run.

## Flowapi recovery and separate staging observations, 2027-01-01

At 6e4706c40 the recovery fixture keeps the project's Odin outside the
child tool selection. In a physical output directory the shell lookup had
found the private program, while the real nested mise command had used
the installed compiler. The fixture exercises the actual invocation,
a decoy and argument checks. The setting is local to the child.

On the current Raven pin 9fb5bc05a, all four combinations of physical
or linked output and direct or task environment passed four preflight
controls each (acph194 and acln194). All ten recovery tests passed in
52.104 seconds in acrun194. Its external recorder then exited with an
error because it expected the Flowapi stub in six adapter cases. Only
those six were repeated in acl194. All six passed with their logs saved.
acseal195 reconciled the four retained cases with these six, including
42 gate log receipts and 195 checkout inputs. acpost195 checked the
recorder hashes and identified the transient inputs retained by digest
only. Independent review found no open P0 or P1 for this fixture.

With staged Raven ee1d3f79e, the four failing Flowapi cases at a8a268fd2
passed at 2b37ae356. Their positive audit log lines fell from 77 to 21
as spurious recovery attempts stopped (cpr191, cprun193 and cpdelta194).
These are fixture observations. They confer no production proof credit.

Staged diagnostics also remain separate from the current tree.

* The ordinary desktop image replay at b71aef248 consumed 1,107 archived
  traces and 84,620 rows. The manifest retains accepted=false. Current
  formal obligations and operational ownership remain open.
* The Gmail draft fixture at b9543a68d passed its 15 loopback cases. The
  two historical publication replays passed. The crossed draft rejection
  belongs to the created_run evidence. The separate pre-dispatch control
  covers a different condition. The connector stack remains open.
* The Wrike reader audit passed at 5bdb8f546. At ced7f1363, the guarded
  escaped duplicate snapshots passed with 39 and 58 audited declarations
  (wpws195 and wpps195). Both retained the original refusal offsets.
  Full fixture proofs, negative controls and integration remain open.

No pin change, deployment or complete test is claimed here.

## Linked inputs, call ordering and negative controls · 2027-01-01

These results belong to the listed staged revisions. They do not update the
active dependency pins or grant integration credit.

* **Chat.** The paired change at `02db20e31` passed the offline provider,
  input, origin and reply journeys (che199, chi199, cho199 and chr199).
  The disposable probe at `a8a93f99e` ran five denials and one normal
  serve case in chpi203. The direct denial trace shows one selected open
  in each of the five exchanges and no resolution, dial or connection.
  Explicit settings took priority. A rejected open did not fall back.
  The traced command exited 0. Its outer wrapper failed looking for a
  completion file that this driver did not emit. chgrade204 checked the
  original trace separately (SHA-256
  `aa4226e491ee13fee12f783d8660337f3545328f7ce8b8ffb707831a4d8c85e3`).
  Both controls exited 0 but the call order rejected reversed precedence
  in rows 4 and 5 and retry after failure in row 5 (chg1204 and chg2204).
  Both restored the worker bytes. Exclude both probe commits from landing.
* **Browser.** The linked build at `03352b543` was refused by the original
  graph check. Odin exported nine logical TLS paths in each of the webhost
  and webcli test builds and the ordinary CLI on arm64 (stls203).
  The isolated change at `921cc5b79` passed eight controls and all seven
  source graphs per target on those same linked slots (stt205, stg205).
  The unbound check still refused both targets. Reading those three earlier
  exports establishes no amd64 execution or complete browser verdict.
* **Work.** All 36 mutation cases at `276adedb1` were rejected, 22 in
  the refusal group and 14 in the ordinary group. wma198 compared the
  54 recorded differences. The native file limit refusal remains a
  refusal. The positive census still needs a supported environment.
* **Raven.** cft199 exercised just the repaired FIFO tail at `97031e11c`.
  The complete dependency gate remains open. The Wrike proof checkpoint
  is on `integration/wrike-envelope-20270101` at `2a7e3c0a5`. The later
  Readers entry at `7f330fd96` audited 432 declarations and 189 theorems
  (wrd203). The forecast was 431 and 188. Identify the extra declaration
  from the retained modules before accepting the declaration ledger.

## Miko and the two watch models, 2027-01-02

`ea40b0564` advances Miko from `38d7e820f` to `211d5cfd7` and updates
the browser launch inventory and checksum together. The top-level Raven
pin remains `9fb5bc05a`. At that commit, all 36 direct importers and
the CLI passed `odin check` (mikchk216). The offline `test:miko` body
reported zero mismatches across 44 stream partitions, and the external
adapter consumer passed 14 cases (mikdr216).

`65e639b39` includes the watch changes. The directed and seeded
commands select the file that declares each of `driver` and `steer`.
The eight standalone watch tests and `verify:check-modes` passed
(wmikft217). Both reverting the selector and reverting just the seeded
command caused the expected watch assertion to fail at both witness
counts (wmikn218b). The manifest, all 78 inputs, and the seven source
graphs per target matched. Eight browser gate controls passed (mkg218).
These are static graphs for arm64 and amd64. Native results below
are Darwin arm64 only, with the pinned December compiler and mode none.

* The 17 directed Rust traces for `odin/adapter/entry.qnt` passed
  (mkent219, key `398f2269072a17df7b31d66fd3adafe4b117f61989cd8f51744391b48d35e2ad`).
  All 17 trace products matched their receipts (reconcile220b).
* The Codex route fixtures used those traces. All 81 Codex, 14 cliargs,
  154 adapter and 77 aicli tests passed. The offline CLI integration
  check also passed (mkroute220). The ACP package passed 29 tests and
  its consumer exited successfully using the same peer fixture (macp220).
* The full tasks remain open. `verify:packages` stopped at the
  workflowdescription dependency on GraphQL through Wrike (mikst216).
  Keep the other route models, replays, watch and browser gates, the
  ACP cleanup failure cases and final integration checks outstanding.
  The watch tests here ran separately from the complete suite.

### Desktop measurement source snapshot

The two historical Python inputs in `tests/desktop_image_seed_v1` match
the original files at `c6556ba91876ca9a9c5a2d1da9820000d0779b7c` byte
for byte. The measurement loader keeps the original SHA-256 requirements
and restores the previous module bindings. Run
`python -B -m unittest discover -s tests/desktop_image -p test_work_measure_seed.py`
to check this boundary. All 20 tests passed with network access denied,
including changed input rejection. The current source readers and the
dependency paths they inspect have their own verification gates.

### Hako archive path on 2027-01-02

At `d293bbb80`, Noko reads the archive, amalgamation and preparation
record in `vendor/hako/lib`. Hako is at `6ba83548a` with SQLite
`65ceee7c9`. A fresh checkout verified 26 direct and nested pins.

* Before preparation the linker rejected the missing archive. The prepared
  in-memory FTS5, Japanese search and transaction checks passed. With a
  bad archive under the old path the linker still used the current one.
  Removing the current archive then stopped the link. The compiler export
  lists only source and load files, so the linker command is the archive
  evidence (`dphneg231.log`, `dphod231.log`, `dphbad231.log`).
* The first CLI attempt lacked TLS because the launcher passed the TLS
  task as an argument to the SQLite producer. Running TLS preparation
  separately resolved that error. The CLI passed `odin/catalog/check_link.py`
  and the ordinary artifact gate, including the stamp and retired-path
  controls (`dphcli231b.log`). Release consumers remain open.
* Type checks covered 46 changed packages (`dpk232.log` and
  `dphod231.log`). The safety gate and all 113 desktop input and native
  launch control tests passed (`dphsafe231.log` and `dphpy231.log`).
  With 12 test threads, three delivery tests failed on child status,
  process descriptor counts and allocation refusal during concurrent work.
  The single-thread configuration used by the desktop proof runner passed
  all 106 delivery and three SQLite file tests (`dphod231b.log`).
  The parallel failures remain recorded.

This checkpoint covers the path transition. Package runtime coverage,
installed binaries, the HTTP transition, browser identity regeneration,
replay, formal checks and final integration are still separate obligations.

### HTTP client and prepared TLS inputs

The integration branch at `0232d4cf7` uses published HTTP commit
`8942a15b607851ffa95b7d723026b21e57a843a8`. Its nested Raven is
`40265ee9`. The Noko Raven pin is unchanged. Independent review covered
the atomic path and manifest update (`review-http-activation.json`).

For an existing checkout, stop users of the old HTTP build directory
before updating the submodule. In `vendor/odin-http-client`, compare the
old `.raven` and `_apalache-out` links with `raven home`. If they are
Raven's managed links, run `raven builds unlink` there. Keep the output
directory. Leave an unfamiliar file or directory alone and resolve its
ownership first. From Noko, run `mise run build:http-tls` to populate
`vendor/odin-http-client/odin/tls`. Inspect the exact file set as well as
the hashes. The producer does not remove extra files.

* Clean recursive HTTP retrieval from GitHub confirmed both pins
  (`remote235.log`). The local checkout had 26 clean submodule paths
  (`htcl234.log`). Missing SQLite and TLS inputs both caused compilation
  failures. The first wrapper expected an absolute path for TLS. The
  saved diagnostic names the relative import `../tls` in `tls_gate.odin`
  (`htneg234.log`, `htn234.log`).
* The nine TLS outputs matched the old hashes. With both placements
  present, the compiler used the new inputs and the wire tests passed.
  With only poisoned retired files, the build failed (`htbuild234.log`,
  `htbad235.log`). The dependency's TLS close, cache, loopback,
  allocation and consumer checks passed (`httl236.log`).
* The linked CLI and ordinary artifact controls, 107 desktop delivery
  tests, 116 Python checks, safety, mode and dynamic fanout boundary
  checks passed (`htcli234.log`, `htod234.log`, `htpy234.log`,
  `htsafe234.log`, `htfan234.log`).

Two existing gates remain open. The review persistence closure still
reaches GraphQL through Wrike from runstate (`htbounds234.log`). All
eight transport units passed, then the current seven-test completion
check refused the result (`htunit236.log`). Keep that failure until the
sized release changes and their count controls land together. The remaining
six auth tests, cancellation watcher and 40 HTTP turn tests passed separately
(`htunit236b.log`). Final package and behavior tests, browser identity
regeneration after the remaining pins, formal verification, mutation
controls, replays, release checks and the complete integration test remain
open.

## Three independent library pins on 2027-01-02

| Noko commit | Library | Library commit | Change from the prior pin |
| --- | --- | --- | --- |
| `5f8890567` | Miko | `0dfe6960` | Quint version and nested Raven |
| `bc25823ad` | Hako | `33d04b00` | Quint version and nested Raven |
| `663555aff` | Neko | `ca639a71` | Twelve upstream commits including a comment in the Odin renderer |

The published sources were fetched recursively in `remote236.log`.
At `663555aff`, `ffcl238.log` accounts for all 26 nested and direct
pins. The top-level Raven remains `9fb5bc05a`. The new checkout passed
Raven bootstrap, SQLite source and archive checks and a byte comparison
of nine prepared TLS files (`ffprep238.log`, `ffboot238.log`,
`ffbuild238.log`).

The adapter passed type checking. The offline Miko process test and 44
stream partitions had no mismatch. The consumer passed 14 cases
(`ffmt238.log`). All 22 TUI unit tests and the native terminal session
passed, including resize, scroll, refresh, both exits and unchanged status
(`fftu238.log`). The linker warned about duplicate libraries.

These focused runs leave the full adapter suite, package boundary checks,
formal obligations, platform tests and final integration open.

## GraphQL and Emaki on 2027-01-02

The two pins at `80b0611df` and their nested dependencies were fetched
from the published branches. The clean checkout matched all 26 gitlinks
(`remote240.log`, `qemcl240.log`). The top-level Raven stayed at
`9fb5bc05a`. The initial shallow checkout lacked the old GraphQL commit.
Full-history mirrors confirmed both pins and the same `graphql/` tree
`6d0b4b7fc` at both revisions (`qemst241.log`, `qemst241b.log`).

| Dependency | Pin | Consumer evidence |
| --- | --- | --- |
| odin-graphql | `cea88b7a` | 34 tests across seven native packages passed in `qemql241.log` |
| Emaki | `24c68221` | 20 shell, 23 runs-screen and 6 app command tests passed in `qemapp241.log` |

Emaki brings in Gekko `c6714c1b`. The shell source check covered 159
files. The other source checks passed 39 and 104 cases. The separate
FlowAPI run exited 0 after 60 successful tests in checked mode with
fatal bad-memory tracking. Its log omitted the command. The coordinator
recorded the invocation and exit from the running session separately
in `qemflow242.receipt`. The SHA-256 of `qemflow242.log` is
`e063ecc135a48fe373db001903d1a3d686c708e4fbb2baa76fae9f00a55427db`.

These observations cover local consumers. The Emaki selection issue,
full package checks, formal evidence, platform runs and final integration
are still open.

## Rich lasso in Emaki on 2027-01-02

Noko `0b66e775e` advances Emaki from `24c68221` to `ec115f22`.
The new Emaki code aligns Rich hit boxes with the painted text and
keeps a selection live after wheel input that leaves the published
pixel position unchanged. The first diagnostic exposed an overlapping
ink sample. The paired readback now isolates the punctuation. A second
fixture had two panes of one kind, which the workspace rejects. The
working test uses Code, Rich and Document.

* At `a398f441`, all 12 control strokes used the original ink boxes
  at 1x and 2x. Removing just the inset selected the following sentence
  at the first stop (`emoi246.log`, `emneg246b.log`, `emiseal246.log`).
* At `ec115f22`, all four workspace tests passed. The selection held
  for seven small wheel steps at 1x and three at 2x. With the old scroll
  expression, both the frame and text checks failed at the first step
  at each scale, after the input had been accepted without painting
  (`emff249.log`, `emfneg249b.log`, `emfseal249b.log`). The first
  control failed to compile and supplied no runtime evidence.
* Host tests (165), consumers (95) and the selected editor test passed
  at `374443b6`. The next change touched only the workspace test
  fixture. Safety, package boundaries and check planning passed on
  the final pin (`emfsafe249.log`).

Noko uses the unchanged list navigation code and Gekko through Emaki.
The two modified production files are in Emaki's workspace host.
The earlier 49 Noko tests and shell source checks at `80b0611df` still
cover these consumers. No new Noko test run is claimed for this pin.
The private checkout contained 26 verified submodule entries
(`emimpact250c.log`, `verlinks250.log`).

A painted media-box case remains untested. The browser launch manifest
still needs the final dependency set. Formal comparison, platform and
release checks and the complete integration test remain open.

## EPUB reader on 2027-01-02

At Noko `07fed8a824c0e6bed60d82913e160a763fd902ee`, the EPUB gitlink,
the pin in tests/anydoc/check.py and the reader documentation agree on
`ebb1c48d429057a24e01fb305e3c107126a36e9c`. The adapter keeps strict
reading. The shared pin check passed on a clean recursive checkout.
It rejected an incorrect URL, a regular file in the index, the earlier
index pin, a mismatched checkout, local dirt and both tracked and
untracked changes in the reader's Raven submodule. It passed again
after restoration.

On Darwin with Odin dev-2026-12-nightly 709b1cf and checked mode, the
adapter, document CLI and connector host passed vetting and 13, 24 and
44 tests respectively. The focused Anydoc run passed all four dependency
checks, the vector checks and the real file consumers. It caught the
permission and early access faults, changed golden output, private
parser and metadata access, and an invalid mode. The public example
still checked. Independent review found no P0 or P1 in this pin change.

This checkpoint leaves the complete Anydoc and document operator gates,
upstream formal evidence comparisons, the separate PDF lifecycle change
and final integrated test open. The exhaustive upstream demand search
has no verdict. Regenerate the browser launch manifest after the final
dependency changes.

## HTTP cancellation and typed adapter inputs

The integration branch uses HTTP client `c0579354d3db0e3a3a90b1030d4e0f2673722606`.
The pin and its four vendor digests landed together in `248a56d31`.
The separate repair `eb8c95938` updates the three transport inputs
and host template changed in `d7d13b7bb` and `e7a4fbc92`. Regeneration
matched the reviewed bytes with the original cases and resolver span.

Checks and tests passed for httpturns (40), connectors/transport (8)
and providertransport (173). The 24 selected boundary, dependency,
launch and consumer steps passed. The local TLS fixture passed its
self-check. The adapter first refused the stale dialer digest, then
passed the original 24 cases at `-o:none` after the repair. Private
copies rejected 18 source and digest changes. The comparison against
the reviewed manifest also rejected six malformed outputs. Independent
review found no P0 or P1 in these two changes.

The nine additional typed TLS cases still need registration and execution.
The full transport gate, remaining HTTP consumers, formal checks and
replays, release mode, browser launch refresh and final integrated suite
remain open.

## Typed TLS registration

Commit `d659ef995` registered the nine existing decisions, extractions
and TypeSafe cases after the original 24. The exact 33-case matrix
passed with `-o:none`. Each successful stream used its configured SNI,
Host and origin. Wrong names and unknown authorities stopped at the TLS
handshake with no application write. Removing a case or its design entry
failed the table check. Swapping the decisions and extractions origins
in either direction stopped the host at the typed target check.

Independent review found no P0 or P1 in this registration. The full
provider transport gate, the other HTTP consumers and formal obligations,
the two-mode 66-case release check and final integration stay open.

## Soko pin and desktop approval data

The Soko pin in `ae0182851` is `bdf5564c83d254c8b08849526b59288dcd7d8454`.
The storage build, delivery and image readers, launcher, exporter and
live approval records use the same revision. An independent derivation
reproduced the old payloads and matched all 29 updated wire constants.
The version 1 measurement seed and historical records are unchanged.

The strict checks for delivery, native image and the storage worker
passed. The local results include 107 delivery tests, 304 native image
tests, 30 storage worker tests, 36 reader and seed tests, 26 exporter
tests, ten matching signed requests to the local S3 fixture and the
safety check. The four assertions in `8feb8f1c4` change only the Soko
revision after a positive control. Build input, release source, approval
request and Python reader each refused the old revision. The two Odin
packages, 16 current reader tests and safety passed with those assertions.

The two changes were tested on the preceding HTTP checkpoint. The only
differences from this parent are the separate typed TLS registration
and observations. Independent review of the joined source found no P0
or P1 from this adoption.

The package check still rejects the Wrike reader's transitive GraphQL
dependency through flowplan in workflowdescription. Storage CLI and
release worker checks, desktop and services completion, the browser
manifest refresh, upstream formal and release gates and final integration
remain open.

## Inbox routing and local journeys

At `d1594988c`, the same unoptimized CLI and storage worker passed
the 80 completion controls (`ncctrl263.log`) and the social, services,
desktop and productivity launches (`ncsocial264.log`, `ncservices264.log`,
`ncdesk267.log` and `ncprod267.log`). Each launch reached its terminal
receipt. A private output directory passed the owner check after the
external volume failed preflight. The executable hashes did not change.
Delivery remains outstanding.

The journey suite passed, including the 97 stored Gmail subprocess logs
(`ncjourney268.log`). Its test sources still emit 18 reference lifetime,
two large stack and four deprecation warnings. The local Soko suite
passed all 29 cases (`ncsoko268.log`). This covers the check worker only.

The Inbox route now requires `verify:inboxproof` and records the automatic
`odin/cmd/noko` owner. Seven route and 21 synthetic transcript tests
passed at `6dabbeb5a` (`ibtest268.log`, `ibsynth268.log`). The literal
bootstrap check passed at `f3e977388` (`ibboot269.log`). Independent
review accepted this wiring. The local record `nceval269.json` binds
revisions, exits and logs under SHA-256
`7339b696f99b3f20f4b345b35692de8a6b8434cdbd61ec454e3cde3f62e09ea1`.

The Wrike package boundary still blocks the real Inbox gate. The actual
listing, separate Inbox negative controls, browser preparation, remaining
formal work, native delivery, release gates and final suite remain open.

## Desktop image replay preparation

The join at `bb894b49a` preserves the reviewed image sources from
`faf5119d7` byte for byte. The inventory includes 1,107 lengths and
84,620 rows. The local record `imgt268.log` binds 45 passing synthetic
tests with SHA-256
`6d6c17794382b72c5c86649d8ec187868b1a65a4abbcefb7c16a819735cc80a9`.

The plan, journal and 21 probes are preparation. The full entry still
refuses. Closed schemas, corpus comparison, aliases, real build and test
rosters, mutations, approvals and execution remain open.

## Test fixture ownership and Runstore paths

At `b29ef5c83`, the six strict package checks and the safety check passed.
The ordinary package results were 20 appshell, 18 appservice, 35 flows,
295 runstore, 30 webhost and 647 runhost tests. The 24 warning sites from
the original journeys and the 17 additional flow fixture sites no longer
reported the warnings. A separate LLVM size warning remains in
`runhost/flowproof_darwin_test.odin` at the large case initializer.

The thread sanitizer exposed an unterminated temporary path. The prefix
`multi` left no space in 18 bytes for the trailing zero after
`.raven/multiXXXXXX`. The fixture at `d84efd151` reserves the terminator
and refuses oversize prefixes before it starts filesystem work. All 295
Runstore tests then passed in ordinary, address and thread modes. The
strict check and safety passed again. Across the five packages that use
borrowed or manually managed test fixtures, both sanitizers passed 398
tests each. Independent review accepted the source and the run records.

The local logs are `nwchk272`, `nwsafe272`, `nwtest272`, `nwrunh272`,
`nwts273`, `nwas274`, `nwas275`, `nwfchk275`, `nwfmain275`, `nwfts275`
and `nwfas275` with the .log suffix. They retain the first failure.
The address checks used private source copies with the Darwin version
marker described in the safety guide or the existing shared test marker.
The first link failure and incomplete fixture copies have no test credit.

Separately, `ncops270.log` at `d1594988c` covers all 12 ordinary offline
operation cases including PTY, loopback and offscreen pixels, plus both
row probe sanitizers. This was the task body with prepared binaries.
The prerequisite package, delivery, release and integration gates remain
open.

## Browser launch baseline before the Raven update

At `08109ebd2` the current Raven remains `9fb5bc05`. The launch manifest
now records ten current gitlinks, the two prepared library directories,
the Inbox task and source changes and the current Odin dependency graphs.
Only the raw manifest digest changed in the gate. Independent review
accepted the baseline for the separate Raven comparison.

The local inventory includes 3,395 files. Three data files loaded by name
were added to the inventory before confirming the last six exports.
The verified compiler reports cover all seven entries on both Darwin
architectures. The Intel test links that needed SQLite used a supplemental
x86_64 archive from the same amalgamation and flags. The earlier link
failure remains in the record. Object exports do not show application
execution. All eight browser gate controls passed and reversing the
reviewed changes recovered both original files exactly.

* `bracc281.log` has SHA-256
  `c439aea85872cc01380af44aae123fe3cbdcc26796fcaba7813bbacde5cfdee6`.
* `bratest283.log` has SHA-256
  `349c666e46bfd24e553c05469e77e88a7dc3c958b4be3a5c2252ea62694cee96`.

The older account-binding search without a verdict remains open. This
inventory gives no credit for the launch gate, authenticated browser
operations, a new Raven revision or the final suite.

### Desktop image replay preparation

The reviewed staging and aggregate checks are present through ca5c5097f.
The integration comparison in aj309 found no changes to the tested image
replay tree or its archive and scheduling inputs. The synthetic cases
passed in both modes, 136 in each (imsttest298). No image build was
requested by this comparison.

The archived imex189 and imlink190 observations show 82 object files in
each build. Their generated names and order differ. A comparison between
builds cannot establish which objects the linker actually consumed. Keep
launch disabled until the per-build link evidence, complete inputs,
receipt review and owner checks are in place. None of the synthetic
results counts as an image replay, live launch or release result.

## Desktop image link observations

The capture scaffolding at 71237d253 passed 145 tests in each mode.
The filesystem lookup changes at 3f846d797 passed 156 in each mode.
These were synthetic observations. The real collector still refuses to
launch. Before capture, check files below home and tmp, bound alias
expansion and finish the reviewed trace reader and object correspondence.
Image admission, delivery and final integration remain open.

## Desktop image lookup and dependency reader

The private home and temporary directory inventories and the 32-hop
limit at 330d03841 passed 161 tests in each policy. At 3b3d07421 the
focused collector tests passed 33 cases per policy. They include each
proper prefix and each byte position of the retained 55,997-byte
dependency stream. This result applies only to the reviewed sample.
The load and command readers, integrated comparison and real capture
remain outstanding. The collector still refuses to launch.

## Staged Raven update at 4d3902b17

The separate integration branch holds the reviewed pin for Raven
9c689bf12b316b184138447ec91661d797d20ef4 on main. The active migration
branch remains on the control version during the comparison. The local
Quint 0.35.1 installation used for this candidate reported ready, with
the existing installation and configuration left in place. Both paths
to the candidate Raven executable had SHA-256
891c581a2774a74fd99aaceb7cfaf5e8fb9f61b47f8323815515274e6269b76c.

At 71293b6c3, the compiler export matched 216 embedded inputs including
six entries supplied through directories. The 143 formal harness tests,
23 Inbox checks and five native completion prerequisites (81 tests)
passed. The configured repository inventory still failed. Five other
bootstrap checks passed. The list reported 1,154 parts and four unresolved
entries, for saved Desk handoff, ordinary desktop image, Task and Watch.
They need working owners before registration. The listing confers no
model or replay credit.

The two-file update at 4d3902b17 reverses to the reviewed browser baseline.
We checked all 3,395 file identities and all 14 retained compiler exports
against the candidate on both Darwin architectures. The changed gitlink
and two Python source records leave the exported source graphs unchanged.
All eight browser gate unit tests passed. Actual linked launch, formal
verdict comparisons, independent helper observations, replay ownership,
safety, package checks and the final integrated suite remain open.

Coordinator records include estage290, expc291, etrtest288, epct291,
eboot292, breag290, breac294 and bret295. The manifest comparison record
has SHA-256 db0719ab12745191613d1a3c5b04dc0870583e05792754f4661f83b618c14334.
The pre-existing timeouts and interrupted searches stay recorded.

### Saved replays and observation readers on the Raven candidate

The Desk preflight ran nine native processes on the candidate. Eight
returned success. The serial ceiling example returned the expected exit
code 1 at step 1 on `offer.publish.requested_serial`. This covers the saved
handoff cases only. The archive inventory covers 214 traces and 2,569 rows.
It gives no result for an unexecuted row.

The Task preflight validates emission before replay. The Watch inventory
includes 161 directed cases with 19 Take cases. The two native observation
readers validate identity and content separately. Unit tests passed for
Desk (28), Task (26), Watch (14) and the readers (13 and 8). The first Task
fixture run failed on generated indentation. The replacement fixture passed.
The integrated files match the individually reviewed trees in full.

The coordinator retained edut302, eds303, etpt305, etpt306, ewut301,
ehtest290, ehct292 and ej307. All four unresolved routes remain open.
These results do not certify overlap replay, private transport, live
helpers, release behavior, formal equivalence or final integration.

## Desk overlap preflight on the Raven integration branch

The witness runner at 59a893784 passed 36 local tests. Its seven process
observations retain the expected Reserve versus Stale differences at steps 3
and 12 and the successful predecessors. The extended runner at 4a6c070c0
passed 43 tests. Both recovered 61-row generations stop at step 12 with the
same difference on this branch. The current evidence does not reconstruct
a lost historical native log. See the overlap counterexample and the results
ledger at e54242c12 for the distinction between 58,013 complete comparisons,
56 failures and 2,931 unexecuted rows. The discrepancy remains open.
The integration test and acceptance are pending.

## Integration of the published Noko build rules and Raven main

The integration candidate at 1821e1633 contains Noko migration/odin
742702113, Raven main 9c689bf12 and the published odin-pdf 23e509034.
It incorporates both previous integration tips 233b74357 and 553af1f15.
The Miko pin stays at 0dfe69603. No private PDF lifecycle or Miko change
is part of this checkpoint. The previous control and its evidence remain
available for comparisons. Moving the integration reference records source
progress only and does not decide any outstanding proof.

In the main local checkout, the ordinary Raven bootstrap took 3.07 seconds.
A warm validation with building disabled checked the receipt for 210 inputs
in 149.4 ms. Neither executable nor the receipt changed during that check.
Both installed copies had SHA-256
31d7b50b243aaaaad68d0ea418e2b5726499a228a3836c294976ad69d14c73ed.
The existing output path stayed in place and the configured shared Veil
reported ready. See ucboot476 and ucwarm480.

The 172 formal harness tests at c03596fc2 passed. These exercise the
evidence reader and writer and grant no new proof verdict. After the
Origin test change at 64a699df4, all 52 Origin tests passed and its
one mode finding cleared in the file scan. The first sparse checkout
lacked the parallel test helper. Restoring that input allowed discovery.
See ucft450, ucom488, ucom489 and ucsrc497.

The browser baseline matches 3,395 inputs, twelve retained compiler
exports and two updated exports for the CLI. Eight browser checks and
eight frozen listing tests passed. The built CLI matched five retained
responses and the eight social service families. The adoption check
covered 58 archive imports, nine lock entries and four refusal controls.
Its 13 tests passed. The safety check found no issues in 4,084 files
and passed six Python and seven Odin tests. See ucac443, ucbt449, ucps463,
ucpt464, uccli445, ucfrozen472, ucvend471 and ucsafety478.

The initial tree scan reported 72 mode findings. The other findings
involve Desk, Task, Watch and desktop image. Their mode
repairs, replay admission and a complete scan are pending. Package
boundaries including the Wrike reader, native observations, old and new
formal verdict comparisons, offline acceptance and the final integrated
test also remain open. Release approval remains pending.

## Build policy and replay preflights at afdf4c682

The integrated mode check went from 72 findings to zero. The updated
tree had all 1,195 files in the scanner inventory on disk. The scanner
covered 1,598 compile commands, with the same 34 exemptions. All 16 helper
contract cases and 32 negative controls passed. The policy and scanner
sources stayed unchanged. Supplied labels describe existing records and
synthetic fixtures. Preflights that can launch a build check the current
policy. The coordinator exercised the five Desk preflights and two image
entry points with the policy unset, empty, invalid and set to release,
stopping at the first input and observing no child. An invalid policy
also stopped the image plan check with exit 2.

Desk passed 63 tests and Task passed 27. Watch first passed 16 tests with
one error due to a missing runhost fixture in the sparse checkout. After
restoring the sources the remaining test passed. The four runhost inputs
matched their committed blobs. All four retired-path occurrences across
the three suites retained their surrounding source text. The Watch
occurrence moved two lines. The three updated file digests and locations
passed all 13 adoption tests and the four rejection controls.

Desktop image passed 178 tests in 283 seconds, including separate
default and release owner cases. Six modules also passed 153 tests under
the release setting in separate Python processes. The owner module
explicitly sets its own policy for each case, so its already observed
results apply. Cold imports resolved the local helper. The schema accepted
both valid mode lists and refused seven malformed lists in each of three
environments. Check logs are ucmode512, ucfiles518, ucp2a513, ucwin501,
ucvend512, ucdm489, uctm491, ucwm494, ucwm495, ucim491, ucim503 and ucic504.

The unchanged connector Host package passed type checking and all 50
native tests in ordinary mode with memory tracking and faults enabled.
The type check waited 698 seconds for capacity while other projects were
running. The tests themselves took 3.74 seconds (uchc483 and ucht509).
This evidence covers the preflights and package tests. It leaves the
Desk counterexample, replay ownership, dependency boundaries, native
observations, formal comparisons and the final integrated run open.

## Native repair staging at `155646bd6` on 2027-01-02

For a Topics reader part, Busy, Busy, Failed, Busy now gives counts
1, 2, 0, 1. In the registered shortcut hook, physical Q resolving to
`x` reaches the screen without setting quit intent.

On the instance read paths, `read_image` closes each acquired image
descriptor once before returning bytes or retrying an unlinked image.
Only a successful close permits that retry, with 16 attempts and `.Busy`
on exhaustion. A close failure alone returns `.IO`, frees unpublished
bytes and stops reopening. `view_fill` closes its acquired root once and
checks the result before returning success, even when the image is absent.
`read_view` releases a failed view. Earlier errors take precedence at
both close boundaries.

- Before joining, `tbold548.log` ran `a459fee29`'s `parts_read_on_change`
  against `170f252e7` and exited 1 as expected by the control. After Failed,
  the counter was 2 where the test expected 0. `tbunit546.log` passed 32
  Topics tests at `a459fee29`. `icunit548.log` passed 27 instances package
  tests at `136c654e6`, including the close cases in
  `a_view_is_one_coherent_image`. Both suites exited 0.
- `keyunit549.log` at `92918b91d` passed 20 appshell tests with exit 0.
  The driver check exited 1 on the modifier bit-set cast. After the
  driver-only byte transmute at `2b5bec22f`, `keydrv550.log` records check
  and build exits of 0 and PASS for 18 main-thread windowless hook cases.
  Live layout and full shell acceptance remain open.
- At `155646bd6`, `consumer552.log` records a successful `noko-app` check
  and 163 screen tests across Instances (27), Operations (17), Runs (23),
  Flows (35), Timeline (29) and Topics (32). The Topics suite repeats the
  earlier 32, leaving 131 additional screen tests. `host554.log` records
  61 tests across `noko-app` (6), Settings (23), desktopjobs (26) and
  selected `noko` CLI instance tests (6). `web554.log` records 61 across
  webgraphql (1), webhost (30) and webcli (30). All groups exited 0.
  The joined logs cover 285 package tests. Adding the separate instances
  package (27) and appshell (20) results gives 332 distinct package tests
  across revisions, with the 18 driver cases counted separately.
- At `155646bd6`, `safety552.log` records PASS with zero findings and
  seven Odin example tests. `modes552.log` records PASS for check modes.

Package boundaries, the complete Topics, shell and instance gates,
downstream acceptance, formal verdicts, production replays, fault controls
and the final integrated run remain open.

## Native staging through `752c14ce6` on 2027-01-02

These four staging checkpoints retain the revisions that supplied each
observation.

- At `993cbec53`, search checks the staged head's identity and bytes after
  the last callback and before rename. With the `155646bd6` writer, two
  edits and an identical replacement escaped detection in one test (exit 1,
  `idxold571.log`). At `d3ea4719b` all three were refused. Eight index, 48
  searchcli and 36 knowledgecli tests passed (`idxunit571.log`,
  `idxusers572.log`).
- The same checkpoint includes `768f2b687`. PDF help grew from 9 to 20
  verbs. Attachment and image extraction require an existing private
  absolute directory, split creates a directory and other writers create a
  file. Six source checks, 9 guide tests, 102 PDF tests and 5 CLI routing
  tests passed (`pdfsrc566.log`, `pdfunit566.log`, `pdfdispatch566.log`).
  Executable help covered 349 checks across commands and 23 controls ran
  separately (`cli568.log`, `pdfcontrols569.log`).
- At `858d6812e`, Settings applies the same Connections guard on draw and
  click. The `f4b4eaa6b` journey exposed entry during a queued Dark write on
  `155646bd6` (exit 1, `setold573.log`). The run on `f4b4eaa6b` timed out
  waiting for a phase (exit 1, `setjourney573.log`). Its cause remains
  unknown. With diagnostics added and waits unchanged at `7dabb414b`, the
  isolated journey passed once, alongside 23 ordinary Settings and 6 app
  tests (`setjourney581.log`, `setunit581.log`).
- In the cache fixture, `155646bd6` and `5d903c78c` read 7 where the DELETE
  database held 9. Two directory checks also used populated link counts
  after cleanup (`cachecompare589.log`). The repair checks ownership before
  cleanup and refuses a nonempty WAL beside a non-WAL header after private
  inspection and before live writes. At `c5851065f`, fault cases preserved
  the files and separate readbacks recovered 9 and 7. The ordinary consumer,
  31 importer tests and cache CLI passed (`cachecli607.log`,
  `cacheusers609.log`).
- At `62fc103f6`, the offline desktop image reader covers both historical
  command vectors and their five and ten diagnostic lines. At `8dac656ed`,
  retained bytes matched and 460 dependency records joined to 411 loads
  (`deskraw609a.log`). After synthetic child harness and truncation
  assertion repairs, `fcad77168` covered the same 197 Python tests under
  each policy, including 61 link tests. Default ran 75 and reused 122.
  Release policy ran all 197 afresh (`desk612off.log`, `desk613on.log`).
  Capture, image admission and native delivery remain open.
- At `752c14ce6`, account Status allocates and wipes 4 KiB of scratch. Six
  other routes retain 16 MiB. The `993cbec53` control requested 16 MiB (exit
  1, `memold614.log`). At `2a4ca8607`, 34 webhost, 33 webcli, 35 Flows and
  23 earlier Settings tests passed. Four of 39 selected web command tests
  failed during fixture setup in an empty working directory (exit 1,
  `memtest614.log`).
- With private fixture directories at `a95cf52c2`, all 39 passed, including
  the four repeated cases. Ten ran again with faults enabled. Four invalid
  parents gave the expected exit 1. Concurrent cleanup preserved sibling
  files (`web630ord.log`, `web630fault.log`). Browser comparison covered
  selected pins only (`membrowser615.log`). The joined CLI type check exited
  0 (`ck640.log`).

Remaining CLI fixtures, browser inventory and launch, package boundaries,
offline acceptance and final integration remain open. Raven work is on hold,
including proof and model comparisons and production replays.

## 2027-01-02 — Google reader access on Darwin

One manual run used a CLI built from combined staging sources matching
`27a3e9a9d` plus the display-only sign-in wording change in `3c71dfd6c`. One
consent and five reads exited 0 (`live730.log`). Gmail profile, Calendar list,
Drive about and files list, and Sheets spreadsheet metadata returned JSON
objects with the expected fields. The Sheets result matched the spreadsheet
selected from a one-item Drive page. No remote data changed. No mail bodies or
cell contents were read.

With the same binary, one explicit refresh exited 0 and advanced expiry while
the profile stayed ready with the same four reader grants (`live731.log`). The
first post-refresh assertion incorrectly expected a flat Gmail profile. The
repeated profile read exited 0. The corrected assertion found integer totals
and a history field under `data` in the successful response, consistent with
the existing envelope contract. The initial mismatch was in the assertion.

This manual observation establishes no write, Cloud service, saved workflow,
recovery, revoke, failure-path, browser-wide or long-term refresh coverage.
Operator parity, full integration and release acceptance remain open.

## D48–D59 local CLI observations at `5e2e7b280`

These logs record bounded local native CLI observations on the same reused
CLI and storage binary pair. The reuse supplies no fresh build provenance.
D48–D56 used selected test functions and supplemental private checks.
For D49–D56 the short `gql` commands ran directly, with `graphql` as a
separate control.

- D48 (`d48run792.log`) called `reads` and `paging`. A supplemental
  `workflow versions` read before 3 with limit 1 returned only noncurrent
  2 in JSON and matching pretty text. The sampled catalog stayed stable.
  Before 1 was empty. A separate 102-version history gave 100 by default
  and 51, 50 before 52 with limit 2.
- D49, D50, D52 (`d49run793.log`) covered help and file/runtime schema.
  Each prefix and each of `document` and `execute` exercised four source
  forms, 27 file cases, usage and resolver refusals. The blank-bot mutation
  returned `UNKNOWN_FIELD`. Run 7 had already succeeded when status was
  read. No parked run was sampled. The 510 helper checks exclude private
  assertions. Detailed file boundary probes used `graphql execute`.
- D51, D53, D56 (`d51run794.log`) sampled `inspect-session`, `session`
  and `workflow-session` in default, JSON, JSONL and text modes. Five
  fixtures and 13 refusal groups each covered 24 combinations. The
  private harness failed when default `graphql session` on copied
  family 8 returned `SESSION_STORE_ERROR`. It stopped before damaging
  that family or completing the original privacy scan. The cause of
  the copied-family refusal remains unknown.
  In `d51run795.log` each of six fresh families was read successfully
  before removing, linking or truncating its binding or receipt. Each
  refusal covered 24 combinations with unchanged trees, as did missing
  run 99 and missing root. Only this continuation recorded 439 helper
  assertions and 199 snapshot samples.
- D54, D55 (`d54run796.log`) used one synthetic provider launch for
  monitored run 9. After success, `session-health` and `session-progress`
  agreed on stable fields with ages checked in time windows. The 323
  helper checks included JSON, text and monitor refusals. Inline family 8
  was sampled for progress refusal only. No live provider was involved.
- D57 (`d57run788.log`) ran the native agenthook check program, exit 0
  across 11 groups. One redacted `hook gemini` receipt stayed unchanged
  after malformed input, duplicate dry-run and disabled recording.
- D58 (`d58native789.log`) and D59 (`d59native789.log`) ran the native
  model_list and providers check programs. Both exited 0 with zero failures
  in 1,900 and 2,174 checks respectively. They covered first-match
  `model show` and guarded provider writes, including reopening a committed
  removal after output failure and refusing a stale retry. No CLI `save`
  verb was exercised. Both private wrappers exited 1. The log-only
  recheck (`d58790log.log`) attributed the failures to expectations for
  the unresolved CLI path and for output without the extra reopen result
  line. Neither program ran again.

The private harnesses provide observational evidence only. These observations
decide or waive no full native, historical-equivalence, Raven-dependent
formal, release or integration gate, and no individual D48–D59 migration
or ledger disposition.

## D51, D53, D56 — copied family 8

The private harness in `d51run794` expected a completed read immediately
after copying family 8. That expectation was wrong. A family records its
store directory’s device and inode. A copy with a different inode must
be refused (`docs/migration/noko-child-reservation.md:60-64`,
`odin/runhost/family_darwin.odin:898-908`). The original read succeeded.
The copy returned `SESSION_STORE_ERROR` before damage or the final privacy
scan. The harness still failed. That error alone cannot identify which
check fired then. The six fresh `d51run795` cases remain separate.

`fam855.log` records 240 fresh CLI reads across six spellings and four
output modes. Family 8 completed in the original directory, after a rename
and after restoration. Its same-device copy had matching contents and
modes but a different inode. It returned `SESSION_STORE_ERROR` both beside
the original and at the original path (exit 1, empty stderr). Singleton 7
completed in all five positions. The sampled trees were unchanged across
each batch. This CLI observation leaves all gates and dispositions unchanged.

`bpair850.log` records the CLI build at
`629fb0f175b018dcd7bfc909835dc6d10e234034` with the existing storage worker.
The observation used that pair at
`1b704f941a75413f9a0e3e7edcdc67bc2c78fa08`, which changed only one
unrelated report cell (`docs/migration/noko-p3-ledger-discrepancies.md:99`).
