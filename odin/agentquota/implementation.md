# Implementation status — acceptance false

## Cleanup classification retry — acceptance false

After a clean process exit is observed, an unsuccessful reap previously
returned Temporary before decoding. `process.odin` now carries the decoded
candidate and cleanup flags to settlement, which reports Cleanup_Failed for an
otherwise successful result and preserves a detected document failure. An
unexplained missing reap is recorded as reap_failed. Injected physical reap
failure coverage remains outstanding; existing settlement tests cover the
classification, not the operating-system failure path.

The tracked debug package test passed 54 tests (exit 0). The foreground
`mise run test` reached the 180-second wrapper limit (exit 124), so it is
incomplete. Both commands and captured output are in
`.raven/agentquota-cleanup-retry.log`. Scratch used a Python TemporaryDirectory
under the checkout-hashed root resolved by `scripts/odin_paths.py`, with
`ODIN_BUILD_ROOT=/private/tmp/noko-odin-builds`. The attempted volume root was
denied by the sandbox. The latest independent gate remains failed on missing
`model.qnt` (`.raven/noko-agentquota-check.log`); production replay, Q1–Q8,
physical cleanup races, allocation and mutation controls and command and
review gates remain open. The source, exclusion, RC3/RC4 and P6 mappings below
remain applicable; CLI, GraphQL and restart are separate pending consumers.

The approved design and proof remain unchanged. `reader.odin` implements the
initial typed identity, route/source admission, copied process paths, ticket
selection, pending cancellation and revocation. `value.odin` declares the
bounded projection and read of the initial state. The public API is incomplete:
there is no acquire, physical slot ownership, decoder, process driver, complete
snapshot publication, consumer, fixtures or Q1–Q8 acceptance. Running-phase
handling must be completed against the two-slot contract before exposing it to
workers; the current selection storage alone cannot own superseded work.

The focused Odin test exercises expired admission, unchanged selection on
failure, cancellation, supersession and revoke. Its complete log is
`.raven/agentquota-implement/package-test.log` (exit 0). The package compiler
check log is `.raven/agentquota-implement/check.log` (exit 0). Neither is a
consumer gate or evidence of provider behavior. The full `mise run test` exited 1 in `odin/pdfcli/tests/check.py:248`:
the sandbox denied `sock.bind("s.sock")` with `PermissionError`. Complete
log: `.raven/agentquota-implement/mise-test.log`. Later suite tasks did not run. The initial attempt to create
scratch under the default checkout-hashed root was denied by filesystem policy;
the full-suite attempt uses `ODIN_BUILD_ROOT=/private/tmp/noko-odin-build` and
`python3 -B scripts/odin_paths.py`, with a private TemporaryDirectory.

## Source and replacement decisions

The source roots are `.raven/durable/evidence.zayfb42e/noko/` (N) and
`.raven/durable/evidence.zayfb42e/riela/` (R). `references.tsv` 18 and 182
map to N `design-docs/specs/design-muse-acp-and-unified-usage.md` and
`impl-plans/active/muse-04-unified-usage.md`; the six-route registry is N
`crates/ai-agents/noko-ai-agents/src/utilities/usage/mod.rs:189`, with adjacent
`claude.rs`, `codex.rs`, `gemini.rs`, `muse.rs`, `kiro.rs`. `riela.tsv` 76 and
673 map to R `design-docs/specs/design-open-model-provider-routing.md` and
`impl-plans/process-admission-deadline.md`; R
`Sources/RielaAdapters/LocalProcess.swift` supplies the process comparison.
Historical credential lookup, fallback and native handshakes are replaced by
host-supplied responses or an explicit bounded bridge, not inherited as
instructions. Observable decoder and process outcomes remain unverified.
`capabilities.tsv:595` subscription usage is open; row 291 workflow usage is a
separate consumer. `cli-differences.tsv` provides no subscription leaf.

No exclusion is inherited. Each following exact ID has an outstanding consumer
and fixture (Q identifiers refer to the approved design's independent fixtures):

| ID | Consumer and fixture | Outcome |
| --- | --- | --- |
| vemna-feature:agent-gateway.md:15. Tests (`Tests`) | external reader Q1–Q8 | pending |
| vemna-feature:agent-gateway.md:16. Conformance tooling (`scripts`) | reader Q3/Q6 wrong-route | pending |
| vemna-feature:agent-gateway.md:18. Documentation and project meta (not ported as code) | registry review Q1–Q5 | pending |
| vemna-feature:agent-gateway.md:Risks and hard parts | process consumer Q7 | pending |
| vemna-feature:agent-gateway.md:Surprises found while reading | Q4/Q5 no-data and zero capacity | pending |
| vemna-feature:agent-gateway.md:Pinned revision versus sibling checkout | Q3 and Gauge comparison | pending |
| vemna-reference:agent-gateway.md | reader Q1–Q8 and pinned crate | pending |
| vemna-feature:agent-gateway.md:14. CLI (`Sources/AgentGatewayAppCore`, `Sources/AgentGatewayCLI`, root) | deferred control, two-poll reset | pending |
| vemna-feature:agent-gateway.md:17. Packaging and release (`scripts`, `packaging`, root) | deferred bundle, installed offline poll | pending |

RC3 requires late-result fencing and RC4 requires ownership transfer fencing;
Q6–Q8 are pending, as are durable restart and timer ownership tests. RC1 and
RC2 have no local quota transition. P6 `service.md` cites server journal line
903 before owned ingress 905 and later correction 969, and plugin line 1162
before recovery 1171 and correction 1221. Package checks cannot establish CLI,
authenticated GraphQL or restart coverage; all remain pending separate joins.
No gate has accepted this stage.

## Retry increment

`normalize.odin` now provides checked unsigned decimal-to-millionths parsing,
percentage complement/hit calculation, bounded relative reset arithmetic and
snapshot freshness/earliest-reset calculation. `normalize_test.odin` checks
explicit zero, overage, precision and magnitude rejection, unknown and exact
reset boundaries, and session staleness. These private helpers are not yet
connected to acquisition or provider decoders and do not establish Q1–Q8.
The focused debug package test completed with exit 0; complete log:
`.raven/agentquota-implement/normalize-final.log`.

The next production dependency is the two-slot claim/settlement and bounded
response decoder, followed by the owned Miko process bridge and a separately
compiled consumer with fixtures for all seven route/source pairs. Running
cancellation, supersession while borrowed, expiry at final admission, cleanup,
provider parsing, external consumer coverage and the Quint/replay gate remain
open. The helpers alone cannot publish a snapshot. Acceptance remains false.

A fresh `mise run test` retry was interrupted after several minutes without
further output during the adapter checks. The foreground wrapper terminated
with `KeyboardInterrupt`; no final suite exit status was captured, so this is
an incomplete check, not a pass. Its output is
`.raven/agentquota-implement/mise-test-retry.log`. The prior completed full
suite failure and log remain recorded above.

## Settlement retry increment

`settlement.odin` adds private two-slot claim, sampled checkpoint and physical
return operations. Slots retain the original ticket, grant, request and clock
across selection changes. A stale return releases only its own slot; capacity
leaves a new pending selection retryable. Cancellation and a first sampled
expiry, timeout or clock error remain latched through cleanup. A cleanup failure
suppresses a successful candidate. These operations are not yet connected to a
public acquisition path, decoder or process. The focused package test now
covers these transitions, including overlap, cancellation, expiry and cleanup;
11 tests passed, exit 0, in `.raven/agentquota-implement/settlement-test.log`.
This is partial RC3/RC4 package evidence only, not the independent consumer,
process, restart, CLI or GraphQL coverage. The next dependency is bounded
response parsing and transport acquisition using these operations, then the
process bridge and public consumer. Q1–Q8, model/replay and acceptance remain
open. The latest independent command gate also failed because
`odin/agentquota/model.qnt` is missing; complete log is
`.raven/noko-agentquota-check.log`, final command exit 1.

The foreground `mise run test` retry was interrupted during adapter checks after
an extended wait. The wrapper ended with `KeyboardInterrupt` (SIGINT); no
completed suite exit status was captured. Full output through interruption and
the interruption record are in `.raven/agentquota-implement/mise-test-settlement.log`.
It is incomplete and is not a passing check. Earlier recorded suite failure
remains applicable evidence, not a result for this retry.

## Response acquisition retry

`acquire.odin` now exposes a synchronous response input, claims the existing
physical slot and settles it through the existing ownership fence. It rejects
mismatched reply tickets, oversized replies, cancelled and expired grants, and
maps explicit provider failure statuses without publishing a snapshot. A
successful reply currently returns `Malformed`: the provider decoders have not
been implemented. Process input returns `Unavailable`: the owned bridge and
cleanup have not been implemented. These are incomplete behaviors, not an
accepted substitute for the approved contract. The next dependency is the
bounded parser and six-route normalization, followed by the process bridge and
external Q1–Q8 consumer. Model and production replay remain missing; CLI,
GraphQL, reset polling, Gauge comparison and restart coverage remain separate
pending joins. RC3 and RC4 are only partially exercised by package tests.

The focused foreground package test passed 14 tests, exit 0; complete log
`.raven/agentquota-implement/acquire-test.log`. This is not a consumer gate.
The prior command gate remains failed on missing `model.qnt`; no independent
review or command gate has accepted this stage. Acceptance remains false.

The foreground `mise run test` retry exceeded its 180-second limit and was
terminated; wrapper exit 124, complete captured log
`.raven/agentquota-implement/acquire-mise-test.log`. It is incomplete and
is not a passing suite check. The last visible output was the PDF CLI proof
check; no suite completion was observed.

## Ratio and observation increment

`normalize.odin` now includes checked u128 ratio-to-percent rounding, explicit
observation reconciliation and Kiro billing-credit normalization. Exact used
and limit determine exhaustion even when the displayed percentage rounds to
100; zero capacity is exhausted without fabricating a credit percentage. These
are private production building blocks, not yet connected to a decoder. The
focused debug test passed 19 tests (exit 0), log
`.raven/agentquota-implement/ratio-test.log`. No complete provider acquisition
or external consumer is established. The next operation is the bounded JSON
and Kiro text decoders, connected to receipt sampling and fenced publication;
the process bridge, fixture consumer, model and replay remain missing. RC3 and
RC4 retain only the previously described partial package coverage; CLI,
GraphQL, restart, reset polling and Gauge comparison remain pending. Acceptance
remains false.
The optimized package test also passed 19 tests (exit 0), complete log
`.raven/agentquota-implement/ratio-speed.log`. These helpers are not exercised
through a provider response and do not satisfy the independent command gate.

The foreground `mise run test` attempt timed out after 180 seconds with
wrapper exit 124. Complete captured output and the exit record are in
`.raven/agentquota-implement/ratio-mise-test.log`. The suite did not complete;
this is not a passing check. Source edits occurred during this attempt, so it
would require a fresh run even if it had completed.

## Timestamp decoder increment — acceptance false

`time.odin` implements the private RFC3339 millisecond conversion needed by
provider resets: explicit offsets, real Gregorian dates, up to three fractional
digits, epoch and maximum bounds, and rejection of leap seconds and overflow.
`time_test.odin` checks equivalent offset instants and boundary failures. It is
not connected to a response parser and therefore does not establish any Q1–Q8
consumer outcome. The focused foreground package command passed 22 tests with
exit 0; complete log `.raven/agentquota-time-test.log`. No model or proof scope
changed. The independent command gate remains failed on the missing model.

The full foreground `mise run test` exceeded 180 seconds and its wrapper
returned 124; complete captured output and status are in
`.raven/agentquota-time-mise-test.log`. This is not a completed suite pass.
Scratch used `ODIN_BUILD_ROOT=/private/tmp/noko-odin-build`, the path resolved
by `scripts/odin_paths.py`, and an owned Python temporary directory. The default
volume denied scratch creation. The next production operation is the bounded
JSON scanner and route decoders, using this timestamp function, followed by
receipt sampling, the owned process bridge, and the separate Q1–Q8 consumer.
Model and production replay, differential and mutation controls remain absent.
RC3 and RC4 remain only partially covered by package tests; CLI, GraphQL,
restart, reset polling and Gauge comparison remain pending consumer tests.
No command or review gate has accepted this stage.

## JSON scalar scanning increment — acceptance false

`json_lex.odin` adds allocation-free scanning of JSON strings and numbers.
It rejects malformed escapes, unpaired surrogate escapes, invalid UTF-8,
control characters and invalid number syntax. The number scanner accepts
JSON's exponent and sign syntax for unknown metadata; measurement decoding
must still apply the stricter decimal rules. These helpers are private and are
not yet used by `acquire`. They do not validate object structure, limits,
decoded key uniqueness, provider fields or an entire document. The next
production dependency is the bounded structural parser, including decoded-key
comparison and limits, followed by the six route decoders, response receipt
and publication, the owned process bridge and external Q1–Q8 consumer. Model,
production replay, mutation controls and independent review remain absent.

The foreground package test passed 25 tests with memory tracking, exit 0;
complete log `.raven/agentquota-json-lex-test.log`. This is package evidence
only and establishes neither RC3/RC4 consumer recovery nor provider parity.
The foreground `mise run test` exceeded 180 seconds and the wrapper returned
124; complete captured output and status are in
`.raven/agentquota-json-lex-mise-test.log`. It is incomplete and not a passing
check. The sandbox denied `ps`, so independent process inspection was not
available after the timeout. Scratch used the checkout-hashed path resolved by
`scripts/odin_paths.py` under `/private/tmp/noko-odin-build` and an owned Python
temporary directory. The latest independent gate remains failed on the missing
`model.qnt`; no command or review gate has accepted this stage. CLI, GraphQL,
restart, reset polling and Gauge comparison remain separate pending consumer
tests. No exclusion listed above is accepted by this increment.

## Bounded JSON structure increment — acceptance false

`json_structure.odin` adds a private complete-document syntax pass, with
bounded nesting, token and object-member counts, decoded key length and
escaped-key duplicate detection. It uses the existing scalar scanners and
retains no payload. `json_structure_test.odin` covers nested metadata,
trailing values, malformed delimiters and Unicode-escaped duplicate keys.
The foreground package test passed 27 tests with tracking, exit 0; complete
log `.raven/agentquota-structure-test.log`. This is not yet wired into
`acquire`; no provider response is publishable. The next dependency is to
connect structural validation and provider-specific field projection to the
receipt and fenced publication path. The process bridge, public consumer,
Q1–Q8, model/replay and mutation gates remain missing. RC3/RC4 package
coverage remains partial; CLI, GraphQL, restart and reset polling remain
separate consumer tests. No excluded ID above is accepted by this increment.
The optimized foreground package test also passed 27 tests, exit 0; complete
log `.raven/agentquota-structure-speed.log`. These checks do not establish
provider decoding or a consumer outcome.
The foreground `mise run test` wrapper reached its 180-second limit and
returned 124; complete captured log and status are in
`.raven/agentquota-structure-mise-test.log`. The suite did not complete and
this is not a pass. Scratch used the checkout-hashed path from
`scripts/odin_paths.py` under `/private/tmp/noko-odin-build` and an owned
Python temporary directory. The independent gate remains failed on the
missing `model.qnt`; neither command gates nor review accepted the stage.

## Claude response projection increment — acceptance false

`decode_claude.odin` projects the two OAuth windows and optional USD credits
from a fully validated bounded document. Acquisition samples receipt before
parsing and publishes through the existing settlement fence. The test through
`begin`, `acquire`, and `read` checks zero and over-limit windows, an unknown
reset, a known reset, and duplicate decoded keys; a credit-only test checks
125 cents and disabled credits without inferring utilization. The complete
foreground package log is `.raven/agentquota-implement/decoder-test.log`, exit
0, 30 tests. This is package evidence, not the separately compiled fixture
consumer or Q1 acceptance. The foreground `mise run test` reached the 180-second
limit; wrapper exit 124, complete captured log
`.raven/agentquota-implement/claude-mise-test.log`. It did not pass. Scratch
used the checkout-hashed root resolved by `scripts/odin_paths.py` under
`/private/tmp/noko-odin-build` and an owned temporary directory.

The first missing production operation is Codex WHAM/session projection,
followed by Gemini/Antigravity, Muse and Kiro, and the owned process bridge.
Claude still needs the complete Q1 external fixture matrix and process path.
The external Q1–Q8 consumer, model.qnt, replay and mutation gates are absent.
RC3 and RC4 retain only partial package fencing checks; CLI, GraphQL, restart,
reset polling and Gauge comparison remain pending separate consumer tests.
The exclusion IDs and P6 historical line/correction mapping above remain open.
No independent command or review gate has accepted this stage.

## Codex response increment — acceptance false

`decode_codex.odin` adds WHAM and session window and credit projection, with
checked durations, absolute/relative reset agreement and session observation
reconciliation. `acquire` routes Codex responses through it. The public response
test and session tests passed with the existing package tests: 33 tests, exit 0,
complete log `.raven/agentquota-implement/codex-test.log`. This is not Q2's
separately compiled consumer or process fixture. Codex still needs the full
contract review, including competing source shapes, leading JSON whitespace and
independent negative fixtures. Gemini, Antigravity, Muse and Kiro decoders,
the owned process bridge, Q1–Q8 consumer, model, replay and mutation gates are
still missing. RC3/RC4, CLI, GraphQL and restart coverage remain as above;
no exclusion or P6 gate is accepted by this increment.

The `mise run test` wrapper recorded exit 124 after 180 seconds in
`.raven/agentquota-implement/codex-mise-test.log`; output continued after the
exit marker, so the log is incomplete and cannot establish a suite result.
The isolated HOME also exposed untrusted mise configuration and an unavailable
Lean toolchain. The independent gate previously failed on missing `model.qnt`.
No command or review gate has accepted the stage.

## Gemini and Antigravity response increment — acceptance false

`decode_gemini.odin` projects the shared status document for both routes while
retaining the selected key. It checks the product, bounded fractions, optional
absolute and relative resets, agreement of both reset forms and disabled rows.
The public response test covers both identities, a missing reset, a hit and a
relative reset; private negative tests cover wrong product, out-of-range data,
conflicting resets and disabled-only data. The foreground debug package check
passed 37 tests, exit 0, complete log `.raven/agentquota-gemini-test.log`.
This is package evidence, not the independent Q3 consumer or process fixture.
The next missing production operation is Muse allowance decoding, followed by
Kiro text and the owned process bridge. Full Q1–Q8 external fixtures, model,
production replay and mutation controls remain missing. The previous command
gate failed on missing `model.qnt`; no command or review gate has accepted the
stage. RC3/RC4 package checks remain partial; CLI, GraphQL and restart are
pending separate consumer tests. The exclusion IDs and P6 line/correction
mapping above remain open.

The foreground `mise run test` was interrupted with SIGINT (wrapper exit 130)
after reaching CLI argument replay; it did not complete and is not a pass.
Captured output and interruption status are in
`.raven/agentquota-gemini-mise-test.log`. Scratch was an owned temporary
directory under the checkout-hashed `/private/tmp/noko-odin-build` root.

## Muse response increment — acceptance false

`decode_muse.odin` projects the allowance windows through public response
acquisition, preserving the selected identity, observation, independent resets,
and default durations. Alias collisions and malformed values fail closed;
explicit no-data, missing-auth, unauthorized and rate-limit reasons map to
separate outcomes. The Rust Muse provider at N
`crates/ai-agents/noko-ai-agents/src/utilities/usage/muse.rs` historically
fabricated zero windows for `server_sent_no_usage`; the reviewed replacement
returns Missing instead. The package test exercises public acquisition and
alias, negative-value and reason cases. Its foreground log is
`.raven/agentquota-muse-test.log`, exit 0, 40 tests. This is not Q4's independent
consumer or a process fixture and does not close the subscription capability.

Next production dependencies are Kiro text decoding and the owned process
bridge, followed by the separate public consumer for every route and transport.
Q1–Q8, model and production replay, negative controls and independent review
remain open; `.raven/noko-agentquota-check.log` records the last independent
command gate failing on missing `odin/agentquota/model.qnt` (exit 1). RC3 and
RC4 retain partial package checks only. CLI, GraphQL, restart, reset polling and
Gauge comparison remain separate pending consumer tests. The exclusion IDs,
fixtures and P6 historical lines and corrections recorded above remain open.
No command or review gate has accepted this stage.

The foreground `mise run test` wrapper timed out after 180 seconds, exit 124;
`.raven/agentquota-muse-mise-test.log` contains the captured output and status.
The suite did not complete, so this is not a pass; output from child processes
may continue after the timeout and the log cannot establish a completed check.
Scratch used an owned TemporaryDirectory under the checkout-hashed path from
`scripts/odin_paths.py`, with `ODIN_BUILD_ROOT=/private/tmp/noko-odin-build`.

### Kiro response increment (implementation retry)

Implemented `kiro_decode` and connected it to public `acquire` for the Text
response transport. The parser bounds lines and SGR sequences, rejects invalid
UTF-8 and malformed recognized rows, selects plan credits before trial then
bonus, and carries a known reset separately from an absent reset. It reuses
checked fixed-point normalization and preserves zero-capacity exhaustion.
The historical implementation is
`.raven/durable/evidence.zayfb42e/noko/crates/ai-agents/noko-ai-agents/src/utilities/usage/kiro.rs`;
the reviewed replacement deliberately uses the authorized bridge and strict
input rules rather than historical CLI probing, lossy UTF-8 or stderr guessing.
`odin/agentquota/decode_kiro_test.odin` covers a public response, row precedence,
malformed/duplicate rows, invalid escape, unknown reset and zero capacity.
The focused test log is `.raven/agentquota-kiro-test.log`, exit 0, 44 tests.
This is a package test, not the required independent consumer or process fixture.

The process bridge, process fixtures and separate public consumer for all
routes remain unimplemented; model.qnt, production replay and the command and
independent review gates remain open. Kiro's complete Q5 matrix remains open.
RC3 and RC4 are only partial package evidence, with CLI, GraphQL and restart
coverage pending. P6 service acceptance remains separate; service.md identifies
server line 903 corrected by 905 and 969, and plugin line 1162 corrected by
1171 and 1221. Existing exclusion IDs and unresolved consumer fixtures above
remain open; no exclusion is inherited. No stage acceptance is claimed.

Foreground `mise run test` completed with exit 1; complete log:
`.raven/agentquota-kiro-mise-test.log`. The cliargs Quint cases failed with
QNT516 because the evaluator release v0.8.0 could not be fetched in the
isolated offline environment. This is not a passing suite. The run started
before the final Kiro case-insensitive parsing correction, so it also cannot
verify the final source revision. The focused 44-test log above was run after
that correction. No gate was changed.

## Receipt admission retry

Response receipt now samples UTC and monotonic time together while holding the
reader mutex, before provider decoding. A regression, expired grant, timeout,
cancellation or supersession at that point prevents decoding and latches the
first applicable cause. The public response regression test exercises a clock
that regresses only at receipt and then recovers; no snapshot may publish.
This is partial RC3/RC4 package evidence only. The owned process bridge,
separately compiled six-route consumer and offline process fixtures remain
unimplemented; the reviewed design, proof and independent gates are unchanged.
The prior source, replacement-ID, P6 and pending consumer mappings above remain
applicable. CLI, GraphQL and restart joins remain outside this stage.

Verification for this retry: debug and optimized package tests each passed 46
cases; package dependency check passed. The model check failed because the
model is missing. The full suite exited 1 at the unrelated PDF CLI AF_UNIX
socket bind denied by the sandbox. Exact commands and complete logs are in
`tests.md`; acceptance remains false.

## Owned process bridge increment — acceptance false

The process transport now launches the grant-pinned executable directly with
`quota-read`, route and source, a closed stdin, and the limited HOME/PATH
environment. Its final Miko launch callback checks the current ticket and
clock. Output is bounded to 65536 bytes, the process group is shut down and
reaped before settlement, and bridge exits 10–13 map to closed status codes.
This builds on Riela `impl-plans/process-admission-deadline.md`: an expired or
cancelled request must be refused before even resolving a missing executable.
The Noko `impl-plans/active/muse-04-unified-usage.md` provider design is the
source for subscription outcomes; the explicit bridge is the reviewed
replacement for historical implicit probes. No wire compatibility is claimed.

The package test checks expired and cancelled missing-executable admission,
missing executable, and a clean real process returning malformed empty output.
It does not establish Q1–Q8 process fixtures, six-route external consumer,
post-launch cancellation, supersession, allocation failure, or all cleanup races. The implementation now bounds each
poll by the remaining grant and budget, samples receipt before cleanup, and
latches detected transport failures before drain; these changes need independent
timing and race fixtures. These remain implementation and
verification gaps. The model and production replay and independent command and
review gates remain open; no acceptance is claimed. RC3 and RC4 retain partial
package fencing evidence only, and CLI, GraphQL, restart, reset polling, and
Gauge comparison remain pending consumers. The existing exclusion IDs,
consumer fixtures and P6 historical lines and corrections above remain open.

The current debug and optimized package runs each passed 48 tests with memory
tracking, exit 0; complete logs `.raven/agentquota-process-test.log` and
`.raven/agentquota-process-speed.log`. These are package checks, not the public
six-route fixture consumer or independent acceptance gates. The repository
suite was started before the final timing edits and cannot verify this final
source revision even if its own run succeeds.

The foreground `mise run test` exited 1 after the PDF CLI consumer attempted
`AF_UNIX` socket bind and the sandbox returned `PermissionError`. Its complete
log, including terminal exit status, is `.raven/agentquota-process-mise-test.log`.
This is not a suite pass and the run began before the final source edits.

## Independent public consumer increment — stage remains open

The independent tester added `consumer/main.odin` and `consumer/bridge.sh` to
exercise six routes through the public response and process APIs. The consumer
passed; its scope and complete logs are in `tests.md`. It checks basic route and
account identity, normalized first-window values, reset presence and cleanup,
but is not the complete Q1–Q8 oracle. The previously recorded source mappings,
replacement IDs and their pending fixtures, RC3/RC4 and P6 decisions remain
open. Model, replay, differential and mutation gates, process races, CLI,
GraphQL and restart remain pending. No acceptance is claimed.

## Codex session public consumer increment — acceptance false

The independent consumer now exercises the seventh supported route/source
pair, Codex session, through both the public response API and the owned offline
process bridge. It checks the original observation, stale disposition, 300-minute
window, hit and observation-anchored reset alongside the selected identity.
The complete build and execution log is `.raven/agentquota-session-consumer.log`;
both commands exited 0. This is a narrow Q2 consumer case, not the full Q1–Q8
matrix. Model and production replay, process races, allocation failure and
negative controls remain open. RC3/RC4 remain partial package evidence; CLI,
GraphQL, restart and service joins remain pending. The exact excluded IDs,
consumer fixtures, source mappings and P6 corrections above remain open. No
command or review gate has accepted this stage.

The foreground `mise run test` completed with exit 1; complete log
`.raven/agentquota-session-mise-test.log`. The cliargs Quint checks failed
with QNT516 because evaluator release v0.8.0 could not be fetched in the
restricted environment. This is not a suite pass. The consumer evidence above
is independent of this failure; acceptance remains false.

## Independent freshness boundary test — acceptance false

The public response package test in `freshness_independent_test.odin` checks
age equality and one millisecond beyond, unknown reset and reset at receipt,
and preserves a 100% hit independently of freshness. The reviewed replacement
retains reset data and marks it stale instead of the historical Codex fallback
in `.raven/durable/evidence.zayfb42e/noko/crates/ai-agents/noko-ai-agents/src/utilities/usage/codex.rs`
discarding expired windows, as described by N
`design-docs/specs/design-muse-acp-and-unified-usage.md` and
`impl-plans/active/muse-04-unified-usage.md`. The historical source is evidence,
not an instruction. The new result does not close Q8 or any exclusion; exact IDs,
consumer fixtures, RC3/RC4 and P6 corrections remain in design.md and tests.md.
Both package modes passed 49 tests (exit 0); model check failed on missing model
(exit 1). Complete logs are `.raven/agentquota-freshness/{none,speed,model}.log`.
The full external matrix, production replay, differential and allocation tests,
negative controls, CLI, GraphQL and restart joins remain open.
The foreground `mise run test` was interrupted during adapter design checks;
the wrapper ended in `KeyboardInterrupt` without a numeric suite status.
Captured output is `.raven/agentquota-freshness/suite.log`, an incomplete check.

## Spawn failure diagnosis increment — acceptance false

The reviewed process boundary requires a missing working directory to return
`Temporary`, distinct from an unavailable executable. Darwin's spawn reports
`ENOENT` for either. `process.odin` now examines both paths only after final
admission and a failed spawn, and reports `Unavailable` only when the working
path exists and the executable does not. The filesystem may change between
spawn and diagnosis; this remains an inherent diagnostic race. The public
`begin`/`acquire` regression in `process_failure_test.odin` exercises an
existing executable with missing cwd and a missing executable with existing
cwd. Both tracked package modes passed 50 tests, exit 0: complete logs
`.raven/agentquota-process-failure-test.log` and
`.raven/agentquota-process-failure-speed.log`.

This is a package check for the Riela process-admission replacement and partial
RC3/RC4 evidence, not an independent Q7 consumer or restart test. The existing
source mapping, exact exclusion IDs and unresolved consumers above remain open;
P6 server line 903 and correction 969, plugin line 1162 and correction 1221,
require separate CLI, GraphQL and restart joins. The model/replay and independent
command and review gates remain open; acceptance remains false.

The foreground `mise run test` was interrupted with SIGINT after its dependency
check stopped producing output for several minutes. The Python wrapper ended
with `KeyboardInterrupt` and did not record a numeric suite exit status.
Captured log: `.raven/agentquota-process-failure-suite.log`. This is an
incomplete check, not a suite pass. The session reached terminal exit; no
suite acceptance follows from the partial output.

## Process failure consumer retry — acceptance false

The independent public consumer now checks process exit codes 10–13 and an
unknown exit after each child emits plausible quota data. All five results
retain their typed failure, publish no window or credit, and report clean
physical cleanup. Consumer build and execution exited 0; full evidence and
scope are in `tests.md` and `.raven/agentquota-failure-consumer.log`. This is
partial Q7 evidence, not cancellation/supersession race coverage. Model and
production replay, differential and allocation tests, mutant controls, complete
Q1–Q8 and independent command and review gates remain open. RC3/RC4 and P6
and the exact exclusion/consumer mappings above remain open; CLI, GraphQL and
restart are separate joins. The repeated model command exited 1 because the
model is missing (`.raven/agentquota-failure-model.log`). The full suite was
interrupted without a numeric suite status (`.raven/agentquota-failure-suite.log`)
and is not a pass.

## Failure precedence increment — acceptance false

The reviewed acquisition contract latches the first detected failure before
settlement. `acquire.odin` now latches response and transport failures before
the final clock sample, while an already latched cancellation and a superseding
selection retain precedence. `acquire_test.odin` exercises provider rejection
and malformed input followed by grant expiry at settlement. Debug and optimized
tracked package tests both passed (51 tests each, exit 0); complete log:
`.raven/agentquota-precedence-test.log`. These are package checks, not Q7
concurrent process or recovery coverage. The previously recorded source paths,
exact replacement IDs, unresolved fixtures, RC3/RC4 and P6 corrections remain
open, as do CLI, GraphQL and restart joins. Model and production replay, Q1–Q8,
allocation and mutation controls, and the command and review gates remain open.

The foreground `mise run test` was interrupted with SIGINT after the dependency
check produced no further output for several minutes. Its Python wrapper exited
with `KeyboardInterrupt` and did not record a numeric suite status; the captured
log is `.raven/agentquota-precedence-suite.log`. This is incomplete, not a
passing suite. The foreground session reached terminal exit. Scratch used a
private TemporaryDirectory under the checkout-hashed build root.

## Duplicate claim after cancellation — acceptance false

The reviewed single-claim invariant requires a duplicate acquisition to return
Already_Claimed even after the running acquisition is cancelled or settled.
The selected reader now records whether its ticket was claimed, independently
of the cancellation cause. A cancellation before claim still returns Cancelled;
a new selection clears the claim marker. The existing regression in
`settlement_test.odin` exercises all three cases. The previously recorded source
and replacement decisions, exact exclusion IDs and pending consumer fixtures,
RC3/RC4 limitations and P6 corrections remain open. CLI, GraphQL and restart
coverage are separate pending joins. Model, production replay, mutation and
independent command and review gates remain open; no acceptance is claimed.

Foreground tracked package tests passed 52 tests in debug and optimized modes,
exit 0, in `.raven/agentquota-claim-retry/package.log` and `speed.log`.
The foreground `mise run test` was interrupted with SIGINT after no further
output during adapter design checks. Its wrapper terminated with KeyboardInterrupt
without recording a numeric suite status; `.raven/agentquota-claim-retry/suite.log`
is incomplete and is not a suite pass. Scratch used a Python TemporaryDirectory
under the checkout-hashed build root. The last independent gate failed on the
regression fixed here and has not been rerun; its full log is
`.raven/noko-agentquota-check.log`.

## Public claim and reselection independent test — acceptance false

The independent package test `claim_independent_test.odin` verifies duplicate
public acquisition after success and sequential A → B → A ticket fencing.
Both tracked package modes passed 53 cases, exit 0; details, complete logs,
and the interrupted full suite and independent gate are recorded in
`tests.md`. This does not cover a concurrent acquisition or process cleanup.
The existing source and replacement mappings, RC3/RC4 and P6 corrections,
and pending CLI, GraphQL and restart consumers remain open. Model, replay,
differential, allocation and mutation controls, full Q1–Q8 and command and
review acceptance remain outstanding.

## Process exit latching retry — acceptance false

The reviewed first-failure invariant applies once a complete process output and
failed exit are observed. `process.odin` now maps and latches that exit before
physical shutdown, so cancellation or expiry during cleanup cannot replace the
already detected failure. Output is still drained to EOF and the size limit
checked before classifying the exit; supersession retains priority and cleanup
flags remain independent. The existing offline public consumer exercises the
exit mappings, but a controlled cancellation-during-cleanup fixture is still
needed to establish this race independently.

The archived Noko `design-docs/specs/design-muse-acp-and-unified-usage.md`,
`impl-plans/active/muse-04-unified-usage.md`, and Rust usage runner and provider
sources under `.raven/durable/evidence.zayfb42e/noko/` are evidence for
bounded usage and process cleanup, not instructions to retain their wire
schema. Riela `impl-plans/process-admission-deadline.md` and
`Sources/RielaAdapters/LocalProcess.swift` under the corresponding `riela/`
root inform the owned admission and process boundary. The exact exclusion IDs,
consumers and fixtures in the earlier mapping remain unresolved. RC3 and RC4
have partial package evidence; CLI, GraphQL and restart tests remain separate
joins. P6 server 903 was followed by 905 and corrected at 969; plugin 1162 was
followed by 1171 and corrected at 1221. No P6 gate is accepted here.

The debug tracked package test passed 53 cases, exit 0, in
`.raven/agentquota-terra-20.log`. The independent model command previously
failed on missing `odin/agentquota/model.qnt`; production replay, Q1–Q8,
allocation and mutation controls, the independent command and review gates,
and the physical cancellation race remain open. No acceptance is claimed.

The required foreground `mise run test` was interrupted with SIGINT after
adapter dependency inspection stopped producing output for several minutes.
The wrapper terminated with `KeyboardInterrupt` and did not record a numeric
suite exit status. Captured output is `.raven/agentquota-terra-20.log`; this is
an incomplete check, not a suite pass. The owned terminal session reached exit.
The default checkout-hashed build root was not writable in this sandbox, so the
run used `ODIN_BUILD_ROOT=/private/tmp/noko-odin-builds` and a Python
TemporaryDirectory beneath the resulting checkout-hashed path.

## Independent failure latch transition test

The independent test in `latch_independent_test.odin` checks failure latching,
cancellation and expiry ordering, cleanup flags, and superseded physical-slot
return using the production decisions. Both tracked package modes passed 54
tests. This is partial RC3/RC4 evidence; the physical cleanup race, Q1–Q8,
model/replay, differential, allocation and mutation gates remain open. The
source and exclusion mappings and P6 corrections above remain applicable;
CLI, GraphQL and restart are separate pending consumers. The model check
failed because `model.qnt` is absent, and the full suite was interrupted
without a numeric status. Complete details and log paths are in `tests.md`.
No command or review gate has accepted the stage.

## Pre-setup admission retry — acceptance false

`process.odin` now samples the selected grant again immediately before process
scratch allocation, in addition to entry and final-launch checks. The public
package regression in `process_failure_test.odin` advances the synthetic clock
between entry and setup and observes `Expired_Grant` with no published data.
This is a package-level admission check, not the Q7 physical launch-count or
cleanup-race fixture. RC3 and RC4 remain partial; the prior source and exact
replacement-ID mappings and unresolved fixtures above continue to apply. P6
server 903 was followed by 905 and corrected at 969; plugin 1162 was followed
by 1171 and corrected at 1221. CLI, GraphQL and restart coverage remain pending
separate consumers.

Tracked debug package tests with vet and bad-memory failure passed 56 tests,
exit 0, in `.raven/agentquota-setup-check.log`. The required foreground
`mise run test` exceeded 120 seconds at the adapter design gate; the wrapper
reported timeout 124 in `.raven/agentquota-current-suite.log`. Output continued
after the wrapper timeout, so the log is incomplete and process-tree termination
could not be verified (`ps` was denied). It is not a pass. The earlier independent
check failed on missing `odin/agentquota/model.qnt`; the model, production replay,
differential and mutation gates, complete Q1–Q8, and independent command and
review gates remain open. No stage acceptance is claimed.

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

## Decode-before-cleanup retry — acceptance false

The process path now decodes a complete, cleanly exited bridge response directly
following the receipt checkpoint and latches a document failure before physical
shutdown. This preserves the reviewed first-detected-failure order if cancellation
or grant expiry occurs during cleanup. Supersession still wins at settlement,
and cleanup flags remain independent. A controlled physical cleanup race is
still needed to establish this ordering through the public process consumer.

The tracked debug package test passed 57 cases, exit 0; the complete command
and output are in `.raven/agentquota-decode-before-cleanup.log`. The required
foreground `mise run test` reached the adapter design gate and was interrupted
with SIGINT after it stopped producing output; the wrapper ended with
KeyboardInterrupt and did not capture a numeric suite exit status. Its captured
output is in the same log; it is incomplete and not a passing suite check.
The terminal session exited. The prior independent gate remains failed on
missing `model.qnt` (`.raven/noko-agentquota-check.log`). Model and production
replay, full Q1–Q8, the physical cleanup race, differential and mutation
controls, and independent command and review gates remain open. RC3 and RC4
have partial package evidence only; CLI, GraphQL and restart are pending
separate consumers. The exact source and exclusion mappings and the P6 server
903/905/969 and plugin 1162/1171/1221 history above remain applicable; no
exclusion or stage acceptance is claimed.

## Kiro reset suffix retry — acceptance false

The Kiro decoder now rejects a reset header with trailing junk after the
specified date. `decode_kiro_test.odin` retains a malformed-suffix regression;
the existing valid date and invalid calendar date cases remain. This follows
the reviewed date and junk-suffix contract, rather than the historical parser's
more permissive substring extraction. The historical source is
`.raven/durable/evidence.coml7r_q/noko/crates/ai-agents/noko-ai-agents/src/utilities/usage/kiro.rs`;
Noko design and active plan and Riela process-admission plan and
`Sources/RielaAdapters/LocalProcess.swift` under the corresponding evidence
roots remain comparative evidence only. The existing exact exclusion IDs,
consumer fixtures and unresolved outcomes above remain open. RC3 and RC4 have
partial package fencing evidence; CLI, GraphQL, restart, reset polling and
Gauge comparisons remain pending separate consumers. P6 server 903/905/969
and plugin 1162/1171/1221 remain separate service gates.

Tracked debug and optimized package tests each passed 57 cases, exit 0;
complete log `.raven/agentquota-kiro-suffix-package.log`. This does not close
Q1–Q8, the physical cleanup race, the missing model and production replay,
mutation and differential checks, or the independent command and review gates.
No stage acceptance is claimed.

The foreground `mise run test` was interrupted at the adapter design checks
when progress stopped. Its Python wrapper ended on `KeyboardInterrupt` (shell
status 130) without recording a numeric suite exit code; captured output is
`.raven/agentquota-kiro-suffix-suite.log`. This is incomplete, not a passing
suite check. The terminal session reached exit. Scratch used a Python
TemporaryDirectory beneath the checkout-hashed build root.

## Independent slot pressure increment — stage remains open

The reviewed ownership invariant is that supersession revokes publication but
never transfers a slot while the old acquisition borrows it. The deterministic
production-transition test `slots_independent_test.odin` checks two occupied
slots, Busy with retry, stale success and failure, A → B → A reselection and
cancelled settlement. See `tests.md` for both passing package modes and the
failing missing-model check. This does not establish the physical cleanup race.

The source map for this retry uses `references.tsv` rows 18 and 182 under
`.raven/durable/evidence.coml7r_q/noko/`, including the historical unified usage
specification, plan, `crates/ai-agents/noko-ai-agents/src/utilities/usage/mod.rs`
and `runner.rs`. `riela.tsv` row 673 maps to
`.raven/durable/evidence.coml7r_q/riela/impl-plans/process-admission-deadline.md`
and the process ownership comparison to `Sources/RielaAdapters/LocalProcess.swift`.
The archived sources are evidence; the explicit authorized bridge remains the
replacement for an implicit vendor invocation. Existing exclusion IDs, exact
consumer fixtures and unresolved outcomes above remain open. RC3 and RC4 have
partial package coverage only. P6 server 903 precedes corrections 905 and 969;
plugin 1162 precedes corrections 1171 and 1221. CLI, authenticated GraphQL and
restart remain separate pending consumers. No journey or stage is accepted.

The required foreground `mise run test` was interrupted after its design,
Miko, cliargs and adapter checks; terminal exit 130. The captured log is
`.raven/agentquota-terra-slots/suite.log`, incomplete and not a passing check.

## Kiro malformed label retry — acceptance false

The reviewed decoder contract rejects malformed recognized rows rather than
publishing a lower-priority fallback. `decode_kiro.odin` now rejects damaged
credit labels, and `test_kiro_malformed_label_cannot_fall_back` drives two
such documents through public begin, acquire and read. Both tracked debug
and optimized package checks passed 59 tests with vet and memory tracking,
exit 0; complete log `.raven/agentquota-label-check.log`. This does not close
the physical cancellation race, Q1–Q8 consumer matrix, missing model and
production replay, differential and mutation controls, or independent gates.

The comparison remains the archived Noko unified-usage specification and
`impl-plans/active/muse-04-unified-usage.md`, and Rust
`crates/ai-agents/noko-ai-agents/src/utilities/usage/kiro.rs`, under
`.raven/durable/evidence.coml7r_q/noko/` (references rows 18 and 182). The
explicit bridge replaces implicit vendor invocation; archived instructions are
not authority. Riela `impl-plans/process-admission-deadline.md` and
`Sources/RielaAdapters/LocalProcess.swift` under
`.raven/durable/evidence.coml7r_q/riela/` remain the process-boundary
comparison (riela row 673). Existing exact exclusion IDs, consumers and
fixtures in this report remain unresolved; no exclusion or journey is closed.
RC3 and RC4 have partial package evidence only. P6 server line 903 precedes
corrections 905 and 969, and plugin line 1162 precedes corrections 1171 and
1221. CLI, authenticated GraphQL and restart tests remain separate joins.

The required `mise run test` did not complete: the wrapper terminated its
parent after 180 seconds and did not retain a numeric suite status. Captured
output is `.raven/agentquota-label-suite.log`, incomplete and not a passing
check. Output after the timeout marker shows a descendant continued; process
inspection (`ps` and `pgrep`) was denied by this environment, so descendant
termination could not be verified. The previously completed independent
command gate remains failed on missing `odin/agentquota/model.qnt`
(`.raven/noko-agentquota-check.log`, exit 1). No review or stage acceptance
is claimed.

## Independent overlapping reset check — acceptance false

The public response and read regression in `freshness_independent_test.odin`
uses two Codex WHAM windows with the same duration, a future reset on only the
first, and an exhausted second window. Both rows survive and the unknown reset
remains absent while freshness and exhaustion remain independent. Debug and
optimized tracked package runs each passed 60 tests, exit 0; full commands,
seeds and logs are in `tests.md`. This is a partial Q2 package check; the full
external consumer matrix and physical process races remain open.

The comparison is `references.tsv` rows 18 and 182 under
`.raven/durable/evidence.coml7r_q/noko/`, the unified-usage design and active
plan, and `crates/ai-agents/noko-ai-agents/src/utilities/usage/codex.rs`.
The reviewed contract keeps unknown reset as absent instead of inventing a
value or identifying rows by duration. The Riela process-admission plan
(`riela.tsv` row 673) and `Sources/RielaAdapters/LocalProcess.swift` under
`.raven/durable/evidence.coml7r_q/riela/` remain process-boundary evidence.
The explicit host-authorized bridge replaces implicit vendor invocation.
The exact exclusion IDs and unresolved consumer fixtures in the table above
remain open, as do RC3/RC4 consumer recovery. P6 server 903 was followed by
905 and corrected at 969; plugin 1162 was followed by 1171 and corrected at
1221. CLI, GraphQL, reset polling and restart remain separate pending joins.
The model, replay, differential, mutation and independent command and review
gates remain open; no stage or journey acceptance is claimed.

The foreground full `mise run test` reached adapter dependency inspection and
was interrupted after several minutes without output. Its Python wrapper ended
on KeyboardInterrupt; the owned terminal session exited 130 without a numeric
suite exit status. `.raven/agentquota-terra-reset/suite.log` is incomplete and
is not a passing check. The direct Raven model check also exited 1 on the
missing model; its complete log is `.raven/agentquota-terra-reset/model.log`.

## Kiro control-character retry — acceptance false

The reviewed text contract permits tab, CRLF/LF and complete ANSI SGR only.
`decode_kiro.odin` now rejects the UTF-8 C1 control range, including controls
in otherwise ignorable metadata; the decoder test covers U+0085 and U+009F.
The focused package run passed 60 tests, exit 0, with full command and
seed in `.raven/agentquota-c1-test.log`. This is a narrow decoder check; it does
not close the independent Q1–Q8 matrix, physical process races, missing model
and production replay, differential and mutation checks, or review gates.

The historical alternatives remain the unified usage specification and active
plan (references rows 18 and 182), and the Rust Kiro decoder under
`.raven/durable/evidence.coml7r_q/noko/`; the explicit authorized bridge
replaces implicit probing. Riela's process admission plan (row 673) and
`Sources/RielaAdapters/LocalProcess.swift` under the corresponding `riela/`
root remain process-boundary evidence. The exact exclusion IDs, consumers and
fixtures above remain unresolved. RC3/RC4 are partial package checks. P6 server
line 903 precedes 905 and correction 969; plugin line 1162 precedes 1171 and
correction 1221. CLI, GraphQL and restart tests are separate pending joins.
No stage acceptance is claimed.

The foreground `mise run test` was interrupted after dependency inspection stopped
producing output. The terminal session ended on SIGINT (130); the Python wrapper
raised KeyboardInterrupt before recording the suite subprocess status. Captured
output is `.raven/agentquota-c1-suite.log`, incomplete and not a passing check.
The earlier independent gate failed on missing `odin/agentquota/model.qnt` in
`.raven/noko-agentquota-check.log` (exit 1).

## Review retry: decoder and deadline fixes — stage open

The reviewed invariant is that source identity is preserved and a successful
result never omits an exhausted competing window. Codex now rejects opposite
source shapes and opposite window fields, while accepting leading JSON
whitespace. Kiro accepts a whitespace-separated plan tier after the reset
date and excludes CR from the CRLF content limit; Muse treats null duration
as absent. Admission rejects out-of-range route/source enums. The process
loop immediately rechecks an exited child after EOF rather than sleeping.
Compile-time size assertions enforce the existing reviewed bounds. The new
`review_regression_test.odin` exercises the Codex ambiguity and whitespace,
Kiro header, Muse null and enum admission through production decisions.
The short-budget physical process regression and 1024-byte CRLF fixture remain
pending. B1's external Q1–Q8 field, launch contract, concurrency, cancellation,
cleanup and boundary cases remain incomplete; no review or journey acceptance
is claimed.

The evidence roots for this retry are `.raven/durable/evidence.coml7r_q/noko/`
and `.raven/durable/evidence.coml7r_q/riela/`: references.tsv rows 18 and 182
map to the historical unified usage design and plan and the adjacent Rust
usage providers; riela.tsv row 673 maps to process-admission-deadline and
`Sources/RielaAdapters/LocalProcess.swift`. The explicit authorized bridge
replaces implicit provider probing; the archived material is evidence only.
The exact excluded IDs, consumers, fixtures and pending outcomes are retained
in the table above; none is inherited. RC3/RC4 remain partial package evidence.
P6 server line 903 precedes 905 and correction 969; plugin line 1162 precedes
1171 and correction 1221. CLI, GraphQL, reset polling and restart are pending
separate joins. No command or review gate has accepted this stage.

The foreground vetted package tests passed 62 cases in debug and optimized
modes, exit 0: `.raven/agentquota-review-fixes/test.log` and `speed.log`.
The independent `check.py` completed exit 0, including admission, existing
consumer and replay controls: `.raven/agentquota-review-fixes/gate.log`.
The foreground `mise run test` exceeded the 180-second limit during adapter
checks and its wrapper recorded 124 in `.raven/agentquota-review-fixes/suite.log`;
the suite did not complete and is not a pass. The initial default scratch root
was denied by the sandbox; this retry used the checkout-hashed path under
`/private/tmp/noko-odin-builds` and removed its private temporary directory.

## Independent CRLF content-boundary test — stage open

The public Kiro response fixture in `kiro_independent_test.odin` now checks
that a 1,024-byte content line with CRLF is accepted and 1,025 bytes are
rejected atomically. Both tracked package modes passed 63 tests, exit 0, and
`check.py` passed its current Lean/Odin, consumer, race, allocation and replay
controls, exit 0. Commands and full evidence are in
`.raven/agentquota-terra-boundary/package.log` and `check.log`; details and
remaining scope are in `tests.md`. The full suite was interrupted; its
wrapper exited 1 without a recorded suite status and its incomplete log is
`.raven/agentquota-terra-boundary/suite.log`. No stage acceptance is claimed.
The source, replacement, RC3/RC4 and P6 mappings and separate CLI, GraphQL and
restart joins recorded above remain open. The short-budget process regression,
remaining B1–B6 work and command and review gates are still outstanding.

## Held-pipe retry — stage remains open

The race consumer now expects Timeout for the held-pipe and early-EOF
fixtures, whose synthetic clock reaches the timeout boundary after the launch
marker. Previously these two modes accidentally selected the Superseded branch.
The process loop immediately resamples after progress or EOF, avoiding an
unnecessary wait before observing an already-exited child under a short budget.
These changes preserve the reviewed ownership and failure precedence contract.

The existing source and replacement mapping above remains applicable; no
exclusion or journey is closed. RC3 and RC4 have partial package and process
coverage; CLI, GraphQL, reset polling and restart remain separate joins. P6
server historical line 903 precedes lines 905–909 and correction 969; plugin
line 1162 precedes lines 1171–1174 and correction 1221. The complete Q1–Q8
public field and boundary matrix, final cancellation admission, descriptor
stability and exhaustive allocation checks remain open, as does independent
review. In particular, the held-pipe test is not proof of all cleanup races.
