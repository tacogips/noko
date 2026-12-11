# IMPL-03B Wave 4: Resend Official Plugin (`crates/plugins/resend`, `bins/noko-resend-{reader,writer}`)

**Plan ID**: `p3b-07-plugin-resend`
**Status**: In Progress
**Parent Umbrella**: `impl-plans/active/p3-plugin-resend-thread.md`
**Depends On**: `p3b-02b-scaffold-web-storage-apple`
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` (§1.2–§1.4, §3.1, §7.2(1), §8 W4-D21-06); `formal/NokoSpec/Plugins/SocialWebApple/SocialTierPolicy.lean`

---

## 1. Intent, Context, and Non-Goals

Implement the Resend official plugin (`noko-plugin-resend-{core,model,read,write,cli,cli-reader,cli-writer}`) and tier binaries (`bins/noko-resend-reader` with 43 read commands, `bins/noko-resend-writer` with all 98 commands), including single-dispatch HTTP/1.1 non-keepalive protected write transport, `RefuseRedirects` on all mutations, downgrade-free `GET` redirects, verbatim user map key preservation, Svix/Resend HMAC-SHA256 verification, and dual-sentinel secret redaction (`--redact-issued`).

**Non-Goals**:
- Do NOT edit `Cargo.toml`, `Cargo.lock`, or any other plugin/foundation crate.
- Do NOT retry `DELETE` (even with `Idempotency-Key`) or keyless `POST`/`PATCH`/`PUT`.
- Do NOT make live calls to `api.resend.com` unless `NOKO_TEST_LIVE_RESEND=1`.

### Write Ownership

- **writePaths**: `crates/plugins/resend/noko-plugin.toml`, `crates/plugins/resend/core/src`, `crates/plugins/resend/core/tests`, `crates/plugins/resend/model/src`, `crates/plugins/resend/model/tests`, `crates/plugins/resend/read/src`, `crates/plugins/resend/read/tests`, `crates/plugins/resend/write/src`, `crates/plugins/resend/write/tests`, `crates/plugins/resend/cli/src`, `crates/plugins/resend/cli/tests`, `crates/plugins/resend/cli-reader/src`, `crates/plugins/resend/cli-reader/tests`, `crates/plugins/resend/cli-writer/src`, `crates/plugins/resend/cli-writer/tests`, `bins/noko-resend-reader/src`, `bins/noko-resend-writer/src`, `impl-plans/active/p3b-07-plugin-resend.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `["target", ".mise/cache"]`

---

## 2. Existing Code to Imitate & File-Level Changes

Imitate `crates/plugins/notion/{core,read,write,cli}/src` and `crates/foundation/noko-httpx/src/redirect.rs`.

1. **`crates/plugins/resend/core/src/`**:
   - `retry.rs`: `allows_retry(method, has_idempotency_key)` -> `true` ONLY for `Method::Get` or `(Post | Patch | Put) && has_idempotency_key` (`MaxAttempts = 3` against original URL); `false` for `Delete` and all keyless writes (`SocialTierPolicy.resend_delete_and_keyless_never_retry`).
   - `transport.rs`: Split normal transport vs protected-write HTTP/1.1-only transport (keep-alive pooling disabled, non-replayable body) for `DELETE` and keyless `POST`/`PATCH`/`PUT`. ALL mutating methods enforce `RefuseRedirects` (`resend_mutations_never_redirect`). Authenticated `GET` follows <= 10 hops, rejects URL userinfo, refuses ALL HTTPS->HTTP downgrades (even same-host), and strips `Authorization`, `Proxy-Authorization`, `Cookie`, `Referer` whenever `(scheme, lowercase_host, effective_port)` changes.
   - `auth.rs` + `redact.rs`: credential precedence (`explicit` > `RESEND_API_KEY` / `--api-key-env` > `noko-kinko` unless `--no-kinko`), `RESEND_BASE_URL`; dual-sentinel redactor scrubbing active key + `re_*` tokens (verbatim + URL-encoded) before truncation. Input keys NEVER appear in stdout/stderr/errors/details/`doctor`. Newly issued `token` (`api-keys create`) and `signing_secret` (`webhooks create`) are emitted ONLY on successful verbatim stdout (suppressed by `--redact-issued`) and ALWAYS redacted in `Debug`/`Display`/stderr/errors.
   - `webhook.rs`: Svix/Resend verifier (`ring::hmac` + `subtle::ConstantTimeEq`), `svix-*` and `webhook-*` headers, 300s timestamp tolerance, multi-signature `v1,<b64>` matching.
2. **`crates/plugins/resend/model/src/`**:
   - Typed `serde` structs with explicit `#[serde(rename_all = "snake_case")]` keeping `BTreeMap<String, Value>` user maps (`headers`, `variables`, `properties`, automation config) byte-for-byte intact; verbatim `Box<serde_json::value::RawValue>` CLI stdout passthrough.
3. **`read` (43 commands) + `write` (55 commands) + `cli`/`cli-reader`/`cli-writer` + `bins/noko-resend-{reader,writer}`**:
   - All 43 read ops across domains, emails, audiences, contacts, broadcasts, api-keys, webhooks, templates, segments, topics; all 55 write ops including send, batch, multipart CSV contact import, local validation, CRUD, `--idempotency-key`.
   - Longest word-prefix command match + up to 8 suggestions, zero-HTTP `doctor`, `commands`, `--version`, `--help [group]`.

---

## 3. Key Pitfalls & Test Matrix

- **Pitfalls**: Never normalize/snake_case keys inside user-supplied `headers`/`variables`/`properties` maps. Never follow `307`/`308` even for keyed mutations. Keep every `.rs` file `< 1000` lines (split 43 read / 55 write commands cleanly by resource module).
- **Required Tests** (mapping 1:1 to `SocialTierPolicy.lean` + `proptest`):
  - `DELETE` (with or without `Idempotency-Key`) and keyless `POST`/`PATCH`/`PUT` -> strictly 1 dispatch, zero retries (`resend_delete_and_keyless_never_retry`).
  - Any mutation (`POST`/`PATCH`/`PUT`/`DELETE`, keyed or keyless) receiving `307`/`308` -> refused (`resend_mutations_never_redirect`).
  - `GET` same-host `https -> http` redirect -> refused; cross-origin `GET` redirect -> strips `Authorization`/`Proxy-Authorization`/`Cookie`/`Referer`; userinfo -> refused.
  - Mixed-case user `headers`/`variables` keys -> preserved verbatim.
  - Dual-sentinel test: input key never appears anywhere; issued `token`/`signing_secret` appears only on `api-keys create`/`webhooks create` success stdout and is redacted when `--redact-issued` is passed and in all stderr/error/`Debug` output.
  - Svix `v1,<b64>` multi-signature valid, stale (>300s), and invalid MAC -> exact accept/reject.
  - Command counts: `noko-resend-reader` exposes 43 read commands and rejects write commands; `noko-resend-writer` exposes all 98 commands.

---

## 4. Verification & Completion Criteria

Run in foreground:
1. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-plugin-resend-core -p noko-plugin-resend-model -p noko-plugin-resend-read -p noko-plugin-resend-write -p noko-plugin-resend-cli -p noko-plugin-resend-cli-reader -p noko-plugin-resend-cli-writer -p noko-resend-reader -p noko-resend-writer -- --check` -> exit 0.
2. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-plugin-resend-core -p noko-plugin-resend-model -p noko-plugin-resend-read -p noko-plugin-resend-write -p noko-plugin-resend-cli -p noko-plugin-resend-cli-reader -p noko-plugin-resend-cli-writer -p noko-resend-reader -p noko-resend-writer --all-targets --locked -- -D warnings` -> exit 0.
3. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-resend-core -p noko-plugin-resend-model -p noko-plugin-resend-read -p noko-plugin-resend-write -p noko-plugin-resend-cli -p noko-plugin-resend-cli-reader -p noko-plugin-resend-cli-writer -p noko-resend-reader -p noko-resend-writer --locked` -> exit 0.

- [ ] All 7 Resend library crates and 2 isolated binaries implemented (`< 1000` lines/file, `unsafe_code = "forbid"`).
- [ ] All offline/proptest tests and verification commands pass under `--locked`; Progress Log updated.

---

## Progress Log

### Continuation: 2026-12-05 — P11-REST-RESEND-MODEL
- [x] Restored template email validation for single and batch sends; null templates remain subject to ordinary subject and content requirements, and present subjects still reject CR/LF.
- [x] Added typed writer payload models, pre-credential validation, original request-byte forwarding, and scoped wire and boundary tests.
- [ ] Wire `RawResponse` at the provider-response boundary in the shared CLI runner; that file has concurrent changes owned by another slice. Existing response redaction remains in place.
- Scoped verification evidence is recorded under `target/IMPL-07/evidence/P11-REST-RESEND-MODEL/`; the broader plan completion criteria remain open.

### Session: 2026-11-29
- **Status**: Plan authored for `IMPL-03B` Wave 4.

### Session: 2026-11-29 — partial implementation
- Added initial retry, redirect, transport, environment selection, redaction, webhook, user-map, and command-matching seams.
- Remaining: 43 read and 55 write operations, CLI binaries, complete credential and issued-secret handling, and the full required behavioral test matrix. Completion criteria remain open.
- Verification results are recorded in plan-local evidence; passing partial tests do not establish acceptance.

### Continuation: 2026-11-29
- Added operation registries, tier CLI wiring, scoped contact and CSV helpers, validation, credential and response-redaction seams, and offline tests.
- Remaining: verify command and endpoint parity, wire optional CSV import fields, complete model and CLI option coverage, and complete issued-secret and transport behavioral matrix. Both completion criteria remain open.
- Final scoped gate results are recorded in the plan-local continuation evidence.

### Continuation 2: 2026-11-29
- Added CSV import options, endpoint ID flags, credential and issued-secret coverage, webhook header handling, and retry/redirect tests. Corrected operation path placeholders.
- Scoped fmt and clippy passed; nextest passed 29 tests (see continuation-2-final logs). Complete resource models, per-command argument and query behavior, and full transport and failed-response security verification remain incomplete. Completion criteria remain open.
