# Typed decisions through the AI CLI

Design for RT-04, capabilities.tsv:597, runtime.md:82, parity-runtime.md:233
and noko-http-turns.md:116–120. Base fe4e418cf8e47c1ed20891db08c3be36bdbdc1b0.
No earlier design, parallel evidence or review findings in this checkout.
No changes to vendor/miko at 0eb088d98e0a5f8bd3921345e5ffad4d6bf1dc92
or vendor/raven at 2b50b167e45c360f27a203ec8fd33de72ce8ee74. Recheck the gitlink,
checked-out revision, signatures, paths, refusal ownership and settlement
against the actual integrated Miko pin before implementation and at verification.
If it gains native support for either uncovered operation, use that reviewed
API and rerun affected cases. Never edit the dependency here.

## Reproduction and diagnosis

On this clean base, foreground
`mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:help-guides`
exited 0. Shared build including verify:packages and build:noko-check exited 0,
complete log `.raven/checks.t4h370u8/builds.log`. Help exited 0,
`.raven/checks.t4h370u8/verify-help-guides.log`. Paths are relative to this
checkout. This produced the unoptimized command used below.

Manual consumer probe via `mise exec -- python -B -` exited 0 as a recorder.
Complete argv, stdin, child statuses, streams and listener observations are in
`.raven/completion/typed-before.log`. Resolve scripts/odin_paths.py before
creating a private run.* directory there, use it for HOME and all three temp
variables with only PATH besides them, generate a fresh model configuration,
listen on an ephemeral 127.0.0.1 port and run .raven/check/noko with the
grammar below, workspace 7 and generation 9. Supply the same one-key noul
request to both engines and text plus list fields to OpenRouter. Each child
exited **2**, unknown option at argument 3, empty stdout, no pending connection.
No response decoder was reached. The implementation must repeat these inputs
against a responding fixture and add the negative cases below. No new tests,
post-change runs or ledger result are claimed here.

* **Product gap in dispatch.** odin/cmd/noko/main.odin:721,756 already handles
  quota then delegates remaining AI argv. odin/aicli/host_darwin.odin:507–534
  passes it to run.odin:270–274. decide.odin:99–121 only recognizes ai run
  and otherwise uses the version/help parser. decide_http at :467
  (the HTTP branch following parse_fd) requires a prompt through common_request.
  httpturns/run.odin:82–129 constructs a Turn and adapter/http_route.odin:22–36
  calls agent.run_turn. No typed caller exists. The passing help check only
  requires run and quota (tests/help_guides/check.py:38). Extend that coverage.
* **Product gap in authority.** agentpolicy/admission.odin:105–112 rejects
  payload fields on non-turns and returns Unsupported_Decision even with the
  Decision bit in every mask. worker/execute.odin:140–147 propagates it.
  providers/catalog.odin:54,133 describes TypeSafe without dispatch.
  admission_test.odin:180–202,263–267, admission_http_test.odin:359–361 and
  worker/integration/fixture_test.odin:1516 exercise ungranted requests.
  These expectations are correct. Add a disjoint entry with positive authority.
  Leave resolve, grant_issue, worker.execute and every chat route closed to it.
* **Target and codec gap in Noko.** httpturns/policy.odin:38–51 uses /api/v1
  for OpenRouter chat. transport.odin:172–193 accepts a suffix by prefix,
  :476–501 uses the turn table and :376–385 checks loopback authority.
  The typed host must check the exact operation path too. Miko
  httpturn/decisions.odin:1078–1126 requires OpenRouter and .Decisions and
  appends only /alpha/decisions. decisions_types.odin:8–46 has four question
  types and a family hint. TypeSafeJev is not a separate service. Neither
  extraction nor direct TypeSafe is available through this API. This is a
  Noko composition responsibility within the frozen pin. Never relabel a
  request, rewrite Miko's destination or encode extraction as chat.
* **Public boundary.** publicturns/publicturns.odin:15–24,54–63 installs the
  turn transport. providertransport/policy.odin:11–18,82–86,111 and
  dialer.odin:356 allow only /api/v1/chat/completions for OpenRouter and
  have no TypeSafe destination. That check is correct and outside scope.
  Keep public typed requests unavailable before reading a credential or
  dialing. Do not bypass it with a default dialer, a tunnel or a new public
  transport. The supported scope here is a real production command and
  synchronous typed host API exercised with explicitly granted synthetic
  loopback providers, without a test build switch or injected CLI driver.
  Public HTTPS enablement needs separately reviewed destinations and trust
  tests. Report this limitation in help and evidence. Do not claim public,
  durable workflow, recovery or full historical parity from this slice.

## Operator and authority contract

Add exact ai decide dispatch at the start of aicli.execute before the Turn
machine. Keep the existing main fallback, quota precedence, ai run and
cliargs semantics. Use a separate zero-positional cliargs spec and item
buffer in odin/aicli/decision_args.odin. The following lines form one command.

```text
noko ai decide --authorize-decision --request-stdin
  --provider P --grant-provider P --model M --grant-model M
  --route R --grant-route R --endpoint B --grant-endpoint B
  --workspace-id W --generation G --grant-sha256 H --test-loopback
  [--deadline-ms N] [--revoke-fd FD]
```

Require exact unique options, no terminator, prompt, launch consent,
tool flags, credential, environment lookup or inferred model. Help is pure.
W and G are canonical positive u64 values from the trusted operator.
Check overflow before accumulation. H is 64 lowercase hex digits of SHA-256
over the exact stdin bytes, including any newline. It is an independently
supplied content commitment, never permission by itself. The operator
authorizes one invocation, including W, G, limits and revocation source.
The CLI is its own local issuer. No persistent replay protection across
separately authorized processes is implied. The trusted parent must revoke
the inherited FD when its generation ends. Never accept authority from JSON.

Use odin/providers/decision.odin to select a configured engine and model.
Take a bounded list of enabled service records (instance ID, driver, configured
model, family, base, revision). The standalone command configures one explicit
record from the grant options, with a process-local revision and default
family Other. Validate through the catalog driver IDs and model validator.
An embedding host may supply records from find_view and instance_models.
Require one exact match, reject duplicate or ambiguous selections, no
unconfigured default. Omission in the host API is valid only for exactly
one enabled engine with explicit matching grant. CLI always requires P.
Do not infer family or provider from model spelling. OpenRouter's optional
upstream provider object has no authority to select the engine.

| P | R | exact loopback base after port | sole POST origin | codec |
|---|---|---|---|---|
| openrouter | decisions | /api | /api/alpha/decisions | Miko decide |
| openrouter | extractions | /api | /api/alpha/extractions | typed extraction |
| typesafe | decisions | /v1 | /v1/systemone | native System One |

Use loopback_base_valid with literal http://127.0.0.1 and a canonical port.
Reject aliases, extra path bytes, query, fragment, userinfo and encoded
variants. TypeSafe extraction is unsupported. Unknown provider, unsupported
pair, malformed input, missing consent and mismatched authority must be
separate reasons. Usage errors exit 2. Denial/revocation exits 3, expiry
124, cancellation 130, provider/protocol/refusal or local failure 1.
No successful answer on any nonzero exit. Render fixed diagnostics without
argv, state, provider text, raw headers or stack traces.

### Pure policy and one owner

Add odin/agentpolicy/decision.odin and decision_grant.odin. Keep the
dependency closure checked at agentpolicy/check.py:83–113. Use comparable
value records and existing Attempt, Ticket, Limits and deadline arithmetic.
No HTTP client, wire parser, provider registry, clock read or credential
inside policy. Define resolve_decision(request, policy, launcher, workspace,
limits) returning a Decision_Route and explicit reason. Use dedicated typed
authority records alongside the existing authority types. Each must grant
.Decision and the exact engine, service revision, model, family, operation
and destination including mode, base and full target. Require consent,
nonzero matching IDs and revisions, restricted launcher, isolated workspace,
no local execution, locked access, no tools, no prompt/text output, no
extra bits and valid_limits within all three ceilings as in admission.odin:
62–72,162–169. Require a nonzero full attempt, exact workspace ID, generation,
owner, serial, absolute expiry, clock/control identity and request digest
and size in the issuer binding. Validate bounds before string comparisons.
The host verifies schema and recomputes the digest from its frozen copy.
Every byte of state, keys, types, instructions, criteria, fields and routing
constraints participates. Do not compare only a question count or a pointer.

Compose these records outside policy. In the CLI, argv is the trusted
operator input. Construct the request side from P, M, R, B and the measured
body. Construct the three permissions from the explicitly authorized grant
values, W, G and H before reading the body. Do not populate permissions from
decoded input. The embedding API instead takes all three permissions from
its trusted caller. Keep the CLI shell responsible for catalog selection
and pass value records to httpturns, which imports agentpolicy. Neither
agentpolicy nor adapter imports httpturns or providers.

Use a separate stable Decision_Grant and Decision_Run, never a Turn Grant.
Trusted issuer initializes once after re-resolution, binds its own address
and control identity, and keeps immutable backing until finish. In the
single-command host use a fresh invocation-local owner and serial, nonzero
local attempt components and the supplied generation. Embedders supply
their own unique tickets. Avoid a reusable run(request, grant_fields)
shortcut that mints authority on each execution. Expose issue, begin,
dispatch, stop and finish as checked operations, mirroring grant.odin:10–77
and lifecycle.odin:49–119. Reject copies, foreign owner/control, changed
generation, limits, digest, target or serial and re-resolve at begin before
any mutation. Reserve Fresh to Held atomically with Idle to Held. Dispatch
once to Running before invoking the driver. A held failure enters Stopping
without a charge. First stop is sticky. Only the matching owner may finish,
after physical return if dispatched. Finish spends Held and writes one
terminal receipt together, then clears borrows. Done absorbs late events.
No reissue, redispatch, second receipt or usage commit on duplicate finish.
Denied admission creates no receipt. Every reserved attempt gets one, even
on OOM. Carry ticket, engine, operation, digest, outcome, status, send count,
possible write, uncertainty and bounded validated usage, no payload.

## Host, wire and publication

* In odin/aicli/run.odin, decision_run.odin and host_darwin.odin reuse the
  signal, monotonic clock, nonterminal stdin and bounded poll primitives.
  Check syntax, independent grant pairs, digest syntax and target before
  stdin. Start one checked deadline before reading. Use parse_deadline and
  cap at 300000 ms. Read at most 65536 bytes plus one overflow sentinel.
  Poll revocation, cancellation and expiry during input too. Reject missing
  controls, backwards time, overflow and now >= expiry. Use the same deadline
  through dispatch, response, validation and handoff. An optional inherited
  revoke descriptor uses parse_fd and fd_revoked, including HUP/error.
  Close once and check the result before success. Preserve a sticky stop.
* In odin/httpturns/decision_request.odin validate UTF-8 then wire.json_parse
  on a wipe arena (wire/json.odin:4–6). One object, no duplicates, trailing
  data, unknown members or loose coercions. Require exact configured model,
  nonblank string state and exactly one nonempty map of up to 128 questions
  or fields. Keys are 1–64 ASCII letters, digits, underscore or hyphen.
  Accept string instructions and bounded nonblank string criteria. Noul
  needs instructions or both true/false criteria, choice needs 2–128 distinct
  options, score 2–128 ordered criteria, box instructions. TypeSafe requires
  instructions on all kinds. Accept only the explicit upstream constraint
  allow_fallbacks=false inside provider on OpenRouter decisions. Reject
  other routing, assets, tools, search, mixed fields and unsupported family
  combinations before send. This bounded text subset excludes image inputs.
  Re-encode only validated members with checked escaping. Respect Miko's
  stricter family and encoded-size constraints.
* In odin/httpturns/decision_run.odin construct borrowed httpturn.Question
  and Criterion arrays and JSON fragments for Decisions_Request, with
  the selected family. Use private Options with .OpenRouter, .Decisions,
  exact grant provider, classified base, live revoked callback, clock,
  absolute deadline, caps and one synchronous transport. Call
  httpturn.decide exactly once on this branch. Always register
  httpturn.free_decision(&local, a) on return, including .Refused which
  returns owned data (decisions.odin:1036–1070,1149–1177). Keep the request
  backing alive through return. Require err.kind == .None, positive complete
  evidence and exact returned model equality even where Miko accepts aliases.
  Validate the returned key set and tagged answers against the sealed request.
  Reject refusal anywhere, even among otherwise valid answers.
* In odin/httpturns/decision_native.odin and extraction.odin implement only
  the two codecs absent from the pin. Use the same guarded single exchange,
  bounded receiver and final checks. TypeSafe sends model/state/questions
  per a5e62e1a utilities/typesafe/mod.rs and tests/integration/typesafe_wire.rs.
  Decode noul probability, selected member, score in [0,n-1] and ordered unit
  box bounds. Require finite unit confidence and complete keyed probability
  distributions for TypeSafe choice/score, corresponding legend for score,
  confidence for box. Check optional OpenRouter data when present. Validate
  probability membership, sum tolerance as decisions.odin:731–755 and exact
  legend values by canonical index. Never forward raw reply objects.
* Extraction follows a5e62e1a utilities/openrouter_decisions/extractions.rs:
  16–68,112–144,170ff. Support text and list of text with optional instructions.
  Require exact field keys and kinds. For present text require value and
  two unsigned half-open scalar offsets. For lists accept one of value or
  values, require equal-length spans and verify every non-null span. Support
  explicit null list spans for unlocated items as in the seed. Reject missing
  values, ambiguous aliases, reversed, out-of-bounds or mismatched spans.
  Build one checked Unicode scalar boundary table for state, compare actual
  slices before copying. No byte or UTF-16 indexing. Reject nonfinite costs,
  malformed counts and missing required usage. Require input_tokens and
  output_tokens for both OpenRouter operations. Preserve validated optional
  TypeSafe usage without inventing zeros. Validate sums before addition.
* Factor the private HTTP execution in httpturns/transport.odin behind the
  existing send_proc and a distinct typed send gate. Keep Turn checks intact.
  For decisions check sealed operation, exact target, base, authority,
  provider, JSON media type, body and live ticket before constructing the
  synthetic Bearer header and again at parsed dial including t.origin.
  Never pass a native operation through a fabricated Miko grant. Use
  http.perform_with and the existing wrapped loopback connection, stop
  checks, possible-write flag, time slices, bounded receive and cleanup.
  Single dial and POST, no redirects, retries, alternate engine or chat.
  Accept one status 200 head, complete clean framing and successful close,
  maximum 1 MiB response or smaller sealed cap. Latch framing, callback,
  cleanup and control faults even after a plausible complete answer.
  At every write, receive, return and commit sample the same control.
  Preserve unknown outcome after a possible write without proven completion.
* In httpturns/decision_result.odin build a bounded owned JSON line payload
  (65536 bytes including newline) from typed values only. One answers object,
  exact model and validated usage when present. Sort keys, escape strings,
  round-trip finite numeric values. Reject reflected synthetic authorization
  bytes in exported fields and serialized output. Never echo free provider
  metadata or refusal prose. On refusal of the historical answer key write
  exactly `refused: answer` plus newline to stderr and nothing to stdout.
  For multiple refusals choose the first in sorted request order. Map 402
  to `insufficient credits` and keep 401/429/5xx distinct and sanitized.
  Only a validated, live, fully cleaned result can pass the single finish
  transition and be moved to its owner. Expose one receipt to the consumer.
  A CLI sink failure after that handoff cannot undo physical delivery.
  Use deadline-aware nonblocking output including newline, check short writes,
  EINTR and restoration, fail on a partial write and never retry the record
  or settle again. Consumers require exit 0 and a complete line. Do not
  promise rollback of already accepted bytes.
* Use caller allocator and stable owner addresses. Clone once before binding,
  check every allocation, reserve before transfer, zero failure outputs,
  move and clear on success. Release owned output with a clearing destroy
  procedure using the original allocator. Wipe stdin, request arena, native
  buffers and headers on every exit. No temporary or callback borrow escapes
  synchronous return. No new threads. Keep each production file under 1000
  lines. No adapter, cliargs, main, registry or dependency change is needed.

## Proof obligations and regressions

Extend tests/http_turns/Turn.lean in a separate namespace. Prove by induction
over checked transitions that sends <= dispatches <= reservations <= 1,
receipt count <= 1 and success implies exactly one matching reservation,
dispatch, completed response, clean return, valid answer and usage predicates,
live ticket and zero latched faults at commit. Prove unequal authority leaves
Fresh unchanged, stopped cannot publish and terminal states absorb all inputs.
Use conjunction elimination on the actual binding fields and prove safe
remaining-time subtraction and scalar interval bounds. Digest equality is
a binding input assumption. No claim of proving cryptography, JSON, allocation
or socket behavior. No admitted lemmas or new axioms.

Add tests/http_turns/Decision.qnt and invoke its check, directed runs and
seeded Rust simulations from replay.py alongside all existing Turn runs.
Extend replay/main.odin and replay.py to compare production policy and
settlement after init and each input, including identity substitutions,
stop before dispatch, cancellation after body, stale return and double finish.
Record inputs separately from expected phase, counts, ticket, cause, uncertainty,
receipt and publication. Pass only inputs to Odin. Copy odin/agentpolicy into
mutation scratch before edits, never edit symlink targets. Require clean runs,
compiling mutants caught at intended observations and restored success.
Mutate digest, generation, exact suffix, refusal handling, commit clock and
duplicate spend individually. Keep failing seeds and minimized replay traces
under tests/http_turns when they become regressions. Preserve all old models,
proofs, controls and independent closures.

Add the following tests to already executed gates. The positive cases expose
the missing route on the base. Existing refusals remain controls. A rejection
at argument 3 cannot pass a post-dispatch negative case.

1. odin/agentpolicy/decision_test.odin and transitiontest/decision_test.odin
   exercise both services and extraction, each authority independently missing
   or altered, replay with copied grant, altered byte after issue, generation
   change, stale owner and foreign finish. Compare unchanged state and zero
   dispatch on denial. Keep all legacy unsupported cases. Test catalog
   selection in odin/providers/decision_test.odin, including ambiguous records.
2. odin/aicli/decision_test.odin and tests/help_guides/check.py require the
   new grammar, no input on invalid options, mixed Turn flags refused, unchanged
   quota and run, pure help and documented limits in odin/guides/text/ai.md.
   Add decide to the independent AI action list. Exercise the actual binary
   via tests/http_turns/check.py. There is no tests/cli_matrix directory on
   this base. Keep verify:cli-matrix and its existing driver intact.
3. Extend tests/http_turns/consumer/main.odin and consumer/check.py and add
   odin/httpturns/decision_test.odin. Require one typed result and one receipt
   through the production API, no second send on replay. Drive concrete
   loopback HTTP through tests/http_turns/check.py with private HOME and
   synthetic token only. Generate model IDs per configuration at runtime.
   Compare a5e62e1a crates/ai-agents/noko-ai-agents/tests/integration/
   openrouter_decisions_cli.rs:91–123 and seed semantics. Assert one exact
   POST, selected model, complete state, criteria and constraints, Bearer
   header, zero redirects, stdout one parsed line and exact typed values
   for noul, choice, score, box and mixed TypeSafe. For extraction use
   a東京😀!abcdef with 東京 [1,3], 😀 [3,4] and an unlocated list item.
   Refusal requires one POST, exit 1 and the exact diagnostic above.
4. Independently corrupt request digest, constraints, key, service, base,
   route, credential option and workspace grant. Assert no dial, credential
   read, answer or fallback. After dispatch test wrong model, missing/extra/
   duplicate key, wrong kind, invalid probabilities/legend/usage, invalid
   UTF-8, spans, refusal mixed with success, partial JSON, truncated framing,
   duplicate head, trailing bytes, oversize, 302/401/402/429/5xx, close fault
   and secret reflection. Assert the precise reason and counts. Use barriers,
   revoke pipes, signals and injected clocks for pre-send, mid-body and
   post-return stops, backwards time and expiry equality. Check no successful
   answer, duplicate receipt, usage or secret in output, errors or evidence.
   Exercise every constructor allocation failure, short output and release
   under fatal bad-memory checks, vet and applicable sanitizer probes.

## Verification

Use focused before/after probes with --jobs 1 and the existing runner-built
command. Use odin check alone for type/vet work. Keep ODIN_CHECK_RELEASE unset
and inherited recovery roots. No external mounts, UI, live traffic or accounts.
On the sealed implementation commit run the slice once in the foreground.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 \
  test:miko test:adapter test:adapter-consumer test:agentpolicy test:agentusage \
  test:aicli test:cliargs verify:http-turns verify:http-models verify:workflow-http \
  verify:providers verify:custom-models verify:provider-transport verify:cli-matrix \
  verify:help-guides verify:operation-check verify:packages verify:safety \
  verify:check-modes verify:migration-ledger
```

Require finished results, actual exit codes and complete build and per-task
log paths. Keep independent failures visible. Follow registry-ledger-review.md
for any ledger failure. Compare base and sealed raw inputs, old/new hashes,
first mismatched span, route population and extracted evidence, including
the unchanged final aicli.process_main fallback (audit_ledger.py:820).
Distinguish a stale digest from a structural discrepancy with that comparison.
Preserve the failing artifact and leave reconciliation of
noko-p3-ledger-discrepancies.md to the central owner. No local waiver.
Only the coordinator runs --all at integration.
