# Bootstrap native Raven before checkout output

Design only, against Noko 0bfcbb9d91fe8da58e1f3c010bd7a50f7e47d46f.
This includes the paths merge dafc99e2 and replay merge 0bfcbb9d.
Keep both parents' contracts. This revision addresses the P1 finding in
design review 1. The completion slice and the coordinator's native Raven
plan agree on the target. No upstream source change is proposed.

## Evidence before the change

The current index and HEAD of vendor/raven agree at
`15dfed5a8bc4a1f932357a1de2b3c5ca445a7133`. The locally available target is
`e76cd54ea06e16ae5833a13e4af3f0ca466cb51a`. Comparing those trees shows
deletions of cli/{build_paths,run_dir}.py, lean-odin/{audit_axioms,bindings}.py
and quint-odin/{codegen,shrink}.py. A pin alone breaks Noko.

I reproduced the failures offline in disposable Git projects under the
resolved Odin run root. I archived the current runner, pool, Odin path
helper, manifest, submodule declarations, setup, deps and path test, fetched
that exact object locally into an independent vendor/raven and indexed it
as a gitlink. The second project also included completion and run_workflow.
Temporary manifest tasks invoked the unchanged entry points below separately
so one failure could not mask the others. Each command used private HOME and
temp directories and the inherited internal roots. An initial local clone
did not carry the target ref (checkout exited 128), so the fixtures fetched
the full object ID explicitly. No suite result is inferred from these probes.

Complete captured logs below are relative to this checkout. The report paths
inside the JSON refer to temporary originals, copied before cleanup.

* `mise exec -- python -B scripts/migration/run_checks.py --jobs 1 build:cli`
  exited 1 before dispatch, missing .raven/check-runner.lock. See
  `.raven/pin-baseline.c7QCIUjM/fresh.log`.
* With a physical scratch .raven to expose the next failures,
  `mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:setup verify:prepare verify:paths verify:deps --report "$log/report.json"`
  exited 1. See `.raven/pin-baseline.c7QCIUjM/{probe.log,report.json}`
  and the following complete logs under
  `.raven/pin-baseline.c7QCIUjM/checks.q8ud0hgc/`.

| Log | Exit | Entry point and observed failure |
| --- | --- | --- |
| verify-setup.log | 1 | python -B scripts/raven-setup.py reached missing lean-odin/audit_axioms.py |
| verify-prepare.log | 2 | python -IB vendor/raven/cli/build_paths.py --project . could not open the file |
| verify-paths.log | 1 | python -B tests/build_paths.py imported itself and could not import active_home |
| verify-deps.log | 1 | python -B .agents/skills/odin-package-design/scripts/deps.py tests reported the initialized submodule uninitialized |

* With .raven linked to an empty foreign fixture and an executable placeholder
  in bin, `mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:placement --report "$log/report.json"`
  exited 1. The task ran `python -B scripts/migration/completion.py --rounds 0`
  and exited 1 at its intentional round limit. The defect is the writes before
  that exit. See `.raven/pin-baseline.9yS5BqYR/{probe.log,report.json}` and
  `.raven/pin-baseline.9yS5BqYR/foreign/{check-runner.lock,checks.xg0_6h2u/verify-placement.log,completion/progress.log}`.
  No workflow or provider ran.

The following additional risks follow from source inspection. They are
regression obligations, not claims of further executed failures.

## One pin and one build

**Noko integration fault.** scripts/raven-setup.py:8–11,22–51 uses a third
revision (d7b1aadb), accepts any stage-zero gitlink and discovers absent
sources while publishing links. mise.toml:97–135,153–163 needs the removed
resolver before building its replacement, names deleted sources, builds
inside unprepared output and compiles again for Noko. The invariant is that
every ordinary consumer executes bytes built from the selected revision
and current inputs before it can authorize output. No output is needed to
establish that identity.

1. Change the vendor/raven gitlink and INITIAL_REVISION together in the
   implementation commit to the full target above. In scripts/raven-setup.py
   validate physical parents, .gitmodules and the complete link plan first.
   Initialize a generated repository and seed the exact stage-zero 160000
   entry only when absent in the generated layout. Refuse malformed,
   unmerged, wrong or nested entries. Use the indexed checkout with
   `git submodule update --init --checkout -- vendor/raven` where needed,
   never a branch. Reject dirty sources before switching. Check the exact
   index again, independent submodule top level, HEAD, tracked contents and
   absence of extra compiler inputs before building. Support normal Git
   submodule gitfiles. Never compile into the vendor tree.
2. Keep ir and quint-odin pointing to vendor/raven/<name>, and
   lean-odin/{Audit.lean,runtime.c} to ../vendor/raven/lean-odin/<name>.
   Compare raw readlink text without following dangling links. Retire only
   lean-odin/{audit_axioms.py,bindings.py} whose raw target is exactly
   ../vendor/raven/lean-odin/<same basename>. Preflight all six slots and
   verify all surviving sources before the first unlink or creation.
   Reject foreign or equivalent-but-differently-spelled links, physical
   collisions and redirected parents without changing any entry. Recheck
   identity before removal. Keep .gitignore:5,28–33 protections including
   legacy names so upgrades start clean. No new ignore rule is needed.
3. In mise.toml order raven:checkout → build:raven → builds:prepare →
   build:cli. Make builds:migrate depend directly on build:raven so a local
   conflict cannot block explicit migration. Use absolute bin/raven with
   `builds prepare` or `builds migrate` in the checkout. Never auto-migrate.
   build:cli still leaves both prepared output and installed bin aliases.
   Give build:raven the exact upstream build:raven sources prefixed with
   vendor/raven/ (cli Odin and raven-builds.md, support, ir plus args/cmd/kernel,
   quint-odin Odin, Audit.lean, runtime.c, tests/parity_native/spec Odin).
   Remove Python inputs. Run an unconditional content check in setup even
   when mise regards outputs as newer. Do not let timestamp skipping bypass
   validation. Keep one implementation of bootstrap in scripts/raven-setup.py
   callable before mise's shared build phase as well as from the task.
4. Serialize publication with a checkout-local lock independent of .raven.
   Under physical ignored bin use exclusive 0700 staging, compile
   `odin build vendor/raven/cli` with check_modes.tool() and a private
   -out, run that executable's install into an empty staging directory,
   then publish by same-filesystem rename. Preflight all destinations
   before publication. Only replace regular managed executable outputs
   and exact relative aliases to raven. Refuse symlink executables, foreign
   aliases, special files, directories and redirected bin or stamp parents.
   Never run install/self-link over unchecked entries. Native link_aliases
   at cli/main.odin:330–346 removes names first. Use held directory handles,
   no-follow opens and identity checks. Clean only owned staging.
5. Publish an atomic receipt last, binding canonical checkout, pin, sorted
   input names and byte digests, toolchain identity, mode, bootstrap recipe
   and installed executable digest. Verify executable type, permissions,
   digest and all three aliases on reuse. Missing, copied or stale receipts
   and altered binaries force rebuild before execution, even with future
   mtimes. Revalidate inputs before publication. A failed build cannot
   authorize an old binary. Never use version text or PATH as provenance.
   For noko:raven-bootstrap after prepare, install a private copy of the
   same verified bytes and make .raven/raven self-link aliases in staging,
   checking the final targets. Preserve unchanged valid outputs. Keep an
   explicit NOKO_RAVEN_DIR build separate, checked and confined to the
   Noko verifier. It must never supply bin, placement or a pinned receipt.
   Switching back must restore the pinned bytes.

Exercise this in tests/native_raven/ on fresh local submodule initialization,
an upgrade from the base with live then dangling obsolete links, an absent
index generated tree, repeat and concurrent calls, and an explicit developer
override followed by default. Use local Git URLs only in fixtures. Assert
exact index, HEAD, hashes, alias dispatch, no vendor mutations, one default
compile and no second compile on reuse. Poison copied executable and alias
targets with sentinels and future mtimes. Check rebuild of stale regular
outputs, refusal of foreign links and collisions in each position including
the last one, no sentinel execution and unchanged trees on refusal. Include
bad revision, dirty input, absent source and failed build controls.

### Design review 1, P1 — obsolete compile-mode exemptions

Add `scripts/verify_check_modes.py` to the planned implementation files.
This is the one scope addition to the original slice requested by review.
The checker is correct. Every exemption must match a current violation.
The two unflagged builds at mise.toml:133,159 currently consume the R3
exemptions at scripts/verify_check_modes.py:58–59. Moving the pinned build
to setup, reusing its bytes and passing check_modes.tool() directly in
the explicit development build remove both violations. Leaving the old
entries would make the unused-exemption check at lines 774–782 fail.

In the same commit as the task changes, remove exactly the two
`EXEMPTIONS` entries for (build:cli, R3) and (noko:raven-bootstrap, R3).
Add no replacement exemption. Preserve R3, unused-entry rejection, the
minimum command count, all other exemptions and all mutation controls.

With the task changes alone, the expected diagnostics are
`exemption matches nothing: build:cli R3` and
`exemption matches nothing: noko:raven-bootstrap R3`. After removing both
entries the existing verify:check-modes gate at mise.toml:358–360 must
exit zero. An unflagged compile reintroduced in either task must fail R3.
Use the sealed batch below for verification. For a focused probe use
`mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:check-modes`.
These are predictions from the checker source, pending implementation.

## Placement before locks, logs and snapshots

**Noko orchestration fault.** scripts/migration/run_checks.py:147–155,
185–190,247,272,283–284 opens a lock under a resolved, unchecked slot and
can infer policy from that slot. scripts/migration/completion.py:519–521
creates WORK after checking executability alone. run_workflow.py:53–79
accepts stale regular binaries and its missing-binary route needs full
prepare. Native cli/build_paths.odin:231–255 permits existing links under
implicit policy. A successful home query alone cannot establish ownership.

The invariant is that each write belongs to this physical checkout or its
validated output pair. A read-only query must leave both slots absent when
they were absent. No waiter holds a machine slot while waiting for checkout
ownership.

* In run_checks and completion call the shared trusted source bootstrap
  before resolving any writable output. Serialize runner startup on the
  physical checkout (for example flock the open checkout directory), hold
  through lock handoff and the run, and use a distinct short publication
  lock for setup so child builds never relock the runner lock. Keep the
  existing interruptible checkout lock and four ticketed slots. Open the
  lock as a regular nonlinked file relative to the validated directory.
  Capture HEAD and cleanliness before preparation for sealed runs and
  verify again afterward. Do not silently repair a dirty integration tree.
  Preserve shared build ordering, --skip-deps checks, timeouts, reports,
  failure propagation and revision drift handling. On early failure return
  nonzero with diagnostics on stderr and an unfinished failure report at
  a safe requested location, never create logs in a refused destination.
* Query `builds path --project DIR` with verified bin before prepare.
  Reject malformed or nonabsolute replies, linked destination leaves,
  overlap with checkout/vendor or protected outputs, and occupied foreign
  destinations. Compare existing links to the physical configured pair by
  samefile, including _apalache-out. Never derive trust from a copied link.
  Preserve a physical local directory only under compatible implicit policy.
  Explicit placement conflicts must fail unchanged. Prepare and re-query
  `home --project DIR`, revalidate both slots and directory identities
  before writing. Reject linked completion directories and unsafe state
  files before WORK, log or marker access. Keep the validated policy stable
  across private HOME changes. Resolve Odin storage before changing HOME.
* Keep run_workflow self-contained in copied tooling. At real source roots
  route executable selection through setup's receipt validation, using the
  bin-only bootstrap for missing or stale builds where permitted. Keep
  source and target distinct. Preserve helper-free existing-output fixtures,
  missing-tool errors and the parent tests' cwd-based calls when cwd already
  identifies the target. Do not require a new module in isolated copies.
  Audit features.py:239–254 and tests/retrieval/test_parallel_quint.py:462–490
  through this shared selector. Keep their private fallback only for genuine
  absence where already allowed. Invalid replies, links or failed commands
  must propagate. Never pass --project to `builds run -- PROGRAM`.
* completion.py:135–189,231–261,265–345 already reserves, strips and
  validates snapshots. Retain these checks. Immediately after copying into
  the owned staging directory detach copied root and physical vendor package
  .raven and _apalache-out links before any write through them. Never walk
  linked vendor parents. Strip inherited sessions and markers and invalidate
  copied bin receipts and aliases there only. Reject unsafe bin parents and
  foreign aliases without following them. For physical copied output discard
  inherited verifier artifacts only in the disposable copy. Validate the
  final destination before target setup using the trusted source executable.
  Strengthen check_build_destination beyond checking just completion.
  Refuse any occupied new output, overlap or changed reservation. Recheck
  after setup, before exclusive marker publication. Preserve independent Git,
  exact clean source and target HEAD, branch and reservation checks. Resume
  only the matching regular marker with the exact piece and a valid full
  source base ancestral to the target, preserving ongoing edits. Reject a
  mismatched assigned base, copied marker or changed placement. Never strip
  a live checkout or recreate its marker on resume.

Extend scripts/migration/test_run_checks.py:40–125,322–360,415–456,
646–685,989–1200. Keep mock graph and flag controls, and add real private
runner and completion.copy_checkout tests with spaces, offline Git and mise,
no agent invocation. Run a small real task graph inside a separate fixture
checkout, never recursively in the outer checkout. Check absent output,
safe reuse, concurrent reservation and lock waiting, one build, four-slot
cap, exact HEAD, dirty/drift refusal, failed shared and child reports,
interruption, valid resume with unchanged marker inode and stale resume.
Exercise copied root/vendor links and bin aliases, occupied outputs without
markers, redirected lock/WORK and overlapping roots. Compare complete
source, old output and external sentinel manifests (types, raw links,
contents and identities) before and after success and refusal. Allow only
the intended checkout-local writes. A failure status alone missed the
foreign write in the baseline.

## Package check and path regressions

**Check adapter fault.** .agents/skills/odin-package-design/scripts/deps.py:55–114
mistakes deletion of a resolver for missing source. Preserve the existing
declaration parser and errors, checking cli/main.odin for every recognized
path, section or repository name, including custom paths. Detect root Raven
source too. Use the absolute verified checkout bin/raven only in Noko.
Upstream's PATH fallback and unchecked .raven/raven are unsuitable here.
Missing or invalid CLI with declared or present Raven fails before compiling.
Only a genuinely standalone project without Raven keeps physical local
scratch. Query builds path, builds prepare and home with trailing --project
and the canonical root. Keep strict physical configured, active and paired
checks before and after, with no migration. Retain all argument validation,
collections, attributes, unique boolean defines, entry presence, require,
forbid and forbid-tests-under. Preserve the object build for dependency
export with checked mode. Keep standalone operation without Noko imports.
Test a PATH decoy, uninitialized custom declaration, invalid and differing
paths, standalone success, missing CLI, conflict without object creation
and positive and deliberately violated closure rules. Keep verify:packages
including the adapter → Miko requirement and parser exclusion at mise.toml:296.

**Check implementation fault.** tests/build_paths.py:13–15,29–52,137–149
imports removed functions, expects two obsolete links, looks for sources
on the old task and patches a Python rename. Preserve its observable
contract. Drive absolute bin/raven as a subprocess with a separate cwd and
trailing --project, recording exit, stdout and diagnostic. Compute expected
checkout keys independently from canonical basename and the first 16 hex
digits of SHA-256 of filesystem path bytes. Compare the prefixed upstream
build:raven source set and assert no deleted globs. Check four raw links,
two obsolete absences, gitlink, no tracked copies or generated workflows.
Retain lines 54–184 covering implicit local state, explicit TOML, alias and
same-name separation, read-only lookup, repeated paired migration, relative
links, FIFOs, sentinels, occupied targets, dangling and custom links, files
and invalid topology. Require the original conflict diagnostic.

The migration invariant is that both originals survive failure or both
outputs are published, with retained originals reported if rollback is
blocked. Execute the pinned cli/build_paths_test.odin tests including
test_cross_volume:319–343 (exactly two EXDEV calls), second-link and
publication failures, blocked restoration, cleanup, rollback:645 and the
every-call sweep:665. That cross-volume test omits FIFOs. Add a small
Noko-owned POSIX test under tests/native_raven/ staged as an extra _test.odin
only in a disposable CLI test package. Use sandbox, with_faults and
cross_device_rename, create a FIFO in each original via posix.mkfifo,
check refusal before migrate, two migrations, two injected moves, both
.Fifo kinds via no-follow metadata and original data and relative links.
Bound runtime so opening a FIFO fails the gate. This exercises
cli/fs_ops_posix.odin:33–40 without a second volume or copied Raven runtime.
Keep the unchanged upstream suite independently executable.

## Independent gates and proof consumers

Add both tasks in mise.toml and retain aggregate dependencies and commands.
Use tests/native_raven/ for their drivers and fixtures.

* **verify:native-raven-dependency** depends on raven:checkout. Stage a clean
  independent Git checkout of the exact vendor object in runner-private
  scratch with its own prepared output and bin. Fetch from local objects
  including 32b596f656173dc72175adc26c713a25de70b11a for the live parity
  reference required by tests/native_helpers/run.py:35,580–615. An archive
  alone loses this check. Execute every pinned test:native-helpers command
  in order with checked modes, including host vet, Linux and Windows
  checks, full CLI unit execution with upstream tracking setting and fatal
  bad-memory flag, `python -I -B tests/native_helpers/run.py` and the same
  with `--mutants`. Preserve live and golden parity, fault injections,
  partial writes, killed processes and all mutant kills. Never record new
  goldens. Run pinned tests/build_paths.py and tests/builds_run_edges.py
  against that native bin, plus the supplemental FIFO test separately.
  Stage required binaries under private output, never in vendor sources.
  Record exact inner commands and statuses. On failure reproduce the same
  failing command in a second clean isolated checkout without the overlay,
  report both invocations and logs, and leave a confirmed dependency defect
  open for upstream. Never patch the pin or count a skipped comparison.
* **verify:native-raven-bootstrap** depends explicitly on
  verify:native-raven-paths, build:cli and noko:raven-bootstrap. Run the
  Noko fixtures above, `python -B tests/build_paths.py` and
  `python -B tests/negative.py` directly. Retain aggregate invocation.
  Through the installed Noko CLI check unique 0700 RAVEN_RUN_DIR values,
  unchanged argv, cwd and environment, success cleanup, opt-in
  RAVEN_KEEP_TEST_SCRATCH=1, exact failing child status and retained path
  diagnostic, and refusal to clean replaced parent, slot or child with
  sentinels intact (cli/run_dir_posix.odin:29–83).
* **Stale fixture assumptions.** scripts/test-design-gate.sh:19 and
  scripts/migration/test_proof_real.py:39–41 link a Lean helper tree.
  cli/audit.odin:16 embeds Audit.lean. First prove this with real Lean
  in a checkout lacking that tree and traps for helper interpreters.
  Run prove and audit, audit-file axioms and defs on suitable positive
  and negative files, audit-file exports FILE OUT.json and bindings-file
  MODULE.c EXPORTS.json with matching package and library. Assert diagnostics,
  exports and emitted bytes. Then remove only the two fixture links and
  obsolete explanation. Keep Python harnesses, interpreter shims, import
  roots, race, sorry, axiom and replay controls. Regenerate bindings in
  isolated RAVEN_LEAN_OUT and RAVEN_LEAN_BINDINGS paths for proofs/Verified.lean
  and odin/flowapi/proofs/Flowapi.lean (main, flowapi_raven as in
  odin/flowapi/check.py:310–327). Byte-compare with lean-odin/lean.odin and
  odin/flowapi/lean_native/flowapi_raven.gen.odin. Report any mismatch.
* Exercise real Quint codegen/check-codegen including stale and schema
  rejection and shrink with explicit --runner. Keep the four-state
  negative witness, intended mutant mismatch and rejection of passing or
  crashing runners. Check that production invocations and imports of all
  six helpers are gone. Historical references, negative decoys and the
  isolated upstream parity oracle are distinct from runtime dependencies.
  Check tracked files for duplicate runtimes, generated jobs and .riela
  bundles. Keep the paths gate's complete offline suite at mise.toml:847–856.

## Verification and ownership

Only the files named above are planned. No Noko product, ledger, proof,
model, binding or vendor source edits. No new verified algorithm or state
machine. The safety claims here are executable invariants, not new theorems.
Keep ODIN_CHECK_RELEASE unset. Resolve storage with
`mise exec -- python -B scripts/odin_paths.py` before switching HOME. Use
private HOME, XDG and TMPDIR/TMP/TEMP under the assigned run root, inherited
internal tool and slot roots, offline tools and no UI or real credentials.
Use scripts/check_modes.py or scripts/check-modes.sh, odin check alone for
vetting and types, and build only for execution or required compiler output.
If adding the Odin FIFO test include verify:safety in the verification batch.

For implementation probes select only affected tasks with --jobs 1. The
verify step runs this single batch on the sealed implementation commit,
including both new gates and the parent dependency transitively.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 \
  verify:check-modes build:cli noko:raven-bootstrap verify:packages \
  test:design-gate test:flowapi test:codex-route test:itf test:quint \
  verify:parallel-checks verify:known-faults-tools verify:retrieval \
  verify:search-index verify:noko-build-reuse verify:native-raven-bootstrap \
  verify:native-raven-dependency verify:safety --report "$report"
```

Use a private absolute report path outside refused fixtures. Record clean
and existing checkout evidence separately with commit, gitlink, submodule
HEAD, receipt and executable hashes, compile counts, complete log paths and
final statuses. Only complete zero-exit evidence counts. No duplicate full
precommit run. The coordinator owns --all at integration. Preserve unrelated
failures with evidence, including any registry discrepancy. Completion roles
are Astra design, Sol implementation and separate Gemini 4 Neon design and
implementation reviews on the exact commits, medium effort with both Codex
speed modes disabled. No acceptance by the author.
