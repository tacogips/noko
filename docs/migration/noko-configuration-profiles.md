# Revision-checked configuration profiles

First design. Implementation requires explicit approval from read-only design review.
The following is the proposed acceptance contract.

## Public boundary

Add one Darwin dispatcher entry in `odin/cmd/noko` with its own offline
`noko workflow serve --configuration-profiles --help`. Show the invocation,
token protocol, fields, limits, initial store requirement and retry rules.
Help needs no root, stdin, listener or provider.

```text
noko workflow serve --configuration-profiles --profile-dir ROOT --allow read|create-profile|switch-profile|remove-profile --once
```

Require exactly one mode, root and grant. Reject duplicates, extra arguments,
mixed modes in either order and missing flags before stdin, bind or store access.
Leave `--configuration --profile-dir ROOT --profile NAME --allow read|update-appearance --once`
independent. Never infer the selection from that NAME. Change no operator ordinal,
launch profile, provider grant, workspace selection or public HTTP surface.

| Grant | Catalog operation | Sole permitted field |
| --- | --- | --- |
| read | Selection observation | query `configuration` |
| create-profile | GraphQl.configuration.create-profile | mutation `createProfileConfiguration` |
| switch-profile | GraphQl.configuration.switch-profile | mutation `switchProfileConfiguration` |
| remove-profile | GraphQl.configuration.remove-profile | mutation `removeProfileConfiguration` |

Use the pinned odin-graphql schema, validation, coercion and execution.
Each mutation takes `input: ProfileConfigurationInput!`. Require exactly
`expectedRevision: Int!`, `expectedProfile: String!` and `name: String!`.
Support typed variables and literals. Query takes no arguments. All return
the selected fields of `Configuration` with `profile: String!`, `revision: Int!`
and `profiles: [String!]!`. Return the committed snapshot under the lock.
Read reloads from disk without publishing. No request supplies a root or path.

Reuse `oneshot_darwin.odin` and the private transport. Require 64 lowercase
hex bytes, LF and EOF on stdin. Announce only the ephemeral IPv4 loopback
GraphQL URL. Require one matching Bearer and one exact bound Host including
port. Reject duplicate headers for either and foreign or repeated Origin.
Keep the existing deadline, framing and single attempt even on denial.
Authenticate before domain access. Cap the body at 32 KiB, document at
8 KiB, response at 64 KiB and retain stricter transport limits. Bound parsing
and variables before recursion. Admit one operation and one unaliased root
with unique plain scalar selections. Reject batches, aliases, repeated roots,
fragments, directives, introspection, duplicate keys, extra inputs and
cross-grant fields before any resolver effect. Validate the whole document.
Reserve bounded response storage and prepare the selected result before commit.

## State and decisions

At Rust revision `a5e62e1aa6e2420f1a24de437dcba95ebf516340` the catalog
and configuration resolvers use the three admin mutations above. The provider
stores a sorted map, active name and checked signed revision. Its transaction
reads under an exclusive lock. Creation resets workflow paths and instance
events. The reopen fixture creates other at 11, switches at 12 and switches
back at 13. The new selection view omits assistant, server, appearance and
workflow data. Launch grants replace server scopes. Only membership and
selection writes advance this root counter. Settings keep their own u64 revision.

Require a private localconfig root with an initialized valid `default` profile.
Only an absent index bootstraps revision zero with this single active member.
After publication use only indexed members, even if default was removed.
Never enumerate directories as members. Unlike server defaults this requires
explicit local initialization. Use localconfig.resolve and valid_name for both
names. The local subset is `[a-z][a-z0-9_-]{0,31}`. The old server allowed
uppercase, leading digits or separators and up to 256 bytes. No normalization.

Maintain 1 through 256 unique names in ascending byte order, exactly one
active member and distinct valid store locators. Revision is 0 through
2147483647. Validate stored state first. Reject exhaustion before increment,
then compare both expected values with the same locked generation. Either
mismatch conflicts. Reject malformed or out-of-range inputs before dispatch.
For valid matching inputs apply exactly one rule.

* Create requires space and absence. Insert a fresh store and retain selection.
* Switch requires membership. Select the target even when already active.
* Remove requires an existing inactive name. Drop only its mapping.

Every success adds exactly one, including a same-name switch. Preserve all
unaffected mappings and settings. Rejection leaves the published state unchanged.
Use null data and fixed GraphQL errors. Map stale fences to
`CONFIGURATION_CONFLICT`, invalid operations and exhaustion to
`INVALID_CONFIGURATION`, busy to `CONFIGURATION_UNAVAILABLE` and unsafe,
corrupt or failed storage to `CONFIGURATION_IO_FAILURE`. Keep transport
and validation failures outside domain decisions. Never echo secrets, paths,
raw settings or OS errors.

## Ownership and publication

Keep the pure decision, index codec, locator resolution and transaction in
`odin/localconfig`. Share private file helpers with init, inspect and set.
Keep GraphQL and sockets out. A small `odin/configprofiles` adapter imports
localconfig and odin-graphql. The host owns argv, principal, listener and
one request arena. Borrow inputs only during dispatch. Copy retained names
into bounded owned snapshots. Release allocations, descriptors and locks on
every exit including cancellation. Keep fault injection out of release builds.

Use one versioned bounded root index (32 KiB maximum) containing only revision,
active name and sorted name to store generation entries. Reject unknown versions,
trailing bytes, invalid lengths, duplicate or inconsistent entries and invalid
referenced stores. Generation zero denotes only the original ROOT/default.
For creation exclusively mkdir a fresh private child of ROOT with a reserved
dot prefix and a random fixed-width hex generation. Resolve its real localconfig
store as child/NAME. Validate full paths including staging slack. Never adopt a
collision. Store only the generation identifier. Expose a localconfig lookup
for trusted callers to recover the actual Locator from membership. Direct
ROOT/NAME operations retain their existing meaning. Never shadow or overwrite
an unrelated ROOT/NAME. Removal leaves all directories intact. Reuse of a
logical name gets a fresh generation even for default.

Use the existing private absolute root walk, owner, mode, ACL, device,
single-link file and no-follow checks. Pin descriptors. Take the bounded
exclusive directory flock on ROOT before reading the index for any decision.
Serialize observations there too. Lock involved profiles after ROOT in name
order using the existing writer lock. Reread source settings under that lock.
Recheck named identities against pinned descriptors before publication.
Assume cooperating writers in a trusted private directory. Never use a path
existence check as authority to create or replace.

Start from initial_settings at revision 1. Today both configurable leaves
are paths. Reset them to effective runs and artifacts defaults. When the
appearance lane lands, share its validated color scheme through a typed
localconfig initializer and copy the active choice at creation. Test a
nondefault choice then. Never clone bytes, paths, registrations, event rules,
credentials or data. No second settings format or database.

Publish settings exclusively and sync the new directories through ROOT
before referencing them. Use the existing exclusive private stage, complete
write, file sync, identity recheck and atomic rename pattern for the index.
Use exclusive first publication. Index rename is the sole visibility point.
Sync ROOT before acknowledging. A precommit failure can leave an unreachable
generation. Never scan, adopt or recursively clean it. Clean only owned stages.
After rename a sync failure is uncertain. Report I/O failure and require
authenticated reread before retry, also after a lost reply. Never compensate
with another write. Readers see a complete old or new generation.

## Required evidence

Own `tests/configuration_profiles` and add `verify:configuration-profiles`
to mise.toml and the test aggregate. Follow verify:localconfig with pinned
tools, vetted debug and `-o:speed` real CLI binaries, checked allocator tests
and failure injection. Fail closed on missing prerequisites or empty coverage.

* Exercise offline help with stdin held open. Drive real authenticated
  loopback requests in both builds. Assert exact selected values, sorted names,
  errors, process exit and one-shot closure. Restart between writes and reads.
  Reproduce the fixture sequence 11 through 14 with isolated stores. Check
  original settings and data on switch back. Inspect both through real
  localconfig. Change one independently and verify both revision domains.
* Check stale revision alone, stale name alone, switch away and back, same-name
  advance, duplicate, missing switch and removal, active removal, 255/256/257,
  invalid names, negative, overflow and final legal increment. Race two real
  processes with matching fences and different valid targets. Require one
  commit and one conflict. Separately hold locks to force bounded busy.
* Deny writes on read and every wrong grant. Test mixed flags, bad token,
  incorrect Host, repeated headers, malformed JSON and GraphQL, oversized
  variables and documents, two mutation aliases and a valid first field
  followed by an invalid one. Assert zero dispatch or publication as applicable.
  Pair denials with an authorized positive control.
* Seed private synthetic sentinels, prior stores, corrupt indexes and settings,
  unsafe modes, links and replaced identities. Force generation collision,
  allocation, stage, short write, sync and rename failures. Compare bytes
  and reopen after each. Distinguish postcommit uncertainty. Remove and
  recreate after changing paths. Verify fresh defaults and untouched old data.
* Prove in a runnable adjacent Lean file that successful fenced steps preserve
  active membership and the count bound, advance within Int range and exclude
  a second success with the original revision. Prove rejection preserves state.
  Run Raven Lean without proof holes. This covers pure decisions only.
* Check an independent bounded Quint model with init, recorded inputs and
  deterministic ITF witnesses for every rule, independent stale fences,
  capacity, exhaustion and competing writes. Replay from init through the
  public production decision using only inputs. Compare status, revision,
  active name and full sorted membership each step. Require clean replay and
  specific mismatches for mutants dropping either fence, skipping same-name
  increment, accepting active removal or exceeding capacity. Keep minimized
  reproducible regressions under tests. Native tests cover persistence and wire.
* Run pinned deps.py checks before and after integration. Require the adapter
  to reach localconfig and odin-graphql. Forbid host, provider and runstore
  imports there and GraphQL in localconfig. Retain all existing exclusions.
  Compile an external consumer and a negative private-helper import control.

Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
Use `mktemp -d "$root/run.XXXXXXXX"` for synthetic HOME, TMPDIR, TMP, TEMP
and isolated fixtures. Separate build and trace paths under .raven. Clean
only the owned run. Use foreground child processes with bounded waits and
reap all children. No live services, real secrets, user data or UI.

After approval and implementation the verification node records complete
log paths and exit statuses for `git diff --check HEAD` and
`mise run --jobs 1 verify:configuration-profiles ::: verify:localconfig`.
Preserve earlier localconfig gates and proofs unchanged. The coordinator
merges dispatcher and aggregate entries, reconciles the appearance initializer
and runs `mise run test` on integrated sources. No checks are claimed here.
