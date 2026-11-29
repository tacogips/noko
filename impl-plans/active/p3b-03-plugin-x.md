# IMPL-03B Wave 4: X Official Plugin (`crates/plugins/x`, `bins/noko-x-{reader,writer}`)

**Plan ID**: `p3b-03-plugin-x`
**Status**: In Progress
**Parent Umbrella**: `impl-plans/active/p3-plugin-x-instagram.md`
**Depends On**: `p3b-02b-scaffold-web-storage-apple`
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` (§1.2–§1.4, §2.1, §7.2(1), §8 W4-D21-01..02); `formal/NokoSpec/Plugins/SocialWebApple/SocialTierPolicy.lean`

---

## 1. Intent, Context, and Non-Goals

Implement the full X official plugin (`noko-plugin-x-{core,read,write,cli}`) and both tier-isolated binaries (`bins/noko-x-reader`, `bins/noko-x-writer`) with 100% parity for all 82 Query operations, 65 Mutation operations, byte-level CRLF/LF streaming, and all 3 read-only workflow adapter engines (`sdk_reader`, `collect`, `digest`) inside `noko-x-reader`.

**Non-Goals**:
- Do NOT edit `Cargo.toml`, `Cargo.lock`, or any other plugin/foundation crate.
- Do NOT make live calls to `api.twitter.com`/`api.x.com` unless `NOKO_TEST_LIVE_X=1` is set in an explicitly opt-in test.
- Do NOT hardcode `@tacogips` or any personal account default anywhere (W4-D21-02 / `F5`).

### Write Ownership

- **writePaths**: `crates/plugins/x/noko-plugin.toml`, `crates/plugins/x/core/src`, `crates/plugins/x/core/tests`, `crates/plugins/x/read/src`, `crates/plugins/x/read/tests`, `crates/plugins/x/write/src`, `crates/plugins/x/write/tests`, `crates/plugins/x/cli/src`, `crates/plugins/x/cli/tests`, `bins/noko-x-reader/src`, `bins/noko-x-writer/src`, `impl-plans/active/p3b-03-plugin-x.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `["target", ".mise/cache"]`

---

## 2. Existing Code to Imitate & File-Level Changes

Imitate `crates/plugins/notion/{core,read,write,cli}/src` and `bins/noko-notion-reader/src/main.rs` (composition-root `EnvMap` snapshot + zero ambient `std::env` in libs + `noko-httpx` + `noko-redact` + `noko-cliargs` + `noko-buildinfo`).

1. **`crates/plugins/x/core/src/`**:
   - `error.rs`: `XError` + exit-code map (`VALIDATION_ERROR`=2, `AUTH_MISSING`=3, `AUTH_INVALID`/`EXPIRED`/`REVOKED`=4, `PERMISSION_DENIED`=5, `RESOURCE_NOT_FOUND`=6, `CONFLICT`=7, `RATE_LIMITED`=8, `UPSTREAM_FAILURE`/`NETWORK_FAILURE`=9, `UNSUPPORTED`/`INTERNAL_ERROR`=10).
   - `env.rs` / `redact.rs`: internal compatibility keys (`X_GW_*`, `NOKO_X_DIGEST_ACCOUNT_USERNAME`, `RIELA_X_DIGEST_ACCOUNT_USERNAME`, `X_GW_ACCOUNT_USERNAME`, `X_GW_USER_MEMORY_JSON[_n]`/`_PARTS`) with fail-closed conflict detection when canonical and legacy keys disagree; `Zeroizing<String>` secrets; full-text redaction (verbatim + URL-encoded + `Authorization` + sensitive query/JSON fields) before truncation.
   - `gqlscan.rs` + `schema.graphql` + `catalog.rs`: textual GraphQL scanner (balanced literals, argument extraction, single-operation enforcement, directive/fragment-spread rejection), embedded public SDL, and names-only 82-query + 65-mutation capability table.
   - `auth.rs` + `http.rs` + `memory.rs`: RFC 5849 OAuth 1.0a signer via `ring::hmac::HMAC_SHA1_FOR_LEGACY_USE_ONLY` + `base64`, OAuth 2.0 PKCE loopback via `noko-oauth` + `noko-kinko`, `noko-httpx` transport with `RefuseRedirects`, `GET`-only retry (`AutomaticRetryCount == 0` for mutations, `--retry 0` for workflow reads/collect), `ResourceUsage`, `UserMemory`, `XExecutor` trait (fail-closed default test stub), `doctor`.
2. **`crates/plugins/x/read/src/`**:
   - `queries.rs`: all 82 Query operations (timelines, bounded `followingTimeline`, posts, users, search, lists, DMs, reply hydration capped at 25 expansions, 38 OpenAPI parity queries, 2 file-download queries via `noko-fsafe` root-pinned `O_NOFOLLOW` + atomic rename, extended/MCP queries).
   - `stream.rs`: `/2/tweets/sample/stream` and `/2/tweets/search/stream` (`max_events` 1..=1000 default 100, `duration` 1s..=86400s default 30s, reconnect backoff). **W4-D21-01**: split raw bytes on `\r\n` and `\n` immediately without buffering until EOF; pre-response transport failure returns `NETWORK_FAILURE` (exit 9).
   - `sdk_reader.rs`: `noko/x-read`, legacy `riela/x-gateway-read` (`config.operation` vs `config.queryTemplate` mutual exclusion, `legacyDocumentByteLimit`, `config.providerFailure` `"fail"|"output"`, `{ok:true,data}` -> `xGateway.{data,response,runtime}`), and legacy `riela/x-gateway-reader` (`{operation,arguments,select,postprocess,userCache,usageCache,usageScope}`, strict credential allowlist, `NOKO_PLUGIN_STATE_DIR` bounded cache via `noko-sqlitex`/`noko-fsafe`, `extensions.{resourceUsage,userCacheStatus,usageCacheStatus}`), pinned `--retry 0` with step-deadline cap.
   - `collect.rs`: `noko/x-collect` / `riela/x-collect` (strict config keys subset, 8 MiB caps, `XLookupCollection` budget `8_000_000 - context_bytes - 64`, `XAuthorCollector` `accountMe == options.expected` or `policyBlocked`, cursor pre-validation before paid search, 11s `searchEndLag`, 6 MiB post ceiling, `fresh_head_receipt`, deterministic `authorSampling`, `when: { always: true }`).
   - `digest.rs`: all 5 `noko/x-digest` / `riela/x-digest` operations (`read-state`, `normalize-fetched-posts`, `validate-summary-output`, `persist-state`, `no-digest-output`), private file prefixes confined by `noko-fsafe` or SQLite KV under `NOKO_PLUGIN_STATE_DIR`, explicit `accountUsername` resolution failing closed with `VALIDATION_ERROR` if unset (W4-D21-02 `F5`), `maxPosts` clamped `5..=50`, hallucinated topic ID dropping, `when: { should_send_telegram }`.
3. **`crates/plugins/x/write/src/`**:
   - All 65 Mutation operations (posts, social, lists, DMs, 33 OpenAPI parity mutations, 3 file uploads, extended/MCP mutations, article draft/publish), chunked `INIT`/`APPEND`/`FINALIZE`/`STATUS` media uploads, configurable upload byte ceiling (default 512 MiB rejected before buffering per W4-D21-02).
4. **`crates/plugins/x/cli/src/` + `bins/noko-x-{reader,writer}/src/main.rs`**:
   - Global flags (`--json`, `--pretty`, `--trace-id`, `--timeout-ms`, `--retry`, `--retry-backoff`, `--retry-base-ms`, `--retry-max-ms`, `--media-root-dir`, auth flags) and commands (`auth verify|scopes|oauth2`, `doctor`, `graphql query|schema`, `stream sample|filtered`, `collect`, `digest`, `sdk-query`, `capabilities list|get`, `health`, `version`).
   - `version` (note `units.toml` `version_command = "version"`) reports `runtime: "rust"` and `noko-x-reader` / `noko-x-writer` with zero `"gateway"` or `"Swift"` text.
   - `noko-x-writer` rejects queries, `stream`, `collect`, `digest`, and `sdk-query` with `UNSUPPORTED` (exit 10).

---

## 3. Key Pitfalls & Test Matrix

- **Pitfalls**: Never split stream chunks as UTF-8 `lines()` until EOF — parse raw byte buffer incrementally on `\r\n` and `\n`. Never allow `config.operation` + `config.queryTemplate` together on `riela/x-gateway-read`. Keep every `.rs` file `< 1000` lines (split 82 queries / 65 mutations across domain submodules).
- **Required Tests**:
  - Split `\r\n` and `\n` across chunk boundaries -> each NDJSON event emitted immediately.
  - Pre-response stream connection failure -> `NETWORK_FAILURE` exit 9.
  - `riela/x-gateway-read` `queryTemplate` + `providerFailure: "output"` -> structured failure payload; conflicting `arguments` -> rejected.
  - Workflow read/collect -> effective retry count is 0 and per-request timeout bounded by remaining deadline.
  - `x-digest` `read-state` with no account env/input -> `VALIDATION_ERROR`, zero default username.
  - Symlink media/digest download -> rejected by `noko-fsafe`; upload > 512 MiB -> rejected before buffering.
  - `noko-x-writer` invoked with query/stream/collect/digest -> `UNSUPPORTED` exit 10.
  - Canonical + legacy env conflict -> invalid-config error; verbatim + URL-encoded secret in provider error -> redacted before truncation.

---

## 4. Verification & Completion Criteria

Run in foreground:
1. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-plugin-x-core -p noko-plugin-x-read -p noko-plugin-x-write -p noko-plugin-x-cli -p noko-x-reader -p noko-x-writer -- --check` -> exit 0.
2. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-plugin-x-core -p noko-plugin-x-read -p noko-plugin-x-write -p noko-plugin-x-cli -p noko-x-reader -p noko-x-writer --all-targets --locked -- -D warnings` -> exit 0.
3. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-x-core -p noko-plugin-x-read -p noko-plugin-x-write -p noko-plugin-x-cli -p noko-x-reader -p noko-x-writer --locked` -> exit 0.

- [ ] All 82 queries, 65 mutations, stream, sdk-reader, collect, digest, CLI, and tier binaries implemented with every `.rs` file `< 1000` lines.
- [ ] All offline tests and verification commands pass under `--locked`; Progress Log updated.

---

## Progress Log

### Session: 2026-11-29
- **Status**: Plan authored for `IMPL-03B` Wave 4.

### Session: 2026-11-29 (implementation)
- **Status**: In Progress. Implemented an incremental byte-level stream framing seam and focused tests.
- **Remaining**: X operation catalog and execution, authentication, transport, workflow adapters, CLI, tier binaries, and the remaining required regression tests.
- **Verification**: Package-scoped offline fmt and clippy passed; nextest passed 2 tests. Logs: `tmp/impl-03b-p3b-plugins-social-web-apple/p3b-03-plugin-x/{fmt,clippy,nextest}-final.log`. These checks cover only the current partial implementation.

### Session: 2026-11-29 (continuation 1)
- Added error exit mappings, explicit environment alias conflict checks, SDK request validation and retry/deadline policy, bounded upload input, and fail-closed tier CLI identity and rejection behavior, with unit tests.
- These components are not connected to provider execution. Operation parity, authentication, transport, redaction, workflow engines, and full CLI remain incomplete. Completion criteria remain unchecked.
- Scoped offline fmt and clippy passed; nextest passed 11 tests. Complete logs: `tmp/impl-03b-p3b-plugins-social-web-apple/p3b-03-plugin-x/fmt-continuation1-rerun.log`, `clippy-continuation1.log`, and `nextest-continuation1.log` in that directory. These gates cover the partial source only.

### Session: 2026-11-29 (continuation 2)
- Added OAuth 1 signing and a conservative GraphQL lexical guard, partial digest processing, chunked upload orchestration, and request mappings for 14 mutations. These components are not integrated with authenticated provider transport or workflow dispatch.
- Scoped offline fmt and clippy passed; nextest passed 23 tests. Logs: `tmp/impl-03b-p3b-plugins-social-web-apple/p3b-03-plugin-x/{fmt,clippy,nextest}-continuation2-final.log`.
- The full operation catalog, remaining mutations and queries, provider execution, workflow engines, and CLI remain incomplete. Completion criteria remain unchecked.
