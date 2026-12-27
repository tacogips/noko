# Exact package counts in search integration

Design for review against `8080cf338a8dcce8a632a846679f6bb5ece101c1`, compared with
`5a8e54a491668b6a0b6e6ed09ca9d9baa56eb1a9`. No earlier design or local review findings.

## Reproduction and decision

One stale check accounts for both reported failures. In
`tests/searchindex/check.py:48` the operator expectation still describes the
48 native procedures at the earlier revision. Lines 353–356 run the whole
package and supply that literal to `tests/transcripts.py:21–40`. Lines 31–32
there correctly reject a different decimal count even on exit zero. The
requirement at line 356 then raises at line 242 before the consumer and
replay stages. The defect is in the search gate's operator entry. The native
tests, registry and strict transcript reader are behaving correctly here.

I reproduced just that decision on the integrated checkout. In a foreground
`mise exec -- python -B` probe I loaded the unmodified gate with runpy,
resolved scripts/odin_paths.py before setting private HOME, TMPDIR, TMP and
TEMP to one temporary run directory, and used scripts/check_modes.py tool()
with ODIN_CHECK_RELEASE unset. The executed command and exact summary were

```text
odin test odin/operator -vet -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -o:none -out:.raven/operator-design
Finished 50 tests in 4.160166s. All tests were successful.
```

Odin exited 0. On the same complete merged output, unit_verdict with
UNIT_TESTS["operator"] returned false and with 50 returned true.
The probe reported `operator did not pass exactly 48 tests` and exited 1.
Complete log at `.raven/completion/operator-design.log` in this checkout,
resolved to
`/Users/taco/noko-recovery-20261227-0838.1rUWluyB/raven/r5-registry-search-count-776a5f8a0b4bca31/completion/operator-design.log`.
This is a focused reproduction only.

The round-5 sealed reports under
`/Users/taco/noko-recovery-20261227-0838.1rUWluyB/project/.raven/completion/round-5/`
link the following historical verify:search-index failures. Paths below are
relative to `/Users/taco/noko-recovery-20261227-0838.1rUWluyB/raven/` in
the indicated directory. Both task logs end in the same line 356 rejection.

| Revision and directory | Task log, exit | Native log and exact terminal line |
| --- | --- | --- |
| f257ad4a · r5-native-raven-paths-2edca96da7547119 | checks.l9xh87v0/verify-search-index.log, 1 | searchindex-check.4z8reszz/unit-operator.log · Finished 50 tests in 5.033372s. All tests were successful. |
| f9aa06a4 · r5-native-raven-replay-8882c939c2f15aae | checks.kdk6nshf/verify-search-index.log, 1 | searchindex-check.miyn71q6/unit-operator.log · Finished 50 tests in 7.458176s. All tests were successful. |

Worker assertions have since changed, hence the fresh probe. Neither
historical run establishes downstream success on this revision.

## Independent source inventory

For each revision, use `git ls-tree --name-only REV odin/PACKAGE/` and
`git show REV:PATH` on the immediate Odin files. Enumerate each `@(test)`
procedure by name, check unique names and inspect the body diff. Exclude
subpackages from their parent's count. These are review-time counts.
The gate must keep literal expectations independent of the current source,
runtime output, registry size and other packages.

| Gate label | Direct native files under odin (counts at HEAD) | 5a8e54a4 | HEAD | Both sealed unit logs |
| --- | --- | ---: | ---: | ---: |
| policy | searchindex/policy/policy_test.odin (8) | 8 | 8 | 8 |
| package | searchindex/{literal_parity,manifest,private_mode}_test.odin (1+4+3) | 8 | 8 | 8 |
| searchcli | searchcli/{index,searchcli}_test.odin (11+37) | 48 | 48 | 48 |
| retrieval | retrieval/retrieval_test.odin (8) | 8 | 8 | 8 |
| operator | operator/{operator,rerun,serve}_test.odin (47+2+1) | 48 | 50 | 50 |

The first four package trees are unchanged. Compare
`git diff 5a8e54a4 HEAD -- odin/operator tests/operator_consumer/main.odin tests/searchindex/check.py`
and the individual changes at the three approved commits below. Their
round-5 JSON records mark each accepted and merged, with discovery exit 0
in the linked checks and verify:migration-ledger still failing. Leave that
separate obligation open.

* **managed-key-inventory, 31dcd196, 48 → 49.** The design at
  docs/migration/managed-key-inventory.md lines 123–164 requires a fresh
  managed row after 0–150. The former
  service_operations_are_read_only_and_appended_last survives as
  service_catalog_operations_remain_read_only (operator_test.odin:1515–1567).
  It retains both catalog entries and moves the past-end check with the
  suffix. The new managed_key_list_is_the_last_operation became
  managed_key_list_stays_at_151 at a6167cdc with identical body
  (1569–1592). It compares lookup and at(151), operation, Managed group,
  literal fields, JSON, 4096 limit, store read/write, Store_Write and
  case/space misses. This matches operator.odin:1357–1363 and the clock
  floor observed independently in tests/service_keys/check.py:198–209.
* **saved-service-selection, a6167cdc, 49 → 50.** The design at
  docs/migration/saved-service-selection.md lines 307–339 preserves 0–151.
  The single new managed_client_follows_the_registry_prefix
  (operator_test.odin:1594–1614) still has its original body. Its seven
  iterations check lookup, index and enum at 152–158, Managed JSON,
  profile syntax, exact effects and grants and malformed keys against
  operator.odin:1364ff. Enroll reads/writes profiles with Network,
  save/use/remove read and write, all four require Profile_Write.
  List/show only read with None. Status reads with Network and Loopback.
  Keep the independent enrollment, selection and revocation refusals in
  tests/local_web/selection.py:241ff.
* **worker-lease-placement, a3f6d8a0, 50 → 50.** As required by
  docs/migration/worker-lease-placement.md:279–289, the existing worker
  test at operator_test.odin:290–317 updates the title and checks peer
  inspection and separate scoped fd 3 read authority at 118
  (operator.odin:1162ff). IDs 115–118 remain fixed. Preserve read-only
  refusals in tests/worker_placement/lease.py:260–290. No procedure was
  added. The integrated operator tree matches this revision.

The original 45 tests in operator_test.odin thus gain two. Reference
arithmetic, explicit boundary hits through 158 and misses at 159 and
beyond, and rerun_test.odin:41–45 are updates inside existing coverage.
The independent consumer at tests/operator_consumer/main.odin:209–252
and literal rows at odin/operator/tests/check.py:1046–1090 agree.
Operator.lean in odin/operator/proofs (key_list_at_151, client_keeps_prefix,
client_positions, client_registry_size) supports fresh append and stable
indices under its prefix hypotheses. These lemmas concern 159 registry
entries. Native procedure counts follow from the separate inventory above.

## Implementation and regression

Only change `tests/searchindex/check.py` after review, alongside this design.

1. At line 48 change only the operator value from 48 to 50. Keep both
   real success checks at 345 and 356 on the entire unfiltered transcript
   and actual exit. A stale 48 or a missing operator test must still fail.
2. In judgement_controls (805ff, called at 245), add a small independent
   table of the five reviewed label/count pairs above. Require exact key
   and value equality with UNIT_TESTS. For each label pass a clean synthetic
   exit-zero summary of the form `Finished N tests in 1ms. All tests were successful.`
   to transcripts.unit_verdict using UNIT_TESTS[label] as the expectation.
   Require acceptance at the independent N. Change only the printed count
   to N−1 and N+1 and require rejection of both, identifying label and
   variant. Also reject operator 48, an omitted count and a missing summary.
   This catches a stale table before native execution and exercises both
   directions of count drift without recompiling. Keep transcripts.controls
   and all real checks unconditional. The clean 50 case fails with the
   old pin and must pass with the correction. A minimum, range or inferred
   count would let an unreviewed inventory change through.
3. Retain fatal memory checking, all exact named policy failures, publication
   controls, Lean negatives, discovery witnesses and mutants, Quint induction,
   real replay, minimization, tuple comparisons and CLI refusal/no-write
   cases. Preserve both native `.raven/raven quint shrink ... --runner`
   calls and environments at 421–422 and 577–579. No product, helper,
   setup, catalog, ledger or dependency edits. Current vendor/raven is
   15dfed5a8bc4a1f932357a1de2b3c5ca445a7133. If the parallel pin lands,
   retain its e76cd54 revision and mise.toml together and verify the
   resulting inputs. The failure precedes shrinking.

## Sealed verification

Run once on the reviewed sealed commit in the inherited offline recovery
environment with private task homes and no live accounts, providers or UI.

```sh
unset ODIN_CHECK_RELEASE
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 \
  --report .raven/completion/registry-search-count-verify.json \
  verify:search-index verify:discovery verify:check-modes
```

Require a finished report matching the commit, final runner, build and
task exits, complete log paths and all three passes. Inspect the five
native summaries and confirm execution continued through the consumer,
replay and CLI checks. Record later failures independently. Integration
owns --all. No post-change verification or migration completion is claimed.
