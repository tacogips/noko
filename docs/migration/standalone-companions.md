# Standalone companions for Noko on macOS

Design for independent review of `standalone-companions`. No implementation,
signing, installation or passing evidence is claimed.

## Invariants for review

1. A successful install exposes one complete, independently authenticated
   build in a previously absent directory. No attempt can overwrite another
   entry, select a build, edit policy or launch the payload. Uncertain
   publication never counts as success. Recovery preserves every prior tree.
2. A standalone host can start work only through the exact signed role of
   its own build. An absent optional role is unavailable. A broken selected
   candidate ends that operation. No downgrade to ordinary discovery, other
   prefix, script, default device or unrelated capability is possible.
3. Installation, signature, pin, operation grant and OS permission answer
   separate questions. No artifact supplies user consent. A read never
   commits. One authorized mutation can cross the commit boundary at most
   once. A late failure cannot certify non-dispatch or trigger repetition.
4. Every refusal stops before the next protected action. No unverified
   child resumes, no stale read escapes the final authorization check,
   no partial inventory or WAV becomes a successful result. Preserve prior
   committed output and report any uncertain effect. Every acquired resource
   has one owner through completion, cancellation and failure.
   For each suspended spawn, every attempt to send SIGCONT requires a
   verified current guest and an open launch decision. Denial closes that
   decision permanently, including during cleanup. Only a successful
   resume permits protocol traffic or graceful shutdown.

## What is missing

At `a5e62e1aa6e2420f1a24de437dcba95ebf516340`,
`src/commands/voice/helper.rs` discovered a helper and adjacent digest in
libexec or beside the executable. `packaging/homebrew/units.toml` listed
`NokoAppleNotifier.app` in the standalone Apple unit. That establishes the
installed journeys, without requiring a return to separate tier CLIs.
[Voice](surfaces.md#L334), [Apple effects](apple-effects.md) and the
[installed bundle journey](deferred.md) require usable clients, including
failure and restoration without developer tools.

Today `odin/voicehelper/stage.py` builds locally, signs ad hoc and writes
a digest. [Apple staging](../../odin/connectors/applehelper/README.md)
needs a signed standalone host, developer tools, a signer and independent
enrollment. Neither recipe supplies prebuilt delivery. Keep both working.
The digest alone cannot authenticate a replaced pair.

Freeze both inventories and their checks. The darwin-arm64 formula unit
in `packaging/homebrew/units.toml` stays `noko` plus `noko-storage`, with
the existing archive, formula, version probe and `odin/cmd/noko-release`.
The eight members in `odin/desktopdelivery/bundle.odin` stay exactly
Contents, Info.plist, MacOS with noko, noko-app and noko-storage, Resources
and NokoAppIcon.icns at their current paths and modes. No app nesting,
tap change, new catalog unit, postinstall, PATH registration or runtime
download. This work neither needs nor changes managed desktop generation,
app receipts, publication tooling or a future release decision.

## Proposed offline kit

Use a separate darwin-arm64 directory on independently provisioned local
media. Produce one exact set per kit, voice, Apple, or both. Each includes
a compatible CLI and storage worker. Test the ordinary two-binary release
separately as the absence control. Adding or dropping a role means choosing
a fresh complete kit. No overlay. The only kit entries are a prebuilt
`noko-companion-install`, `manifest.v1`, `manifest.sig` and `payload/`.
Use a directory to avoid an extractor or package scripts. Copy only the
following into a new prefix, including the two metadata files at its root.

| Selection | Exact payload leaves relative to prefix |
| --- | --- |
| Always | `bin/noko`, `bin/noko-storage` |
| Voice | `libexec/noko/noko-voice-capture`, `libexec/noko/noko-voice-capture.sha256` |
| Apple | Under `bin/NokoAppleNotifier.app/Contents/` only `Info.plist`, `MacOS/NokoAppleNotifier`, `_CodeSignature/CodeResources` |

Require exactly the intermediate directories implied by the leaves.
Use 0700 prefix, bin, libexec and libexec/noko, 0755 bundle directories,
0755 executables, 0644 sealed non-executable bundle files and 0600 other
data. Require an owner-private enclosing kit. Refuse unexpected signature
side files or metadata that changes execution. Preserve platform quarantine
and deny on an unevaluable platform restriction. Never strip quarantine,
re-sign or rewrite paths on install.

### Trust and compatibility

* Before executing anything, the operator verifies the installer from
  independently authenticated local instructions with system signature
  tools, strict Apple generic anchor, exact approved installer ID, team,
  architecture and SHA-256. Obtain expected manifest SHA-256 separately
  for the selected version and set. A value printed by the kit is
  insufficient. No available independent trust means stop. The installer
  also checks its live identity. Never run a payload to learn its identity.
* Build the installer and standalone host with the approved team and
  manifest verification public key fixed in their signed images. Use
  Security.framework detached ECDSA P-256 SHA-256 message verification
  over the complete manifest bytes with a single DER signature. No embedded
  key from media, network lookup, runtime override or bespoke crypto.
  Reject missing trust, malformed signature, trailing data or verification
  error. The host requires a signed manifest even when files disappear.
  Select this behavior by an explicit standalone build configuration,
  default off for existing hosts. An incomplete standalone configuration
  fails the build. A new key needs newly trusted binaries.
* Proposed canonical manifest is ASCII LF records, final LF required,
  no CR, blank lines or escaping. First line `noko.companions.v1`.
  Next line contains, separated by a single space, release version
  (current CLI grammar), full source commit, frozen build-input SHA-256,
  target, minimum macOS major.minor, team, set (`voice`, `apple`, `both`)
  and protocol revision `1`. Then one byte-sorted line per payload member,
  including directories, with relative path, kind (`dir`, `file`, `exe`),
  four octal mode digits, decimal length, SHA-256, signing ID and arm64
  CDHash. Directories use length 0 and absent digest. Only executables
  have signing fields, with bundle identity on its executable. Absent
  fields are literal `-`. Require lowercase hex at exact widths (40 for
  commit and CDHash, 64 for SHA-256), canonical unsigned decimals, bounded
  identifier tokens and exact table membership. Reject duplicates, aliases,
  gaps, unknown versions and noncanonical encodings. Bound metadata at
  64 KiB and signature at 128 bytes, check sizes against pinned lengths
  before streaming, check all additions and conversions before use.
  Metadata cannot include its own digest. Bind its external pin in the
  installer invocation and receipt.
* The maintainer freezes one source revision, target, deployment floor,
  dependencies, tools, flags and production inputs. Build a distinct host
  per set with set, version, target and frozen input identity embedded.
  Include a unique build nonce in those frozen inputs. Sign exactly one
  manifest per such identity. Rebuilding or re-signing any member requires
  a fresh identity and host. Reject conflicting records at preparation.
  Use existing CLI and storage entry packages, VoiceCapture.swift,
  Native.swift and embedded voice Info.plist, and the exact Apple source
  list, plist and entitlements in `odin/connectors/applehelper/install.py`.
  Sign finished images and seal the bundle before hashing. Generate the
  voice sidecar from final bytes as 64 lowercase hex and LF. Sign metadata
  last. Never include test trust, fixture endpoints or mutable build paths.
  Keep private signing operations outside the receiver and offline tests.
* Require strict signatures, Apple generic anchor and same approved nonempty
  team throughout. Keep `com.tacogips.noko`, `dev.noko.voice-capture` and
  `com.tacogips.noko-apple.notifier` with bundle version 1. Propose
  `com.tacogips.noko.storage` and `com.tacogips.noko.companion-install`
  for the two other signed roles. Check exact executable and plist binding,
  microphone usage text, hardened runtime and reviewed role entitlements
  (audio input only for capture, Apple events for the Apple bridge).
  Reject extra privileges, ad hoc production code, wrong slice, unsupported
  minimum OS, unexpected loaders, writable search paths or transitive
  dependencies outside approved system locations. Inspect actual Mach-O
  bytes including deployment and linkage on the clean target.
  Team, keys, certificates, release version, supported OS floor, distribution
  clearance and actual delivery channel remain external inputs. These
  proposed identities and format do not assert any provisioned signer.

## Install, reopen and restore

Proposed receiver interface, with physical absolute paths and an independently
supplied pin, uses the verified installer's own directory as the kit root.

```text
noko-companion-install install PREFIX MANIFEST_SHA256
noko-companion-install inspect PREFIX MANIFEST_SHA256
```

Both verbs are offline, no shell, compiler, interpreter, source checkout,
privileged service, signing identity, network or HOME policy access.
Exit 2 for usage before IO, 1 for refusal or uncertainty, 0 only for a
complete result. Return a single bounded record with format, operation,
outcome, manifest digest, version, target, set, observed root device/inode
and role hashes including selected Apple CDHash when present. Omit
unverified fields on failure. Use fixed reason codes. Missing, partial
or undeliverable success output leaves the caller uncertain.

1. Require a dedicated private standalone parent outside app, package
   manager, source, policy and kit trees. Reject known managed roots and
   aliases, overlapping trees, dot components, empty components, embedded
   NUL and paths too long for any resolved consumer including its NUL.
   Allow spaces. Walk from root by pinned no-follow directory descriptors,
   root or effective owner ancestors without group/other writes, private
   effective-owner parent on a local filesystem. Reject unsafe ACLs, links,
   multiply linked files, special nodes, mount crossings below the parent,
   set-id, traversal errors and ambiguous names. Check exact enumerated
   spelling even on case-insensitive volumes. Apply equivalent custody to
   source media and every reopen. Never use prefix string comparison alone.
2. Verify independent pin, signature, compatibility and full source tree.
   Create a fresh exclusive private sibling under the held parent. Copy
   from checked descriptors into new files, never cloning links. Check
   identity, length, mode, owner, times, EOF and digest before and after,
   handle short IO and EINTR, sync and explicitly close files and sync
   directories bottom up. Re-enumerate scratch independently, verify
   signatures there, rebind parent and source names and scratch identity.
   Any defect before publication aborts without installing. Clean only
   proven owned scratch after all writers stop. Leave uncertain debris
   untouched. A fresh attempt uses a new name.
3. Publish the whole directory once via descriptor-relative exclusive
   rename (`odin/renameexcl`). Any occupied destination including a dangling
   link blocks replacement. Sync parent, reopen the exact object, compare
   identity and run full inspection again before reporting installed.
   Check closes and output. Once rename may have happened, any error,
   interruption or lost receipt is uncertain. Never delete, overwrite,
   automatically activate or silently retry. Concurrent publishers can
   have at most one winner for a name.
4. `inspect` independently walks and authenticates an existing prefix
   against the external pin without modifying it. On interruption, stop
   writers, inspect the exact final name. Only proven absence allows a
   new attempt there. A complete match establishes observed contents,
   not prior durability. Require fresh successful durability checks under
   custody before adoption, or use a new prefix. Preserve conflicts.
   Relocation uses the same install from trusted media into another
   physical parent, followed by inspection. Also test moving an intact
   quiescent prefix and rechecking it without build paths.
5. Keep A intact while installing B. Quiesce and join users, verify B,
   withdraw old Apple authority, select B by explicit absolute
   `PREFIX/bin/noko` and separately enroll current rights. No mutable
   active symlink, automatic search or persistent selector. If interrupted
   between steps stay disabled until independently reconciled. Rollback
   repeats inspection against A's own still-approved pin, quiescence,
   withdrawal, explicit selection and fresh enrollment. Use isolated
   compatible profiles, never downgrade user data or restore a policy
   backup. On first-install withdrawal revoke before retiring the tree.
   Never replay interrupted commands. Neither selection nor a receipt
   can revoke another executable with the same identity.

## Runtime and authority

Keep argument validation, help, platform refusal and routing ahead of
discovery. No global startup probe. Share a small pure manifest and
publication decision package `odin/companion` with a Darwin adapter in
`odin/companion/local` for descriptor custody and Security bindings.
Keep installer IO in `odin/cmd/noko-companion-install`. Bind verification
at the existing Darwin launch sites via narrow role checks, keeping
platform imports out of pure decisions and preserving package isolation.
No import of release tools, desktop installer, provider, audio or GUI
frameworks into the CLI. Preserve all ordinary build paths.

Reserve a fixed scratch-name prefix, reject it for install destinations
and refuse standalone launches under it. Publication makes files visible.
Only the operator selects a verified final path after successful inspection.
For standalone launches resolve the real running image, verify the signed
manifest, live and on-disk host identity, embedded build tuple, exact
relative layout and required pair. Verify the requested optional subtree
and absence of alternate candidates. Never infer a role from an extra
file. An unrelated optional failure cannot grant or redirect another
operation. Hold descriptors through launch, compare path bindings and
file identities again, spawn suspended with existing descriptor and group
discipline, verify actual guest path, live signature, team, ID, selected
CDHash and static image against the pinned role before resume. Recheck
bindings and cancellation. On uncertainty stop and reap without resuming
or sending requests. A pre-spawn stat alone leaves a race. Preserve
`storagecli/child_darwin.odin` real sibling, empty argv payload and
environment, slots 0–4, grant channel, timeout and reap semantics.
The trusted operator controls the selected executable and private HOME.
A hostile owner replacing the executable before invocation or restoring
all private state is outside this local trust boundary.

### Suspended child ownership

Apply this order to standalone storage `Child`, voice `Process` (both
inventory and listen) and Apple `Effect_Child`. Track successful resume
separately from PID ownership, elapsed time and verification success.

1. Check admission before spawn. Spawn suspended in a new group led by
   the child. Storage must add group creation and suspension to its
   close-on-exec flags before using negative PID signals. Never signal
   the caller's group. On spawn failure close acquired descriptors only.
2. On success immediately record the owned positive PID and group with
   `resumed = false`, before any fallible parent setup. Finish descriptor
   setup, verify the live guest and recheck bindings, applicable authority,
   deadline and cancellation. Only the launch owner may then issue one
   SIGCONT to that PID. Set `resumed` only on success, before handing off
   for exchange. A failed signal is terminal. Never retry it in teardown.
3. On any pre-resume failure, including close or nonblocking setup failure,
   mismatch, uncertainty, expiry or cancellation, forbid transfer and
   immediately issue SIGKILL to the owned group then directly to the
   leader, attempting both even if the first fails. No SIGTERM, grace
   interval, SIGCONT, protocol shutdown or drain wait. Close all remaining
   ends once and reap the exact leader. A failed close cannot skip reaping.
   After successful resume retain each role's normal stop, drain, escalation
   and join rules. Cleanup never issues SIGCONT.
4. Finish group signaling before collecting the leader. Retry interrupted
   waits within existing cleanup limits even after cancellation. Record
   signal, close and wait failures. Only a matching terminal wait confirms
   reap. Invalidate signal targets on reap or loss of ownership, never
   signal a reused ID, and make repeated cleanup harmless. Surface
   unconfirmed cleanup as failure without claiming reap or changing an
   uncertain dispatch to a proven refusal.

In `storagecli/child_darwin.odin` cover partial setup in `spawn_worker_with`
and finish verification before `run_darwin.odin` enters `exchange_reply`.
In `voice/helper_darwin.odin` complete failed-start cleanup inside
`spawn_helper` since both callers return immediately on error. Bypass
`end_helper`'s normal TERM grace for a suspended child. Keep ordinary
unsuspended paths distinct from denied suspended launches.

### Voice

Preserve [capture](completion-voice.md) and [lifecycle](noko-voice-input-lifecycle.md).
Ordinary `voice/helper_darwin.odin` prefers ../libexec/noko then sibling
only on existing ENOENT/ENOTDIR lookup absence. A present bad first
candidate is terminal. Standalone declares only libexec, so absence there
cannot select a sibling. Keep no-follow regular readable owner/root files,
0022 clear, execute access, 256 MiB helper, 4096-byte UTF-8 sidecar,
lowercase first-token match and device/inode/size/mtime/ctime recheck.
Additionally authenticate both standalone files against the signed record.
No environment override or PATH. Inventory never requests capture.
Only explicit listen selects the requested opaque UID or the default when
omitted, with processing true by default. No fallback after denial or loss.
Preserve the 10 s inventory budget, framing, streaming without a capture
deadline, segmentation, bounded inbox, retention and cancellation flush
rules. Stop, drain and join before release. Recording grants no other use.

### Apple

Keep `connectors/apple/{policy_darwin,identity_darwin,effects_darwin,helper_darwin}.odin`
and `connectors/applehelper/main.swift` as the policy, identity and peer
boundaries. Resolve only the sealed sibling of the real host. Retain tree
depth 12 and 1024-entry limits, exact executable, strict static and live
checks, suspended launch, signed parent and private pipes before accepting
a request. Preserve deadlines, wire limits and all existing helper verbs.

Correct the existing Apple path for ordinary and standalone use.
In `helper_darwin.odin`, add the resume flag to `Effect_Child`. Keep
`helper_start` as the sole resume site after `live_helper` and the final
launch checks. In `effects_darwin.odin`, preserve `native_effect`'s call
to `helper_stop` even on failed start. Branch there on ownership and
successful resume before graceful shutdown. Remove the unconditional
SIGCONT and reserve the 300 ms TERM grace for resumed children only.
Keep `helper_finish`'s successful reap terminal. Report stream closure
and confirmed reap separately, retaining the unreaped diagnostic.

The owner independently checks the intended arm64 CDHash and signer
against trusted build evidence and inspection. With users stopped, the
owner provisions the existing v1 policy via a private exclusive temporary
file, sync, checked close, atomic replacement and directory sync, then
reopens it. Use literal private HOME, 0700 directories, single-link
0600 `.noko/apple/effects.json`, no links, 65536 bytes maximum, exact
keys, positive i64 generation, 40 lowercase hex helper_cdhash, phone_calls
and at most 512 distinct exact grants. Follow the [owner schema](../../odin/guides/text/apple.md).
Withdrawal publishes empty grants and phone_calls false. Every replacement,
including rollback to the same pin, requires a strictly higher generation
than any previously issued by the owner. Serialize writers, retain the
high-water value independently and stop on missing history, uncertainty
or overflow. The current parser checks positivity and in-flight equality.
It cannot detect whole-policy replay across restarts on its own. No new
automatic grant writer, cross-restart freshness claim or authority from
manifest, CLI flags, registry, environment or OS permission.

| Command | Required decision and observable |
| --- | --- |
| notifications list | notifications_read, own delivered items only, reject ambiguous IDs |
| notifications settings | notifications_read, report authorization separately, denied settings differ from inaccessible delivery state |
| notifications dismiss --id ID | notifications_dismiss for that exact ID, resolve one own item, prepare and commit once, confirm absence |
| notifications post --title TEXT --body TEXT | Existing change.odin NOTIFICATIONS_POST script path with existing checks and outcome, independent of helper, policy and voice |

No implicit prompt, foreign center, dismiss-all, post fallback or promise
that a post appears in the helper center. No notification grant opens
attachment.key, exports files, starts audio or enables calls. Retain
attachment handle authentication and all separate phone and device grants.

Reopen private policy at admission, after identity verification, before
request transfer and at prepared commit. Compare generation, enrolled
pin, exact operation and selector, deadline and cancellation. Check native
permission and target again at use. Add a final notification read check
after complete helper success before releasing data to rendering. Discard
late replies on mismatch. Preserve existing CLI envelope and untrusted
text handling. Before a possible commit report not_dispatched for refused
writes. Partial commit transfer, lost acknowledgment or later failure means
unknown. Never retry. No claim that revocation undoes an effect already sent.

## Execution slices and proof boundaries

The first independent task is the fixture oracle in step 1. Write literal
expected paths, kinds, modes and canonical manifest bytes for each set,
one-field rejection vectors and the ordered launch observations below
under `tests/standalone_companions/`. Derive them from this contract
without importing the producer, receiver or Odin decisions. This needs
no signing, model execution or runtime changes. It supplies expectations
only. After review, specify both models independently. The coordinator
must establish each model's positive and negative obligations before
its dependent Odin work. The existing Apple teardown repair can proceed
after the launch gate alone, against the existing Apple fixture, before
kit integration. Keep standalone integration in step 4 order.

1. Freeze the table, malformed vectors and independent fixture oracle in
   `tests/standalone_companions/`. Specify `odin/companion/publication.qnt`
   before implementing the transaction. Model two attempts, one destination,
   old preserved prefix, absent/foreign/A/B identities, staged verification,
   binding loss, exclusive rename, sync, reopen, receipt loss, crash and
   retry. Check `exclusive`, `completeAtPublish`, `preservePrior` and
   `successRequiresDurability` against independent observations. Refute
   replacement and early-success controls. Witness success, conflict,
   crash on both sides of rename, uncertain reopen and fresh retry.
2. Separately specify `odin/companion/launch.qnt` before changing launch.
   Use two builds and pins, two selectors and generations, absent/valid/bad
   roles, suspended guest, substitution, withdrawal, cancellation, read,
   prepare, commit, reply loss and cleanup. Check `verifiedBeforeResume`,
   `currentAtDispatch`, `currentAtDisclosure`, `atMostOneCommit`,
   `noFallback` and `ownedUntilReaped`. Include post bypass of companion
   discovery only. Refute guest-swap acceptance and stale-grant commit.
   Distinguish suspended, verified but suspended, resumed, denied pending
   cleanup, reaped and unconfirmed. Observe signal attempts and outcomes
   separately, including cleanup, group and PID kills and terminal wait.
   Include setup failure, cancellation after verification, failed resume,
   lost wait and repeated stop. Check that denial cannot enter grace or
   resume and that confirmed cleanup requires the matching reap. Refute
   a cleanup-only SIGCONT after mismatch even with zero requests. Witness
   both denied cleanup and a successful verified launch through reap.
   Keep finite domains explicit and verify all reachable states of each
   abstraction. Record init, operation and all inputs in post-state.
3. Implement pure decoding, matching and publication transitions with
   external consumer tests and replay. Then implement Darwin inspection
   and the prebuilt installer with injected IO faults. Follow
   [desktop custody](desktopdelivery-core.md) principles of independent
   pins, exact tree enumeration and observed identities without extending
   its roles or borrowing its verdicts.
4. Add isolated producer `packaging/standalone/prepare.py` and receiver
   instructions there. Exercise frozen fixture kits and real production
   source selection separately. No edits to existing staging or release
   tools. Implement host and storage checks, then voice, then Apple and
   read reauthorization in separate increments. Keep each independently
   runnable against installed fixture trees. Coordinate import checks
   before and after each dependency change.
5. Join the offline journeys in `tests/standalone_companions/check.py`.
   Only the coordinator integrates an additive
   `verify:standalone-companions` task in `mise.toml` and final gates.
   No edits to shared runners or removal of existing expectations.

Reuse `odin/voice/model.qnt` safe, framing, segmentation, single flush
and reap witnesses and `proofs/Voice.lean` frameOk_iff, speech_iff,
emits_iff and split_delivers_all under that package. Preserve Apple
A1–A10 and W1–W8 and effects controls as implementation obligations.
No changed exact arithmetic, signature algorithm or new Lean theorem is
proposed. Use checked bounds and existing libraries. Any new exact
algorithm needs its theorem and proof first. Neither formal abstraction
proves filesystem durability, signing, native permission or physical IO.

## Independent offline acceptance

* Build fixtures separately from the receiver. Resolve the checkout build
  root before changing HOME, use a fresh private run directory for TMPDIR,
  TMP and TEMP, isolated HOME, XDG, profile, inbox and synthetic grants.
  Keep binaries and traces under .raven. Run the receiver with no checkout,
  SDK, Python, Swift, mise, signing tools or compiler available, empty PATH
  and unrelated cwd. Only system runtimes and offline validation APIs are
  required. No live services, real credentials, desktop or microphone.
* Compare unmodified formula and desktop inventories byte for byte against
  their own controls. Show absent-helper refusals in a clean base CLI.
  Install all three sets in paths with spaces, remove media access, move
  and reopen, run exact version and storage put/get with private directory
  and grant descriptors, compare binary bytes and denial without grant.
  Check omitted capabilities and help/usage with zero side effects.
* Use a separate test key and compile-time trust doubles only. Sign the
  fixture host before embedding its CDHash in the fixture Apple peer,
  then sign the bundle and manifest. Keep real resource seal, guest,
  path, digest and protocol checks. Test team decisions independently
  including empty and mismatched teams. Require production rejection of
  fixture trust. Inspect production sources and linkage without invoking
  native endpoints. Keep real signed release acceptance open.
* Independently alter pin, key, signature, manifest field, target, build,
  mode, owner, executable, both voice files together, sealed resource,
  entitlement, version, role, path, link, hardlink, ACL, size and EOF.
  Include malformed, missing, excess and duplicate members. Swap parent,
  candidate and suspended image at barriers. Race two installers, preseed
  dangling and occupied names, fail each allocation, read, write, close,
  sync, rename, reopen and output, crash at each boundary. Compare tree
  snapshots, sentinels and policy before and after. Exercise fresh retry,
  A to B to A, changed and reused pins, denied old rights and no automatic
  replay. Independently count launches, resumes, requests, effects and
  disclosures. Require zero downstream actions after each refusal point.
* For each role, use a fixture-only recorder at the actual spawn, signal,
  grace, transfer, close and wait calls, including all cleanup paths.
  Collect ordered targets, arguments and results outside the child and
  compare with the frozen oracle. Keep production descriptor sets intact.
  Pair this with a fixture entry marker before protocol handling. A clean
  run must show one suspended spawn, matching live check, one successful
  PID SIGCONT, entry and one terminal reap. Missing observations fail.
* Preserve the Apple `tests/apple_effects/check.py` before-launch swap
  and APP_UNAVAILABLE exit 5. Force a distinct signed guest between the
  last static check and spawn and require proof it was spawned suspended
  and rejected live. Separately replace the path after suspended spawn
  before rebinding. Exercise both races for all roles. An earlier refusal
  cannot satisfy a post-spawn case. Require group SIGKILL then PID SIGKILL,
  closed streams, one matching terminal reap and no surviving child.
  Require zero SIGCONT attempts, TERM, grace, entry markers, grant or
  request bytes, effects and disclosures. Endpoint silence alone cannot
  establish this. Repeat for setup failure, expiry and cancellation before
  resume. For injected resume failure allow exactly one failed verified
  attempt and no retry. Inject interrupted waits and unconfirmed cleanup
  separately. Require explicit failure on lost confirmation. Restore the
  old teardown SIGCONT in a mutant and require failure on that signal
  even if the guest never reaches its endpoint.
* Reuse `tests/voice_capture` synthetic input inventory, exact ordered
  CLI lines, empty list, nondefault UID with spaces, omitted UID and both
  processing choices. Test unknown UID, lost device, malformed frames,
  timeout, missing or changed digest with good sibling and blocked output.
  Feed 4800 samples of 4096 then 11200 zeros in uneven frames, hold open
  until one announcement, compare all 44 WAV header and 32000 PCM bytes,
  1000 ms, peak, path and 0600 mode. Cancel before header, during speech
  and silence, assert bounded drain, single flush as applicable and no
  surviving child or callback.
* Reuse `tests/apple_effects` persisted synthetic center with two owned
  deliveries and foreign rows. Check settings, list, read-only denial,
  wrong/duplicate ID, exact dismissal and fresh-process relist. Revoke at
  admission, prepare and delayed read. Test wrong parent, malformed pipe,
  timeout and lost reply after one effect. Independently exercise the
  `tests/apple_write` script double for post with helper absent, damaged
  and present, one displayNotification on valid input, none on invalid
  input, no center change or helper start. Scan both streams, files and
  logs for canaries. Require clean controls then targeted failures for
  bypassed manifest authentication, fallback and early publication success.
  Keep all existing mutation controls.

One operation owns each allocator, descriptor, CF retain and child. Reserve
before transfer, publish once, clear moved owners, check all close results
and keep borrowed data within its owner. Stop, wake, join and then free.
Use barriers, fatal bad-memory tests, allocator failure sweeps, vet and
address/thread sanitizers for new manual memory, threads or callbacks.

## Evidence required before closure

Coordinator only, after review. Simulate, verify and refute through
`scripts/migration/formal.py` before dependent Odin work. Retain model
and transitive imports, options, bounds, seeds, state counts, engine,
tool versions, Raven commit, evidence key, terminal status and complete
log path. Use Veil readiness and verification, Rust-first refutation.
Missing engine, timeout or incomplete log leaves the obligation open.
Respect 180 s searches, no identical timeout retry, one isolated system
kill retry and documented single-model Java exception only after no
verdict with teardown. Reuse intact matching passes. Replay separately
through current production transitions from an external consumer, deriving
actuals from decoded inputs only and comparing every observable at init
and each step. Preserve minimized failing traces under tests.

Record checked commit, clean input inventory, exact command and flags,
target and OS, fixture and signer class, manifest and file digests,
role identities, prefix observations, expected and actual bytes, durable
state, event counts, cleanup, terminal exit and complete log path per
case. Keep fixture and production evidence separate. Report only redacted
records. No timeout, crash or unrelated mutant failure counts as a pass.

Use coordinator scheduling with at most two heavy jobs, check modes
`-o:none`, changed packages and importers, safety, check-modes, packages,
connector-base, storage-soko, voice-input-lifecycle including capture,
apple-read, apple-write, apple-effects, cli-package, desktop delivery
inventory and existing staging checks. Keep the full suite for final
integration once. Independent review must match the checked revision.
Offline success cannot establish production signing, notarization,
distribution, TCC consent, physical capture or visible delivery. Leave
each unevidenced gate explicitly open.
