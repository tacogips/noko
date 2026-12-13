# noko

`noko` is a Rust workspace (`edition = "2024"`, `rust-version = "1.100"`, `VERSION = 0.1.0`) with a `mise`-managed toolchain and formal Lean 4 behavioral specifications under [`formal/NokoSpec/`](formal/NokoSpec/).

## Shipped Workspace (`IMPL-00A`: Phase 0 Foundation Part A)

The root [`Cargo.toml`](Cargo.toml) configures the Phase 0 workspace (preserving fast development and release profiles alongside the transitional root `noko` package until Phase 7 CLI crates land) and ships eight crates:

| Crate | Path | Lint Boundary | Summary |
|---|---|---|---|
| `noko-buildinfo` | `crates/foundation/noko-buildinfo` | `unsafe_code = "forbid"` | Compile-time build metadata (`BuildInfo`, `build_info()`, `format_version()`) reading root `VERSION` with graceful tarball fallback when `.git` is absent. |
| `noko-clock` | `crates/foundation/noko-clock` | `unsafe_code = "forbid"` | `InstantUtc`, `Clock`, `SystemClock`, and deterministic `FakeClock` for testable time and sleep scheduling. |
| `noko-redact` | `crates/foundation/noko-redact` | `unsafe_code = "forbid"` | Longest-first literal string/raw-byte secret redaction, case/separator-normalized recursive JSON redaction, and non-leaking `Debug`. |
| `noko-fsafe` | `crates/foundation/noko-fsafe` | `unsafe_code = "deny"` (audited bridge) | Symlink- and TOCTOU-safe fd-pinned filesystem primitives (`Root`, atomic writes, exclusive rename, private dirs/files, owner-only temp `Container`, injectable `FaultHooks`, and lexical/owner checks matching `Foundation/Fsafe.lean`). |
| `noko-flock` | `crates/foundation/noko-flock` | `unsafe_code = "deny"` (audited bridge) | POSIX advisory `flock(2)` file locks (`LockFile`, `LockMode`, `lock_async`) and explicit `HeldToken`-based per-process re-entrant `LockRegistry` matching `Foundation/Flock.lean`. |
| `noko-httpx` | `crates/foundation/noko-httpx` | `unsafe_code = "forbid"` | Ephemeral fail-closed HTTP/HTTPS client (`hyper`/`hyper-util` + `tokio-rustls`/`rustls` with `ring`), explicit redirect policies (`RefuseRedirects`, `AllowHosts`, `Follow`), `307`/`308` body-replay refusal, connect-time `IpGuard`/`PublicIpGuard` SSRF blocking, bounded body readers, `Retry-After` parsing, and positive-evidence `DispatchTracker` matching `Foundation/Httpx.lean` and `Common/WriteRetry.lean`. |
| `noko-retry` | `crates/foundation/noko-retry` | `unsafe_code = "forbid"` | Idempotent-only async retry driver over `noko-clock::Clock`, saturating `2^62` ms exponential backoff, deterministic/uniform basis-point jitter, and `Retry-After` elapsed-budget enforcement matching `Foundation/Retry.lean`. |
| `noko-archtest` | `crates/tooling/noko-archtest` | `unsafe_code = "forbid"` | Automated 7-rule workspace architectural boundary verifier (foundation dependency isolation, tier isolation, plugin loose coupling, `unsafe_code` allowlist, ambient `std::env` isolation, D12 user-facing naming hygiene, and `< 1000`-line source file limit). |

## Shipped Phase 2 AI Agents (`IMPL-02` / `IMPL-02-CONT-v2`)

Phase 2 adds the AI Agents runtime library and standalone CLI binary under `unsafe_code = "forbid"` with zero `std::env` usage inside library source; each tool is its own `noko-*` command (`D12`):

| Crate | Path | Lint Boundary | Summary |
|---|---|---|---|
| `noko-ai-agents` | `crates/ai-agents/noko-ai-agents` | `unsafe_code = "forbid"` | Dual-stack ACP v1/v2 `Agent`, `StreamBridge`, `PermissionBridge`, and embeddable `inproc::Host`; multi-vendor `MultiVendorExecutor` (including Codex, Claude Code, Cursor ACP, Kiro ACP, OpenCode ACP, pi RPC, Gemini and API providers); Codex app-server driver with isolated `CODEX_HOME`, pinned-FD ACL checks, fail-closed guarded auth write-back, and stdio `appserver::read_rate_limits`; stdio-only subscription usage (`ClaudeCode`, `Codex`); HTTP utilities (`models`, `decisions`, `transcription`); and embeddable `noko-cliargs`/`noko-buildinfo` CLI library (`server`, `client`, `readiness`, `models`, `subscription-usage`, `transcribe`, `decide`) with `--permissions` + `--agent` exit-2 mutual exclusion, raw NDJSON stdout echo, and bounded 10s teardown. |
| `noko-ai-agents-cli` | `bins/noko-ai-agents` | `unsafe_code = "forbid"` | Thin standalone `noko-ai-agents` binary composition root that snapshots `EnvMap` and CLI arguments once, installs Unix signal cancellation (`SIGINT`/`SIGTERM`/`SIGHUP`), and delegates to `noko_ai_agents::cli::run`. |

The standalone `noko-ai-agents` CLI denies `cursor-acp` unless its trusted host sets both `NOKO_CURSOR_ACP_CONFINED_LAUNCHER` and `NOKO_CURSOR_ACP_WORKING_DIR` to absolute paths. The first must identify a host-provisioned launcher that enforces the required filesystem and network confinement before running the fixed Cursor ACP entry point; these settings do not create a sandbox. The launcher receives only `acp`, runs in the specified directory with an empty environment, and remains under process-group custody. Do not set these values from workflow or other untrusted input. The Phase 6 embedding host can provision the equivalent workflow-bound authority with `SdkWorkerGrant::cursor_acp`; without a grant the route denies execution. The built-in model catalog has no default marker; the Cursor grant uses the lexicographically first Cursor ACP model as its default.

### TypeSafe AI / Jev decisions

Use the standalone decision CLI with a named JSON request on stdin. It returns the model, typed answers, and available usage metadata. Keep the API key in the host credential store under `TYPESAFE_API_KEY`. [TypeSafe key console](https://console.typesafe.ai/keys)

~~~sh
kinko exec --env TYPESAFE_API_KEY -- noko-ai-agents decide \
  --provider typesafe --request-stdin true <<'JSON'
{
  "model": "jev-latest",
  "state": "A blue circle and a green square.",
  "questions": {
    "blue_shape": {
      "type": "choice",
      "instructions": "Which shape is blue?",
      "criteria": {"circle": "The circle", "square": "The square"}
    }
  }
}
JSON
~~~

The example sends the synthetic request to TypeSafe. The default API test task uses local mock servers. Its separate live smoke requires `NOKO_TEST_LIVE_TYPESAFE=1` and the key.

## Development Setup and Verification

Install the pinned toolchain with `mise`:

```sh
mise install
```

The SQLite cache build requires libclang. On macOS, install and select an
Xcode toolchain. On Linux, install your distribution's libclang development
package, such as `libclang-dev` on Debian or Ubuntu.

Run the workspace verification gates with quiet Cargo output:

```sh
export CARGO_TERM_QUIET=true
export NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1

cargo build --workspace --locked
cargo check --workspace --all-targets --locked
cargo fmt --all -- --check
cargo clippy --workspace --all-targets --locked -- -D warnings
cargo nextest run --workspace --locked
```

## External API tests

This testing policy applies to every integration that calls an external
API. Normal tests use loopback mocks or injected fakes and synthetic
credentials. Run live smoke tests separately with a provider-specific
opt-in and a dedicated test credential. Smoke tests use an approved
HTTPS origin and a read-only request. Use mock servers for mutation tests.

### Mock tests for verified integrations

Run the default mock tests without provider credentials.

```sh
mise run test:api
```

The runner limits IP connections to loopback and clears proxy settings.
On macOS it also allows Unix sockets inside a temporary directory created
for the test run.
Linux requires `unshare`, `ip`, and permission to map the current user and
create a network namespace. If namespace creation fails, the runner exits
before Cargo starts.

Use provider documentation for response shapes and invent the values in
fixtures. Keep provider responses, account identifiers, post and message
content, tokens, and other personal data out of tests and test logs.
[X API reference](https://docs.x.com/x-api/posts/search-recent-posts) ·
[Instagram API reference](https://developers.facebook.com/docs/instagram-platform/instagram-graph-api/reference/ig-user/)

### Opt-in live smoke tests

Provide the credentials through your secret manager before running a
smoke test. The live tests make one read-only request each. Assertions
check response shape and report failures without printing provider data
or credentials.

- **X recent search** uses `NOKO_TEST_X_BEARER_TOKEN` with recent-search access.
- **X account lookup** uses `NOKO_TEST_X_USER_BEARER_TOKEN`, a dedicated
  OAuth 2.0 user access token with `tweet.read` and `users.read`.
- **X following and user posts** use the same dedicated user token and
  `NOKO_TEST_X_TIMELINE_USER_ID` for a dedicated test account. The
  following read also needs `follows.read`. Each smoke runs one endpoint
  request. [Following reference](https://docs.x.com/x-api/users/get-following)
- **Instagram** uses `NOKO_TEST_INSTAGRAM_ACCESS_TOKEN` from Instagram
  Login for a professional account with `instagram_business_basic`.
- **Notion** uses `NOKO_TEST_NOTION_ACCESS_TOKEN` for a dedicated test
  integration.
- **Resend** uses `NOKO_TEST_RESEND_API_KEY` with domain-list access in a
  dedicated test account.
- **Google Calendar** uses `NOKO_TEST_GCAL_ACCESS_TOKEN` with the
  `calendar.calendarlist.readonly` scope.
- **Gmail** uses `NOKO_TEST_GMAIL_ACCESS_TOKEN` with the
  `gmail.metadata` scope.
- **YouTube** uses `NOKO_TEST_YOUTUBE_ACCESS_TOKEN` with the
  `youtube.readonly` scope.
- **Wrike** uses `NOKO_TEST_WRIKE_ACCESS_TOKEN` with `wsReadOnly` for the
  standard `www.wrike.com` region.
- **Google Analytics** uses `NOKO_TEST_GA_ACCESS_TOKEN` with the
  `analytics.readonly` scope.
- **Google Docs** uses `NOKO_TEST_GDOCS_ACCESS_TOKEN` with the
  `documents.readonly` scope and `NOKO_TEST_GDOCS_DOCUMENT_ID` for a
  dedicated synthetic test document.
- **Google Marketing** uses `NOKO_TEST_GMARKETING_ACCESS_TOKEN` with the
  `analytics.readonly` scope and the Google Analytics Data API enabled.
  The smoke reads universal metadata and requires no property ID.
- **Threads** uses `NOKO_TEST_THREAD_ACCESS_TOKEN` with the `threads_basic`
  scope for a dedicated test profile.
- **Meta Marketing** uses `NOKO_TEST_META_MARKETING_ACCESS_TOKEN` with
  read access to a dedicated test ad account.
- **Google Service Usage** uses `NOKO_TEST_GSERVICE_ACCESS_TOKEN` with
  read-only Cloud scope, `serviceusage.services.get` permission, and
  `NOKO_TEST_GSERVICE_PROJECT_NUMBER` for a dedicated test project.
- **TikTok Business** uses `NOKO_TEST_TIKTOK_ACCESS_TOKEN` with read
  access to the test advertiser identified by `NOKO_TEST_TIKTOK_ADVERTISER_ID`.
- **Google Document AI** uses `NOKO_TEST_GOCR_ACCESS_TOKEN` with
  `documentai.processors.list` permission on the dedicated test project
  named by `NOKO_TEST_GOCR_PROJECT_ID`. The smoke lists processor IDs
  in the US location.
- **AWS S3** uses `NOKO_TEST_S3_ACCESS_KEY_ID` and
  `NOKO_TEST_S3_SECRET_ACCESS_KEY` with `s3:GetObject` permission on the
  preseeded, nonempty synthetic object `noko-fixtures/head-readiness.txt`.
  Set `NOKO_TEST_S3_REGION` and `NOKO_TEST_S3_BUCKET` to the commercial
  AWS region and dedicated bucket that hold it.
- **Hacker News** needs no credential. The smoke checks the public ranking
  response and does not fetch story contents. The separate Algolia smoke
  runs one public ranking query with an invented search term.
- **Web RSS** needs no credential. The smoke fetches the public Rust
  blog Atom feed and checks its entry shape without fetching articles.
- **PublicWeb Exa discovery** uses `NOKO_TEST_PUBLICWEB_EXA_API_KEY` with a
  dedicated OpenRouter test key for one bounded public query.
- **PublicWeb discovery** also has credential-free Bing, DuckDuckGo, GitHub,
  and Hacker News checks in `discovery_providers_live`. Select the named test
  explicitly and set its matching `NOKO_TEST_LIVE_DISCOVERY_BING`,
  `NOKO_TEST_LIVE_DISCOVERY_DUCKDUCKGO`, `NOKO_TEST_LIVE_DISCOVERY_GITHUB`, or
  `NOKO_TEST_LIVE_DISCOVERY_HN` to `1`. Each check allows one read-only request.
- **Direct Web fetch** needs no credential. The smoke makes one request
  to the HTTPBingo status endpoint and checks for an empty HTTP 204.
- **Firecrawl** uses `NOKO_TEST_FIRECRAWL_API_KEY` with a dedicated test
  workspace key. Its smoke reads credit-usage metadata.
- **ZenRows** uses `NOKO_TEST_ZENROWS_API_KEY` with a dedicated test
  subscription key. Its smoke reads subscription metadata.
- **Webhooky** uses `NOKO_TEST_WEBHOOKY_BASE_URL` as a bare HTTPS or WSS
  staging origin and `NOKO_TEST_WEBHOOKY_ALLOWED_AUTHORITY` as its
  separately approved host and optional port. Supply
  `NOKO_TEST_WEBHOOKY_FETCH_UUID` for a dedicated synthetic source and
  `NOKO_TEST_WEBHOOKY_CREDENTIAL` as `key:secret` scoped to that source.
  The smoke opens one subscription and stops at the ready marker.
- **OpenRouter** uses `NOKO_TEST_OPENROUTER_API_KEY` with a dedicated
  test key. The smoke lists model metadata through the public API and
  disables pricing lookup.
- **OpenAI** uses `NOKO_TEST_OPENAI_API_KEY` with a dedicated test key
  authorized to read the model list. The smoke lists model metadata with
  pricing lookup disabled.
- **Anthropic** uses `NOKO_TEST_ANTHROPIC_API_KEY` with a dedicated
  workspace key. The smoke lists the first page of model metadata with
  pricing lookup disabled.
- **Gemini** uses `NOKO_TEST_GEMINI_API_KEY` with a dedicated Google AI
  Studio key. The smoke lists one page of model metadata with pricing
  lookup disabled.
- **Cursor API** uses `NOKO_TEST_CURSOR_API_KEY` with a dedicated key.
  The smoke lists model identifiers with pricing lookup disabled.

```sh
NOKO_TEST_LIVE_X=1 mise exec -- cargo test --locked \
  -p noko-plugin-x-read --test live_recent_search \
  -- --ignored --exact live_x_recent_search_smoke

NOKO_TEST_LIVE_X_ACCOUNT=1 mise exec -- cargo test --locked \
  -p noko-plugin-x-read --test live_account_me \
  -- --ignored --exact live_x_account_me_smoke

NOKO_TEST_LIVE_X_FOLLOWING=1 mise exec -- cargo test --locked \
  -p noko-plugin-x-read --test live_following_timeline \
  -- --ignored --exact live_x_following_smoke

NOKO_TEST_LIVE_X_USER_POSTS=1 mise exec -- cargo test --locked \
  -p noko-plugin-x-read --test live_following_timeline \
  -- --ignored --exact live_x_user_posts_smoke

NOKO_TEST_LIVE_INSTAGRAM=1 mise exec -- cargo test --locked \
  -p noko-plugin-instagram-read --test instagram_live \
  -- --ignored --exact live_instagram_me

NOKO_TEST_LIVE_NOTION=1 mise exec -- cargo test --locked \
  -p noko-plugin-notion-read --test notion_live \
  -- --ignored --exact live_notion_me

NOKO_TEST_LIVE_RESEND=1 mise exec -- cargo test --locked \
  -p noko-plugin-resend-core --test readiness \
  -- --ignored --exact live_resend_readiness_smoke

NOKO_TEST_LIVE_RESEND=1 mise exec -- cargo test --locked \
  -p noko-plugin-resend-cli --test runner \
  -- --ignored --exact live_resend_domains_smoke

NOKO_TEST_LIVE_GCAL=1 mise exec -- cargo test --locked \
  -p noko-plugin-gcal-read --lib \
  -- --ignored --exact api_contract::live_gcal_calendar_list

NOKO_TEST_LIVE_GMAIL=1 mise exec -- cargo test --locked \
  -p noko-plugin-gmail-core --lib \
  -- --ignored --exact client::api_contract::live_gmail_profile

NOKO_TEST_LIVE_YOUTUBE=1 mise exec -- cargo test --locked \
  -p noko-plugin-youtube-read --test youtube_live \
  -- --ignored --exact live_youtube_channels_readiness

NOKO_TEST_LIVE_WRIKE=1 mise exec -- cargo test --locked \
  -p noko-plugin-wrike-core --test wrike_live \
  -- --ignored --exact live_wrike_contact_readiness

NOKO_TEST_LIVE_GA=1 mise exec -- cargo test --locked \
  -p noko-plugin-ganalytics-read --lib \
  -- --ignored --exact account::api_contract::live_ga_account_summaries

NOKO_TEST_LIVE_GDOCS=1 mise exec -- cargo test --locked \
  -p noko-plugin-gdocs-read --test gdocs_live \
  -- --ignored --exact live_gdocs_document_readiness

NOKO_TEST_LIVE_GMARKETING=1 mise exec -- cargo test --locked \
  -p noko-plugin-gmarketing-read --test gmarketing_live \
  -- --ignored --exact live_gmarketing_analytics_metadata

NOKO_TEST_LIVE_THREAD=1 mise exec -- cargo test --locked \
  -p noko-plugin-thread-read --test thread_live \
  -- --ignored --exact live_thread_profile_readiness

NOKO_TEST_LIVE_THREAD=1 mise exec -- cargo test --locked \
  -p noko-plugin-thread-cli-reader --test live_readiness \
  -- --ignored --exact live_me_read_only_smoke

NOKO_TEST_LIVE_META_MARKETING=1 mise exec -- cargo test --locked \
  -p noko-plugin-meta-read --test meta_marketing_live \
  -- --ignored --exact live_meta_marketing_ad_accounts_readiness

NOKO_TEST_LIVE_GSERVICE=1 mise exec -- cargo test --locked \
  -p noko-plugin-gservice-read --test gservice_live \
  -- --ignored --exact live_gservice_service_state

NOKO_TEST_LIVE_TIKTOK=1 mise exec -- cargo test --locked \
  -p noko-plugin-tiktok-read --test tiktok_live \
  -- --ignored --exact live_tiktok_advertiser_readiness

NOKO_TEST_LIVE_GOCR=1 mise exec -- cargo test --locked \
  -p noko-plugin-gocr-read --test gocr_readiness \
  -- --ignored --exact live_gocr_processor_list_readiness

NOKO_TEST_LIVE_S3=1 mise exec -- cargo test --locked \
  -p noko-plugin-s3-backend-upstream --test s3_live \
  -- --ignored --exact live_s3_head_object_readiness

NOKO_TEST_LIVE_HN=1 mise exec -- cargo test --locked \
  -p noko-plugin-web-collect --test live_hacker_news \
  -- --ignored --exact live_hacker_news_ranking_smoke

NOKO_TEST_LIVE_HN_ALGOLIA=1 mise exec -- cargo test --locked \
  -p noko-plugin-web-collect --test live_hacker_news_algolia \
  -- --ignored --exact live_hacker_news_algolia_search_smoke

NOKO_TEST_LIVE_WEB_RSS=1 mise exec -- cargo test --locked \
  -p noko-plugin-web-collect --test live_web_rss \
  -- --ignored --exact live_web_rss_atom_readiness

NOKO_TEST_LIVE_PUBLICWEB_EXA=1 mise exec -- cargo test --locked \
  -p noko-publicweb --test discovery_live \
  -- --ignored --exact live_publicweb_exa_discovery

NOKO_TEST_LIVE_WEB_FETCH=1 mise exec -- cargo test --locked \
  -p noko-plugin-web-scrape --test live_public_fetch \
  -- --ignored --exact live_public_fetch_no_content

NOKO_TEST_LIVE_FIRECRAWL=1 mise exec -- cargo test --locked \
  -p noko-plugin-web-scrape --test live_firecrawl \
  -- --ignored --exact live_firecrawl_credit_usage_readiness

NOKO_TEST_LIVE_ZENROWS=1 mise exec -- cargo test --locked \
  -p noko-plugin-web-scrape --test live_zenrows \
  -- --ignored --exact live_zenrows_subscription_readiness

NOKO_TEST_LIVE_WEBHOOKY=1 mise exec -- cargo test --locked \
  -p noko-plugin-webhooky-stream --test webhooky_live \
  -- --ignored --exact live_webhooky_stream_readiness

NOKO_TEST_LIVE_OPENROUTER=1 mise exec -- cargo test --locked \
  -p noko-ai-agents --test integration \
  -- --ignored --exact models_openrouter::live_openrouter_model_listing

NOKO_TEST_LIVE_OPENAI=1 mise exec -- cargo test --locked \
  -p noko-ai-agents --test integration \
  -- --ignored --exact models_openai::live_openai_model_listing

NOKO_TEST_LIVE_ANTHROPIC=1 mise exec -- cargo test --locked \
  -p noko-ai-agents --test integration \
  -- --ignored --exact models_anthropic::live_anthropic_model_listing

NOKO_TEST_LIVE_GEMINI=1 mise exec -- cargo test --locked \
  -p noko-ai-agents --test integration \
  -- --ignored --exact models_gemini::live_gemini_model_listing

NOKO_TEST_LIVE_CURSOR=1 mise exec -- cargo test --locked \
  -p noko-ai-agents --test integration \
  -- --ignored --exact models_cursor::live_cursor_model_listing
```

See the [coverage tracker](impl-plans/active/external-api-test-policy.md)
for verification by integration.

## X reader SDK command

`noko-x-reader sdk-query` reads one JSON config from stdin, up to 8 MiB.
It supports `accountMe`, `searchPosts`, `posts`, and `followingTimeline`
through `operation` with an optional `select`, or through a single
`queryTemplate`. Set `X_BEARER_TOKEN` for the operation. `accountMe`
and `followingTimeline` require a user access token.

### Example

```sh
printf '%s\n' '{"operation":"accountMe","select":{"id":true}}' |
  noko-x-reader sdk-query --timeout-ms 5000 --retry 0
```

The command returns a JSON envelope around the GraphQL result. With
`"providerFailure":"output"`, a failed provider attempt can return a
structured GraphQL error. Request validation and credential failures
still use the CLI error exit. Close stdin after sending the config.
The read and optional cache work then share a timeout capped at 30 seconds.

For an opted-in post read with `"userCache":true`, the host supplies
an absolute, owner-only `NOKO_PLUGIN_STATE_DIR` and `NOKO_PLUGIN_ID=x`.
The same host settings support `"usageCache":true` on all four read
operations. Set `"usageScope"` to a stable application identifier of up
to 128 ASCII letters, digits, dots, underscores, or hyphens. If omitted,
the cache uses a fingerprint of the bearer used for the request.

Each usage-cache write prunes observations older than 35 days and caps
the snapshot at 10 MiB. The cache stores fingerprints and response
counts, including from failed provider attempts. `usageCacheStatus`
appears in the GraphQL result's `extensions` or the CLI error object.
The provider result is preserved if the cache write fails. Use provider
billing records for charges.

`followingTimeline` reads the authenticated account, one following page,
and one post page per selected followed account. It applies `maxResults`
to the merged page, `maxUsers` to the followed accounts, and
`maxResultsPerUser` to each post page. For the digest, select `id`,
`text`, `createdAt`, and any required author or `metrics` fields under
`posts`. When author caching is enabled, the reader can fill missing
profiles from private local state without adding any provider requests.
Only profiles from the completed timeline can update the author cache.

### Exact-ID collection

`noko-x-reader collect` accepts one JSON config of up to 8,000,000 bytes
on stdin. In lookup mode, it verifies the authenticated account before
fetching the requested prefix of the ID list. Set `X_BEARER_TOKEN` to a
user access token for the account. An empty list completes locally.

```sh
printf '%s\n' '{"options":{"mode":"lookup","ids":["101","102"],"expectedHandle":"fixture_owner","expectedAccount":"7","maxPosts":1},"context":{"source":"fixture"}}' |
  noko-x-reader collect --timeout-ms 5000 --retry 0
```

The payload reports `requestedIds`, `returnedIds`, `deferredIds`, and
`pendingIds`. IDs with missing or oversized bodies remain pending and
can be supplied in a later lookup. The optional `context` is copied into
the result and counts toward the response budget. The lookup accepts the
same cache options as `sdk-query` and uses at most two provider requests.

### Author collection

Omit `options.mode` to collect posts by author. Supply `expectedHandle`
for the authenticated account, `authorHandles` for the authors to search,
and RFC 3339 `start`, `end`, and `earliest` times. Use a user access token
in `X_BEARER_TOKEN`. The reader verifies the account and validates saved
shard cursors before searching.

The result contains `posts`, `checkpoint`, `complete`, and `failures`.
After inspecting the posts, pass the `checkpoint` back as
`options.previous` to resume. A partial result can retain both accepted
posts and the cursor needed for the next run. Keep `--retry 0` and use
`--timeout-ms` to set the time budget for the turn.

### Digest processing

`noko-x-reader digest` reads one JSON object from stdin. Set `operation`
to `read-state`, `normalize-fetched-posts`, `validate-summary-output`,
`persist-state`, or `no-digest-output`. Supply earlier stage results in
`upstream[].output.payload`. The command returns a JSON envelope with
the stage result and its `when` routing conditions.

Digest processing makes no X API requests. For the state operations,
set `NOKO_PLUGIN_ID=x` and supply a private runtime state directory in
`NOKO_PLUGIN_STATE_DIR`. Use `stateBackend: "kv"` for SQLite-backed
state, scoped by `workflowId` or an explicit `stateScope`. `read-state`
requires `workflowInput.accountUsername` or an explicit account
environment variable.

## Configuration and Database-Only Workflows (D39)

`noko` uses a single user configuration file (`~/.config/noko/config.toml`, mode `0600`) as the sole source of truth for storage and runtime paths, resolved strictly at the composition root from `$XDG_CONFIG_HOME/noko/config.toml` or `$HOME/.config/noko/config.toml` (an invalid non-empty `XDG_CONFIG_HOME` fails closed with exit code `2`).

Manage configuration with `noko config`:

- `noko config path` — show the resolved config file path, source (`xdg` or `home`), and existence status.
- `noko config init [--force]` — create or atomically replace an owner-owned regular `config.toml` with mode `0600`.
- `noko config show [--effective]` — inspect raw TOML or effective resolved settings.
- `noko config validate` — check file permissions, TOML syntax, and path/URL/container invariants.
- `noko config set <key> <value>` — validate and atomically update keys under `[paths]` (`database`, `artifact_root`, `event_root`, `web_auth_root`), `[plugin.catalog]`, `[tools]` (`git_executable`, `voice_helper_path`), and `[sandbox.default_container]` (`profile`, `runtime`, `image`).

Per-command runtime path override CLI flags (`--session-store`, `--artifact-root`, `--workflow-definition-dir`, `--event-root`, `--runtime-environment-file`, `--from-registry`) are removed and rejected with exit code `2`. Ad-hoc path environment variables (`NOKO_WEB_AUTH_ROOT`, `NOKO_PLUGIN_REGISTRY_URL`, `NOKO_GIT_EXECUTABLE`, `RIELA_GIT_EXECUTABLE`, `NOKO_VOICE_HELPER_PATH`, `NOKO_DEFAULT_CONTAINER_PROFILE`, `NOKO_DEFAULT_CONTAINER_RUNTIME`, `NOKO_DEFAULT_CONTAINER_IMAGE`) are no longer read in production code.

All durable workflows live exclusively in the configured SQLite database (schema generation 15) as validated compact/minified JSON (checked via `DefaultValidator::validate_with_payloads` before commit); runtime execution performs zero filesystem workflow-directory discovery:

- Manage DB-backed workflows with `noko workflow {list, show, register, import, update, delete, validate, export}` (`noko workflow show <id>` pretty-prints by default and supports `--compact`).
- Installed work packages synchronize their workflows atomically into SQLite on `noko package {install, update, ci, checkout, remove}` and can be reconciled idempotently with `noko package sync`. Direct directory or archive `noko package {run, temp-run}` stages workflows into connection-scoped `temp.ephemeral_workflows` without mutating durable tables.

## Agent Skills (`--skill`)

`noko` embeds 43 Agent Skill markdown documents (`skills/noko/SKILL.md` for root overview and intent routing, plus `skills/noko-<command>/SKILL.md` for all 42 public top-level commands) at compile time in `src/skills.rs`.

- `noko --skill` prints the embedded root skill (`skills/noko/SKILL.md`).
- `noko <command> --skill` and standalone nested subcommand invocations (for example, `noko workflow show --skill`, `noko sandbox run --skill`, or `noko gql send-manager-message --skill`) print the owning top-level command family's embedded `skills/noko-<command>/SKILL.md`.
- `--skill` runs pre-dispatch before command parsing, config admission, filesystem I/O, SQLite database opens/migrations, or network calls, printing exact LF-terminated markdown to stdout and exiting `0` even without a `config.toml` or with a malformed config.
- Literal option values (such as `--message '--skill'`), positional operands (such as `noko config set <key> '--skill'`), and passthrough arguments after `--` (such as `noko plugin exec <name> -- --skill`) are not intercepted. `--help`/`-h` before `--` takes precedence over `--skill`; unknown, wildcard, quoted-multiword, or retired commands with `--skill` exit `2`.

## Documentation and Specifications

- Design specifications: [`design-docs/specs/`](design-docs/specs/) (`architecture.md`, `command.md`, `dependencies.md`, `decisions.md`, `design-aiagents-acp.md`, `design-cli-skills.md`, `design-config-db-workflows.md`, `design-lean-verification.md`)
- Embedded Agent Skills: [`skills/noko/SKILL.md`](skills/noko/SKILL.md) (`skills/noko*/SKILL.md`)
- Formal Lean 4 models: [`formal/NokoSpec/`](formal/NokoSpec/)
- Implementation plans and schedule: [`impl-plans/README.md`](impl-plans/README.md) and [`impl-plans/SCHEDULE.md`](impl-plans/SCHEDULE.md)

### Typed decision workflows

The `noko/typesafe-decision` node selects the configured decision service with
`decisionProvider` (`typesafe` or `openrouter`). It may be omitted only when
exactly one service is available. For OpenRouter decisions, `provider` is an
optional routing preferences object passed to OpenRouter; for example:

```json
{"decisionProvider":"openrouter","model":"perplexity/pplx-decider-v1.3","state":"Example","questions":{"relevant":{"type":"noul","instructions":"Is this relevant?"}},"provider":{"order":["perplexity"],"allow_fallbacks":false}}
```

Routing preferences are checked before dispatch, including provider lists,
fallback and data policy flags, sorting, performance thresholds, and price
limits. The extraction route requires a model whose catalog capability permits
extractions.
