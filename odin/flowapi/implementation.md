# flowapi implementation notes

Implements the approved `design.md` (`design-review.md` line one `APPROVED`,
design digest `a7f67045…`, proof digest `05ea5052…`) as `noko workflow serve`.
`design.md`, `design-review.md` and `proofs/Flowapi.lean` were not edited. No
submodule, `mise.toml`, workflow, dependency or other package was changed. The
only file outside `odin/flowapi` that changed is `odin/cmd/noko/main.odin`
(one import and a four-line branch).

## Verification status (retry 4: signal fix written, NOT yet re-run)

Retry 4 started from the executed log of retry 3 (`.raven/noko-flowapi-check.log`,
16:36). With loopback and slow now run by default, design, deps, check, unit,
consumer, model, replay, lean and existing PASSED; cli, loopback and slow FAILED:

- Root cause of every signal and deadline failure (SIGINT -2, SIGTERM -15,
  SIGALRM -14 instead of 130/143/124; blocked stdin, blocked reader, drip
  header/body): the handlers never took effect, so default signal actions
  killed the process. `install_signals` took each handler's address with
  `cast(uintptr)cast(rawptr)proc`. It now uses `transmute(uintptr)proc`, the
  form `aicli/host_darwin.odin` already runs in production. This is the
  hypothesis that fits all 17 signal-shaped failures; it is unconfirmed until
  the rerun.
- Two test-expectation bugs in `check.py`: closed-stdout `--help` returned
  `out None` because stdout was not a PIPE (now accepts None or empty), and the
  `mutation` probe got HTTP 200 with `UNKNOWN_FIELD` (the schema has no
  mutation root, which is the intended refusal; the code is now accepted).

This session again refused every `python`/`odin`/`raven` command, so none of
the three edits has been compiled or run. Nothing is a pass until
`python3 odin/flowapi/check.py` exits 0 with every stage PASS.

### Earlier note (retry 3: repairs written, NOT yet re-run)

Last executed evidence (`.raven/noko-flowapi-check.log`, before this retry):
design, deps, check, unit (23 tests), consumer, model, replay, lean, cli and
existing stages exited 0; `loopback` and `slow` were **skipped** (the old
default), so real transport and termination had no evidence. The review
rejected that run.

This retry's session refused every command that runs `odin`, `python`,
`quint` or `raven` ("requires approval"), so the repairs below were written by
reading the sources and **none of them has been compiled or run**. Expect the
first compile to possibly reveal syntax or type errors, and the first
loopback run to be the first-ever execution of `stage_loopback`/`stage_slow`.
Nothing here is a pass until `check.py` exits 0 with every stage listed PASS.

Repairs in this retry:

1. `check.py` runs `loopback` and `slow` by default. `--offline-only` and
   `--stage` skip stages, print `SKIPPED` and exit **3**; exit 0 only when
   every stage ran and passed. `--loopback`/`--slow` are accepted no-ops.
2. `host_darwin.odin serve_loop` arms `CALL_NS` before `session_begin`, so a
   timer failure never leaves the session Busy and `run_close` always drains
   and runs `service_destroy` (token wiped).
3. `process_main` installs signals and arms the startup watchdog before any
   write (`--help`, usage). Tests: closed stdout on `--help` (exit 1,
   `write_failed`), closed stderr on usage (exit 2), blocked stdout reader
   for `--help` and the announcement (exit 124 at ~10 s).
4. A5: `flowapi_budget_test.odin` adds body 32768/32769, document 8192/8193,
   depth 12/13 (nested variable arrays), aliases 32/33, fragment expansions
   32/33, root fields 8/9 with the 8x32-row (776 node) success ceiling,
   response bytes exactly 65536 vs 65537 (found by search, so no format
   assumption), empty lists, and multi-page concatenation over 33, 70 and
   1024 edges. `check.py` adds HTTP probes for header block 16384/16385 and
   body 32768/32769.
5. A2: the escape test now contains real `\uXXXX` escapes in structural keys
   and ids; exact/one-over checks for steps (128/129), id bytes (128/129,
   plus 128 escaped bytes), depth (64/65) and input (1 MiB / +1).
6. A1/A4/A7/A8 in `check.py`: blocked stdin (empty and full record without
   EOF) exits 124 at ~10 s with empty stdout; Host-header unit tests through
   `service_set_authority`; parsed JSON error envelopes (code and limit)
   separate from HTTP status for 400/401/404/405/413/415 and engine errors;
   distinct canaries in a request header, malformed/rejected queries and a
   variable name; disconnect during response (RST) with recovery; incomplete
   body (5 s timeout, 400, recovery); client EOF/reset assertions after
   SIGINT/SIGTERM while busy and after the 124 drips; `v.port is None` guard
   in the idle-expiry case.
7. Non-blocking: ASCII-only header-name folding (`ascii_fold_equal`, unit
   tested against long-s and Kelvin look-alikes); the consumer's execution
   OOM loop now asserts `Out_Of_Memory` for every injected failure and that
   a non-failing run was reached.

Run, from the Noko root in the pinned mise environment:

    mise exec -- python -B odin/flowapi/check.py                   # every stage; exit 0 only if all pass

The model and replay stages must run in the same invocation (the replay uses
the model's traces). Each stage records command, exit status and complete log
path.

Assumptions made without running (first things to check on a failure): the
engine counts limits inclusively as read in `ctx.odin`/`json.odin`; a
whitespace-padded request body and trailing whitespace before `}` parse; the
envelope codes `SYNTAX`, `UNKNOWN_FIELD`/`VALIDATION`, `BAD_REQUEST`;
`MAX_ID_BYTES` counts decoded bytes in flowgraph.

## Files

| File | Role |
| --- | --- |
| `decide.odin` | pure P, B, R decisions, matching `Flowapi.lean` guard for guard |
| `session.odin` | pure session transitions (prepare, bind, begin, identify, check, dispatch, finish, stop, release, hard exit) |
| `route.odin` | pure argv routing and help text for `workflow serve` |
| `snapshot.odin` | `build_snapshot`: `flowgraph.inspect_bytes`, structural cursor, public analyzer, byte-exact cross-check, fixed numeric `Snapshot` |
| `service.odin` | owned opaque `Service`: schema, authorize/resolve, identity, `service_create/execute/destroy` |
| `host_darwin.odin` | libc signals, ITIMER_REAL watchdog, stdin secret, one-shot file read, listener, serve loop, `process_main` |
| `flowapi_test.odin` | package tests (no socket) |
| `flowapi_budget_test.odin` | A2 exact limits, A4 Host authority, A5 budget and pagination boundaries |
| `flowapi.qnt` | Quint model of the session, invariant `safe`, nine named `*_run` traces |
| `replay/main.odin` | ITF replay applying each recorded op to `session.odin` |
| `consumer/main.odin` | external library consumer (A6): lifetimes, nested lists, allocation failure |
| `lean_native/` | Lean-vs-production scalar comparison, checked-in generated bindings, three negative controls |
| `check.py` | all focused checks |

The package imports only `core:`, `base:`, `../flowgraph`, the pinned
`graphql` and `graphql/transport`. No ai, pdf, Miko, provider, workflow runner
or test dependency is in production.

## Decisions inside the contract

1. **One arithmetic.** `page_*`, `slot_*` and `release_*` in `decide.odin` are
   used by the authorizer, the resolver, the session and the host loop. There
   is no second copy. Signed GraphQL `Int` arguments (the engine already limits
   them to 32 bits) are converted with `u64(ov.i)` (sign-extending) so negatives have the
   high bit set before any comparison.
2. **Snapshot.** `build_snapshot` writes into a caller-owned `Snapshot` at its
   final address (the `Impl`); nothing is returned by value after linking. It
   decodes IDs into a scratch arena of `len(data)+1` bytes as spans, as
   `flowgraph/project.odin` does, and frees the arena, the work tables, the
   analyzer, the edge list, the comparison buffer and the inspect line before
   returning. The cursor keeps only counts and indices. It checks capacity
   before every append and rejects a repeated structural key itself, although
   `inspect_bytes` already rejects it first.
3. **Cross-check.** The canonical line (`entry`, `steps`, `transitions`,
   `unreachable`, `cyclic` as step IDs) is rebuilt from the cursor's resolved
   edges and the public `analyzer_*` procedures, then compared byte for byte
   with the `inspect_bytes` line. A summary that agrees while the endpoint
   mapping differs is caught only by the endpoint tests (A2), as the design
   notes.
4. **Service.** One `new(Impl, a)` holds the token copy, the principal, the
   snapshot, every schema array and the mounted `gql.Server`. `gql.mount` runs
   with `context.allocator` bound to `a` (mount builds its validation arena
   from `context.allocator`, per the review note). `Service` is
   `distinct rawptr`; there is no raw server or principal accessor.
   `service_resolver_calls` is read-only instrumentation.
5. **Identity.** One shared `credentials_ok`: exactly one `Authorization`
   header (ASCII case-insensitive name), trimmed value `Bearer ` + 64 bytes, all
   64 bytes compared with an OR accumulator, and, once the host has set the
   authority, exactly one `Host` equal to `127.0.0.1:PORT`. The library path
   (`service_execute`) uses the same credential check and no Host check.
6. **Authority.** `authorize` denies unless the principal pointer equals the
   address of this `Impl`'s principal (compared before any dereference), the
   kind is Query, the field is one of the five names and, for list roots, both
   arguments are Int and `page_accepted`. `resolve` counts its entry, rechecks
   the same policy, then reads only the frozen snapshot.
7. **Host.** The exact prefix `workflow serve` is branched in `main.odin`
   before the existing `workflow` dispatch. The run deadline starts before any
   input. A checked ITIMER_REAL/SIGALRM watchdog is armed before the secret read
   (10 s startup), re-armed to the run deadline while idle and to
   `min(8 s, remaining)` around each `serve_one`. Handlers only call `_exit`
   (124, 130, 143). Orderly paths return through `run_close`, which asks
   `Session` for each release step (listener, then service) and performs it.
   A listener that never became session-owned (endpoint or announce failure)
   is closed once by the host before the service.
8. **Accept readiness.** The host polls the listener for 100 ms slices against
   the monotonic run clock and reserves a slot (`session_begin`, obligation B)
   only when a connection is ready, immediately before `serve_one`.
9. **Exit codes.** 0 after the last slot (or after the one `--once` slot) when
   its exchange returned `.None`; 1 when it returned `.Io` or any host failure;
   2 usage; 124/130/143 by signal handlers.

## Findings against the contract

None blocks the design. Two places where the implementation is narrower than a
literal reading, both noted so the reviewer can object:

* **check and dispatch in the host.** The engine owns the all-roots gate and
  exposes no sealed callback (the design says so). The host therefore drives
  prepare, bind, begin, identify, finish, stop and release from real events;
  `session_check` and `session_dispatch` are exercised by the Quint replay and
  their real counterpart (zero resolver entries on any preflight denial,
  including a denied skipped root) by `service_rejections_do_not_dispatch`.
* **Drip traffic that stops delivering.** A client that sends nothing after a
  partial header gets the pin's own 5 s socket timeout, a 400 and a consumed
  slot, not a hard exit. A client that keeps dripping is bounded by the 8 s
  watchdog (exit 124). `stage_slow` asserts both.

## Reference comparison and excluded capabilities

Rust reference `3c7ee3803cbf1a57c79f0bdfd16bedb5c5fa20e7`:

| Rust responsibility | Here |
| --- | --- |
| `graphql/{lexer,ast,parser,validator,coerce}.rs`: bounded operation, variables, defaults | pinned engine, one fixed schema, smaller limits (`service_limits`) |
| `runtime.rs`: tier catalog bound to resolvers by kind and name, bounded async results, private-failure masking | five static roots; serial resolution; engine masks failures with fixed messages |
| `projection.rs`: whole-result check including hidden members, recursive alias and list projection | pinned engine projection |
| `workflow_ops.rs`: host grant, identity, cancellation, owner, scope ceiling, pinned origin before dispatch | one grant: read this run's static snapshot; principal pointer identity; loopback bearer secret |

Deliberately excluded: catalog loading, published resolver messages, a schema
printer, mutations and subscriptions, plugin fallback, workflow execution,
create/register/run, improve/context/apply, registry, SQLite, provider calls,
nested workflows, remote fetches, file selection by query, any executability
claim, raw variables, absolute paths, prompt bodies, IDs and labels in
responses, IPv6, hostnames, wildcard binds, access logs, workers and daemons.

## Obligations to evidence

| Item | Evidence written | Run |
| --- | --- | --- |
| P, B, R vs Lean | `lean_native/main.odin` (boundary products, every legal length and slot count, all eight release combinations) and `decisions_*` tests with a 128-bit reference | not run |
| Q model | `flowapi.qnt` (`safe`, nine named runs, simulation seed 12345) | not run |
| ITF replay and A9 controls | `replay/main.odin`; `check.py` mutates used, releaseEvents, phase, accepted and a double-release expectation, and a marker op/phase and out-of-range capacity | not run |
| Lean native negative controls | `FLOWAPI_LEAN_MUTANT=page_end|double_release|post_state` | not run |
| A1 | `stage_cli` (help, 13 usage forms, 12 secret forms, 12 file forms, inspect unchanged) and existing ai/pdf/flowgraph checks against the new binary | not run |
| A2–A4 | package tests plus `stage_loopback` | not run |
| A5 | `decisions_*`, `service_rejections_*`; header/body/document/depth/alias/expansion/root/response and pagination boundaries are in `flowapi_budget_test.odin`. The A2 escape fixtures (`snapshot_escapes_decoys_implicit_and_forward`, 128/129 `a` ids) build real `\uXXXX` bytes at runtime via `"\x5cu"` because the editing tool rewrote typed `\u` sequences | last full pass `check.r2uiiykm` predates these fixture edits; rerun pending |
| A6 | `service_survives_*`, `service_destroy_*`, `*_unwinds_on_allocation_failure`, `consumer/` in debug and speed | not run |
| A7, A8 | `stage_loopback`, `stage_slow` (coordinator only) | not run |

Rows above marked "not run" were last executed before this retry (see the
verification status); every new test in `flowapi_budget_test.odin` and every
new `check.py` case is unrun. Known gaps: stdin from a terminal is not testable
without a pty and is untested; the A5 `result_nodes`/`projected_nodes`
budgets are unreachable by design (776 and 1800 maxima against 2048/4096).
