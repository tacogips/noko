# GraphQL on the local web host

First design on `8560d038`. Implementation waits for Neon approval.

## Observable contract

At `a5e62e1a`, `src/commands/services/serve.rs` separates host, help and
one-shot probes. `src/composition/serve/http.rs` reads private discovery
and posts `{ __typename }` with the probe bearer. In
`crates/services/noko-server/src`, `application.rs` grants that bearer
loopback read access. `tests.rs` checks POST, the 5 MiB outer limit,
JSON, Origin, CSRF and duplicate aliases. The integration tests
`cli_serve.rs` and `cli_serve_graphql_views.rs` check missing credentials,
remote discovery, instance and session reads against CLI data and
separately authorized execution.

Keep `noko serve` as the sole listener. Accept exactly `noko serve graphql`
as a client. Show offline help for either trailing help flag. Extra
operands and mixed host options exit 2 before IO. Help exits 0. The
probe never starts a server, reads SQLite directly or updates discovery.

The pinned engine rejects `__typename` in `graphql/tests/cases_test.odin`.
Use one supported query on every launch

```graphql
{ webProbe { port instanceStore instances { identity revision } } }
```

Resolve the actual bound port as Int and the presence of the existing
store grant as Boolean. Without a grant return null for instances and
perform no store read. With `--store ROOT --scope user|project` use the
served profile and one production instance List limited to the first
row in service order. Return a list of zero or one item. An unavailable
store fails the query. Never turn failure into an empty list. This
bounded sample makes the real CLI exercise persisted state. It exposes
one public identity and decimal revision to the local operator.

Also mount the typed read roots `workflowInstance(identity)` and
`workflowInstances(workflow, after, limit)` only with that grant.
Keep the [instance contract](noko-instances-graphql.md) for selection,
validation, projection and failures. Use Hako SQLite only. No implicit
store, request-selected paths, scope changes or write authority.

## Admission and ownership

* Keep the existing odin-graphql `transport.listen` on IPv4 loopback,
  the web poll loop and one request per connection. After `parse_head`
  and `localweb.admit` refine the reserved POST only for raw `/graphql`.
  Reject queries in the URL, escaped aliases and surplus bytes. Keep
  method, peer, bound Host, duplicate and browser gates in order.
  Require JSON even without browser headers. Any browser markers require
  matching Origin and live CSRF. Any supplied profile must match.
  Require exactly one Authorization bearer equal by full comparison to
  this launch's random probe token. Missing or wrong credentials give
  401. CSRF alone never grants access.
* Before Continue or allocation check head authority and the smaller
  of the route and instance engine body limits. Apply that cap to every
  fixed or chunked fragment with overflow-safe remaining capacity.
  Reject malformed framing, timeout, disconnect and incomplete bodies.
  Recheck `publication_live` against the original private record before
  dispatch. Refuse replacement or loss. Keep 400, 405, 413 and 415
  transport refusals distinct from GraphQL errors with no success data.
* Keep pure decisions in localweb. Use a typed synchronous callback
  installed once at Darwin command initialization and passed through
  webcli to webhost. A missing adapter fails closed. Keep main unchanged
  and retain the package guards against importing cmd, flowapi or runhost
  into webhost. Use webgraphql for shared wire types and probe validation.
  Never hand an already consumed socket to a second HTTP reader.
* Compose one read schema in `web_graphql_darwin.odin`. Reuse the
  Instance_Server query definitions, `instance_execute_native` and
  `instance_resolve` with a fresh admitted runtime session per request.
  Extend query storage for webProbe, omit mutations and authorize only
  the exact principal and mounted query roots. Drive session admission,
  dispatch and settlement through production transitions. Use
  `gql.mount` and `gql.execute_single_json` with `instance_limits()`,
  one root and the existing no-read sizing pass before actual resolution.
  No string matching on documents or canned results. Never publish
  sizing output. Count at most one domain call across both passes.
* Borrow the launch tuple through serve and schema storage through
  execution. Copy selected values into the response arena before
  releasing results. Stage bounded owned JSON with exact length,
  no-store, hardening and resumable sends. Destroy responses and wipe
  secret, head, body and output buffers on every exit. Preserve deadlines,
  shutdown, record ownership, recording and all other route decisions.

## Probe success

Extend the shared flat record scanner without changing GET probes.
Read one private `.noko/serve-web.json` snapshot within 16 KiB. Require
literal IPv4 loopback, a nonzero u16 port and one unescaped 64-character
lowercase hex probe token. Reject unsafe permissions, links, duplicates,
wildcards, names and remote addresses before dialing. Ignore PID for
signalling. Send one direct JSON POST to that numeric socket with exact
Host and bearer. No DNS, proxy, redirect, retry or endpoint override.
Keep GET probes token-free. Discovery is trusted local state. A bearer
alone cannot authenticate a replacement process on a reused port.

Bound connection and exchange time to five seconds and response bytes
to 1 MiB. Require complete unambiguous HTTP 200 JSON, valid UTF-8, one
exact data envelope, matching port, consistent grant and list shape,
valid public identity and canonical revision. Reject duplicate keys,
trailing data, errors even with data, wrong endpoints and reflected
tokens. Print the validated body plus LF and exit 0. Otherwise exit 1
with empty stdout and a bounded diagnostic free of response or secret.

## Evidence required

1. Prove in Lean that every reachable dispatch has complete admitted
   input and current authority, every store call also has a grant and
   occurs at most once, every send targets validated loopback and every
   successful probe has a matching validated reply. Prove terminal
   refusal cannot recover in that attempt. No admits or added axioms.
   Parsing, OS identity, sockets and SQLite remain native obligations.
2. Model those transitions independently in a separate Quint model.
   Record init, operation and inputs. Replay deterministic ITF witnesses
   through the production Odin decision from an external consumer.
   Compare phase, refusal, send, dispatch, read count and success at
   every step. Cover both grants, cap equality and overflow, bad origin,
   stale token, replacement after admission, repeated dispatch, remote
   record and wrong reply. Require a compiled mutant allowing wrong
   bearer dispatch to diverge at that step. A build failure cannot pass.
   Keep generated evidence under .raven and minimize real regressions.
3. With isolated private synthetic fixtures create distinct rows through
   the real instance CLI. Start an owned serve child on port zero. Run
   a separate probe process and independent authenticated POSTs. Compare
   sample, list and detail with CLI reads before and after an update
   and restart. Check another profile is invisible, empty and absent
   grants differ, failed reads expose no data and a default host works.
   Assert zero reads on denial with a counting production adapter.
4. Exercise wrong verb, path, Host, origin, CSRF, profile, token,
   duplicate headers, media, framing, malformed JSON and documents,
   invalid variables, multiple roots, mutations and exhausted budgets.
   Check continued health, recording and successor-safe cleanup. Test
   missing state, unavailable listener and unsafe records with zero
   unauthorized sends. Use owned loopback responders for redirect,
   non-200, HTML, wrong port or shape, errors, truncation, oversize and
   timeout. Inspect actual requests and both output streams. Reap all
   children even on failure.
5. Add `verify:graphql-web-host` to `mise run test`. Preserve every
   existing dependency, guard, model, mutant and test count plus genuine
   additions. Run native and process cases checked and optimized with
   bad memory fatal. The verification node owns the scope and diff checks
   and this gate with `verify:web-bootstrap` and `verify:web-console-reads`.
   Require final exits and complete log paths. The coordinator owns
   integration. Neon reviews hardcoding, clarity, behavior, proof and
   test integrity and reports remaining gaps separately.

## Open compatibility and scope

The old unsupported assertion in `odin/webcli/webcli_test.odin` should
become an extra-argument refusal plus positive parse and help checks.
`tests/local_web/cli.py` also explicitly requires exit 2 for bare
`graphql` without state. It runs under `verify:web-bootstrap` and lies
outside the allowed edits. Request scope for that same minimal case
change and move bare graphql into the missing-state exit 1 cases.
Keep this gate open until resolved. Never filter or rewrite the runner.

Uncovered fields include `__typename`, `extensions.origin.serverName`,
`workflowSessions`, `workflowSession`, `sessionProgress`, `sessionHealth`,
`loopEvidence`, `loopSessions`, `loopWorkflowStats`, `loopEvidenceDiff`,
`executeWorkflow`, all instance mutations and every other root outside
the three listed above. Historical JSON scalar views, plugin and API key
principals, subscriptions and wildcard listeners remain outside this mount.
Keep existing standalone modes and `odin/localweb/bootstrap.qnt` intact.
