# Local web user administration

First design. Require explicit approval from read-only design review before implementation.
The reference is Rust revision `a5e62e1aa6e2420f1a24de437dcba95ebf516340`.
Use the four CLI rows in `catalog_rows.rs`, the parser and execution in
`security.rs`, config admission, passkey storage and invitations.
Keep the regressions from `cli_auth.rs`, `passkey_users.rs` and `passkeys.rs`.

## Entry and ownership

Add one exact `args[1] == "auth"` branch after root help in
`odin/cmd/noko/main.odin`. Guard the length and exit with
`authcli.process_main(args[2:])`. Dispatch once. Preserve fallback, root help,
operator tables, service keys and workflow grants.

* `odin/authcli` owns argv, environment, config selection, rendering and exits.
* `odin/authusers` owns pure validation, lifecycle decisions and projections.
  Replay imports this package without filesystem, clock, CLI or provider setup.
* `odin/authusers/local` imports those decisions. It alone opens the private
  store, obtains time and randomness, and commits changes. Expose invite, list
  and both revocations to the CLI and future server. Keep codecs, lock handles
  and writes private. No transport, test, grant or provider imports.

Borrow inputs for one call. Return owned rows and issuance buffers with a
caller allocator and explicit release. Wipe transient token buffers. Defer
release of handles and partial allocations on every return. Check allocation,
length arithmetic in signed locals, conversions, clock and output errors.

## CLI contract

| Tail after `noko auth` | Successful stdout |
| --- | --- |
| `invite NAME` | `<origin>/#invitation=<token>` then `Expires: <RFC3339 UTC>` on a second line |
| `users` | Pretty JSON array with two-space indentation. Empty is `[\n\n]\n` |
| `users --output json` | Compact object with one `users` array |
| `users --output text` | Headerless TSV of UUID, name and `enabled` or `disabled`. Empty emits nothing |
| `revoke-user NAME`, `revoke-key ID` | Silent |

Terminate lines with LF. Sort all rows by exact name bytes. Include disabled
users. JSON rows contain only `enabled` as a boolean, `id` and `name` in that
order. Escape strings correctly. Never render keys, digests or invitation
metadata in lists. Print the creation token once on stdout after commit only.

Missing or empty action and leading `-h` or `--help` return 0 immediately.
Print `Usage: noko auth <invite|users|revoke-user|revoke-key|devices|approve-device|revoke-device>`.
The three device verbs are described in
[administrator approval of a waiting device](noko-device-approve.md).
Recognized actions accept either help flag and print the same line.
Append `Options: --output <text|json>` only for users. Help bypasses final
arity only. Still reject unknown actions, unknown dash options, a second
operand and missing or invalid output values. Only users accepts repeated
`--output` pairs. Last wins. Otherwise enforce the table exactly.
Parse and help perform zero store, config, clock or entropy calls.

Success exits 0. Syntax, missing or empty `NOKO_WEB_ORIGIN` and config
admission errors exit 2 in that order. Service errors and failed writes
exit 1. Give a specific safe diagnostic on stderr. Distinguish invalid origin,
origin mismatch, invalid request, disabled, missing, capacity and unavailable
store. Never echo sensitive inputs or dump parser data.

## Config admission

`odin/authcli` owns a private read-only reader for this file. No existing
Odin package admits it. `odin/localconfig` reads a different format. The
`servicemanifest` TOML reader is private and specific to manifests. Do not
change either one. The reader never creates or repairs anything.

Require `HOME` even when XDG is set. It must be nonempty UTF-8 and absolute,
with no control bytes or `..` component. Use `$HOME/.config` when
`XDG_CONFIG_HOME` is unset or empty. A nonempty value follows the `HOME`
rules. An invalid value exits 2 with no fallback. The file is
`noko/config.toml` under that directory.

Walk from the filesystem root without following links. A missing component
or leaf means absent config. A symlink or non-directory ancestor is invalid.
A symlink leaf is invalid, including a dangling one. Every other inspection
error is invalid. Parent owner and mode are not checked. Open the leaf
without following links and without blocking. Check the open descriptor.
Require a regular file, effective user ownership, link count one and no
permission or special bit outside 0600. Read at most 1 MiB. One extra byte
is a refusal. Require UTF-8. Invalid admission exits 2 and touches no store.

The reader accepts this TOML subset.

* Blank lines and comments.
* `[name]` and `[name.name]` headers with bare ASCII names.
* `key = value` with one bare ASCII key.
* Basic strings with standard TOML escapes and literal strings.
* Booleans and decimal integers that fit signed 64 bits.
* Arrays of strings, on one or more lines, with an optional trailing comma.

Refuse duplicate keys, duplicate headers and a name used as both value and
table. Refuse every other construct anywhere in the file. This includes
quoted or dotted keys, inline tables, arrays of tables, floats, dates,
multiline strings and a byte order mark. The historical reader accepted
some of these. That difference is a recorded gap and fails closed.

| Table | Admitted keys and rules |
| --- | --- |
| `paths` | Only `database`, `artifact_root`, `event_root`, `web_auth_root`. Strings |
| `tools` | Only `git_executable`, `voice_helper_path`. Strings |
| `plugin.catalog` | Only `url` and `registry_id` as strings and `keys` as a string array |
| `sandbox.default_container` | Only `profile`, `runtime`, `image`. Strings |

All keys are optional. An unknown key or wrong type in these tables is
invalid. So is a nested table below them or a non-table `paths` or `tools`.
Ignore other keys and tables after syntax and duplicate checks. A non-table
`plugin` or `sandbox` value is also ignored.

Every `paths` and `tools` value must be absolute, with no control bytes or
`..` component. `database` needs a filename and a non-root parent. It must
not be an existing directory. The three root values must not be `/`.
`artifact_root` and `event_root` must not be existing regular files.
`profile` and `image` must be nonempty with no whitespace. `runtime` must be
`apple-container`, `docker` or `podman`.

Use the admitted `web_auth_root` directly. Default to `$HOME/.noko/web-auth`
when the file or key is absent. Ignore `NOKO_WEB_AUTH_ROOT` and legacy Riela
storage. Never fall back after invalid config or initialize other paths.

The historical path resolver and URL validator are not in the reference.
The path rules above are this port's explicit contract. `url` is checked
for type only. URL validation parity stays open for the config owner.

## Origin admission

Require literal `https` with a DNS domain or `http` with localhost only.
Use canonical ASCII host and effective port for store identity. Retain the
accepted input origin for issuance. Enforce 253 host bytes and 1–63 bytes
per label with ASCII alphanumeric ends and only internal hyphens or
alphanumerics. Reject IP forms, empty labels, trailing dots, empty or invalid
ports outside 1–65535, userinfo, paths including a trailing slash, queries,
fragments, percent escapes, backslashes, controls and whitespace.

## Lifecycle invariant for review

Within one effective owner, root and canonical origin, each exact name has
one stable nonzero UUID. Names and IDs are unique. Disabled never returns
to enabled. Credential IDs are globally unique within the store and bound
to one user. Revoked never returns to active. Every invitation belongs to
an enabled user. Time alone cannot write. A refusal preserves all records.

1. Trim Unicode whitespace on invite only. Require 1–100 UTF-8 bytes and
   no control characters. Stored names must already be trimmed. Use trusted
   system randomness for UUIDv4 and 32 fresh bytes per invitation. Use
   existing unpadded base64url and SHA-256 APIs. Persist only the encoded
   digest of the 43-character token, user ID and checked UTC expiry at
   `now + 900 seconds`. Refuse overflow and collisions.
2. Keep invitations with `now < expiresAt`. Require fewer than 256 survivors
   before insertion. Reuse an enabled user's ID even at 1024 users.
   Refuse disabled names and new users at capacity. Commit pruning, user
   creation if needed and insertion together. Multiple live invites may
   coexist. Failure also rolls back pruning.
3. Revoke by exact name. Disable and remove all that user's invitations
   atomically. Preserve credentials and every other user. Revoke by exact
   credential ID even under a disabled user. Change only its revoked bit.
   Unknown targets fail with 1. Both repeats return 0 without publishing
   or applying a second change. Listing never prunes or writes.

Use the historical v2 local store at `credentials.json` with `store.lock`.
Require owner-only directories and single-link regular files under 0700
and 0600 policies respectively. Walk without following links. Check owner,
root and lock identity again before publication. Missing state reads empty.
Serialize writers under exclusive lock, reread, validate, apply once and
validate again. Sync a private sibling, atomically replace and sync the
directory. Preserve the original on prepublication failure. Report uncertain
durability or postcommit output failure explicitly. Never retry blindly.

Bound reads and writes to 4 MiB. Check the stored origin before the version.
Reject wrong version or origin, malformed or duplicate fields, unknown
fields, legacy handles, invalid relationships and bad digest encodings.
Missing `invitations` defaults to empty.

## Passkey records are unsupported

This checkout has no trusted WebAuthn or COSE decoder. This port adds none.
Support only users whose `credentials` array is empty. Any nonempty array
makes the whole store unavailable. Do not decode, copy or rewrite entries.
`invite`, `users`, `revoke-user` and `revoke-key` then exit 1 and leave
`credentials.json` unchanged. This applies even to unrelated users.

Operators cannot list or disable users in an enrolled store with this port.
They need the historical server for that store until the passkey lane lands.

`revoke-key` still calls the durable service. It returns missing with exit 1
for an absent store or a store with no credentials. It returns unavailable
with exit 1 for a store with a credential entry. It never writes.

Durable known-key revocation and its repeat success are an explicit parity
gap. Credential binding, sibling preservation and repeat revocation remain
pure decisions in `odin/authusers`. Lean and Quint replay cover them with
symbolic IDs. That evidence does not claim durable key support. The separate
WebAuthn passkey lane must supply a trusted decoder, lift the refusal and
add real CLI key revocation tests. The 32-key limit moves with that lane.

HTTP status, registration and login options and finish, device flows,
logout, challenges, signatures, counters and live session invalidation
remain separate. Later verified registration must recheck the enabled owner
and strict expiry and consume once with credential insertion. Issuance
alone grants no login. Add no crypto or registration shortcut.

## Acceptance and evidence

* Run the real pinned Noko CLI in debug and `-o:speed`. Assert exact streams,
  exits and filesystem effects across fresh processes. Cover all help paths
  with unusable config, bad grammar, repeated output, missing origin,
  localhost with port, HTTPS, invalid origins above and mismatched reopen.
  Exercise configured and default roots with ignored decoys. Snapshot absent
  and existing stores around reads, refusals and repeat operations.
* Issue out of order with varied names, case, escaping, Unicode, controls
  and 100/101 byte boundaries. Check all formats, stable IDs, independent
  roots, repeated issuance, disable, refused reinvite and unknown targets.
  Inspect creation in private memory only. Check shape, uniqueness, expiry,
  digest correspondence and absence of plaintext elsewhere. Never copy
  values to logs, snapshots, traces, assertions or reports.
* Reopen synthetic v2 fixtures with two users, invitations and empty
  credential arrays. Verify targeted and repeat user revocation and unchanged
  peers. Verify `revoke-key` exits 1 as missing. Add a fixture with an inert
  credential entry on one user. Require all four operations to exit 1 as
  unavailable, with identical file bytes and identity. The entry is not a
  usable Passkey and proves refusal only.
* Exercise unsafe store files, links inside fixtures, v1, legacy fields,
  oversized state, duplicate IDs, concurrent writers and failed publication.
  Inject allocation, entropy, time, lock, sync and output failures. Check
  release with tracked memory. Remove each injected fault and reopen to
  verify the actual commit boundary.
* Test config admission through the real CLI. Cover absent parents and leaf,
  dangling and live symlinks, a symlink ancestor, FIFO, hard link, mode 0644,
  1 MiB and one byte over, bad UTF-8, `HOME` missing, empty and relative, and
  XDG empty and relative. Cover each accepted value form and refused syntax,
  unknown and mistyped strict keys, ignored tables and each path and
  container rule. Require exit 2 and no store effect for every refusal.
* Drive production decisions with controlled time at 899, 900 and 901 seconds,
  255/256 live invites, 1023/1024 users, collision and maximum time.
  In package-local Lean prove successful insertion requires strict survivor
  count below 256 and safe addition, equality expires, and revocation is
  idempotent, preserves peers and leaves no invite for the disabled user.
  Prove refusal identity. Run warning-free proofs and executable boundary
  examples with pinned Lean. No placeholders or added axioms. These claims
  cover comparisons and transitions only.
* Model two users, keys, invite ownership and deadlines, clock, capacity,
  scope validity and commit outcome in Quint. Start with `op = "init"`.
  Record inputs and post-state including result and changed flag. Use
  descriptive names and parenthesized action predicates. Require deterministic
  witnesses for success, expiry, saturation, wrong scope, disabled, missing,
  repeat, peer preservation and rollback. Use symbolic IDs only. Replay
  init and every step through public production decisions from an independent
  Odin consumer. Derive actual state from inputs alone. Compare every field.
  Require rejection at the intended step for mutated expiry equality, count,
  target, repeat write and rollback. Restore and require clean replay.
* Compile independent public consumers and negative private access probes.
  Check direct imports and transitive compiler sources with the package
  dependency helper and existing collection flags. Require the real main
  route and store dependency. Reject provider or transport leakage and
  fixture-specific answers. Vary inputs and remove the hook in a private
  probe copy to require a failing CLI check. Restore and rerun the probe.

Add exactly one `verify:auth-users` task to `tasks.test.depends` in
`mise.toml`. Use the existing Raven runner and pinned build dependencies.
Keep all existing checks, ODIN flags, Sonnet 5.6, gitlinks and Hako SQLite
without Turso. Missing tools, witnesses or incomplete evidence fail closed.

Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
Use `mktemp -d "$root/run.XXXXXXXX"` for private tool scratch and set
TMPDIR, TMP and TEMP together. Inside the checkout's private Raven run
separate binaries, traces and synthetic fixture trees. Confine child HOME,
XDG, temp paths and databases there. Use no symlink roots, network,
providers, UI, real accounts or outgoing invitations. Clean only exact
fixture-owned paths. Keep sanitized deterministic logs with status and
full path. Retain failing seeds and minimize secret-free regressions under tests.

The verification node owns these foreground checks after implementation.

```sh
git diff --check HEAD
mise exec -- odin check odin/cmd/noko -thread-count:1 -no-entry-point -vet
mise run --jobs 1 verify:auth-users
```

The coordinator runs `mise run test` on integrated sources. Report proof,
model, native and CLI results separately. No checks have run in design.

## Integration notes

* `odin/cmd/noko/main.odin` gains one import and one `auth` branch.
* `mise.toml` gains `verify:auth-users` and lists it in `test`.
* The gate is `tests/auth_users/gate.py`. Real CLI cases are in
  `tests/auth_users/cli.py`.
* A later web handler opens `authlocal.Service` with the admitted root and
  origin. It calls `invite`, `users`, `revoke_user` and `revoke_key`, then
  releases returned values.
* Registration must add invitation consumption beside credential insertion
  in the same locked commit. Neither exists yet.
* Staging files left by a killed writer are inert and are not removed.
* The root and origin checks accept `xn--` labels without punycode
  validation. The historical URL parser validated them.
