# Direct CLI fixtures for Docs, Document OCR, Wrike and Resend

Design for review against `8b2823e9512acd15a05ad87c195113e84e23bd1b`.
Source inspection only. The four command rows in [F3](connector-shipping-source-inventory.md)
are separable from the public connector declarations. Start with **Docs alone**.
The other three are independent follow-ups against their actual parents.
No staging, selector, validation, pin or model change is authorized here.

## Boundary

The command knows the selected service, admitted origin, private file rules,
clock and cut points. Transport knows how a loopback grant matches an
authority, how to refuse DNS and how long a client borrows its options.
Give transport one checked, fixed-capacity TLS peer constructor and two
ways to use its result. Docs and OCR initialize an existing client. Wrike
and Resend install the checked route in an existing invocation environment
before the family opens any clients. No service passes a client back by
value. No setup pointer is returned to main.

For every attempted open, preserve the production call site, client address,
ordered host slice, allocator, close owner and error disposition. The only
difference under the corresponding compile-time selector is a validated
private route. Off means the same hosts-only call or nil environment field.
On means refusal on preparation failure, never a second attempt through the
off path. A grant does not add a permitted host, authorize an operation or
move a credential. Keep the real hop, TLS name, redirect, lease, admission
and send checks on every request. No endpoint, any-host or dial override.

[Calendar and Sheets](connector-command-opener.md) establish the in-place
open and test-only pair precedent. Their tagged dependency is unavailable
to these ordinary builds. Their zero-answer resolver and optional observers
also differ. Leave it separate. Preserve the GitHub opener contract and
the reply split. Do not add a second dispatcher, injectable global, source
overlay, command test entry, public provider API or fixture package import.

## Physical implementation and typed interface

Use the existing `odin/connectors/transport/transport.odin` beside the test
types, without changing those types, Options, client_open or its signature
anchor. Use its existing imports only. Gate the entire new declaration group
with top-level `when` on Darwin and the disjunction of **implemented**
`#config(..., false)` selectors below. Initially only NOKO_DOCS_FIXTURE.
Gate each public operation by its own subset as well. Do not enable any
operation via ODIN_TEST, RUNHOST_DRIVER or a new master switch. Use the same
selector for the corresponding command storage and uses. No provider imports,
environment reads, PEM operations, I/O, logs or process control in transport.

Proposed signatures in connector_transport, with final capacities shown.
Implement only the used forms at each step.

```odin
Dedicated_Kind :: enum u8 {Invalid, Pair, Single, Group, Optional}

Dedicated_Peer :: struct($N: int) {
    kind: Dedicated_Kind,
    grants: [N]Test_Grant,
    setup: Test_Setup,
}

dedicated_pair :: proc(p: ^Dedicated_Peer(2), names: [2]string,
                       ports: [2]u16, roots: ^cert_store.Store) -> bool

dedicated_single :: proc(p: ^Dedicated_Peer(1), name: string,
                         port: u16, roots: ^cert_store.Store) -> bool

dedicated_open :: proc(p: ^Dedicated_Peer($N), client: ^Client,
                       hosts: []string, allocator: mem.Allocator) -> Code

dedicated_group :: proc(p: ^Dedicated_Peer($N), names: [N]string,
                        port: u16, roots: ^cert_store.Store) -> bool

dedicated_optional :: proc(p: ^Dedicated_Peer(2), names: [2]string,
                           ports: [2]u16, roots: ^cert_store.Store,
                           owner: rawptr) -> bool

dedicated_install :: proc(p: ^Dedicated_Peer($N), dst: ^^Test_Setup) -> bool
```

* Pair belongs to Docs, single to OCR, open to either. Group belongs to
  Wrike, optional to Resend, install to either. Restrict open to the
  enabled pair/single shape and install to the enabled group/optional
  shape. Transport owns the kind discriminator. Capacity alone is
  insufficient. No caller constructs or edits the representation. Audit
  all uses, including field writes. Odin package import alone does not
  ensure encapsulation.
* One private `dedicated_init :: proc(p: ^Dedicated_Peer($N), kind: Dedicated_Kind,
  names: [N]string, ports: [N]u16, roots: ^cert_store.Store, owner: rawptr) -> bool`
  validates fresh zero storage, positive capacity, correct arity, nonempty
  distinct names, and positive ports except optional zeros. Group repeats
  the checked port, single wraps one name. Only optional accepts a nonnil
  owner and requires it. Require roots iff any grant. Reject missing required
  inputs before publication. Fill the compact prefix in order once,
  skipping only optional zeros, address exactly 127.0.0.1, plain false.
  Borrow the static or policy-owned strings, never the parameter arrays.
  Point setup.grants at that prefix in p, nil for zero grants. Bind roots
  and ctx. Pair and optional return one synthetic 127.0.0.1 answer for
  unmatched hosts, refused by address policy. Single returns zero answers.
  Group retains nil resolve, with the completeness obligation below.
  All other hooks nil. Publish kind last. No allocation or self-pointer
  into a returned temporary.
* Both uses reject nil, zero, wrong kind or inconsistent storage.
  Validate count, prefix identity, roots, resolver and ctx policy, TLS-only
  loopback grants, ports, names and absence of other hooks. Open requires
  a fresh client and one matching host. Return .Invalid_Request on misuse,
  otherwise exactly `client_open(client, {hosts = hosts, test = &p.setup}, allocator)`.
  Install requires a nonnil address of a nil field and writes
  `dst^ = &p.setup` only after validation. An occupied destination
  fails unchanged. This is an explicit write to a typed legacy slot.
  Only the two call sites below may supply one. The type cannot distinguish
  the fields. Require source review of destination identity and no escape
  beyond the invocation. No inferred setup value,
  alias, raw pointer conversion, field projection helper or setup builder
  in main. Do not expose a general setter for arbitrary supplied setups.
* Keep storage stationary from initialization through the last callback,
  cancellation, physical worker join and client close. Never copy a peer,
  initialized client (its wipe allocator points inside it), root store or
  enclosing owner. Use existing lexical owners and lifetime comments.
  Register cleanup immediately for each acquired resource, destroy initialized
  roots once even on partial failure, clear retired storage, release buffers
  with their original allocator. No temp data retained across reset. No
  reliance on defers after process death.

Use top-level conditional private command struct declarations where a peer
is embedded. Keep the original non-routing fields in both forms, add only
the enabled route field. Keep shared cleanup and operation bodies single.
The off forms have no grant, setup, constructor or installer. Verify both
forms with the pinned compiler, including unused-import vet, generic array
lengths and cross-package visibility. Hold if selection fails. Do not add
dummy references, dormant public fixture methods or empty test substitutes.
Keep transport.odin below 1,000 lines. If the later forms cannot fit, stop
for a separate physical file and graph review before extending the group.

## A. Docs

Change only transport.odin and `odin/cmd/noko/docs_workflow_darwin.odin`
in production. Keep Docs_Fixture_Peer.roots and open, adding
`route: tr.Dedicated_Peer(2)` only under DOCS_FIXTURE. Use private

```odin
docs_fixture_peer :: proc(peer: ^Docs_Fixture_Peer, home: string) -> bool
docs_client_open :: proc(peer: ^Docs_Fixture_Peer, client: ^tr.Client,
                         hosts: []string, allocator: mem.Allocator) -> tr.Code
```

Off, preparation succeeds without reading fixture inputs and the opener
calls tr.client_open with hosts alone and that allocator. On, require the
prepared peer and delegate to dedicated_open. No need for a runtime proc
selector. Keep the early HOME check and the second check at preparation,
positive parse_i64 NOW (invalid returns zero), normal gmail_workflow_now,
and all NOKO_DOCS_FIXTURE_* names. Parse OAUTH_PORT and API_PORT via
parse_u64 in 1..65535 before narrowing. Preserve the combined private CA
via resend_fixture_ca even with Resend disabled, storage.read_file within
HOME, 64 KiB, checked append and file_destroy. Pass DOCS_OAUTH_HOST
(oauth2.googleapis.com), spec.DOCS_HOST (docs.googleapis.com) and ports
in that order. Two independent peers may use different ports and issuers.

In docs_run_open retain preparation after review, slot digest and liveness.
Keep root defer before preparation. Failure returns (0, .Refused).
Keep the two singleton arrays and clients local. Invoke docs_client_open
with &peer and context.allocator at each old site, OAuth first. Each
success immediately registers its close. Either failure returns (0, .Failed),
first skips second, second closes OAuth. API closes before OAuth before
roots. Keep work.oauth, exact refresh scope, guard callbacks, saved input,
builder wipe, claim and receipt durability, Lost/Stopped and output rules.
No fixture authority for other Docs paths.

## B. Document OCR

Extend transport and only `connector_documentocr_darwin.odin`. Keep
OCR_Client_Options.hosts, roots, has_roots and add
`route: transport.Dedicated_Peer(1)` under OCR_OFFLINE_FIXTURE.
Keep `ocr_transport_open :: proc(client: ^transport.Client, options: ^OCR_Client_Options) -> bool`
and `ocr_transport_close :: proc(options: ^OCR_Client_Options)`. Off keep
the current real call. On replace grant construction with dedicated_single
then dedicated_open on options.hosts[:] with context.allocator. Preserve
false on either failure and the caller-specific errors.

Use the policy-pinned HTTPS host after lease and recheck. Keep API as
default, gcs.HOST selects STORAGE, oauth2.googleapis.com selects OAUTH.
For each use its own NOKO_OCR_TEST_<role>_PORT and _CA, spec.decimal
1..65535, os.read_entire_file with context.allocator, delete and checked
append into a distinct initialized store. No shared trust pool or new
HOME constraint. Preserve ocr_now's positive i64 range and real-time
fallback, WAIT_MS 1..30000 else ten seconds offline, ordinary 30 seconds,
earlier workflow deadline and cancellation. Preserve google_darwin.odin's
one bound policy need restriction, offline OAuth refusal and normal
family.hosts path. Cover OAuth, main profile, batch input and batch reader
separately. Retain profile cleanup before option destruction, distinct
logins, storage scope, generation, prefix reservation, consume and ticket
checks. Keep after_claim SIGKILL and intent storage faults.

## C. Wrike

Extend transport and `connector_wrike_darwin.odin`. Retain roots/open,
add `route: transport.Dedicated_Peer(len(spec.HOSTS))` under WRIKE_OFFLINE.
Replace wrike_test_setup with preparation inside the existing owner.
Keep all five inferred callers unchanged by using these private signatures.

```odin
wrike_offline_open :: proc(peer: ^Wrike_Offline_Peer) -> (^Wrike_Offline_Peer, bool)
wrike_open_host :: proc(h: ^Wrike_Host, home: string, create: bool,
                        cancel: ^transport.Cancel, peer: ^Wrike_Offline_Peer,
                        lifetime: time.Duration) -> bool
```

Off return nil,true and leave h.env.test nil. On initialize roots, parse
NOKO_WRIKE_TEST_PORT via parse_uint base 10, 1..65535, read TEST_CA
with wrike.read_input(-1, path, 64*1024, false, context.temp_allocator),
check append and dedicated_group with spec.HOSTS in order. Failure closes
and clears before nil,false. Return the same owner pointer on success.
After store open and environment initialization require the prepared peer
and `transport.dedicated_install(&peer.route, &h.env.test)` before active.
On failure close store and unwind app descriptor. Preserve exposed TEST_NOW
strictly positive decimal i64, host clock context, TEST_CUT exit 42 and
the real env.test check in mutation. Keep session and OAuth client opens,
lease failure close and deadlines unchanged.

Review CLI, wrike_workflow preview/bind/run and specialist_tracker together.
Keep tracker-owned offline storage through host close, policy liveness,
foreground interruption, TRACKER_TEST_CLOCK, STOP and FAIL marker-sync.
Wrike has **no refusing resolver** today. Require complete coverage of
www.wrike.com, app-eu.wrike.com and app-us2.wrike.com from spec.HOSTS,
including refresh and every allowed redirect authority and port. Compare
against grant_match's HTTPS 443 or exact-port rule. account.odin checks
the saved origin with spec.host_valid and oauth_darwin.form_post checks
the token host the same way. Both clients restrict hosts to that singleton.
transport.run checks host_allowed on entry and on redirect. For a listed
DNS host its ungranted alternative requires HTTPS 443, which already
matches the complete grant set. An omitted grant breaks that argument.
Check the exact set before installation and exercise omissions without DNS.
Keep OAuth response destruction and bounded body detachment before client
close. Block if any admitted
fixture hop can reach native resolution. Do not silently change resolver
semantics or claim sandbox denial proves route completeness.

## D. Resend

Extend transport and `connector_resend_darwin.odin`. Keep roots and unix,
add `route: transport.Dedicated_Peer(2)` under RESEND_FIXTURE. Retain
`resend_setup_fixture :: proc(fixture: ^Resend_Fixture, env: ^exec.Environment) -> bool`
and its destroy companion. Off leave env untouched. On require nonempty
matching HOME. Preserve optional NOKO_RESEND_FIXTURE_NOW via spec.decimal
through max(i64), rejecting supplied nonempty invalid or zero. Preserve
clock owner and later workflow context wrapping. Parse API_PORT and
DOWNLOAD_PORT independently via spec.decimal through 65535. Missing,
malformed or zero means omit that grant. Pass zero for each omission to
dedicated_optional with spec.HOST then download.resend.test and fixture
as owner. Initialize roots and call the unchanged resend_fixture_ca only
if either grant exists. Track initialization for cleanup. Even with neither,
require `transport.dedicated_install(&fixture.route, &env.routing)` with
the refusing resolver and nil roots. No nil routing on offline success.

Preserve direct fixture refusal exit 3, account secret wiping, preview
Denied, bind false and run Refused, all reply and cancellation mappings.
Keep registry API validation and independent policy-pinned anonymous
download open, no credential transfer, no new early refusal of an ungranted
download before metadata checks. Keep workflow environment, live/active,
claim/event sync faults and receipt publication. Neither C nor D removes
the public field finding in wrike/client_darwin.odin or
resend/execution/host_darwin.odin. Ordinary external consumers retain
literal field access, explicit setups and nil behavior. Removing either
field still needs the independent F3 compatibility decision.

## Acceptance examples for independent review

Use the unchanged process journeys with synthetic private HOME, isolated
descriptors, loopback-only TLS peers and DNS/external network denial.
Capture argv, sanitized output, terminal status, peer counts and wire
assertions, durable files, journal and recovery. Require real dispatch.
Do not substitute unit calls for interruption or accept an early skip.

| Existing journey | Required observations |
|---|---|
| tests/productivitynative/docs/workflow.py | Keep binary marker NOKO_DOCS_FIXTURE_OAUTH_PORT, help, catalog, preview, exact grants, refresh and scope refusal. Runs 80/82/84/86 exit 42 before-claim/after-claim/before-receipt/after-receipt with sends 0/0/1/1 and states ready/unknown/unknown/applied. Resume produces no new request or result. Only the first permits fresh reuse. Race 88/89 has one POST /v1/documents and one result. Retain 102/103 host cuts and receipt distinctions. |
| tests/wrike/workflow.py | tasks.create cuts after_receipt_commit:1, after_claim, after_receipt, after_result_sync, after_receipt_commit:2 exit 42 with 0/0/1/1/1 sends and planned/outcome_unknown/completed/completed/completed. Check used marker, status 4 on unknown, exact folder POST and no resend. |
| tests/resend/workflow.py | emails.send host cuts at first receipt, result sync, second receipt exit 42 with 0/1/1 sends. At result sync family accepted_pending and staged bytes coexist with only the literal receipt. Resume denied, ambiguous terminal, no sink. Keep child kills and claim sync failure. In read.py missing download port gives exit 1, no sink request or file. |
| tests/documentocr/workflow.py | Runs 4–7 after_claim, peer close, result sync, second receipt give SIGKILL/1/42/42, sends 0/1/1/1, consumed mode 0600 and terminal only for last two. Keep claim_close/claim_sync 15/16 exit 1, unknown status 5 and refused recovery. Swap private issuers independently and require TLS failure without fallback. |

Add paired checks per increment without changing counted rosters. Exercise
the typed operations from an importing consumer in the corresponding
ordinary define build and test build. Check zero owner rejection and
rejection of a copied nonempty peer with a foreign grant prefix,
occupied slot, missing roots, wrong host, both open failures, allocator
identity, pointer stability, unwind, cancellation and allocation failures.
Check invalid/empty HOME, times, ports 0/1/65535/65536 and malformed/oversize
CA according to each reader. Exercise all four Resend grant subsets, every
Wrike host and OCR role. Verify addresses, order, TLS, resolver results,
no ungranted dial, no secret in output and no extra claims. Mutate one
host, port mapping, resolver, install, selector or fallback at a time and
require the intended observation to fail under confinement. Off builds
must ignore fixture environment and expose no new route API. Use offline
inspection of options and denied network, never a live request.

## Selection, footprints and open gates

1. Freeze parent and each candidate independently. Compare real compiler
   inputs, imports, reachable operations, loads and links for ordinary
   CLI, CLI test, RUNHOST_DRIVER alone, each independent define and the
   exact combinations below, including test mode. Preserve all unrelated
   define combinations and external drivers. Check ordinary consumers
   still compile against the original transport and environment types.
   Reject accidental cross-enabling, including Docs-only CA use and
   Flowproof without OCR. Keep existing check modes and vet flags.
   * tests/native_completion/productivity.sh builds docs-cli from
     odin/cmd/noko with -vet-packages:main, RUNHOST_DRIVER=true and
     NOKO_DOCS_FIXTURE=true. Keep tests/google_docs/driver as gdocs-driver,
     local_journey docs and all other productivity selections.
   * social/services.sh and social/matrix.json under tests/native_completion
     require one service-fixture build of that entry with -vet-packages:main,
     RUNHOST_DRIVER, NOKO_WRIKE_OFFLINE, NOKO_RESEND_FIXTURE and
     DOCUMENT_OCR_OFFLINE_FIXTURE all true. Keep wrike-workflow,
     resend-workflow, documentocr-workflow including its work argument,
     service-consumer-units (2), ordinary service-discovery, matrix pins,
     missing/duplicate controls and test_social.py.
   * tests/flowproof/runtime.py builds service with RUNHOST_DRIVER,
     NOKO_WRIKE_OFFLINE and NOKO_RESEND_FIXTURE true only. Preserve separate
     noko, noko-test with UNIT and RUNHOST_DRIVER, publication traces,
     wrike.tasks.create, resend.emails.batch/update, pre-dispatch controls,
     trace digests and complete driver logs. Keep all standalone family
     CLI, peer, tracker, storage, Google auth and importer checks.
2. Expect no production path or import delta, including the fourteen
   browser launch graphs and odinEdges for both Darwin architectures.
   Require both launch gates, controls and separate test exports. Compare
   services/export.py source snapshots for every role reaching changed
   bytes, including transport even when selectors are off. Preserve toolchain,
   driver and before/after pins. Require old-pin refusal on changed inputs
   and independent review of exact digest bindings before integration.
   No refresh from observed output. Keep suffix-filtered and staged
   consumers intact, especially productivitynative/consumer/stage.py's
   unique client_open and main replacements, six grants and refusal 125,
   catalog parity, Gmail action, public workflow, Home Assistant, Google
   service, Deskproof and Inboxproof inventories and seals. Preserve
   mutation anchors including OTLP endpoint exclusion. No staging here.
3. On the original physical tree retain all three connector-base loops,
   Gmail's sole block exception, plugin_catalog rules and both Matrix
   greps. Expected cumulative first-loop files / plugin command files /
   Matrix setup lines are 21/12/34 at parent, 20/11/32 after A,
   19/10/31 after B, 18/9/27 after C and 17/8/26 after D. Compare actual
   residual paths and lines independently. Never subtract known failures.
   Calendar still leads on this parent. Preserve the specialist assignment
   refusal, tagged tests, public declarations, X, reply, registry and TLS
   findings pending their own changes. Keep negative controls for comments,
   inactive branches, names, imports and forbidden transport operations.
   Reconcile intervening slices separately.
4. Carry forward the entire [inventory acceptance ledger](connector-shipping-source-inventory.md#acceptance-ledger-for-the-coordinator),
   including package exclusions, fatal bad memory, safety, sanitizers,
   check modes, existing counts, formal bounds, witnesses, replay and
   mutation controls. No new transition system or exact algorithm is
   proposed. A change to recovery, timing calculations or hop policy
   requires separate review before implementation. Coordinator owns all
   execution and final full-suite integration. Record revision, inputs,
   terminal status and complete log path per check. Unavailable, masked,
   partial and timed-out checks remain open. This design records no pass.
