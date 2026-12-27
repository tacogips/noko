# Calendar credentials after a retry wait

Design for `cbe14e32e48da0d6880bed230b7c63e154a91712`. The defect is in the Calendar change consumer. Keep the existing expectations.

## Evidence before implementation

With release mode unset, `mise exec -- python -B scripts/migration/run_checks.py --jobs 1 build:http-tls` exited 0. This prepared TLS only. Complete log at `.raven/checks.3ul8kc3w/builds.log`.

A focused offline probe used a scratch copy of the Calendar driver with a deterministic clock and synchronous pause actions, importing the unchanged checkout packages. A single `odin test` invocation with `-vet -o:none -keep-executable -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` produced the executable (exit 0). The fixture entry ran put/run in child processes with private homes, using check.py Run, Case, loopback TLS, synthetic writer grants and EVENT. The wire comparison **exited 1**. Complete log at `.raven/calendar-baseline.aif50gdg/probe.log`. Two earlier setup attempts exited 2 before comparisons (initializer context and discarded executable, respectively). Logs at `.raven/calendar-baseline.fveh_a9r/probe.log` and `.raven/calendar-baseline.sczwkmjv/probe.log`. All log paths are relative to this checkout.

At Unix time 1800000000, expiry was 61 seconds away except in the fresh control. A complete 429 with Retry-After 1 recorded exactly [1000] ms and advanced time one second. Every row had **zero token requests**. All repeated bodies matched. The driver output and non-credential files passed the fixture canary scan.

| Pause or second answer | Observed exit and Calendar sends | Required exit and Calendar sends |
| --- | --- | --- |
| Exactly 60 seconds left | 0, original twice | 0, original then refreshed |
| 61 left after waiting | 0, original twice | same |
| Replace writer login during wait | 0, original twice | 4, original once |
| Token endpoint set to deny | 0, original twice, denial never reached | 4, original once |
| Cancel in pause | 130, original once | same |
| Drop second answer | 7, original twice | 7, original then refreshed |

## Cause and authority

`odin/cmd/noko/calendar_darwin.odin:52` reaches `odin/connectors/calendar/run.odin:440–455`. The initial lease is correct. At lines 398–410 a successful Wait immediately returns unfinished. Lines 428–435 call send again with the same lease. Only Renew calls the bound replacement at lines 295–305. This explains the missing exchange, bypassed denial and continued use of a displaced login. The dropped answer is already classified correctly at lines 375–385 and 422. Its failure is the credential used **before** losing that answer. The long-lived grants in `tests/calendar/check.py:160–161,301–348` exercise delay and delivery independently of expiry. Their assertions remain valid.

The inclusive margin comes from `a5e62e1:design-docs/specs/design-aiagents-acp.md:811`, G8 in `docs/migration/noko-google-auth.md:70` and `odin/connectors/auth/decide.odin:173–185`. Only zero expiry or strictly more than 60 seconds remaining permits ordinary reuse. After each permitted wait the next send requires a successful acquisition at the new time, bound to the original login and authorized for the same Calendar operation. Even a still-fresh cached lease cannot establish that the login remains current.

Calendar C1–C5 and the transition and cancellation rules in `docs/migration/noko-calendar.md:61–65,171–181,244–246` and `docs/migration/parity-integrations.md:141` still govern delivery. The Quint invariant `safe` in `odin/connectors/calendar/change.qnt` covers once, no_send_in_doubt, honest and bounded. It does not establish token freshness. Reacquisition can terminate a permitted continuation early and cannot create a send transition. Three waits and one reactive 401 renewal still permit at most five Calendar sends. Token exchanges do not count as Calendar sends. A lost answer remains terminal.

## Production change

Change only `odin/connectors/calendar/run.odin`.

1. Generalize the private renew helper to take an explicit rejected generation (u64). Snapshot the current lease.login by value before auth.lease_destroy. Call `google.lease(env.google_env, p.account, {.Calendar, needed_access(p)}, rejected, login)`. The first lease supplies the binding. By induction every successful replacement has that same login. Pass even a zero login as a present binding. Google checks the stored scope policy and binding (google/google.odin:732–755, auth/store_darwin.odin:504–507,543–547,566–588), including under the refresh lock. Leave refresh decisions and serialization there.
2. Keep failure cleanup of the candidate, store the exact status in env.sign_in and leave the caller's lease empty. On success move the candidate into the empty slot and clear the source. The defer at line 446 owns the final lease. Never use the borrowed token from line 402 after replacement. Keep response cleanup on every return.
3. In change_once Wait, retain the existing wait and cancellation result first. On successful wait acquire through that helper with rejected **0**. Failure returns `.Sign_In, true` through existing Google reporting at lines 95–98. Only success returns `.Ok, false`. Apply this to every Wait, including transient unsent and permitted 403 delays. No local expiry arithmetic, extra sleep or fallback to the old bearer.
4. Both existing 401 callers (read_loop:361 and change_once:409) pass the generation of the lease just refused, evaluated before destruction. Preserve their guards. Never reset Change, consume its renewed flag for expiry, rebuild the plan or regenerate the request ID. Leave Done, change_next, shared auth, grants, dependencies, models, proofs, mutation controls and workflows unchanged. No cross-command deduplication.

## Regression fixtures

- In `tests/calendar/driver/main.odin` extend Config and the existing now and pause callbacks (lines 29–39,63–71). Opt in to a fixed Unix second and a one-shot pause action. Default to the current clock and existing pause recording. For these rows require 1000 ms, advance the fixed second by one with overflow checked, then synchronously perform the selected action before returning true. For cancellation call transport.cancel on the existing flag so wait checks it. For replacement use the existing put path on the same store and account with writer scopes, a distinct stdin grant and expiry due at wake. Check put success and release locally owned grant secrets after use. Keep secrets out of config, logs and arguments. No watcher timing, new threads or new grants to hosts.
- In `tests/calendar/check.py` add a named case in CASES for the first five rows and append the dropped-answer row **after** the existing checks in lost_answer. Use a shared row helper with a fresh put per row, per-row token request deltas and the existing teardown and scan. Keep case names and original assertions. The replay_unknown mutant must still raise the original lost_answer/create/repeated observation first. A separate lost case would change the exact failure set required by mutants.py. Keep renewed_once and its stub intact.
- Use the probe sequence above with expiry T+61 or T+62. Assert one pause [1000], first POST with original bearer, and compare method, full path including query and raw body including the same generated requestId across sends. For a due success require one POST /token using the initial refresh grant after the pause and before POST two (observe the pause marker and first request count in the token handler). Require the returned bearer on POST two, exact success output and no third call. Check secrets via boolean comparisons with safe labels. Fresh success requires zero token connections and the original bearer twice. Keep reader_never_writes and the same needed_access policy on acquisition.
- For a swapped login require exit 4 AUTH_REQUIRED with replacement reason and zero token connections, even though the new writer is due. Also exercise replacement while the original is still fresh to catch a cached freshness shortcut. For denial answer the sole original-login exchange with HTTP 400 invalid_grant and require exit 4 AUTH_REQUIRED and the sign-in-again reason. Cancellation requires exit 130 CANCELLED and zero exchanges. All three stop at one original POST with empty stdout. For lost delivery use reply(close=True) after the refresh and a success sentinel for any third send. Require exactly two authorized POSTs, one exchange, empty stdout and exit 7 OUTCOME_UNKNOWN with the existing UNKNOWN message. Preserve redaction on every path.
- Include a mixed positive sequence of 429, 401, success at the boundary. Expect one wait, two exchanges and three identical changes using successive bearers. This detects expiry consuming the reactive allowance or rejecting the wrong generation. Keep the existing repeated-401 and retry-limit controls.

## Verification

Before changing production, capture the focused failing rows against the unchanged consumer using the scratch fixture procedure above or the new driver with check.py case selecting the new case and lost_answer. Reuse matching evidence. Use private HOME and scratch per AGENTS.md, inherited internal roots, loopback only, ODIN_CHECK_RELEASE unset and scripts/check_modes.py. Use odin check for type-only probes. Keep binaries and logs under .raven. Record final exits and complete log paths, including negative results.

On the sealed implementation commit run once through the completion verifier:

```sh
unset ODIN_CHECK_RELEASE
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:calendar verify:safety
```

Retain package boundaries, Quint checks and production replay, unit counts, loopback and CLI cases, exact mutants and safety checks. These gates remain pending. The coordinator owns --all at integration.
