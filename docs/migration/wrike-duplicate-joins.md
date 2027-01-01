# Escaped duplicate refusal joins

## Scope for review

Amend step 4 of [Wrike fixture proof memory](wrike-fixture-memory.md)
at V3 `8f1e54d42044e4f242e29d1c744eb87183bef5c7`. Replace only the
two reflexivity bodies at WrikeFixtureControls.lean 807–809 and 821–823.
Add private facts there and six additive theorem interfaces in
WrikeReaders.lean. This is the Readers boundary review requested by step 4.
Keep both sibling imports, all definitions verbatim and every existing
theorem statement, visibility, binder, assertion and wrapper through V3.
Keep all other proof bodies. No change to Front, Object, Map, the other
ten refusal walks, the consumer or any validation or scheduling source.

The coordinator's diagnostic records are under `.riela/incoming/<id>/`.
Keep each `<id>.log`, `preimage.json`, `verdict.json` and `footprint.jsonl`
together. The table gives the recorded final code, raw exit and sampled
group peak in bytes. Attempt paths are relative to
`/Volumes/NVME 4TB/builds/noko-slices/slots/evidence/` as recorded.

| ID | Closure | Code / raw | Group peak | Attempt log |
|---|---|---|---:|---|
| wpt187 | tasksGet | 0 / 0 | 1258267480 | `5d2632b60536.yf5mb2d5/output.log` |
| wpb189 | wireStart through fuel | 0 / 0 | 1262609192 | `0c24d0083a6b.1g42un77/output.log` |
| wpw187 | wireOnly | 124 / −15 | 3722767232 | `dfaab2e39682.ftqqccc0/output.log` |
| wps189 | wireSymbolic | 124 / −15 | 3863243696 | `9b4ed0ce3515.q5qxue76/output.log` |

The first two entry audits report 37 and 6 theorems respectively.
Both stops report rapid growth after the Readers definition audit,
empty group at exit and **no verdict**. Adding just
`wrControlEscapedDuplicateWire` to the through-fuel closure suffices.
There is no evidence identifying a particular Lean phase or a measured
core failure. Do not bisect further or retry those inputs. The external
attempt files were not independently inspected here.

## Readers boundary

The success laws at Readers 707–799 require successful members. Neither
a refused tail nor a refused insertion supplies those premises. Controls
cannot name the private loops. Keep them private and follow the existing
MoreMembers → Object composition pattern. Insert these ordinary Lean
theorems in WrikeVariables beside the success laws before savedObjectPrefix.
Each exported conclusion feeds the next premise by inference. There is
one cut per recursive frame on each path. Combining frames would couple
the laws to a two-member prefix. No fixture parameter, private-name
promotion, second parser, new definition, simp attribute or native export.

The following are signatures only. The explicit constructors in child
results expose the next node count or restored depth without projecting
from a computation.

```lean
theorem wireMemberKeyRefuses (f l n : Nat) (ks : List Bytes)
    (cur : Look) (s : Site) (i : Nat)
    (bad : wireKey cur ks = .refuse s i) :
    wireMembers (f + 1) l n ks cur = .refuse s i

theorem wireMoreRefuses (f l n : Nat) (ks : List Bytes)
    (cur col x sep y : Look) (k : Bytes) (m peak : Nat)
    (ev : List EntryEvent) (r : C) (s : Site) (i : Nat)
    (key : wireKey cur ks = .success k)
    (colon : next cur.after = .success col) (kind : col.token.kind = .colon)
    (first : next col.after = .success x)
    (child : wireValue f l n x = .success (⟨m, peak, ev⟩, r))
    (comma : next r = .success sep) (tag : sep.token.kind = .comma)
    (following : next sep.after = .success y)
    (tail : wireMembers f l m (k :: ks) y = .refuse s i) :
    wireMembers (f + 1) l n ks cur = .refuse s i

theorem wireObjectRefuses (f d n a : Nat) (z : Bytes) (cur : Look)
    (s : Site) (i : Nat) (room : n ≠ 200000) (depth : d ≠ 32)
    (first : next ⟨a + 1, z⟩ = .success cur)
    (nonempty : cur.token.kind ≠ .closeBrace)
    (body : wireMembers f (d + 1) (n + 1) [] cur = .refuse s i) :
    wireValue (f + 1) d n (tokenLook ⟨.openBrace, [123], a⟩ z) = .refuse s i

theorem coreMemberInsertRefuses (f l : Nat) (es : List (Bytes × J))
    (ac : Bool) (cur col x sep : Look) (k : Bytes) (v : J) (p : P)
    (s : Site) (i : Nat) (str : cur.token.kind = .str)
    (colon : next cur.after = .success col) (key : coreRead cur.token.raw = some k)
    (first : next col.after = .success x) (kind : col.token.kind = .colon)
    (child : coreValue f l x = .success (v, p, sep))
    (bad : coreInsert k v es sep.token.start = .refuse s i) :
    coreMembers (f + 1) l es ac cur = .refuse s i

theorem coreMoreRefuses (f l : Nat) (es : List (Bytes × J))
    (ac : Bool) (cur col x sep y : Look) (k : Bytes) (v : J)
    (d peak : Nat) (ev : List EntryEvent) (ins : List (Bytes × J))
    (s : Site) (i : Nat) (str : cur.token.kind = .str)
    (colon : next cur.after = .success col) (key : coreRead cur.token.raw = some k)
    (first : next col.after = .success x) (kind : col.token.kind = .colon)
    (child : coreValue f l x = .success (v, ⟨d, peak, ev⟩, sep))
    (insert : coreInsert k v es sep.token.start = .success ins)
    (tag : sep.token.kind = .comma) (following : next sep.after = .success y)
    (tail : coreMembers f d ins true y = .refuse s i) :
    coreMembers (f + 1) l es ac cur = .refuse s i

theorem coreObjectRefuses (f d a : Nat) (z : Bytes) (cur : Look)
    (s : Site) (i : Nat) (depth : d < 128)
    (first : next ⟨a + 1, z⟩ = .success cur)
    (body : coreMembers f (d + 1) [] false cur = .refuse s i) :
    coreValue (f + 1) d (tokenLook ⟨.openBrace, [123], a⟩ z) = .refuse s i
```

Use Readers' private `readerJoinBindSuccess` and one private companion

```lean
private theorem readerJoinBindRefuse {α β : Type} (s : Site) (i : Nat)
    (k : α → Step β) :
    (Step.refuse s i >>= k) = Step.refuse s i := rfl
```

Here the input and output Step types can differ, especially from
`Bytes` or `List (Bytes × J)` to a member result and from core members
to a value. Keep Controls' own wrJBindSuccess/Refuse unchanged.

Prove each law over variables, including the predecessor f. Rewrite the
outer successor equation once on the left. For each bind rewrite its
input by the supplied equality, apply the corresponding bind law and
reduce only the exposed lambda, lets, constructor match and projections.
Stop on refusal without evaluating the continuation. Use directed rewrites
or congruence on the bind input, never recursive simplification with the
mutual definitions. Keep child and tail calls opaque to reduction.

* Wire key failure ends at the first bind. Wire more follows key, colon,
  colon test, first, child, comma read, close exclusion from comma,
  comma test, following and tail. The refused tail bypasses event assembly.
  Wire root discharges wireToken on the canonical error-free opener, node
  and depth guards, then first and nonempty. Its else branch is body directly.
* Core excludes close and wrong kind using str, reads colon, rewrites
  the Option match by key, reads first **before** testing colon, then
  consumes child and insertion. On success take the comma branch, read
  following and propagate tail. On failure skip the separator test.
  Core root reads first, uses `¬ d + 1 > 128` from depth and propagates
  body through bind without coreClose. No premise about a final EOF.

## Controls facts and assembly

Below, names are paper substitutions for typed terms, never new Lean
definitions or notation. Let b be escapedDuplicateBytes, Zj be
`b.drop j : Bytes` (use literal `[]` at 24 with a separate equality),
Cj be `⟨j, Zj⟩ : C`, and Lj be
`tokenLook ⟨kind, raw, j⟩ Zstop none : Look`. All offsets are byte
offsets. Retain the original opener and tokenizerStart equation.

| j | kind | raw Bytes | stop |
|---:|---|---|---:|
| 0 | openBrace | [123] | 1 |
| 1 | str | [34,105,100,34] | 5 |
| 5 | colon | [58] | 6 |
| 6 | str | [34,65,34] | 9 |
| 9 | comma | [44] | 10 |
| 10 | str | [34,92,117,48,48,54,57,100,34] | 19 |
| 19 | colon | [58] | 20 |
| 20 | str | [34,66,34] | 23 |
| 23 | closeBrace | [125] | 24 |

For rows after zero prove private `Zj = raw ++ Zstop` and
`next Cj = .success Lj` separately. Use wrJReadAt with
nextBracesAndSeparators or wrJNextQuote and the single closed
`scanQ (raw ++ Zstop) = some (raw, Zstop)` for each quote. Follow the
distinct escaped case's structure, never its uppercase D suffix.
Prove `Lj.after = Cstop` on data alone using Tok.stop. Transport a step
with `(congrArg next h).trans step` for this equality h. Likewise settle
kind, raw and start projections on literal constructors before use.
Wire needs rows through 10 only, including the entire real suffix at 19.
Core adds rows 19–23. Neither path reads at 24.

Write K for `[105,100] : Bytes`, A and B for `[65]` and `[66]` as Bytes,
E for `[(K, J.str A)] : List (Bytes × J)`. Separate closed facts are

```lean
wireKey L1 [] = .success K
wireKey L10 [K] = .refuse .duplicate 10
coreRead L1.token.raw = some K
coreRead L10.token.raw = some K
coreInsert K (.str A) [] 9 = .success E
coreInsert K (.str B) E 23 = .refuse .duplicate 23
```

Prove wireKey on just the token, preserving error, string, width,
count, decode, UTF-8 and membership checks. Both raws decode to K.
Keep the core reads independent. Transport the two insert offsets by
the start equalities for L9 and L23. Closed reflexivity is confined to
small data, scans, scalar guards, reads, key and insert operations.

For j = 6 and 20 separately supply `wireString raw = true`,
`coreRead raw = some value`, node room and the following step at
`⟨j + raw.length, Zstop⟩` by data transport. Project the **proof** from
stringPasses with explicit arguments into these private facts for q : Nat

```lean
wireValue (q + 2) 1 1 L6 = .success (⟨2,1,[]⟩, C9)
coreValue (q + 2) 1 L6 = .success (.str A, ⟨1,1,[]⟩, L9)
coreValue (q + 1) 1 L20 = .success (.str B, ⟨1,1,[]⟩, L23)
```

Use predecessor q + 1, depth 1, nodes 1 for A and predecessor q,
depth 1, nodes 2 for B. Only the core projection is needed for B.
Transport any cursor difference on the success side by congruence.
Never extract a child, token or entry by evaluating a concrete lookup,
matching a parser result or projecting through a looked-up value.
Supply literal witnesses on the right of equalities. If a projection
is needed, transport the equality with congrArg on abstract data first,
then reduce the projection of the constructor. In particular neither
`child.nodes`, `child.depth`, `sep.token.start` nor the inserted list
may force a recursive call. Do not use lookupEntry or expected as an oracle.

Build the two existing symbolic proofs inside out. Bind each member
theorem application with `have h := ...` and explicit inputs and outputs,
leaving only the private-headed type inferred. Pass h directly to the
next law. No goal-driven search across parser applications, broad simp,
concrete reader unfolding or reflexivity on a walk.

| Law | f | Other arguments in signature order before proof premises |
|---|---|---|
| wireMemberKeyRefuses | q + 1 | 1, 2, [K], L10, .duplicate, 10 |
| wireMoreRefuses | q + 2 | 1, 1, [], L1, L5, L6, L9, L10, K, 2, 1, [], C9, .duplicate, 10 |
| wireObjectRefuses | q + 3 | 0, 0, 0, Z1, L1, .duplicate, 10 |
| coreMemberInsertRefuses | q + 1 | 1, E, true, L10, L19, L20, L23, K, .str B, ⟨1,1,[]⟩, .duplicate, 23 |
| coreMoreRefuses | q + 2 | 1, [], false, L1, L5, L6, L9, L10, K, .str A, 1, 1, [], E, .duplicate, 23 |
| coreObjectRefuses | q + 3 | 0, 0, Z1, L1, .duplicate, 23 |

Thus root, first members, first child and comma tail, second core child
use q + 4, q + 3, q + 2, q + 1 respectively. At q = 21 these are
25, 24, 23, 22. Wire stops at the second key before its colon. Core
holds close 23 after B and refuses at insertion. Preserve exactly
wrControlEscapedDuplicateFuel, both wrJEscapedDuplicate*Walk fuel-only
rewrites, wrJEscapedDuplicateStart, both wrJ*Refusal applications and
wireDuplicateControl/coreDuplicateControl. The external results remain
`preflight 65536 b = .refuse .duplicate 10` and
`parseCore b = .refuse .duplicate 23`. No argument about monotonicity,
short fuel or successful parsing is required.

## Review, cost and rollback

1. Independently review the signatures against Readers 120–161 and
   189–239, the byte table against Controls 747 and the two chains
   against 799–840. Extend the existing V1 → V2 → V3 declaration and
   assertion ledger with file, line, expanded type, visibility, uses and
   body delta. Inventory all additions separately, including generated
   declarations. Keep the six public fixture symbols, all 38 V1 fixture
   statements, 707 additional V2 statements and all V3 helpers. Review
   the seven Readers proofs together before freezing that import once.
2. Coordinator first obtains a direct positive for the changed complete
   Readers with unchanged upstream dependencies. This edit invalidates
   Readers, both fixture entries, Object and all diagnostics and controls
   covering that source transitively, even where theorem statements used
   by consumers are unchanged. Each affected entry pays dependency audit
   and replay cost again. Document, Variables and independent Map are
   reusable only with identical full keys and intact passing logs.
   Reconcile wider shared input lists too. A subsequent Controls-only
   repair leaves Readers stable if its key is unchanged.
3. Review the actual private facts and both proof bodies. Under the
   parent plan's isolated real-module snapshot rules, request sequential
   guarded diagnostics for the repaired wire closure through its V1
   wrapper, then the union with core through its V1 wrapper. Include
   exactly the needed definitions, steps, proofs and imports, with a
   range/omission manifest and separate keys. Keep the candidate whole.
   Stop on the first error, pressure or growth signal. No old-prefix
   probes, mass rewrite or full-owner capacity trial. Only after both
   diagnostics and independent review consider another control separately.
   Reuse the refusal propagation shape where applicable. A different
   terminal branch needs its own reviewed premise and proof.
4. Keep the existing two-slot coordinator, 180 seconds including imports,
   footprint guard, earlier rapid-growth stop, process-group teardown and
   retry rules unchanged. Preserve command, commit, source bytes, full
   transitive key/preimage, toolchain, options, Raven revision, samples,
   last audit, cleanup, numeric raw and final exits, complete persistent
   log path, length and digest per invocation. No option, budget, trust
   or tooling changes. Missing, incomplete, aborted or timed-out evidence
   stays open. Never repeat a timeout at the same limits.
5. Retain separate Readers and Controls diffs and evidence. On a local
   failure hold the last reviewed increment and repair only the failed
   join after review. If the boundary is rejected, withdraw dependent
   Controls changes first and then the additive Readers block, preserving
   unrelated work and all evidence. Reconcile restored bytes and keys
   before reuse. Restoring V3 leaves the refusal gate open. No automatic
   rerun, alternate reader or visibility workaround.

Diagnostics cannot discharge delivery. Carry forward the entire parent
acceptance ledger and its resource and layer precedents. Require the
coordinator's unchanged formal.py Raven lean prove route, unique imports,
all direct targets on the final reviewed commit, exit zero, warnings as
errors, definition and code replacement audits, kernel replay and positive
per-entry axiom audits allowing only propext, Classical.choice and
Quot.sound. Preserve registration checks, all six Map and nine Object
prints, 33 A and 95 B clean comparisons and all 98 negative pairs with
196 exact mapped errors, including wrong oracles. Preserve every original
bound, seeded case, mutation closure and replay. No inferred pass from
an imported audit or prior snapshot.

The only additional mathematical obligations are the stated Lean proofs
and private facts. No new state machine or exact algorithm, model, ABI,
allocation or native test surface arises. Keep savedObjectPrefix and
savedObjectWalks, D, SoundText, ByteWitness, storage and writer review
unchanged. Plan data remains borrowed through use, flowplan owns the
pair arena, execute owns scratch, tokens borrow b and decoded values
live in scratch. All existing fault, cleanup, holds 2–4, native matrix,
package/importer, safety, formal, independent review, integration and
release gates remain required. This design supplies no execution result
or resource guarantee for the repair.
