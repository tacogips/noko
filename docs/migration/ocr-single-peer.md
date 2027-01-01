# Document OCR single peer on integrated Docs

Design only, against `cde6007ddd8fcbf49a205cbd4ceca7dae6545bd6`.
This rebases [B](connector-dedicated-drivers.md#b-document-ocr). The complete
[acceptance ledger](connector-shipping-source-inventory.md#acceptance-ledger-for-the-coordinator)
and the dedicated drivers' acceptance examples, importing probes, command
evidence and selection gates remain requirements. Evidence here is inspection
of tracked source, including sparse omissions. No verification verdict.

## Decision before implementation

A is present in transport, Docs and the two importing suites. Its pair is
fixed at the initializer and opener. Its guard covers the entire block.
The old line estimates and residual projections cannot authorize B.
Require independent approval of this rebased design on the integrated A
bytes, including the generic call change in the Docs test, guard truth table,
budget and separate binding reviews below. Confirm A's review and evidence
against the intended parent with the coordinator. Presence in Git alone
does not certify those gates. If the parent moves, reconcile overlapping
edits, counts, selectors and pins before starting. B remains pending.

One writer, one reviewed implementation increment after approval. First
generalize the existing block in `odin/connectors/transport/transport.odin`
and pair it with the Docs probe adjustment and three OCR probe files below.
Then convert only the options, cleanup and opener in
`odin/cmd/noko/connector_documentocr_darwin.odin`. Review the two parts
together. Do not land a spare transport facility. No other production,
runner, validator, matrix, pin, generated source, model or workflow edit.
Leave Google, intent storage, Docs production, Calendar/Sheets and their
tagged dependency, GitHub opener and reply split alone. No C/D changes
or credit. Their public environment contracts still need separate F3
decisions on both opens, ordinary literal users and compatibility.

### Physical ledger

Count all physical lines, including comments, blank lines and any final
unterminated line. Paths below the test root are under
`tests/dedicated_drivers/`. The right columns are planning ceilings for
this increment, not measured results.

| File | Parent | Net allowance | Planned maximum | Room to 999 then |
|---|---:|---:|---:|---:|
| transport.odin above | 832 | 70 | 902 | 97 |
| connector_documentocr_darwin.odin above | 697 | 25 | 722 | 277 |
| docs/cases.odin | 253 | 1 | 254 | 745 |
| ocr/cases.odin | 0 | 300 | 300 | 699 |
| ocr/cases_test.odin | 0 | 9 | 9 | 990 |
| ocr/driver/main.odin | 0 | 10 | 10 | 989 |
| Total touched implementation and probes | 1782 | 415 | 2197 | per file |

A grew transport 767 to 832 (+65) and docs_workflow_darwin.odin 378
to 402 (+24). Transport has 167 free lines today. Reserve 20 for gates
and kind, 20 for wrapper and resolver, 30 for shared checks and lifetime
comments. OCR reserves 12 for conditional layouts and 13 for ownership
and delegation. Unchanged Docs test and driver have 9 and 10 lines,
ordinary cases/test/driver 15/9/10. Record actual before and after counts
and totals at each step. Rebudget with review before exceeding any plan.
Stop at 1,000 in any file. No compression, relocation, suffix workaround
or exemption. A cohesive split requires separate advance review of physical
inventories, staged consumers, launch graphs, locks, snapshots and controls.

### Recount on original sources

Apply the inventory's three source_rules loops literally. First loop
excludes transport and test suffixes and excises only Gmail's first
brace-counted fixture block. Count matching files separately from references
(including comments and inactive declarations). Each matching line here has
one matched word. Do not project from the pre-Calendar/Sheets table.

| Predicate | Integrated A | B projection |
|---|---:|---:|
| First loop command files / Setup / Grant | 9 / 14 / 5 | 8 / 13 / 4 |
| First loop connector files / Setup / Grant | 9 / 10 / 1 | 9 / 10 / 1 |
| First loop files / matching lines | 18 / 30 | 17 / 28 |
| plugin_catalog non-test command files naming Test_Setup | 9 | 8 |
| Matrix setup grep after lanes exclusion, files / lines | 19 / 28 | 18 / 27 |
| Matrix specialist assignment grep | 1 | 1 |

Only OCR lines 209–210 disappear from the word scan. The transport type
definitions remain one each. In transport.odin the two Test_Setup and
three Test_Grant references outside their definitions remain unchanged.
The dedicated block goes from six declarations to eight, three public
to four. Dedicated_Peer occurrences there go from four to five including
its declaration, dedicated_init from two to three including its definition.
Keep one resolver binding and one identity check per enabled family.
Docs production still has one peer type use, one pair call and one open
call. Its cases file goes from seven to eight peer type uses with ten pair
and 21 open calls unchanged. OCR_Client_Options goes from one physical
declaration to two mutually exclusive ones, still one selected, with
seven uses in the OCR file and one in Google. Remove both field
declarations and all construction and use of options.grant and options.test
(239–242, two references to each field), including the anonymous resolver
and fixture client_open. Direct transport.client_open calls here go 2 to 1.
Retain the off client_open. Add one conditional route field, one single
call and one open call. No added raw setup/grant declaration or reference
in the command. Matrix still sees 14 test lines in ten files and
specialist_matrix_darwin.odin:249 still assigns settings.test. Keep
pluginexec's types.odin rule. Residual command line counts for the first
loop are Resend 2, Wrike 6, events chat/checkpoint/relay/reply fixture/reply
worker 1/1/2/1/3 and specialist Matrix 1. Connector rows are eventchat,
both metamarketing files, Resend execution, soceffects, thread, webhooky
and Wrike with one each and X reader_probe with three including its comment.
Expect Resend first in sorted command paths. Compare actual path and line
lists, not just totals. All existing refusals remain visible. Preserve
transport/auth bans and registry filename rules including tests independently
of earlier failures. Run original negative controls for names in comments,
inactive and tagged sources, imports, Gmail boundaries, registry, TLS,
environment, output and process operations. Never subtract known failures.

## Typed boundary and selector proof obligations

D means `#config(NOKO_DOCS_FIXTURE, false)`, O means
`#config(DOCUMENT_OCR_OFFLINE_FIXTURE, false)`. Use the actual expressions
in compile-time guards. Replace the outer guard at transport:55 with
`when ODIN_OS == .Darwin && (D || O)`. Within it use independent positive
`when D` and `when O` groups for each family constructor and its private
resolver. Keep the discriminator private, stable in every enabled build,
Invalid zero, Pair 1, Single 2. Its presence is never authority. Keep the
same peer layout and a single initializer and opener.

```odin
@(private)
Dedicated_Kind :: enum u8 {Invalid, Pair, Single}

Dedicated_Peer :: struct($N: int) {
    kind: Dedicated_Kind,
    grants: [N]Test_Grant,
    setup: Test_Setup,
}

@(private)
dedicated_init :: proc(p: ^Dedicated_Peer($N), kind: Dedicated_Kind,
                       names: [N]string, ports: [N]u16, roots: ^cert_store.Store) -> bool

dedicated_pair :: proc(p: ^Dedicated_Peer(2), names: [2]string,
                       ports: [2]u16, roots: ^cert_store.Store) -> bool
dedicated_single :: proc(p: ^Dedicated_Peer(1), name: string,
                         port: u16, roots: ^cert_store.Store) -> bool
dedicated_open :: proc(p: ^Dedicated_Peer($N), client: ^Client,
                       hosts: []string, allocator: mem.Allocator) -> Code
```

This adds two procedure declarations, one public, and one enum member.
Generalize two signatures in place. No extra peer, setup type, overload,
public kind selector or new import. Private dedicated_pair_resolve and
dedicated_single_resolve both have type `proc(rawptr, string, []Address) -> int`.
Pair keeps zero for empty output and otherwise writes one synthetic
127.0.0.1 refused by address policy. Single always returns zero without
writing. Neither performs native lookup. Do not interchange them.

* At **both** initialization and open, start with no accepted resolver.
  Select the exact procedure only under compile-time D and N == 2 with
  runtime kind Pair, or compile-time O and N == 1 with runtime kind Single.
  Reject no selection, including invalid, unknown, wrong arity and disabled
  kinds even for hand-built peers. No runtime reference to an excluded
  symbol. Put pair-only indexing and duplicate checks inside compile-time
  N == 2. Use raw_data on the full backing slice for prefix identity so
  unsupported zero capacity never needs index zero. Reject unsupported
  shapes before access. Both enabled arms must coexist.
* Pair passes its arrays unchanged. Single wraps name and port in [1]string
  and [1]u16. Before writing require nonnil wholly zero peer, nonnil roots,
  valid selection, distinct nonempty names and nonzero ports. Fill exactly
  N ordered grants, 127.0.0.1, plain false. Borrow string data only.
  Bind p.setup.grants to p.grants[:], roots to the supplied store, resolve
  to the selected procedure, ctx/sleep/wall/dialed/first_write_admitted nil.
  Publish kind last. Failure returns false unchanged.
* At open require nonnil peer and fresh nonnil all-zero client, exactly
  one host, enabled selection, exact slice length and backing pointer
  before using any grant, nonnil roots, exact resolver identity and every
  other hook and ctx nil. Revalidate all grant fields, distinctness and
  singleton membership. Reject inconsistencies with .Invalid_Request,
  preserving occupied clients. Otherwise return exactly
  `client_open(client, {hosts = hosts, test = &p.setup}, allocator)`.
  Keep its own host checks, codes, signature and Options unchanged.
  Neither preparation nor open allocates. Only transport forms this borrow.
* Keep the existing public client.options.test observable until close.
  Inspect all field uses. Command code never reads, copies, mutates, exports
  or forwards that pointer or peer internals. No setter, output slot,
  alias, raw context, injectable callback, fixture import, global,
  alternate dispatch, endpoint or any_host. Keep authority, grant_match
  (TLS 443 or exact port), TLS name, redirect, address, credential, lease,
  admission and first-write checks on every hop. No live fallback.

## Command ownership

Use top-level `when OCR_OFFLINE_FIXTURE` and explicit else, each declaring
private OCR_Client_Options with hosts [1]string, roots cert_store.Store,
has_roots bool. Only the on form adds route transport.Dedicated_Peer(1).
Keep private `ocr_transport_open :: proc(client: ^transport.Client, options: ^OCR_Client_Options) -> bool`
and `ocr_transport_close :: proc(options: ^OCR_Client_Options)`. Off use
`transport.client_open(client, {hosts = options.hosts[:]}) == .None`.
On require fresh options except hosts and fresh client, reject reuse before
overwriting roots. Preserve existing parsing and acquisition. Replace only
the fixture wiring with the short circuit

```odin
return transport.dedicated_single(&options.route, host, u16(port), &options.roots) &&
       transport.dedicated_open(&options.route, client, options.hosts[:], context.allocator) == .None
```

No second attempt. API is default, gcs.HOST selects STORAGE,
oauth2.googleapis.com selects OAUTH. Each uses its own NOKO_OCR_TEST_
role plus _PORT and _CA, spec.decimal 1..65535 before narrowing.
Read via os.read_entire_file with context.allocator, defer deletion of the
original PEM with that allocator, init a separate store per owner, set
has_roots immediately, check append_pem. No combined store, new HOME
constraint or Docs size cap. On missing, unreadable, parse, append,
constructor or open failure return false. Every caller already registers
options cleanup before possible acquisition. Keep that single rollback
owner even on partial failure. Destroy iff has_roots, then zero the options
including route and flag. No double destruction on repeated cleanup.

| Stationary owner | Open, failure and unwind |
|---|---|
| ocr_execute oauth_options / oauth | After store open, fixed OAuth singleton. Failure returns 1 directly. Success defers client close above options retirement. Lives through all profile work. |
| ocr_execute opts / main_profile | Read and confirmed apply connect after validation. Failure account_or_policy_denied 3. Preserve read_unavailable 1 and plan/status paths without speculative main opens. Cleanup profile before opts. |
| ocr_effect batch.input_opts / batch.input | Storage reader first in batch plan/apply, storage_authority_denied 3. Pending batch status connects it second, failure stays pending 4. |
| ocr_effect batch.read_opts / batch.read | OCR reader second in batch plan/apply and optional linked delete reader, reader_policy_denied 3. Pending batch connects reader first, pending delete only linked reader. Missing link, binding mismatch or connect failure in those reconciliation paths keeps pending 4. |
| google_darwin.odin:187–215 ocr_options / client | Off retains family.hosts and .Unsupported with transport.code_text. On requires need_count == 1 and is_policy_service, else .Unsupported “The OCR fixture accepts only bound Google profiles.” OAuth failure .Unsupported “OCR fixture transport unavailable.” Keep policy validation and env.now override. Client closes before options, policy arena survives both. |

Unwind batch read profile, input profile, read options, input options even
after a partial open. ocr_cleanup closes the client, destroys summary,
fresh summary and lease. Keep enclosing main and OAuth owners, store and
128 MiB scratch alive through nested work. Use lifetime comments. Never
move profiles, batch, options, roots, initialized client (wipe points
inside it) or peer. Hosts borrow static or policy bytes through close.
Keep the thread-safe backing allocator, worker cancellation, last callback,
physical join and response destruction before release. No retained temp
strings, no reliance on defers after process death.

Keep ocr_connect's pin and HTTPS prefix, temporary profile-active admission
around policy_lease, reset, status and second pin before origin[8:], then
the same connection and admission. Preserve indexed authority, distinct
logins, storage gcs.ALL, generation, scope and protection checks, body and
file identity, fingerprint, re-list, prefix reservation, liveness, ticket,
exclusive consume, claimed flag, after_claim SIGKILL and matches_dispatch
before send. Keep intent/store_darwin.odin's independent O guard, real
descriptor close before claim_close injection and claim_sync directory
failure leaving the claim. Preserve receipt save before output and all
delivery mappings. In workflow dispatch keep nonempty success first,
claimed or 4/5 Lost, inactive Stopped, refused Refused, otherwise Failed.
Keep NOW positive decimal through max(i64) else wall time, WAIT_MS 1..30000
else ten seconds offline, ordinary 30 seconds, earlier workflow deadline
and work cancel. No changes to arithmetic, policy or recovery.

## Importing proof and control vectors

At docs/cases.odin:59 bare nil cannot supply N for generic inference.
Declare `nil_peer: ^tr.Dedicated_Peer(2)` and pass it as first argument
to the same refusal assertion. Retain every other Docs case, including
typed peer with nil client, uppercase first/second failure and unwind.
Use a typed nil peer of capacity one in OCR too. Never weaken a negative
to make polymorphism compile. Hold for pinned compiler evidence on
generic lengths, private enum field use, proc identity and all guards.

Add only the following OCR files, mirroring integrated A.

* ocr/cases.odin, package dedicated_cases, imports core:crypto/cert_store,
  core:mem and tr "../../../odin/connectors/transport". Export
  `exercise :: proc() -> bool`. Unconditionally call dedicated_single
  and dedicated_open for separate OAuth, API and Storage peers. No
  ODIN_TEST or selector wrapper around the tested operation.
* ocr/driver/main.odin, package main, imports cases "..", core:fmt and
  core:os. Call exercise once, exit 1 on false, else print exactly
  `dedicated-drivers ocr ok`.
* ocr/cases_test.odin, #+test, same cases package, core:testing,
  sole @(test) paired calling testing.expect(t, exercise()).

Keep tests out of ordinary driver inputs. No new edge from odin into
tests or a fixture package, including via aliases, transitive imports or
test builds. Preserve existing test-only edges such as loop_server_darwin_test
to tests/graphql_loop_views/fixture. No reuse of the tagged Calendar/Sheets
helper in ordinary sources. Inspect physical imports, active declarations,
instantiations, actual compiler inputs, dependencies, loads and links,
including private staged copies, independently. Compare unchanged ordinary
external consumers and literal Options, Client, Test_Setup and Test_Grant
uses. No change to existing public operations outside the dedicated block.

For each mode from scripts/check-modes.sh follow the exact
[foreground probe template](connector-dedicated-drivers.md#additional-importing-probes)
and [CLI controls](connector-dedicated-drivers.md#command-evidence).
Each letter is one `-define:NAME=true` in listed order. R is RUNHOST_DRIVER,
W NOKO_WRIKE_OFFLINE, S NOKO_RESEND_FIXTURE, D NOKO_DOCS_FIXTURE, O
DOCUMENT_OCR_OFFLINE_FIXTURE. Each vector is a separate ordinary build
and separate test build, including the no-define test. Use both CLI and
importers. Test adds only `-build-mode:test -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
-define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_LOG_STATE_CHANGES=true`
to the corresponding control. Retain -debug, four vets, raven_checked
and raven_wrap attributes, CLI -vet-packages:main and unique outputs
for these controls. Preserve pinned runner flags separately.

| Darwin vectors | Public peer and open | Docs pair | OCR single |
|---|---|---|---|
| none, R, W, S, R W S (Flowproof) | absent | absent | absent |
| D, R D (productivity) | present | enabled | absent |
| O, R O, R W S O (social) | present | absent | enabled |
| D O, R D O, R W S O D | present | enabled | enabled |

Also check explicit false and non-Darwin exclusion. Neither ODIN_TEST nor
another selector enables a family. Run ordinary hosts-only control in
every row, observing nil test, unchanged hosts pointer and no endpoint
or any_host. Run each enabled family's driver and paired suite, including
both independently in combined builds. Require exact family success
marker and exactly dedicated_cases.paired started and passed per suite.
Use deny-all-network confinement. For absent constructors require the
specific missing member in ordinary `odin check -no-entry-point -o:none`
with the same vets, attributes, debug and vector, and separate unit build.
Check peer and open absence independently when both off. Check private
kind, initializer and each resolver inaccessible to importers even on.
Use isolated one-symbol control inputs outside the product in coordinator
scratch when diagnostics mask each other, with matched positive imports
and selected-source inspection. A private symbol error alone cannot
prove its definition excluded. No missing file or unrelated error counts.

Exercise invalid/zero, wrong and disabled kinds at matching capacity,
wrong capacity with otherwise valid fields, and crossed resolvers when
both enabled. Use inferred enum fields, never export internals. Test
forged storage in single-family builds even though the opposite constructor
is absent. Include nil/dirty peer, nil roots, empty/duplicate names, zero
port, reinit unchanged, wrong/empty/multiple hosts, nil/occupied client,
foreign or truncated prefix, wrong address, plain, each hook and context,
nil/wrong resolver and matching uppercase rejection by client_open.
Only a negative may shallow-copy a prepared peer while its original lives.
Never copy a store or live client. Check unchanged rejection, simultaneous
independent peers, actual setup and slice addresses, roots, grant order,
ports 1 and 65535, empty and nonempty resolver buffers, allocator backing,
zero opener allocations and cleared clients after close. Exercise rollback,
cancellation and join, sweep allocation failures through success wherever
allocation occurs. Require one-at-a-time selector, discriminator, resolver,
host, role/port, binding and fallback mutations to fail for the intended
reason under confinement. No added transport or service test roster entry.

## Process evidence on unchanged runners

Use complete matching inputs, synthetic private HOME and temporary roots,
isolated descriptors, no browser, loopback-only TLS, external traffic and
DNS denied. Preserve CLI test names and environments. Never invoke a test
binary as a CLI. Compare ordinary --help with absent and poisoned fixture
variables, service discovery and real denied-network commands, selected
opens and production links. Help or a marker alone proves no dispatch.
Retain ordinary and test results independently. Capture sanitized argv,
outputs, terminal status, connections, wire requests, journal, intent files
and continuation state. Check each role independently for missing,
malformed, zero, overflow and boundary ports, invalid times, missing or
malformed CA and reader-specific size behavior. Swap independent issuers
one at a time and require TLS failure without fallback or additional
claims. These extra controls require evidence beyond existing happy paths.

Keep tests/native_completion/social/services.sh and social/matrix.json's
single service-fixture build of odin/cmd/noko with -vet-packages:main
and R W S O. Run wrike-workflow and resend-workflow with the binary
alone and documentocr-workflow with the extra work argument. Preserve
their original observations including all C/D cuts, service-consumer-units
(2), discovery, pins, missing/duplicate controls and test_social.py.
Under the runner confinement the OCR argv is
`python3 -B tests/documentocr/workflow.py "$service_fixture" "$work"`.
Also retain separate direct catalog.py, process.py, delete.py and poll.py
from tests/documentocr with NOKO_FIXTURE WORKDIR arguments, using the
OCR-enabled ordinary CLI. Do not count those as social matrix entries.

Run scripts by path in fresh interpreters. workflow.py imports its sibling
fixture.py first, which prepends tests/connector_base and
tests/provider_transport/loopback_tls for server.py and pki.py. Then
workflow.py prepends odin/catalog for fixture_fds.py. Verify resolved files,
no shadow fixture, inherited module cache or substitute PYTHONPATH.
Keep each temporary workspace, HOME/.noko/nokoapp 0700, private files
0600, NOW 1798680000 and independent good leaves and CAs for
us-documentai.googleapis.com, storage.googleapis.com and oauth2.googleapis.com.
Keep bound google auth login --no-browser with private policy/client,
timeout 5, S256, state callback to 127.0.0.1, cloud-platform versus
devstorage.read_only, token, tokeninfo and revoke checks. Preserve catalog
42/48 historical rows, audience and duplicate-state refusals, pagination
and grants. Reap each child, retain 25-second communicate timeout and
canary checks including encoded forms. No leaked input or text in intents.

### Exact OCR continuation observations

Preserve all assertions in the five scripts. In particular distinguish
direct --status reconciliation from saved workflow resume. No new
workflow continue invocation. Saved uses catalog init, byte-equal export,
snapshot and step preview, catalog FDs for catalog calls, workflow run
with --store, --run-id and --catalog-snapshot, resume without snapshot
and with the same required launch, connector, version, apply, confirm
and secondary rights. Keep eight-operation help order and no initial traffic.

* Direct process.py rejects replaced inode even with identical bytes.
  Two competing confirmed processes accept exits in {0,1}, one POST
  /v1/projects/demo/locations/us/processors/scanner:process. Require
  skipHumanReview true and rawDocument only, application/pdf, exact decoded
  bytes, text a寿🍣b and page spans [0,2] and [2,4] with zero confidence
  retained on page two. Status succeeded, corrupt terminal gives unknown
  5 without replay. 10 MiB plans, one more byte exits 2.
* Saved 1 retains invalid rights, plan, step, version and confirmation
  refusals without peer traffic. 2 rejects inode replacement without
  consume. 3 exits 42 at after_receipt_commit:1 before send. Replacing
  the catalog invalidates old preview. Resume without rights exits 1,
  with rights uses the original snapshot, succeeds once with one POST
  and one RESULT. Repeat with rights succeeds without resend and without
  rights still fails.
* Each row below uses a fresh approval, consumed mode 0600. No resume
  sends again. Unknown means outcome_unknown. Only 6 and 7 have .terminal.

| Run | Cut | Run exit | POSTs | Family status / exit | Resume exit and host outcome |
|---|---|---:|---:|---|---|
| 4 | after_claim | -SIGKILL | 0 | unknown / 5 | 1 ambiguous |
| 5 | peer closes | 1 | 1 | unknown / 5 | 1 ambiguous |
| 6 | after_result_sync | 42 | 1 | succeeded / 0 | 1 ambiguous |
| 7 | after_receipt_commit:2 | 42 | 1 | succeeded / 0 | 0 one RESULT |

* 8/9 both exit 42 at first receipt without send. Concurrent resumes
  each allow 0 or 1, one POST and one result total. Corrupt consumed
  gives unknown 5 and both resumes 1. 10 refuses NOW−1, NOW+300 and
  replacement login. 11 requires explicit v1beta3 and stable version
  path. 12/13 at 65536/65537 bytes both have family success, run and
  resume 0/1 respectively, one/zero matching results. 14 signals SIGINT
  only after peer arrival, one send, consumed without terminal, unknown
  5, run and resume each 1 or 130. 15/16 claim_close/claim_sync exit
  1 with consumed, unknown 5, resume 1, zero additional sends.
* 20–22 preserve processor GET, dataset POST and operation GET projections,
  one request across run and resume each. 23 rejects foreign operation
  with exit 1. 24 preserves two dataset POSTs with second token, one
  pages result and no repeat. Keep 10000/10001 page bound.
* 30 linked delete preserves reader replacement denial, one v1beta3
  batchDeleteDocuments POST, pending without terminal, ambiguous host,
  resume 1. Foreign then matching operation GETs yield pending 4 then
  succeeded 0. Resume still 1 without text or resend. Direct delete
  retains incomplete then reordered complete metadata and reader-only GETs.
* 40/41 preserve base and stable batch, generation 19, NOW+600 protection,
  separate writer/reader/storage identities. Keep direct versus saved
  denial, changed login refusal before traffic, fresh preview and apply
  bucket/object/media/list GETs plus second list at apply. One writer
  POST, pending and ambiguous, run 1 and both resumes 1 including reordered
  grants, no result or extra traffic. Replacement during held preview
  stops after bucket, exit 1, no plan or API send.
* Direct poll retains pending 4, expiry without traffic, 450 ms wait,
  wrong operation and repeat/sibling/replaced/duplicate refusals. Fresh
  status recovers via bucket/object/media/list/shard/list/bucket/object/media,
  then succeeded status and no second POST. Keep terminal failure 1,
  lost 5 and refused retry, stale refresh 3 and revoked pending 4 without
  further requests.

### Docs and other shared consumers

Retain productivity.sh's R D docs-cli with -vet-packages:main, separate
tests/google_docs/driver and local_journey
`python3 -B tests/productivitynative/docs/workflow.py "$docs_cli" "$gdocs_driver" "$empty_private_directory"`.
Require empty 0700 directory, binary NOKO_DOCS_FIXTURE_OAUTH_PORT marker,
original fixture_fds, Pki and Server imports, contracts (2), help,
catalog, saved input, scope, refresh, denial, confidentiality and result
bounds. Preserve HOME checks, positive NOW, combined private CA via
resend_fixture_ca with S off, 64 KiB cap, OAuth then Docs singleton
clients, failure short circuit and reverse cleanup. Cuts 80/82/84/86
before-claim/after-claim/before-receipt/after-receipt exit 42 with sends
0/0/1/1 and ready/unknown/unknown/applied. Observe resumes without new
request or result, fresh reuse only 81. Race 88/89 one POST /v1/documents
and one result. 102/103 after_result_sync:1 and after_receipt_commit:2
exit 42 with one POST and applied each. First has literal only then
ambiguous without sink, second has matching receipt and sink, denies
ungranted resume and retains identical receipts and terminal on granted
resume. Preserve observe's nonnegative status check and all renewal cases.

Keep Flowproof runtime.py service R W S without O or D, separate ordinary
noko, noko-test UNIT R, storage and drivers, selection, publication,
wrike.tasks.create, resend.emails.batch/update, pre-dispatch negatives,
trace digests and complete logs. Preserve all existing standalone, peer,
tracker, storage, Google auth, importer and productivity selections.

## Separate reviews and remaining gates

1. Review staged consumers independently against both original trees.
   productivitynative/consumer/stage.py copies Odin and replaces the
   unique client_open signature and main once, installs fixture_darwin.odin.txt,
   seeds and sets six grants for nil routing with hosts, refusal 125.
   Preserve public workflow and Home Assistant injection, catalog parity
   gmail_collection and productivity Gmail action exact opens, Google
   service's two perform sites, GitHub driver_rules, command steps,
   GraphQL dispatch, suffix filters, Deskproof and Inboxproof ordered
   inventories and seals, runhost roster and OTLP M3 endpoint anchor.
   Staged success cannot discharge original-tree isolation.
2. Review snapshot bindings separately before integration. Expect zero
   production path, import, launch or odinEdges delta across fourteen
   browser launch graphs on both Darwin architectures. Require both gates,
   locks, controls and separate test exports. tests/native_completion/services/export.py
   builds a combined source closure from noko-app, noko and noko-storage
   under odin/cmd plus TLS. Account for both changed production blobs
   even with selectors off. Compare actual role closures and candidate
   revision, require old source-pin refusal on changed bytes, independently
   review exact source digest and revision binding, preserve driver,
   toolchain and before/after integrity checks. No automatic adoption
   of observed hashes. Any necessary rebind is a separate reviewed change.
3. Coordinator retains all package, dependency, vet, safety, check mode,
   fatal bad memory, ASan and TSan, importer, replay, mutation and final
   full-suite gates. Preserve connector-base 3/2/7/6, 22 cases, cancellation,
   atomic control, five named mutants, four Hop theorems, 652 rows,
   refresh Rust 2000 × 30 seed 12345, six witnesses and seeds 1–20
   at 30 steps with real store replay. Reconcile seven policy tests plus
   signed_copy_test independently without filtering or changing seven.
   No new state machine or exact algorithm. Any future change to recovery,
   timing or hop semantics needs separate design and applicable invariant
   or theorem before code. Record exact revision, inputs, final exit status
   and complete log path per check. Missing, masked, skipped, incomplete
   or timed-out evidence stays open. No execution or acceptance claimed.
