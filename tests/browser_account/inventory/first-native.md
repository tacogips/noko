# First native B increment · observe the parsed lifecycle head

Design candidate against `0bfb136a1a736c19ff9f7993bf7658ddc684dc3e`.
Start with the request line. The field scan can land independently.
Both are production Odin functions in `odin/localweb`, initially called only
by external tests. Their invariant is that each reported fact describes
exactly the supplied bytes, independently of every other fact. No result
represents admission, refusal status, ownership, a lease or an effect.
A wrong method must leave the path visible. A repeated field must stay
repeated even if one value matches. Neither operation takes a guard.

## Where the facts come from

In `webhost/wire.odin`, `head_end` locates the first CRLFCRLF and
`parse_head(block, false, &head)` borrows method and target verbatim,
retains repeated headers in order and trims outer SP/HTAB on values.
In `account_http_darwin.odin`, `account_admit_head` maps parser errors to
invalid_head or too_many_headers. A partially filled Head on error is
unusable. The current route call passes method, target, headers[:count],
length as announced and wire.loopback as peer_loopback. Chunked is
separate. Zero length alone cannot establish a complete status frame.

Leave that caller, A's single Account_Wire, account_feed_frame and
account_flush untouched. In `localweb/account.odin`, account_route checks
phase, slot, ownership and parse result, calls admit and selects only
health or the numeric document. Keep account_routes_and_frames_are_closed
and A replay intact. Ordinary auth_admit in `auth_routes.odin` strips a
query, decodes the path and accepts either bound Host. It cannot supply
these literal observations. Leave it and extract_session_cookie unchanged.

The future isolated B account_auth_admit can call both functions on the
same successfully parsed head before ordinary auth_admit, while it owns
the input. It must independently claim the closed namespace, handle
invalid parse results, enforce all guards and prevent fallback. No call
from a dispatcher, host, CLI, browser, A selector or replay in this change.
No new parser, mount, state, service, IO, credential access or worker.

## Cut 1 · literal line in localweb/account_line.odin

```odin
Account_Path_Bytes :: enum u8 {
    other, status, register_options, login_options, register_finish, login_finish, logout,
}
Account_Method_Bytes :: enum u8 {other, get, post}
Account_Line :: struct {method: Account_Method_Bytes, path: Account_Path_Bytes}
account_request_line :: proc(method, target: string) -> Account_Line
```

Use two independent exact string switches. Only GET and POST map to get
and post. Match the **whole** target including the initial slash. The table
is the independent test transcription from [session B](../../../docs/migration/browser-account-session.md#b-complete-the-browser-ceremony)
and [pure decisions](../../../docs/migration/browser-ceremony-models.md#1-pure-decisions-and-external-drivers).
The verb column describes the reviewed request, never a filter here.

| Verb | Target | Path observation |
|---|---|---|
| GET | /api/v1/auth/status | status |
| POST | /api/v1/auth/register/options | register_options |
| POST | /api/v1/auth/login/options | login_options |
| POST | /api/v1/auth/register/finish | register_finish |
| POST | /api/v1/auth/login/finish | login_finish |
| POST | /api/v1/auth/logout | logout |

Everything else maps to other on that axis. No prefix match, URL decode,
case fold, trimming, query split, scratch or conversion to Auth_Route.
In `tests/browser_account/line/line_test.odin`, test
`account_literal_line` checks each pair, then the opposite verb on each
path. HEAD, get, empty and GET with trailing NUL each give other on status.
With GET unchanged require path other for status followed by ?, ?x, /,
NUL or #x, for /api/v1/auth/%73tatus, /api/v1/auth/Status, /, /healthz,
/api/v1/auth/device/info and /api/v1/account/instances. Include empty input.
A compiling edit mapping login_finish to register_finish must first differ
on the fifth table row at path. Query stripping must first differ at status?.
Keep literal test order. This loses the spelling of every other target,
including aliases and device paths. It cannot classify the refusal or
distinguish an unknown auth path from a public one.

## Cut 2 · fetch fields in localweb/account_fields.odin

```odin
Account_Field :: enum u8 {unobserved, absent, exact, wrong, duplicate}
Account_Fields :: struct {
    site, mode, dest: Account_Field,
    authorization, riela: bool,
}
account_fetch_fields :: proc(headers: []Header) -> Account_Fields
```

Initialize each field to absent explicitly. Walk the complete parsed slice
once. Use existing eq_fold on names only. For Sec-Fetch-Site, Sec-Fetch-Mode
and Sec-Fetch-Dest compare the first value byte-for-byte to same-origin,
same-origin and empty respectively. Record exact or wrong. Every later
occurrence sets duplicate regardless of previous classification. Never
coalesce, trim again or stop on a fault. Independently latch presence of
Authorization and any name starting with X-Riela- using eq_fold on the
prefix only after checking its length. Ignore those values entirely.
Ignore other names including Cookie. Zero output means unobserved.

In `tests/browser_account/fields/fields_test.odin`, test
`account_fetch_observations` starts with the exact triple, then omits
each field separately, then duplicates each with identical values and
mixed-case names. Test wrong then exact, exact then wrong and a third
occurrence. Exercise wrong values cross-site, navigate and document
respectively, empty value, Same-Origin, comma list and trailing space at
this parsed-input boundary. Require all unaffected fields unchanged.
Test nil, unrelated names, X-Riela without the dash, Authorization-X,
Authorization, X-Riela-Profile, x-RiElA-cSrF and x-RiElA-Synthetic.
Use empty synthetic ignored values. Put both forbidden names after a
duplicate and require both bits. A first-wins edit must diverge at the
first repeated site, a case-sensitive prefix edit at x-RiElA-cSrF.
No Host, Origin, Cookie, media, size or precedence conclusion follows.
Wrong collapses distinct values and duplicate loses order and multiplicity.
Keep original operands for any later comparison needing those distinctions.

## Independent comparison at ceremony 1222

Use [join-plan](join-plan.md#first-increment-and-independent-oracle),
[head coverage](head-coverage.md), S headOf and Pred.lifecyclePath /
lifecycleFetch as cross-checks. Freeze the ordered literal expectations
above outside production before implementation. Never derive them from
AUTH_ROUTES, observed returns, census output or a replay. Unit probes
beyond the pinned literals carry no CASE credit. Preserve the original
[assembly](cases-assembly.md), [join pin](join-evidence.md) and source
revisions. No JSON input, generated fixture or expected tag enters either API.

* Head row 2326, step 0, inputs.rows["17"] supplies method and target at
  columns 10–11 and site_fields, mode_fields, dest_fields at 3–5 with
  extra_header none at 6. Use the literal GET status pair and one of each
  exact field as separate tests. Its localhost:17879 belongs to that
  candidate only. Keep absentStatus and service dispatch outside both.
* Compare actual get/status to joins.json histories[0].cuts[2].expected
  method/target via the unique literals above. Compare the three exact
  results to fetchSite/fetchMode/fetchDest same_origin/same_origin/empty,
  and the OR of the two observed bits to forbiddenFieldsPresent false.
  Compare both bits separately too. In S these correspond to verb,
  routeName plus literal target, site/mode/dest and absent extra.
  Never invert other or wrong into a specific model fixture.
* This is only a partial input comparison for S.head at Steps 1222/2,
  input 1047. No observation of 0.ready or 1.request, browser scrub,
  peer, Host, Origin, cookie absence, announcement, current owner,
  selectorResult or selectorEffect. No 2.head producer for 3.frame.
  Keep missingFetch_run 9–13 before candidate 14. Preserve all five
  cut gaps, seven row deficits, 27 ledger gaps and independent V receipt.
  Setup 13, snapshots 12 and final expectation 87 supply no initial
  state or whole-run zeros. The [Open census](census-evidence.md) and
  single structural ledger leave all-case joins and B acceptance open.

## Ownership and acceptance

No imports added to localweb. Use package-private helpers only. External
test packages import core:testing and lw "noko:localweb". Borrow immutable
strings, header array and backing bytes through return only. Return scalar
values by copy. No allocation, retained view, global scratch or logging.
Tests compare input bytes and header order before and after against
independent constants, overwrite caller buffers after return and recheck
saved results. Report only probe ID and differing field. Check clean and
one-site edits on identical inputs. Missing tests, early termination,
build failure or a different first divergence fail the control.

Future coordinator commands from the root, with private D under .raven,
prepared toolchain and default check mode. Run the shared check once per
changed input and the corresponding external test independently.

```sh
odin check odin/localweb -no-entry-point -o:none -vet-nil-deref -vet-uninitialized -vet-atomic-access
odin test tests/browser_account/line -collection:noko=odin -debug -o:none -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:"$D/line"
odin test tests/browser_account/fields -collection:noko=odin -debug -o:none -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:"$D/fields"
```

Require independent review of the exact change, imports, test names and
mutation sites. Bind commit, source and tool hashes, commands, complete
logs with paths and digests, final exits and test summaries. Retain package
and importer tests, safety, dependency and check-mode checks, sanitizers,
ledger, default and release web gates and final integration suite.

These are stateless byte observations upstream of S decisions. Require
current keyed S evidence including account_predicates, simulation, exhaustive
verification and named refutations before relying on its projection.
No new transition or exact arithmetic needs a new model or theorem here.
Keep [ordered implementation](../../../docs/migration/browser-ceremony-models.md#ordered-implementation-after-review)
and [remaining obligations](../proofs/binding/remaining.md) intact before
dependent implementation. Binding Veil and web.safe still have no verdict.
No identical timeout retry or proof substitution. Preserve A separately,
all five model bounds and controls, binding proof audits, AccountBounds
and companion guards, AccountPort, AccountAuth, native vectors, current
typed replay from init, ownership and race review, joined hooks, packed V,
asset and installed gates. No execution or acceptance claimed.
