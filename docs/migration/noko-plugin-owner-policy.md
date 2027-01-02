# Plugin owner policy

Design for Rust revision `a5e62e1aa6e2420f1a24de437dcba95ebf516340`, approved
by read-only design review. The implementation is described under integration
notes. Only the verification task establishes that it passes.

## Public contract

Route only `noko plugin config-dir` and `noko plugin config` through one
branch in `odin/cmd/noko/main.odin` before fallback. Leave other routes,
operator tables and spellings intact. Keep `Cli.plugin.config-dir` and the
six `plugin.config.*` bindings. No new transport.

Scan separate `--scope user|project` and `--working-dir DIR` after the
operation. Default to user and cwd. Resolve existing caller directories
before traversing private components. Reject missing values, unknown flags,
attached forms, ambiguous scopes, stray terminators and extra arguments.
Rust assigned repeated common options in order. Reject conflicting targets
as an explicit safety restriction for review. Usage exits 2 before storage.
Domain, authority and IO errors exit 1 with a bounded diagnostic on stderr
and no success output. Success exits 0. Mutations are silent.

| Tail after `plugin` | Checked behavior |
| --- | --- |
| `config-dir ID` | Validate the arguments and ID, then always refuse with exit 1. See the config-dir refusal below. |
| `config show` | Read both layers for either scope. Print deterministic merged TOML with the Rust line ending. Create nothing. |
| `config deny RULE` | Append once in the selected layer. |
| `config allow RULE` | Remove all exact user matches. Never erase a project denial. |
| `config set-auto-install on` or `off` | Store a boolean in the selected layer. Only user may select on. |
| `config set-sandbox true` or `false` followed by `--release ID` | True revokes the matching unsandboxed receipt. False needs immutable approval. Bare true is usage. Bare false is a policy refusal. |
| `config set-egress --release ID` | Require exactly `--clear` or one or more `--allow-host HOST` pairs. Clear revokes only the matching egress receipt. |

The surface catalog advertises `--ensure` and `--output` for config-dir.
The pinned command parser rejects both, and so does Odin. JSON output in
that dispatcher belongs to other operations. Preserve their JSON and the
seven commands' text behavior.

### config-dir refusal

Rust creates a user or project plugin store and prints
`store.paths(id).config`. The supplied source omits that path constructor.
Odin must not guess the layout. After argument, scope, working-dir and ID
validation it writes `plugin config-dir is unsupported` and a newline to
stderr, writes nothing to stdout and exits 1. It does this for both scopes,
whether or not a plugin or store exists. It creates no directory, file or
lock. This is an open parity gap. Closing it needs an authoritative path
layout and a reviewed revision of this contract.

Missing, extra or flag-shaped arguments exit 2. A flag-shaped argument
starts with `-`. One non-flag argument that fails the plugin ID grammar
writes `invalid plugin ID` and a newline to stderr and exits 1.

### Plugin ID grammar

The supplied source also omits `PluginId::parse`. Odin uses this
conservative grammar for `config-dir` and the release ID prefix.

- Only ASCII lowercase letters, digits and `-`
- 1 to 64 bytes
- The first and last bytes are a letter or digit

The whole string must match. This rejects uppercase, spaces, NUL, path
separators, dots, underscores, other punctuation and non-ASCII bytes.
`fixture` is valid and `INVALID!` is invalid. Odin may reject an ID that
Rust accepts. Record that as an open parity gap. Widening the grammar needs
the authoritative source and review.

## State and authority

1. Read user `XDG_CONFIG_HOME/noko/config.toml` or, only for unset or empty
   XDG, `HOME/.config/noko/config.toml`. Reject invalid absolute roots,
   backslashes, NUL and parent traversal. Project uses `WORK/.noko/config.toml`.
   Only absence means empty. Admit private single-link regular files owned
   by the caller, at most mode 0600 and 1 MiB, with valid UTF-8 TOML.
   Reject unsafe components, aliases between targets and malformed tables.
   Preserve unrelated user data through edits. Never import project fields
   outside the two restrictions. Refuse unsupported policy records, unknown
   registry versions or fields, duplicate identities and invalid source
   bindings. Never overwrite an unrecognized document with defaults.
2. Validate both layers before merging. Under `[plugin.exec]`,
   `denied_commands` is an array of strings matching
   `[a-z0-9-]+( [a-z0-9-]+)*` in full. Keep user order and append each
   unseen project rule in order. Membership is user OR project.
   `auto_install` is an optional boolean. Project false forces false.
   Project true or absence leaves user intent unchanged. Preserve absence
   in show. The historical consumer defaults absence to true and offline
   forces false. Show reports merged intent only. Launch policy belongs to
   the pinned adapter. Nothing here authorizes execution or installation.
3. Project edits admit only deny and off. Reject allow, on and both release
   operations including revocations with
   `project configuration cannot relax execution policy` before creating files.
   A scope flag, cwd, owner-looking name, imported record or matching digest
   in another store cannot confer authority. Never let a project target
   resolve to shared settings.
4. Bind the caller to the checked private directory and selected file.
   Use owner-only directories, descriptor-relative no-follow access and
   exclusive `.plugin-config.lock`. Reopen and validate under lock.
   Compare target identity and exact expected snapshot including absence
   at commit. Reject stale edits and changed authority. Apply the typed
   change to the current document. Publish a complete private sibling
   atomically under the lock and sync file and directory. Reject unsupported
   commit guarantees. Before publication every failure preserves the prior
   bytes or absence. Report uncertain durability after publication as an
   error and require reload. Never overwrite a concurrent winner to roll back.
5. Validate `PLUGIN@SEMVER+sha256:HEX` with the plugin ID grammar above,
   full SemVer and exactly 64 ASCII hex digits. Reject bad IDs with
   `invalid release ID`. Reject empty or flag-shaped host operands.
   Compare validated canonical hosts as sorted unique exact sets.
   Empty grants nothing. Only explicit clear requests removal. Never widen
   by suffix, wildcard or invalid-entry filtering. Require the historical
   host validator before accepting grants.
6. Rust held the plugin transaction lock through receipt publication.
   Grants require no project shadow, an installed user record in that
   store, an authenticated verified installation matching the entire record
   and exact release, a 64-hex signature digest, unchanged installed tree
   digest and a fresh identical registry read. Bind receipt kind, full
   release, installed digest, approval time and hosts to that transaction.
   A linked source or fabricated sidecar is insufficient. Recheck at commit.
   No equivalent Odin approval path was identified. Refuse opt-out and
   host grants with `sandbox opt-out requires an approved immutable release`
   or `egress approval requires an approved immutable release`. Rust revokes
   without grant proof. Until compatible durable receipt removal and locking
   exist, explicitly refuse true and clear too. Never substitute a preference
   bit or a successful no-op. Keep these parity gaps visible.

## Ownership

Use `odin/pluginpolicy` for typed settings, validation, merge and pure edit
decisions. CLI and replay import it without filesystem, transport, Miko,
database or test dependencies. Keep the commit operation and private TOML,
lock and descriptor helpers in `odin/pluginpolicy/local`. Expose scoped
reads and checked edits only. No public raw writer or trusted boolean.
Use `odin/plugincli` for argv, environment selection, formatting and exits.
Borrow argv and snapshots for one call. Copy retained values with the
caller allocator. Return owned results with one destroy operation. Release
partial allocations, locks, descriptors and owned scratch on every path.

## Acceptance after approval

- Add only `verify:plugin-owner-policy` in `mise.toml` and append it once to
  `tasks.test.depends`. Preserve existing commands, ODIN flags, Sonnet 5.6,
  SQLite through Hako, gitlinks and proofs. No Turso or new dependency.
  Use pinned mise tools. Missing prerequisites or incomplete evidence fail.
- Under `tests/plugin_owner_policy/` drive the linked Noko CLI in debug and
  `-o:speed`. Check exact streams, status, file bytes and fresh-process show.
  Vary IDs, roots, rules and order to catch constant outputs. Check that
  config-dir refuses in both scopes with exit 1, the exact diagnostic, empty
  stdout and an unchanged fixture tree. Check `INVALID!`, lengths 64 and 65,
  edge hyphens and separators. Check exit 2 for missing, extra and
  flag-shaped arguments. Check XDG fallback, separate homes and projects,
  working-dir selection, missing files, stable empty output and preservation
  of unrelated TOML. Confirm neighboring dispatch and output stay unchanged.
- Reproduce Rust's `delete` plus overlapping `delete`, `remove all` merge,
  false user plus true project, and true user plus false project. Deny
  `reader digest` twice. Allow it as owner while a project denial remains.
  Toggle owner on and off. Refuse project allow of `writer` without creating
  config. Check invalid spacing, non-array rules, string booleans, unknown
  imports, oversize files, unsafe links, target swaps and two stale writers.
  Check unchanged prior state after each refusal. Restore the fixture and
  prove the next authorized edit persists.
- Exercise old `set-sandbox ID off` and bare true at exit 2, bare false at
  exit 1, bad version and short or nonhex digest, mixed clear and hosts,
  empty, repeated and permuted hosts, project restrictions and unverified
  `example.test` grants. Probe shadow, foreign store, record and tree drift.
  Distinguish unconditional unsupported refusal from actual proof checks.
  Historical verified grant and revoke success remain open until exercised
  through real durable production support.
- Compile an independent public consumer and negative private-access probes.
  Check direct imports and pinned package helper source lists. Run tracking
  allocator, allocation failure, cleanup and failed publication probes.
  No test imports in production or copied decision logic in the driver.
- Run a warning-free Lean theorem over the same membership, optional boolean,
  scope, target equality and snapshot comparisons. Prove project monotonicity,
  repeated deny idempotence and unchanged state on stale or unauthorized
  edits. Check executable examples including empty sets. No placeholders or
  new axioms. Filesystem authentication and durability need native evidence.
- Model both layers, target, snapshot, competing write, approval availability,
  result and reload in Quint. Record operation and inputs from init onward.
  Require deterministic witnesses for every operation and refusal class.
  Replay decoded inputs through public production decisions. Compare every
  observable initially and after each step. Require mismatches for mutants
  dropping project rules, enabling project on, accepting stale writes or
  treating empty hosts as unrestricted. Restore and replay cleanly. Retain
  seeds and shrink genuine failures into regression traces under tests.
- Resolve `root=$(python3 -B scripts/odin_paths.py)` before HOME changes.
  Use `mktemp -d "$root/run.XXXXXXXX"` for TMPDIR, TMP and TEMP. Separate
  private Raven build, trace and fixture directories under `.raven`.
  Confine synthetic HOME, XDG, work trees and databases there. No symlink
  roots, broad cleanup, personal data, secrets, live providers, UI, sockets
  or external services. Only the harness runs foreground tools and CLI
  children. Product code never launches, installs, downloads or connects.
  Remove only owned scratch. Preserve complete logs separately.

## Integration notes

The new packages are `odin/pluginpolicy`, `odin/pluginpolicy/local` (package
name `pluginpolicy_local`) and `odin/plugincli`. The only shared source edits
are one import with one branch in `odin/cmd/noko/main.odin`, plus one task in
`mise.toml` listed once in `tasks.test.depends`. The `build:noko` vet list is unchanged. The new task vets the
new packages itself.

Narrower behavior than Rust, on purpose or still open.

- The TOML subset refuses floats, dates, inline tables, table arrays, dotted
  keys and multiline strings, including in unrelated user data.
- A rewrite drops comments and sorts keys, as the historical serializer did.
- A flag-shaped rule such as `-x` is a usage error. A stored one stays valid.
- A working directory containing a `..` component or a backslash is refused.
- A writer that loses a race gets `configuration changed, reload and retry`.
  A concurrent `config show` can report the same.
- `[plugin.exec]` keys other than `denied_commands` and `auto_install` refuse.
  Registry records are not read by these commands.
- No host grant is stored, so no host set is canonicalized. Every grant and
  revocation refuses. The historical host validator is still required.
- `config-dir`, `PluginId::parse` parity and verified release approval remain
  open gaps as described above.

Verification owns `git diff --check HEAD` and
`mise run --jobs 1 verify:plugin-owner-policy`. Record final exit status
and complete log path for each. The coordinator runs `mise run test` after
integration. Report proof scope, replay coverage, native results and open
compatibility gaps separately.
