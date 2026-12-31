# Offline desktop delivery contract

`odin/desktopdelivery` owns in-memory records, deterministic metadata and the
policy for one authorized installation step. The platform adapter supplies
independent observations from its pinned descriptors. The product commands
keep their existing entry points.

## Build and bundle records

Use `short_version` and `parse_build_number` at the command boundary. The
trusted builder records the frozen inputs, ordered compiler arguments and
each role's length and digest in `Build`. Use `encode_build` and
`build_digest` to publish the record and return its pin independently.
`decode_build` authenticates that pin, then validates the record. Call
`verify_build_image` for each role on the exact bytes that will execute,
including before help and version probes. This reuses the CLI archive image
parser and tightens the desktop deployment target and load paths.

Use `describe` with the pinned build and reviewed icon bytes and digest. Use
`render_plist` to write the resource, then `encode_bundle` and `bundle_digest`
to publish its sidecar and separate pin. `decode_bundle` validates the sidecar
against that separate pin. Supply all independently enumerated tree members
to `match`, including directories. The adapter checks the root directory
itself, stat and ownership, links and aliases, and reads and hashes each file.
Check `inspect_executable` on each copied or installed executable and
`validate_icon` against the reviewed asset digest. `fits_bundle_path` checks
room for the full resolved executable path and its terminator. A relocatable
path may contain spaces.

Encoders return exact allocations. `describe` owns only its version string
in the supplied allocator. Its relative names are static. `decode_bundle`
borrows its record bytes. `decode_build` borrows its strings from the record
and allocates one dependency slice and three argv slices in the supplied
arena. Release the operation arena after writing results. A caller using
individual frees releases those four slices, plus the owned version or
encoded byte slices from the corresponding operations.

Canonical records use domain strings ending in `.v1`, big-endian integers,
u32-prefixed text and fixed-size digests and IDs. Pins encode explicit
presence in state and receipt records. The bundle tree digest covers the
byte-sorted relative names, kinds, modes, lengths and digests. The bundle
record digest additionally binds the build digest and both versions. The
receipt and journal codecs depend on the adapter's checked private storage.

## Preview, apply and reopen

Use the shared `USAGE` for sole `--help`. The command lane validates argv and
dry-run intent before opening anything. Pass the observed state token to
`--expect`. Preview returns the reviewed sequence of changes and its public
digest. Applying an install, rollback, uninstall or recovery requires both
that digest and the fresh grant for the exact root, caller, run and operation.
A successful upgrade also requires observed isolated-profile compatibility.
Use increasing build numbers when preparing successive generations.

An installer starts with `decide` and a complete `Snapshot`. A zero tree
means confirmed absence. Carry receipt inode identities, journal ownership
and independent observations through each decision. A partial cleanup view
requires a journaled identity and verified per-member progress from the
adapter. Set `fenced` when observation or durability is uncertain.

The first apply step writes `Step.intent`. Keep the same lock and consumed
grant during the invocation and set `active_transaction` only for that
invocation. The copy step binds the pinned candidate. Record its local identity
durably before copy publication. Keep any incomplete copy fenced until the
adapter can identify the owned slot and its recorded contents. An unknown
slot collision requires operator recovery.

Each subsequent call determines the next effect from the receipt and slot
identities. `Move_Exclusive` requires an absent destination. `Swap` requires
both inspected identities. Use the next state and identities on
`Publish_Receipt`. Preserve the displaced generation as the rollback copy.
On restart, use `recover` with the observed sequence and journal transaction.
Keep `active_transaction` clear. Capture `recovery_start` under the lock
after validating the recovery review and before executing the first effect.
Uncommitted moves are reversed in reverse order. A committed receipt permits
only retirement and intent cleanup.

Persist the cleanup authorization from `Start_Cleanup` before removing any
member. During `Remove_Tree`, persist and validate the per-member progress.
On recovery completion, persist the supplied resolution with the receipt
before clearing the intent. It allows retry after a lost acknowledgement.
Preserve that resolution until the next successful publication or recovery.
Profile and unrelated application files stay outside these operations.

## Coordinator checks

The independent Odin consumer under `tests/desktop_delivery/core` calls the
public bundle and recovery APIs with synthetic records and icon bytes. Its
transaction test drives snapshots at effect boundaries. The Darwin lane runs
the descriptor, file mutation and process restart acceptance probes from the
[design](desktopdelivery.md#acceptance-probes-for-the-coordinator).

Run the native core tests with
`odin test tests/desktop_delivery/core -debug -o:none -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true`.
For the real maintainer command help and early usage checks, use
`python3 -B tests/desktop_delivery/core/check_help.py /absolute/path/to/noko-desktop-delivery`
with the coordinator-built binary. The help test uses a disposable directory,
empty PATH and no launcher descriptors.
