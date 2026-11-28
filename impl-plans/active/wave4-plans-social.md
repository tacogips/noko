# Wave 4 Child Plan: Phase 3 Social Official Plugins (X, Instagram, Meta Marketing, TikTok Business)

**Plan ID**: `wave4-plans-social`
**Status**: Ready
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` (§1, §2.1-§2.4, §7.2 item 1, §8 `W4-D21-01`..`W4-D21-05`, §9.2), `design-docs/specs/decisions.md` (D1-D21)
**Depends On**: None (Wave 1)
**Write Paths**:
- `impl-plans/active/p3-plugin-x-instagram.md`
- `impl-plans/active/p3-plugin-meta-tiktok.md`
- `impl-plans/active/wave4-plans-social.md`
**Shared Paths**: None
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent & Repository Context

Author two complete, execution-ready Phase 3 Rust implementation plans under `impl-plans/active/` governing the four Social official plugins of `noko` (Rust + GPUI port of `riela` & `vemna` under decisions D1-D21):

1. `impl-plans/active/p3-plugin-x-instagram.md` — specifies `crates/plugins/x` (`bins/noko-x-{reader,writer}`) and `crates/plugins/instagram` (`bins/noko-instagram-{reader,writer}`) as D20 loosely-coupled official plugins (`noko-plugin.toml` + standalone CLIs) with compile-time tier isolation and D21 defect remediations (`W4-D21-01`..`W4-D21-03`).
2. `impl-plans/active/p3-plugin-meta-tiktok.md` — specifies `crates/plugins/meta-marketing` (`bins/noko-meta-marketing-{reader,writer,deleter,trusted-head-broker}`) and `crates/plugins/tiktok-business` (`bins/noko-tiktok-business-{reader,writer}`) as D20 loosely-coupled official plugins with 4-way / 2-way compile-time tier isolation and D21 defect remediations (`W4-D21-04`..`W4-D21-05`).

Both deliverables are **Rust implementation plans** (architectural and interface specifications without Rust function bodies) that remain in `impl-plans/active/` for Phase 3 Rust execution after the global D17/D21 gate passes.

## Explicit Non-Goals & Forbidden Paths

- **PLANNING PHASE ONLY**: Do NOT create or edit Rust files under `src/` or `crates/`, and do NOT edit `Cargo.toml`, `mise.toml`, `AGENTS.md`, `CLAUDE.md`, `impl-plans/README.md`, `formal/`, or `design-docs/specs/*`.
- Do NOT write to read-only reference repos `/Users/taco/gits/tacogips/vemna` or `/Users/taco/gits/tacogips/riela`.
- Do NOT create or reference external Q&A files (`design-docs/user-qa/*`, `design-docs/qa/*`, `qa-index`).
- Do NOT write full Rust function bodies; pin only crate/module layouts, trait/type/error signatures, D20 manifests, behavioral invariants, task dependencies, and test/verification matrices.
- **D12**: Zero occurrences of `"gateway"` in any user-facing CLI name, `--help` prose, SDL header, `noko-plugin.toml` description, or error message (allow only references to upstream `vemna`/`riela` paths, retained internal `env.rs`/`compat.rs` lookup keys, and legacy `riela/*` workflow aliases).
- **D20**: Use `"plugin"` terminology throughout (never `"addon"` except when naming retained legacy `riela` compatibility fields/paths).
- Write strictly in English without emojis or private email addresses (`@tacogips.me`).

## Reference Patterns to Imitate

- Accepted Wave 4 design (authoritative source): `design-docs/specs/design-plugins-social-web-apple.md` §1.1-§1.3, §2.1-§2.4, §7.2(1), §8 (`W4-D21-01`..`W4-D21-05`), §9.2.
- Existing repository Rust implementation plan conventions: `impl-plans/templates/plan-template.md`, `impl-plans/active/p1-gatewaykit-graphql.md` (body-free public signatures, `EnvMap` composition-root isolation, D12/D20 hygiene, module status table, verification matrix), `impl-plans/active/p0-foundation-fs-flock.md` (D17 gate header).
- Read-only upstream references for 100% capability parity:
  - X: `/Users/taco/gits/tacogips/vemna/impl-plans/completed/p3-x-{core,operations,cli}.md`, `/Users/taco/gits/tacogips/riela/Sources/RielaCLI/{ContainerGatewayAddonExecutor,ProductionNodeAdapter+XGatewaySDKAddon,ProductionNodeAdapter+XCollect,ProductionNodeAdapter+XDigest,XGatewayProviderFailureMode}.swift`.
  - Instagram: `/Users/taco/gits/tacogips/vemna/impl-plans/active/p3-instagram{,-amendments}.md` (or `completed/`), `/Users/taco/gits/tacogips/vemna/design-docs/specs/design-run13.md`.
  - Meta Marketing: `/Users/taco/gits/tacogips/vemna/impl-plans/active/p3-meta-marketing-{graph-reader,journal-broker,writer,amendments}.md` (or `completed/`).
  - TikTok Business: `/Users/taco/gits/tacogips/vemna/impl-plans/active/p3-tiktok-business{,-amendments}.md` (or `completed/`).

## Exact File-Level Deliverables & Required Content

### 1. `impl-plans/active/p3-plugin-x-instagram.md` (Target: 350-550 lines, MAX 1,000 lines, <= 8 module groups, <= 10 tasks)

Must cover **100% of X and Instagram** from design §1, §2.1, §2.2, §7.2(1), and `W4-D21-01`..`W4-D21-03`:
- **D20 Crate Topology, Manifests & Compile-Time Isolation**:
  - X: `crates/plugins/x/{core,read,write,cli}` + `bins/noko-x-reader` (forbids `noko-plugin-x-write`) + `bins/noko-x-writer` (forbids `noko-plugin-x-read`; rejects queries, `stream`, `collect`, `digest`, `sdk-query` with `UNSUPPORTED`, exit 10) + `crates/plugins/x/noko-plugin.toml` (`read` -> `["noko/x-read", "riela/x-gateway-read", "riela/x-gateway-reader"]`, `collect` -> `["noko/x-collect", "riela/x-collect"]`, `digest` -> `["noko/x-digest", "riela/x-digest"]`, `write` -> `["noko/x-write", "riela/x-gateway-write"]`, `host_scopes = []`).
  - Instagram: `crates/plugins/instagram/{core,read,write,webhook,cli,cli-reader,cli-writer}` + `bins/noko-instagram-reader` (forbids `instagram-write`, `instagram-cli-writer`) + `bins/noko-instagram-writer` (forbids `instagram-read`, `instagram-cli-reader`) + `crates/plugins/instagram/noko-plugin.toml` (`read`/`write` canonical + legacy `riela/instagram-gateway-{read,write}`, `host_scopes = []`).
  - External workspace deps restricted strictly to Layer 0 (`crates/foundation/*`) and Layer 1 (`crates/sdk/*`); approved acyclic intra-plugin DAG only; zero `std::env` in library crates (`EnvMap` injected from `bins/*/src/main.rs`); `unsafe_code = "forbid"`.
- **X Contracts & D21 Remediations (`W4-D21-01`, `W4-D21-02`)**:
  - Error/exit code table (2..10), `gqlscan`, embedded SDL + capability table, OAuth 1.0a (RFC 5849) + OAuth 2.0 PKCE loopback (`noko-oauth` + `noko-kinko`), `UserMemory` (`X_GW_USER_MEMORY_JSON[_n]`/`_PARTS`), all 82 queries + 65 mutations + chunked `INIT`/`APPEND`/`FINALIZE`/`STATUS` uploads + `stream` (`sample`/`filtered`, `max_events` 1..=1000 default 100, `duration` 1s..=86400s default 30s).
  - Workflow adapter engines owned strictly by `noko-x-reader`: (a) `riela/x-gateway-read` (`version: "1"` or omitted, `config.operation` + `legacyDocumentByteLimit` OR legacy `config.queryTemplate` forbidding `arguments`/`selection`/`select`, `config.providerFailure` `"fail" | "output"`, `{ok: true, data}` unwrapping to `xGateway.data`), (b) `riela/x-gateway-reader` (`{operation, arguments, select, postprocess, userCache, usageCache, usageScope}`, `config.providerFailure`, strict reader env allowlist, `NOKO_PLUGIN_STATE_DIR` caches), (c) `noko/x-read` supporting both forms, (d) workflow retry ownership fixed to `--retry 0` (standalone CLI retries `GET` only), (e) `noko/x-collect` (`XLookupCollection` + `XAuthorCollector`, 8 MiB caps, `accountMe == options.expected`, 11s `searchEndLag`, 6 MiB post cap, `fresh_head_receipt`, author sampling), (f) `noko/x-digest` all 5 ops (`read-state`, `normalize-fetched-posts`, `validate-summary-output`, `persist-state`, `no-digest-output`; `F5` fix failing closed when no account username configured — zero `@tacogips` default).
  - Byte-level `\r\n` and `\n` stream splitting; pre-response stream transport failure -> `NETWORK_FAILURE` (exit 9); `noko-fsafe` (`O_NOFOLLOW`, root-pinned atomic rename) for media/OpenAPI downloads and digest file state; default 512 MiB upload cap; `RefuseRedirects` on authenticated calls; `runtime: "rust"` + D12 prose.
- **Instagram Contracts & D21 Remediations (`W4-D21-03`)**:
  - Strict TOML subset config rejecting unknown keys/tables/duplicate IDs and rejecting `literal:<value>` plaintext secrets in production configs (`CONFIG_INVALID`, exit 3; require `env:`/`kinko:`), Graph API `v26.0` Facebook/Instagram login, `safeCursor` regex `^[A-Za-z0-9_=-]+$`, empty retry-safe set + `RefuseRedirects`, strict `rupload.facebook.com` URI validation, pre-config/network `--yes` mutation gate (`CONFIRMATION_REQUIRED`, exit 4), 262,144-byte JSON input cap + 5 messaging allowlists + count bounds, 1 MiB constant-time HMAC-SHA256 webhook verifier decoding `story_insights` to typed `InstagramWebhookField::StoryInsights` (`F11`).
- **Lean 4 Traceability & Test Matrix**: Map to `formal/NokoSpec/Plugins/SocialWebApple/SocialTierPolicy.lean`; include concrete `input -> expected outcome` test cases covering tier isolation, CRLF streaming, pre-response failure, `x-gateway-read` `queryTemplate` + `providerFailure: "output"`, `--retry 0`, `x-digest` unset-account failure, `literal:` rejection, `story_insights`, `--yes` gate, and `rupload` URI checks, plus `CARGO_TERM_QUIET=true` nextest/clippy/archtest verification commands.

### 2. `impl-plans/active/p3-plugin-meta-tiktok.md` (Target: 350-550 lines, MAX 1,000 lines, <= 8 module groups, <= 10 tasks)

Must cover **100% of Meta Marketing and TikTok Business** from design §1, §2.3, §2.4, §7.2(1), and `W4-D21-04`..`W4-D21-05`:
- **D20 Crate Topology, Manifests & Compile-Time Isolation**:
  - Meta Marketing: `crates/plugins/meta-marketing/{core,catalog,read,deleter,trustedhead,journal,write,cli-reader,cli-deleter,cli-writer,cli-broker}` + 4 binaries (`noko-meta-marketing-{reader,writer,deleter,trusted-head-broker}`) with exact 4-way pairwise transitive isolation (`reader` forbids `write`/`deleter`/`journal`/`trustedhead`; `deleter` forbids `read`/`write`/`journal`/`trustedhead`; `broker` forbids `core`/`read`/`write`/`deleter`/`journal` and is **never** registered in `noko-plugin.toml`; `writer` forbids `read`/`deleter`).
  - TikTok Business: `crates/plugins/tiktok-business/{core,read,write,cli-reader,cli-writer}` + `bins/noko-tiktok-business-{reader,writer}` + `noko-plugin.toml` (`read`/`write` canonical + legacy `riela/tiktok-business-gateway-{read,write}`, `host_scopes = []`).
- **Meta Marketing Contracts & D21 Remediations (`W4-D21-04`)**:
  - Compile-time projected per-tier catalog tables (`meta-capabilities.json`), `GraphPath`/`GraphQuery`, 4 MiB cap, `SecureLocalFile` (`noko-fsafe`, 1 MiB cap, `O_NOFOLLOW`, atomic replace + dir fsync), duplicate-key JSON scanner, `MutationPolicy` + `SpendSafety` V1 (`verifiedNonBillableTest` + `0` liability cents), schema v3 `DurableMutationJournal` + `BrokeredJournal` CAS, Plan v5 (900s) -> Confirm (`--confirm-account`) -> Apply (`prepared -> inFlight`, single POST, `3xx`/ambiguity -> `outcomeUnknown` exit 70) -> Reconcile, paused builders (`status=PAUSED`), 64 KiB streaming multipart upload with per-chunk `fstat` identity check, `F2` fix rejecting unjournaled `graph post --apply true` with `policyDenied` (exit 6) BEFORE credential resolution or HTTP, `RefuseRedirects` on writer + deleter, distinct-UID broker OS contract (`0700` state-dir, `0750` socket-dir, `0660` socket, `LOCAL_PEERCRED`/`SO_PEERCRED`, denial stderr line exit 2), and exact 7-priority reader GET retry table (`CauseTimeout`/`Offline` before `StageDNS`/`StageTLS`).
- **TikTok Business Contracts & D21 Remediations (`W4-D21-05`)**:
  - Pinned origin `https://business-api.tiktok.com/open_api/v1.3/`, no env proxies/cookies, `RefuseRedirects`, 8 MiB streaming cap, 30s/45s deadlines, `noko-fsafe` 65,536-byte report file read with before/after `fstat`, duplicate-key JSON scanner, 6 GET reads (`<= 31`-day report range via injected `Clock`) + 3 POST status mutations (`capability -> op allowlist -> advertiser allowlist -> MANUAL family -> credential -> transport`, `--confirm-status == --status`, `allow_partial_success = false` for ad groups), deterministic 7-priority retry table where `CauseTimeout` at ANY stage (including `StageDNS`/`StageConnect`) classifies as Unknown Transient and NEVER retries writes, direct `(data, request_id)` core executor return, and verbatim + URL-escaped credential redaction.
- **Lean 4 Traceability & Test Matrix**: Map to `formal/NokoSpec/Plugins/SocialWebApple/SocialTierPolicy.lean`; include concrete `input -> expected outcome` cases for 4-way isolation, `F2` direct apply denial, `SpendSafety` non-zero/billable denial, `outcomeUnknown` reconcile, distinct-UID broker permissions, `(StageDNS, CauseTimeout)` single write attempt, URL-escaped secret redaction, and `CARGO_TERM_QUIET=true` nextest/clippy/archtest commands.

## Key Pitfalls & Edge Cases

- Do NOT invent Rust function bodies or copy Swift/Go quirks (D15/D19); pin traits, structs, enums, CLI flags, env compat tables, and behavioral invariants cleanly.
- Do NOT omit `noko/x-collect`, `noko/x-digest`, `riela/x-gateway-reader`, `config.providerFailure`, `config.queryTemplate`, or `--retry 0` from `p3-plugin-x-instagram.md`.
- Keep both plans strictly <= 1,000 lines, <= 8 module groups, <= 10 tasks (`impl-plans/README.md`), with D17 global gate noted clearly (`Status: Planning (Gated by Global D17 Prerequisite)`).
- Never reference external Q&A files (`user-qa`, `qa-index`, `design-docs/qa`); all D21/upstream clarifications are inline in `design-docs/specs/design-plugins-social-web-apple.md` §8.

## Edit Safety & Drift Protocol

- Read `design-docs/specs/design-plugins-social-web-apple.md` (§1, §2, §7.2(1), §8) fresh before writing.
- Modify ONLY the three declared `writePaths`; update only this plan's Progress Log after verification succeeds.

## Tasks

### TASK-001: Author `impl-plans/active/p3-plugin-x-instagram.md`
**Status**: Pending
**Parallelizable**: Yes
**Deliverables**: `impl-plans/active/p3-plugin-x-instagram.md`

### TASK-002: Author `impl-plans/active/p3-plugin-meta-tiktok.md`
**Status**: Pending
**Parallelizable**: Yes
**Deliverables**: `impl-plans/active/p3-plugin-meta-tiktok.md`

## Completion Criteria

- [x] `impl-plans/active/p3-plugin-x-instagram.md` exists, follows `impl-plans/templates/plan-template.md`, stays <= 1,000 lines (<= 8 module groups, <= 10 tasks), covers 100% of design §2.1-§2.2 + `W4-D21-01`..`03` + `SocialTierPolicy.lean` traceability, and contains zero Rust function bodies.
- [x] `impl-plans/active/p3-plugin-meta-tiktok.md` exists, follows `impl-plans/templates/plan-template.md`, stays <= 1,000 lines (<= 8 module groups, <= 10 tasks), covers 100% of design §2.3-§2.4 + `W4-D21-04`..`05` + `SocialTierPolicy.lean` traceability, and contains zero Rust function bodies.
- [x] Both plans pass D12/D20 hygiene, zero external Q&A references, zero emojis, zero private emails.
- [x] Only declared `writePaths` were created/modified; Progress Log below is updated.

## Verification Commands & Required Evidence

Run in foreground from `/Users/taco/gits/tacogips/noko-wave4`:
```bash
wc -l impl-plans/active/p3-plugin-x-instagram.md impl-plans/active/p3-plugin-meta-tiktok.md
! rg -n -i 'user-qa|qa-index|design-docs/qa|@tacogips\.me' impl-plans/active/p3-plugin-x-instagram.md impl-plans/active/p3-plugin-meta-tiktok.md
rg -n 'SocialTierPolicy|providerFailure|queryTemplate|--retry 0|x-digest|x-collect|StoryInsights|rupload\.facebook\.com' impl-plans/active/p3-plugin-x-instagram.md
rg -n 'SocialTierPolicy|verifiedNonBillableTest|policyDenied|LOCAL_PEERCRED|SO_PEERCRED|CauseTimeout|request_id|allow_partial_success' impl-plans/active/p3-plugin-meta-tiktok.md
```
Expected evidence: both line counts <= 1,000; Q&A/private-email scan exits 0 (zero matches); anchor greps exit 0 confirming every required invariant and Lean traceability symbol is present.

## Progress Log

### Session: 2026-11-28 (Step 4 Plan Authoring)
**Tasks Completed**: Child plan specification authored.
**Notes**: Ready for Wave 1 parallel execution.

### Session: 2026-11-28 (Step 6 Implementation)
**Tasks Completed**: TASK-001 and TASK-002 authored as gated Phase 3 plans.
**Notes**: Scoped line-count, hygiene and required anchor checks passed; formal review and downstream Rust implementation remain pending.
