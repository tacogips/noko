# Live manager, web and board assembly

First design at `8560d038`, approved by the independent design review.

The 845-path assembly has one handoff conflict in `odin/cmd/noko/main.odin`.
Against HEAD, the joint services entry already includes the web and board
routes and the manager patch's fourteen selectors. Keep its single dispatch,
catalog help and lifecycle owner for activation. Carry forward the manager
patch's early refusal without adding a second scan that dispatches hosts.

## One owner before effects

Only exact `workflow serve` classifies the borrowed tail. Use the existing
[selection table](noko-serve-selection.md) and `serve_token` for all twenty
leading words and both modifiers. Decide once with `serve_select`. Pass the
unchanged tail to one exact parser or refuse. Never retry another owner.
An incomplete sole `--managed` or `--manager` reaches its own usage exit.
Managed grants use bare catalog or runtime. Manager read needs no revision,
send, replay and retry require one. Directory requires `--store ROOT --once`.
Keep GraphQL runtime queries, launch, typed execution and typed rerun distinct.

Match whole arguments everywhere, including dependency IDs, grants and help.
Reject duplicate, nonleading and competing selectors in any order. Allow
nested words only when the complete owner grammar parses. Counting from zero,
managed catalog and runtime require `--generation` at 6 and 9 respectively.
`--generation G --runtime N --store ROOT` requires runtime at 2 and permits
`--console PROFILE` at 6. Only configuration admits `--profiles` at 1.
Name these positions by grammar. Preserve file help and `flowapi.route_ex`,
ordinary IDs and paths such as `./--manager`. Never scan document contents.

Refusal returns 2, empty stdout and fixed stderr without echo. Mixed or
misplaced rerun or lineage wins, then unified configuration, then leading
managed, directory, activity, loop views or manager. Next use presence of
catalog, configuration profiles, then configuration admin, then leading
owner including console, else file usage. No stdin read, key or store access,
lock, bind, launch or write beyond the diagnostic.

**Open compatibility conflict.** For `--runtime N --store ROOT --once --session-directory`,
`tests/manager_control/check.py` requires directory usage while
`tests/serve_selection/check.py` and `tests/session_directory/check.py`
require runtime usage for that form. Manager also gives catalog precedence
over leading manager. Keep joint precedence as requested. Exact stderr cannot
satisfy both contracts. The frozen tests need independent reconciliation
before acceptance. Never branch on fixtures or suppress failures.

## Other command boundaries

Keep selectors local to their command. Preserve `workflow manager`, session
list/latest and handover, events list/replies, mesh, service records and
serve, instance, worker, live environment and storage doctor. Keep both
`graphql` and `gql` for session, inspect-session, workflow-session,
session-health and session-progress. Preserve unrelated messages and reasons
even when they equal a selector.

Top-level `serve` stays with webcli. Retain [web admission](noko-web-integration.md)
once per request, console reads, instance actions, editor and worker settings
with their own profile, origin, CSRF, generation and write checks before effects.
Keep `board` on board_main, `work serve` on its list host and topic reviews
on delegation. Keep task takeover and `serve --attempts` ahead of packet
parsing, including legitimate task generation options. Preserve board
dependencies, deliverable history and version fences. Use public imports
and leave resource cleanup with each owner.

## Acceptance after approval

* Add `#+test` cases in `odin/cmd/noko/live_owner_test.odin` against production
  selection, diagnostics and parsers with independent expectations. Exercise
  every ordered pair and repeat, insertion at every position, malformed and
  complete nested forms, help, missing operands, file paths and grant values.
  Check rerun and lineage separately from rerun-session.
* Exercise both real binaries with isolated offline fixtures. Check exact
  streams, status, unread stdin, unchanged stores and absent roots staying
  absent. Pair refusals with successful manager reads and revisioned writes,
  directory reads, query and launch, activation, web and worker operations,
  and work, board and task aliases including cross-owner refusals.
* Verification owns the inventory and source checks, 84 preflights and 70
  targets. Preserve every test and task, pins, SQLite, Hako, Miko and real
  odin-graphql. Retain Lean proofs, Quint checks, production replay and
  independent failure controls. Require memory tracking and bad-memory
  failures in none and speed. Record complete log paths and final exit codes.
  Require independent final review of the whole candidate.
