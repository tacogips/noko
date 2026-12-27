# Stage the terminal replay dependencies privately

Base `24993e5fd60711074fab2d6153cf2a120f04aaac`. Change only the staging and dependency reporting in `tests/terminal_control/check.py` and `tests/terminal_input/check.py` alongside this design. The defect is excess filesystem work in both checks. No product transition, SQLite behavior, proof, scanner or verdict needs repair.

## Reproduction

Both loops copy all of `odin` except .raven and *.bin once per mutant, preserving source symlinks. Control lines 168–174 also link vendor and copy the replay. Input lines 145–153 link vendor and examples and copy the replay. Most of those files cannot affect the executable. The links also make production paths reachable inside a writable scratch tree. No actual production corruption was observed.

One paired staging probe per harness used the current copy statements and a fresh source-only copy from the compiler report. Timings in seconds cover new tree creation through the last copy, excluding enumeration, compiler work and cleanup. Counts exclude directories and do not traverse links.

| Replay | Old files | Old links | Old seconds | Isolated sources | Links | Source seconds | Expected files for linking |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Control | 3923 | 1 | 0.922695 | 9 | 0 | 0.002058 | 9 |
| Input | 3923 | 2 | 0.804097 | 797 | 0 | 0.183214 | 798 |

Both source trees had byte-equal independent copies and passed plain `odin check` (exit 0 each). Complete paired log `.raven/completion/staging-final.log` exited 0. An earlier probe incorrectly passed a build flag to check and exited 1 (`.raven/completion/staging.log`). These are single samples on internal disk, not linked runs, mutant results, FSEvents counts or CPU measurements. The projected total across five and six mutants is 4,833 regular files versus 43,153. Measure actual linked staging again during implementation.

## Which files matter

* Control replay main.odin lines 8–11 and 175 use Raven's Quint decoder and `tc.step`. The export contains one replay file, three tuicontrol sources and five vendor sources.
* Input replay main.odin lines 9–16 and 165 use the real `tui.run_session`, runhost, runstate, terminalinput, Neko and Raven. The pure package import rule at check.py lines 86–94 does not describe this executable. Two mutants even target `odin/tui/session_darwin.odin` (lines 38 and 43 of check.py). The export contains one replay file, 641 Odin tree files and 155 vendor files. Neither report has load files. No examples link is needed.
* The compiler's source list omits native link inputs. Input needs one additional private copy of `vendor/hako/.raven/libhako_sqlite.a` (e.g. `odin/cache/sqlite_darwin.odin:10`). Use the prepared archive unchanged. Leave system libraries and compiler collections to the pinned toolchain.

Design probes used the object export flags from the package helper (lines 125–128) with check_modes.tool() and temporary objects under .raven. Reports are `.raven/completion/{control,input}.json`. The initial standalone input export exited 1 because `vendor/odin-http-client/odin/http/tls_gate.odin:5` imports the as-yet unprepared .raven/tls. Repeating in a disposable mirror with the existing prepare_tls.py yielded preparation and export exits 0 (`.raven/completion/input-deps.log`). This is a probe prerequisite, not a dependency defect. The runner's shared build:noko-check pulls in build:http-tls and build:hako-sqlite (mise.toml:313–314). Never reuse the scratch paths or reports for real staging.

## Change and invariant

For each seed mutation the compiler must see exactly the clean replay's local inputs at the same relative paths, with exactly the existing single substitution. These substitutions alter no imports, loads or link directives. Equal bytes for every other input, the same toolchain, build modes and replay arguments preserve the decisions being tested. Each tree owns every writable file. No path used for writing can reach the checkout or another mutant.

1. Add JSON dependency export to the existing clean **executable** build at control lines 163–164 and input line 141. Append `-export-dependencies:json` and `-export-dependencies-file:<private absolute report>` under work. Preserve vet, check_modes.tool(), output, clean execution and count. Parse once per harness after success. No extra builds, import regex, hardcoded package inventory or cached report.
2. In a small local staging routine in each script, take the deduplicated checkout-relative paths from source_files and load_files. Use absolute lexical paths against ROOT before resolving links so generated vendor .raven inputs retain their import spelling. Exclude toolchain paths outside ROOT. Reject malformed reports, traversal, missing files or missing replay main and mutation targets. Include the Hako archive for input only. Do not filter out generated files, platform files or tests listed by Odin.
3. Replace control lines 171–173 and input lines 149–152. Keep each fresh tree.mkdir(), create only real parent directories inside it and copy regular file contents to new files (e.g. shutil.copy2 with default link following into absent destinations). Read generated inputs through their configured Raven placement. Never reproduce a link, hardlink, or reuse a writable tree. Before writing require the selected path in the manifest, resolved strictly beneath the resolved private tree at the intended relative path, regular, single-link and distinct from production by samefile. Keep the existing one-match guard, replacement, binary names, cwd and all run and diagnostic checks. Missing dependencies must fail the build, never trigger broad copying or fallback to production.
4. Preserve the full boundaries, private probes, positive and false Lean controls, unit counts and memory checks, Quint checks and sample budgets, seeded and witness replays, CLI, fault and PTY coverage. No changes to modes, dependencies, submodules or shared scripts.

## Acceptance evidence

Use `mise exec -- python -B` for a focused staging probe. Resolve the build root with scripts/odin_paths.py before setting HOME, make a private run.XXXXXXXX under it, set TMPDIR, TMP and TEMP there and use a private HOME. Clean only that run on exit. Keep reports and logs under .raven. Compare one old and one implemented stage per harness on identical prepared inputs using time.perf_counter around the same operations as above, including the archive in final input staging. Record actual relative file counts, links and elapsed times, separately identifying any changed compiler inputs. Use the existing baseline if identical. No timing threshold.

The regression predicate is exact equality of the tree's regular-file set to the clean local manifest plus the stated archive where required, with zero symlinks. The old trees fail both parts. Check every copy for equal bytes and distinct identity before mutation. After replacement compare the target with the prescribed single replacement, every other file with its original and production with its pre-stage digest. Exercise a scratch symlink target to a sentinel and require refusal before writing with unchanged sentinel. Inspect all eleven actual builds and replay logs from the sealed run. A compile failure or generic nonzero exit never kills a mutant.

Each clean replay must accept 19 witnesses and seeds 1 through 16 (35 traces). Require one matching witness and the original first STATE_MISMATCH for each row.

| Mutant | Witness | Step | Action | Field |
| --- | --- | ---: | --- | --- |
| changed-effect | success_run | 5 | confirm | fxRev |
| rebinding-fence | replacement_run | 4 | reply | link |
| short-budget | exhaustion_run | 4 | tick | link |
| ignored-latch | lossBefore_run | 9 | arm | phase |
| undrawn-ready | earlyKey_run | 3 | arm | phase |
| leaked-q | pasteInert_run | 2 | bytes | status |
| early-append | pasteInert_run | 2 | bytes | draft |
| lost-prefix-on-resize | splitFrames_run | 4 | resize | marker |
| exact-fit-refused | exactFit_run | 3 | bytes | draft |
| wrong-selection | fullwidthFind_run | 5 | bytes | selected |
| leading-mark | orphanTyped_run | 3 | bytes | draft |

Run once in verify on the sealed commit with ODIN_CHECK_RELEASE unset.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:check-modes verify:terminal-control verify:terminal-input
```

Record the commit, final runner and task exits, complete log paths and mutation results. A stopped or incomplete run stays open. No exploratory full suite or duplicate pre-commit gates. Integration owns the full suite. The design probes did not run the sealed tasks or establish any unrelated failure.

## Implementation evidence

The paired probe used fresh private scratch and the prepared TLS sources and Hako archive. Each sample measures tree creation and copying only.

| Replay | Old regular files | Old links | Old seconds | Staged regular files | Staged links | Staged seconds |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Control | 3923 | 1 | 0.869998 | 9 | 0 | 0.001547 |
| Input | 3923 | 2 | 1.581914 | 798 | 0 | 0.153585 |

Both clean executable builds with dependency export exited 0. The local compiler input paths match the design reports. The input stage adds the prepared Hako archive. Both staged trees contain exactly their manifests as independent, byte-equal regular files. The probe applied `changed-effect` and `leaked-q` once each, confirmed every other staged file and all production digests were unchanged, and linked both mutant executables with exit 0. Both guards refused a symlink to a scratch sentinel and left its bytes intact. The old trees failed the exact file-set and zero-symlink predicates.

The complete probe log is `.raven/completion/staging-implementation.log` and ends with exit 0. The first probe wrapper exited 1 after loading the terminal-input entry point along with its helpers and then trying to assign to a read-only shell variable. Its output is in `.raven/completion/staging-implementation-attempt1.log`. The full mutation replay outcomes and gate exits are pending verification on the sealed commit.

For this slice, `noko:raven` supplies both preparation tasks through the terminal gates' mise dependencies. The shared verifier in `scripts/migration/completion_gate.py:65` omits the worker count and therefore uses the runner default of two. The sealed run requires the explicit `--jobs 1` invocation above.
