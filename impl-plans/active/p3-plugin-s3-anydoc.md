# S3 and Anydoc Implementation Plan

**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` §§1, 1.4 (`IMPL-03B-DR-01..DR-05`), 5.1–5.2, 7.2(4), 8, 9.2; W4-D21-10 and W4-D21-11; `design-docs/specs/architecture.md` §3.8, §7.1; `design-docs/specs/dependencies.md`.
**Status**: Ready (Owner-Authorized `IMPL-03B` — Delegated to Executable Child Plans `p3b-01`, `p3b-02b`, `p3b-11`, `p3b-12`)
**Created**: 2026-11-28
**Last Updated**: 2026-11-29

**`IMPL-03B` Owner Authorization & Reconciliation (`IMPL-03B-DR-01..DR-05`)**: Scoped owner authorization in `architecture.md` §7.1 supersedes the prior global D17/D21 pre-implementation gate. Offline `--locked` crate selection (`IMPL-03B-DR-01`) implements S3 XML/CRC32C/bounded `hyper` HTTP/1.1 server and Anydoc's in-repository 12-format native converter (`noko-plugin-anydoc-native`, including compressed OOXML/ODF/EPUB containers, alongside optional operator `NOKO_ANYDOC_BIN` exec) in safe pure Rust using cached workspace crates (`quick-xml`/`axum`/`anydoc`/`zip`/`flate2`/`crc32c`/`aes-gcm`/`secrecy` deferred; `ring`+`zeroize` for AES-256-GCM/SigV4/secrets). Per `IMPL-03B-DR-04`, S3 uses its own safe `rustix::fs` fd-relative `PosixCommitOps` + `SyncTraceHook` durability seam (`relaxed`/`data`/`strict`), and Anydoc uses its own safe `rustix::fs` fd-relative `SafeRootReader` + `AnydocRaceHooks` (`BeforeRootAncestorOpen`, `BeforeIntermediateDirOpen`, `BeforeLeafOpen`, `AfterLeafStatBeforeRead`) without modifying `noko-fsafe`. Both `noko-plugin.toml` manifests declare `platforms = ["darwin-arm64", "darwin-x64", "linux-arm64", "linux-x64"]` (`IMPL-03B-DR-03`). `noko-formal-harness` remains deferred (`IMPL-03B-DR-05`). Execution is partitioned into `impl-plans/active/p3b-01-release-units-validation.md`, `impl-plans/active/p3b-02b-scaffold-web-storage-apple.md`, `impl-plans/active/p3b-11-plugin-s3.md`, and `impl-plans/active/p3b-12-plugin-anydoc.md`.

## Design Document Reference

**Source**: `design-docs/specs/design-plugins-social-web-apple.md`; `design-docs/specs/decisions.md` D1-D21. Implement the contracts below with Rust files under 1000 lines. Live tests require explicit area opt-in. Inject immutable EnvMap at binary composition roots; libraries do not read ambient environment. Production dependencies are injected only by binaries; tests default to fakes. Redact secrets before truncation and zeroize secret material.

**Scope**: S3 and Anydoc official plugins and standalone CLIs on macOS and Linux. Apple and other plugins are excluded. External workspace dependencies are restricted to Foundation Layer 0 and SDK Layer 1; no sibling plugin or Layer 2/4/5/6 dependencies. Same-plugin crates form an acyclic DAG. Inherit workspace `unsafe_code = "forbid"`. Host layers do not link plugins. `noko-archtest` verifies transitive closure.

## Modules

### 5.1 S3 (`crates/plugins/s3`, `bins/noko-s3`)

**Upstream baseline**: `vemna/impl-plans/completed/p3-s3-core.md`, `active/p3-s3-{backends,server}.md`, `active/w0-s3-closure.md`, `s3-gateway` (42 source files).

- **Crate layout**:
  - `noko-plugin-s3-core`: domain enums (`BackendKind`: `posix|s3|samba`, `AddressingStyle`: `path|virtualHost`, `Operation`, `Capability`, `ChecksumAlgorithm`: `sha256|crc32c`, `LayoutPolicy`: `managedPrivateLayout|sharedLocalDirectory`, `DurabilityMode`: `relaxed|data|strict`), validated newtypes (`BucketName`, `ObjectKey`, `PrincipalId`, `VersionToken`, `EntityTag`), `ObjectMetadata`, `ByteRange`, `ReadConditions`, `WriteConditions`, `ChunkReader`, `crc32c`, `Backend` async trait, and 14-variant `BackendError`.
  - `noko-plugin-s3-config`: JSON config model & validation (`listener`, `limits`, `addressingStyles`, `virtualHostSuffixes`, `acceptedSigV4Regions` default `["us-east-1"]`, `health`, `telemetry`, `credentials`, `authorization`, `backend`), `FsInspector` over `noko-fsafe` (`O_NOFOLLOW`, owner/mode/same-fs checks).
  - `noko-plugin-s3-credfile`: 0600 owner-only file providers (`version: 1`; inbound `records[]` secret >= 16 bytes, upstream `active`, pagination `activeKeyID` + 32-byte AES-256-GCM keys; zero credential env vars; redacted `Debug`/`Display`).
  - `noko-plugin-s3-sigv4`: single shared S3 canonicalizer + inbound verifier (header & presigned) + upstream signer. Operates directly on raw `RawPath`/`RawQuery` (single S3 URI encoding, never re-normalized), enforces `UNSIGNED-PAYLOAD` or 64-lowercase-hex (`STREAMING-*` -> `InvalidPayloadPolicy`), `MaximumClockSkew = 900s`, `MaximumPresignedLifetime = 604_800s`, constant-time signature verify.
  - `noko-plugin-s3-authz`: default-deny `AuthorizationPolicy` (caps: 10,000 principals, 100,000 grants; operation + bucket + optional key prefix; LIST prefix containment).
  - `noko-plugin-s3-pagetoken`: AES-256-GCM pagination tokens (`base64url(keyID).base64url(nonce(12) || ct || tag(16))`, canonical unpadded base64url, 16 KiB max length, 900s lifetime, bound to `(backend, principal, operation, bucket, grantPrefix, requestedPrefix, delimiter)`).
  - `noko-plugin-s3-protocol`: path/virtual-host addressing resolver, operation router, safe pure-Rust S3 XML response/error encoder (`quick-xml` deferred per `IMPL-03B-DR-01`).
  - `noko-plugin-s3-backend-posix`: fd-pinned `Mapper` combining `noko-fsafe` lexical validation with S3-owned safe `rustix::fs` fd-relative `PosixCommitOps` + `SyncTraceHook` (`IMPL-03B-DR-04`; `sharedLocalDirectory` and `managedPrivateLayout`; reserved compatibility dirs `.s3-gateway-objects`, `.s3-gateway-staging`, `.s3-gateway-commits`, `.s3-gateway-<uuid>.tmp`; modes `0750`/`0700`/`0600`), `FileIdentity` (`dev:ino:size:sec:nsec`), sidecar metadata & commit records, `RecoverPendingCommits` (default cap 10,000), `FaultInjector` (3 crash points + injectable sync failures), per-key write serialization, and actual-operation `strict`/`data`/`relaxed` fsync ordering.
  - `noko-plugin-s3-backend-upstream`: pinned TLS 1.2+ HTTP client (`rustls`, optional custom CA, `RefuseRedirects`, bounded headers, streaming body), `0600` staging file in `0700` dir for SHA-256/length computation (always removed on exit), bounded pure-Rust ListObjectsV2 XML parser rejecting DTD/entity declarations under `MaximumXMLBytes` (`IMPL-03B-DR-01`).
  - `noko-plugin-s3-backend-smb`: cross-platform Rust SMB2/3 client behind a testable `Share` trait (macOS + Linux).
  - `noko-plugin-s3-app`, `-server`, `-cli` + `bins/noko-s3`: transport-neutral `Application::handle` pipeline (`health -> route -> sigv4 -> authorize -> headers -> service -> encode`), single in-flight readiness probe gate, serialized JSONL telemetry (never logging bucket/key/principal/headers), bounded HTTP/1.1 `hyper`/`hyper-util` server (`axum` deferred per `IMPL-03B-DR-01`; TLS 1.2+ or loopback-only `DevelopmentPlaintext`, `MaximumHeaderBytes`, header count cap `max(1, min(1024, max_header/2))`, `MaximumObjectBytes` pre-check & streaming cap, `MaximumChunkBytes`, `MaximumInFlightBytes`, `MaximumConcurrentRequests`, `CancellationToken` + `JoinSet` graceful drain), CLI `noko-s3 --help | --version | serve --config <path> | check --config <path>`.
- **D21 Remediations**:
  1. **Observable mode-aware fsync durability seam (`IMPL-03B-DR-04`)**: Closes `w0-s3-closure.md`'s instrumentation blocker via `crates/plugins/s3/backend-posix`'s safe `rustix::fs` fd-relative `PosixCommitOps` + `SyncTraceHook` seam so `strict`, `data`, and `relaxed` real syscall order and sync-failure non-acknowledgement are unit-tested deterministically without modifying `noko-fsafe`.
  2. **Structured shutdown & backend close ordering**: Fixes `server.TestStopClosesTheBackend` listener-close race via `CancellationToken` -> stop accept -> drain in-flight `JoinSet` -> close backend handles.
  3. **D12 user-facing prose**: Retains on-disk `.s3-gateway-*` compatibility names and `/.well-known/s3-gateway/` health paths as internal constants while all CLI help, usage, errors, and Homebrew metadata say `noko-s3` without `"gateway"`.

### 5.2 Anydoc (`crates/plugins/anydoc`, `bins/noko-anydoc`)

**Upstream baseline**: `vemna/design-docs/specs/design-run13.md` §5, `p3-anydoc.md`, `riela/Sources/RielaCLI/ProductionNodeAdapter+FileMarkdownAddon.swift`, `anydoc-swift` (`44b13d2`, reference converter spec).

- **Native Rust Architecture & Operator-Controlled Converter Authority (`D19`, `D20`, `D21`, `IMPL-03B-DR-01`)**:
  - `noko` implements the in-repository safe pure-Rust 12-format native converter directly inside `noko-plugin-anydoc-native` on **both macOS and Linux** (supporting all 12 formats including compressed ZIP/DEFLATE OOXML/ODF/EPUB containers behind the `Engine` trait; external `anydoc`/`zip`/`flate2` crates deferred per `IMPL-03B-DR-01`) — eliminating Swift `AnydocKit`, C FFI, `wazero`, `.wasm` blobs, and the macOS-only restriction!
  - **Converter selection authority**:
    - **Workflow plugin mode (`noko/file-markdown-convert`, legacy `riela/file-markdown-convert`, `NOKO_PLUGIN_ID` present)**: Pinned strictly to the in-repository `noko-plugin-anydoc-native` backend by default. An external helper is selectable ONLY via trusted operator host configuration (`NOKO_ANYDOC_BIN` in the host's trusted environment, never `PATH`). Rendered `addon.inputs.path` and `addon.inputs.paths` are accepted strictly as **document path data** (never interpreted as CLI flags or executable paths). At the converter-selection boundary, non-empty `addon.env`, `config.binaryPath`, and any workflow-supplied converter executable override (`--anydoc-bin` passthrough or workflow-variable/input converter override keys) are **rejected fail-closed before opening any file or spawning any process** so workflow inputs can never select a subprocess that receives document bytes.
    - **Standalone CLI mode (`NOKO_PLUGIN_ID` absent)**: Defaults to the in-repository `noko-plugin-anydoc-native` backend; explicit `--anydoc-bin` or `NOKO_ANYDOC_BIN` (never searching `PATH`) selects the optional `external` exec backend, which verifies `--version` matches `<v> (anydoc <v>)` before first use, writes ONLY the pre-validated bounded input bytes into a private `0600` temp file inside a `0700` `noko-fsafe` container, invokes `<bin> convert <tempfile> --json [--format <format>]` via `noko-procrun` with process-group kill on cancellation, and removes the temp file on every exit path.
- **Crate layout**:
  - `noko-plugin-anydoc-core`: exact 12 `Format` variants (`doc`, `docx`, `odt`, `pdf`, `ppt`, `pptx`, `rtf`, `epub`, `excel`, `ods`, `odp`, `csv`), case-insensitive `format_from_extension` alias table (`docm -> docx`, `pptm/ppsx/ppsm -> pptx`, `pps/pot -> ppt`, `xlsx/xlsm/xlsb/xls/excel -> excel`), resolution order (`explicit > detect_format > extension`), exact `ErrorKind` variants (`unsupported`, `malformed`, `encrypted`, `resourceLimit`, `missingPart`, `io`, `invalidArgument`, `panic`, `internal`, `unknown`, plus `policyBlocked` for path/root rejections), `Engine` trait (operating on `&[u8]` validated bytes only, never raw paths), `Converter`, UTF-8 scalar-boundary safe `truncate_markdown(text, max_bytes)`, fd-relative `SafeRootReader` (`noko-fsafe::split_rel` + safe `rustix::fs` with `AnydocRaceHooks` per `IMPL-03B-DR-04`), and `FileMarkdownRequest` workflow adapter.
  - `noko-plugin-anydoc-native`: in-repository safe pure-Rust 12-format converter running on validated `&[u8]` inside a panic-catching worker (`catch_unwind` + bounded execution) mapping panics/abuse traps to `ErrorKind::Panic` / `ErrorKind::ResourceLimit` (`IMPL-03B-DR-01`).
  - `noko-plugin-anydoc-external`: optional operator-configured `NOKO_ANYDOC_BIN` exec backend over `noko-procrun` + `noko-fsafe` staging ONLY the pre-validated `&[u8]` bytes.
  - `noko-plugin-anydoc-cli` + `bins/noko-anydoc`:
    - **Standalone CLI subcommands** (standalone JSON stdout): `convert <path...> [--format <fmt>] [--json] [--max-input-bytes N] [--max-markdown-bytes N] [--max-documents N] [--allowed-root <dir>...] [--continue-on-error] [--anydoc-bin <path>]`, `detect <path>`, `formats`, `--version`, `--help`.
    - **Dedicated Workflow Action (`workflow-convert`, pinned for `noko/file-markdown-convert` and legacy `riela/file-markdown-convert`)**: Preserves the exact `ProductionNodeAdapter+FileMarkdownAddon.swift` request, nested payload, and routing contract:
      - Accepts `version == None` (omitted) OR `version == Some("1")` (any other version fails closed with `policyBlocked`), rendered document inputs `inputs.path` (string) and/or `inputs.paths` (non-empty string array, deduplicated preserving order; absent/null/empty ignored; requires at least one path; rejects count `> maxDocuments`), and `config.{format, maxInputBytes, maxMarkdownBytes, maxDocuments, allowedRoots, continueOnError}`.
      - Fails closed on non-empty `addon.env`, on `config.binaryPath`, or on any workflow-supplied `--anydoc-bin` executable override.
      - Emits the exact nested workflow payload (distinct from standalone CLI stdout): top-level `{ status: "ok", addon, stepId, markdown, documentCount, convertedCount, failedCount, replyText, fileMarkdown: { documents: [...], documentCount, convertedCount, failedCount, markdown, converter: { mode: "in-process" | "operator-exec", library: "noko-anydoc", version } } }` (with `markdown` joined by `\n\n---\n\n`), where each entry of `fileMarkdown.documents` is either `{ status: "ok", path, requestedPath, fileName, format, inputByteCount, markdown, markdownByteCount, truncated }` or (under `continueOnError: true`) `{ status: "failed", path, requestedPath, fileName, inputByteCount, error: { kind, message } }` (failing the step on first error when `continueOnError: false`), alongside workflow routing signals `when: { always: true, has_markdown: !markdown.isEmpty, has_failures: failedCount > 0 }`.
- **Strict Root Acquisition, Root-Relative Walk & Bounded Read (`IMPL-03B-DR-04`, Modeled in `S3AnydocPolicy.lean`)**:
  - `max_input_bytes`: default `25_000_000`, ceiling `256_000_000`.
  - `max_markdown_bytes`: default `1_000_000`, ceiling `8_000_000` (UTF-8 scalar-boundary safe truncation).
  - `max_documents`: default `10`, ceiling `50`.
  - **Root authorization & fd-relative `SafeRootReader` contract (`crates/plugins/anydoc/core` over `noko-fsafe::split_rel` + safe `rustix::fs`)**:
    1. Reject NUL bytes in every root and requested path.
    2. **Effective authorized roots**:
       - When `allowed_roots` is non-empty (workflow or standalone): each configured root is resolved against `workingDirectory` and MUST be acquired strictly (walking every ancestor component with `openat(O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)` so zero symlinks are traversed) via `SafeRootReader::open_root(root_path, hooks)` invoking `AnydocRaceHooks::before_root_ancestor_open(component)` before each ancestor open.
       - When `allowed_roots` is omitted or empty in **workflow mode**: **intentional D21 hardening** — default containment pins the workflow's host-assigned `workingDirectory` strictly via `SafeRootReader::open_root(working_dir, hooks)`.
       - When `allowed_roots` is omitted or empty in **standalone CLI mode**: pin the target file's parent directory strictly via `SafeRootReader::open_root(parent_dir, hooks)` and read the leaf name.
    3. **Bounded nonblocking root-relative read**: Derive a strict root-relative path via `noko-fsafe::split_rel` and read via `SafeRootReader::read_bounded(&rel, max_input_bytes, hooks)` performing component-by-component `openat(O_DIRECTORY | O_NOFOLLOW)` (invoking `before_intermediate_dir_open`), invoking `before_leaf_open`, opening leaf with `O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC`, verifying `S_ISREG` and initial `fstat` size `<= max_input_bytes`, invoking `after_leaf_stat_before_read(&rel, stat_size)`, and enforcing `Read::take(max_input_bytes + 1)` stream cap (`ErrorKind::ResourceLimit`).
    4. Pass ONLY those validated bounded bytes to `noko-plugin-anydoc-native` (`&[u8]`) OR stage those exact validated bytes into a private `0600` temp file inside a `0700` `noko-fsafe::Container` in `noko-plugin-anydoc-external`. Neither backend ever opens the user-supplied pathname directly.
  - **Required deterministic OS-level race tests (`p3b-12-plugin-anydoc.md`)**: Using `AnydocRaceHooks` + spy `Engine` asserting **zero converter invocations** on every rejection and asserting each hook fired, test (a) normal in-root conversion, (b) `before_root_ancestor_open` ancestor symlink swap, (c) `before_intermediate_dir_open` intermediate symlink swap, (d) `before_leaf_open` leaf symlink and FIFO (`mkfifo`) swaps, and (e) `after_leaf_stat_before_read` post-stat growth past `max_input_bytes` (`ResourceLimit`).
- **D21 Remediations**:
  1. **Eliminates `Q-RUN13-03` wazero/WASM blocker & macOS-only limitation**: In-repository safe pure-Rust 12-format native converter (`noko-plugin-anydoc-native`) works identically on macOS and Linux.
  2. **Fixes root-acquisition, walk TOCTOU, FIFO-blocking, and post-stat growth-past-cap windows in `FileMarkdownAddon.swift:399-426`**: Replaces canonicalize-then-open with fd-relative `SafeRootReader` (`O_DIRECTORY | O_NOFOLLOW`, `O_RDONLY | O_NOFOLLOW | O_NONBLOCK`, `fstat` + bounded stream cap, deterministic `AnydocRaceHooks`), passing identical validated bytes to both backends, and confines empty workflow `allowedRoots` to `workingDirectory`.
  3. **Fixes unkillable FFI deadline leak (`withAnydocDeadline`)**: Because `noko-plugin` executes `noko-anydoc` as a bounded `noko-procrun` subprocess, step deadlines kill the entire process group deterministically with zero orphaned converter threads.
  4. **Preserves workflow nested `fileMarkdown` envelope & operator-only converter authority**: Workflow inputs provide document path data only and can never override the converter binary.

---

### Plugin registration

Ship `crates/plugins/s3/noko-plugin.toml`: `[[startup]]` serve and check action `noko/s3-check`, pinned to `noko-s3`, `host_scopes = []`. Ship `crates/plugins/anydoc/noko-plugin.toml`: action `workflow-convert`, pinned to `noko-anydoc`, IDs `noko/file-markdown-convert` and `riela/file-markdown-convert`, `host_scopes = []`. Include id, name, version, min_noko_version, D12-clean description, and `platforms = ["darwin-arm64", "darwin-x64", "linux-arm64", "linux-x64"]` (`IMPL-03B-DR-03`). Workflow arguments cannot choose a different executable.

### Public contract signatures

```rust
pub trait Engine: Send + Sync {
    fn convert(&self, input: &[u8], format: Format) -> Result<Markdown, ErrorKind>;
}
pub trait Share: Send + Sync {
    fn capabilities(&self) -> Result<Capabilities, BackendError>;
}
```

The precise async Backend operations, 14 error variants, S3 protocol and Apple-independent domain values must match the referenced upstream S3 contracts while honoring the design above. Implement `Application::handle` as the specified transport-neutral pipeline.

## Lean Traceability

#### 4. `formal/NokoSpec/Plugins/SocialWebApple/S3AnydocPolicy.lean`
- **Imports**: `NokoSpec.Foundation.Fsafe`, `NokoSpec.Common.ListLemmas`
- **Models**:
  - **S3**: `validS3ObjectKey` (via `Fsafe.validRel`), `PayloadPolicy` (`unsignedPayload | sha256Hex64 | streaming | other`), `verifySigV4Policy` (skew `<= 900`, presigned `<= 604800`, accepted region, non-streaming payload), `S3Grant`, `authorizeS3` (default deny, exact op+bucket+prefix), `PageTokenScope`, `verifyPageTokenScope` (all 7 fields + `now <= expiresAt`).
  - **Anydoc**: `AnydocFormat` (exact 12 formats), `parseFormat`, `formatFromExtension` (case-insensitive alias table), `resolveFormat` (explicit > content > extension), `AnydocLimits` (input ceiling `256_000_000`, markdown ceiling `8_000_000`, doc ceiling `50`), `RootWalkCheck` (strict root acquisition `rootAncestorSymlink : Bool` modeling `Root::open(..., strict_no_symlink = true, ...)`, authorized root components `rootComps`, relative path `relPath` validated by `Fsafe.validRel`, explicit no-follow symlink rejection `encounteredSymlink : Bool`), `BoundedReadCheck` (`isRegularFile : Bool`, `isSpecialOrFifo : Bool`, `statSize : Nat`, `streamBytes : Nat`, `maxInputBytes : Nat`, modeling Foundation `Root::read_file` with `O_NONBLOCK` and enforcing both `statSize <= maxInputBytes` AND `streamBytes <= maxInputBytes` to reject concurrent growth during read), `ConverterSelection` (`ExecMode := workflowPlugin | standaloneCli`, `selectConverter mode operatorBin workflowOverride` rejecting any workflow override and pinning workflow mode to native or operator-trusted config), and `truncatedLen`.
- **Required Substantive Theorems**:
  1. `s3_valid_key_contained_in_bucket`: If `validS3ObjectKey k = true`, `Fsafe.resolve bucketRoot (Fsafe.split k)` has `bucketRoot` as a prefix (no traversal escape).
  2. `s3_streaming_payload_always_rejected` & `s3_skew_and_presigned_bounds`: `streaming` payload policy is always rejected; `|skew| > 900` or `presignedTtl > 604800` is always rejected.
  3. `s3_authz_default_deny`: Empty grant list denies every `(principal, op, bucket, key)`.
  4. `s3_pagetoken_scope_exact`: `verifyPageTokenScope` accepts iff all 7 scope fields match AND `now <= expiresAt`.
  5. `anydoc_extension_aliases_sound`: Exact alias theorems (`"xlsx" -> .excel`, `"docm" -> .docx`, `"ppsx" -> .pptx`, `"pot" -> .ppt`, etc.) and `resolveFormat` explicit-beats-content-beats-extension precedence.
  6. `anydoc_strict_root_and_walk_containment`: Any accepted root-bound document walk satisfies `rootAncestorSymlink = false` (strict root acquisition), `Fsafe.validRel relPath = true`, `encounteredSymlink = false`, and `Fsafe.resolve rootComps (Fsafe.split relPath)` has `rootComps` as a prefix (never escaping the pinned root).
  7. `anydoc_bounded_read_rejects_special_growth_and_oversize`: Any non-regular file, FIFO/special file (`isSpecialOrFifo = true`), `statSize > maxInputBytes`, `streamBytes > maxInputBytes` (concurrent growth during read), `maxInputBytes > 256_000_000`, or `docCount > maxDocuments` is rejected with zero bytes passed to any converter; `truncatedLen rawLen maxBytes <= min rawLen maxBytes`.
  8. `anydoc_workflow_converter_operator_controlled`: In `ExecMode.workflowPlugin`, any non-`none` `workflowOverride` (such as `config.binaryPath` or workflow `--anydoc-bin`) is unconditionally rejected (`.error .policyBlocked`), and accepted workflow conversions select only `.native` or the operator-supplied binary.

## Tasks and Module Status

| Task | Deliverables | Depends on | Status |
|---|---|---|---|
| TASK-001 | `crates/plugins/s3/{core,config,credfile,sigv4,authz,pagetoken,protocol}` domain and security contracts | Foundation, D17 gate | NOT_STARTED |
| TASK-002 | `crates/plugins/s3/{backend-posix,backend-upstream,backend-smb}` storage and fault tests | TASK-001 | NOT_STARTED |
| TASK-003 | `crates/plugins/s3/{app,server,cli}`, `bins/noko-s3`, manifest and shutdown tests | TASK-001, TASK-002 | NOT_STARTED |
| TASK-004 | `crates/plugins/anydoc/{core,native,external,cli}`, `bins/noko-anydoc`, manifest and bounded reader | Foundation, D17 gate | NOT_STARTED |
| TASK-005 | Offline contract, formal differential and architecture tests on both platforms | TASK-003, TASK-004 | NOT_STARTED |

## Dependencies

Foundation `noko-fsafe`, `noko-procrun`, SDK, manifest host and Lean oracle must be available before implementation. The formal module is owned by the separate Wave 4 Lean plan.

## Verification Matrix

| Input | Expected outcome |
|---|---|
| S3 key with parent traversal | Reject, never escape bucket root |
| SigV4 `STREAMING-*` | `InvalidPayloadPolicy` before backend |
| Page token with one mismatched scope field | Reject |
| POSIX strict commit | Trace file sync then rename then directory sync; exercise all three crash points and recovery |
| Shutdown with in-flight request | Stop accept, drain JoinSet, then close backend |
| Anydoc normal file, ancestor symlink swap, mid-walk symlink/FIFO swap, concurrent growth | Success only for normal file; otherwise fail closed with zero bytes delivered to engine, no FIFO blocking |
| Workflow converter override | `policyBlocked` before open or spawn |
| Two documents, one fails with continueOnError | Nested `fileMarkdown` contains success and failure, correct counts and routing signals |

## Completion Criteria

- [ ] All task deliverables and manifest mappings implemented; no user-facing D12 violations.
- [ ] Offline tests cover matrix, limits, aliases, authorization, redaction and differential Lean model.
- [ ] macOS and Linux builds, tests, lint and architecture gates pass.

## Verification Commands

Run on macOS and Linux (`noko-formal-harness` remains deferred outside `IMPL-03B` per `IMPL-03B-DR-05`; Lean theorems are verified directly via crate-local offline unit and `proptest` suites):

```sh
CARGO_TERM_QUIET=true cargo fmt -- --check
CARGO_TERM_QUIET=true cargo clippy --workspace --all-targets -- -D warnings
CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run --workspace --locked
CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-archtest -p noko-release-units --locked
```

## Progress Log

### Session: 2026-11-28
Plan authored; implementation awaits the global gate.

## Related Plans

- Foundation: `impl-plans/active/p0-foundation-fs-flock.md`
- Formal model: `impl-plans/active/wave4-lean-s3-anydoc-apple.md`
