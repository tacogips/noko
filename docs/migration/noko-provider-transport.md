# Gate A provider HTTPS dialer

First design. Require explicit approval from read-only design review before implementation.
Keep `PUBLIC_TRANSPORT_READY = false` through Gate A and independent final review.
No checks or provider calls are claimed here.

## Contract

One session admits at most one dial and one TCP connection attempt.
Every application write requires the same live session, exact target, complete
approved answer set, matching connected peer and authenticated TLS channel.
Spend the dial before any callback. Check again before each write, including
partial writes. No early data, redirect, proxy, retry, address fallback,
connection reuse, plaintext or second lookup. A stop or fault permanently
denies further delivery. Only cleanup can advance a terminal session.

The trusted host selects one row independently of the parsed request.
Require `Target.tls`, `.Dns`, non-loopback, port 443 and byte equality of
both host and authority to that row. Even explicit `:443`, case variants,
trailing dots, aliases, literals and userinfo fail. Match the original
`origin` to the host's sealed path and query. Never normalize input.

| Provider | Host | POST origin | Existing authentication |
| --- | --- | --- | --- |
| [openai](https://developers.openai.com/api/docs/quickstart) | api.openai.com | `/v1/responses` | Authorization Bearer |
| [anthropic](https://platform.claude.com/docs/en/api/messages/create) | api.anthropic.com | `/v1/messages` | x-api-key and [anthropic-version](https://platform.claude.com/docs/en/api/versioning) `2023-06-01` |
| [gemini](https://ai.google.dev/api/generate-content) | generativelanguage.googleapis.com | `/v1beta/models/{model}:streamGenerateContent?alt=sse` | x-goog-api-key |
| [openrouter](https://openrouter.ai/docs/api/api-reference/chat/send-chat-completion-request) | openrouter.ai | `/api/v1/chat/completions` | Authorization Bearer |
| [cursor-api](https://cursor.com/docs/cloud-agent/api/v0) | api.cursor.com | `/v0/agents` | [Basic](https://docs.grok.com/build/agents-window/api) with key as username and empty password |

These are supplied compatibility references. Preserve the pinned schemas.
Only Gemini substitutes the admitted model. The historical Rust endpoint
tests at `a5e62e1` allow a custom public base on 8443. Retain that case as
a rejection here. Keep the separate synthetic HTTP loopback path unchanged.

## Ownership and integration

Add only `odin/providertransport`, `tests/provider_transport`, this contract
and scoped task wiring in `mise.toml`. Keep pure value decisions, private
session state and Darwin bindings in separate files of one package.
Import the pinned HTTP package, Odin runtime and standard libraries and
Darwin system APIs. No Miko, adapter, httpturns, CLI or test imports.

Expose a closed destination ID, bounded control inputs, opaque session
creation, a borrowed `http.Dialer`, result inspection and release. Expose
only pure decisions needed by replay beyond these operations. No public
socket, numeric override, trust option, resolver hook or fixture mode.
Other platforms return Unsupported before effects. Missing required Darwin
capabilities block acceptance even if runtime refusal works.

The future host owns admission, grants, credentials, version, target and
Miko callbacks. Before activation require exact generated origin checks.
The current `request_matches` checks a base prefix and slash. The current
`dial_proc` accepts only loopback. A later workflow must bind the reviewed
session to the public branch only, retain `http.new_request` and
`http.perform_with`, and merge session facts before `finish` can report EOF.
Keep Host generation, HTTP framing and decoding in the client. Preserve
the existing response caps, receiver stops, uncertainty and settlement.

Allocate stable session storage with the caller allocator. Copy bounded
binding values. Borrow control context through release and target and I/O
buffers only during their calls. Serialize callbacks and reject reentry.
On dial failure unwind every acquired resource locally. On success
`perform_with` defers `Conn.close`. Close disarms I/O, cancels pending work,
quiesces callbacks, releases resolver and TLS handles and closes the fd once.
Never wait for peer shutdown. Release after return covers unused sessions
and partial setup, wipes scratch and frees storage once with the same allocator.
Invalidate the owner handle. No borrowed dialer survives release.

## Darwin decisions

1. Resolve the absolute approved name with cancellable native asynchronous
   A and AAAA operations. Require a finite snapshot with completion for both
   families. Explicit no-data for one family is allowed. Reject empty totals,
   errors, partial results, truncation, malformed lengths, scopes and more
   than 64 records before deduplication. Never interpret first success or
   a temporary callback gap as completion. No blocking lookup in an abandoned
   worker. Prove bounded cancellation and drain for the selected API.
2. Validate every binary address before selecting the first in snapshot order.
   Admit only ordinary allocated global unicast. Require a reviewed frozen
   prefix table with default denial and special-use exclusions taking priority.
   For IPv4 exclude zero, private, shared, loopback, link-local, protocol,
   documentation, benchmark, multicast, reserved and broadcast space.
   Restrict IPv6 to allocated global ranges within `2000::/3`. Exclude
   special assignments including documentation, transition and tunnelling
   ranges. Deny mapped, compatible, translation, local, multicast and unknown
   forms. Reject a mixed set in either order. Require table provenance and
   boundary vectors at review. No assertion of future routability.
3. Copy one family, address and port into an immutable numeric sockaddr.
   Use nonblocking connect, suppress SIGPIPE, check completion with socket
   error and compare `getpeername` against the full tuple before TLS.
   Recheck the same socket before handing out the Conn. Never pass a name
   to a connecting API. A mismatch closes without application bytes.
4. Bind standard Darwin TLS to that socket. Use the original hostname for
   SNI and OS server identity policy. Require valid dates, chain to system
   trust and hostname verification. Disable auxiliary network fetches,
   session reuse and early data. Offer HTTP/1.1 only. Reject incompatible
   negotiation. No custom crypto, trust bypass or vendor changes.
   Require interruptible handshake, trust evaluation, reads and writes.
   A blocking native call with a timer checked only on return fails review.

## Time and failure

Capture monotonic start before entering `perform_with`. Its custom dial
callback receives only user, target and limits. Supply `Conn.start` and
`now` in the same signed nanosecond domain. Convert the host absolute
millisecond end once against the same clock with checked arithmetic.
Reject missing probes, clock regression, incompatible epochs, overflow and
exhausted budgets. Equality expires.

Intersect all waits with the immutable turn end. From start allow at most
10 seconds through resolution, connect and TLS and 60 seconds through final
head. Honor tighter client limits. After head use the client's absolute
idle deadline with silence capped at 60 seconds and tighter positive control
limits. Only decoded payload advances it. Callback time counts.
`set_deadline` replaces the active phase end subject to the turn cap.
`set_timeout` further limits the next operation. Never let rounding or a
zero default extend time. Latch guard expiry in `fired`.

Poll for at most the smaller of 20 ms and remaining time. Recheck before
effects, after waits, interruption and native calls, before delivery and
return. Check cancellation, absolute expiry then revocation before phase
expiry on a fresh tie. Stop further work immediately. Require bounded
teardown on every path including cancellation during resolution or trust.
Record cleanup failure independently and suppress success. No orphan work.

Keep the first fault and typed phase. Map policy, resolution and connect
failures to `.Policy_Denied`, `.Resolution` and `.Connect` in Dial.
Use `.Tls_Validation` or `.Tls_Protocol` in Handshake. Preserve allocation,
control and timeout facts separately. Return `.Timeout` for expiry and
`.Cancelled` for explicit stop during dial. In Conn return positive progress
with `.Ok`, clean TLS shutdown with `.Eof`, timeout with `.Timeout` and
other failures with `.Error`. Preserve partial progress and sticky errors.
Never convert abrupt TLS truncation into clean EOF. Retain exact stop cause
and connect, head or idle timeout even when the client reports socket I/O.
Latch possible write before the first TLS application send. Never clear it
on zero response bytes, stop or cleanup. Never advise retry. Emit no raw
names, addresses, certificates, headers, bodies or native error text.

## Required evidence

* Prove in Lean that every reachable write transition implies all guards
  above for the same selected tuple and session, and that no continuation
  after stop or release can write. Induct over traces from fresh state.
  Include strict time comparison. Run the theorem without placeholders or
  added axioms. Treat native observations as assumptions.
* Check an independent Quint model of binding, answer accumulation, seal,
  connect, peer, TLS, write, head, progress, stop, close and release.
  Record operation and inputs starting at init. Require deterministic ITF
  witnesses for success and each refusal including late callbacks, repeated
  dial, equality, partial send and teardown races. Replay inputs alone through
  the actual production decisions from an importing consumer. Compare every
  observable at init and each step including pin, effects, deadlines, first
  fault, possible write and ownership. Require compiling mutants accepting
  mixed sets, ignoring peer or trust, allowing equality, refreshing on
  metadata, writing after stop or double closing to diverge on named steps.
  Compilation failure is no witness. Minimize and retain real regressions.
* Exercise all five rows and cross-row substitutions. Cover empty userinfo,
  extra query, alternate port, embedded NUL, metadata address, mapped
  loopback, both sides of each prefix, malformed or oversized answers and
  rebind after selection. Count resolver starts, numeric connects and writes.
  Inject stalls, interrupted waits, clock faults, failed allocations and
  every acquisition failure. Check allocator balance, descriptor counts,
  callback drain, idempotent cleanup and no use after release.
* In both debug and `-o:speed` run the real Conn through the pinned client.
  Use generated synthetic leaf and CA fixtures and isolated literal loopback
  peers only. Substitute resolver events before classification. A test-only
  socket adapter must assert the selected synthetic global tuple, map it
  once to the fixture and verify the actual local peer before translating
  evidence back. Inject wrong address and port. Keep production comparisons
  intact. Exercise native resolver lifecycle separately with local event
  fixtures. No live DNS. Report precisely which native steps were substituted.
* Restrict temporary anchors to the harness trust object. Never install
  trust or disable validation. Capture SNI and decrypted synthetic POST,
  verify Host, exact origin, body and streamed reply. Require zero application
  bytes for unknown CA, wrong SAN, expired leaf and stalled handshake.
  Exercise blocked upload, delayed head, metadata trickle, slow payload
  past turn end, cancellation, revocation, truncated TLS and redirect with
  no second dial. Assert bounded elapsed time and resource recovery.
* Build and run both real `odin/cmd/noko` binaries offline. Check help,
  mismatched grant and valid public refusal before credential consumption
  using synthetic pipes. Retain existing explicit loopback regressions.
  CLI evidence covers nonactivation only. No real provider or credential,
  user workspace, external service or interactive UI.

## Gate and handoff

Add `verify:provider-transport` to the test aggregate beside `verify:http-turns`.
Use its pinned Raven build runner, HTTP TLS preparation and package checks.
Run the package dependency helper on the new package and consumers. Require
the HTTP import and forbid the host dependencies above. Check that unchanged
hosts do not import this package. Compile positive external usage and
negative visibility probes against normal builds. Check native linkage and
absence of test hooks. Run Lean, Quint, replay, mutants, tracked native tests,
consumer and CLI checks. Fail on missing prerequisites or missing cases.

Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
Use `mktemp -d "$root/run.XXXXXXXX"` for private scratch. Set TMPDIR, TMP,
TEMP and isolated fixture HOME there. Separate build modes and traces under
the owned Raven run in `.raven`. Clean only owned temporary paths.
Keep complete logs and final exit statuses for the verification node's
`git diff --check HEAD` and `mise run --jobs 1 verify:provider-transport`.
The coordinator runs `mise run test` on integrated sources.

Leave Gate A open if finite resolution, native trust bounds, peer pinning,
cleanup or any evidence is missing. Offline tests cannot establish live DNS
behavior or provider compatibility. Independent review must inspect native
calls and test substitutions. Only a later reviewed workflow may wire
public execution and verify end-to-end CLI behavior.
