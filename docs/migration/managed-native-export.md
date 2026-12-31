# Current native bundle evidence for the managed launcher

Source review at `6b0f533fc45bf4231d7aece31c1d61ebdf16428f`. All execution is pending.
Use the **clean candidate HEAD after this document and any repairs land**.
The earlier [delivery observations](desktopdelivery-stage-preflight.md#L228)
are useful diagnostics only. The coordinator owns execution, independent input
review and the two machine-wide heavy slots. Use one slot for this sequence.

## What to measure first

The first result is whether the managed decoder accepts the exact bytes Odin
published and returns the sizes and SHA-256 values of all three independently
read images. Use the existing rehearsal once for both generations.
`tests/native_completion/services/delivery.py:29–31,175–206` imports the actual
`tests/desktop_delivery/command/check.py` and calls its **full_run** with
additional native checks. No separate invocation of its main is needed.

* In `command/check.py:112–144,231–253`, use one live OfflineRun, the reviewed
  synthetic ICNS and the denied then authorized build. Carry the returned
  build pin into authorized stage and the returned bundle pin into inspect.
  Never discover a pin by hashing a file. The CLI binds the run as metadata
  owner (`odin/cmd/noko-desktop-delivery/launcher_darwin.odin:211`).
  `main_darwin.odin:80–89,111–138` rechecks images and icon, calls local.stage
  and inspects its publication. In `odin/desktopdelivery/local`,
  `stage_darwin.odin:467–528` checks the tree around real product probes,
  seals the record and creation evidence, publishes and rechecks. Only a
  committed success with clean cleanup counts.
* For pin `G:H` read the 0600 sibling
  `workspace/stage-G/bundle.record` outside `Noko.app`. Require SHA-256 H,
  matching native inspection, tree, version, number, modes, plist, icon
  and Mach-O headers. Pass the unmodified bytes and original pin to
  `launcher_session.py:146–204`. Compare its entire map with the measured
  (length, binary SHA-256) of role 0 noko-app, 1 noko, 2 noko-storage.
  Inventory order differs from role order (`records_darwin.odin:206–253`).
  Neither a Python encoder, a peer fixture, a reconstructed pin, a build
  record nor a loose app copy supplies this evidence.
* The first comparison completes at `command/check.py:140` for A. The
  existing flushed marker at line 253 proves **both** stage calls returned
  with assertions enabled. There is no single-A marker. In particular,
  `delivery.py:76–83,101–172` intercepts stage **before** line 117 returns
  and runs A's faulted install and recovery first. A failure there says
  nothing about decoder compatibility. The owner removes scratch on exit
  (`launch.py:335–345`). The printed path is ephemeral.

If a separately observable first result or retained native sample is needed,
make one reviewed harness change **before** freezing the candidate. In
`delivery.py` insert a comparison immediately after the successful independent
native inspect at 122–123, before the relocated controls and recovery.
Leave the existing recovery call at 134–135 in place.
Use the real pin, read the bounded record once, use command.bundle_roles
and the three already-read member byte strings at 110–113 (accumulate only
lengths and digests). Emit a flushed private evidence line with version,
number, pin, tree digest and role facts. If bytes must survive cleanup, include
the exact bounded record as hex in that private log, never as future authority.
Retain the original check.py assertions and every control. Reject mismatched
pin, swapped roles, changed file, truncation and trailing byte. No new build,
export mode, authority flag or launcher branch is needed.

## Preflight and input review

Use native Darwin arm64, already prepared offline tools and dependencies,
no downloads, real profile, credentials, signing, network or visible UI.
From the checkout root use pinned absolute Python 3.13.18 (`PY`) and physical
mise Odin dev-2026-12 (`ODIN_ROOT/odin`). Keep assertions enabled. Use the
original HOME only for placement, with original ODIN_BUILD_ROOT if set.
These are coordinator commands in Bash. Record each foreground argv, complete
private log path and final status, including failure. Stop on any error.

```bash
set -eu
umask 077
placement=(/usr/bin/env -i "HOME=$HOME" PATH=/usr/bin:/bin LC_ALL=C)
if [[ ${ODIN_BUILD_ROOT+x} ]]; then placement+=("ODIN_BUILD_ROOT=$ODIN_BUILD_ROOT"); fi
root=$("${placement[@]}" "$PY" -IB scripts/odin_paths.py)
HEAD40=$(/usr/bin/git rev-parse --verify HEAD)
/usr/bin/git status --porcelain=v1 --ignore-submodules=all
/usr/bin/git ls-tree HEAD vendor/emaki vendor/hako vendor/odin-http-client vendor/soko
```

Require empty status, reviewed HEAD and populated matching gitlinks. For
preparation only, use a fresh `run=$(mktemp -d "$root/run.XXXXXXXX")`,
register cleanup of that run on exit after reap, and a unique private
coordinator evidence directory E under the validated physical checkout
output. Use a short physical path. Keep binaries there. In the following
commands E, CLT_SDK and tool paths are supplied by the coordinator.

```bash
mkdir "$run/home" "$run/config" "$run/cache" "$run/data" "$run/state"
private=(/usr/bin/env -i PATH=/usr/bin:/bin LC_ALL=C "HOME=$run/home"
  "TMPDIR=$run" "TMP=$run" "TEMP=$run" "XDG_CONFIG_HOME=$run/config"
  "XDG_CACHE_HOME=$run/cache" "XDG_DATA_HOME=$run/data" "XDG_STATE_HOME=$run/state")
offline=(/usr/bin/sandbox-exec -p '(version 1) (allow default) (deny network*)')
"${private[@]}" "${offline[@]}" "$PY" -IB tests/native_completion/services/ordinary.py export-fixtures
DRIVER="$E/build-stage"
"${private[@]}" "${offline[@]}" "$ODIN_ROOT/odin" build tests/desktop_delivery/build_stage \
  -o:none -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access -out:"$DRIVER"
/usr/bin/shasum -a 256 "$DRIVER" "$ODIN_ROOT/odin"
```

Reuse intact identical fixture evidence and a current independently pinned
driver instead of repeating those steps. Build the driver only outside
acceptance when missing or stale. Require a protected, unaliased executable
arm64 file, link count one, no extended ACL. Obtain DRIVER_SHA256 from
independent review of its provenance and bytes. Do not rebuild during handoff.

```bash
svc=tests/native_completion/services
exporter=("${placement[@]}" "$PY" -IB "$svc/export.py" --revision "$HEAD40"
  --odin-root "$ODIN_ROOT" --sdk "$CLT_SDK" --stage-driver "$DRIVER"
  --stage-driver-digest "$DRIVER_SHA256")
"${exporter[@]}" --observe
```

Observation stages both trees, executes the pinned snapshot driver and
prints candidate JSON. It neither probes Odin nor launches delivery and
destroys both trees (`export.py:665–711,751–770`). Review independently
against the following inputs before authorizing execution.

* `export.py:186–264,275–465` verifies committed blobs, selected submodule
  HEADs and cleanliness, including Soko
  `2596ef557673c1391ce557dfe8f5ee01d1c991be`. Follow the three production
  roots, literal imports, foreign inputs and loads including the plist
  template, VERSION, prepared Hako SQLite archive and generated HTTP TLS
  package. Check their provenance, membership and hashes separately from
  gitlinks. Preserve the exact Emaki/Gekko alias materialization, compiler
  base/runtime, intrinsics and four valgrind exceptions. No whole checkout,
  Raven dependency, full SDK, symlink farm or compiler installation copy.
* `export.py:468–599` requires a versioned physical CLT MacOSX SDK with
  both settings files, arm64 and deployment 14.0. Review implicit c, m,
  System, all requested libraries/frameworks and transitive available
  install-name stubs including canonical and alias spellings. Resolve
  within the SDK and copy regular files. Check Odin, libLLVM and
  libzstd.1.5.7 arm64 images, staged xcrun/clang wrappers, restricted
  searches and six in-place Apple hashes (clang, ld, libtapi,
  libcodedirectory, libLTO, libswiftDemangle). The manifest is itself in
  the toolchain tree. Missing stubs or changed tools stop the run.
* The two nonzero 64-hex pins are native `noko-desktop-input-tree/v1`
  snapshots, covering sorted names, modes, counts, lengths and bytes
  (`snapshot_darwin.odin:10–126`). A Git tree ID or compiler hash cannot
  replace either. Keep 250,000 entries, depth 64, 2 GiB/file, 64 GiB/tree,
  paths below 1024 bytes, 180 seconds/scan and 32 MiB per inspected SDK
  stub. Budget disk from actual closure sizes plus build, stage, mutation,
  relocation and install copies. Allow for multiple in-memory image copies
  in `build_stage/check.py:167–227`. Keep 512 MiB/image, 16 MiB/icon and
  256 KiB/record. Never trim required inputs to meet limits.

## Approved execution

The independent owner supplies `$root/approvals/$SELECTOR.json`, a private
0700 parent and unique owner 0600 regular file, no extended ACLs, at most
16384 bytes. SELECTOR is the independently supplied SHA-256 of the exact
UTF-8 bytes. Require precisely HEAD40, ODIN_ROOT, CLT_SDK, DRIVER,
DRIVER_SHA256, SOURCE_SHA256 and TOOLCHAIN_SHA256 as unique strings
(`launch_custody.py:95–110,168–226`). No self-approval from observe.
Use the same placement and trusted pinned interpreter directory with
python and python3 resolving to PY. With the check pair and completion
controls already prepared by the coordinator (`mise.toml:6967–6971`), the
exact rehearsal payload is

```bash
"${placement[@]}" "PATH=${PY%/*}:$ODIN_ROOT:/usr/bin:/bin" \
  "NOKO_COMPLETION_APPROVAL_SHA256=$SELECTOR" "$PY" -IB tests/native_completion/launch.py rehearsal
```

Leave ODIN_CHECK_RELEASE unset. Ordinary services alone skips delivery.
`launch.py:265–332,348–381` holds the prepared pair, freezes the approved
driver, builds command and sibling once each and runs this exact inner
argv (shown for audit only, never run twice)

```bash
"$PY" -IB "$svc/export.py" --revision "$HEAD40" --odin-root "$ODIN_ROOT" --sdk "$CLT_SDK" \
  --stage-driver "$FROZEN" --stage-driver-digest "$DRIVER_SHA256" \
  --source-digest "$SOURCE_SHA256" --toolchain-digest "$TOOLCHAIN_SHA256" \
  -- "$PY" -IB "$svc/delivery.py" "$WORK" "$COMMAND" "$SIBLING" "$FROZEN"
```

Only the exporter passes the five NOKO_DELIVERY fields. Direct check.py
requires explicit flags (`command/check.py:340–363`), cannot consume these
variables alone and loses the composed controls. A shell wrapper or generic
child also changes Seatbelt placement (`export.py:624–635`). Preserve the
exact delivery exception, owner socketpair and descriptor mapping
(`offline_launcher.py:455–487`), inner network denial and precise copy fault
(`delivery.py:34–41,137–155`). Do not nest Seatbelt. The Python harness
also invokes relocated products directly (`command/check.py:192–228,262–303`).
Require an independently offline isolated host for those paths. A poisoned
PATH alone provides no network isolation.

## Resolve discrepancies before spending another build

1. **Output placement.** A valid paired output link is supported by
   `scripts/raven-setup.py:380–412`, but `launch.py:392–395,217–229,246–254`
   feeds logical output paths to `launch_custody.py:38–52,95–100`, which
   rejects any resolved spelling difference. This is conditional on actual
   placement, unobserved here. If linked, stop before builds. In a separate
   reviewed change use the existing independently validated physical output
   for evidence and pair paths, retaining and rechecking the authorized
   link pair and destination identities through cleanup. Apply equivalent
   independent validation to any linked prepared vendor root or fail closed.
   Keep final leaves, manifest, tools and other ancestors alias-free. Test
   physical and approved paired layouts, wrong or swapped links, replaced
   roots and aliased leaves. Never replace links or relax canonical globally.
2. **Version and linkage.** `VERSION:1` is 0.1.0. Fixture authority in
   `offline_launcher.py:161–185` and `build_darwin.odin:46–96,250–306`
   permits 1.0.0/1 and 1.1.0/2 only in Check. Preserve the exact CLI define,
   target, single thread, vet, no rpath, no source version and -o:none
   recorded at `records_darwin.odin:295–317`. Require exact
   `noko <requested version> (odin)\n` and app help/error plus storage probe
   (`probe_darwin.odin:56–118`). The separate build_stage/check.py:150,329–344
   expects 0.1.0 as the core of its own qualified fixtures. Do not apply
   that helper to A/B or edit VERSION. Release still requires VERSION.
   Both compiler probes already accept literal odin or their own exact
   absolute argv[0], then ` version dev-2026-12`, legacy empty/colon/space
   tail or `-nightly` optionally followed by colon and 7–40 lowercase hex,
   one final LF, exit zero and empty stderr (`export.py:652–662,695–700`).
   No trimming or path substitution. An IO result at line 306 alone cannot
   identify a linker failure. Diagnose only the failing role with the same
   staged inputs, cwd, environment and argv under denial, capturing bounded
   diagnostics privately. Repair only a demonstrated missing closure edge
   with positive and refusal fixtures, then observe and review afresh.
3. **Launch coverage.** Only CLI receives a version define. Different pins
   do not guarantee different app bytes. Measure both. Rehearsal exercises
   early exits before election (`odin/cmd/noko-app/main_darwin.odin:31–44`)
   and never calls OfflineRun.launch. For [managed acceptance](desktop-approved-generation.md#independent-offline-acceptance)
   keep a separate reviewed offscreen Desk/event-source composition with
   distinct app and CLI bytes and unchanged protocol. The exporter reads
   committed blobs, so a dirty overlay cannot supply it. Require separately
   reviewed committed fixture inputs and pins, never patch installed images.
   Keep the same owner through install and fresh selection of exact state,
   transaction and Current, live status, held image checks, challenge,
   election, real sibling workflow, durable completion, stop and physical
   join. Preserve all drift, replay, rollback and loss controls. A driver
   alone lacks launcher metadata binding (`stage_metadata_darwin.odin:118–120`).

Require both stage comparisons, all API refusals, failed-copy recovery,
dry packaging, relocation and sibling replacement, profile round trip and
denial, install, compatible upgrade, rollback, stale refusal, recovery,
return and uninstall through sequence five with unchanged profile and no
decoy. Require the final two-generation tally, exporter postchecks and clean
owner exit. Keep `completion-rehearsal.*/receipt.jsonl`, `delivery-export.log`
and every referenced complete log and exit with the checked revision and
input identities. No credit for a marker alone, timeout, signal, truncated
log or failed teardown. Reuse only intact evidence for identical inputs.
Keep separate build-stage, managed, safety, package, formal, replay, review
and final integration gates open until independently evidenced.
