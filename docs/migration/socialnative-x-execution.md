# X v1 execution amendment for review

Keep [xcompletion](xcompletion.md) lines 5–16, 205–233, 248–270 and
730–746, [socialnative](socialnative.md) and PS-X1–5. Historical paths below
are relative to `crates/plugins/x` at `a5e62e1aa6e2420f1a24de437dcba95ebf516340`.
They establish provider behavior. Native authority, recovery and exit categories
come from the reviewed migration contracts. Keep operation version 1, existing
seals and record formats. Require the exact current alias, role, subject,
client, origin, scopes, generation and policy targets, including explicit
empty target where applicable and empty file root for fileless calls.
Keep the 262,144-byte argument and embedded JSON limits, duplicate preflight,
deadlines, credential binding and send/publication checks.

## First mismatches

Static review at `42ae80e1` of `.riela/incoming/native-social-x-remaining.json`,
`.riela/incoming/xfr-mat1.log` and `tests/socialnative/x/journeys.py`.
Tuples give exit, category, confirmed and durable. Expectations below show
only asserted fields. The isolated wrapper catches exceptions. There is no
integrated exit or complete acceptance log.

| Journey and log lines | First divergence | Decision |
|---|---|---|
| writer_matrix 52–56 | After four vectors and successful 22 apply, status gave `2 Denied 0 false` for `0 Complete 1 true`. Replay unreached. | X production |
| serious_outcomes 93–95 | After five uncertain cases, unused 18 at +301 s gave `1 Unsent 0 false` for `2 Denied 0`. | Shared execution owner, X only |
| rule_validation 103–105 | After six invalid controls, first valid 41/76 gave `0 Complete 1 false` for `0 Complete 0`. Counter and wire assertions unreached. | X production accounting |
| read_and_local 106–109 | First posts lookup gave `1 Partial 1 false` for `0 Complete`. Projection, search and local legs unreached. | Open category conflict |

## Repost and local status

`write/src/mutations.rs` scoped/Repost and PS-X1 require the actor on the
wire. Keep writer xw, 22/repost_post, target 42, postId "42" and selection
reposted. Preview and fresh authorized apply each require reader xr with
1/account_me, matching issuer and subject, and one bodyless
`GET /2/users/me?user.fields=id` confirming numeric subject 9. Preview
issues only approval (`0 Complete 0 true`). Apply alone sends one
`POST /2/users/9/retweets` with `{"tweet_id":"42"}`. Match data.retweeted
true, select `{"reposted":true}` and require `0 Complete 1 true`.

`x/execute_darwin.odin` command_valid forbids a status reader but
init_operation binds its empty alias. Skip actor acquisition only for local
Status across actor rows. Keep `repost_post --account xw --grant repost_post
--status ID` operand-free with explicit empty status target. Keep main binding,
current status authorization before and after reopen, authenticated family,
operation and owner comparison, sealed target, correlation and parent chain
(`soceffects/status_darwin.odin`, journal.belongs). Assert exact first receipt
equality, same durable count and zero traffic for status and identical consumed
apply. Deny wrong owner/right or confirmation without traffic. Never restore
a missing saved result from the family receipt.

## Expiration before consumption

Use xw, 18/create_post, correlation expiry, select id and `{"text":"Hi"}`
for preview and apply. Only fresh approval permits one `POST /2/tweets` with
that body. Keep random 16-byte ID and constant-time keyed 32-byte confirmation.
`x/journal_darwin.odin` supplies times only. In `soceffects/execute_darwin.odin`
authenticate preview, exact plan, confirmation, times and launch binding,
preserving consumed reopen before testing freshness. At locked unused
admission separate X freshness denial from file and Before_Consume faults
(currently combined at line 71). Require positive starts, exact 300 s interval,
wall time in [issued, expires) and monotonic elapsed in [0, 300 s)
per `approval_darwin.odin`. Assert +299 eligible with both clocks fresh,
+300/+301, either rollback or stale login denied, zero new consumption,
claims, traffic or receipt on denial (`2 Denied 0 false`).

Keep genuine pre-consume faults Unsent, durable consumption, action and phase
claims before send, later freshness fences and matched synced receipt before
progress. Never remap all Unsent or reinterpret uncertain evidence as denial.
Exercise two contenders with one POST total, consumed reopen after expiry,
lost reply and sync cuts with no resend. Preserve other families unchanged.

## One validation POST, zero mutation phases

Keep operation 41/update_stream_rules, dryRun true, sole primary 76/rules.validate,
effective Read. Allow verified writer Bearer/OAuth1 with tweet.read, users.read,
tweet.write or explicit application with tweet.write. Preserve saved v1
`x.update_stream_rules` with `--connector-grant x.rules.validate@xw`.
76 is grant-only. Reject swapped, missing or extra related rights and validation
plan, apply, confirmation, correlation or status before sending. False or
absent dryRun requires 41 for live preview/apply, with 41 for live status.

Per `write/src/stream_rules.rs` and PS-X3, parse addJSON
`[{"value":"synthetic"}]`, select summary and with deleteAll true send exactly
`POST /2/tweets/search/stream/rules?dry_run=true&delete_all=true` with
`{"add":[{"value":"synthetic"}]}`. Check each flag once when present,
including false and omission independently. No redirect or retry even on loss.
Keep one page, 1 MiB reply ceiling and one decoded result item. Assert
meta.summary created, not_created, deleted, not_deleted 1–4 project exactly
to created, notCreated, deleted, notDeleted respectively. Preserve valid,
invalid, absent versus zero and strict counter checks.

`soceffects/session_darwin.odin` read_pages counts accepted pages.
Keep that evidence and item count separately in X read_operation for
validation. Return zero confirmed mutation phases to all consumers for this
mode only, preserving category, delivery, selected bytes and failures.
Assert `0 Complete 0 false`, one physical call per fresh CLI or saved
invocation, no intent, consumption, claim, durable effect receipt or live
change. Keep ordinary reads, shared paging, live 41 and driver unchanged.

## Flat posts coverage remains open

Keep xr reader 2/posts, ordered policy target framed with
`noko.x.policy-target.v1`, 2, "42", "43", arguments `{"ids":["42","43"]}`,
select id. Require one bodyless GET /2/tweets with ids=42,43 and existing
field and expansion parameters. Keep 1–100 unique strings of 1–19 digits,
one page, 100 items, 16 MiB JSON ceiling and 4096-byte cursor limit.
The fixture returns only 42 with unselected text, meta.result_count 1 and
no errors. Preserve its Complete assertion and exact posts `[{"id":"42"}]`.

Historical `read/src/post_lookup.rs` lines 120–189 returns a page in request
order with count from projected posts. `post_availability.rs` distinguishes
unknown/missing from unavailable/not-found or forbidden. The one-call case
in `recent_search/execute_tests.rs` lines 220–277 projects missing 906
alongside explicit errors through GraphQL. Neither that success nor
`graphql_read.rs` defines a native flat exit or complete bit. Both native
`x/execute_darwin.odin` read_decode and `reader_exchange_darwin.odin` mark
short coverage partial independently of errors. Count 1 describes returned
rows only. Collect's maxPosts=1 deferral cannot explain this request.

Leave both production and the disputed fixture intact pending independent
review of how clean unknown coverage maps to the native category under
socialnative's partial-result rule. Add separate controls for both IDs
returned (Complete, count 2, both selected), explicit error for 43 (Partial,
count 1, incomplete), duplicate and foreign roots. Compare page count
separately from rows, no durable effect, no hidden text or invented 43.
Do not substitute those controls for the original. Later collect requires its
own collection target and page grants, empty collect and local digest their
private local policy per [integration](x-integration.md). These remain unverified.

## Proof boundary

`soceffects/decide.advance` fences one phase by identity and durable events.
`tests/socialproof/xfiles` covers upload progress and regions, and
`xstate` covers collection, caches, digest, streams and their arithmetic.
None proves these four observations. Preserve every invariant, bound, refutation,
mutation control and replay. No Lean arithmetic change or model change for
binding guards, result accounting or projection alone. Require directed
production assertions above. If expiry repair changes lock, consume or
reopen transitions beyond splitting the existing verdict, first extend Quint
coverage for two contenders, expiry and crash cuts, refuting stale consumption
and duplicate send, with native replay. No execution or gate verdict here.
