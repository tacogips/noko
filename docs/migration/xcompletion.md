# Native X completion design for review

## Scope and decision

Source baseline is `a5e62e1aa6e2420f1a24de437dcba95ebf516340`. Below B means
`bins/noko-x-{reader,writer}` and P means `crates/plugins/x` at that tree.
Use their src and tests, including `crates/services/noko-adapter/src/x_workflow.rs`,
as the behavioral reference. The X probe in `.riela/gap-after-integration.json`
is a historical gap report. Registration now exists. Keep the stricter authority,
ownership and recovery rules of [socialnative](socialnative.md), the
[X guide](socialnative-x.md), both connector HANDOFFs and PS-X1–5.
This is a design, with no execution evidence.

The independent oracle is `tests/native_completion/social/inventory.json` and
its inventory-sources.md. Match the **set** in discovery, with no aliases counted.
In `odin/connectors/x/spec`, VERSION 1, get/resolve/resolve_root and the explicit
routable predicate currently expose these 32 of 65.

* 1–4 account_me, posts, search_posts, following_timeline and 16–17 stream.sample,
  stream.filtered have read paths. Legacy projections and saved streams still need work.
* 18–31 create_post, reply_to_post, quote_post, delete_post, repost_post,
  unrepost_post, bookmark_post, remove_bookmark, like_post, unlike_post, follow_user,
  unfollow_user, mute_user, unmute_user have single-request effects.
* 32–43 create_list, update_list, delete_list, add_list_member, remove_list_member,
  follow_list, unfollow_list, pin_list, unpin_list, update_stream_rules,
  create_article_draft, publish_article have single-request effects. Dry-run is denied.

The missing 33 are collect, digest, four DMs, 24 OpenAPI writes and three
multipart writes, enumerated below. This gives four read roots, four reader commands
and 57 writers. IDs 5–9 lists.get, lists.members, lists.posts, articles.get,
users.get stay schema-only, individually denied including help, saved registration,
root aliases and grants until separate endpoint and projection fixtures are reviewed.
Never count related objects from a write. Keep IDs 10–74 intact. Append public
`digest` at 75 with a required input and payload selection. Keep IDs 11–15 as
internal exact action rights, never five extra public operations. Resolve action
from validated input, require BOTH `--grant digest` and
`--related-grant digest.<operation>@ALIAS`. No generic digest write authority.
Keep internal rights in a separate closed catalog, outside routable and public help
lists. Use explicit tables for effective mode and required rights, shared by parse,
registry, compilation, workflow validation and execution. A missing entry denies.
Enable each public row only with a real decoder, gate, executor, matcher, output,
status where applicable, help and independent success/refusal cases.

For review reserve policy-only IDs 76 rules.validate, 77 media.initialize,
78 media.status, 79 cache.author.read, 80 cache.author.write, 81 cache.usage.read,
82 cache.usage.write and 83 memory.read. Resolve these by an explicit right
table alongside the action rights. Keep them out of spec.ID iteration and
reject them as command IDs. A primary **grant** can differ from the command
only for validation of row 41, where it must be 76. Require the exact read/write pair for
each enabled read-modify-write cache, scoped to its reader alias and root.
Use a private owner-approved local capability record for digest and offline
state, with the same exact ID/name, alias, root, target, limits and generation
checks, never a fabricated OAuth lease. Read-state needs an exact read grant,
persist-state needs read and create grants for the selected backing file.
Pure transforms require only the local dispatcher and action rights. The
host must verify that record before execution, without opening credentials.

## Merge boundaries and interfaces

Here x, registry and socialauth are under odin/connectors. Host packages
are under odin. Freeze the spec and
signatures first, join consumers last. New names in this table are proposals.
Keep existing exports and positional constructors source compatible or convert
all users together. Never merge placeholder implementations.

|Owner|Exclusive edits and delivery|
|---|---|
|Integration|All existing x/spec files, x/{parse,policy,execute_darwin,journal_darwin}, new x/contract and rights composition, registry/family_x, cmd/noko, operator, guides, flowplan/native_x and affected shared native records, runhost/x and grant switches. Own the final routable list, examples, CLI and saved joins.|
|Reader|x/read_projection, timeline_darwin, stream_darwin and new x/reader_* including legacy read lowering, SDK, bounded read exchange, memory and cache storage. Own read-only query building in new files.|
|Collection|New x/collect_* files for lookup, author windows, sampling, admission, accepted cache deltas and output. Own corresponding pure transitions and exact arithmetic obligations.|
|Digest|New x/digest_* files for all five actions, private file and KV, compare and commit, state proof and replay.|
|Writer|x/request, reply, article_rules and new x/write_* for mutation lowering, wire encoders and matching including DMs, rule validation and OpenAPI. Delegate read query construction to reader. Own final body construction with media IDs.|
|Media|New x/media_* for file preflight, standalone multipart, attachments, typed predecessor recipes, processing and progress. Own upload model and range proof.|
|Shared execution and accounts|Only this owner changes connectors/soceffects, socialauth, auth or transport if needed, plus new x/account_* and OAuth1 signing. Own protected import, scope verification, special upload audience and any shared phase extension described below. Coordinate changes with other importers.|
|Independent acceptance|Own external driver, TLS peer, saved and CLI consumers under tests/socialnative/x. Each component supplies separate fixture inputs and unit tests named for its lane. Independent owner derives expected wires and outputs from B/P, never from production tables. Leave frozen inputs, validation and scheduling tools intact.|

Keep spec pure, with no TLS, SQLite, Darwin or host imports. Keep file-local helpers
private, focused files under 1,000 lines. Use the existing x package to compose
policy and IO. Separate pure transition files/packages where external replay needs
access, with no writer import from reader logic. The host owns store, anchored
descriptors, clock, cancellation, output and allocator. Stable seams follow.

* Keep `spec.Operands{id,args,select_fields,timeout_ms,correlation}`, `arguments`,
  `values_of`, `value`, `validate`, MAX_ARGS 8 and the tagged Read/Write/Stream/Local/Upload
  arms. Add `spec.effective(o: ^Operands) -> (Effect, bool)`, validating action and
  attachment shape, and `spec.needs_approval(o: ^Operands) -> bool` only after
  successful admission. Add dedicated bounded local input and nested projection
  types in spec with owned backing in saved plans. No widening ordinary Raw_JSON
  beyond 262144. Local stdin bypasses argv size only through its dedicated decoder.
  Use typed File_Ref and ordered attachment records (kind, ref, optional alt).
  Validate ID, arm, parameter slots, unused tail, bounds and exact selections again
  at execution. Never pass arbitrary provider JSON as a request.
* Integration owns `Command`, `Environment` and private `Operation`. Add a
  borrowed invocation context for exact secondary bindings, file roots, state
  capabilities, sink, deadline and plan inputs. Keep `x.parse(argv, allocator)`
  and `x.execute(env, command, out, allocator, preview, launch)`, `x.stream` and
  `x.bind_workflow` as entrances. Add `parse_input(argv: []string, input: []u8,
  a: mem.Allocator) -> (Command, bool)` for bounded stdin. Parse flags before
  reading. Lower in `lower_read` and `lower_write`, each taking
  `(source: string, a: mem.Allocator) -> (spec.Operands, bool)` with aliases and
  selection tree retained. Verify the explicit grant against the primary
  right derived from the lowered ID and validated operands.
* Reader exposes `read_one(op: ^Operation, o: spec.Operands, a: mem.Allocator)
  -> (Read_Report, soc.Category)` for one authorized logical read. Read_Report
  holds checked rows, page info, usage, diagnostics and optional deferred cache
  delta in a, never a lease or transport buffer. `commit_cache(op: ^Operation,
  reports: []Read_Report, accepted: []int) -> soc.Category` uses accepted
  ordinals for author deltas and records usage separately for all attempted reads.
  Collection and digest each expose `collect_run` or `digest_run` with
  `(op: ^Operation, out: []u8) -> (int, soc.Outcome)`. Their pure input decoders
  `collect_input` and `digest_input` take `(raw: string, a: mem.Allocator)`
  returning their own typed plan and bool. Decode and compute needs before bind.
* Reuse `build_wire(input: spec.Operands, authority, actor: string, allocator:
  mem.Allocator) -> (soc.Wire, bool)` and `match_write(input: spec.Operands,
  response: ^soc.Response, allocator: mem.Allocator) -> (soc.Receipt, string)`.
  Add `publish_wire(o: spec.Operands, authority, actor: string, media_ids: []string,
  a: mem.Allocator) -> (soc.Wire, bool)`. Empty IDs preserve ordinary encoding
  only when attachments absent. `media_prepare(op: ^Operation, preview: soc.Digest,
  a: mem.Allocator) -> (soc.Plan, bool)` supplies soc.Materialize and soc.Match
  from contract.odin, owns pins through `media_close(op: ^Operation) -> bool`.
  Use the same plan builder for issue, bind and apply. Stage projected bytes in
  operation lifetime storage before phase scratch expires.
* Integration selects these paths before the current single-wire preflight,
  fixed [1] phase prepare and hardcoded phases=1 rendering. Replace the blanket
  file denial only for exact authorized paths. Keep existing actor verification,
  read_pages, effects_context, issue/render_approval/save_clock/load_clock,
  check_workflow_binding, execute, status and cancellation paths. Preserve v1
  commitments for unchanged commands. Domain-separate new shapes.

## CLI and authority

Native spelling is `noko connector x OP --account A --grant RIGHT --arguments JSON
--select FIELDS`. RIGHT equals OP except for rule validation below.
Omit arguments only for empty rows. Preserve --target-account
(numeric owner assertion), --timeout-ms, --correlation, --origin, --credential,
--reader-account/--reader-grant and the exact mutually exclusive preview, apply and
status forms. Add bounded repeated --related-grant OP@A, --read-grant PATH and
--create-grant PATH as required by the row. Use --input for pinned paths where
appropriate, never two competing path sources. Require ordered equality with the
file references. Support a single stdin config for collect/digest and inline
`--arguments '{"input":{...}}' --select payload` for small examples. Reject
ambiguous sources, missing values, duplicate flags/keys, extra selectors,
wildcards, wrong types, wrong role or version and unknown options before store
access. Keep exact old limits on old forms, bound additional flags by typed counts.
Preflight raw JSON, escaped and canonically equivalent nested keys before map
conversion, including embedded documents. Distinguish duplicates and exhausted
comparison work. Preserve byte-distinct record keys.

Translate B and P/cli semantics in the native front end. No retired binary,
shell, manifest or arbitrary GraphQL execution. Keep help/-h/--help, stream
help, version/--version/-V, local health and capabilities list. Support reader
`graphql query DOCUMENT`, stdin `sdk-query`, collect, digest and
`stream sample|filtered` as input forms resolving to canonical operations.
Reader GraphQL, SDK and collect take --json, --pretty, --timeout-ms 1–600000
(default 30000) and --retry 0 only. SDK and collect cap actual time at 30 s.
Digest formatting only. GraphQL also consumes --trace-id, --retry-backoff,
--retry-base-ms, --retry-max-ms and --media-root-dir. Writer `graphql query`
takes one mutation or a JSON object with only query and optional object/null
variables, ≤262144 bytes, one supported root, checked declarations, variable
types, literals and selections per P/write/runtime. Optional null means absent.
Preserve formatting and GraphQL flags, writer timeout 1–300000 default 30000,
retry u32 syntax only. No flag licenses another submission or filesystem access.
Historical --token and --token=, environment credentials and read roots move to
private import and explicit policy. No secrets in argv, saved data or logs.
Keep original unsupported vs validation diagnostics (historical writer query
10 UNSUPPORTED), native exit 2 for usage/denial, 1 for runtime/output failure,
0 only for a complete requested outcome. Preserve typed provider failure output
where explicitly selected.

`auth login|status|refresh|logout --role reader|writer|app --account A` stays
outside workflows. cmd currently calls sa.run_auth without Private_Login and
x_cli_open lacks provider verification/refresh. Wire protected owner input to
sa.login, observed indexed policy, provider.verify and refresh through project
transport or independently verified private attestation. Check issuer, numeric
user subject, client, origin, role, granted scopes, expiry and generation at
login and refresh. Test synthetic import, rejected replacement, logout and
expired refresh. Never accept self-asserted identity. No fallback on failure.

Use sa.Right with exact nonzero ID and canonical name. Validate supplied grants
before right_of, including programmatic and saved entry. sa.bind one Need per
right with explicit target, root and cumulative byte/file/request/time ceilings.
Bind empty target and root explicitly only where appropriate. No Cartesian
expansion of ordered resource tuples. Extend target_selector beyond its current
first-match list for userId, webhookId, subscriptionId, id, mediaId, destination
URL, jobs, event filters, group recipients, composite subscriptions, chat and
segments. Frame every coordinate with operation and lengths, using a digest for
sensitive, long or composite targets. Keep stable logical action separate from
mutable content, credentials, preview nonce and expiry. Bind full input, presence,
projection, mode, cost, root and all generations in plan/access. Changing body or
replanning cannot bypass an unresolved action. Independent actions use explicit
correlations. No secret fields in public fingerprints or receipts.

Replace scopes_allow's final tweet.write fallback with explicit cases. Keep
tweet.read + users.read baseline for user accounts and current bookmark.write,
like.write, follows.write, mute.write, list.write, tweet.write and dm.write
requirements on applicable operations. Require dm.write for DM controls,
explicit verified media, chat, note, webhook, subscription and compliance
entitlements by operation in addition to applicable base scopes. Never invent
provider scope strings or infer product access from a generic token. Freeze
the product/credential matrix against approved verifier fixtures before enabling
each case. Default deny unknown tiers. Only rules may select X_App with explicit
Application and tweet.write. Require separate same-subject account_me reader for actor routes.
Check actor via /2/users/me before effects, never trust a supplied actor.

**Rule authority (PS-X3).** Preserve command ID 41, its Write_Arguments,
writer limits, addJSON or deleteJSON requirement and summary projection.
In parse defer the grant comparison and verb selection until after typed
decoding. Share this total decision with lowered queries and saved views.

|Validated dryRun|Sole primary grant|Allowed invocation|
|---|---|---|
|true|76 `--grant rules.validate`|Validation only, no plan, apply, confirm, correlation or status|
|false or absent|41 `--grant update_stream_rules`|Live preview or confirmed apply only|

Operand-free status for a live intent keeps right 41. Neither grant may
substitute for the other or arrive as a related grant, even with both in
policy. In x/policy.odin admit the exact pair (76, rules.validate) directly
in catalog before routable lookup and explicitly in scopes_allow for
X_App/Application with tweet.write and X_Writer/Bearer or OAuth1 with
tweet.read, users.read and tweet.write, under the same origin and verified
entitlement restrictions as 41. No reader, alias, public row or root for 76.

Carry the supplied ID/name pair in Command. Recompute the required pair in
command_valid and init_operation, replacing the blanket dry-run denial and
unconditional right_of(cmd.id). Bind Need.right to the required pair and
Need.grant to the supplied pair. Use 76 for validation access, keeping 41
as the operation for encoding. Use .Read with a dedicated validation branch
in execute and bind_workflow. Only authorize one bounded read_pages POST
to /2/tweets/search/stream/rules with the sealed rules_body, exactly one
dry_run=true and the independently encoded delete_all if present, even
when true. Check both flags' presence and values, wire digest, audience,
credential and live binding at send and publication. Match rule results
without issuing or consuming an intent. No retry, redirect or mutation path.

Only connectors/transport through soceffects, authenticated fixed HTTPS
api.x.com or explicitly bound api.twitter.com, no redirects or caller URL.
Separate legacy upload audience below. Use sa.lease and current binding checks
before each send, status and publication, including secondary rights, revocation,
active ticket and remaining monotonic deadline. OAuth1 signs actual method,
authority, escaped path and decoded query/form pairs preserving duplicates,
plus and percent semantics, excluding multipart/JSON bodies. No switching
signers. Use protected slots, wipe scratch. P/write/http_send caps replies at
1 MiB, maps empty success to {}, 401/403/404/409/429 to auth invalid/denied/
missing/conflict/rate limited and other failures to upstream failure. Keep
diagnostics redacted. Status codes alone never prove an uncertain mutation safe
to repeat.

## Read and local outcomes

P/read/{graphql_read,sdk_reader,post_details,post_availability,recent_search,
following_timeline} and B/reader/{main,read_runtime,sdk_query} define two layers.
Preserve native flat selection. Literal GraphQL reads admit one query root,
no unresolved variables, with aliases and checked children. SDK stdin ≤8 MiB,
optional version string "1", either operation plus arguments and at most one
of select (tree) or selection (1–256 dotted paths), or queryTemplate alone.
Respect absent/default selection, reject prefix collisions, bound depth 16,
256 fields, 4096 bytes/path, reference depth 2 and 256 projections. Keep
variablesTemplate and nowVariables in trusted workflow template resolution
only, resolve typed values against frozen time before planning. B/sdk_query
CONFIG_FIELDS excludes both. Never splice strings into syntax. providerFailure
defaults to fail, output returns a checked failure envelope for provider errors
only. Include usage and retry diagnostics even on failure.

* accountMe → GET /2/users/me. posts → /2/tweets for 1–100 unique 1–19
  digit strings. searchPosts → /2/tweets/search/recent with nonblank query,
  maxResults 10–100 default 10, optional sinceId, nextToken, startTime, endTime.
  Keep field-driven expansions, encoded opaque cursors, 8 MiB search responses
  and 16 KiB problems. Project only requested names, nested author, metrics,
  URLs, media, references, availability, coverage errors and pageInfo. Preserve
  missing/null/zero and partial provider errors. Never leak hidden includes.
* followingTimeline resolves self → following → per-user posts under one
  16 MiB aggregate budget. maxUsers 1–100 default 25, maxResultsPerUser
  5–100 default 10, maxResults 1–100 default 10. Merge inclusions by identity,
  deduplicate, stable descending creation time, truncate **before** excluding
  promoted rows unless includePromoted true. Preserve prefilter result_count.
  Verify both structured and alias shapes against P/read/tests/structured_sdk.rs
  and following_timeline_planning.rs.
* Stream GET /2/tweets/sample/stream or /2/tweets/search/stream. Map
  --max-events 1–1000 default 100 and --duration 1s–86400s default 30s to
  maxEvents/durationSeconds. Use soc.read_frames and wait_live. Buffer bytes
  to LF, strip optional CR, skip keepalives, validate complete UTF-8 JSON ≤1 MiB,
  drop disconnected tails, emit selected lines immediately. Header deadline 30 s.
  P/read/stream resets consecutive failure and backoff on successful response,
  even without events. Distinguish initial transport/timeout and any bad HTTP
  (terminal) from subsequent connect failures (five consecutive, exponential
  waits capped at 30 s). Current stream_darwin counts ended connections too.
  Preserve overall policy request/byte/deadline limits. Wake on cancellation
  or sink failure. Saved stream needs an exact private sink, count and stop
  reason, durable start fence and no restart on resume.

### 10 collect

B/reader/collect reads version "1" if present, options, context (default null),
userCache and usageCache booleans default false, usageScope. Keep input/output
8,000,000 bytes, subtract serialized context + 64 before collection, posts
6,000,000. Validate context round trip. Require collect and exact related
account_me + posts or search_posts for provider turns. Resolve all targets
and limits first. A validated empty lookup has no provider, credential or
state access. Require explicit invocation rights even on the empty path.
Pure turns are reads. Any requested cache mutation requires its own named
state right, preview and apply, including usage writes on failed reads.

1. `options.mode=lookup` only. Require expectedAccount and expectedHandle
   (1–15 ASCII alphanumeric/underscore), 0–5000 distinct IDs, maxPosts 1–100
   default 100, optional ordered start/end, includeStatusLinks and
   includeCoverageMetadata. Reserve initial metadata + 4096 and ≥131072 body
   for nonempty. Fresh account ID and case-insensitive handle must both match.
   Request one prefix, defer the tail. Verify every returned ID belongs once,
   text and createdAt valid in [start,end). Reject entire malformed batch.
   Keep provider order for posts with _fetched_at and _account_id, input order
   for requestedIds, returnedIds, deferredIds, pendingIds. Pending starts with
   all IDs and loses only admitted ones. complete iff empty. Return accountId,
   failures including lookup-unavailable or lookup-body-budget and skipped
   count. No author delta on unavailable batch.
2. Absent mode selects author options per P/read/collect/author/{options,
   window,sampling}. Fresh verified expectedHandle and bound account first.
   1–100 case-insensitively unique authorHandles, earliest and requestedStart
   (default start) ≤ start < end ≤ now, bounded default true, timezone default
   UTC with named zone and offset handling. Preserve signatureContext, previous,
   link/coverage flags, select mutually exclusive with referenceDepth 0–2
   default 2. maxPosts 5–5000 default 100, maxPages 1–1000 default 1, pageSize
   10–100 default 25. freshPage requires one page and ≥2 page sizes of capacity.
   Group ordered `from:handle OR ...` to 512 bytes. Preserve config signatures
   including the original 24-hex short hashes. Wait cancellably for wire end
   plus 11 s within deadline, reject a wire end over one second ahead.
3. Restore only matching owner/query/depth/config checkpoints. Validate the
   pending scan, bounds, cursor hashes and page counts before network. Preserve
   suffix then prefix around covered intervals, snowflake-based search start,
   sinceId vs startTime, UTC billing boundary, fresh_head signature/reuse and
   history independent of fresh results. Keep history cursor 8192 bytes, recent
   IDs 100, history pages 10000 and record reserve 512. Use dedicated collection
   bounds without relaxing ordinary cursor limits. Reject cycles. Stage page
   atomically. Save pending_scan and stop reason on budget or failure, move
   since_id only for finished accepted coverage. Preserve shard failures,
   growth and coverage, checkpoint and complete, deduplicate by first post ID.
4. authorSampling values finite 0–1 for configured handles. Explicit overrides
   auto. Original draw uses SHA-256 of lowercase handle, LF, UTC end to seconds,
   first eight bytes big endian converted to f64 divided by 2^64 and capped
   below 1, draw strictly below probability. Keep seven local days, pending
   observations and through markers. With ≥86400 observed seconds recompute
   at day change using posts/seconds × 86400 and authorDailyPostThreshold
   1–100000 divided by above-threshold volume. Preserve skipped/drawn metadata,
   counts and truncation, one extra page per sampled group in aggregate bound.
   Never advance regular coverage from sampled or interrupted observations.

User memory per P/core/memory is bounded to 100 parts × 80000 bytes, 800000
total and 10000 rows. Use explicit private input. Author cache 512 KiB/30 days,
usage 10 MiB/35 days, five-minute skew. Use private lock, re-read owner, scope,
version and generation before applying accepted deltas. Never hold a store lock
across network. Record actual usage separately from post acceptance. Return
cache status explicitly. Failed persistence never licenses a new provider call.

### 75 digest

No provider or ambient account lookup. A local alias and exact action grant bind
private state independently of OAuth. B/reader/digest accepts ≤8,000,000 input
and output bytes, optional "1", operation, ordered upstream[].output.payload
objects, nowIso ≤64 bytes or captured clock, stepId/workflowId nonblank ≤256.
Only state stages accept workflowInput and state settings. Preserve addon
`noko/x-digest`, stepId, status and when. Use these action rights.

|ID and digest suffix|Success and refusal oracle from P/read/digest|
|---|---|
|11 read-state|Resolve workflowInput.accountUsername before approved settings, strip one @, validate handle. Read previousState, sinceId from lastPostId, requestedAt, windowStartIso using positive lookbackMinutes default 60, maxPosts default 50 clamped 5–50. Reject date overflow and invalid storage.|
|12 normalize-fetched-posts|First matching cursor and first xGateway.data.data.followingTimeline. Count object rows and compute maximum numeric fetched ID **before** filtering, fallback sinceId. Workflow uses signed-64 ceiling, direct helper u128. Apply inclusive parseable dates and exclusive numeric since, stable descending numeric IDs with missing last, truncate, rebuild author, links and six nullable counts. Return fetchWindow, pageInfo, counts, selectedPosts and maxFetchedPostId.|
|13 validate-summary-output|First qualifying normalized and summary payloads. Reject duplicate selected IDs. Resolve unique sourcePostIds or fallback id, drop unknown sources and sourceless topics. Rebuild links, distinct authors, views, reply and discard counters, stable descending total views. shouldSendTelegram and when reflect surviving topics only. Never send.|
|14 persist-state|Last payload supplies validated cursor, reply, send suggestion and topic count. Preflight final encoded result. Empty cursor yields persisted=false. Otherwise compare approved prior version under lock and atomically store lastPostId, updatedAt and retainedTopicCount. Gate when.should_send_telegram on send plus nonblank reply. No stale overwrite or false persisted=true.|
|15 no-digest-output|Last payload only, preserve maxFetchedPostId, stateFile and persisted flag. status=no_digest, replyText empty, shouldSendTelegram=false, when.always=true.|

Resolve workflowInput then config then approved private settings. File backend
default x-digest/state.json under pinned state root, ≤1 MiB. KV backend
kvRoot default kv, stateStoreId default x-digest, stateScope or workflowId
≤512, stateKey default digest-state ≤1024, ≤16 MiB SQLite. Defaults select
coordinates only. Require explicit exact backend/root/store/scope/key or file
rights. Use sqlitefile admission and existing SQLite binding, preserve
kv_entries(scope,key,value_json,created_at,updated_at), JSONB and creation
time. Preserve unrelated rows. Reject unsafe sidecars and changed identity.
Lock, compare prior digest, stage private replacement, check transaction,
sync file, atomic rename and directory sync. Track old/new hashes for crash
reopen. Missing initial state differs from corrupt state. Use the same durable
local claim pattern for cache writes, never a fake HTTP phase. Local writes
need keyed approval, unique claim, durable matching receipt and fresh checks
at commit. On interruption compare authenticated prior and expected successor
under lock. Uncertain result stays fenced. Only remove owned staging files.

## Writer matrix and offline vectors

Each row below is a separate canonical --grant on xw. Table paths follow
`/2/`. Column three gives literal synthetic operands in compact key=value
notation, strings unless boolean, array or segmentIndex. Use the same values
in typed JSON and B GraphQL with the root from spec. Exercise every row with
an unrelated grant, extra field and invalid selection as zero-send controls.
For required fields remove each in turn. Compare exact method, path, query,
ordered framing and JSON types independently. Escape individual path bytes
outside RFC3986 unreserved with uppercase percent hex, reject blank, control,
dot and dot-dot components, never interpolate a URL. Test `a/b` → `a%2Fb`.

|ID and operation|Method and path|Positive input|
|---|---|---|
|44 create_direct_message|POST dm_conversations/with/42/messages|participantId=42 text=Hi|
|45 create_direct_message_in_conversation|POST dm_conversations/9-42/messages|conversationId=9-42 text=Hi|
|46 create_direct_message_conversation|POST dm_conversations|participantIds=["42","43"] text=Hi|
|47 delete_direct_message|DELETE dm_events/81|eventId=81|
|48 hide_reply|PUT tweets/42/hidden|postId=42 hidden=false|
|49 block_direct_messages|POST users/42/dm/block|userId=42|
|50 unblock_direct_messages|POST users/42/dm/unblock|userId=42|
|51 delete_community_note|DELETE notes/n1|id=n1|
|52 delete_webhook|DELETE webhooks/w1|webhookId=w1|
|53 validate_webhook|PUT webhooks/w1|webhookId=w1|
|54 finalize_media_upload|POST media/upload/71/finalize|mediaId=71|
|55 initialize_chat_conversation_keys|POST chat/conversations/c1/keys|id=c1|
|56 mark_chat_conversation_read|POST chat/conversations/c1/read|id=c1|
|57 send_chat_typing_indicator|POST chat/conversations/c1/typing|id=c1|
|58 create_compliance_job|POST compliance/jobs|type=tweets name=job resumable=false|
|59 create_community_note|POST notes|postId=42 classification=MISINFORMED_OR_POTENTIALLY_MISLEADING text=Note|
|60 evaluate_community_note|POST evaluate_note|postId=42 noteText=Note|
|61 create_media_metadata|POST media/metadata|mediaId=71 altText=Blue|
|62 delete_media_subtitles|DELETE media/subtitles|mediaId=71 languageCode=en|
|63 create_webhook|POST webhooks|url=https://fixture.invalid/events|
|64 replay_webhook|POST webhooks/replay|webhookId=w1 fromDate=2026-01-01 toDate=2026-01-02|
|65 create_account_activity_subscription|POST account_activity/webhooks/w1/subscriptions/all|webhookId=w1|
|66 delete_account_activity_subscription|DELETE account_activity/webhooks/w1/subscriptions/42/all|webhookId=w1 userId=42|
|67 create_activity_subscription|POST activity/subscriptions|eventType=post filter=sample tag=t webhookId=w1|
|68 update_activity_subscription|PUT activity/subscriptions/s1|subscriptionId=s1 filter=updated|
|69 delete_activity_subscription|DELETE activity/subscriptions/s1|subscriptionId=s1|
|70 send_encrypted_chat_message|POST chat/conversations/c1/messages|id=c1 messageId=m1 encodedMessageCreateEvent=YQ==|
|71 initialize_chat_group|POST chat/conversations/group/initialize|{}|
|72 upload_media|POST media/upload|filePath=F mediaCategory=tweet_image mediaType=image/png shared=false additionalOwners=["42"]|
|73 append_media_upload|POST media/upload/71/append|filePath=F mediaId=71 segmentIndex=0|
|74 append_chat_media_upload|POST chat/media/upload/71/append|filePath=F id=71 conversationId=9-42 mediaHashKey=synthetic segmentIndex=0|

F denotes the exact authorized private synthetic PNG, supplied separately
with --read-grant and pinned identity. Never execute the webhook URL. Policy
must explicitly approve that destination as data. Registration, validation,
replay, subscription, deletion and delivery have disjoint authority.

**DM.** P/write/direct_messages and B/writer/main. Numeric participants/events,
digits and hyphens for conversations, retain native limits and unique group of
2–50. Text nonblank. Send text object or conversation_type Group, participant_ids
in order and nested message.text. Delete no body. Test data.dm_event_id="81"
or data.id, event_type defaults MessageCreate. Require well-typed optional text,
created_at, dm_conversation_id, sender_id, participant_ids, referenced_tweets[].id
and attachments.media_keys/card_ids. Preserve null. Project only requested
id/eventType/text/createdAt/conversationId/senderId/participantIds/referencedPostIds/
attachmentMediaKeys/attachmentCardIds. Delete data object historically defaults
missing id to target and missing deleted to true. Honor that projection only
on matched success, never manufacture confirmation from absent data, conflicting
ID or explicit false. Test malformed arrays and wrong conversation/recipient.
The existing dm_field and match_write need these checks before routing.

**OpenAPI.** P/write/openapi_writes, runtime and http_send. Keep request.odin
encoders where exact. Path arguments never enter body. Remaining keys map to
snake case. No body if empty, including ID-only update. Required strings retain
whitespace but cannot be blank. Trim optional strings and omit blank before
validation. resumable, testMode, tag, webhookId on 67, all changes on 68 and
encodedMessageEventSignature/conversationToken on 70 are optional. 59 defaults
test_mode true with nested info.{classification,text}. 61 uses id and
metadata.alt_text **string**, 62 id and language_code in DELETE body. No chat
key derivation or token echo. Match 48–71 before generic data.id matcher.
For accepted success expose selected ok=true and payload equal to parsed
provider JSON including {} on empty, never require invented data.id. Explicit
payload selection binds private output authority. Keep protected payloads in
private output only, reject secret echoes, never include raw bodies in receipts,
help or errors. Validate documented IDs/flags when supplied, distinguish provider
errors, partial data and contradictions, hash exact evidence and bind request
correlation. A bad success body after delivery is unknown. 54 pending is
a processing receipt with separately authorized read-only status, never a
second finalize. 70 requires exact message and conversation, secret-bearing
operands via private input references sealed to this plan.

**Standalone multipart.** P/write/media executes exactly one bearer POST
per 72–74 on api.x.com. Do not infer INIT or publication. Restore original
ok,payload selection here too. Preserve reserved native id/mediaKey for 72
and id for 73–74 only with actual checked returned fields. Validate segmentIndex
0..2^63−1. 72 emits media_category then optional media_type, shared lower-case
boolean and additional_owners joined by comma (≤100, reject controls and
ambiguous delimiters, keep existing native numeric ID checks, lower historical
empty list explicitly). 73 emits segment_index. 74 emits conversation_id,
media_hash_key then segment_index. Finish with media file part, safe basename
(no quote, backslash or control), MIME override or P inference png, jpg/jpeg/
pjpeg, webp, bmp, tif/tiff, srt, vtt, else application/octet-stream. Use CRLF,
collision-checked boundary committed across preview/apply and closing delimiter.
Enforce nonempty ≤512 MiB and transport ceilings including framing. Standalone
append is an explicit segment request. Fence duplicate segment by upload,
conversation and index even across changed content. No inferred contiguous
prefix or publication authority for externally initialized uploads.

## Attached publication and recovery

Only create_post, reply_to_post, quote_post and the three DM creates accept
a nonempty attachments array of exact kind,filePath,optional altText. Reject
on all others. Bind final operation plus explicit related upload_media,
append_media_upload, finalize_media_upload and, if used, create_media_metadata
rights and separate `media.status` reader. Bind INIT as an attachment-only
phase right `media.initialize`. Neither standalone upload nor a final grant
alone confers this chain. Scope provider-generated IDs to this plan's verified
predecessor, never a wildcard. Require the matching credential and subject
on every phase. File roots come from policy, never from config. Check all
absolute paths and --read-grants before opening relative to anchored roots.
Use soc.file_preview, file_pin and file_close, compare path, device/inode,
timestamps, size and SHA-256, reject traversal, symlinks, special or unsafe
files, hard-link aliases and changed originals. Pin every immutable snapshot
before consumption and INIT. Reject boundary collisions including across
read blocks. No whole-file allocation. Keep soc.File_Ref.identity in addition
to spec.File_Ref. Preview and apply must agree on ordered files and framing.

1. Preflight 1–4 jpg/jpeg/png/webp images ≤5,000,000 bytes each, or one gif
   ≤15,000,000, or one mp4/mov/webm ≤512,000,000. Match extension and MIME.
   altText optional nonblank ≤1000 Unicode characters, never video.
2. Bearer posts and bearer/OAuth1 DM use P/write/attachments and upload V2.
   POST /2/media/upload/initialize JSON media_type,total_bytes,media_category
   (tweet_ or dm_ plus image/gif/video). Require numeric string or unsigned
   ID from data.id, data.media_id or media_id. Ordered POST /2/media/upload/ID/append
   multipart segment_index then media filename "media", contiguous zero-based
   ≤4 MiB. POST /2/media/upload/ID/finalize without body once. GET
   /2/media/upload?media_id=ID for processing. For posts with alt text POST
   /2/media/metadata with id and metadata.alt_text.text. P skips DM metadata.
3. B/writer/main and P/write/oauth1 use **upload.twitter.com** for OAuth1
   post attachments. Existing soc.host_allowed(.X), socialauth.Origin and
   registry do not admit it. Add a separately bound upload-only audience,
   alias and exact signing rights with the same verified principal, gated
   exclusively to these legacy phases. Keep ordinary API host checks intact,
   including negative host tests, by using a dedicated restricted upload
   wire authorization path. Never add it as a general --origin or forward a
   bearer. POST /1.1/media/upload.json URL-encoded command=INIT, total_bytes,
   media_type, media_category TweetImage/TweetGif/TweetVideo. Parse
   media_id_string or media_id. Multipart APPEND puts command and media_id
   before segment_index and media, ≤1 MiB. Form FINALIZE and GET STATUS
   with command and media_id. Optional /1.1/media/metadata/create.json uses
   media_id and alt_text.text. Sign final post separately on API audience.
4. Check data.processing_info or processing_info. Absent on successful finalize
   or succeeded permits continuation. pending/in_progress permits status only,
   check_after_secs default 1 clamped 1–5 s or 1–60 for DM. At most ten polls
   per file, within original deadline, cancellable. Require positive processing
   evidence on recovery. Failed, malformed or contradictory result stops.
   Preserve each verified ID and cumulative acknowledged bytes across files.
   After all metadata succeeds, exactly one publication with ordered
   media.media_ids for posts or attachments of {media_id} in DM body or nested
   group message. Match normal writer output. No cleanup mutation on failure.

**Shared change needed.** soc.execute currently advances only on durable
Complete, returns status on consumed preview and exposes only the immediate
predecessor. soc.reconcile alone cannot drive later phases. Keep this behavior
on reopen. Use a fixed ordered soc.Plan of INIT, known APPEND regions, FINALIZE,
optional metadata per file and final publish. Seal dynamic .From_Predecessor
recipes including polling policy and required prior receipts. Add a narrow
private helper in soceffects with this signature.

```odin
processing_check :: proc(ctx: ^Context, plan: ^Plan, ordinal: u32,
                         consumed, claim, receipt: ^Record, pending: Outcome,
                         a: mem.Allocator) -> (Outcome, Digest)
```

Call inside execute_phase while the three records are in scope, only for
an opted-in processing phase after durable Pending, After_Receipt and
reauthorization. Pass progress with the prior confirmed count and acknowledged
prefix. Keep decide.advance's Stop on Pending. A separate resolution transition
requires matching consumed identity, launch, ordinal, claim, receipt and
correlation. Borrow records synchronously under the original submission lock.
Share the locked read and resolution writer with reconcile_locked, never
call public reconcile or poll_status under that lock. Bind status GETs to
the verified media ID and separate media.status access, recheck liveness
and rights at send and publication, durably charge the bounded poll budget
before each request across reopen. Exhaustion leaves Pending. No failed
check, lost sync or ambiguous reply supplies a successor tag.

Use one parent rule in both writers and status_darwin.reopen. Construct
child(claim, .Resolution, ordinal, parent) with the original claim wire,
matching correlation and nonempty verified evidence. Authenticate, anchor
at .Reconcile and create once durably. Verify with matches_child against
the claim and the selected parent, including the pending correlation when
present. Invalid records or wrong parents yield Unknown and block further
reconciliation and advancement. Never treat corrupt evidence as missing.

* A verified Pending receipt must itself match the claim with parent
  claim.tag. Resolution.parent is receipt.tag. On verified Complete use
  receipt_progress once on the pending outcome, preserving cumulative bytes
  and incrementing confirmed once. Return that durable outcome and
  resolution.tag through execute_phase. Only the original live execute_locked
  may use that nonzero tag as the next Claim.parent after fresh checks.
  All other helper returns are non-Complete with zero tag.
* Reopen folds that same Complete resolution into the prefix, sets parent
  to resolution.tag, clears per-ordinal claim, receipt and resolved state
  and continues scanning existing records. Missing next Claim gives Partial.
  Stop on missing resolution with Pending, or verified No_Effect with
  Unsent. Only completion of the final ordinal yields Complete for the plan.
  Guard interruption between ordinals so a prefix cannot escape as Complete.
* With a missing receipt or verified Unknown or Unsent receipt, resolution
  stays claim-parented and terminal at this ordinal. Set resolved only on
  verified resolution to block repeat reconciliation. Without a resolution
  retain the original outcome. A resolved intermediate success reports Partial.
  Ordinary Complete receipts still advance via receipt.tag. Preserve other
  terminal categories. Reconcile returns the reopened status and never sends
  a suffix. Preserve existing journal semantics for earlier plans by marking
  the new chain format in authenticated preview metadata (a distinct magic
  version selected at issue for opted-in plans, copied by child, preserved
  by authenticate and checked by related and record_read). Seal the format
  in plan_digest and retain the same logical action and lock namespace.
  Keep old records on their original claim-parented, stop-only resolution
  path. Never retry a failed new-format check under legacy rules.

Materialize from the authenticated ordered prefix, exposing a checked list of prior outcomes
to media through a synchronous callback. Validate all IDs against that list.
Never accept caller-supplied predecessor IDs. Keep generic callers unchanged.
If interrupted, status reports proven prefix, phase, pending or unknown,
including after a later read-only resolution. No automatic continuation,
new plan bypass, or repeated upload/final post. Any future suffix requires
separate reviewed authority. Do not report a resolved intermediate phase
as completed publication.

## Integration, recovery and acceptance

Registry register_x_family already feeds social metadata. Fill x_help_arguments
for every row, size-check 240/516-byte buffers before publishing, render actual
rights, scopes, limits, local store/network/listener effects, result and examples.
Preserve legacy operator bytes and 181 + 36 ordinals. Compare capabilities list
and `--help --operations` exactly with 65 qualified names after adding the
noko.connector.x. prefix. Each single `OP --help --operation` block must
concatenate to the listing. Keep guide/--skill and help identical as required
by tests/socialnative/discovery.py. Missing --grant in every example exits 2
before store access. Do not add digest actions, helper rights or legacy roots
to that listing.

Use existing fp.X_View, x_workflow_row/lookup/decode/operands, rh.X_Grant,
x_workflow_rights/command/dispatch, x_preview_commitment and x_launch_commitment.
Today native_x excludes streams, rejects File, borrows one [100]string list
and infers approval only from Write. runhost rejects related and file grants,
defaults to bearer/X and checks approval only on Write. Update both selector
scans, lowering, copy/rebase, admission, seals, preview and dispatch together.
Keep literal parameters directly under operands with select, timeoutMs and
effect correlation. Files require path, length and SHA-256. For large inputs
use separately granted pinned private references within existing host bounds.
Reject unsupported dynamic sources. Validate effective mode from the frozen
view including digest action and cache writes, never from user launch flags.
Use Social_Rights arrays (16 related, 16 per file class) with exact counts,
unique entries and empty tails. Reject every unused arm. Explicit origin and
credential variants must be pinned before use. Bind secondary aliases and
policy generations. Preserve ordinary bearer/X defaults only for existing
authorized policy. Account management stays outside workflows.

### Saved authority decisions

Replace fp.Social_Row.approval's bool with Approval_Mode (Invalid zero,
then None, Required, By_Operands). Convert all family constructors and
consumers together, mapping existing false/true to None/Required with the
same assertion checks. Only X rows 10, 75 and 41 use By_Operands. Assign
other X rows explicitly by their fixed effect. Reject invalid rows and modes.

1. Before loading the snapshot, social_make_grant and social_grant_valid
   check syntax only. None permits only non-preview with empty approval.
   Required permits preview with empty approval or non-preview with the
   complete native_approval_fields(true, apply, confirm) pair. By_Operands
   admits either shape, including an empty non-preview approval. Reject
   partial pairs and malformed hex. For X reject zero IDs or confirmations
   and all assertions. Preserve account, tag, rights and unused-field checks.
   This stage alone never authorizes a bind, preview or dispatch.
2. At native_social_grant_matches call x_workflow_rights(view, grant,
   preview) after matching family, version, operation and account. Revalidate
   operands and require successful spec.effective before calling
   spec.needs_approval(&view.operands). Require approval for collect when
   userCache or usageCache is enabled, digest only for persist-state, and
   update_stream_rules unless dryRun is true. Determine mode before provider
   results, including turns that ultimately write nothing. Keep these
   discriminators literal in the frozen operands even for pinned inputs,
   and require exact agreement on decoding the granted bytes before use.
   Reject indeterminate mode. Check the exact primary and all secondary
   grants for that mode, including the digest action and cache pairs.
3. If approval is needed accept only preview with empty approval or execution
   with the exact nonzero 32/64 lowercase hex apply/confirm pair. Otherwise
   require !preview and completely empty approval. Repeat for typed callers,
   prepare, resume and dispatch. x_workflow_command uses that decision for
   .Plan/.Apply or .Read (including validation), never static row.effect.
   No read preview may slip through the cmd/noko preview hook.

Keep the native object keys op, version, account and operands. For network
X rows reserve optional text keys `operands.origin` (api.x.com or
api.twitter.com) and `operands.credential` (bearer, oauth1 or application).
Parse in x_workflow_decode before parameter_index in both schema_social and
lower_native_social. Return the choices alongside operands to decode_social.
Store them by value in fp.X_View and rh.X_Grant as a comparable pure spec
record with origin and credential enums and two presence bits. Omission
normalizes independently to .X and .Bearer with clear bits. Reject unknown,
empty, duplicate, null, unsupported combinations and explicit selectors on
local-only operations. Local execution never opens a login. Application
requires row 41. No upload host selector.

Extend Social_Rights with X-only selector text slots for social_right_option
to collect once via `--origin` and `--credential` in native_social_preview_request
and `--connector-origin` and `--connector-credential` in parse_social_tail
on run and resume. Reject them for other families. In social_make_grant
normalize with the same spec decoder, clear the transient slots in the
stored rights and reject nonempty slots on typed grants. Require exact
values and presence equality to the frozen view in x_workflow_rights.
Map those checked enums to socialauth in x_workflow_command instead of
hardcoding .X/.Bearer. Pass them unchanged to x_cli_open and init_operation.

Add the explicit primary right ID and canonical name to X_Grant. Normal
qualified selectors supply the row right. In social_select_grant handle
exactly `--connector-grant x.rules.validate@A` as a grant-only mapping to
row 41 with primary 76 before native_social_lookup. Keep the saved op
`x.update_stream_rules`. No such preview exists. Live preview still needs
`--grant update_stream_rules`. Never resolve x.rules.validate as a step.
Thread primary and normalized choices through Social_Grant_View,
social_grant_valid and social_hash_grant, rejecting surplus fields on other
arms. Copy primary into Command. Length-frame the new values and presence
bits in the extended grant and workflow binding, and commit the validated
mode, primary, audience and signer in extended preview and launch inputs
alongside the existing operand/source and policy commitments. Preserve old
seal bytes for unchanged shapes. No selector overrides a saved value.

### Saved launch and recovery

One declared and used ordinary native node in a registered noko-plan-2
definition, literal/pass/fail scaffolding only. No mixed, nested, fanout,
parameterized or reused source. Preview `--plan --snapshot TOKEN --step STEP`
selects stored operands before I/O, with no overrides. For example register
`{"op":"x.hide_reply","version":1,"account":"xw","operands":{"postId":"42","hidden":false,"select":"ok"}}`
as the native value of step change. Preview that step with xw and hide_reply.
Run and resume with identical `--store STORE --run-id 27 --authorize-launch
--connector-grant x.hide_reply@xw --connector-apply ID --connector-confirm DIGEST`,
adding `--catalog-snapshot TOKEN` on run. Prefix secondary flags with connector-.
Pin catalog owner, ID, sequence, source, instance and step, then private store
device/inode, run, nonzero serial, policy, zero wave/item and ticket. No lookup
against latest head. Fresh binding requires unused approval. Resume needs the
same coordinates and rights. Only committed host results restore success.
Family receipts and host publication remain separate. Reopen after lost host
publication yields lost/unknown and zero new calls.

Every effect previews redacted target and recipients, ordered phase summary,
content/file and prior-state fingerprints, exact rights, limits, costs and
expiry. No effect on preview. Use private intentstore create-once records,
random 16-byte intent, keyed 32-byte confirmation, constant-time check, 300 s
expiry and clock rollback protection. Consume once under lock, claim logical
action then each phase durably before first write, recheck wire_digest and
all live rights at physical send and publication. One attempt including 429.
Only matched durable evidence advances. Status with --status ID and current
exact operation and status authority reopens authenticated evidence without
mutation inputs. Remote inspection requires an independently granted reader,
matching target and correlation. Distinguish invalid, denied, unsent, rejected,
pending, partial, unknown and complete. Lost reply, torn journal, stale
generation, ambiguous cancellation or failed receipt sync never authorize
resubmission. Only proven no-effect with fresh approval naming predecessor
can retry. No compensation. Failure writing stdout leaves durable evidence.
Large or sensitive results use granted private publish_selected and bounded
host summaries. No truncation or partial public success.

Keep synchronous ownership. Check arithmetic before addition, multiplication
or narrowing, reserve before move, check every allocation, append count and
map insertion. Build locally, publish once, clear moved sources, return empty
on constructor failure. Destroy partial owners by pointer with original sizes
and allocators. Refresh borrows after growth. No borrowed response across
session release or arena reset. Handle short IO and EINTR. Check close, sync,
commit and rollback before returning. Release locks, snapshots, leases,
signatures and credentials on every path. If workers are needed use typed
poly data, nil checks, stable owner and lifetime comments, atomic stop, wake,
destroy/join before freeing. Initialize foreign callback context and keep
data alive through last call.

### Independent offline probes to add

Use the registered native CLI and external consumer with isolated private
profile, controlled clock, synthetic policy and secrets, project transport
Test_Setup and loopback TLS only. No user-selectable host override or real
service. Adapt tests/socialnative/x/driver and probe.py beyond the current
small login subset. Test production composition with fixture injection only
at verified identity, clock, private descriptors, transport and fault seams.
No test-only operation handlers. Compare wire bytes, request counts, selected
output, receipt and reopened status. Keep separate evidence per row and mode.

* `noko connector x collect --account xr --grant collect --related-grant account_me@xr --related-grant posts@xr --select payload`
  with stdin `{"version":"1","context":{"n":1},"options":{"mode":"lookup","expectedAccount":"9","expectedHandle":"owner","ids":["42","43"],"maxPosts":1}}`.
  Return 9/Owner then 42. Expect two GETs, deferred and pending ["43"],
  complete false. Duplicate IDs give zero, wrong owner one, empty list zero
  without extra grants. Replace posts with search_posts and options with
  `{"expectedHandle":"owner","authorHandles":["a","b"],"earliest":"2026-01-01T00:00:00Z","start":"2026-01-02T00:00:00Z","end":"2026-01-03T00:00:00Z","authorSampling":{"b":0}}`.
  Freeze now a day later, page once with nextToken, feed checkpoint back in
  previous, exhaust and reopen. Compare pending, coverage, sampling 0/1,
  reset on depth change, repeated cursor, stale login and cancelled lag.
* `noko connector x digest --account xr --grant digest --related-grant digest.no-digest-output@xr --select payload`
  with `{"operation":"no-digest-output","upstream":[{"output":{"payload":{"persisted":true,"maxFetchedPostId":"42"}}}]}`
  returns no_digest, false send and persisted true. Swap in persist-state
  without changing right and require denial. Exercise all five actions with
  their matching rights on both backends. Read empty, normalize IDs 9,42,43
  with 43 outside window, expect fetched max 43 and selected 42,9. Supply
  topic sources 42,42,404 and forged views. Verify dedup and rebuilt metrics.
  Preview and commit valid cursor, reopen, race stale prior and fail sync.
  Assert no provider or messaging requests throughout.
* `noko connector x create_direct_message --account xw --grant create_direct_message --arguments '{"participantId":"42","text":"Hi"}' --select id,eventType --plan`.
  Repeat with `--apply ID --confirm DIGEST` replacing --plan. Expect one
  POST and 81/MessageCreate. Reopen with `noko connector x create_direct_message --account xw --grant create_direct_message --status ID`.
  Substitute create_post grant, change recipient after preview or supply a
  51-person group and require zero submissions. Run the same sequence for
  every writer table vector, selecting ok,payload for 48–74. Verify dropped
  response and malformed success cases, no credential or chat secret leakage.
* Exercise all 32 existing rows independently. Preserve PS-X1 x_mutation_contract,
  PS-X2 x_duplicate_preflight, PS-X3 x_rule_once, PS-X4 x_upload_resume and
  PS-X5 x_article_retry. Check each relationship's boolean, list ID escaping,
  exact draft plain versus rich contentStateJSON blocks, keys and ranges,
  escaped publish ID and postId, nested addJSON/deleteJSON object or array,
  dryRun/deleteAll and notCreated/notDeleted counters. Split stream UTF-8
  and CRLF at every byte, blank, oversize, disconnect, timeout, cancel and
  closed sink. Include saved no-restart and providerFailure distinctions.
* Give xw only right 76 with the required scopes. Run
  `noko connector x update_stream_rules --account xw --grant rules.validate --arguments '{"addJSON":"[{\"value\":\"synthetic\"}]","dryRun":true}' --select summary`.
  Repeat with the same fields and select under saved operands using
  `--connector-grant x.rules.validate@xw`. Expect one validation POST per
  fresh invocation, correct counters and zero live changes or intents.
  Repeat with deleteAll true and with X_App and explicit application.
  Cross true, false and absent with 76-only, 41-only and both policies.
  Swap the supplied grant separately, omit it, add the other as related,
  attempt validation preview/apply or register the right as a step. Require
  denial and zero requests on each mismatch. With 41 and false or absent
  require live preview then one confirmed send even on lost response.
* Register separate collect views with both caches off, each on and both
  on, all five digest actions and both rules modes. Exercise the real
  preview parser, run, terminal resume and forged typed grants. Reads run
  without approval and reject preview or apply. Effects reject missing,
  half or swapped approval and succeed only with matching preview and pair.
  Pin `"origin":"api.twitter.com","credential":"oauth1"` in a supported
  writer's operands and repeat both selectors on preview, run and resume.
  Check the peer audience and signer. Change or omit each selector in turn,
  substitute application on a non-rule row and inject X flags on another
  family. Require refusal before credential acquisition or network. Compare
  unchanged default and non-X seals against existing fixtures.
* Reproduce B/writer/tests/attachments.rs:505–710 with chunk+97 bytes
  (index modulo 251), both signers, compare reconstructed bytes and indices
  0,1, finalization, 5 vs 60 second ceilings, missing, duplicated, swapped
  and oversized files before INIT. Exercise every attachment parent and
  multi-image order. Race two processes and cut at each soc.Fault, each
  append, finalize, poll, metadata, final acceptance, sync and host publish.
  Reopen in a new process. Assert no premature send, no replay of accepted
  prefix, one final post on clean success and at most one under every cut.
  With one image and one APPEND, inspect authenticated Claim 3 → Pending
  Receipt 3 → Complete Resolution 3 → Publish Claim 4 → Receipt 4.
  Compare each parent to the preceding tag. Cut before resolution, after
  its sync and after publication. Expect Pending, Partial with three
  confirmed and Complete with four respectively on fresh status, zero
  new sends. Resolve Pending by explicit read-only reconciliation after
  restart and expect Partial without Claim 4. Exercise missing, Unknown
  and Unsent receipts with claim-parented resolutions and no traversal.
  Use private journal fixtures with valid authentication but wrong parent,
  ordinal, wire, correlation or generation. Require Unknown without suffix.
  Check legacy stop-only records and budget exhaustion across reopen.
* For every surface test absent/foreign grant, forged union, changed snapshot,
  target, account, scope, file and generation, redirects, duplicate keys,
  every bound and one beyond, pool exhaustion, failing allocation at each
  acquisition, short write, late callback and release. Exercise registered
  read and each effect class through preview where needed, run, terminal
  resume and reopen, including local files and KV. Retain independent
  registration, operator, guide and legacy byte comparisons.

### Formal boundary and gates

Reuse existing host admission, sealing, lifecycle, delivery decisions and
unchanged proofs and traces. P formal_hooks and historical harness adapters
are reference vectors, not proof of the Odin consumer. Generic
soceffects/decide.advance covers one phase. Google upload proofs describe
different acknowledgements. Before changing transitions, review these
specific obligations and reuse matching existing lemmas where possible.

* Quint x_upload_once covers two contenders, two files, multiple segments,
  pending and resolution chain, generation change, crash around claim,
  receipt and publication. No duplicate phase, no progress on unverified
  predecessor, pending allows only reads, no final send before all files ready.
  Require receipt-parented Pending resolution and resolution-parented
  successor, exact confirmed count and final-only plan success. Refute
  claim substitution for a pending parent and premature prefix success.
  Include mutations skipping a claim, accepting a stale resolution and
  reissuing a final send. Lean prove checked region partition for both chunk
  sizes over the full file bounds, cumulative acknowledged prefix and exact
  last remainder without wrap. Replay production planner and recovery.
* Quint collection and local state transitions cover accepted page vs failed
  page, fresh head, pending scan, owner change, two stale writers, cancellation
  and crash around atomic replacement. Only matching accepted coverage
  advances the watermark, only one prior-version commit succeeds and usage
  is independent. Refute premature advancement and stale overwrite. Lean
  check partition and budget arithmetic, snowflake/time window boundaries,
  sampled draw range and digest numeric max-before-filter ordering against
  independent vectors. Keep f64 conversion and timezone fixture comparisons
  separate from any integer proof.
* Extend x_stream_frames obligations for changed reconnect and saved-start
  logic, with byte conservation per connection, no cross-disconnect frame,
  terminal cancellation and no second saved start. Refute fragment joining
  and restart. Use existing workflow models for unchanged host transitions.
  Ordinary row encoders, formatting, flags and projections need directed
  tests, no separate formal model per endpoint.

Coordinator only, after design review. Simulate then verify and refute
required violations via scripts/migration/formal.py, keeping original bounds,
options, tool and Raven revision, imports and negative controls. Replay
separately through production APIs. Keep 180 s search rule and no-verdict
handling. Retain tests/native_completion/social.sh including social/x.sh
x-probe, frozen inventory, shared discovery, all existing social, auth,
connector-base, serviceworkflow, registered journey, mutation and excluded
route gates. Check changed packages and importers with pinned check modes,
vet, fatal bad memory, applicable sanitizers, dependency isolation and safety.
Full suite once at final integration. Keep revision, command, final exit
status and complete foreground log path per check. No checks were run for
this source-only design. Implementation, verification and independent
acceptance remain open. Synthetic results establish offline behavior only.
