# Ordinary tests in place of simple Quint models

Decision by the owner: simple Quint models may be replaced by ordinary Odin tests.
This slice adds the missing tests. It deletes no model, replay, proof or task.
A later slice does that, after `noko-fast` has landed. The base is commit `16b22194`.

`models.md` in the notes folder sorts all 295 models. 99 rows have class REPLACE.
Ten of them stay models by decision of the owner (see "Left out"). This design
judges the other 89 by reading the model and the bodies of the named tests.
`models.md` judged many tests by name only.

## Current gap

Most existing tests hold up. The gaps below were confirmed in the code.

| Production | What no ordinary test states |
| --- | --- |
| `odin/pkgregistry/acquisition.odin:52` `current_generation` | nothing calls it in a test. Its only caller is `odin/pkgcli/refresh_darwin.odin:131` |
| `odin/serviceclient/submit_darwin.odin` `submit_first_write` | no package test. Process journeys exist: `tests/service_submit/cases.py` covers one request, a lost reply, and ticket, human and managed grants revoked before or after sending. Nothing below the process level covers a partial write, a dead peer, stop or an expired deadline |
| `odin/definitionedit/history.odin` `select_history` | no package test. Only the replay and contract tests reach it |
| `odin/sessioncli/decide.odin` `decide` | `only_an_admitted_finished_session_is_reported` has about 20 single cases. No test states which refusal wins when two facts are wrong |
| `odin/runhost/prompt_issue.odin:32` `prompt_gate` | no test in the package calls it. Only `odin/runhost/prompt_turns_replay` does |
| refusal order of `odin/meshserve/admit.odin:30`, `odin/workplan/plan.odin:390`, `odin/workflowcli/decide.odin:143`, `odin/workflowregister/decide.odin`, `odin/localweb/admission.odin:245`, `odin/specialistcatalog/pure.odin:46`, `odin/taskhandover/taskhandover.odin:87` | each fact is broken alone. Two wrong facts at once are not tested, so a changed order passes |

### Why no new `@(test)` may be added

Most checks pin the exact number or the names of the tests of a package. A new
`@(test)` would break the ordinary task of that package:

- `mise.toml` has more than 70 lines like `grep -Eq "Finished 7 tests"`. Examples are
  `sessioncli` (`mise.toml:5943` and `:6285`), `sessionview` (`:1821`), `modelquery`
  (`:1538`), `sessionreport` (`:4901`), `taskhandover` (`:4995`), `eventquery` (`:493`)
  and `pkgregistry:4` (`:2651`). `mise.toml` must not change.
- Python checks pin counts, for example `tests/definition_edits/check.py:98`
  (definitionedit 4), `tests/container_ops/check.py:26` (8), `tests/voice/check.py:36`
  (31) and `tests/specialist_catalog/check.py:41` (7).
- Python checks pin names, for example `odin/localweb/check.py:37`,
  `odin/envlive/check.py:27`, `tests/web_reads/check.py:29`,
  `tests/workflow_cli/check.py:48` and `tests/graphql_public_sessions/check.py:46`.
- Tasks that run `odin/runhost` and `odin/cmd/noko` select tests with `ODIN_TEST_NAMES`.

So every table in this slice is a private procedure in the **existing** test file.
The **host test** named below calls it in its last line. The count and the names stay,
and every task that runs the host test runs the table too. No check script changes.

## User journey

A maintainer changes a decision, for example the refusal order of
`noko session rerun`. They run the ordinary test of that package. It fails and prints the
two facts, the wanted and the actual decision. No model, trace or replay is
needed. Before the later slice removes a model, its author reads `covered.md`. Each row names
the tests that took over and what would be lost.

Commands, output, exit codes and stored bytes of `noko` do not change.

## Invariants

1. The set and the count of `@(test)` names in the repository stay equal to the base.
2. No model, replay, proof, trace, task, check script, `vendor/`, `raven.json` or
   `mise.toml` line changes.
3. Every expected value is a literal or follows from a rule written differently from
   the production code. No table calls a second production procedure to get its
   expected value, and none repeats the nested branches of the code.
4. Every table calls the real production procedure. No fake replaces the decision.
5. A table that loops also counts the cases it visited and compares the count with a
   literal. So a broken loop cannot pass with zero cases.
6. Production code changes only to repair a defect that a new test found. The
   defect is named in the report. Lines named by a fault control are not reworded.
7. `covered.md` has exactly one row for each of the 99 REPLACE rows. "ready" is written only
   after someone read the clause of the model and the test that covers it, and ran the test.

## Package boundaries and public API

No package, import, exported name or signature is added or changed. The tables live in
`#+test` files of the package itself and use its private names directly. Two exceptions
already exist as test packages and stay: `tests/loop_cli/unit` and
`tests/tui_list/consumer`.

Production procedures under test, unchanged:

```odin
pkgregistry.current_generation :: proc(ticket, active: u64, unchanged, cancelled: bool) -> bool
pkgregistry.raw_pin_matches    :: proc(expected, observed: string) -> bool
pkgregistry.plan_removal       :: proc(rows: []Row, id, url: string, has_url, check: bool, allocator := context.allocator) -> (kept: []Row, outcome: Removal)
definitionedit.select_history  :: proc "contextless" (key: string, events: []History_Event, branch: []i64, index, limit: int, out: []History_Row) -> (count: int, status: History_Status)
sessioncli.decide              :: proc(f: Facts) -> Decision
sessioncli.mutates             :: proc(decision: Decision) -> bool
@(private) serviceclient.submit_first_write :: proc(fd: posix.FD, data: []u8, launch: Launch_Grant, g: ^Read_Guard, b: Submit_Budget) -> (int, Error)
runhost.prompt_gate            :: proc(g: Prompt_Gate) -> (turn_ms: u64, ok: bool)
```

## The ordered-fault table

Many gaps are a refusal order. They share one form, written again in each package
because a shared test package would need a new import:

```odin
Fault :: struct {name: string, apply: proc(f: ^Facts), want: Decision}
// faults are in the order in which the contract refuses them
for first, i in faults {
	f := base; first.apply(&f); expect(decide(f) == first.want)
	for second in faults[i + 1:] {
		f = base
		second.apply(&f) // the later fault first, so a shared field keeps the earlier fault
		first.apply(&f)
		expect(decide(f) == first.want)
	}
}
expect(decide(base) == POSITIVE)
```

`n` faults give `n` single and `n*(n-1)/2` paired cases. The order and the decisions are
literals taken from the model, not from the code. Each failure message prints both names.
Give the types a name that is private to the file, for example `Serve_Fault`.

## Ownership and failure paths

- Tables are values on the stack. Use `context.temp_allocator` where a production procedure allocates
  and the package's tests already do so. Otherwise free with `defer` next to the allocation.
  The suites run with `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`.
- Large values such as `loopcli.Publication` or `flowgraph.Analyzer` (128 x 128 bytes) exist
  once per table and are reset in the loop.
- The socket table owns both ends of a `socketpair` and closes each with `defer` directly after
  the check that it opened. It starts no thread and no process.
- No table writes to file descriptor 1, reads real user data or uses the network.
- A table stays under two seconds with `-o:none`. Report the time of the three largest.
- A new test that fails against unchanged production is first compared with the model and the
  contract document. If production is wrong, repair it with the smallest change and report the
  defect. If the table is wrong, correct it and report nothing.

## Lean and Quint

Nothing new. No state, recovery or arithmetic is added. The existing models and
proofs stay unchanged and are not run again, because none of their inputs changes.

## Tables to add

"Host" is the existing test that calls the table. Values are literal.

### First: the four named gaps and the prompt gate

**A1. `odin/pkgregistry/registry_test.odin`**, host `rows_are_admitted_selected_and_filtered`.
`generation_cases`: loop over ticket and active in `{0, 1, 2, max(u64)}` and both booleans.
64 cases. True only for `(1,1)`, `(2,2)` and `(max,max)` with `unchanged` and not `cancelled`,
so exactly 3 are true. `(0,0)` is false. Also `raw_pin_matches`: equal text true,
another last byte false, a prefix false, empty against text false.

**A2. Same file**, host `removal_keeps_unselected_rows_in_order`. Rows
`{a,u1} {b,u2} {a,u3} {c,u4}`. Remove `a` without URL: `b, c`, Commit. Remove `a` with `u3`: `a/u1, b, c`.
Remove `a` with `u1` and check: `b, a/u3, c`, Checked. Remove `a`, `b`, `c` one after the other,
each from the rows kept before: 2, 1 and 0 rows, and a fourth removal of `c` is Missing.

**A3. `odin/definitionedit/definitionedit_test.odin`**, host `limits_refuse_before_overflow`.
`history_cases`, newest first as `{key, audit, version, operation}`:

```
demo 9 5 Force | other 8 2 Edit | demo 7 4 Retention | demo 6 3 Restore
demo 5 1 Undo  | demo 4 2 Redo  | demo 3 2 Edit      | demo 2 1 Seed
```

Branch `{1, 3, 4}`, index 1, so the cursor is version 3 and version 4 is the redo suffix.

- Limit 1000 gives 7 rows with audit `9 7 6 5 4 3 2`, versions `5 4 3 1 2 2 1`, the operations above and
  retained `false true true true false false true`.
- Limits 1 and 2 give the first rows of that list. Limit 0 gives 0 rows and Selected.
- Key `absent` gives 0 rows and Selected.
- A deleted workflow, branch empty and index 0, gives the same 7 rows, all not retained.
- Invalid_Limit: -1 and 1001. Invalid_Branch: index -1, index 3 with three entries, index 1 with an empty
  branch, and a branch of `MAX_ENTRIES + 1` (65,537) entries.
- Invalid_Stream: equal audits, rising audits, audit 0 and version 0. Each one also when the bad event
  belongs to `other`.
- Output_Too_Small: limit 3 with room for 2.
- Order: a bad limit wins over a bad branch, a bad branch over a bad stream, a bad stream over a
  small output.
- Fill `out` with a marker before each refusal. Every refusal returns count 0 and leaves it unchanged.

**A4. `odin/sessioncli/sessioncli_test.odin`**, host
`only_an_admitted_finished_session_is_reported`. Three private procedures.

`admission order` (ordered faults in front of each of the four lists below):
not found → Refuse_Missing, owner Other → Refuse_Missing, owner Unrecorded → Refuse_Missing,
Session_Retired → Refuse_Retired, Messages_Retired → Refuse_Messages_Retired, locked → Refuse_Locked.

| List | Base on top of found, Local, Live | Positive | Faults in order |
| --- | --- | --- | --- |
| rerun | Rerun, Failed, has_workflow, revision_match, target_step_valid | Rerun_Session | no workflow → Refuse_Unavailable; stale → Refuse_Stale_Revision; Running → Refuse_Not_Settled; Created → Refuse_Not_Settled; bad target → Refuse_Unknown_Step |
| cancel | Resume, cancel_interrupted, Running, is_claimed, revision_match, no workflow | Cancel_Interrupted | acknowledged → Refuse_Exclusive_Options; stale → Refuse_Stale_Revision; Failed, not claimed, work owned, fanout child → Refuse_Not_Interrupted each |
| resume | Resume, Failed, has_workflow, revision_match | Resume_Session | Completed → Report_Completed; Cancelled → Report_Cancelled; no workflow → Refuse_Unavailable; stale → Refuse_Stale_Revision; interrupted unknown → Refuse_Interrupted_Ack; acknowledged without a match → Refuse_Interrupted_Ack |
| deliver | Continue, Nonempty, Suspended, has_workflow, revision_match, continuation_supported | Continue_Append | Completed and Cancelled → Report_Undelivered each; no workflow → Refuse_Unavailable; stale → Refuse_Stale_Revision; Failed, Created, and Running with interrupted unknown → Refuse_Continue_Unsupported each; same continuation → Continue_Deduplicated; pending conflict → Refuse_Continue_Pending; not supported → Refuse_Continue_Unsupported |

Run the resume list again as Continue with input Absent and with Empty: same decisions.
Extra rows: Running without interrupted unknown appends. An acknowledged and matching resume with interrupted
unknown resumes.

`read only verbs`: Progress and Step_Runs show for owner Local and Unrecorded, for every retirement and when
locked. They refuse as missing when not found or owned by another.

`every fact` (a loop over properties, not a second copy of the decision): with found, Local, Live and
unlocked, loop over 5 actions, 6 statuses, 3 inputs and the 13 remaining booleans. 737,280 cases.
For each case: if `mutates(decision)` then `revision_match` holds and the action is not
Progress or Step_Runs. Rerun_Session implies status not Created and not Running. Cancel_Interrupted implies
Running and `is_claimed`. Resume_Session implies `has_workflow`. Continue_Append implies Nonempty
input and no pending conflict. Then, for each of the six admission faults and the three mutating actions,
loop over the same booleans with status Failed and assert that `mutates` is false.

**A5. `odin/serviceclient/peer_darwin_test.odin`**, host `accepted_descriptor_matches_only_its_process`.
`first_write_cases` on a nonblocking `socketpair` with `g = nil`, the pin of the test process from
`process_pin`, and a deadline one second ahead:

| Case | Result | Bytes at the peer |
| --- | --- | --- |
| live pin, 5 bytes `hello` | 5, None | exactly `hello`, then nothing more |
| `stop` returns true | not positive, Unavailable | none |
| deadline already past | 0, Unavailable | none |
| pin with `start_usec + 1` | not positive, Unavailable | none |
| 4 MiB payload and nobody reads | more than 0 and less than 4 MiB, None | exactly the returned count, so there was one write |

Also `submit_publish` with `g = nil` and a `stop` that returns true gives Unavailable for both values of
`timeout`. That path returns before it touches descriptor 1. Do not call it in any other way here.
The saved form stays with `tests/service_submit/cases.py`, whose journeys cover the ticket, human and managed
revocations with real peers.

**A6. `odin/runhost/prompt_turns_test.odin`**, host `prompt_turns_issue_is_consumed_once`.
`gate_cases`: all five positive facts, no cancel, no stop, start 1000, now 1000, deadline 300000 gives
`300000, true`. Flip each of `acknowledged, owner_ok, granted, clock_ok, input_ok, cancelled, stopped` alone: each gives
`0, false`. Loop over all 128 flag sets: exactly one is admitted.

### Second: refusal orders, as ordered-fault tables

| Id | File and host | Base and faults in order |
| --- | --- | --- |
| B1 | `odin/meshserve/admit_test.odin`, `each_serve_fact_alone_refuses_in_the_historical_order` | Base `ADMITTED`. not configured → Not_Configured; role Main → Role_Not_Sub; no listen → Missing_Listen; invalid listen → Invalid_Listen; invalid socket → Invalid_Socket; local bind not loopback → Invalid_Local_Bind; no local bind and no tailscale → Tailscale_Unavailable. The last two share `has_local_bind`, so the sixth fault also sets it to true |
| B2 | `odin/workplan/plan_test.odin`, `admission_checks_each_grant` | For each of the 15 requests of `every_edit_dispatches_its_own_command` (move that list into one private procedure that both use): no store → Denied_Store; profile Other → Denied_Profile; target Other → Denied_Target; no write → Denied_Write; grant Absent → Denied_Operation; topic `topic:b` → Denied_Topic; no version → Denied_Version. 15 x 28 cases |
| B3 | `odin/workflowcli/workflowcli_test.odin`, `list_filters_and_mutations_keep_their_guard_order` | Update: no read, no source, no author → Forbidden each; other authored ID → Id_Mismatch; record absent → Missing; not user owned, claimed → Ownership each; other expected revision → Stale_Revision. Delete: no read, no delete right → Forbidden each; absent → Missing; not user owned, claimed → Ownership each |
| B4 | `odin/workflowregister/workflowregister_test.odin`, `self_improve_apply_needs_every_fact` | Base `ready`. session not confirmed, not succeeded, evidence differs → Session_Evidence_Missing each; no workflow → Workflow_Unavailable; proposal differs → Proposal_Mismatch; no change set, no expected digest, no reason → Missing_Apply_Arguments each; change set differs → Change_Set_Mismatch; prior settled → Replayed_Applied; base revision differs → Definition_Conflict; expected differs → Digest_Mismatch. Dry run: every fault after Proposal_Mismatch alone gives Propose, except base revision, which gives Definition_Conflict |
| B5 | same file, `register_overwrite_gate` | Base exists, live, user owned, overwrite → Overwrite. not live → Deleted_Refused; not user owned, claimed → Ownership_Conflict each; no overwrite → Duplicate_Refused. Without `exists` every set gives Create |
| B6 | `odin/localweb/localweb_test.odin`, `browser_mutation_needs_origin_token_and_json` | Base the accepted POST. wrong Host → Invalid_Host; target `/%zz` → Invalid_Path; announced over the cap → Body_Too_Large; two Content-Type headers → Media_Type; two Origin headers → Invalid_Origin; both CSRF names → Invalid_Csrf; both profile names → Invalid_Profile; `Authorization: Basic x` → Invalid_Bearer; foreign Origin → Invalid_Origin; zero token → Invalid_Csrf; `text/plain` → Media_Type. The request is a struct of method, target, size and a header list, and each fault appends or replaces one part. Skip a pair when both faults edit the same header. Literal statuses from `reject_status`: Invalid_Host 403, Invalid_Path 400, Not_Found 404, Method_Not_Allowed 405, Body_Too_Large 413, Media_Type 415, Invalid_Origin, Invalid_Csrf and Invalid_Profile 403, Invalid_Bearer 401 |
| B7 | same file, `size_decisions_cover_the_boundaries` | `read_expired`: 0 and 14999 false, 15000 and 15001 true |
| B8 | `odin/localweb/graphql_test.odin`, `graphql_needs_json_the_served_profile_and_the_exact_bearer` | media → Media_Type; other profile → Invalid_Profile; other bearer → Invalid_Bearer. Three singles and three pairs |
| B9 | `odin/searchcli/searchcli_test.odin`, `verdict_table` | Both sources requested: cancelled with a revoked and a missing source → Interrupted; revoked and missing, in both positions → Denied; missing and changed, in both positions → Source; one source revoked and changed → Denied |
| B10 | `odin/specialistcatalog/specialistcatalog_test.odin`, `test_pure_order_decision_and_paths` | All 256 fact sets. Totals: 1 Replace, 31 Stale, 64 Busy, 160 Refuse. Replace only for all true. Every set without `refresh` is Refuse. Every set with `refresh` and without `fence_held` is Busy |
| B11 | `odin/taskhandover/taskhandover_test.odin`, `seal_consumes_one_request_once` | Phases x nine fences, each with one changed field of `Fence`: Absent → Absent, Requested → Conflict, Sealed → Replay, Bound → Conflict. The exact fence in Requested → Apply. Each of the five live flags wrong in Requested → Conflict |
| B12 | `odin/instances/decision/decision_test.odin`, `implicit_expectation_selects_the_prior_revision` | `partition`: no scope gives the launch scope in all four grants; the other scope is granted only with `catalog` and `extra`, else refused. `expectation`: with a revision Explicit and true; without one Implicit and equal to `catalog`. `selector_granted`: without `catalog` always false; Auto and the granted catalog true; the other catalog false |

### Third: small loops and tables

| Id | File and host | Table |
| --- | --- | --- |
| C1 | `odin/containerops/containerops_test.odin`, hosts `setup_decisions_are_exclusive_and_safe` and `capacity_reclaim_and_exit_rules_hold` | All 16 sets of `Setup_Mode`: 11 with two or more modes → Conflict and exit 2; empty and Dry_Run → Render_Plan, 0; Print_Script → 0; Yes → Refuse_No_Pinned_Installer, 1; Open_Installer → Launch_Opener, 0 when opened and else 1. All 48 reclaim inputs: 24 Skip_Read_Only, 18 Unavailable, 3 Skip_No_Budget, 1 Unsupported, 1 Probe, 1 Prune. All 12 exit rows: 4 give 3, 2 give 1, 6 give 0 |
| C2 | `odin/anydoc/anydoc_test.odin`, `advance_policies` | Totals 0 to 3, both policies, all lists of 7 events from Poll, Poll with cancel, Commit_Ok and Commit_Failed. 131,072 lists. After each event: completed = succeeded + failed and at most total; completed grows by at most one and only from Busy; Done implies completed = total; Continue never reaches Stopped; under Stop, failed is at most 1 and is 1 exactly in Stopped; a terminal state returns itself and None. This covers the batch of `documentcli` too |
| C3 | `odin/flowgraph/flowgraph_test.odin`, `test_analyzer` | All graphs of 1 to 3 steps with every entry: 2 + 32 + 1536 = 1570. Compare `analyzer_report` with a walk search that follows single edges for at most n rounds from each step. Unreachable: not the entry and not reached from it. Cyclic: a step that reaches itself by at least one edge |
| C4 | `odin/publicsessions/publicsessions_test.odin`, `rollup_orders_children_and_cuts_cycles_and_caps` | Root 1, nodes 2, 3 and 4 with every parent from 0 to 4, limits 1 to 4: 500 cases. Find the reachable set by repeated scans. count = min(limit, reachable); truncated exactly when reachable > limit; IDs unique and all reachable; each `above` is an earlier entry; entry 0 is the root. Rebuild the nodes for every case, because `rollup` sorts them |
| C5 | `odin/eventsserve/eventsserve_test.odin`, hosts `limit_stops_exactly_and_counts_every_event` and `duplicates_are_suppressed_without_an_append` | After one step of limit 3 `limit_cancel` stops: the next step is false, processed stays 1 and remaining 2. Prior `{A, B, A}` and key A → Duplicate, existing 2, no append. The list kept from a first command suppresses the same key in a second. Another source, event or receipt part alone is a Dispatch |
| C6 | `odin/envlive/envlive_test.odin`, `refusals_leave_every_slot_unchanged` | Destroy and create again → generation 0. Removed row → Missing and the slot is kept. Restored row → the next generation, not 0 |
| C7 | `odin/eventvalidation/decide_test.odin`, `refusals_before_lookup_and_short_writes` | Seven phases, reached by real calls, x seven calls (`parse load authorize open resolve close publish`). Seven pairs are correct: Start/parse, Parsed/load, Scoped/authorize, Authorized/open, Reading/resolve, Reading/close, Settled/publish. Each of the 42 others ends Settled with verdict Failure, also after a settled success. A wrong `publish` returns 1, and so does the `publish` after any other wrong call |
| C8 | `odin/runhost/session_events_test.odin`, `pages_follow_the_exclusive_slice` | Head 5, after 0 to 5, limit 1 to 3. Follow `next_after` while `has_more`. The joined revisions are `max(after, 1) + 1` to 5, each once and ascending. `mise.toml:563` selects this host |
| C9 | `odin/runhost/profile_test.odin`, `test_fingerprint_binds_the_claude_model` | Six fixtures as in `profile_authority.qnt` with `literal_manifest`, `literal_pair` and `literal_claude_fingerprint`, and three grants: exact, another digest of the unused slot, another private root of the Claude slot. `profile_manifest_authorizes` is true only for fixtures 1 and 6 with the exact grant, 2 of 18. Inspection of every fixture succeeds and shows the sealed model: fixtures 1, 4, 6 `fake-claude-1`, fixtures 2, 3, 5 `LEGACY` |
| C10 | `tests/loop_cli/unit/loop_cli_test.odin`, `late_failures_publish_nothing` | Direct calls on a fresh `Publication` after `pub_begin` with one grant. Each row makes one wrong call, then finishes the correct sequence, and `pub_publish` is false at the end: fence before admit; settle before fence; admit of an unknown run; admit twice; wrong identity; wrong revision; fence with lost ownership; settle with a failed close. Publish before settle is false but does not poison, so the finished sequence publishes once and a second publish is false |
| C11 | `odin/loopops/loopops_test.odin`, `readiness_ready_keeps_warnings_advisory` | `READY` with only push missing in the mutation policy: one issue, the push issue, ready false and the refused exit code of the neighbouring tests |
| C12 | `odin/graphdoc/graphdoc_test.odin`, `one_attempt_per_call` | `grant_decide` for all 8 inputs: File only for `(true,false,false)`, Runtime only for `(false,true,true)`, 6 Invalid |
| C13 | `odin/graphmanagercli/graphmanagercli_test.odin`, `one_invocation_dispatches_once_and_only_when_confirmed` | Each old and new command spelling parses to its literal `Action`. A Session request without run and fence dispatches. Send, Replay and Retry with the same request give Wrong_Execution |
| C14 | `odin/flowplan/execution_test.odin`, `execution_recovery_and_released_handle` | The literals PAIR, REVERSED and WAVE of `odin/flowplan/replay`. In both pair plans output `yes` goes to step 1. Any other output goes to step 2. The wave gives target 1, join 2, two items and concurrency 2. Admission without the role, the dependency and the agent names that denial. Broken JSON that also names a missing parent → Invalid_Json |
| C15 | `odin/webreads/webreads_test.odin`, `joins_select_only_granted_current_records` | Status by route and observed state (Not_Read, Failed, Missing, Found same, Found changed). Environment of alpha: 503 503 409 200 200, and the second 200 shows the new revision. Executions of alpha, alpha/7 and global 7: 503 503 404 200 409 each |
| C16 | `odin/aicli/aicli_test.odin`, `test_decide_valid_run` | Codex route with `--trusted-profile`: `none low medium high xhigh max` map to `.None .Low .Medium .High .XHigh .Max`; no `--effort` gives `.Medium`; `invalid` is refused as Effort_Invalid; `--claude` with `--effort high` as Codex_Options_Invalid; both routes together are refused |
| C17 | `odin/memoryrecordcli/memoryrecordcli_test.odin`, `policy_creates_only_for_an_ambient_save` | Loop verbs x root (absent, absolute, relative) x database present, with a safe home, no links and the payload that the verb needs. Relative is Usage_Bad, or Usage_Incomplete for Retire_History. Present gives Use. Absent: Save creates; Load, Search, Tags and Related_Ids proceed as empty without creating; Metadata proceeds without creating; the other verbs are Not_Found |
| C18 | `odin/definitioncli/definitioncli_test.odin`, `history_selection_is_owned_paged_and_replaced` | Five pushed versions of `a`. Limits 1, 2 and 3, each page starting at the last version of the page before, join to `5 4 3 2 1` |
| C19 | `odin/rerunevidence/rerunevidence_test.odin`, `blocker_choice_prefers_failure_and_keeps_first_tie` | Two slots x Failure, Uncertain, Open, Revoked, Success: 25 rows. Winner by row of a: `aaaaa`, `baaaa`, `bbaaa`, `bbbaa`, `bbbb-`, where `-` means none |
| C20 | `odin/research/research_test.odin`, `admission_compares_every_field_and_the_exact_bound` | A token made by `page_cursor_token` parses back. Refused: one byte shorter, one byte longer, prefix `2.`, another byte in place of the second dot, an uppercase hex digit, a `g`, an invalid thread reference, the empty text. `page_owner_matches`: equal true, different false. `page_scope_matches` needs the same digest and an existing anchor |
| C21 | `tests/tui_list/consumer/consumer_test.odin`, `poll_reads_only_moving_rows` | `runs_refresh` marks every row stale and sets `poll_at` to 0. A fresh scan without the selected run 2 of `3 2 1` selects 1, and without the last run selects the new last. A settled, clean row is never returned by `runs_next` after a poll |
| C22 | `tests/terminal_input/consumer/consumer_test.odin`, `paste_is_bounded_and_drains_to_the_end_marker` | 1,000 pastes of 64 bytes from a fixed literal seed, without the escape byte. Every step returns None or Redraw until the end marker, and no action is started |
| C23 | `odin/voice/voice_test.odin`, `partition_independence_and_single_flush` | Five literal configurations. Samples and cuts come from a fixed seed. Whole push and cut pushes give the same segments. A sink that returns false in the middle of a push makes `detector_push` return false and is not called again |
| C24 | `odin/instances/decision/patch_test.odin`, `amend_refuses_rebinding_before_merging` | A refused amend leaves the earlier values and its output unset. An omitted label stays |
| C25 | `odin/adapter/entry_test.odin`, `test_entry_competing_refusals_keep_their_order` | Each named run of `entry.qnt` that has no literal case yet, with the existing `entry_run` and `Probe`. Likely: denial then expiry, expiry then denial, outside denial, sink, limit, stale success, HTTP code. The expected value is the `.expect` literal of the run |
| C26 | `odin/configtoml/configtoml_test.odin`, `admission_reads_only_private_single_files` | Each command on a file that is absent, valid, corrupt, too open and a link: exit code from the model, and the bytes after a refusal equal the bytes before |
| C27 | `odin/planhost/planhost_test.odin`, `test_open_fanout_projection_and_digests` | The same plan with its two branches in reverse order opens, and each branch keeps its own target |
| C28 | `odin/servicemanifest/servicemanifest_test.odin`, `decide_requires_every_condition` | Select with Discover and Read, recheck → Eligible. Recheck with Discover only → Denied. Recheck with the first grants again → Eligible. Pairs: missing scope wins over another commitment, another commitment over an external row |

## Verdict of each row

"ready" means ready for the later slice once the named table, if any, passes. "read" means that the implementer first
finds the named clause in the body of the named test. If it is there, the row is ready. If not, they
add it as a table in that test. "keep" means that the model is worth keeping.

| Model | Verdict | Table or reason |
| --- | --- | --- |
| odin/adapter/entry.qnt | ready | C25 |
| odin/aicli/aicli.qnt | read | `test_machine_refusals`: every operation in every phase |
| odin/anydoc/model.qnt | ready | C2 |
| odin/catalog/lifecycle.qnt | ready | nothing to add |
| odin/cliargs/cliargs.qnt | read | `test_exhaustive_selection`: order of item indexes |
| odin/configtoml/configtoml.qnt | ready | C26 |
| odin/containerops/model.qnt | ready | C1 |
| odin/containerregistry/model.qnt | ready | failed commit is in `interrupted_writes_keep_a_whole_snapshot` of its store |
| odin/doctorstorage/model.qnt | ready | nothing to add |
| odin/documentcli/model.qnt | read | C2 for the batch; `failures_use_only_fixed_codes_and_close_everything`: every root failure makes no converter call |
| odin/envlive/model.qnt | ready | C6 |
| odin/eventhistory/model.qnt | read | `test_window_keeps_newest`: filter before limit. A replaced source is in `test_replacement_publishes_nothing` |
| odin/eventquery/graphql_events.qnt | read | `reads_and_publication_are_single_and_confirmed`: an unconfirmed read never publishes |
| odin/eventsserve/model.qnt | ready | C5 |
| odin/eventvalidation/eventvalidation.qnt | ready | C7 |
| odin/flowgraph/flowgraph.qnt | ready | C3 |
| odin/flowplan/model.qnt | ready | C14 |
| odin/graphdoc/graphdoc.qnt | ready | C12 |
| odin/graphmanagercli/graphmanagercli.qnt | ready | C13 |
| odin/instances/patch.qnt | ready | C24 |
| odin/localweb/bootstrap.qnt | ready | B6, and `granted_reads_follow_each_commit_of_the_shared_owner` for a changed setting |
| odin/localweb/web.qnt | ready | B6 and B7 |
| odin/loopbaseline/findings.qnt | ready | nothing to add |
| odin/loopcli/loop_cli.qnt | ready | C10 |
| odin/loopops/model.qnt | ready | C11 |
| odin/memoryrecords/model.qnt | ready | `update_versions_follow_the_high_water_mark` moves the head |
| odin/meshserve/model.qnt | ready | B1 |
| odin/modelconfig/model.qnt | ready | refused listings, round trip and every store fault before the rename are tested |
| odin/modelquery/graphql_models.qnt | ready | pure predicates; the latch belongs to the replay only |
| odin/nodecatalog/model.qnt | read | `test_store_and_record_decisions`: every scope with every source |
| odin/noderun/model.qnt | ready | nothing to add |
| odin/operator/discovery.qnt | ready | nothing to add |
| odin/pdfcli/outline.qnt | ready | nothing to add |
| odin/pdfcli/pdfcli.qnt | read | `test_decide_rows` and `test_machine_rows`: each named run |
| odin/pkgregistry/acquisition.qnt | ready | A1 |
| odin/pkgregistry/removal.qnt | ready | A2 |
| odin/pkgview/model.qnt | read | `refusal_keeps_the_previous_value`: snapshot changed before commit |
| odin/planhost/model.qnt | ready | C27 |
| odin/publicconsole/publicconsole.qnt | ready | nothing to add |
| odin/publicsessions/public_sessions.qnt | ready | C4 |
| odin/quotacli/model.qnt | read | `every_provider_succeeds_with_its_own_identity`: another provider's source is refused |
| odin/runhost/library.qnt | keep | park, crash, ambiguous and derive runs are recovery over several stored states |
| odin/runhost/profile_authority.qnt | ready | C9 |
| odin/runhost/profile_history.qnt | ready | exhaustive test; the nine stores stay in `tests/launch_profiles/history_check.py` |
| odin/runhost/prompt_turns.qnt | ready | A6 |
| odin/runhost/repair.qnt | keep | receipt one behind the journal, failed publish and retry are crash recovery |
| odin/runhost/session_events.qnt | ready | C8 |
| odin/searchcli/model.qnt | ready | B9 |
| odin/serviceclient/submit/model.qnt | ready | A5 and the process journeys; `Submit.lean` stays |
| odin/servicemanifest/service_manifest.qnt | ready | C28 |
| odin/sessiondiff/sessiondiff.qnt | keep | files that change between two passes under a writer are reached only through the replay |
| odin/sessiondirectory/session_directory.qnt | ready | unknown cursor and limit 0 are in `filters_apply_before_the_limit_and_cursors_are_exclusive` |
| odin/sessionreport/log_events.qnt | read | `activity_retry_freezes_bytes_and_replacement_takes_no_time` in runhost: a replaced attempt drops pending events |
| odin/sessionreport/session_reports.qnt | ready | nothing to add |
| odin/sessionview/session_activity.qnt | read | `activity_gap_loss_and_stale_events_add_no_time`: a failed append shows no time after reopen |
| odin/specialistcatalog/model.qnt | ready | B10 |
| odin/taskhandover/task_handover.qnt | ready | B11 |
| odin/tuicontrol/runs.qnt | ready | C21 |
| odin/voice/model.qnt | ready | C23 |
| odin/webreads/reads.qnt | ready | C15 |
| odin/workflowcli/transfer.qnt | ready | nothing to add |
| odin/workflowcli/workflowcli.qnt | ready | B3 |
| odin/workflowcopy/report.qnt | read | `documents_copy_closes_the_owner_before_output`: refused selection with a retained owner |
| odin/workflowregister/model.qnt | ready | B4 and B5 |
| odin/workplan/model.qnt | ready | B2 |
| tests/codex_route/Selection.qnt | ready | C16 |
| tests/definition_cli/DefinitionCli.qnt | ready | C18 |
| tests/definition_history/DefinitionHistory.qnt | ready | A3; denied and damaged reads stay in the contract tests |
| tests/durable_window/clock.qnt | ready | nothing to add |
| tests/event_schedules/preview.qnt | read | `tests/event_schedules/check.py`: both flags in front of, between and after the cancel operands |
| tests/graphql_catalog_roots/model.qnt | read | `registry_refusals_never_reach_the_host`: the refusals of `refusal_run` |
| tests/graphql_public_catalog/public_catalog.qnt | read | `public_catalog_auto_prefers_project_and_origin_pins`: the runs scope, revision and grant |
| tests/graphql_runtime_catalog/runtime_catalog.qnt | keep | collision, sibling, removal, switch and fence runs move several stored states |
| tests/graphql_web_host/graphql.qnt | ready | B6 and B8 |
| tests/instance_graphql_legacy/legacy.qnt | ready | B12 |
| tests/memory_defaults/defaults.qnt | ready | C17 |
| tests/rerun_blocker/Blocker.qnt | ready | C19 |
| tests/research/page.qnt | ready | C20 |
| tests/root_result/RootResult.qnt | ready | nothing to add |
| tests/session_commands/session_commands.qnt | ready | A4; effects stay in `tests/session_commands/check.py` and `journeys.py` |
| tests/standalone_profiles/Select.qnt | read | `selection_needs_exactly_one_eligible_offer_and_one_node`: each of the 13 variants |
| tests/task_command/TaskCommand.qnt | read | `run_rerun_close_and_recovery_are_guarded`: an answer alone never starts a run |
| tests/task_reconcile/TaskReconcile.qnt | ready | nothing to add |
| tests/terminal_input/Input.qnt | ready | C22 |
| tests/usage_route/UsageRoute.qnt | read | `settlement_presence_and_redelivery`: verified, cancelled and commit each alone wrong leaves no row |
| tests/workflow_description/EffectiveValidation.qnt | read | `refusals_follow_the_guard_order`: each false flag of guards 1 to 14 |
| tests/workflow_description/WorkflowDescription.qnt | read | same test: caller, scope, inactive, damaged and unknown node in this order |
| tests/workflow_manifest/model.qnt | ready | nothing to add |
| tests/workflow_usage/WorkflowUsage.qnt | read | `tests/workflow_usage/native/usage_test.odin`: cancelled, failed, drained and defect never publish |

### Left out by decision of the owner

Ten REPLACE rows stay models: odin/runtimesession/runtimesession.qnt and the rows that
`models.md` ties to that shared machine (odin/diffgraph/diffgraph.qnt,
odin/loopviews/loopviews.qnt, odin/sessionsnapshot/graphql_session_snapshot.qnt,
odin/sessionview/graphql_session_views.qnt, odin/workdetail/workdetail.qnt,
odin/workgraph/workgraph.qnt), and odin/websettings/model.qnt,
odin/loopbaseline/baseline.qnt and odin/instances/model.qnt. The other named exclusions
(localconfig/owner, eventschedules/schedules, tests/protocol_routes/Route,
pdfinspect/publish, pkgpublish, workboard/board_ops) already have another class.
No test is added for any of them.

## Files

Change only:

- the test files named under "Tables to add", and a test file of a "read" row when its clause is missing
- `covered.md` in the notes folder (new, not in the repository)
- this document, only if the implementation shows that a statement in it is wrong

No new file in the repository. No production file unless a defect is found.

### `covered.md`

First a line with the base commit and the commands that ran. Then one table with 99 rows in the order of
`models.md`:

`| model | ready | covered by | added | only the model checks |`

- `ready`: `yes`, `no` or `keep`. `no` names the missing test in the last column. The ten rows above are `keep, owner`.
- `covered by`: package and test names, for example `sessioncli.only_an_admitted_finished_session_is_reported (order tables)`.
- `added`: the procedure added by this slice, or `-`.
- `only the model checks`: for example bookkeeping of the replay, a latch in the host, or
  combinations of steps that no test walks. Write `nothing` only after reading the invariant.

Last a list: names of host tests that read a trace of a model. The later slice must change these tests before it
deletes the model. Known ones are `test_entry_traces_replay_and_reject_mutants` (`odin/adapter/entry_test.odin:646`) and
`receipt_repair_trace_replay` (`odin/runhost/receipt_repair_test.odin:81`).

## Task `verify:check-modes`

The task exists (`mise.toml:359`) and `[tasks.test]` already depends on it. It stays exactly:

```toml
[tasks."verify:check-modes"]
description = "Check optimization modes and deliberate fault guards in check commands and tasks"
run = [
  "python -B tests/check_modes/test_control_rule.py",
  "python -B scripts/verify_check_modes.py",
]
```

This slice adds no task, mode or control.

## Acceptance

1. `git diff --name-only` lists only test files, this document and repaired production files.
2. The list of `@(test)` names before and after is equal.
3. The prebuild type check, `verify:check-modes`, `verify:packages` and the safety check pass.
4. Each changed package passes its ordinary tests once with `-vet -o:none`,
   `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, `ODIN_TEST_THREADS=1` and the count that its task expects.
5. The controls below fail for the stated reason.
6. `covered.md` has 99 rows and no `yes` without a named test.

### Mutation controls

They are run once by hand and recorded in the report. They are not added to a script. The first two use
faults that the source already has, so nothing is edited. The others edit a private copy.

| Control | Must fail in |
| --- | --- |
| `-define:DEFINITION_MUTANT=cursor_membership` on `odin/definitionedit` | A3: retained is true only for version 3 |
| `-define:TASKHANDOVER_MUTANT=scope` on `odin/taskhandover` | B11: root_device and root_inode rows |
| copy: `current_generation` without `ticket != 0` | A1: `(0,0)` and the count 3 |
| copy: `sessioncli.admission` checks `locked` before `retirement` | A4: retired with locked. The old tests still pass |
| copy: `admit_serve` checks `socket_valid` before `has_listen` | B1: no listen with invalid socket. The old cases still pass |
| copy: `submit_first_write` without the `pin_live` check | A5: changed pin |

"The old tests still pass" is part of the evidence. Show it by running the copy once with the call of the new
table removed.

## Left open

- No model, replay or proof is removed. Four rows are kept with a reason: `library`, `repair`, `sessiondiff` and
  `runtime_catalog`. The owner can overrule this.
- The saved form of `submit` has no package test for the moment between ticket check and write. The process
  journeys with real peers cover it.
- A change of the grant between capture and publish of `noko search` is tested as a decision (B9), not with two
  processes on a real store.
- `mise run test`, the release modes and the models were not run for this design. They belong to stage 4.

## Gekko gaps

None. This is no UI slice.

## Duplicates in Emaki and Bukko

None. The slice adds tests of Noko decisions only.

## Implementation instructions

1. Read `.agents/odin-safety/GUIDE.md` and `models.md`. Save the sorted list of `@(test)` names of `odin` and
   `tests` in `$TMPDIR`.
2. Create one test directory on the internal disk: `run=$(cd "$(mktemp -d /private/tmp/noko-mt.XXXXXX)" && pwd -P)`.
   Use it as TMPDIR, TMP and TEMP of every test command and remove it at the end. Build output may
   stay in the given `$TMPDIR`.
3. Write A1 to A6 in this order. For each: write the private procedure below its host test, and call it in the last line of
   the host. Mark it `@(private = "file")`. Take expected values from this document and compare them with the
   model. If they differ, the model and the contract document decide, and you correct this document.
4. Run the prebuild type check after each file. Do not use `odin test` to find compile errors.
5. Write B1 to B12, then C1 to C28. Find the host with `rg -n '<host>' odin tests`. If a host or a literal differs from this document, keep the intent of
   the table and name the difference in the report.
6. Go through the 21 "read" rows. Open the model clause and the test body. Write down the line that covers it, or
   add the smallest table to that test.
7. Confirm that no `@(test)` was added: compare the list with step 1.
8. Run the tests of each changed package once, in a fresh directory below `$run` that contains an empty
   `.raven`:
   `odin test <absolute package> -vet -o:none -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:<file>`.
   For `odin/runhost` select the hosts of A6, C8 and C9 with `ODIN_TEST_NAMES`. Take extra defines and
   library setup (`build:hako-sqlite`) from the task that runs the package. Run at most two builds at a time. Keep the logs.
9. If a table fails against production, decide from the contract document which side is wrong. Repair production
   with the smallest change only when it is wrong, and add the defect to the report.
10. Run the two `-define` controls. For the copies: `mkdir "$TMPDIR/mut"`, `cp -cR odin "$TMPDIR/mut/odin"`,
    `ln -s "$PWD/vendor" "$TMPDIR/mut/vendor"`, and edit only the copy. Record the failing message of each control.
    Remove the copy.
11. Run `mise run verify:check-modes`, `mise run verify:packages` and the safety check with the base commit.
12. Write `covered.md` in the notes folder with 99 rows.
13. Report: tests run with exit status and log path, the control results, defects found, the slowest three tables,
    the rows with `no`, and everything that was not run.
