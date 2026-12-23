# Fixture driver dependency closure

First design pending independent Neon approval. Implementation waits for approval.

## Invariant

Inspect the compiler's transitive source list for exactly the requested build.
`tests/gmail/driver/main.odin` imports `odin/connectors/gmail` and asserts
`gm.FIXTURE`. The connector defaults `GMAIL_FIXTURE` to false. The previous
`deps-driver` invocation therefore failed before it could check that import.
The driver must still refuse to compile with the switch absent or false.

## Contract

In `.agents/skills/odin-package-design/scripts/deps.py`, accept zero or more
`--define NAME=true|false` options. Match the entire assignment against
`[A-Za-z_][A-Za-z0-9_]*=(true|false)`. Names are case-sensitive and unique
per invocation. Validate the whole list before Raven setup or compilation.
Any malformed item or repeated name, even with the same value, yields argparse
usage and exit 2. Pass each assignment in order as one `-define:NAME=value`
argument to the existing Odin subprocess. Use no shell or package-specific
logic. Omission leaves argv unchanged. Preserve object mode, JSON export,
scratch cleanup and all source checks.

In `tests/gmail/check.py`, add `--define GMAIL_FIXTURE=true` only to the
existing positive `deps-driver` call, retaining its package requirement.
Keep every other original line, including all forbids, normal command tests
and the independent `negative-fixture-off` check. Add focused regressions
there using the existing runner and checking diagnostics for expected failures.

## Acceptance

| Driver inspection | Required evidence |
| --- | --- |
| Require the connector with no define or explicit false | Compile fails with `GMAIL_FIXTURE` |
| Require it with true | Exit 0 and `odin/connectors/gmail` in the report |
| Forbid it with true and a second distinct boolean define | Exit 1 with `forbidden odin/connectors/gmail` |
| `-debug`, `no_value`, `name=`, `=true`, `9invalid=true`, `X=unknown`, `X=True`, or repeated names with equal or conflicting values | Exit 2 with `usage:` before any build |

Riela owns the pinned 558-file scope check, independent driver probes and
`mise run --jobs 1 verify:mail-collection`. Only this document and the two
Python files above may change. Preserve all 50 shipping and 51 fixture tests,
Lean proof and mutation checks, Quint replay and negative controls, independent
consumer, and debug and speed live checks against private local fakes only.
No production, proof or model changes. Record final exits and complete log
paths for each gate. Incomplete logs leave acceptance open. Independent Neon
review covers scope, hardcoding, readability and remaining risks.
