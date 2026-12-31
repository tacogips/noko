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
   Plan_Review, Proof_Source, []u8, mem.Allocator) -> (int, effects.Outcome)`.
   Require current `plan.reconcile` and separate `plan.apply@fw` rights
   on the same writer, exact authorized inspection root and target,
   matching read-grant, and independently bound `graph.get@fr` on the
   target with same issuer, subject and client. Use need/bind_account,
   check credentials, generation, app identity, deadline and revocation
   at inspection and publication. Do not lease a writer token. Preserve
   the independent reader requirement for remote verification. Any
   provider read uses only its reader lease, one pinned bounded GET under
   its own exact target policy. The local adjudication path needs no GET.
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
4. Use explicit independent operator adjudication allowed by socialnative:42.
   Proposed production source for review is a read-only lookup by claim
   digest through the distinct-owner trusted-head broker. No changes to
   existing head or CAS messages. Define a separate bounded lookup request
   and response under the same peer checks. Only the independent adjudicator
   may provision an immutable decision in the broker's private state,
   outside the head namespace, based on an authenticated delivery audit
   tying the physical attempt to a provider receipt or definitive non-delivery.
   Require an explicit owner-installed adjudicator identity and operation
   policy, private evidence reference and audit digest. Reject writer-owned
   files, free-form verdicts, missing provenance, conflicts or stale audit.
   No writer socket operation can install or amend decisions. Document and
   test provisioning and lookup end to end before advertising this row.
   If the independent authority or exact audit is unavailable, retain unknown.
   This is a proposed trust extension needing review, not an existing Graph
   feature. Do not use fixture_proof in production.
5. In soceffects keep Record private. Add a synchronous read-only
   `Proof_Source.lookup(ctx, Attempt) -> Decision` callback contract.
   Attempt is a value copied under submission_lock from verified records,
   with family, operation, owner, original generation, intent, phase,
   launch, native plan, wire and claim tag. Bind the Meta association and
   broker namespace to that entire tuple with versioned length framing.
   Decision has zero Invalid, Pending, Unavailable, Effect or No_Effect,
   matching attempt digest and nonzero authenticated evidence digest for
   either final result. Use a dedicated locked adjudication entry for
   Meta Plan_Apply phase 1 only. Preserve the GET matcher's correlation
   requirement unchanged. Empty resource correlation is admissible here
   only with the complete independent claim proof. Reuse reopen, current
   authorization, parent/launch/wire checks, anchor and exclusive durable
   Resolution publication. No callback receives a mutable record, send
   capability or writer credential.
6. Under the lock recover broker pending state first. Require a verified
   consumed action and claim, unresolved Unknown and intact evidence.
   Reopen terminal resolution idempotently. Unclaimed Unsent is never
   verifiedNoEffect. Pending/unavailable or mismatched proof cannot resolve.
   Return a bounded result with original intent, phase, category, confirmed
   count, durability and resolution kind. Exit 0 for durable verifiedEffect
   (Complete) or verifiedNoEffect (resolved Unsent), 4 for uncertainty,
   3 for denial, 2 for grammar, 1 for local/output failure. Distinguish
   resolved Unsent explicitly before mapping, since metamarketing_exit
   normally returns 1 for Unsent. Preserve ordinary status semantics.
   Reconciliation sends zero POST/DELETE and never auto-retries. Only
   verified no-effect with zero confirmed prefix permits one new matching
   action using `--previous ID`, fresh valid plan, rights and approval.
   Preserve approval_darwin's unique successor slot across competing previews.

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

**Actual gaps.** cmd/noko/instagram_local_darwin.odin:66–89 supplies store,
effects and read_file. It leaves host.Environment.private_login, features,
challenge and prior unset. Existing credentials and host/predecessor_darwin's
local reopen_prior are usable substrates. The latter requires the original
writer alias, handles offset zero from create and complete predecessors for
publish. The peer's offset-proof bypasses that missing production progress
source. An injected callback, valid catalog or success on an already seeded
store cannot close provisioning, challenge, feature or resume outcomes.

Compose the existing synchronous Environment interfaces in the private host.
Use socialauth.Private_Login with role-specific, explicitly provisioned
private material, verified audience, identity, scopes, expiry and policy
before installation. Bind features to the current binding snapshot and
invalidate them on refresh or revoke. Obtain challenge and presented token
from a separate bounded private request channel tied to that account and
invocation. Never reuse the expected secret as the presented value. Keep
challenge outside saved steps. For Prior preserve local reopening and add
authenticated progress inspection for an exact prior upload under current
status rights. Return writer.Predecessor only for a confirmed prefix bound
to the same immutable file reference, session, container, owner, generation,
intent and phase. Refuse an ambiguous tail without proof of where delivery
stopped. Require fresh approval for the remaining range. No invented offset
from local reads, file length or a caller's assertion. Provisioning, progress
and feature trust sources require independent review and positive production
composition tests. Until supplied, those journeys remain open.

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
prefix. For new range calculations prove offset ≤ length and checked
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
