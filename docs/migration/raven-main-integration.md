# Integrating published Raven main into current Noko

## Decision and evidence boundary

Prepare one inactive A → E update on Noko
`83d6f3d3540984900708daaa79498c9c5ca7d5ac`. That commit contains the
approved Inbox routing and the ordinary image replay preparation. Its
vendor tree equals the one at `d1594988c`, and it changes no Raven pin,
Quint version, `tests/inboxproof` or `tests/browser_account` file.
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
a ref move. An additional main job, 53200442302, ran for the same E
revision and **failed** before any test. Its `raven veil install` step
built all 1293 Lean jobs and printed the inner workspace as ready. Then
fetching Rust evaluator v0.8.0 failed with `[QNT516] Release v0.8.0 not
found: Error: Failed to fetch from GitHub: Forbidden`, so warming the
evaluator failed and the step ended with exit 1. rvfail271-tail.log holds
only the tail of that step. The run number and revision come from the
coordinator. The job gives no test verdict for or against E and does not
replace the branch success. Record both. The cause of the refusal is not
established, and this design requests no rerun or CI change.
Step metadata supplies neither complete per-command logs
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

1. Freeze current A at 83d6f3d35. Reserve the three files under
   tests/inboxproof named below with their owner and add only the revision
   split to them. Where inboxproof-integration.md names B for
   CURRENT_RAVEN_PIN, this design uses E. Keep current relay cuts,
   production replay and `vendor/hako/lib/libhako_sqlite.a`. Do not copy
   U's .raven archive path. Keep the current pin for the control.
   The pin also edits two files that the landed Inbox patch changed.
   * In mise.toml keep the `verify:inboxproof` task and its one test edge
     after `verify:flowproof`.
   * In tests/native_raven/bootstrap.py keep LIBRARY_OWNERS, the literal
     route test and the notice and part assertions in the configured
     inventory, next to the new pin, pattern and failure tests.

   Leave formal_gates.py and test_formal_routes.py as landed.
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
at their original identities. The same applies to HISTORICAL_PIN and
HISTORICAL_RAVEN_SHA in the landed
tests/desktop_image/replay/derive_inventory.py. They identify the archived
image producer and stay at A. That driver binds mise.toml, so a diagnostic
recorded before the pin does not describe the pinned tree.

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
and 12 unfiltered repository directory loads. Together they embed **216**
repository files at E.

| Source of the load | Files |
| --- | ---: |
| cli/*.odin and cli/raven-builds.md | 94 + 1 |
| formal, formal/veil_testdata | 36 + 18 |
| ir, ir/args, ir/cmd, ir/kernel | 24 + 1 + 1 + 1 |
| lean-odin, quint-odin | 3 + 7 |
| reuse, reuse/rule | 21 + 2 |
| support, tests/parity_native/spec | 6 + 1 |

All 210 receipt entries are among them. Exactly six files are embedded
but match none of the 17 patterns

```text
43ae13022336e4f7248bd944846f9d16679e3369 formal/veil_testdata/README.md
7d8f7abc6bf0e29205f6a6075cb3659e79be4d66 formal/veil_testdata/coverage.qnt.txt
73c0f1367df356b1231764fe572cf3862fa3d40b formal/veil_testdata/definedness.qnt.txt
904efa4e02b33a628a28688a4157c4c3928eb32f formal/veil_testdata/reviewed.qnt.txt
bb4d11d389cc166daee7f2755feaee70491b68e6 formal/veil_testdata/simulated.qnt.txt
3643a0259ad11a77cb003124900491fe154ccdac lean-odin/lean.odin
```

Name all six literally in the independent directory inventory and
authenticate their blobs against E before build and reuse. Keep them
outside the 17-pattern receipt map, which stays at 210. For each of the
six test removal, replacement and an added sibling that matches no pattern.
Each must refuse before compile while the receipt map stays the same. An
unmodified E must pass with 216. Require physical, complete pinned
directories without stray inputs, including ignored files. The 12 loads do
not descend, so ir/adv_tests stays outside. Compare real source_files and
load_files exports to embedded coverage and resolve toolchain inputs separately.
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
odin-http-client and soko). Take their exact values from the vendor tree
of 83d6f3d35 (`b4e6ce5b70bb269ee6873879432e400766e4e5cf`, unchanged since
d1594988c) subject to intervening reviewed changes. Replace prepared
roots vendor/hako/.raven and vendor/odin-http-client/.raven/tls with
vendor/hako/lib and vendor/odin-http-client/odin/tls. Review all changed
links, imports, loads, source bytes and edges, SQLite archive and nine
TLS files. Account for both mise descriptions and Soko's assertion.
Neither current miseBaseline 1a12c1b0… nor U's 9f0aee46… is authority.
The landed Inbox patch makes two more entries stale. The manifest row for
scripts/migration/formal_gates.py has length 9346, and the landed blob
`e4420dd6790fde0ffc78eebd56ef0abe2f2b63f6` has 9384. Take its SHA-256
from those bytes. The Inbox task and edge in mise.toml blob
`e764ec4b118ce7e3b184bc1dd81e113db25d96c8` change miseBaseline.

Record a reversible current A baseline from the 83d6f3d35 bytes, including
Inbox, and isolate the E delta in these same two files. Derive each value
twice, first at A and then at E. In mise.toml the pin delta is only the
Quint version and the build:raven.sources list (16 → 17 entries).
Change gitlinks["vendor/raven"], ravenRevision, toolVersions.quint and
the setup row. Pin-only setup length 20582, SHA-256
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

## Machine readiness for Quint 0.35.1

**Not ready on the current Mac.** E's `raven veil install --check` ended
with exit 1 (rvveil270). The versioned installation
`~/.builds/veil/quint-0.35.1-darwin-arm64` is missing, with 0.00 GB. The
coordinator reports the exit number, and the log itself does not print it.
The log also does not say whether a lock file or the evaluator exists.
The Quint 0.35.1 executable itself is present, as described below. That
alone does not make Veil ready. formal.py's ensure_ready refuses every E search in that
environment, and Raven itself gives exit 3 where it needs Veil. Do not
dispatch an E search, group or gate that needs Veil until the environment
it uses has the readiness record below. rvstatic270.log records a
static-only result of 0 for E and shows no readiness. Source preparation
of the pin may continue.

**What stays unchanged.** The Noko work in this plan is already authorized
and needs no further written approval. Project tasks do not include a Veil
installation. Migration agents, jobs, coordinator runs and the setup
described below must not

* install into, reinstall, clean, move or otherwise change the shared
  `~/.builds/veil`, its 0.35.0 installation or its lock files
* change `~/.config/raven/config.toml`, `~/.quint`, shared caches or shared
  tool directories
* set RAVEN_VEIL_HOME in mise.toml, mise.local.toml, raven.json, workflow
  variables or a launch command

run_checks.py may still derive the user's default path when no setting
exists. That existing behavior stays. An inherited RAVEN_VEIL_HOME
overrides the user setting, so the coordinator requires it to be unset for
both sides and stops otherwise. The hosted contract in ci-clean-checkout.md
concerns disposable runners. It stays with its owner and proves nothing
about this Mac.

**Why the shared root stays untouched.** An installation creates
`quint-0.35.1-darwin-arm64.lock` directly in the Veil root. formal.py's
veil_search_view records every regular file there, so each A search key
that uses this root would change and intact passes would no longer match.
The same view records any rust-evaluator-* entry in the root, and
evaluator_inputs records all of them in QUINT_HOME. A new evaluator in
`~/.quint` can thus change A keys as well.

**Accepted environments.** An authorized machine operator can provide the
first 0.35.1 setup independently of project tasks and outside every
checkout. No project or global setting changes. Either form is sufficient.

1. A separate machine that is ready for E under its own user setting.
   Compare its E results with A's intact records from this Mac, or with A
   on that machine if 0.35.0 is ready there too. Record the machine
   difference on each pair.
2. An isolated user-local setup on this Mac. It has its own XDG_CONFIG_HOME
   outside every checkout. Its raven/config.toml copies the user's settings
   and changes only `[veil] home` to a separate absolute root. It also has
   its own QUINT_HOME, NOKO_FORMAL_CACHE and NOKO_CHECK_SLOTS directories.
   formal.py, Raven and run_checks.py already read these settings, so no
   tool edit is needed. Only E sessions receive them, as absolute paths in
   their environment. HOME stays the same. A keeps its settings, root,
   evidence store and slot directory.

In both forms the separate histories and the limit of two heavy jobs follow
the rules below. A separate account on this Mac follows them too.
Provisioning the shared root is not part of this plan.

**Quint 0.35.1 and its evaluators.** The executable is already installed in
`~/.local/share/mise/installs/github-quint-co-quint/0.35.1`. The coordinator
checked its SHA-256 alongside rvveil270 as
`f0cb5509e18d40ceefee9e0c093197c91459de730211f093f1e0133df55bd2ba`.
The supplied log itself does not print the path or the digest. Use this
installation read-only, and do not install, move or update it. Another
machine needs the same version with its own recorded path and digest.

* **Direct pin.** Put the absolute path of this directory, without `~`, first
  in PATH for every E session, ahead of the other tools. Before the first
  dispatch in a session, the `quint` that PATH selects must be this file with
  this digest, both directly and inside the E project environment of mise.
  Stop on any other path or digest. Leave RAVEN_TOOL_QUINT unset in E
  sessions. tests/browser_account/gate.py refuses it, and Raven would then
  bypass the scripts/migration/simulation entry in PATH. A sessions keep
  their PATH, which is part of their search keys.
* **No automatic installation.** Set MISE_AUTO_INSTALL, MISE_EXEC_AUTO_INSTALL,
  MISE_TASK_RUN_AUTO_INSTALL and MISE_NOT_FOUND_AUTO_INSTALL to `false` in the
  E environment, not in a project file. run_checks.py passes them on. First
  confirm from the settings of the installed mise release that it honors
  them, and record its version. Otherwise E stays closed. All tools pinned
  by E's mise.toml must already be present. A missing tool must refuse.
* **Two evaluators.** `raven veil install` sets QUINT_HOME to the versioned
  Veil home, so it places the matching Rust evaluator (v0.8.0) there. Raw
  `quint run` and `quint test` commands read the separate QUINT_HOME of the
  E session instead, and run_checks.py copies `rust-evaluator-v*` from there
  into each private home. That directory needs its own complete evaluator
  v0.8.0, even when Veil reports ready. The operator provides it during
  setup as a physical copy with the same file digests, never as a link.
  No project command may download it. Without it raw Rust runs stay closed.

The setup downloads about 5 GB, and its checker cache can grow to the
configured limit (5 GB by default). It also needs the evaluator download
that was refused in job 53200442302. As that job shows, built Lean jobs
and a ready line for the inner workspace are not enough. Raven writes its
stamp only after the evaluator warms and the self-checks pass.

**Readiness record.** The coordinator needs one complete record for each
environment. Existing logs and receipts count wherever they show an item
for the same unchanged installation. Do not repeat a completed step or
check only to produce a new record. Collect only what is missing of

* the environment used and the revision and digest of the Raven executable
  that installed it
* the absolute and resolved paths of the standalone Quint 0.35.1 executable
  with its digest, and the mise version and settings that refuse automatic
  installation. A checkouts still resolve 0.35.0
* the Rust evaluator in the versioned Veil home, with version and file digests
* the Rust evaluator in the separate QUINT_HOME of the E session, as its own
  item with version and file digests
* the resolved Veil root and home, and the complete installation log with its
  numeric exit
* the resolved NOKO_FORMAL_CACHE and NOKO_CHECK_SLOTS directories of the
  environment, both different from A's for E
* the ready stamp, which is `0.35.1`, LF, then
  `  moreLeanArgs := #["-DmaxRecDepth=4096"] -- Raven Veil`, LF
* `raven veil install --check` from the selected E executable in the exact
  run environment with exit 0 and `ready HOME`, its complete log and the
  setting that selected HOME

Use A's existing records for the same home, stamp, readiness and available
installation log under 0.35.0, and add only missing items. Search keys do not cover the versioned workspace, because
veil_search_view looks for it directly under the root. A and E share this
limit. These records supplement the keys. A reader change belongs to its
owner and stays outside the pin.

**Preserve both evidence stores.** Before the first E run, exclude writers
and take a retained, read-only copy and digest inventory of A's evidence
store, including `cases/history`, and of `formal-search` in A's slot
directory. An intact existing copy of the same state is sufficient. Record A's fingerprints, namely the root
listing with types and lock files, the home, stamp, config and evaluator
identities, the resolved Quint and the veil and evaluator manifest digests
in existing results. The isolated setup must leave them as those results
recorded them. Compare once more after the last E run. Any difference in
A's installation, settings, fingerprints, store or `formal-search` that
does not belong to a recorded A attempt stops dispatch and is reported.
E never causes an expected difference. Nobody rewrites a key, index or
result. E has its own NOKO_FORMAL_CACHE, and A keeps its store. Retain both
stores after activation.

**Separate search histories.** Noko records spent searches in two places.
Both keep a search closed independently of pin and tools, and every rule
below applies to both.

| History | Location | Exact key | Interrupted attempt |
| --- | --- | --- | --- |
| Direct searches, formal.py | `NOKO_CHECK_SLOTS/formal-search` | search_identity in `search-<key>.json` | state `running` |
| Bounded cases, formal_cases.py | `formal.store_path()/cases/history` | history_key, the directory name | numbered attempt with intent.json but no result.json |

formal.store_path() is NOKO_FORMAL_CACHE, or `evidence` in the slot directory
if that is unset. Five programs reach the case history through
scripts/local_quint.py and are called the bounded gates below. They are
tests/retrieval/check.py, tests/searchcli/check.py, tests/searchindex/check.py,
tests/web_fetch/collection_verify.py and the direct overlap run of
tests/retrieval/test_parallel_quint.py.

In a shared history, an E search that ends without a verdict, is killed again
after its retry or is interrupted would close the same search for active A,
even with an intact A pass. In an empty history, E would repeat what A has
spent. E thus writes only to its own two histories, which start from A's
attempts. No E result enters A's histories, and nobody edits, repairs, moves
or deletes a row there.

A key is **closed by A** if its A history shows any of the following. A row
that cannot be read or classified also closes its key.

* direct search with exit 3 or 124, or bounded case with a started search and
  a timeout, `no verdict` or exit 3
* system kill, whether its one retry is used or still unused, and any search
  whose retry is used
* interrupted attempt

1. **Seed once.** In the first E window described below, with all its locks
   held and before any E process starts, copy the complete `formal-search`
   directory into E's new, private slot directory and the complete
   `cases/history` directory into E's new, private evidence store (mode 0700).
   Use physical files with one link each, and no symbolic or hard links.
   Compare the file lists and digests with A's before releasing the locks, and
   retain both inventories. Copy every row, including passed, failed, open and
   interrupted ones. Only the `<key>.lock` files in `cases/history` are left
   out. Copy nothing else from A's evidence store, in particular no
   `cases/keys`, index or group receipt. If A has no `cases/history`, record
   that for its resolved store path. An incomplete, different or unreadable
   copy keeps E closed. If A sessions used more than one evidence store, a key
   closed in any of them is closed by A. On a separate machine, seed its E
   directories from the same copies.
2. **Attempts only, never evidence.** A seeded row records that A made an
   attempt. It gives E no pass, product, transcript, index or retry. Its paths
   name A's store and its inputs name A's executable, so formal_cases.py does
   not accept it as an origin but still honours its spent attempts. Do not
   rewrite these paths. E must earn each required verdict itself.
3. **No new attempt for E.** A key closed by A gets no launch on E. This
   includes an unused system-kill retry, which belongs to A. formal.py and
   formal_cases.py can start that retry automatically, so the seed alone is
   not sufficient. The coordinator withholds the complete gate that contains
   the search. It does not skip the case, split the gate or select other
   cases from it. The gate stays open. The seeded rows remain as a second
   barrier in the tools.
4. **Exact keys.** Match by the full key in the table. A different label,
   gate name, tool or wrapper version never releases a key. Suite and step
   names in a row can only add gates to the withheld ones. An interrupted case
   may have only its directory name. If the coordinator cannot show from
   exact keys which gates contain a closed bounded case, all five bounded
   gates are withheld. For a direct search it withholds every gate that could
   contain the search. Two kinds of case need more than an equal key.
   * The key of a Java fallback contains its native attempt and thus differs
     on E. If A closed the native case or ever started its fallback, E gets no
     fallback authorization for that case.
   * The overlap run uses a new random purpose, and thus a new key, each time.
     If an A overlap attempt is closed, or an interrupted attempt could be
     one, withhold the overlap run on E.
5. **Later A rows.** Before each E batch, inside the window and with its locks
   held, compare both current A histories with the seed inventories and all
   later additions to them. Apply rules 3 and 4 to every key that A has closed
   since. Copy a new A row file or key directory physically, and add it to the
   inventory, only if E has nothing for that key. Otherwise never merge,
   renumber or replace rows. Keep both sides unchanged and, if A closed the
   key, withhold the gate on E and list the conflict as open. An unfinished
   comparison permits no launch. Finish comparison and copy before the first
   E process of the batch starts.
6. **E outcomes stay in E.** An open E row closes that search for E only. It
   neither changes an A verdict nor gives A another attempt, and a search
   that is open for A stays open there. Conflicting A and E results both
   remain in their original stores and in the comparison. A spent search
   is not repeated on its side with the same limits.
7. **Keep E's histories.** Later sessions and checkouts on E use the same slot
   directory and evidence store. Never seed them again, replace either history
   with A's, start an empty one or drop open rows, including after activation
   or a cleanup. Rule 5 is the only later addition from A.

run_checks.py and formal.py fall back to A's default slot directory when
NOKO_CHECK_SLOTS is unset. Before each E dispatch the coordinator therefore
checks that NOKO_CHECK_SLOTS and NOKO_FORMAL_CACHE are set and resolve to the
recorded E directories, and stops otherwise. These settings do not belong in
a project file. An A session must resolve to A's directories.

**One limit of two heavy jobs.** Separate slot directories also separate
`0.lock`, `1.lock` and `heavy.lock`. The coordinator keeps one total of two
heavy jobs across A, E and all other work, including builds, setup and a
separate machine or account used for this comparison.

* E runs in exclusive windows. Before a window the coordinator first stops
  every new A dispatch, including direct runs of
  tests/retrieval/test_parallel_quint.py. It then lets running and waiting A
  jobs and other heavy work end.
* Only then does it take four locks in A's slot directory, in this order.
  `overlap.lock`, `0.lock` and `1.lock` exclusively, then `heavy.lock`
  exclusively. pair_reservations in scripts/local_quint_native.py uses the
  same order, and formal.py takes a slot before `heavy.lock`. Each lock is
  tried without waiting. If one is busy, the coordinator releases all it
  holds in reverse order, lets the other work end and starts again with
  `overlap.lock`. It never waits for one lock while holding another.
* All writers of A's two histories need a slot and `heavy.lock`, so the held
  locks exclude them while the coordinator copies or compares. It takes none
  of the internal `<key>.lock` or publication locks of formal.py and
  formal_cases.py, in either environment. No E process runs during that time.
* It holds all four in the foreground until the last E process of the window
  has been reaped, then releases them in reverse order. Only then can A work
  start again. If a lock is missing or lost, no further E job starts.
* Within the window E's own directory allows at most two jobs. E's overlap
  run uses E's own `overlap.lock` and both E slots. The automatic
  system-kill retry takes E's `heavy.lock` exclusively. Together with the held
  A locks it really runs alone.
* Taking these locks writes nothing to A's `formal-search` or evidence store.
  The scheduler stays unchanged. A missing `overlap.lock` may be created as
  an empty file, as pair_reservations does.

Use these windows as long as any A checkout can still run, also after
activation.

**Activation.** Each environment that will run Noko gates on E needs its
readiness record and both seeded histories first. Later sessions in the same
unchanged environment use that record and continue those histories. Checkouts
on A keep 0.35.0 and A's histories. A missing
or outdated installation stays an open gate. A release, a deadline, a
return to 0.35.0, Java in place of readiness or upstream CI does not waive it.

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
   also bind cwd and dependencies. No transplant across pins, evidence seeding,
   sibling-path credit or cached model credit for current Odin replay.
   The seeded attempt histories only close searches and are no evidence.
   Keep separate stores and histories, project and part locks, origin pins, drift
   recapture, fresh and reuse-only rules, lost-product repair and relist.
3. Require the readiness record above, including a ready
   `raven veil install --check`, for the environment of each side. One
   record serves all pairs in the same unchanged environment. No workflow
   installs anything. Coordinator alone uses existing formal.py and group
   routes, private offline roots, foreground custody, two heavy slots in
   total across A and E including builds, group jobs 1, -o:none except release. Short first.
   Rust verify holds and refute required violations. Preserve shorter
   limits and 180 seconds per search unless justified and recorded first.
   Never repeat a timeout at equal limits including implicit retries.
   One isolated system-kill retry. Only permitted named Java fallback
   after no verdict with reason and teardown. Missing engines stay open.
4. Compare cold/warm/sibling/fresh listings and executions separately,
   scoped route and dot. Count non-Tool labels with multiplicity, one
   prediction each, direct skips separately from outside libraries,
   unresolved and unowned separately. Keep exact origins, reasons, Java
   suffix, simulation notes and stderr. The successor table's 1155
   includes SizedRelease, which is absent here. At 83d6f3d35 predict 1154
   parts only if discovery otherwise matches C, 19 direct skips, 8 library
   notices, four unresolved, dot exit 1. LIBRARY_ROUTES names three owners
   (odin/cmd/noko, odin/httpgrant and tests/usage_route/replay), so
   8 − 3 = **five** notices are unowned, not six. The landed image files
   are Python and TSV only. They add no Lean, Quint or Odin input and no
   route, so the image package stays among the four unresolved. Derive
   later rows from the actual predecessor. Parts change only with discovered
   sources, and unowned equals library notices minus names in LIBRARY_ROUTES.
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
clearance, reference counts, the readiness record for 0.35.1, acceptance
and activation remain open.
