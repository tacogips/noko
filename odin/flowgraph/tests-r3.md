# Flowgraph tests, Round 3

Scope: only `odin/flowgraph/tests/check.py` and this report changed in this step.
`flowgraph_test.odin` was not touched (the R3 repair there is correct, below).

## Native test body (read-only confirmation)

`flowgraph_test.odin` uses `@` templates. `real_escapes` (line 242) swaps byte 64
for byte 92, and asserts that a swap happened, that every byte 92 is followed by
`u` plus four hex digits, and that the counts match.
`test_escape_helper_produces_real_bytes` (line 275) checks the helper directly.
Lines 289-305 are real encoded inputs for: root `id`/`nodes`/`transitions`/
`entryStepId`/`extends`, Step `steps`/`id`/`nodeId`/`transitions`, Transition
`fromStepId`/`target`, Target `kind`/value `local`/`toStepId`/`condition`/
`label`, `fanout`, seven duplicate cases and the lookalike case.

## Executable binary tests added to `tests/check.py`

A new `esc(tmpl)` helper turns `@` into `chr(92)`. It asserts: at least one `@`;
no `@` left; backslash count equals `@` count; each backslash starts a six-char
`\uXXXX` (byte 92, byte 117, four hex digits), checked on the encoded bytes.
Three self-test templates (`no at sign`, `x@y`, `x@u12`) must be rejected by it.
The old `\\u` cases in the file are untouched.

| Case | Expectation |
| --- | --- |
| `esc-steps-entry`: explicit steps, all keys escaped (Root `id`/`nodes`/`steps`/`transitions`/`entryStepId`, Step `id`/`nodeId`, Transition `fromStepId`/`target`, Target `kind`/`local`/`toStepId`/`condition`/`label`), entry value `s@u0032` | exit 0, entry `s2`, 2 steps, 1 transition, `s1` unreachable |
| `esc-steps-default-entry`: same, no entry | entry `s1` |
| `esc-implicit`: implicit steps, escaped entry value | entry `a` |
| `esc-step-inline-transitions` (empty and non-empty) | `unsupported` |
| `esc-extends`, `esc-fanout` (`fan@u006fut`) | `unsupported` |
| `esc-null-condition`, `esc-null-label` | `schema` |
| `esc-bad-entry` (`z@u007a`) | `invalid_entry` |
| Duplicates: root `id` (escaped/plain, escaped/escaped), root `steps`, Node `id`, Step `id`, Step `nodeId`, Step `transitions`, Transition `fromStepId`, Target `toStepId`, Target `condition`, root `entryStepId` | `duplicate_key` (11 cases) |
| `esc-lookalikes` (`idx`, `entryStepId1`, `toStepId2`, escaped) | ignored extras; exit 0, entry `a` |

## Evidence status (honest)

I could not run `check.py` myself: my shell calls to it needed approval and
were not granted, and I ran no suite. The expected values come from design.md
and review-r2.md (which reports the same cases passing through the binary). The
result is the coordinator's refreshed `.raven/noko-flowgraph/co-check-r3.log`.
At the time of writing it still showed the pre-edit "passed: 51"; the new count
should be higher than 51 (51 + 4 ok + 18 failing-input + 3 helper self-tests = 76). A line saying `flowgraph executable checks
passed: N` with N above 51 is the pass signal; any failure prints the case name.
