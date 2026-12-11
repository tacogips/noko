# IMPL-03B Wave 4: Web Official Plugin & Public-Web SSRF Guard (`crates/plugins/web`, `bins/noko-web`)

**Plan ID**: `p3b-09-plugin-web`
**Status**: In Progress
**Parent Umbrella**: `impl-plans/active/p3-plugin-web-webhooky.md`
**Depends On**: `p3b-02b-scaffold-web-storage-apple`
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` (§1.2–§1.4, §4.1, §7.2(2), §8 W4-D21-08); `design-docs/specs/command.md` (§5.1); `formal/NokoSpec/Plugins/SocialWebApple/WebPublicIpGuard.lean`

---

## 1. Intent, Context, and Non-Goals

Implement the Web official plugin (`noko-plugin-web-{core,scrape,strategy,store,rest,llm,learn,collect,cli}`) and standalone/plugin binary (`bins/noko-web`), enforcing the connector-level Public-Web SSRF IP guard (exact `WebPublicIpGuard.lean` IPv4/IPv6 rules, `1..=128` DNS all-public + IP pinning + peer-IP recheck, ephemeral guarded browser proxy, fail-closed workflow rejection of unguarded browsers, hosted scrapers, and `--allow-private-network`), safe pure-Rust DTD-rejecting RSS/Atom and HTML/CSS extraction (`IMPL-03B-DR-01`), SQLite strategy store, single-dispatch `rest` client, `noko-acp` subprocess LLM mode, multi-round strategy learning, and `noko/web-collect` (`collect` + index-only `compact-state`).

**Non-Goals**:
- Do NOT edit `Cargo.toml`, `Cargo.lock`, `crates/foundation/noko-httpx/`, or depend on `noko-ai-agents`.
- Do NOT pull `quick-xml`, `feed-rs`, or `scraper` (`IMPL-03B-DR-01`).
- Do NOT make live external HTTP/browser/hosted-scraper requests unless `NOKO_TEST_LIVE_WEB=1`.

### Write Ownership

- **writePaths**: `crates/plugins/web/noko-plugin.toml`, `crates/plugins/web/core/src`, `crates/plugins/web/core/tests`, `crates/plugins/web/scrape/src`, `crates/plugins/web/scrape/tests`, `crates/plugins/web/strategy/src`, `crates/plugins/web/strategy/tests`, `crates/plugins/web/store/src`, `crates/plugins/web/store/tests`, `crates/plugins/web/rest/src`, `crates/plugins/web/rest/tests`, `crates/plugins/web/llm/src`, `crates/plugins/web/llm/tests`, `crates/plugins/web/learn/src`, `crates/plugins/web/learn/tests`, `crates/plugins/web/collect/src`, `crates/plugins/web/collect/tests`, `crates/plugins/web/cli/src`, `crates/plugins/web/cli/tests`, `bins/noko-web/src`, `impl-plans/active/p3b-09-plugin-web.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `["target", ".mise/cache"]`

---

## 2. Existing Code to Imitate & File-Level Changes

Imitate `crates/foundation/noko-httpx/src/ssrf.rs`, `crates/foundation/noko-sqlitex/src/lib.rs`, `crates/sdk/noko-acp/src/client.rs`, and `crates/plugins/notion/core/src`.

1. **`core`**:
   - Exit codes 0..6 (`ExitInvalidInput = 2`, `ExitHttpStatus = 5`), `FetchOutput`, idempotent `NormalizeSourceURL`, `serde_json::Number`-preserving dynamic values (no float64 narrowing), JSON Schema subset validator, config loader (`--config` > `WEB_GATEWAY_CONFIG` > `~/.config/web-gateway/config.json`, `config init` `0600` in `0700` dir via `noko-fsafe`, refusing overwrite without `--force`).
   - **Public-Web SSRF IP Guard (`ssrf.rs` + `proxy.rs`)**: Exact `WebPublicIpGuard.lean` blocklists (all 15 IPv4 CIDR ranges with `192.0.0.9`/`192.0.0.10` exception; IPv6 outside `2000::/3` + `2001::/23`, `2001:db8::/32`, `2002::/16`, exact `3fff::/20` i.e. `h0 == 0x3fff && h1 < 0x1000`; unwrap `::ffff:0:0/96` to IPv4). `check_all_addrs` (`1..=128`, every IP public, pins head), TLS SNI + post-connect peer-IP recheck, per-hop redirect revalidation (max 3 `strictPublicWeb` / max 10 `fetchHttp`), `strip_cross_origin_headers`, `eval_backend_request` enforcing `ExecContext::WorkflowPlugin` rejects `localBrowser(false)`, `hostedScraper`, and `--allow-private-network` (`SsrfPolicyError::{UnguardableBackend, UnguardableDelegatedBackend, PrivateNetworkForbidden}`), plus ephemeral SSRF-guarded local HTTP/CONNECT proxy enforcing `check_all_addrs` on initial navigation, redirects, and every subresource request.
2. **`scrape`**:
   - `ScrapeBackend` trait + 6 backends (`http`, `firecrawl`, `zenrows`, `kitesurf`, `playwright`, `agent-browser`) via `noko-procrun`. Workflow mode (`NOKO_PLUGIN_ID` present) unconditionally rejects `firecrawl`/`zenrows`/`kitesurf` (`UnguardableDelegatedBackend`) and rejects local browsers unless guarded proxy is active (`UnguardableBackend`). Standalone mode allows hosted scrapers (enforcing `http`/`https`, no userinfo, API-endpoint cross-origin redirect refusal, credential scrubbing, `Location` credential-echo refusal) and `--allow-private-network`.
3. **`strategy` + `store`**:
   - Safe pure-Rust DTD/entity-rejecting RSS/Atom XML parser (`<!DOCTYPE`/`<!ENTITY` rejected fail-closed), safe pure-Rust HTML text strip + CSS selector extractor (tag/id/class/attribute/descendant/child), dotted/indexed JSONPath extractor, LLM extractor hook, RFC 3339 date normalizer, relative URL resolver, deterministic dedupe + newest-first sort, bounded `Executor`.
   - `store`: `noko-sqlitex` WAL + `foreign_keys = ON` persistent strategy & revision store (`WEB_GATEWAY_DB` / `~/.local/share/web-gateway/web-gateway.sqlite3`) with version increments and success/failure counters.
4. **`rest` + `llm` + `learn` + `collect` + `cli` + `bins/noko-web`**:
   - `rest`: arbitrary HTTP method, `none|bearer|basic|api-key` auth (never overwriting case-insensitively matching user header), repeatable query/header, literal/file body, 16 MiB response cap, HTTP/1.1 no-keepalive non-replayable body, zero retries, `RefuseRedirects`, exit 0 by default for any received HTTP status and exit 5 ONLY when `--fail-on-http-error` is set (W4-D21-08).
   - `llm`: `acp` mode (`noko-procrun` + `noko-acp` stdio, zero `noko-ai-agents` dep), `command` mode (default `["noko-ai-agents"]`), `http` mode, total `ExtractJSONPayload`.
   - `learn`: multi-round strategy learner + `<link rel="alternate">` RSS/Atom autodiscovery.
   - `collect`: `noko/web-collect` / `riela/web-collect` (`version` `"1"` or omitted, strict keys `["options","context","action"]`, 8 MiB caps, `compact-state` index-only zero-network returning `web-collection-state`, `collect` budget `8_000_000 - context_bytes - 64`, deadline `min(step_deadline - 2s, now + 120s)`, HTTPS-only, `blocked_hosts <= 20`, max 3 redirects, 2 MiB default / 8 MiB max response, `when: { always: true }`).
   - `cli` + `bins/noko-web`: `config init|show`, `fetch`, `rest`, `strategy list|show|learn|update|delete`, `collect`, `--version`, `--help`.

---

## 3. Key Pitfalls & Test Matrix

- **Pitfalls**: Do NOT use `noko-httpx::PublicIpGuard` alone for IPv6 `3fff::/20` because `noko-httpx` blocks `3ff0::/12` — enforce the exact `WebPublicIpGuard.lean` predicate in `noko-plugin-web-core`. Strip `Referer` whenever prior URL had query params or credentials even on same-origin fetch redirects.
- **Required Tests** (mapping 1:1 to `WebPublicIpGuard.lean` + `proptest`):
  - All 15 IPv4 CIDR ranges + `192.0.0.9`/`192.0.0.10` exception; IPv6 loopback/ULA/link-local/`2001:db8::/32`/`2002::/16`/`3fff::/20`; IPv4-mapped IPv6 `::ffff:127.0.0.1` -> matches IPv4 (`ipv4_mapped_ipv6_matches_ipv4`).
  - `check_all_addrs` empty, >128, or mixed public+private -> rejected; all public -> pins head (`checkAllAddrs_sound`).
  - Workflow mode with `localBrowser(false)`, `hostedScraper`, or `--allow-private-network` -> fail closed before connect (`workflow_rejects_unguarded_delegated_backend`).
  - Guarded local proxy rejects private redirect and private subresource request -> zero upstream dial.
  - `rest` HTTP 422 -> exit 0 without `--fail-on-http-error`, exit 5 with flag; `307` -> refused; strictly 1 dispatch.
  - Cross-origin `fetch` strips sensitive headers; API-keyed backend refuses cross-origin redirect and `Location` echoing credential.
  - RSS/Atom XML containing `<!DOCTYPE` or `<!ENTITY` -> rejected; large JSON integer (> 2^53) -> exact `serde_json::Number`.
  - `compact-state` on feed kind -> `ExitInvalidInput`, zero network.

---

## 4. Verification & Completion Criteria

Run in foreground:
1. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-plugin-web-core -p noko-plugin-web-scrape -p noko-plugin-web-strategy -p noko-plugin-web-store -p noko-plugin-web-rest -p noko-plugin-web-llm -p noko-plugin-web-learn -p noko-plugin-web-collect -p noko-plugin-web-cli -p noko-web -- --check` -> exit 0.
2. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-plugin-web-core -p noko-plugin-web-scrape -p noko-plugin-web-strategy -p noko-plugin-web-store -p noko-plugin-web-rest -p noko-plugin-web-llm -p noko-plugin-web-learn -p noko-plugin-web-collect -p noko-plugin-web-cli -p noko-web --all-targets --locked -- -D warnings` -> exit 0.
3. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-web-core -p noko-plugin-web-scrape -p noko-plugin-web-strategy -p noko-plugin-web-store -p noko-plugin-web-rest -p noko-plugin-web-llm -p noko-plugin-web-learn -p noko-plugin-web-collect -p noko-plugin-web-cli -p noko-web --locked` -> exit 0.

- [ ] All 9 Web library crates and `bins/noko-web` implemented (`< 1000` lines/file, `unsafe_code = "forbid"`).
- [ ] All offline/proptest Lean-invariant tests and verification commands pass under `--locked`; Progress Log updated.

---

## Progress Log

### Session: 2026-11-29
- **Status**: Plan authored for `IMPL-03B` Wave 4.

### Session: 2026-11-29 — implementation in progress
- Added public-IP policy and pinned HTTP transport, partial scraping and REST, strategy parsing and SQLite storage, LLM adapters and learning, and partial collection and CLI support.
- Acceptance remains incomplete: browser proxy and backend execution, collector state and feed/HackerNews behavior, configuration and CLI integration, and required end-to-end security coverage remain outstanding. Workflow browser execution fails closed.
- Scoped checks and per-edit intent records are under `tmp/impl-03b-p3b-plugins-social-web-apple/p3b-09-plugin-web/`; final verification is recorded by the implementation handoff.
- Final scoped format and Clippy checks passed; nextest passed 26 tests. Logs: `final-agent-{fmt,clippy,nextest}-02.log` in the evidence directory. These checks do not cover the unfinished requirements above.

### Session: 2026-11-29 — continuation
- Added guarded HTTP/CONNECT proxy, configuration and schema helpers, hosted provider handling, collector state and partial feed/HackerNews acquisition, and CLI integrations with offline tests.
- Acceptance remains incomplete: browser sandbox integration, complete collector acquisition and state semantics, LLM-based learning and non-feed strategies, and end-to-end security coverage remain outstanding. Browser execution remains fail-closed.
- Final continuation scoped format and Clippy checks passed; nextest passed 44 tests. Complete logs are `continuation-final-{fmt,clippy,nextest}.log` in the plan evidence directory.

### Session: 2026-11-29 — second continuation
- Added historical Hacker News and guarded article acquisition, CLI JSONPath/CSS extraction and retry options, proxy request-body handling, and schema validation corrections with offline tests.
- Acceptance remains incomplete: collector retry and completion semantics, LLM-based learning, browser egress isolation, and complete security and integration coverage remain outstanding.
- Final scoped format and Clippy checks passed; nextest passed 50 tests. Complete logs are `second-cont-final-{fmt,clippy,nextest}.log` in the plan evidence directory.

### Session: 2026-12-01 — authored collector dispatch
- Bound the explicitly authorized web manifest action through the existing built-in collision, retained normal built-in precedence, and connected the server command router. The host requires the selected catalog origin to match the grant origin for this action; provisioning the verified official origin remains a host responsibility.
- The focused catalog regression passed before its additional fixed-argument denial case (exit 0, `target/web-collect-dispatch-verification/catalog-test.log`); the authored subprocess regression passed (exit 0, `target/web-authored-launch-test.log`). Final verification and production/live checks remain subject to the session handoff.

### Session: 2026-12-05 — web LLM integration
- Wired optional ACP, command and HTTP LLM configuration into extraction and strategy learning, with an explicitly supplied environment, bounded adapters and public-web HTTP checks. Unconfigured LLM extraction fails closed; feed discovery remains available without an LLM.
- Added transport, configuration, response parsing and learning coverage. Final verification evidence is recorded under `target/IMPL-07/evidence/P11-REST-WEB-LLM/`; broader plan completion remains open.

### Session: 2026-12-05 — LLM review follow-up
- Added adapter-level ACP negotiation, configured command extraction and learning validation, and authenticated HTTP redaction tests. Scoped nextest (41 tests), strict Clippy, formatting, architecture (28 tests and dependency check), and release smoke passed; logs are in `target/IMPL-07/evidence/P11-REST-WEB-LLM/`.
- Command mode defaults to `noko-ai-agents` without a subcommand; the current executable rejects that invocation. Configure an explicit working command. Command mode does not forward vendor or model options.
- HTTP responses use an OpenAI-style `choices[0].message.content` envelope; this changes the previous raw-text HTTP contract.
- When configured, LLM learning currently bypasses feed discovery. Synchronous extraction and sample validation create a thread and runtime per call and block the caller; serve and REST integrations should account for this.
- Follow-up: pass parsed LLM options through fetch directly to avoid overlapping flag/value windows on malformed arguments.

### Session: 2026-12-05 — extraction prompt review
- LLM extraction now sends the requested count, page URL, instructions or hints, schema, strict array response direction, and up to 60,000 Unicode characters of page content. The existing 8 MiB input check still applies to the original body. Command-based and Unicode-boundary tests cover the prompt.
