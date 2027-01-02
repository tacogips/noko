# Local plugin configuration and owner consent

Design on `8560d038`, approved by Neon. This revises only the
three unsupported operations in [owner policy](noko-plugin-owner-policy.md).
Keep the [local lifecycle](noko-local-plugin-lifecycle.md) safety checks.

## Command contract

At Rust `a5e62e1a`, follow `src/commands/plugin.rs`, its `config.rs` and
`acquire.rs`, and `crates/services/noko-plugin/src` below. Keep the existing
dispatcher, separate common flags anywhere after the operation, user and
cwd defaults, existing working directory check and conflicting repeat refusal.
Usage errors exit 2 before storage. Domain and IO failures exit 1 with a
bounded diagnostic and empty stdout. Success exits 0 with empty stderr.

* `plugin config-dir ID` prints one absolute path and LF. Select
  `HOME/.noko/plugins/config/ID` or for `--scope project` use
  `WORK/.noko/plugins/config/ID` with `--working-dir DIR` selecting WORK.
  As in `registry/storage.rs` create or reopen the private store with
  `.registry.lock`, installed, config, state and logs. Initialize only an
  absent store. Refuse unsafe or partial existing stores. Check an existing
  leaf but never create it, require registration or write an index.
  Reject `--ensure`, `--output`, flag operands and extras.
* For these operations intersect the current ID rules with
  `manifest/validate.rs`. Require 1 through 63 lowercase ASCII letters,
  digits or internal hyphens. Reject prefixes apple, kaiba and monja and
  exact names noko, all and local. Rust permits a trailing hyphen. Keep
  Odin's refusal and leave other lifecycle commands unchanged.
* `plugin config set-sandbox false --release R` grants unsandboxed consent.
  `plugin config set-sandbox true --release R` revokes it. Bare true and the old positional
  spelling are usage errors. Bare false retains the approval refusal.
* `plugin config set-egress --release R` takes either one or more
  `--allow-host HOST` pairs replacing the whole set or exactly `--clear`
  to revoke. Missing, empty or flag-shaped hosts and mixed forms are usage
  errors. Rust checks presence only. For Odin accept exact ASCII DNS names
  with at least two labels, at most 253 bytes and 1 through 63 bytes per
  label. Allow letters, digits and internal hyphens with an alphabetic
  final label. Lowercase, sort and deduplicate. Reject the whole request
  on invalid input including wildcard, suffix pattern, IP, port, URL,
  trailing dot or whitespace. Never resolve a name or infer open access.

## Invariant and evidence

Only a fresh explicit user edit can add consent. Key it by the checked
owner configuration, kind and full release. Require exact textual
`PLUGIN@SEMVER+sha256:HEX` with 64 hex digits, including exact build
metadata and digest spelling. Reject project edits including revocations
before IO. Never import project receipts. Keep existing invalid release,
project and missing approval diagnostics.

For a grant require all of the following together under lock.

1. Unless WORK and HOME are the same pinned directory, exclude any project
   registration for the ID, even disabled or hidden. Prove absence again
   before commit. Errors never mean absence.
2. Require a visible enabled user Installed record at `installed/ID`.
   Use the lifecycle manifest check with matching ID, version and digest.
   Limit support to an inert tree containing only the data manifest and
   an empty binary map. Refuse links, executable content and unknown forms.
3. Read the installer-owned `verified-releases/ID.json` under that store.
   Follow `approval.rs` VerifiedInstallation with strict unique fields
   `record` equal to the entire current registry record, `signature_sha256`
   of 64 hex digits, `installed_dir_digest` and `release_id`. The latter
   contains registry, plugin, version, target and artifact_sha256. Require
   nonempty registry and target and exact R from the other three fields.
   Trust the private installer record under the Rust owner trust assumption.
   A digest alone proves no signature. This command cannot mint evidence,
   authenticate a malicious same-UID writer or verify publisher signatures.
4. Recompute SHA-256 over sorted relative inventory as in `tree_digest`.
   Feed big-endian u64 path byte length, path bytes, big-endian u32 mode
   masked to 0777, then directory byte `d` or file byte `f` followed for
   files by big-endian u64 length and exact bytes. Check inventory and
   identity before and after. Require the same digest, sidecar, registry
   and pinned inputs on fresh read at publication.

Store receipts only in user `XDG_CONFIG_HOME/noko/config.toml` with the
existing unset or empty fallback to `HOME/.config/noko/config.toml`.
Owner comes from effective UID and pinned private roots and file, never
from an argument or TOML claim. Extend the current codec narrowly for
`[[plugin.exec.unsandboxed_releases]]` and `[[plugin.exec.egress_releases]]`
with nested `release_id` table, `installed_dir_digest`, UTC RFC 3339 string
`approved_at`, matching lowercase `kind` of unsandboxed or egress and
`egress_hosts` omitted for unsandboxed and required nonempty for egress.
Encode empty collections as empty arrays. Validate both collections on
reopen. Reject malformed, legacy string, duplicate or ambiguous keys.
Rust removes by textual R. Refuse replacement across registry or target.
Revoke only a unique matching kind and R in the owner's file, even after
uninstall or drift, without grant evidence. Refuse a missing match.
Preserve peers, the other kind, denials, auto-install and unrelated data.
Show merged intent including user receipts as in `exec_config.rs`.

Stored intent alone grants no authority. Matching requires fresh verified
identity, kind, tree and exact host membership. `launch_policy.rs` reexports
the adapter's pinned policy. Preserve denial, tier ceiling, unambiguous
registration, executable path, binary digest and handoff checks. No launch,
sandbox, network, provider, installation, database or dependency changes.

## Ownership and publication

Keep parsing and streams in plugincli, typed pure decisions in pluginpolicy
and TOML and publication in pluginpolicy/local. Extend pluginregistry and
its local adapter for shared record decoding and pinned store access.
Compose through a scoped callback with borrowed evidence valid only under
lock. Avoid a second registry, policy or public raw handles. Copy retained
data with the caller allocator, check size conversions and release partial
results, descriptors and locks on every exit.

Release edits never create `HOME/.noko/plugins`, any directory in it or
`.registry.lock`. Rust `transaction_lock` in `acquire.rs` creates the root,
which would leave a partial store that the Odin lifecycle and `config-dir`
refuse. Odin differs here on purpose. Only `config-dir` and the existing
lifecycle operations may initialize a store.

Each release edit first runs a read-only preflight after grammar, scope and
release ID checks. It creates no file or directory, including lock files.

* A grant with an absent user store refuses at once with the existing
  approval diagnostic. A grant with a valid store checks all grant evidence
  using existing shared registry locks. Any failed check refuses here.
* A revocation needs no grant evidence. It refuses when `config.toml` is
  absent or has no unique match for its kind and R. This happens before
  creating `XDG_CONFIG_HOME/noko`, `.plugin-config.lock` or
  `.release-transaction.lock`.
* A partial or unsafe existing store refuses both edits. So does an existing
  lock file that is not a private single-link 0600 regular file.

Preflight releases its registry locks and is never authority. After it
passes, a grant takes exclusive user `.release-transaction.lock`, then
needed registry locks in stable identity order, then exclusive user
`.plugin-config.lock`. A revocation takes the transaction lock only when a
valid private user store already exists, then the config lock. With an absent
store it takes only the config lock and leaves the store absent. This keeps
revocation usable after uninstall or removal of the store. Missing lock files
are created exclusively with mode 0600 at this stage only. Under lock, reread
and check the receipt match or all grant evidence again before writing. A
grant cannot create its config directory until preflight passes.

A preflight refusal leaves the whole tree unchanged, even when the store or
config directory exists without a lock file. A failure after preflight, such
as a competing change or injected write error, may leave only the empty lock
files and the private config directory needed to hold one. Never unlink a
lock file because another writer may hold it. Refuse aliases, pending journals, changed snapshots
including absence, unsafe ancestors, ACLs, links and special files. Pin
names relative to checked directories without following links. Require
private caller-owned 0700 directories and single-link 0600 metadata with
1 MiB limits for config and sidecar. Keep lifecycle bounds elsewhere.
Stage an exclusive private sibling, write fully, sync and close, revalidate
under lock, rename atomically, sync parent and verify by reopening.
Before rename preserve prior bytes or absence and clean owned scratch.
After rename report uncertain publication on failure and require reload.
Never retry blindly. Assume cooperating writers.

## Acceptance plan

* Extend both existing verification tasks already reached by `mise run test`.
  Adapt only superseded unconditional expectations, retaining the same
  inputs, unsafe variants, counts, assertions, mutants and package guards.
  Exercise real linked noko in fresh processes in checked and `-o:speed`
  modes with bad memory fatal. Check public imports and private rejection.
* Port `cli_success_coverage.rs`, `cli_plugin.rs`, service `tests/approval.rs`,
  registry and pinned policy cases within this scope. Independently seed
  private synthetic manifests, registry, sidecar and digest. Vary names,
  roots, releases and hosts. Assert exact streams, exits, paths, modes,
  absent leaf, repeat discovery and lifecycle list. Grant both kinds,
  reopen with show and an independent TOML reader, replace hosts, edit
  denials, revoke each separately and reopen after every change.
* Check grammar and bounds, unrelated routes, same HOME and distinct WORK,
  project shadow, foreign owner, linked, disabled, hidden, missing, forged,
  ambiguous and stale evidence. Vary each release field, record timestamp,
  manifest bytes, mode, signature shape and receipt kind. Exercise unsafe
  paths, malformed documents, stale snapshots and competing writers.
  Inject swaps, allocation, short write, sync, rename and reopen failures.
  Compare whole trees on refusal, peer values on success and lock cleanup.
  Lock cleanup means no lock stays held. Preflight refusals compare the whole
  tree with no exclusions. Cover grants and missing-match revocations with an
  absent store, then require `config-dir` and lifecycle list to succeed.
  Repeat with a store and config directory that lack lock files and require
  none to appear. Revoke a matching receipt with an absent store and require
  it stays absent. For later failures allow only the named empty 0600 lock
  files and 0700 config directory as additions.
  Require complete old
  or new documents and explicit uncertainty after publication.
* Extend Lean without placeholders or new axioms. Prove successful insertion
  implies fresh matching owner and installation evidence, refusal is identity,
  revocation removes only its key and all other keys survive. Filesystem
  evidence remains a native obligation. Extend Quint with two owners,
  competing releases, both kinds, shadow, drift, commit and reload. Record
  init and every input. Replay deterministic success and refusal witnesses
  through production Odin from inputs alone. Compare full state, result,
  hosts and write intent at each step. Require a stale-tree acceptance
  mutant to diverge on the expected field and the clean runner to pass.
  Keep minimized genuine failures under tests.
* Resolve the AGENTS build root before changing HOME. Use a private run
  directory for HOME, XDG, WORK and all temp variables. Keep generated
  binaries and traces under isolated `.raven` paths. Verification owns
  diff and scope checks and the serial `verify:plugin-owner-policy` and
  `verify:local-plugin-lifecycle` gates with pinned mise tools. Require
  final exits and complete log paths. The coordinator owns integration.
  Neon reviews hardcoding, readability, behavior, proofs and test integrity
  and reports remaining gaps separately before acceptance.
