# Gate A Darwin trust and deadlines

First design only. Await independent Neon approval before implementation.
This adds acceptance conditions to [provider transport](noko-provider-transport.md).
Keep Gate A open and both `ADAPTER_READY` and `PUBLIC_TRANSPORT_READY` false.
After approval change only `odin/providertransport` and
`tests/provider_transport/trust`. Preserve the resolver, session model,
policy tests, dependencies, host and existing gates.

## One trust decision per handshake

Only the owner may resume the paused handshake. Require a fresh positive
decision for this session, peer chain and approved hostname, successful
cleanup and a fresh stop check. Missing, repeated or late authentication
cannot authorize a write. Retain the existing handshake, ALPN and peer
checks before exposing the Conn.

Local SDK `SecTrust.h` permits inline completion of
`SecTrustEvaluateAsyncWithError` and gives no cancellation or drain bound.
Use one private, single-use Darwin child for blocking evaluation. Reserve
one process-wide slot without queueing. Prepare the child before timed
session work under a bounded launch supervisor. Claim it exclusively for
one session or fail closed. Never spawn synchronously in the dial path.
Unused reservations also expire and require reaping.

* Keep `SSLSetPeerDomainName` and break on server auth. At the first break
  use the macOS `SSLCopyPeerCertificates` leaf-first array described in
  `SecureTransport.h` and `SecCertificateCopyData`. Require evidence that
  extraction neither evaluates trust nor fetches or blocks on trust services.
  Never query an evaluated chain on the owner. Reject missing capability,
  empty input, more than 16 certificates or over 1 MiB total DER.
* Use a fresh inherited Unix socketpair with no public endpoint. Spawn
  only the verified package image with unrelated descriptors closed,
  including stdio and network sockets. Pass no secrets or ambient options.
  Bind both ends to one nonrepeating checked generation, destination and
  auth attempt. Send one versioned frame with that identity, count and
  length-prefixed DER. Use fixed-width big-endian fields, checked sums and
  bounded storage. The child derives the exact SNI name from the destination.
  No session pointers, callbacks, request bytes or TLS keys cross the pair.
* Rebuild each certificate with `SecCertificateCreateWithData`. Use
  `SecPolicyCreateSSL(true, hostname)`, `SecTrustCreateWithCertificates`
  and successful `SecTrustSetNetworkFetchAllowed(false)` before
  `SecTrustEvaluateWithError`. Require OS server identity, current dates
  and chain to system trust. No overrides, custom anchors or fallback.
  Check every status and handle. Release owned CF objects on every normal
  exit. Send only the matching identity and a closed verdict code.
  Require exactly one complete reply, EOF and clean child exit. Reject
  malformed, extra, stale or mismatched data and abnormal exit.

Use nonblocking partial I/O with SIGPIPE suppressed. Poll through exit in
slices of at most 20 ms and remaining dial time, rounded down. Recheck
before effects, after calls, waits and EINTR, and before consuming success.
Cancellation, turn expiry, revocation and phase expiry win in that order
on a fresh tie. Invalidate the channel first on stop or failure. Close
owned ends once, kill the still-owned child with SIGKILL and reap by
exact PID with `waitpid(WNOHANG)`. Serialize signaling and reap to prevent
PID reuse races. Wipe buffers and free with their owning allocator.

Require teardown within 100 ms of stop detection, using a separate
monotonic cleanup budget that permits no further delivery. A missed bound
fails acceptance. Latch cleanup failure, deny success and retain the slot
and PID under the supervisor until reaped, with no reference to released
state. Never detach, block on join or silently recycle the slot. Darwin
gives no hard kill-to-reap guarantee. Keep this gap open until bounded
launch, extraction, termination and drain are demonstrated. Preserve first
fault, allocation and stop facts. Report trust refusal as
`.Tls_Validation` in Handshake and protocol failure as `.Tls_Protocol`.

## Deadlines at the custom dial boundary

Pinned `types.odin` rejects negatives, defaults zero connect/request to
10/60 seconds and inherits request for zero idle. `perform.odin` passes
the smaller of connect and request as connect. Judge only visible values.
After spending the dial and checking the target, before probes or native
work, require 0 < connect ≤ 10 s, 0 < request ≤ 60 s and 0 < idle ≤ 60 s.
Reject unsafe values and checked addition overflow
with `.Invalid_Input` in Dial and sticky policy failure. Never normalize
again in the adapter.

Use the original monotonic Conn start. Bound dial through TLS by start
plus min(connect, request) and final head by start plus request. Intersect
every end with the immutable turn end. Trust only pinned `exchange.odin`
to select phases. Replace `max(head, idle)` with the supplied absolute end
clipped to turn. Repeated head waits keep the same end. Final head starts
idle and only decoded payload renews it, even beyond the old head end.
Metadata and repeated waits buy no time. Check each addition at its base,
fail closed on overflow and count callback time. Next-operation timeouts
can only shorten the effective end. Equality expires and latches `fired`
on guard expiry. Never infer phase from deadline magnitude.

## Offline acceptance

* Add ordinary package tests calling production decisions and linking real
  Darwin bindings. Use pure clock, frame and lifecycle fixtures. Exercise
  stalled send, evaluation, reply and exit, interrupted waits, each stop
  and tie, late success after release and slot reuse, saturation, bad frames,
  trust denial, crash, every acquisition and allocation failure, kill/reap
  errors and repeated close. Assert bounded elapsed time, zero unauthorized
  writes, first fault, balanced allocations, descriptors and child ownership.
  Measure actual child stall and reap separately from simulated events.
* Exercise pinned normalization and the real dial rejection path. Cover
  defaults, inherited idle, masked connect, direct zero, negatives, each
  cap and cap plus 1 ns, overflow, tighter limits and turn clipping.
  Assert zero dial calls on client validation failure and one spent dial
  with zero probes, resolution, connect, TLS and writes on adapter refusal.
  Check just before and at each end, repeated head, shorter and longer
  idle, payload renewal, metadata, callback delay and timeout rounding.
* Keep the compiled helper private to this package for offline proof.
  Require separate review of shipping image identity, packaging, launch
  and supervisor integration. No release fixture path. No DNS, network,
  live credentials, UI, trust-store changes or external TLS tools.
  Synthetic handshake and CLI evidence remain separate open requirements.
* Verification owns the supplied diff, vetted package check, admission
  and serial tracked tests in both modes. Retain complete log paths and
  exit statuses. Missing helper execution, native bounds or any other
  evidence stays open even if the package tests pass.
