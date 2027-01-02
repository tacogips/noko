# Native social discovery contract repair

Design for review against `9c97925d434edb16dbeb4b85e1d07d9944b7a340`.
Only the two reported failures are observations. The rest is source analysis.
No binary, generated output, model or test was run for this design.

## Decision

Keep **499** canonical operations and **52** schema-only refusals. Move
`thread.oauth-exchange` from the consumer's exclusions into explicit positive
coverage. Require `instagram.upload` and explicitly deny `instagram.publish.upload`.
Neither finding calls for changing a dispatcher. Repair the independent
expectations together with the input and help discrepancies below. The only
product text repair identified here is an invalid X example. No new selector,
operation, permission, saved arm, import or state transition is needed.

[Discovery](../connectors/social-native-discovery.md) and
[socialnative rules 2–5](socialnative.md) distinguish four inputs. A selector
can choose a row. Only its canonical name OP contributes a discovery ID
`noko.connector.F.OP`, a default grant OP and, where supported, a saved v1
`F.OP` with launch right `F.OP@ACCOUNT`. Secondary rights and the explicit X
validation mode below must be checked separately. Discovery never implies
saved eligibility. Failure to distinguish these inputs both hides real
operations and risks treating aliases as authority.

In `odin/connectors/registry`, compare each `family_*.odin` executable projection
with its spec, then with the independently authored executable and schemaOnly
arrays in [inventory.json](../../tests/native_completion/social/inventory.json).
`social.odin` validates parallel rows and fixes family order.
`odin/operator/social_routes.odin` uses exact ID equality and returns the same
entry by relative index. `odin/cmd/noko/connector_social_darwin.odin` streams
those rows via the operator renderer, while routing additional command words
separately. The comparison below uses the source of those generated blocks.
Do not derive an expected inventory from them.

## Eight-family comparison

R is `a5e62e1aa6e2420f1a24de437dcba95ebf516340`. Rust paths below are
relative to R's `crates/plugins/F`. See the
[inventory source map](../../tests/native_completion/social/inventory-sources.md)
for the companion binaries and builders. Family fixtures below are relative
to `tests/socialnative`. Counts are executable / refused. Require exact
membership independently of counts. Only Meta differs between the current
inventory and the projected public names.

| Family | Count | Evidence and disposition |
|---|---:|---|
| google-analytics | 251 / 45 | R read catalogs, write capabilities and admin metadata, [appendix](socialnative.md#analytics-field-inventory), `analytics_roots.json` and `googleanalytics/googleanalytics_probe.py`. Keep the acronym-aware lower snake conversion and supported filter over 296 rows. 119 reads, 67 writes and 65 admin rows execute. Refuse 19 GA Admin and 24 GTM writes plus both BatchGet binding queries. Preserve unsupported-before-arguments for gaCreateProperty. |
| google-marketing | 42 / 2 | R `read/src/requests.rs` AdsAgency, write, remove and admin builders and `core/src/catalog.rs`, [guide](googlemarketing.md), `googlemarketing/{cli_probe,probe}.py`. Preserve independent validate routes, manager lookup and local `admob.adunits.create-native.plan`. Keep planned `adsense.ad-units` and excluded `trends.api` out of operations. |
| instagram | 54 / 0 | R reader operations, writer and webhook sources, [guide](../commands/noko-connector-instagram.md), `instagram/{probe,cli_probe}.py`. Keep `webhooks.challenge`, canonical `messaging.messages.get` and all existing longest-word selectors. Only the shared required subset misnames upload. |
| meta-marketing | 30 / 0 | R reader, deleter, catalog and brokered writer, [guide](metamarketing.md), `metamarketing/{probe,cli_probe,broker_probe}.py`. Preserve 13 reads, nine plan projections, graph.post, plan.apply, five deletes and plan.reconcile. The source map's statement that the family tuple omits reconciliation is stale. |
| thread | 37 / 0 | R read/write command tables and reader locals, [guide](thread-native.md), `thread/{thread_cli,thread_probe}.py` and `thread/spec/thread_test.odin`. Preserve 20 reads, 12 writer commands and five local/authorization/webhook commands. Credential operations are distinct from account management. |
| tiktok-business | 9 / 0 | R `read/src/lib.rs` resolver and `write/src/lib.rs` status allowlist, [guide](../connectors/tiktokbusiness.md), `tiktokbusiness/probe.py` and saved tests. Keep the entire independent TIKTOK set, six reads and three MANUAL status operations. Word selectors cannot replace dotted grants. |
| x | 65 / 5 | R `read/src/graphql_read.rs`, `write/src/runtime.rs` and reader collect/digest/stream dispatch, [completion design](xcompletion.md), `x/{cli_probe,journeys,writer_vectors}.py`. Current `spec/operands.odin` admits IDs 1–4, 10 and 16–75. Keep four read roots, 57 writes, collect, digest and both streams. Earlier 32-row coverage notes describe an older tree. Refuse lists.get, lists.members, lists.posts, articles.get and users.get. Five digest actions and policy-only rights remain outside command discovery. |
| youtube | 11 / 0 | R `cli/src/lib.rs`, reader collect and writer dispatch, [guide](youtube.md), `youtube/{probe.py,youtube_darwin.odin}`. Retain subscriptions, videos, channels, playlist-items, captions, collect and all five writers including insert and delete. Historical list selects subscriptions only with the subscriptions grant. |

## The two reported failures

**Threads.** In `consumer/consumer.odin:92` the exact ID
`noko.connector.thread.oauth-exchange` really is found. R
`write/src/lib.rs:18,33,115–138` dispatches that writer request with a pinned
redirect and 43–128 byte verifier. Native `thread/spec/thread.odin` marks it
Writer/Private, and `registry/family_thread.odin` projects it. Require one
matching lookup and rendered block, label and exact grant `oauth-exchange`,
profile read/write and network effects, Report result, writer role, client ID
and redirect URI. Require the same row in the CLI list and single help and
keep token-long-lived, token-refresh and app-token individually discoverable.
Keep code, verifier, client secret and app-account on the protected channel.
With synthetic private inputs require one pinned POST to
`graph.threads.com/oauth/access_token` and private storage only. Reject
redirect mismatch, verifier lengths 42 and 129 and a wrong application
binding with zero requests. Preserve valid lengths 43 and 128.
Reject missing/wrong grants and secret flags before I/O. Require saved
registration of the private exchange to fail even with the public operands.
Keep the exact qualified ID absent from root and legacy service lookup.

Replace its old social-negative slot with `noko.connector.thread.auth.login`
and add `noko.connector.thread.oauth_exchange` and
`noko.connector.thread.oauth-exchange `. Preserve all other inputs verbatim,
including X auth, case, root and whitespace variants, TikTok words, all three
Analytics controls and the unrelated service IDs. Each must return false and
zero Entry, false and empty render with a full 8192-byte block buffer as well
as the original 256 bytes. A long valid block failing to fit cannot prove
absence. Retain exact-fit and one-byte-short controls on positives. Consume
borrowed blocks before reusing storage. Keep both named consumer tests.

**Instagram.** R `cli-writer/src/lib.rs:67–101,158–175` consumes
`upload URI PATH OFFSET`, between two separate publish selectors.
`write/src/upload.rs`, native `instagram/spec/catalog.odin` IDs 40–42,
the guide, family probes, inventory and runhost saved tests agree. In
`discovery.py` replace exactly `publish.upload` in REQUIRED with `upload`
(the missing-set assertion at line 151 is correct). Require create, upload
and publish independently as `publish.create`, `upload`, `publish.publish`
with three grants and predecessor-bound approvals. Preserve sealed file,
container, URI, offset, same-login upload account and receipt checks.
Require `instagram.upload` saved success with the family fixture. Reject
`publish.upload` and `publish upload` as selectors, discovery IDs, grants
on otherwise valid upload arguments and saved suffixes. Use exit 2 for
bad CLI forms and 1 with no catalog entry for bad registrations. Retain
all other REQUIRED entries. No Instagram inventory edit.

## Remaining conflicts requiring explicit adjudication

### Meta deletion and help

The mechanical dotted-word rule and the frozen inventory conflict with the
actual historical rights. R `cli-deleter/src/lib.rs:30–51,76–104` maps words
to IDs from `catalog/src/lib.rs:152–185`. Follow those IDs minus `meta.`,
as in [metacompletion](metacompletion.md), current spec, policy, saved tests
and family tuple. Preserve the existing selectors in `spec/aliases.odin`.

| Words | Existing dotted selector only | Sole canonical suffix and grant |
|---|---|---|
| ads campaigns delete | ads.campaigns.delete | ads.campaign.delete |
| ads ad-sets delete | ads.ad-sets.delete | ads.adset.delete |
| ads ads delete | ads.ads.delete | ads.ad.delete |
| ads ad-creatives delete | ads.ad-creatives.delete | ads.adcreative.delete |
| graph delete | graph.delete | generic.delete |

Propose exactly those five one-for-one substitutions in both Meta REQUIRED
and the sorted Meta executable array. Keep all ten generated plural list/get
read names, graph.get, graph.collect and ads.insights.read. Add plan.reconcile
to REQUIRED. Preserve `HISTORICAL_OPERATIONS` in order and its separate prefix
check, with plan.reconcile exactly 30th. Require correlated broker evidence,
plan.apply related authority and independent graph.get reader for reconciliation,
no submission, caller verdict or standalone upload. Keep the family proof,
restart and deletion tests independent of discovery.

There is a second literal contradiction. `metamarketing/cli_probe.py:102`
expects 2 for exact alias help, whereas the guide, host test
`connector_metamarketing_darwin_test.odin` and `metamarketing_alias_help`
support it. Choose success with byte-identical canonical output for each
word and dotted selector above and `plan reconcile` with `--help --operation`.
Require exactly one canonical ID and grant, no alias ID. Preserve the negative
purpose with explicit alias lookup/render absence, no list/catalog alias,
malformed or surplus help → 2, and refusal of alias grants, final-word grants,
typed/generic substitutions and alias saved IDs. Exercise each existing
delete selector with the canonical grant and valid preview operands through
account refusal (1 or 3), plus the authorized synthetic family path. For
plan reconcile use the separate REVIEW arguments with no --plan. Reject
--plan, --apply, --status, --snapshot and supplied proof or verdict at 2. No alternate
grant, policy key, seal or permissive normalization.

### X rule examples

`operator/render.odin` emits both examples. The common per-example assertion
requires OP for every grant. R's updateStreamRules has a dry-run mode.
Native `registry/family_x.odin`, `x/spec/rights.odin` and `x/journeys.py`
require a separate validation right. Keep one row `update_stream_rules`,
one canonical grant field and exactly two ordered examples for it. Require
the first live preview to use `--grant update_stream_rules --select rules`
with `--plan` and no dryRun. Require the second to use `--grant rules.validate`,
`--select summary`, boolean dryRun true and no approval. Its current raw
literal at family_x.odin:139 fails to escape the quotes inside addJSON.
The family owner should emit this exact shell argument pair.

```sh
--arguments '{"addJSON":"[{\"value\":\"synthetic\"}]","dryRun":true}'
```

After shell splitting decode the outer object and nested string independently,
reject duplicate keys and require exactly the synthetic rule. Check the full
positive through the real parser and synthetic peer before relying on grant
removal. Reject malformed original JSON, swapped grants, validation on absent
or false dryRun, approval on validation and a standalone rules.validate row.
Key the expected mode by the independent example position and payload.
Require one exact primary grant on every example, removal → 2 for each,
including both digest examples with primary digest and respective related
rights digest.no-digest-output@xr and digest.read-state@xr. Never skip second
examples or accept a choice of grants.

## Direct and saved input audit

Keep all eight READS in order. With `--account A --grant OP` the following
are the direct tails and exact v1 operands checked against the family parsers
and `odin/flowplan/native_<family>.odin`. Keep empty-home account refusal
(1 or 3), distinct from usage (2), with the more specific controls below.

| Family, OP, A | Direct tail | Saved operands |
|---|---|---|
| google-analytics ga_account ar | `--name accounts/1 --select displayName` | `{"name":"accounts/1","select":"displayName"}` |
| google-marketing google-ads.agency-search mr | `--customer-id 123` | `{"customerId":"123"}` |
| instagram media.list ir | `--account-id 123 --limit 2 --login instagram` | `{"accountId":"123","limit":2,"login":"instagram"}` |
| meta-marketing ads.campaigns.list fr | `--id 123` | `{"id":"123"}` |
| thread me tr | `--fields id,username` | `{"fields":"id,username"}` |
| tiktok-business campaigns.list br | `--advertiser-id 123 --ids 456` | `{"advertiserId":"123","ids":["456"]}` |
| x account_me xr | `--select id` | `{"select":"id"}` |
| youtube videos yr | `--part snippet --id firstvideo1` | `{"part":"snippet","id":"firstvideo1"}` |

* Instagram's old proposed example lacks the audience. R reader profile
  fallback to Facebook cannot choose the native login. Keep the original
  CLI input as a missing-login 2 and original saved object as failed registration.
  Require separate successful round trips for accountId, account-id and
  target-account with explicit login, as in `native_meta_instagram_saved_test.odin`.
  Reject missing login with each key, each equal or conflicting pair, escaped
  duplicates, numeric IDs and accountId outside media.list. Refuse simultaneous
  CLI account-id and target-account. Repeat every bad-grant test on valid inputs.
* Marketing's original invocation reaches missing developer authority (3),
  as `googlemarketing/cli_probe.py` requires. Keep it and additionally supply
  `--related-grant google-ads.agency-search@reader-dev` to reach the private
  store. Keep related authority out of operands. No paid or developer default.
* The final local Threads call lacks both mandatory flags. R
  `core/src/local.rs:81–94` fixes encoding and order. Native `spec/cli.odin:77`
  requires an alias and exact right even locally. Add `--account tr --grant
  intent-post` to the unchanged tag, text and reply-control arguments. Require
  exit 0, empty stderr and exactly
  `https://www.threads.com/intent/post?text=two+words+%2B+one&tag=fixture&reply_control=mentioned_only`
  followed by one LF. Keep the old bare call and each missing flag separately,
  wrong and duplicate grants as 2. Preserve empty HOME, no browser, network or
  credential access, broken-output and saved intent tests.

## Acceptance and evidence custody

Keep `tests/native_completion/social/shared.sh` consumer-units and
frozen-discovery mandatory. `frozen.py` imports the shared assertions. Its
five SHA-checked responses at `105cbf6375cb5d95984d3375bf573dd811905d43`
cover root help, connector list and Wrike, Resend and Google Document OCR
listings, four shared with services/8d5ef35f.json. Consume each once with
nothing pending. None determines a new social spelling. Keep byte equality,
181 root and 36 legacy unique IDs, disjoint social indices 217–715, invalid
indices, registry validation, no Launches, all guide/skill checks, seven
labels, single-block concatenation, malformed help, closed pipe exit 1,
no canary echo, diagnostics and isolation. Keep exact inventory equality
alongside REQUIRED, Analytics and TikTok independent assertions. Reject every
schema-only name via lookup, help and invocation even with its own grant.
An equal-count substitution, duplicate, missing row or extra alias must fail.

For all eight reads plus the unchanged TikTok campaigns.status.update at bw
(advertiserId "123", resourceId "456", resourceFamily MANUAL, status DISABLE)
keep snapshot registration, show and byte-exact export, foreign operands,
version 2, duplicate version, unused node, missing and cross-family launch
rights, failed show after rejection and no private state leakage. Keep
TikTok preview without grant and with ENABLE override at 2, exact preview
at account refusal, plus the independent single-submit and resume controls.
Keep every original parser refusal including duplicate account, wrong service
grant, extra URL and mixed help. No change to bounds, proofs or family gates.

The fixture owner must independently review the five Meta replacements and
source-map corrections. The current inventory SHA-256 in `matrix.json` is
`9096ffc146fb570e2879ec7e4be1b74b0f9b86feed9e2a29a37f787450d5e482`.
After approval regenerate only its pin from the reviewed bytes with the
inventory change. Preserve all other pins, captures, matrix selections,
`coverage.py` and `test_social.py` mutation controls. No runtime translation
of the frozen array. Until adjudicated, exact equality remains blocked.

The coordinator should regenerate CLI/help and test artifacts from the
reviewed revision, compare them against these independent expectations and
retain the original failures. Run the affected operator, registry, consumer,
frozen, family CLI and saved probes explicitly, including probes outside
the shared matrix, then all existing integration, safety and release gates
at their normal stages. Keep complete per-command log paths and final exits,
build and selection receipts and revision together. No regenerated artifact
or execution evidence is claimed here. All implementation and verification
remain open.
