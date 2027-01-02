# Authorized typed provider transport

Design for review against Noko `32216eed55127ff31dae32a3c113bf5f681164c0`,
gap-after-integration.json item `typed-provider-transport` (P1).
This proposal awaits the separate destination and trust review requested by
[typed-provider-decisions](typed-provider-decisions.md). Approval would allow
implementation of the three rows below. It grants no invocation permission.
Keep [the Miko integration](noko-miko-typed-http.md), runtime.md RT-04 and
[native transport](noko-provider-transport.md) requirements. Scope ends at
the standalone production CLI and its synchronous provider boundary. No
workflow, chat, service, desktop, quota or durable retry authority follows.

## Source comparison and outcomes

At `a5e62e1aa6e2420f1a24de437dcba95ebf516340`, paths below are relative to
`crates/ai-agents/noko-ai-agents/src`. See `cli/mod.rs:274`,
`cli/commands.rs:26–105`, `cli/{openrouter_decisions,typesafe}.rs` and
`utilities/{openrouter_decisions/{client,types,validate,response,error,extractions},typesafe/mod}.rs`.

The historical AI `decide` command required `--provider openrouter|typesafe`
and `--request-stdin true`. Only OpenRouter took `--route decisions|extractions`
(default decisions). Both accepted `--api-key-env NAME` (defaults
`OPENROUTER_API_KEY` and `TYPESAFE_API_KEY` respectively), `--base-url BASE`
and `--test-loopback true`. HTTP required that switch and the switch required
an explicit HTTP localhost or loopback IP base. Otherwise the utility
validated the supplied base or used its HTTPS default. The scanner accepted
separate or attached values, rejected empty and dash-leading values and
overwrote repeated keys. The typed handlers excluded even scanner-recognized
`--protocol-version`, `--model`, `--prompt`, `--kind`, `--options`, `--min`
and `--max`. Model came from the request. One stdin JSON document up to
32 MiB, one serialized result line on success (0), usage/input errors (2),
missing credential, semantic validation, refusal or provider failure (1).
OpenRouter reported sorted refusal keys and sorted embedded legend and usage
objects. Raw status envelopes were discarded.

| Provider and route | Exact base and POST origin | User result and current Miko call |
| --- | --- | --- |
| openrouter decisions | `https://openrouter.ai/api` → `/api/alpha/decisions` | keyed judgments via `httpturn.decide`, .OpenRouter/.Decisions, provider openrouter |
| openrouter extractions | `https://openrouter.ai/api` → `/api/alpha/extractions` | quoted text and lists located in source via `httpturn.extract`, .Extractions, provider openrouter |
| typesafe decisions | `https://api.typesafe.ai/v1` → `/v1/systemone` | direct System One judgments via `httpturn.system_one`, .SystemOne, provider systemone |

All used JSON and sensitive Bearer authorization, 60 s per attempt and
8 MiB response cap. TypeSafe accepted 2xx once. OpenRouter required 200
and allowed up to three attempts on before-send failure without writes or
429/500/502/503/524/529, with 500 ms exponential jitter basis and 8 s cap
including Retry-After. Timeout or uncertain writes could leave outcome
unknown. The current one-POST requirement supersedes that retry policy.

Historical data capabilities to distinguish from destination parity:

* OpenRouter accepted text, object or multipart state, questions, referenced
  png/jpg/jpeg base64 assets, provider (≤1 MiB), trace, session_id and user
  (each identifier ≤256 scalars), depth ≤64. Noul needed instructions or
  true/false criteria, choice at least two options, score a nonempty ordered
  array, box the TypeSafeJev family and instructions. Family rules restricted images
  and box. Results could include id, annotations with URL citations, usage
  details and model version aliases (dated, free and latest matching).
* Extraction used nonblank text, 1–128 unique fields with 1–64 ASCII
  alphanumeric, underscore or hyphen keys, optional JSON instructions,
  text or list of text/number/date with family exclusions for number/date.
  Answers could omit values, accept list `values` as alias for `value`,
  and locate strings by half-open Unicode scalar spans, including null
  locations for individual list items.
* TypeSafe used nonempty string, array or object state, required instructions,
  noul, choice (2–255, nullable descriptions), score (2–10), or box with
  image assets. CLI decoded standard base64, ≤24 MiB aggregate decoded,
  and the utility tagged images and set `typesafe-danger-zone-images: true`
  for assets or box. It sorted the entire request, checked a nonblank
  returned model and supported optional usage.

These broader inputs, alias acceptance, metadata passthrough, endpoint
overrides and environment credentials remain outside the reviewed native
contract. Record them as differences for any wider parity claim. Never
silently truncate or translate an unsupported request. This slice preserves
the bounded text operations below, including explicit negative cases.

## Where the current path stops

`odin/aicli/run.odin:272` routes `ai decide` to `execute_decision`.
`decision_args.odin:118–128` requires Loopback. The command configures one
explicit service through `providers.select_decision`. `agentpolicy/decision.odin`
rejects other modes in `resolve_decision` even though Public has ordinal zero.
`httpturns/decision_request.odin`, `decision_run.odin` and
`decision_transport.odin` check loopback, use LOOPBACK_TOKEN and require
the private socket's framing and EOF evidence. Keep all of these entry
conditions and the existing help, defaults and error exits.

The gitlink is `vendor/miko` at `a41138508cac5f4851d38644549c0dd1fa29cbab`.
Its `httpturn/{decisions,decisions_request,typed_post,extractions,system_one,endpoint}.odin`
already implement all three operations. `classify_base` recognizes a broad
Public class. `typed_route` checks provider, operation and base path.
Neither selects a trusted host. Noko's `publicturns.destination_of` maps
turn routes only. `providertransport/policy.odin:82–111` binds .OpenRouter
to /api/v1/chat/completions and lacks TypeSafe. Installing chat transport
or changing a URL after Miko admission cannot close this gap.

## Operator contract proposed for approval

Add a sibling in the existing AI dispatcher with standalone -h/--help and
guide coverage. Its complete invocation is

```text
noko ai decide-public --authorize-public-decision --request-stdin
  --provider P --grant-provider P --route R --grant-route R
  --model M --grant-model M --endpoint B --grant-endpoint B
  --workspace-id W --generation G --grant-sha256 H
  --credential-fd C --grant-credential-fd C
  [--deadline-ms N] [--revoke-fd F]
```

Use cliargs and the existing decision validators. The first two switches
are flags. Reject duplicates, leftovers, terminator, mixed help, unknown
options, test switches, old consent, secret values and environment selectors.
Require canonical table spellings. W/G are positive canonical u64, H is
64 lowercase hex digits committing to every stdin byte including any LF.
Use the existing positive deadline parser with a public default and maximum
of 60000 ms, within the native 300000 ms ceiling. C and F are canonical
3–65535 inherited private read pipes, distinct from stdio and each other,
including underlying pipe identity. The two C arguments name the same pipe.
No automatic choice when omitted. The original `ai decide` still requires
`--authorize-decision --request-stdin --test-loopback`, the same paired
destination flags, W/G/H and optional deadline/revoke, literal
`http://127.0.0.1:PORT/api` or `/v1`, no credential and no public upgrade.

The trusted operator or parent configures the grant independently of stdin,
as in the reviewed standalone command. It supplies an enabled service record
from grant provider, grant model and grant base, canonical driver ID, Other
family and invocation-local revision 1. Select by request provider and model
with `providers.select_decision` (≤128 records, unique enabled IDs and unique
match). Compare both routes and exact independently derived targets. Never
infer a family from model text. The credential issuer must supply the pipe
for precisely that service, operation, model, workspace and generation.
The CLI cannot establish remote account identity from opaque bytes. Matching
argv is an explicit local operator assertion, never authentication of an
untrusted caller. No delegation to workflow content. Capture the validated
pipe identity and a stable private reader context once, forbid descriptor
replacement, recheck identity before consuming and never reopen by name.
No credential in policy, argv, model configuration, Miko, telemetry or logs.

Perform pure syntax, pair, target and grant comparisons first, then check
installed typed transport, host controls, descriptor identity, nonterminal
stdin and live authority before input. No reads of either stream, DNS or
session for unsupported pairs or preflight denial. Arm once before waiting,
use one checked absolute monotonic expiry. Poll around every read. Freeze
stdin, compare H, exact length, strict schema and configured model before
reading C. Read C only at the validated Miko send boundary through Darwin
`httpturns.read_credential` with a combined sticky stop probe and 4097-byte
wiping buffer. Require EOF, 1–4096 visible ASCII bytes excluding colon,
no trimming. Close C once and check success before POST. No fallback token.
An absent adapter or unsupported platform fails closed before input.

## Independent implementation components

Freeze the following interface names and values together before parallel
edits. Keep files inside existing packages. Each component owns its tests.

1. **Admission in odin/agentpolicy.** Add `Public_Decision_Authority`
   containing explicit public consent, nonzero credential source ID,
   generation and stable opaque reader identity. Add
   `resolve_public_decision(request, policy, launcher, workspace, limits, authority)`
   returning Decision_Route and Decision_Reason and
   `decision_issue_public(^Decision_Grant, route, authority)` returning
   Grant_Result. Seal matching authority in the request and each permission
   binding and compare by value, including reader identity. Keep ordinary
   resolution and issuance loopback-only with empty public fields. Factor
   shared checks privately. Audit every re-resolution in decision_grant.odin
   and httpturns. In decision_begin select the resolver by the original
   issuer's sealed authority, never by the incoming route. Compare the
   entire revalidated route to the issued one before Held. Require exact
   table base and target, .Public plus positive
   authority, .Decision alone, consent, restricted launcher, isolated
   workspace without read/launch, all revisions, ticket coordinates, control
   and source identity, digest, size, times and ceilings. Keep ordinary
   Turn, worker and launch admission closed. No zero-value permission.
2. **Destination and trust in odin/providertransport.** Append distinct
   Destination tags OpenRouter_Decisions, OpenRouter_Extractions and
   TypeSafe_SystemOne without renumbering any old value. Bind host_of and
   origin_allowed exactly to the table. Keep .OpenRouter chat unchanged.
   Check known tags explicitly in open and trust_frame decoding (today
   capped at Cursor_Api), retaining frame size, generation, attempt and
   exact echoed destination even for the same SNI. Audit helper and parent,
   trace adapters and exhaustive switches. Require parsed TLS DNS target,
   port 443, exact lower-case host and bare authority, no userinfo, explicit
   port, query, fragment, escapes, normalization or suffix. Compare raw
   target before parsing too. Retain bounded resolution (1–64 records),
   whole-set public address checks, pinned selected address, system chain
   and hostname verification for that SNI, existing trust helper isolation,
   no external trust fetch, proxy, alternate address retry or trust override.
3. **Exchange in odin/httpturns.** Own a distinct install-once
   `install_public_decision` and readiness probe following public.odin.
   Its synchronous perform proc takes Decision_Destination, Public_Control,
   http.Request, a borrowed typed connection wrapper and allocator, returning
   (http.Response, http.Failure, Public_End). Wrapper takes context and
   the successfully dialed http.Conn and returns a monitored http.Conn.
   Add `decision_run_public` with decision_run's grant, run, route, bytes
   and allocator plus the sealed authority and a one-use credential reader
   (context, fill caller buffer under stop/deadline, return count and
   explicit status). Return the existing Decision_Result and Decision_Report.
   Validate the source against the seal. Share request construction,
   dispatch, projection and settlement with decision_run. Keep separate
   mode checks at both entries. Use the actual .Public class in each Miko
   grant and verify it again on callback, including vendor/provider,
   operation, base, target, application/json, no protocol version, false
   image_header, bounded nonempty body, matching expiry, live owner and
   nonnil stop/head/bytes. Only the sealed schema supplies Miko input.
   Build one POST via perform_exchange with allow_plain false and just
   JSON content type and one Bearer header beyond HTTP framing headers.
   Select the typed proc before the ordinary send_public branch.
4. **Composition in odin/publicturns.** Install at enter after private
   helper handling on ADAPTER_READY only. Map the three checked pairs
   directly to the new tags. Recheck immutable URL, method and limits.
   Share perform_ops internals, g_gate and Ops with chat, leaving its route
   mapping and installer unchanged. At turn_dial verify parsed target
   before inner dial and wrap the resulting connection for typed calls.
   Use the same open/reserve/dialer/http.perform_with/unreserve-if-unclaimed/
   inspect/release/supervise sequence. Hold the gate through failed cleanup
   as today. No new dialer, TLS implementation or CLI-selectable fixture.
   Preserve dependency direction. httpturns imports neither publicturns nor
   providertransport. Policy and providers stay independent of Miko and IO.
5. **CLI in odin/aicli and guides.** Own the sibling grammar, host callbacks,
   fixed-address invocation storage, descriptor cleanup and publication.
   Compose components 1 and 3 through the existing cmd/noko AI fallback.
   Keep private trust entry first. Exercise the actual dispatcher in an
   importing offline consumer. Join all components before claiming a
   positive path. No substitute success handlers.

## Exchange and publication invariants

Reuse `read_decision_schema`, `miko_questions`, `miko_extraction_request`,
`execute_miko_decision` and `execute_miko_typed`. Enforce 65536 input and
encoded request bytes independently, 1 MiB response, 4096 events and
65536 result bytes including LF, or smaller sealed limits. Read cap plus
one. Require one complete UTF-8 object, unique decoded keys, exact model,
nonblank string state and 1–128 questions or fields with the extraction
key alphabet above. No extra input, unknown members, images, tools or
search. Allow only OpenRouter decisions' optional provider object with
allow_fallbacks false. Preserve string instructions, noul instructions or
both criteria, 2–128 choice options, 2–128 ordered scores and instructed
OpenRouter box under existing family checks. TypeSafe requires instructions,
at most ten score criteria, no box and emits empty assets. Extract only
text and lists of text with optional string instructions. Quote fragments
once, pass extraction state as plain UTF-8. Do not widen the accepted set.

One stable issuer and run own Fresh → Held → Running → Done, with Stopping
on failure and Spent at settlement. Reject copies, stale tickets and changed
routes before effects. Use decision_begin, decision_dispatch once before
Miko, decision_send once immediately before transport after credential and
live checks, decision_sample throughout and decision_finish once after
physical return. A dispatch can fail before send. Never fabricate returned,
complete or clean. Close all acquired resources on pre-dispatch exits too.
No retry even on zero bytes, redirect, 429 or Retry-After. Another attempt
requires a fresh explicit invocation, permission and credential.

The existing public send returns counts and cleanliness only. The typed
wrapper must also observe decrypted reads with decision_framing, reject
interim, malformed, truncated, oversized and trailing frames, and require
one 200 head. Feed each head and body chunk to Miko once through the existing
receiver. Stop on rejection. Request connection close and, after complete
framing, check for trailing bytes through bounded peer EOF before inner
close (Darwin native_read distinguishes graceful TLS EOF). Never route this
through the raw loopback socket. Combine framed, peer_eof, closed, transport
EOF, clean inspection, single dial, send count, receiver and Miko evidence.
Destroy any owned HTTP response even if inspection later fails. Preserve
possible_write conservatively on lost evidence and unknown_outcome from
Miko. A possible write without clean completion stays unresolved, including
on cancellation. A syntactically valid prefix settles nothing.

Use the original source and atomic control throughout credential waits,
gate, resolution, trust, writes, reads, validation, cleanup and publication.
Poll before and after blocking work. Keep the first stop, fail on clock
regression, overflow or equality with expiry. Preserve 10 s connect, 60 s
head/idle ceilings and ≤20 ms transport wait slices intersected with time
remaining. Sample revoke data/HUP/error before closing F, check close and
sample cancellation and time again before commit and during sink writes.
Never recurse from Miko control into itself.

Reuse decode_decision, project_system_one and project_extraction. Require
exact model, all and only requested keys and kinds, no error envelope,
no refused sibling, finite unit probabilities, valid choice, score range,
canonical legend and distribution checks, ordered unit box and required
confidence. Require present extraction values, text span, equal list and
span counts and verified scalar slices. Preserve empty strings/lists and
null list locations. Normalize to value. Require checked u64 input/output
counts and sum for OpenRouter, optional validated TypeSafe usage, finite
nonnegative cost and valid optional is_byok. Only successful receipts carry
usage. Emit sorted validated answers, exact model and supported usage via
Decision_Writer. Strip untrusted metadata. Guard decoded strings and final
output against credential reflection, including escaped forms. Keep the
synthetic token guards too. Public refusal can use a fixed diagnostic.

Exit 0 only after successful settlement and complete single-line publication
or pure help. Use 2 for syntax, invalid request and unsupported pair, 3 for
missing/mismatched authority or revocation, 124 for timeout, 130 for cancel,
1 for unavailable transport, credential IO/format, allocation, protocol,
refusal, cleanup or sink failure. Preserve safe 401, 402 insufficient credits,
429 and server diagnostics. No provider body, secret or request in errors.
No output on failure before publication. A short stdout write cannot be
retracted. Stop on failure, never restart the line, require consumers to
discard stdout on nonzero exit and never repeat the POST.

Borrow callbacks synchronously through return only. Keep immutable backing
alive through finish, clear receiver references after send, use wire.Wipe_Arena
for private scratch and explicitly wipe credential, headers and input on all
paths. Check arithmetic, allocations and counts before use. Register
free_decision, free_system_one or free_extraction immediately with the same
allocator even for refusal. Build locally, move one exact owned line only
on success and call decision_result_destroy once. No escaping temporary
slices, copied owners or new workers. Report close errors before returning.

## Offline acceptance for the coordinator

These are planned probes. No execution or live evidence is claimed.
Use a private HOME and temp directory, empty provider environment, generated
valid model M, private synthetic credential pipe and controlled clocks.
Never run a positive public command against real DNS. Use the production
dispatcher with the typed installer bound once in an isolated fixture
process to the real publicturns implementation with test Ops. Separately
exercise real destination, TLS and trust code with the isolated resolver,
listener and test anchors of tests/provider_transport/loopback_tls. Keep
public URL, SNI, parsed authority and origin unchanged. No environment
backdoor in the shipping CLI.

* For each row substitute P, R, B into the complete argv above, W=7, G=9,
  C=3, F=4, N=2000. Substitute M before hashing compact UTF-8 without LF.
  For both decisions use
  `{"model":"M","state":"context","questions":{"answer":{"type":"noul","instructions":"classify"}}}`.
  Expect exact body
  `{"model":"M","questions":{"answer":{"instructions":"classify","type":"noul"}},"state":"context"}`
  with `"assets":{},` inserted immediately after the opening brace only for
  System One. Return answer `{"type":"noul","noul":0.8}` under answer.
  For extraction use exactly
  `{"model":"M","state":"a東京😀","fields":{"items":{"type":"list","items":"text"},"place":{"type":"text"}}}`
  as input and wire. Return items value ["😀","unknown"] with spans
  [[3,4],null] and place value "東京" with span [1,3], each correctly tagged.
  Include model M and usage `{"input_tokens":10,"output_tokens":5}`.
  Compare exact POST origin, Host, single synthetic Bearer, content type,
  length and bytes, no image header, one dial and POST, exit 0, one
  projected line and spent receipt. Repeat with mixed questions, constraint,
  optional TypeSafe usage absent, zero values and empty extraction lists.
* Cross every provider, operation, chat destination, grant field and
  credential source. Try TypeSafe extraction, public without consent,
  missing installation, disabled/ambiguous service, alias, wrong revision,
  copied grant, changed generation, source or deadline, HTTP, :443,
  userinfo, lookalike host, trailing slash, escaped origin, query and
  fragment. Use unread sentinel pipes and count reads, resolves, dials,
  writes and posts. Require zero effects before preflight success. Change
  one body byte, duplicate an escaped key, change model, add assets or
  number/date items. Require zero credential reads and network after
  invalid input. Try empty, colon, newline and 4097-byte credentials,
  descriptor alias and close fault. Require zero POSTs.
* At parsed dial cross all old and new tags and origins. Reject mixed DNS,
  private address, wrong SNI/chain, stale helper generation, swapped
  same-host operation and unknown tag. Require no HTTP bytes. On all rows
  inject 201, 3xx with second listener, 401/402/429, every historical retry
  status, timeout before write and disconnect after partial write. Assert
  at most one POST, zero redirect contacts and accurate unresolved receipt.
* Split headers, UTF-8 and body across reads. Pause after a partial answer,
  cancel or revoke, then release late valid bytes. Repeat before stdin,
  while waiting for C, during trust, after final chunk and before publish.
  Assert sticky exit, no late line, usage or retry and drained handles.
  Test extra frame after terminator, missing graceful EOF, nil receiver,
  bad cost/count sum, mismatched model, mixed refusal, malformed sibling,
  error plus success, reflected token, byte-index span and duplicate aliases.
  Exercise cap minus one, cap and cap plus one for all sizes, allocation
  failure at every acquisition, close, supervision and short sink faults.
* Retain tests/http_turns/check.py and decision_cases.py unchanged as
  loopback controls, including real CLI refusal without --test-loopback,
  and extend external consumer coverage for receipts. Preserve Miko,
  adapter and consumer, agentpolicy, agentusage, aicli, cliargs, http-turns,
  http-models, workflow-http, providers, custom-models, provider-transport
  (public/private probes, trust, launch, session, mutations and TLS),
  cli-matrix, help-guides, operation-check, packages, safety, check-modes
  and migration-ledger gates, all bounds, formal obligations, replays and
  negative controls. Source changes trigger the frozen TLS adapter manifest
  comparison in check.py:186–213. Require independent review of changed
  inputs and any evidence refresh by its owner. Never bypass drift or edit
  validators. Leave dependent gates open pending reconciliation.

Implementation, independent review, coordinator checks and final integration
remain open. Record exact checked revision, full log path and terminal exit
for each future check. Missing, incomplete or synthetic-only evidence cannot
establish live operation.
