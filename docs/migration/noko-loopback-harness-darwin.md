# Darwin compatibility for offline loopback harness anchor

Design revision, awaiting independent approval before implementation.
Resolves the Darwin compilation failure recorded in
`.raven/riela-noko-reviewed-transport-adapter-acceptance-r51/verification.log`
while preserving the approved
[offline Odin transport adapter design](../../tests/provider_transport/loopback_tls/adapter-design.md)
and all production, fixture, verifier, manifest, and proof contracts.

After independent approval, implementation edits ONLY
`tests/provider_transport/loopback_tls/templates/harness_anchor.odin`.
No edits to `tests/provider_transport/loopback_tls/check.py`, `cases.json`,
`fixture.py`, `pki.py`, `selfcheck.py`, `adapter-manifest.json`, other
templates, generated files, or any production/vendor source file.

## Observed failure

In `.raven/riela-noko-reviewed-transport-adapter-acceptance-r51/verification.log`:

* Commands 0-3 passed: checkout scope validation, signed-off manifest receipt
  verification, `mise run --jobs 1 noko:raven`, and all 22 offline loopback
  fixture cases in `tests/provider_transport/loopback_tls/selfcheck.py`.
* Command 4 (`tests/provider_transport/loopback_tls/check.py`) staged the
  package cleanly and failed during the `-o:none` build with pinned compiler
  `odin dev-2026-12`:
  * `templates/harness_anchor.odin(33:20) Error: Redeclaration of foreign procedure 'open' with different type signatures`
  * conflicting with `core/sys/posix/fcntl.odin(62:2)` in the pinned Odin
    installation.

## Root cause

`templates/host_main.odin` imports `core:os`, which on Darwin transitively
imports `core:sys/posix`. The pinned `core:sys/posix` package already declares
the Darwin POSIX C symbols on `system:System`:

* `core/sys/posix/fcntl.odin:62`:
  `open :: proc(path: cstring, flags: O_Flags, #c_vararg mode: ..mode_t) -> FD ---`
  where `O_Flags :: bit_set[O_Flag_Bits; c.int]`, `FD :: distinct c.int`, and
  Darwin `mode_t` is 16-bit (`u16`), with `O_RDONLY = 0` as the default empty
  `O_Flags{}` bit set, `.CLOEXEC` (`O_CLOEXEC = 0x01000000`), and `.NOFOLLOW`
  (`O_NOFOLLOW = 0x00000100`).
* `core/sys/posix/unistd.odin:720`:
  `read :: proc(fd: FD, buf: [^]byte, nbyte: c.size_t) -> c.ssize_t ---`
* `core/sys/posix/unistd.odin:85`:
  `close :: proc(fildes: FD) -> result ---`
* `core/sys/posix/errno.odin:14-25, 56`:
  `errno :: proc { get_errno, set_errno }` returning `Errno`, including `.EINTR`.

`templates/harness_anchor.odin:17,30-36` instead declared a duplicate
`foreign import hnlibc "system:c"` block redeclaring `link_name = "open"` with
`(path: cstring, flags: c.int, #c_vararg args: ..c.int) -> c.int` and
`link_name = "read"` with `(fd: c.int, buf: rawptr, n: uint) -> int`. Because
the variadic parameter type (`..c.int`) and signature of `open` differ from
`core/sys/posix/fcntl.odin:62`, `odin build` rejects the redeclaration on
Darwin.

## Design change (scoped to `templates/harness_anchor.odin` only)

Replace the duplicate libc foreign declarations in
`tests/provider_transport/loopback_tls/templates/harness_anchor.odin` with
direct calls to the pinned `core:sys/posix` interface:

1. **Imports and foreign blocks**:
   * Keep `import "core:c"` (for `c.size_t`) and add `import "core:sys/posix"`.
     (`check.py:307-325` enforces unchanged imports only on the 16 staged
     production files of `odin/providertransport/`, not on staged templates.)
   * Remove `foreign import hnlibc "system:c"` and the entire `foreign hnlibc`
     block (`harness_c_open`, `harness_c_read`).
   * Keep `foreign import hnsec "system:Security.framework"` and the private
     `SecTrustSetAnchorCertificates` and `SecTrustSetAnchorCertificatesOnly`
     declarations unchanged.
2. **Constants and procedure declarations**:
   * Keep `HARNESS_ANCHOR_FILE :: "anchor.der"`, `HARNESS_ANCHOR_MAX :: 4096`,
     `@(private) harness_der_total :: proc(b: []u8) -> int`, and
     `@(private) harness_set_anchor :: proc(trust: rawptr) -> bool` unchanged.
3. **File open, read, error handling, and close in `harness_set_anchor`**:
   * Open the relative local file via `core:sys/posix`:
     ```odin
     fd := posix.open(cstring(HARNESS_ANCHOR_FILE), {.CLOEXEC, .NOFOLLOW})
     if fd < 0 { return false }
     defer posix.close(fd)
     ```
     * `O_Flags{.CLOEXEC, .NOFOLLOW}` opens read-only (`O_RDONLY == 0` default
       in `core/sys/posix/fcntl.odin:135-136`), refuses symlinks (`.NOFOLLOW`),
       and sets close-on-exec (`.CLOEXEC`).
     * No `mode` variadic argument is passed because `.CREAT` is not set.
     * `defer posix.close(fd)` guarantees deterministic descriptor closure on
       every return path without casting `posix.FD` or depending on `c_close`.
   * Read into `buf: [HARNESS_ANCHOR_MAX + 1]u8` via `posix.read` and
     `posix.errno()`:
     ```odin
     buf: [HARNESS_ANCHOR_MAX + 1]u8
     n := 0
     for {
         r := posix.read(fd, raw_data(buf[n:]), c.size_t(len(buf) - n))
         if r == 0 { break }
         if r < 0 {
             if posix.errno() == .EINTR { continue }
             return false
         }
         n += int(r)
         if n > HARNESS_ANCHOR_MAX { return false }
     }
     ```
     * Uses `raw_data(buf[n:])` (`[^]u8` / `[^]byte`) and `c.size_t(len(buf) - n)`
       matching `posix.read`'s exact pinned signature.
     * Preserves `EINTR` retry, exact-EOF termination, and the
       `HARNESS_ANCHOR_MAX` (4096-byte) upper bound.
4. **Trust, DER, and CoreFoundation ownership/cleanup**:
   * Leave `if n == 0 || harness_der_total(buf[:n]) != n { return false }`
     unchanged so only a single well-formed DER SEQUENCE with no trailing bytes
     is accepted.
   * Leave `CFDataCreate`, `SecCertificateCreateWithData`, `CFRelease(data)`,
     `defer CFRelease(cert)`, `CFArrayCreate`, `defer CFRelease(anchors)`,
     `SecTrustSetAnchorCertificates(trust, anchors)`, and
     `SecTrustSetAnchorCertificatesOnly(trust, 1)` completely unchanged.

## Preserved invariants and boundaries

* **Trust**: Only the case's disposable synthetic CA in `anchor.der` is
  configured as anchor (`SecTrustSetAnchorCertificatesOnly(trust, 1)`) on the
  single `SecTrustRef` inside the private trust helper. No keychain write, no
  installed root, no relaxed hostname/date/policy/revocation check, no network
  fetch (`SecTrustSetNetworkFetchAllowed(trust, 0)` remains production).
* **Local-only file and permissions**: `anchor.der` is opened strictly relative
  to the case working directory with `O_RDONLY | O_CLOEXEC | O_NOFOLLOW`
  (`check.py:892` creates it `0600` inside the `0700` case directory).
* **Descriptor and memory ownership**: `defer posix.close(fd)` releases the
  descriptor on every path; `CFRelease` releases `data`, `cert`, and `anchors`
  on every path; no heap allocation is added.
* **No drift**: No test procedure declarations are removed or renamed; no
  fixture, case table, verifier, assertion, manifest, or production/vendor file
  is modified.

## Separate root cause requiring another scope (blocking verification)

Editing `tests/provider_transport/loopback_tls/templates/harness_anchor.odin`
exposes a **separate, mutually exclusive gate constraint** that cannot be
resolved within this `harness_anchor.odin`-only scope:

1. `tests/provider_transport/loopback_tls/check.py:203-207` (`verify_sources`)
   requires the SHA-256 of every template in `adapter-manifest.json`, including
   `"templates/harness_anchor.odin"`, to match the manifest before staging or
   building:
   ```python
   for rel, digest in manifest["templates"].items():
       path = HERE / rel
       no_symlink(path, "template")
       if sha256_bytes(path.read_bytes()) != digest:
           raise CheckError("drift", f"template digest differs: {rel}")
   ```
2. `tests/provider_transport/loopback_tls/adapter-manifest.json:27` currently
   pins `"templates/harness_anchor.odin"` to
   `0377000a0e6072c1561b66569e768599d71ce84665a07b69af1ab7953dc1223a` (the
   pre-fix bytes).
3. Verification Command 1 asserts that
   `tests/provider_transport/loopback_tls/adapter-manifest.json` is byte-for-byte
   identical to
   `workflows/noko-one-time-reviewed-transport-fixture-r51/reviewed-manifest.json`,
   and this task prohibits modifying or regenerating the manifest.

**Consequence**: Once `templates/harness_anchor.odin` is updated to fix the
Darwin `open` redeclaration error:

* Keeping `adapter-manifest.json` unchanged causes `check.py` (Command 4) to
  fail deterministically at `verify_sources` with
  `CHECK FAILED [drift] mode=- case=-: template digest differs: templates/harness_anchor.odin`
  before compiling either `-o:none` or `-o:speed`.
* Updating `adapter-manifest.json` without a new signed-off receipt causes
  Command 1 (`Verified signed-off manifest receipt`) to fail and violates this
  task's manifest-immutability constraint.

**Required separate scope**: After the `harness_anchor.odin` edit is
independently reviewed and approved, a separate one-time reviewed manifest
sign-off scope is required to issue an updated reviewed manifest receipt and
corresponding `adapter-manifest.json` that updates ONLY the single digest entry
`templates["templates/harness_anchor.odin"]`, keeping all 16 production input
digests, all `vendor_http` digests, `frozen["cases.json"]`,
`substitution_old["S1"]`, and the other three template digests identical.

In addition, if building the staged package after fixing `harness_anchor.odin`
surfaces any other foreign symbol signature conflict in another file (for
example `templates/host_main.odin` or `odin/providertransport/*.odin`), that
must also be reported as a separate scope rather than worked around inside
`harness_anchor.odin`.

## Verification expectations

Once both the `harness_anchor.odin` implementation and the separate reviewed
manifest sign-off are in place, verification owns and runs (in the foreground,
with pinned `mise` toolchain, isolated `.raven` temp directories, no live
network/services/secrets/providers):

1. Checkout scope validation and `git diff --check HEAD`.
2. Signed-off manifest receipt verification.
3. `mise run --jobs 1 noko:raven`.
4. Offline 22-case loopback fixture `tests/provider_transport/loopback_tls/selfcheck.py`
   under an isolated `.raven/loopback-fixture.XXXXXXXX` directory.
5. Full dual-mode (`-o:none` and `-o:speed`) 24-case x 2-mode adapter check
   `tests/provider_transport/loopback_tls/check.py` (all 48 cells passing).
