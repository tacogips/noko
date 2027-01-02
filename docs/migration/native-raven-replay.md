# Preserve the replay binary across the Raven CLI migration

## Failure and baseline evidence

At Noko `13aa839b9a406b308f782f8afa7c5d92c0a32a41` the checks depend on a private script. The product and its expected transitions are unchanged. Both the vendor path and the checkout link `quint-odin` lead to the same file. Its removal breaks 34 commands before any replay can run, including the two commands expected to reject a trace for specific reasons. Two instructions would also send a developer to a missing file.

The complete foreground probe log is embedded here in `docs/migration/native-raven-replay.md`. These are local Git object and source probes, with no checkout switch or runtime suite. Empty output is indicated explicitly.

```text
git -C vendor/raven cat-file -e HEAD:quint-odin/shrink.py
(empty, exit 0)
git -C vendor/raven cat-file -e e76cd54ea06e16ae5833a13e4af3f0ca466cb51a:quint-odin/shrink.py
fatal: path 'quint-odin/shrink.py' exists on disk, but not in 'e76cd54ea06e16ae5833a13e4af3f0ca466cb51a'
(exit 128)
! git grep -qF 'quint-odin/shrink.py' -- 'tests/*.py' odin/workboard/design.md
(empty, exit 1)
```

A read-only design inventory compared each Python helper occurrence with the locations below and the sealed command with the ordered slice checks. Complete stdout was `34 30` (calls, tasks), empty stderr, exit 0. This section is the complete design probe log.

Repeat the last source inspection on the implementation and sealed tree. Require exit 0 from the negation with no Git errors, and account for all 34 replacements below. The object probes document the dependency transition and should remain unchanged. There is no observed current-pin runtime failure. A successful old script run could not establish compatibility with its removal.

Keep `vendor/raven` at `15dfed5a8bc4a1f932357a1de2b3c5ca445a7133`. No upstream fix is required. At this revision `cli/quint.odin:188–221` forwards explicit arguments to the helper. Without `--runner` it enters `run_with_runner` (45–89), builds the selected package (default `replay`) and supplies its own binary. Keeping only the environment variable risks measuring another program. At the future revision above, `cli/quint.odin:164–194` dispatches explicit operands directly to `cli/shrink.odin:409–427` and still builds in implicit mode. Only the dependent pin slice changes the gitlink, bootstrap and task graph.

## Invariant and implementation

For a fixed deterministic replay that stops at its first divergence at zero-based step k, all prefixes through k states pass and every longer prefix fails there. Thus the shortest witness consists of exactly the first k+1 states, including init. Preserve the input's action, kind and specific observable discrepancy. A clean implementation must accept a valid minimized model witness. A deliberately incorrect expected value in negative.py must still fail on the ordinary runner. A passing trace or a runner failure without a valid step diagnostic cannot establish a witness.

The old `quint-odin/shrink.py:207–255` and future `cli/shrink.odin:309–401` double-probe prefixes, require agreement, reject malformed failures, bisect, confirm the last step and matching action/kind, then publish exclusively. The harness remains responsible for checking the intended field and values. No change to algorithms, models, production packages, proofs, fixtures or expected diagnostics.

For the 30 non-Harness calls replace only the Python launcher, flags and script operand with `ROOT / ".raven" / "raven", "quint", "shrink"`, keep TRACE and OUT in order, and append `"--runner", BIN`. Use the existing argv conversion, including explicit strings for nodecatalog. This binary comes from `mise.toml:145–162`. For the four Harness calls use the absolute checkout alias from `build:cli` (`mise.toml:111–135`), as specified below. Never resolve an ambient raven, rebuild a runner, or invoke a shell.

Every path below is relative to `tests/`. The names denote the local values at that line, including each iteration's freshly built mutant.

| File and original line | TRACE, OUT, BIN |
| --- | --- |
| boardlinks/check.py:224, cache_maintenance/check.py:203, gmail/check.py:546 | failing, minimized, binary |
| instruction/gate.py:163, knowledge/check.py:230, knowledgecli/check.py:195 | failing, minimized, binary |
| memory/check.py:217, memory_retention/check.py:241, nodecatalog/mutants.py:161 | failing, minimized, binary |
| retrieval/check.py:308, searchcli/check.py:186, searchindex/check.py:421 | failing, minimized, binary |
| topiccli/check.py:197, topicdelegation/gate.py:161, topics/check.py:168 | failing, minimized, binary |
| workboard/check.py:164, workdeliverables/model/check.py:229, workhandover/model/check.py:269 | failing, minimized, binary |
| workoperator/check.py:169, worktree/check.py:175 | failing, minimized, binary |
| board_operations/check.py:158 | failing, minimized, mutant |
| knowledge_operations/check.py:160 | witness[0], minimized, mutant |
| knowledgecli/check.py:280 | witnesses[witness], minimized, binary |
| known_faults_tools/check.py:163 | trace, minimized, bypass |
| memory_defaults/check.py:133, memory_records/check.py:159, memory_versions/check.py:129 | traces[witness], minimized, binary |
| searchindex/check.py:577 | original, minimized, binary |
| sessionhandover/check.py:405 | failing, small, binary |
| topic_policy/check.py:124 | failing, minimized, mutated |
| negative.py:36 | bad, short, replay via `raven("raven-quint")`, `"shrink"` |
| stage3_quint_connect.py:115 | failing, short, bad via `QUINT`, `"shrink"` |
| stage3_quint_connect.py:155 | base, h.path("never.json"), kv via the same alias |
| stage3_quint_connect.py:162 | base, h.path("never2.json"), str(crash) via the same alias |

Keep the existing explicit flag once at each Stage 3 site. Retain all env dictionaries including `runner_env` and `RAVEN_RUNNER_BIN` where already present. Do not add it to Stage 3. Preserve cwd, PATH, scratch lifetime, log labels, streams, timeouts, status propagation and failure handling (including nodecatalog's check=True and 900 seconds). Keep `RAVEN_RUN_DIR`, the knowledgecli source replay's three temp variables and `NOKO_TEST_REPLAY_PREFIX=1` in boardlinks, workdeliverables and worktree for partial traces. Keep ordinary and prefix probes distinct. Operator and catalog edits are invocation-only. Retain both knowledgecli loops, their unit controls and regression replays, and both searchindex loops including the old replay comparison and transcript validation.

Replace only the obsolete usage in `tests/service_manifest/model_check.py:17` and `odin/workboard/design.md:51` with `.raven/raven quint shrink TRACE NEW_FILE --runner BIN`, identifying BIN as the actual failing executable. Keep the seed, regression filing and clean replay instructions. These are the only prose edits outside this design.

## Evidence required

* In Stage 3 retain all fresh, tampered, restored and unsupported-schema codegen controls, cleanup, TLC, seeded trace counts, driver errors, checked-in regressions and field checks. For each of counter_cap and kv_keep_expired keep the non-growth assertion, compare shortened states with the exact original prefix, and replay the one-state-shorter nonempty prefix on the same mutant expecting success. Write that probe under the harness directory with original metadata and a valid loop if applicable. Keep the same mismatch on the minimized mutant and success on clean. Preserve the two specific refusal regexes and nonzero exits at lines 152–163. Immediately check each fresh destination is absent (including dangling links) before cleanup. A failure caused by missing tooling must fail the gate.
* Keep known_faults_tools/check.py:134–167 A11–A14 intact. The four-state denial passes clean, init alone passes, missing arguments return 2 and bypass_grant leaves exactly two states. Confirm the two states equal the original prefix, replay clean successfully and confirm bypass fails on the denied action with the same mismatch as the full witness. Capture both streams for those mutant probes as in tests/gmail/check.py:164–176, requiring exit 1, ownership evidence, one trace-specific step 1 STATE_MISMATCH and the status field (line 39). Keep the existing stdout-only sh contract for its other callers. Keep all other gates' original mutation, minimality and clean checks.
* At the old pin exercise successful explicit shrinking under the runner's changed HOME with inherited absolute internal RAVEN_BUILD_ROOT. Verify the checkout .raven physical target is unchanged and no alternate output appeared under private HOME. The old CLI sets RAVEN_PREPARE_CALLBACK, the helper pops it and calls back into builds prepare before creating relative cases (`quint-odin/shrink.py:180–188`, `cli/main.odin:350`). A preparation failure must propagate. Do not inject or bypass the callback. The future CLI prepares directly. Use the Stage 3 successful witness to check placement before and after, without requiring the callback to exist at the new pin.
* Keep `mise.toml:58` aggregate coverage. There is no standalone negative task here. The dependent pin slice must run `tests/negative.py` inside `verify:native-raven-bootstrap` via `mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:native-raven-bootstrap test:quint` in its sealed batch. Require the good trace, step 3 add before and after, exactly four states, unknown action, overflow, empty states, Lean sorry and Quint violation. Record this as deferred until that pin gate runs. Keep its other planned gates and dependency checks.

## Sealed slice verification

Use the inherited internal roots, offline tools and private per-check HOME and TMPDIR/TMP/TEMP from `run_checks.py:273–285,324–356`. Resolve Odin storage before HOME changes. Leave ODIN_CHECK_RELEASE and model skipping unset. Keep existing check modes and execution builds. No live inputs, UI, global changes or external mounts. For a focused implementation probe select only changed gates with `--jobs 1`. Run the following once on the sealed implementation, in the foreground. The explicit Stage 3 task is excluded by `run_checks.py:48–52` from automatic enumeration.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 \
  --report .raven/completion/replay-checks.json \
  verify:check-modes test:quint verify:board-operations verify:board-links \
  verify:cache-maintenance verify:mail-collection verify:instruction-inbox \
  verify:knowledge verify:knowledge-operations verify:knowledge-operator \
  verify:known-faults-tools verify:memory-history verify:legacy-memory \
  verify:memory-records verify:memory-retention verify:record-versions \
  verify:node-catalog verify:retrieval verify:search-operator verify:search-index \
  verify:session-handover verify:topic-repository-policy verify:topic-control \
  verify:topic-delegation verify:topics verify:workboard verify:work-deliverables \
  verify:work-handover verify:work-operator verify:work-tree
```

Retain the final runner exit, finished report, exact clean commit, shared build log and complete per-task paths and statuses. Diagnose failures from the logs, including prerequisite failures. Leave incomplete or blocked gates open. No ledger adjustments. Require independent Completion design and implementation reviews on their respective commits. Recheck affected evidence after merging the paths slice and at the pin. Only the coordinator runs the full integration suite.
