# X and Instagram Official Plugins Implementation Plan

**Status**: Ready (Owner-Authorized `IMPL-03B` — Delegated to Executable Child Plans `p3b-01`, `p3b-02a`, `p3b-03`, `p3b-04`)
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` §1, §1.4 (`IMPL-03B-DR-01..DR-05`), §2.1–2.2, §7.2(1), §8 W4-D21-01..03, §9.2; `design-docs/specs/architecture.md` §3.8, §7.1; `design-docs/specs/dependencies.md`; `design-docs/specs/decisions.md` D1–D21
**Created**: 2026-11-28
**Last Updated**: 2026-11-29

**`IMPL-03B` Owner Authorization & Reconciliation (`IMPL-03B-DR-01..DR-05`)**: Scoped owner authorization in `architecture.md` §7.1 supersedes the prior global D17/D21 pre-implementation gate. Offline `--locked` crate selection (`IMPL-03B-DR-01`) uses only cached workspace crates (`ring`, `subtle`, `zeroize`, `noko-cliargs`, `noko-tool-kit`, `noko-oauth`, `noko-kinko`, `noko-httpx`, `noko-sqlitex`, `noko-fsafe`; `secrecy`/`hmac`/`sha2`/`clap` deferred). Both `noko-plugin.toml` manifests declare `platforms = ["darwin-arm64", "darwin-x64", "linux-arm64", "linux-x64"]` (`IMPL-03B-DR-03`). `noko-formal-harness` remains deferred outside `IMPL-03B`, with Lean theorems verified directly by crate-local offline and `proptest` suites (`IMPL-03B-DR-05`). Execution is partitioned into `impl-plans/active/p3b-01-release-units-validation.md`, `impl-plans/active/p3b-02a-scaffold-social-messaging.md`, `impl-plans/active/p3b-03-plugin-x.md`, and `impl-plans/active/p3b-04-plugin-instagram.md`.

## Design Document Reference

Implement all X and Instagram capabilities in the cited design, with separate official plugin crates and standalone macOS/Linux CLIs. Rust implementation, live service calls and host integration are outside this planning session. The design is authoritative for full operation catalogs and compatibility payloads.

## Modules

### 1. X shared core and CLI

**Paths**: `crates/plugins/x/{core,cli}`; `bins/noko-x-{reader,writer}`. **Status**: NOT_STARTED.

```rust
pub trait XExecutor: Send + Sync {
    fn execute(&self, request: XRequest) -> Result<XResponse, XError>;
}
pub enum XError { Validation, AuthMissing, AuthInvalid, PermissionDenied, NotFound, Conflict, RateLimited, Upstream, Network, Unsupported, Internal }
pub struct UserMemory { pub entries: Vec<UserMemoryEntry> }
```

- Implement `gqlscan` lexical scanning, balanced literals, argument extraction, one operation only, rejecting directives and fragment spreads; embedded `schema.graphql` and capability catalog. Include provider diagnostics, request encoders for `api.twitter.com`, `api.x.com`, `upload.twitter.com`, response projectors, `ResourceUsage`, executor and doctor.
- Implement OAuth 1.0a RFC 5849 signer and OAuth 2.0 PKCE loopback through `noko-oauth` and `noko-kinko`; bounded `UserMemory` via internal `X_GW_USER_MEMORY_JSON[_n]` and `_PARTS` compatibility keys.
- Map `VALIDATION_ERROR` 2; `AUTH_MISSING` 3; `AUTH_INVALID`, `EXPIRED`, `REVOKED` 4; `PERMISSION_DENIED` 5; `RESOURCE_NOT_FOUND` 6; `CONFLICT` 7; `RATE_LIMITED` 8; `UPSTREAM_FAILURE`, `NETWORK_FAILURE` 9; `UNSUPPORTED`, `INTERNAL_ERROR` 10.
- CLI globals: `--json`, `--pretty`, `--trace-id`, `--timeout-ms`, `--retry`, `--retry-backoff`, `--retry-base-ms`, `--retry-max-ms`, `--media-root-dir` and auth flags. Commands: `auth verify|scopes|oauth2`, `doctor`, `graphql query|schema`, `stream sample|filtered`, `collect`, `digest`, `sdk-query`, `capabilities list|get`, `health`, `version`. Identity reports `runtime: "rust"` and tier binary.

### 2. X reader and workflow adapters

**Paths**: `crates/plugins/x/read`; `crates/plugins/x/noko-plugin.toml`. **Status**: NOT_STARTED.

```rust
pub trait XReader: Send + Sync {
    fn query(&self, request: XQuery) -> Result<XResponse, XError>;
    fn stream(&self, request: StreamRequest) -> Result<StreamOutput, XError>;
}
```

- Implement all 82 queries: timelines including bounded `followingTimeline`, posts, users, search, lists, DMs, reply hydration up to 25 expansions, 38 OpenAPI parity queries, two file downloads and extended/MCP parity queries. Stream sample `/2/tweets/sample/stream` and filtered `/2/tweets/search/stream`, reconnect backoff, `max_events` 1..=1000 (default 100), duration 1..=86400 seconds (default 30).
- W4-D21-01: split NDJSON on byte-level CRLF or LF immediately; connection failure before response headers returns `NETWORK_FAILURE` exit 9. Authenticated calls use `RefuseRedirects`. Standalone retries GET only, default 2, bounded exponential jitter; never retry mutations. Workflow reads and collect use `--retry 0`, each timeout bounded by remaining step deadline.
- `riela/x-gateway-read`: version `"1"` or absent; `config.operation` with arguments/select and `legacyDocumentByteLimit`, or nonempty `config.queryTemplate` without operation, arguments, selection or select, rendered against workflow variables. `config.providerFailure` is `fail` (default) or `output`; unwrap `{ok: true, data}` to `xGateway.data`, retain response/runtime. `noko/x-read` supports both forms.
- `riela/x-gateway-reader`: version `"1"` or absent, `{operation, arguments, select, postprocess, userCache, usageCache, usageScope}`, same providerFailure behavior and strict credential environment allowlist; runtime controls retry, timeout and media root. Persist bounded user/usage caches in `NOKO_PLUGIN_STATE_DIR` using `noko-sqlitex`/`noko-fsafe`; output `xGateway`, optional `processed`, and `extensions.{resourceUsage,userCacheStatus,usageCacheStatus}`.
- `noko/x-collect` and `riela/x-collect`: version `"1"` or absent, only `options`, `context`, `userCache`, `usageCache`, `usageScope`; 8 MiB encoded input/output caps. `XLookupCollection` budget is `8_000_000 - context_bytes - 64`. Default `XAuthorCollector` requires `accountMe == options.expected` or `policyBlocked`, validates cursors before paid search, shards handles into windows, enforces 11s `searchEndLag`, 6 MiB posts, fresh probes and `fresh_head_receipt` reuse, deterministic author sampling and threshold; outputs posts, checkpoint, complete, failures, optional sampling, context and `when.always`.
- `noko/x-digest` and `riela/x-digest` implement five operations, version `"1"` or absent: `read-state`, `normalize-fetched-posts`, `validate-summary-output`, `persist-state`, `no-digest-output`. `read-state` resolves username from workflow input, `NOKO_X_DIGEST_ACCOUNT_USERNAME`, `RIELA_X_DIGEST_ACCOUNT_USERNAME`, then `X_GW_ACCOUNT_USERNAME`; unset fails `VALIDATION_ERROR` (W4-D21-02/F5). Clamp maxPosts 5..=50; load previous state from permitted private prefixes or state-dir SQLite KV. Emit account/window/state metadata and `when.always`. Normalize timeline posts by time and numeric sinceId, enrich URLs, sort descending and cap. Validate topic IDs against selected posts, drop hallucinations, derive counts/links/reply and `when.should_send_telegram`. Persist last ID/time/topic count atomically when nonempty; no-digest returns `no_digest`, false send and `when.always`.
- Media and OpenAPI downloads and digest file state use root-pinned `noko-fsafe`, `O_NOFOLLOW`, temporary file and atomic rename; reject symlink traversal. Allowed private state prefixes: `.noko-data/`, `.riela-data/`, `.noko-artifact/`, `.riela-artifact/`, `.private/`, `tmp/`, `temp/`, `/tmp/`, `/var/tmp/`, `/var/folders/`, or `NOKO_PLUGIN_STATE_DIR`.

### 3. X writer

**Path**: `crates/plugins/x/write`. **Status**: NOT_STARTED.

- Implement all 65 mutations: posts, social, lists, DMs, 33 OpenAPI parity mutations, three file uploads, extended/MCP parity and article draft/publish. Validate media attachments; implement chunked INIT/APPEND/FINALIZE/STATUS tweet/DM uploads. W4-D21-02: reject upload beyond configurable 512 MiB default before buffering. Reader forbids write; writer forbids read and rejects query, stream, collect, digest and sdk-query with `UNSUPPORTED` exit 10.

### 4. Instagram core, webhook and CLI

**Paths**: `crates/plugins/instagram/{core,webhook,cli,cli-reader,cli-writer}`. **Status**: NOT_STARTED.

```rust
pub enum SecretRef { Env(String), Kinko(String) }
pub enum InstagramWebhookField { StoryInsights(StoryInsights), Unknown }
pub trait WebhookVerifier { fn verify(&self, body: &[u8], signature: &str) -> Result<WebhookEvent, InstagramError>; }
```

- Strict TOML subset: `default_credential`, `[[credentials]]`, `login_mode` alias, provider `meta-instagram`; reject unknown keys/tables, duplicate credential IDs and production `literal:` secrets (`CONFIG_INVALID`, exit 3); use `env:` or `kinko:` and test-only injected resolver. Discovery: `--config`, internal legacy config key, XDG config path, home config path, in that order.
- Graph v26.0: Facebook Login `https://graph.facebook.com/v26.0`; Instagram Login `https://graph.instagram.com/v26.0`. Exit 0 success, 3 config/credential, 4 auth/permission/confirmation, 5 transport/provider/decoding/unsupported. Success JSON stdout includes data/paging; error JSON stderr includes code/message. `safeCursor` matches `^[A-Za-z0-9_=-]+$`.
- Webhook caps body at 1 MiB, verifies `sha256=<64 hex>` HMAC-SHA256 in constant time, supports challenge, changes and flat field/value forms, preserving unknown keys in `additional_fields`; subscription service. W4-D21-03/F11 maps `story_insights` to typed `StoryInsights`.

### 5. Instagram reader and writer

**Paths**: `crates/plugins/instagram/{read,write}`; `crates/plugins/instagram/noko-plugin.toml`; `bins/noko-instagram-{reader,writer}`. **Status**: NOT_STARTED.

```rust
pub trait InstagramReader { fn read(&self, request: ReadRequest) -> Result<InstagramResponse, InstagramError>; }
pub trait InstagramWriter { fn write(&self, request: WriteRequest) -> Result<InstagramResponse, InstagramError>; }
```

- Reader covers account, media, comments, insights, stories, oEmbed, hashtags, mentions, shopping and messaging. Writer covers publishing, resumable upload, comment moderation, messaging send/templates/ice-breakers/persistent-menu, shopping and total `AuthorizeMessaging` decision table. Disjoint command tables and profile `access_mode` enforce tier.
- Every request has empty retry-safe set, at most one attempt, `RefuseRedirects`; failures `TRANSPORT_FAILED` exit 5. Rupload requires HTTPS, exact `rupload.facebook.com`, no port/query/fragment/userinfo; OAuth authorization, offset and file_size with streamed body.
- `--yes` checked before config or network for every mutation, else `CONFIRMATION_REQUIRED` exit 4. JSON inputs <=262,144 bytes, strict key allowlists for five messaging/template schemas; product tags 1..=5, quick replies 1..=13, button template 1..=3, ice breakers 1..=4, persistent menu 1..=3.

## D20 topology and common contracts

External workspace edges only to Layer 0 foundation and Layer 1 SDK; approved same-plugin acyclic tier DAG only. No sibling plugins or Layers 2/4/5/6; host has no compile-time plugin dependency. Thin binary composition roots snapshot `EnvMap` once; libraries never call `std::env`; production dependencies only in binaries, defaults fail closed. Secrets use redacted/zeroized storage, scrub full output including encoded values before truncation. All crates inherit workspace `unsafe_code = "forbid"`; live tests require `NOKO_TEST_LIVE_<AREA>=1`. Canonical and legacy env conflicts fail closed. User-facing help, errors, descriptions and diagnostics obey D12; all executables use D14 `noko-*`.

| Manifest action | Executable | workflow_ids | host_scopes |
|---|---|---|---|
| x read | `noko-x-reader` | `noko/x-read`, `riela/x-gateway-read`, `riela/x-gateway-reader` | `[]` |
| x collect | `noko-x-reader` | `noko/x-collect`, `riela/x-collect` | `[]` |
| x digest | `noko-x-reader` | `noko/x-digest`, `riela/x-digest` | `[]` |
| x write | `noko-x-writer` | `noko/x-write`, `riela/x-gateway-write` | `[]` |
| instagram read | `noko-instagram-reader` | `noko/instagram-read`, `riela/instagram-gateway-read` | `[]` |
| instagram write | `noko-instagram-writer` | `noko/instagram-write`, `riela/instagram-gateway-write` | `[]` |

Both manifests specify id/name/version/min_noko_version/description, `platforms = ["darwin-arm64", "darwin-x64", "linux-arm64", "linux-x64"]` (`IMPL-03B-DR-03`), and tier-pinned actions. Instagram reader forbids write and cli-writer transitively; writer forbids read and cli-reader. Workflow arguments never select another executable.

## Module Status

| Module group | Path | Status | Tests |
|---|---|---|---|
| X core/CLI | `crates/plugins/x/{core,cli}` | NOT_STARTED | Pending |
| X read/adapters | `crates/plugins/x/read` | NOT_STARTED | Pending |
| X write | `crates/plugins/x/write` | NOT_STARTED | Pending |
| Instagram core/webhook/CLI | `crates/plugins/instagram/{core,webhook,cli,cli-reader,cli-writer}` | NOT_STARTED | Pending |
| Instagram tiers | `crates/plugins/instagram/{read,write}` | NOT_STARTED | Pending |

## Dependencies

| Feature | Depends On | Status |
|---|---|---|
| All tasks | Owner-authorized `IMPL-03B` (`p3b-01`, `p3b-02a`, `p3b-02b`) | Ready |
| X adapters and tiers | `p3b-03-plugin-x` (X core/CLI) | Ready |
| Instagram tiers | `p3b-04-plugin-instagram` (Instagram core/webhook/CLI) | Ready |

## Tasks and Completion Criteria

1. **X core/CLI**: implement group 1, credential and parser tests (`p3b-03-plugin-x`); pending.
2. **X reader/adapters** (depends 1): implement group 2 and manifest; prove operation and workflow parity with fixtures (`p3b-03-plugin-x`); pending.
3. **X writer** (depends 1): implement group 3 and isolated binary (`p3b-03-plugin-x`); pending.
4. **Instagram core/webhook/CLI**: implement group 4 and tests (`p3b-04-plugin-instagram`); pending.
5. **Instagram tiers** (depends 4): implement group 5 and manifest (`p3b-04-plugin-instagram`); pending.
6. **Integration** (depends 2,3,5): complete isolation, offline regression, crate-local Lean-invariant tests, and platform gates below; pending.

- [ ] All groups and their tier-pinned manifests implemented with design parity.
- [ ] D21 cases and test matrix pass; no live calls by default.
- [ ] Transitive architecture and crate-local Lean-invariant checks pass on both supported platforms.
- [ ] Locked build, clippy and offline nextest pass.

## Verification Matrix and Lean Traceability

`formal/NokoSpec/Plugins/SocialWebApple/SocialTierPolicy.lean`: `social_plugin_d20_loose_coupling_with_intraplugin` maps to transitive archtest for all four binaries; `confirm_gates_fail_closed` maps to Instagram pre-network confirmation tests. Verify all Lean theorems directly via crate-local offline unit and `proptest` suites (`noko-formal-harness` remains deferred outside `IMPL-03B` per `IMPL-03B-DR-05`).

| Input | Expected outcome |
|---|---|
| Reader closure contains writer or Instagram opposite CLI | archtest rejects |
| CRLF and LF split across chunks | each event emitted on completion |
| stream fails before headers | `NETWORK_FAILURE`, exit 9 |
| legacy queryTemplate with `providerFailure: "output"` | structured provider failure output; conflicting arguments rejected |
| workflow read/collect | `--retry 0`, bounded deadline |
| missing digest account | validation failure, no default |
| oversized collect payload / symlink download / >512 MiB upload | rejected before unsafe access |
| Instagram `literal:` | config invalid exit 3 |
| webhook `story_insights` | typed `StoryInsights` |
| mutation without `--yes` | exit 4 before config/network |
| rupload host mismatch, port, query or userinfo | reject before request |

```sh
CARGO_TERM_QUIET=true cargo fmt -- --check
CARGO_TERM_QUIET=true cargo clippy --workspace --all-targets -- -D warnings
CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run --workspace --locked
CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-archtest -p noko-release-units --locked
```

## Progress Log

### Session: 2026-11-28
**Tasks Completed**: Plan authored; implementation has not started.
**Tasks In Progress**: None. **Blockers**: Global D17/D21 prerequisite.

## Related Plans

- **Depends On**: Foundation/SDK workspace plans and global formal gate.
- **Related**: `impl-plans/active/p3-plugin-meta-tiktok.md`, `impl-plans/active/wave4-lean-social-tier.md`.
