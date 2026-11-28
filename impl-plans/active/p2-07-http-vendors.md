# IMPL-02 Wave 3: HTTP Vendor Drivers (OpenAI, Anthropic, Gemini, OpenRouter, Cursor API)

**Plan ID**: `p2-07-http-vendors`
**Status**: In Progress
**Parent Umbrella**: `impl-plans/active/p2-aiagents-core-drivers.md`
**Depends On**: `p2-01-workspace-core-contracts`, `p2-02-routing-policy`, `p2-04-httpturn-transport`
**Design Reference**: `design-docs/specs/design-aiagents-acp.md` (§§1.1, 5.2, 6, 8.1 item 3); `formal/NokoSpec/Common/WriteRetry.lean`

---

## 1. Intent, Context, and Ownership

Implement all 5 HTTP API vendor drivers — OpenAI (`src/driver/openai/`), Anthropic (`src/driver/anthropic/`), Gemini (`src/driver/gemini/`), OpenRouter (`src/driver/openrouter/`), and Cursor Cloud Agents API (`src/driver/cursorapi/`) — atop `driver::httpturn` inside `crates/ai-agents/noko-ai-agents`. Runs in parallel with `p2-06`, `p2-08`, and `p2-09` in Wave 3 with strictly disjoint `writePaths`.

### Write Ownership

- **writePaths**: `crates/ai-agents/noko-ai-agents/src/driver/openai`, `crates/ai-agents/noko-ai-agents/src/driver/anthropic`, `crates/ai-agents/noko-ai-agents/src/driver/gemini`, `crates/ai-agents/noko-ai-agents/src/driver/openrouter`, `crates/ai-agents/noko-ai-agents/src/driver/cursorapi`, `crates/ai-agents/noko-ai-agents/tests/http_vendors.rs`, `impl-plans/active/p2-07-http-vendors.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT use `reqwest` or edit `src/driver/httpturn/`, `Cargo.toml`, `Cargo.lock`, `src/lib.rs`, `src/driver/mod.rs`, or sibling Wave 3 directories (`cliturn`/`claudecode`/`cursor`/`antigravity`, `utilities`, `codex`).
- Do NOT retry ANY vendor POST on HTTP responses (`4xx`/`5xx`) or post-write failures (`bytes_written == true`); `cursorapi` MUST enforce `safe_method = false` (single attempt, zero retries even on pre-dispatch errors).
- Do NOT call `std::env::*` anywhere under `src/`; keep every `.rs` file `< 1000` lines.

---

## 2. Repository Patterns to Follow

- `driver::httpturn`: `StreamingHttpTransport`, `HttpxTransport`, `execute_streaming_with_retry`, `execute_buffered_with_retry`, `consume_sse`, `read_error_excerpt`.
- `noko_redact::Redactor`: register API keys BEFORE building requests/errors so Gemini `?key=<k>` and Authorization headers are scrubbed before any 500-char excerpt truncation.

---

## 3. Deliverables and Pinned Contracts

Each vendor exposes `pub struct <Vendor>Driver { transport: Arc<dyn StreamingHttpTransport>, clock: Arc<dyn Clock> }` with `pub fn new(transport: Arc<dyn StreamingHttpTransport>, clock: Arc<dyn Clock>) -> Self` and implements `Executor`:
1. **`OpenAiDriver`** (`src/driver/openai/mod.rs`):
   - Default base `https://api.openai.com/v1`, `POST <base>/responses`, `Authorization: Bearer <OPENAI_API_KEY>`, `previous_response_id` on session reuse, `tools: [{ "type": "web_search" }]` when web search enabled, data-URL image inputs rejecting encoded image payload `> 20 MiB` (`20 * 1024 * 1024` bytes) with `-32602`, SSE parsing for response deltas, reasoning, usage, and `response.id` -> `vendor_session_id`.
2. **`AnthropicDriver`** (`src/driver/anthropic/mod.rs`):
   - Default base `https://api.anthropic.com/v1`, `POST <base>/messages`, headers `x-api-key: <ANTHROPIC_API_KEY>` and `anthropic-version: 2023-06-01`, `max_tokens` default `4096`, `web_search_20250305` tool when web search enabled, base64 image blocks, SSE parsing for `content_block_delta` (text/thinking), `message_delta`/usage, `message_stop`.
3. **`GeminiDriver`** (`src/driver/gemini/mod.rs`):
   - Default base `https://generativelanguage.googleapis.com/v1beta`, `POST <base>/models/<model>:streamGenerateContent?alt=sse&key=<GEMINI_API_KEY>`, **API key registered in `Redactor` so URLs and error excerpts NEVER leak `key=<k>`**, system prompt as leading user/system content, `google_search` tool when enabled, inlineData image parts, SSE parsing for text/thought deltas and usage metadata.
4. **`OpenRouterDriver`** (`src/driver/openrouter/mod.rs`):
   - Default base `https://openrouter.ai/api/v1`, `POST <base>/chat/completions`, `Authorization: Bearer <OPENROUTER_API_KEY>`, `stream: true`, `stream_options: { "include_usage": true }`, `plugins: [{ "id": "web" }]` when web search enabled, SSE parsing including `[DONE]` sentinel and final usage chunk.
5. **`CursorApiDriver`** (`src/driver/cursorapi/mod.rs`):
   - Default base `https://api.cursor.com/v0`, single non-streaming `POST <base>/agents`, `Authorization: Basic base64("<CURSOR_API_KEY>:")`, **single-attempt (`safe_method = false`, zero retries)**, redirects refused.
   - Rejects image inputs (`!input.images.is_empty()`) and `web_search` with `AgentError::InvalidParams` (`-32602`) BEFORE network I/O.
   - Serializes `CursorApiOptions` (populated from `SessionConfig.cursor_api` or `SessionConfig.env` keys `CURSOR_REPOSITORY_URL`, `CURSOR_STARTING_REF`, `CURSOR_WORK_ON_CURRENT_BRANCH`, `CURSOR_AUTO_CREATE_PR`):
     - Non-empty `repository_url` (+ optional non-empty `starting_ref`) -> `"repos": [{ "url": ..., "startingRef": ...? }]`; omitted if absent/empty.
     - `work_on_current_branch: Option<bool>` and `auto_create_pr: Option<bool>`: `None` omitted; **`Some(false)` serialized explicitly as `false`**.
   - Never reuses `vendor_session_id` (every turn creates a new cloud agent); emits one `AgentEvent::ResponseSnapshot` (`result` when present else summary of `id`/`status`/`latestRunId`/`url`), returns `vendor_session_id = Some(id)`.

---

## 4. Key Pitfalls and Test Cases

- **Pitfalls**:
  - Using `#[serde(skip_serializing_if = "is_false")]` on `CursorApiOptions` booleans drops `Some(false)`; use `#[serde(skip_serializing_if = "Option::is_none")]` so `Some(false)` emits `false` and `None` is omitted!
  - Leaving Gemini's `?key=<secret>` unredacted in transport/HTTP error messages leaks credentials; ALWAYS scrub error text with `Redactor` containing the API key before returning `-32010`.
  - Allowing `CursorApiDriver` to pass `safe_method = true` or pass prior `vendor_session_id` violates §5.2.
- **Test cases (`crates/ai-agents/noko-ai-agents/tests/http_vendors.rs`)**:
  - `OpenAiDriver` -> verifies `/responses` request body, `Bearer` header, `previous_response_id` on turn 2, `web_search` tool, `> 20 MiB` image rejected `-32602` pre-I/O, SSE deltas + usage.
  - `AnthropicDriver` -> verifies `/messages`, `x-api-key` + `anthropic-version: 2023-06-01`, `max_tokens: 4096`, `web_search_20250305`, SSE text/thinking/usage.
  - `GeminiDriver` -> verifies `:streamGenerateContent?alt=sse&key=...`, `google_search`, and asserts that an HTTP 500 or transport error containing the full URL NEVER contains the API key substring.
  - `OpenRouterDriver` -> verifies `/chat/completions`, `stream_options.include_usage`, `plugins: [{id:"web"}]`, `[DONE]` handling.
  - `CursorApiDriver` -> verifies Basic auth `base64("<key>:")`, single-attempt (1 call even on pre-dispatch error), `Some(false)` serialized verbatim as `"workOnCurrentBranch":false` / `"autoCreatePr":false` while `None` omitted, no reuse across turns, `agent.created` snapshot fallback summary, and `-32602` rejection on images / `web_search`.
  - Non-2xx response on any vendor -> maps to `-32010` with redacted `<= 500`-char excerpt and 0 retries.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`; scoped strictly to owned files/target):
- `rustfmt --edition 2024 --check crates/ai-agents/noko-ai-agents/src/driver/openai/*.rs crates/ai-agents/noko-ai-agents/src/driver/anthropic/*.rs crates/ai-agents/noko-ai-agents/src/driver/gemini/*.rs crates/ai-agents/noko-ai-agents/src/driver/openrouter/*.rs crates/ai-agents/noko-ai-agents/src/driver/cursorapi/*.rs crates/ai-agents/noko-ai-agents/tests/http_vendors.rs`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-ai-agents --test http_vendors --locked -- -D warnings`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-ai-agents --test http_vendors --locked`

### Completion Criteria

- [x] All 5 HTTP vendor drivers implemented atop `driver::httpturn` with zero `reqwest`, zero `std::env`, and every `.rs` file `< 1000` lines.
- [x] All vendor protocol, redaction, `WriteRetry`, and `CursorApiOptions` tests in `tests/http_vendors.rs` pass under `--locked`.
- [x] All 3 verification commands exit `0`; Progress Log updated below.

---

## 6. Progress Log

### Session: 2026-11-29 (adversarial revision)
- Addressed P2-07-ADV-001, P2-07-ADV-002, and P2-07-ADV-003 with canonical stop reasons, protocol and policy preflight, and redacted streaming error handling that preserves session IDs; added regressions for each.
- Scoped rustfmt and offline locked clippy passed; offline locked nextest passed 16 tests. Complete logs: `tmp/impl-02-p2-aiagents/p2-07-http-vendors/adv-revision-20261129-{fmt,clippy,nextest}.log`. Independent re-review remains downstream.

### Session: 2026-11-29 (encoded credential redaction)
- Registered Gemini form-encoded credentials for redaction and added a transport-error regression for spaces and plus signs.
- Scoped rustfmt and offline locked clippy passed; offline locked nextest passed 13 tests. Complete logs: `tmp/impl-02-p2-aiagents/p2-07-http-vendors/encoded-key-final-{fmt,clippy,nextest}.log`. Formal reviews remain downstream.

### Session: 2026-11-29 (implementation)
- Implemented the five HTTP drivers and scoped protocol, retry, redaction, Cursor options, and incremental streaming regressions.
- Scoped rustfmt passed and offline locked nextest passed 12 tests; see `tmp/impl-02-p2-aiagents/p2-07-http-vendors/check-agent-02-{fmt,nextest}.log`.
- Scoped clippy exited 101 on `clippy::collapsible_if` in sibling-owned `src/inproc/mod.rs:125`; see `tmp/impl-02-p2-aiagents/p2-07-http-vendors/check-agent-02-clippy.log`. Rerun after the sibling repair. Formal reviews remain downstream.
- Continuation reran the exact scoped clippy command; it still exited 101 on the same sibling-owned warning. Complete log: `tmp/impl-02-p2-aiagents/p2-07-http-vendors/continuation-01-clippy.log`.
- A later rerun exposed a test mutex guard held across awaits; scoped the guard without removing assertions. Final scoped rustfmt and offline locked clippy passed, and nextest passed all 12 tests. Logs: `tmp/impl-02-p2-aiagents/p2-07-http-vendors/continuation-02-final-{fmt,clippy,nextest}.log`. Formal reviews remain downstream.

### Session: 2026-11-29
- **Status**: Planned (Wave 3 parallel child plan authored for `IMPL-02`).
- **Notes**: Disjoint from Wave 3 siblings `p2-06`, `p2-08`, `p2-09`.
