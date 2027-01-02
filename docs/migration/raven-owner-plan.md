# Raven owner plan for Noko

The earlier project inventory found 899 parts, 2 skipped and 102 unresolved
with `raven verify --list`. The bootstrap inventory test checks that Raven
reports unresolved sources. Noko does not yet have a `raven.json`.

## Order of repair

1. Register the 102 unresolved inputs, including invariants, Lean imports,
   trace owners and replay programs. Compare the resulting plan with the
   current scope and keep its negative cases.
2. Move ordinary repeated proofs and type checks to one `raven verify`.
   Preserve individual evidence wherever the timeout, retry, log integrity
   or trace restoration contract still differs.
3. Share test programs for `odin/cmd/noko` first. Then share builds with equal
   packages, compile flags and link inputs. Select tests at runtime.
4. Move tamper and control cases once Raven can describe each fault and
   require the corresponding failure. Preserve anchors, replay and coverage.
5. Move coverage and release work after equivalent gates exist. Migrate
   readers of the compatibility links to `raven home` with their owners.

Raven needs evidence reuse for individual Lean and Quint commands, commands
for tamper and control cases, program reuse with `-vet-packages`, and an SDK
memo directory override. The prior probe compiled twice with `-vet-packages`
and reused the program when the flag was absent.

## Costs

The earlier audit measured 1.85 seconds CPU for a proof with a shared Lean
audit and 6.55–6.84 seconds with an empty audit. On the loaded host this was
3.7 seconds versus 33–36 seconds wall. Use 1.2 seconds CPU per type check,
5–60 seconds wall for simulation and replay, and up to 180 seconds per model
search as planning estimates. Use 5–30 seconds per small Odin compile and
30–120 seconds per product compile until measured. The task times below were
measured under load and overlap with the per-command work.

| Previously measured task | Wall seconds |
| --- | ---: |
| `test:runstore` | 814 |
| `verify:prompt-receipt` | 787 |
| `verify:workflow-http` | 747 |
| `verify:catalog-durable` | 580 |
| `test:runhost` | 436 |
| `verify:progress-cuts` | 402 |
| `test:catalog` | 394 |
| `verify:serve-selection` | 383 |
| `verify:search-operator` | 364 |
| `test:design-gate` | 363 |
| `verify:run-reconcile` | 342 |
| `test:agentusage` | 323 |
| `verify:workboard` | 304 |

## Formal invocations outside project verification

The tracked-file scan covers Python, shell, Odin, TOML and YAML outside
`vendor/` and `docs/`. It found 287 candidate files and
1565 matching lines. The earlier brief used
a narrower count of 255 files. A candidate line contains a Raven Lean/Quint
alias or subcommand, standalone Lean, Lake, Quint, Apalache, TLC or Java tool
tokens, or the `formal.py` or `local_quint` dispatcher. Each matching line is
counted once. Direct project `raven verify` is outside this scan. Source
locations are relative to the checkout. Task mappings follow direct script
references and statically identifiable local imports. A dash means no task
could be attributed statically. The grouping uses file-wide keywords, so
each row is marked **not read** and needs confirmation before migration.
Runtime-generated arguments require review at the dispatch location.

| File | Mise entry points | Tool or dispatch | Group | Estimated cost | Lines |
| --- | --- | --- | --- | --- | --- |
| `mise.toml` | 102 tasks below | Lean/Lake, Quint, checker | tamper, control, coverage, release (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, up to 180 s/search, 5–60 s/replay | 23, 45, 49, 62, 64, 66, 68, 83, 87, 91, 97, 167, 208, 215, 216, 217, 405, 473, 474, 475, 476, 493, 542, 543, 544, 545, 610, 611, 614, 618, 667, 668, 691, 692, 693, 713, 738, 740, 759, 760, 781, 782, 783, 799, 904, 905, 906, 907, 927, 944, 945, 946, 947, 981, 983, 984, 985, 1014, 1034, 1035, 1079, 1127, 1128, 1141, 1142, 1158, 1159, 1223, 1224, 1226, 1350, 1410, 1411, 1412, 1506, 1507, 1508, 1509, 1534, 1602, 1786, 1787, 1788, 1789, 1822, 1991, 1993, 1994, 1995, 2114, 2115, 2116, 2173, 2177, 2179, 2182, 2184, 2260, 2261, 2292, 2371, 2413, 2449, 2450, 2452, 2453, 2540, 2699, 2872, 2924, 3003, 3051, 3052, 3057, 3063, 3089, 3090, 3092, 3097, 3313, 3314, 3315, 3316, 3372, 3374, 3375, 3376, 3593, 3595, 3596, 3597, 3598, 3642, 3661, 3662, 3676, 3715, 3720, 3721, 3780, 3781, 3802, 3807, 3808, 3882, 3883, 3915, 4063, 4065, 4066, 4068, 4112, 4323, 4324, 4325, 4389, 4390, 4391, 4393, 4448, 4449, 4487, 4488, 4514, 4515, 4516, 4517, 4549, 4571, 4572, 4573, 4574, 4580, 4583, 4634, 4635, 4636, 4637, 4676, 4720, 4721, 4722, 4723, 4729, 4813, 4814, 4815, 4816, 4822, 4823, 4825, 4923, 4924, 4925, 5082, 5084, 5085, 5086, 5233, 5386, 5388, 5389, 5391, 5397, 5448, 5449, 5450, 5452, 5546, 5547, 5549, 5551, 5763, 5764, 5765, 5810, 5847, 5849, 5850, 5852, 5858, 5906, 5907, 5908, 5921, 5922, 5923, 5970, 5974, 5976, 5978, 5980, 6158, 6162, 6163, 6165, 6171, 6175, 6176, 6178, 6184, 6236, 6238, 6239, 6346, 6350, 6387, 6389, 6390, 6392, 6438, 6440, 6441, 6443, 6528, 6529, 6530, 6575, 6576, 6577, 6627, 6629, 6630, 6631, 6680, 6682, 6683, 6684, 6734, 6735, 6736, 6842, 6843, 6844, 6938, 6971, 6972, 7011, 7012, 7159, 7160, 7161, 7162, 7193, 7195, 7196, 7198, 7270, 7271, 7272, 7273, 7274, 7275, 7276, 7327, 7328, 7329, 7383, 7384, 7385, 7411, 7412, 7414, 7415, 7456, 7458, 7459, 7460, 7505, 7507, 7508, 7509 |
| `odin/agentpolicy/check.py` | test:agentpolicy | Quint | control, coverage (not read) | 1.2 s CPU/type check, 5–60 s/replay | 159, 163, 167 |
| `odin/agentpolicy/tests/assessment/check.py` | — | Lean/Lake | repeated work (not read) | 1.9 s CPU/proof, 5–60 s/replay | 42, 44 |
| `odin/agentpolicy/tests/clock/check.py` | — | Lean/Lake | repeated work (not read) | 1.9 s CPU/proof, 5–60 s/replay | 18, 19 |
| `odin/agentpolicy/tests/clock_sequence/compare.py` | — | Lean/Lake | repeated work (not read) | 1.9 s CPU/proof, 5–60 s/replay | 18, 19 |
| `odin/agentpolicy/tests/event_bounds/compare.py` | — | Lean/Lake | repeated work (not read) | 1.9 s CPU/proof, 5–60 s/replay | 18, 19 |
| `odin/agentpolicy/tests/stream_bounds/compare.py` | — | Lean/Lake | repeated work (not read) | 1.9 s CPU/proof, 5–60 s/replay | 18, 19 |
| `odin/agentusage/check.py` | test:agentusage | Lean/Lake, Quint | tamper, control, coverage (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 135, 138, 243, 248, 310 |
| `odin/callstep/check.py` | verify:single-step | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 179, 206, 207, 209, 211 |
| `odin/configgraph/check.py` | verify:graphql-configuration | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 105, 110, 117, 131, 132, 134, 136 |
| `odin/consoleview/check.py` | verify:console-observation | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 124, 142, 145, 147, 149 |
| `odin/controlsession/check.py` | verify:graphql-control | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 90, 102, 103, 104, 106, 108, 189, 192 |
| `odin/controlsession/rerun_check.py` | verify:graphql-rerun | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 114, 119, 142, 143, 144, 146, 148, 228, 231 |
| `odin/diffgraph/check.py` | verify:graphql-diff | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 129, 140, 168, 169, 170, 172, 174 |
| `odin/doctorstorage/check.py` | verify:doctor-storage | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 71, 95, 96, 98 |
| `odin/envlive/check.py` | verify:environment-live | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 102, 125, 126, 128 |
| `odin/eventhistory/check.py` | verify:event-reply-reads | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 115, 152, 153, 155, 157 |
| `odin/eventquery/tests/replay_mutants.py` | verify:graphql-events | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 6, 78 |
| `odin/eventschedules/check.py` | verify:event-schedules | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 113, 138, 141, 143, 145 |
| `odin/eventstore/check.py` | verify:event-delivery | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 140, 172, 173, 175, 177 |
| `odin/eventvalidation/check.py` | verify:event-validation | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 128, 164, 165, 167, 169 |
| `odin/flowapi/check.py` | test:flowapi | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 220, 221, 222, 224, 226, 320, 323, 325, 1104 |
| `odin/flowplan/check.py` | test:flowplan | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 49 |
| `odin/flowrun/check.py` | test:flowrun | Lean/Lake, Quint | tamper, control, coverage, release (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 178, 181, 188, 193, 206, 210, 214, 562 |
| `odin/flowrun/tests/replay_review_gate.py` | test:review-gate | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 22, 51, 57, 83, 88 |
| `odin/flowrun/window_replay/check.py` | — | Lean/Lake, Quint | tamper, control, coverage (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 20, 261, 322, 328, 329, 330, 335, 344 |
| `odin/gcsweep/check.py` | verify:gc-sweep | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 82, 111, 112, 114 |
| `odin/gcsweep/remove/check.py` | verify:gc-delete | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 297, 465, 466, 476, 485 |
| `odin/instances/check.py` | verify:workflow-instances | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 113, 150, 151, 153, 155 |
| `odin/instances/patch_check.py` | verify:instance-console | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 50, 53, 54, 56, 58 |
| `odin/launchgate/check.py` | verify:graphql-launch | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 83, 98, 99, 100, 102, 104, 197, 200 |
| `odin/localweb/check.py` | verify:web-bootstrap | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 435, 436, 459, 460, 462, 495, 496, 498 |
| `odin/loopviews/check.py` | verify:graphql-loop-views | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 104, 124, 137, 166, 167, 168, 170, 172 |
| `odin/managerpolicy/check.py` | verify:manager-control | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 89, 102, 103, 104, 106, 108 |
| `odin/modelquery/tests/replay_mutants.py` | verify:graphql-models | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 6, 98 |
| `odin/modelswitch/tests/profile_replay_check.py` | — | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 5, 32, 36 |
| `odin/modelswitch/tests/replay_check.py` | — | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 4, 27, 31 |
| `odin/occurrence/check.py` | verify:event-occurrence | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 148, 170, 171, 173, 175 |
| `odin/operator/tests/quint_check.py` | verify:discovery | Quint | control, coverage (not read) | 1.2 s CPU/type check, 5–60 s/replay | 41, 42, 68, 69, 70, 72 |
| `odin/pdfcli/tests/outline_mutation.py` | verify:pdf-outline | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 7 |
| `odin/pdfinspect/tests/mutation.py` | verify:pdf-inspection | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 7 |
| `odin/pdfwrite/tests/mutants.py` | verify:pdf-write | Quint | control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 6 |
| `odin/placement/replay/check.py` | verify:worker-placement | Lean/Lake, Quint | tamper, control, coverage (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 19, 252, 308, 314, 315, 316, 321, 330 |
| `odin/placement/replay/lease.py` | verify:worker-placement | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 107, 111, 114, 117, 123, 125 |
| `odin/planhost/check.py` | test:planhost | Lean/Lake, Quint | tamper, control, coverage (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 151, 154, 161, 169, 190, 196, 200 |
| `odin/recovery/check.py` | verify:recovery | Lean/Lake, Quint | tamper, control, coverage (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 82, 95, 100, 108 |
| `odin/rerunevidence/check.py` | verify:rerun-evidence | Lean/Lake | control (not read) | 1.9 s CPU/proof, 5–60 s/replay | 77 |
| `odin/rerunevidence/model_check.py` | verify:rerun-evidence | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 88, 89, 91, 93 |
| `odin/runhost/check.py` | test:runhost | Lean/Lake, Quint | tamper, control, coverage, release (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 123, 137, 593, 595, 632, 633, 638, 898, 900 |
| `odin/runhost/plan_question_gate.py` | — | Lean/Lake, Quint | tamper, control, coverage (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 10, 67, 77, 83, 86, 90 |
| `odin/runhost/prompt_check.py` | verify:prompt-receipt | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 106 |
| `odin/runhost/prompt_turns_check.py` | verify:prompt-turns | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 76 |
| `odin/runprogress/check.py` | — | Lean/Lake, Quint | tamper, control, coverage (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 87, 145, 147, 152, 178 |
| `odin/runstate/check.py` | test:runstate | Lean/Lake, Quint | tamper, control, coverage (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 51, 55 |
| `odin/runstate/family_check.py` | verify:run-family | Lean/Lake, Quint | tamper, control, coverage (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 154, 155, 158 |
| `odin/runstate/family_coverage.py` | verify:run-family | Quint | control, coverage (not read) | 1.2 s CPU/type check, 5–60 s/replay | 72 |
| `odin/runstate/prompt_check.py` | verify:prompt-park | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 79 |
| `odin/runstate/reconcile_check.py` | verify:run-reconcile | Quint | tamper, control, coverage, release (not read) | 1.2 s CPU/type check, 5–60 s/replay | 137, 138, 204 |
| `odin/runstate/tests/review_persist_check.py` | verify:review-persist | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 169, 191, 205, 206, 209, 217 |
| `odin/runstate/tests/review_targets_check.py` | verify:review-targets | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 123, 141, 154, 155, 156, 164 |
| `odin/runstate/trace_coverage.py` | test:runstate | Quint | control, coverage (not read) | 1.2 s CPU/type check, 5–60 s/replay | 56 |
| `odin/runstate/wait_check.py` | — | Lean/Lake, Quint | tamper, control, coverage (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 11, 96, 105, 112, 118, 121, 127 |
| `odin/runstore/check.py` | test:runstore | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 198, 200, 201, 207 |
| `odin/runstore/tests/publication_link.py` | test:runstore | Quint | repeated work (not read) | 1.2 s CPU/type check, 5–60 s/replay | 6 |
| `odin/runtimesession/check.py` | verify:graphql-runtime | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 83, 95, 96, 97, 99, 101, 178 |
| `odin/servicekeys/check.py` | verify:service-keys | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 145, 167, 168, 170, 172, 174 |
| `odin/servingadmission/check.py` | verify:service-generation | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 130, 146, 147, 151, 153, 155 |
| `odin/sessiondiff/check.py` | verify:session-diff | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 75, 87, 88, 90, 92 |
| `odin/sessiondirectory/tests/replay_mutants.py` | — | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 6 |
| `odin/sessionreport/tests/replay_mutants.py` | verify:session-reports | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 6 |
| `odin/sessionsnapshot/tests/replay_mutants.py` | verify:graphql-session-snapshot | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 6 |
| `odin/sessionview/tests/replay_mutants.py` | verify:graphql-session-views | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 6 |
| `odin/storagecompact/check.py` | verify:storage-compact | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 70, 87, 88, 90 |
| `odin/workcontrol/check.py` | verify:graphql-work-control | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 103, 118, 135, 136, 137, 139, 141, 222, 225 |
| `odin/workdetail/check.py` | verify:graphql-work-detail | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 92, 102, 137, 138, 139, 141, 143 |
| `odin/workflowcopy/check.py` | verify:workflow-copy | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 264, 287, 288, 290, 292 |
| `odin/workgraph/check.py` | verify:graphql-work | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 82, 93, 111, 112, 113, 115, 117 |
| `scripts/check-noko.sh` | test:adapter, test:aicli, test:cliargs, test:flowgraph, test:pdfcli | Quint | tamper (not read) | 1.2 s CPU/type check, 5–60 s/replay | 20, 21, 30, 32, 38, 50, 56, 71, 91, 92 |
| `scripts/local_quint.py` | verify:retrieval, verify:search-index, verify:search-operator | Quint, checker | control (not read) | 1.2 s CPU/type check, up to 180 s/search, 5–60 s/replay | 1, 10, 96, 318 |
| `scripts/migration/durable.py` | — | Lean/Lake | tamper, control, coverage (not read) | 1.9 s CPU/proof | 146 |
| `scripts/migration/features.py` | — | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check | 76, 77, 605, 606, 607 |
| `scripts/migration/formal.py` | test:agentquota, test:agentusage, test:catalog, test:codex-route, test:flowplan, test:review-gate, test:runhost, test:runstate, test:runstore, test:usage-route, verify:app-instances, verify:app-runs, verify:app-shell, verify:app-workflows, verify:calendar, verify:catalog-durable, verify:catalog-lifecycle, verify:command-steps, verify:configuration-owner, verify:configuration-profiles, verify:connector-base, verify:container-steps, verify:data-steps, verify:delegate-agents, verify:discovery, verify:dynamic-fanout, verify:events-agents, verify:gdocs-write, verify:git-steps, verify:gmail-write, verify:google-auth, verify:graphql-events, verify:graphql-models, verify:graphql-operations, verify:graphql-runtime-catalog, verify:graphql-session-mutations, verify:graphql-session-snapshot, verify:graphql-session-views, verify:home-assistant, verify:http-models, verify:http-turns, verify:instance-agents, verify:knowledge, verify:legacy-profile, verify:legacy-sessioncli, verify:local-cursor, verify:local-plugin-lifecycle, verify:localconfig, verify:matrix, verify:model-discovery, verify:model-list, verify:native-raven-bootstrap, verify:node-catalog, verify:notion-write, verify:pdf-inspection, verify:pdf-outline, verify:pdf-write, verify:plugin-exec-acquire, verify:plugin-steps, verify:prompt-admission, verify:prompt-park, verify:prompt-receipt, verify:prompt-route, verify:prompt-turns, verify:protocol-routes, verify:providers, verify:public-workflow, verify:research-mesh, verify:root-result, verify:routines, verify:run-defaults, verify:run-family, verify:run-identity, verify:sandbox-run, verify:schedules, verify:service-manifest, verify:service-records, verify:session-activity, verify:session-activity-delivery, verify:session-command-parity, verify:session-directory, verify:session-events, verify:session-maintenance, verify:session-reports, verify:single-node-execution, verify:specialist-serve, verify:standalone-profiles, verify:state-steps, verify:step-combinations, verify:task-handover-packets, verify:web-fetch, verify:workboard, verify:workflow-calls, verify:workflow-convert, verify:workflow-copy, verify:workflow-usage | Lean/Lake, Quint, checker | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, up to 180 s/search, 5–60 s/replay | 112, 308, 309, 313, 328, 334 |
| `scripts/migration/run_checks.py` | test:agentquota, test:agentusage, test:catalog, test:codex-route, test:flowplan, test:review-gate, test:runhost, test:runstate, test:runstore, test:usage-route, verify:app-instances, verify:app-runs, verify:app-shell, verify:app-workflows, verify:calendar, verify:catalog-durable, verify:catalog-lifecycle, verify:command-steps, verify:configuration-owner, verify:configuration-profiles, verify:connector-base, verify:container-steps, verify:data-steps, verify:delegate-agents, verify:discovery, verify:dynamic-fanout, verify:events-agents, verify:gdocs-write, verify:git-steps, verify:gmail-write, verify:google-auth, verify:graphql-events, verify:graphql-models, verify:graphql-operations, verify:graphql-runtime-catalog, verify:graphql-session-mutations, verify:graphql-session-snapshot, verify:graphql-session-views, verify:home-assistant, verify:http-models, verify:http-turns, verify:instance-agents, verify:knowledge, verify:legacy-profile, verify:legacy-sessioncli, verify:local-cursor, verify:local-plugin-lifecycle, verify:localconfig, verify:matrix, verify:model-discovery, verify:model-list, verify:native-raven-bootstrap, verify:node-catalog, verify:notion-write, verify:pdf-inspection, verify:pdf-outline, verify:pdf-write, verify:plugin-exec-acquire, verify:plugin-steps, verify:prompt-admission, verify:prompt-park, verify:prompt-receipt, verify:prompt-route, verify:prompt-turns, verify:protocol-routes, verify:providers, verify:public-workflow, verify:research-mesh, verify:root-result, verify:routines, verify:run-defaults, verify:run-family, verify:run-identity, verify:sandbox-run, verify:schedules, verify:service-manifest, verify:service-records, verify:session-activity, verify:session-activity-delivery, verify:session-command-parity, verify:session-directory, verify:session-events, verify:session-maintenance, verify:session-reports, verify:single-node-execution, verify:specialist-serve, verify:standalone-profiles, verify:state-steps, verify:step-combinations, verify:task-handover-packets, verify:web-fetch, verify:workboard, verify:workflow-calls, verify:workflow-convert, verify:workflow-copy, verify:workflow-usage | Lean/Lake, Quint, checker | control, release (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, up to 180 s/search | 481 |
| `scripts/migration/test_features.py` | — | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check | 195, 196 |
| `scripts/migration/test_formal.py` | — | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 35, 144 |
| `scripts/migration/test_proof_real.py` | — | Lean/Lake | control, coverage (not read) | 1.9 s CPU/proof | 47 |
| `scripts/migration/test_proof_roles.py` | — | Lean/Lake | control (not read) | 1.9 s CPU/proof | 126 |
| `scripts/migration/verify.py` | — | Quint | coverage (not read) | 1.2 s CPU/type check, 5–60 s/replay | 47, 48, 50, 84, 85 |
| `scripts/raven-setup.py` | build:raven, builds:migrate, builds:prepare, noko:raven-bootstrap, raven:checkout | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check | 24 |
| `scripts/verify-design.sh` | test:agentquota, test:catalog, test:flowapi, test:flowplan, test:runhost, test:runstate, test:runstore | Lean/Lake | repeated work (not read) | 1.9 s CPU/proof, 5–60 s/replay | 72, 73, 75 |
| `scripts/watch-proof.sh` | — | Lean/Lake | repeated work (not read) | 1.9 s CPU/proof | 49, 53 |
| `tests/_port_base_common.py` | test, test:itf, test:quint, verify:native-raven-bootstrap | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check | 50 |
| `tests/agent_usage_settlement/check.py` | test:agentusage | Quint | control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 82, 86, 96 |
| `tests/agenthook/gate.py` | verify:agent-hook-events | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 124, 145, 146, 153, 158 |
| `tests/answer_cross/check_model.py` | verify:answer-cross | Lean/Lake, Quint | tamper, control, coverage (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 70, 79, 91, 94, 98 |
| `tests/anydoc/check.py` | verify:anydoc | Lean/Lake, Quint | tamper, control, coverage (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 264, 787, 788, 855, 856, 863, 892 |
| `tests/anydoc/office_check.py` | verify:office-read | Lean/Lake | tamper, control (not read) | 1.9 s CPU/proof, 5–60 s/replay | 308, 309 |
| `tests/app_instances/gate.py` | verify:app-instances | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 176, 178 |
| `tests/app_shell/check.py` | verify:app-instances, verify:app-shell, verify:app-topics | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 166 |
| `tests/app_shell/checks_test.py` | verify:app-shell | Quint | tamper, control (not read) | 1.2 s CPU/type check | 864, 2432 |
| `tests/auth_users/gate.py` | verify:auth-users | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 120, 144, 145, 147, 149, 151 |
| `tests/board_operations/check.py` | verify:board-operations | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 98, 103, 120, 121, 128, 158 |
| `tests/boardlinks/check.py` | verify:board-links | Lean/Lake, Quint | tamper, control, coverage (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 123, 174, 175, 183, 224 |
| `tests/cache_maintenance/check.py` | verify:cache-maintenance | Lean/Lake, Quint | control, coverage (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 138, 169, 170, 180, 203 |
| `tests/calendar/check.py` | — | Quint | control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 709 |
| `tests/catalog_admission/proof_check.py` | verify:catalog-admission | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 158, 236, 238, 271 |
| `tests/catalog_durable/model_check.py` | verify:catalog-durable | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 241, 303, 306 |
| `tests/catalog_lifecycle/gate.py` | verify:catalog-lifecycle | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 69, 86 |
| `tests/claim_transfer/check.py` | verify:claim-transfer | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 121, 138, 139, 141, 143 |
| `tests/cli_verification/durable_plan.sh` | — | Lean/Lake, Quint | repeated work (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check | 23, 24 |
| `tests/cli_verification/durable_routes.sh` | — | Lean/Lake, Quint | repeated work (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 17, 19, 20, 21 |
| `tests/cli_verification/launch_profiles.sh` | — | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 26, 28, 29, 30, 36, 37, 40, 44, 45 |
| `tests/cli_verification/model_switch.sh` | — | Lean/Lake, Quint | repeated work (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 13, 15, 16, 17 |
| `tests/codex_route/replay.py` | test:codex-route | Quint | tamper (not read) | 1.2 s CPU/type check, 5–60 s/replay | 28 |
| `tests/command_steps/check.py` | verify:command-steps | Lean/Lake | tamper, control (not read) | 1.9 s CPU/proof, 5–60 s/replay | 194 |
| `tests/command_steps/controls_check.py` | verify:command-steps | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 347, 823 |
| `tests/command_steps/mutations.py` | verify:command-steps | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 204, 241, 369, 397 |
| `tests/configtoml/replay_check.py` | verify:legacy-profile | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 36, 40 |
| `tests/configuration_profiles/replay_check.py` | verify:configuration-profiles | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 39, 43 |
| `tests/connector_base/check.py` | verify:connector-base | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 731, 741, 743, 746 |
| `tests/connectorhost/check.py` | verify:connector-host | Lean/Lake, Quint | tamper, control, coverage (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 157, 163, 177, 207, 208, 216, 223, 292 |
| `tests/container_ops/check.py` | verify:container-ops | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 86, 106, 107, 111 |
| `tests/container_steps/mutations.py` | verify:container-steps | Quint | tamper (not read) | 1.2 s CPU/type check, 5–60 s/replay | 42 |
| `tests/containerregistry/check.py` | verify:container-registry | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 89, 138, 139, 143 |
| `tests/default_root/check.py` | verify:default-root | Lean/Lake | control, release (not read) | 1.9 s CPU/proof, 5–60 s/replay | 104 |
| `tests/definition_cli/check.py` | verify:workflow-definition-cli | Quint | control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 89, 90, 92 |
| `tests/definition_edits/check.py` | verify:definition-edits | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 76, 85, 159, 160, 162 |
| `tests/definition_history/check.py` | verify:definition-history | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 150, 151, 153 |
| `tests/definition_retention/check.py` | verify:definition-edits | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 90, 91, 93 |
| `tests/derived_finalize/check.py` | verify:derived-finalize | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 734, 739, 760, 761, 769 |
| `tests/device_approve/check.py` | verify:device-approve | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 168, 169, 173, 180 |
| `tests/direct_run/check.py` | verify:direct-run | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 164, 167, 191, 192, 194, 196, 206, 207, 209 |
| `tests/documentcli/check.py` | verify:document-operator | Lean/Lake, Quint | control, coverage, release (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 643, 647, 651, 675, 676, 684, 690, 763 |
| `tests/durable_plan/export_traces.py` | — | Quint | repeated work (not read) | 1.2 s CPU/type check, 5–60 s/replay | 92, 94, 106 |
| `tests/durable_routes/replay_check.py` | — | Quint | control, coverage (not read) | 1.2 s CPU/type check, 5–60 s/replay | 72, 75, 83 |
| `tests/durable_window/model_check.py` | — | Lean/Lake, Quint | tamper, control, coverage (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 27, 302, 345, 346, 347, 352, 361, 489, 501, 502, 507 |
| `tests/event_reconcile/proofs/check.py` | verify:event-reconcile | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 12, 14, 138, 178, 198, 199, 202, 204 |
| `tests/event_schedules/preview.py` | — | Lean/Lake, Quint | repeated work (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 324, 325, 326, 328 |
| `tests/events_agents/check.py` | verify:events-agents | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 650, 660, 665, 667 |
| `tests/events_emit_serve/check.py` | verify:events-emit-serve | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 1241, 1257, 1264, 1297, 1298, 1300, 1302, 1338, 1339, 1341, 1343, 1368, 1378, 1387, 1392, 1393, 1395 |
| `tests/git_finalize/check.py` | verify:git-finalize | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 115, 119, 139, 140, 148, 163 |
| `tests/gmail/check.py` | verify:mail-collection | Lean/Lake, Quint | tamper, control, coverage (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 546, 574, 746, 751, 757, 793, 794, 800 |
| `tests/google_auth/check.py` | verify:google-auth | Quint | control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 1221 |
| `tests/google_docs/write_check.py` | — | Lean/Lake | control (not read) | 1.9 s CPU/proof, 5–60 s/replay | 684 |
| `tests/graphql_admin_configuration/gate.py` | verify:configuration-admin | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 110, 161, 164, 166, 168, 218, 220 |
| `tests/graphql_answer_task/check.py` | verify:graphql-answer-task | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 100, 105, 107, 108, 112 |
| `tests/graphql_catalog_roots/proof_check.py` | verify:graphql-catalog-roots | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 57, 60, 62, 79 |
| `tests/graphql_console_inventory/check.py` | verify:graphql-console-inventory | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 108, 116, 117, 119, 121 |
| `tests/graphql_definition_contracts/check.py` | verify:graphql-definition-contracts | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 74, 75, 77 |
| `tests/graphql_dispatch/check.py` | verify:graphql-public-dispatch | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 91, 118, 119, 121 |
| `tests/graphql_document/check.py` | verify:graphql-document | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 150, 241, 242, 244, 246 |
| `tests/graphql_manager/check.py` | verify:graphql-manager | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 75, 111, 112, 114, 116 |
| `tests/graphql_operations/check.py` | verify:graphql-operations | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 548, 550 |
| `tests/graphql_public_catalog/check.py` | verify:graphql-public-catalog | Quint | control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 74, 75, 77, 85 |
| `tests/graphql_public_config/check.py` | verify:graphql-public-config | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 82, 108, 109, 111 |
| `tests/graphql_public_console/check.py` | verify:graphql-public-console | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 89, 106, 132, 133, 135 |
| `tests/graphql_public_sessions/check.py` | verify:graphql-public-sessions | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 110, 119, 125, 126, 128, 135 |
| `tests/graphql_session_manager/check.py` | verify:graphql-session-manager-cli | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 76, 106, 107, 109, 111 |
| `tests/graphql_web_host/check.py` | verify:graphql-web-host | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 86, 112, 113, 115 |
| `tests/hook_intake/proofs/check.py` | — | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 175, 185, 186, 188, 190 |
| `tests/http_models/check.py` | — | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 193, 492, 501 |
| `tests/http_turns/replay.py` | verify:http-turns | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 101 |
| `tests/httpgrant/host_check.py` | verify:workflow-http | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 42, 144, 251 |
| `tests/httpgrant/model_check.py` | — | Quint | tamper, control, coverage (not read) | 1.2 s CPU/type check, 5–60 s/replay | 296, 303, 304, 314, 340 |
| `tests/instance_execution/check.py` | verify:workflow-instances | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 200, 235, 236, 238, 240 |
| `tests/instance_graphql_legacy/check.py` | verify:instance-graphql-legacy | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 102, 120, 121, 123 |
| `tests/instruction/gate.py` | verify:instruction-inbox | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 119, 133, 134, 144, 162 |
| `tests/job_record.py` | verify:matrix | Quint | repeated work (not read) | 1.2 s CPU/type check | 17 |
| `tests/knowledge/check.py` | verify:knowledge | Lean/Lake, Quint | control, coverage (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 156, 206, 207, 214, 230 |
| `tests/knowledge_operations/check.py` | verify:knowledge-operations | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 123, 134, 135, 141, 160 |
| `tests/knowledgecli/check.py` | verify:knowledge-operator | Lean/Lake, Quint | tamper, control, coverage (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 130, 162, 163, 170, 195, 248, 249, 257, 282 |
| `tests/known_faults_tools/check.py` | verify:known-faults-tools | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 142, 179 |
| `tests/known_faults_tools/mutations.py` | verify:known-faults-tools | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 65 |
| `tests/launch_profiles/authority_replay_check.py` | — | Quint | control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 150, 166 |
| `tests/launch_profiles/history_replay_check.py` | — | Quint | control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 153, 175 |
| `tests/local_cursor/replay.py` | verify:local-cursor | Quint | tamper, control, coverage (not read) | 1.2 s CPU/type check, 5–60 s/replay | 65 |
| `tests/local_package_contracts/gate.sh` | verify:local-package-contracts | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 22, 23, 24, 25, 35, 36, 37, 39 |
| `tests/localconfig/replay_check.py` | verify:localconfig | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 36, 40 |
| `tests/loop_baseline/check.py` | verify:loop-baseline | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 179, 180, 183, 185, 190, 223, 224, 227, 230, 235 |
| `tests/loop_cli/check.py` | verify:loop-cli | Lean/Lake, Quint | control, release (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 114, 119, 120, 122, 124 |
| `tests/loop_ops/check.py` | verify:loop-ops | Lean/Lake, Quint | control, release (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 101, 119, 120, 122, 124 |
| `tests/matrix/check.py` | verify:matrix | Quint | control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 235, 237, 244 |
| `tests/memory/check.py` | verify:memory-history | Lean/Lake, Quint | control, coverage (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 139, 180, 181, 191, 217 |
| `tests/memory/snapshot_check.py` | verify:memory-snapshots | Lean/Lake | control (not read) | 1.9 s CPU/proof, 5–60 s/replay | 135 |
| `tests/memory_defaults/check.py` | verify:legacy-memory | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 93, 102, 103, 114, 133 |
| `tests/memory_records/check.py` | verify:memory-records | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 113, 132, 133, 144, 159 |
| `tests/memory_retention/check.py` | verify:memory-retention | Lean/Lake, Quint | tamper, control, coverage (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 161, 203, 204, 214, 241 |
| `tests/memory_versions/check.py` | verify:record-versions | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 88, 104, 105, 116, 131, 140, 142, 143, 148 |
| `tests/mesh_drone_ops/check.py` | verify:mesh-drone-ops | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 102, 111, 114, 121 |
| `tests/meshlocal/check.py` | verify:mesh-local | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 92, 123, 126, 133 |
| `tests/model_discovery/replay_check.py` | verify:model-discovery | Quint | control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 58, 59, 60, 62 |
| `tests/model_list/replay_check.py` | verify:model-list | Quint | control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 71, 72, 73, 75 |
| `tests/monitor_usage/check.py` | verify:monitor-usage | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 142, 149, 153, 155 |
| `tests/native_raven/bootstrap.py` | verify:native-raven-bootstrap | Lean/Lake, Quint, checker | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, up to 180 s/search | 23, 279, 714, 922, 938, 939, 942, 990, 1004, 1006 |
| `tests/native_raven/dependency.py` | verify:native-raven-dependency | Lean/Lake | control (not read) | 1.9 s CPU/proof | 91 |
| `tests/negative.py` | test, verify:native-raven-bootstrap | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 37, 56, 66 |
| `tests/node_policy/barriers.py` | — | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 135 |
| `tests/nodecatalog/mutants.py` | verify:node-catalog | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 161 |
| `tests/notion_write/cases.py` | verify:notion-write | Lean/Lake | tamper, control (not read) | 1.9 s CPU/proof, 5–60 s/replay | 1426, 1581, 1599, 1616 |
| `tests/notion_write/checkpoint_model.py` | verify:notion-write | Quint | control, coverage (not read) | 1.2 s CPU/type check, 5–60 s/replay | 72, 74, 81 |
| `tests/operator_gaps/check.py` | verify:operator-gaps | Quint | control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 69, 70, 72 |
| `tests/package_lifecycle/gate.sh` | verify:package-lifecycle | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 11, 12, 13, 15 |
| `tests/package_publish/gate.sh` | verify:package-publish | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 18, 19, 20, 22 |
| `tests/package_store/gate.sh` | verify:package-store-sync | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 14, 15, 16, 17, 18, 19, 20, 22 |
| `tests/parallel/check.py` | verify:parallel-checks | Lean/Lake | tamper, control, release (not read) | 1.9 s CPU/proof | 641 |
| `tests/partial_budget/check.py` | verify:partial-budget | Lean/Lake, Quint | control, coverage (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 149, 167, 172, 187 |
| `tests/plugin_local_lifecycle/replay_check.py` | verify:local-plugin-lifecycle | Quint | control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 35, 39 |
| `tests/plugin_owner_policy/check.py` | verify:plugin-owner-policy | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 735, 739, 766, 768, 778, 800, 802, 812 |
| `tests/pluginregistry/replay_check.py` | verify:local-plugin-lifecycle | Quint | control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 33, 37 |
| `tests/progress_cuts/gate.py` | verify:progress-cuts | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 73, 86, 90, 95, 100 |
| `tests/prompt_route/check.py` | verify:prompt-route | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 145, 149, 242, 263 |
| `tests/protocol_routes/replay.py` | verify:protocol-routes | Quint | tamper, coverage (not read) | 1.2 s CPU/type check, 5–60 s/replay | 60 |
| `tests/provider_transport/gate/run.py` | verify:provider-transport | Lean/Lake, Quint | control, release (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 144, 145, 146, 152, 158, 163, 202, 204, 205, 209, 228, 368 |
| `tests/provider_transport/replay.py` | — | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 13, 518, 522, 541, 543, 578, 582, 584 |
| `tests/providers/replay_check.py` | verify:providers | Quint | control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 60, 61, 62, 64 |
| `tests/quotacli/check.py` | verify:quota-operator | Lean/Lake, Quint | control, coverage (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 132, 136, 158, 159, 167, 181 |
| `tests/rerun_blocker/check.py` | verify:rerun-blocker | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 66, 76, 105, 106, 108, 110 |
| `tests/research/gate.py` | verify:research-threads | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 78, 79, 89, 108, 109, 119, 122, 216, 220, 222, 226, 270, 271, 281 |
| `tests/research_mesh/policy_checks.py` | — | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 58, 59, 60, 62 |
| `tests/retrieval/check.py` | verify:retrieval | Lean/Lake, Quint, checker | tamper, control, coverage (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, up to 180 s/search, 5–60 s/replay | 22, 111, 192, 193, 194, 263, 264, 271, 308 |
| `tests/retrieval/test_parallel_quint.py` | — | Quint, checker | control (not read) | 1.2 s CPU/type check, up to 180 s/search | 1, 27, 75, 81, 83, 89, 143, 214, 664 |
| `tests/review_skip/check.py` | verify:review-skip | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 149, 173, 183, 184, 185, 193 |
| `tests/routine/replay_mutants.py` | verify:routines | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 6 |
| `tests/run_defaults/check.py` | verify:run-defaults | Quint | control, release (not read) | 1.2 s CPU/type check, 5–60 s/replay | 160 |
| `tests/sandbox_run/check.py` | — | Quint | control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 650 |
| `tests/schedules/check.py` | verify:schedules | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 612, 622, 627, 629 |
| `tests/searchcli/check.py` | verify:search-operator | Lean/Lake, Quint, checker | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, up to 180 s/search, 5–60 s/replay | 36, 117, 118, 119, 144, 145, 152, 186 |
| `tests/searchindex/check.py` | verify:search-index | Lean/Lake, Quint, checker | tamper, control, coverage (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, up to 180 s/search, 5–60 s/replay | 34, 294, 304, 363, 364, 380, 392, 421, 587 |
| `tests/service_manifest/model_check.py` | verify:service-manifest | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 17, 301, 303, 336 |
| `tests/service_records/model_check.py` | — | Quint | control (not read) | 1.2 s CPU/type check | 14, 233, 244 |
| `tests/session_activity/replay_mutants.py` | verify:session-activity | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 6 |
| `tests/session_events/replay_check.py` | verify:session-events | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 71, 73, 79, 81 |
| `tests/sessionhandover/check.py` | verify:session-handover | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 137, 340, 341, 354, 363, 364, 405 |
| `tests/specialist_catalog/check.py` | verify:specialist-catalog | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 405, 428, 429, 460, 463, 465 |
| `tests/specialist_lifecycle/check.py` | verify:specialist-lifecycle | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 735, 752, 753, 775, 778, 780 |
| `tests/specialist_serve/check.py` | verify:specialist-serve | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 311, 343, 346, 371 |
| `tests/stage2_itf.py` | test:itf | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 31 |
| `tests/stage3_quint_connect.py` | test:quint | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 26, 95, 102 |
| `tests/standalone_profiles/replay.py` | verify:standalone-profiles | Quint | tamper, control, coverage (not read) | 1.2 s CPU/type check, 5–60 s/replay | 6, 147, 157 |
| `tests/step_combinations/mutations.py` | verify:step-combinations | Quint | tamper (not read) | 1.2 s CPU/type check, 5–60 s/replay | 52 |
| `tests/storage_soko/proofs/check.py` | verify:storage-soko | Lean/Lake, Quint | tamper, control, coverage (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 944, 954, 967, 1003, 1004, 1005, 1007, 1009 |
| `tests/task_attempts/check.py` | verify:task-attempts | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 88, 93, 119, 124 |
| `tests/task_command/check.py` | verify:task-command-parity | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 141, 225, 230, 246, 252, 320, 325, 327 |
| `tests/task_command/replay/latest_record.py` | — | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 58 |
| `tests/task_handover_packets/replay_check.py` | verify:task-handover-packets | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 56, 90 |
| `tests/task_reconcile/check.py` | verify:task-reconcile | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 104, 109, 113, 119 |
| `tests/task_transfer/check.py` | verify:task-transfer | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 66, 72, 74, 80 |
| `tests/terminal_control/check.py` | verify:terminal-control | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 183, 187, 192, 195, 199, 202 |
| `tests/terminal_input/check.py` | verify:terminal-input | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 156, 160, 171, 176, 180, 183 |
| `tests/test_completion/check.py` | verify:specialist-serve, verify:storage-soko | Lean/Lake, Quint | control, release (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 475, 476, 477, 478, 479, 480, 481, 482, 483, 484, 485, 486, 584, 588, 664, 670 |
| `tests/topic_jobs/check.py` | — | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 771, 778, 780 |
| `tests/topic_policy/check.py` | verify:topic-repository-policy | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 83, 99, 100, 108, 124 |
| `tests/topiccli/check.py` | verify:topic-control | Lean/Lake, Quint | control, coverage (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 139, 165, 166, 175, 200, 212, 213, 214, 221, 238 |
| `tests/topicdelegation/gate.py` | verify:topic-delegation | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 124, 135, 136, 146, 164 |
| `tests/topics/check.py` | verify:topics | Lean/Lake, Quint | tamper, control, coverage (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 94, 136, 137, 144, 168 |
| `tests/tui_list/check.py` | verify:tui-list | Quint | control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 127, 130, 134, 137 |
| `tests/tui_topics/check.py` | verify:tui-topics | Quint | control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 159, 162, 166, 169 |
| `tests/turn_proposals/model.py` | — | Lean/Lake, Quint | repeated work (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 20, 24, 25, 34 |
| `tests/usage_route/replay/check.py` | test:usage-route | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 141, 143 |
| `tests/voice/check.py` | verify:voice-input-lifecycle | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 923, 924, 925, 935, 936, 940, 944 |
| `tests/web_actions/check.py` | verify:web-instance-actions | Lean/Lake, Quint | tamper, control, release (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 1235, 1275, 1302, 1303, 1305 |
| `tests/web_auth_accounts/check.py` | verify:web-auth-accounts | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 95, 121, 122, 124 |
| `tests/web_auth_device/gate.py` | verify:web-auth-device | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 95, 129, 130, 132 |
| `tests/web_editor/check.py` | verify:web-editor | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 179, 180, 187, 560, 594, 595, 603 |
| `tests/web_fetch/check.py` | — | Lean/Lake | tamper, control (not read) | 1.9 s CPU/proof, 5–60 s/replay | 504 |
| `tests/web_fetch/collection_verify.py` | — | Lean/Lake, Quint, checker | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, up to 180 s/search, 5–60 s/replay | 14, 58, 59, 64, 70, 81 |
| `tests/web_reads/check.py` | verify:web-console-reads | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 105, 127, 128, 130 |
| `tests/web_settings/check.py` | verify:web-settings | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 110, 134, 135, 137 |
| `tests/window_verification/check.py` | verify:parallel-checks, verify:windows | Lean/Lake | tamper, control, release (not read) | 1.9 s CPU/proof | 65, 125, 181, 209 |
| `tests/window_verification/plan.py` | test:window-quick, verify:durable-window, verify:fanout-window, verify:parallel-checks, verify:windows | Lean/Lake | control (not read) | 1.9 s CPU/proof | 125 |
| `tests/workboard/check.py` | verify:workboard | Lean/Lake, Quint | control, coverage (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 90, 132, 133, 140, 164 |
| `tests/workdeliverables/check.py` | verify:work-deliverables | Lean/Lake | control (not read) | 1.9 s CPU/proof, 5–60 s/replay | 77 |
| `tests/workdeliverables/model/check.py` | — | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 136, 137, 153, 163, 168, 229 |
| `tests/worker_settings/check.py` | verify:worker-settings | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 106, 130, 131, 133 |
| `tests/workflow_activation/proof_check.py` | verify:workflow-activation | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 75, 78, 80, 97 |
| `tests/workflow_cli/check.py` | verify:legacy-workflowcli | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 103, 104, 106 |
| `tests/workflow_consolidation/gate.py` | verify:workflow-consolidation | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 70, 116, 118, 135 |
| `tests/workflow_description/check.py` | verify:workflow-description | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 89, 97, 335, 336, 338, 343, 344, 347 |
| `tests/workflow_draft/check.py` | verify:workflow-draft | Quint | tamper, control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 375, 398, 399, 401 |
| `tests/workflow_library/check.py` | verify:workflow-library | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 109, 124, 143, 146, 150 |
| `tests/workflow_manifest/gate.sh` | verify:workflow-manifest | Lean/Lake, Quint | control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 17, 18, 19, 20 |
| `tests/workflow_register/gate.py` | verify:workflow-register | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 121, 129, 131, 141, 142, 144 |
| `tests/workhandover/check.py` | verify:work-handover | Lean/Lake | tamper, control (not read) | 1.9 s CPU/proof, 5–60 s/replay | 74 |
| `tests/workhandover/model/check.py` | — | Quint | control (not read) | 1.2 s CPU/type check, 5–60 s/replay | 181, 182, 204, 219, 224, 269 |
| `tests/workhandover/publication/check.py` | — | Lean/Lake | tamper, control (not read) | 1.9 s CPU/proof, 5–60 s/replay | 124, 125, 131, 155 |
| `tests/workoperator/check.py` | verify:work-operator | Lean/Lake, Quint | tamper, control (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 118, 135, 136, 145, 169 |
| `tests/worktree/check.py` | verify:work-tree | Lean/Lake, Quint | tamper, control, coverage (not read) | 1.9 s CPU/proof, 1.2 s CPU/type check, 5–60 s/replay | 88, 126, 127, 135, 175 |

### Formal candidate locations in mise

| Task | Lines |
| --- | --- |
| `build` | 45 |
| `model` | 91 |
| `prove` | 83 |
| `replay` | 87 |
| `run` | 49 |
| `test` | 62, 64, 66, 68 |
| `test:agentquota` | 691, 692, 693 |
| `test:agentusage` | 167 |
| `test:catalog` | 781, 782, 783 |
| `test:codex-route` | 208, 215, 216, 217 |
| `test:flowplan` | 667, 668 |
| `test:review-gate` | 759, 760 |
| `test:runhost` | 799 |
| `test:runstate` | 713 |
| `test:runstore` | 738, 740 |
| `test:usage-route` | 904, 905, 906, 907 |
| `verify:app-instances` | 6971, 6972 |
| `verify:app-runs` | 7011, 7012 |
| `verify:app-shell` | 6842, 6843, 6844 |
| `verify:app-workflows` | 6938 |
| `verify:calendar` | 2924 |
| `verify:catalog-durable` | 4112 |
| `verify:catalog-lifecycle` | 5082, 5084, 5085, 5086 |
| `verify:command-steps` | 6575, 6576, 6577 |
| `verify:configuration-owner` | 4389, 4390, 4391, 4393 |
| `verify:configuration-profiles` | 4323, 4324, 4325 |
| `verify:connector-base` | 2260, 2261 |
| `verify:container-steps` | 6734, 6735, 6736 |
| `verify:data-steps` | 6627, 6629, 6630, 6631 |
| `verify:delegate-agents` | 6387, 6389, 6390, 6392 |
| `verify:discovery` | 405 |
| `verify:dynamic-fanout` | 6680, 6682, 6683, 6684 |
| `verify:events-agents` | 5906, 5907, 5908 |
| `verify:gdocs-write` | 2371 |
| `verify:git-steps` | 7327, 7328, 7329 |
| `verify:gmail-write` | 3003 |
| `verify:google-auth` | 2292 |
| `verify:graphql-events` | 473, 474, 475, 476, 493 |
| `verify:graphql-models` | 1506, 1507, 1508, 1509, 1534 |
| `verify:graphql-operations` | 1991, 1993, 1994, 1995 |
| `verify:graphql-runtime-catalog` | 5546, 5547, 5549, 5551 |
| `verify:graphql-session-mutations` | 5448, 5449, 5450, 5452 |
| `verify:graphql-session-snapshot` | 4514, 4515, 4516, 4517, 4549 |
| `verify:graphql-session-views` | 1786, 1787, 1788, 1789, 1822 |
| `verify:home-assistant` | 7411, 7412, 7414, 7415 |
| `verify:http-models` | 2540 |
| `verify:http-turns` | 1410, 1411, 1412 |
| `verify:instance-agents` | 7193, 7195, 7196, 7198 |
| `verify:knowledge` | 1079 |
| `verify:lean` | 97 |
| `verify:legacy-profile` | 6236, 6238, 6239 |
| `verify:legacy-sessioncli` | 6158, 6162, 6163, 6165, 6171, 6175, 6176, 6178, 6184 |
| `verify:local-cursor` | 1223, 1224, 1226 |
| `verify:local-plugin-lifecycle` | 3313, 3314, 3315, 3316 |
| `verify:localconfig` | 1034, 1035 |
| `verify:matrix` | 5810 |
| `verify:model-discovery` | 6346, 6350 |
| `verify:model-list` | 4487, 4488 |
| `verify:node-catalog` | 2173, 2177, 2179, 2182, 2184 |
| `verify:notion-write` | 2872 |
| `verify:pdf-inspection` | 3051, 3052, 3057, 3063 |
| `verify:pdf-outline` | 610, 611, 614, 618 |
| `verify:pdf-write` | 3089, 3090, 3092, 3097 |
| `verify:plugin-exec-acquire` | 5970, 5974, 5976, 5978, 5980 |
| `verify:plugin-steps` | 7383, 7384, 7385 |
| `verify:prompt-admission` | 3676 |
| `verify:prompt-park` | 3642, 3661, 3662 |
| `verify:prompt-receipt` | 3715, 3720, 3721, 3780, 3781 |
| `verify:prompt-route` | 3915 |
| `verify:prompt-turns` | 3802, 3807, 3808, 3882, 3883 |
| `verify:protocol-routes` | 1127, 1128 |
| `verify:providers` | 4448, 4449 |
| `verify:public-workflow` | 2449, 2450, 2452, 2453 |
| `verify:research-mesh` | 6438, 6440, 6441, 6443 |
| `verify:root-result` | 981, 983, 984, 985 |
| `verify:routines` | 3593, 3595, 3596, 3597, 3598 |
| `verify:run-defaults` | 6528, 6529, 6530 |
| `verify:run-family` | 1350 |
| `verify:run-identity` | 4063, 4065, 4066, 4068 |
| `verify:sandbox-run` | 2699 |
| `verify:schedules` | 5921, 5922, 5923 |
| `verify:service-manifest` | 1602 |
| `verify:service-records` | 5233 |
| `verify:session-activity` | 4634, 4635, 4636, 4637, 4676 |
| `verify:session-activity-delivery` | 4720, 4721, 4722, 4723, 4729 |
| `verify:session-command-parity` | 5847, 5849, 5850, 5852, 5858 |
| `verify:session-directory` | 4571, 4572, 4573, 4574, 4580, 4583 |
| `verify:session-events` | 542, 543, 544, 545 |
| `verify:session-maintenance` | 5386, 5388, 5389, 5391, 5397 |
| `verify:session-reports` | 4813, 4814, 4815, 4816, 4822, 4823, 4825 |
| `verify:single-node-execution` | 3372, 3374, 3375, 3376 |
| `verify:specialist-serve` | 5763, 5764, 5765 |
| `verify:standalone-profiles` | 1141, 1142, 1158, 1159 |
| `verify:state-steps` | 7270, 7271, 7272, 7273, 7274, 7275, 7276 |
| `verify:step-combinations` | 7505, 7507, 7508, 7509 |
| `verify:task-handover-packets` | 4923, 4924, 4925 |
| `verify:web-fetch` | 2413 |
| `verify:workboard` | 1014 |
| `verify:workflow-calls` | 7456, 7458, 7459, 7460 |
| `verify:workflow-convert` | 7159, 7160, 7161, 7162 |
| `verify:workflow-copy` | 2114, 2115, 2116 |
| `verify:workflow-usage` | 927, 944, 945, 946, 947 |

## Direct Odin builds and tests

The scan found 1620 explicit `build` or
`test` call patterns across 351 files. The earlier brief estimated
about 303 candidates with a different scope. The scanner accepts shell commands
and argument lists with a literal `odin`, `ODIN` or `compiler` token, then a
literal operation. The groups include visible compile flags on the call line
and exclude output paths. Commands constructed at runtime and flags on
continuation lines must be resolved before sharing a program. A direct Raven
program-store call is already covered and is excluded here.

The 516 direct mise calls comprise 318 builds and 198 tests. The
`odin/cmd/noko` package accounts for 130 of those builds and 30 tests.
This is the first candidate for grouping by the full set of compile inputs.

| Operation | Package or expression | Visible compile flags | Count | Estimated compile | Locations |
| --- | --- | --- | ---: | --- | --- |
| build | `odin/cmd/noko` | `-vet -vet-packages:main` | 100 | 30–120 s | `mise.toml:455`, `mise.toml:486`, `mise.toml:524`, `mise.toml:556`, `mise.toml:889`, `mise.toml:989`, `mise.toml:1032`, `mise.toml:1124`, `mise.toml:1156`, `mise.toml:1219`, `mise.toml:1295`, `mise.toml:1321`, `mise.toml:1372`, `mise.toml:1408`, `mise.toml:1466`, `mise.toml:1488`, `mise.toml:1527`, `mise.toml:1559`, `mise.toml:1623`, `mise.toml:1660`, `mise.toml:1712`, `mise.toml:1748`, `mise.toml:1814`, `mise.toml:1851`, `mise.toml:1945`, `mise.toml:1973`, `mise.toml:2007`, `mise.toml:2191`, `mise.toml:2312`, `mise.toml:2350`, `mise.toml:2391`, `mise.toml:2679`, `mise.toml:2944`, `mise.toml:2981`, `mise.toml:3030`, `mise.toml:3070`, `mise.toml:3102`, `mise.toml:3133`, `mise.toml:3187`, `mise.toml:3235`, `mise.toml:3270`, `mise.toml:3311`, `mise.toml:3389`, `mise.toml:3546`, `mise.toml:3617`, `mise.toml:3876`, `mise.toml:3946`, `mise.toml:4222`, `mise.toml:4286`, `mise.toml:4321`, `mise.toml:4377`, `mise.toml:4542`, `mise.toml:4669`, `mise.toml:4696`, `mise.toml:4747`, `mise.toml:4767`, `mise.toml:4856`, `mise.toml:4945`, `mise.toml:5010`, `mise.toml:5241`, `mise.toml:5465`, `mise.toml:5505`, `mise.toml:5565`, `mise.toml:6002`, `mise.toml:6252`, `mise.toml:6298`, `mise.toml:6790`, `mise.toml:7224`, `odin/eventstore/check.py:212`, `odin/flowapi/check.py:350`, `odin/gcsweep/remove/check.py:701`, `odin/occurrence/check.py:210`, `odin/sessiondiff/check.py:131`, `scripts/check-noko.sh:107`, `scripts/check-noko.sh:111`, `tests/agenthook/gate.py:191`, `tests/board_operations/check.py:485`, `tests/claim_transfer/check.py:187`, `tests/event_reconcile/native/check.py:105`, `tests/event_store_compatibility/check.py:98`, `tests/graphql_public_sessions/check.py:176`, `tests/hook_intake/check.py:232`, `tests/httpgrant/host_check.py:280`, `tests/known_faults_tools/mutations.py:110`, `tests/local_package_contracts/gate.sh:62`, `tests/package_lifecycle/gate.sh:38`, `tests/package_publish/gate.sh:53`, `tests/package_store/gate.sh:53`, `tests/rerun_blocker/check.py:143`, `tests/research/gate.py:299`, `tests/specialist_catalog/check.py:441`, `tests/storage_soko/local/run.py:13`, `tests/task_command/check.py:390`, `tests/topic_policy/check.py:132`, `tests/window_verification/check.py:39`, `tests/window_verification/plan.py:84`, `tests/workflow_cli/check.py:385`, `tests/workflow_draft/check.py:465`, `tests/workflow_manifest/gate.sh:33`, `tests/workflow_register/gate.py:78` |
| build | `odin/cmd/noko` | `-vet` | 72 | 30–120 s | `mise.toml:4030`, `mise.toml:4085`, `mise.toml:4189`, `mise.toml:4613`, `mise.toml:5420`, `mise.toml:6214`, `odin/callstep/check.py:257`, `odin/doctorstorage/check.py:131`, `odin/envlive/check.py:156`, `odin/eventhistory/check.py:205`, `odin/eventschedules/check.py:177`, `odin/gcsweep/check.py:150`, `odin/gcsweep/remove/check.py:694`, `odin/instances/check.py:143`, `odin/instances/patch_check.py:88`, `odin/localweb/check.py:548`, `odin/planhost/tests/check.py:235`, `odin/storagecompact/check.py:125`, `odin/workflowcopy/check.py:349`, `tests/auth_users/gate.py:230`, `tests/cli_verification/check.py:35`, `tests/cli_verification/check.py:86`, `tests/cli_verification/durable_plan.sh:37`, `tests/codex_route/check.py:131`, `tests/container_ops/check.py:160`, `tests/containerregistry/check.py:107`, `tests/definition_cli/check.py:420`, `tests/definition_edits/check.py:897`, `tests/definition_history/check.py:644`, `tests/definition_retention/check.py:266`, `tests/device_approve/check.py:196`, `tests/graphql_admin_configuration/gate.py:226`, `tests/graphql_console_inventory/check.py:409`, `tests/graphql_definition_contracts/check.py:332`, `tests/graphql_dispatch/check.py:150`, `tests/graphql_document/check.py:212`, `tests/graphql_public_sessions/check.py:179`, `tests/graphql_web_host/check.py:144`, `tests/http_models/check.py:171`, `tests/instance_execution/check.py:228`, `tests/instance_graphql_legacy/check.py:141`, `tests/instruction/gate.py:171`, `tests/loop_baseline/check.py:259`, `tests/memory_defaults/check.py:140`, `tests/memory_records/check.py:172`, `tests/memory_versions/check.py:162`, `tests/mesh_drone_ops/check.py:162`, `tests/meshlocal/check.py:110`, `tests/monitor_usage/check.py:195`, `tests/monitor_usage/check.py:196`, `tests/research/gate.py:309`, `tests/schedules/check.py:684`, `tests/specialist_lifecycle/check.py:767`, `tests/task_attempts/check.py:179`, `tests/task_command/check.py:383`, `tests/task_reconcile/check.py:176`, `tests/terminal_control/check.py:235`, `tests/terminal_control/check.py:236`, `tests/terminal_input/check.py:219`, `tests/topicdelegation/gate.py:175`, `tests/tui_list/check.py:166`, `tests/tui_topics/check.py:206`, `tests/tui_topics/check.py:229`, `tests/usage_route/check.py:102`, `tests/usage_route/check.py:104`, `tests/web_auth_accounts/check.py:156`, `tests/web_auth_device/gate.py:167`, `tests/web_editor/check.py:650`, `tests/web_reads/check.py:176`, `tests/web_settings/check.py:195`, `tests/worker_settings/check.py:188`, `tests/workflow_description/check.py:1176` |
| build | `TESTS` | `-vet` | 37 | 5–30 s | `tests/agenthook/gate.py:140`, `tests/anydoc/check.py:813`, `tests/board_operations/check.py:139`, `tests/boardlinks/check.py:144`, `tests/boardlinks/check.py:191`, `tests/boardlinks/check.py:210`, `tests/cache_maintenance/check.py:156`, `tests/knowledge/check.py:175`, `tests/knowledge_operations/check.py:150`, `tests/knowledge_operations/check.py:152`, `tests/knowledge_operations/check.py:174`, `tests/mesh_drone_ops/check.py:166`, `tests/meshlocal/check.py:113`, `tests/plugin_owner_policy/check.py:789`, `tests/plugin_owner_policy/check.py:793`, `tests/plugin_owner_policy/check.py:817`, `tests/plugin_owner_policy/check.py:822`, `tests/research/gate.py:93`, `tests/research/gate.py:125`, `tests/research/gate.py:286`, `tests/research/gate.py:290`, `tests/searchcli/check.py:198`, `tests/searchcli/check.py:200`, `tests/searchindex/check.py:446`, `tests/sessionhandover/check.py:373`, `tests/sessionhandover/check.py:419`, `tests/topic_policy/check.py:115`, `tests/topic_policy/check.py:117`, `tests/topicdelegation/gate.py:153`, `tests/topicdelegation/gate.py:158`, `tests/topics/check.py:116`, `tests/workboard/check.py:112`, `tests/workdeliverables/check.py:87`, `tests/workhandover/check.py:79`, `tests/workhandover/processes/check.py:980`, `tests/workoperator/check.py:362`, `tests/worktree/check.py:106` |
| build | `PKG` | `-vet` | 31 | 5–30 s | `odin/flowrun/check.py:282`, `odin/planhost/check.py:229`, `odin/runhost/check.py:176`, `odin/runhost/check.py:909`, `tests/agenthook/gate.py:167`, `tests/anydoc/check.py:876`, `tests/anydoc/check.py:881`, `tests/git_finalize/check.py:171`, `tests/gmail/check.py:525`, `tests/gmail/check.py:531`, `tests/instruction/gate.py:151`, `tests/instruction/gate.py:156`, `tests/knowledge/check.py:221`, `tests/knowledge/check.py:225`, `tests/knowledgecli/check.py:178`, `tests/knowledgecli/check.py:182`, `tests/memory/check.py:199`, `tests/memory_records/check.py:150`, `tests/quotacli/check.py:189`, `tests/retrieval/check.py:291`, `tests/retrieval/check.py:295`, `tests/searchcli/check.py:169`, `tests/searchcli/check.py:173`, `tests/searchindex/check.py:401`, `tests/searchindex/check.py:405`, `tests/topiccli/check.py:183`, `tests/topiccli/check.py:187`, `tests/topics/check.py:151`, `tests/topics/check.py:155`, `tests/workboard/check.py:147`, `tests/workboard/check.py:151` |
| build | `tree` | `—` | 30 | 5–30 s | `odin/localweb/check.py:541`, `tests/answer_cross/check_model.py:200`, `tests/auth_users/gate.py:248`, `tests/graphql_dispatch/check.py:141`, `tests/graphql_operations/check.py:747`, `tests/graphql_public_config/check.py:131`, `tests/graphql_public_console/check.py:157`, `tests/graphql_web_host/check.py:135`, `tests/loop_baseline/check.py:218`, `tests/monitor_usage/check.py:184`, `tests/progress_cuts/gate.py:133`, `tests/task_attempts/check.py:173`, `tests/task_command/check.py:166`, `tests/task_command/check.py:309`, `tests/task_command/check.py:351`, `tests/task_command/check.py:365`, `tests/task_reconcile/check.py:167`, `tests/task_transfer/check.py:129`, `tests/terminal_control/check.py:224`, `tests/terminal_input/check.py:206`, `tests/tui_list/check.py:120`, `tests/tui_list/check.py:150`, `tests/tui_topics/check.py:152`, `tests/tui_topics/check.py:186`, `tests/web_actions/check.py:1449`, `tests/web_auth_accounts/check.py:145`, `tests/web_auth_device/gate.py:156`, `tests/web_reads/check.py:158`, `tests/workflow_description/check.py:381`, `tests/workflow_draft/check.py:386` |
| test | `odin/cmd/noko` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES= -define:ODIN_TEST_THREADS=1 -vet -vet-packages:main` | 25 | 30–120 s | `mise.toml:451`, `mise.toml:482`, `mise.toml:517`, `mise.toml:1462`, `mise.toml:1523`, `mise.toml:1656`, `mise.toml:1736`, `mise.toml:1810`, `mise.toml:1939`, `mise.toml:1969`, `mise.toml:2001`, `mise.toml:3129`, `mise.toml:3183`, `mise.toml:4218`, `mise.toml:4536`, `mise.toml:4609`, `mise.toml:4665`, `mise.toml:4692`, `mise.toml:4743`, `mise.toml:4763`, `mise.toml:4941`, `mise.toml:5224`, `mise.toml:5461`, `mise.toml:6249`, `tests/package_store/gate.sh:50` |
| build | `odin/cmd/noko` | `—` | 22 | 30–120 s | `odin/catalog/check.py:27`, `odin/planhost/check.py:426`, `tests/cli_verification/check.py:120`, `tests/codex_route/test_build.py:25`, `tests/custom_models/mutations.py:34`, `tests/data_steps/mutations.py:36`, `tests/events_agents/check.py:717`, `tests/events_emit_serve/check.py:1454`, `tests/graphql_answer_task/check.py:484`, `tests/graphql_launch/catalog_cases.py:565`, `tests/home_assistant/check.py:121`, `tests/native_parity/builds.py:40`, `tests/noko_artifact/check.py:1760`, `tests/noko_artifact/check.py:1867`, `tests/noko_artifact/check.py:1869`, `tests/noko_artifact/check.py:1929`, `tests/noko_artifact/check.py:1957`, `tests/research_mesh/mutations.py:93`, `tests/research_mesh/mutations.py:105`, `tests/research_mesh/policy_checks.py:121`, `tests/schedules/check.py:689`, `tests/state_steps/mutations.py:39` |
| build | `ROOT` | `-vet` | 17 | 5–30 s | `odin/flowrun/check.py:459`, `odin/runhost/check.py:781`, `odin/runhost/check.py:800`, `tests/boardlinks/check.py:525`, `tests/derived_finalize/check.py:794`, `tests/plugin_owner_policy/check.py:831`, `tests/searchindex/check.py:443`, `tests/searchindex/check.py:448`, `tests/searchindex/check.py:452`, `tests/sessionhandover/check.py:422`, `tests/topiccli/check.py:261`, `tests/topicdelegation/gate.py:183`, `tests/workdeliverables/processes/check.py:398`, `tests/workdeliverables/processes/check.py:403`, `tests/workhandover/processes/check.py:984`, `tests/workoperator/check.py:358`, `tests/worktree/check.py:186` |
| build | `REPLAY` | `-vet` | 16 | 5–30 s | `odin/flowplan/tests/boundaries.py:70`, `tests/definition_cli/check.py:98`, `tests/graphql_dispatch/check.py:128`, `tests/graphql_public_config/check.py:119`, `tests/graphql_public_console/check.py:143`, `tests/graphql_web_host/check.py:122`, `tests/instance_graphql_legacy/check.py:130`, `tests/memory_retention/check.py:222`, `tests/memory_versions/check.py:122`, `tests/notion_write/checkpoint_model.py:42`, `tests/operator_gaps/check.py:78`, `tests/web_actions/check.py:1315`, `tests/web_reads/check.py:137`, `tests/web_settings/check.py:149`, `tests/worker_settings/check.py:145`, `tests/workflow_cli/check.py:112` |
| build | `f` | `-vet` | 14 | 5–30 s | `tests/device_approve/check.py:186`, `tests/http_models/check.py:202`, `tests/instance_execution/check.py:251`, `tests/specialist_catalog/check.py:474`, `tests/specialist_lifecycle/check.py:785`, `tests/specialist_serve/check.py:349`, `tests/specialist_serve/check.py:355`, `tests/web_actions/check.py:1289`, `tests/web_auth_accounts/check.py:152`, `tests/web_auth_device/gate.py:120`, `tests/web_auth_device/gate.py:139`, `tests/web_auth_device/gate.py:163`, `tests/workflow_description/check.py:355`, `tests/workflow_draft/check.py:413` |
| build | `TESTS` | `-vet -vet-packages:main` | 13 | 5–30 s | `tests/anydoc/check.py:820`, `tests/anydoc/check.py:828`, `tests/cache_maintenance/check.py:234`, `tests/connectorhost/check.py:194`, `tests/documentcli/check.py:661`, `tests/knowledgecli/check.py:149`, `tests/memory/check.py:166`, `tests/memory_retention/check.py:190`, `tests/topiccli/check.py:255`, `tests/topics/check.py:178`, `tests/voice/check.py:911`, `tests/voice/check.py:975`, `tests/workhandover/publication/check.py:95` |
| test | `package` | `-o:{mode} -vet` | 11 | 5–30 s | `odin/runhost/check.py:761`, `tests/anydoc/office_check.py:99`, `tests/cache_maintenance/check.py:143`, `tests/events_emit_serve/check.py:1286`, `tests/graphql_definition_contracts/check.py:63`, `tests/instruction/gate.py:126`, `tests/memory_records/check.py:117`, `tests/operator_gaps/check.py:59`, `tests/specialist_lifecycle/check.py:762`, `tests/specialist_serve/check.py:323`, `tests/workdeliverables/check.py:82` |
| build | `HERE` | `-vet` | 10 | 5–30 s | `tests/definition_history/check.py:159`, `tests/derived_finalize/check.py:773`, `tests/derived_finalize/check.py:777`, `tests/graphql_definition_contracts/check.py:83`, `tests/loop_baseline/check.py:196`, `tests/loop_baseline/check.py:241`, `tests/monitor_usage/check.py:166`, `tests/progress_cuts/gate.py:109`, `tests/terminal_input/check.py:191`, `tests/web_fetch/collection_verify.py:39` |
| test | `odin/$suite` | `—` | 10 | 5–30 s | `mise.toml:6560`, `mise.toml:6613`, `mise.toml:6667`, `mise.toml:6719`, `mise.toml:6782`, `mise.toml:7255`, `mise.toml:7312`, `mise.toml:7366`, `mise.toml:7443`, `mise.toml:7495` |
| test | `$here/odin/$package` | `-define:ODIN_TEST_NAMES=` | 9 | 5–30 s | `mise.toml:6567`, `mise.toml:6620`, `mise.toml:6674`, `mise.toml:6726`, `mise.toml:7056`, `mise.toml:7262`, `mise.toml:7319`, `mise.toml:7373`, `mise.toml:7450` |
| test | `$package` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES= -define:ODIN_TEST_THREADS=1 -vet` | 9 | 5–30 s | `mise.toml:552`, `mise.toml:1458`, `mise.toml:1935`, `mise.toml:4015`, `mise.toml:4082`, `mise.toml:4606`, `mise.toml:4852`, `mise.toml:5417`, `mise.toml:6211` |
| test | `$root/odin/connectors/$package` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 9 | 5–30 s | `mise.toml:2238`, `mise.toml:2302`, `mise.toml:2340`, `mise.toml:2381`, `mise.toml:2845`, `mise.toml:2882`, `mise.toml:2934`, `mise.toml:2971`, `mise.toml:3020` |
| build | `TESTS` | `-o:{mode} -vet` | 8 | 5–30 s | `tests/auth_users/gate.py:222`, `tests/memory_records/check.py:123`, `tests/memory_versions/check.py:96`, `tests/plugin_owner_policy/check.py:754`, `tests/research/gate.py:303`, `tests/retrieval/check.py:214`, `tests/topicdelegation/gate.py:178`, `tests/topicdelegation/gate.py:180` |
| build | `odin/cmd/noko` | `-debug -vet -vet-packages:main` | 8 | 30–120 s | `mise.toml:935`, `mise.toml:997`, `mise.toml:1889`, `mise.toml:4452`, `mise.toml:4491`, `mise.toml:6357`, `mise.toml:6413`, `mise.toml:6511` |
| build | `odin/cmd/noko` | `-o:speed -vet -vet-packages:main` | 8 | 30–120 s | `mise.toml:319`, `mise.toml:937`, `mise.toml:1891`, `mise.toml:4454`, `mise.toml:4493`, `mise.toml:6359`, `mise.toml:6415`, `mise.toml:6513` |
| build | `odin/runhost/tests/driver` | `—` | 8 | 5–30 s | `tests/container_steps/mutations.py:32`, `tests/dynamic_fanout/mutations.py:34`, `tests/git_steps/mutations.py:36`, `tests/otlp_traces/mutations.py:42`, `tests/plugin_steps/mutations.py:32`, `tests/state_steps/transaction_recovery.py:55`, `tests/step_combinations/mutations.py:41`, `tests/workflow_calls/mutations.py:43` |
| build | `odin/runhost/tests/driver` | `-define:RUNHOST_DRIVER=true -vet -vet-packages:main` | 8 | 5–30 s | `mise.toml:6572`, `mise.toml:6625`, `mise.toml:6678`, `mise.toml:6731`, `mise.toml:7060`, `mise.toml:7267`, `mise.toml:7378`, `mise.toml:7454` |
| build | `source` | `-vet` | 8 | 5–30 s | `odin/runhost/prompt_check.py:69`, `odin/runhost/prompt_turns_check.py:60`, `odin/runstate/check.py:80`, `odin/runstate/prompt_check.py:63`, `tests/device_approve/check.py:133`, `tests/httpgrant/host_check.py:184`, `tests/parallel/check.py:794`, `tests/prompt_route/check.py:86` |
| build | `x` | `—` | 8 | 5–30 s | `scripts/verify_check_modes.py:665`, `scripts/verify_check_modes.py:680`, `scripts/verify_check_modes.py:703`, `scripts/verify_check_modes.py:704`, `scripts/verify_check_modes.py:712`, `scripts/verify_check_modes.py:718`, `scripts/verify_check_modes.py:732`, `tests/job_record.py:165` |
| build | `:` | `—` | 7 | 5–30 s | `tests/command_steps/controls_check.py:214`, `tests/command_steps/controls_check.py:326`, `tests/command_steps/controls_check.py:353`, `tests/command_steps/controls_check.py:729`, `tests/test_completion/check.py:542`, `tests/window_verification/check.py:205`, `tests/workflow_process.py:243` |
| build | `REPLAY` | `-vet -vet-packages:main` | 7 | 5–30 s | `odin/controlsession/rerun_check.py:161`, `odin/controlsession/rerun_check.py:204`, `tests/graphql_answer_task/check.py:128`, `tests/graphql_catalog_roots/proof_check.py:70`, `tests/workflow_activation/proof_check.py:88`, `tests/workflow_register/gate.py:150`, `tests/workhandover/model/check.py:238` |
| build | `ROOT` | `-vet -vet-packages:{packages}` | 7 | 5–30 s | `tests/cache_maintenance/check.py:247`, `tests/gmail/check.py:813`, `tests/knowledgecli/check.py:211`, `tests/memory/check.py:232`, `tests/memory/snapshot_check.py:169`, `tests/memory_retention/check.py:265`, `tests/topiccli/check.py:252` |
| build | `odin/cmd/noko` | `-define:RUNHOST_DRIVER=true -vet` | 7 | 30–120 s | `mise.toml:1489`, `mise.toml:1946`, `mise.toml:4086`, `mise.toml:4190`, `mise.toml:4614`, `mise.toml:5421`, `mise.toml:6215` |
| build | `odin/cmd/noko` | `-o:{mode} -vet` | 7 | 30–120 s | `odin/eventvalidation/check.py:213`, `tests/events_agents/check.py:709`, `tests/events_emit_serve/check.py:1429`, `tests/graphql_manager/check.py:103`, `tests/graphql_session_manager/check.py:97`, `tests/research/gate.py:301`, `tests/schedules/check.py:675` |
| build | `package` | `—` | 7 | 5–30 s | `odin/envlive/check.py:148`, `odin/localweb/check.py:489`, `odin/runstore/check.py:226`, `tests/apple_effects/check.py:69`, `tests/apple_effects/check.py:689`, `tests/command_steps/mutations.py:220`, `tests/native_tests.py:185` |
| build | `package` | `-vet` | 7 | 5–30 s | `odin/runstate/tests/review_persist_check.py:243`, `odin/runstate/tests/review_targets_check.py:185`, `tests/graphql_work_control/check.py:677`, `tests/loop_cli/check.py:85`, `tests/loop_ops/check.py:81`, `tests/review_skip/check.py:211`, `tests/task_reconcile/check.py:55` |
| build | `str(check.ROOT` | `-o:none -vet` | 7 | 5–30 s | `tests/calendar/mutants.py:76`, `tests/gmail_read/mutants.py:203`, `tests/gmail_write/mutants.py:278`, `tests/google_auth/mutants.py:710`, `tests/google_docs/mutants.py:105`, `tests/sandbox_run/mutants.py:34`, `tests/storage_s3/mutants.py:29` |
| build | `tree` | `-vet` | 7 | 5–30 s | `scripts/verify_check_modes.py:664`, `tests/container_ops/check.py:102`, `tests/containerregistry/check.py:134`, `tests/device_approve/check.py:202`, `tests/model_discovery/replay_check.py:85`, `tests/model_list/replay_check.py:100`, `tests/providers/replay_check.py:88` |
| test | `PKG` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -o:{mode} -vet` | 7 | 5–30 s | `tests/derived_finalize/check.py:744`, `tests/git_finalize/check.py:124`, `tests/knowledgecli/check.py:135`, `tests/quotacli/check.py:141`, `tests/retrieval/check.py:200`, `tests/searchcli/check.py:126`, `tests/voice/check.py:930` |
| test | `PKG` | `-o:{mode} -vet` | 7 | 5–30 s | `tests/answer_cross/check_model.py:137`, `tests/anydoc/check.py:792`, `tests/default_root/check.py:107`, `tests/graphql_admin_configuration/gate.py:149`, `tests/knowledge/check.py:160`, `tests/specialist_catalog/check.py:435`, `tests/workboard/check.py:94` |
| test | `package` | `—` | 7 | 5–30 s | `tests/auth_users/gate.py:137`, `tests/connectorhost/check.py:294`, `tests/graphql_launch/catalog_cases.py:489`, `tests/home_assistant/check.py:85`, `tests/test_completion/check.py:352`, `tests/test_completion/check.py:386`, `tests/web_auth_accounts/check.py:115` |
| build | `$suite/replay` | `-vet` | 6 | 5–30 s | `mise.toml:4069`, `mise.toml:5392`, `mise.toml:5553`, `mise.toml:5853`, `mise.toml:6393`, `mise.toml:6444` |
| build | `HERE` | `-vet -vet-packages:main` | 6 | 5–30 s | `tests/graphql_console_inventory/check.py:132`, `tests/graphql_public_catalog/check.py:93`, `tests/terminal_control/check.py:210`, `tests/tui_list/check.py:143`, `tests/tui_topics/check.py:179`, `tests/tui_topics/check.py:231` |
| build | `ROOT` | `-vet -vet-packages:main` | 6 | 5–30 s | `tests/searchcli/check.py:138`, `tests/searchcli/check.py:195`, `tests/searchindex/check.py:357`, `tests/searchindex/check.py:440`, `tests/topicdelegation/gate.py:186`, `tests/voice/check.py:978` |
| build | `odin/cmd/noko` | `-o:none -vet -vet-packages:main` | 6 | 30–120 s | `mise.toml:339`, `mise.toml:419`, `mise.toml:2430`, `mise.toml:2775`, `mise.toml:2807`, `mise.toml:3463` |
| build | `odin/cmd/noko-app` | `-vet -vet-packages:main` | 6 | 30–120 s | `mise.toml:6865`, `mise.toml:6882`, `mise.toml:6917`, `mise.toml:6948`, `mise.toml:6987`, `mise.toml:7024` |
| build | `source` | `-vet -vet-packages:main` | 6 | 5–30 s | `odin/flowrun/window_replay/check.py:359`, `odin/placement/replay/check.py:345`, `tests/durable_window/model_check.py:378`, `tests/mesh_drone_ops/check.py:128`, `tests/meshlocal/check.py:140`, `tests/session_events/replay_check.py:58` |
| test | `$@` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 6 | 5–30 s | `mise.toml:378`, `mise.toml:1611`, `mise.toml:3647`, `mise.toml:3683`, `mise.toml:3760`, `mise.toml:3848` |
| test | `$root/odin/$package` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 6 | 5–30 s | `mise.toml:2635`, `mise.toml:5819`, `mise.toml:6857`, `mise.toml:6945`, `mise.toml:6983`, `mise.toml:7021` |
| test | `ROOT` | `-o:{mode} -vet` | 6 | 5–30 s | `odin/storagecompact/check.py:77`, `tests/agenthook/gate.py:131`, `tests/meshlocal/check.py:101`, `tests/monitor_usage/check.py:137`, `tests/topiccli/check.py:264`, `tests/worktree/check.py:93` |
| test | `package` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -o:{mode} -vet` | 6 | 5–30 s | `tests/knowledge_operations/check.py:129`, `tests/memory/check.py:145`, `tests/memory/snapshot_check.py:146`, `tests/memory_retention/check.py:167`, `tests/plugin_owner_policy/check.py:749`, `tests/run_defaults/check.py:154` |
| build | `$suite/driver` | `-vet` | 5 | 5–30 s | `mise.toml:2349`, `mise.toml:2390`, `mise.toml:2644`, `mise.toml:2678`, `mise.toml:2943` |
| build | `REPLAY` | `-o:{mode} -vet -vet-packages:main` | 5 | 5–30 s | `tests/catalog_admission/proof_check.py:251`, `tests/catalog_lifecycle/gate.py:78`, `tests/service_manifest/model_check.py:316`, `tests/workdeliverables/model/check.py:181`, `tests/workflow_consolidation/gate.py:127` |
| build | `ROOT` | `-o:{mode} -vet` | 5 | 5–30 s | `odin/gcsweep/remove/check.py:638`, `tests/connectorhost/check.py:260`, `tests/documentcli/check.py:253`, `tests/git_finalize/check.py:192`, `tests/quotacli/check.py:209` |
| build | `copy` | `—` | 5 | 5–30 s | `odin/loopviews/check.py:238`, `tests/known_faults_tools/mutations.py:53`, `tests/operator_gaps/check.py:101`, `tests/workflow_cli/check.py:138`, `tests/workflow_convert/check.py:248` |
| build | `odin/cmd/noko` | `-define:NOKO_CATALOG_DURABILITY_PROBE=true` | 5 | 30–120 s | `mise.toml:5013`, `odin/catalog/check.py:31`, `tests/definition_cli/check.py:438`, `tests/definition_edits/check.py:905`, `tests/definition_retention/check.py:274` |
| build | `str(work` | `—` | 5 | 5–30 s | `tests/container_steps/check.py:729`, `tests/data_steps/check.py:531`, `tests/dynamic_fanout/check.py:660`, `tests/git_steps/check.py:1197`, `tests/plugin_steps/check.py:586` |
| build | `vendor/miko/claude/tests/fixture` | `-vet` | 5 | 5–30 s | `mise.toml:181`, `mise.toml:199`, `odin/agentpolicy/check.py:138`, `scripts/check-noko.sh:77`, `tests/httpgrant/host_check.py:241` |
| build | `REPLAY` | `-o:none -vet -vet-packages:main` | 4 | 5–30 s | `tests/catalog_admission/proof_check.py:279`, `tests/catalog_lifecycle/gate.py:100`, `tests/service_manifest/model_check.py:347`, `tests/workflow_consolidation/gate.py:149` |
| build | `base` | `—` | 4 | 5–30 s | `tests/loop_cli/check.py:167`, `tests/loop_ops/check.py:167`, `tests/web_settings/check.py:186`, `tests/worker_settings/check.py:180` |
| build | `f` | `—` | 4 | 5–30 s | `tests/clean_tests.py:41`, `tests/cli_package/mutations.py:91`, `tests/graphql_public_sessions/check.py:149`, `tests/mutant_tests.py:39` |
| build | `odin/cmd/noko` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet -vet-packages:main` | 4 | 30–120 s | `mise.toml:1315`, `mise.toml:2892`, `mise.toml:5770`, `mise.toml:5821` |
| build | `odin/cmd/noko` | `-define:RUNHOST_DRIVER=true -vet -vet-packages:main` | 4 | 30–120 s | `mise.toml:1373`, `mise.toml:1713`, `mise.toml:3947`, `mise.toml:4946` |
| build | `odin/cmd/noko` | `-o:none` | 4 | 30–120 s | `tests/delegate_agents/mutations.py:223`, `tests/instance_agents/mutations.py:90`, `tests/memory_records/check.py:167`, `tests/memory_versions/check.py:157` |
| build | `odin/runhost/tests/driver` | `-define:RUNHOST_DRIVER=true` | 4 | 5–30 s | `tests/command_steps/mutations.py:183`, `tests/data_steps/mutations.py:33`, `tests/state_steps/mutations.py:36`, `tests/workflow_owner/check.py:66` |
| build | `replay` | `-vet` | 4 | 5–30 s | `tests/knowledgecli/check.py:263`, `tests/memory_defaults/check.py:124`, `tests/worktree/check.py:143`, `tests/worktree/check.py:162` |
| build | `tests/definition_edits/consumer` | `-vet` | 4 | 5–30 s | `tests/definition_edits/check.py:899`, `tests/definition_history/check.py:648`, `tests/definition_retention/check.py:268`, `tests/workflow_cli/check.py:387` |
| build | `tests/local_cursor/child` | `-vet -vet-packages:main` | 4 | 5–30 s | `mise.toml:207`, `mise.toml:1221`, `scripts/check-noko.sh:90`, `tests/httpgrant/host_check.py:249` |
| test | `$@` | `-vet` | 4 | 5–30 s | `scripts/verify_check_modes.py:673`, `scripts/verify_check_modes.py:674`, `scripts/verify_check_modes.py:677`, `scripts/verify_check_modes.py:723` |
| test | `ROOT` | `—` | 4 | 5–30 s | `odin/doctorstorage/check.py:76`, `odin/doctorstorage/check.py:82`, `odin/gcsweep/check.py:87`, `odin/gcsweep/check.py:92` |
| test | `odin/$package` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet -vet-packages` | 4 | 5–30 s | `tests/local_package_contracts/gate.sh:57`, `tests/package_lifecycle/gate.sh:34`, `tests/package_publish/gate.sh:47`, `tests/package_store/gate.sh:46` |
| test | `odin/flowplan/local` | `-o:none -vet` | 4 | 5–30 s | `tests/window_verification/check.py:98`, `tests/window_verification/check.py:122`, `tests/window_verification/check.py:140`, `tests/window_verification/check.py:247` |
| test | `package` | `-define:ODIN_TEST_THREADS=1 -o:{mode} -vet` | 4 | 5–30 s | `odin/eventvalidation/check.py:155`, `tests/events_agents/check.py:694`, `tests/graphql_manager/check.py:92`, `tests/graphql_session_manager/check.py:90` |
| test | `path` | `-define:ODIN_TEST_THREADS=1 -vet` | 4 | 5–30 s | `tests/graphql_dispatch/check.py:109`, `tests/graphql_public_config/check.py:100`, `tests/graphql_public_console/check.py:122`, `tests/graphql_web_host/check.py:104` |
| test | `str(tree` | `-vet` | 4 | 5–30 s | `tests/model_discovery/mutants.py:63`, `tests/root_result/mutants.py:60`, `tests/window_verification/check.py:580`, `tests/workflow_usage/mutants.py:54` |
| build | `$tests/consumer` | `-vet` | 3 | 5–30 s | `mise.toml:5176`, `tests/local_package_contracts/gate.sh:63`, `tests/package_publish/gate.sh:51` |
| build | `PKG` | `—` | 3 | 5–30 s | `odin/flowplan/check.py:77`, `tests/memory/check.py:204`, `tests/memory_records/check.py:154` |
| build | `REPLAY` | `—` | 3 | 5–30 s | `tests/event_reconcile/proofs/check.py:256`, `tests/event_reconcile/proofs/check.py:311`, `tests/memory_versions/check.py:126` |
| build | `TESTS` | `-define:MEMORY_FAULTS=true -vet -vet-packages:main` | 3 | 5–30 s | `tests/memory/check.py:229`, `tests/memory/snapshot_check.py:180`, `tests/memory_retention/check.py:253` |
| build | `odin/adapter/tests/agy` | `—` | 3 | 5–30 s | `mise.toml:203`, `scripts/check-noko.sh:83`, `tests/httpgrant/host_check.py:243` |
| build | `odin/hookintake/policy/replay` | `—` | 3 | 5–30 s | `tests/hook_intake/proofs/check.py:219`, `tests/hook_intake/proofs/check.py:262`, `tests/hook_intake/proofs/check.py:276` |
| build | `odin/planhost/tests/persist` | `-vet` | 3 | 5–30 s | `mise.toml:1560`, `mise.toml:3236`, `mise.toml:3271` |
| build | `str(check.HERE` | `-vet` | 3 | 5–30 s | `tests/connector_base/mutants.py:469`, `tests/package_github/mutants.py:28`, `tests/web_fetch/mutants.py:49` |
| build | `str(copy_root` | `-vet` | 3 | 5–30 s | `odin/agentpolicy/check.py:328`, `odin/agentpolicy/check.py:334`, `odin/agentpolicy/check.py:340` |
| build | `str(tree` | `—` | 3 | 5–30 s | `odin/runprogress/check.py:230`, `tests/matrix/mutations.py:165`, `tests/partial_budget/check.py:230` |
| build | `tests/app_instances/driver` | `-vet` | 3 | 5–30 s | `mise.toml:6986`, `tests/app_instances/gate.py:655`, `tests/app_instances/mutants.py:61` |
| build | `tree` | `-debug -o:none` | 3 | 5–30 s | `tests/sessionhandover/check.py:392`, `tests/workdeliverables/model/check.py:216`, `tests/workhandover/model/check.py:256` |
| build | `tree` | `-o:{mode} -vet` | 3 | 5–30 s | `odin/runhost/plan_question_gate.py:109`, `tests/answer_cross/check_model.py:122`, `tests/workflow_library/check.py:165` |
| build | `vendor/miko/acp/tests/fixture` | `—` | 3 | 5–30 s | `mise.toml:202`, `scripts/check-noko.sh:82`, `tests/httpgrant/host_check.py:242` |
| build | `vendor/miko/pi_rpc/tests/fixture` | `—` | 3 | 5–30 s | `mise.toml:205`, `scripts/check-noko.sh:87`, `tests/httpgrant/host_check.py:248` |
| build | `x` | `-o:speed` | 3 | 5–30 s | `scripts/verify_check_modes.py:652`, `scripts/verify_check_modes.py:706`, `scripts/verify_check_modes.py:710` |
| test | `$package` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 3 | 5–30 s | `mise.toml:735`, `mise.toml:3307`, `mise.toml:6246` |
| test | `$pkg` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 3 | 5–30 s | `mise.toml:4601`, `mise.toml:5412`, `mise.toml:5868` |
| test | `HERE` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -vet` | 3 | 5–30 s | `tests/terminal_input/check.py:166`, `tests/tui_list/check.py:113`, `tests/tui_topics/check.py:145` |
| test | `PKG` | `-debug -o:{mode} -vet` | 3 | 5–30 s | `tests/topiccli/check.py:143`, `tests/topics/check.py:98`, `tests/topics/check.py:103` |
| test | `STORE` | `-define:MEMORY_FAULTS={faults} -o:{mode} -vet` | 3 | 5–30 s | `tests/memory/check.py:158`, `tests/memory/snapshot_check.py:156`, `tests/memory_retention/check.py:182` |
| test | `odin/$suite` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 3 | 5–30 s | `mise.toml:1154`, `mise.toml:1884`, `mise.toml:3226` |
| test | `odin/cmd/noko` | `-o:{mode} -vet -vet-packages:main` | 3 | 30–120 s | `tests/graphql_console_inventory/check.py:159`, `tests/task_transfer/check.py:139`, `tests/topic_policy/check.py:91` |
| test | `odin/controlsession` | `-o:{mode} -vet` | 3 | 5–30 s | `odin/controlsession/check.py:94`, `odin/controlsession/rerun_check.py:123`, `odin/controlsession/rerun_check.py:133` |
| test | `odin/modelswitch` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 3 | 5–30 s | `tests/cli_verification/durable_routes.sh:13`, `tests/cli_verification/launch_profiles.sh:14`, `tests/cli_verification/model_switch.sh:7` |
| test | `odin/runstate` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 3 | 5–30 s | `mise.toml:711`, `mise.toml:1710`, `mise.toml:3654` |
| test | `package` | `-define:ODIN_TEST_THREADS=1 -vet` | 3 | 5–30 s | `odin/envlive/check.py:112`, `tests/web_auth_device/gate.py:111`, `tests/web_reads/check.py:119` |
| test | `package` | `-o:{mode}` | 3 | 5–30 s | `odin/eventschedules/check.py:130`, `tests/connectorhost/check.py:184`, `tests/graphql_launch/catalog_cases.py:481` |
| build | `$suite/driver` | `-o:none -vet` | 2 | 5–30 s | `mise.toml:2429`, `mise.toml:2774` |
| build | `$suite/driver` | `-o:none -vet -vet-packages:main` | 2 | 5–30 s | `mise.toml:2711`, `mise.toml:2742` |
| build | `$suite/vectors` | `-o:none -vet` | 2 | 5–30 s | `mise.toml:2372`, `mise.toml:2414` |
| build | `PKG` | `-o:none -vet` | 2 | 5–30 s | `odin/runhost/check.py:367`, `odin/runhost/check.py:784` |
| build | `PKGS[` | `-vet` | 2 | 5–30 s | `tests/workoperator/check.py:152`, `tests/workoperator/check.py:156` |
| build | `REPLAY` | `-o:none -vet` | 2 | 5–30 s | `tests/catalog_durable/model_check.py:252`, `tests/durable_plan/check_replay.py:154` |
| build | `TESTS` | `-o:{mode} -vet -vet-packages:main` | 2 | 5–30 s | `tests/gmail/check.py:788`, `tests/gmail/check.py:816` |
| build | `artifact.SOURCE` | `—` | 2 | 5–30 s | `tests/noko_artifact/check.py:182`, `tests/noko_artifact/check.py:1969` |
| build | `cli` | `—` | 2 | 5–30 s | `tests/native_raven/dependency.py:52`, `tests/native_raven/dependency.py:109` |
| build | `f` | `-define:SPECIALIST_MUTANT={mutant} -vet` | 2 | 5–30 s | `tests/specialist_catalog/check.py:481`, `tests/specialist_lifecycle/check.py:791` |
| build | `f` | `-o:{mode} -vet` | 2 | 5–30 s | `odin/eventvalidation/check.py:204`, `tests/workflow_description/check.py:116` |
| build | `odin/agentpolicy/replay` | `-vet` | 2 | 5–30 s | `odin/agentpolicy/check.py:174`, `odin/agentpolicy/tests/settlement_controls.py:17` |
| build | `odin/cmd/noko` | `-debug` | 2 | 30–120 s | `tests/default_root/check.py:123`, `tests/run_defaults/check.py:169` |
| build | `odin/cmd/noko` | `-debug -vet` | 2 | 30–120 s | `mise.toml:2268`, `tests/graphql_public_config/check.py:139` |
| build | `odin/cmd/noko` | `-define:MANAGER_DRIVER=true -vet -vet-packages:main` | 2 | 30–120 s | `mise.toml:4697`, `mise.toml:4748` |
| build | `odin/cmd/noko` | `-define:NOKO_CATALOG_DURABILITY_PROBE=true -o:none -vet -vet-packages` | 2 | 30–120 s | `mise.toml:5048`, `mise.toml:5101` |
| build | `odin/cmd/noko` | `-define:RUNHOST_DRIVER=true` | 2 | 30–120 s | `tests/graphql_answer_task/check.py:485`, `tests/public_workflow/check.py:106` |
| build | `odin/cmd/noko` | `-o:none -vet` | 2 | 30–120 s | `mise.toml:5872`, `tests/operator_gaps/check.py:501` |
| build | `odin/cmd/noko` | `-o:{mode} -vet -vet-packages:main` | 2 | 30–120 s | `tests/direct_run/check.py:247`, `tests/documents_host/check.py:96` |
| build | `odin/cmd/noko` | `-vet -vet-packages` | 2 | 30–120 s | `mise.toml:5044`, `mise.toml:5097` |
| build | `odin/cmd/noko-storage` | `-o:none -vet -vet-packages:main` | 2 | 30–120 s | `mise.toml:338`, `mise.toml:3462` |
| build | `odin/eventhistory/replay` | `—` | 2 | 5–30 s | `odin/eventhistory/check.py:174`, `odin/eventhistory/check.py:182` |
| build | `odin/eventschedules/replay` | `—` | 2 | 5–30 s | `odin/eventschedules/check.py:156`, `odin/eventschedules/check.py:163` |
| build | `odin/eventsserve/agents_replay` | `-vet` | 2 | 5–30 s | `tests/events_agents/check.py:674`, `tests/events_agents/check.py:680` |
| build | `odin/eventsserve/replay` | `-vet` | 2 | 5–30 s | `tests/events_emit_serve/check.py:1314`, `tests/events_emit_serve/check.py:1321` |
| build | `odin/eventstore/policy/replay` | `—` | 2 | 5–30 s | `odin/eventstore/check.py:191`, `odin/eventstore/check.py:198` |
| build | `odin/eventvalidation/replay` | `-vet` | 2 | 5–30 s | `odin/eventvalidation/check.py:183`, `odin/eventvalidation/check.py:190` |
| build | `odin/flowapi/consumer` | `-vet` | 2 | 5–30 s | `odin/flowapi/check.py:205`, `tests/graphql_document/check.py:200` |
| build | `odin/launchgate/replay` | `—` | 2 | 5–30 s | `odin/launchgate/check.py:115`, `odin/launchgate/check.py:166` |
| build | `odin/operator/replay` | `-vet -vet-packages:main` | 2 | 5–30 s | `odin/operator/tests/quint_check.py:241`, `odin/operator/tests/quint_check.py:309` |
| build | `odin/rerunevidence/replay` | `—` | 2 | 5–30 s | `odin/rerunevidence/model_check.py:103`, `odin/rerunevidence/model_check.py:123` |
| build | `odin/routine/replay` | `-vet -vet-packages:main` | 2 | 5–30 s | `mise.toml:3599`, `tests/routine/replay_mutants.py:68` |
| build | `odin/runhost` | `-vet` | 2 | 5–30 s | `tests/rerun_blocker/check.py:93`, `tests/rerun_blocker/check.py:145` |
| build | `odin/runhost/tests/driver` | `-define:GITSTEP_LOCAL_REMOTES=true -define:RUNHOST_DRIVER=true -vet -vet-packages:main` | 2 | 5–30 s | `mise.toml:7324`, `mise.toml:7503` |
| build | `odin/runtimesession/replay` | `-vet -vet-packages:main` | 2 | 5–30 s | `odin/runtimesession/check.py:111`, `odin/runtimesession/check.py:155` |
| build | `odin/schedulefire/replay` | `-vet` | 2 | 5–30 s | `tests/schedules/check.py:636`, `tests/schedules/check.py:642` |
| build | `odin/sessiondiff/replay` | `—` | 2 | 5–30 s | `odin/sessiondiff/check.py:108`, `odin/sessiondiff/check.py:117` |
| build | `package` | `-o:none -vet` | 2 | 5–30 s | `tests/launch_profiles/check.py:968`, `tests/launch_profiles/check.py:974` |
| build | `package` | `-o:{mode} -vet` | 2 | 5–30 s | `tests/documentcli/check.py:306`, `tests/workflow_library/check.py:218` |
| build | `path` | `-vet` | 2 | 5–30 s | `tests/searchindex/check.py:539`, `tests/searchindex/check.py:576` |
| build | `permission_replay` | `-vet` | 2 | 5–30 s | `tests/topiccli/check.py:226`, `tests/topiccli/check.py:232` |
| build | `replay` | `—` | 2 | 5–30 s | `tests/memory_defaults/check.py:128`, `tests/negative.py:25` |
| build | `source` | `—` | 2 | 5–30 s | `tests/standalone_profiles/replay.py:89`, `tests/workflow_process.py:155` |
| build | `stage` | `-vet` | 2 | 5–30 s | `odin/runstate/family_check.py:191`, `odin/runstate/reconcile_check.py:159` |
| build | `str(ROOT` | `-vet` | 2 | 5–30 s | `tests/app_runs/mutants.py:67`, `tests/app_shell/mutants.py:54` |
| build | `str(package` | `-o:{mode} -vet` | 2 | 5–30 s | `tests/native_tests_check.py:71`, `tests/runhost_native.py:45` |
| build | `tests/app_shell/driver` | `-vet` | 2 | 5–30 s | `mise.toml:6864`, `mise.toml:6881` |
| build | `tests/claim_transfer/client` | `—` | 2 | 5–30 s | `tests/claim_transfer/check.py:184`, `tests/claim_transfer/check.py:185` |
| build | `tests/claim_transfer/replay` | `—` | 2 | 5–30 s | `tests/claim_transfer/check.py:158`, `tests/claim_transfer/check.py:165` |
| build | `tests/gmail_read/driver` | `-vet` | 2 | 5–30 s | `mise.toml:2980`, `mise.toml:3029` |
| build | `tests/notion_read/driver` | `-vet` | 2 | 5–30 s | `mise.toml:2854`, `mise.toml:2903` |
| build | `tests/operator_consumer` | `-vet -vet-packages:main` | 2 | 5–30 s | `mise.toml:409`, `mise.toml:1370` |
| build | `tests/package_github/registry_driver` | `-vet -vet-packages:registry_driver` | 2 | 5–30 s | `tests/package_store/gate.sh:58`, `tests/package_store/gate.sh:64` |
| build | `tests/research/seed` | `-vet` | 2 | 5–30 s | `mise.toml:6469`, `tests/graphql_session_manager/check.py:137` |
| build | `x` | `-o:none` | 2 | 5–30 s | `scripts/verify_check_modes.py:679`, `tests/workflow_draft/check.py:936` |
| build | `x` | `-vet` | 2 | 5–30 s | `scripts/verify_check_modes.py:661`, `scripts/verify_check_modes.py:666` |
| test | `$host_package` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES= -define:ODIN_TEST_THREADS=1 -vet` | 2 | 5–30 s | `mise.toml:1369`, `mise.toml:4026` |
| test | `$root/odin/$package` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -o:none -vet` | 2 | 5–30 s | `mise.toml:2707`, `mise.toml:2735` |
| test | `$root/odin/connectors/$package` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -o:none -vet` | 2 | 5–30 s | `mise.toml:2765`, `mise.toml:2797` |
| test | `$store` | `-define:LOCALCONFIG_FAULTS=true -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES= -define:ODIN_TEST_THREADS=1 -vet` | 2 | 5–30 s | `mise.toml:4312`, `mise.toml:4371` |
| test | `PKG` | `—` | 2 | 5–30 s | `odin/flowplan/check.py:65`, `odin/flowplan/check.py:70` |
| test | `PKG` | `-define:GITFINALIZE_MUTANT={mutant} -o:none -vet` | 2 | 5–30 s | `tests/derived_finalize/check.py:754`, `tests/git_finalize/check.py:127` |
| test | `PKG` | `-define:MEMORY_MUTANT={mutant} -o:none` | 2 | 5–30 s | `tests/memory/check.py:151`, `tests/memory/snapshot_check.py:149` |
| test | `PKG` | `-define:WORKBOARD_MUTANT={mutant} -o:none -vet` | 2 | 5–30 s | `tests/workboard/check.py:105`, `tests/worktree/check.py:99` |
| test | `ROOT` | `-debug -vet` | 2 | 5–30 s | `tests/derived_finalize/check.py:749`, `tests/notion_write/checkpoint_model.py:103` |
| test | `ROOT` | `-vet` | 2 | 5–30 s | `tests/graphql_document/check.py:193`, `tests/progress_cuts/gate.py:79` |
| test | `odin/$pkg` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 2 | 5–30 s | `mise.toml:776`, `tests/cli_verification/plan_questions.sh:9` |
| test | `odin/catalog/clispec` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 2 | 5–30 s | `mise.toml:408`, `mise.toml:778` |
| test | `odin/cmd/noko` | `-vet-packages:main` | 2 | 30–120 s | `tests/direct_run/check.py:179`, `tests/loop_ops/check.py:110` |
| test | `odin/eventstore` | `-o:{mode} -vet` | 2 | 5–30 s | `odin/eventstore/check.py:153`, `tests/claim_transfer/check.py:130` |
| test | `odin/flowapi` | `-vet -vet-packages:flowapi` | 2 | 5–30 s | `odin/flowapi/check.py:192`, `tests/graphql_document/check.py:197` |
| test | `odin/flowcore` | `-define:ODIN_TEST_JSON_REPORT={{work}}/window-none.json -define:ODIN_TEST_NAMES={NAMES} -o:none -vet` | 2 | 5–30 s | `tests/window_verification/check.py:93`, `tests/window_verification/check.py:136` |
| test | `odin/flowplan/local` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 2 | 5–30 s | `mise.toml:933`, `tests/cli_verification/durable_plan.sh:28` |
| test | `odin/operator` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 2 | 5–30 s | `mise.toml:407`, `mise.toml:1363` |
| test | `odin/pdfcli` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 2 | 5–30 s | `mise.toml:620`, `mise.toml:3100` |
| test | `odin/runstate` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES= -define:ODIN_TEST_THREADS=1 -vet` | 2 | 5–30 s | `mise.toml:1362`, `mise.toml:4005` |
| test | `package` | `-debug -o:{mode} -vet` | 2 | 5–30 s | `tests/rerun_evidence/native.py:110`, `tests/topic_policy/check.py:89` |
| test | `package` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -vet` | 2 | 5–30 s | `tests/containerregistry/check.py:100`, `tests/terminal_control/check.py:138` |
| test | `package` | `-vet` | 2 | 5–30 s | `tests/hook_intake/check.py:144`, `tests/known_faults_runtime/check.py:115` |
| test | `pkg` | `-vet` | 2 | 5–30 s | `odin/agentpolicy/check.py:152`, `odin/planhost/check.py:387` |
| test | `quint-odin` | `—` | 2 | 5–30 s | `tests/stage2_itf.py:25`, `tests/stage3_quint_connect.py:47` |
| test | `x` | `-vet` | 2 | 5–30 s | `scripts/verify_check_modes.py:667`, `scripts/verify_check_modes.py:668` |
| build | `$1` | `-vet` | 1 | 5–30 s | `mise.toml:6189` |
| build | `$commands/replay` | `-vet` | 1 | 5–30 s | `mise.toml:6166` |
| build | `$maintenance/replay` | `-vet` | 1 | 5–30 s | `mise.toml:6179` |
| build | `$pkg/cmd` | `-vet -vet-packages:main` | 1 | 5–30 s | `scripts/check-noko.sh:104` |
| build | `$pkg/replay` | `-define:DIRECTORY_MUTANT= -vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:4578` |
| build | `$pkg/replay` | `-vet -vet-packages` | 1 | 5–30 s | `scripts/check-noko.sh:19` |
| build | `$pkg/replay` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:4576` |
| build | `$root/odin/cmd/noko` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_LOG_STATE_CHANGES=true -define:ODIN_TEST_THREADS=1 -vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:5543` |
| build | `$suite/fuzz` | `-o:none -vet` | 1 | 5–30 s | `mise.toml:2427` |
| build | `$suite/replay` | `-define:CONFIGADMIN_CHOICE_MUTANT=sibling -vet` | 1 | 5–30 s | `mise.toml:5556` |
| build | `$suite/replay` | `-define:DELIVERY_MUTANT= -vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:4733` |
| build | `$suite/replay` | `-define:MAINT_MUTANT= -vet` | 1 | 5–30 s | `mise.toml:5402` |
| build | `$suite/replay` | `-define:SESSION_COMMANDS_MUTANT=retirement -vet` | 1 | 5–30 s | `mise.toml:5861` |
| build | `$suite/replay` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:4725` |
| build | `$tests/replay` | `-define:MANIFEST_MUTANT= -vet -vet-packages:pkgcli` | 1 | 5–30 s | `tests/workflow_manifest/gate.sh:24` |
| build | `$tests/replay` | `-vet -vet-packages:main` | 1 | 5–30 s | `tests/workflow_manifest/gate.sh:22` |
| build | `$timeline/decide/replay` | `-o:none -vet` | 1 | 5–30 s | `mise.toml:7013` |
| build | `*args` | `—` | 1 | 5–30 s | `tests/native_parity/builds.py:64` |
| build | `*check_modes.plain(` | `—` | 1 | 5–30 s | `odin/pdfwrite/tests/mutants.py:388` |
| build | `-vet` | `-vet-packages:main` | 1 | 5–30 s | `tests/graphql_operations/check.py:547` |
| build | `/c/odin/runhost` | `-o:none -vet` | 1 | 5–30 s | `tests/parallel/check.py:807` |
| build | `/c/odin/runhost` | `-o:speed -vet` | 1 | 5–30 s | `tests/parallel/check.py:810` |
| build | `1` | `—` | 1 | 5–30 s | `tests/test_completion/check.py:720` |
| build | `:\n` | `—` | 1 | 5–30 s | `tests/noko_artifact/check.py:1798` |
| build | `BOOTSTRAP_REPLAY` | `-vet` | 1 | 5–30 s | `odin/localweb/check.py:508` |
| build | `CLI` | `-define:{define} -vet` | 1 | 5–30 s | `tests/documentcli/check.py:708` |
| build | `CLI` | `-vet` | 1 | 5–30 s | `tests/documentcli/check.py:699` |
| build | `CONSUMER` | `-o:{mode} -vet -vet-packages:main` | 1 | 5–30 s | `tests/quotacli/check.py:153` |
| build | `CONSUMER` | `-vet` | 1 | 5–30 s | `tests/httpgrant/model_check.py:384` |
| build | `CONSUMER` | `-vet -vet-packages:main` | 1 | 5–30 s | `tests/task_handover_packets/replay_check.py:70` |
| build | `FIXTURES` | `-vet` | 1 | 5–30 s | `tests/turn_proposals/model.py:38` |
| build | `HERE` | `-define:DEFINITION_MUTANT=cursor_membership` | 1 | 5–30 s | `tests/definition_history/check.py:163` |
| build | `HERE` | `-define:DEFINITION_MUTANT=missing_revision_check` | 1 | 5–30 s | `tests/graphql_definition_contracts/check.py:87` |
| build | `HOST` | `-define:HOST_MUTANT={mutant} -vet` | 1 | 5–30 s | `tests/connectorhost/check.py:236` |
| build | `HOST` | `-vet` | 1 | 5–30 s | `tests/connectorhost/check.py:232` |
| build | `PACKAGE` | `-vet` | 1 | 5–30 s | `odin/pdfwrite/tests/mutants.py:119` |
| build | `PACKAGE` | `-vet -vet-packages:main` | 1 | 5–30 s | `odin/pdfwrite/tests/mutants.py:181` |
| build | `PKG` | `-debug -vet -vet-packages:main` | 1 | 5–30 s | `odin/flowrun/check.py:234` |
| build | `PKG` | `-define:GITFINALIZE_MUTANT={mutant} -vet` | 1 | 5–30 s | `tests/git_finalize/check.py:175` |
| build | `PKG` | `-define:GMAIL_MUTANT={mutant} -o:none -vet` | 1 | 5–30 s | `tests/gmail/check.py:771` |
| build | `PKG` | `-define:QUOTACLI_MUTANT={mutant} -vet` | 1 | 5–30 s | `tests/quotacli/check.py:193` |
| build | `PKG` | `-define:VOICE_MUTANT={mutant}` | 1 | 5–30 s | `tests/voice/check.py:965` |
| build | `PKG` | `-o:speed -vet` | 1 | 5–30 s | `odin/runhost/check.py:805` |
| build | `PKG` | `-vet -vet-packages:main` | 1 | 5–30 s | `tests/voice/check.py:948` |
| build | `PURE` | `—` | 1 | 5–30 s | `tests/cache_maintenance/check.py:191` |
| build | `PURE` | `-vet` | 1 | 5–30 s | `tests/cache_maintenance/check.py:187` |
| build | `RECEIPT_REPLAY` | `-vet` | 1 | 5–30 s | `tests/web_editor/check.py:204` |
| build | `REPLAY` | `-define:DEFINITION_CLI_MUTANT=foreign_owner` | 1 | 5–30 s | `tests/definition_cli/check.py:101` |
| build | `REPLAY` | `-define:RECONCILE_MUTANT={mutant}` | 1 | 5–30 s | `tests/event_reconcile/proofs/check.py:296` |
| build | `REPLAY` | `-define:REGISTER_MUTANT={mutant}` | 1 | 5–30 s | `tests/workflow_register/gate.py:154` |
| build | `REPLAY` | `-define:{define}={mutant}` | 1 | 5–30 s | `tests/memory_retention/check.py:229` |
| build | `ROOT` | `—` | 1 | 5–30 s | `tests/apple_effects/check.py:640` |
| build | `ROOT` | `-define:GF_DRIVER=true` | 1 | 5–30 s | `tests/derived_finalize/check.py:795` |
| build | `ROOT` | `-define:GF_DRIVER=true -o:none` | 1 | 5–30 s | `tests/git_finalize/check.py:195` |
| build | `ROOT` | `-define:HOST_MUTANT={mutant} -vet` | 1 | 5–30 s | `tests/connectorhost/check.py:282` |
| build | `ROOT` | `-define:{define} -vet` | 1 | 5–30 s | `tests/documentcli/check.py:256` |
| build | `ROOT` | `-o:none` | 1 | 5–30 s | `tests/workoperator/check.py:365` |
| build | `ROOT` | `-o:{mode} -vet -vet-packages:main` | 1 | 5–30 s | `tests/git_finalize/check.py:134` |
| build | `SOURCE_PACKAGE` | `-o:{SESSION_MODE} -vet` | 1 | 5–30 s | `tests/cli_verification/matrix.py:80` |
| build | `SOURCE_PACKAGE` | `-o:{mode} -vet` | 1 | 5–30 s | `tests/cli_verification/matrix.py:74` |
| build | `TOPIC_TESTS` | `—` | 1 | 5–30 s | `tests/memory_versions/check.py:169` |
| build | `and` | `—` | 1 | 5–30 s | `tests/workflow_register/gate.py:103` |
| build | `base` | `-debug -vet` | 1 | 5–30 s | `odin/planhost/check.py:354` |
| build | `canary` | `-o:none` | 1 | 5–30 s | `tests/job_record.py:148` |
| build | `checkout` | `-vet -vet-packages:main` | 1 | 5–30 s | `tests/turn_proposals/mutations.py:52` |
| build | `clean` | `-o:{mode} -vet` | 1 | 5–30 s | `tests/workflow_convert/check.py:175` |
| build | `configuration` | `-o:none` | 1 | 5–30 s | `tests/job_record.py:158` |
| build | `consumer` | `—` | 1 | 5–30 s | `tests/web_editor/check.py:641` |
| build | `driver` | `-vet` | 1 | 5–30 s | `tests/web_editor/check.py:223` |
| build | `entry` | `—` | 1 | 5–30 s | `tests/dynamic_fanout/boundary.py:61` |
| build | `examples/counter_declarative` | `—` | 1 | 5–30 s | `tests/stage3_quint_connect.py:87` |
| build | `examples/counter_declarative` | `-define:RAVEN_COUNTER_CAP=11` | 1 | 5–30 s | `tests/stage3_quint_connect.py:89` |
| build | `examples/kv_lease` | `—` | 1 | 5–30 s | `tests/stage3_quint_connect.py:88` |
| build | `examples/kv_lease` | `-define:RAVEN_KV_KEEP_EXPIRED=true` | 1 | 5–30 s | `tests/stage3_quint_connect.py:90` |
| build | `exit` | `—` | 1 | 5–30 s | `tests/command_steps/controls_check.py:493` |
| build | `f` | `-o:none` | 1 | 5–30 s | `tests/provider_transport/gate/run.py:312` |
| build | `f` | `-vet -vet-packages:main` | 1 | 5–30 s | `tests/graphql_public_sessions/check.py:140` |
| build | `failed` | `—` | 1 | 5–30 s | `tests/provider_transport/loopback_tls/check.py:399` |
| build | `label` | `—` | 1 | 5–30 s | `tests/job_record.py:157` |
| build | `odin/$package` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_LOG_STATE_CHANGES=true -define:ODIN_TEST_THREADS=1 -define:WORKBOARD_READ_BARRIER=true -vet` | 1 | 5–30 s | `mise.toml:6458` |
| build | `odin/adapter/acpreplay` | `-vet -vet-packages:main` | 1 | 5–30 s | `scripts/check-noko.sh:29` |
| build | `odin/agentpolicy/worker/integration/fixture/wrapper` | `—` | 1 | 5–30 s | `odin/agentpolicy/check.py:142` |
| build | `odin/agentusage/replay` | `—` | 1 | 5–30 s | `odin/agentusage/check.py:287` |
| build | `odin/aicli/cmd` | `-vet -vet-packages:main` | 1 | 5–30 s | `odin/aicli/tests/check.py:533` |
| build | `odin/appmodel/replay` | `-o:none -vet` | 1 | 5–30 s | `mise.toml:6846` |
| build | `odin/appscreens/fence/replay` | `-o:none -vet` | 1 | 5–30 s | `mise.toml:6973` |
| build | `odin/appshell/decide/replay` | `-o:none -vet` | 1 | 5–30 s | `mise.toml:6845` |
| build | `odin/authusers/replay` | `-vet -vet-packages:main` | 1 | 5–30 s | `tests/auth_users/gate.py:163` |
| build | `odin/callstep/consumer` | `-o:{mode} -vet` | 1 | 5–30 s | `odin/callstep/check.py:198` |
| build | `odin/callstep/replay` | `-o:{mode} -vet -vet-packages:main` | 1 | 5–30 s | `odin/callstep/check.py:223` |
| build | `odin/catalog/replay` | `—` | 1 | 5–30 s | `odin/catalog/check_retry.py:12` |
| build | `odin/cmd/noko` | `-debug -define:APPROOT_MUTANT={mutant}` | 1 | 30–120 s | `tests/default_root/check.py:135` |
| build | `odin/cmd/noko` | `-debug -define:RUNHOST_DRIVER=true` | 1 | 30–120 s | `tests/run_defaults/check.py:170` |
| build | `odin/cmd/noko` | `-debug -define:{define}={name}` | 1 | 30–120 s | `tests/run_defaults/check.py:206` |
| build | `odin/cmd/noko` | `-debug -vet -vet-packages:$packages` | 1 | 30–120 s | `mise.toml:6471` |
| build | `odin/cmd/noko` | `-define:MODELFETCH_TIME_DIVISOR=20 -vet` | 1 | 30–120 s | `mise.toml:6361` |
| build | `odin/cmd/noko` | `-define:NOKO_CATALOG_DURABILITY_PROBE=true -define:RUNHOST_DRIVER=true -o:none -vet -vet-packages:main` | 1 | 30–120 s | `mise.toml:4158` |
| build | `odin/cmd/noko` | `-define:NOKO_CATALOG_PROBE=true` | 1 | 30–120 s | `odin/catalog/check.py:42` |
| build | `odin/cmd/noko` | `-define:NOKO_VERSION=` | 1 | 30–120 s | `mise.toml:7131` |
| build | `odin/cmd/noko` | `-define:NOKO_VERSION= -o:speed` | 1 | 30–120 s | `mise.toml:7092` |
| build | `odin/cmd/noko` | `-define:PKGCLI_FAULTS=true -vet -vet-packages:main` | 1 | 30–120 s | `tests/local_package_contracts/gate.sh:75` |
| build | `odin/cmd/noko` | `-define:ROUTINE_FAULTS=true -vet -vet-packages:main` | 1 | 30–120 s | `mise.toml:3618` |
| build | `odin/cmd/noko` | `-define:RUNHOST_DRIVER=true -define:RUNHOST_LEGACY_ACCESS=true -vet -vet-packages:main` | 1 | 30–120 s | `mise.toml:6791` |
| build | `odin/cmd/noko` | `-define:SERVICEKEY_DRIVER=true -vet -vet-packages:main` | 1 | 30–120 s | `mise.toml:1852` |
| build | `odin/cmd/noko` | `-o:$mode -vet -vet-packages:main` | 1 | 30–120 s | `mise.toml:4156` |
| build | `odin/cmd/noko` | `-o:speed` | 1 | 30–120 s | `tests/run_defaults/check.py:175` |
| build | `odin/cmd/noko` | `-o:speed -vet -vet-packages:$packages` | 1 | 30–120 s | `mise.toml:6473` |
| build | `odin/cmd/noko` | `-o:{mode}` | 1 | 30–120 s | `tests/provider_transport/gate/run.py:325` |
| build | `odin/cmd/noko` | `-vet -vet-packages:{VET_PACKAGES}` | 1 | 30–120 s | `tests/knowledge_operations/check.py:168` |
| build | `odin/cmd/noko-app` | `-o:speed -vet -vet-packages:main` | 1 | 30–120 s | `mise.toml:6819` |
| build | `odin/cmd/noko-release` | `—` | 1 | 30–120 s | `tests/cli_package/mutations.py:99` |
| build | `odin/cmd/noko-release` | `-o:none` | 1 | 30–120 s | `mise.toml:7094` |
| build | `odin/cmd/noko-release` | `-vet` | 1 | 30–120 s | `mise.toml:7126` |
| build | `odin/cmd/noko-storage` | `—` | 1 | 30–120 s | `mise.toml:7128` |
| build | `odin/cmd/noko-storage` | `-o:speed -vet -vet-packages:main` | 1 | 30–120 s | `mise.toml:3480` |
| build | `odin/cmd/noko-storage` | `-vet -vet-packages:main` | 1 | 30–120 s | `tests/storage_soko/local/run.py:12` |
| build | `odin/configadmin/replay` | `-vet` | 1 | 5–30 s | `tests/graphql_admin_configuration/gate.py:179` |
| build | `odin/configgraph/replay` | `-vet` | 1 | 5–30 s | `odin/configgraph/check.py:149` |
| build | `odin/configtoml/replay` | `-vet` | 1 | 5–30 s | `mise.toml:6240` |
| build | `odin/connectors/auth/replay` | `-vet` | 1 | 5–30 s | `mise.toml:2263` |
| build | `odin/connectors/calendar/replay` | `-o:none -vet` | 1 | 5–30 s | `mise.toml:2925` |
| build | `odin/connectors/gmail/replay` | `-vet` | 1 | 5–30 s | `tests/known_faults_tools/check.py:140` |
| build | `odin/connectors/google/replay` | `-o:none -vet` | 1 | 5–30 s | `mise.toml:2293` |
| build | `odin/consoleview/replay` | `-vet` | 1 | 5–30 s | `odin/consoleview/check.py:161` |
| build | `odin/controlsession/replay` | `-vet` | 1 | 5–30 s | `odin/controlsession/check.py:163` |
| build | `odin/controlsession/replay` | `-vet -vet-packages:main` | 1 | 5–30 s | `odin/controlsession/check.py:120` |
| build | `odin/diffgraph/replay` | `-vet -vet-packages:main` | 1 | 5–30 s | `odin/diffgraph/check.py:185` |
| build | `odin/directrun/consumer` | `-o:{mode} -vet` | 1 | 5–30 s | `tests/direct_run/check.py:183` |
| build | `odin/directrun/replay` | `-o:{mode} -vet -vet-packages:main` | 1 | 5–30 s | `tests/direct_run/check.py:215` |
| build | `odin/doctorstorage/replay` | `-vet` | 1 | 5–30 s | `odin/doctorstorage/check.py:107` |
| build | `odin/envlive/replay` | `-vet` | 1 | 5–30 s | `odin/envlive/check.py:135` |
| build | `odin/eventquery/replay` | `-define:EVENTS_MUTANT= -vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:491` |
| build | `odin/eventquery/replay` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:489` |
| build | `odin/eventsserve/redispatch_replay` | `-vet` | 1 | 5–30 s | `tests/events_emit_serve/check.py:1347` |
| build | `odin/eventsserve/sources_replay` | `-vet` | 1 | 5–30 s | `tests/events_emit_serve/check.py:1398` |
| build | `odin/flowapi/consumer` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:1286` |
| build | `odin/flowapi/lean_native` | `—` | 1 | 5–30 s | `odin/flowapi/check.py:334` |
| build | `odin/flowapi/replay` | `-vet -vet-packages:main` | 1 | 5–30 s | `odin/flowapi/check.py:249` |
| build | `odin/gcsweep/replay` | `-vet -vet-packages:main` | 1 | 5–30 s | `odin/gcsweep/check.py:123` |
| build | `odin/graphdoc/replay` | `-vet -vet-packages:main` | 1 | 5–30 s | `tests/graphql_document/check.py:254` |
| build | `odin/graphmanagercli/replay` | `-vet -vet-packages:main` | 1 | 5–30 s | `tests/graphql_session_manager/check.py:120` |
| build | `odin/instanceexecution/replay` | `-define:IE_MUTANT=authored -vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:7203` |
| build | `odin/instanceexecution/replay` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:7201` |
| build | `odin/instances/patchreplay` | `-vet` | 1 | 5–30 s | `odin/instances/patch_check.py:64` |
| build | `odin/instances/replay` | `-vet` | 1 | 5–30 s | `odin/instances/check.py:167` |
| build | `odin/localconfig/owner_replay` | `-define:LOCALCONFIG_OWNER_MUTANT= -vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:4401` |
| build | `odin/localconfig/owner_replay` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:4394` |
| build | `odin/localconfig/profiles_replay` | `-define:LOCALCONFIG_CATALOG_MUTANT=` | 1 | 5–30 s | `mise.toml:4338` |
| build | `odin/localconfig/profiles_replay` | `-vet` | 1 | 5–30 s | `mise.toml:4335` |
| build | `odin/localconfig/replay` | `-define:LOCALCONFIG_FAULTS=true -vet` | 1 | 5–30 s | `mise.toml:1037` |
| build | `odin/localconfig/replay` | `-vet` | 1 | 5–30 s | `mise.toml:1036` |
| build | `odin/localweb/replay` | `-vet` | 1 | 5–30 s | `odin/localweb/check.py:469` |
| build | `odin/loopviews/replay` | `—` | 1 | 5–30 s | `odin/loopviews/check.py:183` |
| build | `odin/managerpolicy/legacy_replay` | `-vet -vet-packages:main` | 1 | 5–30 s | `tests/graphql_manager/check.py:125` |
| build | `odin/managerpolicy/replay` | `-vet -vet-packages:main` | 1 | 5–30 s | `odin/managerpolicy/check.py:117` |
| build | `odin/modelcatalog/replay` | `-vet` | 1 | 5–30 s | `mise.toml:4489` |
| build | `odin/modelconfig/replay` | `-vet` | 1 | 5–30 s | `mise.toml:6351` |
| build | `odin/modelquery/replay` | `-define:MODELS_MUTANT= -vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:1532` |
| build | `odin/modelquery/replay` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:1530` |
| build | `odin/modelswitch/replay` | `-vet` | 1 | 5–30 s | `tests/cli_verification/model_switch.sh:18` |
| build | `odin/modelswitch/replay_profile` | `-vet` | 1 | 5–30 s | `tests/cli_verification/launch_profiles.sh:31` |
| build | `odin/occurrence/replay` | `—` | 1 | 5–30 s | `odin/occurrence/check.py:189` |
| build | `odin/occurrence/replay` | `-define:OCCURRENCE_MUTANT={m}` | 1 | 5–30 s | `odin/occurrence/check.py:196` |
| build | `odin/pdfcli/outline_replay` | `-define:OUTLINE_SEED_DEFECT=true -vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:613` |
| build | `odin/pdfcli/outline_replay` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:612` |
| build | `odin/pdfinspect/replay` | `-define:PDF_INSPECT_MUTANT=$mutant -vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:3055` |
| build | `odin/pdfinspect/replay` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:3053` |
| build | `odin/pdfinspect/tests/consumer` | `-o:$check_tool -vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:3065` |
| build | `odin/pdfwrite/replay` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:3091` |
| build | `odin/pkgpublish/replay` | `-define:PUBLISH_MUTANT= -vet -vet-packages:pkgpublish` | 1 | 5–30 s | `tests/package_publish/gate.sh:26` |
| build | `odin/pkgpublish/replay` | `-vet -vet-packages:main` | 1 | 5–30 s | `tests/package_publish/gate.sh:24` |
| build | `odin/pkgstore/replay` | `-define:PKGSTORE_MUTANT= -vet -vet-packages:pkgstore` | 1 | 5–30 s | `tests/package_store/gate.sh:31` |
| build | `odin/pkgstore/replay` | `-vet -vet-packages:main` | 1 | 5–30 s | `tests/package_store/gate.sh:23` |
| build | `odin/pkgview/replay` | `-define:PKG_MUTANT= -vet -vet-packages:pkgview` | 1 | 5–30 s | `tests/local_package_contracts/gate.sh:29` |
| build | `odin/pkgview/replay` | `-vet -vet-packages:main` | 1 | 5–30 s | `tests/local_package_contracts/gate.sh:27` |
| build | `odin/pluginexec/replay` | `-define:PLUGINEXEC_MUTANT=` | 1 | 5–30 s | `mise.toml:5986` |
| build | `odin/pluginexec/replay` | `-vet` | 1 | 5–30 s | `mise.toml:5981` |
| build | `odin/pluginregistry/lifecycle_replay` | `-define:PLUGINREGISTRY_MUTANT=` | 1 | 5–30 s | `mise.toml:3320` |
| build | `odin/pluginregistry/lifecycle_replay` | `-vet` | 1 | 5–30 s | `mise.toml:3317` |
| build | `odin/pluginregistry/replay` | `-define:PLUGINREGISTRY_MUTANT=` | 1 | 5–30 s | `mise.toml:3327` |
| build | `odin/pluginregistry/replay` | `-vet` | 1 | 5–30 s | `mise.toml:3324` |
| build | `odin/providers/replay` | `-vet` | 1 | 5–30 s | `mise.toml:4450` |
| build | `odin/researchcli` | `-debug` | 1 | 5–30 s | `tests/research_mesh/policy_checks.py:98` |
| build | `odin/routine/replay` | `-define:ROUTINE_MUTANT= -vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:3601` |
| build | `odin/runhost/prompt_turns_replay` | `-o:$check_tool -vet` | 1 | 5–30 s | `mise.toml:3834` |
| build | `odin/runhost/tests/driver` | `-define:RUNHOST_DRIVER=true -vet` | 1 | 5–30 s | `mise.toml:4031` |
| build | `odin/runstore/prompt_vectors` | `-o:$check_tool -vet` | 1 | 5–30 s | `mise.toml:3747` |
| build | `odin/sandbox/replay` | `-o:none -vet` | 1 | 5–30 s | `mise.toml:2700` |
| build | `odin/servicekeys/replay` | `-vet -vet-packages:main` | 1 | 5–30 s | `odin/servicekeys/check.py:186` |
| build | `odin/servingadmission/replay` | `-vet -vet-packages:main` | 1 | 5–30 s | `odin/servingadmission/check.py:166` |
| build | `odin/sessionreport/events_replay` | `-define:EVENTS_MUTANT=anyattempt -vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:4828` |
| build | `odin/sessionreport/events_replay` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:4827` |
| build | `odin/sessionreport/replay` | `-define:REPORT_MUTANT= -vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:4820` |
| build | `odin/sessionreport/replay` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:4818` |
| build | `odin/sessionsnapshot/replay` | `-define:SNAPSHOT_MUTANT= -vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:4547` |
| build | `odin/sessionsnapshot/replay` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:4545` |
| build | `odin/sessionview/activityreplay` | `-define:ACTIVITY_MUTANT= -vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:4674` |
| build | `odin/sessionview/activityreplay` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:4672` |
| build | `odin/sessionview/replay` | `-define:VIEWS_MUTANT= -vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:1820` |
| build | `odin/sessionview/replay` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:1818` |
| build | `odin/specialist/matrix_replay` | `-define:SPECIALIST_MUTANT=blind_position -vet` | 1 | 5–30 s | `mise.toml:5812` |
| build | `odin/specialist/matrix_replay` | `-vet` | 1 | 5–30 s | `mise.toml:5811` |
| build | `odin/storagecompact/replay` | `-vet` | 1 | 5–30 s | `odin/storagecompact/check.py:99` |
| build | `odin/tui` | `-vet -vet-packages:tui` | 1 | 5–30 s | `tests/tui_topics/check.py:204` |
| build | `odin/webauth/replay` | `-vet` | 1 | 5–30 s | `tests/web_auth_accounts/check.py:130` |
| build | `odin/workcontrol/replay` | `-vet` | 1 | 5–30 s | `odin/workcontrol/check.py:197` |
| build | `odin/workcontrol/replay` | `-vet -vet-packages:main` | 1 | 5–30 s | `odin/workcontrol/check.py:154` |
| build | `odin/workdetail/consumer` | `-o:{mode} -vet` | 1 | 5–30 s | `odin/workdetail/check.py:120` |
| build | `odin/workdetail/replay` | `-vet` | 1 | 5–30 s | `odin/workdetail/check.py:237` |
| build | `odin/workdetail/replay` | `-vet -vet-packages:main` | 1 | 5–30 s | `odin/workdetail/check.py:156` |
| build | `odin/workflowcopy/replay` | `—` | 1 | 5–30 s | `odin/workflowcopy/check.py:328` |
| build | `odin/workflowcopy/replay` | `-vet -vet-packages:main` | 1 | 5–30 s | `odin/workflowcopy/check.py:301` |
| build | `odin/workgraph/replay` | `-vet -vet-packages:main` | 1 | 5–30 s | `odin/workgraph/check.py:128` |
| build | `or` | `—` | 1 | 5–30 s | `tests/workflow_process.py:231` |
| build | `package` | `-define:ODIN_TEST_THREADS=1` | 1 | 5–30 s | `tests/provider_transport/gate/run.py:119` |
| build | `package` | `-define:{define}={mutant} -vet` | 1 | 5–30 s | `tests/anydoc/seeded.py:147` |
| build | `package` | `-vet -vet-packages:main` | 1 | 5–30 s | `tests/storage_soko/proofs/check.py:1085` |
| build | `path` | `—` | 1 | 5–30 s | `tests/graphql_launch/catalog_cases.py:591` |
| build | `pkg` | `—` | 1 | 5–30 s | `odin/runstore/tests/mutations.py:125` |
| build | `pkg` | `-define:ODIN_TEST_THREADS=1` | 1 | 5–30 s | `odin/runstore/tests/mutations.py:127` |
| build | `pkg` | `-o:{mode} -vet` | 1 | 5–30 s | `odin/runstate/wait_check.py:156` |
| build | `programs[index` | `—` | 1 | 5–30 s | `tests/native_raven/bootstrap.py:683` |
| build | `replay_stage.stage(evidence` | `—` | 1 | 5–30 s | `odin/runstore/check.py:251` |
| build | `scratch` | `-vet` | 1 | 5–30 s | `tests/task_command/replay/latest_record.py:80` |
| build | `source` | `-o:none -vet -vet-packages:{scope}` | 1 | 5–30 s | `tests/verdicts_test.py:398` |
| build | `source` | `-o:{mode} -vet` | 1 | 5–30 s | `tests/instruction/gate.py:178` |
| build | `source` | `-vet -vet-packages:{packages}` | 1 | 5–30 s | `tests/known_faults_runtime/check.py:233` |
| build | `src` | `-o:{mode} -vet` | 1 | 5–30 s | `odin/agentquota/check.py:44` |
| build | `src` | `-o:{mode} -vet-packages:main` | 1 | 5–30 s | `tests/provider_transport/gate/run.py:296` |
| build | `src_root` | `-o:{mode} -vet -vet-packages:main` | 1 | 5–30 s | `tests/provider_transport/replay.py:592` |
| build | `stage` | `—` | 1 | 5–30 s | `tests/launch_values/controls.py:138` |
| build | `staged` | `-debug` | 1 | 5–30 s | `tests/run_defaults/check.py:216` |
| build | `staged` | `-vet` | 1 | 5–30 s | `tests/run_defaults/check.py:193` |
| build | `stale_copy(work` | `—` | 1 | 5–30 s | `tests/instance_graphql_legacy/check.py:133` |
| build | `str(HERE` | `—` | 1 | 5–30 s | `tests/home_assistant/check.py:528` |
| build | `str(HOST` | `—` | 1 | 5–30 s | `tests/provider_transport/launch/check.py:154` |
| build | `str(PACKAGE` | `—` | 1 | 5–30 s | `odin/pdfwrite/tests/mutants.py:507` |
| build | `str(PACKAGE` | `-o:{mode} -vet` | 1 | 5–30 s | `tests/runhost_select.py:59` |
| build | `str(PACKAGE` | `-vet` | 1 | 5–30 s | `odin/pdfwrite/tests/mutants.py:467` |
| build | `str(PACKAGE` | `-vet -vet-packages:main` | 1 | 5–30 s | `odin/pdfwrite/tests/mutants.py:471` |
| build | `str(PKG` | `—` | 1 | 5–30 s | `tests/partial_budget/check.py:198` |
| build | `str(PKG` | `-vet` | 1 | 5–30 s | `odin/recovery/check.py:129` |
| build | `str(REPLAY` | `-vet -vet-packages:main` | 1 | 5–30 s | `tests/service_records/model_check.py:271` |
| build | `str(ROOT` | `-o:{mode} -vet` | 1 | 5–30 s | `tests/app_instances/webhost_client.py:22` |
| build | `str(SOURCES[binary` | `-o:none -vet` | 1 | 5–30 s | `tests/plugin_catalog/mutants.py:30` |
| build | `str(base` | `—` | 1 | 5–30 s | `tests/nodecatalog/mutants.py:68` |
| build | `str(base` | `-vet` | 1 | 5–30 s | `odin/flowplan/tests/replay_controls.py:93` |
| build | `str(cases.ROOT` | `-vet` | 1 | 5–30 s | `tests/notion_write/mutants.py:42` |
| build | `str(check.HERE` | `-o:none -vet` | 1 | 5–30 s | `tests/notion_read/mutants.py:29` |
| build | `str(cli` | `—` | 1 | 5–30 s | `scripts/raven-setup.py:433` |
| build | `str(copy` | `-vet -vet-packages:main` | 1 | 5–30 s | `tests/serve_selection/check.py:487` |
| build | `str(entry` | `—` | 1 | 5–30 s | `.agents/skills/odin-package-design/scripts/deps.py:163` |
| build | `str(folder` | `-vet` | 1 | 5–30 s | `tests/run_identity/mutants.py:45` |
| build | `str(home` | `—` | 1 | 5–30 s | `scripts/mutation_unit.py:86` |
| build | `str(package` | `-vet` | 1 | 5–30 s | `tests/launch_profiles/sources.py:99` |
| build | `str(replay_dir` | `-vet` | 1 | 5–30 s | `odin/runprogress/check.py:196` |
| build | `str(replay_dir` | `-vet -vet-packages:main` | 1 | 5–30 s | `tests/http_turns/replay.py:110` |
| build | `str(root` | `—` | 1 | 5–30 s | `scripts/raven-setup.py:342` |
| build | `str(run_dir` | `—` | 1 | 5–30 s | `tests/provider_transport/loopback_tls/check.py:391` |
| build | `str(source` | `-o:none -vet` | 1 | 5–30 s | `tests/apple_read/mutation.py:34` |
| build | `str(source` | `-vet` | 1 | 5–30 s | `tests/research_mesh/policy_checks.py:44` |
| build | `str(source_tree` | `—` | 1 | 5–30 s | `tests/catalog_lifecycle/check.py:965` |
| build | `str(target` | `-vet` | 1 | 5–30 s | `odin/recovery/check.py:146` |
| build | `str(tree` | `-debug` | 1 | 5–30 s | `tests/rerun_evidence/processes.py:1040` |
| build | `str(tree` | `-vet` | 1 | 5–30 s | `tests/single_node_execution/mutants.py:47` |
| build | `str(work` | `-define:RUNHOST_DRIVER=true` | 1 | 5–30 s | `tests/command_steps/check.py:2114` |
| build | `tests/adapter_consumer` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:264` |
| build | `tests/app_instances/create_replay` | `-vet` | 1 | 5–30 s | `tests/app_instances/gate.py:180` |
| build | `tests/app_runs/driver` | `-vet` | 1 | 5–30 s | `mise.toml:7023` |
| build | `tests/app_topics/driver` | `-vet` | 1 | 5–30 s | `mise.toml:6916` |
| build | `tests/app_workflows/driver` | `-vet` | 1 | 5–30 s | `mise.toml:6947` |
| build | `tests/apple_read/driver` | `-o:none -vet` | 1 | 5–30 s | `mise.toml:2806` |
| build | `tests/cli_package/fixture` | `-vet` | 1 | 5–30 s | `tests/cli_package/fixtures.py:38` |
| build | `tests/codex_route/replay` | `—` | 1 | 5–30 s | `tests/codex_route/replay.py:24` |
| build | `tests/command_steps/consumer` | `—` | 1 | 5–30 s | `tests/command_steps/mutations.py:185` |
| build | `tests/command_steps/consumer` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:6571` |
| build | `tests/configuration_profiles/consumer` | `-vet` | 1 | 5–30 s | `mise.toml:4327` |
| build | `tests/connector_base/driver` | `-debug -vet` | 1 | 5–30 s | `mise.toml:2264` |
| build | `tests/connector_base/driver` | `-o:speed -vet` | 1 | 5–30 s | `mise.toml:2266` |
| build | `tests/connector_base/vectors` | `-vet` | 1 | 5–30 s | `mise.toml:2262` |
| build | `tests/container_steps/consumer` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:6730` |
| build | `tests/containerregistry/consumer` | `-vet` | 1 | 5–30 s | `tests/containerregistry/check.py:103` |
| build | `tests/custom_models/consumer` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:6508` |
| build | `tests/data_steps/consumer` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:6624` |
| build | `tests/definition_edits/replay` | `-define:{key}={mutant}` | 1 | 5–30 s | `tests/definition_edits/check.py:177` |
| build | `tests/definition_edits/replay` | `-vet` | 1 | 5–30 s | `tests/definition_edits/check.py:168` |
| build | `tests/definition_retention/replay` | `—` | 1 | 5–30 s | `tests/definition_retention/check.py:102` |
| build | `tests/definition_retention/replay` | `-vet` | 1 | 5–30 s | `tests/definition_retention/check.py:99` |
| build | `tests/diffgraph_consumer` | `-vet -vet-packages:main` | 1 | 5–30 s | `odin/diffgraph/check.py:156` |
| build | `tests/doctorstorage/consumer` | `-vet -vet-packages:main` | 1 | 5–30 s | `odin/doctorstorage/check.py:87` |
| build | `tests/durable_routes/consumer` | `-vet -vet-packages:main` | 1 | 5–30 s | `tests/cli_verification/durable_routes.sh:12` |
| build | `tests/durable_routes/replay` | `-vet` | 1 | 5–30 s | `tests/cli_verification/durable_routes.sh:22` |
| build | `tests/environment_live/consumer` | `-vet` | 1 | 5–30 s | `odin/envlive/check.py:119` |
| build | `tests/event_reconcile/consumer` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:3534` |
| build | `tests/eventhistory_consumer` | `-vet` | 1 | 5–30 s | `odin/eventhistory/check.py:215` |
| build | `tests/eventschedules_consumer` | `-vet -vet-packages:main` | 1 | 5–30 s | `odin/eventschedules/check.py:191` |
| build | `tests/eventstore_consumer` | `-o:{mode} -vet -vet-packages:main` | 1 | 5–30 s | `odin/eventstore/check.py:231` |
| build | `tests/full_access/consumer` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:6788` |
| build | `tests/gcsweep/consumer` | `-vet -vet-packages:main` | 1 | 5–30 s | `odin/gcsweep/check.py:96` |
| build | `tests/git_steps/consumer` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:7323` |
| build | `tests/gmail_write/vectors` | `-vet` | 1 | 5–30 s | `mise.toml:3011` |
| build | `tests/google_auth/driver` | `-vet` | 1 | 5–30 s | `mise.toml:2311` |
| build | `tests/graphdoc_consumer` | `-vet` | 1 | 5–30 s | `tests/graphql_document/check.py:213` |
| build | `tests/graphql_configuration/consumer` | `-vet` | 1 | 5–30 s | `odin/configgraph/check.py:92` |
| build | `tests/graphql_configuration_owner/consumer` | `-vet` | 1 | 5–30 s | `mise.toml:4381` |
| build | `tests/graphql_events/consumer` | `-o:$check_tool -vet` | 1 | 5–30 s | `mise.toml:495` |
| build | `tests/graphql_loop_views/producer` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:3188` |
| build | `tests/graphql_loop_views/reader_probe` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:3189` |
| build | `tests/graphql_models/consumer` | `-o:$check_tool -vet` | 1 | 5–30 s | `mise.toml:1536` |
| build | `tests/graphql_rerun/consumer` | `-o:none -vet` | 1 | 5–30 s | `mise.toml:1923` |
| build | `tests/graphql_session_mutations/replay` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:5454` |
| build | `tests/graphql_session_snapshot/consumer` | `-vet` | 1 | 5–30 s | `mise.toml:4539` |
| build | `tests/graphql_session_views/consumer` | `-o:$check_tool -vet` | 1 | 5–30 s | `mise.toml:1824` |
| build | `tests/http_turns/consumer` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:1415` |
| build | `tests/itf` | `—` | 1 | 5–30 s | `tests/stage2_itf.py:28` |
| build | `tests/local_cursor/consumer` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:1220` |
| build | `tests/local_cursor/replay` | `—` | 1 | 5–30 s | `tests/local_cursor/replay.py:132` |
| build | `tests/local_web/consumer` | `-vet` | 1 | 5–30 s | `odin/localweb/check.py:453` |
| build | `tests/loopviews_consumer` | `-vet -vet-packages:main` | 1 | 5–30 s | `odin/loopviews/check.py:154` |
| build | `tests/manager_control/consumer` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:4699` |
| build | `tests/matrix/driver` | `-vet` | 1 | 5–30 s | `mise.toml:5825` |
| build | `tests/model_discovery/tls_client` | `-vet` | 1 | 5–30 s | `mise.toml:6355` |
| build | `tests/model_list/consumer` | `-debug -vet` | 1 | 5–30 s | `mise.toml:4495` |
| build | `tests/model_list/consumer` | `-o:speed -vet` | 1 | 5–30 s | `mise.toml:4497` |
| build | `tests/node_policy/driver` | `—` | 1 | 5–30 s | `tests/node_policy/barriers.py:119` |
| build | `tests/nodecatalog/consumer` | `-o:none -vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:2741` |
| build | `tests/nodecatalog/consumer` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:2192` |
| build | `tests/notion_write/vectors` | `-vet` | 1 | 5–30 s | `mise.toml:2873` |
| build | `tests/occurrence_consumer` | `-o:{mode} -vet -vet-packages:main` | 1 | 5–30 s | `odin/occurrence/check.py:229` |
| build | `tests/operation_check/row_probe` | `-vet -vet-atomic-access -vet-nil-deref -vet-packages:main -vet-uninitialized` | 1 | 5–30 s | `mise.toml:6883` |
| build | `tests/package_archive/replay` | `-define:PUB_MUTANT=stale -vet -vet-packages:pkgview` | 1 | 5–30 s | `tests/local_package_contracts/gate.sh:41` |
| build | `tests/package_archive/replay` | `-vet -vet-packages:main` | 1 | 5–30 s | `tests/local_package_contracts/gate.sh:40` |
| build | `tests/partial_budget/consumer` | `-vet` | 1 | 5–30 s | `tests/partial_budget/check.py:261` |
| build | `tests/pkg_registry/replay` | `-define:REMOVAL_MUTANT=url -vet -vet-packages:pkgregistry` | 1 | 5–30 s | `tests/package_lifecycle/gate.sh:17` |
| build | `tests/pkg_registry/replay` | `-vet -vet-packages:main` | 1 | 5–30 s | `tests/package_lifecycle/gate.sh:16` |
| build | `tests/plugin_exec/signer` | `-o:none -vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:2740` |
| build | `tests/plugin_exec/signer` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:5995` |
| build | `tests/plugin_steps/consumer` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:7377` |
| build | `tests/pluginregistry/consumer` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:3309` |
| build | `tests/prompt_park/consumer` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:3658` |
| build | `tests/prompt_route/consumer` | `-vet` | 1 | 5–30 s | `mise.toml:3912` |
| build | `tests/prompt_stress/reader` | `-define:RUNHOST_DRIVER=true -vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:3948` |
| build | `tests/prompt_stress/typed` | `-define:RUNHOST_DRIVER=true -vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:3949` |
| build | `tests/protocol_routes/consumer` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:1125` |
| build | `tests/protocol_routes/replay` | `—` | 1 | 5–30 s | `tests/protocol_routes/replay.py:124` |
| build | `tests/recovery/consumer` | `-vet` | 1 | 5–30 s | `odin/recovery/check.py:240` |
| build | `tests/rerun_blocker/replay` | `-vet -vet-packages:main` | 1 | 5–30 s | `tests/rerun_blocker/check.py:111` |
| build | `tests/rerun_evidence/consumer` | `-debug -o:{mode} -vet` | 1 | 5–30 s | `tests/rerun_evidence/native.py:141` |
| build | `tests/routine/consumer` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:3614` |
| build | `tests/service_manifest/consumer` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:1620` |
| build | `tests/session_directory/consumer` | `-o:$check_tool -vet` | 1 | 5–30 s | `mise.toml:4617` |
| build | `tests/session_events/replay` | `-o:$check_tool -vet` | 1 | 5–30 s | `mise.toml:558` |
| build | `tests/session_reports/consumer` | `-vet` | 1 | 5–30 s | `mise.toml:4858` |
| build | `tests/session_reports/reader` | `-vet` | 1 | 5–30 s | `mise.toml:4857` |
| build | `tests/sessiondiff_consumer` | `-o:{mode} -vet -vet-packages:main` | 1 | 5–30 s | `odin/sessiondiff/check.py:144` |
| build | `tests/single_node_execution/consumer` | `-o:none -vet` | 1 | 5–30 s | `mise.toml:3358` |
| build | `tests/specialist_catalog/consumer` | `-vet` | 1 | 5–30 s | `tests/specialist_catalog/check.py:444` |
| build | `tests/state_steps/consumer` | `-vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:7266` |
| build | `tests/storage_soko/s3` | `-vet -vet-packages:main` | 1 | 5–30 s | `tests/storage_soko/s3/check.sh:29` |
| build | `tests/task_attempts/replay` | `-vet` | 1 | 5–30 s | `tests/task_attempts/check.py:158` |
| build | `tests/task_command/replay` | `-o:{mode} -vet` | 1 | 5–30 s | `tests/task_command/check.py:288` |
| build | `tests/task_command/run_replay` | `-o:{mode} -vet` | 1 | 5–30 s | `tests/task_command/check.py:339` |
| build | `tests/task_reconcile/replay` | `-o:{mode} -vet` | 1 | 5–30 s | `tests/task_reconcile/check.py:152` |
| build | `tests/task_transfer/replay` | `-o:{mode} -vet` | 1 | 5–30 s | `tests/task_transfer/check.py:113` |
| build | `tests/topic_jobs/replay` | `-vet` | 1 | 5–30 s | `tests/topic_jobs/check.py:783` |
| build | `tests/topiccli/driver` | `-o:{mode} -vet` | 1 | 5–30 s | `tests/topic_policy/check.py:134` |
| build | `tests/turnprofile_consumer` | `-o:{mode} -vet` | 1 | 5–30 s | `tests/turnprofile_consumer/check.py:18` |
| build | `tests/usage_route/replay_runner` | `-o:{mode} -vet` | 1 | 5–30 s | `tests/usage_route/replay/check.py:168` |
| build | `tests/web_actions/consumer` | `-vet` | 1 | 5–30 s | `tests/web_actions/check.py:1295` |
| build | `tests/web_actions/oracle` | `-vet` | 1 | 5–30 s | `tests/web_actions/check.py:1454` |
| build | `tests/web_editor/consumer` | `-vet` | 1 | 5–30 s | `tests/web_editor/check.py:585` |
| build | `tests/web_editor/replay` | `-vet` | 1 | 5–30 s | `tests/web_editor/check.py:611` |
| build | `tests/worker_settings/consumer` | `-vet` | 1 | 5–30 s | `tests/worker_settings/check.py:124` |
| build | `tests/workflow_consolidation/consumer` | `-o:none -vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:5049` |
| build | `tests/workflow_copy/consumer` | `-vet` | 1 | 5–30 s | `odin/workflowcopy/check.py:343` |
| build | `tests/workflow_copy/consumer` | `-vet -vet-packages:main` | 1 | 5–30 s | `tests/known_faults_tools/check.py:127` |
| build | `tests/workhandover/processes/signer` | `-o:$check_tool -vet` | 1 | 5–30 s | `mise.toml:3137` |
| build | `tests/workhandover/processes/signer` | `-vet` | 1 | 5–30 s | `tests/known_faults_runtime/check.py:215` |
| build | `topic_tests` | `—` | 1 | 5–30 s | `tests/searchindex/check.py:460` |
| build | `tree` | `-o:none` | 1 | 5–30 s | `tests/workhandover/check.py:113` |
| build | `vendor/miko/codex/tests/fixture` | `-vet` | 1 | 5–30 s | `mise.toml:200` |
| build | `vendor/miko/tests/process` | `-vet` | 1 | 5–30 s | `mise.toml:183` |
| build | `vendor/miko/tests/stream` | `-vet` | 1 | 5–30 s | `mise.toml:185` |
| build | `whose` | `—` | 1 | 5–30 s | `tests/native_parity/builds.py:60` |
| build | `work` | `-vet` | 1 | 5–30 s | `odin/agentquota/tests/replay_controls.py:42` |
| build | `x` | `-debug -o:none` | 1 | 5–30 s | `scripts/verify_check_modes.py:734` |
| build | `x` | `-o:aggressive\nfi\n` | 1 | 5–30 s | `scripts/verify_check_modes.py:657` |
| build | `x` | `-o:speed\n` | 1 | 5–30 s | `scripts/verify_check_modes.py:655` |
| build | `y` | `-o:none` | 1 | 5–30 s | `scripts/verify_check_modes.py:734` |
| build | `{SOURCE}` | `—` | 1 | 5–30 s | `scripts/noko_artifact.py:819` |
| test | `$adapter` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES= -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:4315` |
| test | `$command` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES= -define:ODIN_TEST_THREADS=1 -vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:4444` |
| test | `$here/odin/runhost` | `-define:ODIN_TEST_NAMES=` | 1 | 5–30 s | `mise.toml:7500` |
| test | `$host` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES= -define:ODIN_TEST_THREADS=1 -vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:4374` |
| test | `$hostpkg` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_LOG_STATE_CHANGES=true -define:ODIN_TEST_NAMES= -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:3940` |
| test | `$hostpkg` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES= -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:3867` |
| test | `$package` | `-define:LOCALCONFIG_FAULTS=true -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES= -define:ODIN_TEST_THREADS=1 -vet -vet-packages:main` | 1 | 5–30 s | `mise.toml:4282` |
| test | `$package` | `-define:LOCALCONFIG_FAULTS=true -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:1031` |
| test | `$package` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES=runhost.session_snapshot_reads_confirmed_roots_and_separates_absence -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:4532` |
| test | `$package` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES=runhost.session_status_projects_only_id_revision_and_cause -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:447` |
| test | `$package` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES=runhost.session_view_codes_follow_the_detecting_reason -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:1806` |
| test | `$package/local` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -define:PLUGINREGISTRY_FAULTS=true -vet` | 1 | 5–30 s | `mise.toml:3308` |
| test | `$pkg` | `—` | 1 | 5–30 s | `tests/catalog_admission/counted.sh:24` |
| test | `$pkg` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES= -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:4132` |
| test | `$pkg` | `-define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `scripts/check-noko.sh:101` |
| test | `$providers/store` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -define:PROVIDERS_FAULTS=true -vet` | 1 | 5–30 s | `mise.toml:4440` |
| test | `$root/odin/$package` | `—` | 1 | 5–30 s | `mise.toml:6501` |
| test | `$root/odin/$package` | `-define:MODELCONFIG_FAULTS=true -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:6341` |
| test | `$root/odin/appscreens/topics` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:6915` |
| test | `$root/odin/connectors/s3` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:2670` |
| test | `$root/odin/connectors/web` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -o:none -vet` | 1 | 5–30 s | `mise.toml:2419` |
| test | `$root/odin/modelconfig/store` | `-debug -define:MODELCONFIG_FAULTS=true -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -sanitize:thread -vet` | 1 | 5–30 s | `mise.toml:6349` |
| test | `$root/odin/runhost` | `-define:ODIN_TEST_NAMES=runhost.profile_model_of_256_bytes_round_trips` | 1 | 5–30 s | `mise.toml:6505` |
| test | `$root/tests/connector_base/canceller` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:2252` |
| test | `$root/tests/operation_check/row_probe` | `—` | 1 | 5–30 s | `mise.toml:6890` |
| test | `$runhost_package` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES= -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:4661` |
| test | `$runstore` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:3230` |
| test | `$runstore_package` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES= -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:4655` |
| test | `$runstore_package` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES=runstore.logged_evidence_has_distinct_exact_versions -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:4847` |
| test | `$store_package` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES= -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:1366` |
| test | `$store_package` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `tests/cli_verification/launch_profiles.sh:20` |
| test | `$tests/unit` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet -vet-packages:workflow_manifest_unit` | 1 | 5–30 s | `tests/workflow_manifest/gate.sh:29` |
| test | `:` | `—` | 1 | 5–30 s | `tests/native_raven/dependency.py:74` |
| test | `BOARD` | `-define:WORKBOARD_MUTANT={MUTANT} -o:none -vet` | 1 | 5–30 s | `tests/board_operations/check.py:112` |
| test | `CLI` | `-o:{mode} -vet` | 1 | 5–30 s | `tests/memory_defaults/check.py:96` |
| test | `HERE` | `—` | 1 | 5–30 s | `tests/apple_effects/check.py:663` |
| test | `HOST` | `-define:HOST_FAULTS=true -o:none` | 1 | 5–30 s | `tests/connectorhost/check.py:185` |
| test | `HOST` | `-define:HOST_MUTANT={mutant} -o:none -vet` | 1 | 5–30 s | `tests/connectorhost/check.py:187` |
| test | `HOST` | `-o:{mode} -vet` | 1 | 5–30 s | `tests/workflow_library/check.py:206` |
| test | `LOCAL` | `-vet -vet-packages:anydoc` | 1 | 5–30 s | `tests/anydoc/check.py:802` |
| test | `NATIVE[package` | `-define:WORKBOARD_MUTANT={mutant} -o:none -vet` | 1 | 5–30 s | `tests/boardlinks/check.py:136` |
| test | `PACKAGE` | `-o:{mode} -vet` | 1 | 5–30 s | `odin/agentquota/check.py:67` |
| test | `PACKAGE_DIR`` | `—` | 1 | 5–30 s | `tests/catalog_admission/test_count.py:5` |
| test | `PKG` | `-define:KNOWLEDGECLI_MUTANT={mutant} -o:none -vet` | 1 | 5–30 s | `tests/knowledgecli/check.py:141` |
| test | `PKG` | `-define:KNOWLEDGE_MUTANT={mutant} -o:none -vet` | 1 | 5–30 s | `tests/knowledge/check.py:168` |
| test | `PKG` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -vet` | 1 | 5–30 s | `tests/turn_proposals/model.py:21` |
| test | `PKG` | `-define:QUOTACLI_MUTANT={mutant} -o:none -vet` | 1 | 5–30 s | `tests/quotacli/check.py:144` |
| test | `PKG` | `-define:RETRIEVAL_MUTANT={mutant} -o:none -vet` | 1 | 5–30 s | `tests/retrieval/check.py:206` |
| test | `PKG` | `-define:SEARCHCLI_MUTANT={mutant} -o:none -vet` | 1 | 5–30 s | `tests/searchcli/check.py:130` |
| test | `PKG` | `-define:TOPICCLI_MUTANT={mutant} -o:none -vet` | 1 | 5–30 s | `tests/topiccli/check.py:150` |
| test | `PKG` | `-define:TOPICS_MUTANT={mutant} -o:none -vet` | 1 | 5–30 s | `tests/topics/check.py:109` |
| test | `PKG` | `-define:{define}={mutant} -o:none` | 1 | 5–30 s | `tests/memory_retention/check.py:175` |
| test | `PKG` | `-o:none -vet` | 1 | 5–30 s | `odin/runhost/check.py:679` |
| test | `PKG` | `-o:{mode}` | 1 | 5–30 s | `tests/gmail/check.py:763` |
| test | `PKG` | `-vet` | 1 | 5–30 s | `tests/anydoc/check.py:893` |
| test | `PKG` | `-vet -vet-atomic-access -vet-nil-deref -vet-uninitialized` | 1 | 5–30 s | `tests/knowledgecli/check.py:235` |
| test | `PKGS[` | `-o:none -vet` | 1 | 5–30 s | `tests/workoperator/check.py:126` |
| test | `POLICY` | `-define:SEARCHINDEX_MUTANT={mutant} -o:none` | 1 | 5–30 s | `tests/searchindex/check.py:348` |
| test | `PURE` | `-define:CACHE_MUTANT={mutant}` | 1 | 5–30 s | `tests/cache_maintenance/check.py:148` |
| test | `ROOT` | `-debug -sanitize:{flag}` | 1 | 5–30 s | `tests/web_fetch/collection_verify.py:103` |
| test | `ROOT` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -o:none` | 1 | 5–30 s | `tests/git_finalize/check.py:130` |
| test | `ROOT` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -o:none -vet` | 1 | 5–30 s | `tests/quotacli/check.py:147` |
| test | `ROOT` | `-define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `tests/httpgrant/host_check.py:219` |
| test | `ROOT` | `-o:none -vet` | 1 | 5–30 s | `tests/workoperator/check.py:130` |
| test | `ROOT` | `-o:{mode}` | 1 | 5–30 s | `tests/board_operations/check.py:110` |
| test | `ROOT` | `-vet -vet-packages:main` | 1 | 5–30 s | `odin/gcsweep/check.py:102` |
| test | `ROOT` | `-vet -vet-packages:{package}` | 1 | 5–30 s | `tests/graphql_public_sessions/check.py:167` |
| test | `TESTS` | `-o:{mode} -vet` | 1 | 5–30 s | `tests/memory_versions/check.py:91` |
| test | `TOPIC_TESTS` | `—` | 1 | 5–30 s | `tests/memory_versions/check.py:171` |
| test | `copy` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -vet` | 1 | 5–30 s | `tests/retrieval/check.py:70` |
| test | `directory` | `-define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `tests/web_settings/check.py:123` |
| test | `f` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -o:{mode} -vet` | 1 | 5–30 s | `tests/review_skip/check.py:131` |
| test | `f` | `-define:ODIN_TEST_NAMES={name}` | 1 | 5–30 s | `tests/instance_agents/mutations.py:68` |
| test | `f` | `-define:ODIN_TEST_THREADS=1` | 1 | 5–30 s | `tests/custom_models/mutations.py:24` |
| test | `f` | `-o:{mode} -vet` | 1 | 5–30 s | `odin/consoleview/check.py:132` |
| test | `f` | `-vet` | 1 | 5–30 s | `tests/test_completion/check.py:391` |
| test | `formal` | `-vet` | 1 | 5–30 s | `tests/native_raven/dependency.py:68` |
| test | `host` | `-vet` | 1 | 5–30 s | `odin/placement/replay/lease.py:85` |
| test | `in` | `—` | 1 | 5–30 s | `tests/app_shell/harness_test.py:685` |
| test | `odin/$package` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_LOG_STATE_CHANGES=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:6404` |
| test | `odin/$package` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:2538` |
| test | `odin/$package` | `-define:ODIN_TEST_NAMES= -vet-packages` | 1 | 5–30 s | `mise.toml:7220` |
| test | `odin/$suite` | `-define:NOKO_ACP_ROOT= -define:NOKO_ADAPTER_FIXTURE= -define:NOKO_CURSOR_ROOT= -define:NOKO_ENTRY_TRACES= -define:NOKO_PI_ROOT= -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:212` |
| test | `odin/$suite` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -vet` | 1 | 5–30 s | `mise.toml:754` |
| test | `odin/${unit%:*}` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:6205` |
| test | `odin/adapter` | `-define:ODIN_TEST_NAMES=adapter.test_access_permission_pairs` | 1 | 5–30 s | `mise.toml:6786` |
| test | `odin/agentquota` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:688` |
| test | `odin/agentusage` | `-vet` | 1 | 5–30 s | `odin/agentusage/check.py:357` |
| test | `odin/callstep` | `—` | 1 | 5–30 s | `odin/callstep/check.py:194` |
| test | `odin/callstep/decide` | `—` | 1 | 5–30 s | `odin/callstep/check.py:190` |
| test | `odin/catalog` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES=catalog.typed_question_definition_is_refused_before_storage -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `tests/cli_verification/plan_questions.sh:11` |
| test | `odin/catalog/consumer` | `—` | 1 | 5–30 s | `odin/catalog/check_consumer.py:21` |
| test | `odin/cmd/noko` | `—` | 1 | 30–120 s | `odin/workflowcopy/check.py:276` |
| test | `odin/cmd/noko` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES= -define:ODIN_TEST_THREADS=1 -define:SERVICEKEY_TEST_ROOT= -vet -vet-packages:main` | 1 | 30–120 s | `mise.toml:1847` |
| test | `odin/cmd/noko` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES= -define:ODIN_TEST_THREADS=1 -define:WORKBOARD_READ_BARRIER=true -vet -vet-packages:main` | 1 | 30–120 s | `mise.toml:1744` |
| test | `odin/cmd/noko` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES= -define:ODIN_TEST_THREADS=1 -vet` | 1 | 30–120 s | `mise.toml:6409` |
| test | `odin/cmd/noko` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES=main.config_profiles_parse_accepts_only_the_exact_form -define:ODIN_TEST_THREADS=1 -vet -vet-packages:main` | 1 | 30–120 s | `mise.toml:4318` |
| test | `odin/cmd/noko` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES=main.plugin_exec_words_route_only_acquisition_verbs -define:ODIN_TEST_THREADS=1 -vet -vet-packages:main` | 1 | 30–120 s | `mise.toml:6001` |
| test | `odin/cmd/noko` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES=main.workflow_copy_cleanup_failures_are_diagnosed_once -define:ODIN_TEST_THREADS=1 -vet -vet-packages:main` | 1 | 30–120 s | `mise.toml:2119` |
| test | `odin/cmd/noko` | `-vet -vet-packages:main` | 1 | 30–120 s | `tests/graphql_document/check.py:186` |
| test | `odin/cmd/noko-release` | `-define:RELEASE_FIXTURES=` | 1 | 30–120 s | `mise.toml:7124` |
| test | `odin/cmd/noko-storage` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet -vet-packages:main` | 1 | 30–120 s | `mise.toml:3452` |
| test | `odin/configgraph` | `-o:{mode} -vet` | 1 | 5–30 s | `odin/configgraph/check.py:122` |
| test | `odin/diffgraph` | `-o:{mode} -vet` | 1 | 5–30 s | `odin/diffgraph/check.py:80` |
| test | `odin/directrun` | `—` | 1 | 5–30 s | `tests/direct_run/check.py:177` |
| test | `odin/eventhistory` | `-debug` | 1 | 5–30 s | `odin/eventhistory/check.py:141` |
| test | `odin/eventhistory` | `-o:{mode} -vet` | 1 | 5–30 s | `odin/eventhistory/check.py:131` |
| test | `odin/eventhistory/policy` | `-o:{mode} -vet` | 1 | 5–30 s | `odin/eventhistory/check.py:126` |
| test | `odin/eventquery` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:478` |
| test | `odin/eventsserve` | `-define:ODIN_TEST_THREADS=1` | 1 | 5–30 s | `tests/events_agents/check.py:700` |
| test | `odin/eventstore` | `-define:EVENTSTORE_FAULTS=true -o:{mode} -vet` | 1 | 5–30 s | `odin/eventstore/check.py:161` |
| test | `odin/eventstore` | `-define:EVENTSTORE_TEST_ROOT= -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:3524` |
| test | `odin/eventstore` | `-define:ODIN_TEST_THREADS=1 -o:{mode} -vet` | 1 | 5–30 s | `odin/occurrence/check.py:162` |
| test | `odin/eventstore/policy` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:3520` |
| test | `odin/eventstore/policy` | `-o:{mode} -vet` | 1 | 5–30 s | `odin/eventstore/check.py:147` |
| test | `odin/flowapi` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -vet` | 1 | 5–30 s | `mise.toml:644` |
| test | `odin/flowcore` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_JSON_REPORT= -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `tests/cli_verification/run_wait.sh:32` |
| test | `odin/flowcore` | `-define:ODIN_TEST_JSON_REPORT={{work}}/window-{m}.json -define:ODIN_TEST_NAMES={NAMES} -o:{m} -vet` | 1 | 5–30 s | `tests/window_verification/check.py:78` |
| test | `odin/flowcore` | `-o:none -vet` | 1 | 5–30 s | `tests/window_verification/check.py:137` |
| test | `odin/flowcore` | `-o:{m} -vet` | 1 | 5–30 s | `tests/window_verification/check.py:79` |
| test | `odin/flowgraph` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -o:none -vet` | 1 | 5–30 s | `mise.toml:386` |
| test | `odin/flowplan` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:664` |
| test | `odin/flowplan` | `-o:none -vet` | 1 | 5–30 s | `tests/window_verification/check.py:139` |
| test | `odin/flowplan/local` | `-o:speed -vet` | 1 | 5–30 s | `tests/window_verification/check.py:99` |
| test | `odin/flowplan/local` | `-o:{m} -vet` | 1 | 5–30 s | `tests/window_verification/check.py:60` |
| test | `odin/flowrun` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `tests/cli_verification/run_wait.sh:75` |
| test | `odin/flowrun` | `-o:none -vet` | 1 | 5–30 s | `tests/window_verification/check.py:138` |
| test | `odin/flowrun` | `-o:{m} -vet` | 1 | 5–30 s | `tests/window_verification/check.py:80` |
| test | `odin/graphdoc` | `-vet` | 1 | 5–30 s | `tests/graphql_document/check.py:182` |
| test | `odin/guides` | `-vet` | 1 | 5–30 s | `tests/help_guides/check.py:298` |
| test | `odin/httpturns` | `-define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:1406` |
| test | `odin/instancepatch` | `—` | 1 | 5–30 s | `mise.toml:7213` |
| test | `odin/knowledge/store` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:1081` |
| test | `odin/launchgate` | `-o:{mode} -vet` | 1 | 5–30 s | `odin/launchgate/check.py:89` |
| test | `odin/loopbaseline` | `—` | 1 | 5–30 s | `tests/loop_baseline/check.py:107` |
| test | `odin/loopbaseline/store` | `-define:LB_ROOT={root}` | 1 | 5–30 s | `tests/loop_baseline/check.py:111` |
| test | `odin/loopops` | `-vet` | 1 | 5–30 s | `tests/loop_ops/check.py:107` |
| test | `odin/loopviews` | `-o:{mode} -vet` | 1 | 5–30 s | `odin/loopviews/check.py:145` |
| test | `odin/managerpolicy` | `-o:{mode} -vet` | 1 | 5–30 s | `odin/managerpolicy/check.py:92` |
| test | `odin/modelcatalog` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:4483` |
| test | `odin/modelquery` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:1519` |
| test | `odin/nodecatalog` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:2189` |
| test | `odin/nodecatalog/local` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:2190` |
| test | `odin/noderun` | `—` | 1 | 5–30 s | `mise.toml:3383` |
| test | `odin/noderun/host` | `—` | 1 | 5–30 s | `mise.toml:3385` |
| test | `odin/occurrence` | `-define:ODIN_TEST_THREADS=1 -o:{mode} -vet` | 1 | 5–30 s | `odin/occurrence/check.py:157` |
| test | `odin/packaging` | `—` | 1 | 5–30 s | `mise.toml:7123` |
| test | `odin/pdfinspect` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:3068` |
| test | `odin/pdfwrite` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:3099` |
| test | `odin/planhost` | `-o:none -vet` | 1 | 5–30 s | `tests/window_verification/check.py:141` |
| test | `odin/planhost/cli` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:1553` |
| test | `odin/planhost/cli` | `-o:none -vet` | 1 | 5–30 s | `tests/window_verification/check.py:142` |
| test | `odin/pluginexec` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:5999` |
| test | `odin/pluginexec/local` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:6000` |
| test | `odin/pluginrun` | `-sanitize:thread` | 1 | 5–30 s | `mise.toml:7381` |
| test | `odin/providers` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:4436` |
| test | `odin/records` | `—` | 1 | 5–30 s | `mise.toml:5190` |
| test | `odin/records` | `-define:ODIN_TEST_THREADS=1 -define:RECORDS_MUTANT= -o:none -vet` | 1 | 5–30 s | `mise.toml:5202` |
| test | `odin/records/$package` | `—` | 1 | 5–30 s | `mise.toml:5214` |
| test | `odin/records`.` | `—` | 1 | 5–30 s | `tests/records/check.py:5` |
| test | `odin/rerunevidence` | `-debug -o:{mode} -vet` | 1 | 5–30 s | `odin/rerunevidence/check.py:81` |
| test | `odin/rerunevidence` | `-vet` | 1 | 5–30 s | `tests/rerun_blocker/check.py:87` |
| test | `odin/reviewpersist` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:1552` |
| test | `odin/rootresult` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:988` |
| test | `odin/routine` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:3605` |
| test | `odin/routine/store` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:3608` |
| test | `odin/runhost` | `—` | 1 | 5–30 s | `tests/node_policy/barriers.py:233` |
| test | `odin/runhost` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES=runhost.cut_op_names_cover_every_operation -define:ODIN_TEST_THREADS=1 -define:RUNHOST_DRIVER=true -vet` | 1 | 5–30 s | `mise.toml:4186` |
| test | `odin/runstate` | `-o:none -vet` | 1 | 5–30 s | `tests/window_verification/check.py:121` |
| test | `odin/runstate` | `-o:{m} -vet` | 1 | 5–30 s | `tests/window_verification/check.py:59` |
| test | `odin/runstore` | `—` | 1 | 5–30 s | `tests/loop_baseline/check.py:115` |
| test | `odin/runtimesession` | `-o:{mode} -vet` | 1 | 5–30 s | `odin/runtimesession/check.py:87` |
| test | `odin/schedulefire` | `-define:ODIN_TEST_THREADS=1` | 1 | 5–30 s | `tests/schedules/check.py:667` |
| test | `odin/servicekeys` | `—` | 1 | 5–30 s | `odin/servicekeys/check.py:155` |
| test | `odin/servicekeys/local` | `—` | 1 | 5–30 s | `odin/servicekeys/check.py:159` |
| test | `odin/servingadmission` | `-o:{mode} -vet` | 1 | 5–30 s | `odin/servingadmission/check.py:137` |
| test | `odin/sessiondiff` | `-o:{mode} -vet` | 1 | 5–30 s | `odin/sessiondiff/check.py:79` |
| test | `odin/sessionmutations` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:5457` |
| test | `odin/sessionreport` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:4842` |
| test | `odin/sessionsnapshot` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:4527` |
| test | `odin/sessionview` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:1800` |
| test | `odin/sqlitefile` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:3611` |
| test | `odin/storage` | `-define:ODIN_TEST_THREADS=1 -o:{mode} -vet` | 1 | 5–30 s | `tests/storage_soko/proofs/check.py:981` |
| test | `odin/storage` | `-vet` | 1 | 5–30 s | `tests/storage_soko/proofs/check.py:194` |
| test | `odin/storagecli` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet -vet-packages:storagecli` | 1 | 5–30 s | `mise.toml:3443` |
| test | `odin/storagecli` | `-vet` | 1 | 5–30 s | `tests/storage_soko/proofs/check.py:196` |
| test | `odin/taskcommand` | `-o:{mode} -vet` | 1 | 5–30 s | `tests/task_command/check.py:234` |
| test | `odin/taskhandover` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:4936` |
| test | `odin/taskreconcile/local` | `-vet -vet-packages:reconcilestore` | 1 | 5–30 s | `tests/task_command/check.py:241` |
| test | `odin/testfd` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet -vet-packages:testfd` | 1 | 5–30 s | `mise.toml:3456` |
| test | `odin/topics` | `-define:TOPICS_MUTANT={MUTANT} -o:none -vet` | 1 | 5–30 s | `tests/topic_policy/check.py:94` |
| test | `odin/turnprofile` | `-define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:3976` |
| test | `odin/typedrun` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:1997` |
| test | `odin/workcli` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES= -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:3125` |
| test | `odin/workcli` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES=workcli.read_detail_and_lanes_refuse_without_calling_the_consumer -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:1739` |
| test | `odin/workcli` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES=workcli.read_list_refuses_without_calling_the_consumer -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:520` |
| test | `odin/workcontrol` | `-o:{mode} -vet` | 1 | 5–30 s | `odin/workcontrol/check.py:126` |
| test | `odin/workdetail` | `-o:{mode} -vet` | 1 | 5–30 s | `odin/workdetail/check.py:111` |
| test | `odin/workflowcopy` | `-o:{mode} -vet` | 1 | 5–30 s | `odin/workflowcopy/check.py:186` |
| test | `odin/workflowdescription` | `-define:ODIN_TEST_NAMES=workflowdescription.descriptions_show_the_effective_access_level` | 1 | 5–30 s | `mise.toml:6787` |
| test | `odin/workgraph` | `-o:{mode} -vet` | 1 | 5–30 s | `odin/workgraph/check.py:102` |
| test | `odin/{p}` | `-o:{m} -vet` | 1 | 5–30 s | `tests/window_verification/check.py:82` |
| test | `package` | `-debug` | 1 | 5–30 s | `tests/delegate_agents/check.py:995` |
| test | `package` | `-debug -vet` | 1 | 5–30 s | `odin/flowrun/check.py:446` |
| test | `package` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -o:{mode}` | 1 | 5–30 s | `tests/container_ops/check.py:96` |
| test | `package` | `-define:ODIN_TEST_NAMES={REPLAY_TEST} -vet` | 1 | 5–30 s | `tests/httpgrant/model_check.py:242` |
| test | `path` | `-define:ODIN_TEST_THREADS=1 -vet -vet-packages:{vet}` | 1 | 5–30 s | `tests/instance_graphql_legacy/check.py:112` |
| test | `path` | `-o:{mode}` | 1 | 5–30 s | `tests/boardlinks/check.py:130` |
| test | `path` | `-o:{mode} -vet` | 1 | 5–30 s | `tests/workoperator/check.py:122` |
| test | `path` | `-vet` | 1 | 5–30 s | `scripts/migration/verify.py:43` |
| test | `pkg` | `—` | 1 | 5–30 s | `tests/searchindex/check.py:505` |
| test | `pkg` | `-o:none` | 1 | 5–30 s | `tests/searchindex/check.py:355` |
| test | `pkg` | `-o:none -vet` | 1 | 5–30 s | `tests/searchcli/check.py:135` |
| test | `pkg` | `-o:{mode}` | 1 | 5–30 s | `tests/searchindex/check.py:343` |
| test | `run>` | `—` | 1 | 5–30 s | `tests/plugin_catalog/check.py:5` |
| test | `str((ROOT` | `-o:{mode} -vet` | 1 | 5–30 s | `tests/durable_window/unit_check.py:104` |
| test | `str(PKG` | `-vet` | 1 | 5–30 s | `odin/recovery/check.py:233` |
| test | `str(ROOT` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` | 1 | 5–30 s | `tests/public_workflow/unit.py:30` |
| test | `str(ROOT` | `-vet` | 1 | 5–30 s | `tests/app_shell/harness.py:318` |
| test | `str(check.ROOT` | `-define:WEB_MUTANT=script_kept -vet` | 1 | 5–30 s | `tests/web_fetch/mutants.py:59` |
| test | `str(copy_root` | `-vet` | 1 | 5–30 s | `odin/agentusage/check.py:497` |
| test | `str(package` | `-debug` | 1 | 5–30 s | `tests/rerun_evidence/processes.py:996` |
| test | `str(package` | `-o:{mode} -vet` | 1 | 5–30 s | `tests/partial_budget/check.py:130` |
| test | `str(package` | `-vet -vet-nil-deref` | 1 | 5–30 s | `tests/catalog_lifecycle/check.py:577` |
| test | `str(target` | `-o:{mode} -vet` | 1 | 5–30 s | `odin/runprogress/check.py:98` |
| test | `str(tree` | `—` | 1 | 5–30 s | `tests/specialist_serve/mutations.py:70` |
| test | `str(tree` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -o:{mode} -vet` | 1 | 5–30 s | `tests/task_handover_packets/evidence_check.py:31` |
| test | `target` | `-o:{mode} -vet` | 1 | 5–30 s | `tests/window_verification/plan.py:66` |
| test | `tasks[` | `—` | 1 | 5–30 s | `tests/parallel/check.py:788` |
| test | `tests/loop_cli/unit` | `-o:{mode} -vet` | 1 | 5–30 s | `tests/loop_cli/check.py:100` |
| test | `tests/root_result/native` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:995` |
| test | `tests/session_activity/pure` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:4649` |
| test | `tests/single_node_execution/native` | `—` | 1 | 5–30 s | `mise.toml:3387` |
| test | `tests/usage_route/replay` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:902` |
| test | `tests/worker_settings` | `-define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `tests/worker_settings/check.py:119` |
| test | `tests/workflow_usage/native` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:932` |
| test | `tree` | `-o:{mode} -vet` | 1 | 5–30 s | `tests/agent_usage_settlement/check.py:110` |
| test | `vendor/miko/codex` | `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -vet` | 1 | 5–30 s | `mise.toml:210` |
| test | `{root}/odin/` | `—` | 1 | 5–30 s | `tests/window_verification/check.py:160` |
| test | `{root}/tests/connector_base/canceller` | `—` | 1 | 5–30 s | `tests/test_completion/check.py:395` |
| test | `{{root}}/odin/runhost` | `-define:ODIN_TEST_JSON_REPORT={{work}}/runhost-none.json -o:none -vet` | 1 | 5–30 s | `tests/window_verification/check.py:124` |
| test | `{{root}}/odin/runhost` | `-define:ODIN_TEST_JSON_REPORT={{work}}/runhost-{m}.json -o:{m} -vet` | 1 | 5–30 s | `tests/window_verification/check.py:62` |
| test | `{{root}}/odin/runstore` | `-o:none -vet` | 1 | 5–30 s | `tests/window_verification/check.py:123` |
| test | `{{root}}/odin/runstore` | `-o:{m} -vet` | 1 | 5–30 s | `tests/window_verification/check.py:61` |

## Local work retained

| Component | Reason |
| --- | --- |
| Individual evidence in `scripts/migration/formal.py` | Build inputs replace the executable digest for a matching receipt. Individual commands still need the timeout and single retry, transitive sources, log integrity and trace restoration. |
| `scripts/migration/run_checks.py` slots and heavy lock | The budget counts all Noko verification and shared builds. |
| Bootstrap receipt and verifier worker stamp | Raven cannot cache its own bootstrap. The stamp rejects a foreign worker before publication. |
| Compatibility links and verifier copy | Noko readers still use these paths and `NOKO_RAVEN_DIR` can select a development build. |
| `scripts/noko_artifact.py` | Product builds use `-vet-packages`. |
| `local_quint.py` | Retains Apalache for five fixture files. |
| `scripts/noko_simulation.py` | Retains simulation-to-replay handoff pending adoption of `--after-simulate`. |
| `tests/build_paths.py` and `tests/native_raven/dependency.py` | Exercise pinned behavior and fault controls through Noko's integration. |
| `tests/parallel/pool.py`, `tests/cli_verification/matrix.py` and `tests/window_verification` | Plan and share test programs specific to Noko. |
| SQLite and TLS preparation | Builds C archives. |
| Formal preview setting | Expires when the committed gitlink advances. |

The operator runs the complete suite once after integration. This inventory,
the compatibility readers and all dispatch conversions remain open work.
