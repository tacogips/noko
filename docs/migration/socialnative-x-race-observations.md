# One X approval, two native applies

Design only against `99b65f58` (production `bc8c7e7e`). Pending independent
review. This adjudicates only the unrestricted race hold in
[Same approval and Minimum further evidence](socialnative-x-observation-resolution.md#same-approval-in-two-processes).
Until accepted and demonstrated, the hold stays open.

## Which claim governs

Use the independently reviewed delivery contract in [socialnative](socialnative.md)
24–43, 156–158, [X completion](xcompletion.md) 514–609, 730–746, 826–870
and the [execution amendment](socialnative-x-execution.md#expiration-before-consumption).
One claimed submission at most, uncertainty preserved, no loser send,
current authority on reopen and matched durable evidence for success.
The earlier native regression at `93671a12`, X
`execution_regression_darwin_test.odin` 60–69 and
`execution_tls_darwin_test.odin` 190–227, requires synchronous +299
Before_Consume reentry to return 1 Unknown. Independently, authenticated
consumed apply delegates to status, even during a held POST. Neither
contention nor outstanding delivery revokes permission. The regression
proves one schedule only. The independent contract and the actual operations
below determine the others. Require the reviewer to check that derivation
against the pinned sources. No new review verdict is claimed here.

The later `e70b2738:tests/socialnative/x/journeys.py` 241–251 adds a
universal header restriction with no corresponding admission rule. Keep
its literal predicate executable. Under delegated judgment I propose
superseding **only its universal use as a release condition**, after review.
An authorized observer reading Claim 1 before the reply cannot certify
either refusal or success. A lease, waiting, another read, treating Busy
as refusal or hiding observers behind a wrapper changes the contract.

## Two verdicts on the same sample

Keep `serious_outcomes` 262–273 in the unconditional irreversible journey,
including preceding setup, clock, stale-login and ungranted controls. Use
writer_vectors 18/create_post, xw, Hi, select id, correlation concurrent,
one traffic-free `0 Complete 0 true` preview, same random intent and exact
confirmation, zero standalone launch, one scripted success. Submit both
unchanged invokes to two workers before joining either. No rendezvous,
preferred owner, stagger, retry, extra sleep or schedule filter. Retain
both futures in submission order even on exceptions. Collect all evidence
and independent controls before failing the aggregate.

1. Always evaluate and report literal **historical** results separately
   for `any(lines[0] == "0 Complete 1 true" for lines in results)` and
   `all(lines[0] in ("0 Complete 1 true", "2 Denied 0 false") for lines in results)`,
   plus singleton take and write_wire on the same sample. Preserve failure
   location and offending index. Test the predicates with explicit checks
   even under disabled Python assertions. Never extend the tuple set.
2. Always require two valid terminals, the any condition, singleton wire,
   unique live winner, both exact operation predictions, independent
   settlement, every scheduled control and all historical predicate
   self-checks. Require all=true for verified completion and legitimate
   denial pairs. Require all=false **exactly** for a proved overlap row
   below paired with the winner, including when it occurs unforced.
   Report that historical failure even when the new contract passes.
   Unexpected denial fails even if both old predicates pass. Missing,
   inconclusive or contradictory evidence fails the new gate. Never
   catch an assertion as success or require a particular random outcome.
   Run the independent cases even if the integrated path aborts. A missing
   integrated sample still blocks.

Freeze as a mandatory negative input `.riela/incoming/xdiag-safe4.log`
225–230, driver SHA-256
`f711cc553a7101ec4dc7d1301bfa0e791c6fe97169eb99e7dda81332fd7bd9c2`.
After preview, in recorded order, `1 Unknown 0 false`,
`0 Complete 1 true`, one POST /2/tweets, pending 0, unexpected 0,
AssertionError serious_outcomes 271. Require any=true, all=false, wire
body untested, new classification **insufficient evidence**. Preserve
[earlier report](socialnative-x-status-observation.md#evidence-and-ownership)
of xdiag-attach1.log 34–38 (driver
`354d042bfe80d83e262da4cbfb545c50c3a9bdf3c3e3d7f58285a4cce5dde876`)
separately, same header failure and one POST. Original attach log unavailable
here. Preserve both references, all original failures and logs. No inferred
phase, owner, reason, later assertion or integrated exit. Neither a new
witness nor reversing future order repairs those runs.

## Minimal evidence protocol

The independent journey owner supplies inputs, peer, evidence reader and
oracle. X owns binding and projection. Shared effects and intentstore owners
alone supply private observation sites. Reuse driver/main.odin cut, transport
Test_Setup.dialed and first_write_admitted, probe.py isolated_run pass_fds,
Journey.take and write_wire. Dial precedes connect. Neither hook proves
receipt. In a fresh isolated loopback session count accepts before TLS,
including failed connections. Join the sole dial and admitted write from
one labelled process to the sole accepted connection and full request
on its granted endpoint by uniqueness across the closed pair. Require
no other clients, attempts or connections. No wire markers.

Cuts miss failed operations. For the journey build only, use a default-off
compile-time guard around passive taps at the actual sites below. No public
API, product option, runtime enabling in shipped binaries, substitute store,
second executor or observer with send rights. Review compiled-out isolation
and instrumented source parity independently. Keep the ordinary native
regressions. A separate instrumented repeat cannot explain another run.

* Give each process its own bounded preallocated fixture event area via
  inherited private descriptor, mapped before execution. Parent binds
  invocation, run nonce, binary digest, role and pinned directory device/inode.
  Use fixed value slots, operation and descriptor lifetime IDs, sequence,
  begin/end, explicit result, count, overflow flag and final seal after
  cleanup. Derive capacity from the bounded one-phase paths and reject
  exhaustion. Reserve atomically for concurrent callbacks, publish initialized
  slots with release/acquire, retain storage through join. No allocation,
  blocking logger or callbacks into the executor on the decision path.
  Preserve errno before any tap. Reject gaps, overflow, duplicates, foreign
  bindings, incomplete pairs, unexpected operations, failed close or missing
  trailer. Keep stdout separate and unread by the classifier. Commit the
  predictions to the report before parsing returns.
* Record X admission, load_clock, actual authorization and freshness inputs
  and checks, live/anchor results, preview comparisons, launch, status
  checks both sides, match and publication checks. Record equality through
  run-scoped opaque commitments to intent, leaf, plan, record and parent
  tags, generation, wire and evidence. Compare with independent fixture
  reconstruction. Never export keys, raw confirmations, credentials,
  authorization headers or record buffers. Use synthetic accounts, local
  CA and the existing sandbox only.
* In intentstore/files_darwin.odin capture existing directory and file
  fstat identity, privacy, type, links, mode, size and ACL checks, openat
  flags and immediate errors, actual flock operation/result/errno before
  close, all releases. Distinguish submission, resource and account locks.
  For create_once record exclusive open, chmod, write counts, validation,
  full sync, close and directory sync separately. Bind the created inode
  from existing validation. For soceffects/journal_darwin.odin record_read
  capture open, read_open including the exact first failed check, MAC and
  shape checks, payload sync, close, directory sync and returned state.
  Record skipped steps explicitly by control flow. Verification itself
  syncs, so later inspection cannot prove original publication.
* Validate a causal order from local sequences, real operation boundaries,
  peer and controlled barrier acknowledgements and kernel facts. A shared
  monotonic atomic ticket around relevant calls in a fixture mapping can
  bound intervals across processes. Never order overlapping syscalls by
  return tickets. Require a fresh, exclusively scoped directory, known
  initial inventory, exactly these actors, no inherited lock descriptors,
  no replacement, unlink, truncation or other writer. For each immutable
  leaf ENOENT precedes sole creation, same-inode short size precedes full
  length, verified bytes follow their write. Busy lies inside the other
  exclusive hold even if its success tap was delayed. A second successful
  acquisition follows release when the first owner created under lock.
  Check these edges against call intervals and reject cycles. Require the
  same unique cause and prediction for every consistent ordering. Do not
  require a total order of unrelated events.

## Mechanical decision table

Read `soceffects/{execute,approval,status}_darwin.odin` execute through
execute_locked, action_claim, status through reopen, and show. Validate
the entire branch including absence of later operations. C means
`0 Complete 1 true` phase 1, U0 and U1 mean `1 Unknown 0 false` phase 0
and 1 respectively, D means `2 Denied 0 false` phase 0. Require exactly
one show receipt with category, phase, confirmed, acknowledged 0 and durable
matching the row, except pre-effects refusal with no frame. Only W adds
the exact selected line `{"id":"81"}`. Every U requires the other process
to prove W and the independent terminal checks below.

| Deciding operations in order | Required result |
|---|---|
| W reads Consumed Missing, acquires submission lock, passes fresh checks, alone creates Durable Consumed, Action under resource lock, Claim 1, sends, matches, creates Durable Receipt 1, passes publication and releases cleanly | C plus selection |
| Missing, private same submission inode, actual exclusive nonblocking flock EWOULDBLOCK against W, successful contender close, no create | U0 Busy |
| Missing before W creates Consumed, lock acquired after W releases, fresh, exclusive Consumed open EEXIST on W's unique leaf, clean close, no Action attempt | U0 stale read |
| First Consumed read catches proven short publication below, no status | U0 |
| Matching Verified Consumed, status rechecks Preview and same Verified Consumed, recovery anchor succeeds, Action Missing or proven short | U0 |
| Same prefix with Verified related Action, live phase 1, Claim 1 Missing or proven short | U1 |
| Same plus Verified Claim 1, Receipt 1 Missing then Resolution 1 Missing | U1 outstanding |
| Same claim, Receipt 1 proven short, no resolution read | U1 |
| Same claim, Verified matching Complete Receipt 1 and reader sync, no resolution read for this ordinary post | C receipt only, even before W closes |
| Explicit validly formed wrong confirmation at verified Preview or expired unused approval at locked freshness check | D, no consumption or send |
| Proven missing current grant at X init_operation before shared effects | D header only, no protected effect |

Busy proves contention at the lock attempt after a pre-consumption **read**.
Only a barrier or causal edge can further say W had yet to consume.
Likewise outstanding does not prove a POST was already issued. Label
issued overlap only with peer receipt before the decisive read and reply
held through it. Settlement for a fresh reader requires matched verified
delivery. A late return from an earlier Missing read stays on its own row.

A short publication is a narrow witness for Invalid. create_once opens
the final leaf directly. Require successful open and actual successful
fstat on W's exact new inode showing size in [0, sizeof(Record)), otherwise
private regular metadata, size as sole rejecting check, clean close, W's
one monotone write sequence to the exact authenticated final bytes and
Durable result. Use the writer's checked metadata and independent private
inspection for checks short-circuited by size. No second read of Consumed
can regress after Verified. Full-size Verified during writer sync takes
the normal verified row. Never infer a short read from Invalid plus later
success. Bad MAC, wrong relation, unsafe file, unexplained short payload,
EINTR as lock failure, other open or flock error, Uncertain, sync or close
failure, failed liveness or ambiguous ownership fail the clean run.
Preserve actual fault results separately. For example failed submission
open or unsafe lock gives U0 without contention, invalid Preview can
produce a Denied frame without proving policy refusal. Neither qualifies
as a clean row. No denial on an identical healthy pair is justified.

## Required live witnesses and sensitivity

For every successful pair independently check both process exits 0, empty
stderr, exact raw headers, frame bytes, strict unique JSON fields and EOF,
credential and canary exclusions. Use one authorized api.x.com JSON POST
/2/tweets with only `{"text":"Hi"}`, exact scripted success, zero pending
or unexpected, no retries. Before the pair inventory prior unrelated
journey leaves. After physical exit use a shared-effects test inspector
on that same pinned directory and synthetic key. Authenticate exactly one
Preview matching approval, Consumed parent Preview, Action and Claim 1
each parent Consumed, Complete Receipt 1 parent Claim 1, no Resolution,
successor or extra effect. Check magic, MAC, identity, subject, rights,
times, generation, action, plan, launch, ordinal, correlation, sealed wire
and matched evidence against fixture and peer. Account separately for
clock and persistent locks. Require unchanged unrelated evidence. Fresh
authorized operand-free status and identical apply at +301 each return C
with W's receipt bytes only, unchanged chain and zero traffic. Capture
these even on raw failure. Preserve the original journey clock elsewhere.

Run fresh controlled pairs both ways. At each ordinary W hold check the exact
prefix and missing suffix before and after the observer, reap it before
release, then require W. Holds use separate test acknowledgements, returning
true on release. Keep all interrupting false cuts independently.

* Before_Consume gives Busy U0 and local status `1 Unsent 0 false`
  phase 0, acknowledged 0, receipt only. After_Consume
  gives U0. After_Action_Claim and After_Phase_Claim@1 give U1.
  After_Receipt@1 gives C. Separately start after W exits for C/C.
* Pause the contender immediately after real Missing before lock, finish
  W, then resume for EEXIST U0. Separately hold W at Before_Wire,
  pause the observer after both Missing reads of Receipt and Resolution,
  let W finish, then resume the observer for U1 despite settlement.
* Hold each of Consumed, Action, Claim and Receipt after real exclusive
  creation before writing for the four short rows. Also hold after full
  verified write before writer sync to exercise reader verification,
  including C on Receipt. Use private test barriers only in scheduled
  cases. Never simulate a syscall result.
* Hold the complete POST before any reply bytes outside the peer mutex.
  Use concurrent bounded accept handling since probe.py uses HTTPServer.
  Launch the second apply and separate status while held. Both must return
  U1 with unchanged authenticated claim and absent receipt and resolution.
  Release once. Fail duplicate accept, missed event, premature release or
  timeout. Keep the 10 s driver deadline and 20 s subprocess cap, release
  on failure, drain and reap every owner and join peer workers.
* Pair a wrong nonzero confirmation with W for D/C. Exercise current-right
  refusal and unused expiry separately. Use real isolated unsafe lock
  mode and symlink open refusal (each U0 before consumption), truncated
  preexisting Consumed and bad Consumed MAC (each U0 before status).
  Bind these to separate fault fixtures with no send, never Busy or clean
  overlap. Keep real failure and crash gates distinct from evidence edits.

Mutate captured inputs one at a time offline. Require rejection of swapped
roles, missing events, forged lock errors, impossible order, wrong inode,
unrelated tag, bad parent, IO as Busy or denial, Uncertain as Durable,
Missing substituted for Invalid, missing resolution lookup, wrong phase,
forced Unknown after settlement, Complete before receipt, early reply,
second sender, no winner, fabricated selection and altered wire. Include
both orders of C/U0 and C/U1, C/C and C/D, and D/D failing any. Require
the historical classifier to fail all on each U even when the causal
classifier succeeds on intact evidence.

## Review boundary

This adds a test evidence protocol and independent oracle only. Require
separate review of event completeness, privacy, causal rules, controls
and build isolation before adoption. No new product protocol, transition,
formal premise or weaker bound. Any proposed admission or locking change
requires separate shared-owner design and the prior amendment's additive
two-owner and nested Quint obligations, refutations and native replay
before implementation. Preserve its Remaining gates in full including
Instagram, expiry and rollback, changed preview, irreversible outcomes,
saved fences, PS-X1–5, proofs, mutations, replays and integration. No
scheduler or validator edits. Coordinator owns all execution, safety,
sanitizers, package and importer checks and final suite. Retain checked
revision, inputs, binary identities, complete foreground log paths and
terminal exits. No implementation, test, proof or passing verdict here.
