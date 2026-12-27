# Keep GC witness imports valid in both Darwin test configurations

Base commit `0a975406f028c5f6a12734ca02dcfa108c744a8b`. Only the two implementation files below need changes.

## Failure and invariant

The GC test source is wrong. The events host check correctly vets its dependencies. At `tests/events_emit_serve/check.py:497–510` it selects 1 + 10 + 1 host tests by name. Selection does not exclude imported test sources from compilation. The host imports remove at `odin/cmd/noko/gc_darwin.odin:14`. In `odin/gcsweep/remove/types.odin:41–42`, `GCDELETE_FAULTS` defaults to false. The Darwin test file `odin/gcsweep/remove/witness_darwin_test.odin:1–10` still imports six packages, while its only uses are inside `when FAULTS` at lines 22–423.

| Import line | Package | Example use line |
| --- | --- | --- |
| 5 | runtime | 44 |
| 6 | fmt | 83 |
| 7 | os | 112 |
| 8 | strings | 27 |
| 9 | posix | 51 |
| 10 | testing | 394 |

All six diagnostics occur before any selected test runs. No GC behavior or host expectation needs correction. The coverage gap is in `odin/gcsweep/remove/check.py:664–672`. The native test build always enables faults, the pure suite targets the parent package, and ordinary CLI builds at lines 690–700 exclude test files.

**Invariant.** In every compilation admitting the Darwin test file, each imported package has a type-checked use. Exactly one branch supplies those uses. Only the enabled branch may define or execute witness logic. With faults enabled, removing the last real use of any package must still fail vet. With faults disabled there must be no witness initialization, test registration or execution from this file.

## Implementation

1. In `odin/gcsweep/remove/witness_darwin_test.odin`, leave both file directives, the imports, SQLite declarations and the entire enabled block intact. Immediately before line 22 add a separate `when !FAULTS` containing only an uncalled `@(private = "file")` procedure named `witness_import_anchor`. Follow `odin/runhost/cuts_darwin_test.odin:11–16`, restricting the anchor to the complementary condition. Use six blank assignments to `runtime.Assertion_Failure_Proc(nil)`, `fmt.sbprintf`, `os.open`, `strings.Builder{}`, `posix.close` and `testing.expect`. These are a conversion, a value and procedure references with no calls. Explain the disabled-only scope in a short comment. Odin requires file-scope imports here, so match their availability with complementary uses. An unconditional anchor would mask lost imports in enabled mode. Do not suppress vet or add a host define.
2. In `odin/gcsweep/remove/check.py`, at the start of the existing `check_modes.select` loop at line 668, call `build_suite("unit-native-default", PACKAGE, mode, [])` once under `if mode == "none":`. The existing helper at lines 636–641 uses test build mode, vet, one thread, fatal bad memory, state logging and a distinct Raven output. Its supervised `run` at lines 47–55 requires exit zero. Do not execute this artifact. Several native tests deliberately fail without injection, including `store_darwin_test.odin:691–696`. Retain every existing build and execution.

## Focused evidence

Complete logs are relative to this checkout under `.raven/completion/`. Probes used private HOME and temporary directories with release mode unset. Each log includes the command and terminal exit.

| Log | Exit | Observation |
| --- | --- | --- |
| `gc-test-vet.log` | 1 | Baseline `odin test odin/gcsweep/remove -vet -o:none` with safety vet flags and fatal bad memory reproduced exactly the six unused imports. |
| `gc-default-vet.log` | 1 | Pinned `odin check` rejects both `-test` and `-o`. |
| `gc-check-help.log` | 0 | Check help lists no test mode. |
| `gc-check-build-mode.log` | 1 | Check also rejects `-build-mode:test`. A test build is required to include this file. |
| `gc-scratch-vet.log` | 1 | Scratch conditional imports are syntax errors. |
| `gc-build-tag.log` | 1 | Scratch build tag rejects the configuration name as an invalid platform. |
| `gc-anchor.log`, `gc-anchor-enabled.log` | 1 each | Scratch disabled-only anchor reached linking in both modes. Missing `vendor/hako/.raven/libhako_sqlite.a` prevented both links. |

The scratch runs produced a workspace size warning at `odin/runstore/acquire_test.odin:221` and the enabled run also warned about a stack reference at `files_darwin_test.odin:720`. Neither run proves a passing build. The archive is prepared by the existing GC task dependency at `mise.toml:5106`. No dependency edit is indicated.

## Acceptance on the sealed commit

Use the inherited internal roots, private HOME and scratch, with `ODIN_CHECK_RELEASE` unset. Run one foreground batch and record final exits and complete log paths, including the numbered GC and host logs.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:gc-delete verify:events-emit-serve verify:safety verify:check-modes
```

The new `unit-native-default-build` must reject the original source on lines 5–10 and link successfully after repair. The unmodified `unit-host-none` must complete all 12 selected tests with faults absent. Require the existing 13 pure and 14 enabled native tests, all eight named witness traces with exact native replay and rejection controls, all three model controls, clean and mutant runs for recheck and both member cases, CLI checks including default-apply mutation, proofs, supervision, boundary and SQL checks. Require all four tasks to pass. No full precommit repeat. The coordinator owns integration.
