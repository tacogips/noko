# IMPL-03A Wave 3A: Layer 1 `noko-google-auth` `Rs256Signer` & Structured `OAuthClient`

**Plan ID**: `p3a-03-google-auth-extensions`
**Status**: In Progress
**Depends On**: `p3a-02-workspace-plugin-scaffold`
**Design Reference**: `design-docs/specs/architecture.md` (§3.2); `design-docs/specs/design-plugins-google-productivity.md` (§§2.1, 3.6, 3.7, 5 `D21-08`/`D21-09`, 8.5); `formal/NokoSpec/Plugins/Google/GoogleOAuthScope.lean`

---

## 1. Intent, Context, and Ownership

Deliver the two shared Layer 1 `noko-google-auth` primitives required by `gmail`, `google-service`, and `google-document-ocr` without cross-plugin coupling or new crypto dependencies:
1. Pure-in-process **`Rs256Signer`** (`src/rs256.rs`) built strictly on workspace-pinned `ring` + `base64` + `zeroize` (supporting both PKCS#8 `PRIVATE KEY` and PKCS#1 `RSA PRIVATE KEY` PEMs, zero `openssl` subprocess, zero temp key files).
2. Shared Google **`OAuthClient`** (`src/oauth_client.rs`) over `noko_oauth::HttpTransport` that parses and classifies structured JSON `error` and `error_subtype` fields directly from the bounded non-2xx provider response **before** any diagnostic formatting or truncation (preserving `RefuseRedirects`, 1 MiB response cap, cancellation, and `noko-redact` scrubbing), guaranteeing exact `D21-08` `invalid_grant` + `invalid_rapt` -> `AUTH_REQUIRED` mapping even with arbitrarily long `error_description`.

### Write Ownership

- **writePaths**: `crates/sdk/noko-google-auth/src`, `crates/sdk/noko-google-auth/tests`, `impl-plans/active/p3a-03-google-auth-extensions.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT modify `Cargo.toml`, `Cargo.lock`, or `crates/sdk/noko-google-auth/Cargo.toml` (dependencies `base64`, `ring`, `zeroize` are already added in `p3a-02`).
- Do NOT break existing `noko-google-auth` public exports (`bootstrap`, `callback`, `client_config`, `env`, `error`, `gcloud`, `http_auth`, `product`, `storage`, `SecretString`) or tests.
- Do NOT call `noko_oauth::token::post_form` before classifying provider JSON error fields (its 500-char diagnostic truncation would drop `error_subtype` on long `error_description`).
- Do NOT spawn `/usr/bin/openssl`, write temp key files, use `unsafe`, or call `std::env::var*` in `src/`.

---

## 2. Repository Patterns to Follow

- Existing `noko-google-auth` modules: `crates/sdk/noko-google-auth/src/lib.rs`, `src/product.rs:is_invalid_rapt`, `src/error.rs:AuthError`.
- Existing OAuth transport and secret redaction: `crates/sdk/noko-oauth/src/token.rs:HttpTransport`, `HttpxOAuthTransport`, `TokenRequest`, `TokenResponse`.

---

## 3. Deliverables and Contracts

### 3.1 `crates/sdk/noko-google-auth/src/rs256.rs` (exported as `pub mod rs256; pub use rs256::{Rs256Signer, ServiceAccountClaims, Rs256Error};`)

- `pub struct Rs256Signer` wrapping `ring::signature::RsaKeyPair` (no unzeroized raw key bytes kept in memory).
- `Rs256Signer::from_pem(pem: &str) -> Result<Self, Rs256Error>`:
  - Accepts PEM blocks labeled `-----BEGIN PRIVATE KEY-----` (PKCS#8) AND `-----BEGIN RSA PRIVATE KEY-----` (PKCS#1).
  - Decodes base64 into `zeroize::Zeroizing<Vec<u8>>`; for PKCS#1 wraps DER inside minimal ASN.1 PKCS#8 `PrivateKeyInfo` (`version=0`, `rsaEncryption` OID `1.2.840.113549.1.1.1` + `NULL`, `OCTET STRING` wrapping PKCS#1 DER) in a `Zeroizing<Vec<u8>>` buffer before passing to `RsaKeyPair::from_pkcs8`.
  - Rejects empty, malformed, or unsupported PEM labels with `Rs256Error::InvalidKey` (never leaking key material in `Display`/`Debug`).
- `Rs256Signer::sign_bytes(&self, message: &[u8]) -> Result<Vec<u8>, Rs256Error>`: signs using `ring::signature::RSA_PKCS1_SHA256` and `ring::rand::SystemRandom::new()`.
- `pub struct ServiceAccountClaims { pub iss: String, pub scope: String, pub aud: String, pub iat: i64, pub exp: i64, pub sub: Option<String> }`
- `Rs256Signer::sign_jwt(&self, key_id: Option<&str>, claims: &ServiceAccountClaims) -> Result<SecretString, Rs256Error>`:
  - Validates `claims.exp == claims.iat + 3600` (or rejects invalid non-positive/misaligned expiry per `OcrYoutubePolicy.lean:jwtClaimsValid`).
  - Encodes `{"alg":"RS256","typ":"JWT",("kid":...)}` and claims JSON with base64url no-pad (`URL_SAFE_NO_PAD`), signs `header.payload`, and returns `SecretString` of `header.payload.signature`.

### 3.2 `crates/sdk/noko-google-auth/src/oauth_client.rs` (exported as `pub mod oauth_client; pub use oauth_client::{OAuthClient, OAuthTokenResponse, OAuthErrorDetail, OAuthClientError};`)

- `pub struct OAuthClient { transport: Arc<dyn noko_oauth::HttpTransport>, token_uri: String }` (default Google token URI `https://oauth2.googleapis.com/token`; injectable transport + custom URI for wiremock tests).
- `pub struct OAuthTokenResponse { pub access_token: SecretString, pub refresh_token: Option<SecretString>, pub expires_in: Option<u64>, pub scope: Option<String>, pub token_type: Option<String> }`
- `pub struct OAuthErrorDetail { pub oauth_error: String, pub oauth_error_subtype: Option<String>, pub reauthentication_required: bool, pub automatic_retry: bool, pub status: u16, pub diagnostic: String }`
- `pub enum OAuthClientError { ReauthRequired(OAuthErrorDetail), ProviderRejected(OAuthErrorDetail), RedirectRefused, Cancelled, ResponseTooLarge, InvalidResponse(String), Transport(String) }`
- Methods:
  - `exchange_code(&self, client_id, client_secret, code, redirect_uri, code_verifier, cancel) -> Result<OAuthTokenResponse, OAuthClientError>`
  - `refresh_token(&self, client_id, client_secret, refresh_token, cancel) -> Result<OAuthTokenResponse, OAuthClientError>`
  - `exchange_jwt_assertion(&self, assertion: &SecretString, cancel) -> Result<OAuthTokenResponse, OAuthClientError>` (`grant_type = urn:ietf:params:oauth:grant-type:jwt-bearer`)
- **Pre-truncation structured error classification (`D21-08`)**:
  - Invokes `self.transport.post_form(req, cancel)` directly (retaining `HttpxOAuthTransport`'s `RefuseRedirects`, 1 MiB cap, and cancellation).
  - On non-2xx `TokenResponse`, parses JSON `error` and `error_subtype` from the full bounded `response.body` **before** building a `noko-redact`-scrubbed `<= 500`-char diagnostic excerpt.
  - Whenever `crate::product::is_invalid_rapt(error, subtype)` holds, returns `OAuthClientError::ReauthRequired(OAuthErrorDetail { oauth_error: "invalid_grant", oauth_error_subtype: Some("invalid_rapt"), reauthentication_required: true, automatic_retry: false, status, diagnostic })` — never retrying automatically.

---

## 4. Key Pitfalls and Test Cases

- **Pitfalls**:
  - Do NOT leak private keys, assertions, client secrets, or refresh tokens in any error `Display`/`Debug` string; register all request secrets with `noko_redact::Redactor` before formatting diagnostics.
  - ASN.1 length encoding for PKCS#1 -> PKCS#8 wrapping MUST handle multi-byte DER lengths (`>= 128` bytes, e.g., 2048-bit RSA PKCS#1 keys are ~1190 bytes -> `0x82 hi lo`).
- **Required Test Cases (`crates/sdk/noko-google-auth/tests/`)**:
  - PKCS#8 PEM -> `Rs256Signer::from_pem` + `sign_jwt` produces valid 3-segment JWT whose signature verifies with `ring::signature::UnparsedPublicKey` (`RSA_PKCS1_2048_8192_SHA256`).
  - PKCS#1 `RSA PRIVATE KEY` PEM (converted from generated key) -> wraps and signs identically and verifies cleanly.
  - `sign_jwt` with `exp != iat + 3600` -> returns `Err(Rs256Error::InvalidClaims)`.
  - `OAuthClient::refresh_token` receiving HTTP `400` JSON with `{"error":"invalid_grant","error_description":"<2000 chars>","error_subtype":"invalid_rapt"}` -> returns `Err(OAuthClientError::ReauthRequired(detail))` with `oauth_error == "invalid_grant"`, `oauth_error_subtype == Some("invalid_rapt")`, `reauthentication_required == true`, `automatic_retry == false` and scrubbed diagnostic.
  - `OAuthClient` receiving `302` redirect -> `Err(OAuthClientError::RedirectRefused)`, 0 redirects followed; secret in request form does not appear in diagnostic output.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-google-auth -- --check`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-google-auth --all-targets --locked -- -D warnings`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-google-auth --locked`

### Completion Criteria

- [x] `Rs256Signer` (PKCS#8 + PKCS#1, `ring` + `base64` + `zeroize`) and `OAuthClient` (pre-truncation `invalid_rapt` classification) implemented and re-exported from `crates/sdk/noko-google-auth/src/lib.rs`.
- [x] All unit/wiremock tests pass; every `.rs` file `< 1000` lines; zero `unsafe`; zero `std::env::var*`; Progress Log updated below.

---

## 6. Progress Log

### Session: 2026-11-29 (Step 4 Planning)
- **Status**: Ready for Wave 3A execution after `p3a-02-workspace-plugin-scaffold`.

### Session: 2026-11-29 (Step 6 Implementation)
- Implemented in-process PKCS#8/PKCS#1 RS256 signing and structured OAuth exchanges with pre-truncation reauthentication classification and redacted diagnostics.
- Package-scoped offline fmt and clippy passed; nextest passed 103 tests. Formal review and integration remain downstream.

### Session: 2026-11-29 (Test Integrity Revision)
- Corrected secret-only redaction and strict PEM footer handling; added OAuth success, error, redaction, and RS256 regression coverage for P3A-03-F1, F2, and F3.
- Offline package fmt and clippy passed; nextest passed 107 tests with none skipped. Independent review remains pending.
