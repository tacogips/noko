# Two more observations of a parsed lifecycle head

Design against `55dce3f10eefb701f164110b62ec4e92fea5a877`. Continue
[first-native](first-native.md) with two independent files in
`odin/localweb`. Each result describes only its own operands. Changing
one field cannot suppress a later observation. Neither operation decides
anything about the request. Only separate external tests may call them
in this increment. No import added to localweb, shared adapter, new
package boundary, production caller, replay hook or installed reachability.

## Input contract

[Session](../../../docs/migration/browser-account-session.md) lines
177–186 and 263–285 and [ceremony](../../../docs/migration/browser-ceremony-models.md)
76–84 distinguish the prepared port, literal lifecycle authority,
loopback peer, status and POST requirements, framing and Cookie decision.
The following are the existing sources of operands for a future caller.

* In `webhost/account_darwin.odin` the launch path checks
  `account_parse`, requested port equality, preflight Origin round trip
  and listener endpoint. In `localweb/account.odin`, `account_parse_port`
  requires canonical decimal 1…65535 except 80. `account_parse` checks
  the explicit lowercase HTTP localhost Origin. `account_bind` compares
  the observed port. Use only the already prepared `g.port` as in
  `account_route`. Never derive the reference from a header, a default,
  an argument spelling or the candidate's example port. Preparation,
  election and current ownership remain independent obligations.
* In `webhost/account_http_darwin.odin` lines 47 and 157–186 the peer
  fact comes from IPv4 and first address byte 127. The request parser
  supplies `head.headers[:head.count]` and `head.length`, passed as
  `Account_Head.headers` and `.announced` alongside `wire.loopback`
  as `.peer_loopback`. Use only a successful request parse at the first
  CRLFCRLF. Never observe a partial invalid or too-many-fields head.
  `webhost/wire.odin` lines 51–122 reset Head, preserve repetitions in
  order, trim outer SP/HTAB on values and saturate decimal length at
  max(u64). Equal repeated lengths can survive. Conflicting lengths or
  length plus chunking fail parsing. Keep `has_length` and `chunked`
  separate. No new parsing, validation or normalization here.

## Authority fields in account_authority.odin

```odin
Account_Authority_Fields :: struct {host, origin: Account_Field}
account_authority_fields :: proc(headers: []Header, port: u16) -> Account_Authority_Fields
```

Reuse `Account_Field` from account_fields.odin. Zero means unobserved.
Initialize both to absent. Scan the whole slice once using admission.odin
`eq_fold` on complete ASCII names only, `"Host"` and `"Origin"`. On the
first occurrence set exact iff the existing private `names_port` matches
the entire parsed value with the respective byte prefix `"localhost:"`
or `"http://localhost:"` and the same supplied port, otherwise wrong.
Every subsequent occurrence sets duplicate permanently on that axis,
including equal and empty repeats. No dependence on the other field.
Any helper stays file-private. No `one` (loses distinctions), alternate
numeric prefix, value folding, URL handling, splitting, trimming, new
port arithmetic or changes to existing helpers. The relation assumes a
prepared port. A comparison alone cannot reject unprepared 0 or 80 as
launch policy requires. Keep those tests at the existing launch boundary.

### Ordered authority probes

In `tests/browser_account/authority/authority_test.odin`, package
`authority`, test `account_authority_observations`, compare host then
origin. Use the following order. Coordinates are zero-based
`cases.json` head_matrix.cases.rows index / step 0 input key
(`inputs.rows` decimal string). Read columns 1 and 2 as ordered lists
of values for each field. Use canonical names here. A dash means no
field. H = `localhost:17879`, N = `127.0.0.1:17879`, L =
`http://localhost:17879`, R = `http://127.0.0.1:17879`. P is 17879
only for these examples. Each comma separates distinct fields.

| Row / input | Host | Origin | host | origin |
|---|---|---|---|---|
|2326 / 17|H|–|exact|absent|
|16 / 16|N|–|wrong|absent|
|17 / 17|H|–|exact|absent|
|18 / 18|–|–|absent|absent|
|19 / 19|H,H|–|duplicate|absent|
|20 / 20|H,N|–|duplicate|absent|
|21 / 21|LOCALHOST:17879|–|wrong|absent|
|22 / 22|localhost:17880|–|wrong|absent|
|23 / 23|H|–|exact|absent|
|671 / 17|H|–|exact|absent|
|672 / 348|H|L|exact|exact|
|673 / 349|H|R|exact|wrong|
|674 / 350|H|http://localhost:17880|exact|wrong|
|675 / 351|H|http://foreign.invalid:17879|exact|wrong|
|676 / 352|H|L,L|exact|duplicate|
|677 / 353|H|L,R|exact|duplicate|

Then probe nil, `Host-X` and `X-Origin` (both absent), mixed
`hOsT` H and `oRiGiN` L (both exact), L alone (absent/exact), N with
L (wrong/exact), N then H then H followed by L (duplicate/exact),
R then L then R followed by H (exact/duplicate), interleaved empty
Host, L, H, empty Origin (both duplicate). Test each singleton empty
value as wrong with the other field exact. For each prefix separately
use suffixes `""`, `017879`, `+17879`, `1787x`, `17879/`, `17879 `,
`17879\x00`, `17879,17879`, `65536` as wrong. Also reject as wrong
`localhost.:17879` on Host and `null`, `https://localhost:17879`,
`http://LOCALHOST:17879`, `http://localhost:17879/` on Origin.
Keep the other axis exact. For P=1 and 65535 require both corresponding
literal spellings exact, H and L wrong. At P=1 check `localhost:01`
and `http://localhost:01` wrong. These extra direct byte probes need
no wire witness and earn no CASE credit.

## Peer, announcement and Cookie field in account_head_inputs.odin

```odin
Account_Head_Inputs :: struct {
    peer_loopback: bool,
    announced: u64,
    cookie_field_present: bool,
}
account_head_inputs :: proc(headers: []Header, peer_loopback: bool, announced: u64) -> Account_Head_Inputs
```

Copy both scalars unchanged, including false and the entire u64 range.
Scan names only with `eq_fold(name, "Cookie")`. Start false and latch
true on any occurrence through the end. Never read a Cookie value.
The all-zero tuple carries no permission and cannot witness a call.
Neither absence of a session name nor the number of pairs is a field
presence test. Keep original headers for the later account Cookie parser.
No `extract_session_cookie`, token handling, length recomputation, cap
decision, frame classification or launch announcement.

### Ordered input probes

In `tests/browser_account/head_inputs/head_inputs_test.odin`, package
`head_inputs`, test `account_head_input_observations`, compare in struct
order. Read peer column 0, cookie form key 9 and frame 12, specifically
frame columns 0–1 (coding and announced_bytes). For the following
isolated operands use true for loopback, false for non_loopback. No
Cookie field unless specified. Use one empty-valued `Cookie` per field
count from `inputs.cookie_forms` column 0, solely to exercise presence.
These stand-ins supply no opaque pair bytes or syntax expectations.

| Row / input | Independent operand | Expected (peer, announced, present) |
|---|---|---|
|2326 / 17|loopback, none/absent, absent form [0, [], "absent"]|true, 0, false|
|23 / 23|non_loopback, none/absent|false, 0, false|
|2508 / 1842|fixed 0|true, 0, false|
|2509 / 1843|chunked, absent length|true, 0, false|
|2510 / 1844|fixed 2|true, 2, false|
|2512 / 1846|fixed 2, only one decoded|true, 2, false|
|2516 / 1850|fixed 0 with surplus|true, 0, false|
|2327 / 1673|otherPairs, one field|true, 0, true|
|2331 / 1677|repeatedFields, two fields|true, 0, true|
|2332 / 1678|repeatedEqual, one field|true, 0, true|
|2334 / 1680|malformed pair form, one field|true, 0, true|

Absent length gives the parser's initialized zero. Do not rewrite the
inventory's absent marker into explicit Content-Length 0. Exclude
2514 / 1848 (fixed_and_chunked) from successful parsed inputs.
Then test nil with false/1, unrelated `Set-Cookie`, `Cookie2`,
`Cookie-X` with true/65535 (all absent), `cOoKiE` alone with false/65536
(present), and `Cookie` between unrelated names with true/65537
(present). Repeat with empty and arbitrary inert `"?"` values, repeated
mixed-case names and a final unrelated field at false/18446744073709551615.
Require presence and unchanged scalars. Include the last field of a
100-field slice as the sole Cookie, then exclude that slot by slicing
to 99 and require absence. No read beyond the offered slice.

## What can be compared

For [join-plan](join-plan.md) lines 205–208 and 243–247 use
`ceremony_matrix.tables.stepRows.entries[1222][2]`, input 1047,
and [joins](joins.json) histories[0].cuts[2].expected. The head partner
`head_matrix/cookie/status/absent/absent` step 0 is a candidate only.
Its H matches host localhost at that prepared P. No Origin matches
origin absent. No Cookie field agrees with the field-free input for
cookie absent. Presence cannot reconstruct the cookie class and a
false bit alone supplies no parser result. The length agrees with
announcedBodyBytes Wide "0". Peer true agrees with S statusHead's
inherited loopback and the session clause. There is no peer Fact in
that cut. Compare only in this direction against independently frozen
operands. See `account_selector.qnt` navigationHead, statusHead and
headOf. Wrong cannot distinguish numeric from alias or foreign,
duplicate loses order, and zero cannot establish S announced zero
without independent coding and surplus facts. Never generate an S row.

Keep first-native's separate line and fetch probes. **Open discrepancy**
in input 17 column 5 requires independent reconciliation. The array
contains the five bytes `"empty"` as its element, while account_fields.odin
and fields_test.odin use the zero-byte string `""` for exact Dest.
Do not silently equate these, modify either here or credit a full head.
No selectorResult, selectorEffect, absentStatus, dispatch or owner
evidence. No consumption of 0.ready or 1.request, no 2.head producer
for 3.frame. Preserve missingFetch_run refusals 9–13 before 14–15,
all five cut gaps (productionAnchors, joinedProjections, reachability,
selectorSequence, headReconciliation), seven row deficits, 27 ledger
gaps, 61 candidate occurrences versus 74 tuple deficits and independent
V receipt. Setup 13, snapshots 12 and expectation 87 establish no run.
Keep [assembly](cases-assembly.md), [join evidence](join-evidence.md)
and open census intact.

## Ownership, controls and future acceptance

Borrow the complete immutable slice, names and backing bytes through
return only, before wire reuse. Return scalars by value. No allocation,
retained references, global scratch, guard, state, IO or logging.
Both test packages import only `core:testing` and `lw "noko:localweb"`.
Freeze literal expectations before coding, independent of production,
replay and census. Follow fields_test.odin with caller-owned mutable
backing, checking descriptors, order and bytes against independent
constants after each call. Overwrite backing and descriptors after
return and recheck saved results. Report only probe ID and field.

Run clean then independently change one compiling production site per
control on the identical ordered probes. Require these first differences.

| Edit | First probe and field | Clean → changed |
|---|---|---|
|Keep first Host on repetition|19 host|duplicate → exact|
|Use numeric Origin prefix instead|672 origin|exact → wrong|
|Keep first Origin on repetition|676 origin|duplicate → exact|
|Force peer true|23 peer_loopback|false → true|
|Copy zero instead of length|2510 announced|2 → 0|
|Match Cookie name case-sensitively|cOoKiE alone cookie_field_present|true → false|

Reject missing tests, build errors, early termination, surviving edits or
different first divergences. Pin sites and source hashes at implementation
review. The named TESTS plan in `odin/localweb/check.py` selects package
tests explicitly. It does not exercise these external directories.
Coordinator to check localweb as in first-native and run each independent
test explicitly with private D under .raven, for example

```sh
odin check odin/localweb -no-entry-point -vet-nil-deref -vet-uninitialized -vet-atomic-access
odin test tests/browser_account/authority -collection:noko=odin -debug -o:none -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:"$D/authority"
odin test tests/browser_account/head_inputs -collection:noko=odin -debug -o:none -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:"$D/head_inputs"
```

Require one named test per directory, complete logs with paths, hashes,
final exits, counts, commit, commands, tool and input closure, and
independent review. Preserve package and importer tests, A's closed
routes and replay, safety, sanitizers, dependency and mode checks,
ledger, default and release web gates and final integration suite.

No new transition or exact algorithm requires a new model or theorem.
Keep [remaining](../proofs/binding/remaining.md) and ordered implementation
prerequisites before dependent work, including frozen inventories,
all five keyed simulations, exhaustive checks and required refutations
at unchanged bounds, S imports, separate A confirmation, proof audits,
AccountBounds and guards, AccountPort, AccountAuth, ownership and race
review. Binding Veil (180 s timeout, exit 1) and web.safe timeout both
remain without verdict. No identical retry or substitute credit. Defer
all decisions, cookie decoding, framing, integration and effects.
Retain native vectors, current typed replay from init before reliance,
joined observations, packed V, asset and installed checks. This design
runs no checks and closes no gate.
