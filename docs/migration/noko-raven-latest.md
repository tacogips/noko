# Newest Raven in Noko

Status: implemented and verified in the update checkout. Base `307c2128`. Target pin of `vendor/raven`:
`e0851f18809aa5d31da3bed1ff44919a016f90e5` (from `34e8ab5e986db8e4a9298800ff6e6e4bdcc8a4a8`, 38 commits).

Three repaired faults must reach Noko and stay repaired:

- A new worktree proved everything again.
- Small Odin builds on macOS looked up the SDK each time.
- A build could stop with `program store ...: Io` because another run removed a directory it was reading.

Moving the pin is not enough. Noko has three places that refuse or hide the repairs
(D1 to D3 below), and tests that expect the old output.

No production Odin code, Quint model or Lean proof changes here.

The operator approved this pin for the gate: its slice file lists `vendor/raven` at exactly the
target commit and marks the slice as maintenance, so no production Odin change is required.
The general rule against pin edits does not apply to this one path and commit.
See [the owner plan](raven-owner-plan.md) for deferred dispatch work.

## What the new Raven does

- It writes straight to the directory that `raven home` prints, and its child programs receive
  that as `RAVEN_OUTPUT_DIR`. `raven home --create` creates it. The links `.raven` and
  `_apalache-out` appear only after `raven builds prepare`, and `raven builds unlink` removes them.
- `raven verify` keeps its passes. Linked git worktrees share the passes of models, generated
  code, proofs, definitions, bindings and refutations. Builds, replays, extraction, vectors and
  Veil checks stay with their checkout. Separate clones share nothing.
- Only `raven verify` reuses passes. A single `raven lean prove` or
  `raven quint check|verify|refute|test` runs each time.
- `raven builds odin build|test` has one program store per checkout. It treats a vanished
  directory as absent, no longer as a disk error.
- The SDK answer is kept per user in `HOME/.cache/raven/apple`. No variable moves it.
- The compiled Lean audit and the slot pools are also below `HOME/.cache/raven`. These do have
  variables: `RAVEN_LEAN_AUDIT_DIR`, `RAVEN_VERIFY_SLOT_DIR`, `RAVEN_COMPILE_SLOT_DIR`.

Measured upstream: 20 fresh serial builds went from 176.70 s to 48.06 s, and 4 parallel builds
from 97.08 s to 15.22 s. These numbers come from the Raven commit and were not repeated here.

## Verified gap

All lines are at the base commit. "Tried" means: run in a scratch clone with the new pin.

### D1. Setup refuses the directory that Raven itself created

`scripts/raven-setup.py:396-397` raises
`occupied Raven destination without a matching checkout link` when the output directory exists
and the link does not. That is now the normal state after any direct `bin/raven verify FILE`.

Tried: fresh clone, `bin/raven verify FILE`, then `raven-setup.py prepare`. Exit 1. Raven's own
`builds prepare` exits 0 in the same state. With the change below the setup exits 0 and a file
placed in the directory beforehand is still there.

The same refusal is in `.agents/skills/odin-package-design/scripts/deps.py:41`.

### D2. Evidence never matches between two checkouts

`scripts/migration/formal.py:77` puts the digest of the Raven binary into the key. The compiler
writes the checkout path into the binary (87 places), so two checkouts with equal sources have
different keys and prove everything again. Tried: with the source identity below, two checkouts
with different binaries give the same key.

`selected_raven()` ends with the fixed path `.raven/raven`, which is absent in a checkout without links.

### D3. The private HOME of a check hides Raven's per-user caches

`private_environment()` (`scripts/migration/run_checks.py:200`) gives each check an empty HOME.
With the new Raven each check therefore compiles the Lean audit again, looks up the SDK again
and has its own slot pools, so checks no longer count each other.

Measured, one `raven lean prove tests/codex_route/Selection.lean` on a loaded machine:

| Audit directory | CPU | Wall |
| --- | --- | --- |
| empty | 6.55 s and 6.84 s | 33 to 36 s |
| shared | 1.85 s | 3.7 s |

A plain default in mise `[env]` does not help alone. A nested `mise` evaluates it again with the private HOME.

### D4. Pins, inputs and expectations of the old Raven

| Place | Now | Needed |
| --- | --- | --- |
| `scripts/raven-setup.py:21`, `tests/build_paths.py:14`, `tests/native_raven/bootstrap.py:19`, `tests/native_raven/dependency.py:14` | old pin | new pin |
| `tests/native_raven/bootstrap.py:20` `PREVIOUS_PIN` | `2d5278b9...` | `34e8ab5e...`, the upgrade that users make now |
| `mise.toml` `build:raven` sources | 12 patterns | 4 more, in Raven's order |
| `bootstrap.py` `assert_pinned` | only `formal/*.odin` | also the Veil files and `reuse/` |
| `bootstrap.py` `test_project_verify`, `test_project_verify_explicit_receipt_replay` | old `--list` output | the reuse lines |
| `dependency.py` `native_commands` | `run` list of `test:native-helpers` | commands moved into its `depends` |
| `dependency.py` `main` | deletes `cli/build_paths_test.odin` | `cli/reuse_identity.odin` now loads that file |

### D5. No task runs the evidence tests

`scripts/migration/test_formal.py` has 8 passing tests and no mise task starts it.

## User journey

1. Somebody pulls this change in an old checkout and runs **one command**:
   `mise run noko:raven-bootstrap`. It updates the submodule, builds `bin/raven`, keeps the links
   and all output, and refreshes `.raven/raven`.
2. In a fresh clone they may call `bin/raven verify FILE` first and the setup later, or the reverse.
3. They add a git worktree, bootstrap it and run `raven verify`. Passes from the first worktree are reused.
4. They start several checks at once. The checks share one compiled audit, one set of slots and the SDK answer.

One exception to step 1 exists already and stays: a real `.raven` directory inside a checkout
that has an explicit storage policy needs `mise run builds:migrate`.

## Invariants

- I1. No directory or file of a user is deleted or replaced. Setup adopts an existing output
  directory only when it is a real directory at the path Raven computes for this checkout, and it
  is the same directory afterwards.
- I2. A symlink, a file or a mismatched link at that path is still refused.
- I3. Equal evidence keys mean equal Raven sources, pin, build mode, recipe and compiler. A binary
  that the receipt does not describe is identified by its bytes.
- I4. A Lean proof that can see its location is not shared between checkouts.
- I5. A check never writes into the HOME of the user, apart from the three shared Raven
  directories named in D3. The SDK memo is copied, never linked.
- I6. An explicit `RAVEN_LEAN_AUDIT_DIR`, `RAVEN_VERIFY_SLOT_DIR` or `RAVEN_COMPILE_SLOT_DIR` wins.
- I7. A timeout stays "no verdict". Nothing here weakens the 180 s limit, the single retry or log integrity.

Quint and Lean: none needed. There is no new state machine or arithmetic. Raven models and proves its own reuse rule.

## Boundaries and public API

No Odin package, import or exported procedure changes. The Python interfaces are:

| File | Change |
| --- | --- |
| `scripts/raven-setup.py` | same actions; `placement()` adopts as in I1 |
| `scripts/migration/formal.py` | new `raven_identity(binary) -> str` and `sees_place(text) -> bool`; same command line |
| `scripts/migration/run_checks.py` | `private_environment(scratch, base)` also sets `NOKO_RAVEN_CACHE` and copies the SDK memo |
| `mise.toml` `[env]` | three Raven directories |

`NOKO_RAVEN_CACHE` is internal. It carries the real `~/.cache/raven` through a private HOME and must
not appear in `[env]`, because a nested mise would reset it.

### The links stay

485 scripts and Odin files outside `vendor/` and 563 lines of `mise.toml` read `.raven/...`.
Another session owns most of them, and the new Raven still supports links. So `build:cli` keeps
preparing them. Setup and evidence must work with and without links. Moving the readers to
`raven home` is open work.

## Ownership and failure paths

- `placement()`: `physical(dest)` already rejects links and files. The directory's `stat` is taken
  before `builds prepare` and compared after. A replaced directory stops the setup.
- A directory left by a deleted checkout at the same path is adopted, as Raven itself does. The
  guard for completion state (`completion.check_build_destination`) is separate and stays.
- `raven_identity()`: a missing, broken or foreign receipt falls back to the digest of the binary. This costs reuse, never correctness.
- SDK memo: it belongs to the user. Copy it only if it is a real directory, and skip names starting
  with `.new.`. If a file vanishes or cannot be read, remove the partial copy and go on. Raven
  validates the memo and looks the SDK up again when it is absent.
- No process, thread or lock is added.

## Files

Change: `vendor/raven` (gitlink), `mise.toml`, `scripts/raven-setup.py`, `scripts/migration/formal.py`,
`scripts/migration/run_checks.py`, `scripts/migration/test_formal.py`,
`scripts/migration/test_run_checks.py`, `.agents/skills/odin-package-design/scripts/deps.py`,
`tests/build_paths.py`, `tests/native_raven/bootstrap.py`, `tests/native_raven/dependency.py`,
`AGENTS.md`, `README.md`.

Add: `docs/migration/raven-owner-plan.md`. Delete: nothing.

## Acceptance tests

Expected values come from git, the file system or the text Raven prints, never from the function under test.

| Id | Where | Setup | Expected |
| --- | --- | --- | --- |
| B1 | `bootstrap.py` | fresh project, `bin/raven home --create`, write a sentinel file, run `prepare` | exit 0, sentinel has the same bytes, directory has the same device and inode, both links point to it |
| B2 | `bootstrap.py` | after `builds unlink`, run `verifier` | exit 0, no link was made, `raven` is in the directory `raven home` prints, and `formal.selected_raven()` of that project returns it |
| B3 | `bootstrap.py` | the destination is a symlink, then a file | exit not 0 both times, target and file unchanged |
| B4 | `bootstrap.py`, extend `test_existing_upgrade_and_refusal` | project at the old pin with links and a user file below `.raven`, move the pin, run `mise run noko:raven-bootstrap` | exit 0, user file kept, `.raven/raven` has the digest in the new receipt |
| B5 | `test_formal.py` | two temporary roots, equal sources, different binary bytes, a receipt for each | equal keys. The key changes when one of pin, a source digest, mode, recipe or the compiler version changes, and when the binary does not match its receipt. A Lean file with `IO.FS.readFile` gives different keys in the two roots. One without gives equal keys |
| B6 | `test_run_checks.py` | fake user home with a memo directory | `NOKO_RAVEN_CACHE` is the real cache path, an existing value is kept, the memo is a copy and not a link, `.new.x` is skipped, a vanished file leaves no partial copy and no error |
| B6b | `bootstrap.py` | `mise env --json` with a private HOME and `NOKO_RAVEN_CACHE` set, then with an explicit `RAVEN_LEAN_AUDIT_DIR` | all three directories below the real cache, then the explicit one |
| B7 | `bootstrap.py` | four tiny programs, four `bin/raven builds odin build` at once, `RAVEN_PROGRAM_STORE_MB=1`, private HOME, two rounds | every exit 0, every program prints its own number, no output contains `program store`, and at most one finished memo record on macOS |
| B8 | `bootstrap.py` | a git project with one Lean proof and a linked worktree, `raven verify` in both | first `1 ran, 0 reused`, second `0 ran, 1 reused`, and `--list` in the second contains `(passed in` with the first path |

B8 runs the real sharing path. Its expectation was seen in a scratch worktree.

### Mutation controls

Each control changes one line in a copy below `$TMPDIR`, requires that the old text occurs exactly
once, and passes only if the named test fails on the copy. They take seconds and always run.

| Id | Fault | Must be caught by |
| --- | --- | --- |
| M1 | `placement()` raises `occupied ...` again | B1 |
| M2 | `raven_identity` returns `digest(binary)` | B5, equal keys |
| M3 | the comparison of `receipt["executable"]` is dropped | B5, foreign binary |
| M4 | `sees_place` returns `False` | B5, `IO.FS.readFile` |
| M5 | `NOKO_RAVEN_CACHE` is not set | B6 |

### The mise task

Replace the task with exactly this. Its name, dependencies and place in `[tasks.test] depends` stay.

```toml
[tasks."verify:native-raven-bootstrap"]
description = "Check pinned native Raven bootstrap, output placement, shared evidence and tool dispatch"
depends = ["verify:native-raven-paths", "build:cli", "noko:raven-bootstrap", "verify:safety"]
run = [
  "python -B -m unittest discover -v -s scripts/migration -p test_formal.py",
  "python -B tests/native_raven/bootstrap.py",
  "python -B tests/build_paths.py",
  "python -B tests/negative.py",
]
```

`test_run_checks.py` already runs in `verify:native-raven-paths`.

### Precondition of the gate

Five modules of `verify:native-raven-paths` read `.riela/workflows`. Commit `0e1bb7ab` removed that
folder from git and it is ignored, so a fresh checkout fails this task at the base commit too. If it is missing:

```sh
git archive 0e1bb7ab^ .riela/workflows | tar -x
```

Do not commit it. An existing folder stays as it is.

## Implementation instructions

1. **Pin.** Run `git -C vendor/raven checkout e0851f18809aa5d31da3bed1ff44919a016f90e5`, then
   `git add vendor/raven`. The setup compares the index entry. Do not commit. `vendor/raven` must stay clean. Do this in the
   workspace, not only in fixtures: every task that depends on `build:raven` refuses the old entry.
2. **Constants.** Set the new pin in the four places of D4 and `PREVIOUS_PIN` to the old pin.
3. **Sources.** In `mise.toml`, task `build:raven`, insert after `"vendor/raven/formal/*.odin",` in this order:
   ```toml
     "vendor/raven/formal/veil_fixture.json",
     "vendor/raven/formal/veil_testdata/*.json",
     "vendor/raven/reuse/*.odin",
     "vendor/raven/reuse/rule/*.odin",
   ```
4. **D1.** In `scripts/raven-setup.py` replace the body of the last `elif os.path.lexists(dest):` in `placement()`:
   ```python
            # Raven writes here without a link. The name holds the hash of this checkout.
            before[dest] = dest.stat()
   ```
   In `deps.py:40-41` do the same with `before[destination] = destination.stat()`. If a test of the
   adapter expects the old refusal for a plain directory, change it to expect adoption, and keep its
   symlink and file cases.
5. **D2.** In `scripts/migration/formal.py` add before `fingerprint`, and use
   `tools = {"raven": raven_identity(raven)}`:
   ```python
   def raven_identity(binary):
       """The sources of the pinned build, or the bytes of any other binary.

       The compiler writes the checkout path into the binary, so equal sources
       give other bytes in each checkout."""
       found = digest(binary)
       try:
           receipt = json.loads((ROOT / "bin/.raven-bootstrap.json").read_text())
           if receipt["executable"] != found:
               return found
           built = {name: receipt[name] for name in ("pin", "sources", "mode", "recipe")}
           built["odin"] = receipt["odin"][1:]
       except (OSError, ValueError, KeyError, TypeError):
           return found
       return "sources:" + hashlib.sha256(json.dumps(built, sort_keys=True).encode()).hexdigest()
   ```
   The first item of `receipt["odin"]` is the compiler's path and is left out. The last one, the
   version text, also starts with that path. It is equal for all checkouts that use one installation.
6. **Place of a proof.** Add `sees_place(text)`: a regular expression over whole words. Matching too
   much only costs reuse. Use `IO EIO BaseIO System FS include_str initialize builtin_initialize
   load_dynlib extern run_cmd run_elab run_meta run_tac by_elab elab elab_rules macro macro_rules syntax
   declare_syntax_cat simproc dsimproc native_decide implemented_by unsafe`, every `#word` except
   `#print` and `#check`, and `import` (also `import all` and `public import`) of `Lean` or `Lake`.
   In `fingerprint`, after `sources(spec, files)`, set `record["place"] = str(ROOT)` if any `.lean`
   file in `files` matches. Resolve each label with `ROOT / label`. Do this before the key is computed.
7. **Binary without a link.** In `selected_raven()` keep everything up to the `RAVEN_OUTPUT_DIR`
   branch. Replace the last line: if `bin/raven` is missing, raise
   `ValueError("bin/raven is missing, run: mise run noko:raven-bootstrap")`. Otherwise run
   `bin/raven home --project ROOT` and return `Path(output) / "raven", vendor`. The existing test
   `test_preview_expires_and_rejects_a_replaced_binary` reaches this line, so it needs `bin/raven`.
   Patch the query there so that the test stays offline.
8. **D3.** Add to `[env]` in `mise.toml`:
   ```toml
   RAVEN_LEAN_AUDIT_DIR = "{{ get_env(name='RAVEN_LEAN_AUDIT_DIR', default=get_env(name='NOKO_RAVEN_CACHE', default=env.HOME ~ '/.cache/raven') ~ '/lean-audit') }}"
   RAVEN_VERIFY_SLOT_DIR = "{{ get_env(name='RAVEN_VERIFY_SLOT_DIR', default=get_env(name='NOKO_RAVEN_CACHE', default=env.HOME ~ '/.cache/raven') ~ '/verify-slots') }}"
   RAVEN_COMPILE_SLOT_DIR = "{{ get_env(name='RAVEN_COMPILE_SLOT_DIR', default=get_env(name='NOKO_RAVEN_CACHE', default=env.HOME ~ '/.cache/raven') ~ '/compile-slots') }}"
   ```
   In `private_environment`, right after `user_home = Path.home()` and so before the early return, add
   `env.setdefault("NOKO_RAVEN_CACHE", str(user_home / ".cache/raven"))` and the copy of
   `Path(env["NOKO_RAVEN_CACHE"]) / "apple"` to `home / ".cache/raven/apple"` under the rules in "Ownership and failure paths".
   Reading through the variable lets a nested run find the memo too.
9. **`bootstrap.py`, inputs.** In `assert_pinned` list `formal/veil_fixture.json
   formal/veil_testdata/*.json formal/*.odin reuse/*.odin` with `git ls-files`, in this order (the scan for
   stale fault controls reads `"--", "X.odin", "text"` as a control; the set of files is the same), and take the receipt entries that
   start with `formal/` or `reuse/`. In git `reuse/*.odin` also matches `reuse/rule/`.
10. **`bootstrap.py`, `test_project_verify`.** After the count line expect, for Good.lean before its pass:
    ```text
    would run    proof Good.lean: no stored pass for these inputs
    raven verify: 1 would run, 0 would be reused
    ```
    and after the pass:
    ```text
    would reuse  proof Good.lean
    raven verify: 0 would run, 1 would be reused
    ```
    This also applies to the listings with `Lost.lean` and with a selected file. The real run must
    contain `raven verify: 1 ran, 0 reused`.
11. **`bootstrap.py`, `test_project_verify_explicit_receipt_replay`.** Between the count line and the
    simulation note the list gains, in plan order, one `would run` line for the build and one for
    the model (`no stored pass for these inputs`), then for each of the two replays a line that starts
    `would run    replay ` and contains `cannot be reused: tests/web_editor/receipt_replay/main.odin uses core:os`,
    a help line and a JSON line, then `raven verify: 4 would run, 0 would be reused`. Parse each JSON
    line and compare it with `{"version": 1, "replays": {replay: {"models": [model], "inputs": []}}}`.
    At the end of the real run, find the summary, the ran/reused line and the note by content.
12. **`dependency.py`.** `native_commands` yields the commands of every task in
    `test:native-helpers.depends` in order, then its own. `run` may be a string or a list. For
    `odin test` remove `-o:` options, append `check_modes.tool()`, and append
    `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` only if it is absent. Set `ODIN_CHECK_CONTROLS=1` in
    `stage()`'s environment: this keeps the 18 source faults that `--mutants` ran before. For the
    FIFO test write the changed body plus `fifo_test.odin` back into `cli/build_paths_test.odin`. Do not delete it and do not create another file.
    Build that program first and run it with the 90 s limit it had: a FIFO that blocks must fail soon.
13. **Tests.** Add B1 to B8 and M1 to M5. Put M1 in `bootstrap.py`, M2 to M4 in `test_formal.py` and M5
    in `test_run_checks.py`. Load a changed copy with `importlib` under another name and set its `ROOT`.
    In receipts use a neutral other value for the
    mode, such as `another mode`: `verify:check-modes` refuses a literal optimized flag in a check.
    Trust the scratch project through `MISE_TRUSTED_CONFIG_PATHS`, never the user's mise state.
14. **Task.** Replace `verify:native-raven-bootstrap` with the block above.
15. **AGENTS.md.** Apply "AGENTS.md text" below. Leave both role tables exactly as they are: `test_proof_role_docs.py` reads them.
16. **README.md**, "Build output": say that Raven writes directly to its directory, that
    `mise run build:cli` adds the two links because Noko's checks still use them, and that an old
    checkout needs `mise run noko:raven-bootstrap`. Keep the migration paragraph.
17. **`docs/migration/raven-owner-plan.md`.** Follow "Contents of the owner plan" below.
18. **Check.** After each edit run the prebuild type check you were given. Then run, two heavy jobs at most:
    `mise run verify:packages`, `verify:check-modes`, `verify:native-raven-paths`,
    `verify:native-raven-bootstrap`, `verify:native-raven-dependency`. Do not run `mise run test`.
19. **Report.** In the commit message replace the draft's `Checked:` line with what really ran. The
    draft names a whole test, which the operator has yet to run. Use no machine path and no user name.

### AGENTS.md text

- Line 6: `Keep generated traces and binaries under .raven.` becomes
  `Keep generated traces and binaries in the directory that bin/raven home prints.` Change the
  sentence at the end of the paragraph about TMPDIR in "Temporary files" in the same way.
- `Noko's Raven update belongs to its separate worktree. Do not change vendor/raven here.` becomes
  `Change vendor/raven only in a slice that names it.`
- After the sentence on reusing a pass add: `Passes are shared between checkouts with equal Raven
  sources, unless a proof can read its surroundings.`
- Insert before `## Temporary files`:

```markdown
## Time budget

A slow check is a defect of the check. On an otherwise idle machine the complete
test takes at most 30 minutes, at most 10 when nothing changed, and one task at
most 5. When a check exceeds this, measure what its time is spent on and remove
work before running more of it in parallel. State the cause in the report.
Noko does not meet this yet. `docs/migration/raven-owner-plan.md` has the order of repair.

- After a failure repeat only the checks that failed or whose inputs changed. A
  script or agent workflow that retries follows the same rule.
- Run new models and proofs through one `raven verify`, never one after another
  in a list of commands. The owner plan lists the direct calls that remain.
- Compile a package once for each set of compile-time flags and select its tests
  at run time.
- Injected faults prove that a check can fail. Run them when that check changed,
  on request, and before a release. Before the whole test, look for fault
  controls whose text the change removed: this takes seconds.
- Run one whole test of the repository at a time on a machine. An agent never
  starts one to prove its own change, and it leaves no process behind.
- Run the complete test of a joined branch before the next branch is joined. A
  running test is not clean because its log shows no failure yet.
- Take the number and names of tests from the source, never from a fixed count.
- The commit message of a repair has lines `Problem:`, `Cause:`, `Fix:` and
  `Checked:`, with numbers before and after and with what was not checked.
```

### Contents of the owner plan

Changes nothing, only plans. Count again with a script when writing it and state the pattern used,
because the counts depend on it. Counts found for this design:

| Kind | Count |
| --- | --- |
| Script files that start a formal tool | 282, of which 260 contain control or tamper words |
| of these: `lean prove` / type check / simulate or replay / coverage / model checker | 170 / 180 / 235 / 47 / 7 (a file can count twice) |
| mise tasks that start one directly | 102 |
| `mise.toml`: `lean prove` / `quint check` / `quint test` or `simulate` / `quint verify` | 83 / 90 / 80 / 1 |
| Files with `odin build` or `odin test` | 358 |
| the same in `mise.toml` | 516 calls, 207 distinct, 57 of them more than once |
| `odin test` in `mise.toml` | 198 lines in 119 tasks |

The brief's 255 and 303 came from other patterns. The plan names every file, one row each, with its
tasks, tools, group (tamper, control, coverage, release, or repeated work) and cost. A row whose
group comes from words alone is marked "not read". The `odin` calls are grouped by package and flags.
The largest groups are `odin build odin/cmd/noko` (130 calls) and `odin test odin/cmd/noko` (30).

Costs: about 1.9 s CPU per proof with a shared audit, 6.6 s without, 1.2 s CPU per type check.
Mark costs that are estimated from these. Task times from earlier logs, taken under load, above 300 s:
`test:runstore` 814, `verify:prompt-receipt` 787, `verify:workflow-http` 747,
`verify:catalog-durable` 580, `test:runhost` 436, `verify:progress-cuts` 402, `test:catalog` 394,
`verify:serve-selection` 383, `verify:search-operator` 364, `test:design-gate` 363,
`verify:run-reconcile` 342, `test:agentusage` 323, `verify:workboard` 304.

`raven verify --list` finds 899 parts in Noko, skips 2 and cannot resolve 102. Noko has no
`raven.json`, and `test_noko_project_inventory_refuses_unresolved_sources` asserts that.

Order of repair:

1. Resolve the 102 files with a `raven.json`. Nothing else can move before this.
2. Move plain repeated proofs and type checks to one `raven verify`. Keep their negative controls.
3. Share the test programs of `odin/cmd/noko`, then the other calls that occur more than once.
4. Move tamper and control runs once Raven has commands for them.
5. Move coverage and release runs, then the readers of `.raven/`.

Missing in Raven, to be listed there: reuse for single `lean prove` and `quint` commands; commands for
tamper and control runs; reuse of builds with `-vet-packages` (tried: compiled twice in a row, and
reused without the flag); a variable for the SDK memo directory.

## Private copies

| Copy | Decision and reason |
| --- | --- |
| Binary digest in the key of `formal.py` | replaced by the source identity, as in Raven |
| Rest of `formal.py` | stays: Raven does not reuse single commands, and has no 180 s limit with a remembered "no verdict", single retry or log check |
| Slots and heavy lock in `run_checks.py` | stay: they count all Noko checks, not only Raven's |
| Receipt in `raven-setup.py` | stays: Raven cannot cache the build of itself |
| Worker stamp check in `raven-setup.py` | stays: it refuses a foreign worker where Raven would replace it |
| `.raven/raven`, a second copy of the binary | stays: 293 files use it, and `NOKO_RAVEN_DIR` replaces it |
| `scripts/noko_artifact.py` | stays: shares the product build, whose `-vet-packages` flag Raven does not reuse |
| `local_quint.py` | stays: runs Apalache for five test files |
| `scripts/noko_simulation.py` | stays: `--after-simulate` may replace it later |
| `tests/build_paths.py`, `tests/native_raven/dependency.py` | stay: they repeat Raven's tests against Noko's build, and no tracked test is deleted here |
| `tests/parallel/pool.py`, prebuild in `tests/cli_verification/matrix.py`, `tests/window_verification` | stay: they plan Noko's own test programs |
| Preparation of SQLite and TLS archives | stays: these are C libraries, not Odin programs |
| Preview setting in `formal.py` | stays: it expires by itself with the new pin |

## Design probes

With the new pin, in scratch clones:

- Setup `prepare` and `verifier`, `tests/build_paths.py`, `tests/negative.py`, `verify_check_modes.py`: pass.
- `bootstrap.py`: 15 tests in 381 s, 6 failed. Four came from `assert_pinned` and pass after step 9.
  Two are the `--list` changes of steps 10 and 11, which are not yet written.
- `test_run_checks`, `test_proof_real`, `test_formal`, `test_proof_session`,
  `test_proof_linear_runtime`, `test_parallel`: pass once `.riela/workflows` is present.
- `test_proof_riela_recovery` and `test_features` did not finish within 110 s and 150 s. Their result is **unknown**.
- `dependency.py`: every pinned command passed and 18 of 18 source faults were rejected, in 15:48 min
  on a loaded machine. Its FIFO step failed, and passes alone as in step 12. The whole script was not run again.
- B3 to B7, the controls, step 6 and step 7 were not run as written here.

## Implementation verification

The one-command upgrade, package boundaries, compile-mode scan and all 168
native-path tests passed at the new pin. Bootstrap passed its 21 fixtures,
10 formal evidence tests, nine build-path tests and negative replay checks
on retry with the successful prerequisites reused. The linked worktree
ran zero proofs and reused one. The parallel storage fixture ran eight
programs and verified the macOS SDK memo. All five mutation controls passed.

The independent dependency task passed 75 CLI tests, 868 golden cases,
4,540 live comparisons, 18 source fault controls, 21 build-path tests,
the build-run edge check and 41 formal tests. The cross-volume FIFO
binary ran one selected test in 8.472 ms with a 90-second deadline. The
dependency task took 519 seconds, dominated by the live helper corpus
and the source fault compiles. Native paths took 312 seconds and the
bootstrap retry took 305 seconds under load. The operator owns the final
integration suite.

## Left open

- `tests/noko_simulation.py` fails one of five tests (`test_failed_simulation_is_not_replayed`, 2 instead
  of 37). It fails at the base too, no task runs it, and the cause is not known.
- `verify:native-raven-dependency` took over 15 minutes, beyond the 5 minute budget. Dropping its
  source faults from the complete test is the owner's choice.
- Raven is compiled with `-o:none`, as the check mode rule demands. One reused proof then costs 4.4 s CPU
  instead of 0.9 s with `-o:size`, whose build costs 33 s CPU instead of 9 s. An exemption needs the owner.
- `.riela/workflows` is needed by a required task but is not in git.
- Moving the readers of `.raven/`, and everything in the owner plan.
- The final integration suite. The operator runs it once.

Gekko gaps: none.
