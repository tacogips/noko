# System One and extraction through Miko

Design against Noko `37fdfd6405f30d7eab9dad17bd62a58a425484cd`.
Apply the native API provision in [typed-provider-decisions.md](typed-provider-decisions.md).
No prior slice design, early review or review findings were present. This is a
composition change. Keep the existing CLI, policy, proof and replay contracts.

## Reproduction

The checked-out HEAD and gitlink at `vendor/miko` are
`aba971423e23d4a69f88638491c5846391d8acf9`. The published object
`b7e7cebe7f197f13efba92b4f289feca96e9c570` is local and
`git -C vendor/miko merge-base --is-ancestor HEAD b7e7cebe7f197f13efba92b4f289feca96e9c570`
exited 0. Inspect the files below with
`git -C vendor/miko show b7e7cebe7f197f13efba92b4f289feca96e9c570:httpturn/typed_post.odin`
and the corresponding paths. Miko line numbers below refer to that descendant
except where marked base.

* Offline probe via `mise exec -- python -B -`, recorder exit 0, complete
  log `.raven/completion/typed-api-check.log`. Resolve scripts/odin_paths.py
  before changing HOME. In separate private run directories extract local
  `git archive REV httpturn agent wire` from Miko, put the descendant's
  unchanged httpturn/tests/typed/main.odin at that same relative path in
  both, point HOME, TMPDIR, TMP and TEMP at the run and execute
  `odin check httpturn/tests/typed`. Base exit 1, missing Typed_Options
  at 17, system_one at 33, extract at 41 and both destructors. Descendant
  exit 0. No linking or provider execution. Initial probe log
  `.raven/completion/typed-api-design.log`, recorder exit 0, both children
  exit 1 because check rejects the compilation flag -o:none. That attempt
  proves nothing about the API. Its source inventory found one decide
  call and zero system_one or extract calls in decision_run.odin.
* **Product integration gap.** Base httpturn/decisions.odin:1078–1083
  correctly admits only OpenRouter Decisions. Noko
  odin/httpturns/decision_run.odin:190–216 consequently reserializes the
  other two requests and calls send_typed with an empty receiver, treating
  EOF as settlement. At 230 it decodes the body itself. transport.odin:448–450,
  472 allow that bypass. decision_native.odin:127–179 and extraction.odin:8–59
  accept a well-shaped answer even alongside a top-level error. Miko
  typed_post.odin:172–191 rejects that envelope. Reproduce in each new
  public route with a valid success plus an error member. Before, the local
  decoder ignores it. After, require one POST, failure, no answer or usage.
  These behavioral comparisons are source-derived, not claimed CLI runs.
* **Wire expectations and product admission.** decision_request.odin:94–101
  allows a TypeSafe score of 11 and a box without assets. system_one.odin:
  166–179 rejects both. decisions_request.odin:410–426 emits an assets
  object even when empty. The independent text fixture is in
  typed_http_test.odin:11 and the missing-asset control at 459.
  tests/http_turns/decision_cases.py:75,86,95,120 currently equates stdin
  with the wire and uses an impossible box request even to reach reply
  validation. The old assumption conflicts with the selected API and
  text-only authority. Keep the exact input as a zero-connection rejection
  and separate the post-send cases below. Adding an asset to make the
  test pass would require ungranted image access.
* **Coverage gap.** tests/http_turns/consumer/decision.odin:43–46,63–66
  and consumer/check.py:34–57 fix both route and receipt to OpenRouter
  Decisions. The CLI alone cannot verify grant spending or receipt usage.
  Extend this consumer and keep all its existing cases. No evidence of a
  broken policy, ledger or unrelated gate follows from this probe.

## Authority and execution

Move only the vendor/miko gitlink and clean submodule checkout to the exact
descendant above. Check HEAD and staged gitlink agree, with no source,
configuration or nested dependency edits. Keep the existing httpturns
imports and pure agentpolicy boundary. No changes to providertransport,
publicturns, adapter, agentpolicy, aicli, catalog, workflow or model rules.
The real caller remains odin/aicli/decision_run.odin:172–196.

| Noko provider and operation | Miko call and grant | base path | only POST origin |
|---|---|---|---|
| typesafe decisions | system_one, Typed_Grant .SystemOne, systemone | /v1 | /v1/systemone |
| openrouter extractions | extract, Typed_Grant .Extractions, openrouter | /api | /api/alpha/extractions |
| openrouter decisions | decide, existing Options .Decisions, openrouter | /api | /api/alpha/decisions |

1. Keep decision_run.odin:112–175 and agentpolicy/decision.odin:72–143
   as authority. Resolve all three permissions, exact destination, service
   revision, owner, generation, ticket, source, control, time and limits.
   Freeze and verify byte size and digest **before** conversion. Check
   canonical literal http://127.0.0.1 with port, full base and exact target.
   Keep .Other for the new rows. Select only by the sealed engine and
   operation. Reject everything else. The Miko string systemone is private
   to this adapter. Never accept it in argv or change TypeSafe in receipts.
   No model spelling, upstream preference, implicit selection or public
   grant can choose another row.
2. In decision_request.odin keep UTF-8, unique complete JSON, exact model,
   nonblank state, bounded keys, 1–128 entries, string instructions and
   criteria, no tools, assets, structured images or extra members. Limit
   TypeSafe scores to 2–10 and reject TypeSafe box before reservation.
   Keep the smaller choice cap 128 and required instructions. Keep the
   OpenRouter Decisions box, provider constraint and family handling intact.
   Never admit number/date lists or routing constraints for extraction.
3. In decision_run.odin share the checked question construction at 23–79.
   System_One_Request takes the sealed model, quoted JSON string state,
   questions with JSON string fragments, and zero assets. Extraction_Request
   takes plain decoded UTF-8 state, sealed family and one Extraction_Field
   per entry in input order. Map text to Text/Unset, list to List/Text,
   quote present instructions exactly once and leave absent ones empty.
   Check all allocations before dispatch. Retain the OpenRouter Decisions
   request, execute_miko_decision and free_decision path. Delete the fallback
   body writer and direct empty-receiver send.
4. Use private helpers in decision_run.odin or a sibling decision_typed.odin.
   Construct Typed_Options per typed_post.odin:8–80 with the exact row,
   classified .Loopback base, live grant context, synchronous Typed_Transport,
   original monotonic clock and absolute expiry, request cap 65536, sealed
   response and event caps. Keep the effective response ceiling at most
   1 MiB. Pass agent.Cancel. Dispatch once, then invoke exactly one API.
   Use callbacks over the stable exchange that sample decision_sample
   including ticket, atomic flags, source revocation, cancellation and
   backwards/equal deadline. Latch a transient observation in the run even
   if Miko polls first or never calls send. Avoid recursion through
   stop_check or control.stop. Never reset the budget on a callback.
5. In decision_transport.odin:80–113 add a distinct Typed_Request callback.
   Independently match operation and provider against the bound row, class,
   base, full target, JSON media, bounded nonempty body, false image_header,
   live grant, matching deadline and nonnil stop/head/bytes callbacks.
   Fail closed before decision_send, token construction or dial. Keep
   send_miko_decision limited to its legacy row. Share send_typed and the
   checked single POST. Borrow control and receiver only within send and
   clear those references on return. In transport.odin:439–478 remove the
   nil receiver success paths. Forward each head and chunk once, stop on
   false. Retain status 200 only even for System One 201, framing checks,
   parsed authority and origin at dial, polling during waits and writes,
   possible-write tracking, EOF, close and secret wiping. Never send the
   image opt-in header, retry, redirect or fall back. Preserve ordinary Turn.
6. Miko owns admission to its POST, buffering, validation and conclusion
   (typed_post.odin:136–169, run.odin:295–360). Noko owns physical transport
   evidence and its single authorization receipt. Record returned only on
   physical return, actual status, sends, possible write, framing, clean EOF,
   peer close and latches independently. Preserve uncertainty on incomplete
   or unclean possible writes, including Miko unknown_outcome. Do not turn
   a completed malformed response into a second attempt. Preserve the
   legacy row's settlement. Map InvalidRequest to Invalid_Request,
   OutOfMemory to Memory, Status to Status, other failures to Protocol
   unless stopped. Preserve numeric diagnostics, allocation/close faults
   and sticky policy cause. No Miko failure permits publication.

## Results and narrower host rules

Use local results and immediately defer free_system_one or free_extraction
with the same allocator on **every** return, including Refused, projection
failure and late stop (system_one.odin:359–393, extractions.odin:337–384).
Borrow input and callback storage through synchronous return only. Use the
existing wipe arena for scratch, checked exact allocations, one bounded
public Decision_Writer and one final exact-size caller-owned line. Never
return a result slice, JSON fragment or refusal borrow after free. Copy a
safe request key into Decision_Report before release. Destroy an unpublished
line on every failed finish. No new workers or escaping callbacks.

* In decision_native.odin confine the existing raw answer decoder to
  OpenRouter Decisions. Remove its extraction branch and native success
  codec. In extraction.odin replace scalar_offsets, valid_span and
  encode_extraction with projection from Extraction_Result. Remove the
  extra raw response allocation/copy for extraction in decision_run.odin
  and decision_transport.odin. Miko extractions.odin:159–267,281–334
  alone validates aliases, lengths and scalar slices. Require exact returned
  model even for a dated alias, full matching keys and kinds in request
  order, has_value for **every** non-refusal answer and has_span for text.
  A null value can pass Miko but fails Noko. Preserve empty strings,
  empty lists and null list locations. Write normalized value and span or
  spans from typed fields with decision_uint. Ignore id and metadata.
  Map typed usage including cost presence and all three is_byok states.
  Require both counts and check sum overflow before addition.
* Project System_One_Result answers by request key and kind, using typed
  values, choice, confidence and probability entries. Write sorted legend
  values from the matching sealed score strings after strict Miko equality
  (decisions.odin:261–307). Keep bytewise key order, finite round-trip
  numbers and the existing public line shape. Require exact model and
  counts when has_usage. Miko system_one.odin:313–332 accepts a different
  nonblank model, collapses null usage into absence and drops cost and
  is_byok. decisions.odin:93–100,148–162 also loses null confidence and
  ignores some inapplicable fields. Keep a bounded capture for this row
  and the existing Decisions row only. Parse System One once for these
  lost distinctions with wire.json_parse in the wipe arena. Reuse
  decision_result.odin:144–161 to reject explicit null usage, malformed
  optional metadata and overflow, compare presence and counts to Miko,
  preserve valid cost and byok including 0 and false. Reject present null
  confidence, probabilities outside choice/score and legend outside score.
  This filter can veto a result. It cannot construct success from raw data.
* Extraction .Refused owns the complete result. Check exact model, usage
  and every sibling before choosing the first bytewise sorted refused key.
  Reject malformed siblings. System One strict decode treats a refusal as
  Protocol/InvalidAnswer and returns zero (decisions.odin:153–160,
  system_one.odin:348–354, typed_http_test.odin:306). Preserve Noko's
  keyed refusal diagnostic on this failure only. On a clean 200 with that
  precise violation, inspect the bounded host capture for an exact model,
  valid optional usage, no error envelope, exact key set and explicit
  refusal tag. Reuse existing Decisions sibling checks at
  decision_native.odin:53–85 with strict required fields and a discard
  writer for this diagnostic only. Reject any malformed sibling or missing
  refusal as Protocol. Never retry decoding for success, invent a Miko
  result or print refusal prose. Keep this failure-only check separate
  from the normal typed projection. Preserve the original OpenRouter
  refusal path. No answer or usage for any refusal.
* Keep decision_result.odin:30–99,129–161 and the existing serialized token
  check. Check decoded strings including unlocated items, keys and legend
  values for token reflection. Bound output including newline by the sealed
  result cap and 65536 bytes. Sample before revocation descriptor cleanup,
  clean up once and sample cancellation, control and time again at finish.
  Keep decision_grant.odin:58–155 unchanged. Denial leaves Fresh, a held
  failure stops without dispatch, a charged attempt must return, one finish
  spends the grant and only Ok commits usage. No cleanup fault can publish.

These obligations instantiate TypedDecisionProof.sameBinding_equal,
unequal_leaves_fresh, stopped_cannot_publish, terminal_absorbs, trace_safe,
safe_remaining and scalar_interval in tests/http_turns/Turn.lean:313–510.
Sends ≤ dispatches ≤ reservations ≤ 1. Success requires the same live
binding, one clean complete 200, valid answer and usage and no stop at
commit. The proof assumes supplied facts. Native tests must establish the
wire, allocation and callback facts. Keep Decision.qnt, Turn.qnt, Lean,
production replay and every mutation including replay.py:168–188 intact.

## Before and after controls

* Extend tests/http_turns/decision_cases.py through the existing real
  ai decide harness. Generate the configured model at runtime and hold it
  constant across engines. For TypeSafe compare the entire POST to the
  independent proposal plus exactly empty assets, and require no image
  header. The old sender lacks assets. Require exact JSON, path, synthetic
  Bearer, one connection, one line and exact usage for all three rows.
  Keep the full mixed OpenRouter box case. Submit the original TypeSafe
  mixed box request unchanged for exit 2, invalid request, no connection.
  Exercise mixed noul/choice/score positively without box. For the existing
  sorted refusal test use a text question **keyed box** and another refused
  score, still one POST, exit 1, exactly `refused: box\n`. Keep the original
  malformed legend, confidence and distribution checks on the sendable
  mixed request. Check boundaries 10/11 scores, 128/129 choices, assets,
  image parts and illegal field items. Invalid input must fail before IO.
* For extraction reject an otherwise valid response with malformed id
  (ignored on base, rejected at extractions.odin:290–293), and for both
  rows reject error alongside answers. Keep exact-model negatives including
  a dated alias, missing/extra/escaped duplicate keys, wrong kinds, malformed
  UTF-8, truncated/trailing data, oversized responses, 201, redirects,
  status errors and reflected tokens. Test absent versus null TypeSafe usage,
  zero counts, false byok, cost, invalid types and overflowing sums. Test
  extraction refusal with valid and invalid siblings, plural alias alone,
  both aliases, null versus empty values, unlocated items, 東京 [1,3] and
  😀 [3,4] in a東京😀!abcdef, byte/UTF-16 confusion, reversal, bounds and
  unequal source text. Check exact error, post count and empty output.
* Extend tests/http_turns/consumer/{main.odin,decision.odin,check.py}
  with explicit route selection through decision_issue and public
  decision_run. Assert ticket, digest, engine, operation, status, sends,
  dials, uncertainty, usage, cleanup count, spent grant and denied replay
  on each route. Preserve all 25 Turn denials and existing success, cleanup,
  cancel and expiry cases. Add swapped permission, changed generation,
  digest, target, copied grant, ungranted family and external systemone
  negatives. Use event-driven pipe revocation and signals during stdin and
  response on both routes, atomic revocation during cleanup, deadline
  equality and backwards time. Check zero pre-send effects, one receipt
  after reservation, no second close or late publication. Test truncated
  response after write versus clean refusal. Keep secrets out of logs.
* In odin/httpturns/decision_test.odin retain schema negatives and replace
  the removed private scalar table call at 83–105 with the same two exact
  interval assertions through Miko's public result plus the Noko consumer
  above. Exercise the real typed send gate with independently corrupted
  operation, provider, class, base, target, deadline, receiver and image
  flag. Require no dial or token use. Fail each allocation through success,
  refusal and late failure, verify released storage, cleared outputs and
  safe repeat destroy. Use fatal bad-memory tests and vet. Run applicable
  address and thread sanitizer probes separately for new manual ownership.
  Keep the original direct OpenRouter, Turn, custom-model scanner and
  provider transport controls. No test gate edits or model allowlists.

## Evidence and acceptance

Use isolated private HOME and temporary roots as above, no live connections,
credentials or UI. Keep ODIN_CHECK_RELEASE unset. For implementation use
`odin check odin/httpturns -no-entry-point -vet-nil-deref -vet-uninitialized -vet-atomic-access`
and `odin check tests/http_turns/consumer` for type work. For dependency
evidence use the focused offline unit probe
`odin test vendor/miko/httpturn -vet -o:none -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:"$run_output/miko-httpturn"`
with mode from scripts/check_modes.py and private run_output under .raven.
Use the same flags for focused Noko httpturns tests. Noko test:miko
(mise.toml:165–182) covers process and stream, so it cannot alone establish
the typed API. Keep dependency typed wire, request, grant, allocation,
stop and ownership tests intact. Record final child exits and complete log
paths. No precommit rerun of the sealed batch.

The automatic verify node runs the following once on the sealed commit.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 \
  test:miko test:aicli test:agentpolicy verify:http-turns verify:http-models \
  verify:workflow-http verify:providers verify:custom-models \
  verify:provider-transport verify:packages verify:safety verify:check-modes \
  verify:migration-ledger
```

Require terminal status and complete shared build and task logs. Only the
integration coordinator runs --all. No acceptance results are claimed here.
Keep the central ledger report untouched. No main selector, operator row,
CLI spelling or gate changes are planned. audit_ledger.py:820 still requires
the final aicli.process_main fallback. Its Selectors at 885–895,951–978
can hash whole production packages through two hops. On a discrepancy
preserve the failing artifact and compare base and sealed inputs.checkout
at 1888–1890, report groups at 1942–1958, ordered route counts and first
changed source span, old/new raw hashes and extracted witnesses. Identify
added or removed package files separately from a shifted span. Report any
pre-existing mismatch and any changed semantics separately for independent
review under registry-ledger-review.md. Never refresh hashes or waive a gate
in this slice.
