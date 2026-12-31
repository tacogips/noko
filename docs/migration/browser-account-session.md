# Browser accounts on the installed loopback server

## Invariant and first acceptance decision

A protected operation can start, commit or disclose bytes only while the elected
host, current passkey session, enabled user ID, live credential, explicit profile
and scope, role, operation and exact resource all agree. A selected result must
also match the current request, binding and revision. Losing any condition
retires pending work. No permission follows from navigation, an invitation,
successful enrollment, a display name, a cookie alone or an empty selection.
A refusal yields no protected data and starts no instance effect. Authentication
itself has its own durable transitions. A lost reply cannot undo a commit.

First deliver one **installed reader** journey. From a synthetic invitation,
register, sign out, sign in, discover an allowed instance without knowing its
ID, select it and read its masked environment. Refuse another instance, a
write and the same read after CLI revocation through that running server.
A signed-in user without a profile grant sees no profile or inventory. The
existing local client stays usable independently. Require this entire result
before claiming the first increment. A session helper, an HTML response or a
fixture calling a reducer directly cannot close it.

Design baseline is c4782643614557ac7b40af157486fecdff29ac01 and
`.riela/incoming/gap-integrated-browser-native.json`. At a5e62e1a,
`src/commands/security.rs` prints the invitation fragment and implements users,
revoke-user and revoke-key. `crates/services/noko-server/src/passkey_http.rs`
owns the account endpoints and cookie, and `passkeys/storage.rs` owns
origin-bound records. Preserve these contracts and the device routes. No
automatic conversion of historical serialized Rust key objects into the
native v2 key schema is justified. Refuse incompatible stores intact.
`testdata/audit/traceability/web-desktop.toml:594–601` excluded server/open
as deferred. [Browser commitments](surfaces.md#browser) and
[installed journeys](deferred.md) add authenticated operation and reconnect.
They establish no historic browser role format, global grant, remote transport
or requirement to reproduce another frontend. Keep remote deployment, saved
service selection, desktop enrollment and distribution acceptance separate.

## What already ships

* `cmd/noko/main.odin` dispatches top-level `serve` to `webcli.process_main`.
  Ordinary `run_host` supplies `browser_document()` to `webhost.serve`. Bare
  defaults are profile default, IPv4 loopback and 8787, with zero requesting
  an ephemeral port. `--auth-root` and `--auth-origin` opt into accounts
  together. They neither elect a browser role nor check equality with the
  actual bound port. `--profile-dir` supplies desired configuration.
  Status, health, overview and graphql probes, the separate quota descriptor
  launch, `serve client`, `work serve` and `workflow serve` remain separate.
  Quota's process-read mount excludes the browser and resource grants.
  `serviceclient.collect_passkey`, `account_exchange` and `decode_issued`
  are native enrollment internals. That client can pin processes, send a
  numeric Host with a separately supplied Origin and inspect Set-Cookie.
  A page cannot use those facilities. Never expose the saved credentials.
* `localweb.select_document` refines admitted Not_Found only for numeric
  bound Host, literal GET /, absent or matching numeric Origin, navigate,
  document and Site none or same-origin. Preserve the whole matrix, including
  bare GET and HEAD 404, queries, escaped paths, missing or duplicate metadata,
  iframe, bad Host, excess body and reserved routes. Keep
  `websettings.render_server_open` a projection under its existing writable
  settings gate. No opener, redirect, ticket or change to numeric readiness.
* `webcli/browser.src.html` uses `reduce`, `begin`, `run`, `current`, `get`,
  `bootstrap`, `decode`, `validate` and `publish`. It omits credentials,
  brackets reads with bootstrap and requires a known instance ID.
  `reported_mounts` advertises support. The bootstrap CSRF value is observable.
  `webhost.select_operation` starts with profile_ok true when absent.
  `webreads.recognize/gate/need/answer/encode` and `console_answer` use
  launch grants. `console_load` needs a source to set instances, even with
  a store. `load_runs` checks assigned journals around a list and freezes
  receipts. Environment can read a live row independently of run assignment.
  Filtering the UI or authorizing only the list would leave direct reads.
  Overview supports confirmed empty or unavailable, never infer zero from 503.
* Keep ordinary mounts unchanged including their authority independent of
  account revocation. `select_write` uses `localweb.admit_write`, explicit
  writer and `dispatch_write` publication check. `localweb.graphql_admit`
  requires its separate bearer, grants, scope and budgets. Never convert a
  session into that bearer, send it to a page, forward arbitrary documents,
  or use GraphQL as browser discovery. No PATH lookup, proxy, desktop, new
  listener or alternate parser.

## A. Isolate the launch and origin

Proposed exact leading form, with symbolic operands only, after `noko serve`:

```text
--account-console --port P --auth-root A --auth-origin http://localhost:P
  [--profile F --account-store S --account-scope user|project
   --account-reader USER_UUID INSTANCE [--account-reader USER_UUID INSTANCE]...]
```

Make a dedicated whole-tail parser after existing quota, client and cursor
reservations, before ordinary host setup. Help alone is effect-free. Reject
duplicates except distinct reader pairs, attached or unknown options, partial
groups, aliases, wildcard selectors, mixed modes, existing store, console,
editor, GraphQL and configuration switches. Apply `quota_environment_clear`
to refuse implicit writer, worker, settings and device inputs before opening
anything. Repeat incompatible-mount checks inside `serve`, including
process_read. Usage errors exit 2, unsafe roots, failed election or bind exit
1 without readiness. Absent new mode leaves all defaults unchanged.

The bracket is all or nothing. Without it, allow enrollment and login only,
no store, profile discovery, overview, worker, writer or data grant. The host
may use its internal default for control bookkeeping only. With it, require
one explicit valid profile, one scope and 1–16 unique pairs, each a nonzero
canonical `authusers.parse_id` / `format_id` round trip from `auth users
--output json` and an `instances.public_id` passing `webreads.id_ok`.
Resolve the UUID to an enabled user in A, never by name or first user.
Each pair grants discovery and masked environment for exactly that row.
Validate and freeze store root device/inode, row identity, binding and
revision at launch. Missing, removed or ambiguous rows fail launch.
Use private absolute no-link roots, checked ownership, ACLs and disjoint
ancestor chains (`webcli.walk/private_dir/disjoint_dirs`). Pin auth root,
session file and lock identities, validate credential replacements through
their owner. Refuse substitution. A grant change requires a new launch and
fresh login. CLI revocation is live. No policy written to credentials.json.

Pass a distinct optional final account mount to `webhost.serve`. Keep its
store, read grants and document separate from Host.store, Host.grant,
Host.writes and Host.browser. In this mode route only the public health
check, admitted numeric public document, dedicated localhost document,
account lifecycle and explicitly listed account API. Deny other data routes
before their handlers on **both** Host spellings, including overview,
bootstrap, anonymous console GETs, all original writes and GraphQL. Keep
normal admission errors and reserved paths. No ordinary grant co-mounted,
even through a direct host caller. Numeric entry in this mode can load the
unchanged public page but its Connect cannot access account data. A second
ordinary launch with independently granted access remains a separate trust
decision. Never describe those resources as exclusively account protected.

`authcli.accounts_open` reads NOKO_WEB_ORIGIN and
`web_auth_root(HOME,XDG_CONFIG_HOME)` from noko/config.toml
(`paths.web_auth_root`, default HOME/.noko/web-auth). The issuer and server
must use the same private root and canonical origin. `authusers.parse_origin`
normalizes DNS case and default ports and accepts HTTP localhost or HTTPS
DNS, excluding numeric loopback. `localweb.auth_admit` accepts either bound
Host spelling and checks configured Origin on POST. That combination cannot
turn numeric navigation into an authenticated browser. Require canonical
decimal P in 1…65535 excluding 80, no zero or leading zeros, literal lowercase
HTTP localhost with that explicit port, exact `weblocal.origin_of`, actual
IPv4 loopback bind and matching port before publication. No HTTPS termination
here. No rewriting, hosts-file trick, proxy headers or relaxation of RP ID.
If localhost cannot reach that listener, refuse. Existing general auth options
retain their old behavior outside this mode.

Require independent operator confirmation of the installed foreground owner
and configured origin before opening the invitation in an isolated browser
profile. A trusted offline harness owns the exact executable, process lifetime,
listener and browser network allowlist, including blocking other localhost
ports, redirects, extensions and external traffic. HTTP cannot authenticate
a replacement process. Cookies and localhost RP IDs are not port-isolated.
Neither a printed URL nor synthetic headers establish that trust. Do not
promise arbitrary local multi-tenant or remote use. Without trusted local
custody, refuse deployment. Never navigate to a replacement automatically.

`control_open` takes serve-control/F/control.lock and binds control.sock.
Its failure is currently fatal for store, workers or settings, not every
auth-only host. Require it even without grants in this mode. Keep private
control independent and do not grant it the account store. `files_darwin.odin`
locks serve-web.lock only around publication or removal. The HOME-wide
serve-web.json can be replaced across profiles. Require an absent record
under that lock for this new launch, refuse ambiguous leftover state, never
unlink a competitor. Preserve existing launches' replacement semantics.
Require `control_authority`, `publication_live`, pinned directory and socket
identity and fresh host incarnation. Latch loss permanently, retire sessions
and stop account service. Drain before releasing ownership. Preserve
`control_close`, exact-record `unpublish` and bound-port cleanup order.
Port or lock conflicts leave the first owner and local controls usable.
No attach or automatic stale-socket recovery is claimed.

## B. Complete the browser ceremony

Add a second CLI-owned immutable document using literal #load, selected only
in A for literal localhost:P and absent or matching localhost Origin, with
the same zero-body, raw path, fetch metadata, framing and refusal rules as
numeric navigation. Use a distinct pure selector after `localweb.admit`.
Never widen `select_document`. Address-bar paste or same-origin reload only.
Cross-site links remain refused. The fragment never reaches HTTP.

The packed local browser.html is 14,840 bytes. `browser_document` asserts
15,360 and `webhost.encode_browser` reserves 1,024 of 16,384 for headers.
Leave those bytes, CSP, receipt, reducer and gates alone. Use the same caps
per new document, exact inline SHA-256 script and style hashes, self-only
connect, no other resources, frames, forms, referrers, storage or caching.
Keep the first page small. If later work cannot fit, require another reviewed
asset design before adding it. No larger cap or runtime build. Track source,
packed bytes and receipt together per [packaging](browser-console-packaging.md).
No webcli or asset dependency from the app or webhost.

1. On initial execution capture the fragment once, immediately call
   `history.replaceState(null,"","/")` even for invalid input, verify removal
   before any request and abort on failure. Accept only empty or exactly
   `#invitation=` plus canonical unpadded base64url of 32 bytes
   (`valid_digest`, 43 characters, zero spare bits). No decoding aliases.
   Hold only until explicit Register, then drop references. No telemetry,
   persistence, echo, history state, clipboard or hidden form. Script cannot
   erase prior browser history, immutable strings or an untrusted initial
   navigation. Use disposable offline profiles and synthetic values only.
2. Reuse `admit_head → auth_admit → admit_auth → auth_reply → auth_handle`
   with an additional mode-specific precondition for exact localhost Host,
   same-origin fetch, literal paths, no Authorization, aliases, duplicate or
   malformed session cookies or device routes. Preserve GET
   `/api/v1/auth/status` (Origin can be absent, reject mismatch), and JSON
   POST under that prefix with exactly matching Origin. No fabricated Origin
   or Cookie header. Existing auth POSTs have no launch CSRF requirement.
   Keep strict 64 KiB request cap, rate, capacity and framing. Validate
   complete auth replies with a separate 128 KiB client limit, including the
   two exclusion lists. Never use the HTML cap as the options envelope.
3. POST `register/options` with only invitation, or `login/options` with
   `{}`. Validate ceremonyID, publicKey, RP localhost, challenge, timeout
   and required verification. Decode challenge, registration user.id
   (16 raw UUID bytes) and credential descriptor IDs to buffers. The outer
   excludeCredentials is an ID list, the inner list contains descriptors.
   Verify agreement. Require resident registration, attestation none,
   ES256 or Ed25519 as offered, discoverable login with empty allowCredentials.
   Use `navigator.credentials.create({publicKey,signal})` or
   `navigator.credentials.get({publicKey,signal})` in a secure top-level
   context on explicit intent. Refuse unsupported APIs or cancellation.
4. POST matching `register/finish` or `login/finish` with only ceremonyID
   and credential containing type public-key, id, rawId and response.
   Canonical base64url of rawId must equal id (1…1023 bytes). Encode original
   clientDataJSON bytes and attestationObject for create, or clientDataJSON,
   authenticatorData, signature and required non-null userHandle for get.
   Preserve signed bytes. Do not pass an opaque browser object or accept
   absent handles. `webauth.verify_registration/verify_assertion` remain
   authoritative for type, challenge, exact origin, cross-origin constraints,
   RP hash, flags, key, signature, handle, backup eligibility and counter.
5. `authlocal.invite` commits the user and a digest of token text for 900 s.
   Multiple options can exist. `take_ceremony` consumes one pending ID
   (300 s), and `enroll_credential` checks live invitation, same enabled
   UUID, unique credential and 32-key limit under store.lock and consumes
   that invitation with the key. Login uses `find_active_credential` and
   `commit_sign_count`. Retain both-zero or strictly increasing counters.
   Refresh time under lock before admission in the new path, including after
   waits. Do not resurrect expired work. Enrollment or counter commit precedes
   SQLite session insertion. If insertion, staging or delivery fails, report
   uncertain enrollment and offer explicit login, never repeat finish.
6. Finish returns user and the existing host-only noko_session cookie
   (HttpOnly, Strict, Path=/, Max-Age 28800, Secure only for HTTPS).
   POST logout with `{}` deletes the hashed session and clears the cookie.
   GET status is advisory. No script reads Set-Cookie. Use same-origin
   credentials, redirect error, no-store and no-referrer. On explicit logout
   invalidate local intent immediately, fence pending sends, and report
   unconfirmed server logout on loss. Cold reload requires fresh login.
   A late finish can still commit or set a cookie after browser cancellation.
   Discard its successor and never adopt that session through status. Treat
   a concurrent tab changing the cookie as a binding failure.

## C. Bind, discover and disclose

`webauth/local.Service` has one serving-thread owner. `status` returns a
name and can validate device sessions. `sql_session` reads user_id and
cred_id by token hash with expires_at greater than now. There is no role,
profile or launch in that row. Add a narrowly scoped passkey subject visit
in that package. Resolve the exact cookie using `extract_session_cookie` plus
canonical digest validation, reject device_subject, missing or expired rows,
and require `authusers/local` to confirm that exact enabled user and active
credential, including its pinned public key. Keep SQL, token hashing and
store.lock private. Never grant by calling status or accepting a client UUID.
Do not expose raw session or credential IDs in operation replies.

At successful finish in this mode only, bind the newly issued session hash
in a bounded host table (at most MAX_SESSIONS, no active eviction) to subject,
credential, incarnation and the frozen grant subset. Supply a fresh single-use
CSRF value in a checked response header `X-Noko-Next` using the existing
host token format and entropy source. Keep it in a fixed-size server slot
wiped on retirement. No value from bootstrap. No lookup or renewal from
status or cookie alone. Serialize protected requests. Require the current
value in X-Noko-CSRF, consume atomically at admission, reserve one pending
request and return an independent successor only on complete authorized
success. Bind it to the same slot, invalidate on interruption, expiry,
revocation, logout, host loss or failure. Never recycle a retired slot identity.
Stage the successor before sending, enable after the final successful send.
Lost delivery requires login. This additional check limits a leaked cross-port
cookie. It does not protect the old status endpoint or replace local custody.
No reusable script secret, bearer, device token or persistent browser state.

Use two new fixed same-origin JSON POSTs. Require canonical raw target,
localhost Host, exact Origin, same-origin fetch metadata, one session,
one current CSRF and no legacy headers. Use `localweb.admit` with a
request-local Gate.csrf from the live slot, never mutate host.csrf.
Require `write_admit` even on absence of browser headers. Before Continue
check authority and size. Apply strict fixed/chunked completion and surplus
checks with 1,024 request bytes, 15,872 response body and 16,384 frame,
including successor headers. No dispatch on incomplete input. Resource
authorization follows strict body decoding and precedes any domain read.

| New target | Input | Successful disclosure |
| --- | --- | --- |
| /api/v1/account/instances | Exactly {}, no profile selector | Only the signed-in subject's explicit profile, scope, reader role, public host incarnation, operation names and distinct byte-sorted allowed identities with decimal row revisions |
| /api/v1/account/environment | X-Noko-Profile required via admit_write, exact identity, incarnation and expected row revision in body | Matching selected row via the existing masked environment projection |

Fix the discovery keys to `profile, scope, role, incarnation, operations,
instances`. Use literal `reader`, operations `["instances","environment"]`
and a fresh public 32-hex incarnation independent of all secrets. Each row
has only `identity, instanceRevision`. Echo those two fields plus incarnation
in the detail request. Validate the returned identity, profile, decimal
instanceRevision and envelope revision 2. Every environmentVariables item
has only name, isSet true and masked `********`. A legitimate zero-length
variable list is a successful observation.

Discovery derives the sole profile from the authenticated grant before
reading anything. No grant means 403, never an implicit default. Enumerate
only allowed keys. For one image use a bounded names-only batch sibling of
`instances.project_pinned` under the same writer lock, with all rows checked
against the pinned root, profile, scope and birth binding. For detail use
`project_pinned` itself. Copy names through `envlive.names_add`, construct
only the selected `webreads.Observed` and use `answer/encode` with a private
authorized projection. No general store enumeration endpoint, raw rows,
values, paths or unassigned counts. Missing grant and guessed resources
give the same 403 before row access, invalid session 401, malformed 400,
changed authorized revision 409, excess 413 and unavailable 503. Preserve
existing auth errors including 410 and 429. Never truncate or silently omit
a stale authorized row. Generate advertised operations and the server check
from one closed policy table. A well-framed reader POST to an instance action
must refuse before writer dispatch, even if its intent and CSRF are valid.

**Publication boundary.** A check before `stage_reply` is insufficient.
`publish_reply` immediately calls `flush_reply`, and .Reply resumes later.
Add a protected branch covering initial and every resumed nonblocking send,
including EINTR and EAGAIN. Revalidate before reading, before state change
and before each send. Serialize with other owners in one order for the final
short critical section, using nonblocking acquisition or fail closed.

1. Hold the pinned instance writer lock during the applicable projection
   visit, compare the staged binding and revision. Never enter the store
   again from its visitor. For lifecycle responses omit instance access.
2. Through an authlocal locked visit serialize with user and key revocation.
   In weblocal reserve the session DB against concurrent logout for that
   check and send (bounded immediate transaction, no busy wait under other
   locks). Reread the row, credential and fresh clock. Keep no transaction
   across poll waits. Avoid nested lock acquisition in existing enrollment
   and login paths. Do not call the lock-free subject reader as a fence.
3. Under the publication lock recheck the exact record, control authority,
   root identities, ticket, deadline and stop flag before one nonblocking
   syscall. Release in reverse order. Gate successful auth responses too,
   using the relevant subject or ceremony facts, including invitation
   liveness for registration options. An anonymous challenge discloses no
   grant. Check allocation, framing and every write before publication.
   On pre-send loss return a fixed refusal without staged data or cookie.
   After a partial send close without a second response. A revoke winning
   before first send means zero protected bytes. Earlier accepted bytes
   cannot be recalled. No further bytes after revocation wins, and no partial
   frame can populate the view. Test both orderings with explicit barriers.

Use the existing 32 KiB head, 100 headers, 128 slots, 15 s read and 5 s
send limits. Preserve smaller caps. The connection owns copied operands,
ticket and staged frame through completion. Wipe cookie, ceremony, body,
CSRF and frame buffers on every exit. No borrowed headers, visitor pointers
or temporary strings survive their call. Check allocation and partial append,
release once with original allocator and size, propagate close failures.
No new worker needed. Retain cancellation, wake, join and drain before free
for existing jobs.

Client operations start with a new ticket and AbortController. Check identity
after every await including errors, body chunks and finally. Validate status,
URL, media, full bounded UTF-8, duplicate-free exact schemas, masks, order,
IDs, positive canonical decimal u64 where required and lossless revisions.
Render fixed labels and textContent only. Clear dependent data before switch,
on pagehide, restore, disconnect, timeout, conflict or any refusal. Drop
pending tokens and require fresh login on binding loss. Never retry an effect.
Revocation is observed at the next request, no claim of retroactively clearing
offline pixels. A reply from a retired request cannot repopulate them.

## Independent increments after the installed reader

**D. Execution reads.** Add separate account source and run assignments by
UUID, profile, instance, workflow and positive run number, preserving the
16 source and 16 run limits, disjoint roots, source compilation, before/after
receipt comparison and current row pins. Reuse `console_load` on a private
configuration and filter into a per-subject grant *before* lookup or encoding.
Never enable the ordinary routes. Add typed account POSTs for sources,
definition, executions, scoped detail and global detail mirroring
`webcli/browser.src.html` reads under /api/v1/workflows/sources,
 /api/v1/instances/{identity}/executions and /api/v1/executions/{sessionId}.
Bind global lookups to the same allowed owner. Compare both details, definition
and environment with the local fixture and a separately launched and authorized
`--graphql-public --graphql-console` client using consoleInstances,
consoleInstance and opsOverview. Compare only shared semantics and check
GraphQL errors even on 200. Keep launch receipts frozen and label drift.
Never derive action generation or a resumable cursor from these summaries.

**E. Authenticated effects.** Separate review and opt-in for one explicit
writer UUID, target, compute definition, private runs root and allowed verbs.
No inherited NOKO_WEB_INSTANCE_WRITES. First support admission of an existing
matching row, start then one confirmed run. `webcli.writer_open` starts with
no entries. `create` can persist a missing row, so add an existing-only
binding under the pinned row lock, never synthesize create on a read.
Expose a protected snapshot of actual `Entry.target` phase, generation,
plan and session after reap. Require exact current snapshot, profile,
operation, explicit confirmation and single-use request identity. Map only
the reviewed subset through `webactions.match_path/parse/decide/commit`,
`webcli.operate/launch` and the same publication fence at the actual effect.
Do not hold locks across worker execution or re-enter project under lock.
Split staging from final admission. Keep cancel by exact session, idle reload,
stop and create disabled until individually reviewed. Preserve every ordinary
route. A reader, stale generation, switched binding or lost owner dispatches zero.

Require a durable private intent and receipt ledger before enabling Run.
Reserve the exact principal, request ID, profile, row, plan, generation and
chosen run ID before launch. Exact duplicates read the one result after
reauthorization, changed payload conflicts. Never replay an unresolved
reservation. Reconcile against the pinned committed run identity after crash
or response loss. Missing proof stays unknown. Acceptance, cancellation and
terminal completion are distinct. Test one receipt, duplicate, lost response,
restart and revoke before versus after commit. This requires its own durability
design and review, beyond the current volatile writer.

**F. Subscription recovery.** Independent of effects, depends on D. Use
bounded sequential account event pages while Follow is active, one request
at a time with cancellation and finite idle budget. Use a new webcli callback
over `runstore.committed` with `Observer` and the pinned assigned journal.
Revision 1 is the header with nil record. Copy only approved redacted event
fields, never raw payloads. Publish only after the enclosing read succeeds.
No store owner cursor leaves the process. Bind the public checkpoint to
subject, grant and host epoch, selection, run identity, revision and verified
prefix digest. Start with an authoritative live snapshot and its high-water
mark from the same read. Serve up to 16 contiguous successors within the
response budget. Verify the anchor and page before advancing. Exact duplicates
are inert, conflicting duplicates, holes, rollback, unknown prefix, exhaustion
or changed binding invalidate the page and require a fresh snapshot. Never
skip ahead. An empty current page is distinct from unavailable. On disconnect
clear visible state, retain only an in-memory checkpoint for explicit resume.
After login reauthorize the entire binding before accepting that checkpoint.
Changed account, epoch, reload or unverifiable continuity starts cold.
Test dropped and duplicated events, terminal race, restart and revoke mid-page.
Refresh alone is insufficient.

## Source manifests and verification ledger

All paths below are proposed relative to odin unless prefixed by tests/ or
scripts/. Each row is separately reviewable. A–C form one delivery gate.
Keep A unmounted until B and C are ready. D, E and F remain open.

| Slice | Production boundary | New Quint invariant and required negative witnesses |
| --- | --- | --- |
| A | webcli/account_darwin.odin and process_main in webcli/webcli_darwin.odin, localweb/account.odin, webhost/account_darwin.odin, serve_darwin.odin and files_darwin.odin | Only the explicit, elected, bound mode can select the localhost document or account path. Refute accepting numeric alias, mixed grant, stale publication or restored lost owner. |
| B | webcli/account.src.html, account.html, account_asset_darwin.odin, webhost/auth_darwin.odin and webauth/local/service_darwin.odin | One ceremony and invitation commit at most once. Only current finish establishes a binding. Refute double redemption, exact-expiry acceptance, late success after cancellation and cookie-only reentry. |
| C | webauth/local/subject_darwin.odin, authusers/local/passkey_darwin.odin, instances/project_darwin.odin, webhost/account_reads_darwin.odin and protected send path in serve_darwin.odin, account client | Every disclosed row belongs to the exact live grant. Refute cross-profile same ID, device subject, spent CSRF, revoked key between stage and flush, stale ticket and anonymous fallback. |
| D | webcli/console_darwin.odin, webhost/console_darwin.odin and account read adapter | Every returned source and receipt belongs to the selected grant and pin. Refute global-detail escape and switched owner. |
| E | webcli/writes_darwin.odin and separate account receipt owner, webhost/account_actions_darwin.odin | At most one dispatch per durable intent and no unauthorized commit. Refute skipped generation, reader dispatch, crash retry and mistaken completion. |
| F | webcli/account_events_darwin.odin and webhost/account_events_darwin.odin | Applied history is an authorized contiguous prefix. Refute gap advance, duplicate application and reuse across epochs. |

Keep pure transitions beside localweb, webauth, webreads and webactions as
applicable. No new sibling import in localweb or transport dependency in
pure packages. Keep runstore in webcli. Use separate small finite models
for ownership, ceremony binding, disclosure, client view, effects and history.
Use two subjects, profiles sharing an ID, keys, epochs, selections and current
versus retired tickets, and explicit missing, boundary, overflow and failure
states as relevant. Record init, operation and all inputs, including transition
order at stage, first send, continuation, loss and commit. Include successful
and refused directed witnesses. Avoid cyclic ticket reuse. In the client
model require rendered data to imply an active matching ticket and validated
complete frame. Kill omitted ticket comparison and retained revoked detail.

Use `localweb/account.qnt` and `localweb/account_view.qnt` for launch and
client, `webauth/account_binding.qnt` for issue, spend and loss, and
`webreads/account.qnt` for disclosure. Extend coverage additively for D.
Reserve `webactions/account.qnt` for E and `webreads/account_events.qnt`
for F. Keep browser replay separate from the Odin consumers. For each
slice record a source manifest of reviewed paths and hashes, test names,
entry points, imports, fixtures and expected dispatches. The evidence
ledger links each obligation to its reviewed commit, manifest digest,
positive witness, required violation, replay, mutation and installed result.
Missing entries remain open. No bearer, invitation or raw header in either.

Before implementation specify and prove the following mathematical contracts
beside the owning package. Preserve existing Admission, Bootstrap, Graphql,
AccountAuth, credential, webreads and action proofs and all bounds.

* For a successful discovery over grant set G, subject u and scope p,
  membership in the result holds iff
  the exact enabled reader tuple belongs to G and its pin matches. Prove
  uniqueness, ordering, no enlargement by filtering and effect denial for
  readers. A failed projection publishes no prefix.
* For natural sizes with machine maximum M, append succeeds iff used ≤ cap ≤ M
  and requested ≤ cap − used. Prove checked row sizing, header and body fit,
  base64url length and exact expiry before any new arithmetic. Prove fresh
  ticket consumption excludes a second admission. Reuse unchanged lemmas.
* Before E prove generation successor fits iff generation < M and reservation
  uniqueness survives recovery. Before F prove page concatenation preserves
  the verified prefix, duplicate folding is idempotent and advancing by n
  requires n ≤ M − revision. Keep storage, cryptography, clocks, browser and
  socket assumptions explicit outside these proofs.

Coordinator owns simulation then invariant verification, required refutations
and Lean proofs before dependent code, following AGENTS.md. Add only scoped
replay entries in raven.json, a new tests/browser_account/ gate with exact
test, witness, mutation and asset manifests, and an additive mise.toml task
and test dependency after review. scripts/browser/pack.cjs hardcodes the
local inputs and outputs. Leave it byte-identical. Use a separately reviewed
scripts/browser/pack-account.cjs with its own receipt, same pinned manifest,
lock, prepared module inventory and fail-closed recipe checks.
Keep original tests/local_web/browser_asset.py,
browser_replay.py, odin/localweb/check.py inventories, auth, serviceclient,
native completion, read, action, GraphQL, packaging and induction controls.
Prefer external consumer tests. If private coverage needs a counted addition,
review every affected exact list together. No silent count or fixture updates.
Check literal loaded files in the CLI build input manifest and installed binary.
Preserve scripts/migration/audit_ledger.py cursor-serve and cursor-entry,
client and main witnesses and tests. Compare actual spans before and after.
In this checkout the cited 703–711 span ends before the client branch
at 715–718. Record that discrepancy before editing. Keep new routing after
the existing client branch and reject --before-snapshot in the new grammar.
Any necessary evidence relocation or
docs/migration/noko-p3-ledger-discrepancies.md input digest change needs
independent reconciliation. Never regenerate findings or close historical
rows from these tests.

Replay typed inputs through production transitions and the packed client
reducer, comparing every observable from init, separately from model verdicts.
Each mutation must compile and diverge at its intended first witness. Retain
seeds, minimized regression traces, current consumer hashes, model imports,
options, tools, Raven revision, engine, bounds, state counts, final exit and
complete log path. Reuse only intact identical evidence. Keep the reported
180 s web.safe timeout as no verdict. No repeated identical timeout or waived
gate. Keep the two-job limit, native-first rules and coordinator-owned
formal.py routing.

For acceptance relocate the installed CLI without sources or PATH helpers,
use private isolated HOME and XDG, a pinned offline headless browser and
synthetic authenticators only. Exercise real CLI issuance, registered and
returning users, exact browser requests, DOM, masks, durable CLI revocation
by key and by user, active second key, replay, wrong origin, denied write
and zero dispatch counters. Repeat with two isolated profiles sharing an ID,
no grant, stale row, delayed selection, cookie swap, expired session, owner
replacement, stalled sends and healthy next connection. Check credential
and session publication cuts, malformed and oversized frames, exact cap and
one over, allocation failures, cleanup and absence of canaries in diagnostics,
history, storage, artifacts and captured evidence. Record fixture identity,
installed CLI and asset digests, observation and resulting durable state.

Independent review, scoped native checks and importer tests, safety, package
boundaries, check modes, default and release web gates, ledger, formal work,
current replays, installed acceptance and final integration remain open.
Run the full suite once at final integration. This design executed no checks.
