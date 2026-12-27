# Phase 4 evidence reconciliation design

## Failure reproduced on 1e932ed3452683af3857d388ec77dfc99b11dfe5

The [findings register](noko-open-findings.md) describes reviewer claims at lines 3–4. Its reconciliation starts at 355 and ends at 394 with phase 3 limits. The phase 4 rows preserve pre-repair observations. They have no corresponding account of what the integrated checks now discriminate. The missing evidence mapping is a documentation defect. No new product failure or failing policy gate is alleged.

A read-only join of the internal recovery plan `project/.raven/completion/gap60.json` (same commit, array `gaps`) against the third column of the historical phase4 rows found 60 distinct assigned IDs, each exactly once among 71. The register blob is `5cc4f5429efe29be475d55c4c7cbee75d9f4b786`. Zero assigned dispositions follow its final paragraph. An unrestricted text search would count references in other rows and phase 3 decisions. The regression criterion is an exact multiset match in the new section alone, with the entire former file as a byte prefix.

Only this design changes now. After independent design review, append a blank line and exactly one `## Phase 4 reconciliation — assigned findings` section to `docs/migration/noko-open-findings.md`. Use one table row starting with `| ID-value |` per assignment. Group by audit and link each report locally. Include the history line, audit section and line, current path, symbol and line, type of defect, discriminating observation, and limits even when a claim stays open. Include the evidence qualifications below in the register so readers need no private files to understand the result. Leave the other 11 rows without new judgments. Preserve all existing wording, broken or stale citations, prior decisions and subsequent additions. Rebase onto any moved register and repeat the join and line checks. Never replace the register with a saved copy.

## Proposed crosswalk

History and Audit are one-based lines in the register and linked report. The first audit reference gives the original cause and proposed test. Use the later implementation evidence for observations, with the engine supplement below. Source points to the integrated definition or use. C means a check, model, proof or mutation coverage gap, F a fixture or observer defect, R a false refusal and P a product repair. These describe earlier work. A paired 0/1 denotes old and strengthened child exits for a fault unless labeled otherwise. An expected rejection must reach the specified assertion. A clean run, wrapper exit or unrelated error cannot supply that comparison.

The test for each row here is documentary. Before the append the specific comparison is missing from the register. Afterward require one attributable account of the observation and its limits. Keep the original historical probes distinct from current source inspection. Use “open” for any stronger claim lacking a matched witness.

### [p4audit-search](p4audit-search.md)

| Finding | History | Audit | Current source and symbol | Kind | Evidence to carry forward |
|---|---:|---:|---|---|---|
| A2-015 | 64 | 13,114,129,152 | `tests/searchindex/check.py:136 publication_control` | C | By inspection the old nonzero predicate would credit unrelated Lean errors. Require exactly the three publication obligations at 17:69, 18:66 and 19:66. Genuine, unrelated and mixed all exit 1, only genuine qualifies. |
| A2-016 | 65 | 19,115,130,153 | `odin/searchindex/engine/writer_darwin.odin:117 apply_mode` | C | Ignoring a tombstone left the record and posting in both modes. Disconnected policy passed (0), wired removal fails (1). Refuse publication and retain the prior head. Clean sync removes one key. Existing verification already refused surviving keys. |
| A2-017 | 66 | 27,116,131,154 | `odin/searchindex/replay/main.odin:312 publish` | C | Substituting the target hid seven wrong returned fields. Compare the computed binding on publish_run, all seven now fail at step 4 including image byte 31. |
| A2-018 | 67 | 35,117,132,155 | `odin/searchindex/model.qnt:410 uncertain_install_run` | C | Equal old projections hid parent-flush refusal. Separate visibility from acknowledgement. Native and replay false success fail, generation 2 can remain readable after refusal. Recovery choices simulated, no power-loss proof. |
| A2-019 | 68 | 43,118,133,156 | `odin/searchindex/proofs/Searchindex.lean:591 pinned_tuple_retained` | C | History membership survived deletion under a live pin. Ignoring pins breaks reclaim_keeps_pin. Two readers retain generation-1 tuples. Executable premature reclaim already failed. The theorem assumes the modeled live relation. |
| A2-020 | 69 | 51,119,134,157 | `odin/searchindex/proofs/Searchindex.lean:399 typed_read_allow` | C | Legacy projection lost authority or coverage. Ignoring principal, coverage or current presence now fails at 7, 8 or 7 respectively (Stale, Widening, Stale instead of Ok). Policy unit already distinguished these. Exclude the compile failure. |
| A2-029 | 72 | 61,120,135,158,165 | `tests/searchcli/check.py:249 race_verdict` | C | Empty substitutions passed on both successful overlapping reads. Compare committed snapshots, reject both empties and accept originals. Ten Busy refusals are separate. The Locked board case alone proves no race result. |
| A2-030 | 73 | 69,121,136,159,169,196 | `odin/retrieval/snippet.odin:42 window_text` | P+C | Repeated text hid scalar and byte shifts. Assert 123 versus 124 and exact bytes. Preserve fitting 151/200-scalar matches, old/fixed/reverted exits 1/0/1. Use corrected source-local controls. Lean bounds are abstract. |

### [p4audit-engine](p4audit-engine.md)

| Finding | History | Audit | Current source and symbol | Kind | Evidence to carry forward |
|---|---:|---:|---|---|---|
| ENG-R092 | 53 | 22 | `odin/runstore/prompt_receipt_test.odin:650 pf_prepare_replacement` | F | Positive count admitted a one-byte image. Require complete transfer, independent exact bytes, EOF and distinct inode after retry. Short pair 0/1 at size and EOF. Rename and retry controls separately fail. |
| ENG-R109 | 54 | 30 | `odin/runhost/gitfinal_proc_darwin_test.odin:337 abort_lock` | F | Boolean lookup treated ENOTDIR as absence. Only ENOENT proves absence. Non-directory pair 0/1 at Unknown. Check clone refusal before spawn. Different parent fixtures. |
| ENG-R120 | 55 | 36 | `tests/callstep/fake_claude.py:34 exact_option` | F | Split-only parsing missed conflicting equals forms. Require configured split pairs once each in either order, reject with 98 before prompt. Reversion admits eight additions. Split duplicates already failed. |
| ENG-R123 | 56 | 44 | `tests/launch_profiles/sources.py:92 build`<br>`tests/launch_profiles/check.py:938 build_reader` | C | Unguarded forwarding admitted speed or duplicate none. Validate before cache and at build. Independent reader and builder reversions trigger six assertions each. Recorder only, no optimized compilation. |
| ENG-R140 | 57 | 52 | `odin/runstore/family_disk_test.odin:253 fam_checked_snapshot`<br>`odin/runhost/cleanup_release_darwin_test.odin:96 cr_committed` | F+C | Singleton Unsupported hid zero injection. Demand valid descriptors, both closes and exact bits for masks 0–3. Zeroed witness 0/1. Erased run stderr 0/1 against exact text and reopened revisions. Mask 3 already hit both calls and stdout corruption already failed. |
| ENG-R142 | 58 | 60 | `odin/runhost/session_maintenance_darwin_release.odin:56 maint_note_release` | P+C | Discarded discovery release passed. Latch failure through final reporting and stop later effects. Suppression 0/1 and 18 raw site controls. Native releases exceed model scope. |
| ENG-R143 | 59 | 76 | `odin/runhost/monitor_usage_darwin.odin:280 monitor_usage_totals`<br>`odin/runhost/execute.odin:1115 execute_reopen` | P | Missing owner.lock yielded Ok and recreated it. Existing-only reopen denies usage without tree change. Creation pair 0/1, transient create/unlink also fails the watch. Old arm explicitly records the bad effect. |
| ENG-R144 | 60 | 84 | `odin/runhost/gitfinal_release_darwin_test.odin:220 gr_row_matches` | C | Wrong run ID survived both callbacks. Bind the entire LF row and cardinality to the fixture, wrong ID 0/1. Fault-only malformed output already failed status, escaped action. |
| ENG-R145 | 61 | 90 | `odin/runhost/session_maintenance_darwin.odin:797 maint_report`<br>`odin/runhost/session_maintenance_darwin_test.odin:735 mt_uncertain_cleanup` | P | Uncertain append lost secondary release. Require primary then cleanup, unchanged receipt and two reopens of old or timeout head. Both real rename cuts pass, loss, inversion, false applied and blind retry fail. Old success-only case already rejected uncertainty. |
| REQ-engine-18 | 92 | 100 | `tests/single_node_execution/native/host_test.odin:302 interleave` | F | Duplicate terminal callback on 4242 passed. Per-owner tagged phases and counts reject it (0/1), swapped context, callback and retained hook. Sequential interleaving only. |

### [p4audit-connectors](p4audit-connectors.md)

| Finding | History | Audit | Current source and symbol | Kind | Evidence to carry forward |
|---|---:|---:|---|---|---|
| CONNECT-P18-019 | 39 | 9,284 | `tests/notion_read/check.py:627 held_handler` | F | Suppressed join let a case return with a live handler. Hold through return, require join before rescue. Read and direct paths cover late exceptions. Separate allowed oversized disconnects. |
| CONNECT-R55-001 | 40 | 17,302 | `odin/cmd/noko/specialist_matrix_darwin_test.odin:177 note_drain` | C | LF to ! preserved five bytes and four marks (0/1). Require exact live frame including split reads. Missing and extra bytes already failed. |
| CONNECT-R55-002 | 41 | 23,314 | `odin/cmd/noko/specialist_matrix_darwin_test.odin:665 note_close_controls` | F | Error after real writer close went unnoticed. Consume ownership once and independently record release and injected result. Suppressed writer error 0/1. Preserve SIGPIPE control. |
| CONNECT-R56-001 | 42 | 31,326 | `odin/connectors/host/host_darwin_test.odin:117 damaged_lock` | F | Empty allocation already trapped in hex_encode (1), silent acceptance unsupported. Plausible edited bytes with setup error passed (0), fail now (1). Demand .Memory and empty output before listing, sweep allocation. |
| CONNECT-R57-003 | 43 | 39,348 | `tests/apple_read/check.py:438 sparse_oversized_pages` | C | Separate sparse and oversized cases missed double advance. Combine on page two, require ID 5 instead of 3 (0/1). Fixture pagination only. |
| CONNECT-R64-001 | 44 | 45,358 | `tests/notion_write/cases.py:945 reordered_appends` | R+C | Typed fake admitted typed-only decoder. Identical literal ID-only pending PATCH now exposes mutant status 6 without continuation versus clean 0 and correct next targets. False refusal in mutant. |
| CONNECT-R69-001 | 45 | 51,373 | `tests/apple_read/check.py:72 growth_refusal` | C | Result.failed admitted ten parseable envelope changes. Require exact reaped bytes, LF and empty stderr on both growth paths. Second object already failed parsing. |
| REQ-connect-13 | 86 | 57,383 | `tests/package_github/check.py:320 published_download`<br>`tests/package_github/driver/main.odin:70 github_download` | C | Unconditional cleanup passed old whole_repository, fails loopback ZIP retention (0/1). Check 404, retained bytes and fresh retry, losing publication bit fails diagnosis. Native rival already killed cleanup in this gate. Gate-wide novelty unsupported, no crash claim. |
| SYS-R210 | 101 | 67,401 | `odin/cmd/noko/specialist_exec_darwin.odin:453 spec_run` | P | Failed diagnostic after settlement must be fatal. Reverting Broken to Failed with fallback unchanged fails direct and Matrix cases, permits cancellation, renewal and delivery. Ordinary failure still delivers. |

### [p4audit-harness](p4audit-harness.md)

| Finding | History | Audit | Current source and symbol | Kind | Evidence to carry forward |
|---|---:|---:|---|---|---|
| ENG-R015 | 50 | 11,103,105,109,133 | `tests/window_verification/run.py:147 require_host`<br>`tests/window_verification/run.py:164 require_report` | R+C | Stale paths and count repaired by 541cb378. Old 49 refuses current host. Equal-count substitution passed, now reject against 50 identities. Prepared quick ran 96. Standalone TLS preparation separate. |
| ENG-R016 | 51 | 21,137 | `tests/cli_verification/run_wait.sh:5 runstate_deps` | R+C | Old flowrun requirement refused real graph, flowcore accepts. Missing forbid escaped unguarded command, now require exact argument multiset. Preserve separate wait-replay check. |
| A2-003 | 62 | 29,110,141 | `tests/local_cursor/check.py:287 path_change_cases` | C | Early replacement still refused with 2. Order replacement after initial validation via shared nonblocking fd. Skipped final check launches once (0), clean refuses with 2, empty stdout and render_error per protocol_test.odin:211. |
| A2-004 | 63 | 37,147 | `odin/aicli/tests/check.py:485 witnessed_signal` | C | Early 130 passed without polling. Require P after real zero poll then signal latch. No P fails, missing loop cancellation returns 124. No in-kernel interruption claim. |
| A2-006 | 84 | 45,163 | `tests/serve_selection/check.py:574 ledger` | R+C | Counts refused valid addition and admitted duplicate. Compare real and trap inventory and observed argv. Addition passes, omitted and neighbor calls fail despite equal results. |
| REQ-engine-02 | 89 | 53,106,151 | `tests/window_verification/run.py:164 require_report` | C | Moved selectors already checked statically. Eleven successful executions including an unrelated substitute passed count, now fail qualified membership. Separate from host total. |
| REQ-engine-03 | 90 | 61,107,155 | `tests/cli_verification/run_wait.sh:70 questions` | C | Three unrelated substitutions each preserved 45 successes. Require exact successful question set. All present today. Separate answer_true replay rejects drop-typed-input. |
| SYS-R152 | 95 | 73,108,159 | `odin/pluginexec/local/local_darwin_test.odin:1395 fixture_setup_fails_closed` | F | Transient create/write/close/unlink preserved final state. Require no later operation after failed setup. First unexpected open fails (0/1). Helper observation only. |
| SYS-R167 | 97 | 81,167 | `tests/plugin_catalog/check.py:706 submit_cases` | C | Separate pools admitted six mixed leaves. Shared executor admits three then drains six, independent pools fail on fourth. Historical phases sequential, no ordinary six-job observation. |
| SYS-R209 | 100 | 89,171 | `tests/parallel/check.py:724 test_t13_windows_plan_in_parallel` | R+C | Fast producers hid lost edge, causing mutant gate refusal. Controlled clean passes both orders, missing driver-debug/noko fails both. Structural check already detected edge. |

### [p4audit-storage](p4audit-storage.md)

| Finding | History | Audit | Current source and symbol | Kind | Evidence to carry forward |
|---|---:|---:|---|---|---|
| LIB-P12 | 74 | 19,133,193 | `odin/gcsweep/remove/check.py:511 verdict` | C | Six false credits survived weak verdicts. Bind one complete summary to identities and intended assertion. Three compiled mutants exit 1 at named assertions, clean 0. Build failure earns nothing. |
| LIB-R22 | 76 | 33,139,194 | `tests/cache_maintenance/consumer/raw.odin:121 explain_page` | C | Python layouts missed native-only changes. Inspect linked post-prune first scan and strict tuple search, reject sort and weaker scan. Missing Hako archive resolved by preparation, no pin change. |
| LIB-R27 | 77 | 43,147,195 | `odin/gcsweep/remove/store_darwin_test.odin:265 artifact_snapshot` | C | Lost competitor incoming or outgoing link or old-d member escaped. Compare typed rows and artifacts after injection (0/1). Preserve competitor, not just original fixture. |
| LIB-R37 | 78 | 51,153,196 | `odin/gcsweep/remove/store_darwin_test.odin:800 check_candidate_storage` | C | Counts hid retained storage. Bound simultaneous page and cursor. Removing reset passes old and fails all three widths at row 64. Measures retention. |
| LIB-R46 | 79 | 59,159,197 | `tests/cache_maintenance/consumer/main.odin:702 observe_file`<br>`odin/knowledge/store/store_test.odin:585 image_stage_name` | F | Failed lookup, read or late listing looked empty. Require ENOENT or complete successful observations independently. Refusal probes distinguish genuine empty and absent from errors. |
| SYS-S20 | 80 | 67,165,198 | `odin/gcsweep/remove/check.py:407 compare_witness` | C | File presence credited edited commit. Compare 51 native states, altered commit and omitted claim fail at delete/4 and late_claim/3. Preview reads transactionally without write or execution lock. |
| SYS-R207 | 98 | 92,177,199 | `odin/pkgarchive/preflight.odin:82 compose_workspace` | P | Older 128 Unicode leaves admitted while retaining 446344 bytes. Require distinct 51208 plus scratch ceiling 1824 on that input. Prior retention fails, reusable buffers and allocation sweep pass. Composition adapter scope only. |
| SYS-R208 | 99 | 102,183,200 | `odin/pkgstore/local/faults_darwin_test.odin:1150 archive_dispatch_case` | C | Temporary preflight bypass passed original conflict case, fails early extraction or validation counters for all five suffixes on both temporary routes. Install unchanged, admitted siblings still run. |

### [p4audit-app](p4audit-app.md)

| Finding | History | Audit | Current source and symbol | Kind | Evidence to carry forward |
|---|---:|---:|---|---|---|
| APP-REVIEW-60 | 31 | 13,135 | `tests/app_instances/gate.py:92 reposts_answered_key` | C | Two moves admitted distinct shown or loaded identity plus stamp advance. Count distinct nonzero identities plus minimum advance. Both two-move inputs fail, three still passes. Synthetic trace. |
| APP-REVIEW-62 | 32 | 23,148 | `odin/appscreens/flows/flows_test.odin:1265 install_reply_publication` | C | Missing owned stderr clone failure hid four wrong fallback texts. Force allocator hit, verify publication and ownership (four 0/1). Discarding intact copy already failed. |
| APP-REVIEW-63 | 33 | 31,163 | `tests/app_shell/checks_test.py:732 require_echo` | C | Matching key admitted null entry or false, negative or negative-zero window. Require exact usage shape. Those fail, valid null window passes. Isolated predicate. |
| APP-REVIEW-65 | 34 | 39,175 | `odin/appscreens/flows/flows_test.odin:4825 endpoint_frame`<br>`odin/appscreens/runs/runs_test.odin:1152 endpoint_frame`<br>`odin/appscreens/settings/settings_test.odin:2202 endpoint_frame` | C | Fixed offset hid omitted, wrong or clipped committed targets. Assert key, label and clip. 23 old passes, 24 new failures. Settings omission at zero already failed count. Use individual arms over failed aggregate. |
| APP-REVIEW-66 | 35 | 47,197 | `odin/appscreens/instances/instances_test.odin:578 other_row_changed_between_probes` | C | Selected alpha unchanged hid team.name change. Compare all rows between probes. Selected-only mutant 0/1 at Published instead of Failed. |
| APP-REVIEW-68 | 36 | 63,209 | `odin/appscreens/flows/packages.odin:207 search_response_fits`<br>`odin/appscreens/flows/reader.odin:646 install` | P | Oversized reread still issued token. Require whole response at most 16777216 before clipping and retire stale token. Bypass fails cap+1, strict fails exact cap, cached fit fails refresh. Stale click denied. Generic restart advice remains imprecise. |
| APP-REVIEW-69 | 37 | 78,233 | `odin/appscreens/flows/flows_test.odin:3503 fixture_listing_allocations` | F | Guarded old tags and IDs probes showed partial publication. Check allocations before publication. Ignored errors fail new assertions. Guard changed indexing, no unmodified silent OOM inference. |
| APP-REVIEW-70 | 38 | 86,251 | `tests/app_workflows/check.py:46 package_fields` | C | Stale typed example passed. Require ordered expanded declaration fields. Mismatch refused, spacing accepted. Documentation only. |
| REQ-app-17 | 85 | 53,261 | `odin/pkgcli/search_darwin.odin:387 search_json_size`<br>`odin/pkgcli/offer_darwin.odin:298 read_listing` | P+C | Require measured whole serialized selection before clipping. Old estimates 306 without LF and 290 without escapes versus 307 actual. Omitting hidden row 2049 also changes total. All three fail stdout comparison. Producer side only. |

### [p4audit-services](p4audit-services.md)

| Finding | History | Audit | Current source and symbol | Kind | Evidence to carry forward |
|---|---:|---:|---|---|---|
| REQ-services-02 | 47 | 42,319 | `tests/workflow_draft/check.py:198 listed`<br>`tests/web_editor/check.py:200 host_tests`<br>`odin/localweb/check.py:222 run_suite` | C | Combined-only schedule passed. Three harnesses require combined and both singleton names per build. Missing, duplicate, substitution and swap fail recorder. Scheduling alone gives no route attribution. |
| REQ-services-05 | 48 | 77,341 | `tests/workflow_draft/journey.py:865 forced_abandon`<br>`tests/workflow_draft/journey.py:278 finish` | F | Historical exit returned with lock busy and no observed child PID. Require same inode release, FIFO EOF and process exit in stall_with_child and die_before_note. Handshake then transcript failures superseded by final journey. |
| A2-025 | 70 | 130,373 | `odin/eventquery/replay/main.odin:152 apply_step`<br>`odin/modelquery/replay/main.odin:164 apply_step` | R | Both runners refused legal terminal repeats on skipped, published and failed paths. Canonical repeat stutters (1/0), altered finished now fails STATE_MISMATCH. Replay only. |
| A2-026 | 71 | 170,395 | `odin/eventquery/graphql_events.qnt:143 reachableFailedReadTest`<br>`odin/modelquery/graphql_models.qnt:161 reachableFailedReadTest` | C | Forced publication on false,false passed original sets, fails at event/model steps 3/4. Old first-bit mutant misses this witness. Failed resolver carrying string passed transports, fails both direct empty-value assertions. Retain synthetic cases. |
| REQ-documents-05 | 81 | 213,420 | `tests/workflow_draft/check.py:231 test_mutant` | C | Combined already killed both. Real launch/save exits clean 0/0, launch_before_check 1/0 (202), source_replaced 0/1 (200), expected 409. Require route diagnosis and passing sibling. Final retry repeated matrix after unrelated journey failure. |
| SVC-D183 | 83 | 255,438 | `tests/routine/check.py:804 replay_refusal` | C | Wrong or missing ID passed replay. Identity-only copies now fail across fail-close, fail-cleanup and fail-roots. Originals require exact true and unchanged receipts and rows. Reply edits only. |

## How to attribute the observations

For recovered evidence resolve each domain under the internal sibling directory `../r1-p4audit-<domain>/.raven/`, read-only. Preserve log basenames and the report section in the register, without machine-specific links. For each sibling, comparing its slice base to its recorded implementation commit and then comparing those changed Odin, test and script paths to this HEAD showed no differences in those paths. The revisions and path counts were app 79db8c9ad5 (13), connectors dfc3366944 (9), engine 4de3488cc9 (18), harness aa88e72fe3 (13), services 4c0f258309 (15) and storage 52b3dbb041 (15). The analogous search comparison from b090b1e8 to 0e9018a9 also showed no subsequent differences on those paths. Use the merged search report, including the disposable race, final retrieval and review correction. No external log was reopened. These comparisons establish source continuity only.

### Engine supplement

The tracked engine audit at lines 5–20 explicitly stops at baseline 12071de5. Design drivers 1, 2, 5 and 6 include diagnostic failures. Exclude the failed builds. Attribute the new side separately to `completion/implementation-evidence.md` by ID, the substitutions in `completion/native-controls.py` and the following files relative to that same completion directory. All 18 hashes in `worktree-inputs.sha256` on reviewed base 6efcf8ec8495a5c814c01bb21fad63d0979d9c3f match current files. Use the corrected driver runs in `native-controls-retry.log` and `matched-baselines-retry.log` where earlier edit anchors failed. These are historical child exits on scratch inputs. They resolve missing individual records in the plan without asserting identical binaries, fixtures or full-suite execution.

* R092 uses design1 and driver lines 94–104. `prompt-short-old.log` ran two reopen/swap tests (0) with a one-byte write. `prompt-short-new.log` ran the append-cut test (1 at pf_prepare_replacement line 660) with a single byte read and written. The old edit caps pread at one byte and pwrite uses that count. Same truncation, different selections. `prompt-no-retry.log` and `prompt-no-rename.log` each exit 1. Do not claim a literal one-line revert.
* R109 uses design2 and lines 107–112. `git-lock-enotdir-old.log` accepts /dev/null/lock (0). `git-lock-enotdir-new.log` demands Absent under witness-file/ref.lock and gets Unknown at 418 (1). This forces a wrong expectation for the same errno class. It does not revert the entire helper.
* R120 and R123 use design1 and `python-controls-final.log` (driver 0). Cite the split-only, build-mode and reader-mode assertion totals separately.
* R140 uses design1/2/5/6 and lines 113–114 and 231–237. `family-drop-close-bit-old.log` changes singleton mask 3 to 0 (0). `family-drop-close-bit.log` forces wanted zero across masks (1 from mask 1). No isolated single-bit conclusion. `run-erase-diagnostic-old.log` and `run-erase-diagnostic.log` give 0/1. `run-drop-release-3.log` gives 1. Preserve 19 run and four status ordinals. Writer cuts 1/4/8/12 reopen Incomplete without selected image then revisions 1/2/3 respectively. Late failures preserve revision 4.
* R142 and R143 use design2. `maint-suppressed-discovery-old.log` and `maint-suppressed-discovery.log` give 0/1. `raw-controls.log` records clean 0 and 18 individual failures. `usage-creating-lock-old.log` and `usage-creating-lock.log` give 0/1. `usage-transient-lock.log` gives 1.
* R144 uses design2/5 and `git-wrong-id-{old,new}.log` (0/1), plus `git-{wrong-action-commit,second-callback,second-row,truncated-row}.log` (each 1). R145 uses design2/5 and `maint-real-{before,after}-rename.log` (both 0) versus `maint-{lost-secondary,swapped-precedence,false-applied,blind-retry}.log` (each 1). Keep the old single diagnostic and the already effective success check separate.
* Node isolation uses design2 and `node-duplicate-{old,new}.log` (0/1) and `node-{swapped-callback,swapped-context,retained-hook}.log` (each 1).

### Other distinctions to retain

Connector completion logs `pin-baseline-empty-allocation.log` and `pin-baseline-plausible-setup-error.log` give opposite results, confirmed in `pin-baseline-plausible-control.log`. Compare the latter with `host-pin-plausible-fault.log`. Cite both `pkgstore-existing-retention-fault.log` (native published_download_only, odin/pkgstore/local/durability_darwin_test.odin:676) and `github-{baseline,candidate}-fault.log` (whole_repository). Keep specialist fallback text fixed when describing the fatal result.

For services separate `services-implementation/schedule-probe-retry.log` from actual child logs. Under `workflow-draft-logs.d0qn8dxr/` the clean pair is 37/38. Under `workflow-draft-logs.3sufe00c/` it is 39/40. Both use 44 and 48 for combined failures, 45/46 and 49/50 for launch/save under each mutant. Use the real final block of `checks.1ua4vtne/verify-workflow-draft.log`, excluding scripted controls. The earlier journey failed after the matrix. Keep that failure and the later transcript correction visible. Similarly retain the separate app-shell writer failure in the app report at 308 without deriving an app-wide verdict.

## Review and verification

Run the following read-only comparison from the checkout with BASE set to the full pre-slice integration commit (initially 1e932ed3452683af3857d388ec77dfc99b11dfe5). Use the actual rebased parent if integration moved. The section is absent on the present register, so the heading assertion would fail. Require success on the sealed tree. Inspect the entire diff including any concurrent additions and confirm each old/new pair against its cited section and every new relative link and symbol against that revision. No check definition, proof, test, fixture, pin or product edit belongs in this slice.

```sh
git rev-parse HEAD
git diff --check "$BASE" HEAD
git diff --name-status "$BASE" HEAD
git diff "$BASE" HEAD -- docs/migration/evidence-reconciliation.md docs/migration/noko-open-findings.md
mise exec -- python -B - "$BASE" <<'PY'
import collections, json, pathlib, subprocess, sys
def blob(rev, name):
    return subprocess.check_output(["git", "show", rev + ":docs/migration/" + name])
name = "noko-open-findings.md"
old, new = (blob(r, name) for r in (sys.argv[1], "HEAD"))
plan = json.loads(pathlib.Path("../../project/.raven/completion/gap60.json").read_bytes())
want = collections.Counter(g["id"] for g in plan["gaps"])
assert len(want) == sum(want.values()) == 60
assert new.startswith(old)
def history(data):
    return collections.Counter(l.split("|")[3].strip() for l in data.decode().splitlines()
                               if l.startswith("| phase4 |"))
assert history(old) == history(new)
assert all(history(old)[i] == 1 for i in want)
tail = new[len(old):].decode().splitlines()
assert tail[:2] == ["", "## Phase 4 reconciliation — assigned findings"]
assert sum(l.startswith("## ") for l in tail) == 1
ids = [l.split("|")[1].strip() for l in tail if l.startswith("|")]
assert collections.Counter(i for i in ids if i not in {"Finding", "---"}) == want
PY
```

Use exactly `Finding` as the first header cell and reserve tables in the append for the dispositions. Check that the only changed paths are these two documents. Record the before/after comparison, commit, commands, final statuses and complete log paths in workflow evidence outside the tracked report. The sole sealed policy gate is `mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:check-modes` with ODIN_CHECK_RELEASE unset. No duplicate smoke. Require the finished runner report, runner and child exits and full logs including any shared build. Incomplete evidence remains open. Independent implementation review must examine the same checked commit. Any edit invalidates that binding. The coordinator owns integration `--all`. This design makes no acceptance or migration completion claim.
