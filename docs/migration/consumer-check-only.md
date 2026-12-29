# Compiler-only consumer probes

Base `83eb982c794c1fcac1875e7452a157b1017d1d15`. The defect is in command selection in the test harness. The 31 sites below request binaries for 33 checks of external package access. None of those checks reads, links against, inspects or runs the result. No product visibility failure was found. No change to Odin sources, imports, test inputs, proofs, compiler configuration, scanner rules or dependencies is needed.

## Invariant and edit

A public companion must type-check from its existing importing package. A private access must fail for the specific declaration under the same import alias, with all existing diagnostic checks intact. These properties are established during semantic analysis. A successful check says nothing about linking or runtime behavior. For example, the assertion in `tests/terminal_control/probe_ok/main.odin` was never executed by the old build. Keep the separate runtime coverage.

At each listed site change only the Odin verb to `check` and remove the output argument and the optimization argument (literal `-o:none`, expanded `*check_modes.plain()` or shell `$check_plain`). Keep the same package expression, working directory, build tags, vetting, error limit, wrappers, labels, status handling, logging and predicates. Do not add `-no-entry-point` or `-file`. Keep both shell conditionals, combined redirection, failure on success and every grep. Both launch-profile loops generate two packages each. Use `run(["odin", "check", package])` inside each loop, retaining the scratch tree and source generation. Remove only the now-unused check_modes imports and their dedicated scripts path additions there. Leave `sources.build` and all mode selection for real builds alone.

## File list and focused observations

The audit covered the 252 assigned scripts, including argument lists assembled in stages, shell calls, generated packages, helper functions, and binaries passed into child scripts. These are the only 28 scripts to edit. Lines refer to the base. Each row gives a direct reproduction with `mise exec -- odin check PACKAGE` followed by `-vet` where marked and `-max-error-count:N` for a numeric limit. Use the script's directory plus the package column, except that graphdoc uses `tests/graphdoc_probe_private` and the two generated pairs use their own `sources.scratch_tree(..., [])` roots.

Each private row exited 1 with exactly the listed names reported as “is not exported by” the indicated alias. Public rows exited 0 without diagnostics. These observations are independent evidence for keeping the existing expectations. Do not replace the gate predicates with this table.

| Script and line | Package | Vet | Limit | Observed exit 0 or private diagnostics at exit 1 |
|---|---|---|---|---|
| `tests/agenthook/gate.py:98` | `probe_private` | yes | 40 | `agenthook` (`scan_payload`, `context_complete`)<br>`hookcli` (`append_with`, `open_root`, `open_input`, `run`) |
| `tests/containerregistry/check.py:75` | `probe_private` | yes | 20 | `containerregistry_store` (`publish`, `lock_registry`, `open_root`, `parse_document`, `render_document`) |
| `tests/definition_edits/check.py:67` | `probe_private` | no | 20 | `catalog` (`publish_prepared`, `commit_publication`, `load_branch`, `plan_definition`, `record_definition`) |
| `tests/definition_retention/check.py:53` | `probe_private` | no | 20 | `catalog` (`plan_retention`, `publish_retention`, `apply_recorded_retention`, `fence_retention`, `check_fence`) |
| `tests/graphql_document/check.py:127` | `graphdoc_probe_private` | yes | 20 | `graphdoc` (`encode_envelope`, `request_check`, `schema_sdl`)<br>`flowapi` (`create_service`, `read_bounded`, `authorize_root`) |
| `tests/instruction/gate.py:93` | `probe_private` | yes | 40 | `sendcli` (`select_grant`, `verify`, `consume`, `run_literal`)<br>`inbox` (`exec`, `schema`) |
| `tests/launch_profiles/authority_replay_check.py:127` | `probe_public` | no | default | 0, public |
| `tests/launch_profiles/authority_replay_check.py:127` | `probe_private` | no | default | `runhost` (`profile_manifest_inspect`) |
| `tests/launch_profiles/history_replay_check.py:72` | `probe_public` | no | default | 0, public |
| `tests/launch_profiles/history_replay_check.py:72` | `probe_private` | no | default | `runhost` (`history_open`, `history_decide`, `execute_with`) |
| `tests/local_package_contracts/gate.sh:67` | `probe_private` | yes | 20 | `pkgcli` (`parse_command`, `parse_json`, `decode_manifest`, `validate_package`, `capture_scope`, `run_init`) |
| `tests/loop_baseline/check.py:88` | `probe_private` | yes | 20 | `loopbaselinestore` (`connect`, `build_file`, `row_digest`, `encode_payload`)<br>`loopbaselinecli` (`execute`, `commit_change`) |
| `tests/loop_cli/check.py:108` | `private_probe` | no | default | `lc` (`render`) |
| `tests/loop_ops/check.py:95` | `private_probe` | no | default | `lo` (`parse_json`) |
| `tests/monitor_usage/check.py:114` | `probe_private` | yes | 20 | `rh` (`mon_usage_pair`, `mon_usage_capture`, `progress_publish_pair`, `Monitor_Claim`) |
| `tests/rerun_blocker/check.py:54` | `probe_private` | yes | 20 | `runhost` (`blocked_line`, `BLOCKED_LINE_BYTES`, `select_disclose`, `select_blocker_admitted`, `rerun_grant_matches`, `rerun_blocked_report`) |
| `tests/research/gate.py:197` | `probe_private` | yes | default | `store` (`open_conn`)<br>`researchcli` (`gather`) |
| `tests/specialist_catalog/check.py:448` | `probe_private` | yes | 20 | `sc` (`open_bound`, `read_leaf`, `same_roots`, `open_owner`) |
| `tests/task_transfer/check.py:132` | `probe_ok` | yes | default | 0, public |
| `tests/task_transfer/check.py:133` | `probe_private` | no | 20 | `runhost` (`task_claim_once`, `task_bound_open`, `task_replay`, `task_advance`, `task_load_successor`) |
| `tests/terminal_control/check.py:172` | `probe_ok` | yes | default | 0, public |
| `tests/terminal_control/check.py:173` | `probe_private` | no | 30 | `tc` (`fail`, `latch`, `issue`, `disarm`)<br>`tui` (`worker_main`, `run_control`) |
| `tests/terminal_input/check.py:145` | `probe_ok` | yes | default | 0, public |
| `tests/terminal_input/check.py:146` | `probe_private` | yes | 20 | `input` (`paste_byte`, `marker_byte`, `append_text`, `clusters_ok`) |
| `tests/topicdelegation/gate.py:111` | `probe_private` | yes | 40 | `workboard` (`new_lease`, `name_busy`, `scope_check`, `scope_commit`, `graph_check`, `repeated`, `apply_signed`) |
| `tests/web_actions/check.py:1271` | `probe_private` | yes | 20 | `webactions` (`take`, `read_string`, `accept`)<br>`webhost` (`select_write`, `dispatch_write`, `publication_live`) |
| `tests/web_auth_device/gate.py:90` | `probe_private` | yes | 20 | `wd` (`observe`)<br>`wdl` (`begin`, `new_token`)<br>`webhost` (`device_open`) |
| `tests/web_editor/check.py:556` | `probe_private` | yes | 20 | `we` (`digest`, `splice`, `token_used`)<br>`webhost` (`editor_open`, `editor_cancel`, `publish_copy`) |
| `tests/web_reads/check.py:97` | `probe_private` | yes | 20 | `wr` (`put`, `decimal`)<br>`webhost` (`console_load`, `observe_instance`, `load_source`) |
| `tests/worker_settings/check.py:100` | `probe_private` | yes | 20 | `webworkers` (`apply`, `spawn_all`, `worker_main`, `Pool_State`, `Worker`) |
| `tests/workflow_consolidation/gate.py:92` | `probe_private` | yes | 20 | `catalog` (`upgrade_activation`, `insert_activation`, `carry_activation`, `load_facts`, `consolidation_fingerprint`, `admit_replacement`)<br>`flowapi` (`consolidate_authorize`, `consolidate_resolve`) |
| `tests/workflow_description/check.py:78` | `probe_private` | no | 20 | `wd` (`parse_document`, `apply_patch`, `collect_payloads`) |
| `tests/workflow_manifest/gate.sh:36` | `probe_private` | yes | 20 | `pkgcli` (`parse_workflow_args`, `workflow_decode`, `unsupported_key`, `semantic_problem`, `read_manifest_file`, `lacks_algorithm`) |

Keep the history loop's exact sorted refusal list and the authority loop's symbol check. The generated public references are `runhost.process_main` and `runhost.model_inspect` respectively. Preserve the web actions and editor validators and their negative controls, including file, lines 9–14, multiplicity, permitted aliases and rejection of unrelated errors. The reads probe actually reports `wr` for the first two names, already allowed by its predicate.

## Builds that must remain

* `tests/provider_transport/gate/run.py:303–335` has a separate output contract. Lines 312–315 request a named output and assert that even a failing compiler left no binary there. Removing `-out` would disconnect the existence assertion from its target. Retain that build and the assertion. Direct checks of the six packages exited 1 and included each required `pt.NAME` excerpt. State, check, tick_ns, dial_proc and write_guard were private. trace_open was undeclared with tracing disabled. Those diagnostics alone cannot test the named output. The public probe runs, prints its success marker and undergoes linkage and trace inspection.
* Preserve dependency exports in `tests/dynamic_fanout/boundary.py:60–63`, `tests/memory_retention/check.py:253–254` and both terminal replays at control 211–212 and input 192–193. The pinned checker cannot export those lists. Keep object, test and native linkage checks, including cache maintenance's harness at 234–236.
* Retain consumers that run directly or through another script. Examples include `tests/loop_cli/check.py:83–107`, `tests/definition_history/check.py:647–655`, `tests/graphql_work_control/check.py:673–694`, `tests/workflow_library/check.py:211–223` and `tests/turnprofile_consumer/check.py:18–26`. Keep the durability probes that are interrupted during execution. Keep CLI artifacts, fixtures, drivers, replay and mutant binaries, test selection, fake compiler and launch controls, and the commands they validate. The existing generated checks in durable_window, prompt_route, claim_transfer, hook_intake and graphql_operations already use check. No blanket wrapper conversion.

## Evidence and acceptance

The failing baseline is the command contract. Inspect the listed calls in the base and expand both generated loops. Every row selects build with a destination, failing the requirement that a semantic-only probe select check without build options. Repeat that inspection against the edited commands, including shell expansion. Require all 33 to select check with exactly the original semantic flags and the same package. Compare all other compiler invocations and assertions against the base. Existing visibility tests should stay green throughout. No old suite failure or timing improvement is inferred.

Design evidence paths are relative to this checkout. Full compiler output and per-command exits are in the two probe logs.

* `.raven/completion/consumer-design.log` ended with driver exit 1. Twenty-one cases encountered missing generated TLS sources, including three public controls. A path error cannot count as a private refusal. The imports at `vendor/odin-http-client/odin/http/limits_test.odin:4` and `tls_gate.odin:5` need the existing preparation task at `mise.toml:1378–1381`. The pin is `490724217f80ece1ee532bb63eabbcbe9991f970`. This was an unprepared checkout, with no dependency defect.
* `mise exec -- python -B scripts/migration/run_checks.py --jobs 1 build:http-tls` exited 0, log `.raven/checks.it3kdtnb/builds.log`. Preparation only, zero acceptance tasks.
* `.raven/completion/consumer-retry.log` contains the 21 affected cases after preparation. Driver exit 1 because its exploratory diagnostic filter did not recognize the legitimate “not declared” diagnostic for trace_open. The gate expects the qualified name, which was present. No gate was edited.
* The first log reader exited 1 before recording cases because it expected status on the same line as “exit” (empty `.raven/completion/consumer-review.log`, no usable evidence). The corrected comparison read the separate status lines, used retry records for affected packages and checked the original qualified provider names, exact alias/name sets, public silence and both web site lists. Exit 0, `.raven/completion/consumer-reviewed.log`, 39 cases including the six retained controls. This validates captured diagnostics only.

During implementation use private HOME and scratch as in AGENTS.md, with ODIN_CHECK_RELEASE unset. Exercise the changed invocations in isolation using the commands above or their actual probe functions, recording argv, exit, full log and each expected name. Reuse identical compiler evidence where inputs match. For generated pairs call each module's `probes(work)` with its own empty work directory. Require each original predicate to hold. A missing name, unrelated failure, changed limit, unexpected public failure or successful private check fails the comparison. Preserve all remaining gates.

The automatic verify node runs this single batch on the sealed commit and records complete logs and final statuses.

```sh
mise exec -- python -B scripts/migration/run_checks.py verify:terminal-input verify:task-transfer verify:workflow-manifest verify:check-modes verify:safety verify:packages
```

The coordinator runs `mise exec -- python -B scripts/migration/run_checks.py --all` at integration. Neither acceptance run was performed during design.
