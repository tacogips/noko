# Keep host linking independent of the Lean compiler bundle

Noko `6464b7eb7f679cdbd606b4e54cd6f1f2a7847a1f` pins
`vendor/raven` at `c696beed039d10d43267c328881dd2e06b8f91b2`.
This is a Raven CLI defect. FlowAPI correctly requires a linked executable
to compare the production Odin routines with the compiled Lean exports.

## Failure and evidence

Reproduced on macOS arm64 with SDK 27.3 from the clean Noko base.

```sh
mise exec -- python -B scripts/migration/run_checks.py test:flowapi --report .raven/completion/design-flowapi.json
```

The report records `finished=true` and runner exit 1. Only the Lean
stage failed. Complete logs for this checkout are

* `verify:packages` and shared builds, exit 0 — `/Volumes/NVME 4TB/builds/raven/r1-noko-p3-lean-tools-93f011f122aedbe5/checks.cypc615o/builds.log`
* `test:flowapi`, exit 1 after 212 seconds — `/Volumes/NVME 4TB/builds/raven/r1-noko-p3-lean-tools-93f011f122aedbe5/checks.cypc615o/test-flowapi.log`

The original `.raven/completion/lean-native-failure.log` (exit 1) and the fresh
`.raven/run.2b473bb1cea2383e/check.nl4ceml9/28-lean-native-run.log` (exit 1)
agree. In the same run, `27-lean-bindings-regenerate.log` ended at 0 and
the byte comparison succeeded. The native audit accepted 182 declarations
including 120 theorems. The run produced `lean/libflowapi_raven.dylib`.
The next link rejected the `arm64e.x1` targets in Foundation, libm and
libSystem TAPI stubs. The unresolved system symbols follow from those
unreadable stubs. The missing success marker at `odin/flowapi/check.py:324–327`
is a consequence of failing to create the app. No comparison ran.

Noko `mise.toml:20–24` exposes only lean and lake from Lean 4.36.0.
`vendor/raven/cli/lean.odin:259` calls `use_mise_lean` before dispatch.
Lines 42–59 prepend the unfiltered bin directory to the whole process PATH.
The following probe used executable lookup and both drivers' `-### -x c /dev/null`
under mise, then repeated with exactly that prepend in the child environment.
All four dry runs exited 0. Full commands and output are in
`.raven/completion/design-tools.log`.

| Lookup | Incoming | After prepend |
| --- | --- | --- |
| lean | 4.36.0/.mise-bins/lean | 4.36.0/bin/lean |
| cc | /usr/bin/cc → Xcode ld | /usr/bin/cc → Xcode ld |
| clang | /usr/bin/clang (Apple 21) → Xcode ld | 4.36.0/bin/clang (23.1.1) → 4.36.0/bin/ld64.lld |
| ld | /usr/bin/ld | /usr/bin/ld |

The driver selects the linker. Checking bare ld alone misses the change.
Raven's cc step at `cli/lean.odin:469–493` succeeds. Odin inherits the
changed clang lookup at lines 495–500, matching the lld diagnostics from
the app's Odin runtime objects. No SDK, ABI or proof change is warranted.

## Invariant and smallest change

For one Raven Lean command, all direct Lean operations, imported modules,
kernel audits, export discovery, C emission and prefix discovery must use
one selected compiler. Selecting it must leave the caller's PATH byte for
byte intact for host tools, their descendants and the app. Existing tool
overrides retain priority. This is a process invariant outside the scope
of the FlowAPI theorems.

* In `vendor/raven/cli/lean.odin`, keep the explicit nonempty
  `RAVEN_TOOL_LEAN` fast path and existing mise lookup. Replace lines 56–58
  and the obsolete comment. From the trimmed installation root form the
  absolute executable path under bin (lean.exe on Windows, lean elsewhere).
  Use Raven's executable predicate. Preserve ordinary PATH discovery when
  mise is absent, fails, returns empty output or has no executable candidate,
  as the old PATH scan would. For a usable candidate set only
  `RAVEN_TOOL_LEAN` in this single-command process. Pass the raw path without
  shell quoting. Check the setter's error and propagate a diagnostic and
  failure through line 259 before launching any compiler. Use the command
  arena and check fallible path construction.
* `cli/util.odin:48–70,102–115,135–143` already applies that override to
  both run and capture, including `lean --print-prefix` at line 461 of
  `cli/lean.odin`. `lean-odin/audit_axioms.py:57–73` reads it too and
  scopes its own PATH adjustment for sysroot discovery to audit children.
  Keep that behavior, LEAN_PATH, runtime include/library selection, quoted
  linker arguments, bindings checks and exit propagation unchanged.
* The only other dependency edit is the regression below. Noko records
  the reviewed gitlink and this design. Leave `odin/flowapi/lean_native`,
  generated files, proofs, task definitions, pin versions for tools and
  other dependencies untouched.

## Regression and acceptance

Extend `vendor/raven/tests/lean_run.py:139–160` with an isolated case using
its real native fixture and spaced paths. Use Python standard-library
executable wrappers and argv arrays. Capture real executable paths first.
Have a fake mise answer the exact where query with a spaced bundle root.
Its bin contains a logging lean forwarding to the real pin and failing
cc, clang and ld sentinels. Put a decoy lean on the incoming host PATH.
Wrap host Odin to record PATH and resolved tools before forwarding to real
Odin. Require the original PATH and host tools there, no sentinel use,
bundle lean calls for compilation, audit, exports, C generation and
--print-prefix, and the built marker with exit 37. At the base the bundle
cc intercepts the library build. Removing selection entirely would hit
the decoy. Also exercise an explicit Lean override with mise forbidden,
and failed mise lookup with a working PATH lean. Keep the existing
invalid-source and stale-binary controls.

Run the regression against the old CLI and then the repair. Type-check
with `mise exec -- odin check cli -o:none -vet-nil-deref -vet-uninitialized -vet-atomic-access`
in Raven. Use Raven's native CLI and Lean ABI gates, including their real
links and negative tests. The Noko runner reads tasks relative to its own
file. For these dependency tasks stage an unchanged copy of the runner
at `scripts/migration/run_checks.py`, Noko's `scripts/odin_paths.py` and
`tests/parallel/pool.py` in a private scratch copy of Raven with its own
mise.toml, git metadata and prepared .raven. Keep the machine slot directory
shared, preserve private homes, retain complete logs under Noko's .raven
and exclude all staging files from commits.

```sh
mise exec -- python -B scripts/migration/run_checks.py test:cli test:lean --jobs 1 --report .raven/raven-checks.json
```

Commit only the two dependency files inside vendor/raven before Noko
verification. Record the full new hash and review the actual diff, including
the paths with spaces. No worker push. Verify the corresponding Noko
commit with the default vendored bootstrap (`mise.toml:133–142`),
ODIN_CHECK_RELEASE unset and modes from scripts/check_modes.py.

```sh
git -C vendor/raven rev-parse HEAD
git -C vendor/raven diff c696beed039d10d43267c328881dd2e06b8f91b2 HEAD
git diff --submodule=log 6464b7eb7f679cdbd606b4e54cd6f1f2a7847a1f HEAD -- vendor/raven
mise exec -- python -B scripts/migration/run_checks.py test:flowapi verify:safety verify:check-modes --report .raven/completion/lean-tools-after.json
```

Require finished reports with final exit 0 and complete per-task logs.
In particular `odin/flowapi/check.py:310–343` must regenerate identical
bindings, run the audited native app to exit 0 with the comparison count
(`lean_native/main.odin:139–142`), then reject page_end, double_release and
post_state at exit 1 with their respective page_accepted, double_release
and page_start mismatches. Keep all other stages and independent reviews.
