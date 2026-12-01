# Phase 6 Sandbox and PublicWeb Implementation Plan

**Status**: In Progress — browser prelaunch, active reaping and power-loss guarantees need evidence and owner disposition.
**Design Reference**: `design-docs/specs/design-server-cli-bots-ask.md` §§3, 9, 11, 12 C1; `design-docs/specs/decisions.md` D1–D24
**Created / Last Updated**: 2026-11-28 / 2026-12-01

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
pub enum PluginTier { Read, Write, Admin }
pub struct SandboxPluginBinaryPolicy {
    pub allowed_executables: Option<Vec<String>>,
    pub denied_executables: Vec<String>,
    pub max_tier: Option<PluginTier>,
}
pub struct SandboxPolicy {
    pub backend: SandboxBackend, pub ipc: SandboxIpcProfile, pub network: NetworkPolicy,
    pub working_dir: PathBuf, pub read_paths: Vec<PathBuf>, pub write_paths: Vec<PathBuf>,
    pub credential_paths: Vec<PathBuf>, pub environment: HashMap<String, String>,
    pub plugin_binary_policy: SandboxPluginBinaryPolicy,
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

D24 (Binary-Level Plugin Execution Policy Inside Sandboxes): merge host/environment `[sandbox.plugins]` (`~/.noko/config.toml`) with workflow/node `sandbox.plugins` monotonically (`env_policy ∩ node_policy`; `denied_executables` always wins; `max_tier = "read"` forbids all write/admin binaries; node policy can never widen env policy). Enforce physically at the OS/mount boundary: (1) Bubblewrap and OCI containers NEVER mount host plugin directories (`~/.noko/plugins/installed/`, `.noko/plugins/`, host `noko-*` bin dirs); instead mount a synthesized `0555` read-only plugin bin projection containing ONLY `O_NOFOLLOW`-resolved allowed binaries (e.g., `noko-x-reader`), so denied binaries (`noko-x-writer`) do not exist (`ENOENT`), and mount writable directories `noexec` where supported; (2) macOS Seatbelt emits `(deny process-exec (subpath "<plugins_root>"))`, `(deny file-read* (subpath "<plugins_root>"))`, `(deny process-exec (regex #"/noko-[^/]+$"))`, and explicit `(deny process-exec (literal ...))` for forbidden host binaries before `(allow process-exec (literal ...))` ONLY for permitted canonical plugin binaries, plus `(deny process-exec (subpath "<state_dir>"))` so `execve` of `noko-x-writer` fails with `EPERM`; (3) unconditionally disable on-demand `auto_install` inside sandboxes and reject sandbox mounts overlapping forbidden plugin binaries.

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
| Plugin binary confinement (D24) | `env_policy ∩ node_policy` monotonic merge (node cannot widen env); `denied_executables` wins over allowlist; `max_tier = "read"` blocks `noko-x-writer` while allowing `noko-x-reader`; real backend tests proving direct `execve` of `noko-x-writer` fails with `EPERM` (Seatbelt) / `ENOENT` (bwrap/OCI), writable-dir copy+exec blocked (`noexec`/Seatbelt), and `auto_install` disabled inside sandbox |
| Admission/worker | concurrent process weight/capacity, deadline and independent locks; projection modes/cleanup; v4/v2 framing, 64 MiB boundary, refusal 112 |
| Address/DNS | every CIDR boundary, .9/.10 exceptions, mapped IPv6, blocked IPv6, numeric spelling rejection; empty/mixed/129 answers, cancellation and rebind/peer mismatch |
| HTTP/parser | port/SNI/cert, proxy and ambient auth absent, per-hop redirects/pattern, CRLF, timeouts/caps, 200/304, DOCTYPE and external/internal DTD, oversized XML/HTML |
| Browser | every navigation/subresource/hop mediated, direct egress denied, GET/HEAD only, cookies, sockets, service workers/WebRTC/WebTransport blocked, budgets, fallback failure closed |
| Discovery | fixed origin, token validation/redaction, no redirects, both size limits |

Do not use a pre-resolution-only IP check, an ambient browser network path, or a path prefix check that overlooks physical aliases. Test real supported backend behavior in addition to generated policy text.

## Verification and Lean traceability

After downstream implementation run `CARGO_TERM_QUIET=true cargo test -p noko-sandbox -p noko-publicweb`, `CARGO_TERM_QUIET=true cargo clippy -p noko-sandbox -p noko-publicweb --all-targets -- -D warnings`, and `CARGO_TERM_QUIET=true cargo fmt --all -- --check`; use project nextest settings when applicable. Trace fail-closed sandbox selection, path and PluginIpc authority to `formal/NokoSpec/Services/ServerAuthSandbox.lean`; trace IP classifier, DNS and peer checks, redirect/mediated-browser safety to `formal/NokoSpec/Services/PublicWebPolicy.lean`. Compare boundary fixtures across Rust and Lean; proofs do not substitute for OS integration tests.

## Completion criteria

- [ ] P1–P6 implemented and test matrix passes on supported platforms. Disposition: Linux parity and native engine evidence passed in `target/IMPL-06/p6-closeout/P6C-09d/EVIDENCE-MANIFEST.md`; P6C-12b workspace gate passed, and production Apple admission is deferred to IMPL-07 (P6C-D1).
- [ ] Sandbox and HTTP/browser policy satisfy design §§3.1–3.2 and C1. Disposition: browser prelaunch and power-loss guarantees remain open below; production Apple admission is deferred to IMPL-07 (P6C-D1).
- [ ] Verification commands pass and proof-to-test trace reviewed. Disposition: P6C-12b gate passed; proof-to-test trace review remains IMPL-09.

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
- [ ] Independent integrity, adversarial and integration review deferred to IMPL-09. Evidence and source digests: `target/IMPL-06/publicweb-chromium-local-ipc/evidence/P6-P5-CHROMIUM-LOCAL-IPC/`.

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
- [ ] Browser prelaunch handoff, active reaping and power-loss guarantees remain open; obtain specific evidence and owner disposition. D22 broker orphan-stage recovery is separately evidenced below.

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

### Browser projection review fixes (2026-12-01)

- Corrected same-document readiness and child iframe detach handling, rendered content and link selection, base URL resolution, and the confined bridge aggregate link bound. Network-denied synthetic Chromium and protocol regressions passed eight tests; scoped locked offline Rust tests passed 102 and strict Clippy passed. Evidence: `target/browser-fix-python.log` and `target/IMPL-06/browser-projection-review-fix-verification/`.
- Added a production confined rich projection fixture and routed the Linux cancellation fixture through rich projection. The fixture compiled on macOS but remained ignored; production rendering and cancellation must be rerun in a supported confined Linux environment with the required runtime.

### Native Linux fixture rerun (2026-12-01)

- The existing Colima Docker socket answered `linux/arm64` and listed both cached synthetic D22 images. A network-disabled launch with pulls disabled failed before the image entrypoint. The daemon returned an I/O error creating its temporary mount directory, and guest SSH also returned a Bash I/O error. The live D22 test still requires a healthy native Linux runtime.
- The separate, existing Podman machine was also tried as a Linux verification path. Startup exited 125 after `krunkit` exited 2, before a Linux guest was available (`target/p6-podman-machine-native-check.log`).
- On macOS, the complete locked offline `noko-sandbox` suite passed all 75 selected tests across eight binaries. Linux-specific cases are gated out on this host. Evidence is `target/p6-sandbox-current-nextest.log`.

### Session: 2026-12-01 — D22 selection contract recheck

- All seven registry tests, four selected workflow container tests, and ten server catalog HTTP tests passed on the current Phase 6 worktree. The strict `ContainerSelection.lean` check passed. Concrete selections ignore environment defaults, registered defaults resolve per environment, and incomplete or unavailable selections fail without falling back to the host. See `target/p6-d22-acceptance-current/`. This verifies selection and admission. Linux broker execution and native runtime qualification remain separate.

The macOS execution requirement remains open. The installed Apple Container 1.6.1 `create` command does not expose a local-only pull policy. A locally inspected image reference can still trigger a registry lookup when creation resolves the reference again. Qualify an execution path that can enforce cached image identity and no pull at launch, bind allowed mounts, and verify cancellation and removal. The current runtime gate rejects the selected target before launch. [Apple Container command reference](https://github.com/apple/container/blob/main/docs/command-reference.md) [Apple Container local image resolution issue](https://github.com/apple/container/issues/1962)

### Session: 2026-12-01 — isolated ARM64 Linux execution

- Booted a fresh Debian 13 ARM64 guest under an isolated Lima/QEMU profile without shared host mounts. Transferred the locked ARM64 test executables and executed them inside private mount and network namespaces. The initial sandbox library run passed 91 tests and failed 12, with two ignored. The failures covered helper protocol validation, custody, and fixture assumptions. A separate unprivileged run exposed additional setup requirements. See `target/p6-isolated-linux-runtime/sandbox-native*.log`.
- The confined Chromium integration binary executed all five explicit fixtures and returned `Unavailable` before rendering. A second run used a private root-owned synthetic DNS directory with the same result. See `target/p6-isolated-linux-runtime/browser-native*.log`. The current source still requires a successful native rerun.

- The native ARM64 rerun after helper and fixture corrections passed 105 sandbox tests, failed one custody test, and left two explicit native probes ignored. The remaining test fails while settling exact container absence after a lost reply. See `target/d20-d22-native-linux-regressions/sandbox-native-final.log`.

- The same locked Chromium test binary passed all five native cases in the Debian 13 ARM64 guest after provisioning checksum-verified Bubblewrap 0.13.1 and guest fonts. The run exercised redirected rendering and projection, cancellation, and deadline cleanup. Both native Bubblewrap probes passed independently. The browser process ran without a host mount inside private network and mount namespaces. See `target/p6-isolated-linux-runtime/browser-native-with-fonts.log` and `sandbox-native-ignored-probes.log` in the same directory. macOS Chromium remains open. [Bubblewrap 0.13.1 release](https://github.com/containers/bubblewrap/releases/tag/v0.13.1)

- The final custody rerun passed all 106 enabled sandbox library tests on native ARM64 Linux. Both ignored Bubblewrap probes passed separately using the same SHA-256-identified executable. See `target/d20-d22-final-custody-regression/coordinator-native-final.log` and `coordinator-native-ignored-probes.log`. The separate trusted host provisioning and real Docker/Podman qualification gates remain open.

- The current ARM64 integration test for detached mount staging passed in a private mount and network namespace. It verifies source replacement, nested-mount exclusion, read-only and writable staging, write attribution, and retirement. Docker 26.1.5 and Podman 5.4.2 separately ran the same locally generated synthetic image as a non-root user with pulls and networking disabled, and the engines listed no remaining containers. These engine preflights establish runtime availability. The Noko service-to-engine path still requires its own acceptance. See `target/p6-isolated-linux-runtime/mount-stage-native.log` and `engine-runtime-preflight-retry.log`.
- The macOS review confirmed a second image-resolution boundary at Apple Container's init image. The API accepts a reference and can pull it on a local miss. A descriptor-pinned workload alone therefore leaves the required no-pull guarantee unproven. For Chromium, a trusted Linux guest remains a candidate that can retain Chromium's sandbox and mediate browser requests over stdio. Neither macOS route has been executed. See `target/IMPL-06/phase6-regression-audit/p6-macos-runtime-feasibility-opus-42106ec/`. [Apple Container command reference](https://github.com/apple/container/blob/main/docs/command-reference.md) [Local image resolution issue](https://github.com/apple/container/issues/1962)

- The Docker and Podman preflight also checked each real engine's Unix-socket `/version` response. Docker reported API 1.45, Podman reported 1.41, and both advertised minimum 1.24 with distinct component identities. Both therefore cover the broker's required API 1.41. See `target/p6-isolated-linux-runtime/engine-runtime-api-preflight.log`.

### 2026-12-01 — real Linux engine framing evidence

- The ARM64 registered-principal broker fixture reached authenticated Docker 26.1.5 and Podman 5.4.2 create and exact-ID inspect. The fixture supplies owner-controlled socket access and a synthetic local image in a network-isolated guest. Its initial mount rejection was fixed by creating the normal isolated home and temp directories before validation.
- Both engines emit chunked HTTP 200 for exact-ID inspect and omit framing headers on empty HTTP 204 for deletion. The broker codec rejected both forms. Raw header evidence is in `target/d20-d22-engine-acceptance-fixture/{docker,podman}-http-framing.log`. The real-engine test remains open pending the framing adjustment and rerun through confirmed shutdown and stage retirement.

- With the bounded codec patch, both ARM64 engine runs recorded the exact container's removal, observed absence, and released stage lease. The workload still did not start. Captured inspection from both engines identified effective-state response differences: Docker omits `ReadOnly:false` in the requested bind list, and Podman reports several fields in a different form. Both engines also return a headerless empty 204 for exact-ID start. Evidence is in `target/d20-d22-engine-acceptance-fixture/{docker,podman}-{effective-inspect,http-start-framing}.log`. The next pass must demonstrate successful execution without loosening effective-state checks.

- The scoped Docker inspect normalization and exact-ID start framing changes allowed the ARM64 broker acceptance fixture to pass on Docker. The assertion covers actual workload output, confirmed stop, exact container absence, and stage retirement. Evidence is in `target/d20-d22-engine-acceptance-fixture/post-effective-coordinator.log`. Podman still refuses the non-equivalent inspect shape before start.
- The native sandbox library ran 107 tests successfully with two opt-in probes ignored after the HTTP framing change. The disposable namespace provided the protected working and temporary paths, trusted Bubblewrap, and a local resolver fixture. Evidence is `target/d22-http-framing-check/coordinator-native-sandbox-protected-cwd.log`.
- Both engines separately passed the isolated two-image preflight with distinct pinned SHA-256 IDs and expected output for the two upcoming server-level selection cases. The complete server-surface acceptance uses those images and remains open.

- After the Docker inspect and start adjustments, the native ARM64 sandbox library passed all 108 enabled tests with two opt-in probes ignored. Evidence is `target/d22-http-framing-check/post-effective-native-sandbox.log`.
- The isolated Podman native inspect endpoint still reported no effective or bounding capability witness and reported `StdinOnce=false` after OCI initialization. This probe does not qualify Podman for the Docker inspection contract. Evidence is `target/d20-d22-engine-acceptance-fixture/podman-initialized-inspect.log`.
- The real server catalog fixture cross-compiled and reached trusted grant binding in the isolated guest. Binding failed before Docker execution. Evidence is `target/d20-d22-real-service-engine/coordinator-server-docker-first.log`. The native fixture still needs a passing run for default A, default B and concrete A.

- The isolated Docker server-to-engine fixture now passes through real authenticated GraphQL, the catalog, the owned grant and the native broker. It verified default image A, a changed default selecting B, and explicit pinned A while B remained the default. It also verified failure on missing selection or unavailable engine without running a host process or alternate executor. The test and guest harness check staged mount and engine cleanup. See `target/d20-d22-real-service-engine/coordinator-server-docker.log`. Server-path cancellation and timeout, Podman, and macOS remain open.

- The isolated Podman 5.4.2 probe passed separate stdin and stdout attach upgrades, delivered a finite synthetic payload, and observed EOF after write-half-close. The initialized native OCI bundle was present under its configured private store and reported non-root uid/gid, empty capabilities, no-new-privileges, read-only root and explicit namespaces. This is diagnostic evidence, not authority currently consumed by Noko. See `target/d20-d22-engine-acceptance-fixture/podman-stdio-probe.log` and `podman-oci-witness.log` in the same directory. A trusted host binding for that initialized bundle and the durable lifecycle contract are under review.

### 2026-12-01 — interruption proof remains open

- The real Docker interruption reached the active container, but cancellation returned an unverified broker report before the cleanup worker could report exact removal. The local stop consequently failed; see `target/d20-d22-real-service-engine/coordinator-server-docker-real_catalog_server_engine_interruption.log`.
- Propagated the configured teardown budget to the broker and bounded its wait for the cleanup worker after cancellation or deadline. A timeout remains unverified and fences the lifecycle lease while the worker retains recovery ownership. Host runner and adapter tests, formatting, and server test compilation passed; logs are under `target/p6-interruption-host-verification/`.
- This is partial: the macOS host cannot execute the Linux-only broker tests. Historical checkpoint: subsequent current-tree real Docker and Podman selection and interruption passed in P6C-09d manifest step 5 (`target/IMPL-06/p6-closeout/P6C-09d/EVIDENCE-MANIFEST.md`). Main design reconciliation remains separately required.

- The real Docker server interruption fixture passed on the same ARM64 binary that exercises normal selection. The broker now waits within the authenticated attempt's teardown budget for its worker to report cleanup. The test covered local-owner cancellation and the 60-second deadline and checked durable exact container absence and stage retirement. Evidence is `target/d20-d22-real-service-engine/coordinator-server-docker-real_catalog_server_engine_interruption.log`. Podman and macOS qualification remain open.

### 2026-12-01 — Podman initialization and macOS runtime boundaries

- The isolated Podman native API returned an empty headerless HTTP 204 for initialization. Exact-ID native inspection confirmed an initialized container with `Running=false`. After compatibility deletion, exact-ID lookups through both namespaces returned 404. This verifies the engine sequence that the broker must guard with durable init intent and a verified OCI bundle. See `target/d20-d22-engine-acceptance-fixture/podman-native-init-protocol.log`.
- The complete host runner and adapter suite passed 246 tests with one skipped after propagation of the cancellation cleanup budget. See `target/p6-interruption-host-verification/coordinator-full-runner-adapter.log`.
- Apple Containerization exposes a lower-level candidate with explicit local init and workload filesystem mounts. Its reference-based creation path enables image pulls. The mount-based path still requires a host-provisioned launcher to authenticate the local inputs and prove effective policy, shutdown and retirement. The installed Apple Container CLI remains fail-closed. [Apple Containerization source](https://github.com/apple/containerization/blob/main/Sources/Containerization/ContainerManager.swift)

- The native Podman authority regression now passes against the real isolated daemon and initialized bundle. The host pins the engine and API versions, separately checks the runtime banner and OCI spec version from the actual multiline report, and reads the exact initialized bundle from the protected store. The fixture rejected pre-init state, a mismatched bundle path, wrong runtime or spec versions, and duplicate spec declarations. Evidence is `target/d20-d22-engine-acceptance-fixture/authority-native-acceptance.log`.
- The captured OCI 1.2.0 bundle includes engine-managed mounts and additional process and Linux policy fields. Effective-policy verification against that full shape, durable init records and broker integration are still required before Podman can launch. The Podman fixture and journal lanes remain independent.

### 2026-12-01 — Podman durable init and scoped framing

- The journal now records exact-ID init intent before submission, binds the initialized OCI digest to the attempt and engine generation, and requires a fresh digest for one-shot start. Reopening a journal with interrupted init retains custody and prevents replay. The Linux custody suite passed 23 tests.
- The engine codec accepts the observed chunked response for native Podman info and exact-ID inspect, and empty headerless 204 for exact-ID native init. Invalid methods, paths and framing remain rejected. The updated native ARM64 sandbox library passed 112 tests with two opt-in probes ignored. See `target/d22-podman-init-verification/coordinator-linux-sandbox.log`.
- The isolated guest rejected a missing image ID with HTTP 404 and kept the container inventory empty. The Podman 5.4.2 compatibility create handler performs a local lookup before creating. See `target/d20-d22-engine-acceptance-fixture/podman-pinned-missing-image.log`. [Podman 5.4.2 create handler](https://github.com/containers/podman/blob/v5.4.2/pkg/api/handlers/compat/containers_create.go#L64-L87)
- The production lifecycle wiring and effective OCI verifier are still in progress. The next acceptance run must prove the initialized witness is consumed before launch and that the exact engine and storage absence checks precede stage release on shutdown.

### 2026-12-01 — effective Podman OCI and storage witnesses

- The native effective-policy test accepted the exact initialized Podman bundle against the admitted synthetic workload and rejected an added capability. It obtained the root filesystem independently from the authenticated engine's exact-ID mounted lookup. Evidence is `target/podman-oci-verification/coordinator-live-policy.log`.
- Native image inspection returned the exact local image ID with no image-defined PATH for the synthetic imported image. After deletion, both inspect namespaces reported absence, the mounted mapping disappeared, and the observed rootfs, bundle and runtime-state paths no longer existed. Evidence is `target/d20-d22-engine-acceptance-fixture/podman-image-rootfs-absence.log`. [Podman mounted-container API](https://github.com/containers/podman/blob/v5.4.2/pkg/api/server/register_containers.go#L824-L841)
- The adapter and server fixtures were updated to bind the protected Podman graph and run roots. At this checkpoint the broker stopped before create pending lifecycle integration.

### Session: 2026-12-01 — Podman production selection and interruption

- Native Podman 5.4.2 passed the real adapter and server selection fixtures in an isolated ARM64 guest. The image verifier accepts the native empty config object while preserving the exact image ID and environment checks. The same adapter binary passed on Docker.
- Podman compatibility removal used its default ten-second stop delay, exceeding the fixture's one-second teardown budget. Exact native forced removal uses a zero-second grace period, then verifies both container lookup routes, the mounted inventory, and storage absence. The real server fixture passed local cancellation and the 60-second execution deadline, including matching absence and release records. See `target/d20-d22-real-service-engine/coordinator-server-podman-real_catalog_server_engine_interruption.log`.
- At this checkpoint reopened Podman removal still needed a durable cleanup witness.

### Session: 2026-12-01 — Podman journal reopen

- The journal records the initialized OCI digest and the exact VFS cleanup identities together. The native adapter fixture passed reopening before removal of an initialized container, replay after confirmed removal, rejection of residual VFS storage, and retention of a still-mounted stage. See `target/d20-d22-engine-acceptance-fixture/coordinator-podman-reopen-before-remove.log` and `coordinator-podman-current.log`.
- Linux Docker passed the real cancellation and deadline fixture again after the forced-removal change.
- Podman clears the mounted inventory when the workload exits. Reopened removal now checks both exact exited inspections, the three persisted storage identities, and the protected OCI digest and rootfs path. The native regression rejected changed OCI bytes and recovered after restoring the original bytes. See `target/d20-d22-engine-acceptance-fixture/coordinator-podman-reopen_after_exit.log`.
- The Lean model covers mounted and exited root proof, digest mismatch, and residual storage blocking absence. The full strict build passed 170 jobs. Reopened recovery before witness publication and retirement of orphaned stages remain open.

### Session: 2026-12-01 — Podman storage before initialization

- The native Podman 5.4.2 fixture verified exact pre-init storage ownership from both inspections and the protected VFS index. Podman omits the OCI locator until initialization. The fixture rejected a conflicting running state. The three storage identities survived initialization, and both the mounted inventory and the resulting OCI bundle pointed at the same VFS layer. See `target/d20-d22-engine-acceptance-fixture/coordinator-podman-created-storage-native.log` and `coordinator-podman-created-init-transition.log`.
- The corresponding Linux sandbox suite passed 120 enabled tests. The initialized OCI fixture passed separately on the same binary.
- The broker journals pre-init storage identities before sending init. The real Podman adapter fixture observed the same exact IDs and paths in the pre-init record and the initialized witness. Initialized and exited recovery and Docker also passed.
- The installed macOS Apple Container CLI and API server have valid ad hoc signatures without a team identifier. A provisioned launcher must be bound to a trusted local artifact and exact binary identity. This check does not establish local-only launch. See `target/p6-merge-preflight/current-checks/apple-launcher-signing.log`.
- Apple Container 1.7.1 still fetches the init image by reference on the server side before handling the workload filesystem override. Its image resolver can pull on a local miss. The release therefore leaves the local-only launch gate open. [Server create and init resolution](https://github.com/apple/container/blob/1.7.1/Sources/Services/ContainerAPIService/Server/Containers/ContainersService.swift#L284-L306) [Image fetch implementation](https://github.com/apple/container/blob/1.7.1/Sources/Services/ContainerAPIService/Client/ClientImage.swift)

### Session: 2026-12-01 — Recovery using pre-init storage identities

- The broker compares the pre-init and initialized storage identities before recording the initialized witness and before start. A mismatched VFS layer is rejected in the custody fixture.
- Native Podman passed reopened removal of a created container before init, and removal when init completed before the initialized witness was published. It also rejected residual storage on replay. Exact engine absence did not release the lease for a live stage. See `target/d20-d22-engine-acceptance-fixture/coordinator-podman-created-storage-native.log` and `coordinator-podman-reopen_after_interrupted_init.log`.
- The full Lean build passed 170 jobs. The model rejects pre-init recovery after start and requires the init-submission record for an initialized container. Recovery when create has no recorded container ID and retirement of orphaned stages remain open.

### Session: 2026-12-01 — Lost create recovery and orphan stage identity

- Native Podman 5.4.2 recovered a lost create reply with no recorded ID and resumed after the ID record was written but the pre-init cleanup record was absent. Both fixtures replayed removal without publishing an init, start or stage release record. The broker accepts bounded chunked HTTP responses for exact generated-name inspection. The Linux sandbox suite passed 125 enabled tests and the architecture suite passed 28. See `target/d20-d22-engine-acceptance-fixture/coordinator-real_podman_lost_create_recovers_exact_container.log` and `coordinator-real_podman_lost_create_resumes_before_cold_receipt.log`.
- Lean verifies that a different candidate cannot replace an already recorded ID. The full build passed 170 jobs.
- On the isolated Linux 6.12.111 guest, the detached stage's unique mount ID survived attachment and remained visible after the attaching process exited. Non-lazy unmount restored the original placeholder identity. The restart design uses evidence captured before attachment. Durable stage publication and retirement are still open. See `target/d22-orphan-stage-proof/native-detached-identity-after-reopen.log` and `memo.md`.

### Session: 2026-12-01 — Durable Linux stage retirement

- The broker persists boot, mount namespace, pinned root, placeholder and detached identities before attachment. The native registered-principal fixture confirmed that the protected receipt matches the inode and unique mount ID of the attached stage. See `target/d22-orphan-stage-proof/coordinator-stage-receipt-native.log`.
- After reopening the journal in the original mount namespace, recovery requires a durable matching engine-absence record before unmounting the exact stage. The real Podman initialized, interrupted-init and exited fixtures rejected an early request and a foreign boot identity, retired the verified stage, and replayed release. The same binary passed the Docker fixture. See `target/d20-d22-engine-acceptance-fixture/coordinator-orphan-stage-reopen_after_interrupted_init.log`.
- The native sandbox suite passed 136 enabled tests, the architecture suite passed 28, and the full Lean build passed 170 jobs. Reopening with a different boot or namespace keeps any surviving stage charged.
- The installed Apple runtime helper exposes a separate XPC service and reads local filesystem artifacts from its runtime bundle. Qualification needs trusted provisioning of both filesystem artifacts and a real launch and shutdown trace. [Apple runtime startup](https://github.com/apple/container/blob/1.6.1/Sources/Plugins/RuntimeLinux/RuntimeLinuxHelper%2BStart.swift#L38-L82) [Apple runtime bundle loading](https://github.com/apple/container/blob/1.6.1/Sources/Services/RuntimeLinux/Server/RuntimeService.swift#L1584-L1598)

### Session: 2026-12-01 — macOS boot from verified local artifacts

- A scratch harness booted a Linux VM on macOS from a locally copied ARM64 kernel and a synthetic initramfs after SHA-256 verification. The VM had no network device, shared directory or attached disk. A non-root guest exchanged a serial fixture message with the host and powered off. A second run confirmed that the host could force-stop the VM while the live guest waited for input. See `target/p6-macos-pinned-vm/host-run.log` and `host-cancel.log`. [Apple Linux boot loader](https://developer.apple.com/documentation/virtualization/vzlinuxbootloader) [Apple serial device](https://developer.apple.com/documentation/virtualization/vzvirtioconsoledeviceserialportconfiguration)
- This validates local boot and VM shutdown at the framework layer. Production Apple Container workload and mount binding, container lifecycle reconciliation, and Chromium validation from the macOS host remain open.

### Session: 2026-12-01 — macOS workload media and Chromium qualification

- On the macOS host, a separately pinned local ext4 workload ran as UID 65534 in a VM with no network adapter or directory sharing. A guest-root write returned `EROFS`. Graceful shutdown and forced stop both passed, and the input hashes matched afterward. See `target/p6-macos-pinned-vm/ext4-workload/{host-run,host-cancel,post-run-verification}.log`. [Apple read-only disk attachment](https://developer.apple.com/documentation/virtualization/vzdiskimagestoragedeviceattachment)
- Headless Chromium rendered the expected synthetic JavaScript DOM from a read-only workload image on that host, and the VM shut down. The probe used local page data. Integration with Noko's production URL mediator and browser lifecycle remains open. See `target/p6-macos-pinned-vm/chromium-workload/{host-run,guest-console-normal}.log`.
- A scratch service running the installed Apple Container 1.6.1 runtime helper returned an XPC endpoint, reported the expected missing-configuration error on bootstrap and accepted shutdown. Cleanup removed the exact fixture service label. A compatible, verified vminit filesystem and an actual helper-driven workload boot remain open. See `target/p6-macos-apple-runtime-direct/verified-run.log`. [Apple runtime configuration](https://github.com/apple/container/blob/1.6.1/Sources/Services/Runtime/RuntimeClient/RuntimeConfiguration.swift) [Apple runtime routes](https://github.com/apple/container/blob/1.6.1/Sources/Services/Runtime/RuntimeClient/RuntimeRoutes.swift)

### Session: 2026-12-01 — Local vminit provisioning

- Verified the official Containerization 0.53.0 OCI index, ARM64 manifest, config and compressed layer by SHA-256 and declared size. Built a clean local ext4 init filesystem from the two root-owned executables and fixed directory layout. The production-style helper test receives the resulting local path. See `target/p6-macos-apple-runtime-direct/vminit/build-ext4.log` and `initfs.ext4.sha256`. [Apple Container dependency pin](https://github.com/apple/container/blob/1.6.1/Package.resolved) [Containerization 0.53.0](https://github.com/apple/containerization/releases/tag/0.53.0)
- Staged the ARM64 Kata kernel named by this Apple Container release from the existing local cache. The copied SHA-256 matched the cache before and after copying. The upstream archive digest was not checked for this copy. Actual helper bootstrap and workload execution remain in progress. [Apple kernel defaults](https://github.com/apple/container/blob/1.6.1/Sources/ContainerPersistence/ContainerSystemConfig.swift#L167-L174)

### Session: 2026-12-01 — Installed Apple Container helper workload

- Streamed the official Kata 3.32.0 archive, checked its complete SHA-256 against the Apple Container pin, and verified that its ARM64 kernel member matches the staged file and the kernel in the successful runtime bundle. The bundled init filesystem also matches the staged image by SHA-256. See `target/p6-macos-apple-runtime-direct/vminit/kata-vendor-verification.log`.
- The installed Apple Container 1.6.1 helper handled the XPC endpoint, bootstrap, start, wait, and shutdown in a private launchd service using the local Kata kernel and vminit image. The synthetic workload exited 0 as UID 65534 and reported zero Ethernet devices and shared filesystems. Verified that the exact fixture service was absent after cleanup. See `target/p6-macos-apple-runtime-direct/fixture-6DD1724F-CC07-4839-BEC6-482BEA6FA4AA/run.log`.
- The helper needed a writable host-side clone of the workload disk to start. The guest log shows an initial read-write block mount. Production workload write boundaries, artifact admission, cancellation and restart reconciliation, and public-web mediation require separate verification through Noko's launch paths.

### Session: 2026-12-01 — Chromium and interactive stdio through the installed helper

- The installed Apple Container helper started ARM64 headless Chromium as UID 65534 with no configured network or directory shares. Chromium rendered the expected JavaScript DOM from the local synthetic fixture and exited 0. Shutdown succeeded, the private launchd label was absent, and the source Chromium image still matched its SHA-256. This covers direct Chromium execution. The production Playwright bridge and guarded host requests remain open. See `target/p6-macos-apple-runtime-direct/chromium-fixture-30835BB7-5355-4C53-B4AC-32E92FED4E2F/run.log`.
- A separate workload emitted readiness through a transferred stdout descriptor before the host sent a nonce through the transferred stdin descriptor. The expected reply arrived on stdout before wait, and shutdown and launchd cleanup succeeded. The native helper also copied those frames to its bundle log. Browser integration needs private, bounded runtime logs and must keep the existing host mediator in the request path. See `target/p6-macos-apple-runtime-direct/stdio-fixture-5E325C47-774C-4832-A9E9-13B75EA1871C/run.log`. [Apple runtime stdio handling](https://github.com/apple/container/blob/1.6.1/Sources/Services/RuntimeLinux/Server/RuntimeService.swift#L225-L259)
- A live workload waiting for input exited 137 after the helper's kill route, before the host closed guest stdin. Both normal and cancelled workloads produced stdout EOF after wait when the fixture released its host XPC request object. The earlier apparent stdout hold was a descriptor retained by that test harness. Shutdown and launchd label removal also passed. See `target/p6-macos-apple-runtime-direct/cancel-fixture-9C9DA5AC-08B5-4C2B-86EA-19AC737B8A91/run.log` and `target/p6-macos-apple-runtime-direct/final-eof-fixture-DB305A05-5494-4A43-920F-86F236956B8A/run.log`. [Apple runtime stop and kill routes](https://github.com/apple/container/blob/1.6.1/Sources/Services/RuntimeLinux/Server/RuntimeService.swift#L482-L569)

### Session: 2026-12-01 — macOS native runtime admission

- The installed helper fixture demonstrates a local bootstrap, guest execution, and shutdown, but its workload block device was mounted read-write before the session. The effective session write boundary is not established by that trace.
- The production Apple Container entry remains fail-closed and now identifies the missing trusted artifact binding and verified isolation and shutdown. Production execution still requires authenticated helper, init, kernel, and workload identity; no-pull image mapping; verified session write boundaries and admitted mounts; resource ceilings; and owned cancellation and shutdown. A focused production-entry negative checks that no process is spawned.
- The current Noko Python browser bridge ran inside the installed Apple Container helper. A local synthetic host driver fulfilled the document and script requests over the transferred descriptors. Chromium executed the script, discarded the supplied Set-Cookie header, and returned the expected text. The helper exited 0 and its launchd label was absent. The staged image passed ext4 checks and the source digest matched after launch. This fixture covers the guest bridge and native transport. The production Rust mediator still needs this runtime wired into its launch lifecycle. See `target/p6-macos-apple-runtime-direct/mediated-browser-run-0CFB8792-25F1-4E20-BC27-44F3F50AC6C5/run.log`.
- A separate native fixture challenged the effective guest root mount. UID 65534 attempted to create a file in a fixture root directory with mode 0777 and received `EROFS`. The guest observed only loopback. The source image digest matched again after launch and the helper label was removed. This verifies the effective guest mount even though the runtime required a writable private disk clone on the host. See `target/p6-macos-apple-runtime-direct/readonly-run-D2A0C659-218B-443E-81D8-A4BEC45BC5CC/run.log` and its `bundle/stdio.log`.
- The installed helper also passed the native VirtioFS permission fixture. UID 65534 read the expected file from the read-only share and received `EROFS` on creation. It wrote the expected bytes through a separate writable share. The host verified both outcomes, the source image digest matched, and shutdown removed the fixture label. Production code still needs to bind share sources to the admitted host objects. See `target/p6-macos-apple-runtime-direct/share-run-1F58D891-862A-4057-83C0-9C0BC3DB26BE/run.log`. [Apple runtime mount conversion](https://github.com/apple/container/blob/1.6.1/Sources/Services/RuntimeLinux/Server/RuntimeService.swift#L1069-L1083)

### Session: 2026-12-01 — Combined macOS baseline

- The locked macOS sandbox library suite passed 51 tests and the locked public-web library suite passed 67. Scoped strict Clippy passed for both crates and all targets. Lean built all 170 jobs. Logs are under `target/p6-macos-runtime-focused/`.
- The production Apple Container route continues to reject unqualified launches. The earlier Riela pass added a regression for that refusal and completed with partial scope. The native fixtures above now establish the guest read-only and share permission behavior. The production entry point still needs trusted artifact binding and lifecycle integration.

### Session: 2026-12-01 — macOS local artifact binding

- Added an owner-provisioned Apple artifact set bound in the host inventory to an exact runner and pinned image ID. It retains no-follow, single-link file descriptors for the workload, init filesystem, kernel and helper; checks ownership and modes; and streams bounded SHA-256 verification when provisioned and at the Apple launch entry. Unprovisioned selections and changed artifact bytes fail closed.
- This is partial. A pinned descriptor does not prevent its owner from changing bytes after verification. The native lifecycle must create and protect immutable execution copies, verify their digest and descriptor identity, and bind them to the helper before registration. The Apple launch entry remains closed until that handoff, policy admission, and lifecycle shutdown and recovery are implemented and verified. No native descriptor handoff is exposed by this slice.
- The macOS sandbox library suite passed 52 tests; scoped formatting and strict all-target Clippy passed. Complete logs are `target/p6-macos-artifact-binding-verification/tests-final.log`, `fmt-final.log`, and `clippy-final.log` (each exited 0).

### Session: 2026-12-01 — Apple artifact selection proof

- The Lean container selection model requires a pinned Apple image, a registry entry for the exact resolved runner and image, and a verified artifact set. It proves each refusal and the positive selection. The model treats host descriptor and byte verification as an input. The full Lean build passed all 170 jobs. See `target/p6-macos-runtime-focused/lean-apple-artifacts.log`.

### Session: 2026-12-01 — Apple attempt custody and lifecycle protocol

- Added independently copied, digest-checked attempt artifacts with descriptor and path identity revalidation and explicit retirement. Dropping an unresolved copy owner leaves its directory for later recovery. The copies do not prevent same-UID mutation or path replacement after validation; they are not yet a protected native handoff.
- Added a transport-independent helper lifecycle protocol with ambiguous registration cleanup, service absence confirmation, cancellation and custody retention. It has no launchd or XPC transport and is not connected to the production entry. Durable recovery of unsettled attempts remains open.
- The production Apple gate remains closed. A native helper launch through the production entry, policy-bound shares, resource limits, output and cancellation integration, and stronger byte custody remain to be implemented and verified.
- The macOS sandbox library suite passed 57 tests; scoped formatting and all-target strict Clippy passed. Complete logs are `target/p6-apple-settlement-tests.log`, `target/p6-apple-settlement-fmt.log`, and `target/p6-apple-settlement-clippy.log` (each exited 0).

### Session: 2026-12-01 — native XPC subprocess qualification

- Independently compiled the new native XPC subprocess source with Clang warnings as errors. The installed Apple Container helper ran the synthetic workload to exit 0, and a second run accepted cancellation while the async wait was pending and returned exit 137. The test exercised separate control and guest-data channels. Both helpers shut down and the exact private launchd labels were absent after cleanup. See `target/p6-macos-apple-runtime-direct/product-xpc-fixture-{EEA6D815-24DC-45F6-95BB-F3B95145DEAA,6C6F9F31-8D8D-46FA-9120-1EC55652E5C7}/run.log`. Rust adapter verification and production admission still remain.

### Session: 2026-12-01 — native subprocess adapter

- Added a macOS SDK-built XPC bridge and a safe Rust subprocess transport implementing the lifecycle interface. Control and guest descriptors are separate, control frames and operation times are bounded, and wait polling allows cancellation. The production admission gate remains closed.
- Native compilation and local protocol checks passed (exit 0) in `target/p6-native-verification/{compile,protocol,wait-state}.log`. Focused lifecycle tests passed (7 passed, 1 ignored), formatting passed, and strict all-target Clippy passed (each exit 0); complete logs are `target/p6-subprocess-verification/{apple-tests-final2,fmt-final2,clippy-final2}.log`.
- The installed runtime was observed writing guest frames to its bundle log; preventing that payload logging remains unresolved. Service-label ownership across a concurrent registration race and production artifact handoff also remain open. The later Rust native helper test below exercises the installed helper.

### Session: 2026-12-01 — Rust native helper transport

- Added an opt-in integration test that runs the installed helper through the Rust transport and lifecycle. The first run exposed a launchctl diagnostic format difference: the exact missing-service line follows a preliminary diagnostic on this host. The transport now accepts only a missing-service line naming the queried label on an exact service query. The retry passed normal exit, cancellation, settlement, and service absence. See `target/p6-macos-runtime-focused/apple-rust-transport-native-retry.log`.
- Production admission and browser integration remain open. The native test owns only disposable per-attempt service registrations and uses synthetic workloads.
- Before production use, resolve the launchd label ownership race in `AppleSubprocessTransport`: an absence check followed by an ambiguous registration failure does not prove ownership of a subsequently present service. Cleanup must not unregister a service owned by another process. Preserve attempt custody when ownership cannot be established and test the collision and timeout paths.
- Lean now models Apple custody release after registration. A failed service query, another service's absence, or a missing shutdown receipt after bootstrap retains custody. The full formal build passed all 170 jobs. See `target/p6-macos-runtime-focused/lean-apple-custody.log`.

### Session: 2026-12-01 — production Apple launch assessment

- The production gate remains closed. The existing policy implicitly grants the host working and state directories and derives home and temporary paths from state; it has no explicit mount-free mode. A mount-free launch cannot silently substitute a guest working directory while retaining that contract.
- The inspected installed-runtime source tees both guest streams to a regular bundle log without a demonstrated size bound. Its configuration forwards CPU and memory limits but the inspected path does not represent a container PID ceiling. Bounded output and PID enforcement must be established before admission. Cancellation during the lifecycle wait, policy-bound mounts, and durable recovery of unsettled helper custody remain open. No production-entry launch or test was added.

- Transport cleanup now unregisters only after a successful registration reply. An ambiguous failed registration retains custody while the label exists. A native regression confirmed that a competing transport cannot remove an active helper, with normal and cancelled workloads both completing cleanup. See `target/p6-macos-runtime-focused/apple-collision.log`. An adversarial replacement after successful registration still requires ownership protection.

### Session: 2026-12-01 — Apple production integration follow-up

- Added APFS clone support for attempt artifacts with a byte-copy fallback, private writable workload copies, and digest and identity revalidation. Added a stop request before shutdown after bootstrap.
- `launchctl` cannot atomically compare ownership and remove a service. The subprocess transport now refuses to boot out a present service, retaining custody instead of risking removal of a replacement. This deliberately prevents normal registered-service settlement until an adequate ownership authority is available; the production Apple entry remains closed.
- The non-Linux host browser success path now retains custody without a descendant-teardown witness. Apple VM browser integration, live descriptor streams, cancellation, durable recovery, production mount and resource admission, and native production-entry tests remain open.
- Extended the Lean model with owned and foreign service observations, stop and shutdown requirements, and admission constraints. `mise run formal:verify` exited 0; complete log: `target/p6-apple-production/formal-verify.log`. The model expresses a required ownership decision and does not prove that launchctl provides atomic removal.
- Post-change sandbox library tests passed (59 passed, 1 ignored), public-web library tests passed (67 passed), strict all-target Clippy for both packages passed, and workspace formatting passed. Each exited 0; logs: `target/p6-apple-production/sandbox-lib-verification.log`, `browser-lib-test.log`, `clippy-verification.log`, and `fmt-verification.log`. Native registration tests were not run because the current fail-closed removal retains registered services.
- Scoped nextest for both packages exited 0 (155 passed, 9 skipped); complete log: `target/p6-apple-production/nextest-verification.log`.

### Session: 2026-12-01 — Apple lifecycle and artifact repair

- A per-user, per-domain-and-label advisory lease serializes cooperating Noko registrations and removal. Only a successful registration under the lease authorizes bootout. The host trust boundary includes same-user processes and administrators: launchd does not atomically compare an owner when removing a job, and a process bypassing the lease can replace it. A crashed owner does not transfer removal authority to the next lease holder.
- Control timeouts preserve the bridge and fence unresolved custody; an indefinitely stalled pending request still prevents subsequent control. Ambiguous bootstrap outcomes require cleanup, while a failure known to precede command submission can settle after exact confirmed absence. Stop and shutdown failures retain custody.
- Artifact copying uses the pinned directory descriptor, clone-specific file modes and a tested no-follow byte-copy fallback. The installed helper passed synthetic normal and cancelled settlement with a competing registration and exact-label absence. Independent checks exited 0: `target/p6-apple-independent-verification/{fsafe,sandbox-lib,native-unit,native-integration,clippy,fmt}.log`. Artifact fallback verification exited 0: `target/p6-artifact-repair/test-final.log`.
- Production Apple workflow and browser gates remain closed. Descriptor-bound admitted shares, PID and bundle-log limits, live production streams, durable orphan recovery, VM browser settlement witnesses, and production-entry mediation are not yet established. No production launch is claimed by the native transport fixture.

### Session: 2026-12-01 — Apple production continuation

- Repaired lifecycle settlement retries by retaining confirmed stop and shutdown stages. Ambiguous launchd registration is cleanup-eligible under the cooperative lease; bridge disconnections and failed writes are distinguished from timeouts. Focused lifecycle tests passed (14 passed, 1 ignored, exit 0; `target/p6-lifecycle-focused-retry.log`). Lease inode accumulation, ACL validation, and a permanently hung bridge remain open.
- Hardened artifact copy opens and retained read-only descriptors, with identity revalidation. Focused tests passed (2 passed, exit 0; `target/p6-apple-artifact-session/test.log`). The public `Root` descriptor exposure still needs narrower filesystem operations.
- Added an opt-in native Rust transport test for Linux `RLIMIT_NPROC` using the provisioned synthetic non-root workload. Limit 4 prevented a fourth child; limit 64 allowed 16. Both helpers settled and exact labels were absent (exit 0; `target/p6-nproc-fixture/native-test.log`). This is a per-real-UID limit, not a container-wide process ceiling.
- Added a non-Linux browser regression for missing descendant settlement evidence, retaining the stage and admission capacity. Production Apple workflow and browser mediation remain gated: policy-bound shares and credentials, bounded captured output and helper bundle log, container-wide process limits, live stream cancellation and timeout, durable custody and orphan recovery, and production-entry and browser native fixtures remain to be implemented and verified. Existing native transport fixtures do not prove these production guarantees.

### Session: 2026-12-01 — Apple admission follow-up

- Corrected the non-Linux browser witness regression: the same mediated fixture first succeeds and retires its stage without a witness requirement, then fails and retains the stage and capacity when a witness is required. Early Apple registration failures now release the authority lease; deterministic tests cover foreign-service and setup failures.
- Artifact byte-copy fallback now retains a read-only verifier descriptor, and a resolved Apple target can revalidate its bound artifact set. These are prerequisites only; the production gate remains closed.
- Independent macOS checks passed: browser witness regression (1 passed), sandbox library (68 passed, 1 ignored), and strict Clippy for both packages, all exit 0. Complete logs: `target/p6-apple-session-verification/{publicweb-witness,sandbox-lib,clippy}.log`.
- The installed 1.6.1 helper does not expose a container-wide PID limit. A disposable modified source build is under `target/p6-apple-helper-build`; successful compilation alone would not establish guest enforcement. Policy-bound shares, bounded streaming and bundle logs, cancellation, durable settlement, native production-entry testing, and browser VM integration remain open.
- Built a disposable 1.6.1-matched helper with a decoded positive PID limit passed to `pids.max` (build exit 0, `target/p6-apple-helper-build/build.log`). Ad hoc signing used the virtualization entitlement without global installation. Synthetic non-root guests observed limits 16 and 64 and could create 15 and 63 children respectively; the probes reaped their children and verified exact service-label absence (exit 0, `target/p6-apple-pids-probe/verification.log` and referenced run logs). This does not yet establish cross-UID accounting, production artifact admission, or production-entry execution. An initial fixture attempt failed at Python parsing before service launch; its log records the failure and absence check.

### Session: 2026-12-01 — Apple stream transport prerequisites

- The native XPC bridge now supplies distinct stdout and stderr descriptors. Registration creates a `stdio.log` symlink to `/dev/null` inside an owner-only bundle, rejects an existing entry, and rechecks the link before bootstrap. The sink assumes continued control of the bundle path; hostile same-user replacement and helper-version admission remain unresolved. These transport changes are not connected to the production workflow entry.
- Direct tests: Apple lifecycle tests 16 passed, 1 ignored (exit 0, `target/p6-apple-stream-implementation/test-final.log`); independent sandbox library tests 69 passed, 1 ignored (exit 0, `target/p6-apple-stream-check/sandbox-lib-final.log`); strict sandbox all-target Clippy and workspace formatting passed (exit 0, `target/p6-apple-stream-check/clippy.log` and `target/p6-apple-stream-check/fmt.log`). An initial library test failed due to fixture directory permissions and was corrected; see `target/p6-apple-stream-check/sandbox-lib-retry.log`. The native fixture was not rerun with the new descriptors.
- Production Apple admission remains closed. Live bounded stream capture and limit/cancellation handling, policy-bound shares and isolated credentials, IPC mediation, verified CPU/memory/PID and free-space enforcement, durable attempt custody and orphan recovery, and actual workflow-entry normal and failure/limit native tests remain required. Browser VM mediation and teardown witnesses also remain open. The existing workflow-entry test verifies rejection of unbound artifacts, not production execution.
- Approximately 59 Rust lines were added and 3 adjusted in this session; exact Git delta is unavailable because the affected Rust files were already untracked.

### Apple workflow entry: remaining integration

- `container_run::run_workflow_container` still validates the Apple artifact binding and then rejects Apple in `require_local`; it has no Apple lifecycle caller. Keep that refusal until all admission requirements below are verified. The Apple branch must consume the selected artifact set, prepare and revalidate protected attempt copies, translate the validated command, environment, working directory and policy into a helper configuration, and own `AppleSubprocessTransport` and `AppleHelperLifecycle` through settlement. Map captured stdout, stderr, exit status, timeout, cancellation and output-limit failure to the existing `RunResult` and `OciRunError` contracts, including live callbacks where supported.
- Bind VirtioFS shares to admitted host identities with their exact access modes, project isolated read-only credentials, and mediate or deny PluginIpc. Verify helper identity/version and actual enforcement of CPU, memory, PID, timeout and minimum-free-space limits, including cross-UID PID accounting and zero-limit behavior. The stock 1.6.1 helper does not enforce an unknown `pidLimit` field.
- Bound and protect all helper-written logs, address synchronous XPC request stalls and ambiguous bootstrap/settlement, and establish durable custody and orphan recovery. Preserve custody if shutdown or exact service absence cannot be proved. Narrow the public filesystem root descriptor exposure and align `formal/NokoSpec/Services/ContainerSelection.lean` with the final admission and settlement guarantees.
- Exercise normal completion, distinct live streams, failures, output limits, timeout and cancellation through the real workflow entry with an opt-in native fixture; prove helper removal and custody settlement in each case. Apple VM browser mediation and teardown witnesses remain separately required before browser admission.

### Session: 2026-12-01 — bounded Apple capture

- The reusable native transport can transfer pre-opened guest descriptors over a private socket and concurrently drain separate stdout and stderr into bounded, live snapshots. The combined retention limit is enforced; overflow, read failure, cancellation and execution timeout are surfaced by the wait path. The legacy pathname path uses nonblocking opens. Drain completion is bounded and its final snapshot must be checked after settlement for late failures.
- Wait failures attempt a guest kill; the caller must still settle and check the final capture snapshot for late failures. Automatic lifecycle settlement and a final outcome that incorporates those failures remain to be wired into the real workflow entry. A stuck synchronous XPC request can still prevent successful cleanup, in which case custody remains retained. Production admission remains closed for the prerequisites above.
- Sandbox library tests passed 72 with one ignored, strict all-target Clippy and workspace formatting passed, and the installed-helper opt-in integration passed two tests including separate streams and a nonzero guest exit; the native unit fixture also passed (each exit 0). Complete logs: `target/p6-apple-bounded-verification/{sandbox-lib-final2,clippy-final2,fmt-final2,native-final,native-unit}.log`.

### Session: 2026-12-01 — Apple capture review repair

- The bridge closes received descriptors on failed bootstrap, marks closed descriptors invalid, retries interrupted receipt, and marks received descriptors close-on-exec. A confirmed pre-bootstrap failure can settle without treating a guest as started. Captured output sockets are half-closed in unused directions and captured stdin is validated as read-only.
- Capture uses a combined output cap and checks final drain failures after shutdown and confirmed service absence. Wait failure attempts a bounded kill; deterministic coverage exercises cancellation while wait is in flight and the lifecycle kill path. Native captured-stream coverage checks the final snapshot and in-flight cancellation. Settlement errors still retain custody when shutdown or absence cannot be established.
- Production Apple workflow admission remains closed. Synchronous XPC stalls can prevent stop or shutdown; helper log custody, durable recovery, per-stream retention and live callbacks, and native timeout coverage remain open. The workflow-entry, policy-bound shares and credentials, IPC mediation, helper identity and resource enforcement including cross-UID PID limits, filesystem authority narrowing, formal alignment, and Apple VM browser teardown prerequisites above remain unverified.

### Session: 2026-12-01 — Apple capture regression follow-up

- Synchronized cancellation and overflow regressions with an actual in-flight wait request, and added a native bridge regression proving that failed bootstrap closes transferred output descriptors. Split the subprocess tests into their own module to keep the source below the Rust file size limit. Native installed-helper coverage now checks capture after settlement and exercises a low combined output cap; the unused socket direction is closed in a Darwin-compatible way.
- Final lifecycle tests passed 22 with one ignored; installed-helper tests passed both cases, including cancellation and output cap. Formatting and strict all-target Clippy also passed. All exited 0; complete logs: `target/p6-apple-repair-check/{lifecycle-final2,native-final2,fmt-final2,clippy-final2}.log`. An earlier native run exposed a socket shutdown error and exited 101 before the fix: `target/p6-apple-repair-check/native-final.log`.
- Production admission remains closed for the prerequisites above. Native execution timeout coverage, synchronous XPC stalls and bounded teardown, protected and bounded helper logs, durable recovery, per-stream retention and live callbacks remain open; these transport tests do not establish workflow-entry admission.

### Session: 2026-12-01 — Apple capture review follow-up

- The accepted neon review found that a settled helper could report an output failure as a cleanup error, duplicate bootstrap could incorrectly report `not-started`, failed descriptor transfer or helper spawn left readers unfinished, native cancellation lacked a latency bound, and authority lock files accumulated without filesystem and ACL validation. The preceding capture review and its evidence remain recorded in the previous session; its accepted review is available through `riela session status noko-p6-apple-capture-repair-session-2 --session-store target/IMPL-06/p6-apple-capture-repair/sessions` and the reviewer notes at `/Users/taco/.claude/plans/runtime-variables-are-availabl-graceful-balloon-of-7435ec98-afa8-44f8-b1db-6734c6d28214.md`.
- Settlement now reports confirmed absence separately from output failure, so output failure does not retain settled custody. Duplicate bootstrap returns an error, and pre-start bootstrap failures close writers and join output readers. Native regressions cover duplicate bootstrap and a documented five-second cancellation bound.
- Authority locks use 256 reusable shards, with pinned directory and lock ownership, mode, link and ACL validation. A shard collision can conservatively reject an unrelated simultaneous registration. Existing legacy lock files are not automatically removed.
- Production Apple admission remains closed pending policy-bound shares and credentials, IPC mediation, helper identity and resource enforcement, durable orphan recovery, workflow-entry tests, formal `ContainerSelection` alignment, browser teardown evidence, bounded helper logs, and resolution of synchronous XPC stalls that can prevent kill and settlement. Separate per-stream limits and live callbacks also remain open.
- Verification: locked offline nextest ran 26 Apple lifecycle tests, including authority ACL and bridge regressions, and explicitly ran both ignored installed-helper tests; all passed. Workspace formatting and strict all-target `noko-sandbox` Clippy also passed. Complete logs with exit status 0: `target/IMPL-06/p6-apple-capture-followup/check/{lifecycle,native-final,fmt,clippy}.log`. Earlier native fixture setup attempts exited 100 before successful rerun; their complete logs are `native.log` and `native-retry.log` in that directory. All touched Rust files are under 1,000 lines.

### Session: 2026-12-01 — P6C-13 Apple deadline and evidence

- Pending reply draining shares the control operation's deadline; a direct regression covers an expired deadline and preserves the pending reply without sending another command.
- Locked offline Nextest passed 27 Apple lifecycle tests, the explicitly selected ignored synthetic installed-helper round trip, and both ignored native integration tests (exit 0). Complete command headers and results: `target/IMPL-06/p6-closeout/P6C-13/{apple-nextest,apple-native-unit-final,apple-native-integration-final}.log`. Strict all-target Clippy passed (exit 0): `target/IMPL-06/p6-closeout/P6C-13/clippy.log`. Existing production-admission limitations remain as described above.

### 2026-12-02 — P6C-11 platform disposition and P1–P6 trace

P1 admission and P2 lifecycle: `target/IMPL-06/p6-closeout/P6C-09d/EVIDENCE-MANIFEST.md` steps 2–3 record root, nobody and login-user parity under default umask 0002. P3 engine and broker: manifest steps 3–5 and `target/d20-d22-engine-acceptance-fixture/`. P4 public web and P5 browser: historical native checkpoints above; browser prelaunch and power-loss guarantees remain open. P6 verification: P6C-12 workspace gate pending.

Podman reopened recovery and orphaned stage retirement passed in `target/IMPL-06/p6-closeout/P6C-09d/podman-real_podman_reopen_{before_remove,after_interrupted_init,after_exit}.log`, with lost-create in the manifest step 3. Production Apple workflow admission is deferred to IMPL-07 (P6C-D1); `require_local` remains fail-closed, with regression `container_run::tests::d22_default_is_resolved_exactly_and_legacy_or_missing_guards_fail_closed`, passed in `target/IMPL-06/p6-closeout/P6C-12b/nextest.log`. P6C-17 and P6C-17b provide typed bind-time rejection evidence.

Final Linux evidence: `target/IMPL-06/p6-closeout/P6C-09d/EVIDENCE-MANIFEST.md`; Bubblewrap 0.13.1 passed and the earlier waiver is withdrawn. The manifest records its own Apple test limitation and unconfirmed attribution of a prior orphan service. Later Apple bind-time evidence is `target/IMPL-06/p6-closeout/P6C-17/apple-container-guest.log` and P6C-17b.
