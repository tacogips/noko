# Renew a due Drive lease before continuing

Base `cbe14e32e48da0d6880bed230b7c63e154a91712`. Both failures belong to the Google Docs consumer. The existing checks have valid expectations and lack a clock transition between successful requests.

## Evidence on the unchanged consumer

I ran a focused offline probe with the scoped Python TLS servers and a scratch copy of the driver. The driver used the case directory's marker in `google.Env.now`. The initial time was 1700000000 and expiry was 1700000061. The server created the marker before returning page one or the upload Location, advancing time to 1700000001. Fresh controls omitted the marker. Each case used a private HOME and fixture credentials. No product source was copied or patched.

| Scenario | Observed resource bearer indices | OAuth POSTs | Command result |
| --- | --- | --- | --- |
| Fresh, either path | 0, 0 | 0 | exit 0 |
| Due, either path | 0, 0 | 0 | exit 0 |
| Due with replacement login or configured grant refusal, either path | 0, 0 | 0 | exit 0, 74 bytes for pages or 8 for upload |
| Due then one 401, either path | 0, 0, 1 | 1 | exit 0 |
| Due then final 503 or disconnect | 0, 0 | 0 | exit 5, OUTCOME_UNKNOWN, empty stdout |

The second GET used the encoded cursor and empty body. The single final PUT used the session target, `bytes 0-2/3` and `abc`. The refusal server never saw a refresh. The ambiguous writes already had the correct delivery outcome. Their bearer was wrong.

Complete logs relative to this checkout, with terminal exits:

- `mise exec -- python -B scripts/migration/run_checks.py --jobs 1 build:http-tls --report .raven/completion/drive-prep.json` exited 0 for prerequisite preparation only. See `.raven/checks.sgedysqe/builds.log` and the report.
- Scratch setup attempts exited 1 at `.raven/completion/freshness.j39y711G` (missing vendor link), `.raven/completion/freshness.FOxlvhBs` (init calling convention), and `.raven/completion/freshness.mbCkPIa0` (test executable removed before use). None measured the consumer.
- `.raven/completion/freshness.OJcuN9aw` records the completed probe. The scratch `odin test` with `-keep-executable`, fatal bad memory and `check_modes.tool()` exited 0. The Python comparison exited **1** with ten mismatches and two passing fresh controls. The probe checked the baseline wire shape and compared bearer indices, refresh counts and exit codes. The full regression assertions below remain implementation work.

## Cause and invariant

The historical requirement is in `git show a5e62e1:design-docs/specs/design-aiagents-acp.md` line 811. G8 in `docs/migration/noko-google-auth.md:70` and `odin/connectors/auth/decide.odin:173–185` require renewal at equality. For an active cached lease with expiry E, reuse is allowed exactly when E is zero or E is strictly more than 60 seconds beyond the sampled Unix time. The clock comes from `odin/cmd/noko/googledocs_darwin.odin:128`.

- **Pages.** `odin/connectors/googledocs/run.odin:597–604` acquires once. At lines 397–398 and 415–417 each accepted continuation enters the same fetch with a new URL. Lines 279–288 send immediately and renew only after rejection. A successful first page can therefore leave the next GET using a due token. The swap case at `tests/google_docs/check.py:227–243` already sent page two before changing login. Lines 291–304 and 575–608 cover paging, 401 and initial expiry separately.
- **Uploads.** `odin/connectors/googledocs/upload.odin:137–156,175–185` opens a session and calls the same fetch for each part, including after a 308. Neither Location nor acknowledged offset establishes bearer freshness. The first PUT can already be due. `tests/google_docs/write_check.py:381–466` covers ranges, reactive renewal and ambiguous delivery without moving the clock. Sending first and waiting for a 401 cannot protect a write that succeeds or loses its answer.

Preserve read D4–D5 and write W1–W4 (`docs/migration/noko-gdocs-write.md:76–87,286–307`). Each continuation must use a fresh cached lease or obtain one bound to the first login before sending. A failed acquisition sends zero resource requests for that continuation. Proactive acquisition consumes no reactive attempt. Only a 401 permits one repeat of the same logical request. The upload transition and its proof inputs stay unchanged.

## Production change

Change only `odin/connectors/googledocs/run.odin`. Add a zero-initialized boolean to the private Session at lines 38–43 indicating that a fetch has already started. On entry to fetch, before `renewed := 0` and outside its retry loop, do the following.

1. The first fetch uses the lease just acquired at line 599. Mark the session as started. For each subsequent fetch, take E from `s.lease.expires_at` and g from `s.env.google`. If `E != 0 && E - auth.EXPIRY_MARGIN <= g.now(g.ctx)`, call `session_lease(s, 0)` once. This follows `odin/connectors/gmailcli/gmailcli.odin:120–124`. Stored expiries are nonnegative (`auth/record.odin:62`), so subtraction is safe even for E below 60 and avoids overflowing the clock. Zero means no expiry.
2. Return `{}, o` immediately on non-Ok. Lines 55–65 already destroy the prior lease, pass the original login, account and operation need, propagate cancellation or sign-in failure, and install only a successful lease. Zero means no generation was rejected. Shared acquisition can reuse a concurrent same-login refresh and rechecks admission under lock (`auth/store_darwin.odin:543–550,583–588`). Never force refresh or clear the binding. Keep one session owner and its deferred destruction. No access-token borrow crosses renewal.
3. Leave the loop, including mutant branches, unchanged. A real 401 destroys its response and renews with the sent generation once. A new lease from acquisition is used directly, with no repeated preflight loop. Each later page or part samples again. No new timer, retry, store inspection on fresh reuse, or change to dry-run or first-use ordering.
4. The existing page rollback at lines 391–398 and output reset at 609–613 discard any accumulated pages. Upload returns before processing another acknowledgement. Preserve `outcome_of` at lines 234–247 and the existing sign-in mapping in `reply.odin:319–324,371–376`. A failed preflight is a sign-in or cancellation outcome. Lost final replies and 503 remain uncertain. Do not restart the session, probe delivery or resend.

## Regression specification

In `tests/google_docs/driver/main.odin`, extend Config with an optional case-local clock marker path. At line 124 keep real Unix time when unset. When configured, use the two fixed times above based on marker existence. Use a separate marker from cancellation. No call counters, sleeps, production switches or additional threads.

Share the clock and observation helpers from `tests/google_docs/check.py` with `tests/google_docs/write_check.py`. Register page and upload scenarios in their respective CASES lists except for the three scenarios assigned to existing cases below. Use the existing put and observe APIs with reader or WRITER_SCOPES as appropriate. Set the marker synchronously in the first API handler before replying. For swap, finish `another_sign_in` with the same scopes before replying. For refusal, script OAuth HTTP 400 with `invalid_grant`. Keep secrets on stdin and in memory, compare with private assertions and never print headers, session URLs, grants or bodies.

### Preserve the exact mutation observations

The first design assigned too many independent case names. `tests/google_docs/mutants.py:109–125` runs every registered case except shipped for each mutant, also for the write table via `write_mutants.py:180`. `tests/connector_base/evidence.py:469–476` compares the entire failure map. An extra failing case breaks the gate even when the original observation is correct. Keep the harness and its expectations unchanged.

- **Page with two 401s.** Append this scenario inside `check.renewed` after the existing always-refused credit and refusal assertions at `check.py:596–600`. The extra retry in `run.odin:27–33` must still stop that case at `renewed/always-refused/requests`, the sole failure for `retry_twice` in `mutants.py:18`. Clean runs continue through the new exact trace and refusal assertions. The upload two-401 scenario remains independent in the write suite.
- **Final PUT with disconnect and final PUT with 503.** Append both scenarios inside `write_check.upload_refused` after the existing cancellation assertion at `write_check.py:505`. This preserves the earlier last-500 credit at lines 486–490. Treating Last as Part at `run.odin:237–247` changes both new outcomes too. The sole failure for `last_as_part` must remain `upload_refused/last-500/code` as specified in `write_mutants.py:27`. Clean runs must exercise both new failures separately.

For each appended scenario create a fresh `Case(c.run, unique_name)` in a helper with a distinct directory, clean store, independent request history and token counter starting at zero. Run the scenario and its canary scan, and always close the child case in `finally`. Propagate failures to the enclosing case. Leave the original case's scan and teardown intact. Never branch on the mutant or catch a credited failure to continue. Include `renewed` and `upload_refused` in the respective focused case selections.

### Wire and output assertions

Order all captured requests across OAuth and every API host by their recorded monotonic time. Assert exact host, method, target, one authorization value per resource, body and counts. Each refresh is an intervening OAuth POST to `/token` with REFRESH_FORM and no resource bearer. Assert the complete trace, including absence of unexpected hosts or retries.

- **Pages** use `files list --page-all`, GET `/drive/v3/files`, answer `{"nextPageToken":"a+/=&b","n":1}`, then GET `/drive/v3/files?pageToken=a%2B%2F%3D%26b`. Both bodies are empty. Return `{"n":2}`. Require the exact newline-terminated envelope with null nextPageToken and both original objects in order.
- **Upload** use `upload_args` with `abc`. Assert the Drive POST to UPLOAD_TARGET with the exact metadata bytes from `upload`, length 3 and existing content types. Return `opened()`. Require the Drive PUT to SESSION_PATH with exactly `bytes 0-2/3`, no Content-Type and unchanged bytes. Require the exact final JSON plus newline on success. Also exercise a tick after a 308 acknowledging byte 0 with the clock held fresh through the first PUT. Require one refresh before the remaining PUT with `bytes 1-2/3` and `bc` on the same session.

For both paths apply the following expectations. Numbers denote the fixture bearer indices and R denotes one validated OAuth exchange.

| Case | Exact order | Result |
| --- | --- | --- |
| Hold at 61 seconds, also zero expiry | 0, 0 | exit 0, exact success, empty stderr |
| Advance to 60 | 0, R, 1 | same success |
| Replace login at boundary | 0 | exit 4 AUTH_REQUIRED with replaced message, no OAuth |
| Refuse refresh at boundary | 0, R | exit 4 AUTH_REQUIRED with login guidance |
| Due then 401 then success | 0, R, 1, R, 2 | identical continuation replayed once, exit 0 |
| Due then two 401s | 0, R, 1, R, 2 | exit 4 AUTH_REQUIRED, no third attempt |
| Upload only, disconnect after receiving PUT or reply 503 | 0, R, 1 | exactly one PUT, exit 5 OUTCOME_UNKNOWN and UNKNOWN message |

Use `reply(close=True)` for the disconnect. Every failure requires empty stdout, one mapped error and no success or partial output. Retain the canary scan across both streams and all noncredential files. Keep all current cases, mutation credits and checks intact.

## Verification boundary

Implement the driver and regression cases first. Capture the failing focused cases against unchanged run.odin before the production edit, then compare the same cases after it. Use the scoped driver and the existing `check.py case` and `write_check.py case` selectors for focused probes with private HOME and scratch directories. Keep binaries under .raven. Resolve the private run root with `mise exec -- python -B scripts/odin_paths.py` before changing HOME. Use inherited internal roots, unset ODIN_CHECK_RELEASE, take modes from scripts/check_modes.py and use odin check for type checking alone. Build only for execution. Record complete logs and terminal exits.

Run the sealed slice once through the foreground runner:

```sh
unset ODIN_CHECK_RELEASE
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:gdocs-read verify:gdocs-write verify:safety
```

Preserve dependencies, package checks, runtime cases, Lean vectors, proofs and mutation controls. Reserve the full suite for coordinator integration. Only this design and the four named consumer and fixture files are in scope. No shared auth, grants, policy, transport, upload algorithm, dependencies, harness, workflow or ledger changes.
