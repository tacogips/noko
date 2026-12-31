# Refuse unsafe loose executables before creating a stage

Design against `63032461`. This narrows the Darwin adapter change to
[`stage_darwin.odin`](../../odin/desktopdelivery/local/stage_darwin.odin)
under the [build and stage](desktopdelivery-build-stage.md) and
[metadata custody](desktopdelivery-metadata.md) contracts.

## Failure and invariant

The supplied delivery-use10 observation reports successful linking and
Mach-O inspection of all three real products. In
[`CheckedRun.verify_build`](../../tests/native_completion/services/delivery.py)
the first generation is copied into the API workspace. The driver calls
`local.stage` directly. Command-side `pinned_build_images` cannot protect
this path. [Line 182](../../tests/desktop_delivery/build_stage/check.py#L182)
got the expected `Identity` token for a writerless storage FIFO. The second
assertion in `expect_failed_stage` failed on the workspace listing.

By then `create_dir` and `populate_stage` could already have made the private
box, four directories, plist, CLI and app. `open_node` rejects the FIFO
before opening it. The identity fence deliberately retains that tree.
The following symlink would take the same path. Deleting on either failure
would also expose a genuinely substituted tree to deletion.

**Invariant.** Before the first pending mkdir, each fixed executable must
have passed the same descriptor, byte and image checks used for copying,
in copy order under the workspace lock. A static refusal leaves no new
name, even temporarily. Every actual copy independently establishes those
facts again. A successful observation confers no authority to publish or
remove anything.

## Insertion and first failure

1. Keep `stage`'s nonzero build pin check, then icon size (16 MiB), nonzero
   digest, hash and full `valid_icon` checks before locking. Keep lock,
   pinned 0700 build directory, exact four names, 0600 bounded record read
   (256 KiB), external pin and complete canonical parse in place. Keep
   `consume_workspace` including its cancellation and authority ordering.
   Consume the exact Stage grant once. Keep `fresh_id` and its zero-ID
   `.IO` failure next. The spent grant stays spent on refusal.
2. Insert one private read-only pass here, before constructing pending or
   final names. Walk the executable entries of `BUNDLE_LAYOUT` in order,
   selecting `build.members[m.role]` after parsing has enforced the fixed
   leaf, kind, role, mode, length and digest. Check cancellation before
   each expensive read and before creation. Stop on the first failure.
   Keep all existing cancellation sites. Recheck
   `node_still_named(parent, source_leaf, source, true)` after the pass
   before mkdir, using the existing source drift result `.Stale`.
   Keep the outer source finish and lock close on every return.
3. Extract the read and validation prefix of `copy_member` into a private
   helper shared by both passes. Use the same local terminated leaf buffer,
   `read_leaf(source.fd, leaf, 0o755, dd.MAX_IMAGE_BYTES, allocator)`,
   length then SHA-256 comparison and unchanged `valid_image`. No directory
   enumeration to choose inputs, path reconstruction, command invocation,
   probe, metadata capture or destination operation in this pass.
4. Return an empty pin on error. Factor the existing stage outcome logic
   so both paths start with `operation_outcome(id, err, cleanup, moved)`
   and apply the same identity or unmoved evidence-attempt override.
   For preflight use no move, no evidence attempt and no tree cleanup.
   In particular `.Identity` still reports recovery for both decision and
   publication, the **same fresh attempted ID** as transaction and exactly
   `{.Candidate}` as uncertain, even when both names are independently
   absent. A bare `refusal(.Identity)` would lose this evidence. Preserve
   ordinary unchanged refusals with no transaction or remaining slots,
   and existing recovery handling for failed closes. Never manufacture a
   candidate on disk to match an uncertainty report.

| Copy position | Fixed leaf | Check before advancing |
| --- | --- | --- |
| 1 | `noko` | CLI through image validation |
| 2 | `noko-app` | App through image validation |
| 3 | `noko-storage` | Storage through image validation |

A stat-only scan would let a late FIFO mask an earlier `.Pin` or
`.Image`. Record order starts with App and would also reverse some
failures. Accept the extra bounded read, hash and inspection per good
image. Keep only one image allocation live at a time.

* Reuse `open_node` unchanged. No-follow named stat and parent device
  check reject a static FIFO, symlink, directory, hard link, wrong owner,
  device or mode as `.Identity`. Keep descriptor-relative read-only
  NOFOLLOW, CLOEXEC and NONBLOCK even after the type check. Compare the
  held and named stats, full `stable` fields and ACL absence at open and
  finish. Retain actual stat/open errors including `.IO` on a raced open.
* Preserve `read_node`'s signed positive size through 512 MiB inclusive
  before conversion or allocation. Empty and one byte over give `.Bounds`.
  Keep allocation failure, short-read loop, EINTR handling and premature
  EOF errors. Keep `finish_node` precedence exactly, including close
  failure before read error before final identity error. Only a completed
  read can yield `.Pin` for in-range length or digest mismatch, then
  `.Image` for a matching but unacceptable Mach-O. Using the recorded
  length as the read cap would change a longer in-range file to `.Bounds`.
* Pass the allocator explicitly. Release the exact local buffer on either
  validation failure, return nil on failure and transfer once on success.
  Release preflight bytes within each iteration and copy bytes after
  `stage_write_member`, including write failure. Keep the record alive
  across both passes for borrowed fields. No deferred result mutation,
  escaped leaf pointers, new threads, callbacks or retained descriptors.
  Keep lower-level close errors in their existing channel and retain
  separate stage primary and cleanup reporting through both outer closes.

## After creation

Leave exclusive creation and the whole population path intact. Reopen each
source via the held build directory and validate the bytes actually supplied
to the writer. Keep both later source stability checks and the final
`finish_node`. The receipt pins content and fixed names. It contains no
loose inode inventory. A valid independent copy before opening is supported.
Within an open interval compare named and held identities. Across intervals
the original directory stat fences visible entry replacement, including an
identical-byte rename. In-place changes still face the real copy checks.
This assumes existing exclusive custody between observations.

Keep fresh creation IDs and stamps, chmod, readback, sync, reverse closes,
both tree checks and inspections around the probe, receipt sealing,
workspace refresh, cancellation, independent metadata seal before exclusive
publication and post-move revalidation. Never derive provenance from loose
files. Keep all evidence and pins bound to the original generation.

Leave `can_clean` and every cleanup condition unchanged. No deletion on
identity uncertainty, recovery required, evidence attempt, move or failed
cleanup. For eligible failures retain the exact owned-set validation,
reopen by captured IDs, stamp comparisons, ordered removal, box close
and guarded removal with sync. No retry or recursive sweep. A late
identity failure must still be able to leave a real private partial tree.

## Independent acceptance

Keep every existing assertion and timeout. Exercise the public API and
the real command separately. Add focused Darwin cases with disposable
private inputs and deterministic test-only boundaries, without runtime
switches or new grants.

* For each position cover writerless FIFO with a bounded subprocess,
  symlink to a valid saved leaf, external hard link, sibling alias,
  directory, wrong mode, ACL and clean restoration. Check no target read
  through a link. Include missing, extra and case-replaced names
  (`.Membership`), wrong generation, workspace and source substitution.
  Snapshot both parent listings, IDs, modes, link counts, contents of
  regular controls and metadata store independently. Require no mkdir
  attempt on static rejection, no probe, seal, unlink or publication,
  zero returned pin, exact outcome fields, grant count and unchanged
  snapshots. Check the reported identity transaction against the attempted
  generation and both absent names. A listing alone misses create/remove.
* Retain all three corrupt-byte cases, storage symlink and sparse oversize,
  both truncated-icon cases (old and recomputed digest give `.Icon`),
  repinned CLI subtype mutation (`.Image`) and appended record byte
  (old pin `.Pin`, recomputed pin `.Record`). Retain independent loader
  and argv controls for every role. Add size zero, exact limit, limit+1,
  shorter and longer in-range, stale versus corrected digests and clean
  positives. The exact limit must reach content checks on a successful
  read. No relaxed Mach-O, icon, record or metadata parser.
* Pair bad pin with bad icon, bad icon with invalid source, bad record
  with denied grant, denied grant with FIFO, CLI digest mismatch with
  bad app mode, and repinned bad app image with storage FIFO. Require
  the earlier result and no later member access. Exercise cancellation
  before consumption and after consumption, zero random ID, each allocation
  failure, interrupted and truncated reads, stat/open/finish failures,
  combined read and close faults, source finish and lock close. Check
  exact primary, cleanup, decision, publication, transaction and remaining
  set, no descriptor or allocation growth and lock reacquisition.
* Substitute between named stat and open, during read, after preflight
  before mkdir and after mkdir before copy. Use an identical-byte new
  inode, changed bytes in place, FIFO and alias. Require no blocking or
  publication. Distinguish open failure, held/name mismatch, content
  mismatch and directory drift including outer finish cleanup. After
  creation prove late `.Identity` retains the attempted generation and
  all uncertain objects untouched. Contrast with an eligible late
  `.Pin` on a stable directory where verified cleanup succeeds. Inject
  a foreign child, changed stamp and failed close to fence removal.
  Retain seal, move and post-move faults. Mutants skipping any role,
  caching preflight bytes, reversing order or cleaning on identity must
  fail specific assertions.

## Scope and coordinator evidence

This pass leaves the modeled filesystem unchanged before
[`custody.qnt`](../../tests/deskproof/custody.qnt)'s stage seal and
publication. Grant consumption remains at its existing boundary. Reuse
custody, approval and install obligations unchanged. They do not establish
Darwin syscall ordering or FIFO behavior. No new state transition, codec,
arithmetic theorem, dependency, runtime authority or publication rule.
Keep every bound, witness, refutation, mutation, Lean gate and separate
current-consumer replay under [deskproof](deskproof.md).

Pending coordinator commands in the pinned private Darwin environment,
with synthetic HOME, offline sandbox and fresh reviewed inputs, include

```sh
odin check odin/desktopdelivery/local -no-entry-point -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access
odin check tests/desktop_delivery/build_stage -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access
odin check odin/cmd/noko-desktop-delivery -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access
odin test odin/desktopdelivery/local -o:none -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:"$private_run/local-test"
python3 -IB tests/desktop_delivery/build_stage/loader_controls.py --consumer "$driver" --run-dir "$private_run"
python3 -IB tests/native_completion/services/delivery.py "$work" "$command" "$sibling" "$driver"
mise run verify:safety
```

Use the linked build-stage commands for the fresh driver and full
`check.py` run. Rebuild and pin affected consumers, repeat exporter
observation and independent revision, source, toolchain and Apple tools
review, and supply the reviewed delivery environment to the composed run.
Keep both generations in each journey, relocation, real CLI and worker,
installer recovery, package, importer, sanitizer where applicable, safety,
formal and final integration gates. Record complete log paths and terminal
exit statuses. This design records no new execution verdict.

## Offline rehearsal on Darwin

The arm64 rehearsal at `dc4f9f02bf4a98711e289eddafeaae5c9560d870`
passed with `dev-2026-12-nightly:709b1cf`. The private run built
1.0.0 (1) and 1.1.0 (2) from the pinned source, recovered the
interrupted first copy from its journal, installed the first app,
updated to the second and rolled back to the first. The command checked
the app members and rejected reuse of the stale authorization.

Two regressions are worth keeping separate. A writerless FIFO used to
leave a partial private stage. The [preflight controls](../../tests/desktop_delivery/build_stage/stage_preflight_controls.py)
now check rejection before creation. Inspection also used to report
success with an empty version when the supplied allocator returned
neither storage nor an error. The [inspection tests](../../odin/desktopdelivery/local/child_recovery_darwin_test.odin)
exercise silent refusal, explicit failure and successful ownership.
All 21 local tests and the six build vectors passed. A direct check
on the previously failing bundle returned `Allocation` under denial
and `1.0.0 1` with a working allocator.

These SHA-256 values identify one independently reviewed input set and its
local logs. The [offline harness](../../tests/native_completion/services/delivery.py)
requires a fresh review for a new revision. These observations grant no
release or signing authority.

| Input or log | SHA-256 |
| --- | --- |
| Source export | `51a4461ce4675ef8c646e4b9a51cd6bbc7c9e3d8af7f5e0cb7e2f9a0b469a60c` |
| Toolchain export | `5bf59d0eb038e92041b3fd9f2706f7787b19c20ff13d302b7450ab4eb09890f0` |
| Stage driver | `1eef13da73276ddadafb888d38649f318e213a4c001708e71bce86f1944edf61` |
| `delivery-loader5.log` | `7cbf40d78fd70bc06dfc5b1a820433d28a3c092da3f48b4b05b672741c3f0c84` |
| `delivery-use12.log` | `ef9a510decd696524e17553f685f985b1a2ffe976f07b8ccf30329827542f0de` |
