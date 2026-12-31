# X collection owner subject refusal

Design against `41eba6b1`. Keep the [owner request](socialnative-x-collection-owner.md)
and [X completion](xcompletion.md) contracts. Only the Reader owner needs
a production edit, in `odin/connectors/x/reader_exchange_darwin.odin`.

## Invariant and diagnosis

A due collection self read can release a page request only after a fresh,
authorized self response matches the bound subject exactly and the expected
handle under the existing ASCII case fold. A well-formed foreign identity
denies collection. Ordinary Reader must still reject that same response
as Partial. Neither may expose the foreign identity.

In `.riela/incoming/xdiag-self1.log`, `lookup_owner_subject` observed
Partial/1, zero phases, non-durable, with only cacheStatus under data.
The assertion in `tests/socialnative/x/journeys.py:589` follows the exact
single owner GET assertion. The peer list there was already drained.
There was no posts request. The separate lookup and author runs reached
terminal 0. The subject case supplies 8/Owner against 9/owner, whereas
the handle refusals supply 9/other. The native fixture in
`collection_owner_darwin_test.odin` leaves the category for 8 unpinned.

`reader_decode_report` currently combines ID inequality with invalid
fields and errors, returning an empty report and Partial. Consequently
`reader_exchange_decode` returns false, `soceffects/session_darwin.odin`
`fetch_page` returns Partial and `read_one_for` propagates the unconfirmed
outcome. In `integration_collect_darwin.odin`, `collection_read_report`
records attempted usage but extracts no self fields on failure.
`collect_owner` in `collect_darwin.odin` records before returning the failure.
Only 9/other reaches its handle comparison. By then the reason for a
rejected decode is lost.

## Preserve the reason at decode

1. Carry the existing private `Reader_Purpose` from `read_one_for` into
   its stack-local `Reader_Exchange` and pass it to a trailing, default
   `.Ordinary` parameter of private `reader_decode_report`. Only
   `reader_collection_owner` selects `.Collection_Owner` after the adapter's
   bare request check. Retain all `reader_prepare_wire` checks. Never
   infer purpose from selection, URL, alias or missing invocation.
2. Keep the single bounded parse, envelope, errors, includes and
   provider-failure checks. In the account_me branch first retain Partial
   for missing or mistyped ID or username, empty username or partial data.
   Split out the existing exact string inequality. Only on inequality,
   for Collection_Owner with both IDs satisfying `spec.digits(text, 19)`
   and username satisfying `collect_handle` (1–15 ASCII letters, digits
   or underscore), return an empty report and local category Denied.
   All other inequalities retain empty Partial. Use `op.expected_actor`
   from the bound identity, never an input override. No numeric conversion,
   normalization or name requirement. Leave matching IDs on the existing
   path, including collection's final subject and handle checks.
3. Use the existing per-exchange `state.category` as the precise signal.
   Denied here means only the validated owner mismatch. Keep decode false,
   zero items and no confirmation. Never pass mismatched data through as
   a successful page. After the existing budget settlement, inside the
   unconfirmed branch only, return usage alone with Denied when purpose
   is Collection_Owner, operation is account_me, local decode category
   is Denied, confirmed is zero and pager category is Partial. This is
   the pager's failed-decode path. Otherwise retain the current category
   selection including local Unsent. A zero-initialized exchange has
   category Invalid and cannot trigger this rule. Preserve the early
   byte-overrun result and all confirmed paths.

This adds no second parse, allocation, callback, public field or import.
Keep operation close before scratch destruction. The report borrows the
page arena, and only existing turn-owned observation copies survive it.
Keep exact collect, self and page grants and targets, generation, lease,
pin, cache, deadline, cancellation and live authorization gates. A rejected
decode never reaches Publish. A valid decode still requires Publish before
confirmation. Preserve the final stop check and cache receipt precedence,
including Unknown. Keep the one request debit, received bytes and conservative
charge when no bytes are available. Preserve `collection_cache_observe`
and `collect_record(..., false)`, including separately approved usage on
failure. No author delta, page, checkpoint progress, retry or new authority.

## Paired offline controls for implementation review

Use the same synthetic binding 9 and response bytes through ordinary
Reader and through real collection admission for both lookup and author.
Exercise the production exchange and final result separately. Keep the
independent journey and all existing assertions intact.

| Self reply or gate | Ordinary Reader | Collection owner |
| --- | --- | --- |
| 9/Owner, live, expected owner | Complete/0, selected fields only | Self succeeds, then exactly the authorized page and unchanged happy result |
| 8/Owner, live | Partial/1, no output even in SDK provider failure output mode | Denied/2, no page |
| 9/other, live | Complete/0 | Denied/2 at the existing handle check |
| Truncated JSON, duplicate ID key, absent or numeric ID, absent or empty username | Partial/1 | Partial/1, no page |
| Foreign ID with 20 digits or non-digits, or 8 with invalid handle or nonempty errors | Partial/1 | Partial/1, no page |
| 9/Owner, Publish refused after decode with binding otherwise current | Denied/2, usage only at exchange | Denied/2, no page |
| Principal revoked before binding | Denied/2, zero sends | Denied/2, zero sends |

Also revoke the actual principal after admission. Require stale revalidation
to block further traffic and publication. Distinguish denial at the Reader
gate from a stopped collection turn, where the existing final stop guard
returns Unsent/1 with no output for a non-durable, known result. Pair with
a live control at the same boundary. Verify Publish is reached on valid
decode and never on malformed or foreign data. Retain errors-only provider
failure behavior, non-2xx and transport failures, allocation failure,
exhausted budgets and missing related grants as separate controls.

For received refusal bodies assert one logical attempt and exact decoded
body byte debit even on rejected publication. Check usage-only reports for
foreign ID, malformed decode and Publish refusal. For ordinary pure collection
refusals with a live turn require zero phases, non-durable, ok false and
only cacheStatus under data. Require the one bodyless GET to
`/2/users/me?user.fields=id%2Cname%2Cusername` and no follow-up. Preserve
ordinary flat and extended targets, timeline and writer actor verification,
all actor and input limits, model bounds, proofs, negative controls and
replays. No shared pager, grant, state machine or check changes.

Source and supplied diagnostic inspection only. Implementation, independent
review, native and peer controls, safety, formal and final integration
checks remain open with the coordinator.
