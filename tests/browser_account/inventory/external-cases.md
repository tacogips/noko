# Slice B external CASE review data

**Invariant.** Each admission, durable effect and accepted protected byte has
the matching current owner, lease and route facts at its own cut. A ceremony
and invitation each commit at most once. A lost reply cannot undo that commit.
Only complete delivery and successful release promote a provisional slot.
Only verified login can activate next. Rendering requires current intent and
complete validated receipt. Every B history has zero C access and instance
dispatch.

This is a design for five independent diagnostic inventories. **CASE remains
open in all five.** No fixture, gate, production change, executable recipe,
installed operation or verification result is supplied here. All examples
denote inert synthetic data. No live accounts, credentials, service, external
access, exploit tests or runtime activity are part of inventory authoring.

References below are one-based inclusive lines in the following contracts.

* M is [browser-ceremony-models.md](../../../docs/migration/browser-ceremony-models.md),
  especially 3–38, 82–134 and 188–238.
* Ssn is [browser-account-session.md](../../../docs/migration/browser-account-session.md),
  especially 80–233, 235–385, 459–590 and 655–795.
* R is [remaining.md](../proofs/binding/remaining.md#L159-L177), 159–177.

Use M 208–216 and R for membership, Ssn for behavior and M for the
additive split and cuts. Freeze path, reviewed revision, file digest,
line span and clause name for each obligation. A row cites its membership
clause **and** each applicable behavioral clause. A model name, implementation
branch, observed trace or existing successful test cannot supply a missing
requirement. Reconcile drift independently before freezing.

## One exchange format

Propose five separately reviewable sections of the future
`inventory/cases.json`, one per exact entry name below. Each has version,
references, axes, fixtures, setups, inputs, expectations, cases, joins,
coverage and open items. Freeze each section independently, with its own
ordered ID list and digest. A section stands alone with its local tables.
Cross-family links identify additional obligations and never fill in a
missing case. Bind reviewed sections into the future ceremony manifest.

Use strict UTF-8 JSON, no BOM, sorted ASCII object keys, compact separators,
one final LF, no duplicate keys, floats, extensions or implicit defaults.
Use ASCII labels, booleans, bounded nonnegative integer indices and canonical
decimal strings for exact signed clocks and wide integers (no plus, leading
zeros or negative zero). Encode nonsecret octets as lowercase hex. Arrays
preserve order and multiplicity. Each table has a fixed field dictionary,
closed enums and required columns. Use explicit inapplicable tags with a
clause and reason. Unknown, absent and unresolved are distinct. Reject
unknown fields, out-of-domain operands, overrides, cycles, dangling or unused
definitions and unsafe paths. No expressions, executable generators, external
lookups, environment substitutions or inference from observations.

A compact case is a positional row with these columns in order.

| Column | Required literal content or local reference |
| --- | --- |
| id, refs | Unique expanded ID and exact clause references |
| fixture, setup | Isolated world, initial values, ordered reachable preparation and expected intermediate observations from init |
| route, factors | Method and literal target class or named non-HTTP operation, complete ordered axis tuple including variant |
| steps | Ordered actor, cut, barrier arrival and release order, typed operands, fault site and occurrence, offered outcome, expected observation index |
| before, after | Complete durable snapshots, including bystander, plus volatile ownership and outstanding debt |
| cleanup, followup | Ordered release, wipe, drain and retry observations, then a distinct healthy control and its final state |
| links | Join IDs and projection row keys, or explicit reason for no join |

Use immutable dictionary references for repeated whole literals and ordered
segments. Flattening is finite concatenation and exact lookup only. A byte
segment names a public literal or an opaque synthetic slot with fixed identity,
length, encoding and equality relation. Freeze exact frame lengths and prefix
endpoints including CRLF, header/body boundary and each accepted interval.
Compare sensitive content only inside the future isolated consumer. Persist
no raw headers, invitation, token, bearer, successor, private material or
reversible encoding of them. Preserve exact signed-byte comparisons in
memory. Evidence contains safe IDs, counts, lengths and approved nonsecret
digests only.

Each observation fixes the return and refusal reason, HTTP outcome or close,
offered versus executed operation, byte range and cumulative prefix, client
receipt, DOM text/visibility and prompts where applicable, ordered effects,
dispatch vector, clock, locks held/released, owner, credits, tickets, slots,
pending/active values, durable snapshot and cleanup result. Include explicit
zeros for absent effects. Separate attempts, successful commits, insertions,
deletions, accepted bytes, lifecycle handlers, ordinary fallback, reads,
writes, GraphQL, worker and instance dispatches. Compare every row including
setup, refusal, retry and follow-up. For example a duplicate session name on
an otherwise valid status head expects 401, zero handler calls, zero protected
bytes, zero durable changes and no identity or next. A failed login delivery
after a committed increase and confirmed cleanup expects one counter commit,
one insert, one exact removal, zero promotions and unchanged bystander.
A different cleanup result needs a different literal post-state.

IDs are family followed by slash-separated block and named axis values in
published column order. Use case-sensitive ASCII letters, digits and
underscore for atoms, no positions, hashes or random suffixes. Preserve the
exact installed leaf names below. Sort by declared axis order with the last
axis varying fastest. Never renumber on insertion or reuse a retired ID.
Store **every expanded ID and row**, even when many share one expectation.
A product, range, family label or coverage count alone cannot identify a
case. Keep unresolved tuples in a separate deficit list with reason and
required authority. Never treat them as inapplicable or passing.

Common synthetic vocabulary follows M 29–31. Use U/V, K/L, A/B, distinct
challenges, hashes and bystander, two incarnations, physical indices and
generations, current/retired/missing tickets, two distinct intent objects
even with equal names, empty/room/last/full and exhausted populations.
Record actual boundary numbers as well as classes. Use independently fixed
Unix ns samples before, equal and after each deadline, clock failure and
overflow. Freeze each differing field separately plus exact, missing and
uncertain, and simultaneous failures for precedence. Use named event barriers,
never elapsed sleeps. Reach state by ordered inputs, never by assigning a
desired internal state. Finite reviews impose no new retry or lifetime bound.

## head_matrix

M 82–84, 130, 210 and Ssn 54–60, 158–185, 235–286, 573–579,
760–769 govern these blocks.

* Cross both bound Host spellings with health, raw root, status, each of
  the five POSTs, device routes and each closed route below. Add absent,
  repeated equal, conflicting, alias, wrong port and foreign peer separately.
  For root cross paste and reload with absent, matching, opposite spelling,
  foreign and repeated Origin. Numeric selects only unchanged public bytes,
  localhost only the elected mounted B document. Keep public-only A,
  unready, lost and restored-after-observation controls. Preserve ordinary
  health and numeric decisions, bare GET and HEAD 404 and reserved handling.
* Cross both Hosts and each lifecycle route with absent, exact localhost,
  numeric, wrong port, foreign, duplicate equal and conflicting Origin.
  Only localhost qualifies. Status accepts absent or exact, POST only one
  exact. For each root and lifecycle positive context cross Site, Mode and
  Dest independently over correct, absent, duplicate and wrong (64 triples
  per context). Include Site none and same-origin navigation separately,
  cross-site and iframe refusals. Navigation requires navigate/document,
  lifecycle same-origin/same-origin/empty. Preserve each single-field
  refusal with the other fields correct.
* For each applicable route keep literal method and path, wrong method,
  query, escaped and alias target, invalid head, Authorization and
  case-insensitive X-Riela-* classes, missing/duplicate/wrong JSON media
  on POST, and no launch CSRF requirement. Login options distinguishes
  empty object, deviceID null and present. Both device variants refuse.
* Cross each lifecycle route and admissible Origin with no Cookie, other
  well-formed pairs only, one canonical session alone and among pairs,
  valid unmapped, repeated fields, repeated name equal and unequal,
  malformed or ambiguous pairs, quoted, empty, wrong alphabet, padded,
  42 and 44 characters and nonzero spare bits. Only unquoted canonical
  43-character session text qualifies. Absence follows sessionless rules.
  Malformed or duplicate gives 401 even for status and options. No second
  interpretation. Keep mapped, unmapped and absent status and idempotent
  absent logout distinct.
* For each route and Host distinguish no body, fixed zero, complete empty
  chunking, nonempty fixed and chunked, partial, malformed, ambiguous,
  truncated and surplus. Root permits valid empty chunking, status forbids
  any chunking. POST requires complete valid JSON before effects. Separate
  announced from cumulative decoded size. At each applicable limit record
  below, exact and one over for 32 KiB head, 100 fields, 64 KiB auth input,
  smaller route caps, 15 s read and 60 starts per minute (both options,
  including window edges). Separate framing success from schema admission.
* Closed routes include both account POSTs (Ssn 421–427), other account,
  overview, bootstrap, anonymous console reads, original writes, GraphQL,
  settings, workers, editor, reserved and unknown. Neither Host falls
  through. Record zero domain dispatch even with verified login.

## ceremony_matrix

M 98–108, 128–132, 179–184, 211 and Ssn 254–385, 581–589, 760–769.
Cross ES256 and Ed25519 with registration and login finishes. Give each
of the four cells positive, refusal, race and delivery records. Carry each
algorithm through its matching options, prompt, finish and later status.
Apply every common variant to all four and every kind-specific variant to
both algorithms. Preserve distinct browser rejection and server refusal.

* Freeze empty, valid and invalid fragment, scrub success, exception and
  failed removal, explicit intent, insecure or embedded context, unsupported
  API, cancellation and late callbacks. Capture once, scrub even invalid
  before requests, require canonical 32-byte invitation form, drop on use
  or abandonment. No automatic prompt. Validate exact URL, status, media,
  complete strict UTF-8 and duplicate-free exact schema, bounded chunks,
  missing, extra and wrong-type fields and 128 KiB client boundary.
* Specify invitation-only registration and empty login options, ceremony
  ID, challenge, localhost RP, timeout, required verification, 16-byte UUID,
  resident required, none attestation, offered algorithms and empty login
  allow list. Compare outer IDs and inner descriptors at 0, 1 and 32,
  including maximum width, disagreement, omission and reordering where
  specified. Keep maximum formatting separate from permission to add a key.
  Preserve M 183 escaped name, timeout and frame bounds.
* Freeze matching ID and public-key credential, canonical id/rawId agreement
  at 0, 1, 1023 and 1024 bytes, original clientDataJSON and registration
  attestation or login authenticator data, signature and non-null handle.
  Include absent, null and mismatched handle on login. Distinguish original
  byte identity from decoded equality. Cover each verification predicate
  in Ssn 302–305 independently, including backup eligibility. Keep wrong
  kind, missing ID, repeat and expiry at take distinct. A taken ID stays
  consumed even on wrong kind or expiry.
* Cross both orders of two options for one invitation with finish contenders,
  repeated take, changed digest, used invitation, changed or disabled UUID,
  duplicate credential and 31/32-key race. At most one redemption. Cross
  applicable key and user revocation with options-to-finish, verification,
  locked reload and commit boundaries, both winning orders and active
  second key. Login rechecks ID, algorithm, key bytes and length, backup
  eligibility and prior counter. Accept both zero or strict increase only,
  refuse equal nonzero, decreasing and changed-since-verification.
* Sample 300 s ceremony and applicable 900 s invitation independently during
  verification, after lock/load and at commit. Equality expires. Refresh
  at issue for 28,800 s TTL with last safe addition, first overflow and
  clock failure. Keep 256 pending, 1024 host slots, 1024 DB rows and
  cleanup reservation distinct. Cross last-place contenders in both orders
  with expired pruning, live prior-process and device rows, no eviction,
  count and insert under one exclusion. Cover wiped physical reuse, stale
  identity, zero high-water, u64 maximum minus one and exhaustion.
* Compare credential commit, reservation, insertion and delivery separately.
  Bind exact verified subject and empty grant. Registration is lifecycle
  only. Only complete verified login can activate a fresh independent
  64-lowercase-hex next. Check single host-only cookie, HttpOnly, Strict,
  Path=/, Max-Age 28800, Secure only on HTTPS. Status is advisory, absent
  or unmapped signed out. Logout retires and cancels before deletion,
  clears only on confirmed deletion or absence. Failure remains retired
  and unconfirmed. Late cookie, swap, loss and reload never grant access.

## publication_matrix

M 35–38, 94, 106–124, 212 and Ssn 459–579, 760–769. The following
seven sends have separate rows. S denotes store.lock, D the session DB,
W serve-web.lock and E the final exclusion. The table specifies the
reviewed resource projections for session-dependent signed-out and logout
examples. Retain absence-only variants separately. No C writer in B.

| Route | Order | Fresh route facts in addition to common lease and owner |
| --- | --- | --- |
| registerOptions | S W E | pending ID, challenge, kind, deadline, digest, enabled invited UUID, unused invitation and expiry |
| loginOptions | W E | pending ID, challenge, kind and deadline, no subject |
| enrollFinish | S D W E | inserted hash, exact subject, credential, algorithm, key and length, expiry, provisional slot and registration kind |
| loginFinish | S D W E | same finish facts for login and pending next |
| mappedStatus | S D W E | exact live mapped session, current subject, key, slot and name |
| signedOut | D W E | unmapped session decision still signed out, no identity or next |
| logoutAck | D W E | matching hash retirement and confirmed deletion or absence, no identity or next |

Never require consumed ceremonies or invitations to remain pending on
finish delivery. For every row recheck incarnation, physical connection,
generation, request ticket, applicable slot identity, original staging time,
owner record, paths, pins, publication, control, fresh clock, cancellation
and stop. Preserve once-only nonblocking acquisition in order, DB zero busy
timeout and one immediate transaction, reverse release of every acquired
prefix, no poll under lock. Separate commit, insertion, deletion, staging
and cleanup attempts from sends. Include each applicable resource there
too, with credential and invitation checks at actual rename, session checks
at actual DB commit, and exact pinned DB cleanup. Include statement,
finalize, rollback, uncertain commit, formatting, short buffer, failed
append, descriptor exhaustion and release errors at their own sites.

### Finite expansion and independent census

Use ordered local tables of histories, barriers, offered results, events,
and complete literal observation segments. Store rows in route then event
shards inside the section. An index row contains the full ID and dictionary
indices, never a wildcard. A separate reviewer can enumerate lexicographic
tuples from this table and M 112–124, 212 without consulting any consumer,
generated rows or their reported totals. No sampling or pairwise reduction.

| Target attempt and prior accepted prefix | Offered results at each of before and after |
| --- | --- |
| first, zero | full, partialHeader, shortBody, EINTR, EAGAIN, zero, fatal |
| resumed after EINTR, zero | same seven |
| resumed after EAGAIN, zero | same seven |
| resumed after partialHeader, inside header | same seven, second header cut strictly later |
| resumed after shortBody, inside body | full, shortBody, EINTR, EAGAIN, zero, fatal |

Choose literal interior cuts leaving room for a second short advance
(e.g. header offsets 1 and 2, body offsets 1 and 2 on sufficiently long
frames). The last history cannot move back into the header. Pin the actual
frame, lengths and all endpoints independently before credit. If a body
cannot realize a proposed cut, retain the deficit for review and add the
corresponding feasible boundary cases. Do not silently drop a route.
Include exact header end, repeated shorts, last-byte completion and
no-progress age controls as additional named histories.

Cross every table cell with each of these event layers independently.

1. Clean, original five-second deadline equality, stop, cancellation,
   observed owner loss, competing logout, competing revocation, release
   failure. Keep unrelated competitors even on routes with no matching
   subject. Additionally split applicable targeted events by matching
   hash for retirement, user or key for revocation, invitation invalidation
   for registration options and each actual release site. Preserve both
   winning orders, unrelated hash/key controls and simultaneous precedence.
   Never fabricate a session for login options or count an unrelated
   competitor as a targeted revocation. Keep denied or unavailable
   matching contenders explicit if the public setup cannot reach them.
2. One independent busy resource per listed position with every other
   resource available. Separate E contention, pending loss and reactor
   try-only behavior from file and DB contention. Include separate
   acquisition errors and partial unwind. For after-barrier contention
   record the contender while the operation owns the resource and the
   next acquisition where reachable. A completed or terminal send has no
   fictitious retry. Require a separate reachable busy-before witness.
3. Each applicable differing fact in the route table and common lease,
   missing and uncertain, clock failure, before and after deadline,
   relevant ceremony, invitation and session equality and expiry, and each
   credential image metadata difference in Ssn 537–550. Preserve resolution
   with fresh locks once before byte zero, never resumption of stale bytes.

For the eight base layers this proposed grid has 34 offers per side per
route, 68 per route per layer, 476 per layer and 3,808 base IDs. The
independent busy layer adds 23 resource positions × 68 = 1,564 IDs
(S 272, D 340, W 476, E 476). These are planned coordinates, **not**
executed outcomes or a ceiling. Separately per layer and side require 49
first and 189 resumed offers across routes, 35 of each result except 28
partialHeader. Require 238 per side. For each extra layer freeze its own
exact route membership, per-site list, side and history marginals and
ordered IDs before expansion. Check both set differences, multiplicity
one, order, correct field-to-ID decoding, exact segment lengths and every
individual cell against a separately transcribed obligation list. A matching
total cannot compensate for a missing tuple. Retain negative review examples
for omission, duplicate, relabel, swapped side, wrong lock, wrong prefix,
extra row and stale reference. These are data checks for later review only.

**Barrier semantics.** Before means prior to the target admission/fence,
after means immediately following the target syscall, with release and
settlement separately ordered. Record request, acquisition winner, actual
linearization and observation separately. Contention under exclusion cannot
retroactively change a syscall. Release failure is armed on the indicated
side and occurs at release. Loss pending during exclusion permits at most
the winning operation and latches before another. Accepted logout precedes
the next affected attempt. Record independent before/after observations
even for no progress. Never place a barrier after a nonexistent call.

Count scheduled tuples, reached barriers, actual calls by outcome, prevented
calls by cause, enabled refusals, terminal aborts, complete deliveries and
healthy controls separately. Each target is either called once or prevented
with zero calls and a specific refusal. Each clean reachable target requires
one actual call with the named result, including every resumed history.
A blocked offer gives no outcome coverage. Pair it with the identical clean
history and the competing order that reaches the call. Require exact
per-ID expected counts and disjoint called/prevented partitions before
summing. No credit for setup refusals, disabled actions or empty streams.

Positive shorts advance exactly the accepted count. Short, EINTR and EAGAIN
with successful release are Pending and require fresh handoff and fence.
Zero, fatal, timeout, loss, retirement, cancellation or failed release abort.
Only full length plus successful release is Complete. A winning revocation
permits zero further protected bytes. Preserve any accepted prefix exactly,
close after a prefix and forbid partial rendering. Before byte zero classify
confirmed revocation on fresh resolution as 401, busy or uncertainty as
fixed 503 when still authorized to respond, otherwise close. No staged body,
cookie or next in refusal. The stale authorized 409 belongs to C. Observe
health during contention and a healthy next connection. After permanent
loss require continued suppression on the old owner and a separate fresh
elected control. Never credit restoration as recovery.

## custody_matrix

M 9–15, 88–104, 120–124, 213 and Ssn 126–155, 199–219, 467–495,
537–579, 760–769. Use a pin-by-fault-by-observation table. List auth root,
store.lock, sessions.db, current credentials.json descriptor, state
directory, serve-control profile directory, control.lock, control.sock,
serve-web.lock and published serve-web.json separately. Include both
held and freshly walked identities and each relevant ancestor. Keep the
future C store and image separate.

* For **each** object require ACL and inode substitution independently,
  including equal contents, observed loss then restoration and unobserved
  change then restoration. Cross applicable preflight, creation, SQLite
  open both sides, election, readiness, poll, control, use, post-lock,
  commit, first/resumed publication and teardown cuts. Record applicability
  by object creation and owner, with independent path and record checks.
  Include missing, link, type, device, owner, 0700 directory and 0600
  single-link regular file modes, ACL result and error, size and change
  times as applicable. Only nil ACL with fresh ENOENT qualifies under
  Ssn 135–140. Preserve disjointness in both directions and absent state
  recheck. Distinguish legitimate cooperating credential rename requiring
  new validation from permanent observed authority loss. No path repair,
  competitor deletion or inference about unobserved loss.
* Separate failed bind, election, publication, readiness, service, storage,
  queue, wake pair and thread startup including partial construction.
  No readiness on failure. Cross 127/128/over-capacity admission, completion
  credit exhaustion, double loan, saturated and failed wakes, body and
  writable handback, stale incarnation/index/generation/ticket, physical
  reuse, timeout, cancellation, accepted logout, stop and fatal listener
  drain with applicable queued, parked, worker and returned cuts. Exactly
  one owner, one outstanding job per connection, no close/reuse while
  borrowed, no reactor storage wait. Return credits, drain, join before
  free, then A cleanup order, including close failures and cleanup-pin
  precedence. Preserve health and incumbent usability where live.
* Cross both finishes with failure before insertion, after insertion,
  staging, first and resumed delivery, and crash at each durable boundary.
  Successful abort cleanup removes only the new hash. Distinguish absent,
  busy, failed, uncertain and substituted DB, retry before issuance and on
  drain, eventual success and unresolved debt. Retain only the bounded
  deletion key, block issuance while unresolved, preserve bystander and
  committed credential changes. Crash rows count until expiry without
  adoption. Logout deletion failure remains retired. No clean-abort
  credit for unresolved cleanup.
* For each reachable allocating path require independent literal failure
  at first through last allocation and a healthy end control. Include
  reserve, growth, partial append, copy, staging, handoff and cleanup
  failure paths. Record move and cleared source, original allocator and
  size, release once, no borrowed escape, wipe header, cookie, ceremony,
  body, CSRF and frame on all exits. Exact sites, dynamic occurrence
  counts and indices await reviewed source and independent observations.
  A generic allocation label closes none.

## installed_matrix

M 7–15, 128–150, 188–216 and Ssn 14–22, 189–197, 235–262,
324–385, 760–794. These are future acceptance observations only.
Require a relocated installed CLI with no sources or PATH helpers, private
HOME/XDG and disjoint roots, independently confirmed foreground owner,
exact listener and origin, pinned disposable offline headless browser,
synthetic authenticators and isolated profiles. Restrict traffic to that
listener, no other ports, redirects, extensions, external services or
visible desktop. Browser headers must be genuine. Keep fixture, executable,
browser, harness, packed asset and reducer identities separate.

* Preserve actual CLI invitation issuance, scrub, registration, sign-out,
  returning explicit login, status and logout. Include both algorithms,
  wrong origin, replay, expired session, cookie swap, durable CLI key and
  user revocation with active second key, malformed and oversized frames,
  exact and one over each applicable cap, delayed prompt/finish/error/
  finally, pagehide, restore, disconnect, owner replacement, stalls,
  healthy next connection, credential and session publication cuts,
  allocation failures and cleanup. No automatic effect retry. Require
  uncertain enrollment or unconfirmed logout on applicable loss.
* Cross both isolated profiles sharing one instance ID, no grant, stale
  row and delayed selection with both account reads and denied writes.
  Include anonymous, invitation, registration, verified login, revoked
  and expired contexts. Check exact requests, DOM, masks where applicable,
  no protected rows or details, zero C reads, ordinary fallback, writes
  and instance dispatch even after verified login. Positive discovery,
  masked detail, selection, cross-profile and stale-row semantics remain
  open for C. Preserve independent ordinary-client access and A acceptance.
* Freeze exact method, URL, ordered body fields where required, same-origin
  mode and credentials, redirect error, no-store and no-referrer, DOM and
  durable before/after observations. No script access to Set-Cookie, no
  persistence or spending next. Require zero canaries in diagnostics,
  history after scrub, storage, artifacts and captured evidence. Preserve
  the limits on prior history, immutable strings and offline pixels.
* Preserve three distinct exact IDs within this family. **wireClean**
  requires byte equality of localhost body and marked slice to packed
  inputs, exact Content-Length, UTF-8 HTML, close, nosniff, DENY,
  no-referrer, no-store, body 1…15,360, header ≤1,024 and total ≤16,384.
  Recompute each inline SHA-256 from wire bytes as the sole source for
  its directive, connect-src self, default-src, base-uri, form-action,
  frame-ancestors and object-src none, no unsafe exceptions. Observe
  execution and styling. **wireScriptByte** and **wireStyleByte** each
  specify a fresh independent clean copy with one syntax-preserving byte
  difference only in the named block and identical headers. Require the
  matching CSP violation, absent execution with style intact or absent
  styling with execution intact respectively. Blank output or parse
  failure gives no credit. These do not replace M 136–150 asset controls.

## Join ledger and remaining obligations

M 23–38, 70–74, 169–175, 188–206, 218–238 and Ssn 673–795.
Give each joined history its own ordered cut list and references to exact
case, step and projection rows. Match route, incarnation, connection
index, generation, request ticket, attempt ordinal and cut, plus applicable
ceremony ID, challenge, kind, subject, credential, hash, slot, deadline,
frame identity and offset. Preserve separate browser intent identity and
receipt ordinal. Require real launch from empty tables, admission and
complete frame, S to H transfer, B consumption once, matching loan on
every continuation, B proposal to P fenced effect and actual result back
once, H handback, then settlement and cleanup. Match reservation,
insertion, promotion, retirement, debt and deletion to the same hash.
Never seed a staged response to claim a joined send failure.

Require separate joins for registerOptions, loginOptions, enrollFinish,
loginFinish, mappedStatus, signedOut and logoutAck, including first and
resumed loss on each, and abort through cleanup retry for each finish.
Include actual preceding options, take, verification, commit and insertion
where applicable. Mark unrelated cuts explicitly. Reject missing producers,
duplicate consumption, mismatched tuples, reordered effects, unexplained
stutter and refusal before the intended cut. V independently observes
lost, truncated, delayed, cancelled and fully validated receipt, including
full bytes followed by failed server release. Neither receipt nor server
completion proves the other. A subsequent refusal clears unusable state.

The contracts do not supply a complete raw syntax corpus, all combined
fault precedence and HTTP bodies, exact DOM strings, exact synthetic byte
fixtures, all absence-only lock paths, concrete barrier hooks or complete
family cardinalities. The format, extra histories and census above are
review proposals. Resolve unspecified literals and reachability against
independently reviewed contracts before credit. Keep exact production
anchors, dynamic allocation indices, installed identities and wire offsets
open until their sources exist. Never learn an expected value from the
implementation under comparison.

Preserve the independent A fixture, launch projection, ledger and replay,
all five formal inventories, proofs, bounds, controls, refutations and
mutation divergences. Binding exhaustive verification remains without a
verdict. Keep current typed native comparisons from init, packed V in both
JavaScriptCore and offline headless, joined native observations, asset
reproduction and installed acceptance separate. Preserve package and
importer checks, fatal bad-memory tests, address and thread sanitizers,
safety, package boundaries, check modes, migration ledger, default and
release web gates, existing exact inventories and independent reviews.
Only the coordinator owns verification, complete logs and final exits.
Full integration remains separate. No checks were run for this design.
