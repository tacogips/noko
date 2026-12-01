# Wave 7 Child Plan: Phase 7 Plans for Chat Bots, Pairing/Remotes, and Ask Routing

> Historical Wave 7 planning record. The [D25 execution schedule](../SCHEDULE.md#d25-scope-and-merge-gate) controls current work and acceptance. Do not dispatch superseded scope from this record.

**Plan ID**: `wave7-plans-p7-bots-ask`
**Status**: Completed
**Wave**: 1 (parallel, no dependencies)
**Design References**: `design-docs/specs/design-server-cli-bots-ask.md` (§1, §7, §8, §9, §10, §11 `U-P6-02`/`U-P6-05`/`U-P7-05`/`U-P7-06`/`U-P7-08`/`U-P7-09`/`U-P7-11`..`U-P7-13`, §12 C3), `design-docs/specs/decisions.md` (D1–D21), `design-docs/specs/design-workflow-runner.md` (§5.2 `delete_family_tx`), `design-docs/specs/command.md` (§4.11)
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent and Context

Author two complete, idiomatic Rust Phase 7 implementation plan documents covering Chat Bots, Model Catalog, Pairing, Remote Federation, and Conversational Ask Noko:
1. `impl-plans/active/p7-bots-pairing.md` (Crates: `noko-bot`, `noko-modelcatalog`, `noko-pairing`, `noko-remote`)
2. `impl-plans/active/p7-ask-routing.md` (Crate: `noko-ask`)

### Reference Sources to Imitate / Trace (Read-Only)
- Plan format & style to imitate: `impl-plans/active/p4-runner-core.md`, `impl-plans/active/p4-session-store.md` (concise executable contract, target `< 600` lines, hard cap `< 1000` lines per file, Rust trait/struct/enum signatures only, NO full function bodies).
- `p7-bots-pairing.md` upstream refs: `/Users/taco/gits/tacogips/vemna/impl-plans/active/p7a-*.md` (if present), `/Users/taco/gits/tacogips/riela/Sources/RielaServer/{RielaAPIKeyStore,RielaPairingAddress,RielaPairingHTTP,RielaPairingAudit,RielaAPIScopePolicy}.swift`, `/Users/taco/gits/tacogips/riela/Sources/RielaCLI/Remotes/`, `/Users/taco/gits/tacogips/riela/Sources/RielaCore/BotActivity/`.
- `p7-ask-routing.md` upstream refs: `/Users/taco/gits/tacogips/vemna/impl-plans/active/p7b-*.md` (if present), `/Users/taco/gits/tacogips/riela/Sources/RielaCore/Ask/AskToolSet.swift`, `/Users/taco/gits/tacogips/riela/Sources/RielaCLI/Ask/{Engine/AskToolServerHandoff.swift,Tools/ProviderAskReadSurface.swift,Surfaces/RemoteAskProvider.swift}`.

### Explicit Non-Goals & Forbidden Changes
- Do NOT write Rust production code in `src/` or edit `Cargo.toml`, `mise.toml`, `design-docs/`, `formal/`, `impl-plans/README.md`, `AGENTS.md`, or `CLAUDE.md`.
- Do NOT write to `/Users/taco/gits/tacogips/vemna` or `/Users/taco/gits/tacogips/riela`.
- Do NOT disable existing session retention (`design-workflow-runner.md` §5.2 `delete_family_tx`) or weaken `Query.remotes` Admin restriction (`U-P7-05`).
- Write in English with zero emojis. Do NOT run git commands.

---

## Deliverables and Exact Technical Requirements

### Deliverable 1: `impl-plans/active/p7-bots-pairing.md` (Crates: `noko-bot`, `noko-modelcatalog`, `noko-pairing`, `noko-remote`)
Must specify task table, module trees, public Rust trait/struct/enum signatures, invariants, pitfalls, test matrices, verification commands, and Lean traceability (`BotPairingAuth.lean`, `ServerAuthSandbox.lean`) covering:
1. **`noko-bot` (Domain Bots, Activity Journal, Board Projector, Memory, Jobs & Suggestions, `U-P7-11`)**:
   - Bot store & linker (`BotRecord`, slug normalization trimming trailing `-` after 63-byte truncation, blocking `DeleteBot` on active running sessions unless `--force`).
   - Bounded activity journal/reducer (`trim_tool_calls` hard total cap fixing unbounded `state_json` growth, `botActivity` clamps `afterSequence >= 0`, `limit ∈ [1, 500]` default `200`, `waitMs ∈ [0, 25_000]`), single-resolution unexpired permission requests.
   - 5-lane board projector & strict total order `item_lt` (pinned strictly before unpinned), audited Markdown memory codec (`bot-<id>`), scheduled jobs (`upkeep` protecting `1..=3` notes from total wipe; `look-around` statically enforcing read-only policy; period-key idempotency ledger), suggestions lifecycle.
2. **`noko-modelcatalog`**:
   - Provider instance registry (`saveProviderInstance`, `removeProviderInstance`, `refreshProviders`, `modelCatalog`, `providers`, `provider`), passive availability/authentication probe, `BotOrigin` population on provider items and optional top-level `origin` on `ProviderListPayload` / `ProviderPayload` / `ModelCatalogPayload` (`W7-DES-06`).
3. **`noko-pairing` (Hardened Address Validation, Three-Phase Provisional-Activation Commit, Fail-Closed `ScopePolicy`, `U-P6-02`, `U-P6-05`, `U-P7-05`, `U-P7-08`, `W7-DES-05`)**:
   - Hardened `validate_pairing_address`: rejects `localhost`, `*.localhost`, `*`, full `0.0.0.0/8`, `127.0.0.0/8`, `169.254.0.0/16`, `224.0.0.0/4`, `240.0.0.0/4`, `::`, `::1`, `fe80::/10`, `ff00::/8`, and mapped IPv4 equivalents; allows plain `http://` strictly for canonical private literals (`10/8`, `172.16/12`, `192.168/16`, `100.64/10`, `fc00::/7`); all public IPs/hostnames require `https://`.
   - Pairing code lifecycle (`rp1.<base64url>` wire compat, 256-bit CSPRNG, 600s TTL, single active digest slot validated 64 lowercase hex on load, `mint_replaced` audit, expired scrub).
   - **Resilient Per-Peer Lockout (`<= 1024` IPv4 / IPv6 `/64` buckets, 5 failures -> `429 pairing_rate_limited` for that peer bucket only; NEVER deletes global slot)**; pre-auth route checks (no `Origin`, JSON `<= 4096` bytes, `Cache-Control: no-store`, `client_name` + secret-leak guard before failure increment).
   - **Three-Phase Provisional-Activation Commit Protocol under exclusive `api-keys.lock` (`W7-DES-05`)**:
     - Shared persisted `GrantActivation::{Provisional, Active, Revoked}` on `ApiKeyRecord` (legacy JSON without `activation` maps `revoked_at == None -> Active`, `Some(_) -> Revoked`); `ApiKeyStore::verify` admits ONLY `activation == Active` across ALL live readers and restarts (zero process-local quarantine).
     - Durable audit file creation & rotation (`0600` + file `fsync` + dir `fsync`, rotation **always carries forward** every unresolved `intentId`/`grantId` record before atomic swap).
     - Phase 1 `redeem_intent` + `fsync` -> Phase 2 `Provisional` store write (`code.used_at` + `activation = Provisional`, pre-rename errors -> `redeem_aborted` with untouched store; post-rename `dir-fsync` error -> Lock-Held Revocation `redeem_rolled_back` or `Provisional` + `redeem_uncertain`) -> Phase 3a `redeem_committed` + `fsync` -> Phase 3b `Provisional -> Active` flip -> HTTP `200`.
     - **Startup Reconciliation with Uncertainty-Over-Commit Precedence** (Rule 1: `redeem_uncertain` overrides even a visible `redeem_committed` and revokes the grant keeping `code.used_at`; Rule 2: any remaining `Provisional` grant is revoked; Rule 3: absent grant emits `redeem_aborted`; Rule 4: `Active` + `redeem_committed` + zero `redeem_uncertain` remains audited/active and operator recovers via `noko serve pairing list` and `noko serve pairing revoke --grant <id>` per `command.md` §4.11).
   - **Total Fail-Closed `ScopePolicy` (`U-P7-05`)**: exhaustive map over all 98 executable GraphQL roots + introspection (`Query.pairingGrants` + `Query.remotes` = `Admin`; 30 Read Queries; 20 Admin Mutations; 46 Operate Mutations; unknown -> `None` -> `scope_insufficient`; CI SDL bijection test).
   - Stable `server-identity.json` (`0600` atomic via `noko-fsafe`).
4. **`noko-remote` (Registry, Anti-Re-Forwarding & Positive Multi-Shape Peer Identity, `U-P7-12`, `W7-DES-06`)**:
   - Credential store via `noko-fsafe` (`0700`/`0600`) + `noko-flock` (`remotes.lock`), remote name validation (`1..=63` `[a-z0-9-]`, not `-*`, not `"local"`/`"unverified"`), atomic active reset on removal.
   - **Total Anti-Re-Forwarding (`route_selector`)**: paired grant resolves `None`/`Some("local")` -> `Local` and immediately denies ANY explicit non-local or `"*"` selector with `remote_forwarding_forbidden` BEFORE credential lookup.
   - **Multi-Shape Positive Peer Identity (`verify_remote_origin`, Both Bots and Ask)**: never fabricates identity from cached `record.server_id`; collects envelope signals (`X-Noko-Server-Id`, `extensions.origin.serverId`) and all payload `origin.serverId` signals; requires `>= 1` positive signal and ALL signals equal to `record.server_id`; co-selects `__nokoPeerOrigin: bots(filter: null) { origin { serverId } }` on legacy `riela` `Query` operations that can return empty lists; fails closed with `remote_identity_unverifiable` / `remote_server_mismatch` (zero data, zero `touch_last_seen` / `update_last_known` mutation).
   - Owner `--all-remotes` concurrent read fanout over `noko-httpx` (`RefuseRedirects`, 30s timeout > 25s max `waitMs`) preserving healthy peers with per-peer error status.

### Deliverable 2: `impl-plans/active/p7-ask-routing.md` (Crate: `noko-ask`)
Must specify task table, module trees, public Rust trait/struct/enum signatures, invariants, pitfalls, test matrices, verification commands, and Lean traceability (`AskRouterPolicy.lean`) covering:
1. **Context Binding, Selection, SQLite Store & Enforced Budgets**:
   - Single `AskContext::{None, Session, Bot, Workflow}`, fixed selection at `startAsk` (refusing `official/cursor-sdk` with `ask_provider_unsupported`), single running turn (`ask_turn_running`), 5s heartbeat, 30s stale-turn takeover (`ask_interrupted` on parsed UTC instants), `Conversation::without_draft()`, all 15 exact numeric budgets from §8.1.
2. **Exact Fixed 18-Tool Catalog Shared by `mcp` and `rounds` (`W7-DES-07`)**:
   - All exact 16 read tools (`session_list`, `session_status`, `session_progress`, `session_health`, `session_logs`, `ops_overview`, `bot_list`, `bot_board`, `bot_activity`, `routine_list`, `workflow_list`, `workflow_inspect`, `workflow_validate`, `definition_history`, `model_catalog`, `remote_list`) + 2 proposal tools (`propose_action`, `propose_workflow`), `AskRedactor` + `16 KiB` cap, lazy `ask-retain-key` via `noko-fsafe` (`0700`/`0600`/`O_NOFOLLOW`/`fsync` before `link`, `U-P7-13`) and `$rielaRetain` draft projection.
   - **Host-Authenticated `AskTurnAuthority` & `remote_list` Projection (`W7-DES-07`, `U-P7-05`)**: `ask_turns` persists immutable `AskTurnAuthority::{LocalOwner, Paired(ApiScope)}` (derived strictly from host authenticated principal, NEVER from tool inputs, `--scope`, or child UID) + SHA-256 digest of 256-bit per-turn `turn_auth_token` (invalidated when turn exits `Running`). Both `rounds` and `mcp` (`noko ask tool-server`, receiving `turn_auth_token` via inherited handoff fd or `0600` `noko-fsafe` handoff file) authenticate against `AskTurnAuthority` on EVERY `tools/call` (failing closed `tool_unauthorized` if missing/invalid/non-running) and allow `remote_list` ONLY for `LocalOwner` or `Paired(Scope::Admin)`, projecting strictly `{ name, serverName, connection }`.
3. **5 Confirmed Action Kinds, Scope Propagation & Retention-Aware Action-Attributable Crash Recovery (`U-P7-06`, `U-P7-09`, `W7-DES-08`)**:
   - Exact 5 typed kinds (`StopSession`, `RerunSession`, `AnswerBotRequest`, `SetBotPaused`, `ApplyWorkflow`), non-terminal `{Pending, Confirming}` and absorbing terminal `{Confirmed, Failed, Indeterminate, Dismissed}`, single-decision atomic SQLite CAS (`decide_action`), 24h UTC expiry (`action_expired`), confirm-time live target & revision re-validation (`action_target_invalid`), caller `ApiScope` propagation (`U-P7-09`; `Draft` mode performs zero registry mutation).
   - Mandatory `correlation_id = "ask-action:<action_id>"` passed into every supported mutation + bounded detached settlement scope.
   - **Retention-Aware Action-Attributable Recovery (`W7-DES-08`)**:
     - `Evidence::Committed -> Confirmed` **iff** durable state carries explicit immutable `ask-action:<action_id>` attribution (`initiated_by_correlation_id`, cancellation `correlation_id`, `resolved_by_correlation_id`, bot state `correlation_id`, workflow `change_correlation_id`, draft `applied_action_id`).
     - `Evidence::NotApplied -> Failed(ask_interrupted)` **iff** an authoritative, non-pruned durable target record positively rules out prior commit (`activity_requests` still `Pending`, `ApplyWorkflow(Store)` still at `expected_definition_revision`, `StopSession` still `Running`, `ApplyWorkflow(Draft)` unchanged) — NEVER treating absence from prunable `workflow_runtime_sessions` (`design-workflow-runner.md` §5.2 `delete_family_tx`) as `NotApplied`.
     - `Evidence::Uncertain -> Indeterminate(ask_outcome_indeterminate)` for ANY unattributed matching state/timestamp OR any incomplete negative lookup against a prunable store, with **zero automatic replay** and without disabling retention.
4. **Dual Tool Transports (`select_transport`), Remote Ask Routing & CLI**:
   - Exact `select_transport` predicate, `noko ask tool-server` stdio JSON-RPC 2.0 (`riela-ask` wire name, secret-free allowlisted env, inherited pipe fd or `0600` startup-scrubbed handoff file `U-P7-13`), host-run `rounds` (`<= 12` rounds, `<= 8` calls/round), `ScriptedBackend`, remote Ask routing with strict `verify_remote_origin` (`W7-DES-06`), and `noko ask` CLI subcommands.

---

## Parallel Execution and Edit Safety Protocol
- Read `design-docs/specs/design-server-cli-bots-ask.md` freshly before writing.
- Touch ONLY this plan's declared `writePaths` (`sharedPaths: []`, `artifactRoots: []`):
  - `impl-plans/active/p7-bots-pairing.md`
  - `impl-plans/active/p7-ask-routing.md`
  - `impl-plans/active/wave7-plans-p7-bots-ask.md`

---

## Verification Commands and Required Evidence

```bash
test -s impl-plans/active/p7-bots-pairing.md \
  && test -s impl-plans/active/p7-ask-routing.md \
  && wc -l impl-plans/active/p7-bots-pairing.md impl-plans/active/p7-ask-routing.md \
  && rg -n 'Provisional|redeem_intent|redeem_committed|redeem_uncertain|serve pairing list|serve pairing revoke|X-Noko-Server-Id|remote_identity_unverifiable|remote_forwarding_forbidden|BotPairingAuth\.lean' impl-plans/active/p7-bots-pairing.md \
  && rg -n 'AskTurnAuthority|turn_auth_token|bot_board|remote_list|Indeterminate|delete_family_tx|ask-action:|AskRouterPolicy\.lean' impl-plans/active/p7-ask-routing.md
```
Expected evidence: both plan files exist, are non-empty, each `< 1000` lines, contain zero emojis, and both `rg` checks exit `0`.

---

## Completion Criteria
- [x] `impl-plans/active/p7-bots-pairing.md` authored covering `noko-bot`, `noko-modelcatalog`, `noko-pairing` (per-peer lockout, Three-Phase Provisional-Activation commit, audit rotation carry-forward, Uncertainty-Over-Commit Startup Reconciliation, total 98-root `ScopePolicy`), `noko-remote` (anti-re-forwarding, multi-shape positive peer identity `W7-DES-06`), test matrix, and Lean traceability.
- [x] `impl-plans/active/p7-ask-routing.md` authored covering exact 18 tools, host-authenticated `AskTurnAuthority` across `mcp` and `rounds` (`W7-DES-07`), `remote_list` projection, 5 confirmed actions with scope propagation and retention-aware action-attributable crash recovery (`W7-DES-08`), test matrix, and `AskRouterPolicy.lean` traceability.
- [x] Verification command passes with exit status `0` and both files `< 1000` lines.
- [x] Progress Log updated.

## Progress Log

### Session: 2026-11-28 (Plan Created)
**Tasks Completed**: Plan authored in Step 4.
**Tasks In Progress**: Ready for Wave 1 fanout execution.
**Blockers**: None.

### Session: 2026-11-28 (Wave 1 implementation)
**Tasks Completed**: Authored both Phase 7 plans with domain contracts, security invariants, test matrices and Lean traceability.
**Verification**: Assigned plan checks passed (exit 0); files are 132 and 143 lines.
**Blockers**: None.
**Notes**: Rust implementation, formal review, and other Wave 1 and Wave 2 work remain assigned to subsequent tasks.
