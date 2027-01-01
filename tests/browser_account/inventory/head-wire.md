# One parsed status head, four independent observations

Design against `961b21d830b95d20929f0168cd56bc3876dfb283`. The next change
can be one Darwin test in `odin/webhost/account_head_wire_darwin_test.odin`
with `#+test`, `#+build darwin`, package webhost, only `core:testing` and
`lw "../localweb"`, and file-private helpers if needed.
Name it `@(test) account_head_wire :: proc(t: ^testing.T)`.

**Invariant.** At the first complete delimiter, a successful request parse
supplies one unchanged line, ordered header slice and length. All four
observations of those operands must agree with independent literals, even
when one observation is wrong or duplicate. Bytes after the delimiter
cannot change any of them. A missing delimiter or failed parse supplies
no observations. This is a test of composition and the limits of the
information carried across that boundary.

Keep [first-native](first-native.md), [head-facts](head-facts.md) and
all their tests. [Fetch destination](fetch-destination.md) and the
[review record](census-evidence.md#destination-field-correction-on-2027-01-01)
resolve the old question at `2588063fd`. Dest is five ASCII bytes
`65 6d 70 74 79`. Leave the singleton, empty, repeated and OWS matrices
to the existing fields tests and `account_dest_wire`. Keep the independent
framing and chunk tests. No production change or new shared adapter.

## Independent sources

Freeze the following transcription and comparisons before implementation.
Use the [assembly](cases-assembly.md) at `a3743d426` and
[reviewed ledger](join-evidence.md) at `356139ad0` with their original
digests and predecessors. All indices are zero based. No generated
expectations, JSON reader, route table, census, replay or model evaluator
in the test.

* [cases.json](cases.json) `head_matrix.cases.rows[2326]` is
  `head_matrix/cookie/status/absent/absent`. Decision step `[6][0][4]`
  selects `inputs.rows["17"]`. In column order 0–6 the operands are
  `loopback, ["localhost:17879"], [], ["same-origin"], ["same-origin"], ["empty"], "none"`.
  Media is inapplicable for GET, launch CSRF absent, Cookie form
  `absent` = `[0,[],"absent"]`. Columns 10–11 are `GET` and
  `/api/v1/auth/status`. Frame 12 is
  `["none","absent",0,"complete",0,"absent"]` in coding, announced
  bytes, decoded bytes, completion, surplus bytes, body order. Body 13
  is absent and boundary 14 inapplicable. These are classified operands.
  HTTP version, field spelling, inter-field order, spacing and receive
  boundaries below are harness choices. Preserve each list's order.
* `ceremony_matrix.cases[1222]` is
  `ceremony_matrix/joined/ES256/login/signedOut/absent/complete`.
  Column 4 independently gives the same method and literal target.
  `tables.stepRows.indexByCase[1222]=1222`, `entries[1222][2]` is
  S/head, arrival and release 2, inputRef 1222, joinedHistory, open
  productionAnchors, offer admitted, open reachability.
  `inputs.indexByCase[1222]=1047`. Input `entries[1047]` identifies
  signedOut, ticketStatus, intentA, ownerA, connection 0, generation
  "1", framesignedOut, attempt [1] and receipt 1. Its full offset still
  has acceptedEnd open at wireAndDom. These labels supply neither request
  bytes nor a real connection, current owner or successful admission.
* [joins.json](joins.json) `histories[0].cuts[2].expected` and
  [join-plan](join-plan.md#first-increment-and-independent-oracle) line
  207 supply the comparison below. Keep the [session contract](../../../docs/migration/browser-account-session.md)
  177–186 and 263–285 authoritative. S `navigationHead/statusHead`
  (account_selector.qnt 216–223) explains vocabulary only. No S decision,
  unpublished implementation or blocked verdict is a prerequisite for
  observing these bytes.

## Actual call boundary

Use the package-private procedures in `odin/webhost/wire.odin` directly.
The following signatures use localweb names without their import prefix
in the last four lines, from `account_line.odin`, `account_authority.odin`,
`account_fields.odin` and `account_head_inputs.odin`, respectively.

```odin
head_end :: proc(data: []u8) -> int
parse_head :: proc(block: string, response: bool, head: ^Head) -> Head_Error
account_request_line :: proc(method, target: string) -> Account_Line
account_authority_fields :: proc(headers: []Header, port: u16) -> Account_Authority_Fields
account_fetch_fields :: proc(headers: []Header) -> Account_Fields
account_head_inputs :: proc(headers: []Header, peer_loopback: bool, announced: u64) -> Account_Head_Inputs
```

Follow `account_http_darwin.odin` 157–186 and 294–297 only for byte
selection and operand provenance. Per probe copy the exact fragments into
fresh caller-owned `[1024]u8` with checked remaining space and exact copy
counts. Keep independent immutable literals and a full byte snapshot.
Pass just `storage[:used]` to head_end. Check expected end before slicing.
On a matching complete end call `parse_head(string(storage[:end]), false, &head)`
once on a local Head. Check the actual error even for negative probes.
Require expected and actual .None before reading fields. Never inspect
a partially filled Head on .Invalid or .Too_Many. Skip unsafe work on a
mismatch and fail that probe. Count actual calls at their sites, per probe,
so a skipped observation or an untouched all-zero result cannot pass.

Check method, whole target, version, response-only status (int zero),
count (int, exact and within the 100 slots), every ordered lw.Header
name then value, has_length, chunked and length (u64). Check each string's
byte length before equality and verify nonempty borrows against the
corresponding start in storage using raw_data and literal offsets.
Only the parser trims outer SP/HTAB. Preserve case, repeats and empty
values. No map, sorting, joining, decoding, secondary trimming or rebuilding.
Use `hs := head.headers[:head.count]` unchanged for all three scans.
Call in the order above with `head.method, head.target`, then `hs, P`,
then `hs`, then `hs, peer, head.length`. Use separate scalar results.
Record each mismatch without short-circuiting later independent calls on
intact data. Recheck bytes including tail and unused guard space after
framing, parsing and every call. Snapshot descriptors after parsing and
check pointer, length, order and content again after each observer,
including unchanged line and framing scalars. Stop using damaged borrows.
After the last call clear Head and overwrite storage, then recompare all
saved values. No escaping slice, allocation, global scratch, thread or IO.

## Frozen wire and results

Decode escapes once as bytes. Concatenate the following lines with no
source indentation or physical newlines. Call this 138-byte prefix B.

```text
GET /api/v1/auth/status HTTP/1.1\r\n
Host: localhost:17879\r\n
Sec-Fetch-Site: same-origin\r\n
Sec-Fetch-Mode: same-origin\r\n
Sec-Fetch-Dest: empty\r\n
```

Base is B plus `\r\n`. Independently expect `GET` (3),
`/api/v1/auth/status` (19), `HTTP/1.1` (8) and these four descriptors.
Offsets are zero based from storage start.

| Name | Start / bytes | Value | Start / bytes |
|---|---|---|---|
| Host | 34 / 4 | localhost:17879 | 40 / 15 |
| Sec-Fetch-Site | 57 / 14 | same-origin | 73 / 11 |
| Sec-Fetch-Mode | 86 / 14 | same-origin | 102 / 11 |
| Sec-Fetch-Dest | 115 / 14 | empty | 131 / 5 |

Use P = u16(17879), peer = true unless changed below. Freeze these
typed expectations independently of the input storage and production.

```odin
lw.Account_Line{method = .get, path = .status}
lw.Account_Authority_Fields{host = .exact, origin = .absent}
lw.Account_Fields{site = .exact, mode = .exact, dest = .exact,
                  authorization = false, riela = false}
lw.Account_Head_Inputs{peer_loopback = true, announced = 0, cookie_field_present = false}
```

Compare in written field order, including authorization and riela
separately and their OR immediately after riela. Only for Base compare
forward to cut 2 Known Ids GET, /api/v1/auth/status, localhost at the
assumed P, absent Origin, same_origin, same_origin, empty, and Known
bool forbiddenFieldsPresent=false. No Cookie field agrees with the
field-free operand of cookie absent. It supplies no Cookie parser class,
pair syntax, session or identity. Compare announced to Known Wide "0"
as u64 zero, separately requiring no length field and no chunking.
The inventory's absent marker remains absent. Wrong and duplicate tags
cannot recover any particular value or order.

**Address and framing limits.** P stands in for prepared g.port.
No Host establishes a listener address, DNS result, matching bind,
Origin preflight, election or launch announcement. In `account_accept`
only the accepted source address type IPv4 and first octet 127 give
wire.loopback. The test injects a bool from the peer column. Cut 2 has
no peer Fact. No address comes from Head, Host or a forwarded header.
The parser resets length to zero, sets has_length on decimal Content-Length
(with u64 saturation), and tracks chunked separately. Only length reaches
the fourth call. Neither zero nor the four results encode coding, decoded
bytes, body shape, completion or surplus. Even an empty buffered tail says
nothing about future reads. Do not infer S announced zero, complete_zero
or status eligibility. No body consumption, chunk_feed or frame decision.

## Ordered controls

Each complete probe uses B, the indicated extra bytes, one final `\r\n`,
then the indicated tail. Dashes are zero bytes. Require used = end plus
literal tail length and exact tail equality. For incomplete offer B alone.
F0 = (false,false,0), F1 = (true,false,0), C = (false,true,0),
F2 = (true,false,2) in has_length, chunked, length order.
All successes require .None and one call each. Retain every Base value
except the explicit differences.

| ID | Extra | Tail | End | Count / framing | Observation differences |
|---|---|---|---:|---|---|
| Base | – | – | 140 | 4 / F0 | none |
| Peer | – | – | 140 | 4 / F0 | supply false, peer_loopback false |
| Port | – | – | 140 | 4 / F0 | supply P=17880, host .wrong |
| Fixed | `Content-Length: 0\r\n` | – | 159 | 5 / F1 | none |
| Extra | `Content-Length: 0\r\n` | `x` | 159 | 5 / F1 | none |
| Chunk | `Transfer-Encoding: chunked\r\n` | `0\r\n\r\n` | 168 | 5 / C | none |
| Short | `Content-Length: 2\r\n` | `{` | 159 | 5 / F2 | announced 2 |
| Mixed | M below | – | 219 | 9 / F0 | changes below |
| Incomplete | omit final CRLF | – | -1 | no parse | zero calls |
| Conflict | `Content-Length: 2\r\nTransfer-Encoding: chunked\r\n` | – | 187 | .Invalid | zero calls |
| Limit | 96 copies of `X:\r\n` then `Cookie:\r\n` | – | 533 | .Too_Many | zero calls |

The extra descriptors are literally `("Content-Length","0")`,
`("Transfer-Encoding","chunked")`, or `("Content-Length","2")`
respectively. Use literal lengths (14/1, 17/7, 14/1). Chunk includes a
second delimiter. Short has one buffered byte despite announcement 2.
Compare only the corresponding operands of rows 23/23, 2508/1842,
2516/1850, 2509/1843, 2512/1846 and 2514/1848 respectively for Peer,
Fixed, Extra, Chunk, Short and Conflict. All are controls only.

For Mixed replace the request target with `/api/v1/auth/status?` (20),
shifting subsequent starts by one. M is exactly

```text
hOsT: x\r\nOrigin: http://localhost:17879\r\nAuthorization:\r\nX-Riela-X:\r\ncOoKiE:\r\n
```

Append expected descriptors in order `("hOsT","x")` (4/1),
`("Origin","http://localhost:17879")` (6/22),
`("Authorization","")` (13/0), `("X-Riela-X","")` (9/0),
`("cOoKiE","")` (6/0). Expect path .other, host .duplicate, origin
.exact, both forbidden bits and their OR true, cookie_field_present true.
This synthetic cross-check forces full independent scans after a literal
target mismatch and a repeated Host. Empty fields contain no credentials.

## Falsification and acceptance

Freeze test and source hashes before clean execution. Require 11 probes,
10 parses, eight calls per observer and the three guarded skips. Report
only first probe ID and field in table order, framing endpoint then parse
error then native fields then observers as specified above, checking
integrity at every boundary. Continue all probes. Independently apply
each compiling one-site edit to the clean base with identical test data
and assertions. These are predicted first differences.

| Edit | First difference | Expected → changed |
|---|---|---|
| head_end returns len(data) on finding the delimiter | Extra end | 159 → 160 |
| parse_head stores false instead of true in head.chunked | Chunk chunked | true → false |
| account_request_line strips a trailing question mark before matching | Mixed path | .other → .status |
| authority compares Host to constant 17879 | Port host | .wrong → .exact |
| fetch scan ignores Authorization | Mixed authorization | true → false |
| head inputs force true peer | Peer peer_loopback | false → true |
| pass zero instead of head.length at the test call | Short announced | 2 → 0 |
| omit final descriptor only at head inputs call | Mixed cookie_field_present | true → false |

Pin the last two as separate wiring mutations with the oracle unchanged.
No acceptance on compilation failure, missing named test, wrong first
difference, surviving edit, truncation or incomplete execution.

Coordinator only after independent review. Check webhost with tests and
all three vets (nil-deref, uninitialized, atomic-access), debug -o:none
and fatal bad memory for Odin tests. Explicitly select
`-tests:webhost.account_head_wire` on Darwin and require one completed
test. The named list in `odin/localweb/check.py` does not select it.
Run existing account_dest_wire and external line, authority, fields and
head_inputs tests explicitly too. Retain all prior controls, package and
importer suites, actual test and production dependency exports separately,
address and thread sanitizers, safety, package, mode, ledger, default and
release web gates and final integration. Keep private artifacts under
.raven. Record commit, input closure, tools, commands, mutations, counts,
complete log paths and digests and final exits. No checks claimed here.

Keep A's phase, empty slot, current authority, lock, read deadline, parse
status, closed routes and replay intact. No guard construction, ordinary
admit, auth_admit, account_route, fallback, selector, browser, socket,
owner, dispatch or effect. Preserve 32 KiB, 100 fields, smaller caps,
128 slots and 15 s read / 5 s send. No new transition or exact algorithm
requires a new model or theorem. Any future such change needs its own
reviewed invariant, simulation and model check or exact theorem before
implementation. Preserve [remaining obligations](../proofs/binding/remaining.md),
all five keyed model checks, bounds, simulations, negative controls,
S imports and proof audits, AccountBounds and guards, AccountPort,
AccountAuth, separate A confirmation, ownership and race review, vectors,
current typed replay from init before reliance, packed V, asset and
installed checks. Binding Veil and web.safe timeouts remain without
verdict. No identical retry or substitute proof or model credit.

No selectorResult, selectorEffect, absentStatus, CASE, join or full head
credit. Keep missingFetch_run refusals 9–13 before 14–15. Neither
0.ready nor 1.request consumed, no 2.head produced for 3.frame. Keep
productionAnchors, joinedProjections, reachability, selectorSequence and
headReconciliation open, seven row deficits, 27 ledger gaps, 61 candidate
occurrences distinct from 74 tuple deficits and independent V receipt.
Setup 13, snapshots 12 and expectation 87 establish no run.
