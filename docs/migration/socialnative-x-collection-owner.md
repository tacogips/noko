# X collection owner request

Proposed adapter correction for [P1-1](socialnative-x-report-inputs.md#owner-request-boundary-p1-1-proposed)
against `12a727f9`. Inherit [X completion](xcompletion.md), [integration](x-integration.md),
[native X](socialnative-x.md) and all report-input witnesses and bounds.
This design changes only the outbound target of a due collection self read.

## Invariant and evidence

For lookup and author collection, each admitted turn requiring self must use
one fresh bodyless GET on the bound authority before any page. The entire
raw target must be `/2/users/me?user.fields=id%2Cname%2Cusername`.
The wire presented for credential attachment, digest and exchange must carry
those same bytes. No other caller acquires this behavior.

At `a5e62e1a`, under `crates/plugins/x/read/src`, both `collect.rs:244`
and `collect/author.rs:113` submit AccountMe. The shared builder in
`account_me.rs:8–13` encodes the single ordered value `id,name,username`.
Keep name on the wire even when the fixture supplies only ID and username.

At `12a727f9`, under `odin/connectors/x`, `collect_darwin.odin:283,345–355`
routes both modes through the same owner check. In
`integration_collect_darwin.odin:79–93,195–216`, the adapter creates a flat
id selection and dispatches self like posts. With empty history and a Valid
shape, `reader_wire` returns through `build_wire` before the extended branch.
`request.odin:91–98` emits all ten USER_FIELDS. The new row staging runs
only for pages. The reported terminal 0 for `author_checkpoint` is consistent
with this defect. Its line 444 compares only the path after urlsplit, so
both requests satisfy the assertion. A test change alone leaves the wrong
request in production.

## Private wiring for review

1. Integration adds an explicit `.account_me` branch in `collection_read`
   after the existing current/generation checks and environment setup.
   Accept only the bare self request from `collect_owner`. Reject stray
   IDs, query, times, since ID, page size, token or projection before
   lowering can discard them. Pass the same command, environment, turn
   budget and page allocator to a package-private Reader owner entry.
   Keep posts on `reader_read` and search on `reader_collection_page`,
   including first pages with no history. Reject unsupported kinds.
2. Reader keeps the public signatures and behavior of `reader_read` and
   `read_one`. Factor their bodies in `reader_exchange_darwin.odin` into
   private implementations taking an explicit private purpose (ordinary
   or collection owner). Only the new entry selects owner, with empty
   history and the ordinary cursor limit. Keep one scratch arena, one
   `reader_init`, one operation and one exchange. No exported switch,
   caller-supplied target, mutable operation flag or inference from id
   selection, rights, alias or missing invocation.
3. At the existing wire build in `read_one` (lines 191–199), keep the
   checked `reader_wire` call and its failure path. For owner only require
   a bound Read with command and operand IDs both account_me, exact
   operation right, Valid flat id alone, no history, and a successful
   uncredentialed bodyless GET on the resolved authority. Fail closed
   with Invalid on shape/build mismatch. Set only the local wire's target
   to the fixed escaped literal above **before** limit clamps,
   `attach_credential`, `soc.wire_digest` and assignment to `op.wire/op.seal`.
   This retains flat wire defaults and allocation checks. The literal has
   static lifetime. Never rewrite a sealed wire or send the intermediate
   target. Keep `reader_exchange_build` returning the stored wire once
   for the empty cursor. No extra probe, fallback, redirect or retry.

Retain `collection_admit` prebinding of all exact targets, empty self
selector, same alias, generation, pin/cache and live authorization through
publication, deadline (30 s cap), cancellation, lease and budget checks.
Keep one logical debit and existing byte accounting, including rejected
responses. Close the operation before destroying scratch. Reports borrow
the page arena through owner validation and recording. Keep turn-owned
copies for authorized observations. Preserve Reader subject and response
checks, case-insensitive valid handle matching, failure categories and
no page after failed self. No name requirement or new output field.

No dependency, public API, shared auth, signing, transport, spec, grant,
claim, cache, state, checkpoint, cursor, row mapping or proof changes.
Keep all timing, size, sampling, recovery and approval rules. Integration
and Reader review their respective edits before implementation. Independent
acceptance owns peer expectations. Any further governed change needs
separate review.

## Native witnesses required

* Exercise the production private preparation used by the bound exchange
  for both modes with synthetic bindings. Pin method, authority, raw target,
  empty body and unchanged limits. Check the resulting seal against the
  final wire and the exchange builder's returned bytes. A ten-field digest
  must differ. Check one self attempt, byte debit, valid 9/Owner accepted
  for 9/owner, then exactly the authorized page. Retain existing adapter
  fixtures and timestamp, allocation and failed-page controls.
* Reject wrong operation/right, extended or different selection, history
  and stray self operands. Exercise missing grants, stale generation,
  cancellation, expired deadline, exhausted budget, lease and construction
  failure with zero sends. Reject malformed, partial, wrong-subject and
  wrong-handle replies and revoked publication with no page or progress.
  Retain attempted usage and no author delta. Empty lookup and preview
  stay provider-free.
* Independently pin the ordinary flat id read in `tests/socialnative/x/probe.py`
  to `/2/users/me?user.fields=id%2Cname%2Cusername%2Ccreated_at%2Cdescription%2Clocation%2Curl%2Cverified%2Cprofile_image_url%2Cpublic_metrics`
  with id-only output, the extended read in `reader_probe/probe.py` to
  `/2/users/me?user.fields=id%2Cusername%2Cname`, and the writer actor in
  `execute_darwin.odin:263` and its peer to `/2/users/me?user.fields=id`.
  Keep each positive control. All three are negative collection vectors.

## Independent offline TLS witnesses

In `tests/socialnative/x/journeys.py`, use synthetic fixtures and
`Journey.take()` with its Host api.x.com, credential and script checks.
Compare the complete ordered list of (method, raw target, body) tuples,
including `("GET", "/2/users/me?user.fields=id%2Cname%2Cusername", b"")`
first whenever due. Derive literals independently of production. Reject
the three other variants, extra, missing, repeated or reordered fields or
parameters, literal commas, lowercase escapes and double encoding. Keep
decoded assertions as additional checks. Run each journey independently
so an earlier failure cannot mask the other.

For both second GETs require empty bodies and append this exact suffix
to the prefixes below, with no other parameters.

```text
&tweet.fields=id%2Ctext%2Cauthor_id%2Ccreated_at%2Clang%2Cpublic_metrics%2Centities%2Cattachments%2Creferenced_tweets&expansions=author_id%2Cattachments.media_keys%2Creferenced_tweets.id%2Creferenced_tweets.id.author_id&user.fields=id%2Cname%2Cusername%2Ccreated_at%2Cdescription%2Clocation%2Curl%2Cverified%2Cprofile_image_url%2Cpublic_metrics&media.fields=media_key%2Ctype%2Curl%2Cpreview_image_url%2Calt_text%2Cwidth%2Cheight%2Cduration_ms
```

**Lookup.** Isolate the `read_and_local` example with xr rights 10/1/2,
ordered related account_me/posts, empty selector and
`framed("noko.x.policy-target.v1", 2, "42")`. Its current provisioning
omits `framed("noko.x.collection-target.v1", 1, "42", 0)` required by
`collection_admit` for IDs 42,43 with maxPosts 1. Include it for success
and keep omission as a zero-send denial. Preserve unrelated read fixtures.
Require owner then `/2/tweets?ids=42` plus suffix. Assert Complete/0,
ok true, context n=1 and the actual `selected["data"]` envelope from
`collect_run` (the current payload fallback misses it). Require accountId 9,
requestedIds and returnedIds [42], deferredIds and pendingIds [43] as
string IDs, complete false, no failures, only 42 with Hi, selected
createdAt, _fetched_at and _account_id. Retain multi-row order checks.
Duplicate IDs Invalid and validated empty lookup Complete both send zero.

**Author.** Keep `author_checkpoint` xr rights 1/3/10, empty selector,
collection frame (0,2,a,b), both operation 3 query frames and xm missing
collection frame Denied/2 with zero sends. Every successful turn starts
with self then the following prefix plus suffix.

```text
/2/tweets/search/recent?query=from%3Aa%20OR%20from%3Ab&max_results=25&start_time=2026-01-02T00%3A00%3A00Z&end_time=2026-01-03T00%3A00%3A00Z
```

Require Complete/0, zero phases, non-durable, ok true, checkpoint 9/owner,
one page, no failures, incomplete with pending `page+/=`, posts 42 and 43
joined to a and b at 12:00 and 12:01 UTC January 2, selected createdAt only.
On both resumes insert `&next_token=page%2B%2F%3D` immediately before
`&start_time`. Cycle retains cursor with gateway-failure and empty terminal
clears pending and completes. For sampling 1/0 use only `from%3Aa` as
query value, no token, only 42 and retain drawn/skipped assertions.

**Owner refusal.** For both modes require exactly the same single owner
tuple and no page for a valid ID with mismatched handle (Denied/2).
Keep the existing lookup ID 8 versus bound 9 Denied/2 assertion separately.
There is a potential independent blocker here. `reader_decode_report`
returns Partial for a mismatched subject, failed decode reaches Partial
in `soceffects/session_darwin.odin:244–245`, and `collect_owner` propagates
non-Complete before its own Denied comparison. Record any discrepancy
for separate review. Do not replace the ID fixture, accept Partial in
its place or alter shared decoding in this repair.

Source inspection only. No new transition or calculation requires a new
model. Independent review, implementation, native and peer evidence,
safety, existing formal checks, replays, negative controls and final
integration remain open with the coordinator.
