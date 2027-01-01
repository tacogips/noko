# X reader oversized reply timing repair

## Failure and invariant

The reported social run at `9eacf33fd` reached the assertion at
`odin/connectors/x/reader_probe/probe.py:191`. The supplied xdiag181
observation for the original synthetic driver was `1 0 Cancelled` after
8.0097 s. The required sole output line remains `1 0 Invalid`, with one
request and zero published events. This is the only reported failure so
far. Neither that observation nor historical scoped successes establish
a completed run.

Compared with `ebe59b3cb`, the original revision has identical X,
soceffects, transport and native social sources. The probe blob is
`9d0d3b647f3e70cdd167a690ffcfce708d0aad3e` and the social matrix blob is
`f97839511f5e60b3f3647f7834c63a92d78f7c25` at both revisions. The intervening
diff covers integration notes, two browser-account files and the Emaki
gitlink. This comparison says nothing about binary identity or host load.

In `x/stream_darwin.odin` the sample shares one monotonic deadline across
attempts and passes 1 MiB to `soc.read_frames`. In
`soceffects/frames_darwin.odin` the per-connection buffer allows one extra
byte for CR. Another non-LF byte when full stops with Invalid before
publication. Expiry with no such verdict can yield Cancelled. The peer
currently makes over a million synchronous TLS writes before finishing
this one line. The observation fits deadline exhaustion during delivery.
It does not isolate writer cost from HTTP decoding or scheduling.

Preserve the [reader policy and evidence](native-completion-tasks.md#x-reader-prerequisite-and-evidence)
and [stream contract](xcompletion.md). One-byte HTTP chunks force framing
across arbitrary data boundaries. Separate writes also exercise fragmented
delivery, including the two UTF-8 bytes of é, CR/LF and a partial JSON
line discarded on reconnect. A write guarantees neither a TLS record nor
a receiver callback boundary. Only the oversized case may change write
boundaries. Its purpose is to reach the frame bound while still live.

## Private peer change

In `probe.py` introduce one private immutable module value
`_OVERSIZED_LINE: bytes` using the exact expression currently at line 190,
`b'{"data":{"id":"99","text":"' + b"x" * 1048576 + b'"}}\n'`.
Queue that object only in the existing 200 oversized reply. Keep the
two-element reply structure. Use identity with this unique object in the
bytes branch, never a length threshold, content match, route, request
ordinal or configurable switch. An independently allocated equal bytes
object must still use the ordinary path.

The sole new callable is
`_write_oversized(write: Callable[[bytes], int]) -> None` from the private
peer module, with Callable from collections.abc. Pass the existing
blocking `self.wfile.write` bound method. Read only the named fixture.
For each successive slice of up to 1024 payload bytes, join the original
six-byte encodings `b"1\r\n" + bytes((byte,)) + b"\r\n"` in order and
write the resulting bytes once. Check the full count for grouped writes,
raising OSError on short output. Retain the original byte loop verbatim
for every other bytes reply. Both paths share the existing separate
`b"0\r\n\r\n"` write exactly once after normal completion. Keep the
same enclosing BrokenPipeError, ConnectionResetError and ssl.SSLError
handling for early client stop. No unconditional terminator on failure,
retry, wider catch, flushing change or artificial delay.

| Complete nonclosing sink | Required value |
| --- | ---: |
| Payload bytes and HTTP data chunks | 1,048,607 |
| Full writes of 6,144 bytes | 1,024 |
| Final data write of 31 chunks | 186 bytes |
| Total body writes including the five-byte terminator | 1,026 |
| Encoded body bytes including terminator | 6,291,647 |

The module owns the literal for its lifetime. The handler borrows the
writer synchronously and owns only one batch's temporary data at a time.
No full encoded copy or per-line list of chunks. Keep the locked request
record and queue pop, then write outside the lock. Keep HTTP/1.1, status,
headers, connection close, nonbytes Content-Length JSON path, private
profile, ephemeral certificate, server shutdown, worker join and cleanup.
The driver retains its store, roots and borrowed test grant for api.x.com
at 127.0.0.1 on the ephemeral port with zero resolver fallback. No Odin,
network configuration, sandbox, imports across packages, CLI, production
behavior, task graph or validation tool changes.

## Pin and offline controls

Review the peer diff and its one digest substitution together, following
[the Instagram precedent](instagram-peer-pin.md). In
`tests/native_completion/social/matrix.json` replace only the 64 hex
characters under `sha256` for the unique
`odin/connectors/x/reader_probe/probe.py` entry, currently
`947283af9f6f69b753d56353b2b36bf4dd953b2a0e83b184ea119015fffb69e7`.
Compute SHA-256 independently over the final complete peer blob including
its newline. Record both blob IDs and digests before and after. Preserve
modes, key order, formatting, cases, recipes and all 15 other pins
(nine socialnative X files, execution TLS, both social JSON inputs,
services discovery, processing TLS and Instagram). Verify all 16 against
real sources. No automatic refresh. The future relocation in
[connector-public-open-boundary](connector-public-open-boundary.md)
requires byte preservation and cites the old hash. Explicitly reconcile
its baseline to the reviewed replacement before that separate move.
Do not relocate anything here or accept either digest interchangeably.

Add socket-free regression cases to the existing
`tests/native_completion/social/test_social.py` suite using its real
reader import. Exercise Peer.do_GET with a synthetic queue, request,
header recorder and counting writer. Independently reconstruct the exact
line and compare each emitted six-byte frame against the next expected
byte, checking every boundary, counts, suffix, LF, sole end and EOF.
Reject a single large HTTP chunk, dropped or duplicated data, an extra
end, an unbounded write and the old million-write shape. Check a distinct
equal payload, the fragment, CRLF-wrapped selection, closed, cancelled,
blank and saved streams for exactly one data byte per write plus the
separate end. Check nonbytes JSON and headers. Inject early disconnects
and short writes, requiring no further output or hidden unrelated error.
A real reader may stop before the tail. The nonclosing sink supplies
complete byte evidence independently of the driver verdict.

Keep the real-file digest test, redaction tests, fake dispatch and
mid-run drift invalidation. Private fake peers rehash their own copies
and cannot prove the real pin. In disposable copies require clean plan
and complete baselines, then reject old matrix with new peer, old peer
with new matrix and one-byte drift at both stages with exit 1 and
`Social coverage: social control input differs: odin/connectors/x/reader_probe/probe.py`.
Planning must fail before dispatch even for frozen-discovery alone.
Preserve missing and duplicate case, selector, mode, producer, inventory
substitution, wrong name/count, disabled assertion and strict marker
controls. Keep all five shared control suites complete with no skips.

## Coordinator acceptance remains open

1. Use prepared private offline runs with assertions enabled, clean
   HOME/XDG/temp, closed stdin, synthetic credentials and the existing
   sandbox profiles. Keep real profile, keychain, resolver and external
   network denials. Run shared completion controls and focused
   `x-reader-units x-reader-probe` through social.sh with the required
   absolute sibling executables. Require exactly one Successful
   `reader_probe.reader_probe_installs_and_binds_reader_policy` per mode,
   including lease 15/8, conflict at 16, filtered 10/8, absent other
   reader and cleanup. Keep the single x-reader-driver build with empty
   extra flags, absolute peer and --driver, private case cwd and .raven.
2. Time the oversized invocation externally in repeated fresh synthetic
   loopback trials with the same driver identity, mode and load recorded.
   Compare with xdiag181 and report individual elapsed times and verdicts,
   including failures. Require reproducible Invalid with margin inside
   8 seconds. If insufficient, measure 2048 chunks per write (12,288
   bytes maximum) under matched conditions with the same wire oracle.
   Record the comparison for review before changing the bound. If the
   decoder still exhausts the budget, leave the repair open. Never retry
   a failed gate into a pass, enlarge HTTP chunks, shorten the line,
   permit Cancelled or extend the 8 s sample, 12 s driver or 15 s child
   limits. Keep the 1 GiB, 15-request, 30 s grant and every parser bound.
3. Require all original exercise assertions with drained queues, exact
   GETs, host, bearer and paths. Retain projection, partial lookup,
   pagination, malformed and redacted provider errors, four-call timeline
   and all zero-call denials. Reconnect must emit only 43 with é and
   `0 1 Exhausted` after two calls. Keep closed `1 0 Refused`, cancellation
   after one event `1 1 Cancelled`, oversized `1 0 Invalid` with one call,
   blank then 403 with two calls, filtered saved success then refused
   restart without traffic and three-event refusal without traffic.
   Keep auth-only bounded diagnostics. Never expose child data or secrets.
4. Clear selectors for unfiltered verify:completion-social in ordinary
   and release configurations. Preserve none and release-only speed
   policy, build custody, plan and complete receipts, exactly one
   `X reader TLS assertions completed.` and final `Exit status: 0` in
   the complete probe log. Retain revision, hashes, modes, planned and
   actual dispatch, selections, groups, commands, build plan, final exit
   statuses and full private log paths. Missing logs, timeout, partial
   runs or failed cleanup leave acceptance open. Focused diagnostics
   cannot replace integration, safety, release or stage-four gates.

This is bounded grouping of existing fixture output. It introduces no
state machine or exact algorithm requiring new Quint or Lean obligations.
Retain existing models, proofs, replays, mutation controls and bounds.
Only source inspection was performed for this design.
