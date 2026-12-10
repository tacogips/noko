# IMPL-03B Wave 4: Instagram Official Plugin (`crates/plugins/instagram`, `bins/noko-instagram-{reader,writer}`)

**Plan ID**: `p3b-04-plugin-instagram`
**Status**: In Progress
**Parent Umbrella**: `impl-plans/active/p3-plugin-x-instagram.md`
**Depends On**: `p3b-02b-scaffold-web-storage-apple`
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` (§1.2–§1.4, §2.2, §7.2(1), §8 W4-D21-03); `formal/NokoSpec/Plugins/SocialWebApple/SocialTierPolicy.lean`

---

## 1. Intent, Context, and Non-Goals

Implement the full Instagram official plugin (`noko-plugin-instagram-{core,webhook,read,write,cli,cli-reader,cli-writer}`) and compile-time tier-isolated binaries (`bins/noko-instagram-reader`, `bins/noko-instagram-writer`), including strict TOML subset config validation, rejection of production `literal:` secrets, typed `story_insights` webhook decoding, pre-network `--yes` mutation confirmation, strict `rupload.facebook.com` URI validation, and empty retry-safe set.

**Non-Goals**:
- Do NOT edit `Cargo.toml`, `Cargo.lock`, or any other plugin/foundation crate.
- Do NOT allow `literal:` secrets in production config files (only `env:<NAME>` and `kinko:<NAME>`; unit tests inject secrets via a resolver trait).
- Do NOT make live Graph API calls unless `NOKO_TEST_LIVE_INSTAGRAM=1`.

### Write Ownership

- **writePaths**: `crates/plugins/instagram/noko-plugin.toml`, `crates/plugins/instagram/core/src`, `crates/plugins/instagram/core/tests`, `crates/plugins/instagram/webhook/src`, `crates/plugins/instagram/webhook/tests`, `crates/plugins/instagram/read/src`, `crates/plugins/instagram/read/tests`, `crates/plugins/instagram/write/src`, `crates/plugins/instagram/write/tests`, `crates/plugins/instagram/cli/src`, `crates/plugins/instagram/cli/tests`, `crates/plugins/instagram/cli-reader/src`, `crates/plugins/instagram/cli-reader/tests`, `crates/plugins/instagram/cli-writer/src`, `crates/plugins/instagram/cli-writer/tests`, `bins/noko-instagram-reader/src`, `bins/noko-instagram-writer/src`, `impl-plans/active/p3b-04-plugin-instagram.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `["target", ".mise/cache"]`

---

## 2. Existing Code to Imitate & File-Level Changes

Imitate `crates/plugins/notion/{core,read,write,cli}/src` and `bins/noko-notion-reader/src/main.rs`.

1. **`crates/plugins/instagram/core/src/`**:
   - Strict TOML subset parser (`default_credential`, `[[credentials]]`, `login_mode` alias, `provider = "meta-instagram"`, `access_mode = "read" | "write"`); reject unknown keys, unknown tables, duplicate credential IDs, and `literal:<value>` (`CONFIG_INVALID`, exit 3; W4-D21-03 `F11`).
   - Config discovery (`--config` > `INSTAGRAM_GATEWAY_CONFIG` > `$XDG_CONFIG_HOME/instagram-gateway/config.toml` > `$HOME/.config/instagram-gateway/config.toml` via `EnvMap`, canonical `NOKO_*` conflict fail-closed).
   - `SecretRef::{Env(String), Kinko(String)}` + injectable `SecretResolver` trait + `Zeroizing<String>` + full-text redactor.
   - Graph API `v26.0` client (`https://graph.facebook.com/v26.0` Facebook Login, `https://graph.instagram.com/v26.0` Instagram Login), empty retry-safe set (max 1 attempt for all calls), `RefuseRedirects`, exit codes (0 ok, 3 config/credential, 4 auth/permission/confirmation, 5 transport/provider/decoding/unsupported), stdout `{"ok":true,"data":...,"paging":...}` and stderr `{"ok":false,"error":{"code":...,"message":...}}`.
   - `safeCursor` regex `^[A-Za-z0-9_=-]+$`.
2. **`crates/plugins/instagram/webhook/src/`**:
   - 1 MiB body cap, constant-time HMAC-SHA256 via `ring::hmac` + `subtle::ConstantTimeEq` validating `sha256=<64 hex>`, challenge verification, `changes[]` and flat `field`/`value` decoding preserving unknown keys in `additional_fields`, typed `InstagramWebhookField::StoryInsights(StoryInsights)` variant (W4-D21-03 `F11`), and subscription service.
3. **`crates/plugins/instagram/read/src/`**:
   - `ReaderService` covering account, media, comments, insights, stories, oEmbed, hashtags, mentions, shopping, and messaging reads.
4. **`crates/plugins/instagram/write/src/`**:
   - `WriterService` covering publishing, `rupload` resumable upload (strict URI: `https`, exact host `rupload.facebook.com`, no port/query/fragment/userinfo; `Authorization: OAuth <token>`, `offset`, `file_size`, streamed body), comment moderation, messaging send/templates/ice-breakers/persistent-menu, shopping mutations, total `AuthorizeMessaging` decision table.
   - Pre-config/pre-network `--yes` gate (`CONFIRMATION_REQUIRED`, exit 4; maps to `SocialTierPolicy.confirm_gates_fail_closed`).
   - 262,144-byte JSON input cap, strict key allowlists for the 5 messaging/template schemas, count bounds (product tags `1..=5`, quick replies `1..=13`, button template `1..=3`, ice breakers `1..=4`, persistent menu `1..=3`).
5. **`crates/plugins/instagram/{cli,cli-reader,cli-writer}/src/` + `bins/noko-instagram-{reader,writer}/src/main.rs`**:
   - Disjoint reader/writer command tables, `config validate`, `doctor --offline`, `--version`, `--help`, profile `access_mode` enforcement, D12-clean text.

---

## 3. Key Pitfalls & Test Matrix

- **Pitfalls**: Check `--yes` BEFORE loading config or touching network on every mutation. Reject redirects on every Graph and `rupload` call (`TRANSPORT_FAILED`, exit 5). Never accept port `:443` or query strings on `rupload.facebook.com`.
- **Required Tests**:
  - `literal:tok` in TOML config -> `CONFIG_INVALID` exit 3; unknown key/table or duplicate ID -> exit 3.
  - Webhook `story_insights` payload with valid HMAC -> `InstagramWebhookField::StoryInsights`; >1 MiB body or bad signature -> rejected.
  - Any mutation without `--yes` (even with missing config) -> `CONFIRMATION_REQUIRED` exit 4 before config/network (`confirm_gates_fail_closed`).
  - `rupload` with wrong host, explicit port, query, fragment, or userinfo -> rejected before HTTP.
  - Messaging/template JSON > 262,144 bytes, unknown key, or out-of-range counts -> validation error.
  - Reader invoked with write command or `access_mode = "write"` -> rejected; writer invoked with read command -> rejected.
  - HTTP 500 or 307 redirect -> strictly 1 attempt, `TRANSPORT_FAILED` exit 5.

---

## 4. Verification & Completion Criteria

Run in foreground:
1. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-plugin-instagram-core -p noko-plugin-instagram-webhook -p noko-plugin-instagram-read -p noko-plugin-instagram-write -p noko-plugin-instagram-cli -p noko-plugin-instagram-cli-reader -p noko-plugin-instagram-cli-writer -p noko-instagram-reader -p noko-instagram-writer -- --check` -> exit 0.
2. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-plugin-instagram-core -p noko-plugin-instagram-webhook -p noko-plugin-instagram-read -p noko-plugin-instagram-write -p noko-plugin-instagram-cli -p noko-plugin-instagram-cli-reader -p noko-plugin-instagram-cli-writer -p noko-instagram-reader -p noko-instagram-writer --all-targets --locked -- -D warnings` -> exit 0.
3. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-instagram-core -p noko-plugin-instagram-webhook -p noko-plugin-instagram-read -p noko-plugin-instagram-write -p noko-plugin-instagram-cli -p noko-plugin-instagram-cli-reader -p noko-plugin-instagram-cli-writer -p noko-instagram-reader -p noko-instagram-writer --locked` -> exit 0.

- [ ] All 7 Instagram library crates and 2 tier binaries implemented (`< 1000` lines/file, `unsafe_code = "forbid"`).
- [ ] All offline tests and verification commands pass under `--locked`; Progress Log updated.

---

## Progress Log

### Session: 2026-12-05 (P11-REST-IG-WEBHOOK)
- [x] Connected authenticated webhook decoding and subscription listing to the reader, and confirmed subscription changes to the writer.
- [x] Added feature-gated subscription mutations, bounded input handling, command help, and offline regression coverage.
- [x] Passed scoped nextest, strict Clippy, formatting, architecture tests, release builds, and signed-fixture smoke; evidence is recorded under `target/IMPL-07/evidence/P11-REST-IG-WEBHOOK/`.
- Other plan-wide completion criteria remain open.

### Session: 2026-12-05 (webhook review repair)
- [x] Replaced oversized fixtures with valid, correctly signed JSON so size rejection is independently tested in the reader and webhook crate.
- [x] Added a well-formed incorrect HMAC case and enabled subscription List request coverage without the write feature.
- Verification evidence is recorded under `target/IMPL-07/evidence/P11-REST-IG-WEBHOOK/`.

### Session: 2026-11-29
- **Status**: Plan authored for `IMPL-03B` Wave 4.

### Session: 2026-11-29 (implementation)
- Added initial configuration, transport, webhook, validation, reader planning and tier CLI components.
- Incomplete: operational writer and streaming upload, messaging schemas and authorization, webhook subscription, full reader endpoints and integration tests. Both completion criteria remain open.
- Scoped final verification results are recorded in the plan-local evidence directory.

### Session: 2026-11-29 (continuation)
- Added webhook subscription, operation-specific reader planning, messaging authorization, writer operations, bounded schema validation and streamed upload; connected tier CLIs.
- Remaining: complete provider-specific mutation payload transformations and validation, reader operation variants, and end-to-end regression coverage including streamed HTTPS upload. Completion criteria remain open pending these and final verification.

### Session: 2026-11-29 (second continuation)
- Added offline TLS upload regression, reader options, and mutation payload validation and transformations.
- Completion remains pending full provider behavior assessment and final scoped verification.
- Final3 scoped fmt and clippy passed; nextest passed 32 tests. Writer CLI does not expose every implemented messaging operation, and some attachment/template payload validation remains incomplete.
