# P11 IMPL11 CSRF Implementation Plan

**Status**: In Progress  
**Design Reference**: [Server request security](../../design-docs/specs/design-server-cli-bots-ask.md), request security gate; D-P11-IMPL11  
**Created**: 2026-12-04  
**Last Updated**: 2026-12-04

Implement a per-process secret, deliver it via the same-origin web bootstrap, and require it on browser mutations while preserving native bearer access.

## Tasks

| Task | Deliverables | Status | Dependencies |
|---|---|---|---|
| Token and delivery | serve composition, server assets and configuration | In Progress | None |
| Security tests | server CSRF tests and CLI integration | In Progress | Token and delivery |
| Parity | CSRF HTTP case, expected output, difference overlay | In Progress | None |
| Verification | scoped tests, lint, format, architecture and parity evidence | Pending | All above |

## Completion Criteria

- [ ] Generate and zeroize 32 random bytes per process; deliver only via same-origin bootstrap.
- [ ] Browser mutations require the token; both header names work; native clients remain unaffected.
- [ ] Verify process uniqueness and absence from logs.
- [ ] Record parity behavior and all requested checks with complete logs.

## Progress Log

### Session: 2026-12-04
Implementation and parity work started in separate file sets. Verification follows the final edits.

### Session: 2026-12-04 verification
Token generation, index delivery, zeroization, and CLI coverage were implemented. The existing server CSRF test, server compilation, scoped format check, architecture tests, hakari verification, and touched-file size check passed. CLI tests and clippy were blocked by concurrent mesh compilation errors; the parity release build failed on concurrent orchestration compilation errors. See `target/IMPL-07/evidence/P11-IMPL11-CSRF/` for complete logs. Rerun the blocked checks and parity after those errors are resolved; the browser process test and parity remain unverified.
