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

Limit production edits to `x/integration_collect_darwin.odin:collection_read`.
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

* Extend `journeys.py:author_checkpoint` independently. Missing collection
  target denies xm before traffic. Keep xr rights 1/3/10, empty target,
  framed a,b collection and both full and sampled query targets. Check two
  empty-body api.x.com GETs, `/2/users/me` with user.fields=id,username,name
  then `/2/tweets/search/recent` with January 2–3 UTC 2026 window,
  `from:a OR from:b`, max_results 25, unchanged fields and author expansion.
  Assert 9/owner, 42 and 43 at 12:00 and 12:01 UTC with authors a and b,
  selected camel case only, one page, no failures, incomplete. Resume
  `page+/=` as `page%2B%2F%3D`. Cycle keeps cursor with gateway-failure,
  empty terminal clears pending, sampling 1/0 requests from:a and returns 42.
* Exercise the X completion lookup example with exact 10/1/2 grants and
  framed targets. Owner then GET /2/tweets for 42 only, 43 deferred and
  pending. Preserve provider post order, input ID order, selection and
  _fetched_at/_account_id. Keep duplicate/empty/wrong-owner counts 0/0/1.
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
for coordinator verification. Source review only.
