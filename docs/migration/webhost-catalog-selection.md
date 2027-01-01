# Public catalog webhost selection on Darwin

## Decision and exact edit

At `a3cea6ababd8fff6282b5c0c364d95889247f30b` the seventh counted
call in `verify:graphql-public-catalog` fails before the already integrated
[webcli selection](public-catalog-account-selection.md). The supplied
`jweb103.log` observation reports default 30/34 refused, enabled 34 and
webcli 33 reached. This motivates the change. It gives no whole-task,
release or cleanup verdict.

Replace exactly this LF-terminated line once in the parent `mise.toml`
(two leading spaces).

```sh
  counted odin/webhost "$work/public-webhost-$mode.log" $linked -out:"$work/public-webhost-$mode"
```

The replacement is the three lines from `mkdir -m 700` through the webhost
call below. Reversing those three lines recovers the exact parent task.
Here is the complete proposed task, including the unchanged webcli flag.

```toml
[tasks."verify:graphql-public-catalog"]
description = "Verify the public GraphQL workflow catalog: package boundaries, Lean proof, Quint witnesses with production replay and mutants, counted checked and speed tests and the loopback acceptance on noko serve"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
. scripts/check-modes.sh
work="$RAVEN_RUN_DIR"
root=$(python3 -B scripts/odin_paths.py)
scratch=$(mktemp -d "$root/run.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
export TMPDIR="$scratch" TMP="$scratch" TEMP="$scratch"
. tests/catalog_admission/counted.sh
for mode in $check_modes; do
  flags="-vet -o:$mode -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1"
  counted odin/workview "$work/public-workview-$mode.log" $flags -thread-count:1 -out:"$work/public-workview-$mode"
  counted odin/publiccatalog "$work/public-rules-$mode.log" $flags -out:"$work/public-rules-$mode"
  counted odin/cataloggraphql "$work/public-graphql-$mode.log" $flags -out:"$work/public-graphql-$mode"
  linked="$flags -custom-attribute:raven_checked,raven_wrap"
  counted odin/publiccatalog/store "$work/public-store-$mode.log" $linked -out:"$work/public-store-$mode"
  counted tests/graphql_public_catalog/consumer "$work/public-consumer-$mode.log" $flags -out:"$work/public-consumer-$mode"
  counted odin/webdispatch "$work/public-dispatch-$mode.log" $linked -out:"$work/public-dispatch-$mode"
  mkdir -m 700 "$scratch/custody-$mode"
  custody=$(cd -P "$scratch/custody-$mode" && /bin/pwd -P)
  counted odin/webhost "$work/public-webhost-$mode.log" $linked -define:WEB_ACCOUNT_HOST_TESTS=true -define:WEB_ACCOUNT_HOST_TEST_ROOT="$custody" -out:"$work/public-webhost-$mode"
  counted odin/webcli "$work/public-webcli-$mode.log" $linked -define:WEB_ACCOUNT_CLI_TESTS=true -out:"$work/public-webcli-$mode"
  # One checker thread, as other noko gates use.
  counted odin/cmd/noko "$work/public-cmd-$mode.log" $linked -thread-count:1 -vet-packages:main -out:"$work/public-cmd-$mode"
  mkdir "$work/$mode"
  odin build odin/cmd/noko -vet -thread-count:1 -vet-packages:main,cataloggraphql,publiccatalog,publicstore -o:"$mode" -out:"$work/$mode/noko"
done
python -B tests/graphql_public_catalog/check.py "$work/none/noko" ${check_release:+"$work/speed/noko"}
'''
```

Only the webhost argv gains two arguments. Keep shell word splitting for
the existing flag bundles and one quoted path value even with spaces.
No environment override, shared flag edit, name filter, secondary count,
new dependency, mode branch or change to the production build. Preserve
unset/empty release selection of none, 1 selecting none then speed, and
exit 2 for other values. Any earlier failure still stops later calls.

## Directory and process ownership

Use the same placement as the [browser gate](browser-launch-gate.md)
in `gate.py` main and run_mode. The task resolves the physical build root
before any HOME change. `scripts/odin_paths.py` resolves configured links,
uses the canonical checkout basename and path hash, opens the child with
NOFOLLOW and compares its identity. Its descriptor is closed on return.
The task already creates a private random run there and installs its EXIT
trap before the loop. A single exclusive mkdir per mode under that run
rejects collisions, even a pre-existing link. Never use mkdir -p. The
absolute cd runs only in command substitution. Physical pwd gets the
filesystem spelling without changing the task cwd. Failure of mkdir, cd
or pwd propagates under -e. Leave TMPDIR, TMP and TEMP on the outer run,
including for the original browser test. Keep binaries and complete logs
in RAVEN_RUN_DIR. The mode directory stays live through compile, execution,
client join and count. Both mode directories remain under the original
cleanup on normal exit and shell errors, including a later main failure.
No second trap, broad deletion or promise of cleanup after uncatchable
termination. Never reuse a binary with a dead embedded path.

Require a stable private build location on a Darwin filesystem honoring
ownership, modes, descriptor operations and rename swap. The coordinator
must establish this for the actual resolved location, including when
~/.builds links to an external volume. Require effective-user ownership,
0700 and no inherited access grants on the fresh scratch and custody
directories. Reject unsuitable mounts, mutable untrusted ancestry or
unexpected ACLs. Use the existing ODIN_BUILD_ROOT configuration before
the task for a suitable short local private base when necessary. No
silent fallback, chmod of someone else's tree or assumption that physical
pwd pins a directory against concurrent replacement.

* `odin/webauth/local/account_preflight_darwin.odin` walks from / with
  NOFOLLOW, records component identities and requires exact F_GETPATH,
  effective uid, directory mode 040700 and no extended ACL on auth.
  `odin/authusers/local/files_darwin.odin` also walks without following
  links and checks owner-only access on the leaf. These walks allow
  system-owned ancestors. The service-key fixture's separate per-user
  temporary base in counted.sh belongs only to main.
* Keep absolute NUL-free paths with no empty, dot or parent components,
  at most 255 bytes per component and 64 identities including /. Reserve
  two more components below custody and 27 bytes for
  `/account-host.XXXXXXXX/auth` or its home sibling. Auth must fit
  1000 bytes, both strings plus NUL must fit PATH_MAX. Preserve all
  native length refusals. `account_custody_darwin.odin` reopens and
  compares the home chain and exact spelling, checks disjointness from
  auth and retains private state identities. The 104-byte Darwin socket
  field holds only `control.sock` via thread-local pthread_fchdir_np
  in `control_socket_darwin.odin`. It never needs the full scratch path.

## Existing typed boundary

`counted PACKAGE LOG [flags...]` borrows shell strings in a synchronous
subshell. In `odin/webhost/account_darwin_test.odin` the test-only bool
`WEB_ACCOUNT_HOST_TESTS` defaults false. The string
`WEB_ACCOUNT_HOST_TEST_ROOT` defaults empty and supplies private
`ACCOUNT_TEST_ROOT`. No Odin signature, import, default or hook changes.

* Each registration is `proc(t: ^testing.T)` borrowing the runner handle.
  `account_test_fixture :: proc(t: ^testing.T, job: ^Account_Test, path, home, auth: []u8) -> bool`
  requires nonempty scratch, checks formatting and mkdtemp, and creates
  sibling 0700 home and auth under a fresh child for each of three
  filesystem cases. The fourth checks refusal before announcement.
  The test owns the job, PATH_MAX buffers and child removal. Its strings
  borrow those buffers. The parent trap covers residual partial setup.
* `account_test_mount :: proc(job: ^Account_Test, raw, origin: []u8) -> Account_Mount`
  borrows the auth root and caller buffers for decimal port and localhost
  origin. The mount has enabled bool, root/origin/raw_port strings and a
  Browser_Document with body/script_csp/style_csp strings. The call
  `serve(job.home, "default", job.port, announce, account = mount)`
  takes home/profile strings, requested u16 (fixture checks 1025–65535),
  `Announce_Proc :: #type proc(line: string) -> bool`, other options at
  defaults, and returns Serve_Error. Keep State refusals, Publish on
  stale publication, and None for both journeys.
* One test thread is essential. The old browser journey also changes
  process handlers. Preserve SIGPIPE, SIGINT and SIGTERM save/restore,
  atomic stop restoration, thread-local job clearing and test_reply_send
  reset. Announce checks readiness, starts the client with borrowed job
  and checks the handle. The client requests stop on exit. The test
  destroys a non-nil handle to join before inspecting results or releasing
  buffers and directories. Keep listener release, descriptor closes,
  loopback-only synthetic requests, no credential writes, control cleanup
  and equal-byte replacement after a 32-byte prefix.

## Exact coverage and adjacent callers

Freeze `odin/webhost` tree `0def58b5cda85ea97e7da3a983a1156ecc89e123`.
The old set is every direct test declaration in that tree counted by
the frozen scanner except the four below. Require all 30 once each and
add exactly the webhost nativeTests row of launch.json, once each.

```text
webhost.account_public_serve_refuses_inconsistent_and_hidden_mounts
webhost.account_public_serve_limits_http_and_control_to_public_slice
webhost.account_public_serve_drops_continuation_on_equal_bytes_replacement
webhost.account_public_serve_preserves_stale_publication_and_releases_listener
```

Keep `tests/catalog_admission/counted.sh` blob
`07d19ebe1ec2fdbe96fa1be0520d12412b745aa1` and `test_count.py` blob
`095cb78a64884ea958edac23b1e3351aa7cc7d76`. One unfiltered odin test
per call redirects both streams to the same complete log. Process failure
prints the log and fails. The scanner reads direct *_test.odin files,
excludes build-ignore files, strips full-line comments and sees indented
registrations even under disabled guards. Keep nonempty unique names,
all REQUIRED catalog, planhost and flowapi cases, exactly one Finished
match equal to the declaration count and “All tests were successful”.
34 is a source observation, never a hardcoded replacement oracle.

This is the only counted webhost site. Leave public console's column-zero
default 30, web_editor and workflow_draft selections and recovery runs,
app_instances/webhost_client worker tests and browser launch's separate
6/7/4/3/4 selections, custody, flags and no-skip checks intact. Keep
web_actions' independent webcli inventory issue separate. Main still
needs its own reviewed inboxproof and Instagram TLS fixture lifetime
across public catalog, catalog-admission, workflow-activation,
workflow-consolidation, catalog-lifecycle and graphql-catalog-roots.
Preserve main's existing HOME, service keys, barrier, media setup and
cleanup. No main defines or graph repairs here.

## Independent atomic lock proposal

These are parent-derived projections for this edit alone. Each cell is
byte length and SHA-256. The manifest and driver are under tests/browser_account.

| Input | Frozen parent | Proposed |
|---|---|---|
| Raw mise.toml | 521840 `a5afb0257a61e09a79250a50a1601db9f163d7a8ac7ce650b66a10e7bfea701c` | 522021 `4667b1ed7a535b9cc6ed2fcf8b5466f5de3cf2dc97e6d0512a253ad6ca63fd77` |
| Decoded catalog run including final LF | 1774 `18139b86238be0a70167165fa85eba5dcd48906bf1a8bd1258d27cda1d36dd8c` | 1955 `099b5982ee9d0a43aee2cbe5ed974e3dafffef1bdc759549e7895609b97624a9` |
| Normalized config (miseBaseline) | 531190 `f97bccab975f67aeaf7205e8525ae20b0534a95550c91753532b23155049a059` | 531379 `debe8288b858f9379b5c88bd49fe7f4f1ce35653afd0115e7ff2f4dc9b4acd41` |
| Raw launch.json (MANIFEST_SHA256) | 1267188 `485bfa5bf63985fb58c67fc257c5680d705c7f90a7ee28d1ee35a180b1335aa8` | 1267188 `f0dc2184dffe3aac68b7a4f7fc1d6242e01b4a20afda19ee4df3a864e7ccf489` |
| Raw gate.py | 57909 `3d3e5818f9ba9fdfcdd459a185b7ce6451e52a57057500f7aadda339a7cba48c` | 57909 `6bbebbb6ffefb16771c72541028d13faa745b06bfd79eee9113c0689292c12e8` |

1. Independently reconstruct from the frozen Git blobs before examining
   candidate hashes. Record actual implementation parent. Require identical
   inputs and unique exact matches. Parse both entire TOMLs with tomllib.
   Require recursive typed equality including ordered arrays after replacing
   only tasks["verify:graphql-public-catalog"]["run"] in the original.
   Preserve 338 tasks and 297 test dependencies, catalog at index 225
   and mandatory browser launch once at index 296.
2. In fresh copies require verify:browser-launch equal to manifest miseTask.
   Remove only that task and its one test dependency. Hash
   `json.dumps(config, sort_keys=True, separators=(",", ":")).encode()`
   with Python defaults. Replace only the old top-level miseBaseline hex
   in raw launch.json with the new normalized key. Hash those bytes with
   original newline and replace only the old MANIFEST_SHA256 literal in
   gate.py. No reserialization, alternative pins or excluded tasks.
3. After independent review land all three files atomically. Demand exact
   byte reconstruction both ways and unchanged 100644 modes, no other
   implementation diff. For combination rederive from a reviewed common
   parent, enumerate ordered approved substitutions including other graph
   rows or main edits, review overlaps and publish a new combined table
   before applying one final lock pair. Reject stale inputs or omission
   of any constituent edit. Never learn a pin from a candidate or error.

## Coordinator acceptance still open

* On Darwin capture actual argv, commit, mode, directory identity, terminal
  exit and complete log path for every case. Compare old and new real
  counted calls in isolated runs per selected mode. Require original
  30/34 count refusal, enabled-without-root fixture failure, and amended
  zero exit with 34 successful, no skips or memory faults. Compare passing
  names as multisets against the frozen delta using separate diagnostic
  runner states if necessary. Never combine summaries. Exercise spaces
  and linked configured roots, distinct physical directories per mode/run,
  exclusive creation failure, setup and child failures and cleanup on
  success and later failure. Check no sibling damage or leaked clients.
* In disposable copies exercise real load_manifest and closed_context.
  Task alone, old TOML with new pins, or unrelated parsed drift must fail
  baseline task definitions. New manifest with old driver must fail pinned
  launch manifest. Mutate browser command, duplicate or drop its dependency,
  leave a dangling dependency, then remove both. Require respectively
  task mismatch, multiplicity failures, dangling refusal and false wiring
  rejected by explicit True. Check raw drift and dependency moves separately.
  Require True before and after full verify:browser-launch, mandatoryTask
  true, zero exit and all inventory, graph, formal, replay, mutation and
  installed checks unchanged on the actual integrated commit.
* Require the real task in both mode configurations through all nine calls,
  CLI builds and check.py. Preserve seven dependency checks, nine Lean
  theorems and axiom audit, Rust Quint witnesses and safe invariant
  (seed 12345, 1000 samples, 12 steps), seeded 200 samples at 20 steps
  with 40 traces, clean production replay, all three mutant divergences
  at steps 3/3/2 and loopback acceptance. A main stop leaves later work
  open, including speed if unreached. Keep verify:check-modes, verify:safety,
  packages and final mise run test and release coverage with the coordinator.
  No new state machine or exact algorithm arises from this task edit.
  No compilation, tests or formal execution were performed for this design.
