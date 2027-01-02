# Manager control serve expectations

First design against candidate `87cbcbec`. Independent Neon approval is
required before editing `tests/manager_control/check.py`. Neon owns any
revision, with separate review. Only that test changes after approval.

At `a5e62e1a`, `src/commands/services/graphql/manager.rs` used local GraphQL.
The GraphQL and SQLite `manager_control.rs` tests pin owner isolation,
idempotent receipts and reopen behavior. Keep those guarantees. The current
[serve contract](noko-serve-selection.md) supersedes the anywhere-directory
rule in [manager activation](noko-manager-session-activation.md).

## Refusal invariant

Usage identifies a diagnostic only. No competing request runs. As checked
against `serve_refusal_usage` in `odin/cmd/noko/main.odin`, mixed rerun or
lineage wins first, then unified configuration, then leading managed,
session directory, session activity, loop views or manager. Next consider
catalog, configuration profiles and configuration admin anywhere in that
order. Otherwise use the leading mode including the console special case,
or `flowapi.USAGE_LINE` for file or unknown input.

Keep the existing manager matrix and its order. In `usage_owner` cite the
serve contract and implement only its projection onto these fixtures.
Keep mixed rerun first and lineage mapped to rerun. Check leading managed,
directory and manager before catalog anywhere. A later directory never
takes ownership. Match whole tokens. Leave full mode coverage to
`verify:serve-selection`.

Map fixture owners explicitly to named usage constants. Resolve only string
literals, references and concatenation in `odin/cmd/noko` and `odin/flowapi`
as in `tests/serve_selection/check.py`. Fail on missing, ambiguous, cyclic
or unsupported definitions. Keep exact bytes including newlines. Never
extract dispatch logic, infer owners from output or update goldens.

## Regression checks

Add typed cases with explicit expected and stale owners. Append these pairs
to the complete manager read tail in both builds.

| Extra arguments | Expected | Stale |
| --- | --- | --- |
| `--catalog --runtime` | manager | catalog |
| `--catalog --session-directory` | manager | directory |

Use the second case also on the runtime tail where catalog wins over
directory. Check the helper against each fixed owner. Run the real CLI
through `rejected` with the fixed expectation and require the stale bytes
to fail the same comparison. Preserve every ordered pair, repeat, help,
operand and nested case. Require exit 2, empty stdout and exact stderr
with seeded input at offset zero and again before the open pipe closes
within the existing timeout. Report expected and actual tuples and the
seekable offset. Preserve cleanup, absent roots and unchanged tree checks.

For admitted launch, `runhost.launch_prepare` checks the file before secret
input. Keep the ordinary `literal--runtime.json` fixture and check that its
permissions differ from the required private mode `0600`. Report a fixture
failure if the creation mask makes it private. Do not change permissions
or adapt the expectation. Require exit 1, empty stdout and exactly
`noko: workflow serve: operands\n` for launch, execute-workflow and
rerun-session. Keep all other setup and success checks, session order,
literal data, publication counts, SQLite effects and catalog assertions.

## Acceptance

Neon checks readability, hardcoding, product behavior, proof and test
integrity and reports gaps separately. The reported 208 ownership and two
launch failures explain the repair. They are not acceptance thresholds.
Keep all counts and add only genuine checks.

The verification node checks scope and whitespace and runs the entire
script under private Raven scratch with synthetic fixtures. Verify SHA-256
before and after copying both original CLI builds, both drivers and the
real consumer. Require zero failures, exit status and a complete log path.
The coordinator separately runs `mise run test` with fresh builds through
the existing gates. Retain checked and optimized native tests with bad
memory fatal, package guards, Lean proofs, Quint replay and mutants.
These remain unchanged. Real processes establish stream and filesystem
behavior. No new task, model, production, dependency or GraphQL test edits.
