# Wrike fixture proof memory

## Decision for review

Base `67af7f93276b37a1084a016bd65e2d26493072d1`, V2
`odin/flowplan/proofs/WrikeFixtures.lean`, blob
`8bbdc2540ab4ca00971c1bd465b3b74d21300172`. Take the two independent
entries already allowed by **Wrike fixture proof resources** (read at
`532eeeb1a515b83ae144d771442243aa07e9d9ee:docs/migration/wrike-fixture-resources.md`).
Keep [proof layers](wrike-proof-layers.md) and the F175 inventory at
`85153667884fccdc5d56ab9810511c93bcf0c84d` authoritative. First isolate
one small real proof on each side. Bound the amount of recursive computation
visible to conversion in a single declaration before increasing the number
of declarations. Never try the old file, either old retry or an unmodified
half as a capacity test.

The incoming V2 reports give exit 137 at 175 seconds and exit 143 on the
sole isolated retry, stopped by the coordinator after `footprint` observed
150 GB physical footprint in the single Lean process. `LEAN_NUM_THREADS=1`
did not establish serial Lean elaboration. Neither exit is a verdict.
The latter observation localizes the allocation to Lean, without identifying
a particular declaration, phase, thread count or peak. It is not an Odin
arena, a count of concurrent Raven jobs or evidence for increasing a limit.
The earlier layer report records wobj166/168 and the resource plan records
wlayF175/176 (both fixture exits 137 after dependency audits). Preserve
those records and both V2 records. Full external logs and manifests were
unavailable for this source review. Reconcile persistent paths, keys,
last completed audit, command and termination evidence before execution.
Do not infer the last theorem from buffered output.

There are three separable costs.

* The front registers 242 local notations in ten sections. Chaining
  `wrFS0` through the final suffix expands a tail wherever used.
  `wrFA*` expands token constructors and drops. Section scope ends
  syntax availability, without releasing the module environment. Controls
  write long suffixes explicitly. Syntax size and parser extensions are
  plausible costs, not a measured explanation for 150 GB.
* Elaboration inserts implicit arguments and compares terms even under
  `exact`. A theorem hides its proof body but exposes its entire type.
  Matching `wireKey` on a drop against a colon and suffix, matching
  `next current.after` against a numeric cursor, or matching a root at
  numeral fuel against `b.length + 1` can replay literal conversion.
  A failed match can unfold the reader itself. Concurrent pending proofs
  can retain multiple contexts. Hundreds of small commands can accumulate.
* Kernel checking and replay also require definitional equality. A single
  `rfl` on a mutual reader can force the fuel recursion, nested binds,
  lexer, decoding and continuation. In particular 3205–3214 and 3792–3898
  contain twelve full refusal walks. Splitting the file cannot fix one
  expensive conversion. Separating the outer conjunction already happened
  in V2. A successful small prefix does not establish an aggregate bound.

## Exact ownership

Each sibling under `odin/flowplan/proofs` has V2 lines 1–6 and the namespace
close at 4687. Its only plain import is `WrikeReaders`. No sibling import,
umbrella, public promotion, copied private helper or second reader.
Use these inclusive V2 coordinates before editing.

| Entry | Body | Existing defs | Existing theorems | Of those, V1 theorems |
| --- | --- | ---: | ---: | ---: |
| WrikeFixtures | 7–2385 and 3129–3148 | 3 | 412 | 13 |
| WrikeFixtureControls | 2386–3128 and 3149–4686 | 4 | 333 | 25 |

These are source counts before new lemmas, not Raven audit counts. Keep
all seven definitions verbatim. Front owns private `fixtureObject : Fixture → J`,
`fixtureWalk : Fixture → W`, `fixtureEOF : Fixture → Nat`, ten
`fixturePasses*`, `fixtureMeasurements`, `fixtureTypedResult` and
`sizeOnlyTokenStops`. Controls owns public `repeatedBytes : Bytes`,
`repeatedObject : J`, `escapedDuplicateBytes : Bytes`,
`priorKeys : Nat → List Bytes` and the unchanged propositions
`wireKeyCountControls` and `wireKeyWidthControls` at 4356 and 4388.
All other witnesses stay private in `WrikeVariables`. Preserve every V1
statement (36 private, two public) and **all 707 additional V2 theorem
statements**, including intermediate scan, stop, key, guard and pass facts.
Use a bijection by original file, declaration, expanded type, visibility and
assertion path within the result to new owner and line. Keep binder order,
instances, literal bytes, comments, premises and conclusions. List new
private proofs separately. Check private identities by owner and spelling.

There is a real edge across the proposed cut. Keep `wrJReadAt` in Controls,
where many steps use it. Move **2443–2445** (`wrJPageCloseEnd`, used only
by size) to Front before the size tails. Thus the final original theorem
counts are **413 and 332**. Use that delimiter witness for the size
decimal at 45 (place it before the size section if used there). Derive
`wrJSizeTail45/46/47` from the matching `wrFSizeSuffix*` with only the
short remaining list reduced. For `sizeOnlyTokenStops` take `wrFSize45`
and `wrFSize46`, transport only the successful token's remaining bytes
by `congrArg` with Tail46 and Tail47, and use `wrFSize47` directly.
Keep Tail45 and its check of [49,125,125]. No need for a second read or
a reference to Controls. Check the actual dependency closure after expansion.

## Conversion order and private proof interfaces

1. Remove the front local notation commands. Substitute the exact
   parenthesized terms for each section's source, suffix and look, with
   explicit `Bytes`, `Tok`, `Look` and `C` where needed. Restrict full
   chunk chains to the existing suffix statements and their initial
   literal proof. Infer tails from the preceding typed drop proof. Use
   ordinary local typed lets for repeated looks inside a member proof.
   No generated syntax, new fixture table or changed oracle. Check expanded
   types against V2 including the explicit size step at 498.
2. In each owner first prove cursor equalities on data alone. For
   `b raw tail : Bytes` and `a s : Nat` use
   `b.drop a = raw ++ tail → b.drop s = tail → b.drop a = raw ++ b.drop s`
   by equality composition. For a key use the colon step too, giving
   `b.drop a = keyToken name ++ (58 :: b.drop (s+1))` and
   `b.drop s = 58 :: b.drop (s+1)`. Prove the raw key equality separately.
   Transport under `next`, `tokenLook` and `wireKey` by congruence or
   equality elimination on abstract arguments. Use the existing
   `wrFStep` or `wrJReadAt` and `wrJStopTail` in their own files.
   In particular at account 10 use the colon at 21 and drop 22, instead
   of converting the whole key application on drop 21 to a literal suffix.
   For a step after a token first prove `tok.stop = s`, then transport
   `next ⟨s,z⟩ = .success l` to `next (tokenLook tok z err).after = .success l`
   for `tok : Tok`, `z : Bytes`, `err : Option TokenError`, `l : Look`.
   Preserve the final empty tail and explicit EOF error. Use single-token
   scans, nextLiteralKey, literalKeyBounds, wireKeyAccepted, nextPageDecimal
   and the actual comma/close PageNumberEnd. Keep core freshness independent.
3. Make the recursive head identical on both sides of each application.
   For a hot object prove the existing success equation first with
   arbitrary residual `q : Nat` and a fixed successor spine `q + k`.
   The private result shapes for depth `d`, nodes `n`, opening `l`,
   wire walk `w`, cursor `c`, entries `es`, core profile `p` and look `u` are

   ```lean
   ∀ q : Nat, wireValue (q + k) d n l = .success (w, c)
   ∀ q : Nat, coreValue (q + k) d l = .success (.obj es, p, u)
   ```

   Here k is a concrete count, never a new reader bound. Use 1 for an
   atom, 3 for a single scalar member, 4 for two scalar members and 7
   for the deepest two-object root. A value at F calls members at F−1,
   whose child and comma tail both use F−2, hence second child F−3.
   Apply stringPasses/integerPasses, LastMember, MoreMembers and
   wireNonemptyObject/coreObject with explicit predecessors and outputs.
   Build the last member first. Keep private member calls inferred between
   exported laws. Use the same symbolic residual throughout, instantiating
   smaller child laws with the required extra successors. Never descend
   by bytes consumed. For repeated root 73 the scope uses 71, page 70,
   page children 68 and 67, wire returns at 71 from the page and core
   holds close 71. For tasksBoth root 80 these fuels are 78,77,75,74.
   Specialize once at the actual residual to retain each numeric V2
   statement. Use the generalized lemma directly where helpful. Avoid
   introducing a second reduction through a concrete child proof.
4. For the twelve refusal walks replace whole-source `rfl` first.
   Keep each exact original Look and refusal. Prove privately
   `∀ q : Nat, wireValue (q + k) 0 0 l = .refuse site offset` and
   `∀ q : Nat, coreValue (q + k) 0 l = .refuse site offset` separately
   with the respective site and offset. Use k = 2 for missing colon,
   3 for missing comma/close and 4 for trailing comma and both duplicates.
   The second core value needs the fourth layer before insertion. Reduce
   only that fixed path with variable q, using closed token facts and
   one-step bind equations. A direct reflexivity proof is a candidate
   only on this bounded symbolic path. If still expensive, factor a
   concrete token/read/insert equality before the next bind, keeping
   the private members behind the public value equation. Stop for review
   if additional Readers laws are required. Specialize by a separate
   numerical proof `b.length + 1 = r + k` with concrete r, transporting
   only fuel. Apply wrJWireRefusal/wrJCoreRefusal unchanged. Never infer
   monotonicity, assume success for smaller fuel or touch the zero/short
   fuel controls.
5. At every successful root use a private length transport. For
   `b : Bytes`, `m limit : Nat`, `l : Look`, `w : W`, `p : P`,
   `es : List (Bytes × J)` use this exact implication in the owner
   (an inline local proof suffices).

   ```lean
   b.length = m → b.head? = some 123 → CanonicalUtf8 b → b.length ≤ limit →
   next ⟨0,b⟩ = .success l →
   wireValue (m + 1) 0 0 l = .success (w, ⟨m, []⟩) →
   coreValue (m + 1) 0 l =
     .success (.obj es, p, tokenLook ⟨.eof, [], m⟩ [] (some .eof)) →
   preflight limit b = .success (w, ⟨.eof, [], m⟩) ∧
   parseCore b = .success (.obj es, p, ⟨.eof, [], m⟩) ∧
   wireObject limit b = .success (.obj es)
   ```

   Eliminate m while b is abstract and apply parseFinishFromWalks.
   Supply the already proved length, first step and both equations.
   Transport walk/tree projections independently. Avoid broad simp,
   unfolding both readers, or asking conversion to discover length through
   a parser. Keep the separate guard, finish and scalar wrapper laws.

## Smallest useful diagnostics, coordinator only

Review the split, statement map and new proof bodies first. Keep the complete
candidate and outstanding declaration ledger intact. Use only physically
shorter, import-closed source snapshots of the real changed entry under
its real module name, with balanced sections, original header, required
definitions, complete selected proofs and namespace close. Record the
included ranges, dependency closure, omissions and exact bytes. Use the
approved isolated source root and unchanged imports. Never use a dummy
theorem, early exit, commented proof, substituted literal, reduced input,
raw Lean run, trace flag or validation edit. If existing evidence tooling
cannot represent a snapshot, leave it open for coordinator review.
A diagnostic has its own key and can never satisfy a delivery obligation.

* First take the changed TasksGet closure (1367–1481 plus only needed
  oracles and helpers). It includes a real atom, both member laws and
  finish. Independently take the changed escaped duplicate closure
  (3149–3227 with needed dependencies), initially through wire, then
  include core if affordable. Run sequentially for attribution. These
  are the first decision points before mass conversion.
* If one grows sharply, shrink to the dependency closure ending just
  before the suspect theorem and then the closure including that one
  theorem. For TasksGet cut after step 10, atom 6, Wire0, Core0 or finish.
  For duplicate separate start, symbolic walk, specialization and wrapper.
  Bisect only the unresolved interval. A common failure before entry
  work calls for import/audit investigation. A jump on one addition
  calls for local repair, even if the source is short. A type or syntax
  diagnostic gets a source repair first. No inference about parser versus
  kernel from wall time alone.
* If small closures are cheap, check the largest changed front case
  (974–1365) and repeated (2386–3128 less the moved helper) separately,
  then a disjoint high-risk control such as width with its real premises.
  Compare with a short combined subset only if needed to distinguish
  cumulative growth. Stop as soon as evidence selects a repair. Avoid
  a ladder of near-full prefixes. If individual closures fit but aggregate
  growth threatens the budget, stop for review of a further ownership cut.
  Do not assume sections, private names or an import free prior work.
* Before each probe require an agreed conservative physical-footprint
  stop threshold within available headroom and a coordinator able to
  stop and reap the entire job. For example stop at 4 GiB or earlier
  on rapid growth or host pressure. This is a diagnostic abort, never
  a new proof limit or pass. Record elapsed samples by process and phase
  where observable, including imports and replay, terminal exit and
  cleanup. A sample is no hard memory guarantee. No unattended trial,
  automatic retry after a protective stop or full run for localization.
* Default to unchanged options. The resource plan prohibits option
  changes. Only with **prior explicit independent approval** of a narrow
  exception and evidence-key treatment could a paired small snapshot
  use `set_option Elab.async false in` on the suspect theorem(s) to
  test overlapping elaboration. Check scope and support first. This
  affects scheduling, cannot cap one conversion or serialize all replay,
  and is no acceptance evidence for default source. No global setting,
  thread workaround, proof/trust, recursion, heartbeat, time or memory
  flag change. Any permanent exception requires separate review.

## Assertion ledger and acceptance

Keep the following independent observations in addition to every V2 helper
equation. Review assertion by assertion against V1 and V2 before execution.

* Front keeps the ten fixture EOFs 27/48/60/79/10/25/10/24/10/39 in
  constructor order, all string escapes and decimal delimiters, exact
  nodes, peaks, depth restoration, event keys, levels, counts and ordering.
  Keep arbitrary f and t, D, SoundText, buildVars with scalar, expected,
  both passes, wireObject and measureTree 3 0 with usedStrings. Keep
  independent measurement and expected reductions and abstract dispatch.
* Controls keeps repeatedSaved, fixtureSoundText, repeatedStringPlacement,
  varImage with specifiedScalar, independent expected and measured tree,
  six nodes, peak two, five events, both [80] leaves and EOF 72. Preserve
  full tails and errors at 22/46/50/67/70/71/72 and front 45/46/47.
  Keep distinct escaped id/iD, local id reuse and reversed destination/id
  with independent saved-order inequality. Preserve duplicate wire/core
  10/23 and non-ASCII 10/22, trailing key/close 10, colon/colon 5,
  missing comma and missing close each separator/close 9.
* Keep empty, 10 accepted versus 9 refused, BOM refusal versus initial
  skip, invalid UTF-8, whitespace EOF 4, NUL wire finish 2 versus core
  EOF [0] at 2, nonzero suffix rejection, second value both finish 2
  and scalar success in both before object refusal 3. Preserve 65536,
  wire nodes 199999/200000, depth 31/32 including scalar, core 127/128,
  all nine seeded equations with exact fuel and outside. Keep freshSeedKey,
  priorKeys 127/128, repeatedAsciiInterior, 510/511 interiors and 512
  inclusive via structural length and read laws. No enumeration shortcut.

Only after bounded evidence and review support both complete owners may
the coordinator request required final positives. Preserve the complete
F175 and wobj168 ancestry, V2 inputs, both designs, source snapshots,
generators, direct builder through execute, frozen native and core JSON,
map runtime, ABI selection/probe, compiler, JSON_MAX_DEPTH, environment,
options, tool versions and Raven revision. Record every delta. Use the
existing formal.py Raven lean prove route per direct entry, canonical
RAVEN_LEAN_SRC, unique resolution, discovery, exact imports and 180 seconds
including dependencies. Require Document → Variables → Readers, independent
Map, Object importing Readers and Map, and both siblings importing Readers.
Reconcile sibling trees, transitive keys and generated leaves on the final
commit. Reuse only identical intact passes. Preserve proof_gate.py's
Flowplan.lean selection and require separate reviewed inventory and
registration of every Wrike target. Missing wiring blocks integration.

Require exit 0, warnings as errors, imported definition audits, code
replacement checks, kernel replay and each entry's own axiom audit with
positive theorem count. Record actual counts and reconcile with the
source map, including generated declarations. Allow only propext,
Classical.choice and Quot.sound. No new axioms, sorry, admit, unsafe,
native evaluation or prebuilt bypass. Keep all six Map prints (230–235)
and nine Object prints (1609–1617) in place. Neither fixture owner has
a baseline print. Imported audits cannot stand in for direct proofs.

After positives route the unchanged decm158b.py and final walk_controls.py
inventory by observer. Preserve A, reader/fixture, transition/unquote and
map groups and the nested repeated map join. Resolve fixtureBytes through
Variables, reader operations through Readers and all six public fixture
symbols through Controls. Keep private witnesses in their owner. Use
the approved source closure for private comparisons, never a mangled
import or a replacement proof. Map each ID to source, clean projection,
leaf imports, changed expression and failing rfl line. Resolve originals
once, uniquely rename the complete selected mutant closure including
intact mutual groups, projections and digitsEnd through fraction/exponent,
finishDecimal, scanDec, nextBare and next. One intended edit on one side
of one pass only. Reject omissions, collisions, unchanged or extra edits.
Keep 33 A and 95 B clean comparisons, 30+3 A and 64+1 B mutation and
wrong-oracle failures including consumed 3 for 1000 and wrong repeated
nodes. Clean-only exit 0, negative groups exit 1 with exactly “Not a
definitional equality” at mapped line minus two and “Type mismatch” at
rfl, 98 pairs / 196 errors and no others.

For every invocation retain command, commit, full key, numeric final exit,
complete persistent log path, size and digest. Missing, partial, killed,
timed-out or ambiguous evidence stays open. Never repeat a timeout with
unchanged limits. The old kill retry is spent. Coordinator owns both slots
and any permitted isolated retry of a genuinely new program.

No change to savedObjectPrefix or savedObjectWalks, their arbitrary inputs,
D and SoundText hypotheses, common ByteWitness, partition, occurrences,
transition bounds, lookup or storage assumptions. Preserve the independent
writer-to-object review, map layout and reserve/reuse controls. Plan data
is borrowed through use, flowplan owns the pair arena, execute owns scratch,
tokens borrow b and decoded allocations live in scratch. No new native
API, allocation, state machine or exact algorithm. Only added private
lemmas require new proofs. Keep fault and cleanup cases, holds 2–4, native
matrix, package/importer and safety checks, models, refutations, replay,
independent review, final suite and release gates open. This design
provides no execution verdict or measured bound for the proposed change.
