# HTTP model turns over the internet (N07)

`noko ai run --http` and standalone workflows send a model turn to OpenAI,
Anthropic, Gemini, OpenRouter or Cursor through the strict dialer in
`odin/providertransport`. This is the owner's decision for model turns.
Connectors keep using `odin/connectors/transport`.

Status: implemented, not verified. The code, tests, Quint model, checks and the
mise task are written. Only `odin check -vet` and the static safety check have
run. No program was built, no test or model was run, and no provider was
contacted, so N07 stays open. [Evidence](#evidence-of-this-design) records the
checks of the design. See
[Differences from this design](#differences-from-this-design).

## Verified current gap

All lines are at commit `a7b0d28`.

| Fact | Where |
| --- | --- |
| Every public binding ends in `Public_Unavailable` | `odin/httpturns/policy.odin:65`, `:145` |
| The turn refuses a public send before it uses the credential | `send_proc` in `odin/httpturns/transport.odin` |
| `ai run` maps that verdict to exit 3 | `host_validate_http`, `odin/aicli/host_darwin.odin:353` |
| The native dialer is complete, but a product build refuses each reservation | `odin/providertransport/reserve.odin:58` |
| `ADAPTER_READY` is false and its comment says "not implemented", which is outdated | `odin/providertransport/status.odin:7` |
| No program calls `host_entry`, so the trust helper cannot start | `odin/cmd/noko/main.odin:262`, `odin/aicli/cmd/main.odin` |
| `flowrun.run_with_turns` runs HTTP agent nodes, but no command calls it | `odin/flowrun/turns_darwin.odin:231` |
| A broker sees only a handle, but the lease must repeat the attempt's full identity | `odin/httpgrant/issue.odin:58-66` |
| The configured model fills `ai run --http` but not `workflow run --http` | `odin/modelargs/modelargs.odin:90` |

The earlier audit is outdated in one point: the dialer, TLS and trust helper
exist. What is missing is their activation, the link to `httpturns` and the
workflow command.

## User journey

One turn. The key arrives on a private pipe, never in an argument or variable.

```
noko ai run --authorize-launch --http openai --grant-provider openai \
  --model "$MODEL" --grant-model "$MODEL" \
  --endpoint https://api.openai.com/v1 --grant-endpoint https://api.openai.com/v1 \
  --credential-fd 3 --prompt-stdin < prompt.txt 3< <(your-key-command)
```

The command syntax does not change. The answer goes to standard output and the
`noko http status` line to standard error.

One workflow. Every agent step uses the same provider, model and base.

```
noko workflow run --authorize-launch --http openai --grant-provider openai \
  --model "$MODEL" --grant-model "$MODEL" \
  --endpoint https://api.openai.com/v1 --grant-endpoint https://api.openai.com/v1 \
  --credential-fd 3 --usage flow.json 3< <(your-key-command)
```

FILE is a `noko-local-v1` plan. If both `--model` and `--grant-model` are left
out, `modelargs` inserts the configured model. No model name is in the code.
`noko workflow run --http --help` prints the options.

Exit status of the workflow form: 0 answer, 1 failed or denied, 2 usage or an
unusable key, 124 deadline, 130 cancelled. `ai run` keeps its table, including 3
for a policy block.

## Invariants

1. A public request goes only to the exact base of its provider row. Provider,
   model and base equal the grant byte for byte.
2. One turn makes at most one session, one dial, one connection and one POST. It
   never retries, redirects, uses a proxy or falls back.
3. A process without an installed transport refuses every public binding before
   it reads a credential or resolves a name.
4. The key is in no argument, environment variable, log, error or helper input.
   Each copy is wiped by its owner.
5. A complete response over a session that faulted is a failure. No answer is
   printed for it.
6. At most one turn holds the launch gate. A turn that uses the trust slot holds
   the gate, also after a failed dial, until its session was released. Only the
   holder can release the gate, and it is free after every turn.
7. A stop (signal, revocation or deadline) ends a waiting turn within about 20 ms
   plus one scheduling delay, with no write.
8. If delivery cannot be excluded, `possible_write` stays true.
9. A workflow attempt is issued and redeemed once. One run redeems at most 64.
10. Nothing is read from the credential descriptor until the whole plan and the
    whole binding are accepted.
11. In the entry programs `publicturns.enter` runs before anything reads the
    arguments or starts a thread.

## Package boundaries

```
cmd/noko, aicli/cmd ── publicturns ──► providertransport ──► vendored HTTP client
        │                   └────────► httpturns (seam) ◄── aicli, httpgrant ◄── flowrun
        └── workflowhttp ──► flowrun, httpgrant, flowusage, httpturns
```

`publicturns` is the only production package that imports `providertransport`.
`httpturns` must not import it: `odin/planhost/check.py:313` copies a fixed
package list that includes `httpturns`, and this slice must not edit that file.
The seam also keeps the existing closed-state checks of `httpturns` and
`httpgrant` valid, because nothing is installed there.

### `odin/httpturns/public.odin` (new)

```odin
Public_Control :: struct {
	ctx:         rawptr,
	cancelled:   proc(ctx: rawptr) -> bool,
	revoked:     proc(ctx: rawptr) -> bool,
	now_ms:      proc(ctx: rawptr) -> u64,
	deadline_ms: u64, // absolute, on the clock of now_ms
}
Public_End :: struct {
	clean:          bool,
	possible_write: bool,
	dials, writes:  int,
}
Public_Perform :: #type proc(route: adapter.Route, model: string, ctl: Public_Control, req: http.Request, a: mem.Allocator) -> (http.Response, http.Failure, Public_End)

install_public   :: proc "contextless" (perform: Public_Perform) -> bool // first non-nil call wins
public_installed :: proc "contextless" () -> bool
```

`check_binding` returns `Public_Unavailable` when
`!PUBLIC_TRANSPORT_READY && !public_installed()`. The constant stays false.
`send_proc` builds the same request for both modes. For `.Public` it calls
`send_public`, never `dial_proc`. The loopback connection wrapper must not wrap a
`providertransport` connection: that wrapper sets 20 ms read timeouts, and this
transport treats an expired operation timeout as a permanent fault. It already
polls for stops itself.

`public_cancelled` and `public_revoked` both run `stop_check` and answer true
only for their own cause. `send_public` turns a success with `clean == false`
into `Failure{.Socket_Io, .Done}` before `finish` can report the end of the
stream. `Exchange` gains `model`, borrowed for the turn.

### `odin/publicturns` (new)

```odin
enter          :: proc() -> (handled: bool, code: int)
destination_of :: proc "contextless" (route: adapter.Route) -> pt.Destination
GATE_SLICE     :: 10 * time.Millisecond
```

Private: `Gate`, `gate_try`, `gate_release`, `gate_wait`, `Ops`, `perform`,
`perform_ops`. `Ops` holds `open`, `reserve`, `dialer`, `unreserve`, `inspect`,
`release` and `supervise`, so tests replace the native session but still run the real
`http.perform_with`.

`perform_ops` in order: map the destination, wait for the gate, open, reserve,
perform, inspect, release, and supervise once if the end was not clean. A request
refused after `reserve` but before the dial leaves the reservation unclaimed:
`unreserve` drops it before `inspect`, and a missed drain makes the end unclean,
because `release` would otherwise wipe it without a fact. The gate
is taken before `open`, so waiting does not use up the connect limit of the
session. It is given back in one of two places:

- **The dial succeeded.** The dialer wrapper `turn_dial` calls `turn_leave` when
  the inner dial returns `err == .None`. The slot is already free then:
  `native_tls` succeeds only after `tls_trust` saw `cleanup_ok`
  (`tls_darwin.odin:232`), which needs `slot_try_free`
  (`trust_super_darwin.odin:201-208`). The later close and release cannot touch
  the slot again, because the reservation is `transferred` and the child is
  `Done`. So a second turn can dial while the first reads its answer.
- **Everything else.** `turn_dial` keeps the gate on an error. The deferred
  `turn_leave` of `perform_ops` gives it back after `release` and `supervise`.
  This matters because `dial_locked` has two error returns before it claims the
  reservation (`dialer.odin:358` and `:363`). They leave the helper and the slot
  in use until `release` runs `reservation_drop`. The same path covers a refused
  `open` or `reserve` and a request that fails validation before the dial.

If the helper cannot be proven gone within the 100 ms drain limit, `supervise`
makes one more attempt that does not block. If that also fails, the slot belongs
to the supervisor and to no turn, and the gate is still given back. The next
`reserve` tries the reap again (`launch_darwin.odin:600`). Until the reap
succeeds, `reserve` refuses in phase Dial without a write. A slot whose helper
PID was lost stays closed until the process ends. Keeping the gate would only
turn that refusal into a wait until the deadline.

### `odin/httpgrant`

`Broker` gains one optional field, last in the struct:

```odin
attest: proc(ctx: rawptr, handle: Handle, id: Identity) -> (lease: Lease, ok: bool),
```

`check_authority` calls it instead of `lease` when it is set. Every later
comparison stays, so a wrong identity is still `Stale`. `lease` keeps its
signature because `runhost` calls it. The comment on `Broker` now says that the
ledger, not the handle, makes an attempt single use. Fan-out items and steps that
share a node reuse its handle.

### `odin/workflowhttp` (new)

```odin
claims       :: proc "contextless" (tail: []string) -> bool
decide       :: proc(tail: []string) -> (req: Request, ok: bool)
execute      :: proc(tail: []string, h: Host, a: mem.Allocator) -> int
process_main :: proc(tail: []string) -> int
turn_of      :: proc(node_id: string, g: Grant) -> flowrun.Turn_Request
bind_nodes   :: proc(plan: ^flowrun.Plan, g: Grant, turns: []flowrun.Turn_Request, offers: []flowrun.Turn_Offer) -> (n: int, code: flowrun.Code)
run_plan     :: proc(plan: ^flowrun.Plan, cfg: flowrun.Run_Config, host: flowrun.Host, g: Grant, credential: string, revoke: httpturns.Revoke, a: mem.Allocator) -> flowrun.Run_Result
run_native   :: proc(plan: ^flowrun.Plan, cfg: flowrun.Run_Config, g: Grant, credential: string, revoke: httpturns.Revoke, a: mem.Allocator) -> flowrun.Run_Result
```

`claims` is true only if the exact token `--http` stands where an option name may
stand, and the tail does not start with `--store`. Every other tail goes to the
existing runner unchanged. In particular `--http-node ... --http ...` stays there
and stays denied.

`decide` takes each option once and FILE last. It refuses unknown options,
`--broker-fd`, equal descriptors and descriptors outside 3 to 65535. No refusal
repeats an argument.

`execute` order: usage, read and compile the plan, access check, binding check,
descriptor check, node binding, arm signals, read the key, run, wipe the key,
disarm, usage line, answer. More than 16 distinct agent nodes give `limit`
before the key is touched, and the run uses the requests and offers bound there
(`Bound`). `Bound` stays private: a caller of `execute` with its own `Host` keeps
the original `run` callback. The plan input is wiped after the compile. Time spent on the key
counts against `--deadline-ms`.

`run_native` keeps a `flowrun.Effect_Pool` on the heap only to borrow its native
worker host (`pool.rn.host`). `flowrun` itself is not edited.

The broker in `broker.odin` attests one provider, model and base for the ids of
this run. It lends the key only inside `redeem` and counts redemptions with an
atomic. All nodes of a run have equal rights, so it does not tie a handle to a
node index.

## Ownership and failure paths

| Object | Owner | Ends |
| --- | --- | --- |
| Installed table | static, written once by the main thread before any worker | never freed |
| Gate | static; the holder is an id, not a pointer | `turn_leave`: from `turn_dial` after a successful dial, otherwise deferred in `perform_ops` |
| `pt.Handle` | `perform_ops` | released once after `inspect`, on every path |
| `Turn` | stack frame of `perform_ops`, which outlives all callbacks | return |
| Response | `perform_ops` until return, then `send_public` | `http.response_destroy` when the failure is `None` |
| Key, `ai run` | `host_run_http` | wiped before return (unchanged) |
| Key, workflow | `run_armed` | wiped after every worker was joined |
| Key pipe | `host_secret` | closed after the read, also on failure |
| Revocation pipe | `host_run` | closed after every worker was joined |
| `Effect_Pool` | `run_native` | destroyed, then freed, after the run |

| Event | Result |
| --- | --- |
| Transport not installed | `ai run` exit 3; workflow `denied`, exit 1; key unread |
| Wrong provider, model or base | exit 2, key unread |
| Empty, oversized or malformed key | exit 2, no dial |
| Stop while waiting for the gate | cancelled, revoked or expired; no session is opened |
| `open` or `reserve` refused | failure in phase Dial, `possible_write=false`, gate free |
| Dial fails | failure, `possible_write=false`; gate held until `release` and `supervise` returned, then free |
| Helper not proven gone after `supervise` | failure, gate free; the slot stays with the supervisor and later turns are refused in phase Dial until a reap succeeds |
| Name resolves to a non-public address, or the peer differs | failure, no write |
| Certificate refused | one dial, no write, no request |
| 3xx, 429 or another non-2xx | failure, status kept, body not read, one connection |
| Connection cut inside the body | failure, `possible_write=true`, empty standard output |
| Fault or unproven cleanup after a complete body | failure, empty standard output |
| Helper started by hand, or a helper argument in a normal command | exit 2 from `host_entry` |
| Entry program without `enter` | nothing is installed, so exit 3 |

## Differences from Rust

The Rust reference is `noko-ai-agents` at `3c7ee38`.

| Rust | Here | Why |
| --- | --- | --- |
| Key from `OPENAI_API_KEY` or a configured variable | private descriptor | an environment is inherited and easy to leak |
| Custom HTTPS bases | the five exact bases, which equal the Rust defaults | a free base can send the key anywhere |
| Redacted error excerpt up to 500 characters | status code only | an error body can repeat the prompt or key |
| Images, system prompt, web search, sessions, Cursor repository options | not offered | the Miko HTTP turn is one text prompt without tools |
| No fixed limit per workflow | answer up to 4096 bytes, 64 HTTP attempts, 16 agent nodes, two at a time | existing `flowrun` and `httpgrant` limits |

Equal to Rust: one attempt in the CLI, no redirects, public addresses only, an
idle limit on the stream, Cursor responses up to 64 KiB, and the same provider
paths and authentication headers.

Agent steps have no tools and cannot touch local files, so the full-access
default does not apply. A node that states `agentSandbox` is refused as
`access_unsupported`, the same as in `run_with_turns`.

## Models and proofs

**Quint: `tests/http_models/Gate.qnt`.** Two turns, the gate and the trust slot
interleave, so a model is warranted.

- State: `holder` (0, 1 or 2), `slot` (0 free, 1 or 2 used by that turn, 3 kept
  by the supervisor after a missed drain), and for each turn `phase` in
  `{idle, waiting, held, reserved, failed, leaving, dialed, done}`, `posts` and
  `stopped`, plus `obs = {kind, id, out}` for the last gate decision.
- Actions:

  | Action | Phase | Effect |
  | --- | --- | --- |
  | `ask(i)` | idle to waiting | none |
  | `try(i)` | waiting to held, or no change | takes the gate if it is free |
  | `reserve(i)` | held to reserved | needs `slot == 0`; sets `slot` to `i` |
  | `refuse(i)` | held to leaving | `open`, `reserve` or validation failed; `slot` unchanged, or 3 if a failed launch missed its drain |
  | `dialOk(i)` | reserved to dialed | frees the slot, then the gate |
  | `dialFail(i)` | reserved to failed | keeps slot and gate, the worst case of the early returns |
  | `drop(i)` | reserved or failed to leaving | `release` and `supervise`: `slot` becomes 0, or 3 after a miss |
  | `leave(i)` | leaving to done | deferred `turn_leave`, frees the gate |
  | `post(i)` | dialed | adds one to `posts`, once |
  | `finish(i)` | dialed to done | none |
  | `abandon(i)` | waiting to done | needs `stopped`; the gate was never held |
  | `stop(i)` | any | sets `stopped` |
  | `reap` | any | `slot` 3 becomes 0 |
  | `lateRelease(i)` | dialed or done | a second release by a turn that no longer holds |

- `safe`: `slot` in `{1, 2}` implies `holder == slot`. `holder == i` exactly when
  the phase of `i` is `held`, `reserved`, `failed` or `leaving`. `posts <= 1`, and
  a turn posts only from `dialed`.
- Witness runs: `both_run` (2 waits, 1 dials, 2 dials), `stop_wait_run`,
  `dial_fail_run` (1 fails to dial; the try of 2 fails before `drop` and again
  before `leave`, then succeeds), `retained_run` (`drop` misses, 1 leaves, 2 takes
  the gate and is refused while `slot` is 3), `late_release_run`,
  `unreserve_miss_run` (1 is refused before the dial and its drop misses; 2 waits
  until 1 left).
- Switches, all `false`: `NO_GATE`, `RELEASE_UNCHECKED`, `KEEP_ON_LEAVE` and
  `EARLY_LEAVE` (`dialFail` frees the gate). Each must break `safe` when set to
  `true` in a copy: exit 1 with the simulator's `[violation] Found an issue` and
  `error: Invariant violated`. An error that only names `safe`, an unknown
  invariant, a syntax error or a signal is not a counterexample.
- The witness files are exactly the seven runs, and each one's states (holder,
  slot, both phases, posts, stop flags and `obs`) equal the sequence written in
  `check.py` before any replay. So a substituted, shortened or altered run fails.

`obs.kind` is `none`, `stopped`, `try` or `release`. `obs.out` is what `gate_try`
or `gate_release` must return. The replay refuses any other kind, id or text, and
compares the production holder with the model's `holder` in every state, also
where `obs` is `none` and its own `holder` text is `0`. The package test
`gate_witnesses_replay_through_production` reads the ITF files from
`-define:GATE_TRACE_DIR=...` and calls the production procedures. Follow
`slot_witnesses_replay_through_production` in
`odin/providertransport/launch_darwin_test.odin:815`.

**Lean: nothing new.** The new state is finite and its only arithmetic is a
counter with a fixed limit. `tests/http_turns/Turn.lean`,
`tests/provider_transport/Session.lean` and `SlotOwnership.lean` still cover the
turn, session and slot.

## Files

New: `odin/httpturns/public.odin`, `public_test.odin`;
`odin/publicturns/{gate,publicturns}.odin`, `publicturns_test.odin`;
`odin/workflowhttp/{decide,help,broker,plan_darwin,host_darwin,cli_darwin}.odin`,
`workflowhttp_test.odin`; `tests/http_models/{Gate.qnt,check.py,harness_models.odin,README.md}`.

Changed production files: `odin/httpturns/{policy,run,transport}.odin`,
`odin/httpgrant/{types,issue}.odin`, `odin/providertransport/{reserve,status}.odin`,
`odin/modelargs/modelargs.odin`, `odin/aicli/render.odin`, `odin/aicli/cmd/main.odin`,
`odin/cmd/noko/main.odin`, `odin/operator/operator.odin`, `mise.toml`.

Changed tests and gates are in steps 8 and 9 below. Not touched: `flowplan`,
`flowrun`, `runhost`, `runstore`, `planhost`, `vendor`. Do not add a production
file to `odin/providertransport`: its loopback check expects exactly 16.

## Acceptance tests

Expected values come from the provider table, HTTP framing and the limits above,
never from program output.

### Package tests

`httpturns` (fake `perform`; reset the static table under `ODIN_TEST` in a
deferred call, tests run on one thread):

| Test | Expected |
| --- | --- |
| nothing installed | each of the five public bases gives `Public_Unavailable`; `perform` calls 0 |
| install nil, then A, then B | false, true, false; A stays |
| installed, wrong base, model or provider | the same verdict as before installation |
| clean end with a full OpenAI stream | answer accepted, one call, `Authorization: Bearer <key>` seen by the fake |
| the same stream with `clean=false` | failure, no accepted answer, `possible_write` true |
| revoke during `perform` | `revoked` true, `cancelled` false, stop is Revoked |
| cancel during `perform` | the reverse |
| after each turn | the header and credential buffers in the exchange are zero |

`publicturns` (fake `Ops` and fake connection through the real `perform_with`):

| Test | Expected |
| --- | --- |
| five routes | the five matching destinations; every other route gives `.None` |
| model argument | passed to `open` only for Gemini, empty otherwise |
| success | order open, reserve, dialer, inspect, release; gate free before the first request byte |
| each non-`Ok` `Open_Status` and `Reserve_Status` | no dial, no write, gate free; time statuses give Timeout, stops give Cancelled |
| inner dial returns an error | the fake keeps its slot until `release`, like `dialer.odin:358`. The gate still has this holder when `turn_dial` returns, in `release` and in `supervise`. It is free after `perform_ops`; no write |
| first dial fails while a second turn waits | the second `reserve` runs after the first `release` and `supervise` and finds the fake slot free; the second turn succeeds |
| dial fails and `supervise` returns false | `clean` false, gate free afterwards |
| request fails validation before the dial | inner dial calls 0, `release` once, gate free afterwards |
| any fault or any single `Facts` field set | `clean` false, `supervise` called once |
| `inspect` finds nothing | `clean` false, `possible_write` true |
| gate held, then cancel, revoke or deadline | `open` calls 0, holder unchanged |
| release by a non-holder, second release, id 0 | false, holder unchanged |
| two threads with a slow fake dial | never two holders, both finish |
| deadline above the `i64` maximum | refused, `open` calls 0 |

`httpgrant`: `attest` is used when set and `lease` is not called; an attested
lease with another run id is `Stale`; with `attest == nil` all old tests pass.

`workflowhttp`:

| Test | Expected |
| --- | --- |
| `claims` | true with `--http` first, after options, and with `--help`; false for `--store ...`, `--http-node n --http openai`, `flow.json --http`, `--model --http` and an empty tail |
| `decide` | each missing required option, duplicate, unknown option, FD 2, FD 65536, equal FDs, steps 0 and 257, deadline 0 and 86399001, and FILE not last are refused |
| order | a bad plan, zero agent nodes, a stated sandbox or a wrong binding: `secret` calls 0, `run` calls 0 |
| bad key | exit 2; stopped while reading: 130; deadline while reading: 124 |
| success with `--usage` | usage line on standard error first, then `ANSWER\n` on standard output |
| failed usage write | exit 1, empty standard output |
| nodes | 16 agent nodes bind; 17 give `limit`; one node used by two steps binds once |
| broker | another issuer, id 0, id n+1, generation 2 or another run id is refused; redemption 64 works, 65 is refused |

`modelargs`: `workflow run --authorize-launch --http openai FILE` gets
`--model M --grant-model M` right after `openai`. One of the two already present:
no change. No configured model: refusal for that route.

`providertransport`: `public_reserve_is_refused_without_the_acceptance_build`
becomes `public_reserve_is_open_in_a_product_build`: `Ok`, one launch in the
fixture, slot free after release. `adapter_is_not_ready` becomes
`adapter_is_ready_where_native_support_exists`.

### Process checks with the real `noko`

`tests/http_models/check.py e2e` builds `noko` from a private tree. In that tree
only name lookup, connect target, peer lookup and trust anchor are replaced, using
`S1` to `S4` and `S6` of `tests/provider_transport/loopback_tls/check.py` and
`harness_models.odin`. Every name resolves to 1.1.1.1, which connects to a TLS
server on 127.0.0.1. Address policy, TLS, trust evaluation, helper launch and
HTTP stay production code.

Before any case runs, the check requires `NOKO_HM_PORT` in the bytes of the
staged binary and its absence from an ordinary build. Without that marker it
stops, so an unpatched binary can never reach the network. Keys are synthetic.

| Case | Expected |
| --- | --- |
| each of five providers | exit 0, `ANSWER\n`, one connection, one POST, exact target, `Host` equals the authority, exact authentication header, prompt in the body, `dials=1` |
| usage, all but Cursor | `input=3 output=2`; Cursor `?` |
| certificate for another name, expired, unknown CA | not 0, zero requests, `writes=0`, `possible_write=false` |
| 302, 429 | not 0 or 124, one connection, one POST to the target, the `Location` target is never contacted |
| TLS cut inside the body | one POST, the partial reply sent and then cut; not 0, empty standard output, `unknown_outcome=true` |
| no response head, deadline 1500 ms | one POST, its head never sent, exit 124 in under 5 s from launch to exit |
| revocation inside the body | one POST, the partial reply sent and then one byte of revocation; exit 3, one connection |
| two chained agent steps | two POSTs; the second body contains the first answer; standard output is the second answer |
| fan-out of two | the server delays the first TLS handshake by 500 ms; both POSTs arrive, exit 0 |
| 65 chained steps that share one agent node | not 0, exactly 64 POSTs, empty standard output |
| workflow, SIGINT inside the body | one POST, the partial reply sent and then SIGINT to the live child; exit 130, empty standard output |
| workflow, revocation inside the body | one POST, the partial reply sent and then one byte of revocation; not 0, empty standard output, one connection |
| every case | the key and its Base64 form are in neither output; `noko` exits by itself, never by a signal; a process listing that succeeded shows no orphaned child |

The targets are `/v1/responses`, `/v1/messages`,
`/v1beta/models/MODEL:streamGenerateContent?alt=sse`,
`/api/v1/chat/completions` and `/v0/agents`, the literals of `PROVIDERS` in
`tests/http_turns/check.py:25`.

The ordinary binary gets only cases that end before a dial: a wrong grant
(exit 2, pipe unread), an empty key pipe (exit 2 for `ai run` and `workflow run`),
an unknown option (exit 2, pipe unread), and a bare helper argument (exit 2).

### Mutation controls

`check.py mutants` copies the source tree, makes one exact-once edit, and requires
the named evidence to fail while the unedited copy passes.

| Mutant | Edit | Must fail |
| --- | --- | --- |
| `drop-unclean` | `public_failure` returns `fail` always | the `clean=false` test in `httpturns` |
| `no-gate` | `gate_try` returns true always | the two-thread test and the replay in `publicturns` |
| `early-leave` | `turn_dial` calls `turn_leave` also when `err != .None` | the test "inner dial returns an error" |
| `free-foreign` | `gate_release` stores 0 without comparing | the non-holder test and the replay |
| `no-unreserve` | an undialed reservation is not dropped before `inspect` | the drop-before-inspect test |
| `any-run` | `broker_attest` skips the run id | the broker test |
| `no-enter` | `main.odin` without the `enter` call | the e2e success case, which then exits 3 |

A mutant that does not compile is a failure of the control, not a kill. Each
named test fails alone with exit 1, one complete summary and exactly its own
failure row; a signal, leak, timeout, failed setup or a selected test that the
runner did not find is not a detection. The
unedited copy exits 0 with one summary of exactly the selected count.

## Mise task

Add this block after `[tasks."verify:web-fetch"]`, and add
`"verify:http-models"` after `"verify:web-fetch"` in `[tasks.test] depends`.

```toml
[tasks."verify:http-models"]
description = "Verify HTTP model turns over the provider transport: package boundaries, native tests, the launch gate model with production replay, mutation controls and the real noko against a loopback TLS server"
depends = ["noko:raven", "build:http-tls", "build:hako-sqlite", "verify:packages"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
. scripts/check-modes.sh
work="$RAVEN_RUN_DIR"
suite=tests/http_models
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/publicturns --require odin/providertransport --require odin/httpturns --forbid odin/flowrun --forbid odin/aicli --forbid odin/cmd --forbid vendor/raven
python -B "$deps" odin/httpturns --forbid odin/providertransport --forbid odin/publicturns
# Require exactly odin/planhost under its subtree in the compiler closure, and
# forbid all direct imports from workflowhttp into that subtree.
python -B "$deps" odin/workflowhttp --require odin/flowrun --require odin/httpgrant --forbid odin/publicturns --forbid odin/providertransport --forbid odin/runhost --forbid odin/planhost/cli --forbid odin/cmd --forbid vendor/raven
python -B "$deps" odin/cmd/noko --require odin/publicturns --require odin/workflowhttp
python -B "$deps" odin/aicli/cmd --require odin/publicturns
for package in httpturns httpgrant modelargs providertransport publicturns workflowhttp; do
  odin test "odin/$package" $check_plain -vet -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:"$work/test-$package"
done
.raven/raven quint check "$suite/Gate.qnt"
python -B "$suite/check.py" model "$work/model"
python -B "$suite/check.py" mutants "$work/mutants"
python -B "$suite/check.py" e2e "$work/e2e"
'''
```

## Implementation steps

The notes directory of this job has type-checked drafts in `sketch/`:

- `production.patch`, SHA-256
  `b6163737c5e4778cde945c9fd4b59b2a5d5cee5e50bd99d915e5ae4b5365fa32`, 19 files
- `harness_models.odin`, SHA-256
  `f92954b90ec69776581e5e812427746e29affe9b1b34a359e706982a003ff3be`

They were never run. Review them against this file. If they are missing, the API
and rules above are enough to write the code.

1. Run `git apply` with `production.patch`. It covers every production change
   except the help texts in step 6. Read each hunk.
2. Prepare the type check. `vendor/odin-http-client/.raven/tls` does not exist in
   a fresh checkout, so `odin check` fails for every package that imports the HTTP
   client. The task `build:http-tls` creates it. While tasks are forbidden, check
   a clone of the tree in `$TMPDIR` that has a copy of that directory from another
   checkout. Record this in the notes and do not change `vendor`.
3. Check the entry order. `enter` is the first statement of both `main`
   procedures, before `os.args` is used. The `workflowhttp.claims` branch stands
   directly before `phcli.run_main` and after the `--store` branch.
4. Write the package tests listed above. `httpturns` needs a reset of `g_public`
   inside `when ODIN_TEST`. Give each fake a counter for every call.
5. Edit the two `providertransport` tests: `session_test.odin:117` and
   `launch_darwin_test.odin:884`. Then run
   `python -B tests/provider_transport/loopback_tls/make_manifest.py`, which only
   hashes files, and check that only `reserve.odin` and `status.odin` changed.
6. Correct the help texts:
   - `odin/aicli/render.odin`: remove "local" from the first line of the help. In
     "HTTP routes" replace the sentence "This build sends nothing to a public
     endpoint yet ..." with: "A public base sends the prompt over the internet to
     that provider, which may charge for it. A build without the transport exits 3
     before any key is read." Keep the text about `--test-loopback`.
   - `odin/operator/operator.odin:487`: "(public sends stay blocked in this
     build)" becomes "(a public base sends over the internet)". Change the same
     text in `operator_test.odin:1494` and `odin/operator/tests/check.py:162` and
     `:2005`.
   - `.Workflow_Run` at `operator.odin:410`: the condition becomes "GRANT for
     agent steps; HTTP providers: noko workflow run --http --help". Change its row
     near `odin/operator/tests/check.py:92` too.
7. Write `Gate.qnt` and the replay test. Run the model with
   `quint test --backend rust --match _run$ --seed=12345 --out-itf`, then
   `raven quint simulate Gate.qnt safe 2000 12 12345`, as in `slot_controls` of
   `tests/provider_transport/gate/run.py`.
8. Update the provider transport gate. Remove no file and no unrelated check.
   - `check.py`: only `odin/publicturns` may name `providertransport`. Keep the
     ban for all other packages and the check of the constant in `httpturns`.
   - `gate/common.py:27`: remove `odin/cmd/noko` from `UNCHANGED_HOSTS`. In
     `finish`, replace "ADAPTER_READY and PUBLIC_TRANSPORT_READY stay false" with
     "Do not release the public transport."
   - `gate/run.py` `dependency_steps`: require `odin/providertransport` for
     `odin/cmd/noko` and `odin/aicli/cmd`.
   - `gate/run.py` `noko_steps`: set `native` to true for the `noko` builds too,
     and fail if a `noko` binary does not contain `providertransport`.
   - `gate/evidence.py:179`: require `ADAPTER_READY :: NATIVE_SUPPORTED`. Keep the
     other two checks.
   - `gate/public_probe/main.odin:33`: expect `pt.ADAPTER_READY`.
   - `cli_check.py`: for the five valid public rows, close the write end of the
     pipe without writing. Expect exit 2, empty standard output and no
     `noko http status` line. Never write a key for a valid public row, because
     that would open the network. Update its docstring and `cli_check.md`.
9. Leave these unchanged and confirm that they still hold: `tests/http_turns/*`,
   `tests/httpgrant/*`, the closed-state tests in `httpturns` and `httpgrant`.
10. Write `tests/http_models/check.py` with the subcommands `model`, `mutants` and
    `e2e`. Take modes from `scripts/check_modes.py`.
    - Private tree: clone the whole `odin` directory and symlink every other
      top-level entry. Do not symlink single packages, because Odin may resolve an
      import through a link back to the original.
    - Apply `S1` to `S4` and `S6` by importing `loopback_tls/check.py`. Leave out
      `S0`. Each anchor must match once. Delete the `_test.odin` files of the
      staged package, then add `harness_models.odin` and
      `templates/harness_anchor.odin`.
    - Make one CA per authority with `Pki.generate(parent, domain=AUTHORITY)`.
      Write it as DER to `anchor.der` in the working directory of the case. The
      trust helper reads it from there.
    - The server is Python `ssl` over 127.0.0.1 with ALPN `http/1.1`. Reuse
      `stream()` and `strings_of()` of `tests/http_turns/check.py`.
    - Stop every child and server in a `finally` block.
11. Add the mise task and its entry in `[tasks.test]`.
12. Run the allowed checks: `typecheck.py`, `odin check` for each changed package,
    and the safety check with `--base a7b0d28bbd318f084929d665c3460d527815c80e`.
    Correct each finding or explain it with `// safety:`.
13. Write `notes/implementation.md`. List every test, model and proof as NOT RUN.

Likely trouble when this first runs:

- The helper refuses extra open descriptors and environment entries. The full
  `noko` opens more at start than the small test host. `enter` runs first for this
  reason, but only the e2e success case proves it.
- `operator` tests compare whole text blocks, so a missed copy of a changed line
  shows up there.
- The 500 ms delay in the fan-out case must keep the first dial open while the
  second turn asks. If `no-gate` survives, raise the delay, not the retry count.

## Differences from this design

The behavior points come from reading the code and are NOT RUN.

- The harness template is `tests/http_models/harness_models.odin.in`, so that no
  check compiles the fragment as its own package. It is staged as
  `harness_models.odin`.
- A bare helper argument typed by hand exits 3, not 2. With one more argument it
  exits 2. `tests/http_models/check.py` expects these.
- `ai run` with an empty key prints a `noko http status` line with
  `sends=0 dials=0 writes=0`. Step 8 expected no line. `cli_check.py` accepts
  no line or a line with no dial and no write.

## Left open

- No command for `workflow run --store` over HTTP. `runhost.execute_with_turns`
  exists, but `runhost` is being changed by another job.
- `flowplan` features such as windows and reviews are refused as `invalid_plan` in
  the HTTP form.
- One provider and one model for each workflow run.
- No live provider was contacted. Compatibility with the real services is
  unverified and needs the owner's keys.
- Whether a signed release build with Hardened Runtime can start the helper, and
  what happens if the installed binary is writable by others.
- macOS only. Other systems keep refusing public turns.
- After a missed drain, a turn can be refused although no other turn runs. It
  fails before any write, and the next turn tries the reap again.
- The gate has no queue order. A waiting turn is limited only by its deadline.

## Gekko gaps

None. This slice has no native interface.

## Evidence of this design

- Read: the packages, tests and gates named above, and the Rust source through
  `git show 3c7ee38:...`.
- `odin check -vet` passed on a private clone of the tree with the draft patch, for
  `httpturns`, `httpgrant`, `providertransport`, `publicturns`, `workflowhttp`,
  `flowrun`, `runhost`, `modelargs`, `aicli/cmd` and `cmd/noko`. The staged harness
  package passed the same check.
- `git apply --check` accepts the patch on the untouched checkout.
- After the design review the draft changed when it gives the gate back. The
  revised patch passes `git apply --check`, and `odin check -vet` passed again on a
  private clone for `publicturns`, `workflowhttp`, `aicli/cmd` and `cmd/noko`.
- Not run: every build, test, model, proof, mise task, `typecheck.py` and the
  safety check.
