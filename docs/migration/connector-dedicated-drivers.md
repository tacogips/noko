# Direct CLI fixtures for Docs, Document OCR, Wrike and Resend

Revision against `0ce1d9c89ffe8d5c35031fbfb98c492cb69f58eb`. Source inspection
only. No staging, selector, validation, pin or model change is authorized here.

## Order and decision

1. **A alone is the first candidate.** Design approval precedes implementation.
   One writer adds the pair facility and its importing probes first, then
   converts Docs on that exact source. Review and integrate together. No
   unused single, group, optional or environment API in this change.
2. **B waits for A.** Rebase on the reviewed integrated parent, recount and
   budget again. Extend the shared declarations and probes for single first,
   then convert OCR. Review together. The command files and process journeys
   are distinct, but neither branch can independently own the shared gate,
   discriminator, validation, harness, snapshot bindings or cumulative counts.
   No parallel consumer merges. Independent analysis of journeys can proceed.
3. **C and D are held separately** on their respective [F3 public
   contracts](connector-shipping-source-inventory.md#public-consumers-f3).
   Landing A or B unblocks neither. Their sections below are preservation
   requirements for future designs. No transport extension, consumer edits
   or scan credit for either here. Reconcile every subsequent change serially
   on its real parent, even if the two interface reviews proceed independently.

## Boundary

The command selects the admitted origin, private file rules, clock and cut
points. Transport constructs and validates stationary TLS routing storage,
refuses DNS and opens an existing client in place. Only transport forms the
setup borrow for that client. The existing public Client.options.test makes
the borrow observable until close. Never project, save, forward or mutate it
in command code. No setup return, output slot, setter, alias, type erasure,
environment injection or generic callback exposing a setup. Review field
access as well as declarations. A clean text search cannot establish this.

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

In A use only Invalid and Pair, capacity two and a pair-only opener.
B adds Single, capacity one and generalizes the same opener and private
initializer to the two fixed shapes. The final A+B interface is shown here.
Use private helpers and discriminator where visibility permits.

```odin
Dedicated_Kind :: enum u8 {Invalid, Pair, Single}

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
```

* In B the group guard becomes Darwin AND (NOKO_DOCS_FIXTURE OR
  DOCUMENT_OCR_OFFLINE_FIXTURE). Pair and its resolver require the former,
  single and its resolver the latter. Gate validation arms too. Reject a
  disabled kind even in manually populated storage. No constructor accepts
  a kind, callback or context from the importer.
* Private dedicated_init takes peer, internal kind, matching fixed arrays of
  names and ports and roots. Single wraps one element. Require nonnil fresh
  zero storage, exact enabled kind and arity, distinct nonempty names,
  positive ports and nonnil roots before writing. Fill all N grants once in
  order at 127.0.0.1 with plain false. Borrow static or policy-owned strings,
  never parameter arrays. Bind setup.grants to p.grants[:], roots to the
  supplied store, ctx and all hooks except resolve to nil. For unmatched
  names pair returns one synthetic 127.0.0.1 answer (refused by address
  policy), single zero answers. Never use native DNS. Publish kind last.
  No allocation or self-pointer into a returned temporary.
* Before opening validate enabled kind, arity, count and exact backing
  address before following the prefix, roots, resolver identity, nil ctx
  and other hooks, names, ports and TLS-only addresses again. Require
  a fresh nonnil client and exactly one matching host. Reject nil, zero,
  copied, occupied or inconsistent inputs with .Invalid_Request without
  disturbing a live client. Otherwise return exactly
  `client_open(client, {hosts = hosts, test = &p.setup}, allocator)`.
  Preserve client_open's own host validation and failures. No caller edits
  the representation. Odin package imports alone do not enforce that rule.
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

### Physical budget

At the reviewed revision `wc -l` on transport.odin gives 767, and on
docs_workflow_darwin.odin, connector_documentocr_darwin.odin,
connector_wrike_darwin.odin and connector_resend_darwin.odin gives
378, 697, 512 and 162 respectively. Strictly below 1,000 leaves **232**
transport lines (999 − 767). Plan 140 for A (30 declarations and guards,
45 initialization and resolver, 55 validation and open, 10 comments and
spacing), 70 additional for B (20 guards and kinds, 25 wrapper and resolver,
25 shared validation changes). Projected 907 then 977 leaves 22 spare.
These are estimates, with no allocation for C/D. Record actual full physical
counts including comments, blank lines and any unterminated last line before
and after each step. Rebudget before proceeding if estimates slip. At 1,000
or more stop. No compression, unrelated relocation, suffix trick or scan
exception. A cohesive same-package file split needs separate prior review
of physical inventories, staged consumers, both architectures' fourteen
launch graphs, locks, controls and snapshots. No such split in A or B.

## A. Docs

Change only transport.odin and `odin/cmd/noko/docs_workflow_darwin.odin`
in production. Keep Docs_Fixture_Peer.roots and open, adding
`route: tr.Dedicated_Peer(2)` only under DOCS_FIXTURE. Use private

```odin
docs_fixture_peer :: proc(peer: ^Docs_Fixture_Peer, home: string) -> bool
docs_client_open :: proc(peer: ^Docs_Fixture_Peer, client: ^tr.Client,
                         hosts: []string, allocator: mem.Allocator) -> tr.Code
```

Use compile-time `when DOCS_FIXTURE` with explicit else in **both**
procedures, replacing the runtime branch in docs_fixture_peer. Require
fresh storage on entry. Set peer.open immediately after cert_store.init.
On CA or pair failure destroy peer.roots, clear the peer including open
and return false inside preparation, even for a direct caller. Use the
same guarded destroy-and-clear on normal retirement. The outer defer
checks the current flag at unwind, so partial failure cannot double free.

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
in that order to dedicated_pair. Two independent peers may use different ports and issuers.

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

Extend transport and only `odin/cmd/noko/connector_documentocr_darwin.odin`
in production. Keep both route uses inside `when OCR_OFFLINE_FIXTURE`. Keep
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
separately, plus the fifth owner in google_darwin.odin:187–191.
Retain profile cleanup before option destruction, distinct
logins, storage scope, generation, prefix reservation, consume and ticket
checks. Keep after_claim SIGKILL and intent storage faults.

## C and D prerequisites

Wrike opens inside client_darwin.odin:103 and oauth_darwin.odin:209.
Resend opens inside execution/host_darwin.odin:124 and :218. A command
peer cannot install a setup in either environment. Any double-pointer
installer could fill an arbitrary slot, including in combined builds.
Keep the existing sources and findings visible until each F3 review
accounts for literal public fields, nil behavior, explicit setup callers,
positional construction, copies and every driver in ordinary and test builds.
Removing, hiding or conditionally changing those fields breaks compatibility.
If preserving the old contract and the physical scan cannot both be shown,
the gate stays open. No implicit permission to drop either requirement.

Evaluate a family-owned typed opener at **both** opens per family following
the inventory's Registry_Client_Open contract. Bind the private production
hosts-only operation at entry. A future fixture operation must retain its
typed peer through the last client close, forward the exact client, hosts
and allocator, reject occupied bindings unchanged and never return routing
storage. No second business path. Require a reviewed command boundary
without a setup slot, compatibility evidence, exact signatures, lifetime
and failure tests and a fresh physical budget before either conversion.

## C. Wrike (held)

Preserve roots/open in Wrike_Offline_Peer, one grant per spec.HOSTS entry
in order at the same checked port. Preserve the five caller lifetimes of
wrike_offline_open and wrike_open_host. Off retain nil,true and ordinary
nil routing. On initialize roots, parse
NOKO_WRIKE_TEST_PORT via parse_uint base 10, 1..65535, read TEST_CA
with wrike.read_input(-1, path, 64*1024, false, context.temp_allocator),
check append and validate complete coverage. Failure closes
and clears before nil,false. Keep the same owner on success. Require
successful binding before activation. On late failure close store and
unwind app descriptor. Preserve exposed TEST_NOW
strictly positive decimal i64, host clock context, TEST_CUT exit 42 and
the real env.test check in mutation for existing callers. A future
typed path must demonstrate equivalent cut eligibility without enabling
cuts on ordinary calls. Keep session and OAuth client opens,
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
Check the exact set before binding and exercise omissions without DNS.
Require transport-enforced refusal before native lookup even with a missing
grant. The current nil resolver cannot provide this guarantee. Require
separate review of the refusing resolver, its error mapping and equivalence
on all admitted hops before proceeding. Sandbox denial alone proves neither
coverage nor refusal. Keep OAuth response destruction and bounded body
detachment before client close.

## D. Resend (held)

Retain resend_setup_fixture and resend_destroy_fixture ownership. Preserve
Resend_Fixture.roots and unix and explicitly add `has_roots: bool` in the
future design. Off leave env untouched. On require nonempty matching HOME.
Preserve optional NOKO_RESEND_FIXTURE_NOW via spec.decimal through max(i64),
rejecting supplied nonempty invalid or zero. Keep env.ctx bound to the clock
owner when selected and preserve later workflow context wrapping. The
refusing resolver ignores context. Use nil resolver context and no raw
owner argument. Verify no observer relies on the previous context.

Parse API_PORT and DOWNLOAD_PORT independently via spec.decimal through
65535. Missing, malformed or zero means omit that grant. Compact only
present grants in order, spec.HOST then download.resend.test, TLS only
at 127.0.0.1. Initialize roots only for a nonempty prefix, immediately set
has_roots, then call unchanged resend_fixture_ca. On partial failure or
retirement destroy only if has_roots and clear storage and flag once.
With neither grant keep nil roots and empty grants. Every successful
offline binding still requires the synthetic single loopback answer for
unmatched names, refused by address policy. Never fall back to system DNS.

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

### Additional importing probes

Place these **future** files only under `tests/dedicated_drivers/$family/`.
Use docs and ordinary in A, add ocr in B. Reserve wrike and resend pending
their F3 designs. Each directory has the same layout.

* `cases.odin`, package `dedicated_cases`, exports `exercise :: proc() -> bool`.
  Import tr from `../../../odin/connectors/transport` directly. Call the
  family's public operation unconditionally in that family's source, with
  no ODIN_TEST guard. Docs calls dedicated_pair then dedicated_open twice,
  OCR calls dedicated_single then dedicated_open for each role. Ordinary
  calls the existing hosts-only client_open, inspects nil routing and closes
  without sending. Future C/D cases must also import the actual wrike or
  resend/execution package and exercise both accepted family entry points.
  Do not invent stand-ins while those interfaces remain undecided.
* `driver/main.odin`, package `main`, imports cases from `..`. Its main
  calls cases.exercise once, exits 1 on false and prints a fixed family
  success marker only on completion. No test-only dependency.
* `cases_test.odin`, package `dedicated_cases`, imports core:testing.
  Its sole local `@(test) paired` calls testing.expect(t, exercise()).
  The ordinary executable never depends on this file. Inspect both compiler
  input lists. No dependency from odin/ into tests/, added command source,
  transport test, service-consumer test, matrix row or launch graph edge.

Coordinator invocation from checkout root on Darwin, once per row and mode
from scripts/check-modes.sh. Use a clean environment, synthetic private HOME,
private run directory per AGENTS.md and fresh absolute `out` under .raven
per row/mode. These are foreground POSIX shell templates. Set positional
arguments to exactly the flags in each row. Require successful builds
before execution and capture each terminal status and full log separately.

```sh
. scripts/check-modes.sh
pkg="tests/dedicated_drivers/$family"
vet='-vet -vet-nil-deref -vet-uninitialized -vet-atomic-access'
attr=-custom-attribute:raven_checked,raven_wrap
unit='-build-mode:test -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_LOG_STATE_CHANGES=true'
deny='(version 1) (allow default) (deny network*)'
for mode in $check_modes; do
    odin build "$pkg/driver" "-o:$mode" -debug $vet "$attr" "$@" "-out:$out/driver-$mode" || exit $?
    /usr/bin/sandbox-exec -p "$deny" "$out/driver-$mode" || exit $?
    odin build "$pkg" "-o:$mode" -debug $vet "$attr" $unit "$@" "-out:$out/units-$mode" || exit $?
    /usr/bin/sandbox-exec -p "$deny" "$out/units-$mode" || exit $?
done
```

| family | positional arguments for both builds |
|---|---|
| ordinary | none, then separately `-define:RUNHOST_DRIVER=true` |
| docs | `-define:NOKO_DOCS_FIXTURE=true` |
| ocr | `-define:DOCUMENT_OCR_OFFLINE_FIXTURE=true` |
| wrike (held) | `-define:NOKO_WRIKE_OFFLINE=true` |
| resend (held) | `-define:NOKO_RESEND_FIXTURE=true` |

Require the family marker and exactly dedicated_cases.paired started and
passed in its own suite. No filtering or skipped branches. Repeat each
implemented probe with each applicable combined flag vector in the next
section and both A+B selectors together after B. For negative visibility
use the same unconditional family package against no defines, RUNHOST alone
and vectors omitting that family, including the other selector alone.
These constructor negatives apply to A/B. C/D require separate interface
visibility controls that preserve ordinary external access. Use `odin check "$pkg" -no-entry-point -o:none -debug
$vet "$attr" "$@"` and the above unit build with separate output. Require
the specific unavailable constructor diagnostic, plus absence of peer and
open declarations in the selected source when neither selector is enabled.
Inspect each declaration guard independently. A missing input, unrelated
failure or a first error masking another symbol proves nothing. Pair each
negative with its enabled positive and the ordinary success control.

Exercise nil and zero peers, missing roots, duplicate names, zero ports,
wrong host, wrong kind, occupied client and reinitialization unchanged.
Only in the negative probe make a shallow copy of a prepared nonempty
peer while the original remains live. Require rejection of its foreign
prefix before use. Never copy roots or a live client. Observe the real
options in place until close, including prefix address, allocator backing,
resolver results and cleared client after close. Use separate live peers,
fail the first then second open independently (matching uppercase names
to reach client_open rejection), check short circuit and unwind. Sweep
failing allocators at actual allocating steps through success. The opener
itself allocates nothing. Keep cancellation and join checks. C/D must add
occupied binding and missing owner rejection where an owner is required.

### Command evidence

The probes cannot call private main procedures. Keep the actual ordinary
CLI and fixture CLI builds from the pinned runners below. For a standalone
production control use `odin build odin/cmd/noko "-o:$mode" -debug $vet
"$attr" -vet-packages:main "-out:$out/noko-$mode"` with no defines.
Run `/usr/bin/sandbox-exec -p "$deny" "$out/noko-$mode" --help` with
fixture variables absent and poisoned, compare status and output to parent,
and retain ordinary service-discovery and denied-network command controls.
Help alone cannot prove route selection. Compare reachable opens and
selected source, and exercise real fixture dispatch with the existing
loopback profiles. For independent ordinary define builds use the production
command above with a unique output and the exact row arguments appended,
without `$unit`. For the corresponding CLI test build append `$unit` as well
and run the existing named CLI selections with their original inputs.
Never invoke a test binary as a CLI. For process evidence use the pinned
runner builds, including RUNHOST_DRIVER and all companion selectors below.
Preserve these journey argument lists under python3 -B
from the existing runners (each path relative to checkout root).

```sh
python3 -B tests/productivitynative/docs/workflow.py "$docs_cli" "$gdocs_driver" "$empty_private_directory"
python3 -B tests/wrike/workflow.py "$service_fixture"
python3 -B tests/resend/workflow.py "$service_fixture"
python3 -B tests/documentocr/workflow.py "$service_fixture" "$work"
```

The reviewed checkout marks tests/google_docs/driver/main.odin,
tests/documentocr/workflow.py, tests/resend/workflow.py and
tests/resend/read.py skip-worktree and lacks those files. The coordinator
needs the complete matching sources before those journeys can close.
Keep all commands and pins intact. No partial tree or substitute earns
acceptance. Use the process journeys and isolated mutation controls for
command-specific cleanup, refusal and failure ordering. Require evidence
at the actual call sites even if the importing probe passes.

Check invalid/empty HOME, times, ports 0/1/65535/65536 and malformed/oversize
CA according to each reader. Exercise all four Resend grant subsets, every
Wrike host and OCR role. Verify addresses, order, TLS, resolver results,
no ungranted dial, no secret in output and no extra claims. Mutate one
host, port mapping, resolver, binding, selector or fallback at a time and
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
   19/10/31 after B, 18/9/27 after C and 17/8/26 after D. The last two are
   historical command-only projections in that order, conditional on no
   other changes. They cannot authorize C/D or predict the F3 declaration
   deltas. Keep the original targets and account separately for each
   changed public row on its reviewed parent. Compare actual
   residual paths and lines independently. Never subtract known failures.
   Calendar still leads on this parent. Preserve the specialist assignment
   refusal, tagged tests, public declarations, X, reply, registry and TLS
   findings pending their own changes. Keep the transport roster gate at
   seven despite the inventory's
   seven policy declarations plus signed_copy_test.odin. Reconcile selection
   without filtering or dropping the wipe assertion. Keep negative controls
   for comments,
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
