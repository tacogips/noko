# IMPL-02 Wave 2: Provider Routing, MCP Mapping, Tool-Policy Presets, and Trusted Templates

**Plan ID**: `p2-02-routing-policy`
**Status**: In Progress
**Parent Umbrella**: `impl-plans/active/p2-aiagents-core-drivers.md`
**Depends On**: `p2-01-workspace-core-contracts`
**Design Reference**: `design-docs/specs/design-aiagents-acp.md` (§§1.1, 1.2, 5.1, 7.2, 8.1 item 3); `formal/NokoSpec/Agents/AgentDriverPolicy.lean` (lines 87–93, 135–191)

---

## 1. Intent, Context, and Ownership

Implement provider configuration validation, implicit custom/OpenRouter routing, MCP v1/v2 pass-through validation and vendor rendering (`src/routing/`), and tool-policy presets plus fail-closed trusted-variable template resolution (`src/policy/`) inside `crates/ai-agents/noko-ai-agents`. Runs in parallel with `p2-03`, `p2-04`, and `p2-05` in Wave 2 with strictly disjoint `writePaths`.

### Write Ownership

- **writePaths**: `crates/ai-agents/noko-ai-agents/src/routing`, `crates/ai-agents/noko-ai-agents/src/policy`, `crates/ai-agents/noko-ai-agents/tests/routing_policy.rs`, `impl-plans/active/p2-02-routing-policy.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT modify `Cargo.toml`, `Cargo.lock`, `src/lib.rs`, `src/core/`, `src/env.rs`, `src/executor.rs`, or any sibling Wave 2 directory (`driver/`, `agent/`, `inproc/`).
- Do NOT call `std::env::*` anywhere under `src/` (including `#[cfg(test)]`).
- Do NOT use `"gateway"` in error prose or public docs (`D12`); keep every `.rs` file `< 1000` lines.

---

## 2. Repository Patterns to Follow

- Core types, `Vendor`, `EnvMap`, `ChildEnvironment`, `McpServer`, `is_reserved_runtime_env`: `crates/ai-agents/noko-ai-agents/src/core/` and `src/env.rs` (landed by `p2-01`).
- Formal specifications: `formal/NokoSpec/Agents/AgentDriverPolicy.lean:87-93` (`reservedRuntimeEnvVars`, `validateProvider`) and `:135-191` (`supportsPreset`, `checkTemplate`).

---

## 3. Deliverables and Pinned Contracts

### 3.1 Routing & MCP Pass-Through (`crates/ai-agents/noko-ai-agents/src/routing/`)

Split across `mod.rs`, `provider.rs`, `mcp.rs`:
- `pub struct EnvVarName(String)` validated as `^[A-Za-z_][A-Za-z0-9_]*$` and rejected if `env::is_reserved_runtime_env(&name)`.
- `pub struct ProviderConfiguration { pub name: String, pub base_url: url::Url, pub api_key_env: Option<EnvVarName> }`.
- `pub enum ProviderError { InvalidName(String), InvalidBaseUrl(String), InvalidApiKeyEnv(String), ReservedApiKeyEnv(String), MissingApiKey { env_var: String } }`.
- `pub fn validate_provider(name: &str, base_url: &str, api_key_env: Option<&str>) -> Result<ProviderConfiguration, ProviderError>`:
  - Strict validation order: (1) `name`: `^[a-z0-9][a-z0-9_-]*$`, len `1..=64`; (2) `base_url`: valid `url::Url` with UTS 46 / Punycode host, HTTPS OR loopback-only HTTP (`localhost`, `127.0.0.1`, `::1`), NO userinfo, NO query, NO fragment; (3) `api_key_env` (when `Some`): valid identifier AND not in the 18 reserved `NOKO_*`/`RIELA_*`/`VEMNA_*` runtime env names.
- `pub fn resolve_implicit_provider(vendor: Vendor, provider_name: Option<&str>, base_url: Option<&str>, model: Option<&str>, api_key_env: Option<&str>) -> Result<Option<(ProviderConfiguration, Option<String>)>, ProviderError>`:
  - Bare `--base-url` without `--provider-name` on `Vendor::Codex` or `Vendor::ClaudeCode` selects implicit provider `"custom"` and model `"custom"` (if model unset).
  - Built-in `"openrouter"` preset: `https://openrouter.ai/api/v1` (Codex) and `https://openrouter.ai/api` (Claude Code), default `api_key_env = "OPENROUTER_API_KEY"`.
- `pub fn codex_configuration_overrides(provider: &ProviderConfiguration) -> Vec<String>`: ordered `-c` arguments (`model_provider`, `model_providers.<name>.name`, `model_providers.<name>.base_url`, optional `model_providers.<name>.env_key` — NEVER secret values).
- `pub fn claude_code_environment(provider: &ProviderConfiguration, env: &EnvMap) -> Result<ChildEnvironment, ProviderError>`: sets `ANTHROPIC_BASE_URL`, sets `ANTHROPIC_AUTH_TOKEN` from `env[api_key_env]` (error naming env var ONLY if missing/empty, never value), and clears `ANTHROPIC_API_KEY=""` unless `api_key_env == "ANTHROPIC_API_KEY"`.
- MCP v1/v2 pass-through (`mcp.rs`):
  - `pub enum AcpMcpMode { V1, V2 }`
  - `pub fn validate_mcp_servers(mode: AcpMcpMode, vendor: Vendor, servers: &[McpServer]) -> Result<Vec<McpServer>, AgentError>`:
    - `V1`: accepts `server_type` absent or `"stdio"` with non-empty `command`; silently returns `Ok(vec![])` for non-MCP vendors.
    - `V2`: accepts ONLY `stdio` with absolute `command` and unique `name`s; rejects non-empty lists on non-MCP vendors with `AgentError::InvalidParams` (`-32602`).
  - `pub fn claude_mcp_config_args(servers: &[McpServer]) -> Result<Vec<String>, AgentError>`: emits `["--mcp-config", "<json>"]`.
  - `pub fn codex_mcp_override_args(servers: &[McpServer]) -> Vec<String>`: emits `-c mcp_servers.<sanitized_key>.{command,args,env}=...` with deterministic key sanitization and TOML string/array escaping.

### 3.2 Tool-Policy Presets & Trusted Templates (`crates/ai-agents/noko-ai-agents/src/policy/`)

Split across `mod.rs`, `presets.rs`, `template.rs`:
- Re-export `pub use crate::core::ToolPolicyPreset;` from `src/policy/mod.rs` (do NOT redefine a duplicate `ToolPolicyPreset` enum; canonical definition lives in `src/core/types.rs` from `p2-01`).
- `pub enum PolicyError { UnsupportedPreset { vendor: Vendor, preset: ToolPolicyPreset }, TemplateResolutionFailed(String), PolicyBlocked(String), InvalidInput(String) }`.
- `pub fn supports_preset(vendor: Vendor, preset: ToolPolicyPreset) -> bool`: matches `AgentDriverPolicy.lean:138-145` (`ClaudeCode | Codex | OpenAi | Anthropic | Gemini` -> both; `CursorApi` -> `NoTools` only; `Cursor | Antigravity | OpenRouter` -> neither).
- `pub const CODEX_DISABLED_FEATURES: [&str; 18]`: exact 18 feature names from `design-aiagents-acp.md` §5.1 (`apps`, `auth_elicitation`, `browser_annotation_api`, `browser_use`, `browser_use_external`, `browser_use_full_cdp_access`, `computer_use`, `goals`, `image_generation`, `in_app_browser`, `memories`, `plugin_sharing`, `plugins`, `remote_plugin`, `shell_tool`, `unified_exec`, `unified_exec_tty`, `view_image`).
- `pub fn codex_preset_arguments(preset: ToolPolicyPreset, session_reuse: bool, keep_client_mcp: bool) -> Vec<String>`: emits `--ignore-user-config`, `--ignore-rules`, `--strict-config`, `-c web_search="disabled"|"live"`, `-c tools.experimental_request_user_input.enabled=false`, `-c tools.update_plan.enabled=false`, optional `-c mcp_servers={}` (omitted ONLY when `NoTools && keep_client_mcp`), `--skip-git-repo-check`, optional `--ephemeral` (ONLY when `!session_reuse`), and `--disable <f>` for all 18 features.
- `pub fn claude_preset_arguments(preset: ToolPolicyPreset, keep_client_mcp: bool) -> Vec<String>`: emits `--tools ""|"WebSearch"`, optional `--allowedTools WebSearch`, `--strict-mcp-config`, optional `--mcp-config '{"mcpServers":{}}'`, `--disable-slash-commands`, `--setting-sources ""`.
- `pub type TemplateValues = BTreeMap<String, serde_json::Value>;`
- `pub fn resolve_arguments(templates: &[String], trusted: &TemplateValues, merged: &TemplateValues) -> Result<Vec<String>, PolicyError>`:
  - Literal arguments (zero `{{...}}` references) reject NUL bytes and UTF-8 len `> 65_536` (`InvalidInput`), passing through without injection checks.
  - Templated arguments bind ONLY from `trusted` (`node_variables` / `workflow_input`):
    1. Missing key or `serde_json::Value::Null` in `trusted` -> `Err(PolicyError::TemplateResolutionFailed(_))` (NEVER substitute empty string).
    2. If the same dotted path resolves to a different value in `merged` (upstream shadowing) -> `Err(PolicyError::PolicyBlocked(_))`.
    3. NUL byte or rendered len `> 65_536` bytes -> `Err(PolicyError::InvalidInput(_))`.
    4. Injected `\n` or `\r` not present in the raw template, OR template starting with `{{` rendering to a leading `-` option -> `Err(PolicyError::PolicyBlocked(_))`.

---

## 4. Key Pitfalls and Test Cases

- **Pitfalls**:
  - Checking `merged` before `trusted` or substituting `""` for `null` violates `template_missing_or_null_rejected` (`AgentDriverPolicy.lean:171-180`).
  - Checking injection before `hasNulOrOversize` violates `checkTemplate` precedence (`AgentDriverPolicy.lean:160-169`): order is missing/null -> shadowed -> NUL/oversize -> newline/leading-dash.
  - Non-loopback HTTP `base_url` (e.g., `http://example.com` or `http://127.0.0.1.evil.com`) MUST be rejected; IPv6 loopback `http://[::1]:8080` MUST be accepted.
  - `claude_code_environment` MUST NOT leak API key values in `MissingApiKey` errors or `Debug` output.
- **Test cases (`crates/ai-agents/noko-ai-agents/tests/routing_policy.rs`)**:
  - `proptest` over all 18 reserved runtime env names -> `validate_provider` always returns `ReservedApiKeyEnv`.
  - `proptest` over `(Vendor, ToolPolicyPreset)` -> exact parity with `AgentDriverPolicy.lean:supportsPreset`.
  - `validate_provider` -> enforces `name` -> `base_url` -> `api_key_env` order; rejects userinfo/query/fragment/non-loopback HTTP; accepts HTTPS and `localhost`/`127.0.0.1`/`::1` HTTP.
  - `codex_preset_arguments` -> verifies all 18 `--disable` flags, `--ephemeral` toggle on `session_reuse`, and `-c mcp_servers={}` omission only for `NoTools && keep_client_mcp`.
  - `resolve_arguments` -> distinct assertions for missing key (`TemplateResolutionFailed`), `null` value (`TemplateResolutionFailed`), upstream shadowing (`PolicyBlocked`), NUL byte (`InvalidInput`), `65_537` bytes (`InvalidInput`), injected `\n`/`\r` (`PolicyBlocked`), `{{x}}` rendering `"-flag"` (`PolicyBlocked`), and literal `"-flag"` with no template (`Ok`).
  - `validate_mcp_servers` -> v1 ignores non-MCP vendors; v2 rejects non-MCP vendors (`-32602`), relative command, duplicate names, and non-stdio types.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`; scoped strictly to owned files/target):
- `rustfmt --edition 2024 --check crates/ai-agents/noko-ai-agents/src/routing/*.rs crates/ai-agents/noko-ai-agents/src/policy/*.rs crates/ai-agents/noko-ai-agents/tests/routing_policy.rs`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-ai-agents --test routing_policy --locked -- -D warnings`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-ai-agents --test routing_policy --locked`

### Completion Criteria

- [x] `src/routing/` and `src/policy/` implement all pinned contracts with every `.rs` file `< 1000` lines and zero `std::env` calls.
- [x] All unit and `proptest` cases in `tests/routing_policy.rs` pass under `--locked`.
- [x] All 3 verification commands exit `0`; Progress Log updated below.

---

## 6. Progress Log

### Session: 2026-11-29
- **Status**: Planned (Wave 2 parallel child plan authored for `IMPL-02`).
- **Notes**: Depends only on `p2-01-workspace-core-contracts`; disjoint from `p2-03`, `p2-04`, `p2-05`.

### Session: 2026-11-29 — implementation
- Implemented provider routing, MCP validation and rendering, tool-policy presets, and trusted template resolution; added seven routing and policy tests including property tests.
- Scoped rustfmt, offline locked clippy, and offline locked nextest passed (7 tests); complete logs: `tmp/impl-02-p2-aiagents/p2-02-routing-policy/{fmt-final2,clippy-final2,test-final2}.log`.
- Formal test-integrity and adversarial reviews and serial integration review remain downstream.
