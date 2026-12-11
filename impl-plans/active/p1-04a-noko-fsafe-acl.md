# IMPL-01B Wave 1: crates/foundation/noko-fsafe ACL Helpers Plan

**Plan ID**: `p1-04a-noko-fsafe-acl`
**Status**: In Progress (implementation complete; formal review pending)
**Parent Umbrella**: `impl-plans/active/p1-oauth-googleauth.md`
**Depends On**: None (builds directly on landed Phase 0 Part A `noko-fsafe` at HEAD `b481f5c`)
**Design Reference**: `design-docs/specs/design-aiagents-acp.md` (Intro, §§1.1, 4.2, 8.1, 8.2 items 1, 6, 7); `design-docs/specs/decisions.md` (`D1`–`D21`)

---

## 1. Intent, Context, and Ownership

Implement the two owner-approved Unix descriptor-level extended-ACL helpers in `crates/foundation/noko-fsafe` with **zero** `Cargo.toml` or `Cargo.lock` changes, retaining `[lints.rust] unsafe_code = "deny"` and `[lints.clippy] all = "deny"`:

1. **Option A (`IMPL01B-DESIGN-FRESH-DIR-UMASK`, APPROVED)**: `#[cfg(unix)] pub fn has_extended_acl(fd: impl AsFd) -> Result<bool, FsafeError>` — strictly truthful extended-ACL presence predicate used unconditionally on final authentication directories, existing/temporary authentication files, and refresh lock files in `noko-google-auth`.
2. **Option 3A (`IMPL01B-DARWIN-HOME-ACL`, APPROVED)**: `#[cfg(unix)] pub fn staging_parent_acl_safe(fd: impl AsFd) -> Result<bool, FsafeError>` — narrow staging-parent classifier used ONLY on immediate staging parents during missing-directory creation in `noko-google-auth`, permitting stock macOS `$HOME`'s non-inheritable `0: group:everyone deny delete` ACE while failing closed on any allow/permit ACE, any inheritance flag, any other flag/right, any truncation/parse mismatch, or any unverifiable ACL inspection error (including Linux `EOPNOTSUPP`).

`crates/foundation/noko-fsafe/Cargo.toml` ALREADY depends on `libc = "=0.2.191"` and `rustix = { version = "=1.1.6", features = ["fs", "process", "param"] }` on Unix. No manifest or lockfile edits are needed or permitted.

### Write Ownership

- **writePaths**: `crates/foundation/noko-fsafe/src`, `crates/foundation/noko-fsafe/tests`, `impl-plans/active/p1-04a-noko-fsafe-acl.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT modify root `Cargo.toml`, `Cargo.lock`, `crates/foundation/noko-fsafe/Cargo.toml`, `crates/foundation/noko-fsafe/src/sys_other.rs`, `crates/foundation/noko-flock/*`, `crates/sdk/*`, `AGENTS.md`, `CLAUDE.md`, `mise.toml`, or `formal/NokoSpec/`.
- Do NOT add crate-level `#![allow(unsafe_code)]` (violates `noko-archtest` `UnsafeCodeBoundary`). Item-scoped `#[allow(unsafe_code)]` with an audited `// SAFETY:` comment is allowed ONLY on the macOS `libc::fgetattrlist` syscall wrapper in `src/sys_unix.rs`.
- Do NOT use `unsafe` in the Linux path, in the pure-Rust Darwin `kauth_filesec` parser, in the pure-Rust Linux xattr classifier, or in any test file.
- Do NOT treat `EOPNOTSUPP` as ACL absence on Linux (filesystems such as Linux NFSv4 return `EOPNOTSUPP` while enforcing a separate ACL model).
- Do NOT write duplicate `Errno::NOTSUP | Errno::OPNOTSUPP` match arms (in pinned `rustix = "=1.1.6"` on Linux both constants equal `EOPNOTSUPP`, causing an `unreachable_patterns` error under `-D warnings`).
- Do NOT add filesystem-specific NFSv4 ACL parsing or modify existing `Root`, `Container`, `ensure_private_dir`, `read_private`, or `write_private` behavior.
- Do NOT exceed 999 lines in any `.rs` file (`noko-archtest` `FileLengthLimit`).

---

## 2. Repository Patterns to Follow

- Audited item-scoped `#[allow(unsafe_code)]` macOS syscall + `EINTR` retry + `FsafeError::Io` / `FsafeError::Unsupported` mapping: `crates/foundation/noko-fsafe/src/sys_unix.rs:fd_path` (lines 87–128) and `crates/foundation/noko-fsafe/src/sys_unix.rs:retry` (lines 8–17).
- Unix-gated crate-root re-exports: `crates/foundation/noko-fsafe/src/lib.rs:5-19`.
- Error variants (`FsafeError::Io`, `FsafeError::Unsupported`): `crates/foundation/noko-fsafe/src/error.rs:5-39`.
- Existing security integration test layout: `crates/foundation/noko-fsafe/tests/fsafe_security.rs`.

---

## 3. Deliverables and Contracts

### Exported Public Signatures (`crates/foundation/noko-fsafe/src/lib.rs`)

Under `#[cfg(unix)]`, re-export both functions at the crate root:

```rust
#[cfg(unix)]
pub use sys_unix::{has_extended_acl, staging_parent_acl_safe};
```

Neither function is exported under `#[cfg(not(unix))]` (`std::os::fd::AsFd` is Unix-only; leave `src/sys_other.rs` untouched).

### Pure-Rust Validation Module (`crates/foundation/noko-fsafe/src/acl.rs`, zero `unsafe`)

Declare `#[cfg(unix)] mod acl;` in `src/lib.rs` (zero `unsafe`, compiled on all Unix targets including macOS and Linux so cross-platform unit tests run everywhere):

1. **Darwin `kauth_filesec` reply bounds & payload validator** (per Apple SDK `<sys/kauth.h>` and `<sys/attr.h>`):
   - Constants:
     - `HEADER_LEN: usize = 12` (`size_of::<u32>() + size_of::<libc::attrreference_t>()`)
     - `ATTRREF_OFFSET: usize = 4` (byte offset of `attrreference_t` inside the reply buffer; `attr_dataoffset` is measured relative to this offset)
     - `KAUTH_FILESEC_MAGIC: u32 = 0x012c_c16d`
     - `KAUTH_FILESEC_SIZE_0: usize = 44` (`4` `fsec_magic` + `16` `fsec_owner` + `16` `fsec_group` + `4` `acl_entrycount` + `4` `acl_flags`)
     - `KAUTH_ACE_SIZE: usize = 24` (`16` `ace_applicable` + `4` `ace_flags` + `4` `ace_rights`)
     - `KAUTH_ACL_MAX_ENTRIES: u32 = 128`
     - `KAUTH_FILESEC_NOACL: u32 = u32::MAX` (`0xffff_ffff`)
     - `KAUTH_ACE_DENY: u32 = 0x2` (strictly `KAUTH_ACE_DENY`; implies `(ace_flags & 0xf) == 0x2`, zero `KAUTH_ACE_INHERIT_CONTROL_FLAGS` `0x1e0`, and zero `KAUTH_ACE_INHERITED`/audit/alarm/unknown bits)
     - `KAUTH_VNODE_DELETE: u32 = 1 << 4` (`0x10`)
   - `pub(crate) fn darwin_extract_filesec_payload<'a>(reply_len: u32, data_offset: i32, attr_len: u32, buf_len: usize, tail: &'a [u8]) -> Option<&'a [u8]>`:
     - Rejects `(reply_len as usize) > buf_len`, `(reply_len as usize) < HEADER_LEN`, `attr_len == 0`, `data_offset < 8` (ensuring `payload_start = ATTRREF_OFFSET + data_offset >= HEADER_LEN`), or checked `payload_end = payload_start + attr_len > reply_len` (returning `None`, which fails closed to `Ok(false)`).
     - Returns `Some(&tail[payload_start - HEADER_LEN .. payload_end - HEADER_LEN])`.
   - `pub(crate) fn darwin_staging_parent_acl_safe_payload(payload: &[u8]) -> bool`:
     - Reads all `u32` fields with `u32::from_ne_bytes` (host-endian `kauth_filesec` returned by `fgetattrlist`).
     - Returns `true` ONLY when ALL hold:
       1. `payload.len() >= 44`
       2. `fsec_magic` (`payload[0..4]`) == `0x012c_c16d`
       3. `acl_entrycount` (`payload[36..40]`): `1 <= count <= 128` (rejecting `0`, `0xffff_ffff`, and `> 128`) AND `payload.len() == 44 + (count as usize) * 24`
       4. `acl_flags` (`payload[40..44]`) == `0` (rejecting `KAUTH_ACL_DEFER_INHERIT`, `KAUTH_ACL_NO_INHERIT`, and all private/unknown flags)
       5. For every 24-byte ACE at `44 + i * 24`: `ace_flags` (`ace[16..20]`) == `0x2` AND `ace_rights` (`ace[20..24]`) == `0x10`.
     - Any violation returns `false` (fail closed).
2. **Linux POSIX-ACL xattr result classifier**:
   - `pub(crate) fn classify_linux_posix_acl_results(access: Result<usize, rustix::io::Errno>, default: Result<usize, rustix::io::Errno>) -> Result<bool, FsafeError>`:
     - Helper `classify_one(res)`:
       - `Ok(len) if len > 0` -> `Ok(true)`
       - `Ok(0) | Err(rustix::io::Errno::NODATA)` -> `Ok(false)`
       - `Err(e)` (explicitly including `rustix::io::Errno::OPNOTSUPP`) -> `Err(FsafeError::Io { op: "fgetxattr", path: String::new(), source: e.into() })`
     - Returns `Ok(classify_one(access)? || classify_one(default)?)` (returning `Ok(true)` if either query positively reports `len > 0`, `Ok(false)` ONLY when both confirm absence via `Ok(0)` or `Err(Errno::NODATA)`, and `Err(FsafeError::Io { op: "fgetxattr", .. })` on any other error including `EOPNOTSUPP`).
   - `pub(crate) fn staging_parent_safe_from_has_acl(has_acl: Result<bool, FsafeError>) -> Result<bool, FsafeError>` returning `Ok(!has_acl?)` so tests can verify `EOPNOTSUPP` error propagation through both helpers deterministically on any Unix host.

### Unix Syscall Wrappers (`crates/foundation/noko-fsafe/src/sys_unix.rs`)

1. **`pub fn has_extended_acl(fd: impl AsFd) -> Result<bool, FsafeError>`**:
   - **`#[cfg(target_os = "macos")]`**: item-scoped `#[allow(unsafe_code)]` with `// SAFETY:` comment calling `libc::fgetattrlist` with `bitmapcount = libc::ATTR_BIT_MAP_COUNT`, `commonattr = libc::ATTR_CMN_EXTENDED_SECURITY`, `options = libc::FSOPT_NOFOLLOW | libc::FSOPT_REPORT_FULLSIZE` into a zero-initialized `#[repr(C)]` aligned struct `{ length: u32, security: libc::attrreference_t, _tail: [u8; 256] }`, retrying `EINTR`. Returns `Err(FsafeError::Io { op: "fgetattrlist", path: String::new(), source })` on negative return or short reply (`(reply.length as usize) < 12`). Otherwise returns `Ok(reply.security.attr_length > 0 || (reply.length as usize) > 12)`.
   - **`#[cfg(target_os = "linux")]`**: zero-`unsafe` queries using `retry(|| rustix::fs::fgetxattr_query(&fd, "system.posix_acl_access"))` and `retry(|| rustix::fs::fgetxattr_query(&fd, "system.posix_acl_default"))`, classified via `acl::classify_linux_posix_acl_results`.
   - **`#[cfg(not(any(target_os = "linux", target_os = "macos")))]`**: returns `Err(FsafeError::Unsupported)`.
2. **`pub fn staging_parent_acl_safe(fd: impl AsFd) -> Result<bool, FsafeError>`**:
   - **`#[cfg(target_os = "macos")]`**: item-scoped `#[allow(unsafe_code)]` with `// SAFETY:` comment calling `libc::fgetattrlist` (`ATTR_BIT_MAP_COUNT`, `ATTR_CMN_EXTENDED_SECURITY`, `FSOPT_NOFOLLOW | FSOPT_REPORT_FULLSIZE`, `EINTR` retry) into a zero-initialized `#[repr(C)]` 4096-byte reply buffer `{ length: u32, security: libc::attrreference_t, payload: [u8; 4084] }` (covers `KAUTH_ACL_MAX_ENTRIES == 128`, `12 + 44 + 128 * 24 = 3128 <= 4096`):
     - Negative return or `(reply.length as usize) < 12` -> `Err(FsafeError::Io { op: "fgetattrlist", path: String::new(), source })`.
     - `reply.security.attr_length == 0 && (reply.length as usize) == 12` -> `Ok(true)`.
     - Otherwise extract slice via `acl::darwin_extract_filesec_payload(...)`: `None` -> `Ok(false)` (fail closed on truncation, inconsistent header, or out-of-bounds offset); `Some(slice)` -> `Ok(acl::darwin_staging_parent_acl_safe_payload(slice))`.
   - **`#[cfg(target_os = "linux")]`**: `acl::staging_parent_safe_from_has_acl(has_extended_acl(fd))` (i.e., `Ok(!has_extended_acl(fd)?)`), propagating `Err(FsafeError::Io { op: "fgetxattr", .. })` including `EOPNOTSUPP` unchanged.
   - **`#[cfg(not(any(target_os = "linux", target_os = "macos")))]`**: returns `Err(FsafeError::Unsupported)`.

### Tests (`crates/foundation/noko-fsafe/src/acl.rs` unit tests + `crates/foundation/noko-fsafe/tests/acl_security.rs`)

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - **`attr_dataoffset` origin on macOS**: `libc::attrreference_t.attr_dataoffset` is relative to the start of the `attrreference_t` struct itself (byte offset `4`), NOT byte `0` of the reply buffer. On live stock macOS `$HOME`, `reply.length == 80`, `attr_dataoffset == 8`, `attr_length == 68`, so `payload_start = 4 + 8 = 12` (index `0` of `payload: [u8; 4084]`) and `payload_end = 12 + 68 = 80`.
  - **Truncated reply evasion**: `FSOPT_REPORT_FULLSIZE` causes `reply.length` to report the full needed size even if larger than the buffer. `has_extended_acl` treats `reply.length > 12` as `Ok(true)`; `staging_parent_acl_safe` MUST treat `(reply.length as usize) > size_of::<ReplyBuf>()` as fail-closed `Ok(false)` without indexing out of bounds.
  - **Linux `EOPNOTSUPP` & `-D warnings`**: Only `Ok(0)` and `Err(Errno::NODATA)` confirm POSIX ACL absence. Never add `Errno::NOTSUP` or `Errno::OPNOTSUPP` to the absence arm; both fall through to `Err(FsafeError::Io { op: "fgetxattr", .. })`.
  - **Inconsistent empty-length reply**: If `attr_length == 0` while `reply.length > 12`, `has_extended_acl` returns `Ok(true)` and `staging_parent_acl_safe` returns `Ok(false)` (both fail closed).
  - **Zero `unsafe` in tests**: Exercise the macOS syscall error path (`Err(FsafeError::Io { op: "fgetattrlist", .. })`) using a safe non-filesystem FD (e.g., a Unix socketpair / pipe FD where `fgetattrlist` returns an error) rather than forging a raw FD with `unsafe`.
- **Required test cases (`input -> expected`)**:
  - Clean temp directory & clean temp file -> `has_extended_acl == Ok(false)` and `staging_parent_acl_safe == Ok(true)`.
  - `[cfg(target_os = "macos")]` live `chmod +a "everyone deny delete"` on temp dir -> `has_extended_acl == Ok(true)` AND `staging_parent_acl_safe == Ok(true)`.
  - `[cfg(target_os = "macos")]` live `chmod +a "everyone allow list"` -> `has_extended_acl == Ok(true)` AND `staging_parent_acl_safe == Ok(false)`.
  - `[cfg(target_os = "macos")]` live `chmod +a "everyone deny delete,directory_inherit"` and `"everyone deny delete,file_inherit"` -> `has_extended_acl == Ok(true)` AND `staging_parent_acl_safe == Ok(false)`.
  - `[cfg(target_os = "macos")]` live `chmod +a "everyone deny add_file"` and `"everyone deny delete_child"` -> `has_extended_acl == Ok(true)` AND `staging_parent_acl_safe == Ok(false)`.
  - `[cfg(target_os = "macos")]` non-filesystem FD (e.g., `UnixStream::pair()` end) -> both helpers return `Err(FsafeError::Io { op: "fgetattrlist", .. })`.
  - `[cfg(target_os = "linux")]` live `setfacl` (when `setfacl` is installed and temp FS supports POSIX ACLs) -> `has_extended_acl == Ok(true)` AND `staging_parent_acl_safe == Ok(false)`.
  - Pure-Rust Darwin `kauth_filesec` unit tests (all Unix targets):
    - Valid 1-ACE and 2-ACE deny-delete-only payloads (`magic = 0x012cc16d`, `acl_flags = 0`, `ace_flags = 0x2`, `ace_rights = 0x10`) -> `true`.
    - Short payload (`< 44` bytes), bad magic, `count == 0`, `count == KAUTH_FILESEC_NOACL (0xffff_ffff)`, `count == 129`, payload length mismatch (`!= 44 + count * 24`), non-zero `acl_flags` (`1 << 16`, `1 << 17`, `0x1`) -> `false`.
    - Allow ACE (`ace_flags == 0x1`), audit/alarm ACE (`0x3`, `0x4`), each `KAUTH_ACE_INHERIT_CONTROL_FLAGS` bit (`0x20`, `0x40`, `0x80`, `0x100`), `KAUTH_ACE_INHERITED` (`0x10`), unknown `ace_flags` bit (`1 << 31`), extra/other `ace_rights` (`0x14`, `0x40`, `0x02`, `0`) -> `false`.
    - Reply extraction bounds: `reply_len > 4096` (truncated), `reply_len < 12`, `data_offset < 8` (including negative), `4 + data_offset + attr_len > reply_len`, `attr_len == 0 && reply_len > 12` -> `None` (fail closed).
  - Pure-Rust Linux POSIX-ACL classifier unit tests (all Unix targets):
    - `(Ok(0), Ok(0))`, `(Ok(0), Err(Errno::NODATA))`, `(Err(Errno::NODATA), Err(Errno::NODATA))` -> `has_extended_acl == Ok(false)` and `staging_parent_safe == Ok(true)`.
    - `(Ok(28), Err(Errno::NODATA))`, `(Err(Errno::NODATA), Ok(28))` -> `has_extended_acl == Ok(true)` and `staging_parent_safe == Ok(false)`.
    - Injected `Err(Errno::OPNOTSUPP)` in access, default, or both (`(Err(OPNOTSUPP), Err(OPNOTSUPP))`, `(Err(NODATA), Err(OPNOTSUPP))`, `(Err(OPNOTSUPP), Ok(0))`) -> BOTH `has_extended_acl` AND `staging_parent_safe` return `Err(FsafeError::Io { op: "fgetxattr", .. })` with `source.raw_os_error() == Some(libc::EOPNOTSUPP)`.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo check -p noko-fsafe --lib --locked` -> library compiles cleanly on target platform without manifest/lockfile changes.
- `CARGO_TERM_QUIET=true cargo fmt -p noko-fsafe -- --check` -> formatting clean for owned crate.
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-fsafe --all-targets --locked -- -D warnings` -> zero warnings (including zero `unreachable_patterns`).
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-fsafe --locked` -> all existing `noko-fsafe` tests plus new ACL unit and live integration tests pass.

### Completion Criteria

- [x] `has_extended_acl` (Option A) and `staging_parent_acl_safe` (Option 3A) implemented in `crates/foundation/noko-fsafe/src/` and re-exported under `#[cfg(unix)]` from `src/lib.rs`.
- [x] Zero edits to `Cargo.toml`, `Cargo.lock`, `crates/foundation/noko-fsafe/Cargo.toml`, or `src/sys_other.rs`.
- [x] Every `.rs` file in `crates/foundation/noko-fsafe` is strictly `< 1000` lines; zero crate-level `#![allow(unsafe_code)]`; item-scoped `#[allow(unsafe_code)]` with `// SAFETY:` only on macOS `fgetattrlist`; zero duplicate `NOTSUP`/`OPNOTSUPP` match arms.
- [x] All pure-Rust Darwin `kauth_filesec` parser tests, Linux `EOPNOTSUPP`/absence/present classifier tests, and live platform ACL tests pass under locked `nextest`.
- [x] All 4 verification commands above exit `0`; Progress Log updated below.

---

## 6. Progress Log

### Session: 2026-11-29
- **Status**: Planned (Wave 1 child plan authored for `IMPL-01B` covering owner-approved Option A and Option 3A, plus Step 3 `IMPL01B-DESIGN-LINUX-ACL-UNVERIFIABLE` fail-closed `EOPNOTSUPP` propagation).
- **Notes**: Parallelizable with `p1-04-noko-oauth`; blocks `p1-05-noko-google-auth`.

### Session: 2026-11-29 — implementation
- **Status**: Implementation complete; formal review and workflow finalization pending.
- **Changes**: Added Unix ACL helpers, fail-closed Darwin parser and Linux classifier, and platform tests.
- **Verification**: All four plan commands passed on macOS using `CARGO_TARGET_DIR=target/p1-04a-acl`; locked nextest passed 29 of 29 tests. Complete logs: `tmp/impl-01b-p1-sdk-oauth-googleauth/p1-04a-noko-fsafe-acl/{check,fmt,clippy,nextest}-run-03.log`.
- **Notes**: Linux syscall execution requires a Linux runner; classifier tests run on macOS. Existing macOS `fd_path` unsafe bridge remains unchanged.
