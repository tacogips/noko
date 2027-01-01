# Wrike object readback proof layers

## Decision for review

Change only the single-file placement, necessary Lean visibility and grouping of
checks in [hold 1](wrike-wire-object-correspondence.md). One flowplan proof
owner moves declarations once under `odin/flowplan/proofs`. Use the statements,
binders, definitions, literal oracles, comments and controls at `a3fdd677d` as
the inventory. Review the declaration-to-file map and visibility diff before
acceptance. No new package, external import, Odin API, binding, algorithm or
state machine. No additional model or theorem obligation beyond proving the
same statements and any helper lemmas used to do so.

A at `a55446b9a` has a reported positive and 33 rejected controls. The
8,053-line candidate adds 2,937 lines. The supplied records below use paths
relative to `/Volumes/NVME 4TB/builds/noko-slices/slots/evidence/`.

| Incoming record | Exit | Complete log path reported |
| --- | --- | --- |
| wneg160.log, A negatives | 1 expected | a6b5a431f62e.u9jgdwb_/output.log |
| wobj166.log, B positive | 137 | 889eff446a1a.z36km0v5/output.log |
| wobj168.log, sole isolated retry | 137 | 973e09157af4.eyi70xev/output.log |

Both B logs stop after the 232-declaration WrikeDocument definition audit.
The reported 122/110 seconds and over 5 GB RSS suggest memory pressure.
Neither identifies a bad declaration or proves a timeout. No third run of
that source. Historical A, source identity checks and imported definitions
give no B verdict. External logs were not independently checked here.

## Cuts in original line coordinates

Use sibling files with the following exact plain imports, one per line.
Reopen `namespace WrikeVariables`, then `open WrikeDocument` where used,
and close each namespace. Carry adjacent comments with their declarations.

1. **First increment, WrikeMap.lean**, no explicit import. Move 7545–7749
   (mapSlotExtent through savedMapEntry), 7938–7959 and their six
   `#print axioms` lines 7973–7978. This isolates the pinned arithmetic
   without elaborating A or either parser. In the same source change replace
   the moved blocks in the consumer by `import WrikeMap` at the top. Leave
   repeatedMapEntryControl with its trace. Request only the new map entry
   proof first. The residual monolith is an intermediate source, never a
   verification target. Retain all pending declarations through subsequent cuts.
2. **WrikeVariables.lean**, `import WrikeDocument`. Restore A through
   savedRepeatedDecimal (1–5115) and its original namespace close. Preserve
   A's declaration order, bodies and theorem types. Freeze visibility against
   *all* consumers below in one review.
3. **WrikeReaders.lean**, `import WrikeVariables`. Take 5116–5690,
   namedEvent (5708–5710), wireKeyAccepted (5923–5929) and 5957–6185.
   Keep Step, its bind and Monad instance, both complete mutual groups,
   expected tree, measurement, lookup, lexer, frame and composition laws
   together. End at parseFinishFromWalks.
4. **WrikeFixtures.lean**, `import WrikeReaders`. Take 5691–5707,
   5711–5922, 5930–5956 and 7882–7891. Keep all ten cases, repeated
   request, token stops, refusals, seeded limits and reversed distinct keys
   here. No universal proof may depend on these reductions.
5. **WrikeObject.lean**, `import WrikeReaders` and `import WrikeMap`.
   Take 6186–7544, 7750–7881, 7892–7937 and 7960–8053 including the
   remaining prints, mutation plan and close. This joins WalkSpan, layouts,
   ExactObject, tokenizer, unquote and storage at savedObjectWalks. Fixtures
   and Object are independent required targets. No umbrella proof or duplicate
   source. If this entry alone still exhausts resources, cut 6186–7306
   into WrikeWalk importing Readers, move the two transition token prints
   with it and import WrikeWalk in place of WrikeReaders in Object. Review
   that changed boundary before execution.

## Typed boundary

Ordinary imports do not restore file-private names. Reopening a namespace
does not help. Byte-identical A is therefore unsuitable for this cut. Retain
all existing public names. Remove only the `private` modifiers required for
cross-file references, including those in types, patterns, dot notation,
unfolding, simp lists, instances and generated control closures. Record each
promotion with its qualified name, original type and consuming use. These
are Lean-visible additions in WrikeVariables, with no native exports.
Keep local helpers and terminal witnesses private. No mangled names,
`import all`, cloned types, alternate readers or replacement predicates.

Use the original declarations as the exact signatures, including implicit
parameters. In particular carry A's Facts, savedGuard/savedFacts, fixture
witnesses, Ranges, SoundText, scalar and frame/placement operations,
QuotedInterior and its read/copy lemmas, K, Tok, Tok.stop, DecScan, J,
PageNumberEnd, savedRead, pageNumberWithEnd and
savedOccurrenceWithPageNumber where referenced. Check constructors,
projections and DecidableEq resolution explicitly. The central interfaces
in the existing namespace are

```lean
next       : C → Step Look
wireKey    : Look → List Bytes → Step Bytes
wireValue  : Nat → Nat → Nat → Look → Step (W × C)
coreValue  : Nat → Nat → Look → Step (J × P × Look)
preflight  : Nat → Bytes → Step (W × Tok)
parseCore  : Bytes → Step (J × P × Tok)
wireObject : Nat → Bytes → Step J
expected   : ReadOp → R → J
measureTree : Nat → Nat → J → Option (W × List Bytes)
mapEntryGrows : Nat → Bool
mapEntryCapacity : Nat → Nat
SavedMapEntry : Nat → Prop
savedMapEntry : ∀ before : Nat, before < 2 → SavedMapEntry before
mapSlotExtent : ∀ base stride capacity slot allocation : Nat,
  slot < capacity → base + capacity * stride ≤ allocation →
  allocation < 9223372036854775808 →
  base + slot * stride ≤ base + slot * stride + stride ∧
  base + slot * stride + stride ≤ allocation ∧
  base + slot * stride + stride < 9223372036854775808
```

Keep savedObjectPrefix (6134 onward) and savedObjectWalks (7820–7881)
verbatim in type, including arbitrary `{u : Inputs V} {v : View V}
{s : Selection Options} {r : Request R} (t : Ranges)`, only
`D (upstream u) v s r` and `SoundText u` as premises. Preserve one
ByteWitness and the same b for all four images, occurrences, decimal
delimiter, partition, both independent EOF walks, transition bounds,
tree, ordered events, leaves and recursive lookup. Keep source-length
fuel, all original limits and failure precedence. Preserve first reserve
and second reuse, eight slots, 64-byte alignment, actual scratch values
at 736 versus rounded 768 and allocation 896 under the pinned ABI.

## Structural repairs

Resolve actual diagnostics in dependency order. Treat expensive reductions,
mutual recursion, renamed projections and wide keys as hypotheses. Keep
structural descent on fuel and the wire cursor versus core lookahead.
For fixtureTypedResult and repeatedTypedResult replace large tuple-wide
reductions with named proofs per case and per pass. Factor next steps at
literal offsets, apply member laws and parseFinishFromWalks, rewrite by
the two proved outcomes for wireObject, and prove the independent literal
tree and measurement separately. Keep small closed rfl leaves. Use
freshSeedKey, length lemmas, repeatedAsciiInterior and wireKeyAccepted
for 127/128 keys and 510/511 interior bytes. Use explicit constructor
cases, bounded simp only and local arithmetic facts for trace induction
and layout joins. Never specialize the universal result to fixtures,
change a right side, raise limits, set options or use axioms, sorry,
admit, unsafe, native evaluation or audit shortcuts.

## Coordinator acceptance

* Use the existing formal.py 180-second Raven lean prove route separately
  for each entry in dependency order. Set RAVEN_LEAN_SRC to the canonical
  proof directory as in ls151.py. Raven maps dotted imports to paths under
  that single root. Require each sibling to resolve uniquely there and
  discovery to agree. The historical wrapper asserts exactly one
  WrikeDocument import and the generators assume one private source prefix.
  They cannot certify this graph unchanged. Coordinator must review the
  per-entry import lists and control composition before use. Leave validation
  and scheduling tools unchanged.
* Require exit 0, warnings as errors, all imported definition audits and
  the entry axiom audit, including kernel replay of transitive project
  modules and code replacement checks. Allow only propext, Classical.choice
  and Quot.sound. Record accepted upstream definitions and their provenance
  separately from each target's own declaration/theorem counts, prints and
  verdict. Direct prove can rebuild imports within the same 180 seconds.
  Only Raven's existing verified reuse with matching evidence is eligible.
  No assumed warm artifacts, hand-fed oleans or subtraction of import time.
* Retain the entire wobj168 input manifest, prior designs and this design,
  original and moved sources, all transitive imports, control inputs and
  generators, direct builder and consumer sources, frozen native/core JSON,
  runtime map sources, selection and ABI probe, compiler and JSON_MAX_DEPTH
  settings, environment, tools and Raven revision. Record actual resolved
  paths and hashes. formal.py also fingerprints sibling trees. Reconcile
  every key on the final commit, even for unchanged leaves. Reuse only
  identical intact passes. For each invocation retain commit, command, key,
  numeric exit and separate complete persistent log path, size and digest.
  Missing evidence, drift, kills and timeouts stay open.
* After clean positives, coordinator alone partitions controls by observer
  into A, reader/fixture, transition/unquote and map groups. Put the nested
  repeated map comparison at the join. Import audited owners in isolated
  control leaves and emit only clean comparisons and uniquely renamed
  dependency closures. Resolve each declaration from its owning source
  exactly once, accounting for visibility changes. Preserve both mutual
  groups intact when selected, dot projections, digitsEnd through
  scanFraction/scanExponent and finishDecimal through scanDec, nextBare,
  next across files. Change one side in one pass only. Reject missing,
  ambiguous, unchanged or extra edits. Preserve clean theorem projections
  and failing rfl sites. Keep a bijection by case ID and file/line to
  decm158b.py and the final walk_controls.py inventory.
* Require all 33 A originals and 95 B clean comparisons, 30+3 A and
  64+1 B mutations plus wrong oracles respectively, including consumed
  3 for 1000 and wrong repeated nodes. Require exit 1 per negative group,
  exactly “Not a definitional equality” at mapped line minus two and
  “Type mismatch” at rfl for each failure, 98 pairs / 196 errors total,
  no others. Clean-only groups require exit 0. No truncated or resource
  failure counts. Preserve every earlier independent gate.

Independent review must still match direct writer through execute's object
assertion against pinned sources. Plan data remains borrowed through use,
flowplan owns the pair arena, execute owns scratch, tokens borrow b and
decoded allocations stay in scratch under successful storage. Keep all
fault and cleanup work, native matrix, envelope holds 2–4, replay, safety,
package, integration and release gates separate and open. This is a source
design only. Feasibility and every new verdict remain unverified.
