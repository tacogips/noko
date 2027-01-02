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

Release A independently as an installed launch and isolation check. B adds
account lifecycle only. C must deliver the entire **installed reader** journey. From a synthetic invitation,
register, sign out, sign in, discover an allowed instance without knowing its
ID, select it and read its masked environment. Refuse another instance, a
write and the same read after CLI revocation through that running server.
A signed-in user without a profile grant sees no profile or inventory. The
existing local client stays usable independently. Require this entire result
before claiming authenticated browser reads. A session helper, an HTML response or a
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

A's invariant is that readiness implies one elected loopback listener at the
exact configured origin and zero account or resource dispatches. Loss is
absorbing until process exit. A's positive result is a working installed
foreground server with numeric readiness, public GET /healthz and the
unchanged admitted numeric document. It refuses localhost navigation, auth,
account and every data route on either spelling before handler selection.
No new document, script, invite handling, session DB, grant, worker or
interactive step in A. Never open an invitation against A alone.

Use the existing serve entry. A and B accept only the first line below.
C alone enables the bracketed extension. Operands are symbolic.

```text
--account-console --port P --auth-root A --auth-origin http://localhost:P
  [--profile F --account-store S --account-scope user|project
   --account-reader USER_UUID INSTANCE [--account-reader USER_UUID INSTANCE]...]
```

In `webcli/webcli_darwin.odin` leave imports, Request, parse, the client
branch and every line through 718 intact. Between that branch and the call to parse,
route only a leading literal --account-console with !quota_requested(tail).
Reject client_before_snapshot(tail) with the existing usage error before
dispatch. Keep quota precedence and refusal of mixed forms. Put the entire
new parser, options and execution in webcli/account_darwin.odin. Help alone
is effect-free. Reject duplicates except distinct reader pairs, attached or unknown options, partial
groups, aliases, wildcard selectors, mixed modes, existing store, console,
editor, GraphQL and configuration switches. Apply `quota_environment_clear`
to refuse implicit writer, worker, settings and device inputs before opening
anything. Repeat incompatible-mount checks inside `serve`, including
process_read. Usage errors exit 2, unsafe roots, failed election or bind exit
1 without readiness. Absent new mode leaves all defaults unchanged.

In C the bracket is all or nothing. From B without it, allow lifecycle only,
no store, profile discovery, overview, instance worker, writer or data grant. The host
may use its internal default for control bookkeeping only. With it, require
one explicit valid profile, one scope and 1–16 unique pairs, each a nonzero
canonical `authusers.parse_id` / `format_id` round trip from `auth users
--output json` and an `instances.public_id` passing `webreads.id_ok`.
Resolve the UUID to an enabled user in the auth root through weblocal,
never by name or first user.
Each pair grants discovery and masked environment for exactly that row.
Validate and freeze store root device/inode, row identity, binding and
revision at launch. Missing, removed or ambiguous rows fail launch.

**Custody from A onward.** Require an existing absolute private auth root
even for A. Never call a create-root fallback. Use webcli.walk, private_dir
and disjoint_dirs plus descriptor checks. Walk without links, compare
device/inode along both chains to exclude equality and containment in either
direction among auth root, account store when present and HOME/.noko.
Common parents are fine. If HOME/.noko is initially absent, check the
intended path before setup and repeat against the created state directory
before readiness. The issuer's default under HOME/.noko therefore
requires explicit reconfiguration outside it for this mode only.
Require effective owner, directories 0700, regular single-link files 0600
and no extended ACL on both roots, credentials.json, store.lock and
sessions.db. On Darwin accept only acl_get_fd_np for the extended ACL
returning nil with fresh errno ENOENT. Free any returned ACL and reject
it or any other error. Check existing objects before use and newly created
files before publication. Never repair permissions or substitute a store.

A uses a read-only weblocal preflight over authlocal.open with canonical
origin and explicit root pin before and after load (load accepts absence).
Check existing private files without creating them. B's account-only open
may prepare missing lock and database under that verified root. Pin root
and lock in authlocal.Service, root and sessions.db in weblocal.Service,
including identity checks around SQLite open. Compare held identities with
fresh descriptor-relative name and path walks before use, after locking,
at commit and publication. Keep SQLite file handling with its owner to
avoid closing unrelated descriptors during transactions. C pins the store
through instances. Never treat atomic credential replacement as permission
to reuse a previous subject decision. Revalidate the current private image
through its owner. All authusers/local calls, including UUID resolution,
clock refresh and locked visits, stay behind webauth/local. Neither webcli
nor webhost imports authusers/local. Grant changes need relaunch and login.
CLI revocation stays live. No policy written to credentials.json.

Pass a distinct optional final account mount to `webhost.serve`. Keep its
store, read grants and document separate from Host.store, Host.grant,
Host.writes and Host.browser. Allow only A's public routes,
then add the localhost document and lifecycle in B and the two account
POSTs in C. Use a closed mode branch immediately after parse_head in
admit_head. Never fall through to the ordinary mount dispatcher.
Deny other data routes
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
HTTP localhost with that explicit port, exact weblocal preflight round trip
(also `weblocal.origin_of` from B), actual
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
identity and fresh host incarnation. Pin serve-control/F, control.lock,
socket, state directory,
publication lock and published file by device/inode. Supplement the current
record and socket comparisons with path-to-pin checks. Set Host.authority_lost
permanently on observed pin failure, failed publication_live or failed
control_authority, including on control paths. Check before readiness,
during service and before each protected operation and send. Stop accepting,
invalidate all tickets and slots and suppress queued replies even if the old
record returns. A busy try-lock alone refuses that attempt. Never infer loss
was detected during an unobserved interval. Drain before releasing ownership. Preserve
`control_close`, exact-record `unpublish` and bound-port cleanup order.
Port or lock conflicts leave the first owner and local controls usable.
No attach or automatic stale-socket recovery is claimed.

**A release gate.** Before A code, simulate and verify localweb/account.qnt
for parse, preflight, bind, elect, publish, route, replace, restore and stop.
Refute readiness on mismatch, mixed mounts, localhost document selection,
any protected dispatch and recovery after loss. Prove canonical decimal
port acceptance iff round-trip in 1…65535 except 80, including checked
accumulation, before parser changes. Replay through the real selector and
launch transitions. Require relocated installed positive health and numeric
navigation, rejection of every future route and bracket, unsafe roots,
port/control conflicts, stale record and replacement then restoration,
zero session DB creation and protected dispatch, clean shutdown and unchanged ordinary launch.
Run A's scoped gates below independently. No B/C asset, model, session
implementation or interaction is needed to demonstrate A.

## B. Complete the browser ceremony

Add a second CLI-owned immutable document using literal #load, selected only
from B for literal localhost:P and absent or matching localhost Origin, with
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
2. Before auth_admit in the isolated branch require literal lifecycle paths,
   loopback peer, exactly one Host localhost:P, no Authorization, X-Riela-*
   headers, device routes, queries or escaped aliases. For every lifecycle
   and account fetch set mode and credentials to `same-origin`, redirect
   `error`, cache `no-store` and referrerPolicy `no-referrer`. Require
   exactly one each Sec-Fetch-Site `same-origin`, Sec-Fetch-Mode
   `same-origin`, Sec-Fetch-Dest `empty`. Never synthesize browser headers.
   GET /api/v1/auth/status requires zero body (no chunking or surplus) and
   absent or one exact Origin. JSON POST under that prefix requires exactly
   one Origin equal to http://localhost:P. Preserve existing lifecycle POST
   rules without launch CSRF, strict 64 KiB cap, rate, capacity and framing.
   Reject even a null deviceID on login/options. Validate complete auth
   replies within a separate 128 KiB client limit including both exclusion
   lists. Never use the HTML cap as the options envelope.

   Add a pure account-mode Cookie parser over all headers returning Absent,
   Valid(token) or Malformed_Or_Duplicate. Require well-formed pairs and
   exactly one literal noko_session when present, canonical unquoted
   43-character encoding including spare bits. Reject ambiguous syntax,
   repeated Cookie fields or repeated session names with 401 even on status
   and options. Absence permits lifecycle entry and signed-out status only
   where the existing route needs no session. Carry the result through
   admit_auth without reinterpreting extract_session_cookie's false result.
   Leave ordinary extraction and auth routes unchanged.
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
   For both finishes add account-only authlocal commit paths. After
   successful store lock and load sample time.now() in Unix nanoseconds
   when opts.now == 0 (explicit test clock otherwise). Check again at
   commit against the consumed ceremony deadline and, for enrollment,
   the current invitation digest, owner and expiry. Equality is expired.
   Login must recompare enabled UUID, credential ID, algorithm, key bytes,
   backup eligibility and counter against the verified subject under lock.
   Never pass the pre-verification timestamp as an override. Refresh before
   session issue and check TTL addition. Never resurrect expired work.
   Enrollment or counter commit precedes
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

### B dependencies before enabling the document or any lifecycle route

B depends on A and the publication protocol below. Keep ordinary
Session_Issue and device support intact. In webauth/local add an account
finish result for both finishes. Alongside the one-delivery name and token
return owned token_hash, user_id, cred_id, algorithm, public_key with length,
expires_at and finish kind from the verified commit and inserted row.
Move these facts through the account auth_handle and auth_reply path into
a reserved host slot and Connection before release_session. Format Set-Cookie
once, wipe raw token copies immediately and wipe header scratch after checked
staging. Do not return credential IDs or hashes in operation replies.

Registration with none attestation enrolls a key. It cannot prove possession
by signature. Bind its session for lifecycle only. Require explicit login
with a fresh verified ES256 or Ed25519 assertion for reader access. No
automatic credential prompts, printed grant, bootstrap, launch bearer or
new global secret. Neither invitation nor cookie nor status establishes
reader authority. Preserve the existing CLI invitation URL and one-use
durable digest check. A syntactically valid fragment alone proves nothing.

Reserve capacity before issuance. Keep at most MAX_SESSIONS host entries,
no live eviction. Bind hash, subject, key, expiry, finish kind, incarnation
and exact frozen grant subset (empty in B and on registration). Prune
expired or retired entries, wipe before physical reuse and allocate a
strictly increasing nonzero u64 slot identity, refusing exhaustion. Compare
identity and request ticket on every continuation. Never rebuild a slot
from sessions.db. Existing live rows including device and prior-process
rows still count against SQLite capacity until logout or expiry. Preserve
expiry pruning and check count and insert together under SQLite exclusion.
No implicit eviction, migration or adoption. Status exposes a name only
for a live mapped passkey session. Absent or unmapped status is signed out.

For valid logout retire the matching slot and invalidate all queued and
staged work for its hash before attempting wl.logout. Serialize retirement
with each send. Clear the cookie on confirmed deletion or confirmed absence.
A failed deletion leaves the slot retired and logout unconfirmed. Never
reactivate it on a late completion. Preserve the existing idempotent
signed-out response for absence. Do not disclose another session.

Extend webhost/wire.odin and stage_reply with a checked account-only
optional X-Noko-Next field. Accept one internally minted fixed 64 lowercase
hex value only. Check all additions, builder writes and final length
including Set-Cookie, CRLF and body before publication. No partial header
or fallback success. Default absent on old paths, errors, options, status,
logout and registration. Stage a fresh single-use successor on login and
successful C reads, independent of host.csrf, using existing entropy.
Never print a successor or use it outside the two reader POSTs.
B exercises issue and retirement with no data grant. Activation requires
Complete below. Hold only in wiped slot storage and current client memory.
Never renew via cookie or status. Discard on lost delivery or binding loss.

## C. Bind, discover and disclose

C depends on B's verified login, slot, wire, logout and send lifecycle,
plus the launch grant checks and pinned projection below. No account API
until all are available. Add a pure account POST decision in
`localweb/account.odin` with no sibling imports. Run it before general
admission and dispatch, including for requests without browser headers.
Never call localweb.admit, write_admit or admit_write for these POSTs.
Their 2 MiB API limit, legacy aliases and CSRF ordering do not apply.
Keep all three and select_document unchanged.

1. After strict head parsing require loopback, literal POST target below,
   B's exact Host, Origin and three fetch fields, no Authorization or
   case-insensitive X-Riela-* header, one JSON content type and at most
   1,024 body bytes. Reject aliases, queries, duplicate routing fields and
   ambiguous framing. Enforce the cap on announced and cumulative decoded
   bytes. Refuse other routes without dispatch.
2. Require Valid(token). Through weblocal hash it and match the current
   host slot and SQLite row, exact expiry greater than fresh now, same
   UUID and credential, non-device subject and active enabled user with
   identical pinned key under store.lock. Missing, malformed, duplicate,
   expired, revoked or unmapped session gives 401 before CSRF comparison.
   Fail unavailable storage closed. Supply only checked facts to the pure
   decision. No client UUID or status-based authority.
3. Require login proof and reader grant, no X-Noko-Profile on discovery
   and exactly one matching profile on detail. Require one X-Noko-CSRF
   matching the current slot in constant time. Refuse violations with 403
   without spending. After all head, owner, session and capacity checks,
   atomically compare and erase that value and reserve a single pending
   ticket in the slot before Continue. No interleaving between final
   validation and spend. A concurrent loser cannot spend or cancel the
   winner. No rollback of a spend on disconnect or bad body.
4. Require strict fixed or chunked completion, no surplus, exact schema
   and resource authorization before domain access. Recheck the binding
   after body receipt. Retire on failure after spend. Only complete
   authorized success rotates the value. Cap response body at 15,872
   and entire frame including successor at 16,384 bytes.

| New target | Input | Successful disclosure |
| --- | --- | --- |
| /api/v1/account/instances | Exactly {}, no profile selector | Only the signed-in subject's explicit profile, scope, reader role, public host incarnation, operation names and distinct byte-sorted allowed identities with decimal row revisions |
| /api/v1/account/environment | Exact X-Noko-Profile, identity, incarnation and expected row revision in body | Matching selected row via the existing masked environment projection |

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
against the pinned root, profile, scope and birth binding. For detail use the same
single-row projection semantics with a try-lock variant. Both paths
return an owned image pin to the publication check. Copy names through `envlive.names_add`, construct
only the selected `webreads.Observed` and use `answer/encode` with a private
authorized projection. No general store enumeration endpoint, raw rows,
values, paths or unassigned counts. Missing grant and guessed resources
give the same 403 before row access, invalid session 401, malformed 400,
excess 413 and unavailable 503.
For authorized keys map .Not_Found (including deleted rows), changed
birth or workflow binding and changed revision to 409 on both routes.
One stale authorized row fails all discovery. A stale detail expectation
or incarnation also gives 409. Never map these to 403 or 404. Preserve
existing auth errors including 410 and 429. Never truncate or silently omit
a stale authorized row. Generate advertised operations and the server check
from one closed policy table. A well-framed reader POST to an instance action
must refuse before writer dispatch, even if its intent and CSRF are valid.

## Publication boundary required by B and extended by C

**Invariant.** Every successful protected send syscall, including the first,
must linearize while the exact route facts below are current. If revocation
wins first, send zero protected bytes. If it wins after a partial write,
send no more. Previously accepted bytes cannot be recalled. Never publish
a partial view or activate a successor on incomplete delivery.

**Ownership.** The current serve_loop cannot run waiting lock helpers,
SQLite, full projections or credential loading on its poll thread. From B,
use one bounded account worker owning the isolated weblocal.Service, host
slot table and protected transitions, including send attempts. Transfer
exclusive use of a stable Connection slot by generation through a bounded
queue with nonblocking wakeup to and from the reactor. One outstanding
job per connection, within the existing 128 slots. The reactor retains
public health and polling. It parks the socket while owned, resumes body
or writable polling on handback and never closes or reuses a borrowed fd.
No worker waits for network readiness. Serialize logout and account sends
on this owner, prioritizing accepted logout before subsequent attempts.
Use atomic stop and cancellation, and a short shared exclusion for latching
Host loss versus final commit or send. Reactor uses try only, signalling
stop on contention with observed loss. Keep queue operations independent
of storage. Only the worker may
hold the final exclusion over a commit or send. The reactor never waits
for it. Order loss and that one operation by acquisition, latch pending
loss before any later attempt. Recheck stop, generation and deadline
before publication.
Use checked create_and_start_with_poly_data, stable owned storage, explicit
allocator and lifetime, bounded admission with reserved completion space,
release/acquire handoff, wake, drain and destroy/join before freeing state,
control, listener or service. Fail startup before readiness on worker
failure. Extend the poll set for completion wakeups. Skip parked slots in
advance, timeout release and deferred drain until handback. Join before
the existing serve_loop slot-release defer, including fatal listener exit.
Require independent review of this ownership and its race model
before B. Keep the locked visits synchronous and specific to each
route. No callback may retain authority for later use.

**Owned facts through .Reply** include route, incarnation, connection
generation, ticket, original staged time and applicable slot ID. Copy and
wipe the following with the frame.

| Route | Additional facts to revalidate |
| --- | --- |
| register/options | Pending registration ceremony_id, challenge binding and deadline, invitation digest, enabled invited UUID, live unused invitation and expiry |
| login/options | Pending login ceremony_id, challenge binding and deadline, no subject grant |
| register/finish and login/finish | Newly inserted session_hash, user_id, cred_id, algorithm and pinned public_key, expires_at, matching provisional slot and finish kind. The ceremony and registration invitation are already consumed |
| signed-in status | Same live session and subject facts with current slot and name |
| logout and signed-out status | Retirement and deletion or signed-out decision as applicable, no protected identity or successor |
| discovery and detail | Login session facts, spent ticket, pending successor, frozen grant, root and image pin, profile, scope and every selected identity, binding and revision |

**One attempt.** Use account-only primitives. Never nest the current
sleeping lock_writer, open_lock, lock_state or 5,000 ms SQLite busy
handler. For applicable resources take these in order and release in
reverse on every exit, including failed acquisition. Skip unrelated
resources. No wait, retry loop, re-entry or lock across poll.

1. In C take the pinned instance directory writer flock once with
   LOCK_EX | LOCK_NB. Check the selected rows against the launch pins
   during projection. Keep a descriptor to that exact instances.img.
2. Through weblocal take the pinned store.lock flock the same way for
   subject or invitation checks. Decode the current credential image
   once for the decision and retain its opened descriptor after validation
   (post-commit image for finishes). Use the same locked checks at
   admission, before projection and at mutation, without recursively
   calling a locking helper.
3. For session facts use the account SQLite handle with busy_timeout=0
   from open. BEGIN IMMEDIATE once and read by hash, including exact
   expiry and subject. Check statement, transaction and rollback results.
   Serialize issue and deletion here too, committing mutations before
   staging. Never hold a transaction for the lifetime of a response.
4. Take the pinned serve-web.lock flock once with LOCK_EX | LOCK_NB.
   Recheck publication_live, control_authority, record, paths and pins.
   Under the final loss exclusion check fresh clock, ceremony or session
   expiry, current ticket, slot, deadline and cancellation immediately
   before one nonblocking send. Also fence durable transitions at their
   actual commit under applicable owner locks. No send on uncertainty.

The existing credential and instance writers publish by atomic rename
under their respective locks. Compare retained descriptors with fresh
no-follow named metadata under those locks on every attempt, including
device, inode, single link, owner, permissions, ACL, size and change times.
Retained descriptors prevent inode recycling. This relies on trusted
private roots and cooperating writers, never arbitrary in-place edits.
No 64 MiB image reread or 32 MiB auth arena per chunk. On image change
discard the staged decision. Before byte zero resolve changed images
once on the worker under fresh locks to classify revocation (401) or
stale authorized rows (409), otherwise refuse 503. Never resume from
the old frame. After any byte close. Keep no raw image in Connection.
Bound retained descriptors per slot and refuse exhaustion. Busy, allocation
or validation uncertainty yields fixed 503 before any bytes or close
afterwards. No cookie, successor or staged body in a refusal.

**Completion.** Extend connection_expired to every auth and account
.Reply with STAGED_SEND_LIMIT of 5 s from staging, never reset on progress.
Replace the protected publish_reply immediate boolean flush and every
resumption with Complete, Pending or Aborted. Positive short send advances
the checked offset. Short, EINTR and EAGAIN return Pending with locks
released and require a fresh fence on resumption. Zero, fatal error,
timeout, retirement, failed fence or cancellation abort. Only Complete
with c.sent == c.out_len and successful release enables the staged
successor and provisional slot. Never infer delivery from socket close.
Clients accept the header only with the complete validated response.
On abort wipe pending state, cancel pending options and retire the slot
for failed finish or spent read. Delete the exact newly inserted SQLite
row by hash on every failed finish delivery, including pre-send loss,
formatting or staging failure and partial send. Reserve cleanup capacity
before insert. If busy, retain only the deletion key in a bounded owner
queue, retry outside the reactor before new issuance and on drain against
the pinned DB. Refuse further issuance while unresolved. Report failed
cleanup or uncertain commit, never delete through a substituted path.
After crash any remaining row counts until expiry but cannot restore a
host slot. Never undo enrollment or counter advancement.

Use the existing 32 KiB head, 100 headers, 128 slots, 15 s read and 5 s
send limits. Preserve smaller caps. The connection owns copied operands,
ticket and staged frame through completion. Wipe cookie, ceremony, body,
CSRF and frame buffers on every exit. No borrowed headers, visitor pointers
or temporary strings survive their call. Check allocation and partial append,
release once with original allocator and size, propagate close failures.
Preserve cancellation, wake, join and drain before free for existing jobs.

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
scripts/. Each row has a separate implementation and release gate.
Ship A on its own evidence. Keep B and C disabled until their respective
dependencies pass. Recheck earlier invariants with each extension. Only
A through C together close the installed reader journey. D, E and F remain
open. These manifests describe future reviewed changes only.

| Slice | Production boundary | New Quint invariant and required negative witnesses |
| --- | --- | --- |
| A | webcli/account_darwin.odin, process_main in webcli/webcli_darwin.odin, webcli/paths_darwin.odin, localweb/account.odin, webhost/{account,serve,files,control_server}_darwin.odin, webauth/local/account_darwin.odin and authusers/local/files_darwin.odin | Elected public-only launch. Refute numeric origin alias, mixed grant, premature readiness, stale publication, restored lost owner and any protected route. |
| B | Extend A's isolated paths, webcli/account.src.html, account.html, account_asset_darwin.odin, webhost/{account_worker,auth}_darwin.odin, webhost/wire.odin, webauth/local/{service,sqlite,subject}_darwin.odin and authusers/local/{store,passkey}_darwin.odin | Only the elected localhost mode can select the new document. One ceremony and invitation commit at most once. Refute double redemption, exact-expiry acceptance, cookie-only reentry, registration as login, send after retirement, worker use after handback, orphan on clean abort, premature successor activation and late client success. |
| C | Extend webcli/account_darwin.odin, localweb/account.odin, webauth/local/subject_darwin.odin, authusers/local/passkey_darwin.odin, instances/{project,store}_darwin.odin, webhost/{account_reads,serve,account_worker}_darwin.odin, webhost/wire.odin and B's account client | Every disclosed row belongs to the exact live grant. Refute cross-profile same ID, device subject, legacy header, 403 before missing-session 401, double spend, revoked key between stage and flush, stale ticket, stale row omission and anonymous fallback. |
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

A needs only its launch model and port theorem above plus unchanged
applicable gates. Before B extend `localweb/account.qnt` for the isolated
selector and loss. Add `localweb/account_view.qnt` for the client and
`webauth/account_binding.qnt` for ceremony, issue, worker handoff, pending
send, abort, cleanup, logout and loss. Before C extend all three for
grant launch, ordered admission, spend, rotation and view clearing. Add
`webreads/account.qnt` for disclosure, stale rows and zero effects. Keep
A's public-only configuration reachable in its own release replay. Extend
coverage additively for D.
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

* Before C, for a successful discovery over grant set G, subject u and scope p,
  membership in the result holds iff
  the exact enabled reader tuple belongs to G and its pin matches. Prove
  uniqueness, ordering, no enlargement by filtering and effect denial for
  readers. A failed projection publishes no prefix.
* For natural sizes with machine maximum M, append succeeds iff used ≤ cap ≤ M
  and requested ≤ cap − used. Before B prove base64url length, expiry
  iff fresh under-lock time ≥ deadline, checked TTL and identity successor,
  auth frame fit and single-use ticket exclusion. Before C prove checked
  row sizing, headers including X-Noko-Next plus body ≤ 16,384 and that
  one CSRF spend excludes a second admission until successful rotation.
  Reuse unchanged lemmas.
* Before E prove generation successor fits iff generation < M and reservation
  uniqueness survives recovery. Before F prove page concatenation preserves
  the verified prefix, duplicate folding is idempotent and advancing by n
  requires n ≤ M − revision. Keep storage, cryptography, clocks, browser and
  socket assumptions explicit outside these proofs.

Coordinator owns simulation then invariant verification, required refutations
and Lean proofs before dependent code in each increment, following AGENTS.md.
Use Veil via raven quint verify and Rust first via raven quint refute.
A missing engine or no verdict leaves the corresponding gate open. Add only scoped
replay entries in raven.json, a new tests/browser_account/ gate with exact
test, witness, mutation and asset manifests, and an additive mise.toml task
and test dependency after review. scripts/browser/pack.cjs hardcodes the
local inputs and outputs. Leave it byte-identical. From B use a separately reviewed
scripts/browser/pack-account.cjs with its own receipt, same pinned manifest,
lock, prepared module inventory and fail-closed recipe checks.
Keep original tests/local_web/browser_asset.py,
browser_replay.py, odin/localweb/check.py inventories, auth, serviceclient,
native completion, read, action, GraphQL, packaging and induction controls.
Prefer external consumer tests. If private coverage needs a counted addition,
review every affected exact list together. No silent count or fixture updates.
Check literal loaded files in the CLI build input manifest and installed binary.
Preserve scripts/migration/audit_ledger.py cursor-serve (173–187) and cursor-entry (703–711),
client and main witnesses and tests. Compare actual spans before and after.
In this checkout the cited 703–711 span ends before the client branch
at 715–718. Record that discrepancy before editing. Keep new routing after
the existing client branch and reject --before-snapshot in the new grammar.
Any necessary evidence relocation or
docs/migration/noko-p3-ledger-discrepancies.md input digest change needs
independent reconciliation. Never regenerate findings or close historical
rows from these tests.

Replay typed inputs through production transitions and, from B, the packed
client reducer, comparing every observable from init, separately from model verdicts.
Each mutation must compile and diverge at its intended first witness. Retain
seeds, minimized regression traces, current consumer hashes, model imports,
options, tools, Raven revision, engine, bounds, state counts, final exit and
complete log path. Reuse only intact identical evidence. Keep the reported
180 s web.safe timeout as no verdict. No repeated identical timeout or waived
gate. Keep the two-job limit, native-first rules and coordinator-owned
formal.py routing.

For B exercise issuance, expiry during verification, user and key
revocation between options and finish, absent versus duplicate cookies,
status body and Origin, deviceID, browser fetch metadata, logout versus
staged sends, old DB rows, physical reuse and ID exhaustion. Require
barriers on both sides of first and resumed sends, partial headers,
EINTR, EAGAIN, timeout, startup and drain faults, deletion and failed
deletion. Contend each lock independently while health remains responsive.
Check ACL and inode substitution for each pinned object and loss then
restoration. Run allocation failure, bad-memory, address and thread
sanitizer checks. B must deny all C reads even with a valid login.

For C add header and status precedence, no spend on failed preconditions,
concurrent spend, no activation on abort, deletion and binding or revision
drift on both routes including one stale row among two. Repeat publication
races with authenticated reads. Require zero protected bytes after a winning
revoke and no partial rendering. For B and C independently reproduce the
packed asset offline. Never alter browser.html, browser.src.html,
browser_asset_darwin.odin or the original packer.

For integrated acceptance relocate the installed CLI without sources or PATH helpers,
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
