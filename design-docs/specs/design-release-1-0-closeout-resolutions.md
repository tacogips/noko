# Noko 1.0 Release Closeout: Architectural Resolutions & Post-1.0 Design

This document provides the architectural evaluation, recommended binding resolutions, and concrete post-1.0 designs for the 10 open closeout items (`1`–`10`) raised during `IMPL-07` / `P11-E5F` release ratification.

**Related Specifications**:
- [decisions.md](decisions.md) — Binding owner rulings (`D1`–`D29`)
- [design-verification-cutover.md](design-verification-cutover.md) — Verification gates and cutover criteria
- [design-bot-drone-orchestration.md](design-bot-drone-orchestration.md) — `D26`, `D27`, `D29` autonomous orchestration

---

## 1. Executive Decision Summary (Items 1–10)

| # | Item | Recommended Decision | Rationale |
|---|---|---|---|
| **1** | `D-P11-APIKEY-RECOVERY` (API-key session recovery) | **Confirm (`Yes`)** — local trusted user only in 1.0 | Fail-closed default; API-key recovery requires a dedicated scoped capability & audit model (`1.1`). |
| **2** | `D-P7-BD9-DEFER` (BD9 production autonomy) | **Confirm (`Yes`)** — defer to `1.1`; return `AUTONOMY_NOT_AVAILABLE` in 1.0 | Avoids destabilizing 1.0 after 3 prior failures; hardened `D29` spec + Lean 4 model (`AutonomousTaskPool.lean`) is now ready for a clean `1.1` wave. |
| **3** | `D-P11-IMPL11-CARRY` (Voice hook, remote E2E, plugin signing) | **Confirm (`Yes`)** — defer to `1.1` | Non-blocking for core 1.0 CLI/server/workflow release; `D23` SHA-256 pinning still protects plugin integrity in 1.0. |
| **4** | Riela compatibility gaps (~150 lines in `compat-gaps.md`) | **Conditional `Yes`** — approve post-1.0 after 3-bucket triage | Defer cosmetic/flag gaps (Bucket C) and close `D25` clean breaks (Bucket B), but block 1.0 on any data-loss/security/core-contract bug (Bucket A). |
| **5** | Provider account/proxy parity | **Confirm (`Yes`)** — defer to `1.1` | Cannot be verified without a deterministic loopback parity fixture (`external-api-test-policy.md`). |
| **6a** | `gitleaks` allowlist for synthetic test fixtures | **Action (Owner-scoped narrow allowlist)** — prefer runtime string construction first, then narrow `condition = "AND"` rule in `.gitleaks.toml` | Preserves secret scanning integrity without global path ignores. |
| **6b** | `RUSTSEC-2026-0543` (`chrono`) & `RUSTSEC-2026-0555` (`chrono-tz`) | **Action (Time-boxed ignore expiring `2027-03-07`) + `1.1` `jiff` migration** | Both advisories are **unmaintained status notices** (no RCE/memory-safety flaw, no in-lineage upgrade). Migrating 20+ crates right before 1.0 is higher risk than a 90-day tracked ignore. |
| **7** | Live external service smoke checks (`V1`–`V10`) | **Waive for 1.0** (keep 1.0 gated on deterministic mock/loopback tests) | Keeps 1.0 release reproducible and credential-free; run opt-in `kinko exec` live smoke suite post-release/staging. |
| **8** | `linux-x64` runtime testing | **Prefer GitHub Actions `ubuntu-latest` (`x86_64`) run; otherwise Waive with Tier-2 label** | If CI `x86_64` runner is available, run `cargo nextest` there; otherwise ship `linux-x64` explicitly labeled as build-verified (runtime-tested on `linux-aarch64` & `macos-arm64`) and add CI `x86_64` before `1.0.1`. |
| **9** | Plugin signing key | **Defer signing past 1.0** (aligned with Item 3) | Avoids rushing an irreversible root-key ceremony before 1.0; rely on `D23` SHA-256 + monotonic catalog serial in 1.0 and ship full Ed25519 key-ceremony + revocation in `1.1`. |
| **10** | Final sign-off | **Owner review & merge after green gates** | Standard release governance; agent never pushes. |

---

## 2. Detailed Architectural Solutions

### 2.1 Item 1: API-Key Session Recovery (`D-P11-APIKEY-RECOVERY`)
- **1.0 Ruling**: Refuse session recovery for API-key callers; restrict to local trusted operator (`control.sock` / local host).
- **Post-1.0 (`1.1`) Design — Scoped API-Key Recovery Trust Model**:
  1. **Explicit Capability Scope**: Introduce a non-default `session:recover` scope bound to an explicit `allowed_topics` / `allowed_instances` ACL (never implied by wildcard or read/run scopes).
  2. **Short-Lived Recovery Grant**: Require an explicit operator-minted, time-bounded recovery grant (or mTLS/Tailcat peer identity) with strict rate limiting.
  3. **Audit & Redaction**: Emit immutable audit records (`actor_key_id`, `instance_id`, `outcome`) and apply `noko-redact` on all recovery payloads.

### 2.2 Item 2: BD9 Production Autonomy (`D-P7-BD9-DEFER`)
- **1.0 Ruling**: Defer `BD9a`–`BD9c` to `1.1`. When `autonomousPool.enabled = true` is requested in 1.0, fail closed immediately with structured error code `AUTONOMY_NOT_AVAILABLE` and actionable diagnostic pointing to `1.1`.
- **Why Deferring Is Optimal**: Three earlier implementation attempts failed before `D29`'s full state machine (`PendingReview -> ApprovedForMerge -> VerifyingIntegration`, `StaleBase` vs `mergeFailures`, `OutboxDrainToken`, `headSha`/`reviewedSha` binding) was formally modeled. Shipping 1.0 cleanly and implementing `BD9a` -> `BD9b` -> `BD9c` sequentially against [AutonomousTaskPool.lean](../../formal/NokoSpec/Services/AutonomousTaskPool.lean) in `1.1` eliminates the risk of shipping half-baked autonomous loops.

### 2.3 Item 3: `IMPL-11` Deferrals (`D-P11-IMPL11-CARRY`)
- **1.0 Ruling**: Move the voice segment-publication hook, operator remote E2E test, and detached plugin signing to `1.1`.
- **1.0 Safety Floor**:
  - Core voice/TTS paths continue to work without the optional segment-publication hook (fail-closed / no-op when unconfigured).
  - Plugin installation and `noko plugin exec` remain protected in 1.0 by `D23` SHA-256 artifact digests, atomic `noko-dirtxn` commits, and `D24` sandbox binary enforcement.

### 2.4 Item 4: Riela Compatibility Gaps (~150 Lines) — 3-Bucket Triage Gate
Do not blindly rubber-stamp an unread 150-line gap list, and do not block 1.0 on legacy `riela` quirks. Once `target/IMPL-07/evidence/P11-E5F-RATIFY-R/compat-gaps.md` is generated, classify every line into one of three buckets:

| Bucket | Criteria | Disposition |
|---|---|---|
| **A — 1.0 Blocker** | Silent data loss, security/sandbox bypass, broken core `noko run` / `noko serve` / `noko plugin` contract, or crash on valid input. | **Must fix before 1.0.** |
| **B — `D25` Clean Break** | Legacy `riela` Ask, `rp1.` pairing, HTTP polling worker, Swift/Foundation quirks, or removed gateway terminology (`D12`/`D15`/`D19`/`D25`). | **Close as intentional divergence (Won't-Fix).** |
| **C — Post-1.0 Parity** | Minor CLI flag aliases, non-critical formatting differences, or low-usage edge options. | **Approve as post-1.0 (`1.1` backlog).** |

### 2.5 Item 5: Provider Account / Proxy Parity
- **1.0 Ruling**: Defer to `1.1`.
- **Post-1.0 Design**: Build a deterministic loopback HTTP/HTTPS proxy + mock provider account fixture crate (zero live network access, compliant with `external-api-test-policy.md`) that tests proxy env precedence (`HTTP_PROXY`/`HTTPS_PROXY`/`NO_PROXY`), multi-account switching, and SSRF guard interaction (`noko-httpx` + `PublicWebPolicy`).

### 2.6 Item 6: `gitleaks` Allowlist & `RUSTSEC-2026-0543` / `0555`

#### 6a. `gitleaks` Synthetic Test Fixtures
1. **Preferred First Step (Zero Allowlist Growth)**: Where test fixtures trigger `gitleaks` only because of literal fake key strings in Rust tests, construct the synthetic string at runtime (e.g., `["sk", "test", "0000..."].join("-")`) so static scanning stays clean with zero exceptions.
2. **Owner-Approved Narrow Allowlist (When Static Fixture Files Are Required)**: Follow the existing `.gitleaks.toml` discipline—never ignore whole directories broadly. Use `condition = "AND"` combining exact test-fixture path regexes, `targetRules`, and explicit synthetic-token regexes (e.g., matching only `TEST_FAKE_*` / deterministic hex digests).

#### 6b. `RUSTSEC-2026-0543` (`chrono`) & `RUSTSEC-2026-0555` (`chrono-tz`)
- **Risk Assessment**: Both advisories (published Nov 2026) flag `chrono` and `chrono-tz` as **unmaintained**; neither is a code-execution or memory-safety vulnerability, and no patched version exists within the `chrono` lineage. Over 20 workspace crates currently depend on `chrono`.
- **1.0 Resolution**: Add a **time-boxed ignore** in `.cargo/audit.toml` with a 90-day expiry (`2027-03-07`) and rationale comment:
  ```toml
  # RUSTSEC-2026-0543 (chrono) and RUSTSEC-2026-0555 (chrono-tz) are unmaintained-crate
  # status advisories (not memory-safety/RCE vulnerabilities) with no in-lineage upgrade.
  # Tracked for post-1.0 migration to `jiff` (expiry: 2027-03-07).
  ignore = ["RUSTSEC-2023-0071", "RUSTSEC-2026-0543", "RUSTSEC-2026-0555"]
  ```
- **Post-1.0 (`1.1`) Migration Plan**: Migrate `noko-clock` first (abstracting timestamp/timezone types behind `noko-clock`), then incrementally migrate downstream crates from `chrono`/`chrono-tz` to **`jiff`**, removing both ignores before `2027-03-07`.

### 2.7 Item 7: Live External Service Smoke Checks (`V1`–`V10`)
- **1.0 Ruling**: **Waive for 1.0 release gating.** Release verification relies on deterministic offline/loopback mock suites (`mise run test:api`).
- **Post-1.0 Runbook**: Maintain `V1`–`V10` as an **opt-in manual staging check** invoked via `kinko exec -- mise run test:live-smoke`, using dedicated sandbox/test accounts (never production personal accounts) and redacting all logs via `noko-redact`.

### 2.8 Item 8: `linux-x64` Verification
- **Optimal Path A (Preferred if GitHub Actions is enabled)**: Add a single `ubuntu-latest` (`x86_64`) CI job running `CARGO_TERM_QUIET=true cargo nextest run --workspace --locked` before tagging 1.0. This provides genuine `x86_64` Linux runtime verification with zero local VM setup.
- **Optimal Path B (If no `x86_64` runner is available before 1.0)**: **Waive `linux-x64` runtime testing for 1.0** and explicitly document support tiers in the 1.0 release notes:
  - **Tier 1 (Build + Full Runtime Verified)**: `macos-arm64`, `linux-aarch64`
  - **Tier 2 (Build-Verified Only in 1.0)**: `linux-x64` (scheduled for `x86_64` CI runner promotion in `1.0.1`).

### 2.9 Item 9: Plugin Signing Key
- **1.0 Ruling**: **Defer detached plugin signing past 1.0** (aligned with Item 3). Never let an AI agent generate or hold release signing keys.
- **Post-1.0 (`1.1`) Key Ceremony & Trust Model**:
  1. Owner generates an offline **Ed25519 Root Key** (stored in hardware/cold storage) and a rotated **Release Signing Key** referenced via `kinko` (never committed or stored in plaintext).
  2. Embed only the **Root Public Key** in `noko` (`D23` trust root), signing catalog metadata + release SHA-256 manifests + monotonic catalog serial + short-lived revocation list.
  3. Support key rotation via dual-signed transition manifests before retiring an old release key.

### 2.10 Item 10: Final Owner Sign-Off Checklist
Before the owner commits, merges, and tags `v1.0.0`:
- [ ] `P11-E5F-RATIFY-R` and `P11-E5F-IMPL11` exit cleanly with all automated gates passing (`cargo build`, `clippy -D warnings`, `nextest`, `mise run formal:verify`, `mise run audit`).
- [ ] `compat-gaps.md` triaged with **zero** unresolved Bucket A items.
- [ ] `.gitleaks.toml` and time-boxed `.cargo/audit.toml` entries reviewed and approved by owner.
- [ ] Git Email Privacy Gate passed across all outgoing commits and tags (no private `@tacogips.me` addresses).
- [ ] Release notes disclose 1.0 deferrals (`D-P7-BD9-DEFER`, `D-P11-IMPL11-CARRY`, `V1`–`V10` mock-only gating, and `linux-x64` support tier).

---

## 3. Ready-to-Use Concise Reply for the Closeout Agent

If you agree with the resolutions above, you can reply to the closeout agent with:

> 1. Yes
> 2. Yes (return `AUTONOMY_NOT_AVAILABLE` in 1.0; BD9 moves to 1.1 under D29)
> 3. Yes
> 4. Conditional Yes — approve Bucket C post-1.0 and close D25 clean breaks once `compat-gaps.md` is written; flag any Bucket A (data-loss/security/core-contract) items for 1.0 fix
> 5. Yes
> 6. gitleaks: first replace literal fake keys in tests with runtime-assembled strings where simple, and I authorize adding narrow `condition = "AND"` allowlist entries in `.gitleaks.toml` for remaining static test fixtures; RUSTSEC-2026-0543/0555: add a time-boxed ignore in `.cargo/audit.toml` expiring `2027-03-07` and track `jiff` migration for 1.1
> 7. Waive live checks V1–V10 for 1.0 (rely on mock/loopback tests)
> 8. Run `x86_64` tests on GitHub Actions `ubuntu-latest` if available; otherwise waive `linux-x64` runtime testing for 1.0 and document it as Tier-2 build-verified
> 9. Defer plugin signing past 1.0 (aligned with item 3)
> 10. Acknowledged — I will perform final review, merge, and tag once gates pass.
