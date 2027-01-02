# Trusted sources and one reply from events serve

Proposal for independent review against Noko 6fa53e3b89d3620896c122c54fe10cc49efea680.
Only the three named findings in .riela/capability-scan.json are in scope.
Historical paths below refer to the locally inspected Noko tree at
a5e62e1aa6e2420f1a24de437dcba95ebf516340. C numbers are physical lines of
capabilities.tsv. P numbers refer to impl-plans/active/p6-plugin-host-catalog.md.
All three journeys have missing production work. No ledger disposition changes.

## Shared admission and durable owner

At the pin src/composition/events.rs:218–259, crates/services/noko-events/src/serve.rs
and sources/registry.rs attach configured readers to rules. In this checkout
odin/cmd/noko/events_emit_serve_darwin.odin:785–824,843–924 owns serve startup,
control frames and the round-robin call. Keep that owner. events_sources_darwin.odin
binds the strict second parse, checks authority and holds the source lock.
Its non-file branches at 280–319, 382–400 and 501–523 all assume a local file.
A new fetch helper alone cannot reach dispatch. Split acquisition, current-input
checks, pending validation, close and recovery by explicit mode in all those places.
Keep ees_source_run_head → ees_process → ees_source_preflight, log room,
readability, correction, marker and sync checks. Keep the listener, cron,
manual intake, file watcher, agent reaping and stop/limit accounting responsive.

### Operator contract proposed for review

1. Register an active workflow in the selected local catalog, configure the source
   and matching rule with input_template in BASE/events/events.json, and select
   that directory through the existing event root resolver. BASE is the verified
   private owner root. Place the grant beside events.json. Start
   `noko events serve --source-grants --remote-sources --runtime-environment-channel stdin`.
   Add `--chat-replies` only for an independently granted reply. Both additions are
   single-use serve switches. Reject reply without remote, remote without source
   grants and stdin, mock or scripted remote execution, and ambiguous options before
   readiness. Help, inspection and emit never activate them. No implicit activation
   from an endpoint, network bit, token, listener bearer or inherited environment.
2. Keep version 1 source-grants.json and --source-grants alone byte compatible,
   including the closed row shapes, prefix hashes, append-only recordings,
   file baselines and in-memory previews. Require version 2 **only** with remote
   opt-in. Same strict 1 MiB object with version and grants. Allow unchanged local
   rows alongside remote rows, eight total. A remote row has exactly source_id,
   adapter, config_sha256 (lowercase digest of exact events.json), account,
   endpoint, operation and channels, plus the three mandatory fields below
   only for relay.verify. No recording or path. Require one row per
   source, normalized kind match, matching rules, no paused activation, no aliasing
   of cursor paths, credentials across different accounts or overlapping upstream
   readers. No wildcard. Use a distinct id for a changed physical binding.
   Proposed Telegram row, with digest placeholder and a dedicated bot account

   ```json
   {"version":2,"grants":[{"source_id":"inbox","adapter":"telegram",
   "config_sha256":"REPLACE_WITH_64_HEX","account":"bot-a",
   "endpoint":"https://api.telegram.org","operation":"getUpdates","channels":["123"]}]}
   ```

   Match base_url exactly and use token_env and cursor_path from the hashed source.
   Require a nonempty unique list of at most 100 exact chat IDs or Matrix room IDs.
   Discord and Slack require the singleton configured channel. Telegram and Matrix
   have no channel field in eventschedulefile/decode.odin:131–174. Explicitly grant
   the account-wide update feed, then filter locally before retaining data. One
   Telegram consumer per bot, including across roots served by this owner, because
   a later offset acknowledges the entire bot feed. Hold a private nonblocking
   account lock keyed by endpoint and validated bot number in the owner root.
   Document the exclusive bot requirement across installations. Never issue a
   negative offset except for the authorized first baseline.
3. Remote startup consumes one complete initial generation through the existing
   stdin frame parser (65,536 bytes, 256 values, positive increasing generation).
   Require all named values together, valid and non-null, within a 30 s deadline.
   Extend inputs.odin with a checked visitor after full validation. Copy just the
   granted names' values to wipeable connector secrets, never set process env.
   Bind account to the operator's exact credential slot, endpoint and principal
   (Telegram bot number where available). Pin a private credential fingerprint
   for restart comparison, never log it. Refuse changed principal or unverified
   rotation against pending state. Later frames keep the existing name revocation
   semantics, including null, even for equal values. Never use updates as fresh
   grants. A partial frame suspends issue, malformed input fences, EOF after a
   complete frame retains that snapshot per the one-frame historical invocation.
   Preserve v1's name-only visitor. No secrets in grants, argv, child environment,
   workflow inputs, URLs in diagnostics, logs, traces, status or checkpoints.
4. Reuse private root descriptor walks, no links, hardlinks, aliases, nonregular
   files, unsafe modes, ACLs or path traversal. Reserve new grant/state names from
   watches. Verify owner, root, file identity, exact hashes, config, grant expiry
   where present, current lock, checkpoint, catalog and effective frame epoch
   before issue, each retry/reconnect/page, acceptance, and the final effect under
   the relevant lock. Drain controls first. Signal, limit, observed replacement or
   revocation cancels in-flight IO, fences queued work and requires fresh admission.
   Tag completions with reader, generation, attempt and predecessor. Discard stale
   observations. A send already issued can only settle its exact old attempt.
   No guarantee of retracting transmitted bytes.
5. Use connectors/transport with an exact TLS host and validated fixed base path,
   public addresses checked at resolution and dial, normal certificate/name checks,
   encoded path/query components, no redirects, proxies, URL credentials, query,
   fragment, path ambiguity or fallback. Bind API roots to the grant, never follow
   response URLs. Loopback peers use existing Test_Setup in a test-only composition
   calling the real serve entry with real arguments. No production test grant,
   trust override, DNS bypass or plaintext secret. New live switches in read-only
   or dry-run validate descriptors but perform zero network, secret acquisition,
   persistent writes, launches or replies (even getUpdates can acknowledge).
   Keep recorded preview available. Exercise suppression separately with injected
   decoded observations.

### What may advance

Keep events_checkpoint_darwin.odin's single writer and old wire shape for local
rows. Add a tagged remote shape in the same source slot under sources.v1, rejecting
old/new binding substitution in either direction. Use evs.digest_fields, with
domain and length framing, for owner, root, source, mode, provider, account,
endpoint, principal, sorted channel set, logical cursor_path and relay tuple.
Keep the exact grant/config digest, ordered rules, pinned catalog origins, workflow
IDs, sequences and content digests with each pending batch. Reject changed bindings
on reopen before IO. Never treat a damaged checkpoint as a missing cursor.

Remote positions carry a checked monotone batch number and typed provider token
(or locally settled relay identity). No invented recording offset or prefix.
Store predecessor, candidate, exact admitted envelopes, semantic digests, trusted
routing metadata, head and marker together before effects. Check count, order,
generation, identity, bounds and all rule conflicts on reload. Preserve the 24 MiB
per-state and 96 MiB aggregate limits, 9 MiB normalized record, 4096-byte nonempty
NUL-free tokens, 1 MiB envelope, JSON node/depth/member and receipt readability
limits and 64 MiB log. Refuse oversized work before issue or publication as
applicable. Never truncate to fit. Publish through existing checked full write,
sync, close, rename and directory sync. Resume pending work before fetching.

One writer offers one event at a time. No successor while held. Only advance
through the contiguous prefix with every rule settled and no marker, using
source_commit_allowed. A valid baseline or filtered batch can have zero events.
An unchanged empty poll is idle. Reject impossible predecessor, nonprogress with
new content, conflicting reuse and malformed or partial pages. Compare upstream
IDs and semantic content, excluding observation time and Matrix delivery token.
Count a fresh completed event once across rules, never a duplicate or baseline.
Busy, contention, failed allocation, log full, stop and uncertain writes hold
position. Retain local possible-start fencing and agent write-before-spawn and
correction independently. Never interpret a dispatched receipt as delivery.

Keep a remote-only durable seen index under the same private source lock, keyed
by full binding, event and rule with semantic digest and exact receipt/session
witness. Backfill only from authenticated pending/settled evidence. Sync after
log durability and before cursor promotion. Recover the intervening cut from
pending plus matching log under lock. Retain across receipt rotation, fail closed
on missing referenced generation, corruption or saturation (proposed 100,000
entries per source, indexed on disk). No silent eviction. Archive only with the
owner stopped, retaining the index and all pending evidence. A log match alone
cannot confer trusted provenance. Refuse a preexisting manual/recorded collision
without remote evidence. Block manual or listener offers to active remote IDs
under the same source reservation, including concurrent emit processes. Maintain
ordinary manual behavior elsewhere. Never infer trust from a JSON field.

## chat-source

C43,425,428, assignments.md:54 and parity-runtime.md:163 require actual upstream
acquisition, overlap and restart. GAP-EVENTS-06 (issues.tsv:185) records durable
Rust SeenSet. GAP-SLACK-01–05 (101–105, assignments.tsv:247–251) describe
hardening. The reconciliation's unsuccessful search for “bisect” is superseded
as evidence of behavior by the actual bounded loop in noko-chat/src/slack.rs:217–272.
Neither those rows nor the offline scope in noko-legacy-events-emit-serve.md:198
retire polling. event-source-delivery.md:30,38–40 and reconcile-round-seven.md:
112–133 explicitly limit the delivered evidence. tests/events_emit_serve/check.py:
412–537 appends pages. tests/matrix/check.py:551–593 covers a different consumer.

Port crates/services/noko-chat/src/{http,telegram,discord,slack}.rs and
noko-events/src/sources/{chat,matrix,registry}.rs into bounded native adapters.
Fetch real provider responses. Factor the checked message and Matrix normalization
out of eventsserve/recording.odin so both paths use it without producing JSONL.
Retain platform, channel, message_id, author_id, author_is_bot, text and mentions.
For a single channel retain source:message_id. For multiple Telegram chats qualify
the suffix with a framed channel/message digest to prevent cross-chat collisions.
Bind the original tuple separately. Filter other chats before admission, reject
contradictory channel assertions on channel-specific responses. No implicit
attachment fetch or trust in a different room's reference.

* Telegram GET bot<TOKEN>/getUpdates, validate numeric bot and nonempty ASCII
  alphanumeric, underscore or hyphen key separated by colon. First offset -1,
  limit 1, timeout 0, silently persist highest update_id + 1 or "0". Then use
  only settled offset, limit 100, timeout 25. Check ok and result, checked u64
  successor even for ignored updates, sort ascending, take text messages with
  signed decimal chat, message and sender IDs. Map text_mention user IDs and
  mention spans in UTF-16 units without splitting surrogate pairs. Never advance
  for overflow or an ambiguous response. Keep token-bearing target in wiped storage.
* Discord operation channel.messages, GET channels/{channel}/messages with Bot
  authorization. Silent newest limit 1 or "0", then after=settled and limit 100.
  Compare snowflakes as checked u64, order ascending. Use author.id, bot,
  content and mention IDs. Apply ignore_bots, ignore_self and require_mention
  against bot_application_id per DiscordFilters, advancing past filtered rows
  only with the settled batch. Reject inconsistent filters before connect.
* Slack operation conversations.history, GET with Bearer, channel and
  inclusive=false. Silent limit 1, newest ts or trusted current Unix time with
  six fractional digits for an empty initial response. Then oldest=settled,
  limit 200 per request. Validate ok, user, bot_id/bot_message, text, <@id|label>
  mentions and exact decimal ts. Compare seconds and fractional digits without
  floats. Preserve original spelling for thread_ts. Include ignored entries in
  high water. Follow unique response_metadata.next_cursor up to ten pages,
  reject cycles and has_more without continuation. Merge the oldest 100 unique
  eligible messages in order. If full, advance only to the last retained ts.
  Otherwise use high water after proving completeness. At the page bound narrow
  from floor(oldest in microseconds)+1 through oldest seen using checked u128
  arithmetic, exclusive latest=mid+1, at most 128 probes. More narrows high,
  empty raises low. Accept only a complete advancing window with the same
  truncation rule. Exhaustion or any failed page leaves the prior cursor intact.
* Matrix operation sync, Bearer GET /_matrix/client/v3/sync?timeout=30000 and
  encoded since only after baseline. Require valid nonempty next_batch. Preserve
  the event consumer's 1 MiB response, silent first sync, sorted joined rooms,
  timeline order, at most 1000 emitted events, room_id/event/since and existing
  page-room-index fallback for missing IDs. Reject corrupt since before sending,
  hold a limited timeline with an unresolved gap. Never substitute the specialist
  room/message filter, 16 MiB limit or send permission in connectors/matrix/client.odin.
  Reuse encoding and transport, keep specialist state separate.

For the trio keep 4 MiB response, 35 s timeout, one-second collapsed poll ticks,
at most three GET attempts on 429/5xx with 100 ms exponential delay and Retry-After
clamped to 60 s. No retry of a POST. Timers are cancellable, no tight loop.
Stop on authorization denial and quarantine invalid input with redacted reason.

## webhooky-relay

C426 replaces the stream source with supervised ingestion per the pinned
testdata/audit/traceability/vemna-cli.toml C21 and event-source-delivery.md:7.
C391–392,1048,1068, connectors.md:60, parity-integrations.md:183 and
parity-plans.md:379–392,407–412 retain verification and actual stream behavior.
Do not restore a separate Rust binary or claim all standalone CLI parity here.
events_sources_darwin.odin:199–217 keeps names and a digest but loses the live
request. recording.odin:134ff accepts supplied lines. The network=true fixture
at tests/events_emit_serve/check.py:502ff and recorded contention at
tests/events_agents/check.py:562ff must continue to make zero connections.

**Two contracts.** At the pin crates/plugins/webhooky/{core,stream,verify,cli}/src/lib.rs
and impl-plans/active/p3b-10-plugin-webhooky.md:5–18 separate stream from verify.
The actual stream Record has i64 t, boolean fetched and raw JSON payload.
There is no signature, remote cursor, ack or replay-from query in that protocol.
TLS and the Bearer header authenticate the connection. Neither t nor a digest
proves a sender signature. Preserve both journeys with separately selected
operations, never downgrade on missing evidence.

* For both operations require network explicitly true, channels empty, one
  fetch_uuid or fetchUuid matching the slug validator, defaults webhooky/relay
  or that explicit pair only. Bind these, include_fetched and exact env names
  from the hashed spec. Require WEBHOOKY_BASE_URL equal to the granted HTTPS
  origin, WEBHOOKY_API_KEY and WEBHOOKY_API_SECRET via the admitted frame.
  Absent env uses those three, explicit null or empty confers none
  (issues.tsv:212–213). Reject excess, unsafe or missing names, unknown hooks
  and arbitrary executables. No sandbox expansion. Implement the official
  hook as a supervised native connector, not a generic plugin launcher.
* Operation relay.verify requires a private pinned hookintake registration for
  this instance, source, scope, kind, profile and independent key. Add exactly
  registration_sha256, scope and frame_authority to this v2 row. Resolve
  registrations/<hex source digest> privately under the owner root outside events.
  Keep eventschedulefile's fields and decode_registration's six strings unchanged.
  Require frame_authority to be the original sender's exact numeric Host value,
  e.g. `127.0.0.1:8443`. Before connecting, parse four decimal octets 0–255
  and a decimal port 1–65535 separated by one colon, no padding, signs or
  whitespace. Require hookintake.frame_config_valid on Frame_Config with that
  string and body_limit 32768 (request.odin checks length 9–21, alphabet and
  colon count only for the authority). Include the exact string after scope
  in the length-framed relay identity for registration lookup, checkpoint,
  replay binding and pending recovery. Keep the registration file hash as
  a separate integrity check so its location never depends on its contents.
  Recheck like grants. Pass this pinned config to every frame_read. Require
  one matching Host as parsed by hookintake. Neither the incoming frame,
  relay TLS endpoint nor serve's ephemeral listener chooses the authority.
  This value grants no dial and adds no signature coverage.
  For an actual signed feed use the existing raw
  `POST /hooks/v1 HTTP/1.1` frame as a JSON string payload, decoded once to
  its original bytes, with the pinned frame_authority. This is a
  proposed use of the arbitrary payload for senders that forward signed
  requests intact, **not** a claim that the stock relay supplies those headers.
  No synthetic signature, reserialization or second network request.
  Use frame_read, frame_body, open_record and recheck, exact single request,
  8 KiB header, 32 KiB body, 16–64 byte key, at most eight v1 tags. Bind SvixV1
  id.timestamp.body or TimestampBodyV1 timestamp.body without ID. Check framing,
  trusted time within inclusive 300 s and standard constant-time HMAC-SHA256
  before replay mutation. Require matching signed source, instance, scope, kind
  and t, reject mismatches and unsupported kinds. Enforce signed fetched policy
  and outer include_fetched independently. Dispatch only the verified inner
  payload. Do not mutate the independent inbound HTTP ledger.
* Operation relay.stream explicitly grants the historical authenticated
  subscription for ordinary records only. Require the operator to select this
  exact operation. No signed status, privileged routing or reply capability.
  Apply include_fetched before dispatch. A deployment requiring sender signatures
  must select relay.verify and provision compatible payloads. Without original
  signature material signed delivery remains unavailable.
* For signed records use the verifier's scoped delivery ID or SHA-256 of exact
  signed encoding, checked expiry now+600 s, prune strictly expired entries only,
  capacity 100,000, indexed SQLite immediate transaction. Store verified digest,
  binding and pending handoff in that same transaction before publishing the
  source batch. Reopen the pending row first, cross-check any checkpoint and
  resume the identical head without consuming a replay key twice. Never expire
  pending work. Clear handoff only after synced settlement with index witness.
  Busy/full or unknown commit holds input for reread. Refuse conflicting replay.
  Keep signed replay separate from long-term event equality. For event rules use
  noko-events/src/sources/webhooky.rs:57–90 and recording.odin's source prefix plus
  lowercase SHA-256 of canonical payload, dot, decimal t. Webhooky core dedupe-key
  and hookintake use t first. Preserve both orders in their own consumers.
  Sort object keys recursively, preserve arrays and numeric lexemes, reject
  duplicate decoded keys, keep raw payload until verified. Fail closed on
  credential reflection or failed scrubbing before any persistence or output.

**Wire and supervision.** Add a bounded upgrade operation inside connectors/transport
sharing its TLS, resolution, cancellation and write reporting. GET /_ws/{fetch_uuid}
with Authorization Bearer key:secret only in header. Validate RFC 6455 version 13,
fresh 16-byte nonce, 101, Upgrade, Connection tokens and exact accept using
standard library primitives. No extensions, query credentials or redirects.
Cap handshake at 16 KiB and startup at 30 s. Preserve buffered remainder.
Reject masked server frames, RSV, invalid opcode, length, continuation or UTF-8.
Bound frame and assembled message to 8 MiB before allocation. Support text/binary
JSON, fragments with interspersed ping/pong, masked client control replies,
final controls up to 125 bytes and ready markers without dispatch. Preserve
9 MiB local line bound separately. Truncation discards only incomplete bytes.

Follow sources/webhooky_stream.rs:77–147 and webhooky_supervise.rs. One active
run per source, at most eight queued records with byte credits, stop reading
when full or head blocked. Drain admitted records in order before restart.
Cancellation takes priority over draining, discards uncommitted queued input,
preserves durable pending work and joins. Close 1008, 401/403, invalid grant,
configuration and unsafe output are terminal (historical exits 2/4). Normal
1000/1001 close, transport loss and 24 h run deadline stay distinct. Reconnect
transient sessions with 500 ms doubling through 30 s. At supervisor level restart
clean completion or deadline immediately, other retryable run failures after
1 s doubling through 60 s, reset on progress or 60 s uptime. Never stack retries.
Resubscribe to the same UUID after recovering the last settled local prefix.
Suppress overlap by durable identity, including fetched copies. Report disconnect
and possible gap. Without upstream redelivery no client can recover missing
frames. Do not advertise lossless remote resume.

## chat-reply

service.tsv:67, service.md:98–106 and parity-service.md:463 retain P196.
Deferral to IMPL-07 assigns ownership. P1182–1206 explicitly supersedes the
permanent preclaim and delivery-only pruning. P1208–14 requires authenticated
owner isolation. issues.tsv:447–450 records test concerns, not retirement.
noko-event-and-reply-history.md:36–49 is a read contract. Today's
events_dispatch_darwin.odin:257–273,485–540 labels in-process execution,
eventstore/policy/policy.odin:274–296 selects local sinks, and eventhistory/
replies_darwin.odin:147–196 only reads. taskreconcile/local/reconcile_darwin.odin:
178–179 updates existing state. tests/event_reply_reads/check.py:529–570 seeds
it. None creates the inbound session. Specialist Matrix send grants no authority.

**Binding.** Follow pinned src/composition/{events_dispatch,chat}.rs and
crates/services/noko-server/src/builtin_execution/chat_reply.rs. Only a live
Telegram, Discord or Slack observation made by the admitted reader can supply
a reply. Matrix, relay, recorded, manual, HTTP, scheduled, redispatched,
replayed, derived and agent child runs have none. Require --chat-replies and
a separate private BASE/events/reply-grants.json (version 1, grants array,
1 MiB, at most 100 unique rows) with exact owner, source_id, source_grants_sha256,
account, channel, rule_id, catalog_origin, workflow_id, sequence, workflow_sha256,
capability and operation. Use the verified local owner and catalog authority,
never a caller string from input. Require capability adapter.source_id and
operation sendMessage, channel.messages.create or chat.postMessage respectively.
Bind the reply file digest into pending identity. No rule wildcard, alternate
account, endpoint or destination. Reject unused, ambiguous or mismatched grants.
Missing reply authority cannot turn a worker into ordinary local execution.
Independent observation-only workflows continue normally.

Derive caller=owner, tenant=source, scope=rule, receipt=evs.receipt_id from
source/event/rule, origin=selected catalog origin and workflow=resolved ID.
Preserve the evt- truncated digest over length-prefixed fields. Compare the full
tuple too. Bind authenticated channel and original message ID, content, account,
endpoint, generation, session and operation once, outside authored JSON.
Require source, rule, receipt, channel, reply target, capability and operation ID
to satisfy the pinned 1–128 ASCII alphanumeric/dot/underscore/hyphen check,
with the exact local-owner exception for caller. Never manufacture a reply
from a matching platform string. Recheck the immutable tuple at send.

### Registration, inspection and execution

The pinned tests/fixtures/chat/workflow/workflow.json is a complete file
with no format member. Its one node uses pluginId, whereas flowplan/schema.odin
requires format and flowplan/plugin.odin expects a nested plugin object.
Preserve catalog/design.md's immutable snapshot and receipt, exact export,
head comparison, deletion fence and separation of definition from execution.
Extend catalog definition admission only. Keep flowplan, planhost, their
capability profiles and public compile_candidate_inputs plan-only.

**Two writers, one decision.** workflow_register_darwin.odin reads the file
or stdin, confines any ID rewrite with register_candidate, decides import
or expected-head update, calls catalog.apply and renders catalog.detail at
the receipt key. Independently publiccatalog/store.register uses rights,
partition and overwrite checks then catalog.registry_publish. Preserve its
activation rules and origin/sequence revision token. Both enter prepare_change
under writer serialization. Keep existing request identity, authority, limits,
batch atomicity, ownership, cancellation, head and activation checks. Validate
the exact candidate after rename and bundle carry in compile_prepared, before
any publication. No separate registration store or special CLI success path.

**Closed definition.** Add a shared pure inbound parser in taskcommand
alongside run_workflow.odin. Catalog imports only that pure package and its
existing data validator transitively, never runhost, cmd or connectors.
In catalog/candidate.odin add a private tagged definition result (invalid
zero, ordinary plan, inbound worker). Discriminate structurally by decoded
top-level keys within existing catalog bounds. Bundles and any format member
stay on compile_content with unchanged diagnostics, summary, projection and
content_digests. Only a complete single JSON file without format can enter
the inbound parser. No retry across grammars. Reject malformed, duplicate
decoded or unknown members, trailing data, mixed schemas, bindings or
dependency permissions on this branch. A failed parse or allocation yields
no result. Use json_parse_internal with object spans for data_config.
Borrow source during parsing, release scratch on every path. For selection
parse against the owned source in a slot-owned arena retained through drain.

* Require id equal to the valid catalog ID, nodes and steps, optionally
  transitions. Require 1–128 nodes and 1–128 steps within both taskcommand
  and planhost.View limits. Check unique valid IDs per namespace and resolve
  every reference. Validate even unused nodes and unreachable steps.
* Inline nodes have only id, kind "plugin", pluginId, version and config.
  Exactly one noko/chat-reply-worker with version absent or "1" and exactly
  one string textTemplate in config. Validate template syntax before storage.
  Other nodes use the existing version "1" json-compose payload or registered
  Select, Batch and Transform validators and bounds in run_data.odin.
  No nodeFile, roles, external dependencies, questions, agents or handovers.
  Leave the default task parser's required version and plugin set unchanged.
* Steps contain id and nodeId with optional local transitions. Use only
  direct toStepId edges (also fromStepId in the root list), at most one
  successor across both forms, no guards, loops, calls or cycles. Start at
  step zero. Require one worker reference, reachable and terminal. Pass each
  data output to its successor under the existing data and step budgets.

**Identity and reads.** Keep snapshot tag 1 for exact single-file bytes,
tag 2 exclusively for bundles and reject unknown tags. For the worker,
revision = bundle_hash(exact stored bytes), the SHA-256 checked by
read_snapshot and rendered in lowercase hex as workflow_sha256. Define
instance = SHA-256(ASCII `noko/inbound-chat-reply/v1` || one zero byte ||
32 raw revision bytes). This fixed definition profile has no parameters.
Bind rendered event input separately in session admission. Store the same
64-byte revision then instance pair as today. The domain fixes parser and
execution semantics. A semantic change requires explicit migration.

Use one definition loader beneath load_snapshot and detail_inputs/inspect_inputs.
After read_snapshot, recompile with the same discriminator, ID and supplied
inputs. Preserve error ordering and allocation errors. Reject extra worker
inputs as Invalid_Input, malformed stored content or revision mismatch as
Damaged_Snapshot and instance mismatch as Conflict. Publish nothing on error.
For detail and inspect return a checked numeric host.View from the worker
graph in declaration order, entry zero, max_issues equal to reachable steps,
counts, step_node ordinals, per-node use counts, edges in source-step order
and both digests. Preserve read/source rights, current/active facts and exact
owned source export. No payload in the view. Keep ordinary host.project.
Metadata lists remain metadata only. For registry_detail with source or
complete-file access validate worker bytes and both digests in its transaction
before transfer. Extend Registry_Detail with validated content kind and
instance beside revision for source reads. Keep ordinary registry reads
independent of run bindings. Use publiccatalog/store.origin_of's exact
32 lowercase authority hex digits, slash and ID for catalog_origin.

Restore in prepare_change must load the exact retained same-authority,
same-ID non-delete target through that loader with item.inputs, including
when no plan output is requested. Move verified bytes and digests unchanged
into Prepared_Revision, set restore to the target sequence and append under
the current expected head with a new sequence and receipt. Preserve tombstone,
size and transaction rules. Equal content never revives a stale grant.
Apply the same checks to content comparison and historical reads. A caller
requesting an fp.Plan from load_snapshot gets Unsupported for a worker,
including generic selection and durable starts. Never return a successful
empty plan. Keep generic resolve_one's Refused mapping.

**Serve only.** In events_dispatch_darwin.odin branch before ees_open_offered
or ph.open_inputs using the validated complete-file kind. Require the live
reader and exact reply grant above. Keep scope, template and input bounds.
Use a separate catalog inbound selection following select_internal under
serialization. Require read and source rights, current live active user head,
matching authority, ID, sequence and both recomputed digests. Acquire its
shared ordinal pin before releasing serialization. Return an owned exact
source and checked worker graph in a separate serial-checked slot, never an
fp.Plan. Close the catalog owner before execution. Route the tagged prepared
worker around ees_plan_access and local.execute to the runhost session driver.
Pin the rendered inputs and snapshot in durable custody before activation.
Recheck the same head and grant at issue, reacquire and compare on recovery,
and release the slot, graph, bytes and pin once after drain. An edit cannot
redirect a pending send. Deny default task, generic plugin, redispatch and
agent routes. Only an executed worker can spend authority.

Render with input and inbox.latest.output.payload bound to the step input.
For blank rendered text choose first nonblank string in replyText, text,
payload.replyText, payload.text order. Reject blank, invalid or over 4096
UTF-8 bytes, also enforce platform character caps 4096/2000/40000 respectively.
On confirmed success preserve the worker output payload status ok, addon,
text, replyText and always=true, and boolean input predicates plus always=true
in when. Never publish this output as receipt diagnostics.

### Transaction and recovery cuts

**One owner root.** Only with --chat-replies, after stable ees_locate and
ees_load and before readiness, require config.root to be canonical absolute
with final component exactly `events`. Strip exactly `/events` once to
obtain BASE. Require localconfig.valid_root(BASE) and the same path and
private-owner checks as eventhistory/fs_darwin.odin dirs_open. This yields
`$HOME/.noko/nokoapp` for the default and `/private/example` for a configured
`/private/example/events`. Reject another basename, root parent, trailing
separator or alias. No serve --local-root, session environment override,
grant path or second lookup in HOME. Other serve modes retain ees_locate.

Walk from / without following links, retain the private BASE descriptor
and open events relative to it. Compare device and inode with config.root_fd.
Open reply grants there and sessions as a sibling under BASE. Only after
explicit writable admission may the writer create missing sessions (0700)
and its database (0600). Pin directory identities, rewalk and compare as in
dirs_unchanged before and after database open, on recovery and at each
authority check. Fence on replacement. Close descriptors after writer drain.
Use this same BASE for events list and events replies --local-root BASE.

**Journal contract.** Use pinned Hako at BASE/sessions/runtime-message-log.sqlite.
Reject mismatched owner, unsafe sidecars and incompatible schema. Before
writable open reject any -wal or -shm and existing WAL-format header, even
if checkpointed. Never convert, unlink or checkpoint an operator database.
For each inbound writer including recovery require SQLite rollback mode,
set PRAGMA journal_mode=DELETE outside transactions and verify the returned
mode is delete before migration or claims. Preserve open_writer's foreign
keys, trusted_schema=OFF, synchronous=FULL and fullfsync. Fail closed on
busy, failed setup or unexpected mode. Let SQLite alone recover a validated
private hot rollback journal on writable reopen before inspecting claims.
History stays read-only. A held exclusive lock or hot journal may prevent
inspection until release or recovery. A live -wal always yields
Unsupported_Journal. Only the existing reader may inspect a clean,
checkpointed WAL-header image without -wal or nonempty rollback journal.

Add a writer-side initializer for fresh private roots and the migration from
crates/core/noko-store-sqlite/src/inbound_receipts.rs:6–105 in the writer.
Keep workflow_inbound_receipts and workflow_inbound_receipt_state keyed by
(origin, workflow, receipt), components 1–1024 bytes, session_id, created_at,
delivered_at, outcome and terminal_at. Backfill legacy claims conservatively
as uncertain. Maintain workflow_inbound_receipt_counts with insert/delete
triggers, validate counts. Keep immutable admission and attempt evidence in
the same database. No reader migrations or shared-root import.
No production CREATE for workflow_runtime_snapshots was located in Odin.
Port the required session schema from the pinned store schema, including
execution rows and payloads, owners, admissions, claims and attempt proofs used
by load_run, commit and recovery. Validate the schema transactionally before
serving, including existing rows and foreign keys. Never rely on a seeded test
database. Bootstrap only on explicit writable reply admission.

1. Under source lock and nonblocking receipt lock preflight all rules, reserve
   log space for a real session ID and verify authority. Generate a session ID
   and acquire its session lock. Use a short BEGIN IMMEDIATE to check duplicate
   and capacity, insert claim, pending state and binding, initial created runtime
   snapshot with empty execution witness, owner, admission and reserved claim
   generation atomically. Reuse runhost/session_recovery_darwin.odin:604–664
   publication primitives and taskreconcile/local/task_run_darwin.odin:71–75
   initial header shape without inventing a task or derived lineage. Check
   affected rows, rollback and commit. A confirmed rollback leaves no suppressing
   receipt, session, launch or cursor movement. Distinguish catalog busy,
   duplicate, quota, unavailable and unknown. Unknown requires reopen and exact
   lookup. Only the winning commit may activate the session.
2. Branch in ees_process before ordinary local marking or duplicate short
   circuit for this route. SQLite owns the admission fence. Mirror the committed
   session as dispatched in receipts.jsonl under the log lock. An interruption
   after commit repairs only this projection by exact binding. Conflicting or
   torn evidence holds. Never take a duplicate log entry as permission to skip
   checking the session. Release log and DB locks before driving steps or IO.
   Keep the pending source head until session custody and log are durable and
   the worker has settled or has durable uncertainty. Re-enter via the same
   owner loop, including at --limit 1. Count fresh admission once. No wait
   on a session holder while holding the log. No reverse lock acquisition.
3. Record activation, step history, witness and attempt generation under
   session ownership. Exactly one conditional change from pending with null
   terminal_at to uncertain, matching full key, session, active generation and
   unique unused attempt, must commit **before** sending. A lost commit result
   cannot authorize IO. Check cancellation and grant again at issue. No retries
   by transport or scheduler. POST JSON once using the same connector principal.
   Telegram bot<TOKEN>/sendMessage uses chat_id, checked i64 reply_to_message_id
   and text. Discord channels/{channel}/messages uses content and
   message_reference.message_id. Slack chat.postMessage uses channel, original
   message ts as thread_ts and text. No workflow-supplied address.
4. Follow noko-chat/src/http.rs:194–244. Discord complete 2xx confirms,
   Telegram/Slack also require strict ok=true. Explicit ok=false or definite
   platform refusal rejects. Timeout, lost response, ambiguous transport,
   malformed success, interrupted write or failed confirmation persistence
   retains uncertain. Only the exact in-flight attempt may change nonterminal
   uncertain to delivered with delivered_at or rejected. Set terminal_at once
   with the terminal session save. Preserve task reconciliation's pending →
   no_effect only for proven no-send. Never infer delivery from timestamps,
   terminal status or log. Reject a second invocation even after rejection.
5. On reopen inspect session, active claim, attempt proofs and dispatch fence.
   A committed but never activated session without reconstructible authority
   fails no_effect under reserved generation after proving no active claim
   or attempt. A crash after activation stays pending until session recovery
   establishes the outcome. Never blindly reactivate or resend. Unknown sends
   remain inspectable even when terminal. Reconcile only against authoritative
   exact-attempt evidence, retaining conflicting or absent evidence for operator
   review. Keep history states claimed, delivered, rejected (including no_effect)
   and dispatch_started (uncertain or unknown) with the existing six fields.
6. Enforce 65,536 claims per origin across workflows. Prune within admission
   using indexed per-origin ranges at or before now minus 30 days for confirmed
   delivered_at or terminal_at with no_effect/rejected. Require terminal custody
   and no unresolved work. Delete matching claim and state together. Never prune
   uncertain, unknown, active, legacy unconfirmed or pending to make space.
   Preserve the remote seen witness past retention and refuse old replay even
   after log rotation. No change to general GC or historical readers.

## Implementation boundaries and lifetime

Freeze the typed observation, effect ticket and settlement interfaces first.
An observation owns provider position, ordered normalized envelopes and
private route metadata. A ticket binds the admitted snapshot, attempt and
predecessor. Only the serve owner may consume it. A completion returns a typed
idle, page, denied, transient, invalid or unknown result with a zero value
that cannot authorize work. No connector imports cmd, SQLite history or
workflow execution. Keep eventsserve pure with core/base imports.

| Slice | Exclusive files and handoff |
| --- | --- |
| A. Shared owner | odin/eventsserve/{args,inputs,sources,recording,remote}.odin and odin/cmd/noko/events_{emit_serve,sources,checkpoint,remote,remote_seen}_darwin.odin. Own switches, modes, frame lifetime, locks, typed pending validation and scheduling. |
| B. Chat readers | odin/connectors/eventchat/{client,telegram,discord,slack}.odin and odin/connectors/matrix/event_sync.odin. Independent provider files after client shape. Return bounded pages and implement matching one-shot writes for the trio. |
| C. Relay | odin/connectors/transport/upgrade_darwin.odin, odin/connectors/webhooky/{stream,verify,supervise}.odin and odin/cmd/noko/events_relay_darwin.odin. Own framing, verification and durable replay handoff. Reuse hookintake and its policy unchanged where possible. |
| D. Session owner | odin/runhost/inbound_{schema,session,receipt,recovery}_darwin.odin, session_recovery_darwin.odin and odin/taskreconcile/local/reconcile_darwin.odin. Own transactions, inspected history compatibility, retention and recovery. |
| E1. Worker definition | odin/taskcommand/{run_workflow,inbound_reply}.odin, odin/catalog/candidate.odin and odin/catalog/{prepare,snapshot,admission,detail,registry,selection,inbound}_darwin.odin. Own parser, tagged compilation, digest checks, projection, restore and inbound pin. Own integration at odin/cmd/noko/workflow_register_darwin.odin and odin/publiccatalog/store/store.odin through their existing catalog calls. |
| E2. Worker execution | odin/cmd/noko/events_{dispatch,receipts,reply}_darwin.odin. Join E1 selection, exact grants, worker continuation and log repair. A supplies verified BASE and D owns writer journal checks. No widening of general plugin execution. |
| F. Acceptance and guides | tests/events_emit_serve/{check,event_origins}.py, tests/events_agents/check.py, tests/event_reply_reads/check.py, package-local tests, odin/guides/text/events.md and ODIN-PACKAGES.md. A owns serve usage text. |

B, C, D and the pure worker parser can proceed independently after A defines
interfaces. F writes failing journey cases in parallel. Integrate A+B first
through Telegram, then the other readers and A+C. Join D+E1+E2 to A+B before
claiming replies. Keep focused production files under 1000 lines.

The server owns stable reader slots, cancellation and secret storage. Use at
most one outstanding exchange per reader, eight total, bounded queues with
96 MiB aggregate transient byte credits in addition to existing state quotas.
Reserve before read or transfer. No HTTP, stream or workflow wait on the listener
thread. Workers do IO only on owner-issued requests. Return pagination and
retry decisions to the owner between requests. Synchronize stop and issue
through the same gate, with transport cancellation at the last write boundary.
Use thread.create_and_start_with_poly_data with value tickets, checked nil,
documented lifetime for stable pointers, one mutex for mailbox fields, atomic
stop and wakeup. Stop admissions, cancel and wake IO, join with thread.destroy,
then release clients, wipe credentials and buffers, close state and unlock.
Unwind partial starts identically. Foreign callbacks initialize context and
retain data until quiescent. Never retain request arena, frame, SQLite column
or borrowed JSON slices. Check arithmetic, reserve/append, clone and map errors,
move owned allocations once and clear the source, release with original size
and allocator. Check short IO, EINTR, sync, finalize, rollback and close before
publishing results. A failed teardown or ambiguous durability cannot report
success.

## Independent offline acceptance and evidence still required

Use disposable private roots, synthetic stdin frames, deterministic clock,
barriers at actual IO and commit boundaries, loopback TLS peers and counted
starts. Drive shipped argument parsing, catalog registration and serving.
Use a test-only host for transport injection at the same composition point,
plus shipped executable denial and offline controls. No JSONL producer in
positive remote cases. Drain both output pipes concurrently, bound waits and
join peers and children. Compare peer request bytes, dispatch counts, DB
snapshots, log bytes, cursor and both public reads from a fresh process.

* **Worker catalog** — in separate empty private catalogs feed the pinned
  file below through `noko workflow register -` and store.register. Repeat
  with a relative file, confined rename, omitted worker version and a
  json-compose step with a direct edge to reply. Use synthetic HOME and
  config directories and a private project throughout.

  ```json
  {"id":"chat-test","nodes":[{"id":"reply","kind":"plugin","pluginId":"noko/chat-reply-worker","version":"1","config":{"textTemplate":"Synthetic reply"}}],"steps":[{"id":"reply","nodeId":"reply"}]}
  ```

  Compute both expected hashes independently over the submitted bytes
  (post-rename export for rename). Compare receipt key, detail, inspect
  topology, exact export, registry source and stored digest pair after
  reopen. Overwrite A with B, restore A and require equal A digests,
  distinct sequences, target provenance and refusal of the old grant.
  Exercise inactive heads, wrong authority, stale expected head, deletion
  while pinned and after drain, tombstone target and generic run denial.
  In isolated copies alter bytes, ID, revision and instance separately.
  Require failed inspection, restore and selection without a new receipt
  or send. Reject mixed format/pluginId, bundle, bad version, duplicate
  worker, cycle, unreachable forbidden node, excess input and permission
  in both preparation and reload. Keep ordinary plan and bundle controls.
* **source_cursor_overlap** — run each provider through baseline, fresh batch,
  duplicate across disconnect and restart twice, two accounts, same IDs in
  different channels and two rules. Assert exact URL, auth and settled position.
  Hold the receipt lock after one rule, kill after append before promotion,
  and verify no later request or repeated effect. Include Telegram ignored
  updates, UTF-16 and overflow, Discord self/bot/mention combinations, Slack
  empty baseline, 101 messages, ten pages, bisection, repeated cursor,
  exhausted search and retry failure, Matrix historic suppression, corrupt
  since and mid-room interruption. Reject wrong-room attachments.
* **hook_relay_resume / stream_checkpoint / verified_delivery_reopen** —
  exercise the actual upgrade, UUID, header-only authentication, split every
  framing boundary and UTF-8, ping during fragmentation, exact and excessive
  lengths, canonical reorder and adjacent integers above 2^53. Compare both
  digest orders. Test both signed profiles, absent/wrong headers, stale and
  boundary clocks, changed body, wrong scope, fetched policy, expired replay,
  saturation and crash after replay insert. Require zero replay mutation on
  failed verification. Drain 100 records in order through pressure, disconnect
  mid-frame and after settlement, overlap on resubscribe, force deadline then
  second attempt, assert one attempt on policy close, cancel with queued work
  and count zero later dispatches. Test unsigned stock stream separately.
  Use a signed frame with Host matching frame_authority while the local
  listener uses a different port. Omit or duplicate the field, try a DNS
  name, octet 256, ports 0 and 65536 and a relay.stream row carrying it.
  Expect zero connections. Change only Host with intact signed bytes and
  require no replay insert or dispatch. Change only the grant authority
  across restart and refuse the old pending binding before reconnect.
* **chat_receipt_restart** — reproduce tests/integration/chat_end_to_end.rs:
  229–303 and crates/services/noko-server/tests/integration/builtin_host/
  chat_reply.rs:364–416,483–493,526ff. Register the actual worker fixture and
  a data-fed template. Start empty, race two independent DB connections and
  two serve owners, observe one real session, one log projection and one POST
  with exact reply target on each supported platform. Repeat same receipt
  under distinct origins and workflows. Inject failure between claim and
  session, verify total rollback then retry. Cut after commit, activation,
  uncertain fence, accepted POST with lost response and confirmation before
  terminal save. Assert no second POST, including after three reopens, prune,
  replay, manual spoof and changed authority. Inspect events list and events
  replies --local-root BASE between DELETE transactions with the writer
  open and after recovery. Check exact summary,
  log and counters, 65,535/65,536/full, 30-day boundary, both indexed plans,
  migration, no-effect, definite rejection, uncertain terminal and late result.
  Exercise both private HOME default and custom BASE/events. Reject a
  different basename, linked parent, wrong owner (inject a mismatched UID
  in the private identity check without changing users) and directory replacement
  between lookup and open without writing to a substituted sessions tree.
  Assert DELETE on each writer. Repeat tests/event_reply_reads/check.py's
  exclusive lock and spilled hot journal cuts, require unchanged inventory
  on read refusal, then release or recover through writable reopen and read
  again. Separately put a closed copy in WAL mode with a fixture connection,
  commit and hold it open with a live -wal. Require reader refusal without
  mutation, checkpoint fully and close the last connection, confirm -wal
  absent and WAL header retained, then compare both public reads. Refuse
  reply writer startup against either WAL fixture without conversion.
* Across all three, omit each grant, change one identity field, swap roots,
  rotate or remove credentials during IO, stall one source while querying
  health, stop at limit and inject allocation/IO failure at each ownership cut.
  Assert denied paths produce no unauthorized dial, launch or send. Check no
  secret sentinel even in malformed responses. Retain all existing recorded,
  signed intake, agent, history, ledger, read-only and redispatch controls.
  Add targeted negative controls for early cursor, missing verification,
  stale generation, pre-session claim, resend and pruning uncertainty.

Document both lanes with complete redacted config, rule, registered worker,
grants, frame, launch and inspection examples. Explain baseline, retention,
archive coupling, possible gaps, revocation, restart and unknown outcomes.
Remove the blanket offline claim only when implementation ships.

Preserve all gates including reconcile-round-seven.md:128–133's EventSources
theorems, source model, replays and mutation controls. Existing prefix evidence
does not establish atomic SQLite-to-log recovery, replay handoff or one-shot
send. Before implementing new transitions the later formal owner should cover
two competing claims, crash cuts, cancellation and pruning, proving no send
without a committed matching session and fence, no duplicate send, no lost
verified pending handoff and no cursor past unresolved custody. Check exact
Slack window arithmetic separately if outside existing proof coverage.
Coordinator owns safety, package boundaries, sanitizer and allocation checks,
all affected consumers, formal evidence, negative controls and final integration.
Record exact revision, inputs, tools, command, final exit and complete log path
per check. Missing evidence stays open. This design records source inspection
only. No compilation, test, formal run or acceptance verdict.
