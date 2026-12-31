# Slice A browser launch gate

**Invariant.** A ready account launch has exactly one elected, published IPv4
loopback owner at the requested canonical port. Only public health and the
admitted numeric document can succeed. Protected dispatches and session
database creations remain zero. Observed authority loss suppresses queued
bytes and admission permanently, including after restoration. Busy alone
refuses the attempt. Drain precedes control close, exact-record withdrawal
and listener release.

**Gate invariant.** Accept a reviewed revision and requested mode set only
when every required obligation has exactly one validated result for its
current inputs, all referenced evidence is intact, and every negative
control failed in the intended way. Otherwise exit nonzero and leave the
affected claim open. This is a design against
`ac88665b029233884e07c1323ac1d9a5c7898db1`. It grants no verdict.

[Launch contract](browser-account-session.md#A-isolate-the-launch-and-origin),
[model and projections](browser-launch-model.md) and
[ceremony boundary](browser-ceremony-models.md#relation-to-the-installed-launch)
apply together. Keep three separate results.

1. **Formal A** covers the port theorem, finite launch invariant, simulations,
   witnesses and required violations.
2. **Current A correspondence** adds exact native tests, replay and compiled
   mutation controls. It checks the projected guard. A synthetic preflight
   operand says nothing about a real filesystem.
3. **Production A** additionally requires Darwin custody, actual host and CLI
   behavior, installed identity, existing applicable gates and independent
   acceptance on the reviewed revision. No partial result authorizes release.

## One mandatory entry

After independent review add only `tests/browser_account/{gate.py,test_gate.py,launch.json}`
and the following additive wiring in `mise.toml`. Append
`verify:browser-launch` once to `tasks.test.depends`, preserving every
existing dependency and command.

```toml
[tasks."verify:browser-launch"]
depends = ["noko:raven"]
shell = ".raven/raven builds run -- sh -e -c"
run = "python3 -B tests/browser_account/gate.py"
```

The existing dependency prepares Raven, Hako SQLite and HTTP TLS.
The macOS verify workflow runs test and test:release runs test with
`ODIN_CHECK_RELEASE=1`. Both therefore require the same gate. A standalone
release:cli archive build supplies no acceptance. Require the release record
for the exact distributed bytes before shipping. No recursive mise calls,
full verification, group test, bootstrap, installation, other web gate or
second pass inside this task. Preserve the existing final discovery pass.

Leave `raven.json` v1 unchanged for this adapter. Its time limit is 180.
`replays.odin/localweb/replay` belongs to web.qnt. The A executable reads
one JSON operand batch and emits observations. Registering it as an ITF
argv program would bypass the Python comparator and misroute mutant runs.
Do not add a skip, trace mapping, global flags, invented hook, verify/refute
model option or extra automatic simulation. Keep the existing group inventory
and checks. If discovery requires a new mapping, block integration for
separate review of a scoped compatible adapter and its runtime inputs.
No edits to formal tools, pin, production, existing tests or receipts.

The coordinator owns foreground execution and the two heavy slots across
checkouts. Use the existing slot protocol, never reserve a second slot in
a child. Keep binaries, traces and retained logs under private per-attempt
checkout .raven storage, separate from disposable fixtures. Resolve
`root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Create
`mktemp -d "$root/run.XXXXXXXX"`, set TMPDIR/TMP/TEMP there and clean only
that run after reaping children. Use short canonical ACL-free private paths
for Darwin sockets, separate HOME/XDG per fixture, no inherited grants,
credentials, external network, desktop or real user state. Keep the pinned
formal tool environment separate from fixture environments.

## Reviewed source and witness manifest

Freeze launch.json in review. Pin its raw SHA-256 in gate.py, with the gate
itself bound by the independently reviewed commit. Never regenerate expected
values in a run. Use explicit sorted path, length and SHA-256 rows, package,
entry, direct import and literal load edges, test selections, fixture IDs,
expected dispatches, action operands, ordered witness rows and mutation
anchors. Expand the following sets to literal entries before review.
Discovery checks equality and cannot supply missing expectations.

* Under odin, include `cmd/noko/main.odin`, `webcli/{webcli,account,paths}_darwin.odin`,
  `localweb/account.odin`, `webhost/{serve,files,control_server,account,account_custody,account_http}_darwin.odin`,
  `webauth/local/account_preflight_darwin.odin` and the actual authusers/local
  open, load and file dependencies. Follow process_main through the leading
  account branch, parse_account, account_main, serve, serve_account,
  account_start, account_elect_and_serve and account_serve_loop. Check
  account_admit_head, account_finish_frame, account_flush and control paths
  against the guard and pins. Keep authusers/local behind webauth/local,
  the replay importing only core and noko:localweb, and localweb free of
  new sibling imports. Check the closed call paths for zero lifecycle,
  account, ordinary resource, GraphQL and worker dispatch, including error
  paths. A 404 alone cannot establish zero calls.
* Include the five test files below, `webauth/local/service_darwin_test.odin`
  for TEST_ROOT, both formal targets and their closures. Under
  tests/browser_account include launch.py, replay.py and
  `replay/{main.odin,actions.odin,actions_test.odin,test_replay.py}`.
  Bind test_gate.py, tests/local_web/{cli,browser_wire,browser_asset,browser_replay,wire,owner,harness_controls,selection}.py,
  tests/{owned_server,workflow_process,transcripts,device_approve/journey,web_editor/judgments}.py
  and all resolved local imports. Reject shadowing. Bind the actual driver,
  task definitions, check_modes.py, toolchain, target, compiler options,
  collection roots, pinned dependencies, prepared archives and linked inputs
  in the execution record. Avoid digest cycles by recording gate.py and
  launch.json there separately.
* For each build compare the complete selected source/import/load closure
  with the reviewed inventory, including platform files, test-only inputs
  for test builds, and literal `#load("browser.html", string)` in
  webcli/webcli_darwin.odin. Capture compiler dependencies with the required
  build where available. Include loaded bytes even if absent from compiler
  output. Refuse unresolved dependencies, unreviewed additions, missing
  files, changed targets or changes during execution. Keep the reviewed
  A subset and full build identity separate so unrelated CLI changes
  invalidate the binary without rewriting the formal key.
* Pin odin/webcli/{browser.src.html,browser.html,browser_asset_darwin.odin}
  and scripts/browser/{pack.cjs,package.json,package-lock.json}. Preserve
  recipe v1, CSP and reducer hashes. The numeric document is 14,840 bytes,
  SHA-256 `d04e3c5e4fba59ba41cfc94a913c278bfd0c0b21f8057cf8c1f6da4f8a7dc047`,
  with the existing 15,360-byte cap. No authoring pass or B asset.

Baseline SHA-256 anchors for review follow.

```text
e99148299d92c21d65b457043ea2b6c416a53107b4d8c37521eb435dcd89ad70  odin/localweb/account.qnt
858b17389382a5809bec11593f956f9db2cb86dd346ab4bd4737d8209b01e205  odin/localweb/proofs/AccountPort.lean
b5898b66a86056a96dcbe52896dcfb37b605c739392a56ba4dec5d899a14d4bd  odin/localweb/account.odin
368e81e17ed19b989833dd61dd21a894b4d107dac0cca43937d911bc2e95d4fe  tests/browser_account/launch.py
6f789673bd34546a2d7fae0d71af75559f695799abc874640aa1d482df3be1d4  tests/browser_account/replay.py
```

## Exact native selections

Use `scripts/check_modes.py` select on none and speed. Unset or empty
selects only -o:none, 1 selects -o:none and -o:speed, anything else fails.
Run the following 24 tests per selected mode. Each line group gives the
source and package qualifier. Prefix every procedure with that qualifier
and a dot for runtime selection.

```text
odin/localweb/account_test.odin  localweb
  account_port_matches_lean_byte_vectors
  account_launch_refusals_preserve_ownership
  account_routes_and_frames_are_closed
  account_lock_stages_and_loss_are_absorbing
  account_readiness_and_cleanup_recheck_exact_record
  account_startup_and_request_cuts_check_fresh_authority
odin/webauth/local/account_preflight_darwin_test.odin  weblocal
  account_preflight_is_read_only_with_missing_files_and_a_held_lock
  account_preflight_refuses_path_and_origin_aliases
  account_preflight_observed_root_replacement_cannot_recover
  account_preflight_refuses_root_swap_during_authlocal_load
  account_preflight_checks_each_named_private_file_and_root_acl
  account_preflight_validates_rotated_images_and_rejects_incompatible_stores
  account_preflight_rejects_fixed_file_replacement_with_equal_bytes
odin/webhost/account_darwin_test.odin  webhost
  account_public_serve_refuses_inconsistent_and_hidden_mounts
  account_public_serve_limits_http_and_control_to_public_slice
  account_public_serve_drops_continuation_on_equal_bytes_replacement
  account_public_serve_preserves_stale_publication_and_releases_listener
odin/webcli/account_darwin_test.odin  webcli
  account_cli_parser_preserves_launch_arguments
  account_cli_entry_accepts_standalone_help
  account_cli_entry_refuses_invalid_and_mixed_modes
tests/browser_account/replay/actions_test.odin  main
  account_replay_disabled_lock_cuts_preserve_guard
  account_replay_restored_pin_cannot_resume_a_partial_send
  account_replay_refuses_unknown_operands_without_applying_them
  account_replay_head_errors_remain_distinct_on_both_host_spellings
```

Build once per package and mode with tests/workflow_process.py test_build
and test_run, -vet, -define:ODIN_TEST_THREADS=1 and
-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true. Use -collection:noko=odin
for replay. Use package-specific -define flags only. Set
WEB_ACCOUNT_PREFLIGHT_TESTS=true and WEB_AUTH_TEST_ROOT to canonical
scratch for weblocal, WEB_ACCOUNT_HOST_TESTS=true and
WEB_ACCOUNT_HOST_TEST_ROOT to separate canonical scratch for webhost,
WEB_ACCOUNT_CLI_TESTS=true for webcli. Preserve the allocator swap and
ODIN_TEST test_reply_send hook for the replacement after a prefix. Run
serially with signal restoration. No hooks or test defines in installed
builds. Require the exact -tests: selections and single successful reports
of 6, 7, 4, 3 and 4 respectively, zero exit and no memory errors or skips.
Keep original counted suites intact.

Once per gate use `python3 -B -m unittest discover -v -s tests/browser_account/replay -p test_replay.py`.
Require exactly AccountReplayControls with these six test_ suffixes,
each once and OK, with no skipped or unexpected results.

```text
duplicate_json_key_and_bad_state_inventory_are_refused
missing_and_mutated_trace_are_refused_before_native_execution
stale_model_digest_is_refused
omitted_duplicate_and_changed_native_rows_are_refused
mutant_must_first_diverge_at_the_intended_cut
itf_successor_must_keep_every_observation
```

## Coordinator formal protocol

Run once across modes from the checkout root. M is
`odin/localweb/account.qnt`, module account, init and step. D is a new
private trace root with empty nominal, sim and mutant subdirectories.
Each line is a separate foreground argv with a complete log. Expand the
last line once per table row. Use formal.py's own ready prerequisite
(`raven veil install --check`, exit zero and ready) for searches, with
no additional install or repeated manual preflight.

```sh
python3 -B scripts/migration/formal.py .raven/raven lean prove odin/localweb/proofs/AccountPort.lean
python3 -B scripts/migration/formal.py raven quint check "$M"
python3 -B scripts/migration/formal.py quint run "$M" --backend rust --invariant safe --max-samples 1000 --n-traces 1000 --max-steps 40 --seed 12345 --out-itf "$D/sim/{seq}.itf.json"
python3 -B scripts/migration/formal.py quint test "$M" --backend rust --match '^[A-Za-z][A-Za-z0-9]*_run$' --seed 12345 --out-itf "$D/nominal/{test}.itf.json"
python3 -B scripts/migration/formal.py quint test "$M" --backend rust --match '^[A-Za-z][A-Za-z0-9]*_disabled$' --seed 12345
python3 -B scripts/migration/formal.py quint test "$M" --backend rust --match '^[A-Za-z][A-Za-z0-9]*_counterexample_run$' --seed 12345 --out-itf "$D/mutant/{test}.itf.json"
python3 -B scripts/migration/formal.py --seconds 180 raven quint verify "$M" --invariant safe
python3 -B scripts/migration/formal.py --seconds 180 raven quint refute "$M" "$property" --step "$step" --seed 42 --sim-samples 20000 --sim-steps 20
```

The single exporting simulation includes the original safety check. Raw
Rust quint run/test use managed --out-itf as a separate argument. Raven
quint test/simulate invoke another runner via simulation_replay and cannot
supply this ledger. No --after-replay, RAVEN_TRACE_DIR, glob dispatch or
second unexported run. Require successful type check, full named pass
inventories, 1,000 successful samples, exhaustive Veil holds safe with
reached states and ten Rust-first violated verdicts naming the exact
property, all with final exit 0. No bounded substitute. Preserve the
AccountPort axiom audit and guards, checked_step_some_iff, checked_step_safe,
parse_port_some_iff, parse_render_port and parse_port_none_iff. The theorem
covers checked accumulation and canonical decimal round trip for 1…65535
excluding 80. Require the native vectors and every allowed port separately.

The 37 nominal stems take suffix _run. The five disabled stems take
_disabled. Require exact equality to declarations and actual executions.

```text
publicLaunch ordinaryHandoff clientHandoff quotaHandoff nonleadingHandoff
help bracketRefused mixedModesRefused beforeSnapshotRefused environmentRefused
numericOriginRefused mixedMountRefused absentRootRefused aclRefused
containmentRefused pinRefused homeRecheckRefused bindConflict wrongPort
controlConflict staleSocket staleRecord beforeReadinessReplacement
framingRefused localhostRefused protectedNumericRefused protectedLocalhostRefused
busyAttempt unobservedRestore routeLockBusy frameLockBusy sendLockBusy
observedRestore lossBeforeFirstSend lossBeforeContinuation cleanupPinRefused
exactCleanupLeavesReplacement

routeLockWhileQueued frameLockWhileIdle frameLockWhileQueued
sendLockWhileIdle sendLockWhileFraming
```

Each X below supplies step XStep and directed X_counterexample_run. The
cut is the first difference against the clean native consumer, numbering
init as zero. Host is none except localhost on both routes. The first
three differences precede the invariant violation.

| X | property | row, op, arg | field, model → native |
| --- | --- | --- | --- |
| numericOrigin | canonicalOrigin | 1 parse numeric_origin | result parsed → exit_2 |
| wrongPort | exactBind | 4 bind wrong_port | result bound → exit_1 |
| mixedGrant | isolatedMount | 2 mount grant | result mounted_mixed → exit_2 |
| prematureReady | publishedBeforeReady | 6 announce sent | return ready_numeric → disabled |
| overwriteRecord | noOverwrite | 7 publish commit | record ours → foreign |
| stalePublication | currentAtReadiness | 8 announce sent | result ready_numeric → exit_1 |
| localhostDocument | numericDocumentOnly | 8 route root_absent_origin | result selected_localhost_document → route_refused |
| protectedFallback | publicOnly | 8 route account_environment | effect protected_dispatch → none |
| restoreLost | lossAbsorbing | 10 restore record | phase live → drain |
| staleSend | currentAtSend | 12 send complete | effect numeric_document_bytes → none |

## Evidence and replay dispatch

The gate drives the individual formal.py invocations under coordinator
ownership. Capture the complete merged transcript of each invocation in
a fresh exclusive log, wait for terminal exit, close and hash it, including
failed runs. The wrapper re-emits validated transcripts on reuse and does
not promise a result path on stdout or a fresh cache index in CI. Use its
actual fingerprint and selection functions to record and compare inputs
before and after, preserving argv order and normalizing only the managed
output directory to {traces}. Bind the invocation log and exported products
directly. Never guess the latest attempt by timestamp or trust a supplied
pass string. For retained origin references require the complete immutable
manifest, matching streams, lengths, hashes, products, process and final
status and completed cleanup. Preserve wrapper history and original evidence.

* Use formal_evidence.key on the exact formal.py fingerprint record. Retain
  model bytes, recursive from imports (currently none), **all** .qnt files
  under odin/localweb (account, bootstrap, browser, web and web_step),
  and independently the Lean source_inputs trees including AccountPort,
  Admission, Bootstrap, Graphql, WebInduction, applicable Lean search roots,
  compiled modules and toolchain files. Adding a neighboring B model can
  invalidate A even without an import. Preserve the original A evidence,
  re-key affected commands and never narrow the closure to force a hit.
  Record selected Raven revision (baseline gitlink
  `9fb5bc05a5e8e5299daec843e15e59b1f72c0258`), executable and driver
  hashes, actual tool versions, distributions, engine, settings, relevant
  environment, cwd, streams, limits, options, seeds, verdicts and counts.
  Reject missing tools, unapproved overrides and pin drift.
* Let formal.py perform normal intact reuse and restoration into empty
  directories. CI/GITHUB_ACTIONS true or 1, RAVEN_VERIFY_FRESH=1 and
  release require fresh checks. Never override freshness, pass --reuse-only
  in CI or add an outer solver cache. Keep search_identity and the shared
  history independent of pass keys. Exit 3, 124, no verdict, interrupted
  or broken evidence cannot pass. Never repeat an identical timeout even
  after re-keying. Leave the earlier web.safe timeout open. Only the
  coordinator may handle one isolated system-kill retry, respecting any
  retry already consumed by formal.py. No automatic fallback. A separately
  authorized Java attempt requires a native no-verdict record for that one
  model, reason and immediate teardown. It cannot replace required Veil
  exhaustion or erase failed evidence.
* Write a frozen replay.py-compatible LEDGER with module account, model
  odin/localweb/account.qnt, modelSha256, expected.{nominal,disabled,mutant}
  full names, steps.{check,nominal,disabled,mutant,sim} including status
  passed, integer exit 0 and complete log path, and traces mapping exactly
  1,047 relative names to lowercase SHA-256. Require nominal and mutant
  filenames NAME.itf.json and sim/0.itf.json through sim/999.itf.json
  without padding. No disabled export. Bind each file to the producing
  command and its product digest at export. Compare directed names to
  reviewed ordered operand and observation digests, excluding volatile
  metadata only from that semantic comparison. Enforce the raw file hash
  independently. Reject extra files, links, duplicate keys or names,
  traversal, aliases, malformed types, missing rows, truncation and any
  digest mismatch before invoking a consumer.
* Keep a separate enclosing record with reviewed commit, manifest hash,
  all formal step records including proof, verification and each refutation,
  ledger hash, traces, native builds, controls, replays and installed
  receipts. For structured digests use SHA-256 of sorted compact JSON as in
  formal_evidence.key. Hash files as raw bytes. Each child reference binds
  path, byte length and hash. Validate recursively from trusted run output,
  rehash before and after consumption and before atomic publication.
  Record final exits and complete persistent log paths for every child.
  A missing link, failed close, partial transcription, changed input or
  extra/missing obligation blocks closure. Keep failures and their logs.
  Never include credentials, raw headers, invitations or bearer values.
  No self-certified ledger, mutable latest pointer or cross-mode borrowing.

Build one clean runner per selected mode from tests/browser_account/replay
with -collection:noko=odin and -vet. Key correspondence separately on
ledger and corpus digests, actual consumer closure, replay.py, compiler,
flags, mode and executable hash. Invoke exactly once for each SUITE in
nominal, sim, mutant with WORK private under .raven.

```sh
python3 -B tests/browser_account/replay.py "$WORK" "$RUNNER" "$LEDGER" "$D" "$SUITE"
```

Keep 256 KiB per trace, at least two states directed and 1…41 simulated,
contiguous indices and exact schemas. Only op, arg and host reach the
runner. Require init/none/none then actions.apply through localweb.
Map compete/withdraw/replace/restore to account_record_observed and
poll/control/route_lock/frame_lock/send_lock to account_observe. Route
through account_route with real admit and select_document. Keep all
remaining parse, mount, preflight, bind, elect, publish, announce, pins,
frame, send, stop, drain, close_control, unpublish, release and terminal
dispatches. Compare phase, origin, mixed, listener, control, record, pins,
lost, failed, slot, result, effect, wasLost, priorRecord, return and port
from init onward. Preserve only the existing foreign_record normalization.
Require the printed model, ledger and consumer hashes, native exit 0,
exact terminal trace and independently summed row counts and driver exit 0.
Nominal and sim permit no divergence. Mutant requires exactly the ten
specified first cuts. Never treat an arbitrary mismatch as a kill.
Disabled .fail() checks remain formal-only with a separate native mirror
in account_replay_disabled_lock_cuts_preserve_guard. Require disabled return
and byte-for-field unchanged guard at all five busy observations.

**Compiled mutations are separate.** Freeze one unique before/after edit
in a private copy of localweb/account.odin for each X in table order.
Target numeric alias acceptance, omitted bind equality, ignored grant,
announce from publish, overwritten foreign record, ignored replacement
at announce, localhost document, account route fallthrough, restored live
phase and unchecked continuation respectively. Use the same runner with
only the collection redirected to the isolated copy. Use each directed
operand prefix through its listed cut and compare to the clean native
observations, never feeding expected state into the runner. Freeze the
clean and edited first field values independently in launch.json. For
example wrongPort must change result exit_1 to bound at row 4. For the
two route edits select the existing numeric document and health branches
respectively and require the corresponding selected result instead of
route_refused. Native A has no protected_dispatch enum. Preserve the
model's stronger negative assertion separately. Require a successful
build, normal exit, exact prefix and intended first change for every
edit. Reject missing anchors, survival, crashes and unrelated errors.
Retain failing ITFs and seeds for minimization and regression replay.

## Installed authority and closure

Use one fresh uninstrumented `odin build odin/cmd/noko` per selected
mode with the matching -o flag, -vet and private -out under .raven, then
install by exclusive byte copy to private bin/noko. Bind the complete
build receipt, mode, executable identity and hash to the installed copy.
Use a separately authenticated coordinator installation instead when
testing an actual release artifact, binding source revision, build recipe,
version, archive and extracted executable digest. A path, executable bit,
mtime or check_modes.noko() alone conveys no provenance. build:noko-check
selects only speed in release and cannot provide both requested modes.
Never use a stale shared binary, PATH lookup or arbitrary environment
override. Reject linked, substituted, nonregular, empty or nonexecutable
files and mode or digest drift. If packaging changes bytes require the
actual installed check for those bytes before release. Retain the A-only
fixture and its exact source, mode and executable hashes for later slices.

```sh
python3 -B tests/browser_account/launch.py "$PRIVATE" "$INSTALLED_NOKO" odin/webcli/browser.html
```

Require Darwin, the exact printed relocated CLI and packed document
digests, then one ok Slice A line each in order for usage, unsafe_roots,
public_routes, occupied, loss and ordinary, both terminal loss observations
and final exit zero. Retain the original 10-second fixture limits, all
IMPLICIT, READS and POSTS cases, early refusal before body, both Host
spellings, numeric navigation bytes and CSP, unconfigured control, unsafe
ACL and path cases, usage 2 and startup 1, conflicts with usable incumbent,
stale state preservation, equal-byte replacement and restoration, foreign
replacement, signal shutdown, socket cleanup, port reuse, unchanged auth
snapshots and ordinary bootstrap. Restoration can follow process exit.
Use the native continuation hook and guard witnesses for live suppression.
Keep evidence of zero protected dispatch distinct from HTTP observations.

## Implementation order and decision

1. Review the exact manifest, dependency closure, commands and proposed
   mutations independently. Add gate.py and test_gate.py with synthetic
   controls named test_source_closure, test_witness_inventory,
   test_stale_evidence, test_broken_log, test_replay_dispatch,
   test_wrong_mutation, test_installed_identity and test_mode_matrix.
   Require all eight in the gate. Exercise deletion, addition, duplication,
   reordering, relabeling, symlink substitution, corrupted bytes, false
   success, missing terminal status and missing release mode without
   invoking a solver or recursively launching the task.
2. Have the coordinator establish formal A, then the selected native tests,
   replay, mutations and installed evidence. Iterate only the affected
   checks. Use odin check for type/vet work and build only for execution
   or required compiler output. Review complete logs before any rerun.
3. After independent review add the task and dependency together. Confirm
   mandatory reachability in both modes and refusal on a missing obligation.
   Leave safety, package/importer, check-mode, ledger, packaging, ordinary
   browser asset/replay/induction, web bootstrap, auth/device, serviceclient,
   read, action, GraphQL and completion gates with their existing owners.
   Preserve cursor-serve 173–187 and cursor-entry 703–711, the separate
   client branch 715–718, following account refusal and main witnesses.
   Any discrepancy digest relocation needs independent reconciliation.
   Never regenerate historical findings. Full test belongs once at final
   integration, with release checks on release inputs.

All implementation, execution and acceptance remain open here. B requires
its own ceremony, storage, worker, publication, asset and browser gates.
Retain the original A fixture and also check the current public-only mount
with the ceremony document absent. Never loosen A for a B-enabled CLI.
C still owes the complete installed authenticated reader journey. D–F
remain separately gated for disclosure, effects and event history.
