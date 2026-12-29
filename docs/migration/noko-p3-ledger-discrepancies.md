# Noko migration ledger discrepancies

The audit accounts for 2,315 historical records from Rust pin
`a5e62e1aa6e2420f1a24de437dcba95ebf516340`. All runtime comparisons
remain open. `verify:migration-ledger` checks this baseline and prints the
path and digest of the complete, keyed `audit.json` under `.raven`.

| Ledger | Records | Remaining comparison |
| --- | ---: | --- |
| Capabilities | 1,692 | Resolve exact consumers and compare observable success, refusal and state. There are 301 historical CLI identities. |
| Replacements | 394 | Run each assigned scenario against its original obligation and record its outcome. |
| Deferred | 61 | Run each assigned journey at the installed-client boundary. |
| Service | 110 | Compare each original P6 checkbox independently of later evidence. |
| CLI differences | 58 | Cross-check exact spelling, routing, assertions and observable behavior. |

## Exact CLI differences

D2–47 join to 46 excluded capabilities by replacing only the leading
`noko ` with `cli:`. D48 has a parent only at `capabilities.tsv:189`.
The direct cursor assertions in `tests/definition_cli/check.py:180–184`
and the pinned `workflow_versions_paging_and_usage` test remain an open
behavioral comparison. Catalog discovery and serve refusal are separate.

| D | Rust gap | Command | Open comparison |
| --- | --- | --- | --- |
| 48 | missing_catalog_paths | `noko workflow versions --before-snapshot` | Exclusive paging, oldest snapshot, absent and invalid cursors. |
| 49 | uncatalogued_live_leaves | `noko gql document` | Document inputs, operation selection and authority refusal. |
| 50 | uncatalogued_live_leaves | `noko gql execute` | Explicit grant, duplicate inputs and refused mutation before launch. |
| 51 | uncatalogued_live_leaves | `noko gql inspect-session` | Snapshot selector, formats and absent versus damaged store. |
| 52 | uncatalogued_live_leaves | `noko gql schema` | Exact SDL, file versus runtime and extra argument refusal. |
| 53 | uncatalogued_live_leaves | `noko gql session` | Its own snapshot spelling and no implicit store. |
| 54 | uncatalogued_live_leaves | `noko gql session-health` | Activity age, missing session and damaged manifest. |
| 55 | uncatalogued_live_leaves | `noko gql session-progress` | Child scope, text and JSON, and refusal. |
| 56 | uncatalogued_live_leaves | `noko gql workflow-session` | Exact snapshot alias, damaged family and unchanged files. |
| 57 | uncatalogued_live_leaves | `noko hook gemini` | Vendor receipt and denial independently from intake. |
| 58 | uncatalogued_live_leaves | `noko model show` | Known and unknown configured IDs independently from list. |
| 59 | uncatalogued_live_leaves | `noko provider save` | The CLI has no save leaf. Compare add/update for creation, changes, stale revision and persistence. GraphQL save is a separate interface. |

## Original obligations

- **`cli:ask`** maps to the turn gate. Run the cited CLI and tool-client
  scenario, including a race between confirming and dismissing the same
  proposal and refusal after a target change. See `replacements.md:45`.
- **`subsystem:RielaApp`** maps to the shell journey. Run installed activation,
  cancellation, reopen, focus, Japanese input and quit. The offscreen probe
  exercises workflow title rendering. See `deferred.md:31`.
- **Server line 903 and plugin line 1162** retain their own checkbox keys.
  Later server notes at 905 and 969 and plugin notes at 1171 and 1221 provide
  comparison leads. Exercise queue custody, takeover and joined shutdown for
  server 903, and durable Gather recovery with separately granted mixed routes
  for plugin 1162. See `service.md:3–9`.

## Source relations

The audit retains the 1,514 original scenario occurrences and their 912
distinct verbatim references. The canonical occurrence relation is
`9dc8ce6ba920464a6111119215a26412e06fde8a2419720892d114088636006b`.
The 1,585 target occurrences have their own canonical relation,
`d8f6527668c84b8a0a7ddf544f73eb016392411eaee507c5215448a37669df40`.
The artifact retains each unresolved scenario by its include, capability,
occurrence index and verbatim reference. Findings for the eight historical
reports preserve source-qualified keys alongside discovery, ordered dispatch,
and source assertion candidates. The installed-client and runtime comparisons
remain open.

| Group | SHA-256 |
| --- | --- |
| capabilities | `d9c460bf7875f189b2ef2180752b81bdd4641ea20fcf0e6931eda7e1b99a382c` |
| cli-differences | `0703163a5a1c1d5ea4d653ab65bff23f091675f4ece81435164de62e0db1723b` |
| counts | `7a5425103d524b46bf7a95ef18cd9d47a829c3f2a3e9d93d6b7f4fade2d4ac72` |
| deferred | `748cde76db75fdf3f3aa847555dad4ee5460c3abc36cab2bdc0d13977a4fc25d` |
| dispatch | `c2867a33815790226f7a7d7fc76cbbf49dd49ee468bfff66c09b665aa1180fba` |
| findings | `f080fc36cb4898552e18a0918adedb8f9b0792035290276b66c264d0b57195b8` |
| frozen | `1c5806fd54381e082f7bc7ef9bc7061ca4870847d1fdea0d997ccdc6c2ec4266` |
| inputs | `bac6dc11faa39683bfe924e0bcb0d777a1883de01c1ec582bf082636a152c1f4` |
| obligations | `7ebc51d81cd671c07d8944e4ce6e0086c8e94379d1e557d6c37289a282b80c56` |
| operator | `ad6703a2f54f6fc1985066672bf1b279650d06373560e8fac59256471b3fb094` |
| parity | `4582e991cd37653bff6af219305a2ddcd66c85d89dc17851f93d0cb6110adf8c` |
| replacements | `aa1a0f3a6681e023f23926a969ab4ca6bfaf76e7794539e59b44d7a9f0616d38` |
| reverse | `e101bae11cdbf78b2fe4a481a52244d9b0258e955f04b36918826760cc3e9dd8` |
| service | `c63ec5ade120ebf87cca577cf1d3457bed5e7d1848fbb8ec78e52c451682a550` |
| triage | `eeb7d5346acf07cf6f4787b486e49468c2966ee20851c177be9f91ba22b6b720` |
| witnesses | `441ee31d73ddc6330425e7c5660996b77ae78f7f31f9f1a513e224afd1a24f9b` |
