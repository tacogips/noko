# Agentquota independent checks — stage open

## Public consumer field assertions — stage open

The separately compiled consumer now asserts both Claude windows, their
durations, used and remaining percentages, hit flags and reset presence,
the earliest reset, freshness and 125 cents normalized to 1.25 USD. It also checks remaining
percentage, hit, unknown reset and freshness for the identical Gemini and
Antigravity payload. Both response and real process transports are exercised,
and the complete published outcome must equal `read`. Debug and optimized
consumer builds and runs exited 0; the complete command output and final
status for the final fixture are `.raven/agentquota-terra-consumer-credit.log`.

Before these consumer-only assertions, the independent `check.py` rerun
exited 0 against the current production process loop, including all 18 process
fixtures in each mode, 1,008 Lean/Odin admission comparisons per mode, one
allocation failure, dependency checks and three replay controls. The complete
log and status are `.raven/agentquota-terra-rerun.log`, with detailed logs in
`.raven/quota-check.2y_lk0vl/`. This does not establish the full Q1–Q8 matrix,
exhaustive allocation or mutation coverage, or the short-budget post-EOF
regression. RC3 and RC4 remain partial; CLI, GraphQL and restart are separate
pending consumer joins. The exact source and exclusion mappings and P6 lines
and corrections remain recorded in `implementation.md` and `review.md`.
No command or review gate has accepted the stage.

The foreground `mise run test` was interrupted during the AI CLI gate after
several minutes without new output. The owned session exited 130; captured
output and status are `.raven/agentquota-terra-fields-suite.log`. This is an
incomplete suite, not a pass. The earlier completed suite failed on the
sandbox-denied PDF Unix socket bind as recorded below.

## Duplicate acquisition after cancellation — failing independent regression

`test_duplicate_acquire_after_running_cancellation` distinguishes a ticket
cancelled while pending from one cancelled after physical claim. The reviewed
design-review.md explicitly requires `Cancelled` for the former and
`Already_Claimed` for the latter, including after settlement. The test calls
the public `acquire` operation and checks the original claim remains owned
until its cancelled settlement. Both duplicate calls currently return
`Cancelled`: `claim` checks the cause before checking whether it was claimed.
The terminal phase alone does not distinguish a pending cancellation from a
settled claimed ticket. This is a production contract failure, left for the
implementation lane; the reviewed design and proof are unchanged.

Debug and optimized tracked, vetted package runs each exited 1, with 52 tests
and one failing test: `.raven/agentquota-duplicate/none.log` and
`.raven/agentquota-duplicate/speed.log`. The repeated Raven model check exited
1 because `model.qnt` is missing: `.raven/agentquota-duplicate/model.log`.
These are package checks only, providing partial RC3/RC4 fencing evidence;
the model, replay, differential, allocation and mutation gates and Q1–Q8
consumer matrix remain open. CLI, GraphQL and restart remain separate pending
joins. Source mappings, exact replacement IDs and fixtures, P6 historical
lines 903 and 1162 and corrections 969 and 1221 remain in `implementation.md`.
Neither command nor independent review has accepted this stage.

The foreground `mise run test` was interrupted after the design gate stopped
producing output; the Python wrapper ended in `KeyboardInterrupt` without a
numeric suite status. Captured output is `.raven/agentquota-duplicate/suite.log`;
it is incomplete and is not a passing suite check. The terminal session ended.

## Claude malformed response retry — acceptance false

`test_claude_public_rejects_bad_measurements` drives `begin`, `acquire`,
and `read` with empty data, negative, exponent and quoted utilization,
an invalid calendar reset, malformed sibling window, invalid credit values,
and trailing input. Each must return `Malformed` without a snapshot. This is
package evidence for error atomicity, not the Q1 external fixture consumer.
The debug and optimized package tests each passed 31 tests, exit 0; commands,
seeds and complete logs are `.raven/agentquota-terra-claude/none.log` and
`.raven/agentquota-terra-claude/speed.log`. The repeated Raven model check
exited 1 because `model.qnt` is missing; complete log
`.raven/agentquota-terra-claude/model.log`.

The foreground `mise run test` exceeded 120 seconds and returned 124;
`.raven/agentquota-terra-claude/mise-test.log` contains its captured output
and final wrapper status. It is not a passing suite check. The run used the
checkout-hashed scratch directory from `scripts/odin_paths.py` under
`/private/tmp/noko-odin-build`.

RC3 and RC4 retain only partial package fencing evidence. Codex, Gemini,
Antigravity, Muse and Kiro decoding, the owned process bridge, external Q1–Q8
fixtures, model and production replay, Lean/Odin differential cases, allocation
failures and pristine-mutant-restored controls remain open. CLI, authenticated
GraphQL and durable restart are separate pending consumer tests. The exact
replacement IDs, source paths, P6 historical lines 903 and 1162 and later
corrections 969 and 1221 remain recorded in `implementation.md`. No command
or review gate has accepted this stage.

## Public acquisition failure-path retry

`acquire_test.odin` now independently exercises the public response path for
five typed provider failures, the 65536/65537-byte boundary, a stale Gemini
ticket after selecting Antigravity, and a transport mismatch. It checks that
failures publish no measurement and that the current selection survives a
stale acquisition. A 65536-byte successful reply currently returns Malformed
because decoding is absent; this is evidence of the current implementation,
not acceptance of a valid provider response.

With vet, one test thread, memory tracking and project custom attributes,
both `-o:none` and `-o:speed` completed 16 tests with exit 0. Complete logs:
`.raven/agentquota-terra3/none.log` and `.raven/agentquota-terra3/speed.log`.
The prior failing `.raven/raven quint check odin/agentquota/model.qnt` was
repeated and exited 1: the file is missing. Complete log:
`.raven/agentquota-terra3/model.log`. These are package checks only; Q1–Q8,
real external consumer and process fixtures, model and production replay,
Lean/Odin differential vectors, allocation failures and mutation controls
remain open. In particular, RC3 and RC4 are not closed; CLI, authenticated
GraphQL and restart coverage remain separate pending consumer tests. The
source map, replacement IDs, fixtures and P6 historical lines and corrections
are recorded in `implementation.md` and `design.md`.

`mise run test` was terminated at the 60-second foreground limit during the
design gate and exited 1; subsequent tasks did not run. The complete captured
output and status are in `.raven/agentquota-terra3/mise-test.log`. This is not
a passing suite check.

## Latest independent increment

`normalize_test.odin` additionally checks rejection of empty and duplicate
windows, the exact percentage hit boundary, a credit-only reset, epoch-zero
reset, and freshness at and beyond the maximum age. These exercise private
production helpers, not provider decoding or an external consumer.

Both `mise exec -- odin test odin/agentquota -vet`, with `-o:none` and
`-o:speed` respectively, single-threaded memory tracking and the project
custom attributes, completed 9 tests with exit 0. Complete logs including
the final status are `.raven/agentquota-terra/none.log` and
`.raven/agentquota-terra/speed.log`. The first preliminary wrapper run passed
its tests but failed to record its status because `status` is read-only in
zsh; the two recorded runs corrected the wrapper.

The foreground `mise run test` retry was interrupted after the AI CLI check
produced no output for more than two minutes; process inspection was denied
by the sandbox. The session ended on SIGINT, with no captured numeric exit
status. Its partial output is `.raven/agentquota-terra/mise-test.log`; this
is not a passing suite check. The prior completed suite failure remains below.
The model, production replay, differential and mutation controls remain open;
no proof or review gate was changed or accepted.

The existing public production boundary implements admission, selection, pending
cancellation, revoke and read only. The approved acquisition, two physical slots,
provider decoders and process driver do not exist. Consequently Q1–Q8, an
external consumer, offline fixtures, production replay, Quint model, differential
Lean/Odin checks, allocation failure controls and pristine/mutant/restored controls
remain unimplemented and cannot be reported as passing. The approved proof and
design have not been modified. `.raven/noko-agentquota-check.log` was absent.

`admission_test.odin` independently checks all route/source pairs, invalid,
unsupported, denied, clock-error and expired admission with the current selection
preserved, mismatched ticket cancellation, repeated cancellation, A → B → A,
serial exhaustion and repeated revocation. These tests do not exercise running
cancellation, expired grants during acquisition, reset semantics or physical
cleanup. Those remain pending production operations and the consumer fixtures.

| Check | Result | Complete log |
| --- | --- | --- |
| `mise exec -- odin test odin/agentquota -vet -debug -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -custom-attribute:raven_checked,raven_wrap -out:.raven/agentquota-test/debug` | exit 0 | `.raven/agentquota-test/debug.log` |
| Same command with `-o:speed` and output `speed` | exit 0 | `.raven/agentquota-test/speed.log` |

Both runs use `ODIN_BUILD_ROOT=/private/tmp/noko-odin-build`, the checkout-hashed
root returned by `python3 -B scripts/odin_paths.py`, and a private run directory
for TMPDIR, TMP and TEMP. Binaries and logs remain under `.raven`. The package
checks do not establish RC3 late-result fencing or RC4 ownership transfer;
CLI, authenticated GraphQL and durable restart tests remain separate pending
consumer joins. The source mapping, replacement IDs, P6 historical lines and
corrections, and individual fixture gaps are in `implementation.md`.

`mise run test` exited 1: the existing PDF CLI check failed at
`odin/pdfcli/tests/check.py:248` when the sandbox denied an AF_UNIX socket
bind (`PermissionError: [Errno 1] Operation not permitted`). Later suite tasks
were not run. The complete foreground log, including final status, is
`.raven/agentquota-test/mise-test.log`. This is not a stage acceptance result.

## Slot failure-path retry

Two additional tests exercise the actual private production claim, checkpoint and
finish operations. They reject changed owner, serial, route, account, generation
and grant ID, an invalid slot index, and a duplicate physical return; the
original current owner can still finish. They also exercise exact-budget
timeout, regressing monotonic clock, first-stop latching and revocation while a
slot remains owned until its stale return. This is partial package evidence for
RC3 and RC4, not the pending external Q6–Q8 consumer or process coverage.

The foreground commands `mise exec -- odin test odin/agentquota -vet -o:none`
and the same with `-o:speed`, both with single-threaded tracking,
`ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, and the project custom attributes,
completed 13 tests, exit 0 each. Complete logs with exit status are
`.raven/agentquota-terra2/none.log` and `.raven/agentquota-terra2/speed.log`.
The original failing command `.raven/raven quint check
odin/agentquota/model.qnt` was rerun and exited 1 because the model remains
missing; complete log `.raven/agentquota-terra2/model-check.log`. No model,
replay, differential, allocation-failure or mutation gate has passed. No
acquisition or provider fixture has been added, and stage acceptance remains
open. CLI, authenticated GraphQL and restart checks remain separate pending
consumer joins; source mappings, exact exclusion IDs and P6 corrections remain
in `implementation.md`.

The fresh foreground `mise run test` completed with exit 1 at the unrelated
`test:cliargs` Quint checks: the Rust evaluator reported QNT516, release v0.8.0
not found and fetch failed. The complete log including final status is
`.raven/agentquota-terra2/mise-test.log`. Later suite tasks did not run; this
is not a passing suite or an agentquota acceptance gate.

## Failure precedence and cleanup retry

Two new independent package tests exercise production decisions. The response
case checks mismatched ticket before oversize, oversize before provider status,
and expired grant before reply inspection. The settlement case checks each of
lost, overrun and reap_failed, including cleanup flag retention, slot release,
and zero snapshot on failure. These are partial RC3/RC4 package checks; they do
not establish concurrent consumer or process cleanup behavior.

The foreground debug and optimized Odin package commands with vet, memory
tracking, one test thread and project custom attributes each passed 21 tests,
exit 0. Complete logs: `.raven/agentquota-terra4/none.log` and
`.raven/agentquota-terra4/speed.log`. The foreground model check exited 1 because
`odin/agentquota/model.qnt` is missing; complete log
`.raven/agentquota-terra4/model.log`. `mise run test` exceeded its 60-second
limit during the design gate, exit 124, complete captured output and status
`.raven/agentquota-terra4/mise-test.log`; this is not a passing suite check.

The provider decoders, process bridge and external fixture consumer remain
production dependencies. Q1–Q8, model, production replay, Lean/Odin
differential cases, allocation-failure tests and pristine/mutant/restored
controls remain open. No command or review gate accepted this stage. CLI,
authenticated GraphQL and restart tests remain separate pending consumer
joins. See `implementation.md` for source paths, exact replacement IDs and
fixtures, RC mapping and P6 historical lines and later corrections.

## Timestamp boundary retry

`time_test.odin` now independently checks leap-century and invalid calendar
cases, offset date rollover, fractional milliseconds, epoch crossing and
malformed zone or suffix inputs against the production RFC3339 converter.
This is a private package helper; provider parsing and unknown-reset behavior
through a consumer remain pending. RC3 late-return fencing and RC4 ownership
transfer remain partial package evidence, not end-to-end recovery coverage.

The foreground `mise exec -- odin test odin/agentquota -vet` commands with
`-o:none` and `-o:speed`, one test thread, bad-memory failure and project custom
attributes each passed 23 tests, exit 0. Complete command and status logs are
`.raven/agentquota-terra5/none.log` and `.raven/agentquota-terra5/speed.log`.
The retried `.raven/raven quint check odin/agentquota/model.qnt` exited 1
because the model is absent; complete log `.raven/agentquota-terra5/model.log`.
`mise run test` exceeded the 60-second foreground limit in the design gate,
exit 124; complete captured log `.raven/agentquota-terra5/mise-test.log`. It
is not a passing suite check. Scratch used the checkout-hashed root returned
by `scripts/odin_paths.py` under `/private/tmp/noko-odin-build`.

The production response decoders, process bridge and public fixture consumer
remain absent. Q1–Q8, model, production replay, Lean/Odin differential cases,
allocation failures and pristine-mutant-restored controls remain open. CLI,
authenticated GraphQL and restart coverage are separate pending joins. Source
mapping, exact replacement IDs and their fixtures, P6 historical lines 903 and
1162 and later corrections 969 and 1221 are retained in `implementation.md`.
No command or independent review gate has accepted the stage.

## Ticket identity retry — acceptance remains open

`test_response_ticket_fields_are_independently_fenced` exercises the public
`begin`, `acquire`, and `read` operations. It changes owner, serial, route,
account, generation, source, transport and grant ID independently in the
echoed response, expecting `Mismatched_Response` and no published measurement.
This is package-level RC3/RC4 fencing evidence, not a process, restart, CLI or
GraphQL consumer test. It does not establish provider decoding.

The debug and optimized commands with vet, one thread, tracking allocator and
project attributes each passed 26 tests, exit 0. Complete logs and exact commands:
`.raven/agentquota-terra-latest/none.log` and
`.raven/agentquota-terra-latest/speed.log`. The original Raven check was rerun;
it exited 1 because `odin/agentquota/model.qnt` is absent:
`.raven/agentquota-terra-latest/model.log`. Model, production replay,
Lean/Odin differential, allocation failure and semantic mutation controls are
still missing. No independent command or review gate has accepted the stage.

`mise run test` exceeded its 90-second foreground limit and the wrapper
returned 124; `.raven/agentquota-terra-latest/mise-test.log` records captured
output and status. It is not a completed suite pass. The isolated HOME also
produced Lean toolchain configuration errors. The required six-route external
consumer, process fixtures, Q1–Q8, reset polling, Gauge comparison, CLI,
authenticated GraphQL and durable restart remain pending. The source mapping,
exclusion IDs and P6 chronological corrections are in `implementation.md`.

## JSON structure boundaries — acceptance remains false

`json_structure_limit_boundaries` exercises the actual private production
validator at nesting depth 8 and 9, decoded key lengths 64 and 65, and object
sizes 32 and 33, plus an escaped duplicate key. This is a package-level Q8
increment; the validator is not connected to acquisition and this is not
provider or public consumer evidence. RC3 and RC4 retain only the partial
fencing tests recorded above. CLI, authenticated GraphQL, restart and reset
polling remain separate pending consumer joins. Source references, exact
excluded IDs, assigned fixtures, P6 historical lines and corrections remain
in `implementation.md`.

The foreground debug and optimized package tests, with vet, one test thread
and bad-memory failure, passed 28 tests each, exit 0. Exact commands, seeds and
complete logs: `.raven/agentquota-terra-structure/none.log` and
`.raven/agentquota-terra-structure/speed.log`. The original Raven check exited 1
because `model.qnt` is missing: `.raven/agentquota-terra-structure/model.log`.
The full `mise run test` exceeded the 120-second foreground limit, exit 124;
`.raven/agentquota-terra-structure/mise-test.log` is incomplete and is not a
passing suite. Scratch was resolved using `scripts/odin_paths.py` under
`/private/tmp/noko-odin-build`; only the private run directory was removed.

Provider decoders, process bridge, public fixture consumer, model and production
replay, Lean/Odin differential checks, allocation failure injection and
pristine-mutant-restored controls remain open. No command or review gate has
accepted this stage.

## Codex public failure paths — acceptance remains false

`codex_independent_test.odin` exercises production `begin`, `acquire`, and
`read` with a reversed-field WHAM response containing two equal-duration
windows, a known reset alongside an unknown reset, an exhausted secondary
window and independent credit fields. It also checks empty input, an invalid
second window, disagreeing reset forms, duration overflow and missing credit
flags return Malformed without publishing a partial snapshot. This is package
evidence, not the separately compiled Q2 fixture consumer; it does not cover
two different known overlapping reset values or a process fixture.

Foreground `mise exec -- odin test odin/agentquota -vet` with `-o:none` and
`-o:speed`, one thread, bad-memory failure and project custom attributes passed
35 tests each, exit 0. Complete logs and seeds are
`.raven/agentquota-terra-codex/none.log` and
`.raven/agentquota-terra-codex/speed.log`. The retried Raven model check exited
1 because `model.qnt` is missing, complete log
`.raven/agentquota-terra-codex/model.log`. The foreground `mise run test` was
interrupted during the design gate after approximately 53 seconds; it has no
recorded numeric exit status. Captured output is
`.raven/agentquota-terra-codex/mise-test.log`, and it is not a suite pass.

The independent model, production replay, Lean/Odin differential checks,
allocation-failure tests, pristine-mutant-restored controls, process bridge,
other provider decoders and external six-route fixtures remain open. RC3 and
RC4 have partial package fencing only; CLI, authenticated GraphQL and restart
remain separate pending consumer tests. `implementation.md` records the exact
replacement IDs, consumers and unresolved fixtures, source mapping and P6
historical lines 903 and 1162 with later corrections 969 and 1221. The archived
Codex Rust decoder's session directory search is replaced by an explicitly
supplied historical record, and Riela's process admission outcome remains
pending at the owned bridge. No command or review gate has accepted this stage.

## Gemini and Antigravity independent response cases — stage open

`gemini_independent_test.odin` exercises the actual public `begin`, `acquire`
and `read` paths for both route identities with literal 0% and 100% remaining,
unknown reset, disabled-only data, invalid second row, conflicting reset forms
and wrong product. It checks that failures publish no partial snapshot. These
are package tests and do not establish the Q3 separately compiled consumer or
its process fixture. Both modes passed 38 tests with vet, tracking and one
thread: `.raven/agentquota-terra-gemini/none.log` and
`.raven/agentquota-terra-gemini/speed.log`, exit 0 each. The independent Raven
check exited 1 because `model.qnt` is absent:
`.raven/agentquota-terra-gemini/model.log`. The independent model, production
replay, Lean/Odin differential tests, allocation failures and pristine-mutant-
restored controls remain missing; the proof remains unchanged.

The comparison source N `crates/ai-agents/noko-ai-agents/src/utilities/usage/gemini.rs`
checks product and fraction and uses the same two named durations. N
`impl-plans/active/muse-04-unified-usage.md` proposes status-file watching and
fallback; the reviewed design replaces these with host-supplied response bytes
or a pinned explicit bridge. The latter is not implemented or tested. R
`impl-plans/process-admission-deadline.md` and
`Sources/RielaAdapters/LocalProcess.swift` require prelaunch checks and owned
cleanup, still pending Q7. Source roots, all exact exclusion IDs with their
consumer fixtures and unresolved outcomes, and the relevant capability and
CLI/deferred decisions are recorded in `implementation.md` and `design.md`.
RC3 late-result and RC4 ownership-transfer package evidence remains partial;
CLI, authenticated GraphQL, restart and two-poll reset are separate pending
consumers. P6 server line 903 preceded owned ingress 905 and correction 969;
plugin line 1162 preceded recovery 1171 and correction 1221. No command or
review gate has accepted this stage.

The foreground `mise run test` completed with exit 1 after 937 seconds: the
existing PDF CLI check at `odin/pdfcli/tests/check.py:248` was denied its
AF_UNIX socket bind (`PermissionError`). Later suite tasks did not run. The
complete output and final status are `.raven/agentquota-terra-gemini/mise-test.log`.
This is not a passing suite or an agentquota acceptance gate. Scratch used the
checkout-hashed directory returned by `scripts/odin_paths.py` under
`/private/tmp/noko-odin-build` and the private run directory was cleaned up.

## Independent Muse response retry — acceptance false

`muse_independent_test.odin` adds literal Q4 checks through public
`begin`/`acquire`/`read`: three separately encoded window aliases, default
window durations, explicit zero versus `server_sent_no_usage`, the absent
first reset alongside a known weekly reset, the missing-auth, unauthorized
and throttle outcomes, conflicting aliases, empty data, negative usage, and
atomic rejection of a malformed second row. These are package tests, not the
separately compiled Q4 consumer or real process fixture. They do not exercise
concurrent cancellation, supersession while decoding, or the process boundary.

N `.raven/durable/evidence.zayfb42e/noko/impl-plans/active/muse-04-unified-usage.md`
and `crates/ai-agents/noko-ai-agents/src/utilities/usage/muse.rs` describe the
historical route: the latter fabricated two zero windows for no usage. The
reviewed replacement returns Missing instead; the new test checks that outcome.
R `.raven/durable/evidence.zayfb42e/riela/impl-plans/process-admission-deadline.md`
requires prelaunch expiry/cancellation checks and owned cleanup; the current
process bridge is unavailable and Q7 remains open. The source paths, exact
excluded IDs, fixtures and unresolved outcomes are retained in
`implementation.md` and `design.md`; no exclusion is inherited. RC3 late
results and RC4 ownership transfer still have only partial package evidence.
CLI, authenticated GraphQL, restart, reset polling and Gauge comparisons remain
separate pending consumer joins. P6 server journal line 903 precedes owned
ingress 905 and correction 969; plugin line 1162 precedes recovery 1171 and
correction 1221.

Foreground Odin tests with vet and bad-memory tracking passed 42 tests in both
`-o:none` and `-o:speed`, exit 0; complete logs are
`.raven/agentquota-terra-muse/none.log` and
`.raven/agentquota-terra-muse/speed.log`. The Raven check exited 1 because
`odin/agentquota/model.qnt` is missing; complete log
`.raven/agentquota-terra-muse/model.log`. The model, production replay,
Lean/Odin differential vectors, allocation-failure checks and
pristine-mutant-restored controls remain open. No command or review gate has
accepted the stage.

The foreground `mise run test` wrapper timed out after 180 seconds and
recorded exit 124 in `.raven/agentquota-terra-muse/suite.log`; the suite did
not complete and this is not a pass. Scratch used the checkout-hashed path
resolved by `scripts/odin_paths.py` under `/private/tmp/noko-odin-build`.

## Independent Kiro response matrix — acceptance false

`kiro_independent_test.odin` drives the production public `begin`, `acquire`
and `read` operations using literal synthetic text: SGR-colored plan credits
plus bonus, trial credits, zero capacity with absent and explicit zero percent,
valid leap-day reset, invalid date, unterminated escape, NaN and duplicate plan
rows. It checks route/account identity, selected units, exhaustion, reset and
atomic non-publication on malformed input. These are package tests, not the
separately compiled Q5 consumer or process fixtures. Both vet and bad-memory
tracked package builds passed 45 tests: `.raven/agentquota-terra-kiro/none.log`
and `.raven/agentquota-terra-kiro/speed.log`, final exit 0 for each.

The historical Noko implementation at
`.raven/durable/evidence.zayfb42e/noko/crates/ai-agents/noko-ai-agents/src/utilities/usage/kiro.rs`
selects plan credits before a fallback, treats zero capacity as exhausted and
parses an optional reset; the reviewed replacement uses strict malformed-input
rejection. The Riela source
`.raven/durable/evidence.zayfb42e/riela/impl-plans/process-admission-deadline.md`
requires prelaunch admission and owned in-flight cleanup, which remains untested
and unavailable in production. The source map, exact excluded IDs and assigned
consumer fixtures remain in `implementation.md` and `design.md`; no exclusion
is inherited. RC3 and RC4 have partial package fencing evidence only. CLI,
authenticated GraphQL, restart, reset polling and Gauge comparison remain
separate pending consumer joins. P6 server line 903 precedes corrections 905 and
969; plugin line 1162 precedes corrections 1171 and 1221.

The original independent Raven check was rerun and exited 1 because
`odin/agentquota/model.qnt` is missing; complete log
`.raven/agentquota-terra-kiro/model.log`. Production replay, Lean/Odin
differential checks, allocation failure injection and pristine-mutant-restored
controls remain absent; the reviewed proof is unchanged. No command or review
gate accepted the stage.

The foreground `mise run test` was interrupted with SIGINT during the design
gate; no numeric exit status was returned or recorded. Captured output is
`.raven/agentquota-terra-kiro/suite.log`; it is incomplete and is not a pass.

## Receipt clock admission retry — acceptance false

The public response acquisition regression case checks a transient monotonic
regression exactly at receipt, followed by recovery, yields Clock_Error and
publishes no snapshot. The receipt and stop decision now occur under the reader
lock. RC3/RC4 evidence is still package-level only. Both foreground Odin tests
with vet and bad-memory tracking passed 46 tests, exit 0: complete commands,
seeds and logs are `.raven/agentquota-receipt/none.log` and
`.raven/agentquota-receipt/speed.log`. The process bridge, external six-route
fixtures, model, replay and independent acceptance gates remain open; CLI,
GraphQL and restart tests remain pending separate consumers. Source mappings,
exclusion decisions and P6 history are retained in `implementation.md`.
The package dependency helper passed, exit 0, and lists only
`odin/agentquota` and `vendor/miko/process`:
`.raven/agentquota-receipt/deps.log`. The model check failed, exit 1,
because `odin/agentquota/model.qnt` does not exist:
`.raven/agentquota-receipt/model.log`. Neither result accepts the stage.

The foreground `mise run test` completed with exit 1 after 1144 seconds.
The unrelated PDF CLI test at `odin/pdfcli/tests/check.py:248` was denied an
AF_UNIX socket bind (`PermissionError`); later tasks did not run. Complete log
and final status: `.raven/agentquota-receipt/suite.log`. This is not a suite
pass or stage acceptance.

## Independent Codex session response — acceptance false

`session_independent_test.odin` exercises public `begin`, `acquire`, `read`
and `cancel` with an explicit session observation, a relative reset and a
synthetic clock. It asserts stale freshness, account identity, window and
reset values, poisons the borrowed input after acquisition, and verifies that
selecting a different account supersedes the old ticket without changing the
previously returned value. This is package-level RC3 evidence, not a process,
CLI, GraphQL or restart consumer test. RC4 physical ownership transfer remains
only partially covered by package tests.

Foreground `mise exec -- odin test odin/agentquota -vet -o:none` and the same
command with `-o:speed`, both with bad-memory tracking and one test thread,
passed 47 tests each, exit 0. Complete commands' output and statuses are in
`.raven/agentquota-terra-session/none.log` and
`.raven/agentquota-terra-session/speed.log`. The rerun
`.raven/raven quint check odin/agentquota/model.qnt` failed, exit 1, because
the model is missing; complete log `.raven/agentquota-terra-session/model.log`.
Production replay, Lean/Odin differential checks, allocation-failure injection,
pristine-mutant-restored controls and independent review remain open.

The historical Noko plan and specification are respectively
`.raven/durable/evidence.zayfb42e/noko/impl-plans/active/muse-04-unified-usage.md`
and `.raven/durable/evidence.zayfb42e/noko/design-docs/specs/design-muse-acp-and-unified-usage.md`;
`crates/ai-agents/noko-ai-agents/src/utilities/usage/codex.rs` anchors session
relative resets to the original observation. The reviewed replacement takes
an explicit session record instead of scanning session files. Riela's
`.raven/durable/evidence.zayfb42e/riela/impl-plans/process-admission-deadline.md`
requires prelaunch admission and cleanup; the process bridge and its fixtures
remain missing. The exact exclusions, replacement consumers, fixtures and
unresolved outcomes remain in `implementation.md`; none is inherited. P6
server line 903 is corrected by 905 and 969, and plugin line 1162 by 1171 and
1221. CLI, authenticated GraphQL, reset polling and restart are separate pending
consumer joins. No command or review gate has accepted this stage.

The foreground `mise run test` retry was interrupted with SIGINT during the
design checks; the Python wrapper ended with `KeyboardInterrupt` and did not
record a numeric suite exit status. Captured output is
`.raven/agentquota-terra-session/suite.log`; it is incomplete and is not a
passing check. The prior completed suite failure remains recorded above.

## Independent six-route public consumer increment — acceptance remains false

`consumer/main.odin` is a separately compiled consumer of the production public
API. Its literal offline cases exercise Claude OAuth, Codex WHAM, Gemini and
Antigravity status, Muse allowance and Kiro text through both response and owned
process transports. `consumer/bridge.sh` supplies the process replies. It checks
route, account, generation, source and transport identity, an expected window
percentage, the first window's reset presence, publication through `read`, and
cleanup flags. The cases are deliberately a small subset of Q1–Q5 and Q7: they
do not test exact argv/environment/cwd, process races, all reset and unit
boundaries, or the complete provider error matrix. The consumer uses a
monotonic clock and a bounded acquisition budget. This is not evidence for
CLI, GraphQL or restart consumers.

The independently compiled consumer completed with exit 0, complete log
`.raven/agentquota-terra-process/consumer.log`. Debug and optimized package
checks passed 48 tests each with vet and memory tracking, exit 0, complete logs
`.raven/agentquota-terra-process/debug.log` and `speed.log`. The repeated
`.raven/raven quint check odin/agentquota/model.qnt` exited 1 because the model
is missing: `.raven/agentquota-terra-process/model.log`. The `mise run test`
run was interrupted during the design gate after 72 seconds; its wrapper did not
record a numeric status. Captured output is
`.raven/agentquota-terra-process/suite.log`. This is not a completed suite check.
An earlier interrupted compilation also has no complete exit status; it was
replaced by the successful consumer run above.

The reviewed invariant is that identity and authority stay attached to the
selected ticket, and publication follows physical settlement. This consumer
checks successful identity preservation but does not establish concurrent
ownership or late-result fencing. RC3 and RC4 remain partial package evidence;
Q6–Q8 race and failure cases, named Quint model tests, production replay,
Lean/Odin differential cases, injected allocation failures and pristine-mutant-
restored controls remain open. The source paths, exact excluded IDs and their
consumer fixtures, alternatives and unresolved decisions are in `design.md` and
`implementation.md`; no exclusion is inherited. P6 server line 903 precedes
owned ingress 905 and correction 969; plugin line 1162 precedes recovery 1171
and correction 1221. Service acceptance and CLI, authenticated GraphQL and
durable restart coverage are separate pending joins. No command or review gate
has accepted this stage.

## Codex session public consumer

The separately compiled consumer now checks Codex session using both a borrowed
response and a real offline bridge. It asserts the stale result, hit, 18000-second
window and reset at 61000 ms, with identity preserved. Build and execution both
exited 0; complete log `.raven/agentquota-session-consumer.log`. This is a subset
of Q2; the Q1–Q8 matrix, model, replay and independent gates remain incomplete.

Foreground `mise run test` exited 1 after the cliargs Quint tests reported
QNT516 fetching evaluator release v0.8.0. Complete log, including final exit
status: `.raven/agentquota-session-mise-test.log`. It is not a passing suite.

## Freshness boundary package test — acceptance remains false

`freshness_independent_test.odin` exercises the production public response API
for Codex WHAM with a synthetic receipt at 1000 ms. At age 100 ms the
measurement is Fresh; at 101 ms it is Stale. A known reset exactly at receipt
is Stale, while an absent reset stays absent; in all three cases an explicit
100% hit remains set. Both debug and optimized `odin test odin/agentquota -vet`
with bad-memory tracking and one test thread passed 49 tests, exit 0. Complete
logs are `.raven/agentquota-freshness/none.log` and `speed.log`. This is a
package check and a narrow Q8 increment, not an external process fixture.
The current Raven model check exited 1 because `model.qnt` is missing; complete
log `.raven/agentquota-freshness/model.log`. Production replay, Lean/Odin
differential checks, allocation failures, Q1–Q8 and semantic negative controls
remain open. RC3 and RC4 have partial package evidence only; CLI, authenticated
GraphQL and restart coverage are pending separate consumers. The exclusion IDs,
fixtures and unresolved outcomes remain listed in design.md; P6 server line
903 is corrected by 905 and 969, and plugin line 1162 by 1171 and 1221.
No command or review gate has accepted this stage.

The foreground `mise run test` was interrupted with SIGINT after no further
output during adapter design checks; its Python wrapper ended in
`KeyboardInterrupt` without recording a numeric suite status. Captured output
is `.raven/agentquota-freshness/suite.log`; this is incomplete and is not a
passing suite check.

## Independent process exit consumer — acceptance remains false

The separately compiled `consumer/main.odin` now uses `consumer/bridge.sh.fail`
to exercise five real process failures after each child writes plausible quota
bytes. Exit codes 10, 11, 12, 13 and 42 must produce Missing_Auth,
Unauthorized, Rate_Limited, Unsupported and Temporary respectively; the public
outcome contains no windows or credits, `read` retains the failure, and cleanup
reports no loss, reap failure or overrun. The existing seven route/source pairs
continue through response and process transports. Build and consumer execution
both exited 0; complete log `.raven/agentquota-failure-consumer.log`. This is a
narrow Q7 consumer check, not proof of process race behavior or all Q1–Q8.

The reviewed invariant is atomic publication only after successful owned process
settlement. Noko's historical `impl-plans/active/muse-04-unified-usage.md`,
`design-docs/specs/design-muse-acp-and-unified-usage.md`, and
`crates/ai-agents/noko-ai-agents/src/utilities/usage/runner.rs` under
`.raven/durable/evidence.zayfb42e/noko/` describe a command runner and provider
normalization; the reviewed replacement uses an explicitly authorized bridge.
Riela `impl-plans/process-admission-deadline.md` and
`Sources/RielaAdapters/LocalProcess.swift` under
`.raven/durable/evidence.zayfb42e/riela/` inform prelaunch admission and owned
cleanup. These archived sources are evidence only. `references.tsv` rows 18 and
182 and `riela.tsv` row 673 map to those roots. RC3 and RC4 retain partial
package fencing evidence; this test checks neither concurrent cancellation nor
ownership transfer. The existing exact exclusion IDs, replacement consumers,
fixtures and unresolved outcomes remain in `design.md` and `implementation.md`;
none is inherited. P6 server line 903 precedes 905 and correction 969; plugin
line 1162 precedes 1171 and correction 1221. CLI, authenticated GraphQL, reset
polling and durable restart remain separate pending consumer joins.

Model and production replay, Lean/Odin differential checks, allocation failure,
pristine-mutant-restored controls, process races and independent review remain
open. Only the command and review gates may accept this stage.

The original Raven model command was repeated and exited 1 because `model.qnt`
is absent; complete log `.raven/agentquota-failure-model.log`. The foreground
`mise run test` was interrupted during adapter checks after the offline Noko
consumer passed. Its Python wrapper terminated with `KeyboardInterrupt` and did
not record a numeric suite status. Captured output is
`.raven/agentquota-failure-suite.log`; this is an incomplete check, not a pass.
Scratch used a private run directory under the checkout-hashed path returned by
`scripts/odin_paths.py`; only that run directory was removed.

## Failure precedence regression — acceptance false

The public response API now retains a detected Unauthorized or Malformed result
when the grant expires at the final settlement sample. The reviewed invariant
is that the first detected failure stays latched; supersession and a previously
latched cancellation still win. The new regression runs both cases through
begin, acquire and read, and asserts no snapshot publication. Debug and
optimized package tests passed 51 tests each with memory tracking and vet,
exit 0; complete command and output log `.raven/agentquota-precedence-test.log`.
This does not establish the independent process race fixtures, model/replay or
any consumer join. RC3 and RC4 remain partial, the exact exclusion IDs and
fixtures in implementation.md remain open, and P6 server 903 corrected by 905
and 969 and plugin 1162 corrected by 1171 and 1221 require separate consumer
checks. CLI, GraphQL and restart coverage remain pending.

The foreground `mise run test` was interrupted by SIGINT after several minutes
without output in dependency checks. Its Python wrapper ended with
`KeyboardInterrupt` and no numeric suite status. Captured log:
`.raven/agentquota-precedence-suite.log`; this is an incomplete check, not a
pass. The session reached terminal exit. The previously recorded independent
model check failed on the missing `model.qnt`; no command or review gate has
accepted the stage.

## Public claim and reselection retry — acceptance false

`claim_independent_test.odin` exercises the public response API after a
successful claim, verifies duplicate acquisition leaves the published value
unchanged, and reselects account A after B. Both old tickets are fenced and
only the new A ticket publishes. This is a sequential package test; it does
not establish the Q6 concurrent process race or physical cleanup behavior.

Foreground tracked `odin test` with `-vet`, `ODIN_TEST_THREADS=1` and
`ODIN_TEST_FAIL_ON_BAD_MEMORY=true` passed 53 tests in both `-o:none` and
`-o:speed`, exit 0. Complete command and output logs are
`.raven/agentquota-terra-recheck/public.log` (the debug command completed;
the initial speed command was interrupted) and
`.raven/agentquota-terra-recheck/speed.log` (completed speed retry).
The required foreground `mise run test` was interrupted with SIGINT after
no further output during adapter checks; its wrapper recorded no suite exit
status in `.raven/agentquota-terra-recheck/suite.log`. It is not a pass.

The independent gate first returned `{"passed": false}` after the design
recheck rejected a missing workflow session ID (inner exit 2; wrapper exit 0):
`.raven/agentquota-terra-recheck/gate.log` and the initial gate log. The retry
with `RIELA_WORKFLOW_EXECUTION_ID=noko-agentquota-session-1` was interrupted
during the proof recheck; `.raven/noko-agentquota-check.log` contains partial
output and has no final status. Neither attempt accepted the stage. The model,
production replay, Lean/Odin differential checks, allocation failures,
pristine-mutant-restored controls and the complete Q1–Q8 consumer matrix remain
open. RC3/RC4 are partial package evidence; CLI, GraphQL and restart tests are
separate pending joins. P6 server line 903 and later corrections 905 and 969,
and plugin line 1162 and corrections 1171 and 1221, remain separate service
gates. The source and exact exclusion/consumer mappings in the stage report
remain unresolved; no exclusion is inherited.

## Failure latch transition test — stage remains open

`latch_independent_test.odin` calls the production claim, failure latch,
cancel, begin, finish and read decisions. It checks a detected Unauthorized
failure survives a later cancellation attempt and expiry, retains cleanup
flags without publishing a snapshot, and that a superseded Rate_Limited
owner releases only its own slot without changing the new selection. This
is deterministic package-level RC3/RC4 evidence, not a physical process
cleanup rendezvous or a restart test.

The debug and optimized package checks with vet, bad-memory failure and one
thread each passed 54 tests, exit 0. Exact commands, seeds and complete logs:
`.raven/agentquota-latch-independent/none.log` and `speed.log`. The Raven
model check exited 1 because `odin/agentquota/model.qnt` is missing; complete
log `.raven/agentquota-latch-independent/model.log`. The model, production
replay, Lean/Odin differential, allocation failures, semantic negative controls,
complete Q1–Q8 consumer matrix and command and review gates remain open.
The physical cancellation-during-cleanup fixture is still required. CLI,
GraphQL and restart are separate pending joins. The source paths, replacement
IDs and unresolved fixtures are recorded in `implementation.md`; P6 server
line 903 and corrections 905 and 969, and plugin line 1162 and corrections
1171 and 1221 remain separate service gates. No acceptance is claimed.

The foreground `mise run test` was interrupted with SIGINT after the adapter
consumer passed 14 cases and subsequent checks stopped producing output. The
wrapper ended with `KeyboardInterrupt` and did not record a numeric suite
status. Its captured output is `.raven/agentquota-latch-independent/suite.log`;
it is incomplete and is not a passing suite check. The terminal session exited.

## Cleanup uncertainty settlement regression — stage remains open

`cleanup_independent_test.odin` exercises the production claim and finish
decisions for each of lost, overrun and reap-failed cleanup, with both an
otherwise successful candidate and a malformed candidate. It checks the
terminal read, preserved flag and empty snapshot. This is a deterministic
package test, not an injected operating-system reap failure or a physical
cancellation-during-cleanup race. It provides partial RC3/RC4 evidence;
CLI, GraphQL and restart coverage remain separate pending consumer joins.

Tracked Odin tests with vet passed 55 tests in both debug and optimized
modes, exit 0: `.raven/agentquota-cleanup-independent/none.log` and
`.raven/agentquota-cleanup-independent/speed.log`. The Raven model check
exited 1 because `model.qnt` is absent:
`.raven/agentquota-cleanup-independent/model.log`. Foreground `mise run test`
was interrupted after output stopped at the adapter design gate; the terminal
exited 130. `.raven/agentquota-cleanup-independent/suite.log` is incomplete
and is not a pass. Model, production replay, Lean/Odin differential,
allocation failures, mutation controls, complete Q1–Q8 fixtures and the
independent command and review gates remain open. P6 server line 903 and
corrections 905 and 969, and plugin line 1162 and corrections 1171 and 1221,
remain separate service gates. No stage acceptance is claimed.

## Independent process allocation failure — stage remains open

`allocation_independent_test.odin` injects a failing context allocator into
production `acquire` for a valid process grant. It observes exactly one
allocation attempt, Out_Of_Memory, an empty snapshot, a terminal read and
Already_Claimed on retry. A second case expires the grant before setup and
observes Expired_Grant with zero allocation attempts. This is a package
check, not an independent physical launch marker or exhaustive allocation
and process cleanup test. RC3 and RC4 remain partial; CLI, GraphQL and
restart coverage remain separate pending consumers.

Foreground Odin tests with vet, bad-memory failure and one thread passed
57 cases in each mode, exit 0. Full commands and seeds are in
`.raven/agentquota-allocation-independent/none.log` and `speed.log`.
The foreground Raven model check exited 1 on missing `model.qnt`, complete
log `.raven/agentquota-allocation-independent/model.log`. The foreground
`mise run test` was interrupted, exit 130, after its adapter consumer
reported 14 cases in each mode; `.raven/agentquota-allocation-independent/suite.log`
is incomplete and is not a suite pass. The model, production replay,
Lean/Odin differential, full allocation and semantic mutant controls, Q1–Q8
consumer matrix, and independent command and review gates remain open.
P6 server line 903 and corrections 905 and 969, and plugin line 1162 and
corrections 1171 and 1221, remain separate service gates. No stage acceptance
is claimed.

## Two-slot pressure regression — acceptance remains false

`slots_independent_test.odin` drives production begin, claim, finish, cancel and
read decisions through A → B → A. Two superseded acquisitions retain distinct
slots; a third claim returns Busy and remains retryable. Returning A releases
only its slot, C claims it, B's stale failure leaves C unchanged, and cancel
prevents C's success from publishing. This deterministic package test gives
partial RC3/RC4 ownership evidence; it does not exercise actual concurrent
process cleanup.

The foreground commands `mise exec -- odin test odin/agentquota -vet -o:none
-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1
-out:.raven/agentquota-terra-slots/none` and the equivalent `-o:speed` command
with output `speed` passed 58 tests each, exit 0. Complete output and seeds:
`.raven/agentquota-terra-slots/none.log` and `speed.log`. The original model
check `.raven/raven quint check odin/agentquota/model.qnt` exited 1 because the
model is missing; complete log `.raven/agentquota-terra-slots/model.log`.
Model, production replay, Lean/Odin differential cases, exhaustive allocation
failures, pristine-mutant-restored controls, the full Q1–Q8 consumer matrix and
command and review gates remain open. CLI, GraphQL and restart coverage remain
separate pending joins. P6 server line 903 and corrections 905 and 969, and
plugin line 1162 and corrections 1171 and 1221, remain separate service gates.
The exact exclusion IDs and unresolved fixtures remain in `implementation.md`;
none is inherited.

The foreground `mise run test` was interrupted with SIGINT after progressing
through the design, Miko, cliargs and adapter checks; terminal exit 130.
`.raven/agentquota-terra-slots/suite.log` is incomplete and is not a suite pass.
The terminal process exited. Scratch used a private run directory below the
checkout-hashed root returned by `scripts/odin_paths.py`.

## Independent overlapping reset check

`test_public_overlapping_windows_keep_unknown_reset` uses the public response
acquisition and read operations with two Codex WHAM windows of equal duration.
The first has a known future reset; the second has no reset and is exhausted.
The result retains both rows, unknown reset, hit and fresh disposition. This is
package-level Q2 evidence, not the complete external Q1–Q8 consumer matrix.
The foreground tracked debug and optimized tests each passed 60 tests, exit 0:
`.raven/agentquota-terra-reset/none.log` (seed 132489498757113) and
`.raven/agentquota-terra-reset/speed.log` (seed 132563755146620). The earlier
independent gate remains failed on missing `model.qnt`, exit 1,
`.raven/noko-agentquota-check.log`; replay, differential and mutant controls
are still missing. RC3/RC4 have partial package fencing evidence only; CLI,
GraphQL, reset polling and restart remain separate consumer checks.
The direct foreground `.raven/raven quint check odin/agentquota/model.qnt`
was rerun and exited 1 because the file is missing; complete log
`.raven/agentquota-terra-reset/model.log`.
The foreground `mise run test` stopped producing output at adapter dependency
inspection and was interrupted with SIGINT. The owned terminal session exited
130 after its Python wrapper raised KeyboardInterrupt; the suite's own exit
status was not recorded. `.raven/agentquota-terra-reset/suite.log` is incomplete
and is not a passing check.

## Independent C1 public-boundary retry — stage open

The Kiro public fixture matrix now sends UTF-8 U+0085 and U+009F after a
valid quota row. Both must return Malformed with no published measurement;
this checks the decoder fix through begin, acquire and read. Tracked, vetted
package checks passed 60 tests in each of `-o:none` and `-o:speed`, exit 0:
`.raven/agentquota-terra-current/package.log`. The Raven model check exited 0
in `.raven/agentquota-terra-current/model.log`; the five named Rust-backend
runs exited 0 in `.raven/agentquota-terra-current/model-runs.log`.

`check.py` exited 0 in `.raven/agentquota-terra-current/check.log`: 1,008
Lean/Odin admission decisions per mode, the current public consumer, the
single injected process allocation failure, dependency checks, and three
pristine/mutant/restored replay controls passed. Its per-command evidence is
in `.raven/quota-check.1cwabmrf/`. This is not complete Q1–Q8 coverage:
physical cancellation and cleanup races, complete consumer field and boundary
matrix, exhaustive allocation failures, and broader differential and mutation
coverage remain open. The model and probe cover bounded response transitions,
not OS process ownership. No stage or journey acceptance is claimed.

The source, replacement IDs and unresolved fixtures remain in
`implementation.md`: Noko references rows 18 and 182 and provider Rust
sources under `.raven/durable/evidence.coml7r_q/noko/`; Riela row 673 and
`Sources/RielaAdapters/LocalProcess.swift` under the corresponding `riela/`
root. The host-authorized bridge replaces implicit probing. RC3 and RC4 have
partial package evidence only. P6 server line 903 precedes 905 and correction
969; plugin line 1162 precedes 1171 and correction 1221. CLI, GraphQL, reset
polling and restart remain separate pending consumer joins.

The foreground `mise run test` exited 1 after 1625.84 seconds at
`odin/pdfcli/tests/check.py:248`: the sandbox denied its AF_UNIX socket bind
with `PermissionError: [Errno 1] Operation not permitted`. Complete output and
final status are `.raven/agentquota-terra-current/suite.log`. Later suite tasks
were not run, so this is not a passing suite or stage gate.

## Independent Kiro CRLF boundary — stage open

The public response consumer now checks a 1,024-byte Kiro content line followed
by CRLF and a valid credit row, and the same fixture with 1,025 content bytes.
The former publishes the expected credit measurement; the latter returns
Malformed with an empty snapshot. The public read returns the terminal outcome.
Both vetted, memory-tracked package modes passed 63 tests, exit 0; complete
commands, seeds and output are in `.raven/agentquota-terra-boundary/package.log`.
The foreground `check.py` exited 0 in `.raven/agentquota-terra-boundary/check.log`:
1,008 Lean/Odin admission decisions, public consumer and 18 physical race
fixtures per mode, one allocation failure and replay controls. The per-command
logs are in `.raven/quota-check.azk20d7d/`. These checks do not close B1–B6,
the short-budget post-EOF regression, exhaustive allocation and mutation
coverage, or the independent command and review gates.

The source and exclusion map in `implementation.md` and `review.md` remains
open: Noko references 18 and 182, provider Rust sources, Riela row 673 and
`Sources/RielaAdapters/LocalProcess.swift` under
`.raven/durable/evidence.coml7r_q/`; host-authorized bridge replaces implicit
probing. No exclusion or journey is inherited or closed. RC3 and RC4 have
partial package and process evidence. P6 server 903 precedes 905 and correction
969; plugin 1162 precedes 1171 and correction 1221. CLI, GraphQL, reset
polling and restart remain separate pending consumer joins.

The foreground `mise run test` was interrupted by SIGINT after its design
checks were still progressing. The terminal wrapper exited 1 on
`KeyboardInterrupt`; it did not record the suite subprocess status. Captured
output is `.raven/agentquota-terra-boundary/suite.log`, incomplete and not a
passing suite. The terminal session reached exit. The prior completed suite
failure on sandbox-denied AF_UNIX bind remains documented above.

## Held-pipe retry — stage remains open

The focused `mise exec -- python3 -B odin/agentquota/check.py` completed
with exit 0 in `.raven/agentquota-terra-pipe-check.log`; its detailed logs
are under `.raven/quota-check.rzrh69o9/`. Both builds passed the 18 current
process race fixtures, including held pipe and early EOF, and the existing
admission, dependency and replay checks. The debug race binary was built
before the subsequent process-loop resampling edit; the optimized binary was
built after it. A separate post-edit vetted, memory-tracked debug package run
passed 63 tests, exit 0, seed 139671834680053, complete log
`.raven/agentquota-terra-pipe-package.log`. These are not full Q1–Q8 coverage
or stage approval. The prior source, exclusion, RC3/RC4 and P6 mappings remain
open as recorded in implementation.md; CLI, GraphQL and restart are pending.

The repeat foreground `mise run test` was interrupted during unrelated design
checks after the previous complete run had already established a sandbox-denied
AF_UNIX bind in PDF CLI tests. Its Python wrapper ended on KeyboardInterrupt;
the suite subprocess status was not recorded. The terminal session exited.
`.raven/agentquota-terra-pipe-suite.log` is incomplete and is not a pass. The
previous completed failure and full log are recorded in the C1 retry above.
