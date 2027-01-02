# Calendar and Sheets client creation

Design against `7690853f47c4e0df1272daca96c4713034de2cb8`. This resolves the
two private F2 rows of the [shipping inventory](connector-shipping-source-inventory.md)
for implementation review. Source inspection only. No execution verdict.

## Decision and invariant

At the existing open site the admitted dispatcher owns two distinct, stationary
clients. It alone chooses their addresses in memory, ordered host slices and
thread-safe backing allocator. Exactly one synchronous initializer runs per
attempt. Only success of both admits execution. Every shipping path chooses
the same private hosts-only initializer with nil context. No command input
can choose an initializer, grant, endpoint, resolver, clock, observer or CA.

Use the shape of `odin/connectors/github/registry.odin`'s
`Registry_Client_Open` locally. Importing GitHub would couple unrelated
services. Preconstructed clients would open before dispatch validation,
move ownership across the call, and require a new way to establish readiness,
host provenance, options and distinct client identity. Even inspecting ready
and hosts cannot establish absence of a different route or backing store.
Keep both opens at their current sites.

## Slice A — Calendar and the shared contract

In `odin/cmd/noko/calendar_workflow_darwin.odin` beside the private run
procedure add the following package-private declarations, available to
Sheets on the same target. Use existing imports. Replace the obsolete
fixture comment and final parameter. The signatures below specify the
contract, with dispatcher bodies retained as detailed below.

```odin
@(private)
Workflow_Client_Open :: proc(ctx: rawptr, client: ^transport.Client,
                             hosts: []string, allocator: mem.Allocator) -> transport.Code

@(private)
workflow_client_open :: proc(_: rawptr, client: ^transport.Client,
                             hosts: []string, allocator: mem.Allocator) -> transport.Code {
    return transport.client_open(client, {hosts = hosts}, allocator)
}

@(private)
calendar_dispatch_at :: proc(home: string, d: ^rh.Native_Dispatch, dst: []u8,
                             a: mem.Allocator, open_client: Workflow_Client_Open,
                             open_ctx: rawptr) -> (int, rh.Native_Result)
```

Keep `public_workflow_adapter` → `service_workflow_adapter` →
`service_workflow_bind` and `service_workflow_run` unchanged. The Calendar
arm reaches `calendar_workflow_run` with its existing HOME lookup, refusal
and delete. Pass `workflow_client_open, nil` explicitly in place of nil.
This is the old nil setup path. Never default a missing procedure to live
transport. The shipping proc ignores context and always omits test,
any_host and endpoint. No optional override, registry of callbacks,
build switch, new dispatch variant or adapter field.

Keep validation, active check, preparation, both registry lookups (missing
either refuses), store, summary, subject, change review/restore, binding,
store-live, dispatch-live and deadline checks before opening. After the two
existing close defers, replace only the open condition with

```odin
if open_client == nil ||
   open_client(open_ctx, &oauth_client, oauth.hosts, context.allocator) != .None ||
   open_client(open_ctx, &api, family.hosts, context.allocator) != .None {
    return 0, .Failed
}
```

Keep sign-in, exact scope, admission, physical ticket, acquisition, claim,
may-send, execute, receipt settlement, uncertain claim, output validation,
wipe, live/close checks and result mapping in place. Pair this change with
the Calendar test adaptation and shared test fixture below.

## Slice B — Sheets on A

In `odin/cmd/noko/sheets_workflow_darwin.odin` retain the run signature
and replace the last nil with the same explicit pair. Update the comment.
Use this package-private signature and condition.

```odin
@(private)
sheets_workflow_dispatch :: proc(work: ^rh.Native_Dispatch, out: []u8,
                                 a: mem.Allocator, open_client: Workflow_Client_Open,
                                 open_ctx: rawptr) -> (int, rh.Native_Result)

// Immediately after token_route, registered := registry.find(google.SERVICE)
sheet_hosts := [1]string{spec.SHEETS_HOST}
if !registered || open_client == nil ||
   open_client(open_ctx, &token_client, token_route.hosts, context.allocator) != .None ||
   open_client(open_ctx, &sheet_client, sheet_hosts[:], context.allocator) != .None {
    return 0, .Failed
}
```

Retain output, dispatch, view, grant, match, active, HOME and account checks.
Keep both client defers before budget, Google environment and guard setup.
That environment already borrows the token client's address. Preserve input
open and preparation, projection, subject, review, sample, seal and liveness
before registry lookup. Keep builder allocation after both opens. Preserve
acquire, lease-live, claim, claimed-live, finish, result bounds, durability,
Lost/Stopped/Refused decisions, explicit closes and final copy. Pair with the
Sheets test adaptation below.

**Both slices.** The original two-argument calls default to
`context.allocator` at each site. Passing `a`, scratch, a temp allocator or
a new default in an adapter changes the contract. Verify the worker context
supplies thread-safe backing. Keep 30/120 second budgets, earlier deadlines
and cancellation. The initializer calls real `client_open` once in place,
forwards the same slice and allocator, returns its code, never closes,
retains the client separately, alters hosts or retries. It may borrow
stable configuration through close. Never move a Client after initialization,
since its wipe allocator points inside it. Registry strings/slices are static.
Keep the Sheets array in dispatcher scope through close. Retain the original
defers even on zero or partial clients, API before OAuth on unwind, once
each, with other defers in original relative order. First failure skips
second. Second failure releases first. Neither reaches lease acquisition
for execution, send, claim, receipt or output publication. Preserve earlier
refusals and stops even with a missing opener.

## Concrete peer ownership in test builds

Matrix searches tagged command tests too. Leaving the two setup fields
there fails independently of the production edits. Keep the two existing
`#+test`, `#+build darwin` command files, names and adapters. Use one
test fixture in the **already imported** transport package, in a new
`odin/connectors/transport/loopback_pair_darwin_test.odin` with both tags,
package connector_transport, imports core:crypto/cert_store and core:mem.
No new counted test there. No ordinary declarations, new import of a test
package, dependency on tests/, source copy, or change to transport.odin.
First establish that the pinned test build selects this tagged dependency
and can call it through the existing import, as test graphs select tagged
imports in [CLI selection](cli-test-selection.md). Require absence from
ordinary exports and suffix-stripped trees. If either fails, hold A and B.
Do not make the fixture available in an ordinary build.

Give the fixture real responsibility for constructing and validating a
two-origin TLS route and refusing all other resolution. Use this test-only
storage and operations, with no second dispatch or transport implementation.

```odin
Loopback_Pair :: struct {
    grants: [2]Test_Grant,
    setup: Test_Setup,
}

loopback_pair_init :: proc(p: ^Loopback_Pair, hosts: [2]string, ports: [2]u16,
                           roots: ^cert_store.Store, owner: rawptr,
                           dialed: proc(ctx: rawptr, a: Address, port: u16),
                           first_write: proc(ctx: rawptr)) -> bool

loopback_pair_open :: proc(p: ^Loopback_Pair, client: ^Client, hosts: []string,
                           allocator: mem.Allocator) -> Code
```

Initialize fresh stable storage once before sharing. Require nonnil pair,
roots and owner, two distinct nonempty names and two nonzero ports. Fill
both grants in place, addresses exactly 127.0.0.1, plain false. Bind
`setup.grants = p.grants[:]`, roots, owner as ctx, an unconditional
zero-answer resolve, dialed and first_write_admitted. Leave sleep and wall
nil. Publish only on success. Open refuses nil/uninitialized or inconsistent
pairs, missing resolver/roots, wrong grant storage, non-loopback, plain,
zero port or unmatched singleton host with .Invalid_Request before use.
For a valid pair return exactly
`client_open(client, {hosts = hosts, test = &p.setup}, allocator)`.
No caller gets a setup pointer from a helper. No alias, inferred options
trick, cast of a setup to rawptr, heap mock, process global or fallback.
The transport test fixture has no provider names, environment, dispatch,
cut selection or independent client ownership.

* In `calendar_workflow_darwin_test.odin` replace the setup field of
  Calendar_Test_Peers with `pair: transport.Loopback_Pair`. In
  `sheets_workflow_darwin_test.odin` do likewise in Sheets_Test_Peer.
  Keep cut flags on the enclosing owners. Each test still parses API then
  token ports into a local [2]u16 only after u64 validation in 1..65535,
  reads both CA files, checks each append and owns one private combined
  cert store. Free each PEM and environment allocation with its allocator.
  Call init with API first (Calendar www.googleapis.com, Sheets
  spec.SHEETS_HOST), then oauth2.googleapis.com, ports, &roots and the
  enclosing peer address. Calendar passes its existing dialed callback
  and nil. Sheets passes nil and its existing first-write callback.
  Require init success before adapter installation. Keep storage immutable
  during use, including concurrent physical calls. No shared call counter.
* Define private `calendar_loopback_open` and `sheets_loopback_open` in
  those tests with the exact Workflow_Client_Open signature. Reject nil
  ctx, recover only the respective enclosing peer, require the requested
  singleton to match its fixed API or OAuth name, and delegate with
  &peer.pair, client, hosts, allocator unchanged. The test dispatchers
  supply their own procedure and peer address instead of &peer.setup.
  No production code examines ctx. No path converts fixture failure to
  the shipping pair. Reject missing peer before dereference.
* Preserve the original bind/run identity assertions before replacing
  services.ctx/run only for the journey. Keep Calendar wrong-op,
  non-loopback and alternate-run exit 46, disabled Gmail and exit 42
  only after .Ok on the receipt cut. Keep Sheets nil/wrong-op refusal
  and exit 42 at first_write_admitted after claim. In the Sheets test
  also clear adapter.gmail and install a refusing alternate adapter.run
  returning (0, .Refused) before invocation so misrouting cannot reach
  public transport. Keep the real service bind and dispatcher. Preserve
  `gmail_draft_fixture_main` in its present test file, including run
  parsing, snapshot, catalog ownership and non-run process_main path.
  No external harness needs to import main.
* Document lifetime at both installations. Peer, grants, callbacks,
  cert store, config and args survive cancellation, last callback, guard
  and physical worker joins and both closes. Release config after return,
  destroy roots once, including partial setup failures. Preserve actual
  process interruption on cuts. Never rely on defer running after _exit.

## Gate accounting and staging

Compare complete parent, A, then B against its own parent. Freeze raw
paths, hits and selected declarations before edits. Reconcile intervening
changes independently. Expected cumulative source deltas follow.

| Predicate | Parent | A | B |
|---|---:|---:|---:|
| connector-base first-loop files | 21 | 20 | 19 |
| plugin_catalog nonsuffix command files | 12 | 11 | 10 |
| Matrix command matching lines, including tests | 34 | 32 | 30 |

Calendar sorts first on parent. Document OCR should lead after A and B.
The two setup names disappear per command across ordinary and test files.
Run the original predicates on real sources. Record the complete residual
sets independently of first failure. No path subtraction. Keep Gmail's
single brace exception. The transport test file must be selected only
in test mode. Retain the independent tls.tcp refusal in upgrade_darwin
and registry social.odin, social_contract.odin and social_registry_test.odin
findings until their own reviewed slices land.

Keep both mise Matrix greps, sole lanes_darwin exception and independent
specialist_matrix_darwin.odin:249 settings.test assignment refusal. Ten
other command tests and ten nonsuffix command files remain. Keep plugin
rules including only pluginexec/local/types.odin naming setup, no transport
assignment in node_install_darwin or plugin_exec_darwin (rescan all
pluginexec/local callers), only catalog_darwin.odin with one http.perform,
and inventory controls. Neither gate goes green by these slices. Preserve
the eight public connector declarations, X probe and all ordinary drivers
unchanged. No decision here authorizes adapting their callers.

1. For each tree compare actual ordinary and test compiler closures,
   imports, loads and links. Expect unchanged production paths and imports,
   one extra tagged file only in Darwin test closures reaching transport.
   The browser launch lock lists both ordinary workflows for both Darwin
   architectures and no transport tests. Expect zero delta in all fourteen
   graphs and odinEdges. Require both launch gates and controls, original
   manifest hash and independent CLI test exports. In services/export.py
   the CLI role reaches both production bodies. platform_file excludes
   trailing test stems. Expect only Calendar then Sheets changed bytes
   in the staged source relative to each parent. Require independent
   observation, old-pin refusal, separate review of exact source digest
   binding and before/after checks. Preserve driver and toolchain pins.
   No refresh from output or validator edit. Hold integration if unbound.
2. Distinguish the real RUNHOST_DRIVER test binary from
   tests/productivitynative/consumer/stage.py. The latter copies Odin
   with symlinks, links vendor, patches the exact transport client_open
   signature once to install its process setup for nil test with nonempty
   hosts, patches main once for seed/install, and installs
   fixture_darwin.odin.txt as productivity_fixture_darwin.odin. It builds
   ordinary staged cmd/noko with RUNHOST_DRIVER. Neither dispatcher is a
   patch site. Both hosts-only calls must still reach that real symbol.
   Preserve all six grants, install failure 125 and harness.py's listener
   allowlist and DNS denial. Its setup has no refusing resolver, so keep
   confinement and check exact granted requests. Never rely on that setup
   for either direct journey or on the staged tree for shipping scans.
3. Freeze recipe, input hashes, exact unique anchors, fragment and output
   bytes, selected imports and flags before and after. Reject missing,
   duplicate, stale or extra substitutions. Preserve gmail_collection.py's
   suffix exclusion and mail/tokens replacements, Gmail action's
   gmail_family/auth_family replacements, public workflow and Home
   Assistant private patches, Deskproof suffix exclusions, Inboxproof
   ordered inventories and seals, and runhost roster. Compare original
   and staged consumers separately. Preserve Docs direct fixture build
   and all other dedicated define combinations. No new staging step.

## Acceptance for the coordinator

* In each existing command test file exercise the exact dispatch with
  synthetic valid admission and private stores. Use test-local synchronous
  recording openers on isolated calls, keeping clients in dispatcher
  storage. Check pointer distinction, slice identity and order, allocator
  procedure/data, nil procedure, missing peer, failure on call one
  (one attempt), failure on call two (two attempts), and success. For
  partial cleanup return a failure after real initialization on the
  selected call. Require zero bytes, .Failed, no peer traffic, claim,
  receipt or fallback on failure. Review both unconditional defers on
  every edge since close clears storage and no pointer may escape to
  inspect it later. Check pre-open refusal/stop with zero attempts.
  Exercise the real hosts-only opener with nil ctx under network denial
  without performing a request. Check exact options, no fixture, and
  close. Audit all procedure references and reject swapped hosts, nil
  fallback, selector or bypass mutations. Exercise malformed ports,
  either missing CA, ungranted host and failed setup under confinement.
  Keep extra assertions in existing cases or separately selected tests
  with independent roster reconciliation. Never change a pinned count.
* Run unchanged tests/native_completion/productivity.sh with ordinary
  CLI and sibling storage, frozen discovery, five selected main units,
  four Calendar contracts and all remaining selections. Require the
  one main test binary with RUNHOST_DRIVER, fatal bad memory, one thread
  and state logs. Run calendar/journey.py and sheets/journeys.py via
  productivity/run.py journey with their original drivers, descriptors,
  private HOME, sandbox and timeouts. Require exact
  main.calendar_loopback_workflow and main.sheets_saved_loopback_workflow,
  nonempty CALENDAR_WORKFLOW_ARGS and SHEETS_TEST_WORKFLOW, matching
  API/TOKEN PORT and CA inputs, CALENDAR_WORKFLOW_EXIT and
  SHEETS_WORKFLOW_EXIT, peer requests, journal, result and privacy checks.
  Preserve RH_CRASH_POINT, CALENDAR_WORKFLOW_CUT_AFTER_RECEIPT,
  SHEETS_TEST_CUT_AFTER_CLAIM, kill and recovery assertions. Require
  exact Running with no completed result on expected 42/-9 and completed
  exact runs independently. An empty-input return earns nothing.
* Compare unchanged dependency exclusions, vet, safety, check modes,
  allocator failure, address/thread sanitizer and affected importer tests.
  Retain Calendar 10/registry 2, Google auth, both gdocs gates, help,
  plugin catalog, Matrix, packages, browser, services and full connector
  inventory acceptance ledger including every proof, witness, replay,
  mutation and negative control. Reconcile independent parent drift under
  identical flags before attributing any failure. Source declarations
  include transport 7+1 against 7, googledocs 17+1+8+2 against 26 and
  guides 8+1 against 8. Keep signed-copy, saved Sheets and productivity
  assertions. Check actual selection and registry dependency bans
  independently. No count correction, filtering or inherited verdict.
* Record revision, inputs, complete log path and terminal status separately
  for each gate and any independently reached later obligation. Missing,
  interrupted or masked checks stay open. Coordinator owns all execution,
  safety and final integration including the full suite. This change
  substitutes synchronous initialization at existing call sites. It adds
  no state machine, lifecycle or exact algorithm and requires no new
  formal obligation.
