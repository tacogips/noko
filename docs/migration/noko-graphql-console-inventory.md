# Console selection and overview

First design for the prepared candidate at `87cbcbec`. Independent Neon
approval is pending. Only Neon revises this design. All checks remain open.
Extend [console observation](noko-console-observation.md) and
[instance authority](noko-instance-console-authority.md). Keep their
publication, admission, receipt, masking and retirement rules.

## Source check

At `a5e62e1a` under `crates/services`, see `noko-graphql/src/schema.rs`,
`schema/profile_schema.rs` and `console.rs`, plus `noko-server/src/console.rs`.
Both full app and serve-browser SDLs expose these non-null queries.

| Query | Result | Selection |
| --- | --- | --- |
| consoleInstances | ConsoleInstanceListPayload | profile revision items |
| consoleInstance(identity: String!) | ConsoleInstancePayload | profile revision item |
| opsOverview | OpsOverviewPayload | profile revision instances workflows workflowsTruncated runs runsTruncated |

The first and last take no arguments. Authenticated Read precedes the
provider. Detail searches the complete instance snapshot by exact string
equality. Only item is nullable at payload level. Preserve all nested names,
types, nulls and non-null list elements in the observation contract and SDL.
The Rust host preserves publication order and calls the overview provider
anew. It imposes no pagination. Pin the combined selection in
`noko-server/tests/integration/console.rs` and the anonymous and bearer POSTs
for `{ consoleInstances { profile revision } }` in `phase6_domains_http.rs`.

All three findings hold in this checkout. `console_boot` decodes one v1
stdin definition. `console_publish` binds three singleton arrays to the
reader. `console_project` loops over definitions with the same sample,
allocates one workflow and uses zero or one run with the launch runtime ID.
Only overview consults fd 3. The pure two-row capacity and exact `cv.find`
do not establish durable coverage. The existing CLI tests require the v1
wire, including a path-shaped String miss, single-root execution and
generic resolver failure. Preserve them.

## Authority and publication

**Invariant** Every successful value is a projection of one accepted
publication restricted to its immutable grant. Every emitted run joins
exactly one visible instance and one verified workflow. Changing valid
ungranted rows alone leaves all results, errors, order, cursors, flags and
revision unchanged. Refusal publishes nothing and changes no durable state.

Keep the exact Darwin `workflow serve --generation G --runtime N --store ROOT
--console PROFILE` route. Decode v1 only as its original single binding and
optional designated receipt. Convert it to the shared collection projection.
It never authorizes enumeration. No fallback between versions.

Add an explicit v2 private launch frame. Retain the console-read scope,
profile, G, N, rotated bearer and private pipe checks. Bind ROOT as the
instance target in this version only, one project or user scope, a bounded
unique allowlist of instance IDs and permission for their local histories.
N still binds the reader and confers no other session access. Require fd 3
for v2 host evidence. Empty membership grants nothing. No wildcard, client
target, ambient discovery or grant expansion on refresh. Validate the entire
grant before READY or storage. Preserve Host, unique bearer, generation,
principal identity, queue, start, confirmation, deadline and one read ticket.
Reject bad operations, selections and arguments before dispatch. Denial
causes zero store, controller or parent inventory calls.

Use the existing private request and a versioned reply on each authorized
v2 read. Bind profile, partition, G, connection ordinal, operation and
publication revision. The parent specifies reuse or an explicit load with
the complete authorized membership, expected row revisions, selectors,
plan digests, safe source and launch metadata and stable controller bindings.
Membership must match the live intersection of the grant and store on load.
Require fresh observations even on reuse. Only overview needs graph and
operation evidence. Use strict counted records, existing 16 KiB frame and
domain limits, checked sizes and exact end. Reject excess, stale, missing,
malformed or unsolicited evidence. Fence a desynchronized pipe.

1. In `console_inventory_darwin.odin` use `instances.execute` with List and
   `all` for one committed Hako SQLite partition image. Intersect before
   counting, joining or paging. Ignore tombstones. Never concatenate reads
   of changing pages. Copy only authorized identity, name, both scopes,
   workflow binding, row revision and environment names. Wipe private
   scratch and call `result_release` once. No SQL, repair, Turso or second
   definition store. The owner treats an absent image as empty. Require
   explicit matching empty load evidence for that case. A missing expected
   row, unsafe root, corrupt image or read error fails the load.
2. Validate lists before indexing. Require exactly one metadata and
   controller record per full key, no extras, aliases or shared handles.
   Compare workflow scope independently of instance scope. Resolve auto
   explicitly. Reject ambiguous sources. Cap v2 at `instances.PAGE_LIMIT`
   granted keys with a named domain bound checked against the owner.
   Replace the two-row ceiling without weakening existing validation.
3. Under the generation mutex capture the actual reader and ticket.
   Attribute that sample only to its bound key, if any. Other samples must
   come from independently bound real host controllers through the trusted
   parent. Require stable owner, matching key, generation and valid counters.
   Only an observed inactive controller yields stopped. Never infer it from
   absence or run state. Preserve exact status details, decimal generation,
   admission, counts, sorted names, eight-star mask and required true or null.
4. Do slow work outside the mutex. Recheck ticket, owner, publication,
   deadline and retirement before committing and releasing. First load
   accepts zero. Replacement requires strictly greater signed GraphQL Int
   revision. Reuse cannot change definitions. Keep prior data until explicit
   successful refresh, including across a store edit. Refuse a failed load
   without answering from stale data. Swap complete owned values only.
   Retain through last reader, settle once, free partial allocations, fence
   before join and wipe grants. Preserve close, expiry and late finish rules.

## Overview and deterministic selection

For each visible key call `instances.execution_transact` with write false,
one shared Root_Pin and a visitor returning no change. Copy required fields
before return. Never reenter the store. Check live row and binding against
the publication. Use current selected source and its revision and instance
digests, compile and admit through flowplan and verify summary, entry,
steps, node references, transitions and joins. Release the plan after copy.
Require parent evidence for source metadata and graph details the owner
cannot supply. Conflicts, unselected plans or unsupported graphs fail
overview. List and detail remain independent of overview failure.

Use nonretired history from that key. Ignore the global session allocator.
Join by session, admission revision and selected digests. Check the actual
per-session store using the instance CLI's root convention, `runhost.session_read`,
receipt revision and chain. Require `pinned_observe` agreement for settled
records as in `list_instance`. Derive decimal sessionId from each record.
Require fresh parent update time and activity, valid step membership and
receipt-consistent status. Terminal runs have no current or active steps.
Fail unsupported active bindings or historical plan drift without sufficient
evidence. Never invent time, activity or an empty history. Recheck relevant
rows, selection and history after slow reads. Reject concurrent drift.
This is a correlated observation across owners without distributed atomicity.

* Order instances by identity bytes. Detail searches all authorized rows.
  Hidden and absent identities give identical null item with profile and
  revision. A valid empty publication gives empty lists and false flags
  with complete empty overview evidence.
* Key workflows by resolved scope, source ID and workflow ID in byte order.
  Multiple instances may reference one identical graph. Emit it once.
  Reject duplicate graph records, conflicting digests, duplicate session
  IDs across keys, duplicate edges with identical descriptors, broken
  references and repeated keys even beyond a page. Equal labels, shared
  workflow IDs on different sources and multiple sessions per key are legal.
* Keep the no-argument list complete. For v2 add optional list arguments
  `after` String and `limit` Int plus `hasMore` Boolean on the list payload.
  Null means omitted. Require a canonical identity cursor, exclusive byte
  comparison even for a missing key, and limit from one through PAGE_LIMIT,
  default maximum. Use the last returned ID to continue. Compute hasMore
  from one more visible key. Past end yields an empty page. Restart paging
  on revision change. No client filter affects overview.
* Include all visible instances and their unique workflows. Order runs by
  decreasing numeric session ID. Take the first PAGE_LIMIT across keys
  after validating membership and uniqueness. Derive truncation from actual
  authorized overflow and preserve verified host truncation flags. Require
  complete coverage of the returned prefix. Never count hidden rows or use
  truncation to excuse missing evidence. Enforce existing step, output and
  runtime limits. Fail oversize results without partial success.

## Registration and remaining differences

Keep validation, joins and page decisions in pure `consoleview`.
`consolehost` owns frames and admission samples. New `consolegraphql`
owns reusable typed query descriptors, input decoding, authorization and
one projector with a borrowed principal and typed read callback. Return
mountable fields and object types with stable caller-owned storage. Reject
registration collisions before mutation. Copy results into the request
arena. No CLI, storage or controller imports in the GraphQL package.
Compose owners in main. Use pinned execution for both versions. Exercise
registration from an external consumer. General multi-family `/graphql`
composition remains downstream.

Rust supports combined roots and both host profiles. This mount retains
single unaliased queries, local generation authentication, bounded grants,
explicit refresh, deterministic order and the v2 paging extension. Expose
scope and workflowScope on v2 as required by instance authority. V1 remains
parent-only. Local Compute selections, numeric sessions and parent-attested
controller, source and time evidence limit parity. Stored configuration
does not supply arbitrary required environment resolution. Preserve absent
resolution as empty. No provider or external fleet discovery.

Rust denial is UNAUTHENTICATED with `authentication required`. Preserve
transport 401 and pinned validation and authorization boundaries. Rust
unavailability is CONSOLE_UNAVAILABLE with `console unavailable`. The
current `graphql/types.odin` Resolver_Error still has only None and Failed.
Assert null data and RESOLVER on this path. Keep exact domain error parity
open. No response rewriting, vendor edit or relabeling engine errors.

## Acceptance plan

1. Prove in pinned Lean over arbitrary keyed lists that accepted selection
   equals the ordered authorized intersection sliced after the cursor,
   contains each key at most once and is invariant under hidden additions.
   Prove duplicate rejection preserves the prior publication. Cover empty,
   exact boundary and overflow. No admits or added axioms. This excludes
   IO provenance and native memory.
2. Model grant, load, reuse, detail, page, overview, refresh and retirement
   in Quint. Record init and every input. Replay deterministic success and
   refusal ITF witnesses from a separate Odin consumer through production
   decisions using inputs alone. Compare rows, flags, state, reasons and
   effects at every step. Require real divergences for dropping scope,
   taking one row, paging before filtering, accepting duplicates and stale
   completion. Retain seed and shrink a failing regression under tests.
3. In checked and speed builds drive actual CLI create, reload, run and
   executions against private SQLite. Reopen between calls. Serve with
   real pipes and authenticated loopback POSTs. Compare decoded nested
   responses to CLI and confirmed receipts for two workflows, two sessions,
   live and stopped controllers, both detail orders, a shared workflow
   and a third key. Vary names, scopes, counts and IDs. Split the Rust
   selection across calls and assert combined refusal. Exercise variables,
   masks, transitions, flags, page boundaries and missing detail.
4. Change only hidden data and compare responses. Test empty, deleted,
   cross-profile and same-ID other-scope rows. Exercise failed and newer
   refresh without restart, changing runs at fixed revision, missing and
   corrupt evidence, bad receipts, repeated frames, blocking retirement,
   closure and reopening with rotated credentials. Reject invalid grants,
   arguments, mutations and wrong principals with zero downstream effects.
   Compare reopened state after refusal. Scan all outputs for private
   sentinels. Require allocation failure, cleanup and bad-memory fatal in
   both modes. A canned parent alone cannot establish acceptance.
5. Preserve all historical tests, counts, mutants and dependency guards.
   Check imports transitively and private access from outside. Add
   `verify:graphql-console-inventory` to normal mise test dependencies.
   Verification owns the supplied diff and manifest checks and that gate
   alongside `verify:console-observation` and `verify:instance-console`.
   Coordinator owns the full suite. Use pinned foreground tools, private
   synthetic fixtures under the AGENTS build root and generated material
   under `.raven`. Require final exit status and complete log path per gate.
   Neon reviews hardcoding, readability, product behavior and proof and
   test integrity independently. Report remaining gaps separately.
