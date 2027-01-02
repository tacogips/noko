# Noko traces to a chosen OTLP address

Base: `9b6f091c003b09ae7ef76bc98b7a0dd85127aa21`. Slice N61. Status: **implemented, not built**. The code,
tests, process checks, mutation controls and the mise task are written and type checked. No test, process
check or mutation control has run, so N61 stays open until `mise run verify:otlp-traces` passes. Section 16
lists where the code differs from the text below.

## 1. Decision and scope

When the user names an address, a durable workflow run sends one trace there after it ends: one span
for the run and one for each step this process dispatched. Without an address nothing is recorded,
allocated or sent.

| Question | Decision |
|---|---|
| Switch | `NOKO_OTEL_ENDPOINT`, or `OTEL_EXPORTER_OTLP_ENDPOINT` when the first is not set. No default address |
| Commands | `noko workflow run --store`, `resume`, `continue`, and `noko run …` when it uses the durable or catalog route |
| Signal | Traces only, OTLP/HTTP with JSON, `POST <address>/v1/traces` |
| When | Once, after the result was printed. At most 5 seconds in total |
| Effect on the run | None. Output, journal, exit code and scheduling are the same. A problem adds one line on stderr |
| Threads | None. The recorder is used only by the coordinator's thread |
| Connection | `odin/connectors/transport` with a new, narrow option for one user-chosen address |
| Stored format | None |

Sending at the end is deliberate. A trace is complete only when its root span ends, a run has at most
a few hundred spans, and a slow collector can then never delay a step. The price: a process that is
killed sends nothing.

## 2. Verified current gap

| Fact | Where |
|---|---|
| No OTLP source in `odin/`. `mesh` telemetry is another feature | `git grep -i 'otlp\|telemetry\|otel' -- odin` |
| Rust has the library, but **no Rust binary or crate ever used it** | `git grep 'noko_telemetry\|noko-telemetry' 3c7ee38` finds only workspace lists and audit tables outside the crate |
| The scheduler commits every ordinary record in one procedure | `odin/runhost/coordinator.odin:167` `do_append`, success branch at `:212` |
| Two run modes append elsewhere | `odin/runhost/prompt_drive_darwin.odin:123` `prompt_do_append`; `odin/runhost/window_journal.odin:409` `window_journal_append` |
| CLI entries for these commands | `odin/runhost/main_darwin.odin:100` `process_main`, `:133` `catalog_main`; called from `odin/cmd/noko/main.odin:547`, `:568`, `catalog_run_darwin.odin:152`, `direct_run_darwin.odin:178`, `:215`, `default_session_darwin.odin:357`, `loop_ops_darwin.odin:227` |
| `Platform` is copied into each session, so it can carry a borrowed recorder without a new parameter | `odin/runhost/types.odin` `Platform`; `odin/runhost/execute.odin:280` |
| The shared client reaches only public HTTPS names on port 443 | `odin/connectors/transport/transport.odin:410` `host_allowed`, `dial_darwin.odin:60` (`address_public`), `:153` (plain refused) |
| The HTTP parser accepts plain `http` only for the literals `127.0.0.0/8` and `::1`, not for `localhost` | `vendor/odin-http-client/odin/http/uri.odin:245`, `:260` |

The audit row N61 is correct about the gap. Its reading that Rust sends traces is not: Rust built the
parts and never connected them. Which spans exist is therefore decided here, not copied.

The usual collector address is `http://localhost:4318`. With today's transport it cannot be reached,
so the small extension in section 6.3 is required. A second HTTP client is not an option.

### Rust reference (`3c7ee38:crates/services/noko-telemetry/src`)

| Topic | File | Kept |
|---|---|---|
| Variables, default service name, 2048 records | `lib.rs` `Config::from_env` | Yes |
| Bounded ring, oldest dropped, drops counted | `lib.rs` `InMemory` | Yes |
| Sensitive words, 256 characters, nine allowed attributes | `lib.rs` `scrub`, `ALLOWED_ATTRIBUTES` | Yes |
| Address rules, `/v1/<signal>`, JSON, no ambient headers, no redirects, 64 KiB response, 10 s per request | `export.rs` | Yes; the 5 s total is the tighter limit |
| Failed batch discarded and counted | `lifecycle.rs` `BatchGuard` | Yes |
| Logs, metrics, propagation headers, `tracing` capture | `lifecycle.rs`, `propagation.rs`, `runtime.rs` | No, see 12 and 13 |

## 3. User journey

```
$ export NOKO_OTEL_ENDPOINT=http://localhost:4318
$ noko workflow run --store S --run-id 7 --authorize-launch --commands W build.json
{"run_id":"7", …}
```

The collector receives one request:

```
POST /v1/traces
Content-Type: application/json
```

and shows:

```
noko workflow run                      operation=run 7  count=3
├─ step start    component=literal     status=success
├─ step make     component=command     status=success
└─ step explain  component=agent       status=success
```

* No address: nothing changes.
* `NOKO_OTEL_ENDPOINT=` (empty) or `OTEL_SDK_DISABLED=true`: off, even if the shell has an address.
* Unusable address: the run continues and stderr has
  `noko: traces: NOKO_OTEL_ENDPOINT is not a usable address; continuing without traces`.
* Plain HTTP to another machine: `noko: traces: NOKO_OTEL_ENDPOINT uses plain http to another machine; use https. Continuing without traces`.
* Collector down: `noko: traces: 4 of 4 spans were not delivered: connection failed`. The exit code is that of the run.
* `resume` sends its own trace with the steps that this process dispatched. The two traces are not linked.

## 4. Configuration

| Variable | Rule |
|---|---|
| `OTEL_SDK_DISABLED` | `true` in any case: off. Checked first; other variables are then not judged |
| `NOKO_OTEL_ENDPOINT` | The address. Set but empty: off, and the next variable is not used |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | Used only when the first is not set. Empty: off |
| `NOKO_OTEL_SERVICE_NAME` | Default `noko-cli`. Empty means default. Scrubbed as in section 5 |
| `NOKO_OTEL_MAX_BUFFER_RECORDS` | Decimal digits only, 1 to 2^31-1, default 2048. Anything else: warning, traces off |

The last two are judged only when an address exists, so a run without an address never warns.

**Address.** 1 to 1024 bytes. `https://` with a DNS name, any port, or an IP literal. `http://` only
with `127.x.x.x`, `[::1]` or `localhost`; `localhost` (any case) is replaced by `127.0.0.1`, without a
name lookup. A path prefix is allowed; trailing slashes are removed, then `/v1/traces` is added.
Refused: user name or password (any `@` before the path), `?`, `#`, port 0, spaces, control
characters, another scheme.

The path prefix is part of the address and reaches only the collector. No message prints the address.

## 5. What is sent

One JSON object for each batch, without white space:

```
{"resourceSpans":[{"resource":{"attributes":[{"key":"service.name","value":{"stringValue":"noko-cli"}}]},"scopeSpans":[{"scope":{"name":"noko-telemetry"},"spans":[SPAN,SPAN]}]}]}
```

A span, members in this order:

```
{"traceId":"32 hex","spanId":"16 hex","parentSpanId":"16 hex","flags":257,"name":"step make","kind":1,"startTimeUnixNano":"…","endTimeUnixNano":"…","attributes":[…],"status":{"code":2}}
```

* Identifiers are lowercase hex, 64-bit numbers are decimal strings, enums are numbers (OTLP JSON rules).
* `parentSpanId` is left out for the root. `flags` 257 = sampled (1) + "the remote bit is known, parent is local" (256).
* `kind` 1 is internal. `status.code` is 2 when the span has `error.type`, else 0. There is never a status message.
* Each attribute is `{"key":K,"value":{"stringValue":V}}`; as in Rust, numbers are strings too.

| Attribute, in this order | Root | Step |
|---|---|---|
| name (not an attribute) | `noko workflow run`, `… resume`, `… continue` | `step ` + step id |
| `operation` | verb + space + run number | `step` |
| `component` | `workflow` | node kind in lower case: `agent`, `command`, … |
| `count` | steps begun by this process | attempt number, which noko counts across the whole run |
| `duration_ms` | end minus start, whole ms | same |
| `status` | cause name, `open` or `error` | see below |
| `error.type` | only on failure: cause name or report code | only when status is not `success` |

Root status, from the `Report`: view with a terminal gives `cause_name`; every cause but `succeeded`
also sets `error.type`. View without a terminal (a question waits, a paused run) gives `open`, no error.
`Error` and `Structural_Report` give `error` with `report_code` as `error.type`.

Step status and `error.type`:

| Committed record | status | error.type |
|---|---|---|
| Complete or Loss | `outcome_name(outcome)` | the same, unless `success` |
| Prompt_Reject | `rejected` | `rejected` |
| Replace_Reserve | `replaced` | `replaced` |
| Any record with a terminal, for steps still open | `stopped` | `cause_name` of the terminal |
| Still open when the process ends | `unknown` | `unknown` |

**Never sent:** plan text, prompts, projected input, results, stdout, argument lists, variables and
their names, paths, store location, host name, user name, process id, model name, node id, plan id,
digests, error text of a program.

**Text the user wrote** leaves in two places: step ids and the service name. Both go through `scrub`:
if the text contains, ignoring ASCII case, one of `token secret password authorization cookie apikey
api_key api-key session`, the whole text becomes `[REDACTED]`; otherwise it is cut to 256
characters. Step ids hold at most 128 bytes of `[A-Za-z0-9._-]` (`odin/flowplan/bindings.odin:52`).
All other texts are constants of noko and are not scrubbed: the report code `secret_missing` is not a secret.

## 6. Packages and public API

```
odin/cmd/noko ─► odin/runhost ─► odin/telemetry            pure: configuration, recorder, JSON
                              └► odin/telemetry/export ─► odin/connectors/transport
```

`odin/telemetry` does no IO and imports only `core:*`. `export` turns a recorder into requests. Neither
knows workflows. `runhost` knows which record means what.

### 6.1 `odin/telemetry` (package `telemetry`)

`config.odin`:

```odin
MAX_ADDRESS      :: 1024
MAX_SERVICE      :: 256 * 4     // 256 characters
DEFAULT_CAPACITY :: 2048
DEFAULT_SERVICE  :: "noko-cli"

Env :: struct {disabled, noko_endpoint, otel_endpoint, service_name, buffer_records: Maybe(string)} // borrowed
State :: enum u8 {Off, On, Bad_Address, Bad_Capacity}
Config :: struct {
	state:     State,
	source:    string,             // constant: the variable that gave the address
	address:   [MAX_ADDRESS]u8, address_n: int,
	service:   [MAX_SERVICE]u8, service_n: int, // scrubbed
	capacity:  int,
}
config_from    :: proc(c: ^Config, env: Env)       // copies; c is Off unless every rule holds
config_address :: proc(c: ^Config) -> string       // borrows c
config_service :: proc(c: ^Config) -> string       // borrows c
```

`Off` is the zero value. `config_from` checks only the length of the address (`Bad_Address`); its form is
checked by `export.open`.

`scrub.odin`:

```odin
REDACTED :: "[REDACTED]"
sensitive :: proc(text: string) -> bool
scrub     :: proc(dst: []u8, text: string) -> int  // whole characters, at most 256 and at most len(dst)
```

`recorder.odin`:

```odin
MAX_OPEN   :: 8
NAME_BYTES :: 160      // "step " and 128 bytes, with room
SHORT_BYTES :: 80
Key   :: struct {serial, step: u32, attempt: u64}
Clock :: struct {ctx: rawptr, now: proc(ctx: rawptr) -> u64}         // Unix ns; nil: time.now
Ids   :: struct {ctx: rawptr, fill: proc(ctx: rawptr, dst: []u8)}    // nil: crypto.rand_bytes

Text :: struct($N: int) {b: [N]u8, n: int}
Span :: struct {
	id, parent: [8]u8, root: bool,
	start, end, count: u64,
	name: Text(NAME_BYTES),
	operation, error: Text(SHORT_BYTES),
	component: Text(16),
	status: string,        // lifetime: a constant of the program, never freed
}
Open :: struct {used: bool, key: Key, span: Span}
Recorder :: struct {
	allocator: mem.Allocator,
	capacity:  int,
	spans:     [dynamic]Span,   // owned; a ring once len == capacity
	head:      int,             // index of the oldest span
	dropped:   u64,
	begun:     u64,
	trace:     [16]u8,
	root:      Span,
	running:   bool,
	open:      [MAX_OPEN]Open,
	clock:     Clock,
	ids:       Ids,
}

recorder_open    :: proc(r: ^Recorder, capacity: int, verb: string, run_id: u64, a: mem.Allocator, clock := Clock{}, ids := Ids{}) -> bool
step_begin       :: proc(r: ^Recorder, key: Key, step_id, component: string)
step_end         :: proc(r: ^Recorder, key: Key, status, error: string)
steps_end        :: proc(r: ^Recorder, status, error: string)
run_end          :: proc(r: ^Recorder, status, error: string)
recorder_len     :: proc(r: ^Recorder) -> int
recorder_at      :: proc(r: ^Recorder, i: int) -> ^Span      // 0 is the oldest; valid until the next change
recorder_destroy :: proc(r: ^Recorder)
```

Rules:

* `recorder_open` refuses `capacity < 1` and allocates nothing.
* Every other procedure does nothing for a nil recorder, and the `step_*` and `run_end` procedures do
  nothing when `running` is false. `run_end` ends open steps as `unknown`, stores the root last and
  clears `running`; a second call does nothing.
* `step_begin` with a key that is already open does nothing. When all `MAX_OPEN` entries are used it adds
  one to `dropped`. `begun` counts each accepted or dropped begin. `step_end` for an unknown key does nothing.
* Storing: below `capacity`, `append` and check its error; on a failed allocation `dropped += 1` and the
  span is gone. At `capacity`, overwrite `spans[head]`, `head = (head + 1) % capacity`, `dropped += 1`.
  The root is stored last, so it is never the evicted span. `dropped` stops at `max(u64)`.
* `end` is `max(now, start)`: a wall clock set back never gives a negative duration.
* An id of only zero bytes is invalid in OTLP. If `fill` returns one, set its last byte to 1.
* `component` is lowered (ASCII) and cut to 16 bytes. `error` is copied, because a report code lives in the report.

`otlp.odin`:

```odin
MIN_BODY :: 16 * 1024   // room for the frame and one span with every byte escaped
encode_batch :: proc(r: ^Recorder, service: string, first, max_spans: int, dst: []u8) -> (n, taken: int)
```

A bounded writer over `dst`, no allocation. It writes whole spans from index `first`. When a span and the
closing bytes do not both fit, it goes back to the end of the previous span and closes there. `taken == 0`
and `n == 0` when nothing fits or nothing is left. String escapes: `\"`, `\\`, `\u00xx` below 0x20; each byte
that is not valid UTF-8 becomes U+FFFD.

### 6.2 `odin/telemetry/export` (package `telemetry_export`)

```odin
FLUSH_TOTAL     :: 5 * time.Second
REQUEST_TOTAL   :: 10 * time.Second
RESPONSE_BYTES  :: 64 * 1024
BATCH_BYTES     :: 512 * 1024
BATCH_SPANS     :: 512

Open_Status :: enum u8 {Ok, Invalid, Plain_Remote}
Exporter :: struct {
	url: [telemetry.MAX_ADDRESS + 32]u8, url_n: int,
	endpoint: transport.Endpoint,
	total: time.Duration,          // FLUSH_TOTAL; tests may shorten it
}
Result :: struct {sent, lost: u64, code: transport.Code, status: int}

open        :: proc(e: ^Exporter, address: string) -> Open_Status    // no IO, no allocation
flush       :: proc(e: ^Exporter, r: ^telemetry.Recorder, service: string, a: mem.Allocator) -> Result
render_loss :: proc(dst: []u8, res: Result) -> string                // borrows dst; "" when nothing was lost
```

`open` applies section 4, then asks `transport.endpoint_of` for the final URL. `Host_Refused` becomes
`Plain_Remote`, every other failure `Invalid`.

`flush`, in order:

1. `lost = r.dropped`. No spans: return.
2. Allocate one buffer of `BATCH_BYTES`. On failure everything is lost, code `Memory`.
3. Open one client with `{endpoint = &e.endpoint}`.
4. For each batch: compute the time left; none left is `Timeout`. `POST` with the one header
   `Content-Type: application/json` and limits `total = min(left, REQUEST_TOTAL)`, `body = error_body = RESPONSE_BYTES`,
   `redirects = 0`, `attempts = 1`.
5. Status 200 to 299: `sent += taken`, next batch. Anything else: store code or status, add this and all
   remaining spans to `lost`, stop.
6. Destroy each response before the next request, then close the client and free the buffer.

A batch is never repeated: a lost answer does not say whether the collector stored it. The response body is
not read for `partialSuccess`, as in Rust.

`render_loss`: `noko: traces: L of T spans were not delivered: REASON` + LF, `T = sent + lost`. `REASON` is
`HTTP N`, `transport.code_text(code)`, or `buffer full` when there is neither.

### 6.3 `odin/connectors/transport`

New file `endpoint.odin`:

```odin
// One authority the user typed. A client opened with it reaches that authority and nothing else.
Endpoint :: struct {authority: Authority}
endpoint_of :: proc(url: string) -> (Endpoint, Code)     // http.parse_uri(url, true) and authority_of
@(private) literal_address :: proc "contextless" (t: ^http.Target) -> Address  // kind is Ip4 or Ip6
```

Changes elsewhere, one or two lines each:

| Place | Change |
|---|---|
| `transport.odin` `Options` | `endpoint: ^Endpoint, // borrowed until client_close; excludes hosts and any_host` |
| `client_open` | `endpoint` together with `hosts` or `any_host` is `Invalid_Request` |
| `host_allowed`, first line | `if e := c.options.endpoint; e != nil {return same_authority(a, &e.authority)}` |
| `run`, credential check | a credential with `endpoint` is `Invalid_Request` |
| `dial_darwin.odin` `dial`, before `case !t.tls` | `case ctx.client.options.endpoint != nil && t.kind != .Dns:` use `literal_address(t)` |
| `dial_darwin.odin` `resolve` | skip `address_public` only when `endpoint != nil` |

Why private addresses are allowed here: the public-address rule stops a *service or page* from pointing noko
at the user's network. Here the user typed the address, a collector inside the network is the normal case, and
TLS still checks the name. For every client without `endpoint`, each decision stays the same.

### 6.4 `odin/runhost`

New file `trace.odin`:

```odin
Trace :: struct {config: tm.Config, recorder: tm.Recorder, exporter: te.Exporter, on: bool}
trace_record  :: proc(s: ^Session, record: rs.Record)                        // the one hook
trace_outcome :: proc(out: ^Report) -> (status, error: string)               // error borrows out
```

New file `trace_darwin.odin`:

```odin
trace_open  :: proc(t: ^Trace, req: Request, platform: ^Platform)
trace_close :: proc(t: ^Trace, out: ^Report, platform: Platform)
```

`Platform` gets a last member `trace: ^tm.Recorder, // lifetime: owned by the CLI entry's Trace, which outlives execute; nil when off`.

`trace_open` acts only for `.Run`, `.Resume` and `.Continue`. It reads the five variables with
`os.lookup_env_alloc`, builds the configuration, deletes the strings, warns at most once, and sets
`platform.trace` only when everything worked. `trace_close` returns at once when `on` is false; otherwise
`run_end(trace_outcome(out))`, `flush`, one stderr line if something was lost, `recorder_destroy`.

`trace_record` returns at once when `s.platform.trace` is nil, then:

```odin
e := record.event
key := tm.Key{e.key.ticket.serial, e.key.ticket.step, e.key.attempt}
#partial switch e.op {
case .Dispatch:         // only without a terminal; plan is s.plan, or s.window_plan when nil; step < n_steps
	tm.step_begin(r, key, fr.plan_step_id(plan, key.step), reflect.enum_string(fr.plan_node_kind(plan, key.step)))
case .Complete, .Loss:  // outcome_name; error is empty for success
case .Prompt_Reject:    // rejected
case .Replace_Reserve:  // replaced
}
if record.terminal.cause != .None {tm.steps_end(r, "stopped", cause_name(record.terminal.cause))}
```

`enum_string` rather than a table: sibling slices add node kinds, and a kind they add then needs no edit here.

Three calls, one line each, always with the record that was **committed** and before its receipt is published:

| Procedure | Line |
|---|---|
| `do_append` | after `s.stamp = successor` in the `.None` branch: `trace_record(s, record)` |
| `prompt_do_append` | after the `out.deny` check: `trace_record(s, out.record)`, not the proposed `record`, since a cancel can replace it |
| `window_journal_append` | in the `.None` branch, before `journal_install`: `trace_record(s, record)` |

`st.recover` needs no hook: it runs before this process dispatched anything.

## 7. Invariants

1. **Off by default.** Without a non-empty address there is no allocation, socket, clock read or output from this slice.
2. **One destination.** Only the authority in the variable is contacted. A redirect is not followed.
3. **Closed content.** A span holds only the fields of section 5. No path leads from a payload, input, plan text, environment value or grant to a `Span`.
4. **No influence.** The hook returns nothing, cannot fail the run and takes no lock. Sending starts only after the result was written and the store owner, workers and signal handlers were released.
5. **Committed facts only.** A span begins and ends because of a committed record, never a proposal.
6. **Bounded.** At most `capacity` stored spans, 8 open ones, one 512 KiB buffer, 64 KiB per answer, 5 seconds.
7. **Loss is stated.** `sent + lost` is the number of spans ended or dropped, and any loss gives one line.
8. **No credential.** No header beyond `Content-Type` and Host, Content-Length and Connection. `OTEL_EXPORTER_OTLP_HEADERS` is not read.

## 8. Ownership and failure

| Object | Owner | Release |
|---|---|---|
| `Trace` | Local of `process_main` or `catalog_main` | `trace_close`, called on every path after a successful `trace_open` |
| `Recorder.spans` | `Recorder`, allocator stored | `recorder_destroy`, safe twice and on a zero value |
| `Platform.trace` | Borrowed from `Trace` | Sessions end inside `execute_*`, before `trace_close` |
| Environment strings | `trace_open` | Deleted before it returns |
| Batch buffer, client, response | `flush` | Defers in reverse order; the client is never moved |

`Clock_Ctx` copies `Platform` for the pool's clock callback, which runs on worker threads. That callback reads
only `now_ms`. No worker may touch `trace`; say so beside the member.

Ctrl-C while sending ends the process at once, because the run has already given its signal handlers back.
The result is then already printed and stored.

## 9. Lean and Quint

None, on purpose. There is no durable state, no concurrency and no protocol with retries. The only
arithmetic is the ring index and saturating counters, over a space small enough to test completely against
a plain list (T4). A model would restate the test.

## 10. Files

Add: `odin/telemetry/{config,scrub,recorder,otlp}.odin`, `telemetry_test.odin`;
`odin/telemetry/export/export.odin`, `export_test.odin`; `odin/connectors/transport/endpoint.odin`;
`odin/runhost/{trace,trace_darwin}.odin`, `trace_test.odin`; `tests/otlp_traces/{check,mutations,names}.py`.

Change: `odin/connectors/transport/{transport,dial_darwin}.odin` (section 6.3);
`odin/runhost/types.odin` (import and one member), `main_darwin.odin` (three lines in each of two entries),
`coordinator.odin`, `prompt_drive_darwin.odin`, `window_journal.odin` (one line each); `mise.toml`;
`docs/migration/noko-connector-guide.md` and `ODIN-PACKAGES.md` (one paragraph each).

Not changed: `odin/cmd/noko`, `odin/operator`, `odin/connectors/catalog`, any help text (tests compare it byte for byte).

## 11. Acceptance

Expected values are written by hand from this document or computed in Python, never by the Odin code.

### 11.1 Unit tests

`odin/telemetry`, 7 tests:

| Name | Content |
|---|---|
| `off_unless_an_address_is_set` | Table: nothing set; both empty; empty NOKO with a set OTEL address; `TRUE` disabled with a bad capacity; NOKO wins over OTEL; `source` names the right variable |
| `capacity_and_service_rules` | `0`, `-1`, `+5`, ` 5`, `2147483648`, empty are `Bad_Capacity`; `1` and `2147483647` pass; default 2048; empty service is `noko-cli`; service `My-Session` is `[REDACTED]`; 300 two-byte characters give 512 bytes |
| `each_sensitive_word_redacts_in_any_case` | All nine words, in the middle of a text and in upper case; `tokyo`, `passage`, `ses-sion` stay |
| `the_ring_equals_a_plain_list` | Capacities 1 to 4, 0 to 9 one-step runs of spans: compared with "the last `capacity` of the list" and `dropped = max(0, n - capacity)` |
| `steps_begin_and_end_once` | Overlapping steps ending in the other order; unknown key; second begin; ninth open step counts as dropped; `run_end` twice; clock set back gives duration 0; zero ids are repaired; nil recorder |
| `the_body_is_exact` | Fixed clock and ids; two spans compared with a literal string of the whole body |
| `a_batch_ends_at_a_whole_span` | `dst` one byte too small for the second span gives `taken == 1` and valid closing bytes; concatenated batches hold each span once; a service name of quotes, controls and invalid UTF-8 gives the hand-written escapes |

`odin/telemetry/export`, 4 tests:

| Name | Content |
|---|---|
| `addresses_become_one_trace_url` | `http://localhost:4318` → `http://127.0.0.1:4318/v1/traces`; `HTTP`-case host `LocalHost`; `http://[::1]:4318/`; `https://c.example/otlp//` → `https://c.example/otlp/v1/traces`. Invalid: empty, `not a url`, `ftp://…`, user info, bare `@`, query, fragment, port 0, space. `Plain_Remote`: `http://example.test`, `http://10.0.0.5:4318`, `http://localhost.example.test` |
| `only_the_chosen_authority_is_reachable` | A client for `http://127.0.0.1:P` refuses another port, host and scheme with `Host_Refused`, and refuses a credential; `endpoint` with `hosts` or `any_host` does not open |
| `a_private_address_needs_the_users_choice` | Injected resolver answers `127.0.0.1`. Client with `hosts`: `Address_Refused`. Client with `endpoint` `https://collector.test:1`: `Connect`. Nothing leaves the machine |
| `losses_are_counted_and_named` | `render_loss` for a status, a code, a full buffer and no loss |

`odin/runhost`, 3 tests: `a_trace_is_opened_by_run_resume_and_continue_only`,
`the_report_decides_the_root_status` (every row of section 5, all causes),
`committed_records_open_and_close_steps` (a hand-built `Session` with a compiled literal plan and records for
every row of the step table, plus Reserve, Poll and Park, which change nothing).

Each package also runs its constructors with an allocator that fails at the first and each later allocation.

### 11.2 Process checks (`tests/otlp_traces/check.py`)

A Python receiver on `127.0.0.1` with a free port stores request line, headers and body, and can answer 200, 503,
302, never, or with 65 KiB. Every child gets a private HOME and only the listed variables. Canaries are put into the
literal text, command argument, stdout, stderr, a secret variable's name and value, HOME, the store path and
`OTEL_EXPORTER_OTLP_HEADERS`. After each case no request may contain one.

| Case | Expectation |
|---|---|
| `trace` | Literal, then a command. One `POST /collector/v1/traces`; the headers are exactly Host, Content-Type, Content-Length and `Connection: close`; 3 spans, root last; one trace id, 3 different span ids; both parents are the root; root start ≤ step starts ≤ step ends ≤ root end, all between the test's own clock readings; exact names and attribute lists |
| `failed_step` | `exit 3`: step `failed`, code 2; root `failed`; exit code 1 as without traces |
| `off` | No variable, disabled, and empty NOKO with a live OTEL address: receiver sees no connection, stderr empty |
| `same_run` | The same plan with and without traces: same exit code, same stdout after removing digests, same store file names, modes and sizes |
| `bad_configuration` | Each invalid address and capacity: exact stderr line, exit 0, normal stdout, no connection |
| `collector_faults` | Closed port, 503, 302 to a second receiver (which sees nothing), 65 KiB answer, no answer: exit 0, exact loss line. No answer ends between 4 and 9 seconds, and stdout was complete before the wait |
| `fan_out` | Two commands that wait for each other's file: spans overlap in time |
| `small_buffer` | Capacity 2, four steps: the last step and the root arrive, `3 of 5 … buffer full` |
| `redacted_step` | Step `session-notes` arrives as `step [REDACTED]`; the id is nowhere in the body |
| `resume` | Driver cut `after_dispatch:2` sends nothing. Resume of the repeatable command sends `resume 7`, only that step, `count` 3: the literal had attempt 1, the lost start 2 |
| `refusals` | A run without its grant: only the root, `error`/`denied`. Usage error, `status` and `cancel`: no request |
| `cancelled` | SIGINT while a command sleeps: step `cancelled` or `stopped`, root `cancelled`, exit 130 |
| `window` | A pure plan in durable window mode (flag: `odin/runhost/window_admit.odin`) has a span for each step |
| `by_name` (`noko` only) | `noko run ID` from a default catalog sends one trace |

Source rules, for the two modes that need a provider: `trace_record(` appears exactly once in each of the three
files of section 6.4 and in no other file but its definition and test; `odin/telemetry` names no `core:os`,
`core:net` or `getenv`; only `trace_darwin.odin` names the five variables.

### 11.3 Mutation controls

As in `tests/command_steps/mutations.py`: a staged copy, the unedited copy passes first, the edited text is found exactly once.

| Control | Must fail |
|---|---|
| M1 `sensitive` always false | `each_sensitive_word_redacts_in_any_case` |
| M2 the ring overwrites the newest span | `the_ring_equals_a_plain_list` |
| M3 `host_allowed` returns true for any authority with an endpoint | `only_the_chosen_authority_is_reachable` |
| M4 redirects allowed in `flush` | process case `collector_faults` |
| M5 a default address when none is set | `off_unless_an_address_is_set` |
| M6 `trace_record` ignores Complete, so the terminal closes the step as `stopped` | process case `failed_step` |

## 12. Differences from Rust

| Rust | Here | Why |
|---|---|---|
| Never connected to a command | Connected to durable runs | The point of N61 |
| Plain `http` to any host | Only to this machine | Step ids would cross the network readable; `https` works for remote collectors |
| Empty address is an error | Off | It lets one command ignore an address from the shell; the OpenTelemetry rule for empty variables |
| Invalid configuration is an error | Warning, the run continues | Watching a run must not stop it |
| Status always unset | 2 for failures | Otherwise a collector cannot show failed steps |
| Logs, metrics, drop counter as a metric | Loss is one line on stderr | noko has no events or metrics to send, and a loss usually means the collector is away |
| Batches while running | Once at the end | Section 1 |
| 10 s per request, caller's total | 5 s total | The user waits for it at the prompt |
| Host-registered secrets are masked | No registry | No runtime value reaches a span |
| `service.name` for four hosts | `noko-cli` | Only the CLI is connected |

## 13. Left open

* The standalone `noko workflow run FILE` without `--store`, `workflow rerun`, `run-child`, review runs, `serve`,
  `events serve` and the app. They set no recorder, so nothing is sent even with an address. `rerun_main` and
  `family_main` can use the same three lines; `family` also has its own append (`family_darwin.odin:569`).
* W3C trace context: taking a parent from the caller, handing one to agents and commands. The command environment is
  closed by design, and no caller supplies a parent today.
* Collector credentials. A header from the environment would be a second secret store; it needs `connectors/auth`.
* gzip, protobuf, gRPC, `OTEL_EXPORTER_OTLP_TRACES_ENDPOINT`, sampling, `partialSuccess`.
* A HTTPS collector with an IP address in its certificate, and a real collector product: not covered by any check.
* Linux: the transport answers `Unsupported`, which appears as a loss line.

### Gekko gaps

None. This slice has no window, drawing or input code. Emaki and Bukko sources were not read.

## 14. mise task

Add `"verify:otlp-traces"` as the last entry of `[tasks.test] depends`, and:

```toml
[tasks."verify:otlp-traces"]
description = "Traces to a chosen OTLP address: configuration, redaction, bounded recorder, exact JSON, one reachable address, real runs against a loopback receiver, collector faults and mutation controls"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:noko-check"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
. scripts/check-modes.sh
root=$(python3 -B scripts/odin_paths.py)
scratch=$(mktemp -d "$root/run.XXXXXXXX")
trap 'chmod -R u+rwx "$scratch"; rm -rf "$scratch"' EXIT
# HOME stays for the pinned tool caches. Every product child gets its own HOME.
export TMPDIR="$scratch" TMP="$scratch" TEMP="$scratch"
here="$(pwd -P)"
work="$RAVEN_RUN_DIR"
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/telemetry --forbid vendor --forbid odin/connectors --forbid odin/runhost --forbid odin/cmd
python -B "$deps" odin/telemetry/export --require odin/telemetry --require odin/connectors/transport --forbid odin/connectors/auth --forbid odin/runhost --forbid odin/cmd --forbid vendor/miko --forbid vendor/raven
python -B "$deps" odin/runhost --require odin/telemetry/export --forbid odin/cmd --forbid vendor/raven
opts="-vet -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"
for mode in $check_modes; do
  mkdir "$work/$mode"
  for row in telemetry:7 telemetry/export:4 runhost:3; do
    package="${row%:*}"; count="${row#*:}"; label=$(echo "$package" | tr / -)
    fixture=$(mktemp -d "$work/$mode/$label.XXXXXXXX")
    mkdir "$fixture/.raven"
    names=$(python -B tests/otlp_traces/names.py "$package" "$count")
    out=$(cd "$fixture" && odin test "$here/odin/$package" $opts -o:"$mode" -define:ODIN_TEST_NAMES="$names" -out:"$work/$mode/$label-tests" 2>&1) || { echo "$out"; exit 1; }
    echo "$out"
    echo "$out" | grep -Eq "Finished $count tests?"
  done
  odin build odin/runhost/tests/driver -vet -vet-packages:main,runhost,telemetry,telemetry_export -o:"$mode" -define:RUNHOST_DRIVER=true -out:"$work/$mode/driver"
  python -B tests/otlp_traces/check.py process "$work/$mode/driver" "$scratch"
done
python -B tests/otlp_traces/check.py source
python -B tests/otlp_traces/check.py process "$check_noko" "$scratch"
python -B tests/otlp_traces/check.py noko "$check_noko" "$scratch"
python -B tests/otlp_traces/mutations.py "$scratch/mutations"
'''
```

The driver takes no `workflow` word and the `resume` case needs its crash cut, so `process` skips that case for `noko`.

## 15. Implementation instructions

This is the build-free phase: run only `odin check` and the whole type check. Record every test as NOT RUN in
`implementation.md` in the notes directory. Read the safety skill first.

1. Write `odin/telemetry/scrub.odin` and `config.odin` (6.1, 4). Parse the capacity by hand: digits only, check before multiplying.
2. Write `recorder.odin`. Build each `Span` as a local and store it through one private `store` procedure. Add no lock.
3. Write `otlp.odin`: a private `Writer {buf: []u8, n: int, ok: bool}`. Before each span save `n`; reserve the closing bytes `]}]}]}` by writing against a slice shortened by their length. `#assert` that `MIN_BODY` exceeds the frame, a fully escaped service name (6 × `MAX_SERVICE`) and one fully escaped span.
4. Write `telemetry_test.odin` with the 7 tests. Write the expected body of `the_body_is_exact` by hand from section 5 before looking at the encoder's output. Every test file starts with `#+test`.
5. Write `transport/endpoint.odin` and the changes of 6.3. `Target.ip6` holds eight host-order groups: byte `2i` is the high half. Do not touch the `MUTANT` branches. Add no test to this package: `verify:connector-base` expects exactly 6 there.
6. Write `export/export.odin`. In `open`: length, then scheme, then authority up to the first `/`; refuse `@` in the authority and `?` or `#` anywhere; split a port from `localhost` only; trim slashes; append `/v1/traces`; call `endpoint_of`. In `flush` keep `Client` in one local, use `time.tick_now` for the total, and destroy each response inside the loop body.
7. Write `export_test.odin` with the 4 tests. Fill `Test_Setup` only there. Port 1 on loopback is closed.
8. Add the member to `Platform` in `types.odin`, then `trace.odin` with the exact switch of 6.4. Use the existing `outcome_name` and `cause_name`.
9. Write `trace_darwin.odin`. Read variables with `os.lookup_env_alloc(name, context.allocator)`; it returns `found`, which separates empty from unset. Warnings are the exact lines of section 3; for the capacity: `noko: traces: NOKO_OTEL_MAX_BUFFER_RECORDS is not a number from 1 to 2147483647; continuing without traces`. Write them with `platform.write(platform.ctx, .Err, …)` and ignore a failed write.
10. In `process_main` and `catalog_main`, after the request was accepted: `trace: Trace`, `trace_open(&trace, req, &platform)`; after `render_report`: `trace_close(&trace, &out, platform)`; then return the unchanged code. Do not use a `defer`: the order after the report matters.
11. Add the three hook lines of 6.4. Nothing else changes in those files.
12. Write `trace_test.odin` with the 3 tests. Use an injected clock and ids.
13. Write `names.py`, `check.py` and `mutations.py`. Reuse the forms of `tests/command_steps` (`Home`, `plan`, `expect`, `stage`), but do not import from it. Command steps use `/bin/sh`, so no provider is needed. For the catalog case follow `Box` in `tests/run_defaults/cli_check.py`. Trace each case by hand through the code.
14. Add the mise task and its entry in `[tasks.test]`.
15. Add to the connector guide: "An address the user typed" with `Options.endpoint`, what it allows, and that it takes no credential. Add one paragraph to `ODIN-PACKAGES.md`.
16. Run `odin check` on `odin/telemetry`, `odin/telemetry/export`, `odin/connectors/transport`, `odin/runhost`, then the whole type check and the safety check. Write the notes, naming what most likely needs attention in the build phase: the exact JSON literal, the attempt numbers, and the timing of the "no answer" case.

## 16. Differences between the code and this design

| Design | Code | Why |
|---|---|---|
| `Open_Status :: enum u8 {Ok, Invalid, Plain_Remote}` | `{Invalid, Ok, Plain_Remote}` | The zero value must not mean success |
| `localhost` is replaced by `127.0.0.1` | Only for `http://` | With `https` the certificate is checked against the typed name |
| `trace_open` reads the variables and builds the configuration | `trace_open` reads; a private `trace_start` does the rest | The test needs no process environment |
| Only `trace_darwin.odin` names the five variables | `telemetry/config.odin` also names the two address variables | They are the `source` shown in a warning |
| `trace_outcome` for `View_Report`, `Error`, `Structural_Report` | `Pending_Cancel` gives `open`; other kinds give `error` | Every report kind needs an answer |
| Acceptance test 3 uses `https://collector.test:1` | The URL has a path | The pinned parser requires one |
