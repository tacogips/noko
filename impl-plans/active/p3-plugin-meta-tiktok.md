# Meta Marketing and TikTok Business Official Plugins Implementation Plan

**Status**: Planning (Gated by Global D17 Prerequisite)
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` §1, §2.3–2.4, §7.2(1), §8 W4-D21-04..05, §9.2; `design-docs/specs/decisions.md` D1–D21
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

**Global prerequisite**: No Rust or Cargo changes until the global D17/D21 cross-domain planning and Lean gate is accepted, including Lean 4.36.0 warning-as-error, zero proof placeholders and custom axioms, and required foundation/workspace dependencies.

## Design Document Reference

Implement the complete Meta Marketing and TikTok Business surfaces of the cited design as D20 plugins and standalone macOS/Linux tier CLIs. This plan specifies future work; production Rust and live service calls are outside this session. The design defines the full catalog and wire contracts.

## Modules

### 1. Meta core and projected catalog

**Paths**: `crates/plugins/meta-marketing/{core,catalog}`. **Status**: NOT_STARTED.

```rust
pub struct GraphPath { pub segments: Vec<String> }
pub struct GraphQuery { pub pairs: Vec<(String, String)> }
pub trait SecureLocalFile { fn read(&self, path: &Path) -> Result<Vec<u8>, MetaError>; }
```

- Validate relative allowlisted GraphPath segments, GraphQuery reserved names, API version; cap responses at 4 MiB. Provide `ValidationError`, `Sanitize`, lowercase SHA-256 `Digest`. SecureLocalFile uses `noko-fsafe`, 1 MiB cap, `O_NOFOLLOW`, owner/mode checks, atomic replace and directory fsync.
- Project `meta-capabilities.json` at build time into per-tier static tables; runtime binaries embed only their tier and never link the full generator. Reject duplicate JSON keys at any depth.

### 2. Meta reader and deleter

**Paths**: `crates/plugins/meta-marketing/{read,deleter,cli-reader,cli-deleter}`; corresponding `bins/noko-meta-marketing-{reader,deleter}`. **Status**: NOT_STARTED.

```rust
pub trait MetaReader { fn get(&self, request: GraphRequest) -> Result<GraphResponse, MetaError>; }
pub trait MetaDeleter { fn delete(&self, request: GraphRequest) -> Result<GraphResponse, MetaError>; }
```

- Reader forbids transitive write/deleter/journal/trustedhead; deleter forbids read/write/journal/trustedhead. Deleter uses `RefuseRedirects` even for same-host 307/308.
- Reader GET retry priority, maximum 3 attempts with bounded delay/elapsed: (1) `CauseTimeout` anywhere retryable; (2) `Offline` anywhere retryable; (3) `StageConnect` + connection refused retryable; (4) reset at `RequestWriting+` retryable; (5) remaining DNS terminal; (6) remaining TLS terminal; (7) other terminal. HTTP 429/5xx retry under budget. Collect bounds pages/items/bytes; `CursorFromNext` validates pinned host/version.

### 3. Meta trusted-head broker and journal

**Paths**: `crates/plugins/meta-marketing/{trustedhead,journal,cli-broker}`; `bins/noko-meta-marketing-trusted-head-broker`. **Status**: NOT_STARTED.

```rust
pub trait TrustedHead { fn compare_and_set_head(&self, expected: Head, next: Head) -> Result<bool, MetaError>; }
pub trait MutationJournal { fn transition(&self, id: MutationId, next: JournalState) -> Result<(), MetaError>; }
pub enum JournalState { Prepared, InFlight, Succeeded, OutcomeUnknown, FailedSafeToRetry }
```

- Trustedhead protocol schema 1 supports `readHead`/`compareAndSetHead`, 4-byte big-endian frames 1..=8192 bytes. Broker forbids core/read/write/deleter/journal transitively; no workflow action. Server and client check peer UID with `LOCAL_PEERCRED` on macOS and `SO_PEERCRED` on Linux; fail closed elsewhere.
- Broker runs under UID distinct from writer. Private broker-owned state dir exact 0700, no symlink, `.head` 0600 plus `.head.lock`; socket outside state dir. Broker-owned socket parent, dedicated broker-writer group, exact 0750, no symlink/group-write/world bits; refuse existing socket path, create socket 0660. Denial stderr `{"ok":false,"error":"broker configuration or request denied"}`, exit 2.
- Schema v3 `DurableMutationJournal`: SHA-256 length-prefixed record names/identities, hash-chained events, `.namespace`, `.retired`, `.lock`; prepare, transition, reconcile, compact, rotate namespace and checkpoint fault injection. `BrokeredJournal` synchronizes local heads through one-step CAS.

### 4. Meta writer and policy

**Paths**: `crates/plugins/meta-marketing/{write,cli-writer}`; `bins/noko-meta-marketing-writer`; `crates/plugins/meta-marketing/noko-plugin.toml`. **Status**: NOT_STARTED.

```rust
pub enum AccountMode { VerifiedNonBillableTest, Billable, Unverified }
pub enum RiskLevel { Low, HighImpact, Spend, Denied }
pub trait SpendSafety { fn authorize(&self, mode: AccountMode, liability_cents: u64) -> Result<(), MetaError>; }
pub trait MetaWriter { fn apply(&self, plan: ConfirmedPlan) -> Result<MutationOutcome, MetaError>; }
```

- Writer forbids read/deleter transitively. `MutationPolicy` classifies denied/high-impact/spend/serving terms; any denied term dominates. SpendSafety V1 authorizes only `verifiedNonBillableTest` with zero liability cents.
- Plan schema v5 expires in 900s, uses pipe-joined SHA-256 digests; require `--confirm-account` matching account. Apply records `prepared -> inFlight` before at most one physical POST. 2xx succeeds terminally; eligible 4xx becomes `failedSafeToRetry` without automatic retry; any 3xx or transport ambiguity yields `outcomeUnknown`, exit 70. Only verifiedEffect or verifiedNoEffect reconciliation exits unknown; pending/unavailable remain unknown.
- W4-D21-04/F2: unjournaled `graph post --apply true` yields `policyDenied` exit 6 before credential resolution or HTTP; offline `graph post --plan-out` remains supported. Writer POST and deleter DELETE refuse all redirects. Builders force `status=PAUSED`; multipart streams 64 KiB chunks with per-chunk `fstat` identity checks; public transport upload returns `ErrPolicyDenied`.

### 5. TikTok core and transport

**Path**: `crates/plugins/tiktok-business/core`. **Status**: NOT_STARTED.

```rust
pub trait TikTokExecutor { fn execute(&self, request: TikTokRequest) -> Result<(TikTokData, RequestId), TikTokError>; }
pub enum TikTokMode { SafeRead, Write }
pub enum RetryPhase { PreDispatch, Unknown }
```

- Error mapping: exit 2 invalidArgument/invalidConfiguration/unauthorizedOperation, 3 missingCredential, 4 transportFailure/responseTooLarge/invalidResponse/providerFailure. Redact raw and URL-escaped invocation credentials before truncation, including success/error `request_id`; core directly returns `(data, request_id)` (W4-D21-05).
- Duplicate-key scanner `verify_no_duplicate_keys`, `require_object_keys`; schema v1 profile discovery `--config`, internal legacy config key, home profiles path. `noko-fsafe` secure reads: `O_NOFOLLOW`, owner == euid, mode `& 0o022 == 0`, report request <=65,536 bytes, before/after `fstat`.
- Pin `https://business-api.tiktok.com/open_api/v1.3/`, disable environment proxies/cookies, `RefuseRedirects`, 8 MiB streaming cap, 30s request/45s total deadline; loopback HTTP only in tests.
- Seven-priority retry, max 3, backoff `200ms * 2^(attempt-1)`: bad/unsupported URL StageNone predispatch permanent; `CauseTimeout` at any stage unknown transient; Offline predispatch transient; remaining DNS predispatch transient; connect refused predispatch transient; reset at RequestWriting+ unknown transient; others including TLS unknown permanent. SafeRead may retry transient cases; Write retries only predispatch transient, never unknown. HTTP 408/429/5xx retry only SafeRead, no write retry after any HTTP response; provider throttle codes never retry. Timeout precedes DNS/connect even when both apply.

### 6. TikTok reader and writer

**Paths**: `crates/plugins/tiktok-business/{read,write,cli-reader,cli-writer}`; `bins/noko-tiktok-business-{reader,writer}`; `crates/plugins/tiktok-business/noko-plugin.toml`. **Status**: NOT_STARTED.

```rust
pub trait TikTokReader { fn read(&self, request: TikTokRead) -> Result<TikTokData, TikTokError>; }
pub trait TikTokWriter { fn update_status(&self, request: StatusUpdate) -> Result<TikTokData, TikTokError>; }
```

- Reader forbids write/cli-writer: six GET operations `advertisers.list`, `advertisers.get`, `campaigns.list`, `adgroups.list`, `ads.list`, `reports.integrated`; bounded pagination, report inclusive range <=31 days and end <= today using injected `Clock`.
- Writer forbids read/cli-reader: three POST operations `campaigns.status.update`, `adgroups.status.update`, `ads.status.update`; order capability -> operation allowlist -> advertiser allowlist -> MANUAL resource family -> credential -> transport; one resource per call, `--confirm-status == --status`, ad groups set `allow_partial_success = false`.

## D20 topology and common contracts

External workspace edges only to Layer 0 foundation and Layer 1 SDK; approved same-plugin acyclic tier DAG only. No sibling plugins or Layers 2/4/5/6; host has no compile-time plugin dependency. Thin binary composition roots snapshot `EnvMap` once; libraries never call `std::env`; production dependencies only in binaries, defaults fail closed. Secrets use redacted/zeroized storage; scrub full output including encoded values before truncation. All crates inherit workspace `unsafe_code = "forbid"`; live tests require `NOKO_TEST_LIVE_<AREA>=1`. Canonical and legacy env conflicts fail closed. User-facing help, errors, descriptions and diagnostics obey D12; all executables use D14 `noko-*`.

| Manifest action | Executable | workflow_ids | host_scopes |
|---|---|---|---|
| meta read | `noko-meta-marketing-reader` | `noko/meta-marketing-read`, `riela/meta-marketing-gateway-read` | `[]` |
| meta write | `noko-meta-marketing-writer` | `noko/meta-marketing-write`, `riela/meta-marketing-gateway-write` | `[]` |
| meta delete | `noko-meta-marketing-deleter` | `noko/meta-marketing-delete`, `riela/meta-marketing-gateway-delete` | `[]` |
| tiktok read | `noko-tiktok-business-reader` | `noko/tiktok-business-read`, `riela/tiktok-business-gateway-read` | `[]` |
| tiktok write | `noko-tiktok-business-writer` | `noko/tiktok-business-write`, `riela/tiktok-business-gateway-write` | `[]` |

Manifests specify id/name/version/min_noko_version/description, `platforms = ["macos", "linux"]`, tier-pinned actions and no broker registration. Workflow arguments never select another executable.

## Module Status

| Module group | Path | Status | Tests |
|---|---|---|---|
| Meta core/catalog | `crates/plugins/meta-marketing/{core,catalog}` | NOT_STARTED | Pending |
| Meta read/deleter | `crates/plugins/meta-marketing/{read,deleter}` | NOT_STARTED | Pending |
| Meta broker/journal | `crates/plugins/meta-marketing/{trustedhead,journal}` | NOT_STARTED | Pending |
| Meta writer | `crates/plugins/meta-marketing/write` | NOT_STARTED | Pending |
| TikTok core | `crates/plugins/tiktok-business/core` | NOT_STARTED | Pending |
| TikTok tiers | `crates/plugins/tiktok-business/{read,write}` | NOT_STARTED | Pending |

## Dependencies

| Feature | Depends On | Status |
|---|---|---|
| All tasks | D17/D21 gate, foundation, SDK and workspace | BLOCKED |
| Meta tiers | Meta core/catalog; writer also broker/journal | BLOCKED |
| TikTok tiers | TikTok core | BLOCKED |

## Tasks and Completion Criteria

1. **Meta core/catalog**: group 1 and catalog projection tests; pending.
2. **Meta reader/deleter** (depends 1): group 2 and isolation tests; pending.
3. **Meta broker/journal**: group 3, permissions, fault and CAS tests; pending.
4. **Meta writer** (depends 1,3): group 4, manifest and policy/reconciliation tests; pending.
5. **TikTok core**: group 5 and transport/retry/redaction tests; pending.
6. **TikTok tiers** (depends 5): group 6 and manifest; pending.
7. **Integration** (depends 2,4,6): architecture, offline regression, formal differential and platform gates below; pending.

- [ ] All groups and tier-pinned manifests implemented with design parity.
- [ ] D21 and matrix cases pass; no live calls by default.
- [ ] Transitive architecture and formal differential checks pass on both supported platforms.
- [ ] Locked build, clippy and offline nextest pass.

## Verification Matrix and Lean Traceability

`formal/NokoSpec/Plugins/SocialWebApple/SocialTierPolicy.lean`: `social_plugin_d20_loose_coupling_with_intraplugin` and `meta_four_tier_isolation` map to closure tests; `meta_denied_term_never_below_denied`, `meta_spend_only_verified_zero_liability`, `meta_succeeded_is_terminal`, `meta_unknown_only_exits_via_verified_reconcile`, `meta_f2_direct_apply_always_denied`, `tiktok_timeout_never_retries_write`, and `confirm_gates_fail_closed` map to policy, journal, retry and confirmation differential tests.

| Input | Expected outcome |
|---|---|
| forbidden Meta or TikTok tier in binary closure | archtest rejects |
| direct unjournaled apply | `policyDenied` exit 6; zero credential/HTTP calls |
| billable or nonzero liability | SpendSafety denies |
| ambiguous POST or 3xx | outcomeUnknown; pending reconcile stays unknown; verified verdict resolves |
| same UID, wrong mode, symlink or wrong socket peer | broker denial exit 2 |
| `(StageDNS, CauseTimeout)` or `(StageConnect, CauseTimeout)` write | unknown, exactly one attempt |
| URL-escaped credential in error or request_id | redacted |
| missing confirmation or non-MANUAL status mutation | rejected before credential/transport |
| ad group status update | `allow_partial_success = false` |

```sh
CARGO_TERM_QUIET=true cargo build --workspace --locked
CARGO_TERM_QUIET=true cargo clippy --workspace --all-targets -- -D warnings
CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run --workspace
CARGO_TERM_QUIET=true cargo test -p noko-archtest
CARGO_TERM_QUIET=true NOKO_FORMAL_ORACLE=1 cargo test -p noko-formal-harness
```

## Progress Log

### Session: 2026-11-28
**Tasks Completed**: Plan authored; implementation has not started.
**Tasks In Progress**: None. **Blockers**: Global D17/D21 prerequisite.

## Related Plans

- **Depends On**: Foundation/SDK workspace plans and global formal gate.
- **Related**: `impl-plans/active/p3-plugin-x-instagram.md`, `impl-plans/active/wave4-lean-social-tier.md`.
