# Resend and Thread Implementation Plan

**Status**: Ready (Owner-Authorized `IMPL-03B` — Delegated to Executable Child Plans `p3b-01`, `p3b-02a`, `p3b-07`, `p3b-08`)
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` sections 1, 1.4 (`IMPL-03B-DR-01..DR-05`), 3.1-3.2, 7.2(1), 8 (W4-D21-06/07), 9.2; `design-docs/specs/architecture.md` §3.8, §7.1; `design-docs/specs/dependencies.md`
**Created**: 2026-11-28
**Last Updated**: 2026-11-29

**`IMPL-03B` Owner Authorization & Reconciliation (`IMPL-03B-DR-01..DR-05`):** Scoped owner authorization in `architecture.md` §7.1 supersedes the prior global D17/D21 pre-implementation gate. Offline `--locked` crate selection (`IMPL-03B-DR-01`) uses cached `ring` + `subtle` + `zeroize` + `noko-cliargs` + `noko-httpx` + `noko-kinko` (`secrecy`/`hmac`/`sha2`/`clap` deferred). Both `noko-plugin.toml` manifests declare `platforms = ["darwin-arm64", "darwin-x64", "linux-arm64", "linux-x64"]` (`IMPL-03B-DR-03`). `noko-formal-harness` remains deferred outside `IMPL-03B`, replaced by crate-local offline and `proptest` Lean-invariant suites (`IMPL-03B-DR-05`). Execution is partitioned into `impl-plans/active/p3b-01-release-units-validation.md`, `impl-plans/active/p3b-02a-scaffold-social-messaging.md`, `impl-plans/active/p3b-07-plugin-resend.md`, and `impl-plans/active/p3b-08-plugin-thread.md`.

## Design Document Reference

Implement the complete Resend and Thread official plugins and standalone CLIs on macOS and Linux. Scope includes upstream command parity, the safety fixes below, manifests, and offline tests. Live services require explicit `NOKO_TEST_LIVE_<AREA>=1`. Other plugins and host integration are outside this plan.

## Modules

### 1. Resend core and model

Paths: `crates/plugins/resend/{core,model}`. Core owns typed errors and exit codes, operation descriptors, transport, credential resolution, retry and redirect policy, and Svix/Resend verification. Resolve explicit credential before `RESEND_API_KEY` or `--api-key-env`, then `noko-kinko` unless `--no-kinko`; honor `RESEND_BASE_URL`. Model uses explicit snake-case serde field names while preserving user map keys in headers, variables, properties and automation config; CLI stdout passes `serde_json::RawValue` verbatim.

```rust
pub fn allows_retry(method: Method, has_idempotency_key: bool) -> bool;
pub trait ResendTransport: Send + Sync {
    fn execute(&self, request: Request) -> Result<Response, ResendError>;
}
pub struct ResendError;
pub struct Request;
pub struct Response;
pub enum Method { Get, Post, Patch, Put, Delete }
```

- [ ] GET and caller-keyed POST/PATCH/PUT alone retry, at most three attempts against the original URL. DELETE and keyless writes never retry.
- [ ] `RefuseRedirects` for every mutation, including bodyless and keyed requests. DELETE and keyless writes use HTTP/1.1 only, no keep-alive pooling, and non-replayable bodies.
- [ ] GET follows at most 10 redirects, rejects userinfo and every HTTPS-to-HTTP downgrade, and strips Authorization, Proxy-Authorization, Cookie and Referer on changes to `(scheme, lowercase_host, effective_port)`.
- [ ] Verify `svix-*` and `webhook-*` signatures with HMAC-SHA256, constant-time `v1,<b64>` candidate matching and 300-second skew.
- [ ] Store secrets in protected types and redact active keys and `re_*` sentinels before truncation, including URL-encoded forms. Input keys never appear in stdout, stderr, errors, details or doctor. Only successful `api-keys create` and `webhooks create` may emit issued token or signing secret in verbatim stdout; `--redact-issued` suppresses those values. Debug, Display, stderr and errors always redact both sentinels.

### 2. Resend tiers and CLI

Paths: `crates/plugins/resend/{read,write,cli,cli-reader,cli-writer}`, `bins/noko-resend-{reader,writer}`. Implement all 43 read operations across domains, emails, audiences, contacts, broadcasts, API keys, webhooks, templates, segments and topics, and all 55 writes including send, batch, multipart CSV contact import, local validation, CRUD and `--idempotency-key`. The writer provides all 98 commands. Shared CLI resolves longest command-word prefix, suggests at most eight alternatives, and implements zero-network `doctor`, `commands`, help and version. Runtime command tables enforce capabilities as well as compile-time separation.

### 3. Thread core and models

Paths: `crates/plugins/thread/core`. Implement Threads API v1.0 at `https://graph.threads.com`, request/client/errors, form-encoded CreatePostRequest, scopes, webhook challenge/parser, and web intent URLs. `PageQuery` rejects simultaneous before and after and permits limits 0..=100; `ParseFields` validates allowed fields and preserves input order. Lenient models accept biography aliases, profile-picture aliases, string/integer Location.id, and string/object MediaReference. Parse spoiler and text styling ranges as `offset:length[:style+style]`.

```rust
pub struct PageQuery { pub before: Option<String>, pub after: Option<String>, pub limit: Option<u8> }
pub trait ParseFields { type Field; type Error; fn parse_fields(input: &str) -> Result<Vec<Self::Field>, Self::Error>; }
pub enum ThreadError { InvalidInput, Transport, Response }
```

Authenticated calls use `RefuseRedirects` to protect `access_token` query values; the retry-safe set is empty. Scrub active and URL-encoded secrets and `access_token`, `client_secret`, `input_token` in complete error text before truncation. Clean Rust stderr errors exit 1. Only the four token-exchange commands may emit tokens on stdout. Bind retained Thread environment variables only via internal compatibility lookup and reject conflicting canonical/legacy settings.

### 4. Thread tiers and CLI

Paths: `crates/plugins/thread/{read,write,cli,cli-reader,cli-writer}`, `bins/noko-thread-{reader,writer}`. Reader provides all 19 GET endpoints, `token-debug`, `scopes`, `auth-url`, `intent-post`, `intent-follow`, `webhook-verify`, `webhook-parse`. Writer provides `create`, `publish`, `repost`, `delete`, `hide-reply`, `unhide-reply`, `approve-reply`, `ignore-reply`, `oauth-exchange`, `token-long-lived`, `token-refresh`, `app-token`, and shared `scopes`. Reader and writer retain disjoint command tables.

### 5. Manifests and architecture

Create `crates/plugins/resend/noko-plugin.toml` with `read`/`write` pinned to corresponding reader/writer and workflow IDs `noko/resend-read`, `riela/resend-gateway-read`, `noko/resend-write`, `riela/resend-gateway-write`; Thread manifest analogously uses `noko/thread-read`, `riela/thread-gateway-read`, `noko/thread-write`, `riela/thread-gateway-write`. All actions use `host_scopes = []`; include id, name, version, min_noko_version, description, `platforms = ["darwin-arm64", "darwin-x64", "linux-arm64", "linux-x64"]` (`IMPL-03B-DR-03`), and explicit executables. Arguments cannot select a higher tier.

All plugin external workspace dependencies are limited to Layer 0 foundation and Layer 1 SDK. Approved same-plugin edges form an acyclic DAG from core/model to tier and CLI crates; no sibling plugins or Layer 2/4/5/6 dependencies. Resend reader forbids reachable resend-write and resend-cli-writer; writer forbids resend-cli-reader. Thread reader forbids thread-write and thread-cli-writer; writer forbids thread-read and thread-cli-reader. `noko-archtest` checks transitive closure, host isolation and runtime capability tables. All crates inherit `unsafe_code = "forbid"`. Binaries snapshot immutable `EnvMap` once and inject dependencies; libraries never read process environment and default test dependencies fail closed. D12/D14 prohibit legacy terminology in user-facing names, descriptions, diagnostics and help; aliases above are compatibility identifiers only.

## Module Status

| Group | Path | Status | Tests |
|---|---|---|---|
| Resend core/model | `crates/plugins/resend/{core,model}` | NOT_STARTED | Pending |
| Resend tiers | `crates/plugins/resend/{read,write,cli,cli-reader,cli-writer}` | NOT_STARTED | Pending |
| Thread core | `crates/plugins/thread/core` | NOT_STARTED | Pending |
| Thread tiers | `crates/plugins/thread/{read,write,cli,cli-reader,cli-writer}` | NOT_STARTED | Pending |
| Manifests/bins | `crates/plugins/{resend,thread}/noko-plugin.toml`, `bins/` | NOT_STARTED | Pending |

## Dependencies

| Feature | Depends On | Status |
|---|---|---|
| All tasks | Global D17/D21 gate, foundation and SDK | Pending |
| Tier/CLI work | Corresponding core and model | Pending |
| Architecture and integration tests | Both tier and manifest implementations | Pending |

## Tasks

1. **Core/model** (parallel by plugin): implement Resend and Thread contracts and offline unit tests. Completion: model and transport cases below pass.
2. **Tiers and CLI** (after task 1): implement full catalogs, isolated crates and command tables. Completion: command counts, output and capability tests pass.
3. **Manifests and architecture** (after task 2): wire dual execution and test transitive isolation and D12/D20. Completion: manifests and archtest pass.
4. **Verification** (after tasks 1-3): run offline tests, lint, build and formal differential checks on macOS and Linux; record results and opt-in live tests separately.

## Test Matrix and Formal Traceability

`formal/NokoSpec/Plugins/SocialWebApple/SocialTierPolicy.lean`: map `social_plugin_d20_loose_coupling_with_intraplugin` to legal and forbidden transitive edges; `resend_delete_and_keyless_never_retry` to retry cases; `resend_mutations_never_redirect` to all mutation methods. Verify all Lean theorems directly via crate-local offline unit and `proptest` suites (`noko-formal-harness` remains deferred outside `IMPL-03B` per `IMPL-03B-DR-05`).

| Input | Expected outcome |
|---|---|
| DELETE with or without key, dispatched failure | Exactly one dispatch, no retry |
| Keyless POST/PATCH/PUT failure | Exactly one dispatch; HTTP/1.1, no pooling, non-replay body |
| Keyed mutation receives 307/308 | Redirect refused, no second target dispatch |
| GET same-host HTTPS to HTTP | Refused before sending credentials |
| GET cross-origin redirect | Sensitive headers removed; userinfo rejected |
| User map containing mixed-case keys | Keys preserved byte-for-byte |
| Input key and issued secret sentinels, with and without `--redact-issued` | Input never printed; issued secret only permitted success stdout and suppressed by flag |
| Thread authenticated redirect with `access_token` | Refused without second request or token leak |
| Thread before and after or limit 101 | Invalid input; no network |
| Thread malformed fields, lenient aliases and styling ranges | Deterministic validation and preserved values |
| Svix valid, stale and invalid candidate signatures | Accept valid only; constant-time comparison and skew enforced |

## Completion Criteria

- [ ] Full design sections 3.1-3.2, W4-D21-06/07 and manifests implemented; all command and safety cases pass.
- [ ] D20 transitive isolation, D12 naming, secret redaction, fail-closed injection and crate-local Lean-invariant tests pass.
- [ ] macOS and Linux build, clippy and offline nextest pass; live tests remain opt-in.

## Verification Commands

```sh
CARGO_TERM_QUIET=true cargo fmt -- --check
CARGO_TERM_QUIET=true cargo clippy --workspace --all-targets -- -D warnings
CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run --workspace --locked
CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-archtest -p noko-release-units --locked
```

## Progress Log

### Session: 2026-11-28
**Tasks Completed**: Plan authored; implementation not started.
**Blockers**: Global Phase 3 prerequisite remains pending.

## Related Plans

- `impl-plans/active/wave4-plans-messaging-web.md` (parent); `impl-plans/active/wave4-lean-social-tier.md` (formal specification).
