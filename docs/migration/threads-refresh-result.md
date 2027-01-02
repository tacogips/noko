# Threads refresh after a completed 401

Design for review against `bafbb3e9a`. Change only the classification of a
completed HTTP 401 in the Darwin Threads account refresh callback. Preserve
every other reachable result. In particular, a temporary HTTP error must
not invalidate an account merely because a server answered.

## Row 19 of th105ordinary

The incoming report identifies ordinary `rejected` as the failure. This is
a source reconstruction. The incoming log was unavailable in the permitted
checkout sources. Keep the original failing evidence. Neither a child exit
nor a listener write alone proves the client decoded a complete response.

1. In `tests/socialnative/thread/provider/peer.py`, `CASES[18]` follows
   cancellation before write. The unchanged TLS peer checks exactly one
   HTTP/1.1 GET for
   `/refresh_access_token?grant_type=th_refresh_token&access_token=fixture+bearer%2B%2F%25%3F`,
   Host `graph.threads.com`, no Authorization, no transfer encoding and
   absent or zero content length. It sends 401 Unauthorized, JSON
   `{"error":{"code":190}}`, exact Content-Length and Connection close.
   Keep those synthetic bytes. The ordinary driver's `refresh` calls the
   public callback directly and requires `.Rejected` with the entire
   `auth.Refreshed{expires_at = 23}` unchanged. Its mode switch checks this
   before `run` checks opens/resolves/dials/admitted writes = 1/0/1/1 and
   no invalid observation. A result mismatch can mask the counter check
   and prevent the done byte and subsequent rows. Do not credit those
   checks from a partial run.
2. In `odin/connectors/thread/provider_darwin.odin`, `provider_refresh`
   builds that ordered target from the borrowed access token. Private
   `provider_get(p: ^Provider_Context, client: ^transport.Client, target,
   value: string) -> (effects.Response, transport.Failure)` checks active
   gate, sealed origin form and path, opens once and recomputes time left.
   Keep the pinned HTTPS origin with slash, foreground admission and
   before-send gate, GET, 64 KiB body limit, remaining deadline, one
   attempt and zero redirects. `effects.Response` aliases `transport.Response`.
   `transport.perform_sealed(c: ^Client, request: Request, target: secret.Secret)
   -> (Response, Failure)` in `transport/signed_target.odin` validates the
   client, origin and sealed request and forwards to `run(c, request, -1, target)`.
3. In `transport/transport.odin`, `decide` takes this ordinary non-2xx
   body into bounded error memory. A valid terminal reply has
   `hf.err == .None`. Lines 657–661 return a response with status 401
   and a fresh Failure literal with status 401, attempts 1, hops 0.
   Omitted fields zero to `Code.None` and `Delivery.Not_Sent`. This path
   bypasses `fail` (746–750), which on error assigns Answered for a known
   status, otherwise Unknown for possible send, otherwise Not_Sent.
   The zero delivery on completion says nothing about a write.
4. The combined guard at provider lines 167–169 fires on 401 despite
   `failure.code == .None`. It reads that zero delivery and returns
   `.Failed`, leaving the sentinel intact. This predicts the wrong enum
   without any JSON decoding, publication, opener fault or TLS failure.
   The same guard predates opener injection (see `8e57727d7`). The 200
   success case bypasses it. Malformed 200 reaches the decoder, and a
   drop after the request takes the transport error path.

If the coordinator's evidence conflicts with this path, stop widening the
fix. In an isolated diagnostic build observe only row, failure code,
delivery, numeric reply and failure statuses, attempts/hops, returned enum
and sentinel equality at the synchronous boundary. Keep diagnostics out
of acceptance binaries and normal streams. Never record targets, bodies,
headers or secrets. A pre-send error or missing wire observation needs
separate investigation.

## Which result is justified

At the pre-removal tree `a7ad603a4^`, `crates/plugins/thread/write/src/lib.rs`
selects the same GET and query order. `core/src/transport.rs::Transport::execute`
uses one attempt, refuses redirects, maps exchange errors to Transport
and every non-success HTTP status to Response(status) before reading
success bytes. `cli-writer/src/lib.rs` propagates that error and
`bins/noko-thread-writer/src/main.rs` exits 1 for it. The old rule establishes
an answered HTTP refusal distinct from transport failure. It had no
persistent refresh-result taxonomy. Its 2xx success range does not expand
the native exact-200 decoder or authorize rejecting stored grants on all
non-2xx replies.

Apply [the connector guide](noko-connector-guide.md) lines 86–91
(code first, status on completion, rejection for refused grant, failure
for temporary trouble), [Stage A](connector-public-open-boundary.md)
and `odin/connectors/socialauth/HANDOFF.md` together. A genuine unsent
failure can safely leave the old grant alone. An uncertain rotation must
fence it. The reviewed ordinary case identifies a completed 401 on this
credential endpoint as refusal. There is no reviewed Threads error-body
parser or equivalence of 400, 403, 429 or 5xx with that refusal. Keep
their existing results. Wrike's explicit 401/403 pair and Google's
`exchange_refresh` policy and token-error handling are provider-specific.

## Minimal implementation after review

Retain `provider_refresh :: proc(user: rawptr, grant: ^auth.Grant,
result: ^auth.Refreshed) -> auth.Refresh_Result` compatible with
`auth.Refresh_Proc`. Replace just the combined guard after registering
response cleanup with the following ordered decisions.

| Input | Callback action |
| --- | --- |
| Non-None failure code, delivery Not_Sent | Return Failed even on cancellation here |
| Non-None failure code, delivery Answered or Unknown | Return Rejected regardless of status |
| None, reply.status 401 | Return Rejected without inspecting the body |
| None, reply.status 200 | Continue unchanged validation and publication |
| None, every other reply.status | Return Failed without decoding |

Use the existing delivery expression inside the error branch only, then
switch on `reply.status`. Never infer completion from `failure.status`.
For completed non-200 responses the old literal always yielded Failed.
The table therefore changes exactly 401. Preserve 201/204, redirects,
other 4xx including rate limits and 5xx. A truncated response after a
status remains an error even if that status was 200 or 503. Preserve
local argument, app/client, construction, open, deadline and before-write
failures. Keep post-200 allocation, malformed object, invalid expiry,
overflow and secret-copy failures Rejected.

No new API, imports, transport normalization, retries or credential flows.
The host owns the stationary context, app lease, gate, opener and backing
options through synchronous close. Borrow the grant and access. Destroy
the sealed temporary after exchange, destroy the reply before closing the
local client even on failure, and retain explicit target and 512 KiB
scratch wiping before release. Only validated 200 publishes once, with
a separately owned access secret, nil refresh key and checked absolute
expiry. The store or direct caller destroys returned secrets. No failure
writes through result or alters verified expiry.

## Caller consequences and limits

Both bindings in `cmd/noko/thread_account_darwin.odin` keep their production
opener default. When invoked under lock, `socialauth.refresh_checked`
propagates non-Ok, checks identity and expiry only on Ok and rejects
unverifiable rotation. Its own inactive gate can still return Cancelled.
In `auth/store_darwin.odin` Failed leaves state unchanged and normally
returns Refresh_Failed. Rejected stores generation + 1, same login and
policy, without access or refresh key. Waiters cannot reuse the grant.
Preserve store errors and cancellation after recording the outcome.
Normally Login_Required follows. Keep the existing status switches.

* `socialauth.run_auth` returns 1 for either refresh error, with
  `login required` versus `refresh failed`. Status on a rejected record
  prints `login required` and exits 0.
* `thread.credentials` routes Token_Refresh through bound writer
  `accounts.refresh`. Login_Required yields Denied (CLI 3), Refresh_Failed,
  Ambiguous and Conflict yield Unknown (1), and Ok yields Complete (0).
  The corrected callback can therefore change the selected branch where
  actually reached. Preserve the mappings and all other exit classes.
* Reachability matters. `thread_login` and `thread_store_token` supply
  access without a refresh key. `auth.view_of` requires a non-nil
  refresh key for refreshability. Even forced refresh marks the generation
  refused and `decide` can return Login_Required before calling the
  provider. The direct fixture bypasses this gate. Track stored-account
  reachability separately. Do not invent a key or change eligibility.
* Leave provider_verify, verified_expiry, private_call's separate
  Unsent/Unknown classification for other credential operations and
  `soceffects/session_darwin.odin` untouched. Changing the shared successful
  Failure literal would also affect ordinary perform consumers and could
  change private operation outcomes. No shared auth or other provider edit.

## Coordinator acceptance remains open

1. Preserve parent failure and compare the same ordinary consumer on the
   candidate. Follow `tests/socialnative/thread/provider/README.md` and
   Stage A's Darwin amendment, separate per-role confinement, no nested
   wrapper, pinned tools, clean private roots, synthetic trust and real
   loopback TLS only. Run all 21 in order unchanged, including the five
   network-denied rows (webhook, mismatched-client, missing-app,
   refresh-wrong-client, missing-grant), bad CA/name, cancellation,
   19 rejected, 20 malformed and 21 dropped. Require all original
   targets, counts, counters, publication checks, exact output, bounds,
   drain, reap, cleanup and final success receipt. Independently require
   all 12 confinement controls and every existing denial and mutant.
2. Keep the tagged `connector_thread.provider_open_preserves_authority`
   and ordinary no-define build separate. Add independent regression
   probes outside the frozen sequence using the same confined real
   provider path for completed 401 with a different body, 204, 302,
   400, 403, 429 and 503, plus truncated 503 after headers. Assert the
   table, unchanged output, one request and no retry or redirect. Restoring
   the old guard must fail row 19. Reject-all must fail temporary cases,
   treating every transport fault as Failed must fail dropped, and
   publishing on failure must fail the sentinel. Keep store Failed versus
   Rejected tests, cancellation, generation fencing and caller exit checks.
3. Retain all four spec selections, thread-probe, thread-cli, refusals,
   importer and host checks, safety, vet, check modes, fatal bad memory,
   sanitizer and allocation controls, graph, inventory, seal and full
   Stage A acceptance obligations. Keep existing auth refresh Quint
   invariants, controls and production replay, transport proofs and all
   integration gates. They cover existing transitions and transport
   decisions. The adapter branch is covered by the case split and
   regressions. It adds no state machine or exact algorithm and needs
   no new Quint or Lean work.
4. Record each revision, inputs, artifact identity, invocation, terminal
   exit and complete log path. Missing evidence, masked rows and incomplete
   logs stay open. The coordinator owns execution and final integration.
   This design contains no implementation or verification verdict.
