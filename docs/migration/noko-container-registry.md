# Local container registry and default selection

First design. Read-only design review must explicitly approve this contract
before implementation. All checks remain open.

## Scope and ownership

The baseline is Rust a5e62e1aa6e2420f1a24de437dcba95ebf516340.
Use the surface catalog, sandbox command, registry reader and store,
container inventory and CLI integration cases for these five CLI operations.

Add one exact `sandbox`, `container` branch in `odin/cmd/noko/main.odin`
before fallback. Pass the remaining argv intact. Preserve root help,
near matches, sandbox run, setup, discovery and all other routes.
Leave operator tables, provider policy, Sonnet 5.6, gitlinks and existing
proofs alone.

* `odin/containerregistry` owns typed snapshots, validation, transitions,
  ordered views and selection. Replay and independent consumers import it
  without CLI, filesystem, process, provider or database dependencies.
* `odin/containerregistry/store` owns private file handles, TOML and locked
  updates. Expose snapshot reads and typed changes. Keep commit helpers private.
* `odin/containercli` owns argv, host configuration, bounded availability
  checks, rendering and exits. Use the same production decisions in every mode.
  Borrow argv and views only during their owner's lifetime. Copy retained data
  into the caller's snapshot allocator. Provide one destroy operation. Release
  partial allocations, locks, descriptors and child resources on every exit.
  Check sizes before arithmetic and conversion. Subtract lengths as Odin int.

## Public grammar

Append one row to `noko sandbox container`. Here `TARGET` means
`--runtime R --image I [--runner-path P]`. Output defaults to text.

```text
register NAME TARGET [--replace]
list [--output text|json]
show [NAME | --default] [--resolve] [--output text|json]
default NAME
default TARGET
default --clear
remove NAME [--force]
```

Allow interleaved options and separate or nonempty attached values.
Reject duplicate, unknown, misplaced, short or valued boolean flags,
missing values, extra operands, mixed default forms and unsupported output.
Accept only `podman`, `docker` and `apple-container`. Bad syntax, unknown
runtime and relative runner paths exit 2 before store access. Preserve
`runner path must be absolute`. Write diagnostics to stderr without a
success payload. Successful writes are silent. Success exits 0.
Ordinary validation, lookup, storage and output failures exit 1.

List names in ascending ASCII order. JSON list wraps rows in
`{"containers":[]}`. Named show returns one row. Its exact keys are
`name`, `runtime`, `image`, `runner_path` and boolean `default`.
An absent path is JSON null. Bare show and `show --default` return
`{"profile":"NAME"}` or the concrete triple `runtime`, `image`,
`runner_path`. Resolved show returns only that triple with the actual path.
Emit compact escaped JSON with a final newline. Text prints each object's
keys in lexical order as `key: value` lines. Replace underscores in keys
with spaces. Print raw strings and JSON scalar spellings. Flatten list rows.
Empty text list prints `No container profiles configured.` and a newline.

## Durable invariant

Use one private `containers.toml` under the environment's absolute application
root. Bind the ordinary CLI to `$HOME/.noko` with an explicit absolute HOME.
Fail closed without a safe root. The historical file is itself an input
contract shared with existing readers. A second SQLite copy could disagree.
Keep existing SQLite use through Hako intact. Add no Turso or new dependency.

The snapshot is a unique map of at most 256 profiles and one optional
default. A default is either a live name or an independent complete target.
Only a referenced name has the default bit. Never infer a default.

* Decode at most 256 KiB of UTF-8 TOML. Allow optional `profiles` and
  `default` only. Read `[profiles.NAME]`, a string default or a `[default]`
  table. Require runtime and image strings. Admit optional `runnerPath`
  and Podman-only `cgroupManager` in `systemd`, `cgroupfs`, `auto`.
  Preserve untouched fields. No CLI cgroup option or output field exists.
  Reject duplicate keys, unknown fields, wrong types, partial targets,
  dangling names and malformed or oversized files as a whole.
* Registration names match `[a-z0-9][a-z0-9-]{0,62}`. Existing file names
  may match `[A-Za-z0-9][A-Za-z0-9_-]{0,63}`. Reserve `auto`, `default`
  and the three runtime spellings in both. Compare exact bytes.
  Images match `[A-Za-z0-9][A-Za-z0-9/:@._-]*` with at most 512 bytes
  for new targets and 1024 on read. Paths start with slash and have at
  most 4095 further bytes. Reject controls, empty, dot and parent components.
* Register inserts without selecting. An existing key requires `--replace`.
  Replace the whole target, retaining any reference by name. Allow replacement
  at capacity. Default by name requires membership. Concrete default copies
  the target. Clear is idempotent and preserves every profile.
* Remove requires membership even with force. Refuse a selected name unless
  forced. Forced removal clears that reference in the same commit. Preserve
  unrelated and concrete defaults. Removed names stay absent across reopen.
  Re-registration never restores a cleared selection.

Missing directory or file means empty on read. List and show never create
a directory, lock, file or database. Missing named show reports
`container profile unavailable`. Missing default reports
`no default container is configured`. Never repair corrupt state on read
or overwrite it on mutation.

Only writers may create private infrastructure. Walk without following links.
Check effective ownership, private directory mode 0700 and single-link regular
files mode 0600 including `container-registry.lock`. Lock exclusively and
reload under lock before deciding. Serialize, bound and reparse the candidate.
Sync a fresh private sibling, atomically rename and sync the directory before
acknowledging. Publish no stale snapshot. Refusal or pre-rename failure leaves
registry bytes unchanged. After rename a sync failure reports uncertain
durability and requires reopen. Never promise rollback then. Readers see a
whole old or new snapshot. Remove only owned scratch files.

## Resolution is read only

Only `show --resolve` may check availability. Decide from one snapshot before
any probe. A named request uses exactly that profile and ignores default
overrides. For an implicit or explicit default read admitted
`[sandbox.default_container]` settings from private `config.toml`.
Historical fixture environment labels wrote config keys. Do not add ambient
override aliases. Configuration extraction errors exit 2.

1. A configured `profile` must exist. Any supplied `runtime` must agree.
   Its runner stays bound. A valid configured `image` wins.
2. Otherwise use configured runtime before stored runtime. Use configured
   image first. Inherit stored image and runner only for the same runtime.
   A changed runtime needs its own image. Reject incomplete or invalid
   selections without searching for an installed alternative.
3. Refuse Apple as `not admitted`, even with a stored runner. For Docker
   and Podman honor the explicit runner first. Only if absent search absolute
   PATH entries in order. Never retry another runner on failure. Enforce
   local engine selection before launch. Respect Docker host before named
   context before local default and Podman host when set. Reject remote,
   malformed or unreadable selections. Pass the admitted engine arguments.
   Allow only direct `image inspect IMAGE` after those arguments. Inherit
   only HOME, PATH and XDG_RUNTIME_DIR. Bound each stream to 64 KiB and
   time to five seconds. Cancel and reap on failure. Require normal exit 0.

Registry read and resolution failures exit 125 under resolve. Distinguish
missing default, profile, runtime or runner and `image is unavailable`.
No host fallback. No probe for registration, other mutations, plain reads
or rejected selections. No container run, pull, startup, installation,
provider, service or policy change. Document any unsupported durable form
or admission path as an open gap and refuse it explicitly.

## Evidence required for acceptance

* Prove the production removal comparison in Lean. For valid map M and
  default D, accept exactly when `n ∈ M ∧ (D ≠ named n ∨ force)`.
  Prove rejection is identity, success erases only n and clears D exactly
  on equality, and live references remain live. Run the pinned proof with
  no warnings, axioms added or placeholders. Exercise the same predicates
  in native truth tables. This theorem assumes a valid snapshot and says
  nothing about IO durability.
* Model two distinct names, changing targets, bounded capacity, all default
  variants, invalid requests, unavailable inventory, refusal, failed commit
  and reopen in Quint. Record operation and inputs from init onward. Check
  reference integrity, ordered views, unchanged reads and refusals, selected
  target and probe count. Use descriptive identifiers and parenthesized
  boolean action expressions. Require deterministic witnesses for both sides
  of each guard. Replay decoded inputs through public production decisions.
  Compare full state, status, view and probe intent at init and every step.
  Reject mutants that bypass duplicate or force checks, clear unrelated
  defaults, trust stored availability or ignore explicit selection. Restore
  pristine fixtures and require clean replay. Minimize genuine divergences
  before keeping regression traces under tests.
* Run independent importing consumers, private access refusal and transitive
  import checks. Test allocator failure and leaks in both modes. Exercise
  the actual pinned debug and `-o:speed` noko binaries across fresh processes.
  Compare exact streams, codes and reopened state. Vary fixture names,
  paths and images to catch hardcoding. Cover malformed argv, near routes,
  empty reads, sorted multi-row JSON and text, escaping, duplicate demo
  then replacement from Podman to Docker, both default forms, clear,
  forced and refused removal, stale lookup and re-registration.
* Check both sides of each size bound, legacy names, optional fields,
  invalid paths, damaged files, unsafe links and modes. Compare bytes and
  directory contents on read and refusal. Interrupt before publication,
  reopen, restore and retry. Exercise post-rename uncertainty. Race two
  writers on distinct keys and on one duplicate. Require both distinct
  updates and exactly one duplicate winner. Check scope isolation.
* Use synthetic private HOME, XDG, config, stores and PATH with recording
  local doubles through normal CLI dispatch. Assert zero hidden calls across
  all five actions and exact argv, environment and count on allowed inspect.
  Cover conflicting overrides, explicit name versus another default,
  same and changed runtime, missing runner, failed inspect, timeout,
  remote refusal and Apple denial. Restore a working double and retry.
  Never touch live engines, credentials, user data, network or GUI.

## Open gaps

* The reader accepts a bounded TOML subset. Inline tables, dotted keys,
  arrays of tables and multiline strings refuse the whole registry. A rewrite
  drops comments.
* `config.toml` settings must use the `[sandbox.default_container]` table with
  single line strings without escapes. Other spellings of that table exit 2.
* The historical engine argument helper is not in the reference. The port
  passes `--host` for Docker and `--url` for Podman with `CONTAINER_HOST`.
* Only macOS has a private store. Other platforms refuse every operation.
* A process killed before rename leaves its scratch file. Nothing removes it.

## Integration handoff

Add only `verify:container-registry` to `mise.toml` and append it once to
`tasks.test.depends`. Preserve all prior tasks and ODIN flags. Resolve
`root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Use
`mktemp -d "$root/run.XXXXXXXX"` for isolated TMPDIR, TMP and TEMP.
Use private Raven run directories for fixtures, builds, binaries, traces
and reports with separate scratch and cleanup scopes. Clean only owned
artifacts. Fail on missing pinned tools, incomplete logs or missing witnesses.

Verification owns these foreground commands after implementation.

```sh
git diff --check HEAD
mise exec -- odin check odin/cmd/noko -thread-count:1 -no-entry-point -vet
mise run --jobs 1 verify:container-registry
```

Record each final exit status and complete log path. Report proof, model,
replay and native coverage separately. The coordinator runs `mise run test`
on integrated sources. No implementation or verification is claimed here.
