# R5 work hierarchy and readiness

Design review approved this document. The implementation is written.
No compiler, Lean, Quint or test run has verified it yet.
The gate is `mise run verify:work-tree` and is run by the verification step.

The Lean file proves a rank certificate for walks and closure of the visited set.
It does not prove that every acyclic graph has a rank.
Executable examples cover the empty graph, a Done bridge and a shared prerequisite.
Quint and the production replay cover the whole transition model.

## Evidence and scope

At Noko `a5e62e1`, `tree.rs` checks every placement for cycles and elects a
replacement primary. `board.rs` orders children by position, latest update
and ID. It checks revision on status changes and limits autonomous unblock.
`links.rs` stores targets by kind. It supplies no prerequisite rule.
`guard_coordinator.rs` records evidence before acting on a guard violation.
Keep signed decisions and evidence in the existing handover path.
The dependency policy below is new local behavior.

## Operator contract

Use the real `noko work` route. Require one private store and canonical topic.
Resolve every ID in that snapshot and topic. Never follow a reference into
another topic or open a second store. IDs are local to the selected board.
Keep current missing, foreign scope and missing anchor outcomes.

| Action and positional arguments | Effect |
| --- | --- |
| `tree ROOT DEPTH` | Read the root and its bounded placement graph |
| `dependencies TASK` | Read direct prerequisites, transitive blockers and readiness |
| `unlink FROM TO` | Remove exactly the directed generic link |
| `depend TASK REQUIRED` | Add a direct prerequisite between two Task items |
| `undepend TASK REQUIRED` | Remove exactly that prerequisite |
| `unblock TASK REVISION` | Request Blocked to Todo through the existing status decision |

Reads need no write grant. Each edit needs the exact local operation grant,
`--write` and `--expected` board version. Use existing strict argument rules,
offline help, operator examples, exit codes and text and JSON envelopes.
Report the snapshot version. Preserve old action ordinals and output shapes.

### Placement

Reuse create, move, locate and unlocate. Keep at most 20 distinct parents,
one primary when placed and none when detached. Topics stay roots.
Preserve primary election and duplicate locate at capacity. Reject self
edges and cycles through any combination of primary and secondary parents.

Accept canonical decimal depth from zero through `MAX_ROWS - 1` (4095).
Walk breadth first from depth zero. Expand each node once below the limit.
Use existing child order by ascending position, descending edit version,
then ascending ID. Emit each item once at minimum distance with its status
and revision. Emit every traversed parent-child edge with position and
primary flag, even for a previously seen child. Mark truncation if the
depth limit suppresses outgoing edges. Bound storage by tasks and locations,
never by path count. Validate the full graph before applying any depth cut.

### Dependencies

Keep placement, directed generic links and directed prerequisites in three
independent acyclic graphs. A pair may occur in more than one graph.
Reject duplicate additions, self edges and reverse reachability within
the relevant link relation. Reject a missing removal without changing state.
Keep surviving link IDs and order. Never rewind `next_link`.

For task A, follow only explicit edges from dependent to prerequisite.
Blockers are all distinct reachable prerequisites whose status differs
from Done. Traverse through Done nodes too. Cancelled still blocks.
Return direct IDs and blocker IDs separately in ascending order.
Dependency readiness means the blocker set is empty. It grants no authority
and says nothing about legal status transitions. Recompute from one snapshot
after every change. Removal never changes status or removes an indirect path.

Use the same predicate for unblock, ordinary status into Todo, In Progress
or Done, and signed assign, retry, supersede, reopen and accept. Reject
otherwise valid blocked requests with `unsatisfied_dependency`. Preserve
cancellation, delivery and review rejection. Unblock requires Blocked and
the exact revision. It cannot change managed tasks. Keep the original
status route subject to the same checks.

Treat dependency edits as board metadata under their own grants. Like links
they advance only the board version, including for managed endpoints.
They cannot edit signed history or task content. Readiness is checked at
transition time. A later prerequisite change or signed reopen can block
future actions through a Done intermediate. Never rewrite past decisions,
invalidate historical replay using today's graph or auto-assign work.

## Ownership and failures

- Extend pure `odin/workboard` with typed commands, a bounded prerequisite
  table and shared iterative validation, projection and admission procedures.
  Reuse task lookup and child ordering. Keep scratch private. Check size
  arithmetic and every allocation. Release scratch on all exits. Clone,
  compare, fingerprint and release the new state with its owner. Return
  caller-allocated results with explicit release. Copy retained data before
  releasing a snapshot, argv or trace row.
- Keep grants and scoped requests in `odin/workplan`, projection formatting
  in `odin/workview` and `odin/workcli`, and help in `odin/operator`.
  The host calls the same production decisions as direct consumers.
- Keep locking, codec and atomic publication in `odin/workboard/store`.
  Read `NKWB0001` and managed `NKWB0002` as empty dependency sets.
  Preserve those encodings when empty. For nonempty sets propose distinct
  unmanaged and managed magics `NKWB0003` and `NKWB0004`. Keep the matching
  old body and append a bounded u32 count and strictly sorted unique pairs
  of u64 task IDs in codec byte order. Cap at 4096 pairs and 64 MiB total.
  Keep managed decoding private and validate binding and history as today.
  Reject unknown formats, invalid counts, truncation and trailing bytes.
  No read migration, side file, Hako change or dependency update.

Strict tree and dependency reads fail with nonzero exit, `corrupt_graph`
and no partial view for malformed graphs. Check dangling and foreign edges,
invalid primaries, duplicates and cycles even outside the requested walk.
Keep codec corruption distinct. Preserve bounded diagnostic list, lanes and
show with existing anomaly flags and handover inspection. Never treat
malformed input or allocation failure as ready.

Under the writer lock reload and check expected version even for no-ops.
Recheck scope, graph integrity and applicable revision, signature, store,
generation, attempt, history and evidence fences before publication.
Apply guards in the domain too. A changed command increments board version
once. Status and signed changes retain their revision and edit version rules.
Reject overflow. Preserve state and disk on rejection or pre-rename failure.
Keep post-rename uncertainty indeterminate and inspect on reopen before retry.

## Acceptance after approval

1. Add `verify:work-tree` to `mise.toml` and the test aggregate.
   Follow `tests/workoperator` with real debug and `-o:speed` CLI processes.
   Compare exits, stderr, text, JSON, versions and fresh-process snapshots.
   Exercise help without storage, malformed arguments, wrong grants,
   stale versions and revisions, two competing writers and foreign endpoints.
2. Build a diamond with a shared child and grandchild. Add a shorter path.
   Check depths zero, one, maximum and excess, edge order, secondary cycles,
   20 versus 21 parents, primary removal and detached roots. Forge missing
   parents, duplicate primaries and cycles beyond the cut. Retain the
   existing diagnostic read cases beside the failing strict reads.
3. Reopen both old formats. Link A to unfinished B and still assign A.
   Add the same prerequisite and prove unlink leaves it blocking.
   Test the converse, reverse removal, ID gaps, duplicate and absent edges.
   Make A require Done B and B require open C. Check blocked status,
   unblock, signed assignment and acceptance with otherwise current inputs.
   Remove one of two paths to C, then the last. Repeat by finishing C and
   reopening it. Check cancelled leaves, signed retries, stale signatures,
   managed bypass, unchanged history on refusal and both new formats.
4. Use a separate Odin consumer with checked allocation and injected failures.
   Test clone and release, full tables, damaged images, rollback and uncertain
   publication. Check wrong ID types against a compiling control. Run
   `deps.py` with existing workboard, store and host exclusions. Require
   the consumer to import the public domain without store, CLI or providers.
5. Run a pinned Lean proof beside the workboard proofs. For a finite DAG
   prove that a bounded frontier walk with a visited set returns ready iff
   every positive-length reachable prerequisite is Done. Justify the
   vertex bound by simple paths. Include executable empty and Done-bridge
   examples. Allow no proof holes or new axioms. This covers the mathematical
   decision only. Check native storage and authorization separately.
6. Model small boards independently in Quint. Record init and all action
   inputs. Require deterministic named witnesses for the diamond, depth cut,
   stale and foreign edits, cycle, Done bridge, removals and guarded actions.
   Replay pinned seeded traces and witnesses through production decisions.
   Compare actual reasons, changed flags, versions, edges, rows, blockers
   and statuses at every step. Require specific mismatches for direct-only,
   generic-as-blocker, primary-only, wrong removal, stale bypass and skipped
   acceptance guard mutants. Compilation failure cannot count as detection.

## Integration handoff

Use pinned mise tools offline. Fail on missing prerequisites or incomplete
evidence. Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing
HOME. Use `mktemp -d "$root/run.XXXXXXXX"` for synthetic private stores,
disposable identities, HOME, TMPDIR, TMP and TEMP. Clean only that run.
Separate build outputs, traces and complete logs under unique `.raven`
paths. Keep only minimized confirmed regressions under tests. Use no live
credentials, providers, personal workspaces, UI or external services.
No network is needed for this gate. Leave GraphQL, transport, search,
accounts and other lanes unchanged.

After implementation the verification node records exit status and full log
path for each foreground command.

```sh
git diff --check HEAD
mise run --jobs 1 verify:work-tree ::: verify:workboard ::: verify:work-operator
```

The coordinator runs `mise run test` on integrated sources. Keep existing
handover, operator and proof gates intact. Review the new wire tags and
managed dependency edit authority explicitly before implementation.
