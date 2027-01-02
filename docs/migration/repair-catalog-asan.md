# One Darwin ASan marker for catalog launch

Base `3f4e35a31321fd5a882f379bbbca42edde16b1b5`. This is a test harness defect. The product, pinned dependencies and test expectations stay unchanged.

## Failure and invariant

For this Darwin test binary, exactly one linked package must export `__asan_version_mismatch_check_v8` under address sanitization. Neither ordinary nor thread-sanitized builds should enable that shim. The Apple runtime lacks the marker Odin expects (safety guide §9). Zero providers leave an unresolved reference and two providers prevent compilation.

* `tests/graphql_launch/catalog_cases.py:458–464,475–479` copies production Odin files, excludes tests and restores three selected test files. The real import path survives through `odin/cmd/noko/main.odin:21` → `odin/connectors/web/cli.odin:10` → `odin/connectors/webcollect/asan_darwin.odin:4–6`. That last file already exports the marker under `.Address`.
* Lines 485–487 of `catalog_cases.py` also copy the safety example into package main as `launch_sanitizer_darwin_test.odin`. Its line 8 collides with webcollect line 6. The address invocation at lines 491–492 fails without a test completion record. The status assertion at line 454 correctly reports `native-address: exit 1`.
* The second failure, `address sanitizer links and completes all catalog tests` at lines 493–494, follows from the same exit. The success predicate requires both exit zero and a six-test completion record. There is no evidence of a catalog assertion or runtime sanitizer failure in that invocation.

## Implementation boundary

In `tests/graphql_launch/catalog_cases.py`, delete only the shim read and generated file write at lines 485–487. A short comment may identify webcollect as the owner. Keep the real import graph intact. This leaves one address-only definition and changes no active definition in the other modes. If the dependency disappears, the real link must expose the missing marker. Do not add fallback generation, flags, diagnostic filters or retries.

The precedent in `68789211` confines the research store marker to a standalone binary (`odin/research/store/page_darwin_test.odin:290–295`, `tests/research/gate.py:189`). Catalog has no standalone variant needing a second provider. The only other file in scope is this design, `docs/migration/repair-catalog-asan.md`. Leave the migration ledger to its separate slice.

## Reproduction on the clean base

The supplied comparison run at `f383b353` reported two failures out of 640 (gate exit 1, `../r1-compare-gql-aliases/.raven/checks.k0hbhn3n/verify-graphql-launch.log`). Its retained address log reports the duplicate export and exit 1. Plain and thread each completed six tests with exit 0. This is corroboration only.

With release mode unset and offline tools, ran:

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/catalog-baseline.json verify:graphql-launch
```

Runner and launch gate exited 1 with the same two failures out of 640. The finished report is `.raven/catalog-baseline.json`. Complete checkout-relative logs are under `.raven/checks.wz4qenfi/` (`builds.log` exit 0 and `verify-graphql-launch.log` exit 1). Native and diagnostic logs below are relative to `.raven/run.9fe6491c5a74fcfe/graphql-launch.7bzxb6c3/`.

| Log | Final status and evidence |
| --- | --- |
| `catalog-native-none.log`, `catalog-native-thread.log` | Each exited 0 and finished six tests |
| `catalog-native-address.log` | Exit −11 (SIGSEGV), no diagnostic or completion |
| `marker-check.log` | Exit 1. Pinned `odin check` rejected the test, mode and sanitizer options. It cannot exercise this link. |
| `marker-test.log` | Exit 1. A focused `odin test` of the same staged package with the original six names, vet and ASan flags, separate output and `-thread-count:1` diagnosed the non-unique linking name at both locations above. |

The diagnostic proves the duplicate on this base. The signal alone does not establish why the compiler process crashed. Keep the normal compiler settings in the gate. Any remaining signal or failure after removing the duplicate stays open.

## Acceptance after implementation

Run the sealed slice once through the shared runner with its private homes and scratch directories, offline and with `ODIN_CHECK_RELEASE` unset:

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:graphql-launch verify:safety verify:check-modes
```

Require all gates and dependencies to exit 0 with complete logs. The existing regression is `tests/graphql_launch/check.py:453–462` calling `native_tests` and enforcing failures. Require all 640 checks on this base, including both previously failing assertions. Inspect the recorded plain, address and thread commands and outcomes for the same six `NATIVE_CASES` (lines 25–32), one test thread, fatal bad memory, unchanged vet flags, modes from `check_modes`, real sanitizer executions and ASan stack-use-after-return detection. Each must exit 0 and finish six tests. Preserve the separate seven command tests, host and driver controls, proofs, replay and mutants. Record final statuses and complete log paths. Reserve `--all` for coordinator integration. No post-change result is claimed here.
