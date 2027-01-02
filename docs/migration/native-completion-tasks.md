# Native completion tasks

A successful ordinary `test` must contain exactly one complete result for each
of desktop, productivity, social and offline services against the same prepared
ordinary pair. Release also requires one approved delivery run. Missing evidence
leaves the corresponding gate open.

## Task graph

* Add four literal dependencies of `test` in mise.toml,
  `verify:completion-desktop`, `verify:completion-productivity`,
  `verify:completion-social` and `verify:completion-services`. Each depends on
  `build:noko-check` (including builds:prepare, Hako SQLite and HTTP TLS).
  Use a fixed scope argument to a small launcher under tests/native_completion.
  Each task works alone and with dependencies already prepared. No recursive
  test, aggregate alias, freshness skip or second registration in check.sh.
* Keep `verify:completion-journeys` and its check.sh unchanged, including
  Settings and Gmail workflow. Keep native-journeys, app-shell, operation-check,
  quota-operator, service, connector and parity gates with their original
  owners. Do not invoke those tasks again from these scripts. Preserve both
  suites' shared service discovery and consumer assertions.
* Source scripts/check-modes.sh. Pass exactly `"$PWD/$check_noko"` and
  `"${cli%/*}/noko-storage"` to each corresponding scope.sh from checkout
  root. Require the expected regular, distinct executable siblings in the
  prepared directory. Reject aliases, replacements and missing workers.
  Record and recheck both identities and hashes. Never rebuild or overwrite
  the pair in a scope. Default uses .raven/check and none. Only
  `ODIN_CHECK_RELEASE=1` selects .raven/bin and adds speed to none.
  Reject other nonempty values. Use check_modes for unit matrices and
  check_tool for single tools, including Python equivalents. Preserve debug,
  vet, package restrictions, bounds checks, single test thread, state logging
  and fatal bad memory. Keep fixture defines out of ordinary binaries.
* Within one scope invocation compile once per identical source tree, target,
  compiler, mode, defines and flags. Use one producer
  and immutable outputs with separate case directories and runtime `-tests:`
  selections. Retain productivity's RUNHOST_DRIVER reuse and social build_once.
  Distinguish staged sources, fault builds and TLS variants. A failed producer
  fails every consumer. Never infer compatibility from a filename.

### Artifact lifetime

The four literal tasks remain independent. One foreground launcher owns all
cases and modes of its invocation, including both phases of release services.
Only prepared inputs cross tasks, read-only. In tests/native_completion,
productivity.sh:132 and social/services.sh:1 each need tests/serviceworkflow/consumer.
desktop.sh:112, social/shared.sh:1 and services.sh:90 each select main tests.
Each owner builds its own copy even under the same test parent.
scripts/noko_artifact.py covers production speed only. Leave that gate alone.
No cross-task writable build cache, session discovery, global lock or shared
failure receipt.

Plan builds centrally within that owner before dispatch. Key by package and
source origin plus transitive input contents (including staged and prepared
inputs), compiler and toolchain identity, platform/target, build kind, mode,
ordered flags and defines, and build-affecting environment. Exclude only the
assigned output destination and runtime selections. Serialize producers,
publish a private regular executable only after successful exit and identity
and digest capture. Recheck inputs and output before reuse and at completion.
Any drift, partial output or failure invalidates that key for the entire
invocation and fails the owner. Never retry from an old file. Keep per-case
logs, selections and verdicts separate even on reuse. A later invocation
always starts empty.

## Ordinary coverage

Keep desktop.sh's six unit selections and offscreen owner, independent serve,
catalog, jobs and refusals, instances, markdown, topics and operations.
Keep productivity.sh's 3a96b600 discovery, contracts, office, Docs, Sheets,
Drive, Calendar, staged consumer and all Gmail journeys. Keep every social.sh
family, 105cbf63 and shared frozen responses, inventory, auth, claims probe,
saved workflows, service and excluded-route controls per [socialnative](socialnative.md)
and [xcompletion](xcompletion.md). Retain social/x.sh x-probe and Instagram
peer separately from these additions under odin/connectors.

1. In social/shared.sh raise claims-units from 7 to 11. Append precisely
   these soc_effects names from processing_darwin_test.odin to the seven.
   * `x_processing_status_folds_only_verified_receipt_parented_resolution`
   * `x_processing_reopen_rejects_wrong_resolution_and_keeps_terminal_semantics`
   * `x_processing_recovery_charges_status_budget_before_dial`
   * `x_processing_preserves_v1_claim_parented_stop_on_resolution`
2. Register a separate X case per check mode. Build soceffects test mode with
   `-define:NOKO_X_PROCESSING_TLS_TEST=true`. Give
   soceffects/processing_tls_fixture.py the foreground command
   `PY -B tests/native_tests.py BINARY 1 soc_effects.x_processing_tls_sends_suffix_only_after_live_resolution`
   with PY captured at entry.
   Preserve peer-injected CA and port and exact ordered request checks.
3. Require the repaired fixture and its unit below. Build x/reader_probe as
   its own driver with check_tool. Run x/reader_probe/probe.py
   `--driver ABSOLUTE_DRIVER` with private cwd containing .raven and absolute
   script path. Require timeline, malformed replies, reconnect, cancellation
   and refused saved restart with zero extra requests.
4. Run instagram/tests/offline.py from checkout root with private run root,
   absolute Odin and explicit common flags per mode. Keep NOKO_INSTAGRAM_TLS_TEST,
   all six OFFLINE_TESTS, exact call multiset, range audit and secret scans.
   Add state logging and exact six-name successful summary verification to
   captured output before accepting. Never accept only a zero compiler exit.

Split services.sh at the delivery builds. Make its ordinary phase explicit
through a fixed internal entry, preserving the existing two-argument full
interface as requiring delivery. Move delivery-only requirements out of
ordinary work. Run every odin-tests.txt row, quota consumer, 79-response
8d5ef35f discovery, CLI, serve, typed.py shipped refusal and exact exchange
matrix. Require every named ExportTests method in services/test_export.py
(24 at e70e903f), zero skips. Keep the byte grammar, exact sandboxed
argv[0], crossed roots,
changed bytes, snapshot mismatch, observation, failed/noisy probes and
wrong-slice controls. These fixtures cannot certify a real export.

In services/odin-tests.txt:7 keep both deliverylocal metadata tests
(`provenance_observation_refuses_inconsistent_or_extra_metadata` and
`install_record_metadata_is_canonical_and_legacy_implies_absence`).
Append all five from odin/desktopdelivery/local/build_darwin_test.odin,
including the echo matcher and last two role tests added by d2c621c6.
Require exactly seven distinct Successful names prefixed `deliverylocal.`
per mode on Darwin arm64 through services.sh's native_tests.py loop.

* Darwin matchers (lines 11–68)
  * `pinned_compiler_version_matches_exact_bytes`
  * `compiler_version_echo_requires_exact_absolute_executable_bytes`
* arm64 staged probes (lines 170–end)
  * `build_gates_roles_on_captured_compiler_version`
  * `build_accepts_quoted_compiler_echo_from_a_spaced_path`
  * `build_refuses_spoofed_or_malformed_compiler_echoes_before_roles`

Keep check_compiler_probe's assertions. A valid echo reaches the fixture
role, whose deliberate exit 19 gives IO. Invalid output gives Unsupported
before any role. Both consume the grant, probe, leave an empty pin and
workspace, publication Unchanged and cleanup None.

### X reader prerequisite and evidence

The first failure in `.riela/incoming/socx-reader-diag1.log` is
`install fixture policy`. The old setup exited 1 on any failed login,
so that line alone identifies neither status nor cause. In the parent of
bfa31ad9, main.odin ordered rights by ID. socialauth/policy.odin
`policy_valid` requires strictly increasing names, distinct IDs and strictly
ordered targets. Encoding an invalid policy returns .Invalid. bfa31ad9
fixed search_posts preceding following_timeline and adopted the account
hooks but still placed sample before filtered. Require **both** bfa31ad9
and 2ce7dfb6 already in this base. Preserve this exact name/ID sequence
in x/reader_probe/main.odin setup.

    account_me 1, following_timeline 4, posts 2, search_posts 3,
    stream.filtered 17, stream.sample 16

Keep sa.POLICY_VERSION, .X_Reader/.X/.Bearer, xr, local owner, issuer
https://api.x.com, subject 9, client reader-probe, synthetic-reader,
now 1000, expiry 2000 and exact `tweet.read users.read` verification.
Use x.account_catalog and x.account_scopes_allow for setup and reads
(socialauth/account.odin scopes_admitted checks each right against
x/account_policy.odin). Keep the sole empty root and the three literal
targets in setup, empty then the existing ordered SHA-256 selectors for
posts [42,43] and search "a b". No wildcard, dynamic grant or production
policy change.

* The historical fixture offered 1 GiB, 5005 requests and 86400 seconds.
  Retain the production parser bounds of 1–1000 events and 1–86400 seconds
  (defaults 100 and 30), and 1–600000 ms read timeout, default 30000,
  SDK capped at 30000 (reader_cli_darwin.odin and execute_darwin.odin).
  The repaired fixture grants 1073741824 response bytes, 15 requests and
  30 seconds. Finite reads round milliseconds up to seconds, ordinarily
  one request, timeline maxUsers + 2 = 4 here. Streams require 1 GiB and
  5 × (maxEvents + 1) requests, hence 10, 15 and 20 for one, two and
  three events at 8 seconds. Keep the separate 12-second driver gate
  and 15-second subprocess timeout per invocation.
* Per check mode require exactly one Successful
  `reader_probe.reader_probe_installs_and_binds_reader_policy` from
  fixture_darwin_test.odin via native_tests.py. Require private store
  setup, sample bind and lease at 15/8, .Conflict with invalid binding
  at 16 requests, valid filtered bind at 10/8 and .Absent with invalid
  binding for other-reader. Keep the fixture's cleanup assertions.
* Run the real compiled external driver with assertions enabled against
  probe.py's private loopback TLS peer. Preserve every exercise assertion,
  including drained reply queues, ordered GET paths, host and synthetic
  bearer, account projection, wrong grant (2 Invalid, zero calls), partial
  lookup with zero/null and missing ID, encoded search pagination, redacted
  provider error (one request, zero retries), malformed Partial, four-call
  timeline merge and filtering, byte-chunked UTF-8 reconnect dropping the
  fragment (two calls), closed sink, cancellation after one event,
  oversized line, blank then 403 and one filtered saved success followed
  by 1 0 Refused with zero calls. Also require 2 Denied and zero calls
  **each** for [43,42], query "different", oauth1 and GraphQL 30001 ms,
  and 2 0 Refused with zero calls for three sample events.
* Preserve invoke's failure redaction. Report only the fixed action
  (setup, graphql, sdk-query, stream, saved, closed, cancel or unknown)
  and exit code or timeout. Only a full match on stripped stderr of
  `fixture auth (open|login) ([0-9]{1,3})` may add stage and numeric
  status. Exercise malformed, overlong and extra-line diagnostics with
  synthetic sentinels. Never forward raw child errors, argv or credentials.

Under `.riela/incoming/`, xrfunit3.log shows one Successful unit.
socx-reader4-status.log records foreground exit 0 at
be212c61a01a8e58071bb5b25294e98ec17e2b28 with driver and three source
hashes for the real compiled loopback probe. Its paired socx-reader4.log
is empty (SHA-256 e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855).
This is a scoped positive witness only. Silence alone earns no credit.
Retain desktop-ops5.log, social-claims7.log, socx-tls1.log and socig-tls1.log
as prior scoped evidence only. None establishes current integration.

## Approved delivery

Keep `test:release` as the existing single invocation of test with release
mode. In the services task, after ordinary success, require delivery whenever
check_release is set, including direct release-mode test and scoped services.
Ordinary mode reports delivery outstanding. Provide a fixed delivery-only
`release:completion-rehearsal` entry with prepared dependencies calling the
same mandatory routine, usable before release without repeating ordinary
checks. Keep it outside verify:/test: auto-discovery. Never select by presence
of pins. Neither release:cli packaging nor build:noko-app proves delivery.

### Coordinator handoff

Use one input channel for release services, test:release (mise.toml's
ODIN_CHECK_RELEASE=1 wrapper around test), direct release test and rehearsal.
The trusted coordinator sets only `NOKO_COMPLETION_APPROVAL_SHA256` for
approval at launch, the independently reviewed nonzero lowercase 64-hex
digest of the exact manifest bytes. The coordinator places those bytes at
`<odin_paths result>/approvals/<digest>.json` before launch, holds them
and the reviewed driver unchanged through exit and removes its own inputs
after the last user. Never discover the digest from disk. The coordinator
must match it to the independent review record for this invocation,
including the Apple manifest. A caller-supplied digest alone cannot
establish review. No automatic approval from observation or task success.

At the trusted task boundary reject extra argv, any NOKO_DELIVERY_*,
NOKO_SOCIAL_CASES or unknown NOKO_COMPLETION_* even if empty, before
discarding ambient variables. Capture mode and the single digest before
scrubbing. Only mandatory delivery entries consume the digest. Other
scopes discard it, including ordinary services, without opening any file.
Require it for rehearsal even with mode unset. Validate it before path
construction. Resolve placement as below. Open the private approvals
directory and leaf relative to held descriptors without following links.
Require effective-user ownership, directory 0700, single-link regular file
0600, 1–16384 bytes, stable identity and complete read through EOF.
Recheck file identity and digest at handoff and after export. Verify the
reviewed byte digest before parsing. Accept one strict UTF-8
JSON object with exactly seven unique case-sensitive keys, all nonempty
strings, no duplicate, extra, null, control character or trailing data.

* HEAD40, DRIVER_SHA256, SOURCE_SHA256 and TOOLCHAIN_SHA256 are the
  nonzero lowercase hex values below, 40 digits for HEAD40 and 64 otherwise.
* ODIN_ROOT and CLT_SDK are canonical absolute directories for the pinned
  compiler and versioned CLT SDK per export.py stage_sdk. DRIVER is the
  canonical absolute path of the reviewed regular arm64 executable under
  coordinator custody. Reject aliases, traversal, substitution even with
  equal bytes, and writable-by-others inputs. Preserve embedded spaces.

Keep the parsed values private to the owner. Validate required inputs
before delivery builds, check the exact revision and driver path, identity
and bytes before copying, and recheck original and copy through final exit.
Copy from the held file to an exclusive private executable under the owner's
binary directory, check DRIVER_SHA256 again and use **that same frozen
path** in both DRIVER positions below. Never pass the manifest or selector
to a child. export.py parse_args, handoff and run_child retain their own
checks and separate snapshot-driver copy. services.sh's existing five
required environment values are exporter outputs only. Keep its full
two-argument contract mandatory and distinct from ordinary-only dispatch.

Require an independently reviewed coordinator input set for this exact
candidate. On native Darwin arm64 prepare the command from
odin/cmd/noko-desktop-delivery and sibling from tests/desktop_delivery/command/sibling.
Use the already approved tests/desktop_delivery/build_stage executable.
Freeze it privately, verify its SHA-256 before use and recheck custody through
completion. Never rebuild it inside acceptance. Invoke from checkout root
with the placement environment below and the same absolute mise Python
3.13.18 (PY) twice.

```text
PY -IB tests/native_completion/services/export.py
  --revision HEAD40 --odin-root ODIN_ROOT --sdk CLT_SDK
  --stage-driver DRIVER --stage-driver-digest DRIVER_SHA256
  --source-digest SOURCE_SHA256 --toolchain-digest TOOLCHAIN_SHA256
  -- PY -IB tests/native_completion/services/delivery.py WORK COMMAND SIBLING DRIVER
```

One argv, no intervening shell or services.sh child. Require nonzero lowercase
40/64 hex, exact reviewed HEAD, gitlinks, prepared Hako/TLS inputs, SDK,
compiler closure and reviewed Apple tool manifest. Preserve exporter staging,
version probe, pre/post checks, child status and cleanup. Only exporter supplies
NOKO_DELIVERY_SOURCE, TOOLCHAIN, REVISION, SOURCE_DIGEST and TOOLCHAIN_DIGEST
(all with NOKO_DELIVERY_ prefix). Reject ambient substitutes. No approval
defaults, computed approvals, stale observations or fallback. Separate
`--observe` launches no child and earns no credit. Changed inputs need new
independent review.

Require delivery.py help, real three-role generations 1.0.0/1 and 1.1.0/2,
stage, inspection, relocation, sibling probes, install, rollback and fault
controls. This is a check-mode rehearsal even under test:release. Test version
authority stays confined to .Check. Actual .Release requires snapshot VERSION
and no test override per [build and stage](desktopdelivery-build-stage.md).
No signing, publishing or installation into a user home.

## Enforcement and probes

Trust the existing project mise task runtime and its prepared tool selection
as for other checks. mise.toml:4–5 pins Python 3.13.18 and Odin dev-2026-12.
build:noko-check (323–341) prepares the pair only. No bootstrap binary or
external lookup is needed. Start the owner from checkout root with fixed
`python -IB tests/native_completion/launch.py SCOPE` under that mise
environment. Use literal task arguments, no interpreter preload, inherited
shell flags or caller interpolation. This trust boundary includes mise and
the pinned interpreter startup. Isolation applies to every child below.

Before spawning, enforce the entry rejections above and retain mode and
any required selector privately. Capture absolute PY from sys.executable
(require 3.13.18) and resolve odin once from the trusted project mise PATH
using shutil.which and strict realpath. Require executable files from the
selected installs. Keep the physical absolute .../odin spelling including
spaces and its parent as the pinned root with base and core. Ignore ambient
ODIN_ROOT. For delivery require the reviewed ODIN_ROOT to match that root.
Never synthesize a manifest value. Staged probes still use their own exact
staged executable bytes. Fail on missing or mismatched tools, never fall
back to system or Xcode Python.

Build child environments from empty maps. For `PY -IB scripts/odin_paths.py`
before changing HOME and for export.py startup use only original HOME,
original ODIN_BUILD_ROOT if configured, PATH=/usr/bin:/bin and LC_ALL=C.
Keep these values unchanged for export.py's repeated placement lookup.
export.py:554 uses hashlib.file_digest (Python 3.11+), :629–632 checks the
delivery interpreter and :762 reuses sys.executable with -IB.

For scope processes construct only PATH (captured PY and physical Odin
directories then /usr/bin:/bin), LC_ALL=C, validated ODIN_CHECK_RELEASE=1 only when
selected, ODIN_BUILD_ROOT set to the resolved **parent** of the hashed
checkout directory, RAVEN_OUTPUT_DIR set to the owner's unique directory
under the prepared checkout .raven, private HOME, XDG_CONFIG_HOME,
XDG_DATA_HOME, XDG_STATE_HOME, XDG_CACHE_HOME, TMPDIR, TMP and TEMP.
This keeps existing scope calls to odin_paths.py on the same root. Require
python and python3 in PY's directory to identify PY and the first odin
on this PATH to be the captured physical path before dispatch. Use absolute
tools for direct launches. Keep these directories out of exporter PATH.
Use isolated Python with bytecode disabled for the launcher and exporter,
preserve required script imports and -B for existing harnesses. Only the
owning harness adds its explicit fixture variables to the relevant child.
Keep export.py child_environment unchanged, including its own private
directories, CLT DEVELOPER_DIR and PYTHONDONTWRITEBYTECODE=1. Its version
probe alone adds staged ODIN_ROOT, SDKROOT, tool PATH and deployment target
14.0. Only run_child receives the five delivery fields.

Each owner creates a fresh 0700 run.XXXXXXXX and exclusive 0700 evidence
directory under the respective roots. Register cleanup on acquisition.
Keep WORK in private scratch, COMMAND, SIBLING and frozen driver in unique
.raven storage, separate from the prepared pair. Scope scripts retain
ownership of nested runs and logs. Exporter owns its temporary snapshots
until child reap and postchecks, delivery.py owns its CheckedRun inside
WORK. On success, error or signal stop dispatch, terminate and reap owned
children, close handles, then remove only owned scratch and transient
copies. Preserve complete logs, final statuses and existing failure
artifacts privately, never as future inputs. Cleanup failure fails the
invocation. Never remove another owner's directory or coordinator inputs.

* Probe fixed argv and minimal child environments with spaced tool paths,
  absent pins, wrong Python, conflicting roots and poisoned ambient flags.
  Require pinned launches or refusal without fallback.
  Reject extra arguments and any set NOKO_SOCIAL_CASES including empty or
  a valid subset at acceptance entry. Keep focused script runs diagnostic
  only. Exclude inherited selectors, test flags, shell startup hooks, Python
  optimization/import overrides, baseline overrides, credentials and proxies.
  Require assertions enabled. Resolve scripts/odin_paths.py before HOME,
  create private run.XXXXXXXX under its result with umask 077, isolate HOME,
  XDG and TMPDIR/TMP/TEMP, and clean owned scratch on every exit after reaping
  children. Use unique checkout .raven evidence and binary paths.
* Deny network, DNS, real .noko and keychain access. Permit only owned Unix
  sockets and necessary loopback peers at the existing sandbox boundaries.
  Preserve harness-owned Seatbelt and fault profiles without nesting. Fail
  on missing sandbox, unavailable peer or tool. No public or visible UI run.
* Add mandatory offline regression tests under tests/native_completion.
  Parse the real task graph and exercise actual launchers with recording
  substitutes in private fixtures. Compare against independently reviewed
  task, case, mode, name and command lists. Require exact terminal successes
  via native_tests.py, complete receipts and final exit. Mutate one edge,
  case, unit name at equal count, duplicate, mode or log at a time. Reject
  omitted TLS runs, forged empty success, inherited filters, wrong siblings,
  failed builds, peer drift, signal and child failure even before a later
  success. Check cleanup and unchanged prepared files.
* Probe default, release and invalid mode. Count zero delivery children by
  default and exactly one on valid release or rehearsal. Remove each approval,
  swap driver bytes/path, change HEAD or either tree, forge environment,
  inject observe, corrupt compiler output and force postcheck failure.
  Require preflight refusal before child where applicable and nonzero overall
  status for every fault. Record revision, argv, final status and complete
  log path per foreground check.
* Against the fixed channel omit the selector, then each of the seven keys
  separately in independently pinned test manifests. Reject wrong digest,
  duplicate/extra fields, aliases, unsafe permissions, stale or replaced
  files and forged delivery fields. Exercise both release routes, standalone
  services and rehearsal. Assert exact argv and environment at each handoff.
  Run two concurrent private invocations and a fresh one after failure.
  Check disjoint outputs, one build per compatible key per owner, deliberate
  separation on any input change, failure propagation and independent cleanup.

Coordinator first closes [compiler identity](desktopdelivery-compiler-identity.md)
including the absolute argv[0] addendum and obtains fresh approvals.
d2c621c6 adds the staged argument checks in export.py and
odin/desktopdelivery/local/build_darwin.odin. Keep the generic grammar
and all positive and negative caller controls. Require zero exit, empty
stderr and complete stdout with one final LF. Preserve legacy tails and
bare nightly or nightly with a colon and 7–40 lowercase hex digits.
Only callers can also match their exact absolute /odin prefix, without
splitting or normalizing it. Source presence alone cannot establish that
predecessor. delivery-use7.log records version
refusal. delivery-use8.log reached help but the first 1.0.0/1 build
returned IO with cleanup None. delivery-diagnostic2.log shows build-App
exit 1 only, without establishing cause. Linkage repair is separate and
pending. Require fresh
observation and independent pins after that change. Run scoped
controls and real scopes from clean preparation, then approved rehearsal.
Keep check-mode, build-reuse, package, safety, existing proof and replay gates,
independent review and final full test and release obligations. No new formal
work or scheduler changes. **No verdict.** All current execution and
acceptance remain pending, including rehearsal and release.
