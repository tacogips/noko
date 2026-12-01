# Phase 6 Sandbox and PublicWeb Implementation Plan

**Status**: Ready
**Design Reference**: `design-docs/specs/design-server-cli-bots-ask.md` §§3, 9, 11, 12 C1; `design-docs/specs/decisions.md` D1–D24
**Created / Last Updated**: 2026-11-30

Build strict `noko-sandbox` isolation and pure-Rust `noko-publicweb`. Plugin lifecycle is owned by `p6-plugin-host-catalog.md`; this plan owns the confinement and guarded-fetch interfaces it consumes. This is a specification for downstream implementation, not production code.

| Task | Deliverables | Dependencies | Status |
|---|---|---|---|
| P1 | sandbox policy, paths, environment | fsafe, procrun | NOT_STARTED |
| P2 | Seatbelt, Bubblewrap, OCI backends | P1 | NOT_STARTED |
| P3 | admission pool, credentials, node worker | P1, flock | NOT_STARTED |
| P4 | IP policy, DNS, pinned HTTP and parsers | httpx, regexpx | NOT_STARTED |
| P5 | mediated browser and discovery | P2, P4 | NOT_STARTED |
| P6 | cross-platform security test matrix | P1–P5 | NOT_STARTED |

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

- [ ] P1–P6 implemented and test matrix passes on supported platforms.
- [ ] Sandbox and HTTP/browser policy satisfy design §§3.1–3.2 and C1.
- [ ] Verification commands pass and proof-to-test trace reviewed.

## Progress log

### 2026-11-28
Plan authored; implementation and validation are downstream work.
