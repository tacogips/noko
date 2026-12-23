# Board prerequisites and deliverable history

First design for independent Neon review. Implementation awaits approval.
At `8560d038ebfcf7971d94c6167eb06e472727e064`, the inputs are
`git show HEAD:PATH`, the integrated side and all 18 edits indexed in
`ODIN-HANDOFF-conflicts-index.md`. Keep nkworkedges and apply both deliveryrefs and
taskedges to operator.odin, operator_test.odin and workcli/parse.odin.
Their markers show only deliveryrefs. Preserve clean hunks and every
earlier test name, assertion, negative case and call site.

## State and authority

Compose [board state](noko-board-state-integration.md), [work tree](noko-work-tree.md)
and [deliverables](noko-work-deliverables.md) with the following wire and
ordinal choices. A successful board change advances version once and
preserves unrelated state. Check expected version even for no-ops.
Refusal leaves state and committed bytes unchanged. Keep locked reload,
directory binding, atomic publication, sync and readback. Resolve
`Indeterminate` by locked reopen before retry.

* Keep placement, Link, Dependency and External distinct. Unlink removes
  just the directed link without reusing IDs. Depend and undepend change
  only sorted `State.deps` and board version, even for managed endpoints.
  Require distinct same-topic Task endpoints. Reject duplicates, cycles,
  absent removals and overflow. Return sorted direct IDs and distinct
  reachable non-Done blockers, traversing Done nodes. Cancelled blocks.
* Validate the whole graph before strict reads and edits. Tree walks
  placements breadth first through depth zero to `MAX_ROWS - 1` in existing
  child order. Emit each node once at minimum distance, every traversed
  edge with position and primary flag, and truncation for suppressed edges.
  Preserve diagnostic list, lanes, detail, filters and handover inspection.
* Apply `dependency_gate` before mutation after existing checks for Todo,
  In_Progress, Done and signed Assign, Retry, Supersede, Reopen and Accept.
  Unblock requires Blocked and exact revision through the status path.
  Guard both managed and running attempt tasks. Gate fresh numeric Take
  and Finish at their status changes through `Attempt_Result.board`.
  Preserve Beat, authenticated receipt replay, delivery, rejection and
  cancellation. Never rejudge history against later edges.
* Retain delegation scope, graph, policy and commit time checks, claim
  transfer, signed sessions, run then board lock order, single settlement
  and managed/attempt exclusion. Preserve signed bytes and digest domains.
  Keep `workboard` pure. Clone, digest and release ordered pairs alongside
  every existing table. Check reserves and appends, unwind partial owners
  and release workview results before borrowed snapshot text expires.
* Keep typed validation and projection in `workdeliverables`. Its Hako
  SQLite store reloads through the public board store under the same lock.
  Require confirmed Accepted and Done, matching directory, nonce, topic,
  task, revision, generation, attempt, Deliver and Accept head. Record
  requires current version and exact signed payload bytes. Preserve
  immutable sequence, idempotent repeats, scoped pages and verified
  export only. Edge edits leave associations current. Reopen retires
  them without erasure. No deliverable action edits the board.

## One canonical image

Select the existing image ignoring deps. With no pairs write exactly
that image, including after the last removal. Preserve NKWB0001 plain,
NKWB0002 managed, NKWB0003 delegated, NKWB0005 sessions and NKWB0006
attempts with all five kinds. NKWB0004 wraps only tags 1–3 and NKWB0007
only 5–6, once, for nonempty externals. Attempts take precedence over
sessions. Preserve both delegation cases and validate signed history
before attempts.

For nonempty deps use exactly one row below. Integers are little endian.
Keep NKWB0009 unknown for the existing negative fixture.

| Selected image | New magic | Bytes after magic |
| --- | --- | --- |
| NKWB0001 | NKWB0008 | Original body without magic, then pairs |
| NKWB0002 | NKWB0010 | Original body without magic, then pairs |
| NKWB0003 through NKWB0007 | NKWB0011 | u32 image length, complete selected image including magic, then pairs |

Pairs are a u32 count in 1..`MAX_DEPS` (4096) and strictly increasing
nonzero (task, required) u64 tuples. Use named tags and sizes. Parse
the first two bodies to their exact cursor. For NKWB0011 dispatch once
to the legacy reader restricted to the listed formats. Require canonical
selection, matching tags, kinds and lengths, exact inner and outer EOF.
No nested dependency envelope, draft fallback or suffix on old magic.
Public encode/decode admit only plain or external-over-plain with or
without pairs. Never downgrade private images, including attempt kind zero.

Check total `MAX_IMAGE`, remaining bytes, counts and arithmetic before
conversion, slicing, reserve or allocation. Include framing exactly once
in size and require final offset equality. Reject malformed wire as
`Corrupt`. Preserve structurally valid graph anomalies for diagnostics.
Dangling, wrong-kind, foreign or cyclic prerequisites fail strict reads
and edits with `Corrupt_Graph` and no partial output.

## CLI and discovery

Keep all 119 IDs through `noko.worker.inspect` at 118. Append these
`noko.work.` suffixes to Operation and TABLE using the supplied entries.
All return Report and read the store. Only writers add Writes_Store and
Store_Write. Reads have grant None. None launch, listen or read local files.

| Ordinals | Group | Actions in order | Writers |
| --- | --- | --- | --- |
| 119–121 | Handover | deliverable-record, deliverable-list, deliverable-verify | record |
| 122–127 | Work | tree, dependencies, unlink, depend, undepend, unblock | last four |

Keep separate Deliverable_Op dispatch and typed workplan requests.
Retain board selectors and usage errors alongside Missing_Fence and
Invalid_Digest. Append the six dependency reasons after Conflict and
map all slugs, outcomes and versions. Check arity, depth, topic and
both endpoints, exact local grants and expected version. Keep full long
names in parsing, offline group and action help, examples and execution.
Preserve board spelling, serve, platform refusals, text and JSON, exit
codes and export exclusivity. Use public imports and admit before IO.

## Acceptance after approval

1. Extend operator_test.odin, rerun_test.odin and tests/operator_consumer/main.odin
   with independent ordered references. Derive tail offsets from group
   lengths. Pin old boundaries, both new ranges, uniqueness and total 128.
   Keep `work_tree_entries_are_scoped_and_grant_only_edits` and every
   `every_edit_dispatches_its_own_command` case. Extend operator/tests/check.py
   after the 119 prefix check with exact rows, rendered index, executable
   usage, examples, help, effects and refusal checks.
2. Set `COUNT = 128` in discovery.qnt. Extend IDS, membership, safe,
   group, grant, effects, result and visible bounds. Scope the Worker
   implication to 115–118. Pin all nine new rows without wildcards.
   Require named lookup and select witnesses per row and both new scope
   checks in operator/tests/quint_check.py. Keep near misses
   and invalid_index_run. Check 118, newly valid 119 and 120, last 127
   and misses at -1, 128 and 129. Update replay/main.odin boundaries
   and compare production observables after init and each step.
3. Change only dependency magic literals in tests/worktree/check.py and
   tests/worktree/consumer/main.odin. Add `#+test` and `@(test)` cases in
   `odin/workboard/store/dependency_history_test.odin`. Compare independent
   fixtures, reopen, clone, digest, byte round trips and last-edge removal
   across every base, kind and external combination. Combine delegation,
   session, external links, prerequisites and a separate live then settled
   attempt. Exercise blocked starts and finishes, Done bridges, signed
   acceptance, exact retry and unrelated writes. Check deliverable history
   across edge edits and reopen through real CLI paths.
4. Reject every proper prefix, trailing bytes, swapped tags, wrong kinds,
   nested or redundant forms, empty or excessive counts, zero, duplicate
   or unordered pairs, damaged history, foreign bindings and public access
   to private forms. Inject allocation and publication failures. Compare
   prior bytes, version and digest on refusal and check cleanup.
5. Verification owns the unchanged source and manifest checks, 42 preflight
   checks, 23 serial tasks and both memory-tracked modes, none and speed.
   Exercise new store tests through verify:board-links. Keep the separate
   two-test joint_board_image_roundtrip and
   joint_board_image_reject run intact. Retain Lean readiness and accepted
   history proofs, bounded Quint production replay and independent mutant
   mismatches. Native checks cover codec, IO and allocation separately.
   Require terminal status and complete log path per foreground command.

Limit edits to conflicts, direct board glue, discovery references and
named tests. Freeze task definitions, index, handoffs, vendor, SQLite,
Hako, Miko, odin-graphql and storage doctor. Use isolated offline fixtures.
Neon reviews the whole candidate for correctness, omissions, unexplained
constants and readability. Approval and verification remain open.
