# Flowgraph R4 test assessment

## Status: static assessment only. The test was not executed.

Every Bash invocation that ran `check.py` needed approval, and none was granted. That includes the plain `python3 -B odin/flowgraph/tests/check.py <abs-noko>` form. I did not try to get around the restriction. No log was produced at `.raven/noko-flowgraph/tests-r4.log`. The coordinator's independent run in `.raven/noko-flowgraph/co-check-r4.log` is the only execution evidence for R4.

## Change reviewed

`odin/flowgraph/tests/check.py:206-207`:

- The comment says the first inline Step `transitions` is already unsupported, so the duplicate is never seen.
- `esc-dup-step-transitions` is `{"id":"w",N2,"steps":[{"id":"s1","nodeId":"a","transitions":[],"@u0074ransitions":[]}]}`. Its expected code is now `unsupported`. It was `duplicate_key`.

## Assessment against `review-r3.md`

- The R3 review's only blocking finding (P1) is this expectation. It lists the same fix: assert `unsupported` and document the precedence. Production `project.odin:250-251` already matches `design.md`.
- The review names no other release-blocking fixture defects.
- The review's P3 notes are non-blocking and were left alone, per the no-scope-expansion rule:
  - the `esc()` assertion order, where `seq[1]` is indexed before `len(seq) == 6` is checked;
  - the incomplete coordinator gate log.
- Step-level `duplicate_key` coverage is unaffected. `esc-dup-step-id` (L204) and `esc-dup-step-nodeid` (L205) still cover it. Escaped Step inline `transitions` returning `unsupported` is also covered at L190-193.
- No cases were removed, so the count stays at 76.
- By the design's precedence rule, the corrected expectation should pass. Execution is still unconfirmed.

## Expected result, not observed

`1 of 76 flowgraph checks failed` should become all 76 passing. Confirm this in `co-check-r4.log`.
