# Wrike scalar bytes at the return from direct

## Decision and boundary

Propose two scalar lemmas and one application of the existing framing
theorem. Baseline Noko `aedc7690e6693ec73628ba22a825e5792bfa20e2`.
[Saved variable bytes](wrike-variable-image.md#small-proof-before-odin)
leaves the spelling and success of Q and N open.
[WrikeVariables](../../odin/flowplan/proofs/WrikeVariables.lean)
proves framing for abstract whole-call observations. Its ten witnesses
exercise seven operations and four page layouts. In particular
`fixtureNumber 42` gives "1", and `fixtureQuote` special-cases just two
strings. They are valid fixture observations and would be false general
encoders. Keep those witnesses and both independent framing definitions.

Stop before `reader.validate`. No change to production, packages, ABI,
bindings, validation, scheduling or the proof gates. No new state machine
or Quint obligation. The only new exact calculations are the scalar byte
functions below. There is no claim about parsing back, envelope order,
GraphQL, authorization, diagnostics equivalence or end-to-end behavior.

## Existing call boundary

In [native_wrike](../../odin/flowplan/native_wrike.odin) and
[query](../../odin/connectors/wrike/reader/query.odin), retain these calls
and the successful read branch in order.

```odin
plan.wrike_selection :: proc(v: plan.Wrike_View) -> (spec.Selection, bool)
operands.direct_request :: proc(s: ^spec.Selection) -> (req.Request, bool)
req.valid :: proc(r: req.Request) -> bool
reader.direct :: proc(r: reader.Request, selection: string, allocator: mem.Allocator) -> (document, variables: string, ok: bool)
json.marshal :: proc(v: any, opt: Marshal_Options = {}, allocator := context.allocator, loc := #caller_location) -> (data: []byte, err: Marshal_Error)
wire.put :: proc(b: ^Buffer, parts: ..string)
```

The last two signatures use their defining packages' local names.
`reader.Request` aliases `req.Request`. The local `write_json` passes
`value: string`, options `{}` and `b.data.allocator`. The size call passes
`r.page_size: int`, `{}` and the direct allocator, also used to initialize
the buffer. Observe all returned bytes on nil error, including both
quotes for Q. N has no quotes. Neither includes a terminator.

Use exactly `D (upstream u) v s r` from the reviewed proof. Require
selection success, Read and successful direct request of that selection.
Keep version, account, option visibility, spelling, scope, target,
containment and all earlier guards. Filters start zero. Only these
variable scalars are used.

* Every target ID is 1–512 ASCII letters, digits, hyphens or underscores.
  This includes the Tenant scope ID, distinct from the saved profile.
* Only Tasks_List can have size or cursor. Size zero means omission.
  A seen size still goes through `strconv.parse_uint(text, 10)`, success
  and 1–1000 before conversion. N consumes the value. Do not infer a
  grammar or full consumption from the output. A present cursor has
  1–4096 bytes passing `spec.text`.
* Only Attachments_Download has destination. The seen equal sink and
  `spec.safe_path` enforce 2–1000 bytes passing text, leading slash,
  components of 1–255 bytes other than dot and dot-dot. Sink itself
  is never marshaled into variables. Standalone request validity only
  checks destination presence here. Public filtered calls are outside D.

Actual text requires `utf8.valid_string` and excludes bytes 00–1F and
7F. C1 scalars encoded as UTF-8, marks, noncharacters and literal U+FFFD
can occur. Residual Select, even scan-admitted malformed bytes, affects
the document only. In Lean `Inputs.utf8Valid` is arbitrary and the
fixture predicate checks ASCII only. D alone cannot imply canonical
UTF-8. For example a predicate accepting FF permits a one-byte FF cursor
in the abstract request. Prove the Q bound even there. Use actual
validity separately to exclude replacement of malformed input in saved
variables. Keep `selectRest` and `parseUInt10` abstract as before.

## Frozen source observations

The supplied toolchain record identifies `dev-2026-12-nightly:709b1cf`
under the `dev-2026-12` pin and reports executable SHA-256
`5b09fae2e18af1c678cc3a3493ccdf57a071921587bb56c0eb190f6915c3a222`.
The short revision alone cannot identify the core. These are SHA-256
digests of the supplied file bytes relative to Odin core, with no text
conversion. The executable digest is reported evidence only.

```text
a6037f96f901ce738f508e565161d594b7a9b18244605a9fd504429a4aade292  encoding/json/marshal.odin
caa2948fc2486225371684891de235da6a20794ff52a721c57ecdaacf48ebd18  encoding/json/types.odin
66edb4e069dfb5892104df629a8c7af956576fd66031eb81c0eb8f69a7dc07f5  io/conv.odin
799eddfe3119a8481945ac72d732b8125df4df23bf4706133f76e654d73be85a  io/io.odin
79ab2b0b61335a123505275a353706d94469902d5fbd21eb2fe3909656598900  io/util.odin
a61c0d1138893b2dfc26008c144c82956d2eb84a3b0104dea32f69667efbc243  strconv/integers.odin
804deaac241aa02dde54f002f6452a39b67d29048ba1722fc8b3013718ff4fea  strconv/strconv.odin
2075a7d548f7d3634ee352101042fbd65718ed568b03a1726fc4e54e32065720  strings/builder.odin
818c48441f21363b4adf60bdc68244246425cf123b6af3fe31644f4c1409c80d  unicode/generated.odin
1a8c46dbf63c368790b2b6d75633f0880ebf9c80f606e20e5490f9e42affdd79  unicode/inrange.odin
000352193716cab713db6fa1e4e37a328a8bb130eeccd2ae75cbfabadaaf9cde  unicode/letter.odin
de1380ccebe5f6f735a980020e219e31e5edf32e99bf8ff8dc2a0ca082d0eb45  unicode/tables.odin
5357bde8683a610a5da328bf52971767de148a9b2fc4dd57a62303ff1e9615dd  unicode/utf16/utf16.odin
bf0262e9b79c178e400a7544118633a5edf5141543746efb5bb5d4e1fed22a11  unicode/utf8/grapheme.odin
ca68014cda50e451fa0dbec643142865fe0ca89a792e76eafcc203326d54004a  unicode/utf8/utf8.odin
```

Assume the same inputs at execution, correct reflection of non-nil
boxed string and int, no matching global user marshaler, unchanged
tables and digits throughout, and normal compiler, runtime, copy and
allocator semantics. Check these independently on Darwin arm64 and
amd64. Both require 8-bit bytes, signed 32-bit rune, 16-bit u16,
64-bit signed int and lengths, 64-bit u64 and 128-bit u128/i128.
The supplied core subset does not establish runtime behavior or binary
provenance. Reopen on drift. `_marshal_to_writer` checks nil and custom
dispatch before type dispatch. Zero options select JSON, no pretty
printing, no hex. No map, key, float, rune-as-value or cstring branch.

### N, successful writes

`write_integer` uses `cast_any_int_to_u128`'s int case, a 40-byte output
buffer and `write_bits_128` with base 10, signed true, 8 times reflected
size, digits 0123456789 and nil flags. `is_integer_negative_128` at 64
casts to i64 and takes absolute value through i128. Every conversion is
exact here. No minus, plus or prefix. The 140-byte scratch and ten
digits satisfy the fast path. `_write_digits_128` skips the large
division loop and delegates to u64 `_write_digits`. For n ≥ 100 put the
two digits of n mod 100 at the end, tens first even for 00, then divide
by 100. At most one iteration leaves 1–10. The final value below 100
takes two digits if ≥ 10 and one otherwise. Scratch indices stay in
136–139 for writes. Copy the populated suffix. The ignored optional
copy success is true because 1–4 fits 40. One `io.write_string` emits
the result. This argument excludes negative, zero and oversized calls.

### Q, successful writes

`write_quoted_json_string` writes 22, loops over the remaining bytes,
then writes 22. ASCII consumes one. Otherwise `decode_rune_in_string`
uses the byte decoder. C2–DF, E0–EF and F0–F4 start widths 2, 3 and 4.
Require 80–BF continuations, narrowing the second byte for E0 to A0–BF,
ED to 80–9F, F0 to 90–BF and F4 to 80–8F. Join the low 5, 4 or 3 lead
bits and successive six-bit payloads. These are also the acceptance
checks in `valid_string`. Empty stops the loop. Invalid leads (including
F5–FF despite the table comment), truncation or bad continuation return
U+FFFD at width one. The lead mask relies on signed rune shifts.
Reprocess the suffix, consuming only that first byte. This path calls
the encoded rune helper directly. Valid EF BF BD consumes three and
goes through the ordinary JSON rune branch. Both emit EF BF BD here
because the So range FFFC–FFFD prints. They cannot be distinguished
by the emitted bytes. Invalid rune arguments to the lower JSON helper
recurse on replacement, unreachable from a successful scalar decode.

`write_json_escaped_rune` uses this priority.

1. Double quote gives 5C 22 and backslash gives 5C 5C.
2. Printable scalars use `io.write_encoded_and_escaped_rune` with quote
   zero and nil options. Its ten-byte scratch calls
   `strconv.encode_and_escape_rune` and `_write_rune`. Backslash was
   handled already, HTML-safe and ASCII-only flags are off, and the
   same print test succeeds. `utf8.encode_rune` writes 1–4 bytes, so the
   asserted copy succeeds. Slash, apostrophe, space, less-than,
   greater-than and ampersand remain literal. No normalization.
3. Below 32 use 5C followed by b, f, n, r, t for 08, 0C, 0A, 0D, 09
   respectively, otherwise ASCII `\u00` and two lowercase hex digits.
   These and DEL are outside saved text.
4. Other nonprinting BMP values give 5C 75 and four hex digits from
   `strconv.digits`, shifts 12, 8, 4, 0 masked by 15. This includes
   `\u007f`, `\u00a0`, `\u0300`, `\u2028`, `\u2029` and `\ufeff`.
   Above FFFF, `utf16.encode` has two slots for one scalar and fills
   both. For d = c − 10000 hex, emit the same six-byte form first for
   D800 + floor(d / 1024), then DC00 + (d mod 1024). The ten-bit masks
   fit, and the ignored count is two. U+10FFFF gives `\udbff\udfff`.
   Printable U+1F600 stays F0 9F 98 80.

Freeze printability by data. `utf8/grapheme.odin` aliases
`unicode.is_printable` to the `is_print` logic in `letter.odin`.
Through FF use bit 7 of `char_properties` (20–7E, A1–AC, AE–FF).
Above FF take the union of Ll, Lu, Lo, Lt, Lm, Other_Lowercase,
Other_Uppercase, Nd, Nl, No, Pc, Pd, Pe, Pf, Pi, Po, Ps, Sc, Sm, So,
Sk from `generated.odin`. The extra properties enter via is_lower
and is_upper. Thus even a rule excluding every combining mark fails
at U+0345 (CD 85). `in_range` tries u16 pairs and singles for BMP then
i32 pairs and singles, using predecessor search at stride two or one,
inclusive end or exact singleton, skipping empty arrays. Preserve the
actual Range field bindings. Require audit of lengths, ordering and
nonoverlap within pair arrays before replacing search by membership.
Do not substitute another Unicode database or infer a version from a
comment.

## Smallest pure proof

Use private definitions and lemmas in the existing WrikeVariables
namespace and file to reuse private guards and fixtures. Keep all
reviewed declarations intact. The following are proposed Lean types,
with `Bytes = List UInt8`. No export or native implementation.

```lean
abbrev Ranges := List (Nat × Nat)
qWrites : Ranges → Bytes → List Bytes
quoted : Ranges → Bytes → Bytes
nWrites : Int → Option Bytes
decimal : Nat → Bytes
scalar : Ranges → Codec

qExact (t : Ranges) (x : Bytes) :
  (qWrites t x).flatten = quoted t x ∧
  (quoted t x).length ≤ 2 + 6 * x.length

nExact (n : Int) (lo : 1 ≤ n) (hi : n ≤ 1000) :
  nWrites n = some (decimal n.toNat) ∧
  1 ≤ (decimal n.toNat).length ∧ (decimal n.toNat).length ≤ 4

savedAtoms {V : Type} {u : Inputs V} {v : View V}
    {s : Selection Options} {r : Request R} (t : Ranges)
    (saved : D (upstream u) v s r) :
  AtomsOK (scalar t) r
```

* The sole external scalar data t consists of inclusive printable
  intervals above FF, with singletons represented by equal endpoints.
  Hardcode the small Latin-1 rule in the mathematics. In correspondence
  t means exactly the union specified above. Require an independently
  reproduced interval list from the frozen bytes in coordinator evidence,
  record its digest and compare membership for **every** scalar against
  the pinned predicate, including endpoints and gaps. No vendored tables.
  Universality over t lets Lean establish the algorithm and bound without
  trusting a table import. Only this audited instantiation determines
  actual non-ASCII spelling. An unconstrained predicate or sample list
  cannot discharge that source obligation.
* Model qWrites as ordered writer payloads following the source branches,
  with separate quote bytes, prefix writes, individual hex digits and
  re-encoded printable runs of one scalar each. Define quoted independently
  by splitting off the shortest canonical UTF-8 scalar prefix, or one
  bad byte if none exists. Specify canonical bytes by base-64 payload
  arithmetic on scalar ranges excluding surrogates. Copy printable
  original spans except quote and backslash, use fixed short escapes,
  otherwise lowercase padded base-16 of the BMP unit or the two
  mathematical surrogate units. Substitute literal EF BF BD for each
  bad byte. To make qExact true for arbitrary t, handle width-one
  decoder errors as that fixed payload in qWrites too, justified at
  source by the audited FFFD entry. A valid FFFD follows t on both
  sides. No arbitrary byte-valued escape oracle.
* Prove qExact by induction on remaining byte length. Split by the
  actual lead classes and continuation failures. Show positive progress,
  exact width and inverse payload reconstruction for every accepted
  prefix, and absence of a canonical prefix on rejection. Prove that
  shifted nibbles equal the four padded digits and that the high and
  low masked offsets agree with quotient and remainder. Charge at most
  six bytes for width one (including replacement), six for two or
  three and twelve for four. Add the two quotes once. This also gives
  canonical input preservation on the printable branch. In particular
  IDs only gain the two quotes. The largest Q bound here is 24578.
* Define nWrites by the actual suffix pair and leading group above,
  returning none outside 1–1000 solely to delimit the model. Define
  decimal independently by ordinary repeated division by ten with
  ASCII remainder digits, most significant first and no leading zero.
  Split 1–9, 10–99, 100–999, 1000 and use the quotient/remainder
  identities for the final pair. Prove every digit index below ten,
  exact copy and length. No integer formatter as its own oracle.
* Set `(scalar t).str x = some (qWrites t x).flatten` and
  `(scalar t).num = nWrites`. Obtain savedGuard and savedFacts from
  saved. Split paging on Tasks_List to derive the upper bound whenever
  size is positive. Apply nExact there and qExact to ID and only the
  present strings. Supply the independent quoted and decimal witnesses
  to StringOK and NumberOK. This derives savedAtoms without assuming
  successful observations or any final image. Instantiate
  `generatedDocumentAndVariables saved (savedAtoms t saved)` to obtain
  the same op, ByteWitness on s.fields and b with
  `buildVars u (scalar t) r = some b`,
  `varImage (scalar t) r = some b` and `0 < b.length ∧ b.length ≤ 65536`.
  Rewrite the used projections with qExact and nExact. Retain the
  original 16777216 prefix checks and separate document prerequisite.
  Reuse concreteSaved and require both literal fixture equalities again
  with scalar t for all ten cases, independently of fixtureCodec.

These are pure successful-storage results. The source review must map
each real successful write to its payload, count and order, the integer
copy to its suffix and the builder view to their concatenation. Lean
does not execute Odin. The interval audit, compiler semantics, actual
upstream predicates, allocation and native tests remain separate.

## Failure and ownership

`marshal` takes only the builder result of `builder_make_none`, which
uses fallible dynamic make. It does not explicitly propagate that
optional allocator error. Do not infer a particular initial allocation,
allocator retention on failed make or a guaranteed OOM return from this
subset. Audit the matching runtime and observe first allocation and
growth separately. Require a usable initially empty builder with the
intended allocator for the success correspondence.

`strings.to_writer` converts the builder stream through `io.to_writer`.
The stream advertises Write. `write_byte` and `write_string` reach
`io.write`, which forwards count and error. In `_builder_stream_proc`
the Write branch takes the count from `write_bytes` (dynamic append),
discarding its optional allocator error. A count below the requested
length sets Short_Write, including a partially retained append.
The JSON writers propagate the first error, and `marshal_to_builder`
maps Short_Write to allocator Out_Of_Memory. Other propagated errors
retain their kind. A missing writer procedure would give Unsupported.
A full count alone cannot certify allocator health. Require exact
append semantics and intact prior bytes. The deferred builder destroy
on marshal error attempts delete and clears the buffer even if freeing
is unsupported. It cannot certify release. On success data views
`b.buf[:]` when nonempty. Capacity is lost.

Borrow plan storage through the last synchronous use before release.
Flowplan owns its dynamic arena through validation and destroys it on
every exit. Keep document, all scalar allocations, variable buffer and
partial growth under that lifetime. Copy payloads during put, retain no
stale views across growth and never delete a capacity-less slice or
string as an exact allocation. Preserve the separate reader scratch
and ambient backing discrepancy. No change to allocator policy.

Invalid guard or failed document concatenation returns the empty pair
and false first. A string error latches failed before comma and key.
Later puts do nothing but later marshals can run. An integer error
returns the empty pair and false immediately even after a string error.
Outer wire.put checks remaining capacity per part and latches append
errors separately. A false final result can carry doc and a partial
buffer. Ignore both, short-circuit validation and publish nothing.

Retain generatedVariableFailure and the branch lemmas for their exact
abstract observations. They do not prove failure atomicity of append
or the bytes of a partial write. A value-indexed Codec cannot generally
describe a failing allocation schedule. For example ID and cursor
can both be X and only the second marshal can fail. Never assign both
calls the same failure to claim trace equivalence. Keep such observations
per occurrence in native evidence. No strengthening of the theorem to
arbitrary failures is proposed.

## Acceptance, still open

1. Independently review source dispatch, hashes, table extraction,
   widths, runtime assumptions and both scalar derivations. Coordinator
   checks the Lean increment and axioms before native work. No sorry,
   admit, new axiom, unchecked evaluator shortcut or generated expectation.
   Keep the old document controls and all eleven framing controls
   (scope, page, comma, size, order, destination, escaping, string,
   storage, number, cap). Require one-sided changes to quote priority,
   slash or HTML escaping, print membership, nibble case, surrogate
   order, invalid advance, pair padding and the 1000 boundary to fail
   at the intended equality or independent oracle. Mutating the shared
   table input must be caught by the independent table comparison.
   Compile errors, timeouts and missing evidence do not kill a mutant.
2. After proof review use the external variable_contract lane and
   document_contract precedent. Compare nil/error, lengths and complete
   bytes against hand-authored literals. Exercise real scalar marshal
   separately from selection, direct_request, typed request and direct.
   Check every size 1–1000 with an independent decimal oracle and freeze
   1, 9, 10, 99, 100, 101, 109, 110, 999, 1000 as literals. Preserve
   parse spelling, overflow, zero and 1001 probes at the proper guard.
   Include every ASCII byte, slash and HTML punctuation, literal
   backslash-u versus an actual escape, C1, A0, AD, é, decomposed
   accents, 0300/0345, 2028/2029, FEFF, FFFD, D7FF/E000, FFFF/10000,
   printable supplementary and 10FFFF. Probe stray continuations,
   overlongs, encoded surrogates, truncations and above-limit leads
   directly. For example ED A0 80 yields three replacements inside
   quotes, EF BF BD one. Require malformed cursor and path refusal
   upstream. Never derive expectations from marshal or parsed equality.
3. Keep the entire [fixture and refusal matrix](wrike-variable-image.md#independent-evidence-requested),
   all permitted scope pairs, seen bits, page combinations, Select
   variants, byte and component limits, native mutations and offline
   oracle. Sweep every actual allocation and resize, including short
   writes within escapes, identical ID and cursor, cleanup, suppression
   of validation and no publication. Preserve observed contradictions
   and minimize failures. A mismatch reopens the affected claim.
4. Coordinator retains [all independent gates](wrike-validation-strategy.md),
   including safety, packages, locks, importers, replay, vendor closures,
   both Darwin targets, final and release suites. Bind each result to
   reviewed commit, transitive inputs, source and tool pins, options,
   command, final numeric exit and complete persistent log path. Keep
   proof, mutation, table, execution and failure evidence separate.
   No verification or implementation performed for this design.
