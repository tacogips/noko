# Wave 4 Child Plan: Phase 3 Messaging, Web, and Relay Official Plugins (Resend, Thread, Web, Webhooky)

**Plan ID**: `wave4-plans-messaging-web`
**Status**: Ready
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` (§1, §3.1-§3.2, §4.1-§4.2, §7.2 items 1-3, §8 `W4-D21-06`..`W4-D21-09`, §9.2), `design-docs/specs/decisions.md` (D1-D21)
**Depends On**: None (Wave 1)
**Write Paths**:
- `impl-plans/active/p3-plugin-resend-thread.md`
- `impl-plans/active/p3-plugin-web-webhooky.md`
- `impl-plans/active/wave4-plans-messaging-web.md`
**Shared Paths**: None
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent & Repository Context

Author two complete, execution-ready Phase 3 Rust implementation plans under `impl-plans/active/` governing the two Messaging and two Web/Event-Relay official plugins of `noko` (D1-D21):

1. `impl-plans/active/p3-plugin-resend-thread.md` — specifies `crates/plugins/resend` (`bins/noko-resend-{reader,writer}`) and `crates/plugins/thread` (`bins/noko-thread-{reader,writer}`) as D20 official plugins + standalone CLIs with compile-time tier isolation and D21 remediations (`W4-D21-06`, `W4-D21-07`).
2. `impl-plans/active/p3-plugin-web-webhooky.md` — specifies `crates/plugins/web` (`bins/noko-web`, including the connector-level Public-Web SSRF IP Guard and `noko/web-collect`) and `crates/plugins/webhooky` (`bins/noko-webhooky`, native Rust WebSocket client + formally verified inbound HMAC/replay verifier) with D21 remediations (`W4-D21-08`, `W4-D21-09`).

Both deliverables are **Rust implementation plans** (without Rust function bodies) that remain in `impl-plans/active/` for Phase 3 Rust execution after the global D17/D21 gate passes.

## Explicit Non-Goals & Forbidden Paths

- **PLANNING PHASE ONLY**: Do NOT create or edit Rust files under `src/` or `crates/`, and do NOT edit `Cargo.toml`, `mise.toml`, `AGENTS.md`, `CLAUDE.md`, `impl-plans/README.md`, `formal/`, or `design-docs/specs/*`.
- Do NOT write to read-only reference repos `/Users/taco/gits/tacogips/vemna` or `/Users/taco/gits/tacogips/riela`.
- Do NOT create or reference external Q&A files (`design-docs/user-qa/*`, `design-docs/qa/*`, `qa-index`).
- Do NOT write full Rust function bodies; pin only crate/module layouts, public trait/type/error signatures, D20 manifests, invariants, task dependencies, and test/verification matrices.
- **D12**: Zero `"gateway"` in user-facing CLI names, help text, error prose, logs, or `noko-plugin.toml` descriptions (allow only upstream path references, internal `env.rs`/`compat.rs` lookup keys, and legacy `riela/*` workflow aliases).
- Write strictly in English without emojis or private email addresses (`@tacogips.me`).

## Reference Patterns to Imitate

- Accepted Wave 4 design (authoritative source): `design-docs/specs/design-plugins-social-web-apple.md` §1.1-§1.3, §3.1-§3.2, §4.1-§4.2, §7.2(1)-(3), §8 (`W4-D21-06`..`W4-D21-09`), §9.2.
- Existing repository Rust plan style: `impl-plans/templates/plan-template.md`, `impl-plans/active/p1-gatewaykit-graphql.md`, `impl-plans/active/p0-foundation-http-retry.md`.
- Read-only upstream references:
  - Resend & Thread: `/Users/taco/gits/tacogips/vemna/impl-plans/active/p3-resend-{core,models,cli,amendments}.md` (or `completed/`), `p3-thread{,-amendments}.md`, `design-docs/specs/notes.md` (RUN-12 §3-§4).
  - Web & Webhooky: `/Users/taco/gits/tacogips/vemna/impl-plans/active/p3-web{,-amendments}.md`, `p3-webhooky.md`, `/Users/taco/gits/tacogips/riela/Sources/RielaCLI/{PublicWebHTTP,PublicWebReader,ProductionNodeAdapter+WebCollect,EventLiveServe+Webhooky}.swift`.

## Exact File-Level Deliverables & Required Content

### 1. `impl-plans/active/p3-plugin-resend-thread.md` (Target: 350-550 lines, MAX 1,000 lines, <= 8 module groups, <= 10 tasks)

Must cover **100% of Resend and Thread** from design §1, §3.1, §3.2, §7.2(1), and `W4-D21-06`..`W4-D21-07`:
- **D20 Crate Topology, Manifests & Compile-Time Isolation**:
  - Resend: `crates/plugins/resend/{core,model,read,write,cli,cli-reader,cli-writer}`, `bins/noko-resend-reader` (43 read commands, forbids `resend-write`, `resend-cli-writer`), `bins/noko-resend-writer` (98 commands = 43 read + 55 write, forbids `resend-cli-reader`), `crates/plugins/resend/noko-plugin.toml` (`noko/resend-{read,write}`, `riela/resend-gateway-{read,write}`, `host_scopes = []`).
  - Thread: `crates/plugins/thread/{core,read,write,cli,cli-reader,cli-writer}`, `bins/noko-thread-reader` (19 GETs + `token-debug` + local commands, forbids `thread-write`, `thread-cli-writer`), `bins/noko-thread-writer` (12 write/token commands + shared `scopes`, forbids `thread-read`, `thread-cli-reader`), `crates/plugins/thread/noko-plugin.toml` (`noko/thread-{read,write}`, `riela/thread-gateway-{read,write}`, `host_scopes = []`).
  - External workspace deps restricted strictly to Layer 0/1; approved acyclic intra-plugin DAG; `EnvMap` composition-root isolation; `unsafe_code = "forbid"`.
- **Resend Contracts & D21 Remediations (`W4-D21-06`)**:
  - `allows_retry(method, has_idempotency_key)` true ONLY for `GET` or keyed `POST`/`PATCH`/`PUT` (`MaxAttempts = 3` against original URL); keyless writes and ALL `DELETE` requests never retry.
  - `RefuseRedirects` on ALL mutating methods (bodyless or body-bearing); protected non-retryable writes (`DELETE`, keyless `POST`/`PATCH`/`PUT`) over HTTP/1.1-only transport with keep-alive pooling disabled and non-replayable bodies.
  - Authenticated `GET` redirects: max 10 hops, reject userinfo, refuse ALL HTTPS->HTTP downgrades, strip `Authorization`/`Proxy-Authorization`/`Cookie`/`Referer` on cross-origin `(scheme, lowercase_host, effective_port)` hops.
  - Typed `serde` models preserving user-supplied map keys verbatim; verbatim `serde_json::RawValue` CLI stdout; Svix/Resend webhook verifier (`svix-*`/`webhook-*`, 300s skew, constant-time `v1,<b64>`); dual-sentinel secret policy (`OQ-RUN12-3` verbatim stdout ONLY on `api-keys create`/`webhooks create` with opt-in `--redact-issued`, input keys never printed anywhere including `doctor`).
- **Thread Contracts & D21 Remediations (`W4-D21-07`)**:
  - Meta Threads API `v1.0` (`https://graph.threads.com`), compile-time reader/writer isolation, `RefuseRedirects` on all authenticated calls (preventing `access_token` query leaks), empty retry-safe set, `PageQuery` (`before`+`after` rejected, `0..=100`), `ParseFields`, lenient response models, spoiler/styling range parsers, clean Rust stderr errors scrubbing `access_token`/`client_secret`/`input_token`, stdout token emission strictly restricted to the 4 token-exchange commands.
- **Lean 4 Traceability & Test Matrix**: Map to `formal/NokoSpec/Plugins/SocialWebApple/SocialTierPolicy.lean`; explicit `input -> expected outcome` cases for `DELETE` non-retry, mutation redirect refusal, HTTP/1.1 non-replay transport, HTTPS->HTTP downgrade refusal, user map key preservation, dual-sentinel `--redact-issued`, Thread redirect refusal, and `CARGO_TERM_QUIET=true` nextest/clippy/archtest commands.

### 2. `impl-plans/active/p3-plugin-web-webhooky.md` (Target: 400-600 lines, MAX 1,000 lines, <= 8 module groups, <= 10 tasks)

Must cover **100% of Web and Webhooky** from design §1, §4.1, §4.2, §7.2(2)-(3), and `W4-D21-08`..`W4-D21-09`:
- **D20 Crate Topology & Manifests**:
  - Web: `crates/plugins/web/{core,scrape,strategy,store,rest,llm,learn,collect,cli}` + `bins/noko-web` + `crates/plugins/web/noko-plugin.toml` (`collect` -> `["noko/web-collect", "riela/web-collect"]`, `fetch` -> `["noko/web-fetch"]`, `rest` -> `["noko/web-rest"]`, `strategy` -> `["noko/web-strategy"]`, `host_scopes = []`). Zero compile-time dependency on `noko-ai-agents` (`acp` LLM mode uses `noko-procrun` + `noko-acp`).
  - Webhooky: `crates/plugins/webhooky/{core,stream,verify,cli}` + `bins/noko-webhooky` + `crates/plugins/webhooky/noko-plugin.toml` (`stream` -> `["noko/webhooky-stream"]`, `verify` -> `["noko/webhooky-verify"]`). `noko-events` supervises `noko-webhooky stream` via `noko-procrun` with zero Layer 5 compile-time dep on `crates/plugins/webhooky`.
- **Web Contracts & D21 Remediations (`W4-D21-08`)**:
  - Dedicated `noko/web-collect` (`noko-web collect`): `version: "1"` or omitted, keys subset of `["options", "context", "action"]`, 8 MiB config/output caps, `action = "compact-state"` (index-only, zero network, returns `web-collection-state` + `when: { always: true }`) vs `action = "collect"` (budget check `8_000_000 - context_bytes - 64`, deadline `min(step_deadline - 2s, now + 120s)`, HTTPS-only, `blocked_hosts <= 20`, max 3 redirects, 2 MiB/8 MiB body cap, returns `web-collection` + `when: { always: true }`).
  - Connector-level default-ON Public-Web SSRF IP Guard: exact 15 IPv4 CIDR blocklist ranges (including `192.0.0.9`/`192.0.0.10` exception), IPv6 blocklist + IPv4-mapped IPv6 (`::ffff:0:0/96`) unwrap, `1 <= addrs.len() <= 128` all-public + dial-time IP pinning + post-connect peer-IP re-check + every redirect hop re-validated; guarded local browser proxy (`playwright`, `agent-browser`) mediating initial navigation + redirects + subresources (fail closed `SsrfPolicyError::UnguardableBackend` if unavailable); **unconditional workflow rejection of hosted scrapers (`firecrawl`, `zenrows`, `kitesurf`, failing closed with `SsrfPolicyError::UnguardableDelegatedBackend`) and `--allow-private-network`** (standalone CLI preserves hosted scrapers and explicit opt-in).
  - Distinct `rest` (single dispatch, zero retries, `RefuseRedirects`, HTTP/1.1 no-keepalive, 16 MiB cap, exit 0 by default for received HTTP status or exit 5 with `--fail-on-http-error`) vs `fetch` (cross-origin `Referer`/`Authorization`/`Proxy-Authorization`/`X-API-Key`/`Cookie` strip, standalone API-keyed backends refuse all cross-origin redirects), XML DTD/entity rejection, `serde_json::Number`, exit 2 CLI usage, SQLite strategy store (`noko-sqlitex`).
- **Webhooky Contracts & D21 Remediations (`W4-D21-09`)**:
  - Native Rust `tokio-tungstenite` + `rustls` WebSocket `/_ws/{fetchUuid}` (unblocking `OQ-RUN12-1`, 8 MiB frame cap, `Authorization: Bearer <key>:<secret>` header default, verbatim `serde_json::RawValue`, close `1008` -> terminal exit 4 stopping `noko-events` retries, `1000`/`1001` clean/reconnect, bounded backoff `min(initial * 2^min(attempt - 1, 20), max)`).
  - Inbound `noko-plugin-webhooky-verify` (explicitly distinct from `noko-events` relay deduplication): fixed per-source `SignatureProfile` (`SvixV1` dot-free `delivery_id` vs `TimestampBodyV1` `delivery_id = None`), exact check order `(1) validFraming -> .invalidMessageFraming`, `(2) |now - msg.timestamp| <= max_skew_secs (300s) -> .timestampOutOfSkew`, `(3) constant-time "v1" HMAC match -> .invalidSignature`, verifier-derived replay identity, mandatory shared atomic cross-invocation replay store (`NOKO_PLUGIN_STATE_DIR/replay.sqlite3` via `noko-sqlitex` WAL + `BEGIN IMMEDIATE` or `noko-flock`) in workflow mode, `retention_secs >= 2 * max_skew_secs` (default 600s), prune only `expires_at < now`, fail closed (`ReplayStoreUnavailable`/`ReplayCacheSaturated`, exit 5) without evicting live entries, `--no-replay-check` rejected fail-closed when `NOKO_PLUGIN_ID` is present.
- **Lean 4 Traceability & Test Matrix**: Map to `formal/NokoSpec/Plugins/SocialWebApple/WebPublicIpGuard.lean` and `formal/NokoSpec/Plugins/SocialWebApple/WebhookySecurity.lean`; include `input -> expected outcome` cases for IPv4/IPv6/IPv4-mapped SSRF, browser proxy subresource blocking, hosted-scraper workflow rejection, `compact-state` non-index rejection, `rest --fail-on-http-error`, Webhooky close `1008` exit 4, framing/skew/MAC error order, cross-process replay rejection, saturation fail-closed, and `CARGO_TERM_QUIET=true` nextest/clippy/archtest commands.

## Key Pitfalls & Edge Cases

- Do NOT admit hosted scrapers in workflow mode under any operator flag or attestation (`W4-DR-01`).
- Do NOT conflate `noko-events` relay-stream deduplication with inbound `noko-webhooky verify` HMAC + replay verification (`W4-DR-03`).
- Do NOT allow `--no-replay-check` or absent replay store when `NOKO_PLUGIN_ID` is present.
- Keep both plans strictly <= 1,000 lines, <= 8 module groups, <= 10 tasks, with zero Rust function bodies and D17 prerequisite header.

## Edit Safety & Drift Protocol

- Read `design-docs/specs/design-plugins-social-web-apple.md` (§1, §3, §4, §7.2(1)-(3), §8) fresh before writing.
- Modify ONLY the three declared `writePaths`; update only this plan's Progress Log after verification succeeds.

## Tasks

### TASK-001: Author `impl-plans/active/p3-plugin-resend-thread.md`
**Status**: Completed
**Parallelizable**: Yes
**Deliverables**: `impl-plans/active/p3-plugin-resend-thread.md`

### TASK-002: Author `impl-plans/active/p3-plugin-web-webhooky.md`
**Status**: Completed
**Parallelizable**: Yes
**Deliverables**: `impl-plans/active/p3-plugin-web-webhooky.md`

## Completion Criteria

- [x] `impl-plans/active/p3-plugin-resend-thread.md` exists, follows `impl-plans/templates/plan-template.md`, stays <= 1,000 lines (<= 8 module groups, <= 10 tasks), covers 100% of design §3.1-§3.2 + `W4-D21-06`..`07` + `SocialTierPolicy.lean` traceability, and contains zero Rust function bodies.
- [x] `impl-plans/active/p3-plugin-web-webhooky.md` exists, follows `impl-plans/templates/plan-template.md`, stays <= 1,000 lines (<= 8 module groups, <= 10 tasks), covers 100% of design §4.1-§4.2 + `W4-D21-08`..`09` + `WebPublicIpGuard.lean`/`WebhookySecurity.lean` traceability, and contains zero Rust function bodies.
- [x] Both plans pass D12/D20 hygiene, zero external Q&A references, zero emojis, zero private emails.
- [x] Only declared `writePaths` were created/modified; Progress Log below is updated.

## Verification Commands & Required Evidence

Run in foreground from `/Users/taco/gits/tacogips/noko-wave4`:
```bash
wc -l impl-plans/active/p3-plugin-resend-thread.md impl-plans/active/p3-plugin-web-webhooky.md
! rg -n -i 'user-qa|qa-index|design-docs/qa|@tacogips\.me' impl-plans/active/p3-plugin-resend-thread.md impl-plans/active/p3-plugin-web-webhooky.md
rg -n 'SocialTierPolicy|allows_retry|RefuseRedirects|--redact-issued|PageQuery|access_token' impl-plans/active/p3-plugin-resend-thread.md
rg -n 'WebPublicIpGuard|WebhookySecurity|compact-state|UnguardableDelegatedBackend|--fail-on-http-error|SignatureProfile|ReplayCacheSaturated|--no-replay-check|1008' impl-plans/active/p3-plugin-web-webhooky.md
```
Expected evidence: both line counts <= 1,000; Q&A/private-email scan exits 0 (zero matches); anchor greps exit 0 confirming every required contract and Lean traceability link.

## Progress Log

### Session: 2026-11-28 (Step 4 Plan Authoring)
**Tasks Completed**: Child plan specification authored.
**Notes**: Ready for Wave 1 parallel execution; refined line 69 (`W4-PLAN-02`) to name `SsrfPolicyError::UnguardableDelegatedBackend` explicitly for workflow hosted-scraper rejection.

### Session: 2026-11-28 (Step 6 Implementation)
**Tasks Completed**: TASK-001 and TASK-002; both Phase 3 plans authored.
**Verification**: Four prescribed size, hygiene and anchor checks passed; logs are retained in plan-local evidence.
**Notes**: Formal review and workflow finalization remain downstream. Phase 3 Rust execution remains gated by D17/D21.
