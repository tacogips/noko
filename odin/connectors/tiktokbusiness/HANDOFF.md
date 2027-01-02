# TikTok Business adapter

The pure package is `connectors/tiktokbusiness/spec`. IDs 1–9 follow the
historical inventory, with canonical grants from `resolve` and alternate
word selectors from `select`. Dotted canonical names are required as grants.
Requests and replies are bounded by the descriptor. There are six read
operations and three one-phase, manual status updates.

Saved views use `TikTok_Business_View` and `TikTok_Business_Grant`.
For status updates, operands are exactly `advertiserId`, `resourceId`,
`resourceFamily`, and `status`. For reads, use `advertiserId` where
required, optional `ids`, `page`, `pageSize` on paged resource lists,
and `startDate`, `endDate`, `dataLevel`, `dimensions`, `metrics`
on inline reports. Reports can instead use `advertiserId` and a pinned
`input` reference with the exact read grant.

The existing shared protocol owns approval expiry, exclusive claim,
durable publication and restart. A status plan binds one advertiser,
one resource, the manual family, the requested status and its confirmation.
Scope derives from the independently approved account policy. Preview and
receipt inspection cannot submit. Only exact, complete response evidence
can complete a claimed update. A lost response leaves the action fenced.

The registry and compiler depend on the pure inventory. The CLI composes
account bindings and the shared executor. The coordinator owns the shared
dispatch arms, runtime tests, and safety and acceptance gates.

A subsequent deliberate status action can name a completed `afterReceipt`.
The authenticated scope metadata and shared status result must match the
same resource and operation before the successor can be previewed or used.
The predecessor ID selects one stable action slot, so competing previews
from the same completed predecessor share the same exclusive claim.

The compiler adapter expects these pure accessors on the shared checked
cursor, which this checkout declares with file-private storage:

- `social_literal_kind(Social_Literal) -> Social_Literal_Kind`
- `social_literal_len(Social_Literal) -> int` for object members or array items
- `social_literal_member(Social_Literal, string) -> (Social_Literal, bool)`
- `social_literal_item(Social_Literal, int) -> (Social_Literal, bool)`
- `social_literal_text(Social_Literal) -> (string, bool)`
- `social_literal_uint(Social_Literal) -> (u64, bool)`
- `social_literal_file(Social_Literal) -> (Social_File_Ref, bool)`

The dispatch selector uses the normal social `related` field for
`advertisers.list@APP_ALIAS` and the `read` field for a report file.
The family adapter implements preview, bind and run using these shared
views and rights. Bind returns the same checked commitment for the original
consumed launch. Run requires the host to supply that admission commitment
and the pinned dispatch identity. The added family launch pin is private
recovery metadata and cannot publish a host result.
