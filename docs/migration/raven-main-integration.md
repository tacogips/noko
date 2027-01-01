# Integrating published Raven main into current Noko

## Decision and evidence boundary

Prepare one inactive A → E update on Noko
`d1594988c91a7c478aa3c5e27ece069b821334ae` plus reviewed current work.
Keep A active until independent review of the exact integrated commit.
Use U as a source of selected changes and historical evidence. Replacing
current with U would reverse current dependency updates, SQLite paths,
typed TLS cases, approval controls and other work across a 177-file diff.
Do not merge U wholesale or run an A/B/D/L installation ladder.

| Name | Raven commit |
| --- | --- |
| A, current | 9fb5bc05a5e8e5299daec843e15e59b1f72c0258 |
| B, through F | ee1d3f79ef077415b4bff008fcad095c751739e8 |
| D, U = 5a052f73c9c90470980cea90c90f5dbae60412eb | e0851f18809aa5d31da3bed1ff44919a016f90e5 |
| L | a93bc4b941bea01f0fa07d0e991bad1aad8beb4e |
| E | 9c689bf12b316b184138447ec91661d797d20ef4 |

Local Raven origin/main is E, tree
`cb0c65e5325d5dec87295f7d249c26def9b3a3be`. Its history includes A,
B, D, L, 40265ee, 2b94ef7 and 6f9283f. Incoming rvcheck267.log and
rvmeta268.log show the **prepublication** main and successful E run
53187423065, including build, Veil setup, skills, layout induction and
`mise run --jobs 3 test` on macOS. review-raven-publication.json covers
the last 15 files from 40265ee. L → E changes 51 files. Use the exact
SHA success once for upstream standard CI. No second CI run just for
a ref move. Step metadata supplies neither complete per-command logs
nor Noko results. Preserve failed 53169195096, unexplained E4 and
the limitation that a zero-exit engine error among answers can affect
sensitivity. E requires exit zero, terminal prompt, exact nonblank answer
count for batch, redo and sensitivity. Keep release controls and Linux
supervisor execution unclaimed. Cross checks do not run Linux tests.

The invariant from U's raven-shared-pass-update.md and the supplied
raven-shared-successor, raven-helper-observation and raven-reuse-reference
designs remains binding. Every verdict belongs to its actual producer,
full inputs, required products and complete log. Retain both P2 reviews
and the original comparison ledger. This document selects the next
source target only.

## What changed on main

* A → B adds shared verification and Darwin SDK lookup. D changes
  program storage, ReuseRule and helper count comparison. L adds shared
  test programs, formal coverage and launch inventories, optional bootstrap
  generation and lemma discovery. Keep ordinary Noko selection, package
  exclusions, raw checks, test selectors and modes. No shared-test opt-in,
  init script, new worker, outside declaration or formal require shortcut.
* R1/R2/R4 are answered upstream. E's cli/builds_odin_test.odin uses its
  own executable with `--raven-private-supervisor-fixture` and retains
  1/0/3/137 and inherited writer 1 with “released”. support/build_script.odin
  uses BUILD_SCRIPT_BODY from build_script_body.gen.odin. T10 checks
  generation and I11 installation and no Python. No exemption needed.
  tests/native_helpers/run.py still scans all CLI and support Odin,
  including tests. tests/adversarial/cli/run.py T01 scans every CLI Odin
  file with T02 sensitivity. Keep both, runtime trap and mutants. E wires
  test_observation.py into test:harness. Upstream owns any regression.
* E also changes actual search execution. cli/veil.odin requires **0.35.1**
  exactly, with a versioned home and ready stamp. Current, U and L use
  0.35.0. cli/check.odin uses compile JSON plus typecheck --out for Veil
  and refute definition handling. `formal.joined_model :: proc(compiled,
  typechecked: string) -> (model: Quint_Object, problem: string)` joins
  selected q:: definitions to original IDs and imports in the caller arena.
  Preserve errors, no-verdict exits and comparisons with old wrappers.
* formal/together.odin groups compatible pending members by kind, path,
  module, effective seed, init and step. Simulations also require equal
  samples and steps and no trace output. POSIX can use --invariants or
  --witnesses. `witness_report :: proc(text: string, names: []string,
  samples: int, allocator: mem.Allocator) -> (seen: []int, ok: bool)`
  needs complete unique reports. Only positive hits count, at most
  min(requested,1000) samples searched together. Int/Nat or nonlocal names
  restrict eligibility. Undecided names keep full individual searches.
  Short model runs can omit explicit typecheck and retry full steps on
  failure. Preserve the actual launch sequence, failure and fallback.
  Tool parts do not add visible parts or replace member verdicts. A common
  hit cannot satisfy a required standalone transcript, seed, witness or
  bound. Keep all current single-property commands unchanged. Check
  upstream test:quint-once T1–T10 and C1–C7 evidence at its actual scope.
  No new Noko grouping or scheduling.

## Change units in order

1. Freeze current A and reconcile current Inbox owner edits first. Reserve
   the three Inbox files below with that owner. Rebase only the revision
   split onto the resulting stage and tests. Keep current relay cuts,
   production replay and `vendor/hako/lib/libhako_sqlite.a`. Do not copy
   U's .raven archive path. Keep the current pin for the control.
2. Establish the independent browser baseline described below on those
   inputs. Prepare the pin as one reviewed change in a separate inactive
   worktree. A blocked baseline permits source preparation only. Separate
   the unrelated manifest repair in review even if final sealing waits
   for all dependency changes.
3. Account separately for the shared transcript compatibility from
   a8a268fd2 and the observer consumer below. Current formal_group.py
   cannot generally parse sibling hits, checkout reasons or unshared
   notes. Preserve strict labels, multiplicity, position, ambiguity,
   refusal, origin, lock and malformed controls. Use the reviewed changes
   to formal, formal_group, formal_gates, formal_origin, formal_transcripts
   and their tests only through their owners after comparison with current
   sources. Keep SizedRelease producer changes with their own obligations.
   No scheduler or validator edits in the pin. Reseal affected browser
   inputs from each actual predecessor. No dispatch with incompatible readers.
4. Integrate remaining owner and package repairs independently. Use the
   final composition for expensive acceptance. Keep source review, execution,
   independent verdict review and activation distinct.

### Atomic pin contents

Use full literals from the table. Require one 160000 stage-zero
`vendor/raven`, committed tree, physical clean submodule HEAD and
`scripts/raven-setup.py` INITIAL_REVISION all E. Keep .gitmodules and
nested pins unchanged. Set PIN in tests/build_paths.py,
tests/native_raven/{bootstrap,dependency}.py and tests/tracearchive/native.py,
and RAVEN_PIN in tests/native_completion/launch.py. Keep REFERENCE
`32b596f656173dc72175adc26c713a25de70b11a` available locally.
Keep test_launch.py's quoted assignment reader and wrong-pin, duplicate,
checkout and executable failures. Exercise real stale A after a positive
control in addition to synthetic wrong pins.

In tests/inboxproof/inventory.py keep RAVEN_PIN=A and add
`CURRENT_RAVEN_PIN: str` equal to E. Only check.py stage compares
formal.selected_revision(owner) to the latter. In test_check.py adapt
4e10edd33's two controls. Reject A/B/D/L before compiler lookup, let E
reach the missing-compiler sentinel. history.origin_table accepts A,
reject B/D/L/E by changing only the revision in each valid archived case
including archived current (U3). Preserve v1 bytes and audit. Leave
browser_prior.py, its nine pairs and 179-second refusal, desktop Approval
and Work inventories, measurement seeds, Desk receipts and Task archives
at their original identities.

Change mise.toml github:quint-co/quint version to 0.35.1, keeping assets,
Python 3.13.18, Odin dev-2026-12 and Lean 4.36.0. Move the live literal
and diagnostics together in odin/{flowapi,flowrun,flowrun/window_replay,
placement/replay,planhost,runhost}/check.py and tests/durable_window/model_check.py.
Keep standalone executable, Mach-O where required, PATH and failure checks.
Match tests/noko_simulation.py's fake version so its exit-37 failure still
reaches simulation. Preserve old-version rejection. The export_traces.py
comment in tests/durable_plan is descriptive. Retain historical tool
records. Do not accept either version interchangeably.

Mirror E mise.toml build:raven.sources exactly in order with
`vendor/raven/` on every entry. Insert support/build_raven.py and widen
only the fixture literal as below. Mirror independently without prefix
in bootstrap.py using U's exact-parent fnmatchcase and binary Git blob
hashing. Direct counts are

```text
cli/*.odin 94
ir/args/*.odin 1
cli/raven-builds.md 1
support/*.odin 5
support/build_raven.py 1
formal/*.odin 34
formal/veil_fixture*.json 2
formal/veil_testdata/*.json 13
reuse/*.odin 21
reuse/rule/*.odin 2
ir/*.odin 24
ir/cmd/*.odin 1
ir/kernel/*.odin 1
quint-odin/*.odin 7
lean-odin/Audit.lean 1
lean-odin/runtime.c 1
tests/parity_native/spec/*.odin 1
```

A 187, B 191, D 192, L 201, E **210**, E formal **49**.
L gains refute_together.odin, the generated support body, three together
Odin files, veil_fixture_typecheck.json and three joined JSONs at E.
Current assert_pinned compares formal Odin alone to a receipt including
JSON. Repair the independent expectation, never filter the receipt.
Compare the entire map and the formal subset. Keep the exact ordered
setup comparison on warm and cold paths.

Distinguish the 210 receipt entries from the compiler closure.
cli/reuse_identity.odin has 94 explicit Odin loads plus the markdown
and 12 repository directory loads. Include the five additional tracked
formal/veil_testdata files README.md and {coverage,definedness,reviewed,
simulated}.qnt.txt in the independent directory inventory and authenticate
against E before build and reuse. Keep these outside the 17-pattern
receipt map. Require physical, complete pinned directories without stray
inputs, including ignored files. Compare real source_files and load_files
exports to embedded coverage and resolve toolchain inputs separately.
Include base/core, all seven regex directories, compiler revision/version,
options including MAX_CAPTURE_GROUPS, ODIN_DEBUG_REGEX and TIME_LIMIT_SECONDS,
SDK and target. Do not infer export equality from glob totals. Keep
checkout, compiler path/hash/version, mode, recipe, executable, locked
staging, revalidation, aliases, relative links and IR stamp/worker.
No Noko execution of the template. Include both forms in clean source
copies. Keep installer, packaging, offline help and no-Python checks.

Set PREVIOUS_PIN=A. Retain 34e8ab5e986db8e4a9298800ff6e6e4bdcc8a4a8,
B, D and L stale controls and OLD=15dfed5a8bc4a1f932357a1de2b3c5ca445a7133
migration. Mutate only pin on valid receipts with matching binary and
future mtimes. Require attempted rebuild, forced compiler 73 → setup 1
with unchanged stale publication, successful repair and warm reuse.
Keep wrong index, wrong HEAD, dirty, foreign/link, concurrent and failed
publication tests. Omit each formal pattern and template in turn, refuse
before compile. Preserve U's six stale digests and exercise new CLI,
support, formal, both fixture and joined inputs. Count actual attempts.

Port F's reversible FIFO tail in dependency.py with E SHA-256 literals

```text
PATHS_DIGEST    73bb6e9520c8d4a478f8ddccb51e1ac452309ce4788db1f442a6854da354951c
IDENTITY_DIGEST 5043c44e3be1816e2b5bfeee2e1297cfcc6da231074b3f1581dae8f2e9532912
ROSTER_DIGEST   32a97a24ef1464a775318c8a60088c5fe59291f15f98ebb0a9f9b9d45dd322da
FIXTURE_DIGEST  966ed212688ca36bc6a6b7713ca0418e0b3f7842cb394f3ebd7327d3d6b63c56
```

Authenticate before expensive work and again at use. Keep sorted CLI
basenames with final LF. Renaming build_paths_test.odin breaks #load.
Only after untouched suites inject into that loaded file in disposable
scratch. Keep seven refusals, unique annotated test_noko_cross_volume_fifo,
90 seconds, fatal bad memory, one completion, both EXDEV moves, FIFO,
link and content assertions. Never publish the modified binary.

### Browser launch custody

tests/browser_account/launch.json still hashes to gate.py MANIFEST_SHA256
`d491e19b07efacada8ddb81dd84eb707aaf19e5d1f92af891c7c78c95994152a`.
That authenticates stale data. Since ea40b0564 eight other gitlinks
changed (emaki, hako, miko, neko, odin-epub, odin-graphql,
odin-http-client and soko). Take their exact values from d1594988c's
vendor tree subject to intervening reviewed changes. Replace prepared
roots vendor/hako/.raven and vendor/odin-http-client/.raven/tls with
vendor/hako/lib and vendor/odin-http-client/odin/tls. Review all changed
links, imports, loads, source bytes and edges, SQLite archive and nine
TLS files. Account for both mise descriptions and Soko's assertion.
Neither current miseBaseline 1a12c1b0… nor U's 9f0aee46… is authority.

Record a reversible current A baseline and isolate the E delta in these
same two files. Change gitlinks["vendor/raven"], ravenRevision,
toolVersions.quint and setup row. Pin-only setup length 20582, SHA-256
`7246c757ef3d53e874f45334724f44daacee533fbae4d47cbc2e141df13d3657`.
Recompute from actual bytes if the recipe changes. For miseBaseline
parse TOML, remove only verify:browser-launch after exact task comparison
and its single test dependency, hash sorted compact JSON as gate.key does.
Recompute MANIFEST_SHA256 over raw final bytes. Reverse each reviewed
delta to its predecessor. Preserve document, selectors and installed
payload. No guessed final seals or generated template edit here.

Compare all seven source graphs and compiler exports on arm64 and amd64
for localweb, webauth/local, webhost, webcli and browser_account/replay
tests plus ordinary replay and cmd/noko. Only webhost:test and webcli:test
should reach the unchanged seven quint-odin files via httpgrant tests.
Keep Python closure and all native exclusions. U1/U2 remain historical.
Record S's tree/index/submodules and open gates before any S/U seal.
Keep sag200 failure and F/B versus U/D export gap. stls203, stt205,
stg205 and mkg218 narrow the linked TLS history but establish no current
exports. Use native-integration-observations.md for later path changes.
No revival of the old linked layout.

## Independent helper evidence before acceptance

U4 persists at E. compare still masks all COUNTS matches after testing
only first-match plausibility. E's observer copies the actual result.
Noko still needs an independently reviewed reader and a narrow launch
change in tests/native_raven/dependency.py, separate from the pin.

* Freeze cases.py repository_cases in all_golden_cases order after
  fixtures. E has 31 Quint and 99 Lean real golden keys versus A's
  29 and 99. Account for shared_passes and shared_prune additions and
  changed program_store and ReuseRule inputs. D → E preserves the corpus,
  extraction and audits. Bind full IDs, zero-based table ordinals,
  object_digest, argv, setup bytes/modes, all shared specs for 25 projects
  and six ROOT manifest closures. No real overrides. Keep program_store
  exit 1, empty stdout and delta, exact stderr
  `codegen: action var op must have a named sum type\n`.
* Keep 33 Lean triples including asymmetric negatives, all 21 successful
  axioms and 23 defs expectations. E ReuseRule blob
  `532bfa7613d08c8640eb3404708d13f8eb6f651e` still has old 165/36
  goldens. New counts unknown. Before seeing candidate results seek
  intact independent evidence under exclusion. Only for an authorized
  genuine gap use once
  `sys.executable -I -B <BASE>/lean-odin/audit_axioms.py axioms Input.lean`
  per raven-reuse-reference.md, BASE=REFERENCE. Match six BASE files,
  adjacent Audit.lean, private p/.raven, exact extraction, umask 022,
  allowlisted environment, real Lean 4.36.0, sysroot and implicit Init
  closure without shadowing. Both count own RavenAudited constNames
  and thmInfo despite different import and replay paths. Preserve compiler
  and audit provenance without claiming hidden inner streams. Review and
  seal the one literal line's positive declarations and theorems and same
  declaration count in defs. Keep exact axiom list, LF, exit 0, empty
  stderr, audit directory 0755 and exports empty streams plus out.json
  0644 containing `[]\n`. No golden edits or inferred increment.
* Strip RAVEN_TEST_HELPER_OBSERVATION_V1 before all stage commands and
  retries. Set only in a copied environment for the sole manifest argv
  `sys.executable -I -B tests/native_helpers/run.py --shared-binary`.
  Keep detached E with BASE, private installed binary, builds prepare,
  cwd, tools, traps, workers, timeout and pipes. E pops the variable
  before children. Use an exclusive physical empty 0700 owned directory
  outside checkout and scratch, unique basename token, protected through
  readback. E's bound interface is

```python
ObservationRow.observe(self, case_id: str, input_digest: str,
                       argv: tuple[str, ...], exit_code: int,
                       stdout: bytes, stderr: bytes, files: dict) -> None
```

Workers own disjoint slots and copy raw streams, changes and result
before cleanup. Publisher joins, rechecks binary and writes before
fault work. Coordinator waits through final exit and owns durable copies.
Require sole 0600 observation-v1.json, stable directory and binary,
exact EOF, canonical compact sorted ASCII JSON plus LF, unique fields,
version 1, payload SHA-256, token, binary identity, ordered 130 rows.
Validate base64 lengths, contexts, paths, marks, tools, inputs, signed
exits and raw_files. Reconstruct normalized results independently and
match both result and sealed row. Only FalseTheorem and Unfinished in
three modes permit specified work and random audit path slots. Keep
one/two worker opt-in/out, order, isolation, signal and I/O controls.
Reject swapped, missing, extra, truncated, altered file, link, mode,
stream, count and theorem cases on copies. Missing evidence fails even
on zero. Preserve original errors, signals, 124 and parent outcome.

R3 requires a recorded owner decision before launch. Reserve the one
dependency occurrence in final test if stage order permits. Otherwise
explicitly classify separately mandatory final execution before earlier
dispatch. Refuse unresolved duplicate demand including automatic clean
reproduction. Preserve original failure and required reproduction with
a distinct sink if permitted, otherwise leave it open. Never skip a
task, trace children, use --only/--record or rerun for telemetry.

## Coordinator comparison and remaining status

1. Under writer exclusion census all placements, pending work, attempts,
   failures, products and histories before demand and after writers.
   Pair current A/0.35.0 directly with E/0.35.1 on identical Noko
   obligations, isolating pin, tool, driver and owner deltas. Preserve
   F/B → U/D history and required B controls through final T. Use the
   same E result for multiple comparisons only where inputs really match.
   No D/L dispatch for superseded candidates. Any independently required
   historical gap remains open. C/B cdinv197b and cdep197 cover helper,
   paths, edges and formal children only, FIFO and parent failed.
   cft199 covers only repaired F/B FIFO. Do not repeat those diagnostics.
2. Compare raw bytes then ordered identities by gate, selector, variant,
   argv, closure, property, step, polarity, engine, bounds and seed.
   Record each commit, tree, pin, executable and receipt hashes, resolved
   tools, versions, environment, placement, options, driver, dependent
   keys, actual versus expected verdict, states, traces, products, full
   streams, final numeric exit and complete log path and digest. Report
   every difference. Distinguish expected refusal, failure, no verdict
   and unreached tails. Reuse intact eligible same-input successes once.
   formal.py binds revision and executable even for raw Quint. Groups
   also bind cwd and dependencies. No transplant across pins, seeding,
   sibling-path credit or cached model credit for current Odin replay.
   Keep separate stores, project and part locks, origin pins, drift
   recapture, fresh and reuse-only rules, lost-product repair and relist.
3. Require ready `raven veil install --check` for each pair, no shared
   install changes. Coordinator alone uses existing formal.py and group
   routes, private offline roots, foreground custody, two heavy slots
   including builds, group jobs 1, -o:none except release. Short first.
   Rust verify holds and refute required violations. Preserve shorter
   limits and 180 seconds per search unless justified and recorded first.
   Never repeat a timeout at equal limits including implicit retries.
   One isolated system-kill retry. Only permitted named Java fallback
   after no verdict with reason and teardown. Missing engines stay open.
4. Compare cold/warm/sibling/fresh listings and executions separately,
   scoped route and dot. Count non-Tool labels with multiplicity, one
   prediction each, direct skips separately from outside libraries,
   unresolved and unowned separately. Keep exact origins, reasons, Java
   suffix, simulation notes and stderr. U's 1155 includes SizedRelease
   absent here. Before owner changes predict 1154 only if discovery
   otherwise matches C, 19 direct, 8 library notices, four unresolved,
   six unowned, dot exit 1. Current LIBRARY_ROUTES names only two.
   Reconcile actual labels before relying on counts. Preserve configured
   bootstrap and group validation failures until owner closure, separate
   unconfigured four negatives and nonempty final success in both gates.
5. Carry the full shared-pass schedule at 5a052f73c and supplied successor
   outstanding rows forward. Keep native paths/bootstrap/dependency and
   dependencies, Good/Lost, IR, bindings, negative.py, reader and safety
   controls. Preserve 868 golden, 4540 live seed 20261227, H1/H3,
   traps, faults, kill, 21 anchors, enabled mutants including H2/M3,
   paths, edges, formal and FIFO. Upstream check:cli, CLI units and
   test:helpers with real Lean/Quint remain distinct. Keep shared_passes,
   shared_prune, SDK, program_store 2595/10965, 160 traces, five applicable
   refutations, fixed replays, extraction and importing proofs, b1–b20,
   race and mutation controls. Use upstream logs at matching scope.
6. Preserve six trace archives and mutants, differential replay and shrink,
   completion controls, journeys, desktop, productivity, social, services,
   SQLite, TLS, release-only rehearsal and all current added checks.
   Inbox keeps reply/relay safe, six/five refutations 42/20000/60,
   named, retention and history, simulations 1000/100/60 at 12345,
   211 files and 12394 rows. Keep AccountPort 66/52, ten browser pairs,
   web 2035/2556, Selection and route replay. Keep Hop then SizedRelease,
   connector repairs, Wrike placement and declaration discrepancy,
   workflowdescription GraphQL and all package refusals, owner order
   Inbox, Desk, Task, Watch, ordinary image, Approval and Work, all
   witness, mutation, negative, grouped and separate bounds. No route
   partition before T. Preserve importer, vet, sanitizer, safety, modes,
   workflow, migration, CI and full final test once on final inputs.
   Reconcile again before a single reviewed switch.

No new linked Noko API, allocator, thread, state machine or exact algorithm.
Raven owns arenas, borrowed plan names, locks and programs through close.
Noko owns launch, reaping and evidence. Pin data and literal comparisons
need ordinary controls. A new protocol or exact computation would require
separate invariant or theorem review. All Noko execution, seals, reader
clearance, reference counts, acceptance and activation remain open.
