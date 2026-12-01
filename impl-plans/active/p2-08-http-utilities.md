# IMPL-02 Wave 3: Non-ACP HTTP Utilities (Models/Pricing, Decisions, Transcription)

**Plan ID**: `p2-08-http-utilities`
**Status**: In Progress
**Parent Umbrella**: `impl-plans/active/p2-aiagents-agent-cli-embed.md`
**Depends On**: `p2-01-workspace-core-contracts`, `p2-02-routing-policy`, `p2-04-httpturn-transport`
**Design Reference**: `design-docs/specs/design-aiagents-acp.md` (§§1.1, 5.5, 6, 7.2, 8.1 item 3, 8.2 item 5); `formal/NokoSpec/Agents/AgentDriverPolicy.lean` (lines 192–228); `formal/NokoSpec/Common/WriteRetry.lean`

---

## 1. Intent, Context, and Ownership

Implement the three HTTP-backed non-ACP utility modules — model catalog & pricing (`src/utilities/models/` + embedded `assets/model-prices.json`), replay-safe OpenRouter decisions (`src/utilities/decisions/`), and audio transcription (`src/utilities/transcription/`) — inside `crates/ai-agents/noko-ai-agents`. Runs in parallel with `p2-06`, `p2-07`, and `p2-09` in Wave 3 with strictly disjoint `writePaths`.

### Write Ownership

- **writePaths**: `crates/ai-agents/noko-ai-agents/src/utilities/models`, `crates/ai-agents/noko-ai-agents/src/utilities/decisions`, `crates/ai-agents/noko-ai-agents/src/utilities/transcription`, `crates/ai-agents/noko-ai-agents/assets/model-prices.json`, `crates/ai-agents/noko-ai-agents/tests/http_utilities.rs`, `impl-plans/active/p2-08-http-utilities.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT modify `src/utilities/mod.rs`, `src/utilities/usage/` (`p2-10`), `src/driver/`, `Cargo.toml`, `Cargo.lock`, or sibling Wave 3 modules.
- Do NOT use `reqwest` or `std::env::*`; resolve pricing cache directories strictly via `env::resolve_pricing_cache_dirs(&env)`.
- Do NOT port the Swift-only remote-URL or non-HTTP `URLResponse` tests (`design-aiagents-acp.md` §8.2 item 5); accept local `Path` only so remote URLs are unrepresentable.

---

## 2. Repository Patterns to Follow

- `driver::httpturn`: `StreamingHttpTransport`, `execute_buffered_with_retry`, `decide`, `DispatchStage`, `RetryDecision`, `TransportFailure`.
- `noko_httpx::parse_retry_after` and `noko_redact::Redactor`.
- Formal classification precedence: `formal/NokoSpec/Agents/AgentDriverPolicy.lean:192-228` (`classifyTranscriptionFailure`).

---

## 3. Deliverables and Pinned Contracts

### 3.1 Models & Pricing (`src/utilities/models/` + `assets/model-prices.json`)

- `pub enum PricingMode { Auto, Offline, Off }`.
- `pub struct ModelPricing { pub input_per_million_usd: f64, pub output_per_million_usd: f64, pub source: String }`.
- `pub struct ModelInfo { pub id: String, pub display_name: Option<String>, pub context_window: Option<u64>, pub pricing: Option<ModelPricing> }`.
- `pub struct ListModelsRequest { pub vendor: Vendor, pub protocol_version: String, pub base_url: Option<String>, pub api_key_env: Option<String>, pub pricing_mode: PricingMode, pub env: EnvMap }`.
- `pub async fn list_models(req: ListModelsRequest, transport: &dyn StreamingHttpTransport, clock: &dyn Clock, cancel: &CancellationToken) -> Result<Vec<ModelInfo>, AgentError>`:
  - Checks `protocol_version == "1.0"`, then rejects CLI vendors (`vendor.is_cli()`) with `-32020` (`UnsupportedCapability`) before I/O.
  - Issues `GET <base>/models` with `15s` timeout, `64 MiB` (`67_108_864`-byte) body cap, redirects refused.
  - Attaches pricing per `pricing_mode` (`Off` skips; `Offline` skips remote fetch; `Auto` checks cache under `<cache_dir>/noko-ai-agents/`, read-only legacy fallback `<cache_dir>/agent-gateway/`, LiteLLM remote fetch -> fallback table -> embedded `assets/model-prices.json` via `include_str!`). Uses `vendor.pricing_lookup_keys(&model.id)` (including Antigravity's `gemini/<model>` -> `<model>`).
  - **Pricing failure MUST NEVER fail `list_models`**; models are returned with `pricing: None`.

### 3.2 Replay-Safe Decisions (`src/utilities/decisions/`)

- `pub enum DecisionKind { Choice { options: Vec<String> }, Score { min: f64, max: f64 }, Noul }`.
- `pub struct DecisionRequest { pub protocol_version: String, pub model: String, pub prompt: String, pub kind: DecisionKind, pub base_url: Option<String>, pub api_key_env: Option<String>, pub safe_method: bool, pub retry: RetryPolicy, pub env: EnvMap }`.
- `pub struct DecisionResult { pub value: serde_json::Value, pub raw: serde_json::Value }`.
- `pub async fn decide(req: DecisionRequest, transport: &dyn StreamingHttpTransport, clock: &dyn Clock, cancel: &CancellationToken) -> Result<DecisionResult, AgentError>`:
  - Validates `protocol_version == "1.0"` and request shape (`Choice` non-empty unique options, `Score` finite `min < max`, `Noul` valid prompt) -> `-32602` (`InvalidParams`) before I/O.
  - Sends OpenRouter `POST <base>/decisions` using `execute_buffered_with_retry(..., req.safe_method, req.retry, ...)`:
    - Retries with bounded exponential backoff ONLY when `WriteRetry::decide` returns `Retry` (`stage == BeforeSend && !bytes_written && safe_method` and not cancelled).
    - Unclassified pre-dispatch (`safe_method == false`) returns `Stop` in 1 call; HTTP error responses (`stage == Response`) perform 0 retries; post-transmission transport failures (`bytes_written == true`) return unknown-outcome `-32030` (`unknown_outcome: true`) with 0 retries.
  - Validates response payload against `req.kind` -> invalid response returns `-32031`.

### 3.3 Transcription (`src/utilities/transcription/`)

- `pub enum TranscriptionFailureKind { QuotaExhausted, RateLimited, ServerError, AuthFailed, InvalidRequest, Transport, Unknown }`.
- `pub struct TranscriptionError { pub code: i64, pub kind: TranscriptionFailureKind, pub status: Option<u16>, pub retry_after_secs: Option<u64>, pub excerpt: String /* <= 500 bytes after redaction */, pub raw_body: String /* <= 16_384 bytes after redaction */ }` (implements `Debug`, `Display`, `std::error::Error`, preserving `-32021`/`-32602` pre-I/O codes alongside classified post-I/O fields for tests and `p2-10` CLI formatting).
- `pub struct TranscriptionRequest { pub vendor: Vendor, pub protocol_version: String, pub timeout: Duration, pub audio_path: PathBuf, pub mime_type: String, pub model: Option<String>, pub base_url: Option<String>, pub api_key_env: Option<String>, pub env: EnvMap }`.
- `pub fn classify_transcription_failure(transport_error: bool, vendor_quota: bool, vendor_rate_limit: bool, http_status: u16) -> TranscriptionFailureKind` (exact match to `AgentDriverPolicy.lean:200-208`).
- `pub async fn transcribe(req: TranscriptionRequest, transport: &dyn StreamingHttpTransport, clock: &dyn Clock, cancel: &CancellationToken) -> Result<Transcript, TranscriptionError>`:
  - **Exact 7-step pre-I/O validation order**: (1) `vendor` in `{OpenAi, Gemini, OpenRouter}` else `-32021`; (2) `protocol_version == "1.0"`; (3) `timeout > 0`; (4) non-empty API key in `req.env`; (5) `!cancel.is_cancelled()`; (6) local `audio_path` regular file `<= 25_000_000` bytes; (7) valid audio MIME type.
  - Single non-retried wire request (`safe_method = false`, `max_attempts = 1`), redirects refused.
  - Parses `Retry-After` via `noko_httpx::parse_retry_after`.
  - **Scrubs FULL response body via `Redactor` (containing API key) BEFORE truncating** to `500`-byte `excerpt` and `16_384`-byte `raw_body`.

---

## 4. Key Pitfalls and Test Cases

- **Pitfalls**:
  - Checking `audio_path` before `vendor`/`protocol_version`/`credential`/`cancel` violates the exact 7-step validation order.
  - Redacting AFTER truncating `excerpt` (500 bytes) or `raw_body` (16,384 bytes) leaks half a secret spanning the truncation boundary.
  - Inferring non-dispatch from absence of HTTP response in `decisions` violates `WriteRetry.lean`; `bytes_written == true` MUST return unknown-outcome `-32030` with 0 retries.
- **Test cases (`crates/ai-agents/noko-ai-agents/tests/http_utilities.rs`)**:
  - `list_models` -> CLI vendors return `-32020`; redirects refused; `> 64 MiB` response rejected; pricing fallback chain (cache -> read-only legacy `agent-gateway/` -> LiteLLM -> embedded `model-prices.json`); pricing network failure still succeeds returning models.
  - `decide` -> invalid `Choice`/`Score` -> `-32602`; invalid response -> `-32031`; `WriteRetry` matrix asserting exact transport call counts (`BeforeSend + !bytes_written + safe_method` retries with bounded backoff; `safe_method = false` calls once; `bytes_written = true` calls once and returns `-32030`; HTTP `429`/`500` calls once).
  - `transcribe` -> `proptest` on `classify_transcription_failure` matching `AgentDriverPolicy.lean:210-228` (transport > vendor quota > vendor rate limit > 401/403 > 429 > 5xx > 4xx > unknown); exact 7-step pre-I/O error order verified; `25_000_001`-byte file rejected before I/O; single request with zero retries; secret spanning byte 495..520 AND byte 16_370..16_400 completely redacted before truncation.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`; scoped strictly to owned files/target):
- `rustfmt --edition 2024 --check crates/ai-agents/noko-ai-agents/src/utilities/models/*.rs crates/ai-agents/noko-ai-agents/src/utilities/decisions/*.rs crates/ai-agents/noko-ai-agents/src/utilities/transcription/*.rs crates/ai-agents/noko-ai-agents/tests/http_utilities.rs`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-ai-agents --test http_utilities --locked -- -D warnings`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-ai-agents --test http_utilities --locked`

### Completion Criteria

- [x] `models`, `decisions`, `transcription`, and `assets/model-prices.json` implemented with zero `reqwest`, zero `std::env`, and every `.rs` file `< 1000` lines.
- [x] All unit and `proptest` suites in `tests/http_utilities.rs` pass under `--locked`.
- [x] All 3 verification commands exit `0`; Progress Log updated below.

---

## 6. Progress Log

### Session: 2026-11-29
- **Status**: Planned (Wave 3 parallel child plan authored for `IMPL-02`).
- **Notes**: Disjoint from Wave 3 siblings `p2-06`, `p2-07`, `p2-09`.

### Session: 2026-11-29 — Implementation
- **Status**: Implementation complete; formal review and combined-tree integration remain downstream.
- **Notes**: Implemented model pricing and cache fallback, replay-safe decisions, and provider-specific transcription with validation and redaction. The decisions adapter prevents retries for unwritten `Sending` failures; shared transport behavior requires integration review.
- **Self-check**: Corrected invalid decision protocol handling and strengthened oversized-response, pricing fallback, and invalid-response assertions.
- **Verification**: Scoped rustfmt and offline locked clippy exited 0; offline locked nextest passed 14 tests. Complete logs: `tmp/impl-02-p2-aiagents/p2-08-http-utilities/check-agent-final3-fmt.log`, `check-agent-final3-clippy.log`, and `check-agent-final3-nextest.log` in the same directory.

### Session: 2026-11-29 — Test-integrity revision
- **Changes**: Addressed P2-08-TI-001 through P2-08-TI-003 with boundary-prefix redaction assertions, missing-file validation ordering, partitioned property inputs, and deterministic classification precedence tests. Preserved existing tests.
- **Verification**: Scoped rustfmt and offline locked clippy exited 0; offline locked nextest passed 16 tests. Complete logs: `tmp/impl-02-p2-aiagents/p2-08-http-utilities/check-agent-ti-revision-fmt.log`, `check-agent-ti-revision-clippy.log`, and `check-agent-ti-revision-nextest.log` in the same directory. Independent review remains pending.

### Session: 2026-11-29 — Adversarial revision
- **Changes**: Addressed P2-08-ADV-001 with vendor-specific model authentication and Cursor API base URL; addressed P2-08-ADV-002 with provider error signal extraction and regression tests for classification and Retry-After.
- **Verification**: Scoped rustfmt and offline locked clippy exited 0; offline locked nextest passed 18 tests. Complete logs: `tmp/impl-02-p2-aiagents/p2-08-http-utilities/check-agent-adv-revision-fmt.log`, `check-agent-adv-revision-clippy.log`, and `check-agent-adv-revision-nextest.log` in the same directory. Independent review remains pending.

### Session: 2026-12-01 — Phase 6 transport coverage
- Added synthetic loopback wire coverage for the actual decisions HTTP transport and fixed LiteLLM pricing fetch, with the pricing rewrite confined to the exact production URL and a loopback origin. The tests cover request shape, synthetic credentials, absent credentials, redirects, malformed and oversized responses, and failure fallback.
- Live smoke contract: decisions, generation, and transcription are POST operations and do not expose a clearly read-only smoke operation. The LiteLLM pricing fetch is a public unauthenticated GET, so it does not offer a dedicated-credential smoke contract. No live requests were made.
- **Verification**: Rust 1.100.0; locked offline `cargo test -p noko-ai-agents` for `decision_pricing_wire`, `generation_wire`, `transcription_json_wire`, and `transcription_openai_wire` passed 11 tests, exit 0 (`target/phase6-ai-wire/verification-tests.log`). Package `cargo fmt -- --check` exited 0 (`target/phase6-ai-wire/verification-fmt.log`); touched test file is 259 lines, limit check exited 0 (`target/phase6-ai-wire/verification-lines.log`). Toolchain evidence: `target/phase6-ai-wire/verification-rustc.log`.
