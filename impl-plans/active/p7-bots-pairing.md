# Phase 7 Bots, Pairing and Remotes Implementation Plan

**Status**: Ready  
**Design Reference**: [Server and CLI design §§6–7, 9, 11–12](../../design-docs/specs/design-server-cli-bots-ask.md), [decisions D1–D21](../../design-docs/specs/decisions.md), [commands §4.11](../../design-docs/specs/command.md)  
**Created**: 2026-11-28  
**Last Updated**: 2026-11-28

Implement the domain bots and model catalog, pairing service, scope policy, and remote client. The Phase 6 server owns API key verification and GraphQL producer integration; this plan specifies their shared activation and identity contracts. Event sources and CLI composition belong to `p7-cli-noko-root.md`. Apply D12, D14, D16, D19–D21; do not introduce excluded integrations.

## Tasks and dependencies

| ID | Deliverable | Depends on | Parallelizable | Status |
|---|---|---|---|---|
| B1 | Bot store, journal, board and memory | Foundation, session store | Yes | Not started |
| B2 | Bot jobs, suggestions and catalog | B1 for jobs | Yes, catalog independent | Not started |
| B3 | Pairing address, identity and code lifecycle | fsafe, flock, Phase 6 key store | Yes | Not started |
| B4 | Audit, activation and recovery | B3 | No | Not started |
| B5 | Scope policy and SDL bijection | Phase 6 executable schema | Yes | Not started |
| B6 | Remote registry, routing and identity | B3, B5 | Yes | Not started |
| B7 | Cross-process fault tests and integration | B1–B6 | No | Not started |

## Modules and interfaces

```text
crates/services/noko-bot/src/{lib,store,activity,board,memory,jobs,suggestions}.rs
crates/services/noko-modelcatalog/src/{lib,registry,probe}.rs
crates/services/noko-pairing/src/{lib,address,identity,code,audit,redeem,scope}.rs
crates/services/noko-remote/src/{lib,registry,routing,identity,transport}.rs
```

Signatures specify the intended public boundaries; identifiers and error types are domain types defined in their respective modules, not complete implementations.

```rust
pub struct BotRecord { pub id: BotId, pub slug: String, pub paused: bool }
pub trait BotStore: Send + Sync {
    async fn get(&self, id: BotId) -> Result<Option<BotRecord>, BotError>;
    async fn delete(&self, id: BotId, force: bool) -> Result<(), BotError>;
}
pub trait ActivityJournal: Send + Sync {
    async fn append(&self, event: ActivityEvent) -> Result<Sequence, BotError>;
    async fn read(&self, query: ActivityQuery) -> Result<Vec<ActivityEvent>, BotError>;
    async fn resolve_request(&self, id: RequestId, decision: Decision, correlation_id: Option<String>) -> Result<(), BotError>;
}
pub struct ActivityQuery { pub after_sequence: i64, pub limit: usize, pub wait_ms: u64 }
pub enum BoardLane { NeedsYou, InProgress, Waiting, Planned, Closed }
pub trait BoardProjector { fn project(&self, events: &[ActivityEvent]) -> Board; }
pub trait BotMemory { fn decode(&self, markdown: &str) -> Result<Memory, BotError>; fn encode(&self, memory: &Memory) -> Result<String, BotError>; }
pub trait BotJobs { async fn run(&self, bot: BotId, job: JobKind, period_key: &str) -> Result<(), BotError>; }
pub enum JobKind { Upkeep, LookAround }
pub trait SuggestionStore { async fn decide(&self, id: SuggestionId, decision: SuggestionDecision) -> Result<(), BotError>; }
pub trait ProviderRegistry: Send + Sync {
    async fn save(&self, instance: ProviderInstance) -> Result<(), CatalogError>;
    async fn remove(&self, id: ProviderId) -> Result<(), CatalogError>;
    async fn refresh(&self) -> Result<(), CatalogError>;
    async fn catalog(&self) -> Result<ModelCatalogPayload, CatalogError>;
    async fn providers(&self) -> Result<ProviderListPayload, CatalogError>;
    async fn provider(&self, id: ProviderId) -> Result<ProviderPayload, CatalogError>;
}
pub trait ProviderProbe { async fn availability(&self, instance: &ProviderInstance) -> Result<Availability, CatalogError>; }
```

Bot slugs normalize and truncate to 63 bytes, then trim trailing `-`; never produce invalid or empty slugs. Delete rejects bots with running sessions unless `--force`. The journal/reducer imposes a hard total `trim_tool_calls` cap including nonterminal calls; persisted `state_json` cannot grow without bound. Clamp `botActivity` `afterSequence >= 0`, `limit` to 1–500 (default 200), `waitMs` to 0–25,000. Resolve permission requests once, atomically, only while pending and unexpired. The five-lane board uses a strict total `item_lt`, with pinned strictly before unpinned and deterministic tie breakers. The audited Markdown memory codec uses `bot-<id>`. Upkeep cannot wipe all of 1–3 notes; look-around enforces read-only capabilities statically. Jobs use a durable period-key idempotency ledger; suggestions have an explicit lifecycle with atomic decision. Journal sequence starts at 1, retains at most 2,000 events per session and deterministically truncates event text at 8,192 UTF-8 bytes; the reducer retains at most 200 tool calls and never downgrades terminal status. Board ordering is pinned descending, manual order ascending (unset last), last activity descending, then item ID and kind ascending; retain at most 20 closed items and settle virtually after seven days. Memory limits are 4,000 bytes per entry, 500 entries, 16,000 prompt bytes and 50 history entries; only User/Correction authority changes Instructions, with audit and pending-intent reconciliation. Upkeep also prevents removing over 50% when at least four notes exist; catch up at most 30 missed periods oldest first. Provider probes are passive, report availability/authentication without initiating interactive login; expose `saveProviderInstance`, `removeProviderInstance`, `refreshProviders`, `modelCatalog`, `providers`, `provider`. Populate `BotOrigin` on provider items and optional top-level origin in each provider-list, provider, and model-catalog payload, including empty results. Validate provider IDs and environment names per design §6.3, reject reserved backend IDs and custom model `default`; merge default, manifest, reported and custom sources deterministically, with reported labels/options winning; delete stale reports when driver changes. Project session families, work, active routines and accepted unstarted suggestions into exactly one lane. Look-around sets a read-only sandbox, zero permission wait and strips API keys; reject mutating workflows statically. Suggestions transition Open to Accepted to Started, or Open to Dismissed.

```rust
pub enum ApiScope { Read, Operate, Admin }
pub enum GrantActivation { Provisional, Active, Revoked }
pub struct ApiKeyRecord { pub id: GrantId, pub activation: GrantActivation, pub revoked_at: Option<UtcInstant>, pub scope: ApiScope }
pub struct PairingCodeSlot { pub digest: String, pub expires_at: UtcInstant, pub used_at: Option<UtcInstant> }
pub trait PairingService: Send + Sync {
    async fn mint(&self, address: &str, scope: ApiScope) -> Result<PairingEnvelope, PairingError>;
    async fn redeem(&self, request: RedeemRequest, peer: PeerAddress) -> Result<RedeemResponse, PairingError>;
    async fn reconcile_startup(&self) -> Result<(), PairingError>;
}
pub fn validate_pairing_address(address: &str) -> Result<ValidatedAddress, PairingError>;
pub fn required_scope(root: RootKind, field: &str) -> Option<ApiScope>;
pub trait RemoteRegistry: Send + Sync {
    async fn remove(&self, name: &str) -> Result<(), RemoteError>;
    async fn list(&self) -> Result<Vec<RemoteRecord>, RemoteError>;
}
pub fn route_selector(grant: RequestGrant, selector: Option<&str>) -> Result<Target, RemoteError>;
pub fn verify_remote_origin(record: &RemoteRecord, response: &RemoteResponse) -> Result<(), RemoteError>;
```

## Pairing and scope invariants

- Validate URL syntax, no control characters, whitespace, userinfo, query, fragment, or non-root path; normalize host case, IPv6 brackets and one trailing dot. Reject `localhost`, `*.localhost`, `*`, 0/8, 127/8, 169.254/16, 224/4, 240/4, `::`, `::1`, `fe80::/10`, `ff00::/8` and mapped IPv4 equivalents even on HTTPS. Parse legacy numeric forms before filtering. Plain HTTP is restricted to canonical 10/8, 172.16/12, 192.168/16, 100.64/10, `fc00::/7` and mapped private literals; public and hostnames require HTTPS.
- `rp1.<base64url>` carries address, server ID and a 256-bit CSPRNG secret; zeroize and never log the secret. One active SHA-256 digest slot is validated as 64 lowercase hex on load; TTL 600 seconds, scrub expired slots and audit `mint_replaced`. Redeem checks no Origin, JSON content type, <=4096 bytes, no-store, and 1–200 trimmed UTF-8 byte client name without controls or secret-leaking content before incrementing failures. Bound peer buckets to 1024 canonical IPv4 or IPv6 /64 entries; five failures lock only that peer with `429 pairing_rate_limited` for the code TTL. Never delete the global slot due to failed attempts; bound audit failure lines.
- Use `noko-fsafe` owner-only roots and `noko-flock` shared `api-keys.lock`. The shared `ApiKeyStore::verify` admits only `Active`, unrevoked and unexpired records; old records missing activation map `revoked_at == None` to Active, otherwise Revoked. No process-local quarantine. `server-identity.json` is stable, atomic, mode 0600.
- Three-Phase Provisional-Activation commit holds the exclusive lock: (1) append `redeem_intent` and fsync; (2) atomically write `used_at` and Provisional via temp fsync, rename and directory fsync; (3a) append and fsync `redeem_committed`; (3b) atomically persist Active and only then return HTTP 200 and token. Audit creation and rotation use 0600, no-follow, file and directory fsync; rotation carries forward every unresolved intentId/grantId record before atomic swap.
- Phase 1 failure leaves store unchanged. Phase 2 pre-rename failure removes temp, durably appends `redeem_aborted` and leaves code retryable. Any post-rename directory fsync failure, Phase 3 audit failure, or activation failure runs lock-held durable revocation retaining `used_at` and appends `redeem_rolled_back`; if revocation fails, append best-effort `redeem_uncertain`, never `redeem_aborted`, and return 503. A failed activation rename may have exposed an audited Active grant: record uncertainty and reconcile before serving after restart. Do not return the token on failure.
- Startup reconciliation under lock before serving: `redeem_uncertain` overrides even `redeem_committed` and revokes Provisional or Active while preserving `used_at`; revoke every remaining Provisional; absent grant with unresolved intent gets `redeem_aborted`; Active plus committed and no uncertainty remains audited and active. Operator recovery: `noko serve pairing list` and `noko serve pairing revoke --grant <id>`. Concurrent redemption yields exactly one success.
- `ScopePolicy` is exhaustive over 98 executable roots plus introspection: 30 Read queries, `Query.pairingGrants` and `Query.remotes` Admin, 20 Admin mutations, 46 Operate mutations. Introspection is Read. Admin mutations are pairing/remote/provider/bot-removal eight, ten config mutations, `enablePlugin` and `disablePlugin`; all other executable mutations are Operate. Unknown field returns None and `scope_insufficient`; compare all roots in each document against `Read < Operate < Admin`. CI checks exact SDL/table bijection.

## Remote routing and identity

Use `noko-fsafe` (0700 root, 0600 files and owner checks) and `noko-flock` `remotes.lock`; credential paths follow design §7.3. Names are 1–63 `[a-z0-9-]` bytes, not starting `-`, and not `local` or `unverified`. Remove an active remote and reset to local atomically. For paired callers `route_selector` maps absent/local to Local; reject every explicit non-local or `*` selector with `remote_forwarding_forbidden` before credential lookup.

For Bots and Ask, collect all received `X-Noko-Server-Id`, `extensions.origin.serverId`, and every payload origin serverId. A present malformed origin fails; at least one positive signal is required, all must match `record.server_id`, and cached identity is never evidence. Missing evidence returns `remote_identity_unverifiable`; disagreement returns `remote_server_mismatch`; neither returns data nor calls `touch_last_seen` or `update_last_known`. Legacy Query shapes that can be empty co-select `__nokoPeerOrigin: bots(filter: null) { origin { serverId } }`; legacy mutations lacking identity fail closed. Owner `--all-remotes` uses bounded concurrent read fanout, `noko-httpx` RefuseRedirects, no cookies, 30s timeout, bounded responses and per-peer failures without suppressing healthy results.

## Test matrix and pitfalls

| Area | Required assertions |
|---|---|
| Bots | Slug truncation, running delete/force, nonterminal tool-call cap, activity clamps, race and expiry on request resolution; pinned total-order laws and tie breaks; memory roundtrip/audit; 1–3 notes protected, read-only look-around, period replay, suggestion decisions. |
| Catalog | Save/remove/refresh/probe without login, all origin-bearing shapes including empty lists. |
| Address and code | Every forbidden CIDR, mapped/legacy numeric spelling, host normalization, private HTTP vs public TLS, malformed digest, expiration, no secret logs, pre-checks without failure increments; 1024-bucket bound, isolated fifth failure and valid unrelated peer. |
| Crash and audit | Fault inject each temp write/fsync/rename/directory fsync and audit append/fsync boundary, activation failure and catastrophic revocation; concurrent readers/processes reject Provisional; rotation preserves unresolved records; restart uncertain beats committed, retains used_at, and never returns an unaudited grant. Concurrent valid redemptions yield one winner. |
| Scope | SDL exact bijection and counts, introspection, unknown root denial, each root in multi-root documents, Query.remotes Admin. |
| Remote | All selectors checked before credential access; missing, malformed, mismatched and conflicting signals for empty and nonempty Bots/Provider/Ask shapes, alias for legacy Query, no data or metadata on failure, redirects refused, healthy fanout survives failed peer. |

Beware of assuming a rename is durable before directory fsync, losing unresolved audit records on rotation, treating cached peer identity as proof, or inferring a permission decision from timestamps. Exercise cross-process behavior rather than only in-memory mocks.

## Lean traceability and verification

`formal/NokoSpec/Services/BotPairingAuth.lean` models address exclusions, lockout isolation, activation/reconciliation, board ordering and anti-forwarding/identity; `formal/NokoSpec/Services/ServerAuthSandbox.lean` models authorization and activation. Implement corresponding Rust property and fault-injection tests against these invariants; proofs do not substitute for I/O tests. Formal modules are owned by separate Wave 1 plans.

```bash
CARGO_TERM_QUIET=true cargo test -p noko-bot -p noko-modelcatalog -p noko-pairing -p noko-remote
CARGO_TERM_QUIET=true cargo clippy -p noko-bot -p noko-modelcatalog -p noko-pairing -p noko-remote --all-targets -- -D warnings
cd formal && lake env lean -DwarningAsError=true NokoSpec/Services/BotPairingAuth.lean
```

## Completion criteria

- [ ] B1–B6 interfaces and invariants implemented; Phase 6 integration uses the shared activation and identity contracts.
- [ ] Test matrix, SDL bijection, cross-process fault and crash tests pass.
- [ ] Cargo checks and applicable Lean traceability verification pass; update progress and archive after review.

## Progress log

### Session: 2026-11-28
Plan authored; Rust implementation has not started. Dependencies and subsequent integration remain future work.
