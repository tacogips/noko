# Sec-Fetch-Dest at the parsed account boundary

Design against `d6f9fb5aa9e7279600dcf9083eaf254fd8de180d`. Resolve the
[open question](head-facts.md#what-can-be-compared) for the inert observer
only. **Exactly one parsed value of five lowercase ASCII bytes
`65 6d 70 74 79` (hex) is exact.** One zero-length value is wrong.
Zero occurrences yield absent. Two or more occurrences yield duplicate.

## Which representation controls

* The owner's [session policy](../../../docs/migration/browser-account-session.md)
  263–285 (also `statusHead` at `20ef07e9c`) requires exactly one each of
  Site `same-origin`, Mode `same-origin` and Dest `empty` for lifecycle
  and account fetches. Never synthesize missing browser headers. The
  supplied [Fetch Metadata §2.1](https://www.w3.org/TR/fetch-metadata/#sec-fetch-dest-header)
  maps the browser's internal empty destination to the explicit token
  `empty`. The quotes in JSON or Odin delimit strings. Neither those
  quotes nor the internal zero-length string are the token on the wire.
* In the [assembled cases](cases-assembly.md) at `a3743d426`,
  `head_matrix.cases.rows[2326]` is
  `head_matrix/cookie/status/absent/absent`. Its decision step
  `[6][0][4]` references `head_matrix.inputs.rows["17"]`. Zero-based
  columns 3–6 are `["same-origin"], ["same-origin"], ["empty"], "none"`.
  Column 5 element 0 is literally bytes 101,109,112,116,121. Compare
  inputs 790, 791 and 792 with the same GET status operands and Dest
  `[]`, `["empty","empty"]` and `["iframe"]` respectively. The extra
  `[""]` control is a separate synthetic operand. Preserve the pin.
* [Reviewed join](join-evidence.md) at `356139ad0`,
  `joins.json.histories[0].cuts[2].expected`, cites [cut 2](join-plan.md#first-increment-and-independent-oracle)
  line 207. For ceremony Steps 1222/2, input 1047, compare only the
  observed exact triple against `fetchSite/fetchMode/fetchDest`
  `same_origin/same_origin/empty` and both false bits and their OR
  against `forbiddenFieldsPresent=false`. The GET and literal
  `/api/v1/auth/status` comparison remains separate.
* At `67743bcff`, `odin/localweb/account_selector.qnt` 216–223, 246ff,
  287–289 and 326, and `account_predicates.qnt` 11–15 agree.
  `statusHead` replaces navigation's `document` with `empty`, inherited
  by postHead. `headOf` distinguishes absent, duplicate and wrong
  (document). `Pred::lifecycleFetch` needs all three tags. Navigation
  still requires `document`. These are model identifiers. Compare from
  independent bytes to tags only. Neither a tag nor a collapsed wrong
  or duplicate result reconstructs the input.

[First-native](first-native.md#cut-2--fetch-fields-in-localwebaccount_fieldsodin)
at `a4e314652` said “empty” and required the literal input. At
`bd80725dd` both production and the test interpreted it as `""`, including
the mixed-name repeat. The historical [clean and mutation results](census-evidence.md#parsed-request-observations-on-2027-01-01)
recorded at `55dce3f10` check that shared interpretation. They cannot
witness input 17. Keep those records and the frozen sources unchanged.
This clarification supersedes only that byte interpretation.

## Minimal future correction

Keep the existing localweb API and file-private helper.

```odin
Header :: struct {name, value: string}
Account_Field :: enum u8 {unobserved, absent, exact, wrong, duplicate}
Account_Fields :: struct {
    site, mode, dest: Account_Field,
    authorization, riela: bool,
}
account_fetch_fields :: proc(headers: []Header) -> Account_Fields
account_fetch_field :: proc(prior: Account_Field, value, expected: string) -> Account_Field
```

Only change the last argument on `odin/localweb/account_fields.odin:27`
to `"empty"`. Explicitly absent fields at entry, full ordered scan,
whole-name ASCII `eq_fold`, first-value byte equality and sticky duplicate
remain. No value folding, trimming, splitting, unquoting or fallback.
Keep Site and Mode comparisons, independent Authorization and X-Riela-
presence bits even after errors, ignored values and unrelated names.
Zero-initialized output stays unobserved with both bits false.

Borrow the immutable slice, descriptors and bytes through return only.
Return scalars by value. No allocation, retained reference, scratch global,
IO, logging, new import, adapter or production caller. Keep original
operands for later consumers. No change to parser, browser client,
navigation, closed routes, selector, authorization, admission or effects.

## Freeze the external tests first

In `tests/browser_account/fields/fields_test.odin` retain package fields,
only core:testing and lw "noko:localweb", and `account_fetch_observations`.
Keep ordered literal expectations independent of production, models,
replay and census. Preserve the original order, every negative, both
individual flags, the first-probe OR and zero check. Use the existing
six entries and 32-byte name/value buffers. Check order, descriptors,
lengths and bytes before and after each call against independent literals,
overwrite caller storage and descriptors after return and compare the
saved result again. Complete every probe. Report only ID and differing
field in site, mode, dest, authorization, riela order.

Use `dest := lw.Header{"Sec-Fetch-Dest", "empty"}` in the main table.
The following groups identify edits, without reordering the table.

| Existing IDs | Required operands and expectations |
|---|---|
|ceremony-1222-fetch, absent-site, absent-mode|One token, dest exact. Keep each named omission.|
|duplicate-site, duplicate-mode, wrong-then-exact, exact-then-wrong, third-occurrence|One token, dest exact. Preserve the original repeated axis, values and order.|
|duplicate-dest|Token then `{"sEc-FeTcH-dEsT","empty"}`, dest duplicate. Change both values together.|
|cross-site, navigate, empty-site, Same-Origin, comma-list, trailing-space|One token, dest exact. Keep the original wrong Site or Mode verbatim.|
|X-Riela, Authorization-X, Authorization, X-Riela-Profile, x-RiElA-cSrF, x-RiElA-Synthetic, forbidden-after-duplicate|One token, dest exact. Preserve empty ignored values, names, repeated Site and all flag expectations.|
|absent-dest, document, nil, unrelated, zero|Unchanged. Dest absent, wrong, absent, absent, unobserved respectively.|

Retain each displaced byte sequence too, after the main table as
`legacy-` plus its ID, in original relative order. Use literal zero bytes
on the singleton Dest and expect wrong with every other component unchanged.
For legacy duplicate-dest retain two zero-length values and duplicate.
Do not label a legacy input as the joined witness.

Add independently reported singleton assertions (separate named tests
`account_dest_token` and `account_dest_zero_bytes`) using fresh explicit
literals through the same ownership checks. Neither uses the shared dest
variable. Require both results even if the main test records only its first
failure. For these and the following ordered extra probes use canonical
Site and Mode once each with `same-origin`, both exact, both bits false.
Each list item is a separate Sec-Fetch-Dest field. Use canonical spelling
unless specified. Append extras after the existing probes.

| ID | Parsed values | dest |
|---|---|---|
|account_dest_token|["empty"]|exact|
|account_dest_zero_bytes|[""]|wrong|
|dest-name|["empty"] on sEc-FeTcH-dEsT alone|exact|
|dest-value-case|["Empty"]|wrong|
|dest-leading-sp, dest-trailing-sp|[" empty"], ["empty "] separately|wrong each|
|dest-leading-tab, dest-trailing-tab|["\tempty"], ["empty\t"] separately|wrong each|
|dest-ows-only, dest-interior|[" \t"], ["em pty"] separately|wrong each|
|dest-quoted, dest-list, dest-iframe|`["\"empty\""]`, `["empty, empty"]`, `["iframe"]` separately|wrong each|
|dest-suffix|["empty"] on Sec-Fetch-Dest-X alone|absent|
|dest-equal|["empty","empty"]|duplicate|
|dest-zero-pair|["",""]|duplicate|
|dest-zero-first, dest-zero-last|["","empty"], ["empty",""] separately|duplicate each|
|dest-wrong-first, dest-wrong-last|["document","empty"], ["empty","document"] separately|duplicate each|
|dest-third|["empty","","empty"]|duplicate|

## Regression and controls for the coordinator

First run the frozen corrected tests on **unchanged** production
(blob `1b66c0a011ab2e0ab5fd038ab69d05b7bf04b23e`, original test blob
`8af41d19deec314d25d39df4c5ca30d39271f2f5` for provenance).
Require main first failure `ceremony-1222-fetch / dest`, expected exact,
actual wrong. Independently require token exact → wrong and zero bytes
wrong → exact on their named tests. Select each separately if necessary.
Absence stays absent and repeats duplicate. These are source predictions,
not measured failures. Then require all tests clean on the single literal
correction with identical tests. Pin and isolate each compiling edit on
that clean base. Require these first differences in the main table.

| Edit | Probe / field | Clean → edited |
|---|---|---|
|Restore old Dest literal|ceremony-1222-fetch / dest|exact → wrong, also require both singleton failures above|
|Accept zero as well as token on first Dest|legacy-ceremony-1222-fetch / dest|wrong → exact|
|Keep first field in helper|duplicate-site / site|duplicate → exact|
|Keep first Dest only|duplicate-dest / dest|duplicate → exact|
|Use case-sensitive Dest name equality|duplicate-dest / dest|duplicate → exact|
|Fold first Dest value only|dest-value-case / dest|wrong → exact|
|Trim SP/HTAB again on Dest only|dest-leading-sp / dest|wrong → exact|
|Compare X-Riela- prefix case-sensitively|x-RiElA-cSrF / riela|true → false|

Keep duplicate handling ahead of singleton comparisons in each value
control. A missing test, build error, incomplete run, different first
difference or surviving mutation fails the control.

## Separate test-only wire follow-up

Follow Darwin `odin/webhost/wire_test.odin` in package webhost, with
`#+test` and `#+build darwin`. Add `account_dest_wire` there in a later
test change. Use the private real `head_end(data: []u8) -> int` and
`parse_head(block: string, response: bool, head: ^Head) -> Head_Error`
from `wire.odin` 30–122. No exported shim or imitation. Follow
`account_http_darwin.odin` 157–186 for the slice boundary only.
Use caller-owned synthetic bytes in memory. Prefix each case with

```text
GET /api/v1/auth/status HTTP/1.1\r\nHost: localhost:17879\r\nSec-Fetch-Site: same-origin\r\nSec-Fetch-Mode: same-origin\r\n
```

Decode escapes as bytes. Append each indicated line with CRLF and
one final blank CRLF. Require first terminator at block end and
`parse_head(block, false, &head) == .None`. Assert count 3 plus
line count, names, order and exact parsed lengths and bytes before
calling the observer on `head.headers[:head.count]` while backing lives.
Check the same full tuple as above and unchanged input. Reuse storage
only after return. No observation on incomplete, .Invalid or .Too_Many.

| Lines (separate lines shown with +) | Parsed Dest values | dest |
|---|---|---|
|none|[]|absent|
|`Sec-Fetch-Dest:`|[""]|wrong|
|`Sec-Fetch-Dest: \t `|[""]|wrong|
|`Sec-Fetch-Dest:empty`|["empty"]|exact|
|`Sec-Fetch-Dest: empty`|["empty"]|exact|
|`Sec-Fetch-Dest: \tempty\t `|["empty"]|exact|
|`sEc-FeTcH-dEsT: empty`|["empty"]|exact|
|`Sec-Fetch-Dest: Empty`|["Empty"]|wrong|
|`Sec-Fetch-Dest: em pty`|["em pty"]|wrong|
|`Sec-Fetch-Dest: empty, empty`|["empty, empty"]|wrong|
|`Sec-Fetch-Dest: empty` + `sec-fetch-dest: empty`|["empty","empty"]|duplicate|
|`Sec-Fetch-Dest:` + `Sec-Fetch-Dest:`|["",""]|duplicate|
|`Sec-Fetch-Dest:` + `Sec-Fetch-Dest: empty` and reverse|["","empty"] and ["empty",""]|duplicate each|

Only the parser strips outer SP/HTAB. Keep invalid name whitespace
(`Sec-Fetch-Dest : empty`) invalid. Preserve framing checks, 32 KiB
head, 100 fields, all smaller caps, 128 slots, 15 s read and 5 s send.
No listener, browser, credentials or dispatch.

## Acceptance remains open

Coordinator only, after independent review. Follow [first-native](first-native.md#ownership-and-acceptance)
for localweb check with all three vets and explicit external Odin tests
(collection noko=odin, debug, -o:none, fatal bad memory, private outputs
under .raven). Require all three named fields tests. The localweb TESTS
list does not select them. Retain line, authority, head_inputs and their
controls, package and six importer suites, separate actual test and
production dependency checks, sanitizers, safety, mode, default and
release web checks and final integration. Require independent named
wire evidence when that follow-up lands. Bind checked commit, sources,
test and mutation hashes, tools, commands, counts, complete log paths,
digests and final exits to each result. No execution claimed here.

No new state machine or exact algorithm, hence no additional model or
theorem. Preserve [remaining obligations](../proofs/binding/remaining.md)
and [head-facts](head-facts.md) in full, including all five keyed model
checks, simulations, bounds, negative controls, S imports, A separately,
proof audits, native vectors, current typed replay from init, ownership,
race, packed V, asset and installed gates. Binding Veil and web.safe
timeouts remain without verdict. No identical retry.

No CASE, join, full head, selectorResult, selectorEffect, absentStatus,
dispatch, owner or closure credit. Keep missingFetch_run refusals 9–13
before 14–15. Neither 0.ready nor 1.request consumed, no 2.head for
3.frame. Keep productionAnchors, joinedProjections, reachability,
selectorSequence and headReconciliation open, seven row deficits,
27 ledger gaps, 61 candidate occurrences distinct from 74 tuple deficits
and independent V receipt. Setup 13, snapshots 12 and expectation 87
establish no run.
