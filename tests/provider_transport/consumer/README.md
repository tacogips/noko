# Provider transport replay consumer

Gate A evidence, replay half. Nothing here was compiled or run by its author:
the coordinator builds and runs it. No claim of success is made.

`main.odin` is an importing consumer of `odin/providertransport`. It drives the
production decisions from an operation name and its input record and prints what
production reports. A later Python replay (`tests/provider_transport/replay.py`)
reads `Session.qnt` ITF traces, sends `op` and `inp` only, and compares every
reply with the model's `res` and `m`. The consumer never sees `res` or `m`, never
copies an expected value, and holds no decision of its own.

## Build

`-define:PROVIDER_TRANSPORT_TRACE=true` is required. Without it
`odin/providertransport/trace_adapter.odin` compiles to nothing, the package
exports nothing new and this consumer does not build. Darwin only. Build with the
pinned Raven build runner into the owned `.raven` run directory, in debug and
`-o:speed`. A mutant build changes the production package and uses the same
consumer unchanged.

## Process contract

* stdin: one JSON object per line, UTF-8, at most 65536 bytes per line, ends at
  EOF or at `{"op":"end"}`. Blank lines are skipped.
* stdout: one JSON object per request line, in order, then one `end` line. No
  other output on stdout. Nothing is written to files, the network or any path.
* Integers are plain JSON integers (the replay converts ITF `#bigint`).
  Booleans are JSON booleans. Missing `inp` keys take the model default
  (`noInput`): `now 0, port 443, ok true, tls "ok", shape "exact", rkind
  "payload", limit 0`, other numbers 0, `ids` empty.
* The first request must be `init`. Any malformed line, unknown operation, shape,
  id or out of range value prints `{"error":"<text>"}` and exits 2. The replay
  must treat that as a failed run, never as a result.
* Exit 0: clean end with no leak. Exit 1: the `end` line reports a leak, a bad
  free or a stray descriptor close. Exit 2: protocol error.
* Deterministic: no clock, random or environment input other than the monotonic
  clock that production reads (see Clock). Two runs of one input file give the
  same output, or the first reply that carries `"skew":true` marks the run
  invalid and the replay must repeat it.

### Request

```
{"op": "<op>", "inp": { ... }}
```

`inp` carries the model's `Input` record unchanged. Units: `now`, `deadline`
and every `*_end` are ticks, one tick is one second, `start = 0`. `dur` and
`limit` are ticks. `n` is a record count. `req`, `sent`, `amount` are bytes.
`dest` and `row` use the `Destination` enum values. The model uses 0 None,
1 OpenAi, 2 Anthropic, 3 Gemini, 4 OpenRouter and 5 Cursor_Api. Native probes
can also use 6 OpenRouter_Decisions, 7 OpenRouter_Extractions and
8 TypeSafe_SystemOne.
`peer` and `ids` use the address ids of `Session.vectors.md` (1 to 8). The
consumer checks `addr_public` against that table before it reads a request and
exits 2 on disagreement.

### Reply

```
{"seq":N,"op":"...","res":"...","phase_of_failure":"...","prod_op":"...",
 "n":0,"unmapped":"","write_end":T,"obs":{...}}
```

`res` is the production result: `Ok`, a `http.Error` name for dial steps
(`Policy_Denied`, `Resolution`, `Connect`, `Tls_Validation`, `Tls_Protocol`,
`Timeout`, `Cancelled`, `Invalid_Input`), an `http.Io_Status` name for conn
steps (`Ok`, `Eof`, `Timeout`, `Error`), or a step word: `Incomplete`
(resolution still waiting), `Pending` (trust stalled), `Ignored`, `Failed`
(session already terminal, nothing changed), `Refused`, `Noop`, `True`,
`False`, `Released` (operation after release, nothing executed), `Unmapped`
(production has no path, see `unmapped`). `prod_op` is the production `Op`
behind a stop (`Timeout`, `Cancelled`, `Revoked`, `Clock`, `Failed`...). It is
the only place that tells `Cancelled` from `Revoked` on a conn step, because
`io_status` maps both to `Error`. `write_end` is the effective end that guarded a
write attempt in ticks, else 0 (the model's `lastWrite.end`).

`obs` (every key always present, times in ticks, floored):

| key | source |
| --- | --- |
| `stage fault dest dials connects resolver_starts writes possible_write pin_set` | `inspect` `Result` |
| `alloc_failed cleanup_failed reentry io_failed fired clock` | `Result.facts` |
| `pin` | id (1 to 8, 0 none) of `Session.pin` found in the table by `addr_equal` |
| `start prev turn_end phase_end op_end` | session clocks read back from `State` |
| `busy closed handed released inspect_ok` | `State.busy`, `State.closed`, adapter hand-out flag, owner handle, `inspect` |
| `fd_open fd_closes stray_close sentinel_same` | real descriptor probes, see Ownership |
| `resolver_live ports_live port_cancels cancel_mask double_cancel` | `Resolver.live` (outstanding ports only), their count, count and set of native cancel calls, a repeated cancel of one port |
| `cancel_polls revoke_polls` | calls of the two host probes by `check` |
| `skew` | an operation took more than 250 ms |
| `late bytes rx head_seen phase peer_id trust_pending limit_split` | accumulated here from inputs, see below |
| `last_write {now end dest pin peer}` | accumulated: set when `writes` grew, `end` from the guard |
| `writes_at_fault writes_at_release` | `writes` when the fault first showed, and at the release |
| `frees bad_frees` | tracking allocator that `open` and `release` use |

After a release the state is freed, so `stage` is reported as `Released` from the
owner handle and the other `Result` values are the last read before the release
(`inspect_ok` is false).

`end` line: `{"op":"end","leaks":N,"bad_frees":N,"fd_closes":N,"stray_close":B}`.

## What is accumulated here, independently

* Resolver: records per family are buffered from `answer` inputs (`n` records,
  ids repeated cyclically) and delivered once, when `last` or `err` arrives, as
  one native callback into `classify_delivery`. A callback is delivered only
  while production holds a live port for that family. Otherwise it is counted in
  `late` and answered `Ignored`.
* Cancel and revoke: `signal_cancel` and `signal_revoke` set flags that the two
  `Control` callbacks return from then on. They are never read from the model.
* Ownership: descriptor, resolver and allocator counts are read back from
  production effects (below), not computed.
* Clocks: see Clock. Callback effects: `cancel_polls`, `revoke_polls`, `late`.
* Progress: `bytes` (sent bytes of every write that production counted), `rx`
  (bytes of `Ok` reads), `head_seen`, `phase` (`Setup` until the hand-out,
  `Head` after it, `Body` only after a successful `set_deadline` that follows a
  decoded head, as the pinned client does),
  `peer_id` (peer input of the last `Ok` peer step).

## Operations and the production decision behind each

| op | adapter call | production decisions executed |
| --- | --- | --- |
| init | `trace_open` | `open` (clock domain conversion, allocation, `session_new`). `dest 0` is built from `session_new` because `open` refuses it |
| dial | `trace_dial` | `target_check`, `limits_safe`; a denial, repeat, reentry or unsafe limit runs the real `dial_proc` (it returns before any native effect). An admitted dial runs `session_dial`, `dial_end`, `check` |
| answer | `trace_deliver` | `classify_delivery` through `Resolver` staging |
| seal | `trace_seal` | `check`, `resolver_finish`, `session_resolved`, `answer_select`, `addr_public`, `dial_fail` |
| connect | `trace_connect` | `check`, `session_connected`, `dial_fail`, `native_close` |
| peer | `trace_peer` | `session_peer_check`, `session_peer`, `addr_equal`, `check`, `dial_fail` |
| tls | `trace_tls` | `check`, `session_tls`, `dial_fail` |
| handout | `trace_handout` | `session_peer_check` recheck, `check`, `head_end` |
| tick | `trace_tick` | `check`, `dial_fail` before the hand-out |
| write | `trace_write` | `conn_enter`, `check`, `write_guard`, `session_write`, `effective_end`, `io_status` |
| read | `trace_read` | `conn_enter`, `check`, `io_status` |
| set_deadline | `trace_set_deadline` | `conn_set_deadline` |
| set_timeout | `trace_set_timeout` | `conn_set_timeout` |
| close | `trace_close` | `conn_close`, `native_close` |
| release | `trace_release` | `release`, `native_close`, `session_release`, allocator free |
| reenter | `trace_reenter` | `dial_proc`, `conn_enter` or `release` entered while `busy` |
| late | none | counted here only |
| signal_cancel, signal_revoke | `trace_signal` | none, sets the probe flag |

`shape` selects one real `http.Target` per request: `exact`, `explicit_port`,
`case`, `trailing_dot`, `userinfo`, `empty_userinfo`, `alias` (a different
host from the original five rows), `literal` (8.8.8.8), `nul`, `port_8443`, `plain` (not TLS), `loopback`,
`origin_query`, `origin_slash`, `origin_other`. Every shape except `exact` must be
denied by `target_check` and finish `Terminal` with fault `Policy` and no resolver
start. The host strings and origins in `main.odin` come from the design table,
not from `host_of`, so a changed row in production is a divergence. The Gemini
model is `synthetic-segment`.

`limit` ticks become `http.Limits`: `dial` sets `connect` (0 selects 10 s) with
request and idle 60 s, `handout` sets `request` (0 selects 60 s) with connect
10 s. A negative limit stays negative and is rejected as `Invalid_Input`.
`set_deadline` first applies the pinned client's rule from the inputs and the
production clocks, `end = min(deadline, max(min(start+60, turn_end),
min(now+60, turn_end)))`, then calls `conn_set_deadline`. That rule belongs to the
HTTP client, not to this package, and is the one place the driver holds
arithmetic.

## Denial paths and terminal states

* Policy (`target_check`, repeated dial, `.None` destination, reentry): `dial`
  returns `Policy_Denied` and the session is `Terminal`/`Policy`, with
  `resolver_starts 0`. A reentrant dial returns `Policy_Denied` with
  `facts.reentry` and does not stop the session.
* Resolution: mixed set in either order, empty total, more than 64 records, a
  resolver error, a family that delivers a list above 64: `seal` returns
  `Resolution`, `Terminal`/`Resolution`, `pin_set` false, `connects 0`.
* Connect failure: `Connect`, `connects 1`, no open descriptor.
* Peer mismatch (address or port): `Policy_Denied`, fault `Peer`, descriptor
  closed once, no TLS.
* TLS: `Tls_Validation` or `Tls_Protocol`, descriptor closed once, `writes 0`.
* Stop: cancel, absolute expiry, revocation, phase expiry, clock regression
  latch their fault once; `check` answers `Failed` afterwards and nothing moves.
* Terminal states are `Terminal` and `Released`. `Failed` replies leave `obs`
  unchanged. Only `close` and `release` act on a terminal session. Write after
  stop, close or release never reaches `write_guard`: `Error`, or `Released`.
* Release: `Ok` frees once and invalidates the handle; a second release is
  `Noop`; a release while `busy` is `Refused` and leaves the handle valid.

## Clock

`check`, `write_guard` and `conn_set_timeout` read `tick_ns()` directly and the
package has no injectable clock. The adapter therefore maps the virtual tick onto
the real monotonic clock for each operation: it reads the clock once as `R`,
stores every session time field as `R + (virtual - now)`, calls production, and
floors each field back to a whole tick. Equality (`end == now`) is at or before
the real reading, so it expires. An end one tick later is one second ahead, so it
stays live unless the operation takes 250 ms or more, in which case `skew` is
true and the run is void. `open` is run with its real millisecond conversion
(`now_ms 0`, `end_ms = deadline * 1000`) and `turn_end` is read back from the
session, so the conversion is itself compared. The mapping moves values only. It
changes no comparison, ordering or branch of production.

## Ownership

* Descriptor: `native_connect` cannot run offline. A successful `connect` opens a
  real unconnected socket and stores it in `native.fd`, so production's own
  `native_close` closes it. `fd_open` is `fcntl` on that descriptor, `fd_closes`
  counts the open to closed transitions. After a close the adapter opens a
  sentinel socket, normally the same number. A second `close(2)` of the old
  number would close the sentinel and set `stray_close`. If the sentinel got
  another number, `sentinel_same` is false and a double close is not excluded;
  treat that run as inconclusive.
* Resolver: a started resolution is `Resolver.fam = Pending`, `live = true` with
  a counting `cancel_fn`. `ports_live` counts the ports with `live`, which are
  the ports with no delivery and no cancel, and `resolver_live` is
  `ports_live > 0`. The Darwin API gives one reply per port and a delivery
  consumes it, so `live` drops at a delivery and a delivered port is never
  cancelled. `port_cancels` and `cancel_mask` record the native cancels per
  port and `double_cancel` is true if one port is cancelled twice. The model's
  `resolverLive` is the logical lifetime until seal and is not an observable.
  The replay compares the observed native counters with the ports the model had
  outstanding (not delivered) at each teardown, exactly.
* Storage: `open` and `release` use a tracking allocator. `frees` is its free
  count, `bad_frees` its bad free count, the `end` line reports leaks.
* TLS handle: no context exists offline, so the model's `tlsLive` has no
  observable. `trust_pending` is `Pending` result and stage `Peer_Verified`.

## Mapping of names

Model stage `Bound Dialing Resolved Connected PeerVerified Secure Terminal
Released` is `Bound Dialing Resolved Connected Peer_Verified Secure Terminal
Released`. Model faults are the `Fault` names, `clockFault` is `clock != None`,
`fired`, `reentry`, `possible`, `pinSet`, `writes`, `dials`, `connects`,
`resolverStarts` are the keys of the same meaning. The model `res` strings map:

| model `res` | consumer reply |
| --- | --- |
| `Ok` | `Ok` |
| `Policy_Denied` on dial | `Policy_Denied` |
| `Invalid_Input` | `Invalid_Input` |
| `Timeout` | `Timeout` (dial and tick), conn `Timeout` |
| `Cancelled` | dial `Cancelled`, conn `prod_op Cancelled` |
| `Revoked` | dial `Cancelled` with `prod_op Revoked`, conn `prod_op Revoked` |
| `Clock` | dial `Invalid_Input` with `prod_op Clock`, conn `prod_op Clock` |
| `Incomplete`, `Pending`, `Ignored`, `Failed`, `Refused`, `Noop`, `True`, `False` | same word |
| `Resolution`, `Connect`, `Tls_Validation`, `Tls_Protocol` | same http.Error |
| `Peer` | `Policy_Denied`, fault `Peer` |
| `Partial` | `Ok` with `n < req` |
| `Eof` | `Eof` |
| write or read `Error` | `Error` |
| `Policy_Denied` of an out-of-order `tls`, `connect` | `Tls_Protocol`, `Policy_Denied` with fault `Policy` |
| init `Policy_Denied` (`dest 0`) | `Ok` with `Terminal`/`Policy` in `obs` |

The replay compares fault and stage in `obs` as the primary evidence. `res`
names differ where `dial_fail` and `io_status` collapse causes.

## Substituted native steps

Executed by production: everything in the operation table. Substituted, with the
smallest stand-in that still feeds the same production procedure:

1. Trust child launch of `native_prepare`: not run. Without a launcher it fails
   closed in production and no dial could ever succeed.
2. `gai_start` and the mach receive: replaced by the buffered deliveries above.
   The native callback and `freeaddrinfo` are not run, `classify_delivery` is.
3. `socket`, nonblocking connect, `SO_ERROR`: a real unconnected socket stands in
   on success. No `connect` call is made.
4. `getpeername`: the peer tuple is the input of `peer` and `handout`.
5. `SSLHandshake`, trust evaluation, `SSLRead`, `SSLWrite`: the verdict of `tls`
   and the byte count of `read` and `write` are inputs. `check` and
   `write_guard` run before each, in the order of `native_tls`, `native_read` and
   `native_write`.

## Mismatches between model and production

These are findings, not workarounds. A replay may only compare through them as
described, and none may be hidden by weakening a gate.

1. `dial_locked` is one procedure and cannot be stepped. The adapter repeats its
   order (`dial_locked` lines for `session_dial`, `dial_end`, `check`, resolve,
   `check`, `session_connected`, peer, `check`, `native_tls`, `session_tls`,
   recheck, `check`, `head_end`). A reorder in `dial_locked` is invisible until
   the adapter is audited against it. A production seam taking the native steps
   as a table would remove this. Not edited here.
2. No injectable clock (see Clock). A seam with an explicit `now` for `check`,
   `write_guard` and `conn_set_timeout` would remove the anchoring.
3. The model has `answer` calls without `last` or `err`. Production only
   delivers complete lists, so they are buffered. Production ends the wait as
   soon as one family failed, so `seal` returns `Resolution` there. The model now
   encodes this (a failed family is an error status or more than 64 records in
   one delivery) and no longer answers `Incomplete` in that case.
4. Model `resolverCancels` counts the logical teardown once. Production cancels
   each family port that has no delivery (up to two) and never a delivered one.
   The replay derives the expected port count and set from the model's
   `done4` and `done6`, see Ownership.
5. The model checks the stop gate before judging a bad snapshot. Production
   `seal` runs `check` first as the wait loop does, so the order agrees, but
   `resolver_finish` runs a second `check` after a clean snapshot. `cancel_polls`
   and `revoke_polls` grow accordingly and are not model facts.
6. `write` with `sent = 0`: production `native_write` treats it as a failed send
   and `conn_write` latches `io_failed` and fault `Policy`. The model now does
   the same and counts the attempt. `tls_wait` (would block) is not modelled.
7. `set_deadline` and `set_timeout` while `busy`, and `write` or `read` while
   `busy` (production answers a reentrant call with a `Policy` fault): the
   client never calls them before the hand-out. The model's exploration never
   takes these steps and the replay fails any trace that holds one. A negative
   end is clamped to 0 by the model and in the real domain by production, so a
   virtual negative end is reported negative here.
8. The model lets `handout` carry its own `limit`. Production uses the `Limits`
   of the single `dial` call for both phases. The exploration hands out with the
   model's `dialLim` and the replay fails any other value. `limit_split` is
   still reported.
9. `peer` outside `Connected`, `connect` outside `Resolved`, `seal` outside
   `Dialing`, a second `handout` and a `close` before the `handout` have no
   production path. They are outside the explored steps and fail the replay when
   present.
10. Operations after `release` are not executed (the storage is freed). The
    model's `Error`/`Ignored`/`Failed` after release map to `Released` and the
    owner handle (`inspect_ok` false).
11. `init` with `dest 0`: `open` returns `Unknown_Destination`, the model returns
    a `Terminal` session that can be released. The adapter builds that session
    from `session_new`.
12. Phase (`Setup`, `Head`, `Body`), `bytes`, `rx`, `headSeen`, `lastWrite` and
    `targetOk` are not production fields. They are accumulated here and show only
    consumer-side bookkeeping, so a mutant of those decisions is detectable only
    through the production fields they gate (`phase_end`, `writes`, `fault`).
13. `trace_adapter.odin` is Darwin only. Other platforms build no adapter.

## Mutants

The consumer has no mutant switch. A mutant is a build of the package with one
production change under the same consumer, compiled with the trace define. A
build failure is no divergence. Observables that expose the listed mutants:
`seal` (`fault`, `pin_set`, `connects`), `peer` (`fault`, `fd_closes`), `tls`
(`fault`, `fd_closes`), `tick` and `write` boundary steps (`fault`, `fired`,
`writes`), metadata trickle (`fault`, `phase_end`), partial send after revoke
(`writes`, `bytes`), second close (`fd_closes`, `stray_close`), second release
(`frees`, `bad_frees`), repeated dial (`connects`, `resolver_starts`), and
revocation order (`fault`, `fired`, `revoke_polls`).
