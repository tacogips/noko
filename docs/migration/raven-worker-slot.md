# Keep the Raven IR worker across verifier installs

## Failure at fab5451dbc1ea47a8ef38c3b91e0d7ffae70ef9e

The defect is in Noko's installer. The shared build correctly reports a failed
`noko:raven-bootstrap` (mise.toml:142–152). A successful test body can create
the very file that prevents the next shared build from starting.

I reproduced this offline with the unmodified setup script and pinned source
in disposable NativeBootstrap runner fixtures. Each ran
`mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:worker-probe`
with a temporary task, private HOME and output root. The logs below are complete
copies including runner status, report, build and task output, relative to this
slice checkout. Scratch fixtures have been removed.

| Probe | Runner exit | Log |
|---|---|---|
| Initial fixture omitted the import at examples/gate_controller required by ir/ir_test.odin:19. Compilation failed before reproduction. | 1 | `.raven/design-worker._7sv6vg5/probe.log` |
| Verifier, bin/raven-ir build-worker, check examples/gate_controller, verifier | 1 | `.raven/design-worker.bb9jv0_w/probe.log` |
| Verifier, actual extract-quint and extract-lean commands from mise.toml:59,61, check examples/gate_controller, verifier | 1 | `.raven/design-worker.ynvo_0lp/probe.log` |

In both corrected fixtures the shared build exited 0. The initial verifier
installed `raven-ir -> raven`. One real ir/cmd compilation produced a regular
2,702,048-byte executable and a 72-byte stamp. The check reported 11 procedures
and 3 obligations. Both generated files in the extraction probe carried the
source digest. The final setup exited 1 with
`Raven setup: foreign Raven output entry: raven-ir`. These are focused failures,
not full test or acceptance runs. The private worker-only Odin shim translated
the pin's hardcoded `-o:minimal` (cli/ir.odin:33,185) to check_modes.tool()
(`-o:none`) and exec'd real Odin. Raven still computes its own source fingerprint
with its declared flags. Keep these artifacts isolated from normal caches.

## Ownership and cause

* scripts/raven-setup.py:23,181–197 uses one alias tuple for both directories.
  Lines 335–343 therefore reject the regular worker before checking reuse.
  Lines 209–228 and 360–361 also validate and publish the entire alias set.
  Simply tolerating a file in the first check would still leave the wrong
  clean install, completeness test and publication plan.
* In vendor/raven at e76cd54ea06e16ae5833a13e4af3f0ca466cb51a,
  cli/main.odin:67–72 dispatches the bin alias. cli/ir.odin:30–33,118–202,
  242–251,272–298 owns the separate executable and stamp. It checks freshness,
  renames the built file over the old directory entry, then renames the stamp.
  With an exact legacy link and no stamp it builds normally. The probe confirms
  that this leaves the verifier executable intact. No dependency or pin change.
* tests/native_raven/bootstrap.py:145–178 exercises reuse and override without
  running IR between installs. Alias help at lines 118–121 returns before
  worker creation (cli/ir.odin:236–242). Keep every existing assertion.

**Invariant.** The only writable names in bin are raven, raven-ir, raven-lean,
raven-quint and the receipt. In the active Raven home they are raven,
raven-lean and raven-quint. Each managed alias must be a literal relative
link to raven. Only the IR CLI publishes raven-ir or raven-ir.stamp there.
Consequently any number of verifier installs, including a binary refresh,
preserves the worker pair's existence, identities, modes and contents.
A valid pair cannot force a verifier rebuild. An invalid entry cannot authorize
publication or execution.

## Change in scripts/raven-setup.py

1. Keep the full bin tuple. Define a verifier tuple of raven-lean and
   raven-quint. Pass the selected layout explicitly through output_entries,
   check_entries and publish, deriving required names, reuse comparisons and
   replacement order from it. Keep bin receipt last, the exact bin checks at
   231–271, both locks, placement, source and copy digest checks, and directory
   identity checks. Keep self-link inside the private stage for both pinned
   and override verifiers. Validate its full three-link output there as today,
   then publish only the destination tuple. The extra staged link disappears
   with the stage. Never self-link directly in the active home.
2. Validate the reserved names separately under the home descriptor before
   reuse or staging. Include their snapshot in revalidation before publication
   and on the reuse return, outside the required verifier set. Use no-follow
   stat, treating only ENOENT as absence. Accept both absent, or the exact
   single-link legacy symlink with raw target `raven` and no stamp. Leave it
   untouched even during refresh. Never create it. Let the CLI perform its
   first rename. Reject any other link, including equivalent paths.
3. For a populated pair require physical, singly linked regular files, a
   nonempty owner-executable worker and a matching stamp. Reject lone entries,
   devices, directories, FIFOs, hard links and unsafe or inconsistent pairs
   without repair. Open relative to the descriptor with O_NOFOLLOW and
   O_NONBLOCK, verify fstat against the snapshot and close on all paths.
   Bound the stamp read (e.g. 128 bytes plus overflow detection). Require
   the pin's canonical three newline-terminated ASCII fields in order,
   src and odin each 16 lowercase hex digits, bin equal to decimal byte
   count, a colon and 16 lowercase hex digits. Stream the worker using
   64-bit FNV-1a over raw bytes as in cli/util.odin:304–318 and
   cli/ir.odin:120–136. This detects mismatched pairs, provides no trust
   guarantee and never licenses executing a candidate in setup. Leave source
   and compiler freshness to Raven. Reject observed changes in identity,
   type, link count, size or modification metadata during inspection or
   revalidation. A concurrent two-rename window may fail closed and be
   retried once the CLI finishes. Never remove either entry on error.
4. Preserve the existing digest fast path for a complete verifier and the
   explicit development build path. A changed setup recipe invalidates the
   bin receipt once (lines 175–178). A new receipt alone does not justify
   replacing an equal verifier. Preserve valid alias inodes on publication.

## Regression coverage in tests/native_raven/bootstrap.py

Use independent private fixtures with local Git only, the real project
examples/gate_controller directory at its original relative path, and the
existing compile recorder extended for these cases only. Record actual
targets and effective flags. For only the fixture's ir/cmd build translate
the pinned mode as in the probe via scripts/check_modes.py. Keep the shim
stable across calls, pass through version and check, and never suppress Odin
checking. Keep existing compile counts and failure injections intact.

* **Clean checkout.** Prepare and install twice. Assert all three bin aliases
  and receipt, both home aliases, executable digest, no home IR entry or
  stamp, one CLI build and unchanged second manifest. Today the first
  install creates the unwanted link. Run bin/raven-ir build-worker, snapshot
  both files and run it again. Expect exactly one worker compile. Install
  twice more and require unchanged snapshots and no additional builds.
* **Existing checkout.** Seed the exact old link in a prepared home with
  a verifier. Verify reuse and refresh preserve the link inode. Run the
  real test-body extraction commands from the checkout, with outputs under
  .raven. Check both language headers and source SHA-256, one worker build,
  replacement of the link by a distinct regular executable and a matching
  stamp. Follow immediately with verifier installation and reuse. Today
  this fails at line 195. Also cover a worker built before first verifier
  publication. Run `bin/raven-ir check examples/gate_controller` and
  `.raven/raven ir check examples/gate_controller` after publication and
  compare successful package summaries with the expected obligations.
  Exercise both retained home aliases via help.
* **Actual refresh.** With the pair in place, invalidate the fixture bin
  executable as in lines 158–168 and require exactly one successful CLI
  rebuild, a fresh receipt and no execution of the sentinel. Ensure a real
  digest mismatch at the home destination too (use a distinct fixture
  verifier executable if the compiler reproduces identical bytes).
  Require replacement with the receipt digest, then zero builds or changes
  on repeat. Exercise the explicit override once and restore pinned mode.
  Require one additional development compilation, unchanged bin manifest,
  unchanged worker and stamp throughout, and repeat the IR round trip.
* **Refusals.** On both reuse and forced publication paths independently
  substitute wrong, dangling, absolute, external and ./raven links, foreign
  regular files including executables, hard links, directories and FIFOs
  for reserved entries. Include missing, malformed, oversized and mismatched
  stamps. Test wrong home and paired output targets, both managed verifier
  aliases, a linked verifier, and a regular worker or wrong link at
  bin/raven-ir. Assert nonzero status for the intended reason, unchanged
  no-follow manifests of bin, physical home and external sentinels, no
  execution or unexpected compilation. Restore only fixture-owned entries.
  Keep existing placement, concurrency, receipt and dependency controls.

No change needed in tests/build_paths.py, mise tasks, runner, proofs or
mutation controls. Only this design, the installer and bootstrap tests change.

## Verification

For implementation feedback use the focused bootstrap gate only as needed.
Run once on the sealed commit with inherited recovery roots, private scratch
and HOME, ODIN_CHECK_RELEASE unset and no live services.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 \
  --report .raven/worker-slot-checks.json \
  verify:native-raven-bootstrap verify:native-raven-paths \
  verify:native-raven-dependency verify:check-modes verify:packages \
  noko:raven-bootstrap
```

Retain the finished report, exit statuses and complete build and task logs.
Require every dependency and task to pass. The coordinator owns the full
`--all` integration run. Keep the real test body and subsequent verifier
reuse check explicit, since a dependency list alone does not run that body.
No exploratory full suite or duplicate precommit run.
