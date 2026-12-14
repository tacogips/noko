# cliargs review (pass 2)

## Verdict: APPROVED

`mise run test:cliargs` passes end-to-end with exit status `0` (complete log: `.raven/noko-cliargs/review-r2-gate.log`). Both blocking code/model defects from `review.md` (`F1` and `F2`) and the `replay/main.odin` portion of `F5` have been cleanly repaired, and `replay/main.odin` has been further hardened so untrusted trace text never enters action formatting or failure diagnostics. Independent inspection confirmed all 16 named ITF traces contain zero stuttering states and exact expected transitions, all 20 adversarial replay mutation/decode/rejection checks fail closed with zero leaked marker or argv bytes, and all approved design, Lean proof, production Odin, and native test files remain intact.

`review.md` was preserved untouched. No production, proof, model, replay, or test file was edited by this review.

---

## Disposition of Previous Findings (`review.md`)

| ID | R1 Severity | Summary | R2 Status | Verification |
| --- | --- | --- | --- | --- |
| F1 | Blocking | `cliargs.qnt` redefined Quint built-in `fail` (`QNT101`) | **RESOLVED** | Renamed to `errSt` (`odin/cliargs/cliargs.qnt:84` and all 19 call sites). `.raven/raven quint check odin/cliargs/cliargs.qnt` exits `0`. |
| F2 | Blocking | `cliargs.qnt` `check`/`keep` emitted stuttering `op = "push"` states in all 16 `*_run` traces | **RESOLVED** | Replaced all `.then(check(...))` with `.expect(...)` (`cliargs.qnt:316-425`) and removed `check`/`keep`. All 16 predicates are unchanged (none weakened). All 16 generated `*_run.itf.json` traces have zero stuttering states (94 states total) and replay cleanly (`leaks=0 bad_frees=0`). |
| F3 | Blocking | `implementation.md` and `tests.md` recorded unverified status with no gate evidence | **MITIGATED / NON-BLOCKING DOC NOTE** | The authoritative gate `mise run test:cliargs` now passes with exit `0` (coordinator `.raven/noko-cliargs/co-repair.log` and independent `.raven/noko-cliargs/review-r2-gate.log`). `tests.md:3,59-74` and `implementation.md:53-56` still reflect the shell-restricted repairing agent's pre-gate handoff text (honestly declining to claim unexecuted runs); see `R2-N1` below. |
| F4 | Non-blocking | High (~50%) `resetWith` frequency in `cliargs.qnt` `step` limits random simulation depth | **OPEN (Non-blocking)** | Unchanged; 49.1% of simulated states have `len(argv) == 0`, 87.4% have `len(argv) <= 2`, max length 13, `Too_Many_Items` = 0 simulated hits (covered by `too_many_items_run` and `test_section7_rows`/`test_exhaustive_selection`). |
| F5 | Non-blocking | Minor hygiene items in `replay/main.odin` (`transmute`) and `cliargs_test.odin` (`Row.buf_n`, table assertions, import grep) | **PARTIALLY RESOLVED (Non-blocking)** | `replay/main.odin:213-215` now builds `bit_set[cliargs.Remote_Cap; u8]` explicitly from `s.caps & 1` and `s.caps & 2` (no `transmute`). `cliargs_test.odin` was intentionally untouched (`a7d934ad...`); remaining minor test hygiene notes stay non-blocking. |

---

## Concrete Findings (Pass 2)

### Blocking

None.

### Non-blocking / Quality Observations

#### R2-N1. Handoff notes in `tests.md` and `implementation.md` have not been updated with post-gate results
- **Locations**: `odin/cliargs/tests.md:3,59-74`, `odin/cliargs/implementation.md:53-56`.
- **Observation**: Because Sonnet lacked shell approval to run `odin`/`quint`/`mise`, `tests.md` still reads `## Status: REPAIRED, GATE NOT RUN BY THE REPAIRING AGENT` with a checklist `## Still to be measured by the coordinator`, and `implementation.md` still notes that inspecting pinned `core/flags` is "not done" (already independently confirmed against pinned Odin `dev-2026-12` in `review.md`).
- **Impact**: Documentation-only. The actual gate (`mise run test:cliargs`) passed with exit `0` in both `.raven/noko-cliargs/co-repair.log` and `.raven/noko-cliargs/review-r2-gate.log`, and the separate Lean / Quint / Odin metrics are recorded in the Validation Evidence section below.

#### R2-N2. `decode_expected` does not wrap primitive type errors with `q.in_field`
- **Location**: `odin/cliargs/replay/main.odin:150-199`.
- **Observation**: `decode_action` wraps primitive field errors with `q.in_field(err, "op" | "caps" | "arg")`, whereas `decode_expected` uses bare `or_return` (e.g., `Type_Mismatch: expected string`). All enum-domain errors (`unknown outcome`, `unknown target`, `unknown code`, `unknown item kind`) already identify their field cleanly with fixed static strings.
- **Impact**: Minor diagnostic ergonomics in the test harness only; no soundness or data-leak issue.

#### R2-N3. `cliargs.qnt` random simulation depth (`F4`) and `cliargs_test.odin` minor items (`F5`) remain unchanged
- **Locations**: `odin/cliargs/cliargs.qnt:248-255`, `odin/cliargs/cliargs_test.odin:42,102-104,128-130,619-627`.
- **Observation**: Carried forward as non-blocking quality notes; neither weakens the contract or gate coverage.

---

## Independent Audit Summary (Pass 2)

### 1. Scope & Integrity of Unchanged Artifacts
- Verified via SHA-256 that `design.md` (`15eae7b7...`), `design-review.md` (`62894f54...`), `proofs/Cliargs.lean` (`a8e01dbf...`), `cliargs.odin` (`d428c26e...`), `cliargs_test.odin` (`a7d934ad...`), and `review.md` (`448ec867...`) are byte-for-byte identical to pass 1.
- Confirmed `proofs/Cliargs.lean` still passes `verify-design.sh cliargs` (`827 declarations, 379 theorems, only propext/Classical.choice/Quot.sound`) and contains zero `sorry`, `admit`, `axiom`, `native_decide`, `implemented_by`, or `extern`.
- Confirmed `cliargs.odin` remains zero-import, zero-foreign, `"contextless"`, passes `odin check -vet`, and `deps.py --forbid vendor/miko` reports only `odin/cliargs`.
- Confirmed `tests/invalid/argv.itf.json` (49 lines) and `tests/invalid/marker.itf.json` (73 lines) are minimized invalid regression inputs checked by `scripts/check-replay-mutation.py` without interfering with `scripts/check-noko.sh`'s positive-trace loop (`odin/cliargs/tests/*.itf.json`).

### 2. Correctness of `cliargs.qnt` and All 16 Named ITF Traces
- Audited `odin/cliargs/cliargs.qnt` end-to-end:
  - `TABLE` (23 entries) and `NAME_CODE` (6 entries covering every name producible by the alphabet) match `cliargs.odin` and `proofs/Cliargs.lean`.
  - `stepAt` and `obsOf` match section 4.4 check orders (`ALL`, `REMOTE`, `Flag`, `Value`, `Positional`, `diag.option` per D1, `i + width - 1` for separate remote names, `help` subordinate to pre-terminator errors).
  - `safe` checks T1, T2, T4, T5, T6, T9, item buffer bound `<= 8`, and strictly increasing `argIndex` by counting over `argv` independently of `obsOf`.
- Audited every state of all 16 generated `*_run.itf.json` traces in `.raven/noko-cliargs.q4kvLcrq/` (complete trace dump: `.raven/noko-cliargs/review-r2-probe/traces-audit.log`):
  - `all_run` (2 states), `bad_name_run` (12 states: empty, attached `*`, separate `*`, attached `../x`, separate `-`), `conflict_run` (6 states: both orders), `duplicate_all_run` (3 states), `duplicate_remote_run` (7 states: attached and separate), `flag_like_value_run` (9 states: `--remote --`, `--remote --all-remotes`, `--output --remote=prod`), `help_after_error_run` (6 states: both orders), `help_run` (7 states: `--help`, `-h`, `-- --help`), `local_run` (3 states: `--output=json file`), `missing_value_run` (4 states: `--remote`, `--output`), `named_attached_run` (2 states), `named_separate_run` (3 states), `terminator_run` (8 states: `-- --remote=* --all-remotes` and `--remote=prod -- --all-remotes`), `too_many_items_run` (10 states: 8 `-v` dispatch, 9th rejects `Too_Many_Items` at index 8 option 2), `unknown_run` (6 states: `--bogus`, `-vv`, `--=x`), `unsupported_run` (8 states: caps 0/2/1).
  - **Result**: 94 total states across 16 traces, **0 stuttering states**, every `init`/`reset`/`push` updates `argv` and all observables consistently with section 4 and passes `replay` with `leaks=0 bad_frees=0`.

### 3. Hardened `replay/main.odin` and Failure Diagnostics
- Audited `odin/cliargs/replay/main.odin` line by line:
  - `ALPHABET` (23 entries) matches `TABLE.keys()` in `cliargs.qnt` identically.
  - `decode_action` validates exact state fields, `0 <= caps <= 3`, empty `arg` on `init`/`reset`, and maps `push` `arg` to `arg_id: int` into `ALPHABET`. `Action_Push` stores only `{caps, arg_id}`, so Raven's `%v` action formatter prints only integers (never argv bytes).
  - `s.argv` appends static `ALPHABET` slices (no per-step string clone/free; OOM on `append` returns `false` leaving `s.argv` intact; `cleanup` deletes `s.argv`).
  - `decode_expected` maps `outcome`, `target`, `code`, and `items[k].kind` to `cliargs` enums with fixed static fault strings (`"unknown outcome"`, `"unknown target"`, `"unknown code"`, `"unknown item kind"`).
  - `compare` derives actual values solely from `cliargs.parse(s.argv[:], spec, s.buf[:])` (never reading expected fields into `State`) and checks `argv_len`, `argv_equal`, `outcome`, `target`, `remote_equal`, `remote_len`, `code`, `argIndex`, `option`, `items` (via value-free `Item_View`), `hasTerminator`, `rest_len`, and `rest_equal`.
- Executed 20 independent adversarial diagnostic tests against the gate's compiled replay binary (complete log: `.raven/noko-cliargs/review-r2-probe/mutation-audit-clean.log`):
  - Checked-in `tests/invalid/argv.itf.json`: exit `1`, `STATE_MISMATCH` (`field argv_len: expected 1 actual 0`, `field argv_equal: expected true actual false`), `"CORRUPTED"` absent.
  - Checked-in `tests/invalid/marker.itf.json`: exit `1`, `DECODE` (`push argument is outside the model alphabet`), `"SYNTHETIC-CLI-MARKER"` absent.
  - Mutated `hasTerminator`, step-1 `argv` (same-length content corruption), `remote`, `items[0].value`, `rest`: all exit `1` with `STATE_MISMATCH` on the exact target field, `Action_Push` prints only `arg_id`, and neither `UNTRUSTED_SECRET_MARKER_9482` nor any argv value appears in output.
  - Unknown `op`, `outcome`, `target`, `code`, `items[0].kind`; non-empty `arg` on `init` and `reset`; `caps` = `4` / `-1`; non-string `arg`: all exit `1` with `DECODE` and fixed messages, zero marker leakage.
  - Invalid step transitions (`push` changing `caps`, `init` at step 1, `reset` at step 0, `push` at step 0): all exit `1` with `ACTION_REJECTED`, zero argv string leakage.
  - Note on `tests/invalid/argv.itf.json`: it minimizes the argv mismatch to state 0 (`op = "init"`, `argv = ["CORRUPTED"]`), triggering both `argv_len` and `argv_equal`; our independent `argv_step1` test additionally confirmed step-1 same-length argv corruption triggers `argv_equal` cleanly with no leak.

---

## Reproduction

```sh
# 1. Authoritative gate (foreground, full log preserved)
mise run test:cliargs > .raven/noko-cliargs/review-r2-gate.log 2>&1
echo $?

# 2. Independent audit of all 16 named ITF traces & 100 simulated traces
#    (recorded in .raven/noko-cliargs/review-r2-probe/traces-audit.log)

# 3. Independent 20-case adversarial mutation / decode / leak suite
#    (recorded in .raven/noko-cliargs/review-r2-probe/mutation-audit-clean.log)
```

---

## Validation Evidence

Proof scope, Quint bounded sampling, and native Odin checks are reported separately below.

| Scope | Check | Command | Exit | Complete Log Path | Result |
| --- | --- | --- | --- | --- | --- |
| Full Gate | Authoritative `test:cliargs` pipeline | `mise run test:cliargs` | `0` | `.raven/noko-cliargs/review-r2-gate.log` | **PASS** (57.38s; artifacts in `.raven/noko-cliargs.q4kvLcrq`, simulated traces in `.raven/traces.8563123747`) |
| Lean Proof | Design gate & axiom audit (inside gate) | `sh scripts/verify-design.sh cliargs` | `0` | `.raven/noko-cliargs/review-r2-gate.log` | **PASS** — `827 declarations, 379 theorems`, only `propext`/`Classical.choice`/`Quot.sound`; zero `sorry`/`admit`/`axiom`/`native_decide`/`implemented_by`/`extern`; no string hypotheses |
| Odin Static & Boundary | Vet + dependency closure (inside gate) | `odin check odin/cliargs -no-entry-point -vet -vet-packages:cliargs`, `deps.py odin/cliargs --forbid vendor/miko`, `odin build odin/cliargs/replay -vet` | `0` | `.raven/noko-cliargs/review-r2-gate.log` | **PASS** — dependency closure is only `odin/cliargs` |
| Quint Model & Named Runs | Typecheck + 16 named runs + replay (inside gate) | `.raven/raven quint check`, `quint test --match '_run$' --seed=12345`, `replay *_run.itf.json` | `0` | `.raven/noko-cliargs/review-r2-gate.log` | **PASS** — 16/16 named runs passed (67ms), 16/16 replayed (94 states, `leaks=0 bad_frees=0`) |
| Quint Mutation Gate | Replay tamper & invalid fixture checks (inside gate) | `python scripts/check-replay-mutation.py odin/cliargs <work>` | `0` | `.raven/noko-cliargs/review-r2-gate.log` | **PASS** — rejected `mutated-hasTerminator.itf.json`, `argv.itf.json`, `marker.itf.json` |
| Quint Bounded Sampling | Simulation + replay + invariant run (inside gate) | `.raven/raven quint simulate safe 100 60 12345` + `replay` (100 traces); `quint run --invariant=safe --max-samples=1000 --max-steps=60 --seed=12345` | `0` | `.raven/noko-cliargs/review-r2-gate.log` | **PASS** — 100 simulated traces (6,100 states, up to 60 steps) replayed (`leaks=0 bad_frees=0`); 1,000 samples x up to 60 steps found 0 violations (bounded sampling, not exhaustive) |
| Native Odin Tests | Package tests `-debug` & `-o:speed` (inside gate) | `odin test odin/cliargs -vet {-debug,-o:speed} -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` | `0` / `0` | `.raven/noko-cliargs/review-r2-gate.log` | **PASS** — 14/14 tests in 317.726ms (`-debug`) and 14/14 tests in 30.153ms (`-o:speed`), 0 leaks / bad frees |
| Independent Trace Audit | State-by-state check of 16 named + 100 simulated traces | Python audit over `.raven/noko-cliargs.q4kvLcrq/*_run.itf.json` and `.raven/traces.8563123747/*.itf.json` | `0` | `.raven/noko-cliargs/review-r2-probe/traces-audit.log` | **PASS** — 16 named traces (94 states, 0 stutters); 100 simulated traces (6,100 states, max `len(argv)` = 13) |
| Independent Diagnostic Audit | 20 adversarial mutation / decode / leak cases | Python harness invoking `.raven/noko-cliargs.q4kvLcrq/replay` | `0` | `.raven/noko-cliargs/review-r2-probe/mutation-audit-clean.log` | **PASS** — 20/20 cases exited `1` with expected failure kind/field and 0 leaked marker or argv bytes |

### Reviewed File Hashes (unchanged by this review)
- `odin/cliargs/design.md`: `15eae7b757f0d9f41ebf8cfddf484a33d7e2685e6a867f257632c4b90a2d5563`
- `odin/cliargs/design-review.md`: `62894f54146ce1995c03bd8287a1e7feb1608b83dd38d6b19eb41b1144d3e9f4`
- `odin/cliargs/proofs/Cliargs.lean`: `a8e01dbfdf85a9a28a6e53934440917befb33a6d4c8fd5da7c874bc1afd65e95`
- `odin/cliargs/cliargs.odin`: `d428c26e02258e9c6daf9c69e1be9c9d46a96f4e605687937b637b8c78477253`
- `odin/cliargs/cliargs.qnt`: `e32f8b88508766b3a52db3c464c0ad25498722635e2b93dc38e20e960e36809e`
- `odin/cliargs/cliargs_test.odin`: `a7d934adfc4bea79a20a9742d6807ae9a5c902cf06ab30e69dbc1353f1fc28ec`
- `odin/cliargs/replay/main.odin`: `66561da89dfb265656afc045b528af4326af3befa6811e346ccd641512c9f48c`
- `odin/cliargs/implementation.md`: `c39579cd7e207b4053a380fc4e93d8224acec588fb9adce05e19783a5ebb2c20`
- `odin/cliargs/tests.md`: `e789bbc46b41f8289990d106d08316b66bc5ff5b8e1f050836c9d2929b836fea`
- `odin/cliargs/review.md`: `448ec8671cf47d53e57ea7d3d22a2df7f55e2f855ed22c659cf5f592b0a8c31b`
- `odin/cliargs/tests/invalid/argv.itf.json`: `e661a99bad0966c62282fd992457f61107353c379ec2f25ca08fa3caa22483f9`
- `odin/cliargs/tests/invalid/marker.itf.json`: `4ded9817c308b20743dd9a5b031bda7ac20d013a1ee6919881172591d7c30cc9`

---

## Residual Risks

1. **Proof-to-code boundary**: Lean (`proofs/Cliargs.lean`) proves T1–T10 for its byte-list model only, not for Odin codegen or memory safety. Correspondence to `cliargs.odin` rests on branch-for-branch audit, 14 native Odin tests (including 708,624 exhaustive selection parses and 68,537 classification checks), and Quint ITF replay (16 named + 100 simulated traces).
2. **Bounded Quint sampling**: `check-noko.sh` replays 100 simulated traces and checks 1,000 `quint run` samples of up to 60 steps over a 23-string alphabet and fixed 3-option spec. `MAX_ARGS`/`Too_Many_Args`, `Invalid_Spec`, and bytes outside the 23-string alphabet are covered by Lean and native Odin tests rather than Quint. The ~50% `resetWith` rate (`F4`) keeps most random traces shallow (`max len(argv) = 13`).
3. **Caller-side obligations**:
   - **Borrowed lifetimes**: `Parsed.remote`, `Item.value`, `Parsed.items`, and `Parsed.rest` alias caller `args` and `buf`. Callers must clone any value that outlives `args`/`buf` and ignore `buf` contents after `Reject` or `Help`.
   - **Dispatch-time checks**: `cliargs` validates remote name syntax only (`[A-Za-z0-9][A-Za-z0-9._-]{0,62}`, uppercase permitted). Callers own remote lookup, case policy, and refusal to dispatch when `outcome != .Dispatch` or `target == .None`.
   - **Spec validity**: Callers supply trusted static `Command_Spec` tables; an out-of-range transmuted `Arity` enum in Odin would not advance the loop index (not reachable from valid `Arity` values).
4. **Vendored ITF harness structural errors**: Production `cliargs.odin` cannot hold or emit argv bytes by type (`Diagnostic` has only `Code`, `i32`, `i16`), and `replay/main.odin` emits no trace value bytes across all action/state decode and diff paths. Pinned `vendor/raven/quint-odin` (`itf.odin`/`json_strict.odin`) may still include malformed JSON object keys or overflowing `#bigint` text in low-level structural parse errors before `decode_action`/`decode_expected` runs; this affects only the offline ITF test harness, never production `cliargs`.
5. **Stale handoff text in `tests.md` / `implementation.md` (`R2-N1`)**: Low-risk documentation discrepancy until the coordinator updates `tests.md` with the passing gate log path and counts.
