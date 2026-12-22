# R6 generation admission

First design, approved by read-only design review. Implementation follows
this text. Acceptance stays open until independent review and complete
evidence. This covers only serving
admission in [R6](runtime.md) and [entry](service.md). One trusted
parent owns one local reader. No remote identity, provider, write,
repair, hot swap, or general service parity is implied.

## Reference and deliberate differences

Compare `a5e62e1:crates/services/noko-server/src/serving_admission.rs`
and its `tests.rs`. Rust binds an instance and serializes reload and stop.
Failed startup cancels the candidate. Successful reload replaces current
before cancelling old tasks. Stop removes current first. Shutdown allows
250 ms to join then 100 ms after abort. Queue and start check generation
separately. Start refuses a live close lease. Drop removes only its own
generation's session. Control checks current and snapshots actual running
and queued counts. The stream races both bounded frame input and ACK
output against cancellation. Clean EOF ends that stream.

Keep the lease and count semantics below. Use smaller private frames
instead of Rust's 1 MiB JSON lines. Bind generation explicitly on both
channels. EOF here revokes the entire generation. Use stop and reap before
replacement. A failed restart leaves no service. The parent allocates
strictly increasing generations without reuse or wrap and rotates the
bearer each launch. The child cannot enforce history across processes.

## Public surface and ownership

Add only `noko workflow serve --generation G --runtime N --store ROOT`
and `--generation --help` under the same prefix. Register
`noko.workflow.serve.generation` in `odin/operator`, executable discovery,
help and actual dispatch in `odin/cmd/noko`. Select by leading flag.
Preserve catalog precedence and every existing mode including `--once`.
Require literal ordering, canonical positive decimal u64 IDs and existing
runtime root checks. Reject mixed modes and extras with exit 2 before
reading stdin or binding. Help exits 0 without effects.

* New `odin/servingadmission` owns value state, inputs and exact effect
  decisions. No allocation, clock reads, OS, HTTP, CLI, store or provider
  imports. Keep helpers private. Supply monotonic ticks and checked IDs.
* Darwin files in `odin/cmd/noko` own pipes, listener, deadlines, one
  worker and synchronization. Borrow argv through join. Keep a stable
  Runtime_Server per connection with a fresh runtimesession. Mirror its
  existing lifecycle without transferring the shared listener or bearer.
  Borrow headers, body, principal and callback contexts only synchronously.
  Release each response and arena with its owning allocator. Unwind partial
  acquisition in reverse order. Fence first, stop accepts, join before
  freeing shared state, clear mount and wipe credential buffers once.

## Protocol and decisions

Require private inherited stdin and stdout pipes. Reject terminals and
ordinary files. Read exactly 64 lowercase hex bytes and LF as the first
line using the established local bearer rules. Keep stdin open for control.
Validate mount and bind via pinned `transport.listen(0)` on IPv4
127.0.0.1 only. Publish `READY G PORT` only after successful setup.
Start open with current G, no lease and no slot. Nothing is authorized
before readiness. No credential in argv, environment, URL or output.

Use ASCII lines with single spaces and LF. R is a canonical positive u64
correlation ID. Accept `CLOSE G R [S]`, `CONFIRM G R`, `OPEN G R` and
`RETIRE G`. Only the first three matching controls emit
`ACK G R STATE RUNNING QUEUED`. Counts are decimal bits after transition.
Reject a well formed foreign generation with fixed `STALE`, no ACK and
no admission change. Never copy arbitrary input into diagnostics.

| Input | Required transition and effects |
| --- | --- |
| CLOSE | Replace lease owner with R. Default to 120 seconds. Clamp canonical signed i64 S to 1 through 600. ACK CLOSED. |
| CONFIRM | ACK CLOSED only for the live owner. Otherwise ACK EXPIRED. Never extend or clear another live lease. |
| OPEN | Clear lease and ACK OPEN regardless of owner. |
| Identify | Require exactly one correct Host for the bound authority, one full matching bearer via `serve_bearer_ok` and one canonical `X-Noko-Generation` equal to current. Queue only that authenticated slot and emit private `QUEUED G K` for connection ordinal K. |
| Execute | Consume that queued ticket once only if still current, open and carrying this exact server's nonnil principal. Move queued to running and call `runtime_server_execute_proc` once. Otherwise deny before execution. |
| Finish | Drop only the matching G and K. Clear its counts and release resources even on error. No duplicate release or effect on a later slot. |
| Matching RETIRE or control loss | Remove current permanently, discard lease and queued grant, stop accepting and drain already started work within the bound. No retirement ACK. Exit and pipe EOF signal completion. |

Expire a lease at or past its monotonic deadline before current control
or start. Expiry reopens only a live generation. Close permits queueing
but never starts work under lease. Running work may finish. Counts sum
to at most one. Retired is absorbing except for cleanup. No future ACK,
queue, execution or new read grant. Never promote a stale connection.

Serialize decisions in the control owner. Poll control even while the
worker blocks in pinned `serve_one_with_executor`. Give pending control
and hangup priority over listener readiness and worker requests. Use one
bounded synchronous handoff slot. Gate again at execution after the body
and at the confirmed read callback before touching storage. Check live
ticket and running ownership there. Grant at most one read. A grant is
the linearization point. Never hold the state lock across IO. Publish
ACKs in the same serialized turn by atomic nonblocking pipe write after
rechecking current and hangup. Never defer ACKs to a writer queue.
Already committed bytes cannot be recalled.

Keep `runtime_limits`, runtime authorization, resolver principal equality
and `runtime_read_confirmed` on the selected private receipt. Only the
existing single `sessionStatus` query is mounted. No client identity or
store selection. Authentication failure, stale request or closed start
returns no data and does no read. Keep transport rejection and sanitized
GraphQL errors. Unavailable receipts yield RESOLVER with null data.

## Bounds and failures

* At most 16 sequential transport calls including rejects, one request
  each. Start only on listener readiness. No application socket queue.
  Keep pinned header cap 16 KiB, body 32 KiB, document 8 KiB, one root,
  response body 64 KiB and at most 1 KiB HTTP overhead per call.
* Cap each pipe line at 128 bytes including LF, 64 controls total,
  stdout at 12 KiB and fixed stderr at 256 bytes. No input logging.
  Fail closed on malformed or partial control EOF, overflow, broken or
  blocked output, allocation, setup or internal failure. Exit 1.
  Clean control EOF after setup, retirement and budget completion stop
  cleanly with exit 0 after release. Process the final allowed item first.
* Use absolute monotonic limits of 5 seconds for bootstrap, each partial
  control and each transport call, and 60 seconds total. Never reset on
  progress. Pinned transport privately accepts and closes its socket.
  Its per-IO timeout cannot bound trickle traffic. Arm an independent
  process backstop before blocking. On timeout revoke and fail. Allow
  at most one additional second from revocation for drain, then force
  process exit with failure and kernel descriptor release. Do not claim
  orderly cleanup on forced exit. Parent always reaps before restart.

## Acceptance after approval

1. Add `verify:service-generation` in `mise.toml` following
   `verify:graphql-runtime`. Include it in `test`. Require pinned tools,
   package checks and fresh debug and `-o:speed` executables. Fail on
   missing prerequisites. Check transitive imports with `deps.py` for
   host and pure consumer. Compile external positive API and negative
   private access probes. Run checked allocator tests for failure,
   rollback, leaks, double release and repeated slots. Inject foreign
   principal pointers, wrong tickets and counted execute and read hooks.
2. Run a package-local Lean theorem over the decision relation. Prove
   exact ACK payload or absence, start and read grants iff their guards
   hold, count conservation and retirement closure by induction from
   cold state. Include deadline equality and checked maxima. Reject
   proof holes and new axioms. This proves decision properties only.
3. Check independent bounded Quint transitions with deterministic ITF
   witnesses for every row, stale and duplicate events, lease replacement,
   wrong owner, expiry, EOF and drain. Record op and all inputs from init.
   Replay through public production decisions from a separate package.
   Compare all state and effects at every step including ACK fields,
   counts, grants and release order. Require actual mismatches for built
   mutants allowing stale ACK, wrong counts, late expiry, unchecked start,
   second read, EOF survival and old-slot release. Build errors never count.
   Retain seeds and shrink divergences into regression fixtures.
4. Exercise both binaries offline with synthetic private stores and real
   receipts. Assert discovery and exact help, invalid argv before input,
   cold failure without READY, wrong generation, missing, duplicate and
   invalid credentials, malformed framing, limit edges, forbidden roots
   and writes. Compare successful fields with CLI session status. Check
   corrupt and missing receipts, unchanged names, modes and bytes, and
   scan all streams for private canaries.
5. Send valid headers withholding the body. Wait for QUEUED, close and
   confirm exact counts, then complete and require denial. Reopen and
   serve a fresh reader. Check stale control leaves current usable.
   Repeat the barrier with RETIRE and with stdin EOF. Require no data
   or subsequent ACK even with trailing controls. Exercise partial headers,
   stalled body, disconnect, slow output, blocked parent pipe, connection
   exhaustion and forced shutdown. Assert deadlines, exit status, pipe
   closure, released port and child reap. Restart with higher G and fresh
   token. Reject old generation and old credential independently before
   proving the new reader works. Use pipe events, socket readiness and
   bounded waits only. No sleep assertions.

Resolve the build root with `python3 -B scripts/odin_paths.py` before
changing HOME. Use a private `mktemp -d "$root/run.XXXXXXXX"` for HOME
and all temp variables. Keep Raven binaries, traces and complete logs
separate under `.raven`. Use isolated Raven run scratch and clean only
owned scratch. No live providers, personal data, external services or UI.

The verification node records final statuses and complete log paths for
`git diff --check HEAD` and
`mise run --jobs 1 verify:service-generation ::: verify:graphql-runtime`.
The coordinator runs `mise run test` after integration. Merge only the
additive discovery, dispatch and task entries alongside concurrent lanes.
Preserve existing gates, proofs and dependency pins. Keep acceptance open
until independent review and complete evidence.
