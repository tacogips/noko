# Cli.topic.set-policy

First design against `8560d038`. Implementation waits for Neon approval.
Extend [topic control](noko-topic-control.md), [topics](../../odin/topics/design.md)
and [delegation](noko-topic-delegation.md). Supersede only the rejection of
the newly supported action and its policy flags on create and set-policy.

## Invariant

Each MainBot and topic key has one current policy in the topic image.
An accepted replacement consumes exactly the observed revision and produces
one higher revision and one event. A refused replacement preserves every
byte. No earlier revision can authorize fresh work again, even after restoring
identical settings. A receipt records history and grants no launch rights.

## Command and reads

```sh
noko topic set-policy --store DIR --bot B --topic topic:SLUG --expected R \
  --profile local --target local --operation noko.topic.set-policy --write \
  --allow-delegate-tag rust --allow-node node --preferred-workflow wf
```

Use the existing canonical ID, number, scope and exact action consent checks.
Require the observed revision even for a reset. Forbid title and order on
set-policy. Create keeps its own operation, title, current order and expected
zero. It stores the initial policy in the same create at revision one.
Keep explicit creation even for general. No positional slug, implicit bot,
stdin, board enrollment or automatic retry.

Follow `a5e62e1a` in `src/commands/topic.rs` and `tests/integration/cli_topic.rs`.
Both writes accept the following optional fields. Replace the three lists
together on every update. Passing no policy flags restores the defaults.

| Input | JSON field | Omitted | Supplied |
| --- | --- | --- | --- |
| `--allow-delegate-tag TAG` | `delegatable_tags` | `[]` | Ordered tags |
| `--allow-node ENV` | `allow_delegate_nodes` | `null` | Ordered environment IDs |
| `--local-only` | `allow_delegate_nodes` | As above | Explicit `[]` |
| `--preferred-workflow ID` | `preferred_workflows` | `[]` | Ordered preferences |

Proposed local bounds are eight entries per list and 64 bytes per entry.
Use named limits and distinct inline types. Require an ASCII alphanumeric
first byte followed by ASCII alphanumerics or `._-:/`. Preserve case and order.
Allow repeated list flags with distinct values. Reject exact duplicates within
a list, repeated switches or scalars, local-only with any node in either order,
missing or flag-shaped values, overflow, unknown flags and wrong actions.
Check shape, scope and consent before decoding payloads. Finish validation
before IO. Share canonical validation across parsing, typed calls and decode.

Rust permits `--sync-mode bundle|presynced` only for GitRepo and retains
omitted sync on update. Current Topic and legacy images have no repository
kind. All topics here lack sync. Reject either mode with a repository-required
diagnostic before opening storage. Reject `remote-ref`, unknown modes,
`--repo`, `--project` and `--sync` before IO. No Git discovery, fabricated
repository, workspace transfer or successful repository update in this slice.
Keep the positive Rust repository cases explicitly open.

Extend show, list and write views with the fields above. Preserve existing
wrappers, order version, default formats and escaped text. Print unambiguous
arrays and null in text too. Size bounded output for 32 maximal views including
escaped titles and test the bound. Add offline group and action help and update
the existing noko.topic entry and discovery oracle in place. Preserve numbering,
routes and root output cap. Exit 2 for usage or consent, 1 for operational
failure and 0 only after complete output. Keep diagnostics bounded and redacted.

## One transition and one publication

Keep decisions in pure `odin/topics`. Add Policy to Topic, View and Create
with zero meaning defaults. Represent nodes by presence and count. Reject
absent with entries, forged lengths and dirty unused bytes before indexing.
Add Set_Policy to Op and append Policy_Set after Admitted with argument zero.
Update history validation and activity rendering without renumbering.

`topiccli` issues one `topics/store.apply` with independent target and exact
Key. Under the exclusive directory lock reload and validate, check permanent
bot binding, scope, existence and revision before lifecycle. Permit Active,
Paused and Snoozed only. Reject identical replacement as No_Op and guard
counter limits before mutation. Preserve ID, title, order, pin, lifecycle,
clock, deadline, receipts and peers. Other edits preserve policy. Never
upsert, recreate an archive or refresh a stale key. Old receipts remain
Revoked and their request IDs remain bound.

Keep `topics.img`, magic NKTP0001, the 1 MiB cap and existing header checks.
Decode version 1 exactly with old event bounds and default policy. Write
version 2 on successful mutation only. Append to each topic after its events
the tags, node presence byte, nodes and workflows in that order. Each list
uses a u8 count and each item a u8 byte length then exact bytes. Require
canonical presence, complete validation, checksum and exact EOF. Reject
unknown versions and malformed images without repair. Old readers may reject
version 2. Preserve stage safety, barriers and atomic rename through acknowledgement.
Before rename keep the old image. After uncertain publication report
Indeterminate and reconcile by reopening. Never infer rollback from lost output.
Keep SQLite and dependency pins unchanged. No side file, second database or Turso.

Borrow argv only synchronously. Copy policy into owned inline values before
retention. Keep descriptors caller-owned, release scratch with its allocator
on every path and copy retained replay inputs. Keep store internals private
and the existing one-way topics dependency on workboard.

## Delegation effect

Extend `with_policy` and Scoped_Policy with the validated policy from the
same locked view. Use one pure placement decision in specialist preview and
the guarded `workboard/store` delegation entry, including direct callers.
Hold the shared topic lock through the board transaction, topic first.
Reject aliases and return Busy on contention. Never authorize from preview
or a prior get. Pass derived facts into the existing signed decision without
adding a reverse import or changing signed bytes.

As in the historical mesh scheduler, absent nodes impose no node filter,
empty excludes every remote node and a populated list restricts remote
candidates to members. Tags require remote capability evidence. Preferences
confer no authority. The signed model has only local Literal work and no
remote node, capability or workflow selection. Local work remains eligible
under all three node states. Expose the effective node restriction and ordered
settings in preview from that locked decision. Enforce local execution only
and deny unsupported placement even with matching names. Never treat a
specialist name, worker key or input as a node, tag or workflow.

Every changed field fences fresh signed work through the current revision.
Require existing instance, ownership, signature, Active, lease and snapshot
checks. Preserve current-revision revocation exceptions, owner replacement
rules and exact committed replay without another effect. Keep topic admission
separate. No extra receipt, launch, provider, remote grant or serving authority.

## Acceptance after approval

Extend the existing gates reached by `mise run test`. Keep all prior cases,
counts, assertions, models, seeds, mutants, package guards and tasks.

* **Topic control and discovery** run real noko processes for create, show,
  list, replacement, partial omission, full reset and activity across restarts.
  Port the Rust local-only, conflict, persistence, slug and sync cases with
  current selectors. Compare exact projections for null, empty and populated
  nodes, ordering, case, limits and one over. Exercise every malformed flag
  class, wrong consent and unsupported mode with zero store calls. Keep the
  pause negatives. Check help, exits, both streams and unrelated routing.
* **Topics** reopen an independently frozen v1 fixture with history and
  receipts. Compare bytes after reads and refusals, migrate on edit and
  restart twice. Check corrupt v2 with recomputed checksums, allocation
  failures, publication cuts and lost replies. Cover missing, wrong bot,
  crossed key, no-op, stale before archived, settled, paused, snoozed,
  overflow, rollover and unchanged peers. Race same-revision replacements
  and archive against update. Require one winner and no resurrection.
* **Delegation** use real signed preview and commit consumers and separate
  store admission processes. Change each field alone between preview and
  commit. Require stale refusal with unchanged board and zero execution.
  Check fresh local-only success, remote refusal and exact replay. Force
  both orders of edit versus admission and guarded commit using bounded
  process barriers inside the lock. Prove contention returns Busy, then
  retry original inputs. Edit first blocks stale work. Admission first
  leaves one revoked receipt even after reset. Inspect durable events and
  board effects after restart. Bound and join every child.
* **Lean** extend the existing proofs for arbitrary settings and revisions.
  Prove successful replacement projects exactly the supplied lists, preserves
  scope and advances once. Prove refusal preserves state and monotone edits
  exclude fresh admission at the old revision even after reset. Include
  positive witnesses and audit axioms. No holes or new axioms. Native tests
  own codec, locking and IO evidence.
* **Quint** record init and every operation and input independently. Require
  deterministic ITF witnesses for absent to empty to named to reset, stale
  and archived refusal, both race orders and revocation. Replay decoded inputs
  through production Odin parsing, store and delegation decisions from an
  external consumer. Compare reasons, policy, views, revision, order, events,
  receipts and eligibility at init and every step. Require clean success,
  a specific node projection mismatch from collapsing empty to absent and
  stale acceptance divergence from bypassing the revision fence, then clean
  success. Build failures never count. Retain seeds and minimize regressions
  under tests.

Run checked and optimized native suites with fatal bad memory and leak checks.
Keep dependency and negative importer checks. Use pinned offline tools and
private synthetic fixtures only. Resolve `root=$(python3 -B scripts/odin_paths.py)`
before changing HOME. Use `mktemp -d "$root/run.XXXXXXXX"` for isolated HOME
and temp variables. Clean only that run. Keep generated artifacts and complete
logs under `.raven`.

The verification node owns one foreground run and records final exit status
and complete log path per command. Incomplete logs leave the gate open.

```sh
git diff --check HEAD
mise run --jobs 1 --continue-on-error verify:topic-control ::: verify:topics ::: verify:topic-delegation ::: verify:discovery
```

The coordinator owns full integration. Neon reviews hardcoding, readability,
product behavior, proofs and test integrity and reports remaining gaps
separately. No implementation, approval or passing check is claimed here.
