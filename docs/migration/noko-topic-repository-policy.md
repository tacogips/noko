# Repository topic policy and local defaults

First design for the integrated tree at `87cbcbec`. Independent Neon approval
is pending. Neon owns revisions. Extend [topic control](noko-topic-control.md),
[set-policy](noko-topic-set-policy.md) and [delegation](noko-topic-delegation.md).
Keep the existing explicit command contract and the single topic authority.

## Invariant

For each bound MainBot and canonical ID, only GitRepo has a sync mode.
It always has one validated local root and exactly one supported mode.
Policy replacement preserves kind and root. It replaces all three lists
together and retains the old mode exactly when the mode is omitted.
An effective edit consumes the observed revision once, adds one Policy_Set
event and fences all earlier revisions permanently. Refusal leaves the
image, history, receipts and board unchanged. Sync grants no execution.

## Two command forms

At `a5e62e1a` see `src/commands/topic.rs`, `src/composition/{config,stores}.rs`,
`crates/services/noko-tasks/src/topics.rs` and `tests/integration/cli_topic.rs`.
Follow the parser and execution order even where Rust help omits remote-ref.

```sh
noko topic create work --repo child --allow-delegate-tag rust
noko topic set-policy topic:work --sync-mode presynced
noko topic show work
noko topic list --output json
```

* Select the local form by one positional ID on create, show or set-policy,
  or by list with just `--output text|json`. Allow a single optional
  `topic:` prefix. Require 1 to 63 lowercase ASCII letters, digits or
  hyphens, starting with a letter or digit. Then use `workboard.topic_make`.
  Preserve the existing wider explicit ID grammar. Consume option values
  before identifying operands. Reject extra operands and mixed forms.
* Keep explicit store, bot, topic, title, order, expected revision, consent,
  output and action rules intact. Never fill a missing explicit argument,
  retry a rejected parse as local or redirect a failed open. Allow positional
  ID in place of `--topic` with a **complete** explicit argument set for
  these three actions. This also selects the repository grammar with
  caller-supplied fences. Keep the old flag-only sync refusal before IO.
  `tests/topiccli/cli_check.py` pins that diagnostic, zero calls, bare list
  usage failure and exact old views. These are deliberate limits on parity.
* Local create prints the canonical ID, set-policy has empty stdout, show
  prints one JSON object and list prints IDs per line or a `topics` array.
  Expose id, kind and all three settings. Use Rust's `"General"`,
  `Project` with nullable `root_path`, or `GitRepo` with `root_path`,
  null `default_remote` and `sync_mode`. Keep explicit wrappers and
  formats, adding kind for new typed rows only. Escape paths and bound
  rendering for 32 maximal rows. Update offline group and action help.

## Checked decisions

| Request after shape and consent checks | Decision |
| --- | --- |
| Create with neither variant or with `--project [PATH]` | Project with optional absolute path resolved from cwd |
| Create with `--repo PATH` and omitted mode or `bundle` | GitRepo with GitBundleDelta |
| Create with repository and `presynced` | GitRepo with PreSyncedCheckout |
| Create with any mode without repository, including remote-ref | Usage 2 |
| Create with repository or set-policy with `remote-ref` | Failure 1 with `remote-ref sync mode is unsupported in this build` before Git or store access |
| Set-policy with bundle or presynced | Replace only the mode of a GitRepo alongside the list replacement |
| Same request on General, Project or legacy local | Failure 1 with `sync mode requires a repository topic` and no partial edit |
| Set-policy without mode | Keep sync, including absence, and replace lists |

Reject both variants in either order, variants outside create, duplicate
scalars or switches, unknown or empty modes, missing or flag-shaped values,
`--sync`, wrong action flags and malformed IDs with usage 2 before IO.
Preserve ordered, bounded, unique tags, nodes and workflow preferences.
Omission yields empty tags, null nodes and empty preferences. Local-only
yields empty nodes and conflicts with any allowed node in either order.
Keep bounded redacted stderr, empty stdout on denial and success only after
complete output. Preserve No_Op for identical state.

Resolve relative repository paths from invocation cwd. Match local
`git rev-parse --show-toplevel` for a worktree or child, including an
unborn branch. Use a trusted bounded local probe with hooks, prompts,
global and system config, inherited Git overrides and network disabled.
Require a successful complete single absolute UTF-8 root, reject missing,
bare, non-repository, malformed and overlong results with exit 1. Never
clone, fetch, inspect remotes or probe again on reads or policy changes.
Project paths need no Git probe. Use named byte bounds and checked lengths.

## One connected service

Keep the exact `main.odin` route to `topiccli.process_main`. Compose lazy
Darwin host callbacks in `cmd/noko/topic_darwin.odin` at startup. Only the
host resolves HOME, cwd and the local probe. Registration performs no IO.
Keep parser, renderer and existing explicit driver independent of environment
and subprocesses. Missing host support fails closed. Borrow argv, descriptors
and callback context synchronously. Copy retained paths and replay inputs,
release scratch with its allocator and close owned handles on every exit.

Proposed local mapping uses profile and target `local`, a named first
MainBot ID of 1 and `$HOME/.noko/nokoapp/topics` beside the historical
tasks directory. Never read profile files. Require absolute trusted HOME,
walk without following links, create missing private directories with mode
0700 and enforce store ownership and ACL checks. No cwd fallback. Local
verbs authorize only their own operation there. Use slug as create title,
expected zero and observed order. Read the current key for replacement as
Rust did with `get_topic_versioned`. Submit once with independent target
and exact key under the existing exclusive lock. Never retry stale input.

Rust `open_tasks` seeds General. For a pristine default store only, include
`topic:general` with default settings in the initial candidate. Publish it
atomically with the first successful local create or on successful default
list or show-general initialization. This first open is an explicit exception
to read purity. Never seed on refusal, into an existing image or through
explicit selectors. Account for its order and capacity. Concurrent first
opens must not duplicate it. Never manufacture a row just for output.

Keep one pure decision in `topics` shared by create, replacement, validation
and replay. Use typed kind, optional requested mode and supported stored
mode. Keep legacy local as the zero value. Carry metadata through Topic,
View and locked policy reads. Preserve bot, scope, stale-before-lifecycle,
Active, Paused and Snoozed edit rules, overflow checks and unrelated fields.
Admission still needs current Active authority. Signed preview and commit
use the locked policy and existing topic-before-board ordering.

Under `crates/services` the Rust `noko-mesh/src/scheduler.rs` and
`tests/scheduler.rs` require exact `checkout:<slug>` capability for remote
presynced work. Bundle needs no warm checkout. Both retain node and tag
filters. `noko-mesh/src/sync.rs` and `noko-orchestrator/src/send.rs` reject
remote-ref. Test this prerequisite in the production placement decision
before the existing unsupported-remote refusal. A matching capability
cannot authorize remote work. Local Literal needs no checkout tag. No
workspace materialization, worktree creation, launch or new signed fields.

Reuse `topics/store`, `topics.img`, NKTP0001, checksum, exact EOF, 1 MiB
cap and all existing publication barriers. Read v1 and v2 as legacy local.
Keep v2 writes for legacy-only images. Reserve v3 as unsupported as pinned
by `tests/topics/check.py`. Use v4 when typed rows occur, appending per row
after policy a kind byte, little-endian u16 root length and bytes, then a
mode byte. Zero length and zero mode mean absent. Reject unknown tags,
noncanonical combinations, invalid paths and truncation before use. Keep
old bytes until rename and report Indeterminate on uncertain publication.
No second store, SQLite schema change, Turso or dependency changes.

## Acceptance after approval

* Add `verify:topic-repository-policy` under `tests/topic_policy` to the normal
  mise test aggregate. Preserve every prior task, assertion, count, proof,
  witness, seed, mutant and package guard. Check transitive imports and
  negative consumers. Keep pure topics independent of CLI, host and stores.
* Run real checked and speed noko processes with fatal bad memory and leak
  checks. Port every Rust CLI case using synthetic private local worktrees.
  Vary HOME, cwd, roots, slugs and lists. Check both streams and exit codes.
  Reopen after each change. Compare canonical child root, default bundle,
  presynced, omitted mode, explicit bundle, list clearing and all node states.
  Cross-read and edit the same image via explicit selectors. Check independent
  homes, General, unsafe or absent HOME, unrelated routes and no profile IO.
* Exercise every refusal above, slug and path boundaries, project with and
  without path, bad root, missing topic, wrong bot, stale order and revision,
  archive, no-op and corrupt images with recomputed checksums. Compare bytes
  and effects. Check legacy migration, allocation failures and publication
  cuts. Race edits and admission in both orders. A mode-only change must
  revoke old receipts and block stale signed commit even after switching
  back. Verify fresh local success and cold, wrong-tag and warm remote denial.
* Prove in Lean for arbitrary valid states that accepted replacement preserves
  identity, kind and root, projects the specified mode and lists and advances
  once. Prove refusal identity and old-key exclusion under later edits.
  Include positive witnesses and audit axioms. No holes or new axioms.
  Native checks own filesystem, parser and locking evidence.
* Model independently in Quint. Record init, operation and every input.
  Require deterministic ITF witnesses for both modes, retention, reset,
  incompatible kinds, remote-ref, stale edits and admission order. Replay
  decoded inputs through public production Odin decisions from an external
  consumer. Compare status, kind, root, mode, lists, revision, events,
  receipt and placement after init and every step. Require clean pass,
  compiled omission-to-bundle mutant failing specifically on retained
  presynced mode, then clean pass. Build failure cannot satisfy the control.
  Retain seeds and minimize real regressions under tests.

Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
Use `mktemp -d "$root/run.XXXXXXXX"` for private HOME and temp variables.
Clean only that run. Keep generated traces, binaries and logs under `.raven`.
Verification owns the foreground diff and scope checks and one pinned run
of `verify:topic-repository-policy`, `verify:topics`, `verify:topic-control`
and `verify:topic-delegation`. Record final exits and complete log paths.
The coordinator owns full integration. Independent Neon review checks
hardcoding, readability, product behavior, proofs and test integrity and
reports remaining gaps separately. No passing gate is claimed.
