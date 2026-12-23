# CLI package, plugin acquisition and loop operations integration

Integration design revision for the `nkjoined58` join on base `87cbcbecb68fb2b2d8bfdde80cfe48f0178a1534`, combining `nkjoined52`, `nkloop48`, `nkevents48`, `nkmesh48`, `nklocalpkg48`, `nkplugins48`, and `nkpublish48`. Implementation and test reconciliation wait for explicit approval from an independent Neon design review.

## Anchors and scope

* Conflict handoff index and source patches: `ODIN-HANDOFF-conflicts-index.md` and `ODIN-HANDOFF-conflicts-1.md`.
* Merged CLI dispatch and package boundaries: `odin/cmd/noko/main.odin`, `odin/cmd/noko/package_store_darwin.odin`, `odin/pkgcli/parse.odin`, `odin/pkgcli/run_darwin.odin`, `odin/pkgcli/publish_cmd_darwin.odin`, and `odin/pkgpublish/publish.odin`.
* Migration contracts and rules: `AGENTS.md`, `docs/migration/noko-legacy-loop-ops.md`, `docs/migration/noko-legacy-plugin-exec-acquire.md`, `docs/migration/noko-legacy-package-store-sync.md`, `docs/migration/noko-legacy-package-publish.md`, and `docs/migration/noko-package-lifecycle.md`.

After independent Neon design approval, implementation and test nodes reconcile **only** the three allowed test files as necessary:

1. `odin/pkgcli/pkgcli_darwin_test.odin` (added to scope for the `publish` unit-test failure in `verify:package-lifecycle`)
2. `odin/cmd/noko/main_test.odin` (keep existing reconciled merge edits intact)
3. `tests/package_lifecycle/cli.py` (keep existing reconciled merge edits intact; adjust only if concrete integrated behavior requires it)

Leave `odin/cmd/noko/main.odin`, `odin/pkgcli/*.odin` production files, `tests/package_lifecycle/gate.sh`, `tests/local_package_contracts/gate.sh`, and every other merged file untouched. Do not make product edits, broad formatting changes, worktree changes, git staging or commits, user-data accesses, or remote calls.

## Automatically merged CLI routes in `odin/cmd/noko/main.odin`

The three feature overlaps in `odin/cmd/noko/main.odin` (`ODIN-HANDOFF-conflicts-1.md` lines 651–728, on top of `nkjoined52` lines 1–650) merged cleanly without duplicate dispatch or shadowing defects:

1. **Plugin acquisition, execution and node install (`nkplugins48`, lines 62–65 and 280–309):**
   * `plugin_exec_word` matches exactly `"download"`, `"action"`, and `"exec"`.
   * Under `when ODIN_OS == .Darwin`, `node install` routes to `node_install_main(args[3:])` (after `node list|search` and `node run`) and `plugin download|action|exec` routes to `plugin_exec_main(args[2:])`.
   * Immediately after, `plugin config-dir|config` routes to `plugincli.process_main(args[2:])`, and `pluginlocal.handles(args[2])` routes the registry lifecycle verbs (`list`, `enable`, `disable`, `log`, `install`, `link`, `unlink`, `uninstall`, `update`, `trust`, `search`) to `pluginlocal.process_main(args[2:])`. The three `plugin` verb sets are pairwise disjoint.
2. **Package store lifecycle and local package CLI (`nklocalpkg48` + `nkpublish48` + `nkjoined52`, lines 322–341):**
   * `package_store_claims` (`odin/cmd/noko/package_store_darwin.odin`) claims the eight store verbs (`install`, `ci`, `update`, `remove`, `checkout`, `sync`, `run`, `temp-run`) and branches to `package_store_main` immediately before `pkgcli.claims` for both `noko package <verb>` (`args[2:]`) and `noko workflow package <verb>` (`args[3:]`), with `flowrun.native_ignore_sigpipe()`.
   * `pkgcli.claims` (`odin/pkgcli/parse.odin`) claims the eight implemented `pkgcli` verbs (`init`, `validate`, `list`, `status`, `pack`, `search`, `registry`, `publish`) plus the eight defensive `pkgcli.unavailable` store verbs, routing both aliases with the same verb tail to `pkgcli.process_main` with `flowrun.native_ignore_sigpipe()`.
   * All four package branches precede the general `workflow` branches (lines 471–600) and the `aicli` fallback (line 674).
3. **Loop operations (`nkloop48`, lines 402–413):**
   * `loopcli.routed(args[2:])` owns the six read verbs (`status`, `evidence`, `gates`, `list`, `history`, `stats`) and standalone family help (`-h`, `--help`).
   * `loopbaselinecli.process_main` owns `baseline`, `findings`, and `regress`.
   * `loop_ops_main` owns `diff`, `promote`, `recover`, and `start`.
   * The three `loop` verb sets are pairwise disjoint, and `loop_ops_main` relies on `loopcli.routed` not claiming its four words.

## Exact `pkgcli.run` vs public dispatch matrix for every package verb

Every package verb is accounted for with zero duplicate dispatch and zero missing coverage:

| Verb group | Verbs | Public CLI dispatch (`noko package` & `noko workflow package`) | Direct `pkgcli.claims` / `pkgcli.unavailable` / `pkgcli.run` |
| --- | --- | --- | --- |
| Local package verbs (7 original) | `init`, `validate`, `list`, `status`, `pack`, `search`, `registry` (`add\|list\|remove\|index`) | `package_store_claims` is `false`; dispatches once to `pkgcli.process_main`. | `claims == true`, `unavailable == false`; parses concrete `Verb` and executes in `pkgcli.run`. |
| Admitted publication verb (1) | `publish` | `package_store_claims` is `false`; dispatches once to `pkgcli.process_main`. | `claims == true`, `unavailable == false`; parses `Verb.Publish` and executes `run_publish` in `pkgcli.run`. Without `--dry-run`/`--yes`, refuses before any I/O with exit `1`, empty stdout, stderr `"package: publication requires --dry-run, --yes or --force\n"`. |
| Package store verbs (8, including `sync`) | `checkout`, `install`, `update`, `remove`, `ci`, `sync`, `run`, `temp-run` | `package_store_claims` is `true`; dispatches once to `package_store_main` **before** `pkgcli.claims` on both aliases. For `sync`, `package_store_main` refuses `--scope global` (exit `1`, `"package: scope must be user, project, or all\n"`), refuses positional operands (exit `2`, `"package: unexpected package argument\n"`), and succeeds with zero stores (exit `0`, `"no package stores found to sync\n"`). | Intentionally kept in `pkgcli.unavailable` because `tests/local_package_contracts/gate.sh` forbids `odin/pkgcli` from importing `odin/cmd`, `odin/runhost`, `odin/runstore`, `odin/flowrun`, or `vendor/hako`. `claims == true`, `unavailable == true`; `pkgcli.run({verb, "x"}, "/", "")` refuses all 8 (including `sync`) before any I/O with exit `1`, empty stdout, stderr `"package: unsupported package operation: <verb>\n"`. |
| Unclaimed verbs | e.g. `frobnicate` | Neither `package_store_claims` nor `pkgcli.claims` matches. | `claims == false`, `unavailable == false`; `pkgcli.run` exits `2` with `"package: unknown package command\n"`. |

## Failure to reconcile: `odin/pkgcli/pkgcli_darwin_test.odin`

### Root cause

The merged 2531 paths passed 34 preflights, 448 `odin/cmd/noko` CLI tests, and 7 `odin/runhost` session tests. One of 7 tests in `odin/pkgcli` failed during `verify:package-lifecycle`:

* `odin/pkgcli/pkgcli_darwin_test.odin:17` (`unavailable_verbs_are_claimed_and_refused`) still included `"publish"` in its unavailable-verbs loop, expecting `strings.has_prefix(o.err, "package: unsupported package operation: ")`.
* `nkpublish48` moved `"publish"` out of `pkgcli.unavailable` into `Verb.Publish` (`odin/pkgcli/parse.odin:62-75`), so `run({"publish", "x"}, ...)` now enters `run_publish` (`odin/pkgcli/publish_cmd_darwin.odin:100-112`) and refuses missing consent via `pkgpublish.decide_commit` (`.Unconfirmed`) with `"package: publication requires --dry-run, --yes or --force\n"`.
* Both `tests/package_lifecycle/gate.sh:31-35` and `tests/local_package_contracts/gate.sh:54-58` run `odin test odin/pkgcli -vet -vet-packages:pkgview,pkgcli,pkgarchive,pkgindex,pkgregistry -o:none|-o:speed -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1` and strictly assert `Finished 7 tests`.

### Behavior and regression obligations

Reconcile `odin/pkgcli/pkgcli_darwin_test.odin` without adding or removing any `@(test)` procedure (preserving the exact count of 7 tests and all 7 existing test names) and without weakening or dropping `"publish"` coverage:

1. **Retain every still-unavailable `pkgcli` verb and assertion verbatim** in `unavailable_verbs_are_claimed_and_refused`:
   * Keep the loop over all eight verbs still in `pkgcli.unavailable`: `"checkout"`, `"install"`, `"update"`, `"remove"`, `"ci"`, `"sync"`, `"run"`, `"temp-run"`.
   * For each verb, retain `testing.expect(t, claims(verb), verb)`, `o := run({verb, "x"}, "/", "")`, `testing.expect_value(t, o.code, 1)`, `testing.expect_value(t, o.out, "")`, and `testing.expect(t, strings.has_prefix(o.err, "package: unsupported package operation: "), o.err)`.
   * Retain `testing.expect(t, !claims("frobnicate"))`.
2. **Strengthen `"publish"` coverage inside `unavailable_verbs_are_claimed_and_refused` instead of merely removing it:**
   * Assert `testing.expect(t, claims("publish"))` and `testing.expect(t, !unavailable("publish"))`.
   * Create an isolated private temporary directory fixture under `TMPDIR` (fallback `DEFAULT_TEMPORARY`, resolved via `real_path` and created with `posix.mkdtemp` using a `pkgcli-publish-test.XXXXXXXX` template, matching `validate_archive` in `odin/pkgcli/archive_darwin.odin:127-140`), and clean up only that fixture on exit via `defer` (`clear_stage`, `close_fd`, `posix.rmdir`).
   * Run `pkgcli.run` against that isolated fixture (`cwd = fixture`, `home = ""`, no external service, no git/network/user-data access) and assert exact exit code, empty stdout, and exact stderr for:
     * missing consent: `run({"publish", "x"}, fixture, "")` -> `code == 1`, `out == ""`, `err == "package: publication requires --dry-run, --yes or --force\n"`;
     * deferred live PR (no external service): `run({"publish", "x", "--create-pr", "--yes"}, fixture, "")` -> `code == 1`, `out == ""`, `err == "package: live pull request creation is deferred\n"`;
     * `--pr-base` without `--create-pr`: `run({"publish", "x", "--pr-base", "main"}, fixture, "")` -> `code == 1`, `out == ""`, `err == "package: --pr-base requires --create-pr\n"`;
     * missing operand: `run({"publish"}, fixture, "")` -> `code == 1`, `out == ""`, `err == "package: expected one package argument\n"`;
     * unknown option before any I/O: `run({"publish", "x", "--bogus"}, fixture, "")` -> `code == 2`, `out == ""`, `err == "package: unknown option --bogus\n"`.
   * Inspect the isolated fixture directory with `list_dir(fixture_fd)` after all `publish` refusals and assert `ok && len(entries) == 0`, proving zero files or directories were written.
3. **Preserve all other 6 `@(test)` procedures verbatim:**
   * Keep `decomposed_spellings_collide_after_nfc`, `strict_json_refuses_duplicates_and_noise`, `loop_advice_keeps_the_declared_order`, `arguments_are_refused_before_any_read`, `index_rows_keep_typed_order_and_sort_embedded_values`, and `the_boundary_owns_its_result` untouched.
   * Keep `context.allocator = context.temp_allocator` in `unavailable_verbs_are_claimed_and_refused` and clean `-vet` imports (`"core:sys/posix"` only if needed) so both `-o:none` and `-o:speed` pass with `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1`.

## Collision 1 (already reconciled): `odin/cmd/noko/main_test.odin`

Neither `HEAD` nor `nkjoined52` contained `odin/cmd/noko/main_test.odin`; `nkloop48` (`ODIN-HANDOFF-conflicts-1.md` lines 729–749) and `nkplugins48` (lines 750–770) created it independently.

Preserve the already-reconciled file containing **both** `@(test)` procedures verbatim in `package main` with only `"core:testing"` and `loopcli "../../loopcli"`:

1. `loop_ops_words_stay_outside_loop_reads :: proc(t: ^testing.T)` (`nkloop48`): asserts `!loopcli.routed({word})` for `"diff"`, `"promote"`, `"recover"`, and `"start"`.
2. `plugin_exec_words_route_only_acquisition_verbs :: proc(t: ^testing.T)` (`nkplugins48`): asserts `plugin_exec_word(word)` for `"download"`, `"action"`, `"exec"` and `!plugin_exec_word(word)` for `"config"`, `"config-dir"`, `"list"`, `"install"`, `"trust"`, `"search"`.

Do not rename either test, weaken any assertion, or add extra tests or allocations.

## Collision 2 (already reconciled): `tests/package_lifecycle/cli.py`

`nkjoined52` (`ODIN-HANDOFF-conflicts-1.md` lines 771–952), `nklocalpkg48` (lines 953–1021), and `nkpublish48` (lines 1022–1087) overlapped in `UNAVAILABLE`, `STORE_REFUSALS`/`store_verbs`, `publication`/`compact_record`, and `main()`.

Preserve the already-reconciled file with zero conflict markers, valid Python AST, and all strict assertions across both `ROUTES = (("package",), ("workflow", "package"))`:

1. **`UNAVAILABLE = ()` and `unavailable(cli, work)`:** All nine formerly-unavailable verbs are live in public dispatch (`package_store_main` for the eight store verbs, `pkgcli.process_main` for `publish`). Keep `unavailable(cli, work)` and the `"verbs"` directory intact without inventing fake unsupported verbs.
2. **Package store verbs (`STORE_REFUSALS` and `store_verbs` from `nklocalpkg48`):**
   * Preserve all ten `STORE_REFUSALS` tuples verbatim (covering `install`, `ci`, `update`, `remove`, `checkout`, `run`, `temp-run`, and `sync --scope global`), the `sync` zero-store success (`exit 0`, `"no package stores found to sync\n"`), and `inventory(work) == before`.
   * Preserve the per-route `install source` -> `list` -> `remove sample` -> `list` round-trip across both aliases, isolated on `contracts.Runner(binary, root / "store-home")` and `root / "store"`.
3. **Package publication (`publication` and `compact_record` from `nkpublish48`):**
   * Preserve `compact_record(digest)` and `publication(cli, work)` verbatim across both aliases into `root / "publication"`: missing-consent refusal (`exit 1`, `"package: publication requires --dry-run, --yes or --force\n"`), `--create-pr --yes` refusal (`exit 1`, `"package: live pull request creation is deferred\n"`), `--dry-run` compact JSON record + `inventory(work) == before`, `--yes` live local publication + manifest/record checks, and duplicate `--yes` refusal (`exit 1`, `"package: package already exists in the registry\n"`) + `inventory(registry) == stored`.
4. **Existing lifecycle coverage (`nkjoined52`):**
   * Preserve `routed`, `rows`, `removal`, `refused_config`, `legacy`, and `archives` verbatim across both aliases, including `0o600` config privacy, legacy `.riela/workflow-packages/registries.json` immutability, symlink/truncated/damaged archive refusals, and `stages.glob("noko-validate.*") == []`.
5. **CLI invocation and workspace isolation (`main`):**
   * Preserve `python -B cli.py DEBUG_NOKO SPEED_NOKO` with `RAVEN_RUN_DIR`, `tempfile.mkdtemp(prefix="pkg-lifecycle.", dir=run_dir)` with `shutil.rmtree(root)` in `finally`, all eight subdirectories `("home", "verbs", "store", "store-home", "publication", "removal", "refused", "archives")`, and invocation against both debug and speed binaries.

## Verification ownership

The verifier step owns all expensive checks:

* Frozen source-receipt, manifest, inventory, conflict-marker, Python AST, and Odin test-ID verification for `nkjoined58` with allowlist `["odin/pkgcli/pkgcli_darwin_test.odin"]` alongside the conflict files and extra design file `docs/migration/noko-cli-package-and-loop-integration.md`.
* Preflight `git diff --check`, operator/dispatch invariants, `mise.toml` task closure, and Odin/Quint/Lean checks for `loopops`, `eventsserve`, `meshcli`/`meshserve`, `pkgstore`, `pluginexec`, and `pkgpublish`.
* Counted unfiltered `odin/cmd/noko` tests via `tests/catalog_admission/counted.sh`.
* `odin/runhost` session report tests.
* `mise run --jobs 1 verify:package-lifecycle` (including both debug and speed `odin test odin/pkgcli` runs asserting `Finished 7 tests`, `odin test odin/pkgregistry`, and `tests/package_lifecycle/cli.py`).

Independent Neon review verifies the revised design and, after implementation, verifies the reconciled `odin/pkgcli/pkgcli_darwin_test.odin`, `odin/cmd/noko/main_test.odin`, and `tests/package_lifecycle/cli.py` against `ODIN-HANDOFF-conflicts-1.md` and actual CLI behavior.
