# External board references and filtered lists

First design for `Cli.board.link` and `Cli.board.list`. Implementation waits for
explicit read-only Neon approval. No check has run.

## Historical contract and compatibility

At `a5e62e1`, `src/commands/board/parse.rs` requires one item and exactly one
target flag. It rejects repeated options and simultaneous parent and topic
selectors. `src/commands/board.rs` checks item existence before linking.
In `crates/services/noko-tasks/src`, `schema.rs` and `links.rs` enforce unique
item, kind and target triples, ignore duplicates and sort targets per kind.
`tree.rs` lists by ID. `board.rs` checks the parent and includes every direct
placement in position, descending update time and ID order. The command
filters these children by status. A topic selector resolves its anchor
without creating one. Unscoped Rust lists can span topics.

Use the existing local work authority for both spellings. Require an explicit
`--store DIR` on every data command. Keep absolute private directory checks.
Use canonical `topic:SLUG` and positive decimal Noko task IDs. The following
forms omit the required store and edit flags for space.

| Command | Selection |
| --- | --- |
| `board link --topic T ID (--drone TARGET \| --note TARGET)` | One external reference |
| `board show --topic T ID` | One scoped item |
| `board list --topic T [--status S]` | Direct children of the anchor |
| `board list --scope T [--parent P] [--status S]` | Scoped ID order or direct children of P |
| `work link --topic T (--drone TARGET \| --note TARGET) ID` | Same external edit |
| `work link --topic T FROM TO` | Existing directed task edge only |
| `work list --topic T [--parent P] [--status S]` | Existing topic list including anchor or direct children of P |
| `work show --topic T ID` | Existing detail |

For board list require exactly one of scope and topic. Scope binds authority
without selecting an anchor as parent. Reject parent with topic on board.
Work always uses topic for scope. Allow board flags around the positional.
Keep work options before positionals and retain `--json`. Board reads take
`--output text|json` with text as the default. Board link is silent on
success. Keep work reports and exits. Require both external spellings to
pass `--profile local --target local --operation noko.work.link --write --expected VERSION`.
The command shape selects a distinct typed edit under the named link grant.
Never infer a grant from the alias. Reject all edit flags on reads.

Reject missing, extra, unknown, repeated or mixed arguments before opening
anything. Usage exits 2. Keep ordinary work parsing and help intact. Add
separate offline usage for the extensions. Use the eleven stored statuses
and Pascal spellings. For list filters also accept the Rust underscore forms,
`pending-review`, `review` and `Review`. Emit `pending_review`. Leave status
edits unchanged.

Board JSON returns an item for show and an `items` array in an object for
list. Include the snapshot version for subsequent edits. Keep work JSON
paths `view.row` and `view.rows`. Each such item includes `drone_links` and
`note_links`, even when empty. Escape strings losslessly. Keep text safe
for terminals. Preserve IDs, titles, kinds, status and revision from state.

Remaining differences from Rust are explicit store, scope and grants,
numeric IDs, bounded text, Noko reports and versioning, and placement ties
by descending edit version then ID. Do not fabricate timestamps. Reject UUIDs,
bare slugs, implicit stores, global reads and other new board aliases.
No Rust database import, target resolution, unlink, service or UI changes.

## Ownership and invariants

1. Extend only the existing work dispatch block in `odin/cmd/noko`. Route
   exact board actions to `odin/workcli`. Keep serve and delegation work-only.
   Parse and render there. Keep policy in `workplan`. Derive the request
   from syntax, check static admission before IO and decide from one snapshot.
   Keep operation numbers, registry entries and signed requests stable.
2. Add a distinct external command and kind in pure `odin/workboard`.
   State owns a bounded ordered set keyed by task ID, kind and exact UTF-8
   bytes. Require `text_valid` and at most `MAX_ROWS` external rows.
   No trimming, folding, fetching, execution, permission change or automatic
   access follows from a target. The same bytes may occur in both kinds.
   Borrow argv only during dispatch. Allocate a checked copy before insertion.
   Release targets on state destruction and every failed construction.
3. Under the existing writer lock reload and repeat version, overflow,
   graph, topic, task, kind and text checks before duplicate detection.
   Keep the existing maximum-version refusal. A valid repeat succeeds
   unchanged even at row capacity. A fresh key adds exactly that key and
   advances the board version once. Preserve task revision, edit version,
   locations, counters, internal links, comments, signed history and leases.
   Apply the existing managed-task rules for metadata links. A reference
   never acts as signed evidence. Preserve internal duplicate and cycle rules.
4. Project in `workview` from the same validated snapshot through public
   workboard queries. Check anchor and parent ownership before selection.
   Intersect topic equality, optional direct placement including secondary
   locations, and optional current status equality. Exclude grandchildren
   unless directly placed. Preserve `list` or `children` order and recompute
   non-anchor counts. Return empty success for no matches. Missing topic,
   anchor, item or parent and foreign IDs refuse without leaking foreign rows.
   Borrow sorted target slices only until view release before state release.
5. Keep Darwin `workboard/store` as the sole owner of `board.img`. It uses
   private descriptors and atomic image replacement. SQLite through Hako
   stays where already used. No new database, sidecar or Turso path.
   Preserve exact `NKWB0001`, `NKWB0002` and `NKWB0003` encodings for empty
   sets. Decode these as empty. For nonempty sets use `NKWB0004` with an
   explicit base schema tag, the corresponding complete base payload and
   a counted ordered suffix of task ID, kind and length-prefixed target.
   Keep managed and delegated decoding private. Validate tag and payload
   agreement, checked sizes within `MAX_IMAGE`, strict order, uniqueness,
   references, text and exact EOF. Reject unknown or unsupported images.
   Preserve the suffix through every subsequent writer and reopen.
   The final format keeps `NKWB0004` for tags 1 to 3 only. Session and
   attempt images wrap under `NKWB0007`. See
   [the board image mapping](noko-board-state-integration.md).
6. Reads, policy refusals and duplicates never stage or publish. Invalid
   data, stale versions, busy locks, allocation and IO failures fail closed.
   Before rename the committed image stays unchanged. After rename report
   uncertain publication as `Indeterminate`. Reopen and check the complete
   committed image and version under lock before confirming a changed edit.
   A failed readback cannot claim rollback or success. Require fresh reads
   before retry. Check output writes and never repeat an edit on pipe failure.

## Acceptance evidence required

- Build the pinned real `odin/cmd/noko` in debug and `-o:speed` with the
  established vet and ODIN flags. Run both from independent working directories
  against new private stores. Create two topics through work and consume
  returned IDs and versions. Alternate both spellings across process restarts.
  Insert reversed targets, shared bytes across kinds, escaped Unicode and
  path-like inert strings. Compare exact arrays, empty arrays, counts and
  versions in list and show. Repeat before and after reopen. Keep an internal
  edge and exercise its duplicate and cycle refusals beside external links.
- Reproduce the child selection in `noko-tasks/tests/board.rs` and the
  create/list/show, missing anchor and Pascal status cases in
  `tests/integration/cli_board.rs` within the stated scope. Move, locate,
  unlocate and change status on siblings and a grandchild. Check secondary
  inclusion, ties, combined filters, empty results and a foreign parent.
  Verify no cross-topic targets. Vary IDs, names, paths and insertion order.
- Exercise neither, both, repeated and missing targets, extra operands,
  bad output, invalid status, conflicting selectors, malformed IDs, missing
  items, each missing or wrong grant, stale duplicates and unsafe stores.
  Assert exact exit, safe diagnostic and zero dispatch on parse failure.
  Compare directory entries, image identity and bytes, version and fresh
  snapshots. Instrument publication attempts to catch same-byte rewrites.
- Use independent public Odin consumers for policy, projections and real
  stores. Test wrong-ID and private-symbol compile failures with positive
  companions. Check imports with the package helper. Keep domain, planner
  and view free of store, CLI, provider, transport and test imports. Check
  host wiring and scan for fixed paths, fixture answers and implicit defaults.
  Track leaks and bad frees. Inject allocation failures. Exercise zero,
  limit and over-limit lengths, rows, image sizes and u64 versions.
- Round-trip all three legacy variants through first link and later ordinary,
  signed and delegated writes. Check old data and signatures after reopen.
  Reject truncated, trailing, unordered, duplicate, dangling and bad-tag
  images. Race two expected-version writers. Probe all seven publication
  cuts and readback failure. Require complete old or new state according
  to the cut. Restore owned fixtures and confirm clean retries.
- Run warning-free pinned Lean on typed IDs, kinds, byte sequences, optional
  filters, bounded versions and publication outcomes. Prove exact membership
  after insertion, separation, sorted uniqueness, duplicate and refusal
  identity, single increment without overflow and the selection iff including
  secondary edges. Prove old-state preservation before publication and
  whole-candidate visibility at rename in the abstract transition. Evaluate
  boundary examples. No placeholders or new axioms. Native tests establish
  codec, syscall and memory behavior.
- Model two topics, placements, mutable statuses, grants, expected versions,
  both kinds, committed and candidate sets, refusal, cuts and reopen in Quint.
  Record init and every action with inputs. Avoid reserved `next` and `item`.
  Parenthesize action predicates. Require fixed seeds and named witnesses
  for each branch. Replay inputs through public production decisions and
  real store operations. Compare reason, changed, version, ordered rows,
  counts, links and reopened state after every step against independent
  expectations. Require specific mismatches for swapped kinds, stale bypass,
  duplicate bump, foreign leakage, primary-only selection, ignored status
  and premature publication. Restore clean behavior and replay minimized
  failures. Keep genuine regression traces under tests.

## Integration handoff

After approval add only `verify:board-links` to the `test` aggregate following
`verify:work-operator`. Preserve all existing gates, proofs, pins, Sonnet 5.6
and dependency gitlinks. Neon should check paths, defaults, grant separation,
codec compatibility and the single dispatch hook. Keep unsupported durable
cases open and report exact remaining gaps.

Use pinned mise and Raven offline. Fail on missing prerequisites or incomplete
logs. Resolve the AGENTS build root before changing HOME. Use its private
run for TMPDIR, TMP and TEMP. Separate build outputs, traces, logs and fixture
scratch in private checkout Raven runs. Isolate HOME, XDG, stores and working
directories there. Use synthetic data only. No personal files, live providers,
credentials, agents, network, listeners or interactive UI. Clean only owned
scratch by exact path. Retain complete logs, seeds and final exit statuses.

Verification owns the following foreground checks. The coordinator runs
`mise run test` on integrated sources.

```sh
git diff --check HEAD
mise exec -- odin check odin/cmd/noko -thread-count:1 -no-entry-point -vet
mise run --jobs 1 verify:board-links
```
