# Platform support and plugin integrity for 1.0

## Verification tiers

| Platform | Status in 1.0 | What 1.0 verifies |
|---|---|---|
| macOS arm64 (aarch64-apple-darwin), non-root | Supported, test-verified | Release build, strict clippy, workspace tests, the Riela parity matrix, and the formal (Lean) gate, all run non-root. This is the only supported platform for 1.0. |
| Linux arm64 and Linux x64 | Planned for 1.1 | Not supported in 1.0. Linux builds, tests, container-engine and bubblewrap verification, the Linux parity matrix and plugin execution checks are deferred to 1.1. `noko sandbox run --backend container` stays fail-closed in 1.0. |
| Root (any platform) | Waived | Root variants are not verified in 1.0. |

Do not rely on Linux behavior in 1.0. Earlier Linux build and test logs are informational only and are not part of the 1.0 sign-off.

## Plugin integrity

Detached plugin signing is deferred to 1.1. Version 1.0 relies on the D23 SHA-256 pinning described in [Plugin trust](plugin-trust.md): `noko plugin install`, `link` and `trust` pin each plugin executable digest, and Noko verifies the pinned digest before every execution. A 1.1 design will add an offline Ed25519 root and a release-key ceremony.
