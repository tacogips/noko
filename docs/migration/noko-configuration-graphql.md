# Profile configuration over local GraphQL

First design only. Implementation requires explicit approval from independent
read-only design review. Preserve the [runtime contract](graphql-runtime.md)
and the existing localconfig gates.

## Operator contract

At Rust revision `a5e62e1aa6e2420f1a24de437dcba95ebf516340` the configuration
resolver gated reads and admin changes separately. Appearance changes returned
a view. The server fixture changed light to dark and checked persisted state.
Port those outcomes to one existing local profile. Adopt the following local
syntax, defaults and wire types.

```text
noko workflow serve --configuration --profile-dir ROOT --profile NAME --allow read --once
noko workflow serve --configuration --profile-dir ROOT --profile NAME --allow update-appearance --once
noko workflow serve --configuration --help
```

Add a leading mode in the Darwin serve dispatcher after catalog interception.
Match these tails exactly. Use localconfig.resolve for the absolute root and
name. Freeze the locator and sole grant at launch. Reject mixed modes, extra
arguments, missing grants and invalid spellings with exit 2 before stdin,
bind or file access. Help exits 0 offline. Register and byte-test it in
odin/cmd/noko with syntax, grants, token, limits, defaults and examples.
Reserve this syntax and help route for later reviewed operator integration.
Leave the odin/operator ordinal table and other modes unchanged.

Integration notes. A later reviewed operator integration adds one entry for
`workflow serve --configuration` that reuses `CONFIG_SERVE_USAGE` and
`CONFIG_SERVE_HELP` from odin/cmd/noko. No ordinal is assigned here.

```graphql
query Read {
  configuration { profile revision profiles appearance { colorScheme } }
}
mutation Change {
  updateAppearanceConfiguration(input: {
    expectedProfile: "dev", expectedRevision: "1", colorScheme: "DARK"
  }) { profile revision profiles appearance { colorScheme } }
}
```

Both roots return the same non-null view. Read takes no arguments.
Change requires one non-null UpdateAppearanceConfigurationInput with
exactly the three required String fields above. Use non-null Strings for
profile, revision and colorScheme, a non-null appearance object and
`[String!]!` for profiles. Use canonical decimal Strings for positive u64
revisions to avoid GraphQL Int truncation. Return NAME and exactly [NAME]
from the grant after successful inspection or publication. Never enumerate
siblings or infer anything about other instances. Permit field subsets.
Expose no locator, leaves, host, environment, credentials or diagnostics.
Reject other fields and settings including assistant, server, storage,
profile administration and event sources. Never ignore extra input.

## State and ownership

* Keep odin/localconfig the only owner of ROOT/NAME/settings. Extend its
  bounded Settings value with an optional color enum. Keep format=1,
  the 4096 byte cap and all strict parsing rules. Permit one optional
  `color_scheme` line after either leaf or in any accepted key order.
  Render it last when present. Accept only canonical `light`, `dark` or
  `system` on disk. Fold ASCII letter case only on input. Reject whitespace,
  empty, unknown and non-ASCII values. Absence means logical `system`.
  Never consult OS preferences. Explicit system stays present.
* Init still emits the old revision 1 image. Never backfill on read or
  unrelated set. Set preserves presence and value. Keep its two leaf keys
  and existing show, effective show, validate, init, doctor and offline
  reload output contracts. GraphQL and the optional line expose appearance.
  Include presence and color in reload equality. Reject changed equal or
  older snapshots and retain the last admitted value. Admit newer whole
  snapshots. Old and extended profiles coexist independently. Older strict
  binaries will reject the added key. Do not promise downgrade support.
* Add a pure appearance decision and a narrow writer beside set. Reuse
  open_profile, the same exclusive profile lock, locked read_settings and
  publish. Check exact expectedProfile against the bound name before IO
  and at the owner boundary. Never use it to locate a file. Under lock
  require the current revision to equal the parsed expectation before
  checking exhaustion. On acceptance copy both leaves unchanged, store
  the normalized color and increment once even for the same color.
  Keep the lock through staging, file sync, atomic rename and directory
  sync. Concurrent cooperative writers with one head have at most one
  winner. No blind retry or second store.
* Put pure grant and one-use decision logic in odin/configgraph. Use
  bounded value copies and no filesystem, transport, provider or CLI
  imports. Compose it with localconfig and pinned odin-graphql in focused
  odin/cmd/noko files. Keep localconfig independent of configgraph and
  GraphQL. Keep schema backing storage alive through execution. Borrow
  request values only within the callback. Copy admitted values before
  arena release. Close descriptors and sessions on all paths. Transfer
  one response to transport and destroy other owned buffers exactly once
  with their original allocator.

## Admission and settlement

Reuse oneshot_darwin, runtime session checks and serve_one_with_executor.
Arm the 60 second lifetime and 61 second hard stop before blocking.
Require non-tty stdin with exactly 64 lowercase hex bytes, LF and EOF.
Bind verified IPv4 loopback on port zero. Print only the existing
`http://127.0.0.1:PORT/graphql` line. Require one exact Host matching
the announced authority and one matching bearer with full-length comparison.
Preserve framing and denial rules including 401 for failed authentication,
startup failure 1 and timeout 124. Reserve before serving. Rejection,
disconnect and timeout spend the attempt. Never queue a second request.

Use gql.mount and gql.execute_single_json with flowapi.service_limits().
Limit roots to one across the document. Keep 32 KiB body, 8 KiB document,
1024 tokens, depth 12, 128 container entries, 512 input nodes, 128 selections,
32 fragment expansions and 64 KiB response. Enforce recursive limits on
literals, variables and defaults before dispatch. Keep result and projection
caps. Require one operation, one expanded root occurrence and one included
root. Deny aliases, duplicate or skipped roots, mixed documents, unknown
fields even behind directives and invalid fragments or coercions. Authorize
the exact live principal, generation, kind and root. A required placeholder
query on a write mount always denies. No alternate parser or fallback.

Read uses inspect only. For change use a side-effect-free typed probe.
Project the candidate view from the checked expectation plus one, grant
and color. Guard overflow. Require exactly one probe and complete successful
bounded serialization. Reserve a fixed redacted error too. Recheck live
authority before the single owner call. Send candidate bytes only for a
confirmed matching result. No fallible projection after commit.

For each launch require
`success replies <= confirmed writes <= replacements <= write dispatches <= attempts <= 1`
on the write path. Reads and pre-dispatch denials have zero replacements.
Missing, unsafe, corrupt, busy, mismatched, stale and exhausted states
cannot publish. Preserve settings bytes on every pre-rename failure.
Keep distinct owner reasons. Return bounded redacted GraphQL errors with
null data and no partial view. Directory sync failure after rename is
uncertain durability. A lost reply may hide a commit. Never claim rollback
or retry automatically. Reopen with a fresh read before another change.

## Acceptance and evidence

1. Extend existing localconfig tests and reuse the diff and control gate
   harness patterns. In both debug and `-o:speed` run checked allocator
   tests, failure injection, external consumers and real CLI processes
   over authenticated loopback. Exercise allocation failure, cancellation,
   cleanup and response ownership. Use deps.py with the pinned collections
   to require both owners from the host and forbid outward imports from
   each owner. Compile positive public consumers and negative private
   probes. Require the intended visibility diagnostic.
2. Init dev and a sibling. Also seed a noncanonical key order legacy file
   with both leaves and a second root with the same name. Compare exact
   bytes and directory entries around reads and refusals. Check legacy
   system, explicit light, DARK to dark, same-color advance and fresh
   process reopen. Compare selected response fields and exact persisted
   revision. Run both show forms, validate, doctor, offline reload, set
   and repeat init after change. Check old output oracles, retained color,
   preserved leaves and reload rollback. Check untouched sibling and
   second root. Scan all outputs for synthetic path, environment, token
   and sibling markers except the required launch URL.
3. Exercise help, bad argv and stdin, wrong or duplicate Host and bearer,
   bad framing, timeout, disconnect and refused reuse. Test both reversed
   grants, unknown child, unsupported mutation, duplicate spread, hidden
   invalid selection, malformed variables, recursive limits and bad colors.
   Assert zero owner calls on admission failure. Test wrong name, stale
   revision, zero, leading zero, overflow and u64 maximum. Hold the lock
   for busy. Race two live writers at one tuple and race against CLI set.
   Require exactly one confirmed winner under healthy IO, stale or busy
   loser, one increment and the complete winning image. Retry the loser
   explicitly at the new head. Check both increments and the last accepted
   value for each key.
4. Test empty, truncated, duplicate, unknown and malformed settings,
   4096 and 4097 bytes including invalid padding. Check the size guard
   separately from grammar. Refuse missing paths, relative roots, links,
   hardlinked settings and unsafe permissions. Inject pre-rename and
   post-rename sync faults. Check cleanup and actual reopened state.
5. Add a runnable Lean proof beside the owner. Model bytes as an arbitrary
   prior image with replacement only on admitted commit. Prove identity
   for reads and refusals, necessary grant and tuple equality for replacement,
   exact bounded successor, leaf preservation and exclusion of a second
   success at the old head. Require a negative control. This proves the
   transition under atomic publication assumptions. Native tests cover
   parsing, filesystem behavior and transport.
6. Check an independent Quint model from init with recorded action inputs
   and deterministic witnesses for read, denial, competing writes, busy,
   corrupt, exhausted, uncertain and reopen. Replay through public production
   decisions from a separate Odin package. Compare grant, attempt, status,
   replacement, revision, leaves and color after init and every step.
   Derive actuals solely from inputs and prior actual state. Require targeted
   mutants allowing read writes, ignoring name or revision, dropping color
   or advancing twice to fail at the intended witness. Retain seed and trace
   on divergence. Check in only minimized reproduced regressions under tests.

Add `verify:graphql-configuration` in mise.toml and include it and any new
test tasks in the test aggregate. Retain `verify:localconfig` unchanged in
strength. Use pinned tools and fail closed on missing prerequisites.
Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
Use `mktemp -d "$root/run.XXXXXXXX"` for private scratch and redirect HOME,
TMPDIR, TMP and TEMP there. Separate fixtures by mode and case. Keep builds,
verification binaries and traces in separate Raven-managed paths under
`.raven`. Clean only the owned run. Use synthetic private fixtures and
loopback only. No live providers, real secrets, user data, UI or external
services.

After approval and implementation the verification node owns these checks.

```sh
git diff --check HEAD
mise run --jobs 1 verify:graphql-configuration ::: verify:localconfig
```

Record final exit status and complete log path for each. Incomplete logs
leave the gate open. The coordinator runs `mise run test` on integrated
sources. No verification result is claimed by this design.
