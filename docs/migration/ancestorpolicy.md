# A restrictive macOS home ACL above BASE

Proposal for independent review of [eventorigins §4](eventorigins.md#L79-L84).
The reported failure occurs before the four remote owner fixtures reach
their private BASE. Redirecting HOME inside a private build directory still
leaves the account home on the physical walk.

## Boundary

Keep ACL absence mandatory on BASE itself, events, every other private root,
grant, config, state directory, checkpoint, reservation, lock and file.
Keep `ees_remote_no_acl` strict. Only the Darwin walks of the validated BASE
in `ees_remote_pin_base` and `ees_remote_base_current` may classify one
**strict ancestor** as equivalent to no additional authority. Keep ordinary
`ees_open_directory` callers unchanged. Use a private BASE walk in
`odin/cmd/noko` sharing the existing component loop. Never infer eligibility
from a generic directory flag.

* Preserve `localconfig.valid_root` on both paths, the exact `/events`
  suffix, all length and component bounds, and the walk from / with
  directory-only, no-follow, close-on-exec opens relative to held parents.
  Keep fstat, directory type, root or effective UID ownership and zero
  `0o022` bits at every step. Require a further real component before BASE
  can be below the candidate. The terminal descriptor always takes the
  strict branch, even when BASE is the home.
* For a nonempty ACL require a local, non-root effective UID owning the
  candidate. Require its trusted local account home for that UID to be
  exactly `/Users/<one component>`, matching both the walked prefix by
  whole components and the held descriptor's bounded, NUL-terminated
  F_GETPATH bytes. Require a local filesystem. Use a checked local account
  record independent of HOME, TMPDIR and config, with no network fallback.
  Reject missing, conflicting or truncated evidence, alternate spellings,
  links and aliases. Never reopen a path to inspect permissions. No account
  lookup is needed for absent ACLs. All other ancestors remain strict.
* Repeat on every rewalk. Preserve pinned device/inode comparisons, named
  versus opened events checks, `sch.root_admitted`, regular-file, link-count,
  owner, mode and alias checks. Keep all grant, hash, lock, epoch and
  cancellation gates at their existing points through final effect. No
  cached approval, changed operation, new source authority or permission
  repair. An unsafe observation fences work as before.

## One descriptor observation

Read ACL_TYPE_EXTENDED once per component decision. Preserve the existing
absence cases (nil with immediate ENOENT, or empty ACL with FIRST reporting
Darwin end). Never retry a failed absence check through a weaker reader.
For a present entry on the eligible descriptor require exactly the Darwin
well-known **everyone deny delete** ACE. Compare the binary everyone UUID,
extended deny tag and entire permission mask equal to ACL_DELETE alone.
Require zero ACL and entry flags, including inherited and all propagation
flags. This can only restrict deletion of the directory itself. It grants
no access and cannot pass rights to children.

Use `odin/mediatool/apple_files_darwin.odin` for ABI guidance only. Keep
bindings private. Its read allows and unrestricted denies are ineligible.
Use FIRST (0), NEXT (-1), checked u32 tag and u64 permission mask. Require
one nonnil entry followed immediately by Darwin end (failure with fresh
EINVAL on NEXT for a valid ACL). Check errno at the call. Require independent
agreement on count and full flags via a bounded, lossless Darwin external
ACL representation (acl_size and acl_copy_ext against the target SDK
layout). Check size before conversion, exact bytes written, defined byte
order, header, count one and exact extent. Reject unknown bits, trailing
data, malformed results and all other errors. Testing only known flags or
parsing displayed names cannot prove equality. Borrow entries within the
ACL lifetime. Free owned qualifier and ACL exactly once on every path,
check cleanup before publishing success and preserve descriptor ownership.
If lossless inspection or local identity cannot be established, retain
strict rejection. An already supported private BASE under an entirely
ACL-free safe walk remains usable. Never strip the home ACL.

## Controls for implementation review

1. Use synthetic account and descriptor observations in package tests for
   exact home, wrong UID, root, missing record, nonlocal volume, prefix
   collision, case alias, mismatched descriptor path, terminal home and
   another ancestor. Exercise absent and empty ACLs and the exact singleton.
   Mutate one field at a time, including wrong UUID, allow even read-only,
   delete-child, extra or zero rights, second deny, grant in either order,
   each inheritance flag, unknown bits, inconsistent count, short export,
   lookup, iteration and release failures. Only absence or the eligible
   exact singleton succeeds.
2. In a private run directory use disposable directories and files only,
   with synthetic HOME and TMPDIR. Exercise real Darwin descriptor ACL reads
   on fixtures with test-only local identity inputs. Verify the singleton
   permits traversal above BASE and is refused on BASE, events, grant,
   state, lock and file individually. Retain unsafe mode, symlink, hardlink,
   traversal and replacement controls. Change a fixture ancestor to a grant
   after pinning and require revalidation failure before further issue or
   effect. Never change the user's permissions or real home. No production
   override or skipped assertions.
3. Keep all four `events_remote_owner_*` tests unchanged with their offline
   peer, including rotation overlap, preview and incomplete frame, recovery
   before cursor advance and in-flight revocation. Require their original
   assertions through the production walk. All existing gates remain open
   for coordinator verification.
