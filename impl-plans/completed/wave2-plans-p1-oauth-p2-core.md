# Wave 2 Child Plan: Phase 1 OAuth/GoogleAuth & Phase 2 AI Agents Core/Drivers Rust Implementation Plans

**Plan ID**: `wave2-plans-p1-oauth-p2-core`
**Status**: Completed
**Design Reference**: `design-docs/specs/design-aiagents-acp.md` (§1, §4, §5.1, §5.2, §6, §7.1, §7.2, §8.1), `design-docs/specs/decisions.md` (D1-D21)
**Depends On**: None (Wave 1)
**Write Paths**:
- `impl-plans/active/p1-oauth-googleauth.md`
- `impl-plans/active/p2-aiagents-core-drivers.md`
- `impl-plans/active/wave2-plans-p1-oauth-p2-core.md`
**Shared Paths**: None
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent & Repository Context

Author two complete, execution-ready Rust implementation plans under `impl-plans/active/` for `noko` (D1-D21):

1. `impl-plans/active/p1-oauth-googleauth.md` — specifies `crates/noko-oauth` (pure provider-neutral OAuth 2.0 mechanisms) and `crates/noko-google-auth` (Google product/scope registry, private XDG storage, client registration & endpoint allowlisting, unified `CallbackServer`, `gcloud` runner, 17-step `Bootstrap::prepare` + `BootstrapMiddleware`, and `WriteRetry`-compliant HTTP auth middleware).
2. `impl-plans/active/p2-aiagents-core-drivers.md` — specifies `crates/noko-ai-agents` core & CLI/HTTP driver layer (all 9 vendors including `Antigravity`, provider config/routing, tool-policy presets & fail-closed trusted-variable template resolution, `Executor`/`Session`/`ReadinessChecker`, MCP pass-through, native process-group runner & `lineexchange`, `cliturn`, Claude Code & Cursor CLI drivers with replacement-before-append effort handoff, `WriteRetry`-gated `httpturn`, and OpenAI/Anthropic/Gemini/OpenRouter/Cursor API HTTP drivers).

Both plans remain in `impl-plans/active/` for future Rust coding phases.

## Explicit Non-Goals & Forbidden Paths

- **PLANNING PHASE ONLY**: Do NOT write Rust production code in `src/` or `crates/`, and do NOT edit `Cargo.toml`, `mise.toml`, `AGENTS.md`, `CLAUDE.md`, `impl-plans/README.md`, `formal/`, or `design-docs/specs/{architecture,command,decisions,design-aiagents-acp}.md`.
- Do NOT write to `/Users/taco/gits/tacogips/vemna` or `/Users/taco/gits/tacogips/riela`.
- Do NOT create or reference external Q&A files (`design-docs/user-qa/*`, `design-docs/qa/*`, `qa-index`).
- Do NOT write full Rust function bodies; specify crate/module layout, trait/type/error signatures, invariants, task breakdown, and test/verification matrices only.
- **D12**: Zero `"gateway"` in any user-facing CLI name, help text, or error prose (e.g., use `"Authentication configuration failed"`). Isolate legacy `*_GATEWAY_*` env prefixes and XDG dir fallbacks strictly inside `env.rs`.
- **D20**: Use `"plugin"` (never `"addon"`); keep `noko-oauth` and `noko-google-auth` as minimal shared kit crates with zero dependency on `noko` core runtime internals.
- Write strictly in English without emojis or private email addresses.

## Reference Patterns to Imitate

- Plan template & limits (<400 lines target, MAX 1,000 lines, <= 8 modules, <= 10 tasks): `impl-plans/templates/plan-template.md`, `impl-plans/README.md`.
- Accepted authoritative design: `design-docs/specs/design-aiagents-acp.md` §1, §4, §5.1, §5.2, §6, §7.1, §7.2.
- Read-only upstream references:
  - OAuth/GoogleAuth: `/Users/taco/gits/tacogips/vemna/impl-plans/completed/{p1-oauth,p1-googleauth-storage,p1-googleauth-bootstrap}.md`, `/Users/taco/gits/tacogips/vemna/internal/oauth/*.go`, `/Users/taco/gits/tacogips/vemna/internal/googleauth/{product.go,bootstrap.go,options.go,env.go,callback.go,middleware.go,upstream_test.go}`, `formal/NokoSpec/Common/{GoogleTokenSource,WriteRetry}.lean`.
  - AI Agents Core/Drivers: `/Users/taco/gits/tacogips/vemna/impl-plans/completed/{p2-aiagents-core,p2-aiagents-drivers-cli}.md`, `/Users/taco/gits/tacogips/vemna/impl-plans/active/p2-aiagents-drivers-http.md`, `/Users/taco/gits/tacogips/vemna/internal/aiagents/{vendor.go,provider.go,routing.go,childenv.go,driver/}`, `/Users/taco/gits/tacogips/riela/Sources/RielaCore/AgentToolPolicy{PresetArguments,Resolution}.swift`, `/Users/taco/gits/tacogips/riela/Sources/RielaAdapters/AgentGatewayNodeAdapter.swift:788-958`.

## Exact Deliverables & Required Plan Content

### 1. `impl-plans/active/p1-oauth-googleauth.md` (Target: 320-480 lines, <= 8 modules, <= 10 tasks)

Must specify both `crates/noko-oauth` (pure mechanisms, zero provider URLs, zero `std::env` calls) and `crates/noko-google-auth` (depends only on `noko-oauth` and `noko-tool-kit` + foundation consumer traits):
- **Modules (`noko-oauth` + `noko-google-auth`, <= 8 modules total)**: `noko_oauth::{pkce, codec, listener, token, browser}`, `noko_google_auth::{product, env, storage, client_config, callback, gcloud, bootstrap, http_auth}` (grouped cleanly into <= 8 plan modules).
- **Mandatory Contracts & Step 3 Verified Details**:
  - `noko-oauth`: S256 PKCE (`32`/`48`-byte verifier, 32-byte CSRF state, `plain` never emitted); RFC 3986 form/query codecs (`%20` space, literal `+`, sorted form bodies, reject malformed percent-escapes/non-origin-form); `LoopbackListener` (`127.0.0.0/8` or `::1`, opt-in `allow_non_loopback`, `max_request_bytes` 16,384/8,192, HTTP 400 on malformed request); `post_form` with `Policy::none()` redirects + 1 MiB cap + secret scrubbing; `BrowserOpener` (`https://`/`http://`, `/usr/bin/open` on macOS, `xdg-open` on `EnvMap["PATH"]` on Linux, explicit `EnvMap` closing `InheritEnv` gap, 500ms grace, `--no-open` live `ProgressWriter`).
  - `noko-google-auth`: all 9 shared bootstrap products (`calendar`, `gmail`, `docs`, `sheets`, `drive`, `analytics`, `marketing` [5 sub-products: `google-ads`, `adsense`, `admob`, `analytics-data`, `search-console` with exact role restrictions], `ocr`, `service`) + `youtube`; `GoogleTokenSource` precedence (`Explicit` -> `Stored` -> `Legacy && !revoked` -> `None` exit 4) + 60s refresh margin + per-profile `Mutex` + advisory `flock` with post-lock re-check; `ProfileName` (`1..=128` ASCII `[A-Za-z0-9_-]`); `create_private_dir` `openat(O_DIRECTORY|O_NOFOLLOW)` root walk (tolerating only root-owned `/var` & `/tmp` macOS symlinks, never modifying existing ancestors, `fstat` `uid==euid` & `mode & 0o077 == 0` on final dir), `private_read` (`<= 1 MiB`), atomic `0600` `private_write` + `fsync`; callback isolation rule (product client never falls back to shared `service` callback).
  - **Two distinct Google OAuth client input contracts**: (1) full schema at `clients register` & native OAuth load (`installed` XOR `web`, Google endpoint allowlist `https://accounts.google.com/o/oauth2/auth`, `https://accounts.google.com/o/oauth2/v2/auth`, `https://oauth2.googleapis.com/token`, validated `redirect_uris`, `Web` requires non-empty `SecretString` secret); (2) minimal Desktop `{"installed":{"client_id":"..."}}` for `gcloud login` (rejecting foreign explicit `auth_uri`/`token_uri` and `> 1 MiB`).
  - **Unified hardened `CallbackServer`** (D21): validates path, non-duplicate query keys, `state`, XOR(`code`, `error`), Google `iss`, allowlisted params, strict printable ASCII `33..=126` `<= 8192` bytes BEFORE sending HTTP 200; up to 32 HTTP 400 stray-probe rejections.
  - **17-step `Bootstrap::prepare`** anchored to `vemna/internal/googleauth/bootstrap.go:72-194`: explicitly detail step 13 `gcloud` revoke guards (explicit profile via `--credential` / `--profile` / `--oauth-profile`, reject duplicate/missing profile before spawning `gcloud`; exact `--confirm-credential <profile>` for the 5 guarded products `gmail`, `docs`, `sheets`, `drive`, `ocr` before spawning `gcloud`; revoke ONLY isolated `CLOUDSDK_CONFIG`; remove `provider.json` ONLY on exit 0), local-only `logout` preserving external credentials, `BootstrapMiddleware` propagating `cancel` + pull-based `stdin` + exit-4 D12-clean stderr envelope.
  - **`WriteRetry`-compliant HTTP auth middleware**: `Policy::none()`, `written_never_retries`, plus §4.2's separate single-401 reactive force-refresh + replay iff refreshable source + replayable body + auth-rejection policy.
- **Lean 4 Traceability**: Reuses `formal/NokoSpec/Common/GoogleTokenSource.lean` and `formal/NokoSpec/Common/WriteRetry.lean`.

### 2. `impl-plans/active/p2-aiagents-core-drivers.md` (Target: 320-480 lines, <= 8 modules, <= 10 tasks)

Must specify `crates/noko-ai-agents` core, policy, process, CLI drivers (Claude Code + Cursor CLI), and HTTP drivers (OpenAI, Anthropic, Gemini, OpenRouter, Cursor API):
- **Modules (<= 8 modules)**: `core` (`AGENT_PROTOCOL_VERSION = "1.0"`, `Vendor` all 9 ordered with `Antigravity` after `Cursor`, capability predicates, `SessionConfig`, `TurnInput`, `TurnResult`, `RetryPolicy`, `ChildEnvironment` redacted, `EnvMap` required), `routing` (`ProviderConfiguration` validation rejecting reserved `NOKO_*`/`RIELA_*`/`VEMNA_*` env vars, implicit `"custom"` provider/model, OpenRouter presets, `codex_configuration_overrides`, `claude_code_environment`, MCP pass-through v1 vs v2), `policy` (tool-policy presets `NoTools`/`WebSearch`, support matrix, exact 18 Codex disabled features, Claude preset args, **fail-closed trusted-variable template resolution**: pre-render presence & non-null check -> `TemplateResolutionFailed` with NO empty-string fallback, upstream shadowing -> `PolicyBlocked`, NUL/`>65_536` -> `InvalidInput`, literal pass-through, injected `\n`/`\r` & `{{...` -> leading `-` -> `PolicyBlocked`), `executor` (`Executor`, `Session`, `ReadinessChecker`, `EventSink`, scripted fake executor), `driver::proc` (Unix `setsid`/`setpgid`, `SIGTERM`->grace->`SIGKILL`, `128+sig`, 16 MiB cap, 2 KiB stderr tail, `lineexchange`), `driver::cli` (`cliturn`, `claudecode`, `cursor` + Phase 6 `cursor-cli-agent` handoff with exact **two-step effort-suffix resolution**: replacement of recognized explicit effort suffixes including `medium` preserving trailing `-fast` BEFORE non-GPT-5.5 append-`medium` omission; GPT-5.5 matched strictly as `base == "gpt-5.5" || base.starts_with("gpt-5.5-")` with `xhigh -> extra-high`; `composer-*` unchanged), `driver::httpturn` (**strict `NokoSpec.Common.WriteRetry.decide(stage, bytes_written, safe_method)` gate**: retry with bounded exponential backoff ONLY on verified pre-dispatch `stage == BeforeSend && !bytes_written && safe_method`; unclassified pre-dispatch `!safe_method` -> `stop`; post-transmission `bytes_written == true` -> unknown-outcome `-32010` with zero replay; received HTTP error responses `stage == Response` -> **zero response-stage replay** for all listed AI Agents POSTs; `Policy::none()`, 60s idle, 16 MiB line, 64 KiB error read, redact before 500-char truncation), `driver::http_vendors` (`openai` `/responses`, `anthropic` `/messages`, `gemini` `:streamGenerateContent` with redacted key, `openrouter` `/chat/completions`, `cursorapi` single-attempt `POST /agents` Basic auth with zero retries, explicit `Some(false)` serialization, no session reuse, rejecting images & `web_search`).
- **Lean 4 Traceability**: Map to `formal/NokoSpec/Agents/AgentDriverPolicy.lean` and `formal/NokoSpec/Common/WriteRetry.lean`.

## Pitfalls to Avoid

- **W2-HTTP-REPLAY**: Never allow `httpturn` to retry on unclassified pre-dispatch (`safe_method == false`), post-transmission disconnects (`bytes_written == true`), or received HTTP error responses (`stage == Response`). Match `NokoSpec.Common.WriteRetry.decide` verbatim.
- **W2-GCLOUD-REVOKE**: Never omit explicit profile selection aliases (`--credential`, `--profile`, `--oauth-profile`) or exact `--confirm-credential` for Gmail/Docs/Sheets/Drive/OCR.
- **W2-POLICY-BINDING**: Never let missing or `null` template bindings silently render as `""`; fail pre-render with `TemplateResolutionFailed`.
- **W2-CURSOR-EFFORT**: Never collapse effort-suffix replacement and append into one branch; `claude-sonnet-4-high-fast` + `medium` -> `claude-sonnet-4-medium-fast`, whereas `claude-sonnet-4-fast` + `medium` -> `claude-sonnet-4-fast`.

## Edit Safety & Drift Protocol

- Read `design-docs/specs/design-aiagents-acp.md` (§1, §4, §5.1, §5.2, §6, §7.1, §7.2) fresh before authoring.
- Modify ONLY the three declared `writePaths`; update only this plan's Progress Log after completing both deliverable plans.

## Tasks

### TASK-001: Author `impl-plans/active/p1-oauth-googleauth.md`
**Status**: Completed
**Parallelizable**: Yes
**Deliverables**: `impl-plans/active/p1-oauth-googleauth.md`

### TASK-002: Author `impl-plans/active/p2-aiagents-core-drivers.md`
**Status**: Completed
**Parallelizable**: Yes
**Deliverables**: `impl-plans/active/p2-aiagents-core-drivers.md`

## Completion Criteria

- [x] `impl-plans/active/p1-oauth-googleauth.md` exists, follows `impl-plans/templates/plan-template.md`, stays <= 1,000 lines (<= 8 modules, <= 10 tasks), covers 100% of design §4 + §6 + §7.1, and contains no Rust function bodies.
- [x] `impl-plans/active/p2-aiagents-core-drivers.md` exists, follows `impl-plans/templates/plan-template.md`, stays <= 1,000 lines (<= 8 modules, <= 10 tasks), covers 100% of design §5.1 + §5.2 + §6 + §7.2, and contains no Rust function bodies.
- [x] Both plans enforce D12, D14, D15, D19, D20, D21, zero external Q&A references, zero emojis, zero private emails.
- [x] Only declared `writePaths` were created/modified; Progress Log below is updated.

## Verification Commands & Required Evidence

Run in foreground from `/Users/taco/gits/tacogips/noko-wave2`:
```bash
wc -l impl-plans/active/p1-oauth-googleauth.md impl-plans/active/p2-aiagents-core-drivers.md
rg -n -i 'user-qa|qa-index|design-docs/qa|@tacogips\.me' impl-plans/active/p1-oauth-googleauth.md impl-plans/active/p2-aiagents-core-drivers.md; test $? -eq 1
rg -n 'GoogleTokenSource|WriteRetry|confirm-credential|oauth-profile|33\.\.=126|oauth2\.googleapis\.com/token' impl-plans/active/p1-oauth-googleauth.md
rg -n 'AgentDriverPolicy|WriteRetry|TemplateResolutionFailed|claude-sonnet-4-medium-fast|gpt-5\.5-|CursorApiOptions' impl-plans/active/p2-aiagents-core-drivers.md
```
Expected evidence: both line counts <= 1000; Q&A/private-email grep exits 1; all anchor symbol greps exit 0.

## Progress Log

### Session: 2026-11-28 (Step 4 Plan Authoring)
**Tasks Completed**: Plan specification created.
**Notes**: Ready for Wave 1 parallel execution.

### Session: 2026-11-28 (Step 6 Implementation)
**Tasks Completed**: TASK-001 and TASK-002 plan documents authored.
**Notes**: Scoped plan verification and independent review follow; Rust implementation remains downstream.
