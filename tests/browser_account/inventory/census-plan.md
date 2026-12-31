# Independent static preflight for the ceremony join census

**Invariant.** Each reviewed joined coordinate has exactly one materialized
case, one matching join and one ordered local occurrence per required offer.
Every occurrence has its own source location, obligations and unresolved
facts. Every predecessor use belongs to just one root and path. Preserving
two incompatible local facts requires reporting the conflict. Neither fact
can establish a joined history.

Design at `7809541abd5f94c5b3c2db5fcb35c1573e99724c`. This adds a proposed
offline comparison before [join-plan](join-plan.md) inspection. The only
future tooling proposed here is `tests/browser_account/inventory/census.py`
and adjacent `test_census.py`, standard library only, separately reviewed.
Keep all inputs, independent checks and product files unchanged. No invocation
of replay.py, launch.py, formal tools, product code or generators. No HOME,
service, browser, desktop, clock, network, credentials, captured material,
account reconstruction or real operations. Only inert synthetic inputs.
Zero operation, execution, projection, CASE, proof or acceptance credit.

## Authority and cost

* Use join-plan lines 115–191 for independent coordinates and local order,
  192–265 for the worked comparison, 266–397 for additional obligations
  and 398–EOF for controls and gates. Freeze a small human transcription
  of its cells, ordered literal segments, partner sites and negative
  locations in the checker. Review against the text and [external
  cases](external-cases.md) 39–89 and 450–495, including the M, Ssn and R
  clauses cited there. M and R govern membership, Ssn governs behavior.
  An unspecified value stays open. Preserve all existing section authorities.
* Compare that transcription to the **existing individual** cases, step rows,
  cutRefs and join records. Independently compare the worked obligations
  to joins.json. Never generate expectations from the inspected tables,
  model runs, a previous checker output or observed behavior. No second
  cases.json, expanded golden file, range rows, regenerated pins or
  write/update mode. Use the immutable reviewed bytes for literal identity
  where no behavioral oracle exists. Equality there establishes preservation
  only. A later full Ledger still owes every individual History, Cut,
  five anchor groups, partner, port, gap and negative under join-plan.
* Fix [assembly](cases-assembly.md) at
  `a3743d4264d65d1bdaa0aceb4a611fb6aadc4845`, cases.json at 62,323,604
  bytes and SHA-256
  `0f7cace884c548e18e74a52c4079fe81e35804973211cabc7a93ef8d6241fde7`.
  Transcribe the five authoring revisions and ten section and ordered-ID
  digests there unchanged. Pin join-plan at
  `7c352aa5bfba89abb93ad3da3be8ca7808ece2ed`,
  `3e27e3c9d9bb8a8a5bceb92e07692325b1e11d523f0c3895aa0e5708f9f15647`,
  joins.json at `356139ad0b34d6d576c69df296697aaa40feac07`,
  92,909 bytes,
  `ac05ad07ab09698ba138bc39db330a97387930eff76329b9bacffc37c5a02c05`,
  and adversarial.json at
  `077845d3cf7d7b6182115d3f67b7957b4c9d99947131b7250973c15da405a0b2`.
  [First review](join-evidence.md) cites bcjoinfirst71.log for one
  structural comparison. It grants no expansion or executable controls.
* Before implementation acceptance independently freeze the exact source
  list and spans against reviewed blobs, including all 33 Source records
  (26 paths), model imports, notes, original contract revisions, this
  design and first review. Keep original and additional pins separate.
  Use externally reviewed constants, never trust a digest supplied by the
  candidate. Preserve sourcePinReview. Require the exact ordered ledger
  sources, unique clause keys, real inclusive line bounds and matching
  authority at each use. One path can have several revisions, especially
  remaining.md. Resolve a pointer by its designated version and clause,
  reject ambiguity. Preserve section-internal citations in their own scopes.
  No path-only last-write-wins map. Missing reviewed bytes or pins block
  the comparison. Sparse omission says nothing about existence.
* Coordinator supplies immutable blobs from allowlisted regular files at
  the exact revisions, with current inputs checked for drift against their
  designated base versions. No path traversal, symlinks, arbitrary lookup,
  shell or checkout discovery in the checker. Hash once per distinct blob.
  Require strict schema-specific decoding, duplicate-key rejection at
  every depth, no floats, nonfinite numbers, coercion, BOM, extensions,
  unknown keys, trailing input or implicit fields. Enforce compact sorted
  ASCII with one LF on cases and joins. Stream canonical encoder fragments
  into the comparison and five one-key section hashes in one traversal.
  Respect other files' own encodings. Check exact types before equality
  (bool differs from int), canonical decimals and bounds before indexing,
  including no negative indexing. Preserve signed model operands such as
  B counter -1. Resolve RFC6901 escapes once, with canonical array indexes.
* Decode cases once. Index row references and intern immutable locations.
  Preserve ordered arrays alongside lookup indexes. Use incremental ID
  hashes and one global duplicate check. Space is one decoded inventory,
  indexes and compact occurrence records. Work is linear in bytes plus
  records and expanded references apart from ordering the publication
  census. Never reparse or deep-copy 62 MB per root or mutation.

## Typed boundary

Use frozen Python records and ordered tuples. Reuse join-plan's nominal
types, Key, Value, Case, Local, Source, Span, Ref, Group and JsonPointer.
Below, brackets mean immutable tuples. Distinct ID and index domains
require checked conversion. A Site qualifies a pointer with its source.

```text
Version = (path:RelativePath, revision:GitId)
Site = (version:Version, path:RFC6901)
Use = (root:JoinId, path:[JoinId])                 # root through current inclusive
Evidence = MissingHook | MissingExample | OutsideProjection |
           Incompatible | Unspecified | Chronology | Unresolved
GapAt = (use:Use, at:Site, position:Index|null, kind:Evidence,
         obligation:Id, clause:Span, related:[Site])
Offer = (use:Use, local:Local, cutRef:Site, arrival:u32, release:u32,
         input:Site, fault:Site, offered:Id, expectation:Site,
         tupleSite:Site, obligations:[GapAt])
Segment = (use:Use, case:Case, parent:JoinId|null, setup:[Site],
           before:Site, steps:[Offer], after:Site, cleanup:[Site],
           followup:[Site], deficits:[Site], gaps:[GapAt])
World = (root:Case, segments:[Segment])           # oldest predecessor first
Open = (worlds:[World], idsByFamily:[u32], local:u32, direct:u32,
        expanded:u32, firstLedger:Version, outstanding:[Id])
Invalid = (rule:Id, family:Matrix|null, census:Index|null,
           use:Use|null, position:Index|null, field:Id|null)
inspect(blobs:Mapping[Version, bytes]) -> Open | Invalid
```

The test caller owns the read-only inputs through return. All indexes and
decoded scratch belong to one call. Publish a complete owned immutable
result once, retaining only safe validated identifiers, coordinates and
references, never raw inputs, borrowed containers or secrets. No mutable
cache, worker or file output. No success variant. Invalid rejects structural
drift. Open requires the complete comparison including every known gap and
conflict. Missing resources, partial decode, exhaustion, exception or
interruption cannot yield Open or usable partial output. Bound byte sizes,
depths and cardinalities by reviewed inputs before expansion. Diagnostics
use fixed codes and trusted positions only.

## Inventory before selection

Check the ordered 12 columns id, refs, fixture, setup, route, factors,
steps, before, after, cleanup, followup, links. Preserve each local schema.

| Family | Rows and columns | Ordered ID cross-check |
|---|---|---|
| ceremony | 1,476 cases, tables.caseColumns | coverage.orderedIds |
| custody | 4,331 cases, columns.cases | coverage.orderedIds |
| head | 4,462 cases.rows, cases.columns | coverage.ordered_ids |
| installed | 850 cases, columns.case | coverage.orderedIDs |
| publication | 49,094 cases[route][event or operation] rows, caseColumns | coverage.orderedIds |

Read actual row IDs independently. For publication check shard membership,
decode underscores to hyphens within atoms and sort by decoded ASCII
coordinate tuples per [coverage](publication-coverage.md). Keep physical
row positions. Compare both directions, order and multiplicity against
coverage and assembly. Hash ASCII IDs each with LF, except installed's
compact JSON array plus LF. Require 60,213 globally distinct rows. Keep
all local references, controls, deficits and zero credit byte-pinned.
Retain the five coverage checks including separate operation dictionaries,
49,094 publication links, 430 custody joins, 51 allocation frontiers,
46 installed joins and three wire controls. Do not promote this identity
check to a semantic audit of every other family.

## Two independent walks

1. Review the following transcription independently of cases. In order
   ES256/register, ES256/login, Ed25519/register, Ed25519/login start at
   1130, 1188, 1246, 1304. Within each 58-row cell use offsets 0 for
   corresponding registerOptions or loginOptions new, 8 for enrollFinish
   or loginFinish new, 18 mappedStatus mapped, 26 signedOut unmapped,
   34 signedOut absent, 42 logoutAck mapped, 50 logoutAck absent.
   Append complete, firstLoss, resumedLoss, receiptLost, receiptTruncated,
   receiptDelayed, receiptCancelled, releaseFailedFull in order, then
   firstLossCleanupRetry and resumedLossCleanupRetry for finishes only.
   Materialize every expected coordinate separately. Require 28 of each
   common suffix and four of each retry. Construct both IDs literally
   with the two different axis orders at join-plan 115–151.
2. Independently walk all ceremony axes in blockOrder, algorithm, kind,
   cellLeafTuplesByBlock order and match actual cases and coverage IDs.
   Scan **all** cases, links and joins for missing or extra membership.
   Require exactly positions 1130–1361, matching factors, isolated fixture,
   method and path (GET status, POST register/options, login/options,
   register/finish, login/finish or logout under /api/v1/auth/).
   Require refs membership, externalRows, commonVocabulary, acceptance,
   commit, wire, publication, intent, lifecycle, joins, joins in order.
   Resolve links[0] by exact join ID and reverse case ID. Match links[1]
   to projectionRefs in S,H,B,P,V order, each join ID plus slash and
   model. Ledger group order is S,V,B,H,P. Check all eight forbid entries,
   publicationRoute, open projectionEvidence and publicationExactCase,
   custodyExactCase open for retries and explicit No cleanup retry otherwise.
3. Resolve case-position references separately through indexByCase then
   entries in setups, inputs, expectations, tables.stepRows and
   tables.snapshots (16, 1,208, 129, 1,476 and 30 entries respectively).
   Keep table tags. Expand preparationSequenceIndex via tables.setupSequences
   with intermediateObservations, snapshot pairs with explicit sides,
   keyed tables.cleanup and tables.followup including final controls.
   Require setup 9/10 options, 0/1 finishes, 14/15 mapped, 13 otherwise.
   Finish abort uses deleteExact or retryDebt, others ordinary. Match
   freshRegister or freshLogin by kind. Preserve all openItems.deficits
   by ID and order. 148 have five entries and 84 have seven (both signedOut
   branches and remaining delayed receipts add baselineCounts and branch
   before joinedProjections). Never collapse these into ledger gaps.
4. Compare join tuple to inputs.variant field by field, algorithm and
   finishKind to the axes. Keep all 20 tuple fields including every
   inapplicable clause and reason. Compare against independent route
   constraints in join-plan and original pinned literals. Preserve ownerA,
   index 0, generation "1", ticket by request class, frame by route,
   intentA and receipt 1. Check A/challengeA and deadlines only where
   applicable, no login-options subject, hashOld only unmapped, U/K,
   hashA, session deadline and slot "1" for finishes and mapped cases.
   No inferred key image, fresh loan, attempt clock or identity equivalence.
   Retain exact dispatch columns, effects, prefix, view, before/after
   tracked and open state. Zeros apply only to their observation.
5. Independently concatenate the ordered offer segments in join-plan
   152–191, with literal offers reviewed separately. Compare each to
   stepColumns actor, cut, arrivalOrdinal, releaseOrdinal, inputRef,
   faultLabel, faultOccurrence, offered, expectationRef. Require i,i,
   case position, joinedHistory, open productionAnchors, exact offer,
   open reachability except final case position. Require corresponding
   cutRefs[i] exactly [actor,cut,i,joinID/actor/cut]. Record both pointers
   and Local Steps position i with zero-based same actor/cut repeat count
   in that section. This count cannot supply faultOccurrence. Materialize
   each Offer, including repeated shared references, before counting.

Check 3,900 local offers (S 696, V 520, B 1,288, H 528, P 868).
Require 32 first refusals, 32 partialHeaderOffset1 with successPending,
matching handbackPending and continuationLoan then resumed refusal,
168 fullBytes with 140 success and 28 failure releases. Match attempts
[1] or [1,2] on resumed paths. Preserve actual offset forms, first loss
acceptedProtectedBytes 0 and interval [0,0], resumed acceptedEnd 1 and
unchangedHeaderPrefix, full acceptedEnd open wireAndDom. No inferred
wire length. Check 140 Complete and 92 Aborted settlePublish offers,
12 option cancellations, 8 busy retries, 92 lost, 28 each truncated,
delayed and cancelled, 56 validated receipts. Require invalidate before
cancelled and subsequentRefusal after validated on failed release.
Totals supplement exact per-position comparisons.

## Recursive use and chronology findings

Compare ordered predecessorJoins against independently derived edges.
Each finish points only to its own complete options, each mapped status
and mapped logout only to its own complete finish. Require identical
algorithm and kind. All others have empty lists, including unmapped with
open provenance. Reject cycles, self, duplicates, dangling, skipped,
extra or substituted ancestors before traversal. Check 128 roots without
parents, 40 finish edges, 64 mapped edges, ten children per complete
options and sixteen per complete finish. For each root traverse again
with a private path, depth at most two edges. Keep 104 direct references
distinct from 168 ancestor uses including 64 grandparents. Require 400
segments and 6,764 path-qualified offers including 104 × 14 options and
64 × 22 finish offers beyond the local 3,900. For example 1206 uses
1188 then 1196 then 1206. Never memoize evidence by case ID.

Retain each complete parent, setup, launch, cleanup, follow-up, gaps and
all cut positions even when shared literals coincide. Segment order
records dependency only. No concatenation into a purported trace, repeated
launch, dropped control or reset. A later embedding needs reviewed overlap
boundaries for one proven launch, real preparation, validated options,
prompt and callback, new finish request, validated finish and cookie
transport, distinct later intent and fresh handoffs. In particular:

* Snapshot 1 after complete loginFinish has counterK 8 from 7. Snapshots
  21 and 23 for mapped login status and logout have 7 before and after.
  Report both sites for every affected path (1206–1213, 1230–1237,
  1322–1329, 1346–1353). Preserve all 32 conflicts. No reset or invented
  intervening mutation. Registration records used invitation, no login
  counter. Setup 13 gives no construction of old hash or population.
* B.settlePublish precedes H.handback locally. Preserve head cut_order
  B_settle then H_handback and delivery_branches handback then settlement
  or abort. Publication distinguishes result consumption, return and
  settlement. Require collection and final settlement separately. First
  and resumed prevention omit explicit winning loss and unwind. Pending
  needs separate consumption, collection, writable poll and fresh loan
  with unchanged five-second origin and [0,1) then [1,1). Neither
  prevention supplies a syscall.
* At 1205 keep 16–20 through resumed refusal, 21–27 through busy deletion,
  debt, blocked issue and retry consumption, 28–30 return, cleanup and
  lost receipt. Custody retry returns and collects earlier, publication
  retry needs fresh custody, installed returns and observes receipt before
  retirement, P cleanupRetry fails formatting. Preserve these discrepancies
  on both schedules and finishes. Require a justified retry owner after
  loss, exact single removal, bystander unchanged and no credential rollback.
* 1199–1202 keep promotion without new client acceptance at that cut.
  Delay has no final verdict. At 1203 release fails at 17, abort at 18,
  validated receipt at 23 and clearing at 24. No promotion or activation.
  Require an independent refusal producer. Server order supplies no V input.

## Keep the first ledger independently inspectable

Require version 1, AbsentStatusOne, one parentless history with exact
join ID for ceremony_matrix/joined/ES256/login/signedOut/absent/complete.
Compare all 14 cuts to the worked table including sequence, Local, pointer,
Key variants and NA reasons, expected Fact types, values and spans.
1222 resolves to setup 13, input 1047, steps 1222, snapshot 12 both
sides, expectation 87 at 13, ordinary and freshLogin. Check Complete,
empty effects, 21 dispatch zeros and three false view flags there only.
Keep all seven row deficits beside the ledger's 27 gaps. Validate every
gap site, authority, use and needed evidence including indirect references.
Require every produced port and ordered consumption exactly as follows.

```text
0.ready→2  1.request→2  2.head→3  3.frame→4  4.loan→5
5.admitted→6  6.decision→7  7.frame→8  8.call→9  9.result→10
10.disposition→11  11.return→12  1.intent→13
```

Check earlier same-history producer, one consumer and no unused port.
These are 13 obligations. Keep the independent receipt gap. Validate all
70 groups, including reasoned Unrelated and GapRef alternatives. Resolve
each Directed by model and nominal run, init at zero and vectors[run][n−1]
in its own preceding valuation thereafter. Shared edge names can differ
from the run. Compare ordered leaves per models.json and the five witness
decoders (S/V/B/H/P 47/37/137/55/48), including inputs, sets versus lists,
prior facts, results and effects. Never splice skipped rows.

* S missingFetch_run 0–8, 14–16 and V advisoryStatus_run 0–4 are candidates
  at 0,2,3,8 and 1 respectively. Keep five intervening S refusals.
  H writableReturn_run 1–2 are candidates at 4, 3–4 incompatible.
  Subject and index differ. Cut 5 has no B consume row. At 6 retain
  both B SourceOnly operand records at 750–755 and 382–396.
* P signedOut_run 1,7,8 at 7,8,9 selects unmapped. H parkReturn_run
  8–9 at 11 follows probes. V advisoryStatus_run 8–9 at 13 uses ticket
  2 instead of 1. Preserve all as incompatible. No promotion of B finish
  delivery to 10 or invented settlement at 12.
* Check all 19 partner references in order including section, position,
  occurrence, reason, target self and pointer. Head 2326 step 0 input 17
  targets 2,3,6. Preserve 61 candidate occurrences across seven lists
  separately from 74 tuple_join deficits. Publication signedOut shard
  absence-clean row 37 has census 44503, link 48847, pairedSide 44469,
  setup 15, route 21, factors 10459, steps 23491, expectation 12699.
  joinCuts 1642 indices 0–3 and 8–16 target
  3,4,5,6,8,8,8,9,10,11,12,13,12. Retain intermediate target 0–3
  (handoff, barriers and injection) without inventing local matches.
  Preserve independent receipt and cleanup. These are candidates only.
  Custody 4166 cuts[17] at 8 is unmapped with later loss. Installed 232
  positions 6 and 10 at 8 and 13 have different identities. Retain all
  three incompatible sites. Resolve full IDs and literals per join-plan
  243–264, never substitute a sibling or count a partner as a producer.

## Missing hooks and limits

Record per-use, per-position gaps from join-plan 266–397 and all referenced
sources, including setup, controls and parent boundaries. Distinguish
missing directed examples, unavailable projection fields, incompatible
references, unspecified literals and missing implementation hooks. None
proves unreachability. Attach a separate sourced obligation at the
adjacent location for omitted events. Never insert them into local steps.

At this revision `odin/localweb/account.odin` account_route (346–366)
selects health or numeric document and otherwise refuses after admission.
`odin/webhost/account_http_darwin.odin` has A's serialized Account_Wire
and account_flush. These cannot provide M 82–134's proposed lifecycle
selector, worker transfer and collection, binding, handoff and publication
steps, stage_account_reply or account_try_publish. The tracked A driver
and launch check cannot supply the proposed ceremony.json, ceremony.py,
account_asset.py or a packed V receipt. Recheck against full tracked source
at review. A name alone cannot supply an occurrence.

Keep document and preparation, exact request and callback identities,
physical index versus slot, ticket versus fresh loan, actual lease on
each worker action, credit, barriers and allocation occurrence open.
Require proposal, current fence, actual decision and unique consumption
for each mutation, deletion, retry and send including prevented attempts.
Keep applicable store, DB, host and final exclusions, reverse release,
no locks across poll, observed loss latch, logout priority, drain, join
before free, wipe and independent healthy control. Preserve raw fixture,
wire, absence lock, precedence, clock, DOM, race and installation gaps.
S's two allocations, H's subject and ticket limits, B's abstract identity,
P's imported facts and single selection and V's two intents cannot supply
a common identity map. Never widen bounds, fill open values from another
open field, seed state or infer zero effects. Preserve no C access,
ordinary fallback or instance dispatch.

## Later acceptance and controls

Require independent review of constants, source closure, typed decoder,
comparison logic and exact checked revision. Coordinator first checks
pristine input returns only the specified Open census, then requires
each separately named negative to fail at its frozen first rule and site.
Check malformed bytes, duplicate keys, invalid types, overflow, missing,
extra, stale, unsafe, truncated or reordered inputs at the outer boundary.
After pristine validation use private copy-on-write overlays on decoded
records to exercise the same internal structural comparisons beyond hashes.
No public pin bypass. Never mutate shared dictionaries for a single use.
Run targeted comparisons on the affected root and path with unchanged
neighbors as controls. Include paired compensating edits to both step and
cutRef, ID and coverage, tuple and input, and parent and backlink to expose
self-comparison. For literals protected solely by pins claim only byte
drift detection. Keep independent structural controls separate.

* At each root remove, duplicate, relabel and transpose IDs, change links,
  citation multiplicity, projection order, setup, snapshot side, cleanup,
  follow-up or deficit. At every local and inherited occurrence independently
  drop or duplicate it, change actor, cut, offer, ordinal, pointer, fault,
  expectation and applicable tuple fields singly. Exercise swaps, unsupported
  stutter and premature refusal. Check every direct and recursive use for
  removal, wrong sibling, cycle, alias across worlds and suppressed conflict.
  Keep structural failures ordered by phase, census, ancestor order, original
  position then declared field. Reject trailing extras at the first excess.
* Check all 13 ledger negative descriptions against independent edits.
  Missing frame 3, extra consumption 6, early stage 6, duplicate idle 8,
  refused head 2, broken producer 4, second release consumption 10,
  generation 4, exact claim for unmapped 7, frame 8, offset 8, release 9,
  server as receipt 13. Change a per-cut claim at the receiving site.
  Reject a false resolution or dropped gap when actual evidence is absent.
  Keep correct incompatible labels. Check changed groups, rows, operands,
  reasons, ports and partner positions separately.
* Include 1196 missing options, swapped commit and insert, seeded stage,
  1205 stale loan 19, reset prefix 20, wrong hash 23, bystander removal
  26, missing consumption 27 and 1203 false activation 18. Where no
  actual hook exists test only the obligation or gap annotation. Operational
  mutations and their first divergences remain required later.

No state transition or new exact algorithm is proposed. Ordinary static
lookup and comparison need ordinary controls. Only a later new or changed
machine needs its reviewed invariant first, Quint simulation, verification,
required refutations and current replay. A new exact algorithm needs its
Lean theorem and proof before dependent Odin.

Keep join-plan 420–EOF and remaining.md in force. Binding exhaustive Veil
has **no verdict** (bcb-pos1.summary.json and bcb-pos1-safe-step.log,
180 s limit, 180.885 s elapsed, exit 1, cleanup EPERM). Preserve web.safe
timeout too. No identical retry or substitution by preservation, census
or directed evidence. Retain binding translation, proof closure and audits,
AccountBounds and guards, AccountPort, AccountAuth and native vectors,
133/10/46, 179 recordings, 2,160 rows, disabled attempts, five simulation
sets (12345, 1,000 × 60), exhaustive checks and Rust-first named refutations
(42, 20,000 × 60), mutation controls and independent A 37/5/10, 1,000 × 40,
launch, ledger and replay.

Coordinator alone owns future checks, two heavy slots, timeout and engine
rules, intact keyed evidence reuse and complete log paths, digests and
final exits. Missing evidence leaves gates open. Keep separate current
typed replay from init, native joins, packed JavaScriptCore and offline
headless V, assets, relocated installation, exact inventories, package and
importer checks, fatal bad memory, both sanitizers, safety, package boundaries,
check modes, migration ledger, default and release web gates and independent
reviews. Full suite once at final integration. Dependent work stays blocked.
No checks run for this design.

## Addendum for historical timing and ceremony dispatch

**Invariant.** For each pinned JSON version, the noninteger numeric
tokens match its approved historical sites and spellings one for one.
No such token can enter a semantic value.
Every dispatch field has exactly the reviewed value at its own observation,
including an explicit unresolved value where required. Neither preservation
check can discharge an obligation.

Keep the approved text through line 426 at
`9c8f5f00006f7e464a7f445791f8ed70de4cbead` as the original design.
Review and pin this addition separately at its own commit. The checker
base is `e8c64d86d9e0d1b0bcdce2c81069b82d934228e0`. The incoming
logs do not certify a checked revision. bcpristine75.log reports
Invalid dispatch at ceremony_matrix 1201. bcblobs75.log reports number
during PinnedControls setup after seven boundary tests. bctr75.log is
diagnostic only. None supplies expectations or a passing exit. Preserve
the 33 ordered sources and separate joins pin, versions, lengths and
SHA-256 checks above. The design revision format check alone does not
close the outstanding design, first-review or transitive source pins.

### Private boundary for a later reviewed change

Only census.py and test_census.py as above. Keep the current public
`inspect(blobs: Mapping[Version, bytes]) -> Invalid` until the full
contract is independently satisfied. Use these private frozen types
and comparisons, with brackets denoting ordered tuples.

```text
TimingToken = (ascii: bytes)                       # nominal, no numeric interface
Timing = (site: Site, token: TimingToken)
Directed = (tree: DirectedObject, history: [Timing])
Layout = (tree: LayoutObject, history: [Timing])
Count = (value: u32)
BaselineOpen = ()                                 # distinct nominal tag
Dispatch = [(column: DispatchColumn, value: Count | BaselineOpen)]
_decode_directed(raw: bytes) -> Directed
_decode_layout(raw: bytes) -> Layout
_check_dispatch(entry: Index, at: Site, actual: object,
                coordinate: _Coordinate | None, use: Use | None) -> Dispatch
```

After _read_pins, both _compare_pinned and PinnedControls.setUpClass use
_decode_directed for raw[_ADVERSARIAL] and _decode_layout for
raw[_MODEL_LAYOUT]. Each helper fixes its own Version and site table.
Pass the validated trees in that order to _first_ledger. Keep the histories
private and separate. Fail by _Mismatch with the existing Invalid
boundary. The call owns the decoded trees,
tokens, tuples and indexes, borrowed by comparisons only. Tests may
retain their own validated snapshot through the control suite and use
private overlays. No mutable shared edits, published tokens or raw
diagnostics. DirectedObject and LayoutObject retain their original trees
with opaque leaves only at the following sites. Only strictly typed semantic subtrees
feed witness comparisons. No token in Value, Fact, pointer arithmetic,
counts, bounds, verdicts, evidence keys, gap resolution or output.

### Historical token transcription

The independent census in `bcall75.log` covers all four signed-off JSON
artifacts. It records 77 tokens in adversarial.json, one in models.json
and zero each in cases.json and joins.json. Keep _decode unchanged for
cases.json, joins.json and all ordinary inputs, including rejection of
every noninteger token. Retain both canonical comparisons. Never read
the log as checker input or derive expected sites from supplied bytes.

Only the directed and layout decoders capture timing tokens. Both retain
the same strict UTF-8, object, duplicate, integer and constant rules.
Use the JSON parse_float callback solely to capture the original ASCII
token as TimingToken before conversion. Never parse to float, Decimal,
a scaled integer or a semantic string. Never normalize or reserialize.
Walk each entire tree including arrays, unused branches and assetControls
with exact typed path components and RFC6901 escaping. Reject missing,
duplicate, extra, moved or retyped leaves. Objects and arrays cannot
substitute for each other. Match each version separately even when the
same spelling occurs in both.

#### Model layout

`tests/browser_account/inventory/models.json` at
`754fd57cd8c028a9769308f3c1349f7dd767082f`, 230,146 bytes, SHA-256
`8c314c0c385a1b0d509c0b98573f8e8dc61be13cf4fbcc3f5d75585ffa386f89`.
Require exactly one TimingToken with ASCII bytes `180.885` at
`/models/2/historicalReferences/verificationElapsedSeconds`.
The root member `models` is an array. Its zero-based element 2 must be
the object with key field `B`, and `historicalReferences` must be an
object. Reject every other noninteger token anywhere in this version.
Keep the timeout's recorded state count null, exit 1 and verdict
`no verdict`. Its elapsed time cannot resolve the timeout or supply
a model input, comparison leaf or verification result.

#### Adversarial observations

`tests/browser_account/inventory/adversarial.json` at
`1ec4e094a202a0b5905b5387f5df1088056732b1`, 863,949 bytes, SHA-256
`077845d3cf7d7b6182115d3f67b7957b4c9d99947131b7250973c15da405a0b2`.
Require a bijection with the following 77 versioned object paths and
exact bytes, including repeated spellings at distinct paths.

Substitute each literal name for N in its group's path. Each adjacent
number is the required token spelling.

```text
/B/pairs/N/historicalRefutation/seconds
repeatCeremony 3.36  doubleRedeem 2.975  equalDeadline 2.862
equalInvitation 2.792  changedSubject 2.805  staleCount 2.75
cookieReentry 2.724  registerLogin 2.731  reuseSlot 2.713
wrapSlot 2.729  evictLive 2.728  reviveLogout 3.383

/S/pairs/N/historicalRefutation/seconds
numericAlias 2.467  unelected 2.393  foreignOrigin 2.475
fetchBypass 2.406  ambiguousCookie 2.417  deviceNull 2.414
readFallback 2.423  lostRestore 2.655

/V/pairs/N/historicalRefutation/elapsedSeconds
skipScrub 2.574  autoPrompt 2.367  badLists 2.365
missingHandle 2.204  omitTicket 2.141  lateSuccess 1.985
retainRevoked 1.972  partialRender 2.003  statusAdopt 1.977

/H/observations/refutations/N/elapsedSeconds
afterReturn 2.114  staleGeneration 2.446  doubleLoan 2.169
prematureClose 2.19  earlyFree 2.683  skipLogout 2.215

/P/mutations/N/historicalRefutation/elapsedSeconds
invertLocks 2.806  skipFence 2.451  staleImage 2.451
retiredSend 3.09  resumeRevoked 2.5  pendingLoss 2.352
resetAge 2.365  earlyNext 2.324  failedRelease 2.313
orphanAbort 2.316  wrongDelete 2.355
```

For `/M/observations/steps/N/elapsedSeconds` take M from the first
column and N from the header. A dash forbids that site. Last column
uses `/M/observations/originalVeil/elapsedSeconds` for B, S, V and H,
and only `/P/observations/historicalVeil/duration` for P.

```text
M  check  nominal disabled mutant prefix sim     last
B  1.806  3.136   1.852    2.279  -      10.092  180.885
S  1.457  2.412   1.574    1.819  -      6.85    98.321
V  1.355  2.086   1.485    1.667  -      4.545   34.623
H  1.52   2.042   1.313    1.485  1.528  6.236   38.483
P  1.574  2.692   1.571    1.872  -      4.894   111.673
```

#### Shared numeric restrictions

Reject unexpected numbers anywhere. No suffix match, generic metadata
exemption or check-step exemption. Reject exponents, nonfinite constants,
negative zero, numeric substitutions and extensions. Keep canonical integers
within −2^63 through 2^64−1 and each narrower schema, strict bool separation,
signed operands and exact leaf, set and list checks. P historicalVeil.seconds
remains integer 180. Preservation outside the compared semantic subset
still requires the original whole-blob pin.

### Dispatch transcription and independent selection

Use the original `tests/browser_account/inventory/ceremony_matrix.json` at
`ddd2e549d47040a7c18e8c47094105449eae0114`,
section SHA-256 `2e6a2c9f6bea8bc7da67933f2915eb8cccc2365359b6f9c449ac620185e20222`
per cases-assembly. Compare against the assembled cases pin above.
Freeze the following transcription independently of candidate tables.
Use ceremony-coverage lines 7–12 for scope, external-cases 77–89 and
450–473 and join-plan 115–191 and 379–396 for obligations. Literal
identity alone supplies no behavioral oracle.

Require tables.dispatchColumns in this exact order, then each dispatch
object with exactly those keys. Read by name in this order, independently
of sorted JSON member order.

```text
browserOptionsRequests browserFinishRequests serverFinishRequests finishHandler
takes verificationAttempts credentialCommits invitationConsumptions counterCommits
reservations inserts deletes promotions serverNextActivations clientNextAcceptances
ordinaryFallback CReads CWrites GraphQL workerDispatch instanceDispatch
```

After the joined comparisons check all 129 expectations.entries in
physical order once for table integrity. Each character in the first
column below fixes one required field. Digits
are exact JSON integers. Only ? requires the exact singleton object
`{"open":"baselineCounts"}`. Compare tag and payload, including zero.
No wildcard, default, bool, null, alternate reason or extra member.
Require complete disjoint index coverage. These groups compress the
specification only.

```text
000000000000000000000 3,5,6,7,8,9,18,22,23,42,43,44,73,74,75,76,77,79,80,82,83,84,85,86,87,88,89,90,98,99,100,101,102,116,119,120,122,123,124
000000000000100000000 115,118
000000000000110000000 117,121
000000000001000000000 78,81,103,104,105,106
001??0000000000000000 19,21,125
011100000000000000000 27
011110000000000000000 26
011111000000000000000 24,25,28,29,30,34,40,127,128
011111101000000000000 32
011111101100000000000 64
011111101110000000000 68
011111101110110000000 110
011111101110111000000 1,107
01111110111011?000000 111
011111101111000000000 65,66,67,69,70,108,109,113,114
011111101111001000000 112
011111101????00000000 41
01111110?110111000000 126
011111110000000000000 31
011111110100000000000 57
011111110110000000000 61
011111110110100000000 0,91,94
011111110111000000000 58,59,60,62,63,92,93,95,96,97
011111110????00000000 38
011???000000000000000 37,39
022222110??0?00000000 35
02222?110??0?00000000 33
0?0000000000000000000 20
100000000000000000000 4,13,14,15,16,17
200000000000000000000 48,49
?00000000000000000000 2
??????????0?000000000 46,51,53,55,56
??????????????0000000 10,11,12,36,45,47,50,52,54,71,72
```

Separately require these entries by the first walk's route, variant and
suffix order for both algorithms. Compare indexByCase before using its
result. Check every local and inherited use at its original census and
Site `/ceremony_matrix/expectations/entries/{entry}/dispatch`. Supply
both coordinate and Use there, neither for the table-only comparison.
An equal vector at a different entry cannot substitute.

```text
either options/new   87  88  89  87  87  87  87  90
enrollFinish/new     91  92  93  94  94  94  94  95  96  97
loginFinish/new     107 108 109 110 110 111 110 112 113 114
mappedStatus/mapped  98  99 100  87  87  87  87 101
signedOut/unmapped   87  99 100  87  87  87  87 102
signedOut/absent     87  99 100  87  87  87  87 102
logoutAck/mapped    103 104 105 103 103 103 103 106
logoutAck/absent     87  99 100  87  87  87  87 102
```

Cross-check finish take through insertion once, invitation versus counter
by kind, one deletion on abort even with busy retry, promotion only on
Complete and server activation only on completed login. Mapped logout
deletes once even on delivery failure. Keep option observation zeros
separate from request offers. At 1201 and 1317 only, delayed login
entry 111 leaves clientNextAcceptances unresolved alongside false
acceptsNext at this cut and one server activation and promotion. Preserve
both deficit lists. Never infer a final receipt, count, zero, success or
permission from BaselineOpen. Keep 1199, 1200 and 1202 at entry 110,
1203 at 112 with one client acceptance despite server abort, and 1222
at 87 with all zeros. Keep the separate view, effects, prefix, retry,
ledger and refusal checks. Neither a deficit nor an open decision licenses
an open dispatch field. Other families retain their own schemas.

### Additional controls and remaining refusal

Coordinator retains the outer size and digest negatives. Inside the same
private comparisons after pin validation, check all 77 adversarial pairs and perturb
each spelling separately. Include 3.360, exponent, quoted and integer
substitutions, swapped sites, omission, duplicate key, extra token under
an unused array, and a token in a semantic input. Require number for
token mismatch, duplicateKey for duplicates and existing syntax and
leaf failures at their own boundaries. Retain ordinary decoder negatives.

Independently assert the singleton layout history with its exact Site and
bytes. In separate private layout controls change `180.885` to `180.886`,
`180.8850` or `180885e-3`, omit the member, substitute integer `180` or
string `"180.885"`, move it to another model, or leave it intact and
add a second token under another model or in a semantic leaf. Reject an
object keyed by `"2"` in place of the array and a duplicate timing key.
Apply the same diagnostic rules above. Keep the adversarial history
unchanged throughout. Require `number` for the bare token `180.885` in
either cases.json or joins.json.

Require dispatchColumns on column reorder, dispatchIndex on a valid but
wrong selection (including 87 versus 98), dispatch on shape or value
drift. Keep existing earlier bounds failures. Identify ceremony_matrix,
entry as position for table-only failures, census and Use for occurrence
failures, and first trusted column for a bad value. Exercise each marker
against zero and one, each known field against a different count and an
open marker, malformed reason, surplus key, missing zero, bool and overflow.
Isolate each delayed use with the other unchanged. Swap 110 and 111 with
compensating references and require independent rejection. Keep controls
for 112, 87, a nonjoined open entry and a count of two.

Require complete coordinator logs and final exits for pristine and all
controls with supplied blobs, no skips. If implemented comparisons finish,
the current pristine command must still exit 1 with
`Invalid("independentComparisonIncomplete")`. Any earlier mismatch remains
a separate blocker. No Open, acceptance or B execution here. The eventual
Open requirement above remains gated on the entire independent comparison,
source closure, outstanding controls and exact revision reviews. This is
static transcription and comparison only. No new machine or exact algorithm,
no additional formal obligation and no change to any deferred gate.
