# Meta Marketing and Instagram completion design

Proposed for review. Source inspection only. The baseline is
`a5e62e1aa6e2420f1a24de437dcba95ebf516340` (R). Below, M and I mean
`crates/plugins/meta-marketing` and `crates/plugins/instagram` at R.
The family probes in `.riela/gap-after-integration.json` describe outcomes.
Judge today's checkout by the shipped paths below. Keep
[socialnative](socialnative.md), [Meta](metamarketing.md), the
[Instagram guide](../commands/noko-connector-instagram.md), both connector
HANDOFFs and [parity journeys](parity-integrations.md#L192) in force.
Scope is the two families. No old executable, environment token fallback,
new provider endpoint or workflow permission follows from a spelling.

## What the operator can select

Keep exactly one v1 right per operation. The following is an explicit
exception to mechanically joining dispatcher words in socialnative rule 2.
R M/cli-deleter/src/lib.rs:30–51,76–104 selects and reports the IDs in
M/catalog/src/lib.rs:152–185. Remove only the catalog namespace `meta.`.
The reader really does use plural IDs (M/cli-reader/src/lib.rs:30–60).
The generic deleter initializes its operation even before typed translation.

| Historical selector retained | Discovery spelling under dispute | Exact v1 name, grant and saved suffix | Native ID |
|---|---|---|---|
| ads campaigns delete | ads.campaigns.delete | ads.campaign.delete | 25 |
| ads ad-sets delete | ads.ad-sets.delete | ads.adset.delete | 26 |
| ads ads delete | ads.ads.delete | ads.ad.delete | 27 |
| ads ad-creatives delete | ads.ad-creatives.delete | ads.adcreative.delete | 28 |
| graph delete | graph.delete | generic.delete | 29 |
| upload URI PATH OFFSET | publish.upload | upload | Instagram 41 |

Meta `spec/{spec,aliases}.odin`, `select`, `parse`, `policy_darwin.catalog`
and the independent `tests/socialnative/metamarketing/probe.py` DELETE
tuple agree. Preserve both canonical invocation and the five word sequences.
Retain the five dotted dispatcher spellings as explicit CLI selector aliases
in the reviewed compatibility projection, each selecting the same row with
its **canonical** grant only. Test each word and dotted selector separately.
Never split arbitrary dots, normalize hyphens, or add an alias to
`resolve`, policy, grants, help IDs, saved operations or seals. Reject
even the matching dotted dispatcher spelling as a grant. A generic grant
cannot delete through a typed row or vice versa even at the same URL.

R I/cli-writer/src/lib.rs:67–101,123–175 dispatches four words beginning
with `upload`. The two publish actions are create and publish. I/write/src/upload.rs:58–117
takes URI, regular file and unsigned offset. There is no publish/upload
pair. Native `instagram/spec/catalog.odin` rows 40–42, the guide, inventory
and `tests/socialnative/instagram/probe.py:108–141` agree on
`publish.create`, `upload`, `publish.publish`. Keep `publish.upload` and
`publish upload` refused as selectors and rights. Preserve longest word
selection including `messaging get` and `messaging messages get`, short
messages/conversations lists and explicit list/find forms
(I/read/src/operations.rs:111–143). An alias never grants predecessor access.

### Independent fixture adjudication required

These are proposed exact amendments for independent review. Leave validation
tools, generated gates and captures untouched by implementation. Until
the fixture owner accepts the amendments and the checks run, report each
conflict as open. No conditional expected sets or application-generated oracle.

* In `tests/native_completion/social/inventory.json` Meta executable, replace
  exactly the first five middle-column entries above one for one with their
  right-hand names, sorted. Retain all 30 including `plan.reconcile`, zero
  schema-only. Record the selector assertions and source citations in
  inventory-sources.md. Keep Instagram 54/0 unchanged. In
  `tests/socialnative/discovery.py` REQUIRED make the same five substitutions,
  require plan.reconcile as well, and replace only Instagram publish.upload
  with upload. Assert all six disputed strings absent from canonical IDs,
  exercise the five mappings with valid grants and wrong-grant refusals,
  and explicitly reject the invented Instagram pair. Preserve every other
  required member, including the ten generated list/get names.
* Meta probe lines 15–24,138–140 compare an **ordered tuple**. Preserve
  its first 29 entries byte for byte, append plan.reconcile at 30 and
  assert the old prefix independently. Keep the original DELETE fixture,
  broker, media, GET proof and retry tests. A 29-row result still fails.
* Discovery READS uses `media.list`, `ir`, `--account-id 123 --limit 2`
  and saved `{"accountId":"123","limit":2}`. This follows socialnative's
  generic example and camel-case instruction. R I/cli-reader/src/lib.rs:42–70
  gets login from a selected profile with historical Facebook fallback.
  Neither input pins the native audience. Native spec/cli.odin:125,147 and
  operands.odin:138–142 require login. flowplan/native_instagram.odin
  recognizes `account-id` and `target-account`, not `accountId`.
  Retain the exact old standalone args as a missing-login refusal (2)
  and old saved object as a failed registration (1, no catalog entry).
  For the positive standalone probe add `--login instagram` to the same
  operands and still require account refusal (1 or 3) in the empty home.
  For saved success match instagram/workflow/instagram_test.odin:13 with
  `{"login":"instagram","target-account":"123","limit":2}`.
  Preserve the reviewed camel-case read spelling by adding explicit
  `accountId` as another saved target key for media.list with required
  login. Register that case and `account-id` separately, reject every
  pair of synonyms even if equal. Reject missing login independently
  with each key. Export the exact source bytes. Never choose a login by
  alias, silently grant a profile or broaden exit codes.
* Keep exact inventory equality, unique qualified IDs, single-block
  concatenation, all seven labels, example grant removal → 2, skill/help,
  malformed and closed-output checks, every saved positive and adversarial
  registration and denied launch. Preserve frozen.py's five pinned responses,
  root 181, legacy 36, all eight families and the empty-home assertion.
  Check the alias projection separately from canonical listing. Run discovery
  with and without the independent inventory. A failure elsewhere stays visible.

## Meta operations and retained limits

The current 29 are 13 reads, nine catalog planning distinctions, graph.post,
plan.apply and five deletions. The missing outcome is brokered resolution
of an interrupted plan. Local `catalog list`, `health`, `version`, foreground
`broker` and `auth` stay outside this count. Keep health remotely unchecked.
Use `noko connector meta-marketing OP --account ALIAS --grant OP`.
Use the existing private policy/access/expires-at import, verified subject,
client, scope, issuer and generation. Pin Facebook Bearer on
graph.facebook.com. Readers need ads_read or ads_management. Writers and
deleters need ads_management and distinct role bindings. Check exact path,
file root, owner and limits. Scope alone grants nothing.

* M/cli-reader, core/src/{query,sanitize}, read/src/{collect,transport}
  map v25.0 ads ad-accounts list to me/adaccounts, get to act_ID,
  campaigns/ad-sets/ads/ad-creatives list to act_ID/{campaigns,adsets,ads,adcreatives},
  get to ID and insights read to ID/insights. Require numeric `--id`
  except account list. Graph get/collect require `--api-version vN.N --path PATH`.
  Keep spec.graph_path's exact set including bare numeric, act_numeric and
  account insights. Optional `--query` ≤4096 bytes. Reject malformed escapes,
  decoded duplicates, credential and method keys per socialnative:116.
  Require collect `--max-pages` 1–1000, `--max-items` 1–1000000 and
  `--max-bytes` 1–67108864. Cap each page at 4 MiB, validate next HTTPS
  origin/version/path/query/cursor, sanitize data and report totals only
  on completion. At most three attempts for transient GET failures per
  that rule. Never apply the read retry policy to mutations.
* M/catalog/src/lib.rs:91–150 projects ads.{campaign,adset,ad,adcreative}.{create,update}
  and generic.write. R M/cli-writer/src/lib.rs:35–94 dispatches graph post
  with `--account --path --body --plan-out` and rejects direct apply true
  including equals form. Native moves the provider account to `--target-account`
  and requires matching `--create-grant FILE` for exclusive private publication.
  Keep credential-free graph.post and typed update (`--id`, numeric offline
  path, `--plan`) files. Preserve the native typed creates (fixed edge)
  and generic.write (explicit version/path) as brokered preview/apply
  only. They are native extensions, never unrestricted catalog POSTs.
* M/write/src/plan.rs:5–66 and native plan_darwin.odin use strict schema 5
  with ad_account, operation, payload string, created_at Unix seconds and
  digest. SHA-256 the exact first three strings separately to lowercase
  hex, join them and decimal time with pipes, SHA-256 again to lowercase
  hex. Reject extra/duplicate members, substituted bytes and files over
  1 MiB. For plan.apply require `--target-account --api-version --input FILE
  --read-grant FILE`. Reject future and age >900 s. Only the exact act_
  account first segment and one flat `{"status":"PAUSED"}` object can
  dispatch. No nested, duplicate, extra, ACTIVE or spending payload.
  A bare update ID cannot pass this check.
* Preview with `--plan`. Repeat immutable operands within the independent
  300 s approval window using `--apply ID --confirm DIGEST` and POST
  `--confirm-account ACCOUNT --confirm-path PATH --confirm-status PAUSED`.
  For typed DELETE use numeric `--id ID --confirm-id ID` on v25.0.
  Generic requires `--api-version --path --confirm-path` with exact echo.
  R typed grammar required the ID pair in order. Keep native order-independent
  strict flags, no duplicates or surplus. One claim and one physical send.
  Reopen with original grant and `--status ID`. Never resubmit on ambiguous
  delivery, failed publication or stale broker.
* M/write/src/upload.rs:5–45 explicitly denies standalone upload. Native
  preview_upload/open_upload/upload_read/upload_close check the paused
  plan and pinned regular file in ≤64 KiB reads. Keep the 65537-byte
  grow control. No thirtieth media command. The separate media journey in
  socialnative:118 remains open for reviewed media type/size, route, session,
  broker claims per ordered range, provider ID, plan binding and crash tests.
  Reading a file cannot establish delivery.

## Plan reconciliation through the shipping command

R M/cli-writer/src/brokered.rs:145–294 takes unique pairs `--plan FILE
--account act_ID --broker-socket PATH --broker-uid UID --journal-dir DIR`,
requires `--api-version` on apply, validates it if supplied on reconcile,
and requires reconcile-only `--verdict verified-effect|verified-no-effect|pending|unavailable`.
It checks the secure plan at creation time before reconciliation, without
loading a send token. Apply checks age before new dispatch, recovers InFlight
as unknown, returns alreadyApplied on success and disables safe HTTP retry.
M/write/src/pipeline.rs:140–171 and brokered.rs:22–40,233–245 preserve
unknown (historical exit 70) on pending/unavailable and expose verifiedEffect
or verifiedNoEffect on success. Preserve those decisions with independently
authenticated evidence. A user-provided verdict has no native authority.

**Why wiring the existing function alone fails.** Native cli_darwin.Mode
has no reconcile case. `metamarketing.reconcile(^Host, Reconcile_Request,
Verifier, out, allocator)` requires the original Submit/Delete grant and a
distinct matching graph.get reader. It GETs a numeric object with fields
id,status. The probe at lines 248–271 and driver:222–228,252ff use
Campaign_Delete, object 123 and a synthetic fixture_proof. They prove
neither a plan POST nor a provider audit service. In effect_darwin.project
the POST correlation requires a numeric child. spec.write_path allows the
account or named edges, so a lost creation response has no such ID.
soceffects/status_darwin.reconcile_locked rejects empty correlation before
exchange. Neither an account ID, a current PAUSED object, absence, nor
a made-up Graph response field proves this attempt.

### Proposed typed join

1. Append `.Plan_Reconcile` ID 30 to Meta spec with Writer role, distinct
   reconciliation effect, phase and shape, canonical `plan.reconcile`,
   word alias `plan reconcile`. Registry describes protected reads, local
   journal writes and broker access, no provider mutation. Give it its
   own CLI mode and closed `Plan_Review` value containing nonzero
   effects.Intent_ID, writer alias, target account, version, relative
   plan path, reader alias and exact rights. Keep effects types out of
   pure spec by decoding the ID in the family. Parse all required flags
   in the example below exactly once. Reject verdict, arbitrary broker,
   journal or proof paths, previous, plan/apply/status/confirm, snapshot,
   step and workflow input. Explicitly exclude this row from both directions
   of flowplan.metamarketing_workflow_row (today excludes only Local_Write),
   lowering, runhost rights and forged dispatch. Preserve old IDs and seals.
2. Route through metamarketing_run and the existing private local open/close
   with files, account and journal enabled. Add family `review_plan(^Host,
   Plan_Review, Proof_Source, []u8, mem.Allocator) -> (int, effects.Review_Outcome)`
   (byte count first). Require literal `--related-grant plan.apply@ALIAS`
   for the same writer as `--account`, plus a distinct reader alias with
   `--reader-grant graph.get`. Use policy_darwin.need and bind_account.
   Follow host_darwin.checked_plan with a Plan_Apply view of the exact
   input and matching read grant. Before opening it bind target `""`,
   root `h.file_root`, MAX_PLAN_BYTES, one request, 120 s. Retain that
   snapshot. Decode before selecting the three path bindings.

   `--target-account` must equal decoded.ad_account and the entire first
   segment of decoded.operation. Validate write_path and require byte
   equality of decoded.operation and the authenticated Status_Coordinate.target.
   For the example **all three** targets are `act_123/campaigns`. Never
   shorten to `act_123`, prepend the version or accept a prefix match.
   Bind plan.reconcile and plan.apply with h.file_root on the writer,
   graph.get with literal empty root on the reader. Use one request,
   120 s, MAX_PAGE_BYTES response for each, MAX_PLAN_BYTES file ceiling
   for both writer checks and the exact POST body budget for apply.
   Require identical writer snapshots including the file check, and
   matching issuer, subject and client across roles. Extend call_authorize
   to rebind all three at inspection before lookup and again before and
   after publication, comparing snapshots, expiry, revocation, app and
   file identity, broker pin and deadline. Recheck file authority too.
   Reject HTTP in this path. No writer lease or GET. Keep existing
   remote verification separately bound to its exact reader GET and lease.
3. Reopen authenticated status coordinate for **Plan_Apply**, owner, intent,
   target and file. Reuse checked_plan pinning and decode_offline, check
   schema/digest, exact account/version/path/PAUSED, future time and file
   identity. Permit expired historical inspection only. At preview store
   an additive versioned authenticated private association of intent,
   native plan commitment, original owner/generation, version, schema-5
   digest and exact file reference before publishing approval. Require it
   at new apply and compare to the authenticated original claim on review.
   Keep v1 status and approval records readable. For older claims require
   exact reconstruction and comparison to the original commitment using
   the original file and sealed coordinates or leave unknown. Never
   backfill authority from the current file or use belongs alone, which
   compares only family, operation and owner.
4. Use socialnative rule on explicit independent operator adjudication
   (line 42). The only production Proof_Source is the pinned trusted-head
   broker lookup specified below. This proposed trust extension requires
   independent review. Neither Graph nor the current broker supplies it.
   Leave unknown without exact independent evidence. Never install
   fixture_proof in production.
5. Keep Record private. In soceffects add a synchronous
   `Proof_Source.lookup(ctx, Attempt) -> Decision` and a dedicated locked
   adjudication entry returning Review_Outcome for Meta Plan_Apply phase 1
   only. Copy Attempt from authenticated records under submission_lock.
   No callback gets a mutable record, writer token or send capability.
   Keep the existing GET correlation requirement unchanged. Only this
   adjudication path accepts an empty resource correlation with complete
   claim proof. Preserve a nonempty claim correlation exactly.
6. Recover broker pending state under the journal lock inside the submission
   lock. Reopen preview, consumption, action, claim and children with
   status_darwin's related, parent, launch, ordinal and wire checks. Require
   one phase. Check actual read states too. Missing claim, invalid child,
   broken anchor or conflicting terminal records cannot be treated as a
   lost reply. Check the claim event against the recovered chain by walking
   previous hashes to genesis under the journal lock, matching point,
   intent, phase, plan and record tag. Check receipt and resolution events
   likewise. Fail closed on gaps, cycles, deadline or unmatched events for
   this attempt except the exact interrupted Resolution case below.
   Release the journal lock before calling reopen or anchor, which take
   it internally. Keep submission_lock across all of these operations.
   Only verified consumption, action and claim with absent receipt or
   valid Unknown receipt and absent Resolution can enter lookup. Recheck
   authority and recovered chain before exclusive synced publication.
   Use child of claim, parent claim.tag, same launch/wire, authenticated
   evidence below and .Reconcile anchor before record_create. If interrupted
   after anchoring, only finish the byte-identical proposal reconstructed
   from the same verified proof and matching anchor. Never append a second
   decision. Reopen durably before success. Send zero POST/DELETE.

### Attempt and decision bytes

Use soceffects/wire.odin framing for all new tuples here and below.
`F(x) = u64le(byte length) || x`. Concatenate F of **each** listed field,
including the literal UTF-8 domain without terminator. Integers are eight
little-endian unsigned bytes before framing, text is exact UTF-8, IDs are
16 raw bytes and digests 32 raw bytes. No structure padding or hex inside
tuples. H is SHA-256 of this concatenation. Use one shared effects encoder.

```
A = ("noko.social.attempt.v1", family, operation, owner, generation,
     intent, ordinal, launch, plan, wire, claim.tag)
claimDigest = attemptDigest = H(A)
```

Use the claim's original fields including zero standalone launch, Meta
family 8, operation 24, ordinal 1. Plan is approval_darwin.plan_digest,
never the schema-5 hash. Add a checked projection of that digest for
family use. Under effects dir create_once `meta-plan-v1-<intentHex>` at
preview, containing framed ("noko.meta.plan-link.v1", intent, owner,
generation, plan, workflow preview digest, previous ID, account alias,
ad account, version, operation path, schema-5 digest decoded to bytes,
file.path, file.length, file.digest,
file.identity, broker socket, broker UID, anchor device, anchor inode)
then raw HMAC-SHA256 over those bytes with effect-key. Cap at 16 KiB.
Compare the common fields to A and recomputed plan and wire at review.
The seal on plan includes broker-bound rights.
Use lowercase hex for all digest and intent filenames. Claim tag, launch and wire
come from the later claim, never from preview guesses. Rebuild via
project and prepare at creation time, using the original authenticated
access (including rights and generation), preview and previous for digest
comparison only. Check owner against current Plan_Apply access and broker
coordinates against original rights. New current rights cannot change the
old commitment. Add a private claim export for the independent auditor
under the effects directory at phase claim after anchoring and before
wire entry. Write framed A once as `meta-attempt-v1-<intentHex>`. An
authorized operator can transfer this non-authoritative correlation input
privately. Never expose it in CLI output. Missing export forbids new send.

### Broker custody and protocol

Preserve broker.json exactly. broker_darwin.handle_locked today accepts
only readHead and compareAndSetHead. Add one read-only branch under
.head.lock, using the existing bidirectional peer checks, writer_uid,
five-second deadline and one u32 big-endian length plus 1–8192 UTF-8
JSON bytes each way. Exact objects, no duplicates, extra keys or trailing
data. D, E and U stand for lowercase 64-hex nonzero digests.

```json
{"schema":1,"operation":"lookupDecision","claimDigest":"D"}
{"ok":true,"status":"effect","attemptDigest":"D","evidenceDigest":"E","auditDigest":"U"}
```

Final status is exactly `effect` or `noEffect`. For `pending` (configured,
absent decision) or `unavailable` (no usable authority or evidence) use
the same fields with both evidence and audit null, echo D. Reject malformed
requests without service. Peer, IO, malformed response, wrong echo, false
ok or digest mismatch gives zero Invalid. Decision enum then has Pending,
Unavailable, Effect, No_Effect. Carry the enum and raw attempt, evidence
and audit digests by value, with null decoded to zero. Only the last two with both digests verified
can change state. No lookup writes heads, evidence or decisions.

Proposed owner setup under broker state_dir, descriptor-relative, private
0700 directories and single-link regular 0600 files, no-follow and recheck
owner/inode throughout. Owner installs `adjudicator.v1` as framed
("noko.meta.adjudicator.v1", broker UID, writer UID, "plan.apply",
adjudicator public key). Pin distinct local UIDs to listener configuration.
Pass the validated UID pair from accept_foreground to the lookup handler.
The 32-byte Ed25519 public key identifies an independent audit operator.
Keep its private key off both writer and broker. B = SHA-256 of that file.
Use core:crypto/ed25519 as in odin/webauth/verify.odin. No writer request
or writer-owned file can provision trust.

The audit operator independently correlates A with a settled delivery
audit, including the actual wire, provider receipt for effect or affirmative
proof that delivery never occurred and can no longer occur for noEffect.
A private copy of A from the locked claim projection may identify the
candidate only. No decision from silence, local counters or a writer
assertion. Operator signs the exact framed tuple T below. Broker owner
stages the authenticated audit bytes (1–1048576) as `audits/<U>` using
create_once, U = SHA-256 of those exact bytes. This is the private evidence
reference. No paths from the writer. Times are Unix seconds.

```
T = ("noko.meta.decision.v1", B, encoded A, status, U, issued, expires)
E = H("noko.meta.evidence.v1", D, status, U)
```

Here encoded A is the whole framed byte sequence as one field. Owner runs
a separate foreground maintenance entry `noko connector meta-marketing
broker-install-decision --state-dir DIR --writer-uid UID` under the broker UID, outside family operations and
saved steps. Read exactly T plus raw 64-byte signature from private stdin
(≤8192 bytes, require EOF). Under .head.lock validate owner policy, A,
D, signature, audit hash and `0 < issued <= now < expires` with lifetime
≤300 s. Publish these exact input bytes once at `decisions/<D>` with
intentstore.create_once and synced parent. Identical repeat is read-only.
Refuse replacement. Quarantine a second valid conflicting submission with
a durable `conflicts/<D>` marker under the same lock and block lookup.
Revalidate all checks and absence of conflict on lookup, including expiry.
A stale or damaged decision stays unavailable. Never renew by overwriting.
Client recomputes D and E, stores E in Resolution.evidence. Authenticity
of U comes from the pinned broker verifying T. A published resolution
survives later expiry. This assumes an independent audit authority with
actual delivery visibility. Without it no final proof can be produced.

### Review result

Return `Review_Outcome {out: Outcome, resolution: Resolution_Kind}` through
both layers. Zero kind None, then Verified_Effect and Verified_No_Effect.
Set only from a verified matching durable Resolution on reopen, never
from category, evidence presence or a callback alone. Render one complete
UTF-8 JSON line ≤256 bytes with exactly these keys in this order.

```json
{"intent":"12121212121212121212121212121212","phase":1,"category":"Unsent","confirmed":0,"durable":true,"resolution":"verifiedNoEffect"}
```

Intent is lowercase 32-hex. Phase and confirmed are integers 0 or 1.
Use reopened phase (0 before phase entry), confirmed 1 only for Complete,
durable true only for a verified durable result record. The following
table fixes precedence after integrity and authorization checks.

| Source | Category | resolution | Exit |
|---|---|---|---|
| Resolution | Complete | verifiedEffect | 0 |
| Resolution | Unsent | verifiedNoEffect | 0 |
| Direct Receipt | Complete | none | 0 |
| Direct Receipt | Unsent or Rejected | none | 1 |
| Unclaimed preview without consumption | Unsent | none | 1 |
| Pending or Partial without resolution | Pending or Partial | none | 4 |
| Unresolved, unavailable proof or uncertain integrity | Unknown | none | 4 |

No lookup or Resolution write for terminal records or unclaimed previews.
A pre-send failure can be durable Unsent at phase 1 (execute_darwin).
Only verifiedNoEffect with zero confirmed allows a matching fresh approval
and `--previous ID` through approval_darwin.action_claim's unique successor
slot. Preserve ordinary status and metamarketing_exit. Map review before
generic exit handling. Grammar 2, denial 3 and local/output failure 1
emit no success, with no result on denied inspection. Failed publication
or uncertain lock close stays unknown. Stdout loss cannot roll back evidence.

Keep foreground broker `--state-dir DIR --socket PATH --writer-uid UID`,
owner-provisioned broker.json, distinct pinned kernel UIDs both ways,
private state, restricted socket parent, 1–8192 byte frames and ≤1 MiB
records. Under exclusive journal lock initialize only empty state, sync
pending old/new/name/record, CAS old to pending hash, verify hash, name,
local old/new and recomputed proposal, install and sync if old, verify
actual head then CAS pending to new. Reopen only the matching transition.
A divergent head, loss between anchor and local receipt or missing durable
proof freezes further dispatch until exact recovery. Never synthesize a
receipt from head advancement alone.

## Instagram outcomes and production boundaries

Use `noko connector instagram OP --account ALIAS --grant OP --login
facebook|instagram --target-account ID` for direct family operations.
Pin graph.facebook.com or graph.instagram.com v26.0 respectively. Optional
`--api-version` accepts 26.0 or v26.0 only. R I/cli/src/lib.rs:22–104,
cli-reader and cli-writer use `--config --profile` for strict tier selection
and provider `--account` or `--account-id` where applicable. Translate to
the private bound profile and separate target. Keep native `--account-id`
as target alias. Reject both together. Retain config validate, doctor
--offline and auth login/status/logout with facebook:reader, facebook:writer,
reader, writer, webhook or oembed roles. Catalog validation alone cannot
establish usable credentials.

The 54 rows in spec/catalog.odin split into 37 reads, two verifications
and 15 mutations. Keep the per-row field defaults, exact methods, flags,
scopes and outputs from I/read/src/operations.rs:34–163, cli-reader's
response extraction, I/write/src/{authorization,schema,service,upload}
and I/webhook/src/{lib,subscription}. Use the independent inventory for names.

* Discover pages, filtered Instagram accounts, business-discovery
  (`--username`), profile, media list/get, stories, live/tagged media,
  publishing limit, comments list/get and insights account/media.
  Use `--media-id`, `--comment-id`, required `--metric` and optional
  `--period` where selected. Preserve data/paging, business_discovery
  extraction and original field lists. Positive u32 `--limit`, one
  `--cursor` or `--after` (1–4096 ASCII alphanumeric or _=-), no following
  provider links. Mention media/comment preserve nested comments-after
  and comments-limit (default 25 for cursor alone). Hashtag search
  rejects empty or # in `--query`, top/recent use `--hashtag-id`.
  Retain recently-searched, shopping eligibility, catalogs, products
  (`--catalog-id`, optional query), product tags, media children and
  appeal status (`--product-id`).
* oembed.get requires approved feature, distinct application credential
  and `--related-grant oembed.get@APP`, HTTPS `--url` without credentials,
  fragment or token keys, optional `--max-width` 320–658, `--hide-caption`
  and `--omit-script`. Messaging preserves conversations list/find
  (`--recipient-igsid`), conversation find (`--instagram-scoped-user-id`),
  nested messages list (`--conversation-id`, inner cursor and data/paging),
  get (`--message-id`), user-profile, profile, ice-breakers and persistent-menu
  gets. Keep Facebook platform=instagram and the two login-specific grants.
* R writer mutation takes kind, action, target and input except moderate
  delete, with recipient for quick-replies and template button. Native
  maps to row-specific target/resource flags, exact recipient and
  `--input FILE --read-grant FILE`. Retain moderate reply/hide/delete,
  send message/quick-replies, template button, ice-breakers/persistent-menu
  set, shopping tags/appeal. Strict JSON ≤262144 bytes, 1–5 tags with
  finite coordinates in [0,1], ≤13 quick replies, ≤3 buttons, ≤4 ice
  breakers and ≤3 menu items. Check recipient and body, private reply,
  reaction, sender action, attachment and profile rules. Require
  instagram_basic plus instagram_manage_messages and pages_manage_metadata
  on Facebook, substituting instagram_manage_comments and pages_read_engagement
  for the last two on private reply. Instagram uses instagram_business_basic
  plus instagram_business_manage_messages or instagram_business_manage_comments
  for private reply. Require the human_agent feature where applicable.
* Every mutation previews via `--plan` and repeats operands with `--apply ID
  --confirm DIGEST --yes`. Reject absent yes before protected work. If
  provided, `--issued` and `--expires` must both match the 300 s approval.
  Status supplies original identity, login, target and `--status ID` alone.
  Create a container with publish.create, retain authenticated container
  and exact session URI for resumable media. Upload requires its own
  approval and distinct `--upload-account` pinned to the upload audience
  with matching login, issuer, subject and client. Check predecessor
  intent, owner, generation, target, creation ID, session and file.
  Require exact HTTPS rupload.facebook.com path, no port, credentials,
  query, fragment, traversal, redirect or retry. Stream ≤64 KiB reads,
  OAuth upload credential, offset, file_size total, Content-Length remaining,
  ≤4 MiB reply. Keep native 4 GiB file and 16 MiB Graph reply ceilings.
  R allows seek to EOF. Native writer/execute_darwin:91,164 requires a
  nonempty remainder. At EOF inspect completed evidence via status, never
  infer completion or send an empty tail. Publish only a matching
  `{"creation_id":"456"}` and `--creation-id 456` from complete upload or
  nonresumable create. Require `--predecessor`, `--reader-account` and
  the actual prior operation as `--reader-grant` at each dependent phase.
* Verify webhooks.challenge locally with `--mode subscribe` and independent
  protected expected and presented tokens. R webhooks decode `--body-file`
  becomes `--input FILE --body-grant FILE --signature sha256=…`. Check
  HMAC on untouched ≤1 MiB before decoding. Preserve story_insights and
  unknown fields. webhooks.subscriptions lists only. Writer-only
  subscriptions.subscribe accepts repeated `--field` from comments,
  mentions, messages, messaging_postbacks, story_insights. Delete accepts
  none. Keep confirmation distinct from signature authority.

### Private Instagram host

cmd/noko/instagram_local_darwin.odin opens the store without checking its
status and leaves provider, private_login, features, challenge and prior
unset. Check auth.open and allow credentials directory creation only for
explicit parsed login. Install a stable host-owned provider context and
synchronous private_login, features, challenge and progress callbacks.
Keep ordinary predecessor reopening in host where Request is available.
Pass the parsed login mode to a dedicated local auth opener so the
existing generic host opener never creates credentials. Follow connector_instagram_darwin's
run_auth path. socialauth/account.login requires provider.verify.
lease.acquire uses it for refresh eligibility and rotation verification.
Ordinary lease uses acquire_with_summary and locked snapshot equality,
so installing a verifier alone cannot validate a preseeded store. Keep
refresh nil for this import flow. Require verified setup before use.

**Independent authority.** These are proposed private signed records,
with no new provider endpoint. The deployment owner provisions separate
Ed25519 public keys for credential inspection, features and upload audit
as `credential.pub`, `features.pub`, `progress.pub` under a fixed
`/Library/Application Support/Noko/instagram` trust directory. Require
root-owned, non-writer-writable directory chain and single-link regular
32-byte public keys, no symlinks or writable ACLs. No runtime override.
Independent operators hold the private keys outside Noko. A signed record
is the framed tuple above with the indicated domain and fields in order,
followed by a raw 64-byte Ed25519 signature over the entire tuple. Verify
the dedicated pin on every read. Reject malformed lengths, extra bytes,
zero digests, wrong key or domain, and changed directories or pins.
Private paths below are relative to the pinned app's `instagram` directory
under `~/.noko/nokoapp`. Use 0700/0600 current-owner descriptor custody
as for broker data, bounded reads with pre/post identity checks and
synced exclusive publication. No secret in policy, environment or logs.

**Login.** Mirror metamarketing_private_login and import_account for
`imports/<alias>/{policy,access,expires-at}`. Validate auth.valid_name
before traversal. Read canonical socialauth policy bytes ≤POLICY_BYTES,
raw nonempty visible access ≤secret.MAX_BYTES without trimming, and ≤32
bytes of decimal nonnegative i64 Unix expiry after trimming whitespace.
Require zero only for explicitly attested nonexpiring material, otherwise
strictly future. Decode with env.owner and ig.catalog, re-encode identically,
match selected profile and alias, check profile_audience, every right via
ig.scopes_allow including auxiliary kinds, and exact roles below.

| Profile and kind | Required inspection by credential authority |
|---|---|
| facebook:reader or facebook:writer, Bearer | Facebook Graph login, provider-verified active token, exact client, authorized target subject, actual canonical scopes and expiry |
| reader or writer, Bearer | Same checks for Instagram Graph login |
| Either writer with Instagram_Upload, Bearer | Only upload right, independently verified rupload audience and publish scopes, same underlying Graph login identity as primary |
| oembed, Application | Facebook audience, oembed.get only, verified app control and linkage to primary subject and client, empty scopes |
| webhook, Webhook_Secret | Selected Graph origin, verified app and subscription owner, empty scopes, separately provision challenge verification token and decode signing secret under distinct single-purpose aliases |

The inspector verifies those facts from authenticated provider account
records or the corresponding independent application secret registry.
Use HTTPS Graph login origin as issuer, including for upload. For oEmbed
use the linked reader issuer while keeping the application audience
Facebook. Require exact primary issuer, subject and client matches per
identity.odin and separate aliases. Retain oEmbed token inequality.
No credential probe to an unrelated audience. The inspector supplies
`imports/<alias>/attestation` (≤1024 bytes), signing
("noko.instagram.credential.v1", SHA-256(policy bytes), SHA-256(raw access),
expiry, issued, validUntil). Require positive issued ≤ now < validUntil
and validUntil no later than any finite credential expiry. The policy hash
binds origin, kind, identity, scopes, owner and limits. A signature over
unverified operator assertions is insufficient.

Scope provider.ctx to that decoded policy and signed input during login,
since Verify itself receives only Identity, kind, secret and expiry.
Check active gate, exact callback arguments, signature and constant-time
token digest equality. Fail outside this scope. Observe current state
(Ok or Absent), pass observed state/generation/login and exact Grant to
sa.login, destroy secrets and wipe scratch on every path. Keep the signed
attestation in a private create_once cache `verified/<policyHashHex>-<accessHashHex>`
before installation. Permit identical durable reuse only. An orphan grants
nothing. After every actual lease
recompute both hashes and verify that attestation and expiry against the
leased bytes and current binding before use. No token read at bind or
preview. Keep revocation, generation and dispatch fences. Require fresh
verified import on rotation. No implicit credential replacement.

**Features.** Let K be H("noko.instagram.binding.v1", login bytes,
generation, subject, policy bytes) using auth.Policy_Binding in
identity.frame_binding order. The independent capability owner verifies
the feature against provider configuration for that policy and issues
`features/<Khex>` (≤512 bytes), signing ("noko.instagram.features.v1",
K, oembed, human_agent, owned_messaging_media, issued, expires). Each
flag is integer 0 or 1. Only grant on current primary snapshot with
positive issued ≤ now < expires and applicable role/right. Missing or
invalid gives all false. Copy the required signed feature digest into
the request and compare at authorization before send and publication.
For feature-dependent approvals commit the digest in a versioned operand
extension. Revocation, changed snapshot or missing feature denies use.

**Challenge.** Only standalone webhooks.challenge with subscribe may
read a caller-supplied private anonymous pipe on FD 3. Require pipe type,
read end, close-on-exec, deadline/cancellation-aware bounded read to EOF,
one strict JSON object ≤131072 bytes, no duplicate or extra members.
Exact string keys are `account`, `login`, `targetAccount`, `mode`,
`challenge`, `presentedToken`. Match alias, Graph login, target and
subscribe to the current binding and invocation. Accept nonempty UTF-8
challenge ≤4096 bytes and visible presented token 1–16384 bytes. The
pipe conveys untrusted presented input once per invocation. Only the
current webhook lease supplies expected bytes. Return owned Secret and
host-backed challenge through verify, close pipe, wipe decoded input and
destroy Secret. Require webhook_challenge constant-time match and current
publication authorization before emitting only the challenge. Never use
the decode secret, argv, saved input or stored expected value as input
to the presented side.

### Upload continuation

host.prepare pins before lease. host.reopen_prior verifies complete create
at offset zero or complete predecessor for publish. Keep those paths and
their exact original alias/status grants. The peer's offset-proof bypass
is fixture-only. soceffects.Record stores neither session nor File_Ref,
and writer.match only acknowledges the full end on success. Preserve
both formats. Add the following private local evidence path.

1. For each upload, after issue before returning approval, persist
   `upload-v1-<intentHex>` with create_once in the effects directory.
   M is the framed tuple ("noko.instagram.upload.v1", intent, plan digest,
   phase wire digest, owner, primary generation digest, combined generation
   digest, primary K, auxiliary K, writer alias, upload alias, login text,
   target, container, exact validated session URI, predecessor intent,
   start offset, file.path, file.length, file.digest, file.identity).
   Append raw HMAC-SHA256 over M using signing-v1.key. Cap at 32 KiB.
   Compare to pinned file and rebuilt plan on apply before consumption.
   Under submission_lock after durable claim before wire entry, require
   the same metadata and create_once `upload-claim-v1-<intentHex>` with
   framed ("noko.instagram.upload-claim.v1", SHA-256(M), encoded A) and
   the same MAC convention. Use family 4, operation 41 and ordinal 1.
   Implement this and Meta export via a narrow synchronous post-claim
   hook receiving immutable Attempt, no transport or secret. Fail closed
   on incomplete publication. No metadata reconstruction from argv after
   loss. Old completed receipts remain readable.
2. The independent upload auditor privately receives the claim projection
   and M for correlation. Require authenticated service delivery evidence
   of the exact contiguous prefix, final cessation of that attempt with
   no outstanding tail, and exclusive session custody through expiry.
   Sign once per claim only after verifying the original wire and file
   against that audit. Publish `progress/<D>` (≤1024 bytes) containing
   signed ("noko.instagram.progress.v1", D, SHA-256(M), acknowledged,
   "settledPrefix", auditDigest, issued, expires). D = H(A), auditDigest
   is SHA-256 of the independent private delivery record retained by the
   auditor. Require positive issued ≤ now < expires and lifetime ≤300 s
   for new action. Never infer prefix from read count, local length,
   requested offset or HTTP loss. Missing independent inspection means
   no continuation. This defines a local proof input, no Graph extension.
3. Keep the existing Prior signature for the separate injected peer.
   Production leaves that override nil and uses reopen_prior for complete
   predecessors. Add a production `Environment.progress`
   callback for Upload after Upload, receiving immutable command, pinned
   File_Ref, primary and auxiliary K, access, primary generation, verified
   Attempt, claim correlation and caller arena, returning
   (writer.Predecessor, proof digest, SHA-256(M), ok). Route this case explicitly in prepare before ordinary Prior when
   composed locally. Never fall through on failure. Factor reopen_prior's
   exact reader-account, prior grant `upload`, root, target, snapshot and
   identity checks into both branches. Rebind both current accounts.
   Add a shared locked inspection entry for Instagram Upload that verifies
   preview, consumption, action, phase claim, parent, launch and wire and
   permits only absent or valid Unknown receipt and absent Resolution.
   Reject tampering even if reopen reports Unknown. Compare both MACs,
   all M coordinates including original combined generation, correlation
   and signed proof. Use the caller arena for returned session and path borrows
   through execute. This path needs neither transport nor a lease.
4. Require old start < acknowledged = requested offset < pinned length.
   Return prior intent, owner, primary generation, .Upload, container,
   session, full File_Ref, acknowledged and resumable=true, complete=true
   **only for the settled prefix** to writer.predecessor_valid. Never
   expose it to Publish or turn the lost receipt into Complete. Require
   durable full upload receipt for publish after upload. At EOF use
   status only. Preserve Unknown if full delivery lacks such evidence.
5. For this branch commit SHA-256(signed proof including signature) and
   SHA-256(M) with the old operand digest under H domain
   `noko.instagram.tail-operands.v1` (old digest first, then proof digest, metadata digest).
   Keep the same resource. Offset zero retains its original action.
   For a proven tail only, set action to H("noko.instagram.tail.v1",
   original action, prior intent). Leave plan.previous zero. Thus all
   competing tails of one attempt share one exclusive action_leaf,
   independent of offset or new approval. Preserve action_claim and
   Meta's verified-no-effect rule. Retain the first verified signed proof
   with create_once at `settled/<D>` during apply before consumption,
   accepting only byte-identical reuse. Under the prior submission lock
   recheck proof and chain before admitting the tail, release before
   acquiring the new submission lock. Recheck immutable evidence and
   current authority at claim, before send and publication. A successor
   can itself advance only with its own settled proof and fresh approval.
   On consumed identity-only workflow recovery use the sealed proof and
   original metadata for comparison only, never dispatch on expired proof.
   No alternate upload alias, fresh zero-offset preview or conflicting
   progress may reopen the first action.

## Work boundaries and ownership

Parallel components after interface review, each with its own test files.

| Owner | Exclusive work and handoff |
|---|---|
| Meta vocabulary and CLI | spec, aliases, family registry, cli_darwin, connector_metamarketing_darwin and guide. Deliver strict Plan_Review and call review_plan. Keep existing command modes and old ID ordering. |
| Meta recovery | Family plan association, host, broker, journal and reconciliation. Implement Proof_Source against actual broker custody and verify the association under the shared lock. Supply broker restart and substitution fixtures. |
| Shared effects | Sole owner of soceffects changes. Expose immutable Attempt and Decision and the narrow locked adjudication API. Retain existing GET API, record layout, retry slot, all other family behavior and test every importer. |
| Instagram host | Private local composition, identity, challenge, feature and progress adapters behind Environment. Keep spec IDs and writer validation. Supply direct CLI journeys independent of peer-driver shortcuts. |
| Saved integration | Sole editor of flowplan, runhost and saved adapters. Add the precise Instagram read key mapping and Meta exclusion. Test all selectors and forged unions. |
| Independent acceptance | Maintain separately authored expected names, aliases, requests, results and failure cases. Submit fixture adjudications above for separate approval. No scheduler, validation-tool or generated-gate edits. |

Join once at the shipping CLI. Pure spec, registry, guides and compiler
stay free of transport and credential handles. Readers import no mutation
executor. Keep existing socialauth, intentstore, soceffects and transport
owners. Borrow argv only through synchronous dispatch and literal spans
only from the owning compiled plan. Keep effects, pinned files, callback
contexts and leases stable through the final call. Check every allocation,
reserve before moving ownership, publish once after complete validation,
return zero owners on failure. Destroy bindings, leases and responses,
wipe tokens and keys, close all descriptors and locks, report failed sync
or close before returning, then destroy the arena. Reject short transfers,
retry EINTR as applicable, check widths before arithmetic. Cancel at every
boundary and join any worker before releasing storage. No secret, body,
session credential or raw proof in diagnostics.

Retain registered noko-plan-2 single ordinary native step, literal operands,
exact snapshot and step preview with no overrides, file path/length/SHA-256,
launch authorization and exact `--connector-grant FAMILY.OP@ALIAS` plus
connector-prefixed secondary rights and confirmations. Verify version,
account, source, step, store, serial, policy and launch seal. Resume with
original rights, consumed approval for identity only and no redispatch.
Only a committed host result can recover host success. A family resolution
cannot fill missing workflow publication.

## Offline acceptance instructions for the coordinator

Use the ordinary shipping parser and host, private fixture roots, synthetic
identities and pinned loopback peers only. Example argv below are prospective.
Use actual returned IDs, digests and private files in positive cases.

```sh
noko connector meta-marketing ads campaigns delete --account fd --grant ads.campaign.delete --id 123 --plan
noko connector meta-marketing graph.post --account fw --grant graph.post --target-account act_123 --path act_123/campaigns --body '{"status":"PAUSED"}' --plan-out p.json --create-grant p.json
noko connector meta-marketing plan.apply --account fw --grant plan.apply --target-account act_123 --api-version v25.0 --input p.json --read-grant p.json --plan
noko connector meta-marketing plan.reconcile --account fw --grant plan.reconcile --related-grant plan.apply@fw --target-account act_123 --api-version v25.0 --input p.json --read-grant p.json --intent 12121212121212121212121212121212 --reader-account fr --reader-grant graph.get
noko connector instagram media.list --account ir --grant media.list --login instagram --account-id 123 --limit 2
noko connector instagram upload --account iw --grant upload --login facebook --target-account 123 --input video --read-grant video --creation-id 456 --uri https://rupload.facebook.com/ig-api-upload/v26.0/456 --offset 0 --predecessor 12121212121212121212121212121212 --upload-account up --reader-account iw --reader-grant publish.create --plan
```

1. Exercise every row and alias through exact help and argv. Compare
   registry, operator, guide and independent sets. Missing, duplicated,
   empty, foreign, wildcard or surplus flags, mixed modes and bad grants
   fail before protected reads. In each delete case preview sends zero,
   wrong echo sends zero, correct repeat sends exactly one DELETE to the
   versioned path with empty body. Replay and status add zero. Substitute
   any of the other four grants, writer alias or saved selector and deny.
2. For meta_head_restart exercise two collect pages and totals, wrong next
   origin, query injection, duplicate keys, transient 503 then success,
   ceilings and one over. Compare independent schema-5 bytes and exclusive
   creation, age 900/901 and future, changed plan/file and wrong UID.
   Apply once to /v25.0/act_123/campaigns with exactly the PAUSED body.
   Lose the reply, restart after each pending sync, CAS, record install,
   claim, send, receipt and resolution boundary. Require one POST total.
   Inspect after approval and file age expiry. Test no audit, pending,
   unavailable, bare verdict, forged or wrong claim, stale head, revoked
   reader, missing separate grant and same account. Require no resolution.
   Independently provision verified effect and no-effect for separate
   real fixture attempts via broker custody. Reopen twice with identical
   durable results and zero sends. Race two adjudications and two fresh
   approvals. Only one linked successor after verified no-effect may
   dispatch. Keep the existing typed-delete synthetic GET proof cases
   including wrong intent and unlinked retry denial.
3. For ig_publish_hook and instagram_subscription_publish start from
   explicit private login. Read profile and media on both origins, compare
   nested message paging, deny missing scopes/features and reused oEmbed
   token. Exercise create → upload → publish with container 456. For
   abcdefgh expect offset 0, size 8 and all bytes. In a separate proven
   prefix case at 3 expect defgh, size 8 and length 5. Deny missing proof,
   file/inode, session, container, alias, login, recipient or predecessor
   swaps, EOF and beyond. Check 65536/65537 boundaries. Drop publish
   reply, reopen Unknown and count one publish. Independently require
   clean completion. Verify subscribe challenge and raw signature then
   alter one byte. Deny reader changes and missing yes. Assert one writer
   POST to /v26.0/123/subscribed_apps with
   `subscribed_fields=comments%2Cstory_insights` and separately approved
   deletion. Never infer challenge success from decode.
4. Register, show, byte-export, launch and terminal-resume both reads and
   each saved effect class in separate snapshots. Include wrong-arm,
   unused, duplicate, cross-account, wrong-version, changed head, lost
   host publication and grant substitution controls. Repeat in a fresh
   process. Inject allocation failures at every acquisition, symlink and
   directory replacement, short output, cancellation and failed close.
   Check bounded output, unchanged denied state, preserved confirmed prefix,
   zero late publication, no leaked handles and no second uncertain send.

### Additional private controls for the four review findings

Use a fresh coordinator-owned private run directory, resolve the build
root before changing HOME and point temporary variables there. Use only
synthetic keys and data. Keep signing fixtures separate from the consumer.
For ordinary single-UID package checks, pass already-open test descriptors
to the same record codecs and policy validators. In a test-only composition
supply a private trust directory with a synthetic expected owner, fixed
clock and pinned loopback transport. Exercise production local callbacks
through the parser. No test switch, key override or synthetic Prior in the
shipping CLI. Keep a separate actual UID and deployment-pin integration
gate on an isolated provisioned host. Missing identities leave it open.

* Independently frame A from fixture claim bytes, including zero launch
  and a saved nonzero launch. Compare D at export, installer and lookup.
  Change each field, endian order and length separately. With distinct
  broker and writer fixture users exercise the foreground listener and
  owner installer. Verify pending before install, unavailable with bad
  audit, expired decision or conflict, and both final statuses on separate
  claims. Reject wrong UID, wrong key, writer install, corrupt signature,
  swapped audit, wrong echo, extra members and 0/8193-byte frames.
  Inspect .head before and after pure lookup. Kill at each publication
  cut and require exact recovery or uncertainty.
* Use tests/socialnative/metamarketing/driver/main.odin's target set including literal empty and
  act_123/campaigns. Remove each required binding separately, substitute
  only act_123, act_1234/campaigns, a sibling edge or a changed coordinate,
  then revoke each account between lookup and publication. Count zero
  sends. Force exchange refusal before transport entry to obtain durable
  Receipt Unsent. Compare all six result fields and exits against a
  never-consumed preview, direct success, rejection, lost reply and both
  matching Resolutions. Reopen twice and count decision lookups, anchors,
  resolution files and successor sends. Require zero new decisions for
  direct terminal records and no retry from either ordinary Unsent.
* Exercise `auth login --role writer --account iw` and corresponding
  imports for each table row from an empty credentials directory.
  Tamper policy, token, expiry, inspector key, audience, role and scope
  one at a time. Verify no install on failure and no use of unattested
  leased bytes. Swap feature K across re-login and revoke during dispatch.
  Feed FD 3 from a bounded fixture writer, close and join it on every path.
  Cover mismatched account, wrong token, duplicate fields, size limits,
  truncated input, absent pipe and timeout. Check stdout and diagnostics
  for synthetic secret sentinels.
* Keep the existing offset-proof control. Add an independent interrupted
  upload where the peer durably retains abc, closes without a response and
  freezes that session. Have the audit fixture sign from its observed
  prefix and the exported claim. Restart before preview and apply with
  the interrupted upload intent and reader grant upload. Require zero
  lease and HTTP calls during preview. Remove or alter each sidecar,
  break its MAC or signature, vary generation, offset, audit lifetime and
  auxiliary K, and race two approved tails. Only one defgh may enter
  transport. Interrupt that tail again and require a new proof before
  advancing. A prefix alone never permits publish. Check old status,
  full receipt and consumed saved recovery after proof expiry.

## Proof scope and evidence

R formal/NokoSpec/Plugins/Social/MetaJournal.lean:99–161 states terminal
success, no_double_apply and unknown_exits_only_via_verified_reconcile.
MetaPolicy.lean covers peer identity, frames, plan validity, typed echoes,
cursor and budget. Instagram.lean covers cursor, challenge, signature,
scopes, JSON, paging, duplicate options and upload restrictions. Treat
these as obligations. Native connectors/host/model.qnt's atMostOnce is
per step and host/proofs/Admission.lean covers admission, expiry, generation
and ceilings. Neither establishes broker audit provenance or upload progress.

Spelling and grammar need ordinary tests. Before changing recovery, model
two competing claimants, a separate adjudicator, revoked authority, pending
CAS, crash/reopen, contradictory proof and retry. Require one send per
claim, terminal success, unchanged unknown without exact proof, zero sends
during resolution and one successor only after verified no-effect. Model
progress similarly with immutable session/file and monotone confirmed
prefix. Include the durable sidecars, post-claim hook, evidence expiry,
independent signing authority and action slot in the transition model.
Require resolution implies matching settled audit or the existing verified
GET proof, direct receipts never mint adjudication, and continuation
implies one settled predecessor with no outstanding tail. Model distinct
approvals racing for that same predecessor. For new range calculations
prove offset ≤ length and checked
remaining + offset = length, and preserve existing bounds. Require negative
controls removing claim match, peer check or predecessor binding and
production replay at the same crash cuts. Preserve all existing models,
proofs, mutations and replays.

Coordinator retains tests/native_completion/social/{shared,instagram,metamarketing}.sh,
frozen discovery, socialnative unit, workflow and peer probes, connector
base, auth, service, catalog, operator, CLI and parity gates, affected
package and importer checks, dependency isolation, safety, sanitizers,
check modes and final integration. Record exact revision, inputs, tool
pins, final exit and complete foreground log path per check. Keep formal
evidence separate from current consumer replay and offline evidence separate
from live operation. No verification ran for this design. All implementation,
fixture approval, trust review and acceptance evidence remain outstanding.
