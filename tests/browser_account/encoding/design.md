# Offline AccountBounds encoding comparison

Design only, against `da7016ebebf4cbbc0089c4e6c929a5da27f6e01b`.
The invariant for each reviewed input is that the production length,
return and specified destination bytes agree with its independent literals.
A short encode publishes nothing. The same encoder compares raw credential
IDs and client challenges in `odin/webauth/verify.odin` (90, 107).
Exercise just the codec. Leave verification, registration, assertion,
credential policy and every production source unchanged.

## Authority and review

Use [theorems.json](../inventory/theorems.json) lines 9–60 and 140–202,
[vectors.json](../inventory/vectors.json) lines 76–175 and 1012–2037,
and the [correspondence table](../../../docs/migration/browser-ceremony-models.md#proof-evidence-and-native-correspondence).
Preserve the following SHA-256 pins.

* `odin/webauth/proofs/AccountBounds.lean` — `044102967a09ee261ccbe96913865f770e39b5e6e7ef83a2251a85e22f55d952`
* `tests/browser_account/inventory/vectors.json` — `dbf8aaf8c866064fb46e3bac0e3a5a934d62419ce06a873e35f280cd61f9a717`

Within AccountBounds, `base64url_stream_length` relates sextets and
remaining bits to width, `base64url_capacity_iff` relates width to digit
capacity, `base64url_auth_bounds` covers the numerator and width through
1023 bytes with maximum at least 4094, and `base64url_auth_field_widths`
fixes the three application widths. Preserve the original proof and
`AccountBoundsVectors.lean` unchanged, including the original 15,703-byte
prefix and 1,202 guards. See [remaining.md](../proofs/binding/remaining.md)
lines 239–255 for historical keys, original bb-lean2.log, failed bcglean1.log
and corrected bcglean2.log. Keep both successful axiom audits and the
failed attempt. The companion checks arithmetic and selected byte-fixture
widths. Byte contents, decoder decisions and writes need native observations.

Before implementation independently review the location, adapter, ordered
projection below and mutation predictions. Before accepting any result a
separate reviewer must audit the actual test source against the pinned
originals, independent of test output. Check whole-file identities, exact
keys, types, order, IDs, all nine columns, null versus present, byte arrays,
capacities, fieldWidths and every fixture rule, including implicit constants
and omitted fields. Match guard IDs and operands to the same rows. Check
the existing encodingLengthMatches hypotheses, exact and short inequalities,
numerator ceiling and width projections there. Numerator, sextets and
remaining bits are proof inputs, never observed codec internals. Reject
drift, missing, extra, repeated, reordered or substituted cases. Record the
audit against the reviewed commit and source hashes. No automatic refresh.

## One external test

Follow [line](../line/line_test.odin). Propose only
`tests/browser_account/encoding/encoding_test.odin`, package `encoding`,
importing `"core:testing"` and `wa "noko:webauth"`. Keep the comparison
independent of testing.T. Use these existing exports from
`odin/webauth/encoding.odin` via wa.

```odin
base64url_length :: proc "contextless" (n: int) -> int
base64url_encode :: proc(dst, src: []u8) -> (string, bool)
base64url_decode :: proc(dst: []u8, text: string) -> (n: int, ok: bool)
```

Test-local types and signatures (bodies omitted). Keep helpers private.

```odin
Short :: struct { present: bool, capacity: int }
Repeated :: struct {
    input_bytes, numerator, sextets, remaining_bits, encoded_bytes: int,
    short: Short,
    underscores: int,
    suffix: string,
}
Mixed :: struct { input: [4]u8, width: int, text: string, short: Short }
Decode :: struct { text: string, capacity: int, ok: bool, bytes: []u8 }
Beyond :: struct {
    input_bytes, numerator, encoded_bytes, underscores: int,
    suffix: string,
    maximum: int,
    within_bound: bool,
}
Probe :: struct { id: string, value: union {Repeated, Mixed, Decode, Beyond} }
compare_encoding :: proc(row: Probe) -> (field: string, matched: bool)
@(test)
account_bounds_encoding_vectors :: proc(t: ^testing.T)
```

Use fixed literal rows in the test. No inventory reader, generated table,
second manifest, encoder oracle, round trip or computed expected length.
The wrapper visits each row once in the order below. Require an explicit
match after all applicable comparisons, fail on an empty union or invalid
shape. Stop at the first mismatch with testing.expectf reporting only
the approved ID and static field name. Check completed counts before
success. No raw data in diagnostics.

### Ordered subset

Use the full `encoding.` prefix on every ID. First take these exact rows
from encodingFixture.columns. Map null to Short{false, 0} and each number
to Short{true, number}. Use byte 255 throughout the repeated inputs.

| ID suffix | inputBytes | numerator | sextets | remainingBits | encodedBytes | shortCapacity | repeatUnderscore | suffix |
|---|---:|---:|---:|---:|---:|---:|---:|---|
|0000|0|2|0|0|0|null|0|""|
|0001|1|6|1|2|2|1|1|"w"|
|0002|2|10|2|4|3|2|2|"8"|
|0016|16|66|21|2|22|21|21|"w"|
|0032|32|130|42|4|43|42|42|"8"|
|1023|1023|4094|1364|0|1364|1363|1364|""|

Require all six numerators within 4094 with equality at 1023. Compare
the three field widths directly to 22, 43 and 1364. Then take encodingBytes
in file order.

| ID suffix | Input | Destination bytes | Required result |
|---|---|---|---|
|mixed|00 ff ef 01 (hex)|6 then 5|success `AP_vAQ`, then false, empty text and five 165 bytes|
|decodeOneExact|`_w`|1|true, 1, [255]|
|decodeTwoExact|`__8`|2|true, 2, [255,255]|
|rejectPaddingOne|`_w==`|3|false|
|rejectPaddingTwo|`__8=`|3|false|
|rejectSpareFour|`_x`|1|false|
|rejectSpareTwo|`__9`|2|false|
|beyondAuthBound|1024 copies of 255|1366 only|success, 1365 underscores then `w`|

The last row has numerator 4098 above syntheticMaximum 4094 and
withinAuthCredentialBound false. Keep that literal classification outside
the generic encoder. Separate production refusal above
`authusers.MAX_CREDENTIAL_ID_BYTES` (1023) remains owed.

### Calls and first difference

Borrow row text and byte views read-only for the call. The helper owns
disjoint local [1024]u8 source, [1366]u8 encode and [3]u8 decode arrays.
Validate nonnegative ranges, variant limits and prefix fit before slicing,
subtracting or indexing. Copy mixed bytes or fill the specified source.
Offer exactly the literal destination length, including zero. No heap,
temporary allocator, callbacks, shared scratch or escaped views.

1. For each encode row compare wa.base64url_length(len(src)) to the
   literal width (`length`). Seed the destination with 165. Call
   wa.base64url_encode. Check `exact.ok`, `exact.length`, `exact.text`,
   `exact.bytes` in order. Compare both returned text and destination
   independently against the literal, checking each indicated underscore
   then the entire suffix in place, or the whole mixed string. Never build
   expected base64. Finish reading the borrowed return before any reuse.
2. Only for a present short capacity, reseed and call the same encoder
   again on the same input at that capacity. Require false (`short.ok`),
   empty (`short.text`) and every offered byte still 165 (`short.bytes`).
3. For Decode call wa.base64url_decode directly on the listed text and
   capacity with fresh scratch. Compare `decode.ok` first. Only on expected
   success check `decode.n` against literal byte count before comparing
   `decode.bytes` over the written prefix. Rejections specify neither n
   nor scratch preservation.

## Coordinator acceptance plan

Require explicit selection of the external package and named test,
independent of the existing webauth suite. Clean completion means exactly
14 ordered IDs, eight length and exact encode pairs, six short calls and
six decodes, no differences, normal named completion and exit zero.
Freeze clean test and production hashes first. For each control rebuild
a separate disposable copy with exactly one unique substitution in
`odin/webauth/encoding.odin` (base Git blob
`82f4fc07fae8486a63db61f3d84ac020253a222d`). Keep test, flags and inputs
identical. Never edit the tracked codec. Predictions for review follow.

| Original → replacement | First ID / field | Clean → changed |
|---|---|---|
|`(n * 4 + 2) / 3` → `(n * 4 + 1) / 3`|encoding.0001 / length|2 → 1|
|encoder guard `len(dst) < base64url_length(len(src))` → `len(dst) <= base64url_length(len(src))`|encoding.0000 / exact.ok|true → false|
|ALPHABET final `0123456789-_` → `0123456789-/`|encoding.0001 / exact.text|first byte 95 → 47|
|encoder guard body `{return "", false}` → `{if len(dst) > 0 {dst[0] = 0}; return "", false}`|encoding.0001 / short.bytes|byte 0, 165 → 0|
|digit_of `case '_':` → `case '_', '=':` with the same return 63|encoding.rejectPaddingOne / decode.ok|false → true|
|final decode guard `value & ((1 << u32(bits)) - 1) != 0` → `bits > 6 && value & ((1 << u32(bits)) - 1) != 0`|encoding.rejectSpareFour / decode.ok|false → true|

Each original occurs once in the pinned body, on lines 9, 14, 6, 14,
45 and 67 respectively. Controls 2 and 4 edit different parts of the
same line in separate copies. For control 6, `_w` and `__8` have zero
spare bits in value, and both padded inputs fail in `digit_of` before
the guard. For `_x`, one byte fits and the four remaining bits are
`0001`. The clean guard rejects them. With `bits == 4`, the added
condition skips rejection and the decoder returns true.

Require successful compilation, identical preceding matches and exactly
the indicated first assertion failure with normal test failure exit.
A missing or ambiguous edit, skipped test, survival, crash, sanitizer
fault, unrelated nonzero exit, wrong difference or incomplete log fails
the control. Preserve existing mutations independently.

Coordinator owns all execution. Use pinned Odin, `-collection:noko=odin`,
debug `-o:none`, bounds checks, all three safety vets on check and
`-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` on tests. Keep private outputs
under .raven. Record exact commit, pins, tool versions, argv, source,
test, binary and individual edit hashes, ordered coverage or first
difference, complete log path and digest and final status per invocation.
Require independent review of clean and edited evidence. Retain existing
webauth and importer tests, production and test dependency inspection,
package, safety, sanitizer, mode, default, release and final integration
gates. No execution or evidence validation claimed here.

## Reuse and limits

Follow [remaining.md](../proofs/binding/remaining.md) lines 99–108 and
211–225. Before counted correspondence reconcile exact sections and seal
the mandated ceremony.json proof and vector entries, companion evidence,
source mappings, controls and external digest with the immutable run
ledger. Replace the temporary literal driver as expectation source. Feed
the same typed comparison from the sole sealed manifest via ceremony.py
bounds, moving the helper unchanged into shared test support if needed.
Require all encoding.0000 through encoding.1023 in order (1024 exact,
1023 short) plus all eight encodingBytes separately. Re-audit the adapter
and key current native results separately from proof receipts. No partial
group credit, fallback or runtime dependency on review files.

No new state, transition or exact algorithm, hence no new model or proof.
A future new state machine requires reviewed Quint invariants, simulation,
model checking, negative controls and production replay. A new exact
algorithm requires its reviewed Lean theorem and proof before implementation
and independent native correspondence. Preserve all current obligations,
including binding Veil (180.885 s, exit 1) and web.safe timeouts without
verdict or identical retry, all bounds, disabled attempts without ITFs,
refutations, A reconciliation, ownership and race review, current typed
replay from init, packed V in both engines, independent receipt, joins,
effects, assets and installed acceptance. No B qualification or replay
credit. Keep all disabled and live refusals, no live admission, session
activation, C reads or dispatch. No hosts, credentials, store or network.

## Independent offline extension at d03b5323b48c3119267b188869a2731994cb4867

Design for independent review before implementation. The earlier 14/8/6/6
counts describe the reviewed subset at `723d160c23f4678c28d51d14618a06e232ec7a71`.
Preserve that source SHA-256
`5514783aeb74db61f1a93b3ead7923f9b35c86198b23e42cfe2452a229184d65`,
ivect98a–e including failed drivers and the reused length receipt,
the ivect98e.log ledger digest in [census-evidence.md](../inventory/census-evidence.md#encoding-observations-on-2027-01-01)
and bsafe122.log as history only. Reuse the two SHA-256 pins under
Authority and review. Freeze these additional Git blobs at the design base.

| Source | Blob |
|---|---|
|odin/webauth/encoding.odin|82f4fc07fae8486a63db61f3d84ac020253a222d|
|odin/webauth/verify.odin|48e2eaa519507c77cde261e818f6b18cfed6dff6|
|odin/webauth/policy.odin|550dec82b50d80fe85668bb74173f9725e074222|
|odin/authusers/authusers.odin|ffa6dfa8810d3b239bd999e1ab5be33a7f90d472|
|odin/webauth/proofs/AccountBoundsVectors.lean|4b37159f17b879ed503612ca97872d0b4531d8b0|
|tests/browser_account/inventory/theorems.json|7fef0754d319b5d15d66b776afd64275b74056a3|

### Complete the existing traversal once

Only `tests/browser_account/encoding/encoding_test.odin` changes at implementation.
In `account_bounds_encoding_vectors` expand the prefix in place. Keep the six
literal anchors 0000, 0001, 0002, 0016, 0032 and 1023 at their numeric
positions. Insert 0003–0015 (13), 0017–0031 (15) and 0033–1022 (990),
1,018 additions. Use fixed typed Probe literals, in bounded batches if
needed, with one cursor and one set of counts across batches. Require
the full `encoding.` prefix and four consecutive decimal digits matching
the next input index from 0 through 1023, then exactly the eight named
encodingBytes rows above in order. No companion smoke traversal, generated
oracle, arithmetic-derived answers, round trip or runtime inventory access.

Independently compare the actual literals position by position to
vectors.json:76–175,1012–2037 before accepting execution. Check the exact
nine column names, types and values in order, including ID, null only at
zero (absent Short with capacity zero), every present short capacity,
underscore count and literal suffix. Check the fixed byte rules, omitted
fields and fieldWidths references 16→22, 32→43 and 1023→1364. Match
each ID and operand to the 1,024 encodingLengthMatches guards and the
applicable width guards at AccountBoundsVectors.lean:354–2427. Preserve
the stream equations, capacity inequalities and 4094 ceiling above.
Neither stream counts nor numerator are native observations. Reject even
count-preserving substitution, duplication, gaps, reordering or type drift.

Keep the file-private compare_encoding and compare_encode, shape checks,
disjoint fixed scratch, borrowed lifetimes and field order under Calls and
first difference. For repeated 255 require 1,024 length and exact matches
(including zero), seed 165, check success, returned length and each literal
run and suffix independently in text and destination before reuse. Require
1,023 reseeded short refusals with false, empty text and every offered byte
unchanged. Preserve mixed AP_vAQ at six and unchanged refusal at five,
the two exact counts and byte prefixes for _w and __8, and false alone
for _w==, __8=, _x and __9 with the capacities above. Beyond remains a
generic success at 1366 with 1365 underscores and w, numerator 4098 outside
4094, no short. Increment only after a full match. Assert completed = 1032,
exacts = 1026 length/encode pairs, shorts = 1024 and decodes = 6. Stop
both selections on their own first difference with only case ID and static
field via testing.expectf. Never print fixture contents.

### Distinguish ID refusal from downstream refusal

Add a separate `@(test) account_credential_id_boundaries :: proc(t: ^testing.T)`
in the same file. Add `au "noko:authusers"` alongside wa and core:testing.
Use the following existing public signatures (mem denotes core:mem in the
supplier). Keep any new row type or helper file-private.

```odin
// au
valid_credential_id :: proc "contextless" (text: string) -> bool
// wa
verify_registration :: proc(input: Registration_Input, allocator: mem.Allocator) -> (out: au.Credential, err: Error)
verify_assertion :: proc(input: Assertion_Input, stored: au.Credential, allocator: mem.Allocator) -> (sign_count: u32, backup_eligible: bool, err: Error)
```

First require au.MAX_CREDENTIAL_ID_BYTES == 1023, au.MAX_CREDENTIAL_ID_TEXT
== 1364 and wa.MAX_CLIENT_DATA_BYTES == 16384 independently of fixture
construction. Use ordered literal cases with string case ID, int raw size,
string text and type, bool syntax and wa.Error expected on each path.
Use public-key except for wrongType where type is public-key-x. All raw
bytes are 255. U(k) below denotes exactly k literal underscore bytes.

| Case | Raw size | Text | Syntax | Registration and assertion |
|---|---:|---|---|---|
|empty|0|`""`|false|.Unauthorized|
|one|1|`_w`|true|.Invalid_Request|
|max|1023|U(1364)|true|.Invalid_Request|
|over|1024|U(1365) then `w`|false|.Unauthorized|
|single|1|`_`|false|.Unauthorized|
|padding|1|`_w==`|false|.Unauthorized|
|spare|1|`_x`|false|.Unauthorized|
|alphabet|1|`/w`|false|.Unauthorized|
|mismatch|1|`AA`|true|.Unauthorized|
|wrongType|1|`_w`|true|.Unauthorized|

The test owns local [1024]u8 raw, [1366]u8 text (1365 underscores then
w), zero [16385]u8 client data and a synthetic au.Id with bytes 1 through
16. Check bounds before slicing. Borrow the fixed text prefix or whole
buffer as string, otherwise use literals. Never use codec output here.
For each row call au.valid_credential_id first, then directly call both
verifiers in registration, assertion order even for invalid syntax on a
matching observation. Supply wa.Registration_Input and wa.Assertion_Input
with type and id strings, raw_id and client_data_json byte slices.
For assertion set stored to au.Credential with id equal to the offered
text even on mismatch or empty, user equal to the synthetic ID, and pass
the identical 16 bytes as user_handle. Zero all other fields. Pass
context.allocator to each call. These paths return before parsing or
allocation. Keep inputs alive and immutable through both comparisons,
consume any borrowed ID immediately, retain nothing and publish nothing.
No heap fixtures, shared state, signature work, key material or store.

Compare in order syntax, registration.err, registration.credential
(all fields equal au.Credential{}), assertion.err, assertion.sign_count
(zero), assertion.backup_eligible (false). Require 10 completed rows,
10 syntax checks (4 true, 6 false), 10 calls per verifier (2 Invalid_Request,
8 Unauthorized each), 10 zero credentials and 10 zero/false pairs.
AA is canonical for a different byte and type is invisible to syntax.
At verify.odin:87–103,201–204,247–261 the two legal matching pairs
reach the oversized client-data refusal one byte above policy.odin:21.
Matching stored fields prevent an intervening assertion refusal. Every
other pair must refuse earlier. Generic encoding success at 1024 coexists
with verifier refusal. The internal 1364-byte buffer can mask removal of
the raw upper guard alone. No branch coverage, HTTP result, authentication
success or B admission follows from these observations.

### Frozen native controls and evidence

Use separate exact selections `-tests:account_bounds_encoding_vectors`
and `-tests:account_credential_id_boundaries` in package encoding.
Retain all six exact substitutions and deltas above for the first selection,
including the corrected spare-bit guard. Their respective first differences
remain 0001 length, 0000 exact.ok, 0001 exact.text, 0001 short.bytes,
rejectPaddingOne decode.ok and rejectSpareFour decode.ok with full IDs.
Freeze five further single-site edits independently.

| Selection | Unique edit within named procedure | First case / field | Clean → changed |
|---|---|---|---|
|vectors|encoding.odin:9 base64url_length insert `if n == 3 {return 5}` immediately before return|encoding.0003 / length|4 → 5|
|boundaries|verify.odin:88 check_credential_id change `len(raw_id) > au.MAX_CREDENTIAL_ID_BYTES` to `len(raw_id) >= au.MAX_CREDENTIAL_ID_BYTES`|max / registration.err|.Invalid_Request → .Unauthorized|
|boundaries|verify.odin:202 verify_registration delete only `check_credential_id(input.type, input.id, input.raw_id) or_return`|empty / registration.err|.Unauthorized → .Invalid_Request|
|boundaries|verify.odin:256 verify_assertion delete only that same call in this procedure|empty / assertion.err|.Unauthorized → .Invalid_Request|
|boundaries|authusers.odin:207 valid_credential_id change `len(text) > MAX_CREDENTIAL_ID_TEXT` to `len(text) >= MAX_CREDENTIAL_ID_TEXT`|max / syntax|true → false|

The n=3 edit escapes the old subset. The assertion bypass must still
match empty registration and its zero result. Scope each deletion by
procedure because the line occurs twice. Require independent review of
these predictions and the implementation. Coordinator alone freezes the
exact new test and all clean and edited source hashes, rekeys binaries
and all eleven controls, and executes in isolated copies with tracked
production unchanged. Require named clean completions with exit 0, then
successful builds and exit 1 for precisely the predicted assertion after
identical preceding matches on each edited selection. Apply all failure
rules above. Record commit, source closure, tool versions, full flags,
selection, edit and binary hashes, counts or first difference, final exit,
cleanup, complete log path and digest per invocation. Reject missing,
extra, reordered, stale, unsafe, corrupt or truncated evidence.

Check actual test exports separately from production across modes.
The direct au import reaches an existing transitive dependency. Expect
the same 11 local test-build files including authusers_test.odin and
webauth_test.odin and unchanged production dependencies. Preserve the
coordinator plan above including debug -o:none, bounds, nil-deref,
uninitialized and atomic-access vets, fatal bad memory, address and thread
sanitizers, supplier and importer suites, safety, packages, check modes,
migration ledger, default and release web gates and full integration once.

All Reuse and limits obligations remain open. Preserve both proof entries,
the original prefix, guard set, Std closure and 104/58 and 113/58 audits.
No new state machine or exact algorithm arises here, hence no additional
formal execution. Keep the existing prerequisites for any future such
change. No manifest, gate, workflow, census, join, asset or ledger refresh.
Even a complete native sweep remains provisional until exact sections,
both proof receipts, external digest and immutable ledger are sealed and
ceremony.py bounds consumes ceremony.json alone in place of literals.
Preserve binding and independent ownership/race gates, A reconciliation,
all replay and negative controls, the numeric installer boundary and
relocated offline installed witnesses. Enrollment, revocation and the
separate grant-scoped reader journey remain open. No C reads, writes or
instance dispatch. This section records source inspection only.
