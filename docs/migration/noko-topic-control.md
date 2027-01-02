# R5 local topic control and activity

First design for S5, approved by the read-only design reviewer and now
implemented. The implementation was written without compiling or running
anything, so no check has passed yet. The verification node owns the first
run. Keep the independent gates and [topic contract](../../odin/topics/design.md)
intact.

## Authority and ownership

D25 permits a new CLI. Under D38 one private topic directory represents one
instance. Its first successful create binds one nonzero MainBot forever.
Even archiving every topic cannot release that binding. Topics partition
policy and history. An adopting host must supply its existing MainBot ID
and explicitly create each policy. Board registrations, titles, card moves
and missing policies confer no authority. Never read or write a board here.

Add one package `odin/topiccli`. Keep pure argument decisions and rendering
separate from Darwin IO in that package. Import core, workboard for typed
IDs and text checks, topics for decisions and topics/store for persistence.
Use only public calls. The store owns locking, validation, publication and
durability. Never decode an image, maintain a second journal or change a
schema. Leave grants, plans, board logic and dependencies untouched.

Route only exact `topic` in `odin/cmd/noko`. Append one value-only operator
entry with stable ID `noko.topic`, syntax naming every action, example, effect,
required consent and offline alternative. Extend the independent discovery
oracle. Preserve prior entries, order, narrow help, exits and unrelated routes.
Group and action help work offline without a store.

Revision note from implementation. The first design listed one entry per
action. The pinned 65536-byte root index buffer has no room for thirteen more
blocks, because the table source before this change already fills about 48
kilobytes and the rendered index sits close to the cap. The implementation
therefore appends the single entry `noko.topic` after `noko.memory`, as memory
does, and keeps per-action syntax in `noko topic --help` and
`noko topic ACTION --help`. The pinned cap and its tests are unchanged. The
reviewer must confirm this deviation. Per-action IDs would need a reviewed
increase of the cap in `odin/operator`, `odin/cmd/noko` and the two oracles.

## Checked command contract

Use `noko topic ACTION --store DIR --bot B`. Require `--topic topic:SLUG`
except for list, which accepts no topic. Validate with `workboard.topic_make`
and revalidate typed inputs before use. Keep MainBot, revision, order,
sequence, request and tick types distinct. Parse bounded unsigned decimal
without truncation. Reject unknown, repeated, missing and extraneous inputs.
Never infer scope from a title, environment, workspace or default bot.

Every write requires `--profile local --target local --operation noko.topic.ACTION --write`
and `--expected R`. Match the exact action. Reject write options on reads.
Check shape, scope and consent before consuming title bytes, sampling time
or opening storage. Accept inline titles only. Never read stdin or payload
files. Validate the complete request before IO. Open an existing private
0700 directory without following links. Pass the borrowed descriptor to
one store call. Only the locked store can check persisted scope and versions.
Never substitute a freshly read revision.

| Action | Inputs and observable result |
| --- | --- |
| list, show | Call list or get. Return ordered views including archives or one exact view. Empty list and Missing create nothing. |
| create | Require `--title TEXT --order V` and R zero. Append Active, unpinned at revision one. Reject duplicate IDs or titles. |
| rename | Require `--title TEXT`. Keep the ID. Preserve exact valid UTF-8 up to 256 bytes. |
| reorder | Require `--order V --index I`. Move to final zero-based position within the pin group. |
| pin, unpin | Require `--order V`. Append to the destination group. Keep pinned first and preserve peer order. |
| pause, snooze | From Active only. Snooze requires `--until T` with 1 through 86400 seconds remaining. |
| resume | Resume Paused immediately or Snoozed at or after its deadline. Time alone changes nothing. |
| settle, archive | Settle Active, Paused or Snoozed. Only archive can follow settlement. Archive any nonarchive permanently. |
| activity | Call history with `--cursor B/topic:SLUG/AFTER --limit N`. Require independent bot and topic matches and N from 1 through 32. Start at sequence zero. |

For each write build a topics.Command with the same bot and topic in target
scope and Key. Call apply once. Stale revision precedes lifecycle checks.
Rename and order edits require Active, Paused or Snoozed. Each success
advances just that revision and adds one event. Only create, reorder, pin
and unpin advance order. Initial order is zero. Return Result.order on
success and on Stale_Order for explicit reconsideration after reopening.
List and get expose no order version. Never derive it from indices or
retry automatically. Preserve No_Op, Limit and Overflow.

Sample trusted system Unix seconds for snooze and resume. Fail closed on
clock failure or out-of-range ticks. Preserve Bad_Deadline, Clock_Regressed
and Not_Due from topics. Only a separate test driver supplies synthetic
samples to the typed decision path. No public clock flag or environment hook.

Emit escaped JSON with bot, stable ID, title, lifecycle, pin, index,
revision and deadline for views. List wraps views in `topics` and also
supports `--output text|json` with escaped text by default. Activity emits
only the selected page in increasing sequence with kind, sequence, resulting
revision and stored argument. Return the scoped last delivered cursor,
unchanged on empty. Reject future cursors. On expiry report oldest and
require explicit restart at oldest minus one. Never fill gaps silently.
These cursors identify positions within the selected store. They carry
no authentication or global instance identity.

Exit 0 only after successful output. Exit 2 for usage or missing consent
and 1 for operational denial or failure. Emit bounded reasons on stderr,
no success body on denial and no raw args, paths, titles or foreign data
in diagnostics. Reads and policy denials leave directory contents unchanged.
Propagate Busy, Unsafe, Corrupt, Unsupported, allocation and IO failures.
Before rename the old image stands. After uncertain publication report
Indeterminate. A lost response or failed output may hide a committed edit.
Reopen and inspect state and events before another decision. Never claim
rollback or grant permission.

Borrow argv and view strings only through synchronous use. Use bounded
caller buffers and pass the caller allocator to the store. Defer descriptor
closure and release owned scratch with the same allocator on every path.
Copy retained trace inputs before the next callback.

## Regression and acceptance plan

Use [surfaces](surfaces.md), [replacements](replacements.md) and both
topicctl handoff indexes at `a5e62e1`. Record fixture, exact reference ID,
operation and reviewer verdict for each claimed row.

1. Port `cli_topic.rs` create then show and JSON list from handoff lines
   839–1037. Explicitly create `topic:general` after proving empty reads.
   Reject bare `Invalid`, `-bad`, `invalid_name` and malformed typed IDs.
   Keep the current typed grammar. Reject repo, project, local-only,
   allow-node, remote-ref, sync and set-policy options before IO. The
   historical repository discovery, default seed and delegation settings
   have no current representation. From `topic_config.rs` lines 215–555
   cover persisted retitle, stale and missing edits, concurrent first
   creation and current views after history rollover. No implicit anchors.
   Map `cli:bot` move to reorder, update to rename, remove to archive and
   unsnooze to due resume. Leave unsettle and unsupported policy cases open.
2. In debug and `-o:speed` run actual noko subprocesses against two independent
   private stores. Reuse IDs with different sentinel titles across stores.
   Exercise every action over two topics, Japanese and escaped titles,
   duplicate IDs and titles, second bot refusal, reopen after each change,
   order recovery, stale revision and competing order edits. Require one
   winner and no lost update. Recheck Busy losers with original inputs.
   Test public trusted time and refusal of overrides.
3. Disconnect between pages. Interleave topics, reopen, replay identical
   pages and check empty, mismatched, future and expired cursors after more
   than 32 events. Compare directory bytes around reads and denials.
   Instrument zero payload reads and store calls on failed consent. Check
   unsafe links, corrupt images, closed output and both streams for leaks.
   Track allocations and descriptors on success and every failure site.
4. Use a separate typed consumer of real store.admit and store.receipt.
   Require exact Active revision. Same request and binding yields one fresh
   receipt and event without revision change. Stale and inactive denials
   precede request conflicts. Check the 1024 receipt cap and exact retries
   at capacity. Race
   CLI pause against admission and force both serial orders. Pause first
   leaves no receipt. Admission first leaves one revoked receipt even after
   resume. Check missing policy, duplicate races, stale keys, expiry without
   resume, deadline minus one, equality, plus one and regressed samples.
   Receipts are evidence only. Expose no launch or admission CLI.

## Independent checks and handoff

Add `verify:topic-control` in mise.toml and append it to the test aggregate.
Keep existing gates. Require the following evidence in the new gate.

* Run pinned Lean on a local theorem for command admission. For arbitrary
  decoded requests prove that a write decision implies exact local consent,
  matching action, target and key, and required version presence. Prove a
  mismatched cursor cannot select history. Include positive witnesses.
  No holes or new axioms. This covers the decision predicate only. Retain
  Topics.lean for policy and revocation.
* Check an independent bounded Quint model with init, recorded inputs and
  deterministic witnesses for wrong consent, crossed cursor, stale edit,
  competing order, pause versus admit and exact resume. Replay init and
  every input through the production CLI decision and actual store in a
  separate consumer. Compare dispatch count, reason, views, order, events,
  cursor and receipt state. Never feed expected outputs into decisions.
  Require pristine success, then specific divergences for bypassed consent,
  ignored cursor scope and dropped expected revision, then clean success.
  Compilation failure cannot count as detection. Retain seeds and traces.
  Minimize reproducible failures under tests.
* Check compiler dependencies with the package helper and an external
  importer. Require topics/store and forbid workboard/store, launch hosts,
  providers and UI in topiccli. Keep operator independent. Require negative
  compilation for mixed IDs and private helpers. Run checked memory tests
  and the subprocess matrix in both modes.

Use pinned mise tools offline. Fail closed on missing prerequisites or
incomplete logs. Resolve `root=$(python3 -B scripts/odin_paths.py)` before
changing HOME. Use `mktemp -d "$root/run.XXXXXXXX"` for synthetic HOME,
stores and TMPDIR, TMP and TEMP. Clean only that run. Separate build,
trace and complete log directories under `.raven`. Record commands, final
exit statuses and log paths. No personal data, live providers, credentials,
network, services or interactive UI.

The verification node owns these foreground checks once after implementation.

```sh
git diff --check HEAD
mise run --jobs 1 verify:topic-control ::: verify:topics ::: verify:discovery
```

## Implementation map

* `odin/topiccli/parse.odin`, `render.odin` and `run_darwin.odin` hold the
  pure parser, the bounded renderer and the Darwin dispatcher. `execute` makes
  one store call. `run_clock` takes a `Clock`. Only `tests/topiccli/driver`
  passes another one.
* `odin/topiccli/proofs/TopicCli.lean`, `model.qnt` and `replay/main.odin` hold
  the decision theorem, the model and the replay through the production parser.
* `tests/topiccli/check.py`, `cli_check.py`, `driver` and `negative` hold the
  `verify:topic-control` gate and its subprocess matrix.
* `odin/cmd/noko/main.odin` gains one exact `topic` route. `odin/operator`,
  `odin/operator/tests/check.py` and `tests/operator_consumer` gain the entry
  `noko.topic`, appended last at ordinal 79.
* Seeded defects `skip_consent`, `cursor_scope` and `drop_expected` are
  compile-time `TOPICCLI_MUTANT` values, empty in production.
* The full 1024 receipt cap runs in the speed build only. The debug build
  checks sixteen fresh requests to keep the run short.

## Remaining integration

The command, its model and its gate are unverified until the first run.
Permission answers, assistant delivery, provider execution and live launch
fencing remain open. No launch or admission command exists. Receipts reach
only the typed test consumer.

The coordinator runs `mise run test` on integrated sources. This slice
delivers local policy events only. Permission answers, assistant delivery,
provider execution and live launch fencing remain open. Future dispatch
must recheck exact current authority at launch. No existing launch path
gains enforcement from this work.
