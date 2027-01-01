# From saved Wrike variable bytes to a typed object

## Decision for review

Take only [remaining hold 1](wrike-envelope-correspondence.md#remaining-independent-holds)
at `535ddb385e0e13b3f89f705d8b308e9108721a7b`. The first deliverable is
a decimal token with its untouched delimiter, complete signed consumption
and exact core tag. The second composes that result with the reviewed
string reads to prove both passes over the **same b** through the successful
`vars.(json.Object)` check in [execute](../../odin/connectors/wrike/reader/query.odin).
Stop before initializing the envelope. These are proposed Lean results
under successful storage, with a separate source correspondence review.

Append private declarations immediately before `end WrikeVariables` in
[WrikeVariables.lean](../../odin/flowplan/proofs/WrikeVariables.lean).
Keep its sole import [WrikeDocument](../../odin/flowplan/proofs/WrikeDocument.lean),
all existing declarations, visibility, literals, controls and audits.
One proof owner integrates the increments in order. No Odin edits, new
package, exports, bindings, runtime parser, switches, dependency changes,
new validation or scheduling tools. These bounded computations need the
Lean obligations below. There is no new state machine or Quint obligation.

### Starting evidence

The supplied `.riela/incoming/review-wrike-saved-occurrences.json` covers
`01d7410aa`. Its CR finding is addressed at the base above per
`review-wrike-cr-proof-controls.json`. Keep the distinction between
backslash followed by CR or CR LF (invalid in .JSON) and escaped letters
r and n (valid). The latter review permits native test authorship only.
The supplied reports give these historical results under
`/Volumes/NVME 4TB/builds/noko-slices/slots/evidence/`.

| Incoming record | Exit | Complete log relative to that directory |
| --- | --- | --- |
| wrl151.log, 1452 declarations and 807 theorems | 0 | `5e69853ba87e.6mizkyru/output.log` |
| wrmut152b.log and wrmut152b.raw.log, ten scalar reader mutations and two wrong expectations | 1 expected, 24 specified diagnostics | `755d06f341cc.l4p424xq/output.log` |

Keep wrmut152 uncredited (unused variable and wrong diagnostic count).
No external log or digest was independently verified here. No regression,
native, object, integration or release verdict follows.

## Consumer and invariant

Retain [the variable contract](wrike-variable-image.md#observation-and-owners)
and [selection protocol](wrike-validation-strategy.md) in full. The
[flowplan caller](../../odin/flowplan/native_wrike.odin) takes the successful
Read arm of wrike_selection and operands.direct_request. Reader.Request
aliases reader/request.Request, with op spec.ID, target spec.Target,
page_size int, cursor and destination strings and zero Filters here.
The owning [builder](../../odin/connectors/wrike/reader/direct/build.odin)
is reached via reader.direct. Keep the same Select, grants, single true,
empty operation, zero override, sink grant and allocator into validate.
Its probe sets tenant to "tenant", installs its authorizer and clears
resolve. Preserve execute's nil query/authorizer, empty document, either
length over 65536 and nonempty invalid operation refusals. Empty variables
bypass parsing outside this image. Neither REST builder nor wire.envelope
participates. Keep both schema callers, earlier diagnostics including
Invalid_Value at operands, effects and all modes untouched.

The existing types use `Bytes := List UInt8` (B below), `R.kind : Kind`,
`R.size : Int` and `R.id`, `R.cursor`, `R.destination : Bytes`.
With `u : Inputs V`, `v : View V`, `s : Selection Options`, `r : Request R`,
take precisely `saved : D (upstream u) v s r`, `t : Ranges` arbitrary and
`sound : SoundText u`. Expanded hypotheses are

```lean
wrikeSelection (upstream u) v = some s ∧ s.parsed.isRead = true ∧
  directRequest (upstream u) s = some r
∀ x, u.utf8Valid x = true → CanonicalUtf8 x
```

Use frozenSourceTextSound for the frozen callback. D alone still admits
malformedSaved. No UTF-8 assumption on Select, no new constraint on
selectRest, parseUInt10 or printable ranges. Use savedGuard and savedFacts
for target, ID 1..512, cursor ≤4096, destination iff download with matching
safe sink (≤1000 and components ≤255), and paging. Only tasksList permits
size 0..1000 or a cursor. An explicitly supplied size is 1..1000.
The CLI's parse_uint input spelling need not equal the emitted decimal.

Destructure savedOccurrenceReadback once. Retain its full conclusion

```lean
∃ op i b, r.readerOp = some op ∧ ByteWitness (upstream u) r s.fields op i ∧
  buildVars u (scalar t) r = some b ∧ varImage (scalar t) r = some b ∧
  buildVars u (specifiedScalar t) r = some b ∧ varImage (specifiedScalar t) r = some b ∧
  0 < b.length ∧ b.length ≤ 65536 ∧
  let pieces := locateFrame t [] (savedFrame op r.tail)
  ((pieces.filterMap LocatedPiece.stringPlacement).map StringPlacement.original =
    usedStrings r) ∧
  pieces.filterMap (fun p => p.piece.name) = savedKeyOrder op r.tail ∧
  FrameOffsets t 0 pieces ∧ ∀ p ∈ pieces, LocatedRead t b p
```

Use Option.some.inj on the specified image and savedFrameImage to get
`b = frameBytes t (savedFrame op r.tail)`. FrameOffsets gives inequalities,
LocatedRead on raw pieces gives only decomposition. Neither proves a
number read, contiguity of a token walk, source validity or EOF. Keep
orderedStringOffsets, locatedStringReads and savedStringPositions.
Add the new conclusions **inside** this existential, or prove a lemma
parameterized by those very witnesses and apply it there. No fresh
serialization, searched offsets or unrelated successful request.

## A. One number, independent of object structure

The new signatures below are contract sketches. Use a small token kind K
with openBrace, closeBrace, colon, comma, str, integer, float and eof,
and Tok with kind K, raw B and start Nat. A successful ordinary token
has nil error, eof denotes kind and error EOF. Represent invalid number
separately from success. Unsupported cases outside the projection earn
no native refusal claim. Use mathematical integers with explicit range
proofs at every cast. J has constructors `str B`, `integer Int` and
`obj (List (B × J))` for the reachable union arms. Record insertion
order as proof data.

```lean
scanDec : Nat → B → Option (Tok × B)
readI64 : B → Int × Bool × Nat
shortSigned : B → Option Int
readU128 : B → Nat × Bool
coreInt : B → Option J

pageNumber (n : Int) (lo : 1 ≤ n) (hi : n ≤ 1000)
    (a : Nat) (d : UInt8) (sep : d = 44 ∨ d = 125) (z : B) :
  let w := decimal n.toNat
  nWrites n = some w ∧ 1 ≤ w.length ∧ w.length ≤ 4 ∧
  scanDec a (w ++ (d :: z)) = some (⟨.integer, w, a⟩, d :: z) ∧
  readI64 w = (n, true, w.length) ∧ shortSigned w = some n ∧
  readU128 w = (n.toNat, true) ∧ coreInt w = some (.integer n)
```

Here a is the incoming byte position, never the end. Also prove the
empty-tail case. Do not generalize to arbitrary adjacent bytes as for
scanQ. A digit extends the run and dot or E/e changes the scan.
Readers take actual bytes without n, width hints, writer, frame or table.
Apply the last four conclusions to the returned tok.raw by substitution.

1. Use nExact for bytes and width only. Invert decimalDigit using
   48..57 and subtraction after widening. Prove nonzero first digit,
   all digits and base-ten left-fold value by decimalLoop induction with
   sufficient fuel, joining the quotient and remainder by ten. Alternatively
   split 1..9, 10..99, 100..999 and 1000 via integerSuffix and its proved
   equality. Prove each consumed prefix has value ≤ n.toNat and index
   equal to digit count. No thousand-way unfolding.
2. Follow core-json/tokenizer.odin get_token_or_comment and scan_decimal
   with .JSON, parse_integers true and validated false. Start at a digit,
   count one, run digits_end from a+1, take the maximal slice. Enforce
   `first_digit != '0' || int_digits == 1`, nonempty fraction after dot
   and exponent digits after optional exponent sign. Both flags are false
   here. Prove the next offset a+w.length and untouched separator.
   For `b = p ++ w ++ (d :: z)` take a=p.length, prove drop then take
   yields w and dropping to the end yields d::z. Apply at pageFrame's
   raw decimal before the separate close, or inside its decimal-plus-comma
   raw piece. The outer close remains after the page close.
3. Prove the scalar digit predicate and first-stop result. In digits_end,
   even a one-digit token can have eight more bytes available. For the
   guarded little-endian u64le load, y clears the high bit per lane.
   Adding 80 or 70 to y cannot carry to another lane. The inverted first
   high bit, second high bit or original high bit marks exactly bytes
   outside 48..57. Prove this lane arithmetic and first marked index,
   then the byte tail. The actual unaligned load, mask packing, trailing
   zeros shifted right three and move_to correspondence require source
   audit unless separately refined. A delimiter within three further
   digits suffices for the generated case.
4. In [wire.value](../../odin/connectors/wrike/wire/wire.odin) the call
   selects native-core/strconv/strconv.odin
   `parse_i64_of_base(str: string, base: int, n: ^int = nil) -> (value: i64, ok: bool)`.
   Track value, i, digits and remaining s. Base 10 positive cut and lim
   are 922337203685477580 and 7. Check before multiply/add, break on
   excess or nondigit. Each ASCII rune uses one byte. No sign or underscore
   branch is reached, though strconv allows them. With digits positive
   set s to s[i:], otherwise restore str. Prove `len(s) == 0 && digits > 0`
   and deferred `len(str)-len(s)`. Wire ignores the value and requires
   **both** ok and consumed == len(first.text). Do not feed it the suffix.
5. Independently follow core-json/unmarshal.odin parse_integer. Rule out
   hex_number_digits, negative, empty, >18 digits and nondigit fallback.
   Fold bytes in u64, prove each product and addition fit, widen to i128.
   In parser.odin parse_value advances first, then calls parse_integer
   and evaluates parse_unsigned_integer in the if initializer **even on
   signed success**. Prove its decimal parse_u128_of_base result with
   the same cut/lim lemma at max(u128), no leading plus or hex. Model
   selection by `!ok && uok`, prove false, then exact narrowing
   `Integer(i)` to i64. Core has no general failure return on two false
   flags here. shortSigned none can mean outside this fast path. Never
   infer safety for arbitrary JSON numbers from this lemma.

## B. Two passes over the same source

Keep the actual APIs, including explicit .JSON despite the JSON5 default.

```odin
wire.parse :: proc(source: string, limit: int, allocator: mem.Allocator) -> (json.Value, bool)
wire.value :: proc(t: ^json.Tokenizer, first: json.Token, depth: int, nodes: ^int, allocator: mem.Allocator) -> bool
json.get_token :: proc(t: ^Tokenizer) -> (token: Token, err: Error)
json.parse_string :: proc(data: string, spec := DEFAULT_SPECIFICATION, parse_integers := false, allocator := context.allocator, loc := #caller_location) -> (Value, Error)
```

Use the following small functional interfaces. A cursor C is a byte
offset and the remaining B. Look contains the current Tok and C just
after it. Log is a list of object-entry events `(depth, decodedKey, localCount)`
in key encounter order, with one-based container level and count after
accepting the key. It is ghost data. W carries nodes on exit, peak
container level and Log. P carries restored depth, peak and Log. Peaks
include the incoming level. In core record the entry at key read, then
prove its matching insertion after the child. A separate ordered list
per J.obj records successful inserts. Use a small explicit result type
`Step α` with success α, refusal with site, and outside (unsupported
projection or insufficient fuel). Refusal sites distinguish at least
guard, token, count, depth, key, duplicate, separator and end per pass.

```lean
next       : C → Step Look
wireValue  : Nat → Nat → Nat → Look → Step (W × C)
coreValue  : Nat → Nat → Look → Step (J × P × Look)
preflight  : Nat → B → Step (W × Tok)
parseCore  : B → Step (J × P × Tok)
wireObject : Nat → B → Step J
expected   : ReadOp → R → J
```

The Nat arguments are fuel, incoming container level and (wire only)
incoming nodes for the value readers, byte limit for the wrappers.
Use structural fuel from source length with a proved bound, e.g. one
unit per consumed token with separate structurally decreasing loops
or a linear allowance for transitions. Prove progress and sufficiency
for both passes. No indices or fuel derived from the answer. Limit
core depth at the frozen default 128. wireObject sequences preflight,
fresh parseCore and the reader's object assertion. Keep the assertion
distinct from wire.parse success. No observer gets op, r, pieces,
expected keys, generated token lengths, decoded values or a split tape.

### Composition laws

* At every step with `b = p ++ rest` the cursor is `(p.length, rest)`.
  Prove next consumes exactly the observed slice after any skipped JSON
  space, tab, CR or LF. For b no external whitespace occurs. Prove a
  gapless partition starting at zero and ending at b.length, including
  each single byte 123, 125, 58 and 44, the raw token and its exact
  suffix. Project the same partition on both walks. String punctuation
  stays inside scanQ. Use LocatedRead and literalKeysRead at the actual
  offsets, qExact and savedRead for suffix extension. Reuse A only
  with its separator condition. No inference from a bag of token hits.
* For a value span x followed by z, wireValue receives the already fetched
  first token and leaves C at z. coreValue begins at that same Look
  and returns **next at z** as lookahead, so its tokenizer may already
  be past the separator. Require that lookahead to exist in the projection.
  For each atom prove these laws and one node charged. Lift through one
  member, a second member after comma, and a surrounding object. Use
  generic member loops with fresh local keys and no saved-shape cap in
  their code. Prove one- and two-member corollaries once. Thread the
  ending cursor, nodes and local count, concatenate logs and take max
  of peaks. Preserve the parent keys across nested reads. Instantiate
  separately for scope, page, listing root, gets and download.
* For both wrappers prove a final Tok of kind eof, raw [], start b.length
  and actual .EOF error. get_other_token also returns .EOF on NUL with
  offset at that byte. For a trailing NUL the tokenizer can advance
  past it. Wire tests `ended != .EOF || last.offset != len(source)`
  and refuses. Core at_end checks current kind and **all bytes from
  its offset** are zero, so accepts trailing NULs alone. Do not replace
  either with an empty remainder check. A second value fails, trailing
  JSON whitespace can pass. Model initial BOM skip in make_tokenizer
  separately from the earlier wire rejection.

### Checks specific to each pass

Prove whole **encoded** b canonical. Induct on QuotedInterior from
quoteBodyInterior. Raw canonical spans use canonicalPrepend, short and
hex escapes (including both units) are ASCII. Add quotes, literal keys,
punctuation and A's digits using asciiCanonical and a CanonicalUtf8
append lemma from canonicalHeadSuffix. Apply frozenUtf8Validity to b
and separately to every decoded key. CanonicalUtf8 (repair x) alone
says nothing about token spelling. Show b starts with 123 and use the
existing positive length and bound. Thus wire's ordered empty, limit,
utf8.valid_string and EF BB BF guards pass before the first token.

Wire starts nodes and depth at zero. Reject nodes == 200000 before
incrementing once per value including the root. Scalars return before
the depth == 32 container check. Keys cost no nodes. For strings check
wireString, with no value unquote in this pass. For integer apply A.
Keep public true/false/null, arrays and full-consumption finite f64
checks unchanged outside the projection. For each object allow immediate
close, otherwise require a well-formed string key, raw length including
quotes ≤ spec.MAX_ID (512), count != 128, successful unquote_string
via coreRead, decoded UTF-8 and unequal bytes against every previous
local key. Append to keys before colon. Require colon, child at depth+1,
then close or comma followed by another key. A trailing comma cannot
restart the empty-object case. Prove the longest generated key token
is at most 15 bytes (`"nextPageToken"`), the local list is Nodup and
its length equals count throughout. Prove equal decoded keys cause
refusal even for distinct spellings.

Core restarts at byte zero via parse_string and make_parser_from_string.
The argument true goes to the tokenizer. Parser.parse_integers is not
assigned there. validated stays false. Follow advance_token, token
errors, parse_object, parse_object_body and parse_object_key (allocating,
not the view helper). Increment depth on body entry, reject > MAX_DEPTH
(`#config(JSON_MAX_DEPTH, 128)`), restore on return before consuming
the close. Expect String and advance, unquote the saved key, consume
colon, recursively parse the element, then map_entry. Require nil
insert_err and just_inserted before storing, reject duplicate independently
at this later point. parse_comma consumes a comma or ends the loop.
expect_closing_token rejects previous comma and requires the actual
close, advancing to lookahead. For a string value advance then coreRead.
Prove fresh insert preserves all previous lookups and increases cardinality
by one. Prove absence for every other key recursively. types.odin defines
`Object :: distinct map[string]Value`, `String :: string`, `Integer :: i64`,
`Float :: f64`. Require exact tagged Value at every lookup, including
the non-nil root Object. Ordered proof lists describe source traversal.
They establish no bucket or enumeration order.

### Exact expected result

Define expected independently from the operation and request by the
table below, using literal byte keys and original values. S means J.str,
I means J.integer and braces mean J.obj with members in the shown order.
For impossible targets use an explicit unreachable case discharged by
Facts.target. Here k is the one key selected by kind. No extra members.

| Read and permitted k | Ordered result | Nodes | Peak |
| --- | --- | ---: | ---: |
| tasksGet, foldersGet, attachmentsGet | {id S(id)} | 2 | 1 |
| attachmentsDownload | {id S(id), destination S(destination)} | 3 | 1 |
| foldersList with accountId, folderId or spaceId | {scope {k S(id)}} | 3 | 2 |
| attachmentsList with accountId, folderId, projectId or taskId | {scope {k S(id)}} | 3 | 2 |
| tasksList with accountId, folderId, projectId or spaceId, neither field | {scope {k S(id)}} | 3 | 2 |
| same, size only | {scope {k S(id)}, page {pageSize I(size)}} | 5 | 2 |
| same, cursor only | {scope {k S(id)}, page {nextPageToken S(cursor)}} | 5 | 2 |
| same, both | {scope {k S(id)}, page {pageSize I(size), nextPageToken S(cursor)}} | 6 | 2 |

Define stats independently from this tree. Nodes are one plus child
sums for objects, one for leaves. Level increases only at containers.
Visit each member before its subtree, numbering locally from one.
For both fields the node totals after root, scope, ID, page, size,
cursor are 1,2,3,4,5,6. The entry levels are 1,2,1,2,2 with counts
1,1,2,1,2. No key counter carries between scope and page. Prove incoming
nodes plus subtree size on exit under the corresponding headroom, with
each intermediate check in range. Bound byte offsets and line/column
arithmetic, lookahead, counts and allocation size expressions before
machine operations. Generated tokens have no raw LF, so line stays one
and column is offset+1.

With `j := expected op r.tail`, `finish := Tok.mk .eof [] b.length`,
`events : J → Log`, `nodes peak : J → Nat` as above, add

```lean
CanonicalUtf8 b ∧ b.head? = some 123 ∧
preflight 65536 b = .success (⟨nodes j, peak j, events j⟩, finish) ∧
parseCore b = .success (j, ⟨0, peak j, events j⟩, finish) ∧
wireObject 65536 b = .success j ∧
(events j).map keyOf = (savedKeyOrder op r.tail).map literal ∧
stringLeaves j = usedStrings r ∧ ExactObject op r.tail j
```

Here stringLeaves is depth-first in source order and excludes keys.
Use `ExactObject : ReadOp → R → J → Prop` for an object root, distinct
local keys, exact recursive cardinalities and lookups against the table,
at most two entries locally and i64 range
for every integer. Include the table's exact totals and the consumption
laws above as companion theorems. Equality to expected alone cannot
establish a check actually ran.

## Witnesses and one-sided controls

Require theorems instantiating concreteSaved and fixtureSoundText for
all ten fixtureBytes and repeatedSaved for the eleventh case. Write
independent expected typed literals, omissions, counts and offsets.
Keep the escaped cursor and destination and the intentionally unvalidated
Select. Cover the eleven allowed scope pairs by the target proof. In

```json
{"scope":{"projectId":"P"},"page":{"pageSize":1000,"nextPageToken":"P"}}
```

the quoted P spans are [22,25) and [67,70), the number is [46,50),
comma is at 50, closes at 70 and 71, EOF at 72. Require both equal
values, different positions, signed consumption 4, Integer 1000, exact
five events and six nodes. For the size-only folder F fixture `1`
leaves both closes. Never derive literal expectations from an observer.

Use one clean equality per case and an isolated, renamed mutation of
one definition and its dependent calls with the identical right side.
Use the smallest observer that exposes the change. Include these controls
in the combined negative copy alongside independent wrong oracles.

| Literal or seeded observation | Clean result and change to detect |
| --- | --- |
| `109,"nextPageToken":` and `1000}}` | raw 109 then comma and full tail, raw 1000 then both braces. Move digit stop or swallow the first delimiter. |
| `9}`, `10}`, `99}`, `100}`, `999}`, `1000}` | integer, widths 1,2,2,3,3,4. Force Float. Also require invalid number for `01}`, `1.}`, `1e}` and Float for `1.0}`, `1e2}`. |
| readI64 on `109`, `109x`, `9223372036854775808` | (109,true,3), (109,false,3), (922337203685477580,false,18). Change consumed by one or allow the overflowing digit. At the wire predicate separately supply (109,true,2) and (109,false,3) for width 3, both false. |
| shortSigned on `109`, coreInt on `1000` | 109 and Integer 1000. Change radix to 9 or inject a string tag. Test the fallback selector separately with signed (7,true), unsigned (8,true) yielding 7 and (7,false),(8,true) yielding 8. Reversing priority is invisible on two equal successes. |
| `{"id":"A","\u0069d":"B"}` | wire duplicate before second colon, standalone core duplicate after B. Compare raw keys in one pass at a time. With second key `"\u0069D"` accept two distinct keys. With `{"id":{"id":"A"}}` accept both local id keys. |
| `{"id":"A",}`, `{"id","A"}`, `{"id":"A""k":"B"}`, missing final brace | require refusal at the corresponding separator/key/close check in each pass. Allow comma before close, replace colon or skip required comma in isolation. |
| `{"id":"T"}` at limit 10 then 9, prefixed EF BB BF, or raw FF inside quotes | accept at 10, reject at 9, BOM and UTF-8 guard refusals respectively. Mutate each guard separately and observe the guard site even if tokenization later fails. Include raw C3 A9 versus escaped \u00e9 as equal decoded key bytes. |
| `{}` followed by space LF, byte 0, or `{}` | EOF at 4 for whitespace. NUL yields EOF at 2 of 3, core alone accepts. Second object fails both end tests. Drop offset check or core at_end separately. |
| full repeated fixture and size-only fixture | change node threading, count keys as nodes, leak local count, omit depth restoration, reverse insert order, drop the second P or mis-tag pageSize. Compare exact results or events independently per pass. |

For small threshold controls call the actual modeled helper with a
reachable local state. At 199999 prior nodes a string consumes the last
slot, at 200000 it fails. At incoming depth 31 wire accepts `{}`, at
32 it refuses that object but accepts a string. Core accepts `{}` at
127 and rejects at 128. Test the key guard on raw quotes around 510
and 511 ASCII bytes and with 127 and 128 distinct prior keys and a fresh
key. Mutate each boundary by one. Keep seeded tests distinct from whole
public calls. Wrong oracle examples are consumed 3 for `1000` and five
nodes for the full repeated fixture. Include positive byte and tag checks
for `{"id":"A","destination":"/tmp/a\"b\\c"}`. Zero and 1001 are outside
nWrites, yet valid JSON integers. Reversed distinct keys can parse but
fail the generated order assertion. No new public rejection rules.

## Ownership, evidence and remaining decisions

* Lean proves the bounded observations. Independently review each
  definition against the pinned source and the actual caller. The
  plain_run_end load/masks, digits_end machine operations, base-16
  conversion on tokenizer-checked hex, UTF-16 pairing, UTF-8 tables,
  rune and byte iteration, integer widths and casts, map equality,
  insertion and union representation remain source or runtime obligations
  wherever no refinement exists. wireString assumes scanned tokens,
  coreRead none is a proof observation, and no public bool identifies
  a private error site. Preserve the CR witnesses, malformedSavedRepair,
  literal U+FFFD and lone-unit controls.
* Assume stable borrowed plan data through synchronous use before release,
  successful exact writes and allocations with a valid allocator, fresh
  maps and faithful storage. Preserve direct's 16777216 cap, sticky
  failure, partial false pair, immediate number failure, discard on false
  and suppression of validate. Flowplan's dynamic arena owns the pair.
  Execute owns a second arena and sets context.temp_allocator to scratch.
  parse_string sets context.allocator to its allocator. Token slices
  borrow b. Preflight decoded keys and core's separately allocated keys,
  strings, maps and partial objects stay within scratch lifetime. Destroy
  each arena on every exit. Neither dynamic_arena_init explicitly uses
  the supplied backing allocator. Caller-only injection cannot settle this.
* Keep the [fault work](wrike-envelope-correspondence.md#lifetime-and-refusal)
  separate. Audit unchecked make(Object), bytes_make errors, clone n+1
  and shortened escape buffers, iteration cleanup before key/element
  transfer, map_entry errors, body and closing errors and destroy_value
  on trailing input. Never free a borrowed or shortened view as an exact
  owner. Preserve allocation and resize sweeps, ambient backing, response
  ownership, failures and no effects. No all-fault refusal theorem here.
* After independent design review do A first. In parallel the source
  audit, independent fixture expectations and already authorized external
  string and wire tests can proceed with separate ownership. Keep
  [the entire native matrix](wrike-envelope-correspondence.md#native-evidence-after-proof-review),
  including all sizes, real limits and refusal paths, standalone core
  comparisons, alignment and a moved scan stop (PlainEnd only changed
  the slice), low-unit advance followed by text, real key unquote,
  duplicate and integer controls. No native work in this design.
  B can prepare UTF-8 and object lemmas independently of A's internals.
  Integrate only against its proved interface. No parallel edits to the
  same proof file. Require independent implementation and evidence review.
* Coordinator owns formal execution and both shared heavy slots. Group
  decimal lemmas and literals in one positive check at the A checkpoint,
  then the changed complete module at B. Group independent negative
  controls in one isolated copy per reviewed input set following
  wrmut152b. Reuse the original definitions, append renamed variants
  before namespace end, verify each single change and dependency closure.
  Require clean originals and exactly the intended failing equalities
  with mapped line numbers and diagnostics (the supplied version gave
  “Not a definitional equality” and “Type mismatch” per rfl), exit 1
  for that negative run only. No extraneous diagnostics, truncation,
  compilation failures, timeout or crash count. Positive exit 0 requires
  complete definition and axiom audits, only propext, Classical.choice
  and Quot.sound. No sorry, admit, new axiom, unsafe shortcut or
  native_decide. Keep every prior proof and mutation gate.
* Use the existing formal.py Lean prove route with the 180-second bound
  and wrl151 input set, including transitive WrikeDocument, all prior
  design and Odin inputs, toolchain.log, all frozen core sources and
  engine files. Explicitly add this design, reader/direct/build.odin
  (the forwarding query file alone misses the writer), reader/request.odin
  and reader/result.odin. Bind selected runtime dependencies, compiler
  options including JSON_MAX_DEPTH, tools, pins, original and changed
  proof and control sources. Match incoming core-json and native-core
  copies against the selected manifest, including tokenizer, parser,
  types, unmarshal and strconv/strconv.odin. The supplied toolchain is
  dev-2026-12-nightly:709b1cf, manifest digest
  `f58bbff866325af0ef0f417420dd9e6832509ab98fb24dde80a11c7765b37512`,
  historical Raven `9fb5bc05a5e8e5299daec843e15e59b1f72c0258`.
  Bind each result to the reviewed commit, full key, command, actual
  numeric exit and complete persistent log path. Reuse intact identical
  evidence, never repeat unchanged checks or an identical timeout.
  Drift, missing inputs or incomplete evidence leave the gate open.
* Holds 2–4 and [all coordinator gates](wrike-validation-strategy.md#coordinator-acceptance-still-open)
  remain independent. Prove reflected scratch envelope spelling and
  map orders later, allowing both orders independently for each pair.
  Never splice b. Retain the actual mount and pinned F
  `5d798bf55b7e1a75a92e1d21e7cb6690c3e83d3f` decoder, separate O evidence,
  resource and transformed query bounds, selection, coercion, both
  request decodes, grants, exclusive download, sink, dry result and
  untouched oracle comparisons. No authorization follows here.
  Preserve the [dependency findings](wrike-envelope-correspondence.md#why-this-path-is-still-on-the-critical-path),
  parent reader and vendor edges, exact closure and private copy checks,
  graph and CLI locks, converter controls, safety, modes, package and
  importer checks, both architectures, offline tests, proofs, invariants,
  refutations, replays and final full and release suites. Zero imports
  removed. No implementation or verification performed in this design.
