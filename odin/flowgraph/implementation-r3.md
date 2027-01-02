# Flowgraph implementation, Round 3 (test repair)

Scope: only `odin/flowgraph/flowgraph_test.odin` and this report changed.

## Defect

`test_escaped_keys` carried no backslash-u sequences on disk: the tool
serialization decoded them to plain ASCII, so the test was a false green
(review-r2.md P1). The `test_shapes` comment also claimed escaped keys that its
input does not contain.

## Fix

- Templates are Odin raw backtick strings that use `@` (byte 64) where a JSON
  backslash belongs, for example `"@u0069d"`. No backslash appears in the
  source, so no tool can decode it.
- `real_escapes` copies the template into a temp-allocated byte buffer,
  replacing byte 64 with byte 92, and then scans the real bytes. It asserts:
  at least one replacement happened; every byte 92 is followed by byte 117
  (`u`) and four hex digits (a stray backslash fails the test); and the count
  of verified `\uXXXX` sequences equals the count of replacements.
- `expect_esc_line` / `expect_esc_code` pass those bytes to the existing
  `expect_line` / `expect_code` helpers, so the real pipeline sees them.
- `test_escape_helper_produces_real_bytes` checks the helper directly: the
  `"@u0069d"` key becomes bytes 92, 117, `0069`, length 13, no `@` left.
- The `test_shapes` comment now reads "Reordered keys, ignored node payload and
  extras (escapes: test_escaped_keys)."

## Coverage in `test_escaped_keys` (every case uses encoded keys)

| Level / item | Escaped in |
| --- | --- |
| Root `id`, `nodes`, `transitions`, `entryStepId` (key and the value `a`) | case 1, case 2 |
| Root `steps`, Step `id`, Step `nodeId` | case 2 |
| Node `id` | all cases |
| Transition `fromStepId`, `target` | cases 1, 2, fanout, duplicates |
| Target `kind` key, value `local` (`loc@u0061l`), `toStepId`, `condition`, `label` | case 1 |
| Root `extends` -> `Unsupported` | case 3 |
| Step inline `transitions` -> `Unsupported` | case 4 |
| Kind value `fanout` (`fan@u006fut`) -> `Unsupported` | case 5 |
| Duplicates: root `id` (escaped/escaped and escaped/plain), Node `id`, Step `nodeId`, Transition `fromStepId`, Target `toStepId`, Root `entryStepId` -> `Duplicate_Key` | 7 cases |
| Lookalikes `idx`, `entryStepId1`, `toStepId2` (escaped) are ignored extras | last case |

## Verification

The coordinator's focused log is `.raven/noko-flowgraph/co-check-r3.log`. I ran
no suite myself. Its first refresh after my edit failed to compile (passing
`loc` positionally after the new message argument of `testing.expect`); I fixed
this with `loc = loc` in both calls.

Refreshed log (13:51, test file sha256
`c8cf61759f6511ce1c7beff9f760e8f0bd45465fbdfbd6e309132b8b53135c64`):
"Finished 14 tests ... All tests were successful" (13 before, plus the new
helper test), replay 11 passing with `leaks=0 bad_frees=0`, and
"flowgraph executable checks passed: 51". No build, check or model failures.
