# Pin Raven and track the files it embeds

Noko base `e2f06663b988ff11d4ab54cf0ab22a1e1cfb8655`. The change is confined to the `vendor/raven` gitlink, `mise.toml`, `tests/build_paths.py` and this design. No review findings or parallel evidence were present.

## Diagnosis

1. The mode 160000 entry for `vendor/raven` selects `32b596f656173dc72175adc26c713a25de70b11a`. At that revision `cli/main.odin:353–399` has no init dispatch and falls through to usage. The existing executable rejected even the read-only check. This is a Noko dependency gap. The requested descendant `15dfed5a8bc4a1f932357a1de2b3c5ca445a7133` adds dispatch at `cli/main.odin:390–391`. Its `cli/init.odin:89–132,222–247` accepts intact legacy links and returns from check mode before preparation or publication. A prepared Noko checkout must report current with status 0 and unchanged links and files. Usage status 2 fails this contract.
2. Noko's incremental build declaration at `mise.toml:111–119` covers five source patterns. That was sufficient for the old CLI. Updating only the pin leaves ten patterns missing relative to target `mise.toml:154–158`. The new program compiles support and embeds import and tool files at compile time (`support/files.odin:73–110`). A change solely to e.g. `lean-odin/runtime.c` can leave mise satisfied with an executable containing obsolete bytes. The defect is in Noko's build inputs. The existing link test at `tests/build_paths.py:28–41` correctly checks location and ownership but cannot detect this omission. Preserve it.

### Complete baseline log

Evidence path `docs/migration/update-raven-init.md`, this section. Foreground `mise exec -- python -B -` probe on the base, private HOME and temp directory for the pre-existing ignored binary. No rebuild or assumption about that binary's provenance. The probe printed the child status, stdout and stderr, then the sorted difference of target and local source sets below. Final probe exit **1** if either the child failed or the difference was nonempty. No suite result is implied.

```text
existing bin/raven init --check
2

raven verify | quint --help | lean --help | ir --help
raven install [DIR]     copy this binary to DIR/raven (default bin) and link the aliases there
raven self-link [DIR]   create raven-ir, raven-lean, raven-quint next to the binary (or in DIR)
raven home              print the active output directory (follows the .raven link)
raven builds path       print the configured destination, which can differ from home
raven builds prepare    set up the output directory for this checkout
raven builds migrate    move existing output to the destination (stop writers first)
raven builds run -- PROGRAM [ARG...]   run one program with a private RAVEN_RUN_DIR
raven builds --help     explain the builds actions and run lifecycle
raven skill [prompt]    print the embedded raven-builds SKILL.md for agents
raven version

missing
10
vendor/raven/ir/*.odin
vendor/raven/ir/cmd/*.odin
vendor/raven/ir/kernel/*.odin
vendor/raven/lean-odin/*.py
vendor/raven/lean-odin/Audit.lean
vendor/raven/lean-odin/runtime.c
vendor/raven/quint-odin/*.odin
vendor/raven/quint-odin/*.py
vendor/raven/support/*.odin
vendor/raven/tests/parity_native/spec/*.odin
```

## Change and regression contract

Require a clean submodule and the already fetched target object. Stage the gitlink immediately, leaving sealing to the workflow.

```sh
target=15dfed5a8bc4a1f932357a1de2b3c5ca445a7133
git -C vendor/raven switch --detach "$target"
git add -- vendor/raven
git ls-files --stage -- vendor/raven
test "$(git rev-parse :vendor/raven)" = "$target"
test "$(git -C vendor/raven rev-parse HEAD)" = "$target"
```

Require exactly one stage-zero 160000 entry. Repeat the checks after bootstrap and check the sealed tree with `git ls-tree HEAD vendor/raven`. Setup validates the index then uses `git submodule update --init` (`scripts/raven-setup.py:35–42`), which would undo an unstaged switch. Leave its missing-index fallback alone. No remote update, Raven edits or new dependency commit.

The invariant is that every upstream CLI source pattern translated through the gitlink is a local CLI build input. Add exactly the ten lines listed in the log as source strings alongside the original five. Keep the preparation dependency, output quartet, boot and install commands, and separate verifier bootstrap (`mise.toml:137–148`). Keep the original CLI loads in `cli/main.odin:373`, `cli/run_dir.odin:34` and `cli/run_dir_posix.odin:54` covered. Use vendor paths throughout, including for files reachable via links.

Add a sibling unittest in `BuildPaths`. Use Python's tomllib to read both manifests relative to the checkout and compare the actual `tasks["build:cli"]["sources"]` sets. Require nonempty upstream inputs and assert the sorted missing list is empty after prefixing every upstream entry with `vendor/raven/`. Compare patterns, so new files covered by a glob stay covered. Allow extra local dependencies. With the new pin and original Noko list this must fail with all ten omissions. With the full list it passes. Demonstrate sensitivity by withholding just the parity spec glob in a scratch manifest. The original pair of old manifests would agree, so check the pin and init behavior independently.

Keep the single package identity used by `tests/codex_route/replay/main.odin:8` and other vendored imports. Retain ignored ir and quint-odin links and the four individual Lean links. The upstream diff changes neither bindings inputs nor the generator. Do not regenerate bindings, migrate storage, copy sources into Noko or run writing init there.

## Focused evidence for implementation

Use inherited internal tool and storage roots. Resolve `root=$(mise exec -- python -B scripts/odin_paths.py)` before changing HOME, make `mktemp -d "$root/run.XXXXXXXX"`, point TMPDIR, TMP and TEMP there and use a fresh private HOME for programs. Preserve offline tool caches including the installed Quint backends. Clean only this run on exit. Keep outputs and traces under the respective .raven. Unset ODIN_CHECK_RELEASE and NOKO_RAVEN_DIR. Use scripts/check_modes.py for check modes, only none. No release, provider, credential, GUI or alert operations.

Run tasks in the foreground via `mise exec -- python -B scripts/migration/run_checks.py --jobs 1 TASK...`. Serialize runner invocations. For commands below without standalone Noko tasks, use a disposable copy below TMPDIR with the same runner, scripts/odin_paths.py and tests/parallel/pool.py, a local Git HEAD and prepared .raven. Declare temporary verify tasks only in that copy's mise.toml to execute the specified commands with fail-fast status and explicit working directories. Keep the actual checkout's task table unchanged beyond sources. Save complete logs before scratch cleanup.

1. Run `build:cli noko:raven-bootstrap test:codex-route` together via the runner, sharing the verifier build with the proof smoke check in step 4. Exercise cold installation with absent outputs in a disposable local checkout of the candidate with the exact submodule available offline and links created by setup. Verify both bin and .raven executables, all three relative aliases in each directory and the staged pin. For each executable run `--help`, `init --help`, each alias with `--help` against its corresponding subcommand, and `builds run -- python -B -c 'import os,pathlib; assert pathlib.Path(os.environ["RAVEN_RUN_DIR"]).is_dir()'`. Require success and init in root help. Run `python -B tests/build_paths.py` in Noko and require all cases. Run only `bin/raven init --check` and `.raven/raven init --check` for Noko initialization. Require up-to-date, unchanged source digests, link targets and Git status including the index.
2. In the disposable checkout run `build:cli` unchanged and confirm no recompile by log and output mtime. Advance only the mtime of its copied vendor/raven/lean-odin/runtime.c past the outputs, preserving bytes. Run the same task unforced and require the boot build and install to run, fresh binary mtime and working aliases. This isolates the missing input from changes to CLI Odin files. Never touch the working dependency for this probe.
3. From a new empty private project without vendor, ir or Lean helpers, use the absolute Noko bin/raven path. Require `init --check` to exit 1 without any writes, then `init`, `init --check`, `init`, `init --check` all to exit 0. Compare the import files to upstream non-test Quint Odin sources, verify .gitignore and .raven-support hashes, and require the repeated calls to preserve bytes and links and report current. Run `ir build-worker` there and check the published .raven/support tree against the target tool files from support/files.odin, including the Python, Lean, C and parity inputs. Repeat to verify reuse. This forces embedded resolution that Noko's existing links can mask.
4. In a private export of the target Raven tree use the Noko-built CLI installed into its bin and prepared private storage. Run upstream `verify:init` via the scratch runner using its original task body from the target manifest. Retain support unit tests, TLC safe invariant, native replay with coverage, integration cases and mutants. In particular tests/init_run.py:474–484 exercises real embedded Lean and Quint. For Noko's verifier inspect the step 1 result of `test:codex-route` (mise.toml:203–207) for real Lean proof, Quint check, directed replay and controls. Keep proof and model results distinct from build freshness evidence.

## Sealed verification

Run this batch once on the reviewed candidate at the workflow verification step. Retain all transitive checks. Reserve --all for coordinator integration.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:check-modes verify:safety verify:packages verify:operation-check verify:migration-ledger verify:workflow-convert
```

Record the checked commit, dependency SHA, final exit status and complete log paths for every invocation, including shared builds and failures. A missing tool, truncated log, timeout or unrun check leaves its obligation open.
