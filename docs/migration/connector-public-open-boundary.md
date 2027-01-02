# Public connector client construction

Design against `8b2823e9512acd15a05ad87c195113e84e23bd1b`. Source review only.
This proposes a source migration for F3 and F1 in the
[shipping inventory](connector-shipping-source-inventory.md). **Review the
Threads account provider alone first.** Its two production constructors
omit the optional peer. The ordinary Threads driver supplies a peer to
a different client. Changing the shared effects context first would require
changing that driver, the X executables, Meta and every other effects peer
in the same increment.

## Compatibility decision

Keep [connector base §9](noko-connector-base.md), the transport API and
the inventory's three source predicates literally. Keep every supported
command, build selection, input grammar, denial, fixture observation,
offline journey and real external API operation. The host owns authority.
No argv, environment, config, saved value, plugin, ticket, control frame or
provider response can choose a shipping initializer or alter transport
options. Existing separate endpoint and public web policy stay separate.
Do not change Gmail's one exception.

The six exported connector fields and two procedure parameter types are
real Odin source interfaces. Their optional values select how a client is
initialized. The repository contracts require that ability for independent
ordinary consumers. I found no requirement for a stable binary layout or
those literal connector field spellings independent of the callers. Their
literal declarations in shipping source violate §9. Propose replacing them
**with their callers**, preserving omitted and nil arguments, under explicit
source compatibility review. This breaks unmodified nonnil source callers.
Inventory keyed and positional literals, field reads, resets, copies, proc
values and generated/staged consumers again at integration. Require a compiled
and exercised replacement for each supported use. An additional pinned caller
or an immutable signature without a reviewed migration blocks that slice.
Do not claim backwards compatibility from compilation of the CLI alone.
The [reply split](cli-reply-split.md) has an explicit placement and signature
contract and needs its own superseding review.

Keep `transport.Options.test`, `Test_Setup`, `Test_Grant`, all five callbacks,
`client_open` and `client_close` unchanged. No alias, inferred options
field, opaque setup cast, reflection, conditional public layout, second
implementation, forwarding executable or hidden ordinary fixture factory.
No dependency from Odin into tests. Genuine external fixtures own their
concrete peer and import production packages. Tagged tests remain tests.
No scan of a prepared copy can attest to shipping sources.

## A. Threads provider, independently deliverable

Change only `odin/connectors/thread/provider_darwin.odin` in production.
Use existing imports. In `Provider_Context` replace just `test` in place
with `opener: ^Provider_Opener`. Follow the synchronous callback contract
of `github/registry.odin`, without importing GitHub. Keep this type local
to the owning package for A so the transport source, staged transforms,
shared contract and all unrelated consumers stay untouched.

```odin
Provider_Opener :: struct {
    ctx: rawptr,
    open: proc(ctx: rawptr, client: ^transport.Client, hosts: []string,
               allocator: mem.Allocator) -> transport.Code,
}

@(private)
provider_client_open :: proc(opener: ^Provider_Opener, client: ^transport.Client,
                             allocator: mem.Allocator) -> transport.Code {
    hosts := private_hosts[:]
    if opener == nil {
        return transport.client_open(client, {hosts = hosts}, allocator)
    }
    if opener.open == nil || opener.ctx == nil {return .Invalid_Request}
    return opener.open(opener.ctx, client, hosts, allocator)
}
```

In `provider_get` substitute only
`provider_client_open(p.opener, client, context.allocator)` for the open
expression. The old default is evaluated there. Nil means the original
hosts-only route. A present binding always requires both members. A failed
peer initializer stops its caller before invocation, never yielding a nil
binding to use instead. Neither a missing member nor an open error permits
a second attempt. The zero provider still lacks an active gate.

The callback is trusted linked code, outside the input boundary. It cannot
be made safe for arbitrary plugins by checking a ready flag. Accept only
reviewed bindings. Production binds nil at construction. The fixture callback
casts ctx to its own stationary **driver owner**, checks the expected singleton
and owner readiness, then returns exactly
`transport.client_open(client, {hosts = hosts, test = &owner.setup}, allocator)`.
It receives no token, target, credentials or request. It may neither edit nor
replace hosts, retain the client, set endpoint or any_host, close, retry,
perform a request or merely report success. Verify the actual binding and
option identity in tests. Keep the original `[1]string{spec.HOST}` storage
in `private_darwin.odin` and `graph.threads.com` throughout. Grant addresses
affect dialing only. Keep TLS name, Host, public address checks, redirect
and credential checks at each hop in transport.

### Call chain and failure order

* `cmd/noko/thread_account_darwin.odin` lines 122 and 262 construct by
  gate only. Keep both literals and the two registrations of
  `&provider, threads.provider_verify, threads.provider_refresh`. Keep the
  previous provider restore on login/refresh and clear after the private
  credential call. The token sink at 183 still obtains missing expiry via
  `verified_expiry` and the same verifier before guarded storage. Retain
  private packet bounds and wipe, role, approved app binding, matching client,
  lease, generation and hook input checks. No fixture path in either host.
* Keep active plus deadline, nonrecursive gate while locked, issuer, kind,
  token and app checks. Webhook verification remains local. Application and
  bearer verification use the original sealed `/v1.0/debug_token` request.
  Keep path plus question-mark check, signed origin form and secret creation
  before open. Inactivity gives Cancelled, malformed input Invalid_Request,
  open failure its precise code with zero attempts and Not_Sent. Recompute
  time left **after** opening. Expiry there gives Timeout. Keep GET, 64 KiB,
  one attempt, foreground admission and before-send checks, sealed target,
  200 and exact object, app, type, subject, expiry and scope checks.
  Preserve false on failure and verified expiry reset and future check.
* Refresh uses the same helper for sealed `/refresh_access_token` with
  `th_refresh_token`. Keep Failed for Not_Sent, Rejected for other failed
  deliveries or rejected decoding, original 512 KiB wiped scratch, positive
  checked expiry addition and publication of a copied secret only on success.
  Preserve existing failure values of the surrounding account operations.
* `tests/socialnative/thread/driver/thread_darwin.odin` seeds through its
  own verifier, constructs `effects.Context`, then `native.Host{&env, &ctx}`.
  Its exchange and ordinary operations still use private_call or shared
  effects. Neither this driver nor `thread/private_darwin.odin` changes in A.
  Its success cannot establish provider coverage.

### Paired evidence for A

Add a focused `#+test` `provider_open_darwin_test.odin` in thread and
a separate ordinary consumer under `tests/socialnative/thread/provider`
with a private TLS peer script. Keep the existing four spec selections,
thread-probe, thread-cli and thread-refusals unchanged. Require the new
tests and driver independently in the coordinator's acceptance record.
No new command mode or edit to the existing driver grammar.
Select exactly `connector_thread.provider_open_preserves_authority`
from the new file per check mode under the offline profile. Build the
ordinary consumer separately with no test defines. Run its peer under
the social loopback profile with one ephemeral 127.0.0.1 TLS listener,
a synthetic graph.threads.com certificate, one grant, a zero-answer
resolver and private cwd. Reuse that peer for both provider paths.
Require one positive observation for each path, then drain, shut down,
join and reap on failure as well as success.

1. Exercise the private helper with nil, locally without performing IO.
   Inspect ready, the same host backing, exact count and value, nil test
   and endpoint, any_host false, then close. Use a recording owner for
   client pointer, host storage, allocator procedure and data, open count
   and code. Verify actual options point to its sole setup. Reject nil
   members, nonloopback grant, zero port and injected open error. Test a
   real open followed by injected failure for unwind. Require no fallback,
   send, second initializer, altered expiry or result publication on refusal.
   Exercise inactive, bad path, expired gate and cancellation before send.
2. From an ordinary import invoke provider_verify for app and bearer,
   verified_expiry and provider_refresh with synthetic secrets. Require
   exact ordered sealed query encoding at the peer, fixed Host and TLS
   identity, expected opens, actual dials and admitted writes, successful
   decode and owned result cleanup. Include local webhook with zero opens,
   mismatched app/client, wrong subject/scopes, stale expiry, bad CA/name,
   missing grant with zero-answer resolver, rejected reply, malformed JSON
   and dropped connection. Distinguish pre-send failure from uncertain
   delivery. Assert zero unexpected requests and no secrets in diagnostics.
   Mutate host, allocator, setup, return propagation and fallback separately.
   Each must fail its corresponding observation under confinement.
3. Compare to the immediate parent. Expect removal of exactly the one
   setup reference in thread/provider, no new scan finding, no changed
   grant count, imports, production paths, loads or links. Against this
   parent that leaves 20 failing files, 27 setup and 7 grant matches in
   loop one. Calendar still leads. Check the new tagged dependency in test
   exports separately, including any importer selecting dependency tests.
   Compare all 14 launch graphs and exact edge union, expecting no ordinary
   CLI change. If a selected test graph changes, stop for independent
   [graph review](cli-browser-graph-review.md) and exact pin review.
   Reconcile changed service source snapshot bytes independently.

### A only — launch the provider fixture on Darwin

At `20c1ce4df` the reported offline pass leaves the physical peer open.
With the social loopback wrapper around `thread/provider/peer.py`, the
first `certificate` call to X's `isolated_run` failed applying the second
Seatbelt policy (`sandbox_apply: Operation not permitted`). No certificate
or provider verdict follows. Moving only OpenSSL outside would leave the
same nesting at every driver call. Retain that failure and its original log.

Use the fixed foreground dispatch of `tests/native_completion/social/x.sh`
(`run_x_probe`, `clean_env`) for the **launcher only**. Run the existing
peer command once with pinned Python, clean private environment and cwd,
umask 077 and assertions enabled, outside the outer wrapper. The ordinary
launcher never creates, inherits or handles a network socket, loads TLS
keys, serves requests or runs provider code. Move the entire listener side
of `exercise` into one independently sandboxed Python child. This is the
confined peer parent of the existing server thread. OpenSSL and each Odin
invocation are its siblings. Each real role enters its own policy once,
before executing role code. No child launches another sandbox. If that
topology is unavailable, fail closed.

**Smallest unit.** Change only the private Python fixture under
`tests/socialnative/thread/provider` and add focused fixture controls there.
Keep `peer.py DRIVER --work-root ROOT [--openssl TOOL]`, the ordinary Odin
binary, all its arguments and observations, and the final success line.
Use a fixed sibling `listener.py` importing the same immutable `CASES` and
`Peer` from the reviewed fixture directory. Use isolated Python with
explicit trusted imports, no cwd search. Remove the fixture's dependency
on X's launch function. Leave X, social dispatch, validators, profiles,
production, tagged tests and build recipes untouched. The acceptance
coordinator supplies only the verified absolute build output, private
work root and pinned tool (default `/usr/bin/openssl`). Check identities
against the trusted run inputs before launch. Keep tools and sources
outside child-writable directories. Reject substitutions, symlink escapes
and nonprivate roots. No shell, ambient flags, profile argument, command
channel, caller-selected case or fallback.

Private Python interfaces (raise on failure, no optional success value):

```python
def exercise(driver: Path, root: Path, openssl: Path) -> None: ...
def certificates(openssl: Path, root: Path) -> None: ...
def start_listener(root: Path, ends: tuple[tuple[int, int], ...]) -> subprocess.Popen[bytes]: ...
def listen(root: Path, ends: tuple[tuple[int, int], ...]) -> None: ...
def run_case(driver: Path, root: Path, port: int, case: Case) -> None: ...
```

* Construct policies locally from fixed rules. Start **each** with the
  complete `social/runner.sh:sandbox_profile` denials using the account
  database's login home, JSON-quoted canonical paths, both Keychain
  locations, real .noko, mDNSResponder, mDNSResponderHelper, networkd,
  securityd, securityd.xpc and secd. Preserve deny-network by default.
  X's `tests/socialnative/x/probe.py:isolated_run` alone omits the DNS and
  networkd lookups previously denied by inheritance. Match its deny-write
  and sole private subtree exception for each tool and driver, disjoint
  from protected paths. Give only the listener the existing `social.sh`
  loopback profile, further restricting writes to its own scratch. Keep
  private HOME/TMPDIR/TMP/TEMP, clean XDG paths, fixed PATH and locale,
  empty stdin and closed unrelated descriptors. Use absolute
  `/usr/bin/sandbox-exec -p` with one complete policy per invocation.
* Generate the same three fresh pairs sequentially offline in private
  certificate storage, with unchanged req arguments, subjects, SANs,
  key size, validity and file checks. Reap each before continuing.
  The listener loads and validates all three chains, serves peer by
  default and wrong-name only for bad-name. Keep wrong-ca trust only
  for bad-ca and wrong-name trust for bad-name. No case can write the
  certificates, listener scratch or another case's home.
* Keep the single ephemeral bind inside `Peer`. Only the fixed listener
  knows the kernel-assigned port and when its observations are armed.
  Avoid a launch RPC or shared mutable case record. Both processes iterate
  the same 21 rows in order. Use one pair of anonymous one-shot pipes per
  row, allocated before spawn. Pass only the ordered (ready writer, done
  reader) descriptors to the fixed listener via `pass_fds` and matching
  decimal descriptor arguments. Validate exact count, distinct open pipe
  ends and directions. No paths or launch choices in these arguments.
  Derive root from the private listener cwd's fixed layout. Close opposite
  copies immediately. No tool or driver inherits any pipe or listener.
* Before starting the worker, check AF_INET, 127.0.0.1 and listening
  status and capture the port from `getsockname()`. Start the worker once.
  After each `begin(case)`, send `b"R"` followed on the first row only by
  that port as two big-endian bytes. Close the row's ready writer.
  Require exact length, tag and EOF from that
  dedicated trusted writer. Pin the decoded port once. No port from
  stdout, files, client traffic or later rows. Refuse anything except
  `type(port) is int` in 1–65535 before interpolation. Never probe the
  listener with a readiness connection.
* Only after readiness and a live listener check, launch exactly
  `(driver, trust, str(port), case.name)` in the fresh 0700 case home.
  Add only X's outbound TCP `localhost:<port>` rule for `case.dial`.
  Webhook, mismatched-client, missing-app, refresh-wrong-client and
  missing-grant still receive the real numeric argument with **no**
  network permission. Preserve the 20 s child timeout, zero status,
  exact `b"provider case passed\n"`, empty stderr and all raw and encoded
  secret checks. Only after reaping and validating this child write
  `b"D"` and close. The listener requires that byte and EOF, drains and
  finishes this exact case before the next begin. Keep all accept, SNI,
  handshake, wire, reply, failure and inter-case checks in that process.
  No observation is reconstructed from exit status. After the last drain,
  shut down, join, close and recheck failure before listener exit zero.
  Only after all rows, clean listener exit, empty listener output and
  successful cleanup print `Threads provider peer observed 21 cases`.

**Ownership and limits.** The launcher owns the temporary tree, every
direct child and all untransferred ends from acquisition, including partial
setup. Use monotonic deadlines, exact short-I/O loops handling EINTR and
bounded concurrent capture (fail on overflow, never echo arbitrary bytes).
Keep 20 s per OpenSSL and driver, 5 s socket timeout, 8192-byte header,
0.05 s poll and 8 s drain. Bound initial readiness and each next readiness
by 20 s, done by 25 s and final exit by 20 s, all clipped to any shorter
enclosing deadline. Monitor peer exit during driver execution. On any
failure, cancellation, extra byte, premature EOF or timeout stop launching,
close outstanding ends to wake the peer, stop and reap the active driver
or tool. The listener always attempts drain, shutdown, worker join and
socket close in cleanup, including failed startup (never wait for an
unstarted worker). Allow at most 20 s for graceful teardown, then terminate,
kill after 2 s if necessary and wait for every owned PID before removing
only this run's tree. Forced exit, failed close, unconfirmed reap or
incomplete log cannot pass. Keep bounded redacted role, row and status
receipts separate from success output.

**Evidence still required.** Compare effective rules to both source
profiles. Adapt `tests/native_completion/social/test_x_sandbox.py` controls
to the actual launch paths in separate synthetic runs. Require physical
Darwin TLS success at the assigned port, permission denial at a second
live loopback listener, offline denial even at the assigned port, in-root
write success and outside-write denial. Check listener confinement and
all protected path and service rules without accessing real data or live
services. Refuse unavailable Seatbelt at each role, malformed ports
including bool, wrong or extra pipe bytes, early death, stalled worker,
partial spawn, leaked descriptors, unexpected connections, altered
receipts and secret output. Verify bounded cleanup and no later launch
on failure. Run the unchanged real 21-case sequence separately, including
both TLS refusals, cancellation and zero-dial cases. Retain every A control
above and the full acceptance ledger below. Record exact inputs, revision,
terminal status and complete log path separately for each coordinator run.

The one-shot barriers preserve the existing synchronous begin/run/drain/
finish order. No independent case selection, retry, recovery, shared
transition state or exact calculation is added. Ordinary fixture and
failure tests suffice. A reusable asynchronous launch protocol, concurrent
case ownership or recovery would require separate invariant and Quint
review before implementation. No new Lean obligation here.

## B. Shared consumers and the X reader

For the next multi-package use, put the same two-member struct in
`transport/transport.odin` as `Client_Opener` with native `^Client` and
`Code` names. Add the single operation

```odin
open_for_hosts :: proc(opener: ^Client_Opener, client: ^Client,
                       hosts: []string, allocator: mem.Allocator) -> Code
```

Use exactly A's nil, invalid and dispatch branches with the caller's hosts.
Keep the hosts-only call private to that implementation. Do not change or
wrap the existing client_open declaration for staged consumers. Migrate
A's field and new consumer to `^transport.Client_Opener` in this same review,
retiring its local type and delegating the private helper to open_for_hosts.
No parallel contract or compatibility alias. Recheck A. If combining A and
B before publication, introduce the shared type once. Do not merge that
larger dependency change into A's independent evidence.

For every field below substitute `opener: ^transport.Client_Opener` in the
same slot. Preserve nil for all previously omitted production fields.
Replace only the initialization expression at each sink. Keep validation,
call order and cleanup in its owner. A copied effects context borrows the
same binding independently of `user`, which can change with the operation.

| Old source and consumer | Required behavior |
|---|---|
| soceffects/contract Context.test_transport → session.exchange | After stream consistency, family and X upload checks, live authorization and paired authorization, use session.hosts[:] containing wire.authority and the existing allocator. Error returns empty response, exact code, entered false. Keep wire digest, file freshness, auxiliary header, stream and first-write gate. |
| thread/private.private_call | Use w.ctx.opener, private_hosts[:] and a after digest and private_allowed. Preserve exact failure code, remaining deadline, sealed/plain choice and cancellation. Independent of Provider_Context. |
| youtube/youtube read | Use call.ctx.opener, singleton spec.ORIGIN and the existing local a after lease, budget, digest and read admission. Preserve Unsent on open failure, before-send and post-read checks. Audit arena backing for cross-thread use before acceptance. |
| metamarketing/host Host.test → call_context | Forward h.opener with the existing broker, anchor, review, fault and post-claim bindings. In reconcile_darwin at 182 clear opener, post_claim and fault on the local copy exactly where cleared today. Keep review semantics. Never use clearing as recovery from open failure. |
| metamarketing/provider Provider.test → verify_login | Forward setup.opener separately into verification Context. Keep gate, cancel, sealed debug target, supplied debugger credential and read_pages limits. Shipping verifier in connector_metamarketing stays gate/cancel only. |

### Atomic consumer set

Migrate the following with Context. Use a stationary owner with the existing
setup in each fixture, or a typed borrow of that setup in its driver state.
Keep one setup per existing peer, including deliberate scoped observation
copies. No independent reconstruction from flags. For ordinary external
consumers share a tests-only adapter under `tests/socialnative/clientpeer`
with `Peer :: struct {setup: ^transport.Test_Setup}` and
`bind :: proc(p: ^Peer) -> transport.Client_Opener`. Return a binding
by value to caller storage with ctx pointing at p. Its callback refuses
missing owner/setup and forwards exact hosts, allocator and p.setup to
client_open. Verify family-specific inputs at the driver. Do not impose
one grant per open or require a grant for denial-only fixtures.
Keep package tests independent of this adapter.

* `tests/soceffects/driver/main.odin` and under `tests/socialnative`
  `googleanalytics/driver`, `googlemarketing/driver`, `instagram/peer`,
  `thread/driver`, `tiktokbusiness/driver`, `youtube/youtube_darwin.odin`,
  `xmedia/main.odin` and `x/driver` bind their existing peer at Context
  construction or assignment. Preserve each grant table, CA, port, resolver,
  synthetic clocks, consent, cancellation, saved and fault callbacks.
  Keep Analytics' selected service, Marketing's multi-host peer and separate
  direct OAuth client, TikTok's first-write counter and xmedia's deferred
  clear. `metamarketing/driver` binds Host, retaining the distinct broker.
  Add direct provider coverage since Host alone cannot exercise verification.
* In connector tests keep soceffects processing setup and TLS changes,
  X execution regression DNS guard and execution TLS changes observable by
  reference. Meta plan recovery saves, switches to the TLS peer and restores
  the entire old binding. Test deny-only routing before and after the switch.
  Require exact per-case observations even when the parent fixture reopens.
* The three Instagram command test files share instagram_test_provider.
  Follow the [command fixture precedent](connector-command-opener.md)
  using a tagged transport test owner for the three grants and refusing
  resolver, plus a no-network owner for the private case. Keep the actual
  graph.instagram.com, graph.facebook.com and rupload.facebook.com order,
  validated port, PEM, upload rebind and all six offline selections. Verify
  tagged dependency selection first. No concrete setup in cmd tests, even
  under test defines. Require Matrix, Instagram range, request multiset and
  secret controls. If unavailable, block B before removing the field.

### X driver and F1

In `tests/socialnative/x/driver/main.odin` bind the exact three-grant
setup (api.x.com, api.twitter.com, upload.twitter.com). Keep race installation
on that same object before use. Pass the typed peer explicitly to
`run_saved(environment: ^x.Environment, peer: ^clientpeer.Peer, argv: []string,
a: mem.Allocator)` from its single caller. Use the existing local host copy.
Read the current setup through peer.setup. Only for the existing trailing
`--expect-dials` 0 or 1 bind the local observation copy with its local
counter and dialed callback to that host. Keep the deferred comparison on
every return. Never mutate the parent. Race event descriptors admit only
the existing writer operations. Preserve that exclusion from saved mode.
Keep race_install_callbacks' original ctx forwarding for resolve, sleep,
wall, dialed and first_write_admitted, event order and mapping lifetime.
Bind race_darwin_test's mutable fixture.transport_setup by reference through
its ctx changes. Require all 19 race units, both audit defines, real saved
zero/one dial checks, descriptor and attached controls, independent oracle,
bridge, report and journal checks. Reject a stale setup copy by changing
callbacks after binding and observing the physical request.
Keep the saved reader fixture's separate stream.sample authorization,
exact pinned coordinates, stdout capture and launch commitment. Its
reader_host copy replaces user and authorize while retaining the opener.
The standalone reader below instead exercises a filtered saved stream.

Relocate **the complete external consumer** from
`odin/connectors/x/reader_probe` to `tests/socialnative/x/reader_probe`
in B. It owns a synthetic account, subprocess protocol and private TLS
server, with no shipping caller. Keep package reader_probe, main.odin,
fixture_darwin_test.odin with its tag and probe.py. Rebase both Odin files'
imports to `../../../../odin/connectors/` with the same target packages
including x and x/spec. Bind the single peer via `../../clientpeer`.
Keep one ordinary fixture_env and setup used by both entry and test.
No remaining entry, copy or shim in connectors. Do not merge with x/driver
or its different probe.py. The driver remains buildable without test members.

* Preserve [native completion's X prerequisite](native-completion-tasks.md)
  verbatim in behavior. Keep private directory flags and credentials store,
  setup before peer parsing, bounded SDK stdin with overflow byte and EINTR,
  reader_parse and Invalid before network, decimal port 1–65535 before
  narrowing, private CA, sole TLS grant spec.ORIGIN at 127.0.0.1, no DNS
  fallback. Keep reader_execute_invocation, stream, reader_stream_saved,
  launch and filtered authorization, closed sink and cancellation after emit.
* Keep account_catalog and account_scopes_allow, exact verifier, policy
  version, identity, scopes, empty root and all three literal targets.
  Keep name order with IDs 1,4,2,3,17,16. Keep 1 GiB, 15 requests, 30 s,
  separate 12 s gate and 15 s child timeout. Preserve 1–1000 events,
  1–86400 seconds, defaults 100/30, 1–600000 ms with default and SDK cap
  30000. Require sample lease at 15/8, Conflict at 16, filtered bind at
  10/8 and Absent for other-reader, including invalid bindings and cleanup.
* Review path changes atomically in social/x.sh (units, absolute peer,
  build_once), matrix.json (both sources and only the peer key relocation)
  and test_social.py (X_READER and all derived checks). Preserve peer bytes
  and SHA-256 `947283af9f6f69b753d56353b2b36bf4dd953b2a0e83b184ea119015fffb69e7`.
  Reconcile [CLI selection](cli-test-selection.md) and source inventories.
  Keep x-reader-units with exactly one Successful
  `reader_probe.reader_probe_installs_and_binds_reader_policy` per mode
  offline, x-reader-probe with ordinary x-reader-driver, empty flags,
  absolute --driver, private case cwd containing .raven, loopback profile
  and strict success marker. Require missing, duplicate, stale path, changed
  peer, wrong count/name, disabled assertions and redaction controls.
* Preserve all ordered wire and drained queue checks, synthetic bearer,
  projection, malformed and partial results, encoded pagination, four-call
  timeline, byte-split reconnect, oversize, 403 and sink failures. Require
  zero requests for wrong grant, reversed posts, changed query, OAuth1,
  30001 ms GraphQL, three sample events and refused saved restart after
  one success. Preserve exact status lines and bounded auth-only diagnostics.
  Never report child input, arbitrary stderr or provider data.

Against A alone, B removes the three declaration matches in Context and
Meta plus both setup matches and the grant in the retired probe main.
Expect 16 remaining failing files, 22 setup and 6 grant matches, with
Calendar still first. Count test-source and external-driver changes
separately. Require the moved package absent from ordinary CLI closures
before and after, both new entry selections present, and the shared
fixture adapter reachable only from external drivers. Recheck staged
transport consumers and importers because B changes transport source.

## Further independent migrations

Use B's typed binding for each group. A caller may adapt its existing
concrete fixture while a separate command source conflict remains open.
Such adaptation earns only the connector delta. Never introduce another
setup declaration in shipping. Require a reviewed fixture boundary before
claiming command isolation.

* **Eventchat.** Replace the last parameter of
  `open(c: ^Client, desc: evs.Remote_Descriptor, binding: evs.Digest,
  token: string, a: runtime.Allocator, opener: ^transport.Client_Opener = nil) -> bool`.
  Keep descriptor, token and Telegram checks, copied lowercase c.hosts[:],
  a, token wipe, Slack allocation and close on partial failure. Adapt both
  open and reopen in tests/eventchat_native/driver, events_chat test and
  reader adapter, reply fixture and worker together. Explicit binding wins,
  only nil can use the test fallback, otherwise nil is production. Keep
  Matrix exchange registration. Preserve ticket and credential checks,
  Unknown on fixture failure, one api.fixture.test peer, all six cuts and
  all four ordinary/test × cuts selections including the ordinary sender.
  Hold for reply signature and inert-helper review. No suffix-only fix.
* **Webhooky.** Use `supervisor_open(s: ^Supervisor, endpoint, uuid: string,
  opener: ^tr.Client_Opener, a: mem.Allocator) -> bool`. Keep canonical
  origin and UUID checks, URL allocation, s.hosts[:], false with URL
  release on failure, upgrade shutdown before client close. Migrate
  checkpoint options, relay test injection, relay tests, Inboxproof relay,
  fixture and owner copies together. Reject any injected binding or clock
  in ordinary ees_relay_open. A callback alone cannot attest to the clock
  peer. In tests bind a tagged transport owner with an operation validating
  its actual setup before state allocation and opening from that same
  immutable owner. Require Relay_Verify for test_seconds, https://relay.test,
  exactly one relay.test grant, 127.0.0.1, nonzero port, TLS and roots.
  Reject missing or substituted peer and each mismatch. Preserve descriptor,
  store, current checkpoint, lock, registration, database, deadlines,
  reconnect, cancellation and joins through supervisor_close.
* **Wrike.** Env.test becomes opener. Adapt wrike_offline_open and
  wrike_open_host in connector_wrike and all three wrike_workflow uses.
  Preserve nil in flowproof/replay/publication. Keep NOKO_WRIKE_OFFLINE,
  complete spec.HOSTS, 64 KiB CA bound, clock and both fixture-presence
  checks including mutation.effect_cut. Session opens only b.policy.host
  after live check before acquisition, false on failure. OAuth form_post
  opens only its validated singleton after admission, Invalid_Request on
  failure, retaining bounded detached response before close. Both use
  context.allocator. Test cut disabled on nil and independent open failures.
* **Resend.** execution.Environment.routing becomes opener from
  connector_resend. Preserve NOKO_RESEND_FIXTURE, HOME equality, time,
  optional independent API/download grants and CA handling. Even no grants
  binds the resolver returning one ungranted 127.0.0.1 for refusal.
  api_open retains exact registry host and credential metadata checks,
  family.hosts and every caller's Failed, unavailable or false mapping.
  Anonymous open uses only the validated policy origin host after metadata
  read grant, separate client, no credential, Failed on error. Both use
  context.allocator. Exercise all four grant combinations, wrong pin,
  no cross-origin bearer, no fallback and publication uncertainty.

Keep direct fixture builds and RUNHOST_DRIVER combinations intact. Wrike,
Resend and reply ordinary defined builds need separate reviewed composition
before removing their concrete peers. A tagged dependency cannot serve an
ordinary executable. Keep Docs, OCR, Matrix, private workflows, remaining
command tests, plugin seams, registry and upgrade work in their own ledgers.

## Lifetime and acceptance for every increment

Initialize once in final storage. Client.wipe is self-referential. Never
move or copy an open client. The operation owns client_close on every
acquired or partial client, including callback failure. Ensure failure
paths currently relying on client_open returning zero close any partial
state before returning. Destroy responses using the client before closing.
Keep host arrays and backing strings, binding, owner, grants, roots, callback
data, leases and thread-safe allocator stable through last use, cancellation,
physical guard and worker join and close. Synchronize shared observations.
Destroy roots once, wipe secrets and release original storage with its
allocator. No temporary allocator escapes. Verify the actual allocator at
each site. Hold any unsafe backing for explicit repair review.

Coordinator compares each parent and candidate independently. Keep private
HOME, TMP and case roots, synthetic accounts, clean environment, Seatbelt
denials for real Noko, Keychains, DNS and security services, no network for
offline cases and only loopback for peer cases. Retain the X coordinator's
stricter per-child peer port and offline CLI controls. Refuse unavailable
sandbox, stale evidence, empty selections, early fixture exits and unexpected
dial or write. Require ordinary, tagged, suffix-stripped and dedicated
source exports, dependency and linked checks, every importer, staged
consumer, vet, check modes, fatal bad memory, safety, allocation failures,
address and thread sanitizers for callbacks, cancellation and repeated close.

Apply the [inventory acceptance ledger](connector-shipping-source-inventory.md)
in full, including original source scans, independent injected violations,
plugin and Matrix predicates, graph and service seals, connector counts,
TLS, store, Gmail, mutants and clean controls, Hop rows, refresh witnesses,
seeds and production replay. Preserve the transport count discrepancy as
open until independently reconciled. Record actual earlier failures and
run masked obligations separately. Never subtract known findings or award
an enclosing pass. Require unchanged social plan, dispatch, build identity,
selections, pins and per-case evidence except explicitly reviewed deltas.
No scheduling or validator relaxation. If required path or pin updates
cannot be reviewed, defer the corresponding source move.

These substitutions introduce no state machine or exact algorithm.
Keep existing proof obligations. Only a genuinely new transition system
or exact calculation requires a new invariant or theorem before code.
Coordinator owns all execution and final integration including safety and
the full suite. Record revision, inputs, complete log path and terminal
status per gate. No tests, builds, proofs or replays ran for this design.
