# Private Check readback after cleanup

**P1-READBACK-UNOBTAINABLE-REAL-ANCHORS remains open.** Source baseline
`882b829365be4feb6c2a6d55cc336e81230e90ef`. The smallest useful change is
to freeze the existing owners' input observations before selection and keep
them separate from the two results. A real retained comparison also needs
a reviewed way to deliver those facts to the foreground owner. There is
no such return path in the current contract. Do not spend a rehearsal to
try to recover them afterwards.

The invariant is that replacing **both** measured rows, all their internal
hashes and the displayed success messages cannot change any expected input.
Every expectation has a named source independent of the rows. One approved
invocation must account for the inputs, the measured bytes, all postchecks,
closure and retention. An offline match conveys no authority.

## Where the evidence ends

Paths below are relative to [native completion](../../tests/native_completion/).
[delivery_readback.py](../../tests/native_completion/services/delivery_readback.py)
checks supplied values. It cannot attest who supplied them. In particular
`workspace_id` seeds device and alias checks, it is not recovered as a
workspace identifier from the publications. A different unused inode on
the same device can satisfy those checks. Likewise two matching correlation
strings do not prove the preimage.

[test_delivery_cross.py](../../tests/native_completion/services/test_delivery_cross.py)
can see the fixture's roots, snapshots and actual fresh IDs in a replacement
journey before selection. It renames its product to command before opening,
supplies synthetic scope, captures text and raw output separately and pins
the assembled bytes. Production has no such callback. Keep this test as a
wire comparison. Never inject its journey, patch a launcher, derive facts
from the first pair to check the second or upgrade old logs retroactively.

| Reader fields | Source, first check and missing retention |
| --- | --- |
| scope, release, revision | launch.Entry and dispatch record scope, release and entry HEAD. Require literal rehearsal with mode unset, false and reviewed HEAD40 at entry, handoff and exit. Independently retain the actual outer invocation and selector. The receipt alone lacks the selector and the actual outer wait. |
| source_digest, toolchain_digest | Approval.verified_bytes and parse, matched to exact export argv and export.handoff's real before and after native snapshots. Preserve the approved bytes and provenance separately. Observe output is candidate data only. |
| command | launch.delivery holds the unique command-build output **before** export. Use its delivery-build path, ten identity integers and SHA-256 tied to the exact output operand. Exclude sibling and frozen driver. Compare to delivery's independently opened product and final launcher recheck. |
| toolchain_path_hex | export.handoff owns a second random placement run, distinct from launch scratch. Capture its actual canonical toolchain path and both source and toolchain directory IDs before child dispatch. Match the five-field setup and held build descriptors. The ODIN_ROOT installation, FROZEN path and observe run cannot supply this path. TemporaryDirectory removes both trees. |
| dependency_digests | CheckedRun._prepare_inputs already measures the staged components independently of build.record before the first selected build. Retain those original measurements separately. Neither the full source pin nor gitlinks nor launch's prepared file hashes give the four values. |
| icon | Pin length and SHA-256 of the reviewed command/check.py fixture_icon bytes under the pinned interpreter and compression inputs independently of stage. Compare at review_icon and workspace_start. A digest from the installed icon or either inventory is insufficient. |
| script | delivery._run creates WORK/offline-command and Executable.hold checks it before help. Independently fingerprint the held file then. The expected script bytes are reproducible, its inode and timestamps are not. WORK disappears with launcher scratch. |
| parent, group | export.run_child owns the actual delivery.py Popen with process_group=0. Retain that PID as both expected parent of the six commands and expected group leader. Compare to delivery's getpid/getpgrp before use and throughout. Neither launch's exporter PID nor any waited row supplies this anchor. |
| workspace_path_hex, workspace_id, run_correlation | OfflineRun creates WORK/run.*/workspace and install under its exclusive run lock. Only its trusted caller has both fresh IDs. Sample there as below. The printed run path, box IDs and receipt are insufficient even before deletion. |
| sidecar_sha256, log_sha256 | Pin both original matched sidecar lines at their validated writer in A,B order. Pin the entire actual merged delivery-export.log at the outer owner after writer drain. Retain both kinds of pins outside the log. Reading a replacement log and repinning it is no custody check. |

[offline_launcher.py](../../odin/cmd/noko-desktop-delivery/offline_launcher.py)
closes handles on exit. launch.private_temporary removes binaries and
scratch even on failure. The only current child output reaching Owner.command
is mixed stdout/stderr. Another prefixed line there, a marker, a guessed
temporary name, or a file later discovered by scanning WORK cannot establish
origin. No independent observer outside the run can recreate the two secret
random inputs. If independence requires a different principal to observe
those raw inputs, the requirement is impossible under the current authority
boundary. Keep them private.

## First independent implementation unit

Amend only the private Python helper in `services/delivery_anchors.py` and
its offline tests in `services/test_delivery_anchors.py` in this unit.
It can freeze and compare the following values using owned
synthetic descriptors now. It neither runs a child nor publishes evidence.
Keep the reader, validator, launcher, scheduling and fixture inventories
unchanged. Use the following signatures, with each record a frozen, slotted
dataclass with repr disabled, required fields and no defaults.

```python
@dataclass(frozen=True, slots=True, repr=False)
class Image:
    path: bytes
    identity: tuple[int, ...]
    sha256: bytes

@dataclass(frozen=True, slots=True, repr=False)
class Roots:
    workspace_path: bytes
    workspace_id: bytes
    source_id: bytes
    toolchain_id: bytes
    toolchain_path: bytes
    correlation: bytes

@dataclass(frozen=True, slots=True, repr=False)
class Local:
    roots: Roots
    command: Image
    script: Image
    parent: int
    group: int
    dependencies: tuple[bytes, bytes, bytes, bytes]
    icon_length: int
    icon_sha256: bytes

@dataclass(frozen=True, slots=True, repr=False)
class Approved:
    selector: bytes
    revision: str
    source_digest: bytes
    toolchain_digest: bytes
    command: Image
    work: bytes
    icon_length: int
    icon_sha256: bytes

@dataclass(frozen=True, slots=True, repr=False)
class Exported:
    source_id: bytes
    toolchain_id: bytes
    toolchain_path: bytes
    delivery_pid: int

def freeze_roots(*, caller: bytes, run: bytes, run_fd: int,
                 workspace_fd: int, install_fd: int, source_fd: int,
                 toolchain_fd: int, work: bytes, run_path: bytes,
                 source: bytes, toolchain: bytes) -> Roots: ...
def encode_candidate(approved: Approved, exported: Exported, local: Local, *,
                     sidecars: tuple[bytes, bytes], log_sha256: bytes) -> bytes: ...
```

At `37e6f5602bf15c5a9db318337bf483698cbf9cb6`, renaming a leased run
within WORK preserves all five descriptors, identities and the lock.
Darwin F_GETPATH follows the rename for the run and its children. Deriving
the expectation from `darwin.fd_path(run_fd)` therefore accepts the new
name. Only `freeze_roots` gains a required keyword-only argument.
`run_path` is the owner's original absolute filesystem bytes under the
lease. Keep `run` as the independent 16-byte ID. No default, rediscovery,
late resolution, name pattern, printed path or observed row can supply
the expectation. Keep this input private to the call and its owner.
All records, correlation inputs, candidate bytes and wire contracts stay
unchanged.

`Approved` is a projection made only by the outer ordinary rehearsal owner
from its verified inputs and held build. Its name confers no trust. Require
the external review binding below even if construction succeeds. `Exported`
is the exporter's observation at its own spawn. Neither constructor takes
a log, result, decoded row or path obtained from a row. Borrow descriptors
and raw IDs synchronously from the sole owner under its lease. No unlock,
seek, close of borrowed handles, persistent raw ID, retained pointer, global
collector or callback. Close any local opens exactly once, including on
partial failure. Return immutable values only after successful checks and
cleanup. The caller handles missing evidence as unavailable before calling.
Malformed, ambiguous, changed or failed inputs raise the helper's
`AnchorRefused(ValueError)` with a fixed diagnostic and no input or
chained exception. Interruptions and resource exhaustion abort.

* Apply `_path` to the supplied `run_path`, require
  `run_path.rpartition(b"/")[0] == work` and compare
  `darwin.fd_path(run_fd) == run_path` byte for byte. Derive and validate
  `workspace` and `install` only by appending `b"/workspace"` and
  `b"/install"` to that same pin. Pass these unchanged values to both
  calls of `_current_roots(run_path, workspace, install, work, source, toolchain, fds)`.
  Preserve `darwin.named_run(run_path, run_fd)` in each call, including
  the independent lock probe. Never rebase the pin between checks.
* Check named and held private roots, exact physical fd paths, disjoint
  source/toolchain/run, direct run child of WORK and exact workspace and
  install children. Use the existing Darwin no-follow, owner, mode, device,
  flags, ACL and continuing lock checks. Independently fstat the five
  descriptors bracketed by current-root checks. Encode each as
  `struct.pack(">QQ", st_dev & 0xffffffff, st_ino)`, with valid nonzero
  inode and distinct objects. Hash the concatenation of seven nonzero
  16-byte values in order caller, run, run directory, workspace, install,
  source, toolchain. Compare against records.correlation and the actual
  frame inputs, never take _correlation or _root_ids as the measurement.
* Require exact types recursively, plain ints excluding bool, immutable
  bytes and fixed tuples, positive PIDs 2 through 2^31−1, nonzero 32-byte
  hashes, lowercase nonzero 40-hex revision and canonical filesystem bytes
  within the reader's component and 1024-exclusive path bounds. Compare
  both exported IDs and toolchain path, parent == group == delivery_pid,
  command including path, icon length and hash, WORK relationships and
  independently calculated script signature. Preserve launch_custody.identity
  order dev, ino, mode, uid, gid, nlink, size, mtime_ns, ctime_ns, flags
  without the directory device conversion.
* Project exactly the reader's closed anchor object, literal rehearsal and
  false only at this qualified call site. Encode raw bytes lowercase hex,
  identity as ten integers, dependencies in the order specified below,
  compact sorted ASCII JSON plus LF, at most 16384 bytes. Retain selector
  and auxiliary IDs outside that object. Reject invalid values before
  encoding. No reader imports of the producer or sharing expected-record
  construction. This is a candidate byte comparison only. No function here
  can establish lease continuity, eligibility or writer provenance.

## Integration points requiring caller review

Keep [preflight and approved execution](managed-native-export.md#preflight-and-input-review)
and [the original observation contract](desktop-image-offline-observations.md).
Use the clean newly reviewed physical candidate and matching gitlinks,
prepared ordinary pair, Hako and TLS, pinned isolated Python 3.13.18 with
assertions, Odin, versioned CLT SDK, Apple tool manifest and independently
reviewed arm64 driver and tree pins. Refuse unsupported linked placement.
Keep placement before synthetic HOME, strict lease and slot accounting.
The independent reviewer retains the exact selector and approval bytes,
fixture icon pin and review of those same inputs. Keep the protected 0700
parent, unique 0600 regular file, no ACL, 16384-byte limit and exactly
HEAD40, ODIN_ROOT, CLT_SDK, DRIVER, DRIVER_SHA256, SOURCE_SHA256,
TOOLCHAIN_SHA256. No new approval field, self-selection or reuse across HEADs.

1. Only launch.py knows the outer scope. Bind selector, approval identity,
   checked revision, prepared/tool identities, unique evidence directory
   identity, WORK and held products to this invocation before export.
   Preserve the scrubbed `PY -IB tests/native_completion/launch.py rehearsal`,
   one command and sibling build each with -o:none, original and frozen
   driver checks and exact handoff from launch.delivery. Keep all seven
   export option/value pairs in order, literal separator and
   `PY -IB tests/native_completion/services/delivery.py WORK COMMAND SIBLING FROZEN`.
   Only export supplies NOKO_DELIVERY_{SOURCE,TOOLCHAIN,REVISION,SOURCE_DIGEST,TOOLCHAIN_DIGEST}.
   No additional argument, environment switch, grant, wrapper or nested
   sandbox. Ordinary services skips delivery. Release services and release
   rehearsal cannot qualify. Shared delivery code cannot infer this from
   fixture_versions, product name, argv, PATH or working directory.
2. Export freezes root facts with the existing snapshots and binds the
   actual child PID at Popen, retaining the original wait and postchecks.
   Delivery checks the product and wrapper separately before first use.
   Preserve `sandbox_command(path, binary, blocked=None)` returning Path
   and `sandbox_script(binary, blocked=None)` returning bytes. The ordinary
   signature is exactly `b'#!/bin/sh\nexec '` followed by filesystem-encoded
   shlex.join of /usr/bin/sandbox-exec, -p, the single argument
   `(version 1) (allow default) (deny network*)` and absolute COMMAND,
   then `b' "$@"\n'`. Check full bytes, EOF, digest and size against the
   independently held command path, regular 0700, single link, same euid,
   distinct inode and full held/named identity. Preserve offline-stage and
   scratch/fail-create with its exact additional Contents create denial.
   Neither can stand in for offline-command. Keep _spawn's separate check.
3. In `delivery.py`, `CheckedRun.__init__(self, setup)` calls
   `super().__init__(setup.command, setup.work)`. OfflineRun keeps the
   original mkdtemp result in `self.path` and locks `self.run_fd`.
   First inside the existing cleanup-protected try, before creating
   api-workspace or calling verify_inputs, pin
   `self._expected_run_path = os.fsencode(self.path)` alongside caller/run
   and the three independently measured initial root identities. Check
   against the original WORK and held roots immediately. At configure_build
   return, before even the denied build, recheck those pins and call
   `freeze_roots` with `run_path=self._expected_run_path`. Supply caller,
   run, run_fd, workspace_fd and install_fd from the same-named instance
   fields, unpack `source_fd, toolchain_fd = self.build_fds` and encode
   setup.work, setup.source and setup.toolchain with os.fsencode. Keep comparing
   `os.fsencode(self.path)` and the held path to the original pin during
   `_custody` and before close, preserving `_roots_current`. Never refresh
   the pin from mutable setup or substitute a matching alternate tree.
   A caller replacing both expectation and handles cannot be detected
   from those arguments alone. A private CheckedRun override
   must forward the unchanged signature and defaults including keyword-only
   minimum_build_number=1, release=False, fixture_versions=False to super
   once. Require the actual fixture setup 1, Check, true. Independently
   generate the expected fixture bytes locally before review_icon, check
   the actual input against them and freeze their facts. The external
   icon pin stays with launch for comparison on return. Keep the existing
   denied call. At _prepare_inputs before first authorized dispatch freeze
   the independent component measurements directly at the measurement
   sites, before BuildInputs or record comparison. Use native snapshots
   of vendor/emaki, vendor/odin-http-client/.raven/tls and vendor/soko.
   For vendor/hako/.raven/libhako_sqlite.a use SHA-256 of big-endian u64
   size followed by exact bytes. Order emaki, hako-sqlite, http-tls, soko.
   Preserve all snapshot, size, deadline and frame checks. These are input
   observations bound by the approved whole-tree snapshots. If separate
   preapproved component pins are required, independent review must supply
   them outside the seven fields before execution. No extra driver runs.
4. Check the frozen values throughout _custody and before close, including
   the final snapshot rechecks. Keep the original observation producer
   independent. At record_stage_sidecar retain the digest of the actual
   validated prefixed bytes including LF at successful full write and
   flush, before intervening controls. Today's print returns no byte count.
   Require a checked write of the same ASCII text including LF under the
   pinned LF-compatible encoding and compare against the actual raw log.
   Preserve the record-returning signature and standalone refusal
   cases and exact text formatting. Never reconstruct these bytes from
   decoded JSON. Keep both original lines and both unchanged v1 rows,
   two triples only after successful journey, tally, run and executable
   close. No raw IDs, nonce, frame, grants, transaction, environment,
   rejected data or diagnostic samples in any new output.

### Missing return and decision

The minimum missing capability is an **origin-bound, one-way private
return** from delivery to export and export to launch. The existing exact
handoffs do not include one. No new live operation or descriptor transfer
is authorized here. If those boundaries stay frozen, stop at the offline
unit. A second process, polling, tracing, a shared writable side file or
trusting another stdout prefix cannot repair this.

If the owner later permits a private descriptor contract, the narrow
design to review is one fresh parent-owned bounded anonymous evidence
sink per edge for this invocation only. Keep argv, environment, stdin,
stdout, stderr and native descriptors unchanged. Each parent retains its
own read identity before spawn, transfers only the designated write end
to its immediate trusted Python child and closes its copy promptly.
Require explicit reviewed endpoint selection and noninheritance **before
any** further spawn, including export probes, help, driver, posix_spawn
and relocated products. No guessing an open fd, probing ambient handles,
or using a missing endpoint as a successful fallback. The caller must
decide how the shared scripts identify this route without disturbing
other invocations. No such discriminator exists today. A one-way return
permits each owner to check its own inputs early and the parent to compare
them on return. It cannot convey the outer approval to delivery before
dispatch. If the caller requires that additional pre-dispatch check, stop
for a separately reviewed input handoff. Never move approval authority
into the child.

For that separate design, fix a single bounded versioned closed message
per edge carrying Local plus the two sidecar hashes, then those same facts
plus Exported after successful child wait, identity, snapshot and Apple
postchecks. Bind each return by exclusive endpoint ownership to the exact
spawn and the parent's preheld invocation facts. Check the sender's
observations against parent facts at each join. Require exact count, EOF,
no extra writer, short write or trailing bytes. A pipe with wait-before-read
can deadlock. Require a reviewed bounded transport with proven progress,
interruption, close and drain behavior before implementing it. A new
concurrent drain, endpoint lifecycle or supervisor needs a Quint design
first covering ownership, leaked writers, cancellation, failure, reap,
cleanup and no premature acceptance, simulation, model check, required
negative controls and production replay. No new machine or exact algorithm
is needed for the synchronous offline projection and existing SHA-256
layouts. No new Lean obligation for those comparisons.

## Retention and independent decision

Owner.command must bind the exclusive log creation to a held identity,
recheck the same named object after close and writer drain and hash the
complete bytes including unrelated output. Compare exact sidecar pins.
Preserve 64 MiB log, 4 MiB lines including LF, two sidecars then two
observations, 8192-byte build, 262144-byte record/stdout and 8192-byte
stderr bounds and every tighter producer check. No text concatenation,
filtering, partial log or reopened scratch input.

Keep facts provisional through exit-head, alias and all ExitStack checks,
approval.verified_bytes, original and frozen driver, products, prepared
inputs, tools, descriptor closes and deletion of both scratch trees and
bin directory. Preserve receipt.jsonl including all eight ordered command
starts and matching terminal exits, each actual argv, complete private log
path and digest, input rows, revision, scope and unique final exit. The
coordinator independently binds the exact receipt bytes, evidence directory,
selector, outer argv, candidate, log and anchor identities and digests to
the same foreground wait and uninterrupted lease. An owner cannot report
its own subsequent process exit. Retain failures too. A late error,
interruption or missing check vetoes credit even with two valid rows.

Keep the existing launch group checks. The exporter owns a separate
delivery group and waits its leader, killing that group on interruption.
Successful leader wait, six raw waits, EOF and an empty exporter group
cannot prove all delivery descendants and writers drained or none escaped.
Require independent coordinator evidence of containment, drain and safe
cleanup at the actual boundaries under the same lease. If unavailable,
leave open. Never signal a possibly reused PID or add a second waiter.

Only under protected custody retain candidate bytes outside deleted scratch
and Git in a fresh 0700 evidence parent, exclusive 0600 regular one-link
files, no symlink, alias, ACL or replacement. Hold and recheck named and
descriptor identities and digests across exact writes, sync, close and
readback, including parent and all referenced evidence. Retain independent
pins outside the subjects. Reject changes even if a replacement hashes
consistently with a replacement receipt. File permissions alone cannot
exclude another same-uid writer. Require independent isolation. Use the
unchanged reader on the retained LOG and ANCHORS only after cleanup.
Status 2 means unavailable, 1 refusal, 0 only matching supplied anchors.
Require actual outer zero, complete trusted evidence and independent review
separately. No transcript can approve itself.

## Offline acceptance plan

* The supplied `ifreeze101.log` reports one failure in 13 tests at
  `37e6f5602`. In `test_named_drift_wrong_inode_alias_and_lock` the
  first refusal after moving `run.synthetic` to `run.synthetic.stale`
  failed. In `Fixture.__init__` save `run_path=os.fsencode(self.run)`
  in `self.inputs` under the initial lock before any mutation.
  Keep `Fixture.freeze(self, **changes)` forwarding the merged inputs.
  Preserve every assertion including rename alone, symlink at the old
  name, replacement directory, restoration, alias and lock loss.
  Extend `test_roots_require_exact_inputs_and_descriptor_roles` with
  wrong type, malformed paths, paths exceeding either limit, wrong parent, an alternate
  sibling path with original handles and a separately locked sibling
  run with both child handles substituted under the original pin.
  Extend `test_each_root_protection_and_bracketed_measurement` with a
  same-parent run rename after the last fstat alongside the WORK case.
  Require the same private refusal and cleanup. The coordinator must
  rerun the entire offline anchor suite including all original cases
  under the pinned interpreter and retain final status and complete log
  path. This correction remains unverified.
* Exercise the helper with independent byte vectors and owned synthetic
  roots, including high device bit, reordered IDs, fresh IDs on identical
  roots, same-device wrong workspace inode, swapped fds, wrong parent,
  stale names, path limits, alias, ACL, mode, short read and close failure.
  Freeze before selection, mutate each input afterwards and require drift
  refusal. Check no emitted raw IDs or sentinel. Compare exact candidate
  bytes against independent fixtures and feed the unchanged reader after
  removing synthetic scratch. Keep test_delivery_cross and its six original
  results. No fake receipt earns operational credit.
* Change every field independently, including bool-as-int, duplicates,
  missing and extra fields, hash widths, dependency order and archive size
  prefix, quoted command paths, script bytes, inode-only replacement,
  wrong driver, PID/group, selector and scope. Swap whole valid runs and
  repin both rows together. Require the owner comparison to catch facts
  outside reader coverage. Test absent, truncated, reordered, duplicate
  and injected lines, LF drift, oversized inputs and changed sidecar/log
  pins. Keep test_delivery_readback, selection, observations, wait,
  sidecar, validator and formatter controls unchanged.
* Before any integration require synthetic origin, routing and teardown
  negatives for wrong sender, inherited writer, incomplete return, late
  failure, signal, held/named drift, changed approval, false terminal
  receipt, missing external wait and failed descendant drain. Preserve
  test_launch's recording exporter and exact argv/env assertions,
  test_export's generic child and delivery distinction and ordinary.py's
  fixed fixture inventory. Add separate tests for the private return.
  No production exception for a fixture that emits no evidence.
* Only a separately authorized current ordinary foreground pair can cover
  real acceptance. Keep every original refusal, relocation, sibling,
  failed-copy recovery, dry packaging, profile, install, upgrade, rollback,
  stale refusal, recovery, return, uninstall through sequence five and
  decoy check in [paired acceptance](desktop-image-offline-observations.md#retention-and-acceptance).
  Preserve all existing proof, replay, mutation, safety, package, mode,
  importer, sanitizer, independent review and final default and release
  gates. Managed launch, release metadata and authority, image admission,
  signing, operator and public release remain separate and open.

Design only. No implementation, execution, verification or operational
acceptance is claimed.
