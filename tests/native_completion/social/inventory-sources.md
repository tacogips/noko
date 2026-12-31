# Social discovery inventory sources

The Rust sources below are from `a5e62e1aa6e2420f1a24de437dcba95ebf516340`.
The migration contract is [socialnative.md](../../../docs/migration/socialnative.md).
The inventory uses canonical operation names and includes contractually required
operations whose native implementation remains open. It excludes metadata,
account management and aliases that select the same operation. Local commands
with their own operation rights, such as the Threads intent commands, are
included. The two arrays are sorted independently.

| Family | Executable | Schema only | Historical sources and naming |
| --- | ---: | ---: | --- |
| Google Analytics | 251 | 45 | The Analytics appendix in the migration contract gives the reader, writer and admin field sets. Rust sources are `crates/plugins/google-analytics/read/src/{catalog,reports,single_specs,list_specs,gtm_special}.rs`, `crates/plugins/google-analytics/write/src/capabilities/{ga_admin,ga_data,gtm}.rs`, `crates/plugins/google-analytics/core/src/tiers.rs` and `crates/plugins/google-analytics/admin/src/metadata.rs`. The support flags exclude 43 writer roots and the two admin batch-get queries. The appendix agrees with [the root fixture](../../socialnative/analytics_roots.json). Canonical names break case boundaries, including acronym runs, into lower snake case. |
| Google Marketing | 42 | 2 | `bins/noko-google-marketing-{reader,writer,deleter,admin}/src/main.rs`, `crates/plugins/google-marketing/read/src/requests.rs`, `crates/plugins/google-marketing/write/src/{campaign,admob}.rs`, `crates/plugins/google-marketing/remove/src/mutation.rs`, `crates/plugins/google-marketing/admin/src/{client,execute,manager}.rs` and `crates/plugins/google-marketing/core/src/catalog.rs`. The reviewed Google Marketing split gives validate-only routes and the manager-link lookup their own grants. AdMob NATIVE is an executable local plan. AdSense ad units and Trends are the planned and excluded catalog rows. |
| Instagram | 54 | 0 | `crates/plugins/instagram/cli-{reader,writer}/src/lib.rs`, `crates/plugins/instagram/read/src/operations.rs`, `crates/plugins/instagram/write/src/{service,upload}.rs` and `crates/plugins/instagram/webhook/src/{lib,subscription}.rs`. The messages get alias collapses to `messaging.messages.get`. The reviewed challenge builder supplies `webhooks.challenge`. The writer dispatcher and [the family probe](../../socialnative/instagram/probe.py) both use `upload`. |
| Meta Marketing | 30 | 0 | `crates/plugins/meta-marketing/cli-{reader,writer,deleter}/src/lib.rs`, `crates/plugins/meta-marketing/cli-writer/src/brokered.rs`, `crates/plugins/meta-marketing/catalog/src/lib.rs` and `crates/plugins/meta-marketing/write/src/{pipeline,plan,upload}.rs`. The reader keeps the plural list/get names. The catalog supplies nine separately reviewed local plan projections and the five canonical delete IDs below. The original dispatches `graph.post`, `plan.apply` and brokered `plan.reconcile`. The historical checked media reader supplies no provider upload route or operation name. |
| Threads | 37 | 0 | `crates/plugins/thread/{read,write,cli-reader,cli-writer}/src/lib.rs` and `crates/plugins/thread/core/src/{local,publishing}.rs`. The command tables supply 20 reads and 12 writer commands, including the scoped token operations. The reader CLI adds five local intent, authorization URL and webhook commands. |
| TikTok Business | 9 | 0 | `crates/plugins/tiktok-business/cli-{reader,writer}/src/lib.rs` and `crates/plugins/tiktok-business/{read,write}/src/lib.rs`. The path resolver admits six reads. The writer admits exactly three manual status updates. |
| X | 65 | 5 | `bins/noko-x-{reader,writer}/src/main.rs`, `bins/noko-x-reader/src/{digest,collect,stream,sdk_query}.rs`, `crates/plugins/x/read/src/{graphql_read,sdk_reader}.rs` and `crates/plugins/x/write/src/{runtime,social,lists,stream_rules,articles,direct_messages,openapi_writes,media}.rs`. Four read roots, 57 write roots and four reader commands are included. The dedicated digest dispatcher has one command with five structured actions. The migration contract reserves five extra read names pending endpoint and field fixtures. |
| YouTube | 11 | 0 | `crates/plugins/youtube/cli/src/lib.rs`, `bins/noko-youtube-reader/src/main.rs`, `bins/noko-youtube/src/{main,write}.rs`, `crates/plugins/youtube/read/src/{lib,collect}.rs` and `crates/plugins/youtube/write/src/lib.rs`. The reviewed vocabulary maps `list` to `subscriptions` and keeps the five writer selectors. |

## Meta delete selectors

At the pinned Rust revision, `cli-deleter/src/lib.rs:30–51,76–104`
selects the IDs in `catalog/src/lib.rs:152–185`. Removing the `meta.`
prefix gives the exact native operation names, grants and saved v1 suffixes.
Native [aliases](../../../odin/connectors/metamarketing/spec/aliases.odin)
preserve both selector forms for each row.

| Word selector | Dotted selector alias | Canonical suffix and grant |
| --- | --- | --- |
| `ads campaigns delete` | `ads.campaigns.delete` | `ads.campaign.delete` |
| `ads ad-sets delete` | `ads.ad-sets.delete` | `ads.adset.delete` |
| `ads ads delete` | `ads.ads.delete` | `ads.ad.delete` |
| `ads ad-creatives delete` | `ads.ad-creatives.delete` | `ads.adcreative.delete` |
| `graph delete` | `graph.delete` | `generic.delete` |

Each selector must render the canonical help block byte for byte and reach
account refusal with the canonical grant and valid preview operands in an
empty home. Discovery lookup and rendering, the operation list and catalog,
grant checks and saved admission must refuse the alias spellings as IDs or
authority. Keep the final-word grant and typed/generic grant refusals.
See the [approved discovery contract](../../../docs/migration/native-social-discovery.md#meta-deletion-and-help).

The [family probe](../../socialnative/metamarketing/probe.py) checks the
first 29 operations in historical order and `plan.reconcile` at position
30. Native reconciliation requires correlated broker evidence, the related
`plan.apply` authority and a separate `graph.get` reader. It submits no
provider request.

## Open comparisons

- [Discovery](../../socialnative/discovery.py) requires Instagram
  `publish.upload`. The pinned Rust writer, the family probe and
  [the operator guide](../../../docs/commands/noko-connector-instagram.md)
  identify `upload`. Resolve the public canonical name with the family owner.
- [The X operator guide](../../../docs/migration/socialnative-x.md) reports
  open collection, persisted digest, direct message, generic OpenAPI and media
  behavior. The inventory retains the dispatcher-backed rows so these gaps
  remain visible during comparison. The guide calls for a distinct dry-run
  rule grant without fixing a separate canonical spelling.
