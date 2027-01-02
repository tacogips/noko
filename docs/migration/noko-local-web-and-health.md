# Local web host and health probes

First design. Implementation requires explicit approval from read-only design review.
No checks have run. The baseline is Rust `a5e62e1aa6e2420f1a24de437dcba95ebf516340`.
Use `src/commands/services/serve.rs`, `src/composition/serve` and the
`noko-server` application, listener, overview and passkey handlers as the
wire authority. Compare with `cli_serve`, `cli_success_coverage` and the
server integration cases. Of 39 catalog WebApi entries only bootstrap and
ten auth paths had handlers. This slice implements bootstrap and the two
service reads. Auth remains unconfigured.

## Ownership and command surface

Add one exact top-level `serve` branch in `odin/cmd/noko/main.odin` before
fallback. Keep `workflow serve` in every mode, `work serve`, standalone
commands, operator tables and existing proofs unchanged.

* `odin/webcli` borrows argv, validates before I/O, calls the adapter and
  owns output and exit mapping. Help prints to stdout and exits 0.
  Usage errors exit 2. Runtime failures exit 1 with bounded safe stderr.
* `odin/localweb` owns pure decisions for admission, projection, discovery
  and cleanup. Borrow typed facts for one call. Return values without
  handles. Import no transport, filesystem, database, CLI or provider.
* `odin/webhost` imports the decisions. Own private state, profile reads,
  clock, entropy, signals, client and listener here. Reuse pinned
  `odin-graphql/graphql/transport` loopback listen. Its 16 KiB GraphQL
  reader cannot implement this wire contract. Keep bounded HTTP helpers
  here with standard platform I/O. Leave workflow transport unchanged.
  Keep descriptors and representation helpers private. Copy retained
  inputs into host storage. Release request arenas after writes. Defer
  closure and wiping on success, cancellation and partial failure.
  Check allocations, partial I/O and overflow before narrowing. Subtract
  lengths in an int local before conversion to size_t.

Support `noko serve --host 127.0.0.1 --port N [--profile NAME]` with
separate or attached values. Defaults are `127.0.0.1`, 8787 and `default`.
Accept decimal u16 including zero for OS assignment. Restrict binding
and dialing to this numeric IPv4 loopback address. No DNS or wildcard.
Use safe single-component profiles. Reject traversal, separators, spaces,
empty values, invalid ports, pairing flags, `--session-store`,
`--before-snapshot`, unknown options and extra probe arguments.
Support `-h` and `--help` for host and each probe. Reject unsupported
host options and `serve graphql` explicitly. No assets, control sockets,
monitor, provider discovery, configured passkeys, sessions or mutations.

## Listener and discovery invariants

1. Bind the requested port and verify the actual local address. Initialize
   profile scope and handlers before publication. Generate independent
   CSRF and probe values from 32 OS random bytes each, encoded as 64
   lowercase hex digits. Fail closed on entropy failure. CSRF lives for
   this host only. Never persist it. Never log requests, tokens, headers,
   private paths or bodies. Only bootstrap returns CSRF.
2. Use a private owner-controlled `$HOME/.noko` directory (0700).
   Check opened handles relative to trusted directories without following
   links. Require current owner, regular file, single link and 0600 for
   state and lock. Under exclusive `serve-web.lock`, atomically publish
   sorted compact `serve-web.json` with actual `host`, numeric `port`,
   own `pid` and `probe_token`. Reject unsafe existing entries. The record is
   staged under one of four fixed names and renamed only after its write, sync
   and close succeeded. Under the same lock a publisher first removes the
   abandoned stages that are our private single-link 0600 files. Any other
   entry under those names stays and is not used.
   Print and flush only `http://127.0.0.1:N` with newline after publication.
   N here is the bound port. A bind, setup, publish or announcement failure
   unwinds resources. Never announce a failed bind or erase a successor.
3. Serve successive connections until cancellation. One request per
   connection. Bound concurrency at 128. Recover after disconnects and
   bad requests. Back off on descriptor pressure. Fatal listener errors
   fail the host. On SIGINT or SIGTERM stop accepting, cancel outstanding
   work, bound drain to five seconds, close and release the port. Under
   the same lock remove only safe state still byte-identical to this
   publication. Preserve missing or replaced state. Report cleanup errors.
   Clean SIGINT exits 0. Use the same orderly exit for SIGTERM.
4. Each probe rereads at most 16 KiB of private state. Require an
   unambiguous JSON object with exact loopback host and integer port
   1 through 65535. Host and port suffice in the historical status test.
   Never signal a stored PID or send the probe token. `serve status` and
   `serve health` issue GET `/healthz`. `serve overview` issues GET
   `/overview`. Use the published authority and direct HTTP/1.1 with
   no proxy or redirects. Bound execution and body read to five seconds
   each and response body to 1 MiB. Print complete 2xx UTF-8 body plus
   newline only. Reject invalid state before dialing. Fail on refusal,
   timeout, truncation, invalid framing or encoding and non-2xx. Report
   HTTP status without error body. A reused port cannot establish host
   identity from these unauthenticated reads. No invented PID or TTL check.

## Admission before dispatch

Cap raw head including final CRLF at 32 KiB. Use a monotonic 15 second
read deadline across head and body. Reject incomplete or ambiguous frames
with 400, expiry with 408 and excessive head with 431. Bound writes and
close after one response. No second dispatch from pipelined bytes.

Require a loopback peer and one valid Host matching bound authority or
`localhost:N` on that port. Return 403 `invalid_host` otherwise. Separate
query from path. Decode each segment once. Reject empty segments, dot
traversal, bad escapes, invalid UTF-8, controls and decoded separators
with 400 `invalid_path`. Classify before dispatch. Health and overview
require GET or return 405. Enforce announced and streamed body limits
including chunked data. Health and overview allow zero bytes, auth
64 KiB and general API 2 MiB. Excess returns 413 `body_too_large`.

Reject duplicate Content-Type (415), Origin, CSRF or profile (403) and
Authorization (401). Check bearer syntax and 256 byte cap. Reject mixed
`X-Noko-` and `X-Riela-` spellings of the same CSRF or profile field.
Origin or either family of CSRF or profile headers marks a browser.
For browser methods other than GET and HEAD require in order the exact
HTTP origin of the selected authority, constant-time match to live
nonempty CSRF and JSON media type. Fail with 403 `invalid_origin`,
403 `invalid_csrf` or 415 `json_content_type_required`. Bearer never
bypasses this check. Admission confers no mutation rights.

Send sorted compact JSON with `application/json` and accurate framing.
Include `X-Content-Type-Options: nosniff`, `X-Frame-Options: DENY` and
`Referrer-Policy: no-referrer` even on parser errors. Set
`Cache-Control: no-store` on bootstrap, overview, auth and every error.
Successful health has no added cache directive. Gate errors use a string
`error`. Keep these admitted responses distinct.

| Request | Result |
| --- | --- |
| GET `/healthz` | 200 `{"serviceName":"noko"}` |
| GET `/overview` with proven empty inventory | 200 `{"activeInstances":0,"instances":0,"serviceName":"noko"}` |
| GET `/overview` with nonempty or uncertain inventory | 503 `{"error":"unavailable","serviceName":"noko"}` |
| GET `/api/v1/bootstrap` | 200 with the fields below |
| Other admitted general v1 API requests including POST bootstrap | 404 `{"error":{"code":"not_found","message":"Unknown API route"},"revision":2}` |
| Known unconfigured auth path | 503 `{"error":{"code":"service_unavailable","message":"service_unavailable"}}` |
| Unknown auth path | 404 `{"error":{"code":"not_found","message":"not_found"}}` |

Bootstrap carries `apiVersion` v1, `hostKind` server, live `csrfToken`,
selected `profile`, `capabilities` equal to `["workflows"]` and `revision` 0.
Nested `server` has the same revision, `isEnabled` true, `state` running,
`configuredPort`, `boundPort` and `restartRequired` equal to their inequality.
Rust lifecycle normalizes options after bind. Both ports therefore equal
the actual port even for zero. Never substitute the API error revision.

Under `/api/v1/auth/` recognize `status`, `logout`, register and login
with `options` or `finish`, and device with `start`, `info`, `poll` or
`cancel`. Unavailability precedes configured method checks after admission.
No cookies or signed-out success. Preserve early plain 404 exclusions for
pairing redeem, distributed worker and workflow-editor generations.

Read all selected inventory anew per overview. Use the default app root
or its private `profiles/NAME` scope. Never infer activity from files or
other profiles. Rust lacks serving generation observations. Its live
instance creation test changes 200 to 503. The supplied composition does
not define the store encoding. Support a demonstrably fresh empty scope
by accounting for every entry and excluding only verified housekeeping
and separate profile scopes. Treat unknown data, unsafe paths, read
errors and unsupported stores as unavailable. Never create an empty
replacement. Durable inventory decoding and global profile activation
remain gaps. Do not redirect standalone tools to a partial control host.

## Acceptance after approval

* Prove in warning-free Lean that size admission succeeds iff both
  announced and accumulated unsigned byte counts are at most the selected
  route cap. Prove safe append for accumulated count within cap iff the
  incoming count fits the remaining capacity. Use the same guarded
  comparison in production before addition. Run the theorem and compare
  executable decisions at zero, cap, cap plus one and u64 maximum.
  No placeholders or extra axioms. This covers arithmetic only.
* Model stopped, bound, published, replaced and stopping states in Quint.
  Track requested and actual port, profile, token generation, deadline,
  inventory, metadata ownership and observable response. Record operation
  and inputs from init onward. Require deterministic witnesses for bind
  failure, publication rollback, repeated reads, inventory change,
  bad authority, oversized input, expiry, stale CSRF after restart,
  refused probe and successor preservation. Replay decoded inputs through
  public production decisions from a separate package. Compare every
  observable at init and each step. Require mismatches for targeted
  cap equality, wrong port, stale token, fabricated zero and unconditional
  unlink mutants. Keep seed and minimized failing trace for regressions.
* Check direct imports and compiler dependency lists with `deps.py`.
  Require the CLI to reach the adapter and pure package. Forbid platform
  adapters and vendor transport in the pure consumer. Compile independent
  public consumers and require private access to fail for the intended
  reason. Track allocations, leaks, failed allocation and released handles.
* Run both pinned debug and `-o:speed` production binaries. Vary fixed
  N, zero, profile and fixture root to catch constants. Assert help, bad
  args and occupied port leave no publication. Check readiness line,
  private bytes and modes, repeated actual requests and all three compiled
  probes against that live publication. Compare exact fields and headers.
  Add a private host-port-only responder returning `ok` for the historical
  status case. Capture methods and paths. Exercise redirect, slow, oversized,
  truncated and invalid UTF-8 replies separately.
* Change selected and sibling inventory while running. Assert isolation,
  503, probe failure, continued health and recovery after fixture restoration.
  Distinguish unknown-store refusal from real instance decoding. Cover all
  ten unavailable paths, unknown auth, ordinary unsupported API, exclusions,
  wrong methods, alias mismatch, missing and duplicate headers, legacy
  headers, malformed paths, split frames, exact limits and one over.
  Check valid traffic after each refusal. Restart and reject old CSRF.
  Scan captured diagnostics for synthetic canaries without printing them.
* Exercise absent, stale closed-port, oversized, malformed, linked, loose
  mode and nonlocal discovery records. Restore valid bytes and retry.
  Test unsafe lock, failed announcement, replacement during shutdown,
  idle and partial-request signals, child exit, listener release and rebind.
  Retain existing workflow and standalone regression gates.

## Implementation notes

The gate is `odin/localweb/check.py`. CLI cases are in `tests/local_web`.
The only shared edits are the `serve` branch and import in `main.odin`, one
new task and one entry in `tasks.test`.

* The host polls all sockets on one thread. A response is one nonblocking
  write. Shutdown answers requests in progress with 503.
* Tokens are read from `/dev/urandom`.
* Inventory housekeeping is limited to empty private `operator`, `plugin`,
  `logs`, `containers` and `workflows` directories. `workflows` may hold an
  empty `editable`. The app root may also hold `profiles`. Any other entry
  makes overview unavailable. A Rust home with `active-profile` or log files
  reports unavailable.
* Discovery records with nested values are rejected.
* Entropy failure, descriptor pressure and the 128 connection bound have no
  injected test.

## Integration

Add only `verify:web-bootstrap` to mise and append it once to `tasks.test`.
Use existing Raven setup, package checks, Hako SQLite and production build
flags. Keep Sonnet 5.6, pins and gitlinks unchanged. No Turso. Fail on
missing prerequisites or witnesses. Resolve the build root with
`python3 -B scripts/odin_paths.py` before changing HOME. Follow AGENTS for
private run scratch and TMP variables. Separate Raven build, trace and
fixture directories. Keep synthetic HOME, XDG, cwd, roots and databases
inside the private Raven run. Use only owned foreground fixtures with
bounded waits and guaranteed child reaping. No real homes, credentials,
process inspection, UI, providers or external traffic. Remove only owned
artifacts by exact path. Preserve deterministic redacted evidence.

Verification owns `git diff --check HEAD` and
`mise run --jobs 1 verify:web-bootstrap`. Record final exit and complete
log path per check. The coordinator runs `mise run test` after integration.
Keep approval and verification open until their respective evidence exists.
