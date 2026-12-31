# Browser entry for the installed loopback console

## Invariant and decision

One admitted document navigation may return only identical, public, locally
packaged bytes. It reads no profile data and grants nothing. Each subsequent
operation must independently pass its existing server gate. Only a complete
validated response to the current request, for the same origin, host lifetime,
profile, selection and authority, may populate that view. Losing any binding
invalidates pending work and clears dependent data and controls. A refusal,
missing observation or interrupted reply can never imply success, zero rows,
permission or a safe retry of an effect.

This is a design for the open **browser-console-entry P1** in
`.riela/gap-latest-app-integration.json`. Keep the service and bundle tests in
[deferred](deferred.md), the browser criteria in [surfaces](surfaces.md#browser)
(lines 324–332) and all P0/P1 thresholds. This is an additional installed
journey. It was deferred in the historical ledger. A page loading alone
cannot close it.

The checkout has no production browser frontend to mount. The web collector,
native screens and GraphQL transport are separate consumers. The sibling
Riela router, transport, routes and Instances, RunDetail and RunTrace views
named in surfaces are outside this checkout and were not inspected. Take
the documented separation of navigation, API and GraphQL and the list to
detail journey. Keep D25, one headless listener, no embedded WebView,
compatibility server, file server, remote resources or GUI dependency.

## Entry and wire contract

1. Keep `webhost/settings_darwin.odin` and `websettings.render_server_open`
   projection-only. The existing caller sends exactly `{}` to
   `POST /api/v1/settings/server/open` on an enabled writable settings mount,
   with exact bound Host and matching Origin, JSON, `X-Noko-Profile`,
   `X-Noko-CSRF` and `X-Noko-Settings-Write: 1`. No Cookie, Authorization or
   legacy aliases. Preserve the 4096 byte limit, control ownership and all
   refusals. Check enabled and the returned numeric bound origin against the
   current launch before offering it for navigation. Never spawn, redirect,
   append a ticket or pass headers via the URL. The operator can also open
   the readiness origin directly. Knowledge of either URL proves no identity.
2. In ordinary `webcli.run_host` supply an immutable compiled document to
   `webhost.serve` through an optional final value, absent by default. Keep
   quota, probe and other hosts unchanged. Put the asset and its `#load` in
   the CLI layer, outside localweb and webhost. Native Settings and Workflows
   already import webhost. They must still build and run without the asset,
   a browser, node, the listener or a new import. Check both dependency
   closures and installed binaries. No runtime asset lookup or build server.
3. Preserve `parse_head`, `localweb.admit`, once-only decoding, refusal order
   and `reply_for`. Add a pure localweb selection after successful admission,
   before scratch expires. Refine only `.Not_Found` with an installed document,
   literal raw `GET /`, numeric `127.0.0.1:<bound>` Host and exactly one each
   of `Sec-Fetch-Mode: navigate`, `Sec-Fetch-Dest: document` and
   `Sec-Fetch-Site: none` or `same-origin`. Require absent Origin or one
   matching that exact HTTP origin. These headers distinguish navigation,
   never authorize data. Missing, duplicate or other metadata keeps the
   old JSON result. Support direct address-bar navigation and reload in
   browsers sending this metadata. Cross-site links, older clients lacking
   it and Host spellings normalized without the required port (e.g. port
   80) cannot be promised a page. Never relax Host to fix them.
4. Bare GET stays JSON 404 as asserted by `tests/local_web/cli.py:313`.
   HEAD stays 404 without body, other root methods 405. Queries including
   `/?`, escapes, suffixes, favicon and unknown paths never select HTML.
   Leave every reserved subtree, GraphQL POST refinement, auth and API
   dispatch untouched. Preserve loopback peer, 32 KiB/100 header limits,
   duplicate and alias checks, 15 s read deadline, zero root body cap,
   413 for positive announced or streamed bytes and all smaller route caps.
   Carry a value flag on the connection. Use strict surplus detection for
   this document without retaining data. Complete fixed or chunked framing
   before dispatch, refuse malformed or buffered excess with 400, never
   dispatch a second request. No second parser.
5. Only this success gets 200 `text/html; charset=utf-8`. One UTF-8 document
   with static markup, style and script, no interpolation. Limit the whole
   frame to 16,384 bytes, reserving 1,024 for headers and bounding the body
   to 15,360 at build time. Check actual header fit and exact byte count
   before publication. Use a dedicated checked encoder and the owned
   staged send path in `serve_darwin.odin`, never the 1536 byte immediate
   buffer or a truncated builder. Keep existing JSON limits and renderer.
   Send Content-Length, Connection close, nosniff, DENY, no-referrer and
   no-store. Add CSP with default-src, base-uri, form-action, frame-ancestors
   and object-src all 'none', connect-src 'self', script-src and style-src
   only exact SHA-256 hashes of the respective inline blocks. No eval,
   unsafe-inline, CORS, cookies set, cache validators, sourcemaps or external
   fetches. Include a static failure message until the script starts.
6. Borrow compiled bytes for serve lifetime. Check allocation and every
   append, stage once or return fixed no-store JSON 503 before sending.
   Retain frame through short sends, EINTR and EAGAIN, respect the five
   second send bound and 128 slots. On timeout, stop or partial failure
   close without a second reply. Wipe and release each owned buffer once
   with its allocator. Preserve existing shutdown, joins, listener release
   and successor-safe cleanup. No new threads or callbacks into the GUI.

## What the operator can actually do

Use a keyboard-accessible heading and status region, Refresh and Disconnect,
a list with explicit selection and an adjacent detail pane that stacks on
narrow screens. Label the view **Local · read only**. Start with Connect,
no preloaded data. Show the selected profile, actual bound port, desired
configuration, restart indication and last completed observation. Distinguish
launch defaults (revision 0) from a granted configuration revision.
Never navigate to a configured port. Keep operation status beside its control.

Fetch `GET /api/v1/bootstrap` first. Validate v1, server kind, running state,
bound port, profile grammar, token shape, equal revisions, restart semantics
and the ordered distinct capability subset from `localweb/bootstrap.odin`.
Keep the live token only in private memory for host-change detection.
It is public to admitted bootstrap clients and cannot authenticate a user.
Show the live labels from `reported_mounts`, including withdrawal of worker
support. Separate **host support**, **available here** and **last result**.
Use one fixed client operation table for enumeration, request construction
and selection. Test every row against its production matcher. Never infer a
complete service registry or an individual grant from these six labels.

| Read | Exact GET target | Useful result |
| --- | --- | --- |
| Service overview | `/overview` | Display confirmed empty counts only on the exact successful shape. 503 means inventory unavailable. |
| Sources | `/api/v1/workflows/sources` | List discovered source and workflow IDs. Empty means no visible sources. |
| Definition | `/api/v1/workflows/sources/{sourceId}/definition` | Select a returned source to see matching workflow, node, step and edge counts. |
| Executions | `/api/v1/instances/{identity}/executions` | Enter a known public instance ID, then select a session by ID, revision and status. |
| Scoped detail | `/api/v1/instances/{identity}/executions/{sessionId}` | Verify identity and selected receipt, display workflow and status. |
| Global detail | `/api/v1/executions/{sessionId}` | Cross-check a selected receipt, rejecting any mismatch. |
| Environment | `/api/v1/instances/{identity}/environment` | On request show configured names and masked state only, with row revision. |

Gate the six console rows on workflows support. Always send the exact served
profile in `X-Noko-Profile` on those reads. Honor `webreads.id_ok`, including
the 128 byte bound and bearer exclusion, before making one segment. Use
canonical positive decimal u64 session IDs from the list. No free URL or
guessing instance names from source IDs. REST has no instance enumeration.
Keep details separate unless the response proves their relationship. Follow
[console reads](noko-web-console-reads.md) for sorting, fields, masks and
limits. Sources and receipts are launch snapshots with live row checks.
Refreshing cannot advance a frozen receipt. Say when a host restart is
needed. Envelope revision 2 is neither row revision nor action generation.

List `instance-actions` as create, start/stop, run, cancel, scoped cancel and
reload, and editor and worker read/write families only as reported. Mark
unsupported, unmounted and unavailable-to-this-client distinctly. No enabled
effect button in this slice. A denied write must also be exercised directly
against the server. Do not send a write to discover permission. Follow
[instance actions](noko-web-instance-actions.md) for future controls. Create
can persist or admit a binding. Start opens admission. Run acceptance is
not completion. Cancel latches a request. Reload replaces an idle host plan,
leaving the birth row intact. Never fabricate generation from bootstrap,
sessionRevision, instanceRevision, GraphQL revision or a previous launch.
Require an authoritative current action snapshot, explicit intent, exact
identity, generation and session where applicable, and server revalidation
before enabling a control. On conflict invalidate and reread. On uncertain
delivery report outcome unknown, reconcile with an authoritative receipt and
never automatically resubmit.

## Authority limits and failure handling

* `webhost.select_operation`, `wr.gate` and `console_answer` use the served
  profile and launch grants. An omitted profile currently defaults to a
  match. These reads and overview have no account-session or role check.
  `select_write` adds `admit_write`, the explicit writer and publication
  recheck, not a browser account role. A read-only UI cannot enforce a
  server role. Run the read-only acceptance fixture without a writer.
* `authusers/text.odin:87` accepts HTTP localhost or HTTPS domain origins.
  The numeric HTTP origin returned by open cannot be the configured
  passkey origin. Host aliases are different origins. Never rewrite the
  URL, spoof Origin, copy cookies or weaken RP checks. Auth status and its
  HttpOnly cookie do not authorize REST or GraphQL. Worker/settings reads
  require exact Origin even on GET, which a browser may omit, and reject
  Cookie and Authorization. Do not expose key management or synthesize headers.
* `localweb.graphql_admit` needs the distinct launch bearer. Scope,
  field/resource grants, write grant, budgets and publication checks still
  apply. No bearer in script, HTML, prompts, storage or URLs. No credential
  proxy, local fallback, device grant reuse or implicit privilege conversion.
  The optional authenticated journey remains open until separately reviewed
  server support binds a browser-compatible origin and session to profile,
  principal, role, operation and resource, rechecks expiry/revocation and
  current ownership before read, effect and disclosure, and rejects stale
  generations. A status preflight alone cannot close that race. Do not ship
  these local reads as a substitute where authenticated access is required.
* Use fixed relative same-origin GETs, credentials omitted, redirects refused,
  no-store, no referrer, no persistent storage, service worker, console logging
  or history state. Never echo raw errors, entered text on failure, headers,
  tokens, paths, bodies, environment values or provider data. Use text nodes
  and fixed labels. Require JSON media, exact successful status and complete
  bounded bytes before strict UTF-8 and schema decoding. Bound bootstrap by
  1024 bytes, overview by 1536 and console bodies by 15,872. Count streamed
  bytes even without length. Reject duplicate decoded keys, unexpected fields,
  invalid masks, IDs, order, counts, trailing data or mismatched response keys.
  Preserve decimal strings and lossless integer lexemes through u64 validation.
  No rounding via JavaScript Number.
* Treat each Connect, refresh, selection and teardown as a new request identity.
  Abort previous work and compare identity again after every await, including
  errors and finally. Serialize reads, bracket dependent results with fresh
  matching bootstrap observations and publish only into the current view.
  A changed token, profile, port or support set clears the view and requires
  fresh connection and selection. This detects observed changes only. An
  unauthenticated loopback origin cannot prove process continuity after reuse.
* Clear selection and detail before changing targets. On 400 show invalid
  request, 404 missing, 409 stale/conflict, 413 too large, 503 unavailable.
  Keep an unavailable overview independent of a valid source list. On 401,
  403, sign-out or observed revocation erase all data, token and pending
  intent, enter blocked and require explicit new authorization. Never downgrade
  to anonymous access. On malformed data, deadline, disconnect or interruption
  invalidate pending work, clear dependent data and offer manual reconnect.
  Clear on pagehide and restart cold on reload or back-forward restoration.
  No silent retry, cached success or unbounded polling. Reconnect reads a new
  snapshot. There is no subscription here. Real subscription recovery with a
  bound cursor, gap resync and duplicate rejection remains an independent gate.

## Formal delta before implementation

Amend `odin/localweb/web.qnt` first. Keep all existing state, inputs, choices,
bounds, runs and `safe` conjuncts. Extend Input/noInput with `mounted` and
`navigation` booleans default false. Add a separate root request branch
recording both facts and all existing request operands. Navigation represents
the canonical three-header tuple with absent Origin. Use both booleans,
GET/HEAD/POST, paths `/`, `/?x`, `/nope`, host offsets 0/1, absent token and
announced 0/1. Extend capOf with zero for those paths. In expected, wrong
port wins, then disallowed method, then excess size, then 200/console_html
iff exact GET root and both facts, otherwise 404/not_found. Preserve other
branches. Add GET root stream cases accumulated 0, incoming 0/1, recording
the real method, retaining every existing auth stream case. Strengthen safe
with both directions of the successful document condition for these requests
in serving phases. A send changes only status/code and recorded input.
Header parsing, surplus, CSP and delivery require separate native checks.

Add `consoleEntry_run` (init, up, bare root, navigation, query, unknown),
`consoleRefusal_run` (unmounted, wrong port, HEAD, POST, announced one,
stream one) and `consoleRestart_run` (stop, exit, rebind different port,
old Host refused, new navigation accepted). Extend `odin/localweb/replay/main.odin`
to decode facts, build real headers with adequate capacity and call production
admit, the same public selection and fallback reply, and append_fits with
the actual admitted cap. Compare every state field at init and every row.
Never infer success from expected code. Extend `odin/localweb/check.py` RUNS,
counted tests and first-divergence mutants additively. Removing the navigation
guard must fail consoleEntry row 3 (404 vs 200), dropping the document must
fail row 4 (200 vs 404). Preserve omission controls, existing mutants,
bootstrap traces, seed 12345 and 1000 × 30 simulation.

Before client work add a separate finite `odin/localweb/browser.qnt` for the
view invariant. Model cold, loading, ready, selected, blocked and interrupted,
two profiles, two host identities, two selections, current/obsolete request
and empty/present detail. Record init and every event with its inputs.
Exercise connect, bootstrap, select, complete, refresh, switch, deny, revoke,
disconnect, restore and late success/failure. Invalidate outstanding tickets
on every change without cycling an obsolete ticket back to current. Assert
detail implies matching active binding and selection, blocked implies empty
and no dispatch, stale completions cannot publish and no mutation is issued.
Replay the same ITF inputs through the shipped pure script reducer in an
isolated browser harness under `tests/local_web/`, comparing every observable
after every row. Kill a dropped ticket comparison and a retained revoked
detail. Keep the Odin route replay separate. No new exact arithmetic algorithm
is proposed. Retain Admission.lean size_admit_iff and append_fits_iff, all
Bootstrap, Graphql and webreads bounds, vectors and proofs. Any changed exact
algorithm needs its theorem first.

## Independent work and acceptance

1. After review, the coordinator can prepare the two models independently.
   In parallel with design work, specify isolated fixtures, old JSON controls,
   parity comparisons and malformed browser inputs without changing authority.
   Simulate and verify each model and run required proofs before dependent
   implementation. Keep all existing negative obligations. Route and staged
   transport can then use a private test document while the client is built
   separately against the existing API. Only the integrated shipped document
   counts for acceptance. No new tooling beyond the named localweb gate,
   replay and test harness is implied.
2. In a private HOME with synthetic inputs, exercise default, configured,
   read-only and writable settings launches. Feed the actual open result to a
   recording opener and then an isolated headless browser with no external
   network. Verify final URL, actual DOM and network sequence, CSP hashes,
   keyboard selection, refresh and completed requests, even after relocating
   the installed CLI without source files. Check empty, unavailable and
   nonempty data with explicit private source, store/scope and assigned
   committed run. Select two instances with overlapping workflow IDs. Verify
   cross-owner refusal, removal, row drift, host restart and late replies.
3. On a stable private fixture compare the operation table and rendered fields
   with direct REST, local instance list/show, source summary and committed
   receipt. Separately mount `--graphql-public --graphql-console` with the
   required disjoint grants. Through the existing authorized test client
   compare `consoleInstances`, `consoleInstance` and `opsOverview` on shared
   IDs, profile, workflow, masks and applicable counts. Compare only common
   semantics. GraphQL can enumerate rows and reread stores, REST freezes
   grants and overview can refuse. Check null vs missing and GraphQL errors
   even on HTTP 200. Exercise denied writes with valid framing, stale writer
   generation, wrong session, read scope and revoked authority at their real
   gates. Inspect durable state and dispatch counts. A port collision must
   preserve the first owner and working local controls.
4. Keep all old unknown-route tests unchanged. Add navigation with wrong
   peer, Host, port, Origin, duplicate headers, mixed aliases, malformed
   bearer, iframe/fetch metadata, path traversal, query, reserved routes,
   fixed/chunked excess, ambiguous lengths, truncation, pipelining and timeout.
   Test exact frame capacity and one byte short, allocation failure, short
   send, stalled reader, shutdown and a healthy next request. Assert no
   domain calls for document dispatch. Check malformed bootstrap and read
   envelopes, token rotation, unsafe integer boundaries, injection strings,
   wrong identities, redirection, cancellation and reversed response order.
   Scan rendered DOM, storage, history, diagnostics and evidence for canaries.
   Keep secrets out of captured traces. Verify cache and descriptor cleanup.
5. Coordinator owns scoped checks, affected importers, safety, package
   boundaries, current replay, independent review and final integration.
   Keep complete logs, final exits and evidence keys per AGENTS.md. No checks
   ran for this design. Authenticated browser role and revocation enforcement,
   real subscription recovery, installed parity and independent bundle evidence
   remain open. Neither fixture-only denial nor a working local page waives them.
