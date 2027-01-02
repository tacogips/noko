# Local workflow GraphQL inspection

Design contract for macOS, Odin dev-2026-12. This is a proposal for review. The acceptance criteria below describe work to verify.

## Invariants

| ID | Required property | Production boundary | Evidence |
|---|---|---|---|
| I1 | Only one successful inspection can supply a run. No listener before validation, secret acquisition and mount. No read after publication. | snapshot builder, startup | A1–A2, startup failure injection |
| I2 | Only counts, zero-based indices, topology and fixed diagnostic codes can flow from the file to a response. | frozen snapshot, schema, resolver | A2–A4, differential redaction |
| I3 | Every resolver requires the current principal, query kind, known root and valid arguments. A denied sibling prevents all dispatch. | identify, policy, engine preflight | A3–A4, admission traces |
| I4 | Every accepted slice is within its initialized prefix. Invalid arguments produce no slice. | shared page decision | Lean P, A5 |
| I5 | One owner per native allocation and descriptor. No move after borrowing, no release during use, no duplicate close. | mount owner, request arena, session | Lean R, Quint Q, A6–A8 |
| I6 | Each transport attempt consumes a finite slot before entry. No concurrent dispatch, deadline extension by traffic or restart after stop. | process loop, session transitions | Lean B, Quint Q, A7–A8 |

## Host boundary

Only the exact argv prefix `noko workflow serve` branches in `odin/cmd/noko/main.odin`, before the existing workflow dispatch. Pass the remaining borrowed arguments to flowapi. Keep other workflow tails, ai, pdf, version and existing discovery output unchanged. Return through cleanup before main calls os.exit.

- `noko workflow serve --help` describes input, stdin, URL, limits and static semantics. Exit 0 with no secret read, file open or bind.
- `noko workflow serve [--once] FILE` takes exactly one explicit local path using flowgraph.valid_path_arg and MAX_PATH_BYTES. Reject other forms with fixed usage and exit 2. No implicit config, URL handling, stdin workflow, listener options or token flag.
- A trusted launcher generates 32 fresh cryptographically random bytes per invocation, retains them for its client and pipes exactly 64 lowercase hex characters plus LF to stdin, then closes the pipe. Require this exact record and EOF within the startup deadline. Reject terminal input, truncation, bad alphabet and trailing data. Freshness is a launcher obligation. No token generation from predictable values, environment fallback, file, echo, logging or inherited child. Keep a fixed buffer, clear it on normal teardown and clear staging copies promptly.
- On success write one complete ASCII line `http://127.0.0.1:PORT/graphql` plus LF to stdout. PORT is numeric and kernel assigned. Failure to publish is fatal. All host errors use fixed codes on stderr. Never interpolate OS messages, arguments, source text, query, header, response or credentials. No access log. Ignore SIGPIPE before writes. Bound even blocked startup and diagnostic writes.

Keep one package `odin/flowapi` with private loader, schema storage, callbacks and Darwin host. Import `../flowgraph`, `../../vendor/odin-graphql/graphql` and its `transport`, plus standard library packages. Keep the pure session and arithmetic decisions callable from external replay without starting the process host. Provide an opaque owned service handle with create-from-bytes, authenticated in-memory JSON execution and destroy for external library tests. No public raw server, principal bypass or mutable snapshot API. No ai, pdf, Miko, provider, workflow runner, proof runtime or test dependency in production. Check direct imports, compiler source lists with the package-design deps helper for library and CLI, and linked dependencies separately.

### Reference comparison

Reference tree `.raven/noko-flowapi-reference`, revision `3c7ee3803cbf1a57c79f0bdfd16bedb5c5fa20e7`:

- In `crates/sdk/noko-tool-kit/src/graphql`, mod.rs sets budgets, lexer.rs, ast.rs and parser.rs describe one bounded operation, validator.rs and coerce.rs account for inputs, defaults and variables. runtime.rs binds a tier-specific catalog to resolvers by kind and name, orders bounded asynchronous query results and masks private failures. projection.rs checks whole results including hidden members before recursively projecting aliases and lists.
- Use the pinned Odin engine for those language and projection responsibilities. Its supported operation selection, fragments and directives follow the pin. Run serially. Supply a fixed inspection schema, smaller budgets, principal, policy and typed values. No Rust catalog loading, published resolver messages, schema printer, mutation or subscription surface.
- `crates/services/noko-server/src/workflow_ops.rs` checks a host grant, identity, cancellation, owner, workflow, scope ceiling and pinned origin before specific step dispatch. Ordinary fallback cannot grant workflow authority. Here the only grant is read access to this run's static snapshot. There is no plugin fallback, private execution, create/register/run, improve/context/apply, registry, SQLite, provider, nested workflow, remote fetch, file selection by query or executability claim.

## Building the immutable view

Open the supplied regular local file once using Darwin nonblocking, close-on-exec, no controlling terminal and no final symlink following. Check the opened descriptor with fstat, reject nonregular and nonlocal volumes, bound the read through EOF to MAX_INPUT_BYTES plus one detection byte. Close on every outcome. The launcher supplies a local path on a local filesystem. No discovery, traversal of workflow references or reopening. Use the same bytes throughout. Concurrent file changes cannot cause a second lookup. This is validation of captured bytes, with no filesystem transaction guarantee.

Call `flowgraph.inspect_bytes` first. On any failure stop before binding. Respect its 1 MiB, depth 64, 128 nodes, 128 steps, 1024 transitions and 128-byte ID bounds. Its private Workspace and host_snapshot are inaccessible. Its public output line supplies entry, steps, transitions, unreachable and cyclic, omitting node bindings and endpoints. Do not infer edges from counts.

Use a bounded structural cursor over the accepted bytes to recover only the missing associations. Match decoded keys and IDs including JSON escapes, skip opaque subtrees without storing them, and check capacity before every append. Follow project.odin at the exact structural levels only. Resolve node id in declaration order, step id and nodeId in step order, and fromStepId to target.toStepId in transition order. Synthesize one step per node only for absent steps. Default entry to step zero. Resolve forward references after collection. Reject any disagreement, missing mapping or index outside its prefix. Preserve parallel edges, self edges and unused nodes. Never interpret condition or label.

Run the public analyzer_init/load/pivot/report on resolved step edges through Done. Cross-check counts, entry and both ordered diagnostic lists against the entire inspect result, for example by reproducing its canonical line in bounded scratch and comparing exact bytes. This catches summary drift. Test endpoint mapping independently since identical summaries can describe different graphs. Free the original inspect allocation, source, ID tables, analyzer and comparison scratch before publication. Freeze only fixed-capacity numeric rows and counts. No source-backed strings, raw IDs (even valid IDs may encode secrets), variables, prompts, paths or labels survive. No reload.

## Query contract

~~~graphql
type Query {
  metadata: Metadata!
  nodes(offset: Int!, limit: Int!): [Node!]!
  steps(offset: Int!, limit: Int!): [Step!]!
  dependencies(offset: Int!, limit: Int!): [Dependency!]!
  diagnostics(offset: Int!, limit: Int!): [Diagnostic!]!
}
type Metadata {
  nodeCount: Int!
  stepCount: Int!
  dependencyCount: Int!
  diagnosticCount: Int!
  entryStep: Int!
}
type Node { index: Int! stepCount: Int! }
type Step { index: Int! nodeIndex: Int! }
type Dependency { fromStep: Int! toStep: Int! }
type Diagnostic { code: String! stepIndex: Int! }
~~~

Indices are zero-based within their own declaration arrays. Node stepCount counts references. Dependencies are directed local control-flow transitions including repeats. Diagnostics concatenate UNREACHABLE then CYCLIC in ascending step order within each group. A step may appear twice, hence at most 256 rows. Entry is reachable even without a cycle. Counts permit traversal without a cursor or extra fetch.

All list roots require both integers. For initialized length n in 0..1024, accept exactly 0 ≤ offset ≤ n and 1 ≤ limit ≤ 32. Return the half-open interval starting at offset with length min(limit, n − offset). Equality at the end gives an empty list. Reject signed negatives, past-end offsets and excess limits before narrowing, subtraction or addition. Use the same decision in authorization and resolution. Never clamp invalid input or form offset + untrusted limit.

For example, send this JSON with HTTP/1.1 POST /graphql, Host matching the printed authority, application/json, exact Content-Length and one Authorization header.

~~~json
{"query":"query Page($o:Int!,$l:Int!){m:metadata{dependencyCount} links:dependencies(offset:$o,limit:$l){src:fromStep toStep}}","operationName":"Page","variables":{"o":0,"l":2}}
~~~

Use `transport.listen(0)` and verify bound IPv4 127.0.0.1 and port before announcing. No wildcard, hostname resolution, IPv6 or outbound connection. `transport.serve_one` owns HTTP framing. After framing and size checks, identify requires exactly one ASCII case-insensitive Authorization name and exact trimmed value `Bearer <record without LF>`. Reject duplicates, combined values and malformed credentials. Compare all 64 token bytes without a first-difference exit. Require the numeric Host and port above. Return 401 on identity failure before engine execution. Initial header reads may already contain body bytes. No trust in peer address or JSON identity. The in-memory path checks the same credential before execute_json.

Return a pointer to a unique live principal member of this owner. Compare pointer identity before dereference. Authorize only that principal, Query and the five schema names with correct coerced arguments. Deny by default. The engine plans all operations and authorizes all planned roots including skipped ones before resolution. Resolve only selected included fields, checking policy again. Use gql.Value lists and objects with schema names. The engine handles aliases, validation, output projection and errors. Never return JSON strings containing rows. Request aliases are caller-supplied response keys. No host source data is used for keys or error messages.

Use one validated gql.Limits value for mount and execution. Set body_bytes 32768, document_bytes 8192, tokens 1024, depth 12, container_entries 128, input_value_nodes 512, selections 128, aliases 32, root_fields 8, fragment_expansions 32, result_nodes 2048, projected_nodes 4096 and response_bytes 65536. Transport header buffer is 16384 bytes. Expect transport 400 for bad envelopes, 413 for oversized bodies, 405 for wrong method, 404 for wrong target and 415 for wrong media after valid framing. GraphQL rejection can be HTTP 200. Check the envelope and dispatch count.

## Ownership and termination

| Storage or handle | Owner, lifetime and release |
|---|---|
| argv, library input and credential | Borrow only during construction. Copy the credential into owned storage. CLI owns and releases its read buffer. Library callers own their input. |
| Service | Allocate once with a saved allocator at its final address before taking interior pointers. Initialize in place. Never return the struct by value, relocate, append to growable backing or copy after linking. A single caller owns the handle and serializes calls. Destroy through the owning slot, clear it, wipe the credential and free once with the original allocator. |
| Schema and server | Embed fixed arrays for types, fields, roots, arguments and any custom wrapper vectors in the service. Use literal names and the pin's static ty_nn and ty_nn_list_nn_items wrappers. Build slices only over initialized members. mount borrows the entire schema graph and host. Keep both alive through final response construction. No slice literal local to a returning builder. No separate vendor server destructor. |
| Principal, arguments, headers | Principal address is stable for this run. Headers, args and request slices expire with the call. No retained request pointers, caches or callbacks after teardown. |
| Result tree | Allocate every list and Field_Value backing slice in the explicit resolver arena, including nested rows. ctx.odin restores the backing context allocator during callbacks. Check each allocation before writes, fail closed on error. Use only literal strings and copied scalars. Never return slices over local arrays. |
| Response | Transport destroys its own response and arenas before returning. Library caller destroys each successful execute_json response exactly once with the same supplied allocator, independent of service lifetime. No double destruction on errors. |
| Listener and client | Host acquires listener on listen success and immediately installs one close_listener cleanup, including endpoint or announcement failure. Only serve_one accepts, owns and finishes the client. Host never closes an accepted descriptor or races another thread against it. |

Unwind partial initialization in reverse order, publishing a handle only after complete success. Stop admission before closing the listener, then release the service after all synchronous borrowers return. No shared process signal changes in library calls.

### Process budgets

Default 64 attempts, `--once` exactly one slot. Each connection carries at most one request and closes. Serial execution allows queued clients in the pin's backlog of 16. A slow client can delay others. No worker, fork, detached timer process or daemon.

Use an absolute run deadline of 60 seconds from before secret or file input, including idle accept. Bound startup to 10 seconds. Poll listener readiness in bounded intervals against monotonic time. Reserve one slot immediately before serve_one and bound that whole call, including a stale readiness race, to 8 seconds or the remaining run time, whichever is less. Recompute remaining time after interruptions. Never refresh the run deadline. Treat a hard timeout as terminal for the entire process.

The pin hides the accepted socket. It sets 5-second per-I/O timeouts without checking success. They cannot enforce elapsed time against drip traffic. Use a checked Darwin process timer (ITIMER_REAL with SIGALRM) armed before blocking work, including startup, readiness output, idle waits and service calls. Re-arm from absolute deadlines, rounding down with a nonzero minimum, stop immediately when time is exhausted. Keep the watchdog active through cleanup. Fail closed before serving if timer or signal setup fails. Do not assume inherited signal masks or dispositions. Install and unblock SIGINT, SIGTERM and SIGALRM in the CLI. Use only async-signal-safe termination in these handlers, e.g. libc _exit with 130, 143 and 124 respectively. No allocator, logging, deferred cleanup or fd manipulation in a handler. CLI owns these dispositions through process exit.

Normal and recoverable paths run defers. Hard expiry and interruption use process teardown for kernel descriptor closure and address-space reclamation, including during vendor I/O. They cannot guarantee explicit memory wiping or a final response. No persistent side effect, child or temporary file requires a handler. Distinguish this terminal path from orderly close in tests and proofs. Verify port release and process exit in both cases.

A returned HTTP exchange with Serve_Error.None consumes a slot regardless of status, including denial. Continue until the last slot, then exit 0. A client .Io consumes its slot and permits another if available, exit 1 if it ends the run. A failed accept, invalid configuration, OOM or other host failure stops with 1. Do not infer successful delivery from status alone, as the pin ignores rejection-write failures. Never retry the same connection. Deadline expiry is 124 even without a client.

## Executable obligations

Put the pure decisions below in production Odin and call them from the real paths. Neon design reviewer alone owns `proofs/Flowapi.lean` and `design-review.md`. These are requested theorems and observations, with no proof claim in this document.

- **P, page.** Define accepted and (start,count) by the formula above. Rejection yields (false,0,0). Prove equivalence in both directions, start + count ≤ n, count ≤ 32, exact truncation, no underflow or overflow and progress away from the end. Handle invalid n. Encode signed i64 arguments as their raw UInt64 bits at the comparison boundary. Values with the high bit set exceed every valid bound. Prove the guard before conversion to smaller widths.
- **B, slot.** Given UInt64 cap and used, reserve iff 1 ≤ cap ≤ 64 and used < cap. Return used + 1 only on success, unchanged otherwise. Prove strict progress, no wrap, bounded success and permanent exhaustion for fixed cap. The phase guard is separate.
- **R, release.** For an owned resource, active borrow and stop requested, permit orderly release exactly when owned and stopped with no active borrow. Clear ownership on release, preserve it otherwise. Prove idempotence of the resulting state, at most one release event without reacquisition and preservation during a borrow. Apply in order to listener then service, including startup rollback without listener. Kernel teardown is outside R.
- Export fixed-width scalar decisions for comparison, e.g. page acceptance/start/count, reservation acceptance/new used and release event/new ownership, Boolean outputs 0 or 1. Check the ABI and initialize Lean once in the comparison executable only. Prove the scalar specifications without sorry, admits or new axioms. Native pointer stability, OS behavior, timing and compiler correctness require separate tests.

**Q, session.** Model a finite pure transition system in Quint. Start at New with no resources or attempts. Track phase, cap, used, serviceOwned, listenerOwned, busy, authenticated, admitted, stop, last decision and release events. Record op = "init" initially and record every operation and its inputs in the post-state. Model small caps 1 and 2 and both outcomes of each guard.

| Action | Guard and effect |
|---|---|
| prepare, bind | New → Prepared after validated mount, then Ready after listener acquisition. Each sets its own ownership bit. Failure requests stop with only prior resources held. |
| begin | Ready and live, both resources owned, B succeeds. Charge once, clear request flags, enter Busy. |
| identify, check, dispatch | Within Busy, successful identity precedes policy. Model check as the aggregate all-root gate. Denied or invalid input cannot dispatch. Dispatch requires admission and a live borrow. Multiple selected roots share the slot. |
| finish | After serve_one returns, end borrow and clear identity and admission. Resume Ready only for a nonfatal result with capacity and no pending stop. Otherwise drain. A framing failure can finish without identify. |
| stop, release | Stop latches even during Busy, forbids new work and waits for finish on orderly paths. Drain using R in reverse acquisition order, then Closed. Repeated stop or release has no second effect. |
| hard exit | Abstract terminal kernel reclamation from any live state, with no orderly release event. No subsequent action can reopen the run. |

Other invalid transitions reject without changing protected state. Assert used ≤ cap, busy implies both owned, listener implies service, dispatch implies current identity and admission, stop forbids begin, release implies no borrow, and Closed owns nothing. Assert event properties using pre-state witnesses or transition checks. Check exhaustion at cap one, stop while busy, failed bind, denied then allowed, abort, expiry and double-close traces.

Replay from an external package using production decisions. For the aggregate admission abstraction, drive the actual mounted engine with synthetic requests and observe resolver entry, including zero calls on late denial. The pin has no public all-roots-sealed callback. Do not set a global admitted flag on the first policy allow. Keep model observations separate from production state where the engine owns a transition. Compare every observable at init and each step, deriving actual results from inputs only. A hard-exit trace abstracts process death, tested separately by the coordinator.

## Acceptance matrix

| Case | Required observation |
|---|---|
| A1 CLI isolation | Help, invalid grammar, missing/extra path, token on argv, malformed/empty/short/long stdin, blocked pipe, failed output, directory, FIFO, symlink, absent file and invalid JSON never yield a usable endpoint. Verify expected exits, fixed diagnostics and cleanup. Exercise unchanged ai help, pdf help, workflow inspect success/error and version offline. |
| A2 snapshot | Use disposable JSON with nodes A,B,C, steps x→B,y→A,z→B, entry y and edges y→x twice, x→x and z→z. Expect node counts [1,2,0], step bindings [1,0,1], entry 1, edges [(1,0),(1,0),(0,0),(2,2)], unreachable [2], cyclic [0,2]. Example query returns m.dependencyCount 4 and two links with src 1 and toStep 0 only. Replace/delete file after readiness and repeat unchanged. Cover escaped keys/IDs, opaque decoys, implicit steps, forward references, invalid refs, extends, duplicate structural keys, remote targets, exact limits and one over. |
| A3 projection | Compare parsed library and real HTTP responses for the example, nested aliases, repeated roots, omitted fields, fragments, skipped fields and operationName. Reject syntax errors, missing/wrong variables, conflicting aliases, invalid siblings, unknown fields, path arguments, mutations and subscriptions. Instrument resolver calls. No dispatch on preflight rejection, including denied skipped roots. |
| A4 authority and secrecy | Missing, wrong, duplicate mixed-case, combined, malformed and previous-run credentials fail. Test valid after invalid and reverse, wrong Host, nil and foreign principal. Check transport status and error envelope separately. Seed distinct canaries in IDs, prompt, variables, paths, condition, label, headers and bad inputs. Scan stdout, stderr and replies on success and failure. Changing only private content must preserve the public view. |
| A5 bounds | Test empty, first, middle, exact end, past end, negative, zero limit, 32/33, truncated final page, all pages concatenated, signed extrema and raw UInt64 maximum. Compare P, B and R to native decisions on boundary products, all Boolean combinations and every legal slot count. Exercise header, body, depth, alias, expansion, result and response budgets at reachable boundaries. |
| A6 lifetime | External consumer calls after constructor returns, overwrites input and churns stack/heap between calls, checks nested lists across repeated requests and destroys responses with their allocator. Inject allocation failures through construction, mount, resolver and response paths. Track outstanding allocations, close events, no dangling reads, double releases or published partial handle. Run debug and optimized binaries. |
| A7 transport | Coordinator alone launches real production CLI and disposable loopback clients. Check bound endpoint, valid POST, method/path/media/framing failures, pipelining, disconnect during body and response, recovery where slots remain, queued simultaneous clients and exhaustion. Verify --once exits after first valid, denied, malformed or aborted attempt independently. No second dispatch. |
| A8 termination | Coordinator observes idle expiry, incomplete header/body, steady drip faster than socket timeout, blocked reader, SIGINT and SIGTERM while idle and busy. Assert bounded elapsed time with scheduling tolerance, exit status, client EOF/reset and listener gone. Reap every process. No external service or live credential. |
| A9 verification controls | A deliberately wrong page endpoint, double release expectation and altered post-state in scratch must each make the relevant comparison fail at the intended assertion. Restore correct inputs and require clean reruns. A compile error is no counterexample. |

### Evidence protocol

Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME. For isolated runs create `mktemp -d "$root/run.XXXXXXXX"`, set TMPDIR, TMP and TEMP to that directory and clean up only that run. Use a separate unique `.raven` directory for verification binaries, traces, seeds and complete logs. Keep reports here. Run foreground commands to terminal exit and record command, exit status and complete log path per check. No passing result from truncated output.

Use the pinned `.raven/raven` CLI for Lean and Quint integration, inspect generated bindings and compare with production Odin. Use standalone Quint 0.35.0 with `--backend rust` for simulation, record invariants, bounds, coverage and seed, and replay ITF through production code. Shrink any deterministic divergence, confirm failure then correction and retain a minimized regression under tests. No npm or Node. Report theorem scope, bounded exploration, native comparisons, negative controls and transport evidence separately. Coordinator owns synthetic network runs and full-suite `mise run test`. No dependency, submodule, workflow or mise configuration changes.

### Design-stage evidence

The offline check exited 0. Complete log at `.raven/flowapi-design.F3rj2I0G/check.log`. From that directory's sources, the check ran Python document assertions and built and executed a disposable caller of flowgraph.inspect_bytes with Odin dev-2026-12-nightly:709b1cf. It confirmed the 13 limit names, header cap, list wrapper, example JSON, matrix row counts and A2 inspection summary (entry y, 3 steps, 4 transitions, z unreachable, x and z cyclic). The first wrapper exited 1 due to a read-only zsh variable and is excluded from passing evidence. This check does not exercise a mounted schema, endpoint mapping, server, proofs or model.
