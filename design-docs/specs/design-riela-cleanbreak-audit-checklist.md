# Noko Phase-by-Phase Clean-Break Audit & Improvement Checklist

This checklist consolidates the divide-and-conquer `gemini-4-neon` audit across **Phases 0–11** and the queued **`P11-FX-*`** closeout slices, operating strictly under `D15`, `D19`, `D21`, and `D25`: **zero backward compatibility with `riela` is required** — flawed `riela` specifications are replaced with cleaner, safer `noko`-native designs.

- **Status Legend**: `[x]` Fixed & verified | `[~]` In progress (`riela` `neon-sonnet` wave) | `[ ]` Queued / Follow-up wave | `[-]` Dropped (Riela-only quirk retired under `D15`/`D25`)

---

## Phase 0: Foundation (`crates/foundation/*`)

### P1 — Security, Correctness & Resource Bugs
- [x] **P0-01 (`noko-sqlitex`)**: Replace per-DB 10ms polling OS thread (`conn.rs:130-144`) with event-driven cancellation; stop `OpenMode::ReadOnly` from silently upgrading to RW (`conn.rs:97-105`); set `PRAGMA synchronous = NORMAL` in WAL mode.
- [x] **P0-02 (`noko-httpx`)**: Cache default `Arc<rustls::ClientConfig>` in `OnceLock` (`client.rs:256-265`); validate ALL resolved DNS IPs with `IpGuard` before dialing (`client.rs:202-215`); map header timeout to `ErrorKind::TimedOut` (`client.rs:307`).
- [x] **P0-03 (`noko-procrun`)**: Add `ProcessGroupGuard` (`Drop` sends `SIGKILL` to `-pgid` on future drop, `runner_unix.rs:220-306`); cap unbounded `pending` line buffer (`runner_unix.rs:130`); clamp `on_chunk` to `within_limit`; race `child.wait()` against `grace` in `proctree::terminate`.
- [x] **P0-04 (`noko-redact`)**: Fix `StreamingRedactor::finish` 1-byte secret-prefix oracle/output corruption (`stream.rs:46-57`); expand `is_sensitive_key` (`access_token`, `refresh_token`, `id_token`, `x-api-key`, `set-cookie`, `jwt`, `credentials`, `secret_key`, `passphrase`, `assertion` + safe allowlist, `lib.rs:120-139`).
- [x] **P0-05 (`noko-flock`)**: Key registry by `(dev, ino)` with unlink check instead of raw `PathBuf` (`registry.rs:13-22`); return `Err(ModeConflict)` instead of spinning on mode-change re-entry (`registry.rs:107-149`).

### P2/P3 — Clean-Break Architecture & Performance
- [ ] **P0-06 (`noko-httpx`)**: Add connection pooling + HTTP/2 ALPN + bounded body-read deadline stream.
- [x] **P0-07 (`noko-redact`)**: Reduced hot-path allocations and added secret zeroization on `Drop` (`secret.rs`, `lib.rs`, `stream.rs`).
- [x] **P0-08 (`noko-clock` / `noko-retry`)**: Enforced `max_elapsed` on `backoff_ms` in `noko-retry` and added `MonotonicInstant` + lazy `sleep_until` in `noko-clock`.
- [x] **P0-09 (`noko-cron` / `noko-routine` / `noko-cliargs`)**: Fixed `*/1` `dom_restricted` bitmask in `noko-cron` and `OverlapSettings` silent layer-drop bug in `noko-routine` (5-field cron / `clap` migration optional follow-up).
- [x] **P0-10 (`noko-fsafe`)**: Added `MAX_DIRECTORY_DEPTH` cap in `tree.rs`.

---

## Phase 1: SDK (`crates/sdk/*`)

### P1 — Security & Correctness Bugs
- [x] **P1-01 (`noko-acp`)**: Bound post-cancel wait in `Conn::call()` when `!supports_cancel` or peer ignores `$/cancel_request` (`conn.rs:231-249`); prune empty `UpdateHub` subscriber keys (`client.rs:82-103`).
- [x] **P1-02 (`noko-oauth`)**: Replace 1-byte reads and single-accept in `listener.rs:66-109` with `BufReader` + accept loop ignoring speculative preconnect/`/favicon.ico` within deadline; decode `+` as space in `codec.rs:70-93`.
- [x] **P1-03 (`noko-tool-kit`)**: Fixed tier schema leakage (`runtime.rs`: validate strictly against `authorized_catalog`, never `full_catalog`); replaced legacy Swift-PCRE ReDoS regex blocker (`search.rs`) with `RegexBuilder::size_limit`.
- [x] **P1-04 (`noko-google-auth`)**: Tightened `(GoogleProduct, GoogleRole)` matrix (`product.rs`, fail-closed `None`), resolved `ProfileName` `-`/`_` env collision (`env.rs`), and purged all legacy `*-gateway` env/XDG/`TokenSource::Legacy` fallbacks across `noko-google-auth` and workspace plugin callers (Wave 4A + Wave 4C).

### P2 — Hygiene
- [x] **P1-05 (`noko-acp`)**: Replaced unbounded writer/`UpdateHub` channels with bounded channels and backpressure tests; dropped redundant recursive JSON key sort in `wire.rs` (Wave 3A).

---

## Phase 2: AI Agents (`crates/ai-agents/*`)

### P1 — Security, Usage & Multi-Turn Correctness
- [x] **P2-01 (`noko-ai-agents`)**: Validate `base_url` (`https://` + `PublicIpGuard` unless explicit loopback `EndpointPolicy`, `driver/openai/common.rs:129-134`); stop `StreamBridge` from dropping `usage_update` when `context_used`/`context_window` are `None` (`agent/stream.rs:185-190`); remove `extra_env` wipe & empty `Redactor` in `AntigravitySpec` (`driver/antigravity/mod.rs:53-56`).
- [x] **P2-02 (`noko-ai-agents`)**: Fixed multi-turn conversation state for Anthropic, Gemini, and OpenRouter (`driver/openai/common.rs`); added typed 429/503/529 retry with `Retry-After` (`driver/httpturn/mod.rs`); switched Gemini key to `x-goog-api-key` header; shared `HttpxClient` pool (`driver/httpturn/transport.rs`).
- [x] **P2-03 (`noko-ai-agents`)**: Normalized cached/reasoning/cost token usage fields across Anthropic, Gemini, OpenRouter, and ClaudeCode; stopped emitting `AgentEvent::Warning` as `agent_message_chunk` (`agent/stream.rs`).
- [x] **P2-04 (`noko-ai-agents`)**: Removed `RIELA_*`/`VEMNA_*` aliases and `agent-gateway` cache fallbacks (`env.rs`, `agent/mod.rs`, `utilities/models/mod.rs`, Wave 4A) (`AcpSession`/`PiSession` multi-turn polish optional).

---

## Phase 3: Official Plugins (`crates/plugins/*`)

### P1 — Security & DoS Bugs
- [x] **P3-01 (`crates/plugins/resend`)**: Fix SSRF redirect policy (`transport.rs:11-16, 98-101`: `same_host_only: true`, `hosts: ["api.resend.com"]`, `PublicIpGuard`).
- [x] **P3-02 (`crates/plugins/web`)**: Added DNS/connect/TLS/read timeouts and cached `rustls::ClientConfig` (`web/core/src/transport.rs`).
- [x] **P3-03 (`crates/plugins/s3`)**: Added connection-level semaphore, TLS handshake timeout, and `header_read_timeout` in `S3Server::serve` (`s3/server/src/lib.rs`).

### P2/P3 — Consolidation & Clean Break
- [ ] **P3-04 (`crates/plugins/*`)**: Delete 19 empty 1-line stub crates (`apple/*`, `gmail/*`, `google-analytics/write`, `s3/cli`); consolidate plugin families; remove `riela/*-gateway-*`, `.riela-data`, `[riela-correlation:...]`, `AppleGatewayNotifier.app`.
- [x] **P3-05 (`crates/plugins/{notion,anydoc,webhooky}`)**: Marked Notion `Authorization` sensitive + `PublicIpGuard` + default timeout; cached `anydoc` `--version` check + added default `spec.deadline`; added `expires_at` index on `webhooky` SQLite replay table.

---

## Phase 4: Core Engine (`crates/core/{noko-workflow,noko-session,noko-store-sqlite,noko-memory,noko-loop,noko-runner,noko-distributed,noko-specialist,noko-surface,noko-observe}`)

### P1 — Durability, Watchdog & Correctness Bugs
- [x] **P4-01 (`noko-store-sqlite`)**: Propagate `StoreError::DigestMismatch` in `save_claimed_authorized` instead of silently overwriting corrupted sessions (`session.rs:795-799`).
- [x] **P4-02 (`noko-memory`)**: Fix `MemoryStore::open` concurrent-creation TOCTOU by checking `user_version` inside `BEGIN IMMEDIATE` (`store.rs:90-136`).
- [x] **P4-03 (`noko-distributed`)**: Handle transient `StaleLease` per-job in `WorkerLoop` without terminating the worker process (`worker/loop_runner.rs:44-61, 125-131`).
- [x] **P4-04 (`noko-runner` D18)**: Wired `WatchdogOutcome::HandoverRestart` end-to-end (`dispatch.rs`, `execution.rs`, `stall/handover.rs`); fixed `delivery_timeout` (`watchdog.rs`).
- [x] **P4-05 (`noko-runner` / `noko-loop` / `noko-workflow`)**: Fixed `loop` block silently disabling convergence guard (`loop_model.rs`); consolidated `noko-runner/src/loop_guard` onto `noko-loop` and hardened `maxTotalTokens` checks.
- [x] **P4-06 (`noko-runner` XWF)**: Fixed `cross_workflow::refuse` status (`Failed` not `Completed`) and added transitive cycle detection in `admit_cross_targets` preflight.
- [x] **P4-07 (`noko-observe` / `noko-store-sqlite` / `noko-specialist` / `noko-distributed`)**: Wired `ProgressDigest::gate_visit_counts` (`digest.rs`); replaced O(N^2) SQLite execution delete-and-reinsert with incremental upsert (`session.rs`), added composite specialist outbox index (`delivery.rs`), and made `WorkerLoop` concurrent for `capacity > 1` (`loop_runner.rs`, Wave 3B).

### P2/P3 — Clean Break from Riela Models
- [ ] **P4-08 (`noko-workflow` / `noko-session` / `noko-store-sqlite` / `noko-surface`)**: Replace untyped `Map<String, Value>` node bags with typed node structs; delete `inherit/riela.rs`, `upstream_stall.rs`, `riela_execution.rs`, `schema/riela.rs`, `_rielaInput`/`$rielaSameAs`, and retired `D25` rows in `noko-surface`.

---

## Phase 5: Runtime, Packages, Registry & Work (`crates/core/{noko-pkg,noko-registry,noko-dirtxn,noko-retention,noko-work}`)

### P1 — Atomicity, Locking & Safety Bugs
- [x] **P5-01 (`noko-dirtxn`)**: Make `GenerationJournalStore::read(&self)` strictly read-only (never delete `.tmp-*` on read, `journal.rs:75-81`); verify inode identity after `flock` in `TargetLock::acquire` (`lock.rs:33-70`).
- [x] **P5-02 (`noko-retention`)**: Bound directory recursion depth (`MAX_DIRECTORY_DEPTH`), fixed `tree_bytes("")` leading-slash bug (`gc.rs:6-49`), merged `NOKO_RETENTION` env override, and purged `.riela` / `RIELA_*` / `refs/riela/*` / `riela-temporary-snapshot-` fallbacks (Wave 4B).
- [x] **P5-03 (`noko-work`)**: Fixed `expires == now` dead zone and clock-skew permanent fencing block (`now.max(snapshot.updated_at)`, `orphan.rs:162-167, 219-221`) and purged legacy `riela/*` deliverable/handover fallbacks (Wave 4B).
- [x] **P5-04 (`noko-pkg`)**: Namespaced skill projections so packages never clobber root `AGENTS.md`/`GEMINI.md` (`skills.rs`); added `#[serde(deny_unknown_fields)]` to `lockfile.rs`; threaded `CancellationToken` into `github.rs::run_git`; deleted `legacy_md5.rs` and purged MD5/bare-hex, `riela-package.json`, and `.riela` store/lockfile/registry/txn fallbacks (Wave 4D).
- [x] **P5-05 (`noko-registry` / `noko-dirtxn`)**: Fixed deactivated-shadow fallthrough (`catalog.rs`, `parent.rs`), stopped read-only parent lookup from mutating `catalog.home`, and purged `$rielaRetain`, `.riela-transaction`, and legacy predecessor consolidation shims (Wave 4B).
- [ ] **P5-06 (`noko-dirtxn` / `noko-work`)**: Standardize on single-file self-checksummed JSON envelopes (dropping sidecar split-brain); anchor `TargetLock` to store root; migrate `noko-work` lease timestamps to `INTEGER` epoch ms and single-source relational columns.

---

## Phase 6: Services (`crates/services/*`)

### P1 — Security & Reliability Bugs
- [x] **P6-01 (`noko-sandbox`)**: Fixed `seatbelt.rs:135,152` `literal` -> `subpath` for reserved-owner unix-socket denies; added `noexec,nosuid,nodev` to tmpfs mounts; anchored Docker `container ls` filter (`name=^/{name}$`); denied Seatbelt `process-exec` on writable/staging paths for build hooks and dropped `WorkerCommandName::Riela` (Wave 3C).
- [x] **P6-02 (`noko-events`)**: Fix `serve.rs:140-183` so sensitive event sources restart with bounded exponential backoff on transient runtime errors instead of hanging forever awaiting `receiver.changed()`.
- [x] **P6-03 (`noko-adapter`)**: Fix `deduplicated()` (`agent_routes/prompt.rs:123-130`) so `latest.payload` is only elided when equal to `messages.last().payload` (eliminates silent data corruption).
- [x] **P6-04 (`noko-plugin`)**: Validate `user` `denied_commands` unconditionally in `exec_config::effective` (`exec_config.rs:5-47`).
- [x] **P6-05 (`noko-sandbox` Linux Container & Guest Paths)**: Added Linux `GuestSettings` (`workingDirectory`, ephemeral scratch tmpfs) + custom Podman endpoint support (`container_run/linux.rs`) and synthetic guest paths in `unshared_command` (`container_run/command.rs`).
- [x] **P6-06 (`noko-server` / `noko-graphql` / `noko-hook` / `noko-telemetry`)**: Split `GraphqlPrincipal` into disjoint `Host(HostPrincipal) | Plugin(AuthenticatedPluginInvocation)`; stopped swallowing `ApiKeyError::Corrupt | Unavailable` as `401`; added stat-cached `ApiKeyStore` and dropped `x-riela-*` headers, `share/riela/web`, `RIELA_*` env fallbacks, `.riela/rielaapp/api-auth`, `riela_` API key prefix, `.riela/web-auth` / `passkeys/migration.rs`, `riela_session=` cookie, and `riela/*`/`vemna/*` improve-context aliases (Wave 3C + Wave 4D).
- [x] **P6-07 (`noko-publicweb` / `noko-plugin` / `crates/plugins/*/noko-plugin.toml`)**: Included non-default `:port` in `Host` header + cached `rustls::ClientConfig` (`noko-publicweb`); verified `binary_digest` against winning resolved store only (`noko-plugin`); purged `mail-gateway`, `*-gateway-*`, `riela/*`, and `vemna/*` plugin aliases and legacy `riela/*` workflow IDs from all 15 shipped `noko-plugin.toml` manifests (Wave 4D).

---

## Phases 7–11 & Queued `P11-FX-*` Closeout Triage

### P1 — CLI, TUI & Orchestrator Bugs
- [ ] **P7-01 (`noko-tui`)**: Add panic-safe `TerminalGuard` `Drop` restoring raw mode & alternate screen (`crates/tui/noko-tui/src/app.rs:22-37` — pending merge of `crates/tui` from `noko-impl-07`).
- [x] **P7-02 (`src/cli/mod.rs`)**: Fix `--help` resolution when preceded by flags (`mod.rs:63-102`); fix `noko serve status`/`health`/`overview`/`graphql` signal routing to `OneShot` instead of long-running `Server` (`mod.rs:139-149`).
- [ ] **P7-03 (`src/composition/serve/tui_monitor.rs`)**: Combine drain-check and `reserve_restart` into a single atomic `BEGIN IMMEDIATE` transaction (`tui_monitor.rs:75-118` — pending merge of `tui_monitor.rs` from `noko-impl-07`).
- [ ] **P7-04 (`noko-app-core` / `src/commands/plugin.rs`)**: Unify `PluginTrustTier` and `PluginBinaryTier` so `Emit` never silently maps to `Admin`.
- [~] **P7-05 (`noko-orchestrator` / `noko-tui` / `noko-archtest`)**: Added `crates/tui` and `crates/app` layer rules in `noko-archtest` and removed `intent_compat` / `TopLevel::Routine` stdout-JSON quirk in `src/cli/mod.rs` (Wave 3C); remaining `DroneSupervisor`/`tui_monitor` `spawn_blocking` & typed TUI DTOs pending `noko-impl-07` merge.

### Queued `P11-FX-*` Clean-Break Disposition
- [-] **`P11-FX-PARITY-FINAL` & Riela 58-package sweeps**: **DROP** — replace Riela-vs-Noko diff matrix with Noko-native E2E/contract tests (`D15`/`D25`).
- [-] **`P11-FX-RIELA-PKG` items 1–3, 7**: **DROP** bare-hex/MD5/Riela-addon emulation; **KEEP items 4–6** (installed parent wiring, cwd-independent user lockfile, deactivated-entry skip).
- [ ] **`P11-FX-RIELA-FANOUT`**: **REDESIGN** cleanly onto Noko isolated worktrees + typed manifests instead of Riela `changeTracking`.
- [ ] **`P11-FX-GIT-STEP`**: **KEEP items 1–2** (git timeout + credential helper); **DROP** Riela 58-package sweep.
- [ ] **`P11-FX-CONTAINER-R`**: **KEEP items 2–3** (Linux Podman + guest `workingDirectory` fix); **REDESIGN item 1** as a versioned Noko node I/O protocol instead of Riela JSONL.
- [ ] **`P11-FX-XWF-R1` / `R2`**: **KEEP durability & coverage fixes**; **DROP** Riela status/wire-name matching.
- [ ] **`P11-FX-RIELA-TOKENS`**: **KEEP real adapter token metering, tamper check, zero-limit rejection, and `noko-loop` dedup**; **DROP** Riela event-name emulation.
- [ ] **`P11-FX-GATES` / `P10-GAP-RECONCILE` / `P11-E6-SIGNOFF`**: **KEEP** workspace/clippy/nextest/archtest/Lean/Lima-Linux/container/security gates; **DROP** Riela parity matrix & gen-13 migration requirements.
