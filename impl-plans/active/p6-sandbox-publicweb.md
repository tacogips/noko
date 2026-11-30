# Phase 6 Sandbox and PublicWeb Implementation Plan

**Status**: In Progress
**Design Reference**: `design-docs/specs/design-server-cli-bots-ask.md` §§3, 9, 11, 12 C1; `design-docs/specs/decisions.md` D1–D22
**Created / Last Updated**: 2026-11-28 / 2026-11-30

Build strict `noko-sandbox` isolation and pure-Rust `noko-publicweb`. Plugin lifecycle is owned by `p6-plugin-host-catalog.md`; this plan owns the confinement and guarded-fetch interfaces it consumes. This is a specification for downstream implementation, not production code.

| Task | Deliverables | Dependencies | Status |
|---|---|---|---|
| P1 | sandbox policy, paths, environment | fsafe, procrun | IN_PROGRESS |
| P2 | Seatbelt, Bubblewrap, OCI backends | P1 | IN_PROGRESS |
| P3 | admission pool, credentials, node worker | P1, flock | IN_PROGRESS |
| P4 | IP policy, DNS, pinned HTTP and parsers | httpx, regexpx | IN_PROGRESS |
| P5 | mediated browser and discovery | P2, P4 | IN_PROGRESS |
| P6 | cross-platform security test matrix | P1–P5 | IN_PROGRESS |

## Modules and interface targets

Paths are relative to `crates/`. Existing domain types and errors are supplied by their owning crates.

```text
noko-sandbox/src/{lib,policy,seatbelt,bubblewrap,container,admission,credentials,worker}.rs
noko-publicweb/src/{lib,address,dns,transport,reader,parse,browser,discovery}.rs
```

```rust
pub enum SandboxBackend { Auto, Seatbelt, Bubblewrap, Container }
pub enum SandboxIpcProfile { GeneralCommand, PluginIpc }
pub enum NetworkPolicy { Denied, EgressAllowed }
pub struct SandboxPolicy {
    pub backend: SandboxBackend, pub ipc: SandboxIpcProfile, pub network: NetworkPolicy,
    pub working_dir: PathBuf, pub read_paths: Vec<PathBuf>, pub write_paths: Vec<PathBuf>,
    pub credential_paths: Vec<PathBuf>, pub environment: HashMap<String, String>,
}
pub fn validate_sandbox_policy(policy: &SandboxPolicy, paths: &HostPaths) -> Result<ValidatedPolicy, SandboxError>;
pub trait Sandbox: Send + Sync { async fn run(&self, policy: ValidatedPolicy, command: CommandSpec) -> Result<ExitStatus, SandboxError>; }
pub struct AdmissionPool { pub capacity: u8, pub wait_timeout: Duration }
pub trait Admission: Send + Sync { async fn acquire(&self, weight: u8, deadline: Instant) -> Result<AdmissionLease, SandboxError>; }
pub enum ReaderMode { Auto, Http, Browser }
pub struct PublicWebRequest { pub url: Url, pub mode: ReaderMode, pub timeout: Duration, pub max_bytes: usize }
pub fn is_public_ip(ip: IpAddr) -> bool;
pub trait PublicWeb: Send + Sync { async fn read(&self, request: PublicWebRequest) -> Result<WebDocument, PublicWebError>; }
pub fn parse_xml(bytes: &[u8]) -> Result<WebFeedDocument, PublicWebError>;
pub fn parse_html(bytes: &[u8]) -> Result<WebDocument, PublicWebError>;
pub async fn discovery_exa(token: Zeroizing<String>, query: DiscoveryQuery) -> Result<DiscoveryResult, PublicWebError>;
```

## P1–P3: isolation and subprocesses

`Auto` selects `/usr/bin/sandbox-exec` on macOS, `/usr/bin/bwrap` or `/bin/bwrap` on Linux; missing executable or unsupported OS returns `PolicyBlocked`, never unsandboxed execution. Container uses configured OCI `container`, `docker` or `podman`. Require nonempty canonical working directory resolved without user-controlled symlink traversal; permit macOS physical system aliases `/var`, `/tmp`, `/etc` to `/private/...`. Reject `/` as any read/write/credential root and control characters below 0x20 or 0x7f in Seatbelt literals. Credential paths must exist, be read-only, and be disjoint from every writable root in both logical and physical forms, including equality and either ancestry direction. Never inherit environment; set isolated HOME, TMPDIR, TMP, TEMP inside state dir and reject reserved runtime/sandbox keys and `LD_*`/`DYLD_*`.

W7-DES-02: before spawn, reject any read, write, working or credential root equal to, beneath, or above any reserved owner path: `<app_root>/control.sock`, `<app_root>/operator`, `<app_root>/api-auth`, `~/.noko/web-auth`. Check aliases and physical paths; an ancestor such as HOME or `.noko` is not an exception. Control socket is a pathname, never an abstract Unix socket.

Seatbelt starts `(version 1) (deny default)`. Permit only necessary process-fork/exec, same-sandbox signals, sysctl-read, metadata and literal ancestor directory listing, explicit read/write subpaths and `/dev/null`; explicitly deny writes to credentials and `file*` on reserved paths plus network-outbound to literal control.sock. EgressAllowed adds remote IP, mDNSResponder and minimal trustd/configd mach lookup. Never emit blanket `(allow file-read*)` or `(allow mach-lookup)`. PluginIpc adds only the literal canonical plugin-api.sock Unix outbound permission.

Bubblewrap launches directly with `noko-procrun` argv, no `/bin/sh`: `--die-with-parent --new-session --unshare-all --unshare-user --disable-userns --assert-userns-disabled --cap-drop ALL`, optional `--share-net`, isolated proc/dev/tmp, read-only system/read/credential binds, writable binds, chdir, `--seccomp 3 -- <exe> <args...>`. Pass native-endian classic BPF `sock_filter` through `ExtraFiles` fd 3 on aarch64/x86_64. Kill foreign ABI, return EPERM for x32 and io_uring 425/426/427, remove unreachable instruction. GeneralCommand permits socket AF_INET/AF_INET6 and socketpair AF_UNIX SOCK_STREAM; PluginIpc additionally permits AF_UNIX SOCK_STREAM and bind-mounts only the single plugin/plugin-api.sock file. Reserved owner paths stay outside the mount namespace even with shared network.

OCI uses `--rm`, dropped capabilities, read-only root where supported, explicit volumes, memory/CPU/timeout limits, `NOKO_CONTAINER_BUILD_CACHE_BUDGET_MIB` and `NOKO_CONTAINER_MIN_FREE_MIB`; isolation guard failure exits 125. PluginIpc mounts only plugin-api.sock, never owner paths. All backends fail closed if required isolation cannot be enforced.

D22 (Node Container Selection & Registered Default Container): support `ContainerSelection::{Default, Concrete(ContainerTarget)}` in `noko-sandbox` (and `Runtime::Default` in `noko-workflow`). A node running in a container may either specify a concrete container (`podman`, `apple-container`, `docker`, or a named profile with explicit runtime/image/runner path) OR specify `default`. When `default` is selected, resolve from `noko`'s per-environment registered container registry (`ContainerRegistry` loaded from `~/.noko/nokoapp/containers.toml` with env overrides `NOKO_DEFAULT_CONTAINER_RUNTIME`, `NOKO_DEFAULT_CONTAINER_IMAGE`, `NOKO_DEFAULT_CONTAINER_PROFILE`) so each host environment selects its registered default (e.g., `apple-container`, `podman`, `docker`). If no default is explicitly registered, allow optional environment-detected default only when explicitly configured or fail closed with an actionable `PolicyBlocked` / `ContainerUnavailable` error (never silently fall back to unsandboxed host execution).

Cross-process admission uses `noko-flock` `admission.lock`, capacity 1..=64, weight 1..=capacity, timeout 1..=3600s, 25ms polling and a minimum remaining-deadline check. Independently open slots; never `dup` a lock descriptor. Project allowed credentials through fsafe to ephemeral 0700 `noko-credentials-<uuid>` directories with verified 0400/0600 regular files and deterministic cleanup. Hidden `noko __noko-node-worker` accepts legacy `__riela-node-worker`, request v4 stdin and response v2 JSONL stdout, max 64 MiB per record; private HOME confinement violation returns guest refusal exit 112.

## P4: single public address and transport policy

Use identical `is_public_ip` logic for HTTP, Browser and `formal/NokoSpec/Services/PublicWebPolicy.lean`. Block IPv4 `0.0.0.0/8`, `10.0.0.0/8`, `100.64.0.0/10`, `127.0.0.0/8`, `169.254.0.0/16`, `172.16.0.0/12`, `192.0.0.0/24`, `192.0.2.0/24`, `192.88.99.0/24`, `192.168.0.0/16`, `198.18.0.0/15`, `198.51.100.0/24`, `203.0.113.0/24`, `224.0.0.0/4`, `240.0.0.0/4`; C1 permits exactly `192.0.0.9` and `192.0.0.10` inside the blocked /24. IPv4-mapped `::ffff:0:0/96` delegates to IPv4. Other IPv6 must be in `2000::/3`, excluding `2001::/23`, `2001:db8::/32`, `2002::/16`, `3fff::/20`.

Parse HTTPS port 443 only; URL <= 4096 bytes, hostname <= 253 ASCII `[A-Za-z0-9-.:]`, no userinfo/control chars, at most 20 validated blocked hosts including subdomains. Reject hex, octal, integer and shorthand IPv4 before resolution. A cancellable Tokio semaphore of 8 bounds DNS; require 1..=128 answers and every answer public. Pin a chosen validated IP on port 443, preserve original host for rustls SNI and certificate verification, and verify `peer_addr()`/`getpeername()` equals pinned IP and port before HTTP bytes. Disable proxy, cookies, `.netrc`, ambient auth and automatic redirects (`RefuseRedirects`). Connect timeout is min(remaining, 10s), overall 1ms..=120s, body cap 1..=8_000_000 bytes (default 2_000_000), header cap 65_536.

Manually follow at most 3 redirects (301/302/303/307/308), resolving and revalidating every location and deadline; anchor bounded `noko-regexpx` `allowed_url_pattern` as `\\A(?:<pat>)\\z`, max 1024 bytes. Only `if-none-match` and `if-modified-since` headers are allowed, max two, with CR/LF rejection at the transport boundary. Accept only 200 or 304, clearing body for 304. `parse_xml` uses quick-xml and feed-rs, rejects any DOCTYPE or DTD subset; `parse_html` uses scraper to extract text, metadata and JSON-LD publication dates. Both cap input at 8_000_000 bytes.

## P5: offline browser and discovery

`auto | http | browser` defaults: minimum text 400 chars, wait 1500ms, timeout 20_000ms, max text 20_000 chars. Stage embedded Playwright bridge in 0700 directory and 0400 script, use `NOKO_PUBLIC_WEB_PYTHON` with `RIELA_PUBLIC_WEB_PYTHON` fallback. Launch in `noko-sandbox` with network denied and OS egress enforcement. Set `headless=True`, `chromium_sandbox=True`, `offline=True`, `service_workers="block"`, `accept_downloads=False`. Disable background networking, component updates, domain reliability, sync, pings, DNS prefetch and non-proxied WebRTC UDP. Init script disables RTCPeerConnection, webkitRTCPeerConnection, WebTransport; `context.route_web_socket("**/*", close)` blocks WebSockets.

`context.route("**/*", ...)` aborts image/media/font and all non-GET/HEAD methods, strips Set-Cookie, and fulfills every navigation, subresource and redirect hop through the same guarded fetch contract, including DNS, TLS peer pinning, IP policy and redirect validation. Enforce <= 100 requests, <= 20 MiB total, <= 2 MiB/response, <= 3 redirects. Never permit browser network fallback when the mediator fails.

`discovery_exa` posts only to `https://openrouter.ai/api/v1/chat/completions`, with no caller-controlled URL, host or headers and no redirects; JSON request <= 50_000 bytes, response <= 500_000 bytes. Validate 1..=8192 printable ASCII 33..=126 bearer bytes and keep token in `Zeroizing` storage.

## Test matrix and pitfalls

| Area | Required tests |
|---|---|
| Policy | root, control chars, symlink and both-direction credential overlap, physical aliases, reserved owner ancestor/equality/descendant, env rejection |
| Backends | missing executable fail closed; Seatbelt no blanket grants and exact IPC; bwrap argv/fd 3, ABI/socket/io_uring filters, no shell, shared-network owner denial; OCI isolation failure and single socket mount |
| Admission/worker | concurrent process weight/capacity, deadline and independent locks; projection modes/cleanup; v4/v2 framing, 64 MiB boundary, refusal 112 |
| Address/DNS | every CIDR boundary, .9/.10 exceptions, mapped IPv6, blocked IPv6, numeric spelling rejection; empty/mixed/129 answers, cancellation and rebind/peer mismatch |
| HTTP/parser | port/SNI/cert, proxy and ambient auth absent, per-hop redirects/pattern, CRLF, timeouts/caps, 200/304, DOCTYPE and external/internal DTD, oversized XML/HTML |
| Browser | every navigation/subresource/hop mediated, direct egress denied, GET/HEAD only, cookies, sockets, service workers/WebRTC/WebTransport blocked, budgets, fallback failure closed |
| Discovery | fixed origin, token validation/redaction, no redirects, both size limits |

Do not use a pre-resolution-only IP check, an ambient browser network path, or a path prefix check that overlooks physical aliases. Test real supported backend behavior in addition to generated policy text.

## Verification and Lean traceability

After downstream implementation run `CARGO_TERM_QUIET=true cargo test -p noko-sandbox -p noko-publicweb`, `CARGO_TERM_QUIET=true cargo clippy -p noko-sandbox -p noko-publicweb --all-targets -- -D warnings`, and `CARGO_TERM_QUIET=true cargo fmt --all -- --check`; use project nextest settings when applicable. Trace fail-closed sandbox selection, path and PluginIpc authority to `formal/NokoSpec/Services/ServerAuthSandbox.lean`; trace IP classifier, DNS and peer checks, redirect/mediated-browser safety to `formal/NokoSpec/Services/PublicWebPolicy.lean`. Compare boundary fixtures across Rust and Lean; proofs do not substitute for OS integration tests.

## Completion criteria

- [ ] P1–P6 implemented and test matrix passes on supported platforms.
- [ ] Sandbox and HTTP/browser policy satisfy design §§3.1–3.2 and C1.
- [ ] Verification commands pass and proof-to-test trace reviewed.

## Progress log

### 2026-11-28
Plan authored; implementation and validation are downstream work.

### 2026-11-30

- Added the D22 workflow wire forms and the environment-specific container registry. Locked offline Nextest passed all 91 workflow tests and all 7 registry tests. Scoped formatting and strict Clippy passed.
- Added [the D22 selection model](../../formal/NokoSpec/Services/ContainerSelection.lean). It models concrete selection independently of environment overrides, profile resolution, mixed override validation, and denial on missing or unavailable targets. The full Lean library built in 134 jobs with warnings treated as errors.
- Riela Terra implemented public IP classification and strict HTTPS destination admission. Follow-up validation rejects malformed blocked-host entries, DNS labels, and explicit ports. The integrated crate passed all 7 offline tests, formatting, and strict Clippy. P4 still requires DNS, pinned HTTP, and parsers.
- The D22 workflow-to-registry adapter passed 5 contract tests. After review, empty and policy-only sandbox objects and selectorless container execution now resolve the registered default. Explicit legacy Auto, image, build and runner declarations retain their selection behavior. All 91 workflow tests and 5 adapter tests passed after the correction. P1 policy validation is in progress. Runtime launchers and cross-platform backend verification remain pending.

- The sandbox policy and D22 runtime-only image correction passed all 114 targeted workflow and sandbox tests, including the new unique and ambiguous image cases. Independent verification and backend launch checks remain open.
- Riela Terra added guarded DNS admission. The bounded implementation run produced passing offline results for 10 public-web tests. Integrated review, pinned transport, and browser work remain open.

- P4 HTTPS transport: added guarded URL-and-address admission, direct pinned TLS/HTTP with bounded responses and manual per-hop redirect admission. Offline public-web tests passed 17/17 and scoped strict Clippy passed. Parser, browser, discovery, integration review, and shared lockfile/hakari regeneration remain downstream.
- Follow-up: added an offline self-signed certificate rejection test after the 17-test run. Final-source locked Cargo verification is blocked until the shared Cargo.lock is refreshed at serial integration; the earlier passing tests and Clippy do not verify that final addition.

- P4 HTTPS follow-up (2026-11-30): corrected DER decoding for strict Clippy and added a synthetic trusted loopback TLS test verifying original-host certificate authentication, SNI, and HTTP Host; production webpki roots remain unchanged. Scoped formatting, locked offline strict Clippy, and all 19 public-web tests passed. Formal review and other P4 work remain pending.

- The macOS Seatbelt runner passed all 29 sandbox tests independently, including three local OS tests for file access, the dedicated plugin socket, and loopback egress. Linux descriptor-backed Bubblewrap and OCI runtime integration remain open.
- Combined verification passed all 27 offline public-web and HTTP admission tests, including pinned TLS with a local certificate fixture, guarded redirects, and route and header admission. Scoped formatting, strict Clippy, and input fingerprints matched. Browser and parser integration remain open.

- The final aarch64 Linux unit harness passed 23 tests after the private runtime directory reuse fix. It exercised native identity pinning and memfd sealing, plus injected Docker and Podman command and cleanup flows. The external Bubblewrap smoke test was skipped because the guest has no Bubblewrap binary. The x86_64 Linux test code compiled.

- P4 parser implementation: added bounded offline XML feed validation and RSS/Atom parsing plus HTML text, metadata and JSON-LD publication-date extraction. Synthetic parser boundary and rejection tests were added; formal review and P5 reader integration remain pending.

- P5 discovery: implemented fixed-origin Exa POST with typed query/results, redacted errors, bounded token and streaming bodies, cancellation and deadlines. Offline package verification passed 28 tests, scoped cargo check, strict Clippy and formatting. Browser bridge and mediation and formal review remain pending.

- P5 reader and mediated browser: implemented HTTP-first modes, guarded per-hop budgets and owner URL policy, private bridge staging, and offline fixtures. Final-source scoped verification passed 35 Rust tests, one JavaScript initialization test, cargo check, strict Clippy, and formatting. The real browser provider remains unavailable until noko-sandbox exposes verified interactive stdio with network denial. Formal review and P6 cross-platform integration remain downstream. Evidence: `target/IMPL-06/publicweb-browser-reader/evidence/P6-P5-BROWSER-READER/`.

- P5 browser runtime in progress: added an explicit-interpreter, network-denied sandbox bridge with token-free backend probing, private-stage lifetime protection and bounded JSONL mediation. A real macOS confined JSON route/reply fixture passed with loopback denied; full provider verification, Linux build, and independent review remain pending. The local Python lacks Playwright, so the real browser smoke is unavailable without an owner-selected installed toolchain. Evidence: `target/IMPL-06/publicweb-browser-runtime-ready/evidence/P6-P5-BROWSER-RUNTIME-READY/`.
- P5 runtime final-source scoped formatting and strict Clippy passed; locked offline Nextest passed 102/102 tests, including real confined macOS IPC and public-web mediation/cancellation fixtures. Linux cross-build remains unverified because its target dependency cache is not warm and this run prohibits cold builds. No selected Python with Playwright and Chromium is installed, so real browser smoke remains unavailable. Independent review remains downstream. Final gate evidence: `target/IMPL-06/publicweb-browser-runtime-ready/evidence/P6-P5-BROWSER-RUNTIME-READY/`.

- P5 Chromium packaging follow-up (2026-12-01): moved the shared bridge into the sandbox package, added explicit Chromium cache configuration and descriptor-relative script validation, and ordered browser shutdown before the success frame. Production currently fails closed and preserves the stage because detached Chromium descendant containment is unproven on Darwin and Linux; preserved stages are not bounded cleanup. A cancellation-safe supervisor, confined real Chromium synthetic fixture, and platform cleanup verification remain required. Evidence: `target/IMPL-06/publicweb-chromium-authorized/evidence/P6-P5-CHROMIUM-AUTHORIZED/`.
- P5 Chromium locked verification stopped before compilation because the shared `Cargo.lock` requires an update outside this assignment's write scope. The unlocked offline package tests passed before the final formatting-only edit; they do not establish final-source locked verification. Serial integration must reconcile the lockfile and rerun the scoped gates.

### 2026-12-01 — P5 Chromium smoke and process outcome

- The bridge now returns a rendered result after browser closure, natural exit, and EOF on its pipes. Scoped offline Nextest passed 125 tests. The native Seatbelt Python fixture confirmed denied loopback networking and natural exit.
- The opt-in Darwin Chromium test reached renderer startup during diagnosis. macOS denied Chromium helper sandbox initialization inside Seatbelt. Both sandbox requirements remain enabled. Linux Chromium runtime and detached-descendant cleanup after abnormal termination remain open.

### 2026-12-01 — P6 Linux sandbox rerun

- Cross-built the current locked ARM64 sandbox library test binary and ran it in the existing Colima guest. All 38 selected tests passed, with the external Bubblewrap smoke ignored. Logs are in `target/IMPL-06/sandbox-linux-check/arm64-01h12-tests.log`.
- The guest has no Bubblewrap or Chromium executable, and its unprivileged user cannot create the requested user and network namespaces. Live Linux browser isolation remains unverified. Evidence is in `target/IMPL-06/phase6-regression-audit/linux-browser-current/`.

### 2026-12-01 — P6 real Linux Bubblewrap smoke

- Built Bubblewrap 0.13.1 from the upstream release archive after checking its published SHA-256. Ran the existing ARM64 Sandbox test binary in the Colima guest with an elevated, private mount namespace. The native smoke passed: the admitted synthetic file was readable, the owner-only file was inaccessible, and writes to the admitted file were denied. The guest-wide executable paths were left intact and the temporary mount files were removed. Evidence: `target/IMPL-06/phase6-regression-audit/linux-browser-current/bubblewrap-native-smoke.log` and `bubblewrap-native-cleanup.log`.
- The same native smoke passed as the unprivileged guest user with Ubuntu namespace mediation enabled. The harness used a disposable AppArmor profile for the Bubblewrap executable in the private mount and removed the profile on exit. Evidence: `target/IMPL-06/phase6-regression-audit/linux-browser-current/bubblewrap-unprivileged-smoke.log`. The real confined Chromium run remains pending.

### 2026-12-01 — P6 Linux confined Chromium diagnostic

- Reproduced the synthetic ARM64 fixture failure before rendering: `BrowserError::Unavailable` (0/1 passed). The fixture supplies `/usr/lib/python3.12`, which overlaps the existing Bubblewrap system mount; this admission explanation remains a hypothesis pending a rebuilt test.
- Stopped the locked ARM64 rebuild as free space fell from 2.8 GiB to 2.3 GiB during dependency recompilation. No Rust source was changed. Rebuild, actual rendering, abnormal detached-descendant containment, and final scoped checks remain open. macOS nested Chromium sandbox startup remains an acknowledged platform gap. Evidence: `target/IMPL-06/publicweb-linux-browser-runtime/evidence/P6-P5-LINUX-CONFINED-BROWSER-RUNTIME/`.

### 2026-12-01 — P5 Linux Chromium admission baseline

- Built the locked ARM64 public-web integration test and a temporary Linux fixture with Playwright 1.64.1, matching headless Chromium, and the verified Bubblewrap 0.13.1 executable. The test's four explicitly named runtime paths point inside the fixture.
- The first container-based attempt failed the general Bubblewrap control at its nested proc mount. Re-ran both tests from a private mount and network namespace in the Linux guest, using the fixture as the mount root. The native Bubblewrap control passed under UID 501. The public-web test still returned `BrowserError::Unavailable` before proving renderer startup. The reusable runner and baseline are `target/IMPL-06/phase6-regression-audit/linux-browser-current/run-browser-guest-private-root.sh` and `browser-guest-private-root.log`. This establishes a distinct browser-admission failure in a harness that passes the general Bubblewrap control.
- The syscall trace reached mount planning before any browser launch. The explicitly provided Python stdlib under `/usr/lib/python3.12` overlaps the existing read-only system mount at `/usr/lib`. An independent fixture with a copied stdlib under `/opt` got past admission and reached the real Chromium executable, which then terminated with SIGTRAP before replying. Evidence: `browser-guest-strace.log`, `browser-guest-copied-stdlib.log`, and `browser-guest-render-trace.log` in the same audit directory. Browser-specific mount admission and Chromium startup both remain open.
- In the same isolated Linux fixture, an unprivileged Playwright control with Chromium sandboxing enabled rendered synthetic HTML and exited cleanly. The Noko-confined production test then failed before it returned a rendered result. This separates runtime provisioning from the remaining Noko confinement issue. Evidence: `browser-standalone-control.log` and `run-browser-standalone-control.sh` in the same audit directory.

### 2026-12-01 — P5 Linux browser native admission follow-up

- Browser-only Linux admission validates the full policy, pins canonical trusted system dependency descriptors, and omits redundant covered mounts; generic Bubblewrap validation remains unchanged. Locked package tests passed 108 with the production Chromium test ignored; strict Clippy, formatting, both affected Lean proofs, and locked ARM64 rebuild passed.
- The native guest Bubblewrap control passed, and the production browser advanced beyond admission but failed before rendering. Earlier detailed tracing located an intentional ARM64 `brk #0` in the Chromium browser executable at file offset `0x463d248` before observed Chromium child or sandbox setup; its triggering condition remains unproven. Native cancellation descendant containment and the Linux-only admission unit test remain unverified. Evidence: `target/IMPL-06/publicweb-browser-native-admission/evidence/P6-P5-BROWSER-NATIVE-ADMISSION/`.

- Three guest-only comparative probes retained Chromium's sandbox and used synthetic content. Adding read-only timezone and font data, allowing nested user namespace creation only in the temporary browser harness, and using a short browser temporary directory each left the startup SIGTRAP unchanged while the standalone control passed. Evidence: `browser-data-mount-probe.log`, `browser-nested-namespace-probe.log`, and `browser-short-profile-probe.log` in `target/IMPL-06/phase6-regression-audit/linux-browser-current/`.
- Rebuilt the current sandbox library for ARM64 Linux. All 39 default tests passed, including the Linux-only browser dependency admission regression. The native Bubblewrap smoke passed separately against the same executable. The standalone Chromium control also passed with the exact production browser flags, while Noko confinement still failed before render. Evidence: `linux-sandbox-current-tests.log`, `linux-sandbox-current-native.log`, and `browser-exact-flags-control.log` in the same audit directory.

### 2026-12-01 — P5 confined Chromium matched syscall diagnosis

- Matched ARM64 guest traces show the standalone Chromium control successfully creates `socketpair(AF_UNIX, SOCK_SEQPACKET)`, whereas the confined browser receives `EPERM` on that call immediately before SIGTRAP. The guest Bubblewrap control and standalone synthetic render passed; the production synthetic render failed. Evidence: `target/IMPL-06/publicweb-chromium-confined-startup/evidence/P6-P5-CHROMIUM-CONFINED-STARTUP/matched-trace.log`.
- No source change was made. Browser-specific policy design, fresh Linux build and synthetic rendering, abnormal Chromium descendant lifecycle, and final verification remain open. Host free space fell to approximately 1.2 GiB during scoped checks; restore sufficient build capacity before continuing. Generic Bubblewrap policy and Chromium sandbox must remain intact.

### 2026-12-01 — P5 Chromium local IPC and native lifecycle

- [x] Added browser-only Unix seqpacket socketpairs, nested user namespaces for Chromium sandboxing, and pinned read-only system font resources; generic and plugin policies retain their existing behavior.
- [x] Native ARM64 guest rendered the mediated synthetic fixture and passed cancellation checks for observed Chromium processes and their pinned PID namespaces. Abnormal shutdown still retains the stage when browser close is unverified.
- [x] Host tests (112), Linux sandbox tests (42), strict scoped Clippy, formatting, LOC, and affected Lean checks passed. Earlier guest failures exposed sandbox initialization and missing font resources and were resolved by the current changes.
- [ ] Independent integrity, adversarial and integration review remain downstream. Evidence and source digests: `target/IMPL-06/publicweb-chromium-local-ipc/evidence/P6-P5-CHROMIUM-LOCAL-IPC/`.

### 2026-12-01 — Independent Linux Chromium render and cancellation

- Ran both opt-in production Chromium regressions serially from the same locked ARM64 executable in the network-denied guest. The synthetic HTML and JavaScript rendered the expected text, and cancellation reaped the observed Chromium descendants. The native Bubblewrap control also passed. Source digests matched before and after the rerun. Evidence: `target/IMPL-06/phase6-regression-audit/linux-browser-current/browser-current-independent.log` and `browser-current-source-check.log`.
- The host sandbox, public-web, architecture, and release-unit suite passed all 144 selected tests. The full Lean build passed 160 jobs, including the updated browser IPC model. The real macOS Chromium smoke failed again with `BrowserError::Failed`; native macOS renderer and lifecycle support remains open. Evidence: `current-linux-browser-host-gates.log`, `phase6-linux-browser-lean.log`, and `current-darwin-chromium.log` under the Phase 6 audit directory.

- The independent test-integrity review accepted the native render evidence and requested a stronger cancellation witness. The first version could treat unreadable process or namespace metadata as absence. Its result establishes observed teardown, while an unambiguous whole-namespace assertion remains under review.

### 2026-12-01 — Darwin Seatbelt composition control

- On the macOS host, a single network-denying Seatbelt profile worked. Applying a second distinct profile inside an outer profile failed at `sandbox_apply` with `Operation not permitted`, including with an outer file restriction. This is consistent with the native Chromium helper's previously observed `forbidden-sandbox-reinit` denial. Native macOS Chromium remains unverified. The current verified OCI mount path also requires a native Linux runtime, so a separately authenticated macOS-hosted guest backend would need its own contract and tests. Evidence: `target/IMPL-06/phase6-regression-audit/darwin-seatbelt-composition.log`.

- Riela accepted the strengthened Linux cancellation test at test-integrity and adversarial review. The independent ARM64 rerun passed mediated rendering and cancellation from the same rebuilt binary, preserving source identity across the run. Combined-tree integration review remains open. Evidence: `target/IMPL-06/phase6-regression-audit/linux-browser-current/browser-reviewed-independent.log` and `target/IMPL-06/publicweb-chromium-local-ipc/events.jsonl`.

### Phase 6 redirected-navigation repair (2026-12-01)

The confined bridge prefetches the initial document through the shared guarded mediator and hands its single response to the matching main-frame navigation at the admitted final URL. Synthetic tests cover fragment-free request matching, response isolation, and denied redirect admission. The initial response is single-use, and a same-URL reload makes a fresh guarded request charged to the session budget. Independent formatting, strict Clippy, and all 115 locked offline package tests passed, with two opt-in tests skipped. The locked ARM64 build passed both real Chromium tests in a network-denied Linux guest. The render verified the final document URL and relative script URL, and the direct bridge cancellation test verified descendant shutdown. The macOS run failed at the existing confined render boundary (exit 101). Redirected subresources and cancellation at the public reader boundary remain open. Evidence: `target/IMPL-06/phase6-regression-audit/publicweb-redirect-repair-32131fe/browser-redirect-linux.log`.

- D22 GraphQL factory boundary: preparation's exact trusted node payloads are now passed to regular and watchdog factory construction for launch, recovery, and rerun. Registry selection and production dispatch composition remain open; this step does not complete D22.

### D22 real Linux launcher verification

- Two local ARM64 Docker images with synthetic markers were imported from local tar archives and executed with pull disabled and no network. The new opt-in launcher test selects the images through the workflow registry. Its first run stopped at Docker image inspection because the image omitted `Config.Volumes`. The replacement template handles an omitted volume field and still reports nonempty volume maps for rejection.
- The corrected probe reaches Docker 29.5.2. The native run stops at runc mounting the descriptor-backed state directory. A separate synthetic matrix reproduced the failure with either recursive setting, while ordinary path controls succeeded with both settings. The approved object still needs a verified mount handoff to the engine. Evidence: `target/IMPL-06/phase6-regression-audit/d22-real-oci-fixture-6188da9/fixed-native.log` and `target/IMPL-06/phase6-regression-audit/d22-native-mount-design-6188da9/native-mount-matrix.log`.
- A temporary engine-visible Linux stage proved the descriptor handoff on Docker 29.5.2. A detached nonrecursive clone of the admitted directory survived original-path replacement, exposed the original directory, excluded a nested mount, and rejected writes under read-only policy. A separate probe transferred the admitted descriptor from an unprivileged process and verified that an authorized guest write reached only the original object. Both probes removed their temporary mounts. The privileged staging prototype is diagnostic. Production peer authorization, mount ownership and settlement, supported source types, and restart reconciliation remain open. Evidence: `target/IMPL-06/phase6-regression-audit/d22-native-mount-design-6188da9/broker-feasibility.log` and `broker-passed-fd-feasibility.log`.
- A third staging probe completed a guest-to-host synthetic exchange through one admitted Unix socket. The RootFS had no network attachment, and the socket, mount, and stage were removed afterward. This demonstrates the native Docker mount primitive for an exact socket and does not establish production PluginIpc authority. Evidence: `target/IMPL-06/phase6-regression-audit/d22-native-mount-design-6188da9/broker-socket-feasibility.log`.

### D22 adapter binding and Linux mount admission

- The native adapter can bind a trusted effective node payload to the local registry and approved inventory for a container node or a container-backed command. Both explicit default wire forms inherit the outer network ceiling when the nested field is omitted. Explicit denial can narrow that ceiling. The binding preserves trusted termination and rejects unsupported launcher-owned controls or authority conflicts before creating the guest command. Six focused tests and strict locked offline adapter Clippy passed. The GraphQL service still needs to construct this adapter per eligible node.
- Linux OCI preparation pins the originally admitted state directory before creating HOME and TMP. Revalidation preserves earlier paths, rights, and object identities, and the OCI name ticket is allocated through the pinned directory. The native ARM64 sandbox library run passed 46 tests with two opt-in tests skipped. Engine-visible mount staging and end-to-end dispatch remain open. Evidence: `target/IMPL-06/phase6-regression-audit/d22-real-oci-fixture-6188da9/initial-authority-native.log`.

### D22 engine-visible staging implementation

The Linux launcher needs an engine-visible source whose identity remains tied to the checked descriptor. The native Docker diagnostics above establish the kernel and engine handoff. They use disposable staging and do not establish the authorization or recovery contract.

| Work item | Depends on | Completion evidence |
|---|---|---|
| Detached stage primitive | Linux kernel qualification | Clone a checked directory descriptor into a private, nonrecursive mount beneath a helper-owned root. Preserve source restrictions, enforce requested read-only access, and verify attachment and retirement by identity. Native tests exercise pathname replacement, child mounts, writes, and bounded cleanup. |
| Helper authorization and durable leases | Detached stage primitive | A root-owned helper accepts only registered source slots and exact descriptors from the authenticated service principal. Bound requests and active leases. A durable lease tracks every mount and remains charged on ambiguous cleanup. |
| Trusted OCI launch and settlement | Helper authorization and durable leases | The engine receives only helper-owned stage paths. Use the approved local image, caller-equivalent non-root identity, and existing isolation controls. Fence incomplete starts, confirm exact container removal, and retire the corresponding stages. Test restart reconciliation. |
| Service-to-engine acceptance | Trusted OCI launch and D22 service composition | Authenticated execution observes default A, changed default B, and concrete A using preloaded synthetic images. Missing selections and unavailable engines produce no host fallback. Verify cleanup on success, cancellation, and timeout. Qualify Docker, Podman, and the macOS runtime on their supported host paths. |

The first supported Linux topology must demonstrate the helper and engine share visibility of the protected staging root. Register exact authorized source slots instead of using the request path as authority. A missing helper or unqualified source stays fail-closed. The privileged helper must neither build images nor run workload commands.

- Implemented and ran the Rust read-only stage primitive with the locked ARM64 build. The isolated Linux test under a protected private mount confirmed pathname replacement did not alter the admitted source, nested mounts were excluded, writes were denied, and explicit retirement removed the stage. The writable mount path, authenticated broker lease, and engine wiring are still pending. An uncertain rollback preserves the stage and needs a durable recovery record before broker integration. Evidence: `target/IMPL-06/phase6-regression-audit/d22-detached-legacy-stage-906ff13/native-stage-trusted-root.log`.

### Pinned PublicWeb stage retirement

- Linux stage creation uses the originally admitted parent directory. Normal and interrupted browser cleanup require exit of the pinned namespace init. Interrupted cleanup also requires verified launcher shutdown. The blocking retirement task retains the directory descriptor and traversal is bounded and refuses mount crossings. macOS cleanup checks ownership and removes only known empty runtime directories and the staged script. Unverified contents or process exit preserve the stage.
- The locked ARM64 guest run passed real synthetic Chromium rendering and direct bridge cancellation with descendant and stage cleanup assertions. The relocated native read-only mount test passed in the same isolated guest. All 28 architecture checks passed. Reader-entry cancellation and expiry, dropped-future cleanup, and a durable bounded owner remain open. Evidence: `target/IMPL-06/phase6-regression-audit/publicweb-consume-witness-906ff13/final-native-cleanup.log` and `final-mount-stage-native.log`.

### D22 GraphQL native routing

- The GraphQL execution factory decorator can bind direct native container and container-backed command nodes from prepared payloads. Unsupported requests and conflicting routes fail closed, and unrelated nodes retain the original monitored driver. The authorized GraphQL/SQLite fixture exercises four registered-default wire forms, missing registry, missing authorization, and ordinary monitored output. The native target fails closed on the unsupported runtime without spawning a subprocess or invoking fallback. Four scoped route tests, one authenticated integration test, strict Clippy, and the 28 architecture checks passed. This does not establish successful engine execution, HTTP authentication, or a single admitted target snapshot across watchdog replacement. Registry-backed native dispatch and final app composition remain open.

- The locked ARM64 Linux guest passed all four real Chromium regressions. The two new cases call the public reader, prove that a live sandboxed Chromium reached a held synthetic script, then exercise cancellation and deadline expiry separately. They assert the exact reader error, absence of the original process identities, and removal of the stage. External future drop and durable orphan ownership remain open. Evidence: `target/IMPL-06/phase6-regression-audit/publicweb-reader-real-entry-2fbcc4e/reader-entry-linux.log`.

### PublicWeb durable stage admission (2026-12-01)

- Browser stages now share an eight-slot fail-stop admission pool under the trusted application root, separate from the stage parent. A slot is armed before stage creation or browser probing; exact stage retirement after an existing verified no-start or shutdown path clears it. Dropped or uncertain work retains a durable charge on reopen. Setup and retirement blocking jobs retain their lease and are bounded by the caller's wait; they may finish after that wait expires.
- The stage creation API distinguishes a failure before attempting directory creation from an uncertain outcome. Successful identity-checked retirement and parent sync can also establish absence. The tests acquire all eight slots after a known no-start, and exactly seven after an injected uncertain result. The macOS scoped runs passed 10 PublicWeb, 4 sandbox, and 12 filesystem tests with strict Clippy. Evidence: `target/stage-boundary-verification/`.
- In a network-denied Linux ARM64 guest, four real Chromium tests passed. The reader tests exercised cancellation and deadline cleanup after reaching a live sandboxed Chromium. Source hashes matched before and after execution. An independent Bubblewrap control also passed. Evidence: `target/IMPL-06/phase6-regression-audit/publicweb-stage-native-44f68ef/`.
- [ ] A prelaunch handoff can still retire the stage synchronously on drop. Active reaping, durable orphan reconciliation, and host power-loss guarantees remain open.

### Chromium-owned redirect interception prototype (2026-12-01)

- An isolated ARM64 Linux Chromium run used a parent-owned DevTools pipe with flattened target attachment before execution. The module redirect matched the exact predecessor request ID, and the browser imported the dependency relative to the final URL. A cross-site iframe's script was intercepted on its own paused target.
- A second run mediated the popup's first request and held a dedicated worker before author execution. A third run followed an allowed cross-origin module chain and stopped a separate chain at the intermediate CORS denial, before its third request.
- The Lean model proves that a consumed redirect uses the matching target, predecessor and URL, returns its pinned peer, and cannot be consumed again. `mise run formal:verify` passed all 162 jobs.
- The probes use synthetic in-process responses in a network-denied guest. Production integration still needs the Rust mediator, shared budget, bounded command and event handling, confinement and lifecycle verification, and coverage of other target classes. Evidence is in `target/IMPL-06/phase6-regression-audit/publicweb-owned-cdp-{pipe,popup-worker,cors}-f8e02d6/`.

### Chromium-owned production bridge (2026-12-01)

- The confined bridge uses a parent-owned Chromium pipe and includes browser target and request IDs in its guarded route protocol. The mediator checks an exact predecessor, target, frame, canonical URL, method and resource class before consuming a continuation.
- The production Python script passed isolated synthetic redirect, cross-process frame and CORS cases. The confined Rust bridge passed four native ARM64 Linux fixture tests before the descriptor and readiness corrections below. Its fixture serves terminal responses, and separate Rust mediator tests exercise continuation ownership. The corrected bridge cross-compiled, and the native rerun stopped when disk exhaustion caused guest I/O errors. A native Rust redirect case through guarded hops remains open.
- The browser process has no access to the outer protocol's stdin or stdout. Root readiness requires the requested frame and loader. A synthetic pipe fixture delivered an earlier loader event and confirmed extraction still waited for the requested loader.
- Targets outside the tab, page, and iframe classes fail the render before using the host mediator. Browser document metadata, broader target coverage, and successful native macOS Chromium remain open. Evidence is in `target/IMPL-06/phase6-regression-audit/publicweb-owned-{script-product-loader,script-cors-loader,rust-native,rust-native-loader}-c5caa5a/` and `target/IMPL-06/phase6-regression-audit/chromium-loader-and-fds-c5caa5a/`.

### D22 durable reservation to mount staging (2026-12-01)

- Mount staging requires the original locked custody journal and the exact retained reservation, paired stage root, and admitted source identity. Foreign and nonregular records fail admission before reads. A partial failure surfaces cleanup handles without engine paths.
- The new stale lease, replaced journal, foreign record, and partial staging regressions cross-compiled on ARM64 Linux. Strict package Clippy and scoped formatting passed. The native guest still returns I/O errors. Engine launch and settlement still need to keep custody across path use and exact container removal.
