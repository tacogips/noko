# Wrike client ownership and the independent peer

Source proposal at `150a1efce1862668091f49dd8b77539fbf18220e` (H). No
implementation, verification verdict, pin change or authorization. The
supplied bscan140.log observes **a2c15f8e3e236c881c60cda4c13f85a17d71cb85**,
check.py input `ebbfc5f60f89617284c9816e622bb5e9454b1d093baea92fa60b3a7803a0933f`.
It lists 16 files. Normal execution stops at connector_resend. The
collector continued recording violations. It supplies neither a passing
run nor evidence for H or a future integration parent.

## Decision and stop conditions

Preserve [§9](noko-connector-base.md#9-acceptance), the [physical
inventory](connector-shipping-source-inventory.md), [public compatibility
decision](connector-public-open-boundary.md), [command opener](connector-command-opener.md)
and [held C](connector-dedicated-drivers.md#c-wrike-held). The caller
chooses the account, authority, storage, time and operation. Exactly one
initializer per attempted client gets the original singleton and allocator.
Only an absent binding selects hosts-only production. A failed binding never
selects another route. The real client remains responsible for every hop.

There are two different consumers.

* An ordinary external executable can own the entire peer and drive public
  Wrike operations now. This is the only independent preparatory code
  candidate below. It can establish a before-image with the old API, subject
  to its own review. It cannot remove either finding.
* The offline CLI is itself an **ordinary build of odin/cmd/noko**.
  Package main owns private registration, snapshot visitors, worker and
  tracker composition. Both frozen builders below compile that directory
  directly. No external main, tagged helper or independent driver supplies
  its private arguments. Keep this root. For these builds only, propose
  the dedicated transport owner below, outside command and Wrike, with
  the external Python parent owning the actual TLS server and inputs.
  A requirement that *only* a tests-tree Odin owner supply that exact
  executable is incompatible with the frozen root and no reverse import.
  Hold in that case. Never stage a replacement, redirect a build, link in
  an initializer, or count external API coverage as CLI coverage.

The incoming sized-release-current-integration hold applies in full.
The reversible browser pair does not settle demanded driver keys, retained
eligible hits or the explicit 179 refusal. Unknown or lost demand blocks P.
Preserve history, products, counts, exclusions, sealed evaluation, sized
release opt-ins and original controls. No Wrike opt-in. Incoming
social-shared-opener B waits for accepted P and fresh evidence. C waits
for **both actual accepted commits**, then a serial refreeze of the
shared signature, sizes, locks, consumers and evidence. No imitation of B,
shared writer, pin repair or partial public migration here. Review C's
source break, refusing resolver and dedicated composition together before
any production edit. Keep Resend, social, X, events, Matrix and other
families separate.

## Freeze and consumers

Use the full tracked tree including sparse omissions. H plus path fixes
the entire original blob, mode and spelling. In the following table stems
under cmd/noko and connectors/wrike mean Darwin Odin files.

| H input | Blob prefix | C allowance |
| --- | --- | --- |
| cmd/noko/connector_wrike | a82183b5871e | private peer factory, host slot, CLI handoff only |
| connectors/wrike/client | 53e3583b1396 | Env slot and session open cleanup |
| connectors/wrike/oauth | 192d30666a7b | form_post open cleanup only |
| connectors/wrike/mutation | 14770522e97c | one presence operand in effect_cut only |
| cmd/noko/wrike_workflow, service_workflow | fc8818f2a3d9, e5b5dd9c164a | frozen including three inferred test locals and dispatch |
| cmd/noko/specialist_tracker, specialist_tracker_delivery | 2fe6df60168b, cc16f7e4f9f7 | frozen including embedded peer, clock, cuts and delivery |
| tests/native_completion/social/services.sh, matrix.json | 08432d482a56, f97839511f5e | frozen builders and all keys relative to accepted B |
| tests/flowproof/runtime.py, tests/wrike/workflow.py | 8d459aabd515, cae21b986b17 | frozen commands, cases and cuts |
| tests/browser_account/launch.json | 1f196d565678 | frozen here, graph conflict below |

Keep main, connector registry, service adapter, specialist_exec, runhost
including driver_darwin barriers, wrike_darwin and wrike_grant, flowplan,
planhost, spec, guides, operator, intent records and all other commands
byte fixed. No edits to tests already defining expectations, tasks,
workflows, launchers, validators, pins or generated sources in C. If even
the four narrow hunks above are immutable, the pair stays open. In
particular freezing mutation's literal field read while removing that
field is impossible. Preserve its guard, points and effects exactly.

### Real selection

Use R = RUNHOST_DRIVER, W = NOKO_WRIKE_OFFLINE, S = NOKO_RESEND_FIXTURE,
O = DOCUMENT_OCR_OFFLINE_FIXTURE, D = NOKO_DOCS_FIXTURE. Each enabled
letter denotes its original true define. Keep order and flags of each
recipe, independent of additional controls.

* Ordinary shipping, default and explicit false, release, standalone CLI,
  storage companion, discovery, parser/help and CLI tests including R
  alone have no Wrike peer. Keep all 12 operations, legacy alias refusals,
  registry counts and no-work paths. Cover serviceworkflow/discovery.py,
  productivitynative/consumer/discovery.py, quotaquery and socialnative
  discovery, native_completion/productivity/run.py, plugin_local_lifecycle,
  matrix, specialist_classifier and specialist_lifecycle negative cases.
  Keep productivity/3a96b600.json, services/8d5ef35f.json and
  social/105cbf63.json and inventory. Keep Docs R D and gdocs-driver.
* W alone drives tests/wrike/{query,change,admin}.py via peer.py and
  tests/wrike_tracker/check.py with separate Matrix driver and private run
  directory. Preserve serviceworkflow.md's W S O vector too. Host crash
  barriers need R. A W-only or W S O binary cannot prove those cuts.
  Keep the documented command and record any mismatch separately.
* Social services.sh and all three matching matrix rows require one
  service-fixture, -vet-packages:main R W S O. Preserve wrike-workflow,
  resend-workflow and documentocr-workflow with its work argument,
  ordinary service-discovery and both service-consumer-units. Keep
  coverage plan, build-once identity, missing/duplicate and substitution
  controls, test_social.py's generated fake tools and copied fixtures
  separate from real dispatch. No new matrix key or digest refresh.
* Flowproof runtime.prepare_publication builds service R W S, noko-test
  UNIT R, separate ordinary noko and noko-storage (including last-mode
  prepared identities), gmail-driver, staged gmail-action and publication
  tests. Preserve publication_fixtures.Wrike's dynamic peer/workflow loads,
  raw body capture, writer and correlated reader, publication.py's
  environment scrubbing, clocks, barriers and wrikeCommit, test_publication_gate
  and test_publication_observation, physical comparison, selection replay,
  Resend batch/update and Gmail controls. No substitution between services.
* Outside main, runhost/wrike_darwin takes borrowed ^wrike.Env in
  native_wrike_identity, approval, read and apply. No factory there.
  tests/flowproof/replay/publication/wrike_darwin.odin:79 constructs a
  keyed Env omitting routing for matches_dispatch and its substitution
  refusal. Keep nil. tests/wrike/variable_contract/storage_publication_darwin_test
  calls read_identity with nil Env. Keep direct, document, reader, request
  and variable contract suites, tracker/native, serviceworkflow/consumer,
  runhost catalog_host and flowproof tests and flowproof selection. Spec,
  writer and graph imports do not install a client. Keep planhost's pure
  dependency restrictions. No existing CLI test supplies this peer.
* In Wrike track Env through query jobs, Session, Refresh_Context, live
  and locked callbacks, files, identity, mutation and tracker. The two
  tracker_darwin pinned_env copies at 209 and 225 replace only owner for
  record calculation. They borrow the same pointer and own nothing.
  H's explicit nonnil handoff is the inferred h.env assignment in
  wrike_open_host. No other direct setup writer, positional Env user,
  proc value of the private factory or generated Wrike slot substitution
  identified. Repeat across inferred literals, aliases, reads, stores,
  copies, resets, procedure types, templates, generated outputs and
  downstream callers at freeze. Missing inputs or an unmigratable caller
  block the change.

## Public contract after B

Use B verbatim from connector_transport, with the existing transport alias.

```odin
Client_Opener :: struct {
    ctx: rawptr,
    open: proc(ctx: rawptr, client: ^Client, hosts: []string,
               allocator: mem.Allocator) -> Code,
}
open_for_hosts :: proc(opener: ^Client_Opener, client: ^Client,
                       hosts: []string, allocator: mem.Allocator) -> Code
```

Replace Env field six between deadline and live_ctx with
`opener: ^transport.Client_Opener` in all selections. Preserve every
other field, order and public operation. Omission and positional nil
continue to mean hosts-only. Rename keyed test even for nil. Migrate
typed nil, nonnil positional values, field references and saved procedure
types. This breaks unmodified source naming test or using a setup pointer.
No ABI promise. Require paired old/new importing examples. Preserve
transport.Options.test, Client, Test_Setup, Test_Grant, all five hooks,
client_open, client_close, endpoint and public web policy. No alias,
inferred setup slot, reflection, setter, double pointer, setup as rawptr,
options projection, alternate public layout or ambient selector.

Nil calls client_open(client, {hosts = hosts}, allocator). A present
binding with nil ctx or procedure refuses .Invalid_Request. Otherwise
invoke once and propagate the exact Code to the existing mapping. Linked
trusted code only. The callback borrows the exact final zero client,
ordered slice and strings and allocator procedure/data. Initialize there
with real client_open. Never retain arguments, perform, close, synthesize
success, retry or pass a token, request or policy through this contract.

### Two owners of the same operation

**Independent before-image.** Proposed tests/dedicated_drivers/wrike
cases.odin, cases_test.odin and driver/main.odin follow the ordinary
driver plus tagged paired pattern. Use dedicated_cases.exercise :: proc()
-> bool, one #+test dedicated_cases.paired and ordinary driver exit 1
on failure, printing only `dedicated-drivers wrike ok` on success.
Keep the network journey separate from the no-network paired test.
A sibling journey/main.odin driven by journey.py can reuse
tests/wrike/peer.py unchanged. As in tests/socialnative/instagram/peer,
import production auth, transport, Wrike and spec directly. No reverse
edge. No shipping package import of this owner. Use this concrete
tests-only storage and operations, adding binding and open_client at C.

```odin
Peer :: struct {
    roots: cert_store.Store,
    grants: [len(spec.HOSTS)]transport.Test_Grant,
    setup: transport.Test_Setup,
    port: u16,
    initialized: bool,
    binding: transport.Client_Opener,
}
prepare :: proc(p: ^Peer, port: u16, pem: []u8) -> bool
open_client :: proc(ctx: rawptr, client: ^transport.Client, hosts: []string,
                    allocator: mem.Allocator) -> transport.Code
destroy :: proc(p: ^Peer)
```

On H use &p.setup in Env.test. At C bind {p, open_client} last and
use &p.binding. Context is the stable Peer, never the setup. Validate
as below and call transport.client_open with hosts and &p.setup. Compare
identical caller-owned inputs before and after. This ordinary importer
needs no W for explicit routing. W controls cuts independently. Keep all
existing explicit hook behaviors available to importing peers, including
observers, through their own typed owners. The dedicated CLI has stricter
fixed hooks. Never copy a live store or retain a setup from a Client.

Use a private 0700 descriptor, owner_of, auth.open, real decode_policy,
login, inspect, validated Query_Options for tasks.get T, query and
refresh_profile. Drive OAuth with the synthetic loopback callback through
Login_Request.open_url, no browser. Check token POST and reader GET at
the server, exact generation, scopes and result. Include actual preview,
apply and status with independent writer and reader grants. Compare
refusals and durable files. An opener spy alone cannot establish either
open. This preparatory importer is independently reviewable against H
without B declarations, no production change and no scan credit. Rebind
its new nonnil use atomically with C. No independent shipping prerequisite.

**Dedicated command.** Keep W's existing private factory in connector_wrike.
Use a separate W-only Darwin transport facility, following the in-place
[Docs/OCR precedent](ocr-single-peer.md). Avoid extending the Pair/Single
union or taking space in P/B's pinned transport.odin. Proposed new
`odin/connectors/transport/dedicated_triple_darwin.odin`, package
connector_transport, imports only core:crypto/cert_store and core:mem.
Guard all declarations with W, false by default. No family import.

```odin
Dedicated_Triple :: struct {
    names: [3]string,
    port: u16,
    roots: ^cert_store.Store,
    grants: [3]Test_Grant,
    setup: Test_Setup,
}
dedicated_triple :: proc(p: ^Dedicated_Triple, names: [3]string,
                         port: u16, roots: ^cert_store.Store) -> bool
dedicated_triple_open :: proc(p: ^Dedicated_Triple, client: ^Client,
                              hosts: []string, allocator: mem.Allocator) -> Code
// private
triple_refuse :: proc(ctx: rawptr, host: string, out: []Address) -> int
```

Transport alone constructs and checks this storage. No setup access in
command code. Reject nil or occupied peer unchanged, nil roots, zero
port, empty or duplicate names before writing. Set each grant in place,
then setup with own full slice, roots, triple_refuse and otherwise zero
hooks/context. Recheck shape and backing identity, roots, resolver,
every hook, ordered names, unique hosts, address 127.0.0.1, common port,
plain false, exact singleton membership and fresh nonnil client before
client_open(client, {hosts = hosts, test = &p.setup}, allocator).
Reject mismatch unchanged with .Invalid_Request. No new dial logic.

In main use these private signatures. The peer's off declaration can be
an empty private struct. Only W has the following fields and callback.

```odin
Wrike_Offline_Peer :: struct {
    roots: cert_store.Store,
    open: bool,
    port: u16,
    route: transport.Dedicated_Triple,
    binding: transport.Client_Opener,
}
wrike_offline_open :: proc(peer: ^Wrike_Offline_Peer) -> (^transport.Client_Opener, bool)
wrike_peer_open :: proc(ctx: rawptr, client: ^transport.Client,
                        hosts: []string, allocator: mem.Allocator) -> transport.Code
wrike_offline_close :: proc(peer: ^Wrike_Offline_Peer)
wrike_open_host :: proc(h: ^Wrike_Host, home: string, create: bool,
                        cancel: ^transport.Cancel, opener: ^transport.Client_Opener,
                        lifetime: time.Duration) -> bool
```

Off return nil,true and make close inert. On require final zero storage.
Reject nil or reinitialization unchanged. Initialize roots once, mark open,
read NOKO_WRIKE_TEST_PORT via strconv.parse_uint base 10 in 1..65535
before narrowing, and NOKO_WRIKE_TEST_CA via
`wrike.read_input(-1, path, 64 * 1024, false, context.temp_allocator)`.
Require successful read and cert_store.append_pem. Keep old path rules.
Check spec.HOSTS exactly against the ordered triple www.wrike.com,
app-eu.wrike.com, app-us2.wrike.com. Pass the fixed array by value,
checked port and &peer.roots. Publish binding {peer, wrike_peer_open}
only after complete preparation. Return &peer.binding,true. Any fresh
construction failure destroys initialized roots, clears and returns
nil,false. No environment reads in transport or auth.

Callback ctx is ^Wrike_Offline_Peer erased only at the typed callback
boundary. Require open, own binding ctx and proc, original roots address,
port and exact spec names again before delegating to dedicated_triple_open.
No generic cast of untrusted data. No other factory, registration, global
or command-selected procedure. Keep the five inferred results and check
their Boolean before host open. W host requires its own valid binding,
off accepts only nil. Store opener in h.env at the former assignment.
No independent presence flag. Use W and opener != nil at host setup,
and W plus env.opener != nil and env.fixture_cut != nil at effect_cut.
For supported explicit callers a nonnil prepared peer replaces a nonnil
setup. Never infer presence from W alone, now, a successful dial or a
cut string. Nil remains legal in the public Env even with W. Malformed
bindings cannot pass session open to the claim.

### Refusal and lifetime

Current Wrike has nil resolve. This is a proposed change requiring its own
equivalence review. For policy-validated session and validated OAuth
singleton, host_allowed checks membership first on every entry and redirect.
grant_match accepts TLS on 443 or the exact fixture port. The ungranted
alternative for a listed DNS host requires HTTPS 443, already covered.
Other authorities and ports cannot use another grant to expand the list.
Keep Host, SNI, trust, credential stripping, method, redirect and admission
rules. A missing grant destroys this argument. Reject incomplete peers
before binding and at open. Additionally triple_refuse always returns
zero, giving .Resolution before native lookup or connect in dial_darwin,
including on an induced missing grant after validation. No admitted hop
changes. Exercise this separately with a confined transport negative
control. Sandbox denial alone cannot witness resolver use.

Stable caller storage outlives the host, Env copies, nested refresh while
a session client is open, callbacks, cancellation, response destruction,
guard and worker joins and final close. Never move an initialized owner
or Client (allocator points into its wipe). Require thread-safe backing
at both opens, trace actual allocator through CLI, worker and tracker.
Changing temp_allocator for scratch does not establish that property.
Hold unsafe backing for separate repair. No new allocator, shared mutable
peer or temp escape. Check each allocation before use, wipe secrets,
release original extent with original allocator and synchronize observers.
Close host/store and app descriptor before destroying initialized roots
once and clearing peer. Keep close safe after partial failure and repeat.
Preserve close error handling, including existing deferred best-effort
sites versus explicit checked closes. Process cuts intentionally skip
defer. Check durable evidence from a fresh process.

## Call order and observable failures

1. Keep registration, help, registry availability, tracker selection,
   parse, query validation, mutation and ID checks, signal setup and
   snapshot diversion before direct preparation. Failed fixture means
   "offline TLS fixture required" exit 1. Login validates private root,
   policy and token file before credential creation. Keep canonical and
   legacy settings, secret wiping, 180 seconds for login and 120 otherwise,
   &wrike_cancel and create only on login. Host failure stays "account
   store unavailable" exit 3. No fixture preparation on help or rejected
   syntax. Preserve auth status, refresh, logout, read/query, plan, apply,
   status and receipt formatting and exit codes including unknown 4 and
   stopped 130.
2. In all five calls preserve app open, owner check, locate, credentials
   path and auth.open, stable &h.store, deadline and wrike_home_live.
   Only after store success install fixture_cut and look up
   NOKO_WRIKE_TEST_NOW under the presence check. Absent keeps unix_now's
   real clock. Exposed including empty must parse via strconv.parse_i64
   base 10 and be positive. Store in h.fixture_time, now_ctx = h, now
   reads that field. No transport wall hook or change to monotonic time.
   Bad clock or failed active closes store and unwinds app to -1, then
   caller releases peer. Preserve NOKO_WRIKE_TEST_CUT exact match and
   posix._exit(42) after durable claim and after durable receipt only.
3. Snapshot visitor checks pinned view, operation, account, reader and
   operands first. Use args.home, false, &wrike_cancel, 120 s. Preserve
   fixture 1, store/preview 3 and checked close 1 before output. Bind
   validates grant and pinned context, uses HOME, false, nil cancel,
   120 s, returns zero digest,false on setup/host failure. Preserve
   reader identity, writer approval, recheck and digest and checked close.
4. Run zeroes output and validates dispatch, grant, activity and liveness
   before preparation. Failed fixture returns 0,.Refused. Keep HOME,
   false, dispatch cancel, min(120 s, remaining), nonpositive .Stopped,
   host failure .Refused if active else .Stopped. Restore deadline from
   original tick, worker live versus locked-active checks with home
   identity, output bound, wipe and checked close. Keep native read
   .Unavailable to .Failed, publication uncertainty .Lost, inactivity
   override except Lost, and post-read download close failure .Lost.
   Apply authentication stays .Failed, uncertain receipt or failed final
   publication .Lost. Never publish partial output.
5. Tracker_CLI embeds peer. Keep tracker_cli_open after private job root,
   task, policy, accounts and transport checks for enrollment, connector
   and delivery. Preserve fixture refusal versus "Wrike tracker accounts
   unavailable", HOME, false, &wrike_cancel, TRACKER_CALL_LIMIT and
   renewal. Keep tracker_policy_live, foreground admission, interruption,
   profile, scope, lease and commitment. W's NOKO_WRIKE_TRACKER_TEST_CLOCK
   if nonempty overrides host now only after host validation, reading
   at most 32 bytes per call, trimming, positive cli.parse_i64 else -1.
   Keep NOKO_WRIKE_TRACKER_TEST_STOP phase SIGSTOP and
   NOKO_WRIKE_TRACKER_TEST_FAIL marker-sync independent. Unwind host,
   peer, job root in order on failure and tracker_cli_close.

**Session** in client_darwin:100–109 retains initialization and
live(env,b,false) before
`transport.open_for_hosts(env.opener, &s.client, s.hosts[:], context.allocator)`
with only b.policy.host. On any non-.None close even partially initialized
client and return false before acquire. Acquire failure closes the client.
Failed session_live destroys lease then closes and clears via session_close.
Keep exact login/generation, freshness and scope checks, deadlines, one
attempt, foreground, cancellation and first-write gates. read_rows and
query_download return their existing empty,false, no publication. Preserve
observation refusals, apply .Authentication before .used, tracker send
.Pre_Send and all prior effects of preceding operations. A failed open
adds no request, claim, receipt or cut.

**OAuth** in oauth_darwin:201–225 retains form failure, nonnil admission,
admission call, spec.host_valid and URL concatenation before
`transport.open_for_hosts(env.opener, &client, hosts[:], context.allocator)`
with only host. Establish close before invoking the initializer. Any
open error returns empty response and Failure{code = .Invalid_Request}.
Keep POST /oauth2/token, form headers, admission, cancel, remaining time,
one attempt and spec.MAX_TOKEN_RECORD. Preserve perform failure verbatim.
Detach status and exact bounded body into context.temp_allocator before
response_destroy then client_close. Allocation failure uses the same bad
failure. Wipe detached bytes in caller. Authorization exchange failure
stays .Exchange without auth.put. Refresh under lock checks activity again
first (.Cancelled), fault .Failed, 401/403 .Rejected. Keep scope, subject,
rotation, forced generation and stale lease refusals. No recursive auth
inspection from locked callbacks. No second open on failure.

## Acceptance and reversible projections

Coordinator only, after independent review. Freeze full parent and
candidate manifests with paths, Git IDs, modes, raw hashes, ordered
inputs, selectors, tools, revisions and exact changed spans. Require a
unique forward projection at each site above and inverse replacement
yielding byte-identical parent including whitespace, terminal newline and
all frozen files. Invert the new peer files by requiring exact whole blobs
and parent absence. Restore the independent importer's old binding when
comparing to its actual baseline. Reject extra, missing, duplicate,
reordered, symlinked or stale inputs. Compare each intermediate parent
separately. Never use a projected tree as shipping evidence.

* H physical planning counts for connector_wrike/client/oauth/mutation
  are 512/146/403/408 lines. Allow at most +55/+12/+8/+0 respectively,
  120 for the separate transport source and under 1,000 per probe file.
  Recount on the real parent with comments, blanks and unterminated last
  line. Freeze P/B transport.odin including Docs/OCR, shared API, sized
  pins and exact staging anchors. No compression or unrelated relocation.
* **Graph hold.** A guarded body still adds a physical Darwin file.
  On H transport.odin occurs in only the ordinary CLI graph per Darwin
  target. Project one sorted sibling path in each of those two arrays,
  zero in the other twelve, and one odinEdges row with package
  connector_transport, imports [core:crypto/cert_store, core:mem],
  empty loads and links. Inverse removes exactly these entries and
  restores original raw manifest and its binding. Require independent
  [graph review](cli-browser-graph-review.md) on actual P/B including
  old-lock refusal for the intended reason, both launch gates, controls,
  exports, loads, native links and separate CLI test exports. The existing
  frozen lock cannot accept this projection unchanged. No authority here
  to edit it or its pin. Without separate approved binding the command
  proposal remains blocked. Do not hide the file behind a test suffix.
* For services/export.py compare full Darwin arm64 staged source across
  noko, noko-app and noko-storage, including every role reaching transport
  even W off. Invert only the four reviewed file deltas and added path
  within each closure. Preserve prepared libraries, vendor, toolchain,
  driver identity and before/after snapshots. Require old source digest
  refusal and independent exact new binding. Check generated jobs,
  transcripts, origin demand, cached products and staged commands on
  their own bytes. No historical credit for changed inputs or repair
  from observed hashes. Preserve P's formal and ledger custody.
* Compare ordinary, tested, suffix-stripped, tagged and generated copies
  independently. Preserve productivitynative/consumer/stage.py's one
  transport.client_open and one main replacement, fixture_darwin.odin.txt,
  six grants, refusal 125, RUNHOST_DRIVER and sandbox. The nil path still
  reaches that real symbol. Its installed setup is no Wrike proof.
  Preserve OTLP M3, Gmail collection/token and action patches, public
  workflow, Home Assistant, GitHub, Google service, catalog parity,
  command_steps and workflow_calls mutations, GraphQL, Deskproof,
  Inboxproof and runhost rosters and seals. Check each recipe, exact
  anchors and multiplicity, copied inputs, generated outputs, stage
  inverse and private links. Hold any new consumer or unbound seal.
* Recount original source_rules with only its exact transport, test and
  Gmail exclusions. Wrike removes command Setup lines 90,171,185,192,
  Grant 172,187 and client Setup 19. No subtraction at execution.
  Using incoming B's conditional accounting only, files/Setup/Grant go
  16/22/5 to 12/17/4 after P+B to **10/12/2** after C. C alone on
  that initial inventory would give 14/17/3. Plugin command files
  8 to 7, Matrix setup lines 27 to 23, specialist assignment unchanged.
  After B+C expect connector_resend, events_chat, events_checkpoint,
  events_relay, events_reply_fixture, events_reply_worker,
  specialist_matrix, eventchat/client, resend/execution/host and
  webhooky/supervise still open. Keep Resend first failure, both other
  source loops, plugin_catalog types.odin and command bans, both Matrix
  greps including tests and sole lanes exclusion. Inject comments,
  inactive branches, alias, forbidden transport/auth operation, registry
  file, command assignment and selector violations independently.
  Recheck actual residuals. No enclosing pass.

### Paired evidence required

1. Preserve every [OCR selection row](ocr-single-peer.md), including
   none, R, W, S, R W S, D, R D, O, R O, R W S O, D O, R D O and
   R W S O D. Add R W, W S O, W D, W O and explicit false controls.
   Run ordinary and test CLI and importers separately on Darwin, verify
   non-Darwin exclusion. Only Darwin W selects triple and command factory
   callback. Public opener stays independent. Check missing symbols
   individually with matched positives, private resolver, tagged-only
   helpers and no accidental Pair/Single or test enablement. Compare
   source, actual selected declarations, compiler closures, links and
   reachability. Poison fixture variables off under deny-all networking.
   Check actual hosts-only options and zero setup, help and denied work.
2. Compare external driver and paired tests with exact starts, success
   markers and outcomes in both modes. Exercise omitted, keyed, positional,
   reset, copied and explicit peers, nil context/proc, independent peers
   and nested opens. Check client, host backing, allocator, setup, roots
   and grant addresses, close and cleanup even on injected error after
   real initialization. Deny before open, cancel during use, expire after
   open, fail acquire, invalidate lease and fail body detach. Observe each
   open separately including refresh, counts, store generations, no
   leakage, publication or unexpected fallback. Sweep allocation failures
   through success. Mutate pointer, order, allocator, callback result,
   retry, close, clock and both presence gates separately.
3. Require port missing, invalid, zero, 1, 65535, overflow, unreadable,
   empty, malformed and boundary/oversize CA, absent/empty/nonpositive/
   overflowing NOW and valid clock. Reject occupied owners, forged slices,
   displaced roots, missing/duplicate/reordered/foreign names, wrong port,
   plain, nonloopback, extra hooks and missing resolver. Exercise all three
   hosts, valid TLS, wrong CA/name, 443 and exact port, other ports,
   cross-host and downgrade redirects, missing grant with no native DNS.
   Use only synthetic private HOME, temp and stores, clean environment,
   protected real home, Keychains and security services denied, no network
   except explicitly confined loopback peers and callback. Require server
   observations and denial controls. No live provider or desktop.
4. Retain real query OAuth denial, callback, exchange and refresh, reads,
   downloads, change reconciliation, admin DELETE, tracker lifecycle and
   workflow suites. At issue B0 check B0−1, B0, B0+299 and B0+300 and
   post-expiry recovery. For tasks.create require exit 42 at
   after_receipt_commit:1, after_claim, after_receipt, after_result_sync,
   after_receipt_commit:2 with sends 0/0/1/1/1, states planned,
   outcome_unknown, completed, completed, completed. Only first lacks
   .used. Unknown status exits 4. Check exact folder POST, reader GET
   separately, fresh predispatch resume and no blind resend. Preserve
   Flowproof trace digests, negative controls and publication replay.
5. Retain full inventory acceptance, package/importer, mode, vet, fatal
   bad memory, safety, address and thread sanitizer gates. Keep historical
   3/2/7/6 and signed-copy discrepancy visible and require P's separately
   reviewed ten-test roster in all affected selections if integrated.
   Preserve TLS, secrets, store, Gmail, 22 cases, five mutants bracketed
   by clean runs, four Hop theorems and 652 rows, refresh six witnesses,
   2000 samples at 30 steps, 20 seeded traces, real replay and all P
   obligations. Run masked checks independently. This substitution adds
   no state machine or exact algorithm. Only a new transition requires a
   reviewed Quint invariant, simulation, verification and production
   replay before adoption. Only new exact calculations need a Lean
   theorem, proof and native comparison. Preserve all existing bounds.
   Coordinator records commit, complete inputs, selection, origin, key,
   terminal exit and complete persistent log path per check, with final
   full suite at integration. Missing, stale, masked, partial, killed or
   timed-out evidence gives no pass. All execution and review remain open.
