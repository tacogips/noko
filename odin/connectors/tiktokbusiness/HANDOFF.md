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
