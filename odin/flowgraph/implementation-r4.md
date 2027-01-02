# Implementation R4

Single fixture expectation change in `tests/check.py`: `esc-dup-step-transitions` now expects `unsupported` instead of `duplicate_key`.

Reason: the first violation in a scan takes precedence. An inline `transitions` on a Step is forbidden, so the first occurrence is reported as unsupported and the later duplicate is never seen.

No other expectations, cases (76+), or files were changed. The compiler and tests were not run; the test role follows.
