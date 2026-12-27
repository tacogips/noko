# odin/workboard

R5 workboard and topic store: storage and pure domain only. The reviewed design is
`impl-plans/noko-board/design.md`; this file maps each required behavior to the code and
the test that proves it. All Rust references are revision `a5e62e1`.

## Packages

| Package | Role |
| --- | --- |
| `odin/workboard` | Pure typed commands, validation, candidate application and queries. No filesystem, environment, clock, foreign import or host dependency. |
| `odin/workboard/store` | Private Darwin descriptors, image codec, writer lock, stage and atomic publication. |
| `odin/workboard/replay` | Quint trace replay against real stores (fresh-handle comparisons). |
| `tests/workboard/consumer` | Separate package using only the public API on real private directories. |
| `tests/workboard/negative` | Wrong-identifier compile failures with a typed companion. |

Gate: `mise run --jobs 1 verify:packages`, then `mise run --jobs 1 verify:workboard`
(`tests/workboard/check.py`). Logs and manifest land under `.raven/workboard-check.*`.

## Evidence map

| Behavior | Historical source | Implementation | Evidence |
| --- | --- | --- | --- |
| Distinct bounded `Task_ID`, `Comment_ID`, `Link_ID`, `Topic_ID`; text 1–4096 bytes; 4096 rows; 64 MiB image | tree.rs, p7 plan §1 | `types.odin`, `ids.odin`, `store/codec.odin` | `topic_ids_are_bounded_and_canonical`, consumer `case_limits`, `tests/workboard/negative/*` |
| Missing topic read creates nothing; `MissingTopic` vs `NoAnchor` | cli_board.rs 229–end | `topic_lookup`, store `load` (absent file is version zero) | `missing_topic_read_creates_nothing`, consumer `case_missing_read` (directory stays empty) |
| First create registers topic and anchor; second reuses it | cli_board.rs 51–86 | `do_create` | `create_registers_and_reuses_anchor`, `case_roundtrip` |
| Parent validity, cycle over every edge, topic ownership | cli_board.rs 88–113, tree.rs | `check_parent`, `reaches_up`, `graph_ok` | `cycle_through_secondary_edge_is_rejected`, `case_hierarchy`, Lean `acyclic_cons`, `cycle_if_reaches` |
| 20 location cap, duplicate no-op at capacity, primary election, unplace | cli_board.rs 88–113 | `do_locate`, `do_move`, `do_unlocate`, `elect` | `location_cap_primary_and_unplace`, `case_hierarchy`, Lean `addLoc_*` |
| Stable child order, eleven lanes in canonical order and spelling | board.rs, cli_board.rs 154–181 | `children`, `board`, `status_names` | `children_follow_placement_order`, `board_has_all_lanes_in_order`, `case_ordering`, Lean `lane_*` |
| Corrupt hierarchy: bounded list/detail/grouped lanes, anomalies, indents, no edits | tui4_task_hierarchy.rs | `analyze`, `lanes`, `detail` | `corrupt_hierarchy_reads_are_bounded_and_flagged`, `case_corrupt_graph` |
| Status policy, stale task revision, fenced lanes | cli_board.rs 115–132, 202–227; autonomous_review.rs | `transition_allowed`, `do_status` | `status_policy`, `case_roundtrip` (forged approval, terminal escape) |
| Links directed, scoped, acyclic | comments.rs | `do_link`, `link_reaches` | `links_comments_and_single_promotion` |
| Promotion once, also after reopen; no partial change | cli_board.rs 134–152 | `do_promote` | `case_promotion`, Lean `run_keeps`, `promote_at_most_once`, Quint `reopen_promote_run` |
| Expected version, atomic durable edit, two writers | p5 plan T1 | store `apply`, `publish` | `case_stale_writers`, Lean `stale_preserves`, Quint `stale_run` |
| Fault cuts at every publication boundary | p5 plan §3 | `Store.cut`, `publish` | `case_faults` (seven cuts, fresh reads), Quint `fault_pre_run`, `fault_post_run` |
| File ownership and privacy | design.md | `open`, `file_ok`, `dir_ok`, `acl_private` | `case_unsafe` (mode, symlink, hard link, loose directory, truncations, trailing bytes, schema) |
| Allocation failure, leaks, bad memory | design.md | every proc takes the caller allocator | `case_allocation_failure`, tracking allocator in consumer, `ODIN_TEST_FAIL_ON_BAD_MEMORY` unit runs |

## Model and negative controls

`model.qnt` has two topics, three task slots, two locations per task and one comment, with
stale, cycle, promotion, fault and reopen actions and named `_run` witnesses for every
success and rejection. `replay/main.odin` drives the real store per action and compares
every field, counter, version, edge, comment, child order and lane indent (the order oracle
is computed from the expected model, never from the implementation), re-reading the files
through a fresh handle after each step.

Seeded defects are compile-time (`WORKBOARD_MUTANT`, empty in production):
`stale_bypass`, `secondary_cycle`, `lost_promotion`, `reverse_order`. `check.py` requires
each to fail its unit test and its specific replay comparison, shrinks the failing trace
with `.raven/raven quint shrink TRACE NEW_FILE --runner BIN` using the failing replay
executable as BIN, and requires the clean build to pass it.

## Integration status

The local operator path is written, not yet run: `noko work` (`odin/workcli`, planned by
`odin/workplan`, projected by `odin/workview`) uses this package and `store` as its only
authority. Its design is `impl-plans/noko-work-cli/design.md`, worked journeys are in
`impl-plans/noko-work-cli/worked-examples.md`, and its gate is `mise run --jobs 1
verify:work-operator`. Workboard tests and `verify:workboard` are unchanged. Result
status is recorded here only after that gate passes.

## Open integration (not part of this slice)

TUI rendering; API authorization; worker handback
and attempt/evidence fencing against superseded completion; autonomous review lanes
(`Proposed`, `PendingReview`, `ApprovedForMerge`, `VerifyingIntegration` stay reserved
to fenced workflows). No service, provider, schedule or shared state is touched here.
