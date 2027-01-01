# One browser launch graph for Wrike direct and Flowresult

Proposed for independent review. Only DG on P is a candidate. This design
records source inspection and raw byte calculations. It changes no source,
test, task, lock, tool or model and gives no execution verdict.

## Frozen inputs

| Input | Base | Reviewed tip |
| --- | --- | --- |
| P | 62f2370a302cb9a8666d86a44e8c796421c9c72a | sole integration parent |
| D | 9b355246e9c8bb5493ddd9499fbb8321c446b0e3 | 65f5f20952ff9e4686d7d2342f239876025ffc96 |
| G | a3cea6ababd8fff6282b5c0c364d95889247f30b | aa5c058d44f9f910a5fde5f6b2bf1835c1ec7a52 |

Under `.riela/incoming/`, `wrike-shared-builder-body-review.json` and
`saved-docs-extraction-code-review.json` approve just their respective
extractions, documents and external tests. Use G through the local array
indexing fix, never the earlier test. Keep the request split and aliases
already integrated from D's base. Require those reviews, their prerequisites,
independent approval of this composition and matching clean inputs before
implementation. Record actual parent. A design-only descendant must be P
plus exactly the inventoried design prose. Resolve sparse omissions against
the full trees. Stop on any other divergence and obtain fresh review.

Raw SHA-256 of the supplied patches matches the corresponding Git diffs
with nine-digit index abbreviations.

* `direct.diff` — `e6ad9c75cf179bc842559f13e19421355454698ecf693537926e027cb1ef9c8d`
* `result.diff` — `6150baf0686de01e079381de3cd0561bfa38373643d7dfac8703cec433958223`

All present entries below are regular 100644 blobs. A dash requires
absence. P has exactly the indicated donor preimages. Require clean exact
application D then G without fuzz, offsets, three-way resolution, filters
or conflict edits. Independently compare both index and physical bytes,
mode and path against the full Git blobs, including every addition.

| Input and path | P blob | Required blob |
| --- | --- | --- |
| D docs/migration/wrike-direct-equivalence.md | – | 5934139f07273df048597af145a9faada00dcee7 |
| D odin/connectors/wrike/reader/direct/build.odin | – | 8ba3f203fe4f5e2dba16223488f7d328a97210ba |
| D odin/connectors/wrike/reader/query.odin | 19a7f75f8796a489346b1843fa799dcf082a5fac | 9bade380a92e69e098bce6586d85252b8f0b2963 |
| D tests/wrike/direct_contract/direct_test.odin | – | 7f4aab53ddfac62fc342182d060717736b3731c4 |
| D tests/wrike/reader_contract/direct_test.odin | – | 9c77424090c750ddd2033fe03e2e85c7b4191ef1 |
| G docs/migration/google-docs-result-contract.md | – | e3a525e09af3236c7ad3790ae8ed1d4fa6e1b6c0 |
| G odin/connectors/googledocs/saved_execute.odin | 2aaae9af8112fe5b75d50c6fdc31610915d32144 | b7556c06a640b4ffa6a748a100027ce1ec7ec4a5 |
| G odin/flowcore/kinds.odin | 971b636e9660bc92adbecf8e2fedd5d4d364d826 | 466f4e96775de8cf7e7af8c34529c507cb0c5c4b |
| G odin/flowcore/plan.odin | db44db8b9a10358fc0a83717a6d38099c19b7157 | 16588b436b05adf8404cf8c9a9edd541e202757a |
| G odin/flowcore/result/text.odin | – | bb3bab26014de7c9a91da8e22586c164bd94299e |
| G tests/flow_result/result_test.odin | – | c3e26f213af445a992d45ffabc4b93a2543da2cf |
| G tests/flow_result/saved_execution_test.odin | – | 08f2384c637c7111238aeeeb8eecd11e422c7810 |

The domains are disjoint. G cannot overwrite D and the reverse overlay
must produce the identical tree. In a later implementation include only
those twelve paths and the atomic two-file binding below relative to the
design parent. Invert each overlay independently to recover its peer,
then both to recover P. No donor merge, regenerated inventory or incidental
repair. Recheck the entire tree difference, including modes and gitlinks.

## Preserved interfaces and decisions

Read the two donor documents at the tips with P's
[Wrike strategy](wrike-validation-strategy.md). D covers only the first
builder move. Keep these declarations in their respective packages.

```odin
// wrike_direct
build :: proc(r: req.Request, selection: string, allocator: mem.Allocator) -> (document, variables: string, ok: bool)
// wrike_reader
direct :: proc(r: Request, selection: string, allocator: mem.Allocator) -> (document, variables: string, ok: bool)
validate :: proc(q: Query, sink_grant: string, allocator := context.allocator) -> bool
// flowplan
compile :: proc(source: []u8, bindings: []Binding, a: mem.Allocator) -> (Plan, Diagnostic)
// flowresult
MAX_RESULT_BYTES :: 65536
PLUGIN_LIMIT :: MAX_RESULT_BYTES
text_ok :: proc(t: []u8, limit: int) -> bool
// flowcore
kind_traits :: proc "contextless" (k: Node_Kind) -> Kind_Traits
result_limit :: proc "contextless" (k: Node_Kind, wave: u32) -> int
result_valid :: proc(k: Node_Kind, wave: u32, t: []u8) -> bool
// connector_googledocs
execute_saved :: proc(env: ^Env, plan: ^Prepared, guard: ^Guard, out: ^strings.Builder) -> Outcome
```

Reader forwards to directdoc.build. Request and valid are exact aliases,
so qualifying req.valid leaves the old body, allocation order, generated
bytes, filters, defaults, escaping and failure flag intact. Borrow inputs
synchronously. Both strings borrow caller arena storage until reset or
destruction. Discard both on false even if populated. Never free the
buffer view separately. Keep flowplan/native_wrike.odin's local arena,
operands.direct_request then built && reader.validate with single=true,
selection grants and sink grant, cleanup on every exit and no escaped
scratch. Preserve all compile variants, declaration and replacement
paths, diagnostics, spans, digest, authority and publication rules.
Keep read_identity, runhost and CLI on the pinned interpreter with the
same grant, sink and authorization order. Construction confers no rights.

Flowcore aliases MAX_RESULT_BYTES and text_ok to fr and keeps flowrun's
re-exports. Only Plugin binds fr.PLUGIN_LIMIT. At wave zero its trait
limit is exactly 65536, hence result_valid(.Plugin, 0, result) equals
fr.text_ok(result, fr.PLUGIN_LIMIT) for every slice. Nonzero waves retain
min(limit,4096). The unchanged predicate requires nonempty, within the
inclusive byte ceiling, no NUL, valid UTF-8 and nonblank after trim.
No allocation, normalization, mutation or retention.

Keep the synchronous Docs, Drive and Sheets guards (including the call
in cmd/noko/docs_workflow_darwin.odin). The caller owns the builder,
guard context and Prepared through return, using prepared_destroy with
the original allocator. Session owns and releases its lease. Take the
suffix after growth from the saved prefix length, including LF. On inner
Ok check text before liveness, mapping invalid through 65536 to
Response_Invalid and larger to Response_Limit. Preserve inner failures.
On failure Applied becomes Outcome_Unknown/Accepted_Unread, then published
sink overrides to Outcome_Unknown/Unknown. Finish claimed work once,
None to Not_Sent, lending the suffix only during successful evidence
delivery and nil on failure. Nondurable Applied, Accepted_Unread or
Unknown becomes Outcome_Unknown/Unknown. Final liveness loss changes
remaining Ok to Outcome_Unknown if claimed or published and Cancelled
otherwise, preserving effect and receipt. Explicitly wipe the entire
failed suffix before shrinking to the prefix.

## Derivation from P and the six production sources

Use the unchanged gate.py selected_file, odin_edges, odin_collection
and odin_graph semantics. Walk each entry independently with its Boolean
test mode propagated through imports, Darwin suffixes and tags for that
target. Select immediate regular Odin files once per resolved package.
All six files are unconditional. Strip aliases and comments, sort unique
literal imports, keep relative vendor paths, skip compiler collections
only in traversal. No foreign imports or loads here. External test
directories and prose have no incoming edges. None of these edits
touches a pinned sources row.

These are the complete resulting odinEdges values apart from empty
loads and links. Paths below are relative to odin/. Coordinates are
one-based original P launch.json lines.

| Edit | File | Package | Ordered imports |
| --- | --- | --- | --- |
| D insert before 11304 | connectors/wrike/reader/direct/build.odin | wrike_direct | `["../../spec", "../../wire", "../request", "core:encoding/json", "core:mem", "core:strings"]` |
| D replace 11304 | connectors/wrike/reader/query.odin | wrike_reader | `["../../../../vendor/odin-graphql/graphql", "../spec", "../wire", "core:encoding/json", "core:mem", "direct"]` |
| G replace 11009 | connectors/googledocs/saved_execute.odin | connector_googledocs | `["../../../vendor/odin-http-client/odin/http", "../../flowcore/result", "../auth", "../productivityreview", "../transport", "core:crypto/sha2", "core:mem", "core:strings", "core:time", "spec"]` |
| G replace 11605 | flowcore/kinds.odin | flowcore | `["result"]` |
| G replace 11608 | flowcore/plan.odin | flowcore | `["../agentaccess", "../flowgraph", "core:mem", "result"]` |
| G insert before 11611 | flowcore/result/text.odin | flowresult | `["core:strings", "core:unicode/utf8"]` |

D replaces query's core:strings with direct. Its child reaches only
already selected request, spec and wire plus core. G replaces the sole
googledocs parent import with the child, adds result to import-free
kinds and replaces plan's core:strings and core:unicode/utf8 with result.
The child imports only core. Thus neither insertion opens another
repository branch.

Webhost drafts_darwin imports flowplan and flowrun, webcli session_darwin
does likewise. Flowrun/core imports flowcore. CLI drive_workflow_cli_darwin
imports flowcore and flowplan independently of docs_cli_darwin's
googledocs import. Flowplan/native_wrike imports reader on every path
above. Thus removing the saved parent edge loses no selected file.
Only CLI selects saved_execute. The other four entry closures on each
target contain none of the four modified files, so their traversal
cannot encounter a changed outgoing edge. Require exact P membership
and graph agreement first. A new file in a child directory cannot be
selected by scanning its parent. These witnesses and the unchanged
remainder prove the following deltas without learning from refusals.

## Fourteen immutable selections

Each cell uses the exact P ordered list for that target and ID plus the
indicated insertions. Suffix :test means true and all others false.
There is no CLI test ID. D inserts `odin/connectors/wrike/reader/direct/build.odin`
before reader/query.odin. G inserts `odin/flowcore/result/text.odin`
before flowcore/review.odin. Last column gives those two original line
anchors respectively. Changes count surviving edge rows in DG.

| Darwin | ID | P | D | G | DG | Changes | Before D / G |
| --- | --- | ---: | ---: | ---: | ---: | ---: | --- |
| amd64 | odin/localweb:test | 16 | 16 | 16 | 16 | 0 | – |
| amd64 | odin/webauth/local:test | 22 | 22 | 22 | 22 | 0 | – |
| amd64 | odin/webhost:test | 718 | 719 | 719 | 720 | 3 | 761 / 839 |
| amd64 | odin/webcli:test | 1026 | 1027 | 1027 | 1028 | 3 | 1531 / 1609 |
| amd64 | tests/browser_account/replay:test | 19 | 19 | 19 | 19 | 0 | – |
| amd64 | tests/browser_account/replay | 14 | 14 | 14 | 14 | 0 | – |
| amd64 | odin/cmd/noko | 3015 | 3016 | 3016 | 3017 | 4 | 3395 / 3691 |
| arm64 | odin/localweb:test | 16 | 16 | 16 | 16 | 0 | – |
| arm64 | odin/webauth/local:test | 22 | 22 | 22 | 22 | 0 | – |
| arm64 | odin/webhost:test | 718 | 719 | 719 | 720 | 3 | 5607 / 5685 |
| arm64 | odin/webcli:test | 1026 | 1027 | 1027 | 1028 | 3 | 6377 / 6455 |
| arm64 | tests/browser_account/replay:test | 19 | 19 | 19 | 19 | 0 | – |
| arm64 | tests/browser_account/replay | 14 | 14 | 14 | 14 | 0 | – |
| arm64 | odin/cmd/noko | 3015 | 3016 | 3016 | 3017 | 4 | 8241 / 8537 |

Zero removals throughout. On the six affected rows D alone adds one
and changes query, G alone adds one and changes kinds and plan plus
saved_execute on CLI. Their union adds twelve memberships and changes
twenty existing edge occurrences. Require sorted unique arrays and exact
union of edge keys, 3308 → 3309 for either → 3310 for both. Check even
unreferenced keys, order and duplicates independently of dictionary
equality. Neither counts nor the first error establishes equality.

## Raw binding and independent controls

Start separately for each projection at P's tests/browser_account/
launch.json and gate.py. Require unique exact contexts in the identified
array or object, using original coordinates before any shift. Insert
eight spaces, quoted full path, comma and LF for each membership. For
edges use four spaces, quoted full path, colon-space and the inline
object in package, imports, loads, links order with P's single spaces
after commas and colons, then comma and LF. Replace only the import
arrays of surviving rows. Hash the entire raw manifest including final
LF. Substitute only its 64 lowercase hex digits for P's digest at
gate.py line 23 in MANIFEST_SHA256. Hash the entire resulting driver
(57909 bytes throughout). No parsing and reprinting. These are SHA-256
calculations on the specified byte streams, independent of candidate
output. Only the final row is eligible for later binding.

| Projection | launch bytes | launch SHA-256 | gate SHA-256 |
| --- | ---: | --- | --- |
| P | 1267188 | f0dc2184dffe3aac68b7a4f7fc1d6242e01b4a20afda19ee4df3a864e7ccf489 | 6bbebbb6ffefb16771c72541028d13faa745b06bfd79eee9113c0689292c12e8 |
| D on P | 1267744 | d128e4558c8c32bc1d45dd42bc71dba5b1905d3202b71e41b796f2490b0038f4 | f052bcd10b65aa3c2c395e9b78246f64d311dac7525a99dce60d0044db828d84 |
| G on P | 1267569 | 5b5432df67de84e2570bd2e3b8831107b834da483a28e9a51f47c38c40853a40 | 0347e0954585728745fe5f8580ebfda4fab24c81f51dd67625715f21a480afe4 |
| DG on P | 1268125 | fbe3073538d10512e442ac72a313685870537e308637ce6a1a11741fb05b4235 | e7cc506b1d8fc54d81f95c34eaf68083e144461d655b112e723df4e37551cc99 |

Independent selection fingerprints cover each raw architecture block
from its indented key through its closing line including comma where
present and LF. P lines 598–5443 and 5444–10289 respectively. Each
included extraction adds three lines per block. Both targets share
one complete manifest and driver.

| Projection | amd64 SHA-256 | arm64 SHA-256 |
| --- | --- | --- |
| P | 0b7e3f4007ac02cc22edee7b7c7da5b3bf77bfa69bad916f118e7f4d2359d71f | 4f55d2db155f4b0127426118eea712d8f18ae63c0ef30ad190409a8b31e6a4c6 |
| D | 08e78099929648d29173749573e4e1528fbf28434922b8899f4645b00815b819 | a806c39a3b8b82a524b8025cae31d041c044248ae1c36a3424f03ff552368880 |
| G | f45254b16a554537eab8409ea9c232968c1daf88363f629c28e4e0d622ffcfec | 7dc8ee3a7cee856ca76387b3c030b483f8e465b601aabe5a115068d3037c1976 |
| DG | eebec0c31b575dc6b3f2172f81a98f7812703825ea2d605b2105f01c8cf512f1 | c4a5db94e52f48c79e4e623b71a069d2f75f0063ca3aec9b203b02d1b911cfb1 |

Retain every other byte, including source sizes and hashes, test_gate,
Python closure, tools, prepared inputs, ten gitlinks, document, dispatch,
build definitions, native selections, audit, formal commands, witnesses,
mutations, installed checks and all predicates. Keep P's
[integrated lock](integrated-cli-and-connector-lock.md), CLI tags and
worker split, registry consolidation, guide loads, account selections,
delivery helpers, socket ownership, Calendar, Sheets and Docs changes.
Preserve all [catalog custody](webhost-catalog-selection.md) requirements.

* Freeze raw mise.toml SHA-256
  `4667b1ed7a535b9cc6ed2fcf8b5466f5de3cf2dc97e6d0512a253ad6ca63fd77`,
  catalog run including LF
  `099b5982ee9d0a43aee2cbe5ed974e3dafffef1bdc759549e7895609b97624a9`
  and miseBaseline
  `debe8288b858f9379b5c88bd49fe7f4f1ce35653afd0115e7ff2f4dc9b4acd41`.
  Preserve 338 tasks and 297 test dependencies, catalog and browser
  once at zero-based 225 and 296. Require exact miseTask and True
  closed_context before and after, mandatoryTask true. Independently
  compare positions and raw bytes even where normalization erases them.
* The supplied cggraph105.log at cde6007dd precedes only P's observation
  prose. idirgraph101.log/json used 3311 edges and 718/1029/3017,
  gfgph105.log/json used 3308 and 718/1026/3015 but pre-catalog
  baseline. Their two-target refusals corroborate the separate edge
  shapes only. Never copy either lock or infer acceptance, terminal
  status or an edit from these diagnostics.
* In disposable full inputs compare all four source projections against
  all four independently reconstructed lock pairs. Require exact
  inventory and all fourteen graph matches on the diagonal. Off-diagonal
  require exactly the symmetric difference of the two edits on each
  affected row, with direction reversed for removals. In particular
  D against G exchanges one child for the other despite equal counts.
  Require real check_graphs refusal per target at webhost and inspect
  every later row independently despite early exit. Restore and recheck.
* Cross old/new driver and manifest or change a trailing LF alone and
  require pinned manifest rejection. Separately exercise decoded graph
  checks on copies dropping arm64 webcli's direct child, restoring the
  saved parent import only on the CLI edge, or adding text to replay.
  Require the corresponding graph mismatch. Detect duplicate, reordered
  or orphan rows, alias-only source changes, mode changes and unrelated
  gate edits by the independent raw/tree comparison even if traversal
  agrees. Require task drift, duplicate dependency, dangling dependency
  and removal of both task and dependency to fail their respective
  baseline, multiplicity, dangling or explicit presence checks.

## Coordinator acceptance remains open

Use complete clean P and reviewed integrated trees with exact toolchain,
prepared Hako and HTTP TLS inputs, pinned submodules and Raven revision
from the manifest. Verify custody before and after. Use isolated synthetic
fixtures and private roots, no live services, credentials or desktop.
Keep check_modes, none and release-added speed only, vet including nil,
uninitialized and atomic checks, fatal bad-memory and serial selections.

1. **Physical sources.** Recheck changed packages, external consumers
   and all importers. Export real compiler dependencies before and after,
   separately for ordinary and test builds. Require canonical regular
   in-tree paths and exact file sets, imports and linked dependencies.
   Direct's repository files must be build.odin, request/types.odin,
   spec/{cli,spec}.odin and wire/wire.odin under their indicated Wrike
   directories. Exclude exact parent reader, operands, host and vendor.
   Preserve request and operands closures (3 and 7), reader adding only
   direct/build.odin and retaining GraphQL and internal at
   `fe4816fa63e14c8694a26276130b96fc21085118`. Compare exact directories
   where a subtree test would conflate parent and child.
   Flowresult selects just result/text.odin. Production googledocs must
   retain google, auth, transport and HTTP, add that child and exclude
   all other flowcore files, flowgraph, flowplan, planhost, Gmail
   including spec, registry, approot, cmd, Miko and Raven. Require real
   flowcore parent files, child and flowgraph in the parent build.
   Preserve registry isolation from google, googledocs, transport and
   vendor and CLI inclusion of googledocs. Check original bans unchanged.
2. **Staging.** Inspect byte identity and relative imports in pristine,
   mutant and restored stages. Planhost recursively copies non-test
   reader and flowcore including both children and request. Preserve
   Document OCR operands and both discovery JSONs, strictjson, gcsreader
   and googleservice. Check window_replay's core copy, runstate check,
   family and reconcile, runstore/replay_stage and full mirrors for
   command, data, plugin, durable window, prompt, review and productivity
   consumers. Never mutate through a directory link. Require unique
   mutation sites, expected behavioral failures and exact restoration.
   A missing import or compile failure kills no mutant.
3. **Wrike.** Run request, direct, reader and P's document contracts
   (5/5/4/7), flowplan including its 168-case baseline, tracker, workflow,
   query, change, admin and peer Resend and Document OCR suites. Compare
   D-base direct independently with child and facade on identical inputs,
   including all seven roots, defaults, explicit and malformed selections,
   UTF-8, escapes, paging, filters, sink and grant refusals, aliases,
   fragments, directives, containment, variable coercion, repeated arena
   use and every allocation failure. Compare exact bytes on success,
   status, downstream dry validation and admission identities. Preserve
   the full strategy corpus and limits including 1 MiB source, 4096
   operand, 65536 each document and variables, 524288 envelope, depth 8,
   single versus ten roots and 16 MiB response cap. Retain WrikeDocument
   documentImage and generatedDocumentImage and vectors. They cover
   document bytes only.
4. **Flowresult.** Require all seven external cases, all twelve trait
   rows at 0, 1 and max u32, nil, negative and zero limits, blank,
   NUL, malformed and multibyte boundaries and 4096/65536 ±1 including
   exact limits. Independently kill plugin, ceiling, wave, zero, utf8
   and blank mutants. Keep node catalog, command M1, data M4/M5 and
   plugin M1 anchors and all other controls. Run both gdocs tasks to
   exit with original guards, 28 connector and two registry tests,
   both completion readers, driver, CLI, read and write loopbacks and
   mutations, Upload hole checks, proof and vector comparison. Preserve
   all P importing and negative symbol probes. Require separate post-send
   loopbacks for growth, exact suffix and evidence, guard order, physical
   wipe before rollback, lease cleanup and every allocation fault.
   Cross invalid and oversized output with lost liveness, Applied,
   committed sink and nondurable finish. Exercise valid loss before and
   after finish and unclaimed final loss. Require saved Docs run 98 at
   65536 including LF, direct 65537, 99 marker only and stable resume,
   fresh 104 success, 90/92 unknown and 94/96 accepted unread with one
   send and no redispatch or blob. Keep all remaining Docs, Drive and
   Sheets receipts, grants, denials and completion-productivity journeys.
5. **Native and installed.** On each matching Darwin host require all
   seven real compiler JSON exports per mode with build_inputs and
   dependency_report, exact checkout sources, loads including numeric
   document, link inputs, remaps, receipts and actual linked identities.
   Cross objects cannot establish native execution. Run the protected
   verify:browser-launch normally and with ODIN_CHECK_RELEASE=1. Keep
   eight gate and six replay controls, exact 6/7/4/3/4 named selections
   with account flags and private roots, AccountPort audit, exhaustive
   safety, 37 nominal, five disabled, 1000 simulations, ten refutations,
   1047 traces, every witness and ten compiled first cuts. Keep Formal A,
   Current A and Production A distinct. Require installed identity, both
   restoration values, six groups, numeric document and health only,
   zero protected dispatch or session creation, busy refusal, absorbing
   loss and ordered cleanup.
6. **Independent gates.** Keep catalog's nine counted calls including
   webhost 34 with WEB_ACCOUNT_HOST_TESTS and exclusive physical 0700
   WEB_ACCOUNT_HOST_TEST_ROOT per mode, webcli 33 with WEB_ACCOUNT_CLI_TESTS
   and unchanged main. Retain 30/34 refusal, missing-root, collision,
   linked-root and cleanup controls. Require both CLI builds when enrolled,
   seven boundaries, nine theorems, audit, seed 12345, 1000×12 safe,
   200×20 with 40 traces, witnesses, production replay, mutant divergences
   3/3/2 and loopback. Keep help, CLI ordinary/test exports, worker cuts,
   connector shipping, shared host, graph, state and store gates intact.

### Explicit holds

* Keep verify:packages vendor bans on workflowdescription, flowcore,
  runstate and runstore open. Flowplan still imports reader and GraphQL.
  Keep Darwin runhost exclusions. Neither metadata sharing nor validate_saved,
  resource changes or parser substitution is approved. Require separate
  policy review, resolution of F-1/F-4, full equivalence and resource
  proofs and correspondence before any such switch.
* Reconcile planhost's omitted calendar, gmail, googleanalytics, googledocs,
  googlemarketing, instagram, metamarketing, thread, tiktokbusiness, x
  and youtube specs separately. Flowplan replay_controls copies only
  immediate siblings and lacks native connector dependencies including
  Wrike, Resend, googleservice and Document OCR. Preserve boundaries.py
  exact compiler, replay and linkage restrictions. No wholesale copy,
  wider allowlist or bypass.
* Keep the official completion launcher path refusal, remaining fixture
  inventories, main selection gaps, post-send coverage and every unreached
  gate open. P's scoped productivity run and donor results cannot accept
  DG. Preserve verify:safety, verify:check-modes, all proofs, bounds,
  refutations, mutations and current consumer replays, independent final
  review and final full test and enrolled release suites. No new transition
  or exact algorithm arises here. Only a genuine future change requires
  a new reviewed Quint invariant, simulation, model check and production
  replay or Lean theorem and proof before code.

Record exact reviewed commit, inputs and transitive imports, versions,
pins, options, argv, modes, binary identities, counts, terminal exit,
complete persistent log and report paths and cleanup for each obligation.
Reuse only intact matching evidence. Missing engines, incomplete logs,
timeouts and blocked or unreviewed work remain open.
