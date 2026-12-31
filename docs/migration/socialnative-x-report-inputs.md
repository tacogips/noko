# X collection rows and OAuth1 request representation

Two independently reviewable repairs for matrix 2, changes 1 and 3. Inherit
[native X](socialnative-x.md), [X completion](xcompletion.md),
[integration](x-integration.md) and [socialnative](socialnative.md) in full,
including every grant, limit, failure and negative control. Historical paths
below are under `crates/plugins/x` at `a5e62e1a`. Use only existing synthetic
fixtures and the offline TLS peer in `tests/socialnative/x`.

## Collection adapter

Historical `read/src/post_details.rs:223–228` maps provider `created_at` to
`createdAt` before lookup and author admission. Native `reader_query.odin`
requests it, but `reader_exchange_darwin.odin` returns raw rows. Collection
bypasses the mapping in `reader_projection.odin:239`. The absent key gives
`collect_bound` an empty date, explaining zero accepted pages inside Complete.

Limit the row repair to `x/integration_collect_darwin.odin:collection_read`.
After existing status and cache observation checks, stage search and lookup
rows locally. Copy row descriptors and key/item arrays with checked sizes and
allocations in the supplied page arena. Rename exactly one root `created_at`
in place on the copy, preserving the value byte for byte. Reject provider
`createdAt` even alongside an equal value, duplicate keys and ambiguous author
joins. Keep the existing author_id join to includes.users, order, metadata,
cursor and partial lookup rules. Publish the staged slice only as a unit.
Keep internal camel-case fixtures, flat reads and account_me unchanged.

Leave required string, date and window checks in `collect_admit_page` and
`collect_lookup_rows`, including author filtering versus lookup rejection
outside [start,end). Never synthesize a timestamp. Keep malformed report
and allocation failures distinct (Partial and Unsent), retaining attempts
and authorized usage observations. Preserve turn-owned clones before arena
release. No failed page contributes posts, author delta, cursor advancement,
recent IDs, sampling progress or coverage. Preserve earlier accepted work,
failure diagnostics and outer envelopes. Keep matching owner/config restore,
suffix/prefix and fresh head, completion-only since_id and cache approvals.
Retain the 30 s cap, cancellable end+11 s wait and one-second future guard,
8,000,000 input/output and 6,000,000 post bytes with all reserves, 8192-byte
history cursor, 100 recent IDs and 10000 history pages.

### Owner request boundary (P1-1, proposed)

**Historical acceptance target.** At `a5e62e1a`, both `read/src/collect.rs:244`
and `read/src/collect/author.rs:113` submit `ReadPlan::AccountMe`.
`read/src/recent_search/execute.rs:364–383` calls the builder in
`read/src/account_me.rs:8–13`. With `core/src/auth.rs:9–40` its exact target is
`/2/users/me?user.fields=id%2Cname%2Cusername`.
`read/tests/collect_lookup.rs:80–90` independently matches the decoded
`id,name,username`. The author mocks at `read/tests/collect_author.rs:272–279,351–358`
check method, path and counts, leaving query order to the shared builder.
Keep all three fields, including display name, even though collection uses
only checked ID and handle.

**Current diagnostic target.** In `odin/connectors/x`,
`integration_collect_darwin.odin:79–93,201–220` builds a flat id selection
with no projection and calls `reader_read` for self.
`spec/operands.odin:232–249` gives .Valid. With empty history,
`reader_exchange_darwin.odin:182–191,246–257` and `reader_query.odin:80–94`
take the early `build_wire` return. `request.odin:72–78,91–98,238` encodes
`USER_FIELDS` as the single pair in
`/2/users/me?user.fields=id%2Cname%2Cusername%2Ccreated_at%2Cdescription%2Clocation%2Curl%2Cverified%2Cprofile_image_url%2Cpublic_metrics`.
Keep this exact positive flat-read witness and id-only output in
`tests/socialnative/x/probe.py:166–174`. Expect these same bytes when
diagnosing either collection mode with only the row repair applied.
The extended reader's `id,username,name` (`reader_probe/probe.py:88`) and
the writer actor's id-only request (`execute_darwin.odin:263`) remain
separate witnesses. None of these three variants satisfies collection parity.

**Separate correction required.** `xcompletion.md:5–11,75,764–779` requires
independent historical wire comparison. `collect_HANDOFF.md:81–100` gives
the adapter query ownership under the authorized single read. The empty
resource selector (`socialnative-x.md:43–48`) and right 1 on the same alias
do not establish field parity. Retain the historical target without any
grant change. Accepting ten fields for collection would require an explicit
reviewed contract amendment. This proposal grants no such exception.

Keep the discrepancy open for separate adapter review before collection
acceptance. Scope that correction to a private collection self-read path
from `collection_read` through Reader's existing one-read machinery. Choose
the historical query only for that bound account_me read before credential
attachment and sealing (`reader_exchange_darwin.odin:191–205`). Preserve
authorization, limits, lease, cancellation, usage and response checks.
No public selector, shared field changes, extra probe, fallback or retry.
Leave row staging and OAuth1 work in their existing order and scope.

### Collection witnesses

For both journeys compare the first owner exchange against the literal
historical target above, bodyless GET on api.x.com, whenever self is due.
Compare the entire raw target, including order and uppercase escapes.
Reject extra, repeated, missing or reordered fields or parameters in the
wire assertion. A diagnostic match alone leaves acceptance open.

* Extend `journeys.py:author_checkpoint` independently. Missing collection
  target denies xm before traffic. Keep xr rights 1/3/10, empty target,
  framed a,b collection and both full and sampled query targets. Check two
  empty-body api.x.com GETs, the exact owner request first,
  then `/2/tweets/search/recent` with January 2–3 UTC 2026 window,
  `from:a OR from:b`, max_results 25, unchanged fields and author expansion.
  Assert 9/owner, 42 and 43 at 12:00 and 12:01 UTC with authors a and b,
  selected camel case only, one page, no failures, incomplete. Resume
  `page+/=` as `page%2B%2F%3D`. Cycle keeps cursor with gateway-failure,
  empty terminal clears pending, sampling 1/0 requests from:a and returns 42.
* Exercise the X completion lookup example with exact 10/1/2 grants and
  framed targets. Exact owner request then bodyless api.x.com GET
  /2/tweets for 42 only, 43 deferred and
  pending. Preserve provider post order, input ID order, selection and
  _fetched_at/_account_id. Keep duplicate/empty/wrong-owner counts 0/0/1.
  Wrong owner stops after that same exact owner request with Denied.
  In both modes try missing, non-string, invalid, alias collision, bad
  second row and allocation failure. Require zero batch progress, failed
  shard or lookup-unavailable with IDs pending, and unchanged usage rules.

## OAuth1 serialization

Historical `write/src/oauth1.rs` emits comma-space and its test at line 277
splits on that literal. Native `secret.visible` requires 0x21–0x7e, so
`transport.odin:549–561` refuses the value before first write. The reviewed
contract fixes signing semantics. For identical inputs including nonce and
time, require identical normalized pairs, signature base bytes and signature.
It gives no guarantee of whole-header byte identity or successful delivery.
`soceffects.wire_digest` binds credential name and prefix, omitting its value.
The legacy splitter cannot parse compact output. Preserve its signature and
stop-on-failure assertions independently of that formatting assumption.

Only change the two separators in `x/oauth1_darwin.odin:oauth1_signed_header`,
between fields and before oauth_signature, to bare commas (RFC 5849 §3.5.1
allows zero following whitespace). Exactly six spaces disappear. Keep one
separate `OAuth ` prefix, field order, quotes and escapes. No transport,
secret, digest, cryptography or caller changes. Preserve positive clock,
fresh nonzero nonce, visible four-part bundle (8192 total, 1–1024 each),
unsealed target, exact API or restricted upload shape, 16 KiB query/form
limits each, 256 pairs including OAuth and 8192-byte header buffer. Wipe
scratch after copying, retain the owned signature through synchronous use
and destroy once. Keep leases, login, scopes, ticket, deadline and binding
checks through publication. No fallback, redirect or retry. Preserve pre-entry
Unsent (active saved Failed), uncertain entered writes Unknown and all cuts.

* In `account_darwin_test.odin` pin the **entire** existing fixed POST vector
  at 1000/fixture-nonce, retaining its exact signature suffix. Check visible
  value, no scheme inside or secret components, escaped path, duplicates,
  plus versus %2B and injected OAuth rejection. Reject bad clock, bundle,
  audience, sealed target and malformed upload before send.
* Independently verify captures in memory against `core/src/auth.rs` and
  its RFC vector with standard library primitives. Require one Authorization
  field and prefix, seven unique quoted fields, fixture time 1767441600 and
  distinct nonces. Compare compact bytes and parsed pairs against the spaced
  reference for fixed inputs. Recompute from actual method, HTTPS Host,
  escaped path, duplicate-preserving decoded query and URL-encoded form
  only, sorting encoded names then values, excluding signature, multipart
  and JSON. Compare HMAC-SHA1/Base64 results without logging material.
* Keep `attached_oauth1` xw 18, xu 54/72/73/77, xs 78, matching issuer,
  subject and client, pinned file/root and read grant. Missing grants,
  wrong principal or root send nothing. Require four upload.twitter.com
  POSTs to /1.1/media/upload.json, fixture INIT form (1048673, image/png,
  TweetImage), media_id_string 123, multipart APPEND 0/1 (1048576/97
  exact bytes), form FINALIZE, then api.x.com POST /2/tweets with hello
  and media_ids ["123"], durable Complete/5, id 81 only. STATUS GET only
  while pending. Valid empty 204 framing is a separate peer repair.
* Independently retain saved run 12 step 1, sealed preview/launch, xt 48
  framed (1,42), explicit api.twitter.com/oauth1 in operands and grant.
  Wrong or omitted selectors refuse preview/fresh without consumption or
  sends. Exact fresh sends one PUT /2/tweets/42/hidden with hidden=false,
  saved Ok and only ok=true. Resume without host publication stays Lost
  with zero sends. Retain the subsequent stream fence test.

## Proof boundary

Neither repair requires a new proof before implementation. Both restore
representations at existing boundaries. No arithmetic, signing algorithm,
admission, recovery or delivery transition changes. Existing xstate, xfiles
and soceffects obligations do not establish byte interoperability. Keep all
proofs, bounds, refutations, mutations, replays and acceptance gates open
for coordinator verification. Source review only. No verdict on this
amendment or the separate owner correction. Independent re-review,
implementation, tests, safety and all coordinator gates remain open.
