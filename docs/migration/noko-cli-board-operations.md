# Public board operations

Revised design against the joined candidate at `87cbcbec`, updated to align the default topic setup and real CLI journey fixture with the live `noko topic` CLI contract and isolated Hako SQLite ownership. Independent Neon approval is pending. Only Neon revises this contract. Implementation waits for approval.

## Evidence and scope

At `a5e62e1a`, use `src/commands/board/parse.rs` and the foundation
`noko-cliargs/src/scanner.rs` for syntax, `src/commands/board.rs` for output
and `src/composition/{env,stores}.rs` for local defaults. The matrix below
follows `crates/services/noko-tasks/src/{tree,board,comments,error}.rs`,
`tests/integration/cli_board.rs` and the service's `tests/board.rs`.

The host already calls `workcli.board_main`. Today `parse_board` accepts only
link, show and list. It requires a store and topic or scope. Its renderer
adds store metadata and lacks dates. Restore the eight other actions and
complete list and show in this dispatch. Retain the external link contract,
work commands, task service and task command files unchanged.

## Public contract

After `noko board`, take the action first. Allow flags before, between or
after ordered positionals. Take separate values without leading dashes.
Only `--root` takes no value. Reject attached values, terminators, unknown
or repeated flags, bad counts, missing values and mixed selectors before IO
with exit 2. Keep standalone help offline and list all eleven actions.
Only list, show and view accept `--output text|json`. Text is the default.

| Arguments | Effect and result |
| --- | --- |
| `create --title T (--topic S OR --parent P) [--kind K] [--status L]` | Exactly one selector. Default task and backlog. Allow task, folder and project. Append under P or the topic anchor. Print the new item at revision zero even with an initial lane. |
| `move I (--parent P OR --root)` | Replace only the primary placement. Promote an existing secondary in place or append a new edge. Moving to the same primary removes and appends it as Rust does. Root removes the primary and elects a survivor. Silent. |
| `locate I --parent P` | Append a secondary or the first primary. A duplicate succeeds even at the 20 location limit. Silent. |
| `unlocate I --parent P` | Remove only that edge. An absent edge on a known item succeeds. Elect if needed. Silent. |
| `status I L --expected-revision R` | Require a valid u64 and compare with the item revision under lock. A successful set, including a repeated lane, increments once and prints the item. |
| `comment I --body B [--reply-to C]` | Persist body and optional same-item reply. Print only the new comment ID. |
| `promote C` | Resolve the owning item from C. Atomically mark C and append one backlog Task under its owner with the body as title. Print that child. |
| `list [--topic S OR --parent P] [--status L]` | With neither selector return every item including anchors and unplaced items by public ID. Otherwise select direct children across all placements. Intersect with the lane filter. |
| `show I` | Return one item by ID without requiring a topic. |
| `view P` | Accept an item ID or `topic:SLUG`. Group the same direct children into every lane including empty lanes. |

Accept bare and prefixed slugs for `--topic`. Order children by position,
then latest update first, then ID ascending. Preserve that order within
lanes. Use this exact lane order and spelling

```
proposed backlog todo in-progress waiting-user pending_review approved-for-merge verifying-integration blocked done cancelled
```

Share the Rust status parser across all three inputs. Accept the printed
forms, PascalCase, underscore variants, `pending-review`, `review` and
`Review`. Unknown kinds, statuses, formats and overflowing revisions are usage errors.

Print one `ID TITLE STATUS revision R` line per item. View prints one line
per lane with status, a literal colon and space, then comma-space separated
`ID TITLE` entries. JSON show returns the item directly. List wraps the
array in `items`. View wraps ordered objects containing `status` and `items`
in `lanes`. Each item has exactly string `id`, PascalCase `kind`, `title`,
`status`, numeric `revision`, RFC 3339 `created_at` and `updated_at`, and
sorted string arrays `drone_links` and `note_links` even when empty. Escape
losslessly. Persist UUIDs for public item and comment IDs with unique typed
bindings to internal IDs. Use one clock sample at creation for both dates.
Only status changes the item's update time and revision in these public edits.

Success exits 0. Runtime errors exit 1 with empty stdout and one sanitized
stderr line. Match Rust `TaskError` messages including `item not found`
for malformed or missing IDs, `cycle detected`, `location limit exceeded`,
`revision mismatch` and `comment already promoted`. Preserve the invalid
input diagnostics for a missing or unrelated reply and the exact guidance
from `topic()` for a configured topic without an anchor.

## One decision and durable publication

* Extend `parse_board` and `execute_board` with typed selectors and requests.
  Preserve operation ordinals. Resolve IDs, owner, scope and current version
  from one snapshot in workplan. Keep item CAS separate from store CAS.
  Reuse workboard edits, children and board queries and workview projections.
  Share edge checks, election, insertion and promotion. Express differences
  in initial status, placement revisions and ordinary item status as typed
  domain decisions. Never synthesize a second edit to finish creation.
* Without store flags use the trusted absolute HOME and private
  `.noko/nokoapp/tasks/tasks.sqlite` through pinned Hako SQLite (private `0700`
  directory, `0600` single-link regular file owned by the effective user,
  opened without following links). Limit local authority to this path and these
  operations. Read the default topic store at `.noko/nokoapp/topics/topics.img`
  read-only under `MainBot_ID(1)` for configured slugs—for example after real
  CLI setup with `noko topic show general` (which seeds and returns
  `topic:general` under `MainBot_ID(1)` on a pristine home without creating
  `tasks.sqlite`) or `noko topic create <slug>` (which seeds `topic:general` if
  pristine and creates `<slug>` under `MainBot_ID(1)`). Allow first write to
  bootstrap general. Reject unknown topics. Only topic creation through board
  create materializes a unique backlog Topic titled by slug. Missing storage
  gives an empty unscoped list even with a filter. Other reads fail on missing
  data. Never seed, migrate or create on read.
* Keep SQLite handles in the store adapter. Use one validated workboard
  snapshot with its ID and time records in the same transaction. Require
  complete unique bindings, bounded data and valid references on reload.
  Use a read transaction for projections and an immediate writer transaction
  before resolving edit facts. Commit one checked candidate before success.
  Refuse unsafe paths, links, wrong ownership, unknown schemas, corrupt or
  busy stores and arithmetic overflow. Never replace an existing database,
  fall back to another path or retry an uncertain commit. Report uncertainty
  and require reread. Borrow argv through dispatch and rows through rendering.
  Clone retained data with the state allocator and release candidates,
  statements, buffers and handles on every exit.
* Keep explicit `--store` forms on their existing authority and image codec
  per `noko-board-external-links.md` and `noko-board-state-integration.md`.
  Preserve canonical topics, numeric IDs, scope, grants, expected versions,
  diagnostics, text and versioned JSON. Do not invent dates for old images.
  Never reinterpret partial explicit arguments as default authority.
  Replace only obsolete parser expectations for bare create and default
  topic list with precise missing-argument and positive dispatch assertions.
  Keep unknown-action and malformed explicit-store controls.

**Invariant.** Every placed item has exactly one primary among at most 20
distinct valid parents. An unplaced item has none. No edge closes a path
through any placement or places a Topic. Elect by least position then
parent ID. Each comment binds to at most one promoted child. Refusal leaves
committed state unchanged. An accepted change advances the store version
once and preserves unrelated records. A duplicate locate advances nothing.

Keep Noko's bounded text, same-topic graph, dependency, managed, attempt,
receipt and fenced transition guards. Rust permits wider ordinary edits.
Never use an ordinary request to manufacture approval or bypass a fence.
Report any denied Rust cases separately. Import of historical databases,
changes to the explicit image format and live execution are outside this slice.

## Implementation notes and remaining limits

The default store is `odin/workboard/localdb`. Public edits are decided by
`public_plan` and applied by `public_apply`. These cases differ from Rust.

* An ordinary create or status cannot enter `approved-for-merge` or
  `verifying-integration`.
* A move or locate across topics is refused.
* Titles and bodies must be 1 to 4096 bytes and not blank.
* `link` still needs an explicit `--store`, so `drone_links` and `note_links`
  are empty on the default board.
* The board holds at most 4096 rows per table.
* A historical Rust `tasks.sqlite` is refused as an unsupported schema and is
  left unchanged.
* In the current joined `topiccli` parser (outside this slice's edit scope),
  local `noko topic list --output text` leaves `MainBot_ID` at `0`, so on a
  pristine home it returns `noko: error: topic request is invalid` instead of
  seeding `general`. Default-topic setup in board journeys therefore uses the
  real `noko topic show general` and `noko topic create <slug>` commands (which
  bind `MainBot_ID(1)`), without loosening topic or board admission; that
  upstream `topiccli` local-list defect remains reported separately.

## Acceptance before closure

1. Prove in Lean that removing the primary and electing the least surviving
   placement preserves exactly the remaining parent set, uniqueness, cap
   and one primary iff nonempty. Cover empty and tied positions. No proof
   escapes. This theorem covers the pure decision only.
2. Generate deterministic Quint ITF witnesses from init for multiple
   items, secondary cycles, duplicate at capacity, root election, last
   removal, stale status, reply mismatch, promotion twice and reopen.
   Record operation and inputs in each post-state. Replay decoded inputs
   through production Odin decisions from an external consumer. Compare
   results, versions, ordered placements, primary, lanes, revisions and
   promotion bindings initially and after each step. Require a wrong
   election mutant to fail the intended comparison and clean replay to
   pass the same minimized trace. Retain seed and genuine regression.
3. Run checked and optimized native tests with bad memory fatal. Drive
   real CLI processes in both builds with private synthetic homes under
   isolated build roots. Initialize `general` in the default topic store via
   the real `noko topic show general` CLI (verifying exit 0, empty stderr,
   JSON `id` equal to `topic:general`, and that `tasks.sqlite` is still
   absent) before asserting the `no board anchor yet` diagnostics for
   `board list --topic general` and `board view topic:general`, and create
   additional configured topics via `noko topic create <slug>`. Restart
   between edits and feed emitted IDs to subsequent commands. Port every CLI
   case above and the service tie test. Vary titles, topics, parents, replies,
   lane aliases and argument order. Compare exact streams, exits, JSON types,
   stable dates and persisted rows. Check fresh and initialized homes, no read
   side effects, concurrent stale writers, failed commits, unsafe stores and
   unchanged unrelated data. Keep explicit link and work interoperability
   controls.
4. Add `verify:board-operations` under normal `test` dependencies. Share
   `build:noko` for optimized CLI and use normal Raven, package and Hako
   prerequisites. Keep existing order, counts, guards, proofs and mutants.
   Verification owns this gate, `verify:workboard` and `verify:board-links`.
   Keep generated artifacts under `.raven` and record complete log paths
   and final exits. The coordinator owns integration. Independent Neon
   review checks hardcoding, readability, behavior and proof and test
   integrity, with remaining gaps listed separately.
