# noko-p3-commands: repair the command checks after the first full build

Base commit `56b927ccec2d0e3d469f1a8b02c65494cda612bb`. The earlier phases were written without building. This
slice repairs what the first full build and test run found in the command checks.

Every repair below was run in a scratch copy of the tree ("prototype"). The complete difference is in
`docs/migration/patches/noko-p3-commands.patch` beside the shared notes (41 files, applies cleanly to the base commit with
`git apply`). It is evidence and a starting point. This document is the contract. Nothing in the checkout was changed
except this file.

Each task stopped at its first failure, so the first run hid later ones. The prototype ran the tasks to the end, and
the faults it found on the way are included here (rows marked H).

## 1. Verdicts

"Product" means the program was wrong and the named test stays as it is. "Check" means the test was wrong.

| # | Task | Where | Wrong side | Caused by |
| --- | --- | --- | --- | --- |
| 1 | service-manifest, catalog-admission | `odin/cmd/noko/service_serve.odin:25` does not reserve `notion` | **product** | `b305d63` added the command |
| 2 | catalog-admission | `odin/cmd/noko/events_emit_serve_darwin_test.odin:490` passes a node limit as the depth | check | `db4ef44` added `max_nodes` |
| 3 | catalog-admission | `odin/cmd/noko/documents_host_darwin_test.odin:1531` expects a parent that is never handed over | check | written in `abe802c`, behaviour changed in `d91ddef` |
| 4 H | catalog-admission | `tests/catalog_admission/acceptance/inputs.py:59` expects head-only fields on an old row | check | `e5290d0` test, `a89b738` fields |
| 5 | http-models | `mise.toml:2354` forbids the pure `odin/planhost` | check | rule `c74a1cd`, path since `3b43668`, `ef81a12` |
| 6 H | http-models | `tests/http_models/Gate.qnt` redefines the Quint built-in `next` | check | `c74a1cd` and later batches |
| 7 | package-github | `mise.toml:2381` forbids all of `odin/connectors` | check | path since `2ea4866`, `7b2e026`, `f70fc47` |
| 8 H | package-github | `odin/pkgstore/local/faults_darwin_test.odin`, `fixture_destroy` lists names with the runner's allocator | check | `0b1a563` |
| 9 | terminal-input | `tests/terminal_input/check.py`, one import list for every file | check | `96e7e71` added `desk.odin` |
| 10 | pdf-write | a comment in `odin/pdfwrite/proofs/Write.lean:51` contains the word `admit` | check | `89d7665` |
| 11 H | pdf-write | the same proof uses `if_pos` and `if_neg`, which the pinned Lean reports as errors, and has an unused `h` | check | `5bad8a8`, `89d7665`, `abe802c` |
| 12 H | pdf-write | `odin/pdfwrite/tests/check.py:399` validates pages with a font, which `pdf validate` never took | check | `f577068`; the reader is unchanged since `a89b738` |
| 13 | apple-read, apple-write, storage-soko | tests compare all `F_GETFL` bits after a write | check | `3e2cb7f`; `46ed2f2`, `8bf2b96`, `8f470b7` |
| 14 H | storage-soko | `odin/cmd/noko-storage/mapping_test.odin` recognizes a frame by a 256 byte request | check | `b2e819c` test, `8f470b7` made the encoder ask for the exact size |
| 15 H | storage-soko | `tests/storage_soko/s3/check.sh`: nobody prepares the TLS package of Soko's nested HTTP client | check | the script relies on `build:http-tls`, which prepares only `vendor/odin-http-client` |
| 16 | git-finalize | `tests/git_finalize/check.py:632`, `indirect ref` expects `unknown` | check | `0e0d91f` test, `672d731` behaviour |
| 17 | cache-maintenance | `odin/cache/admission_darwin.odin:842` writes `auto_vacuum` at every open | **product** | `a89b738`; test from `895e00d` |
| 18 | plugin-catalog | `odin/pluginexec/local/config_darwin.odin:105` assigns `context.allocator` in a block | **product** (test seam) | `1e3ea6c` |
| 19 | node-catalog | `odin/nodecatalog/local/load_darwin.odin:44-46`, the same | **product** (test seam) | `d813f61` |
| 20 | google-auth | `odin/connectors/google/flow.odin:337` accepts another state in the same generation | **product** | `bbc38bf` |
| 21 | tui-list | the mutant tree lacks `examples/` | check | `flowplan` tests embed `examples/workflows/fanout.json` |
| 22 | work-handover | `tests/workhandover/publication/main.odin:471` plants numbered stage names | check | `1fe2872` made the names random |
| 23 | hook-intake | `tests/hook_intake/process/check.py:1006` counts rows in a table that does not exist | check | `a89b738` checks ownership before it creates the hook tables |

### Evidence for the less obvious ones

* **3.** `open_leaf_parent` (`workflow_transfer_darwin.odin:105`) closes its directory itself when the leaf copy fails.
  Nothing is handed over, so `acquired` is 0. The descriptors open before and after are equal, so nothing leaks.
* **4.** `odin/cmd/noko/catalog_response.odin:177` adds `originId` and `activationState` only for the current head, and
  `catalog_serve_darwin.odin:51` documents that. Observed: an old row differs from its first reading in exactly those two.
* **5.** `workflowhttp -> flowrun -> flowcore -> flowgraph -> planhost`. `odin/planhost` imports only `core` and `flowplan`.
  `odin/planhost/tests/review_persist_deps.py` already allows the pure package and refuses anything below it.
* **7.** `pkgstore/local -> runhost -> pluginexec/local -> connectors/transport`. The store itself imports no connector,
  and the download is still a service that the caller passes in, which is what the rule protects.
* **12.** `walk_resources` (`odin/pdfinspect/walk.odin:550`) takes only `XObject` and `ProcSet`. The input of the merge is refused in the
  same way as its output. A merge of pages without text is accepted with 5 pages.
* **13.** XNU answers `F_GETFL` with the extra bit `0x10000` once a descriptor carried bytes. No caller can set or clear it.
* **16.** `gf_layout_ok` (`gitfinal_repo_darwin.odin`, called at `gitfinal_darwin.odin:630`) refuses a linked ref before
  the tip is read. `noko-git-finalize.md:33` requires symbolic refs to be rejected as a workspace fault. The branch and the
  checkout stay untouched, and the check still asserts both.
* **17.** Setting `auto_vacuum` is a write transaction even when the value does not change. Beside a reader the open
  fails with Busy, before `put` writes anything. The mode is stored in the file, and the seed at `:328` already sets it.
* **18, 19.** In Odin an assignment to `context` inside a block ends with that block. The instrumented allocator was
  never used, so the tests saw no refusal. The refusal paths themselves are correct once reached.
* **20.** Every rewrite of a record raises its generation. Another state in the same generation is therefore a record
  that the sign-in did not see, and storing would replace it.

### The same faults elsewhere

* **Lost `context` assignment** (18, 19): a scan of `odin/` found two more places, both in tests:
  `odin/connectors/gmailwrite/receipt_darwin_test.odin:312` and
  `odin/providertransport/launch_darwin_test.odin:1245,1433`. Their refusals never happened. Repaired here.
* **Mutant trees without `examples/`** (21): `tests/tui_topics/check.py`, `tests/instance_agents/mutations.py`,
  `tests/research_mesh/mutations.py` and `tests/git_steps/mutations.py` test-build packages that reach `flowplan`. Seen: they do not
  compile without `examples/`. `tests/instance_agents` also needs `tests/`. Checked and fine: `terminal_input`,
  `command_steps`, `otlp_traces`, `known_faults_tools`, `cli_package`, `http_models`.
* **Quint built-in names** (6): all 266 models were parsed. Renaming local names also repairs `odin/gitstep/git_step.qnt`,
  `odin/voice/model.qnt`, `odin/webeditor/drafts.qnt`, `odin/specialist/matrix.qnt`, `odin/runstate/dynamic_wave.qnt`
  and `odin/appscreens/fence/ask.qnt`. Three more need a replay change and stay open (section 11).
* **Deprecated Lean names** (11): all 264 Lean files were checked. `odin/connectors/gmailwrite/proofs/Upload.lean` and
  `odin/workflowconvert/proofs/Report.lean` fail for this reason alone and are repaired here.
* **`F_GETFL`** (13): `odin/flowrun` and `odin/webcli` belong to `noko-p3-units`, which has repaired them.
  `odin/connectors/host/output_darwin_test.odin` already ignores the bit. `odin/aicli` and the Apple system test read the
  other end. That slice also edits `odin/connectors/apple/output_darwin_test.odin`; keep the version of this slice at the merge.
* **Hidden command words** (1): `__command-guard`, `__container-client`, `__plugin-guard` and `__records-owner` are not in the list
  and need not be. `valid_name` (`odin/servicemanifest/source.odin:138`) requires a letter or digit first.
* **Unbounded reply read in the hook tests**: already limited. `odin/hookintake/host_darwin_test.odin` uses
  `HOST_WAIT :: 5 * time.Second` as the receive timeout since `c25ed16`. No change.

## 2. User journey

A person whose Google sign-in is overtaken by another change of the same record is told to sign in again and loses
nothing. `noko cache` opens a store while another process reads it, and only the publication itself can be refused as busy. A
plugin cannot take the word `notion` from the command. A maintainer runs any of the tasks below and gets a result
about the product, not about the kernel's own flags or a missing example file.

## 3. Invariants

1. Every top-level word that `main.odin` dispatches and a plugin could spell is in `SERVICE_RESERVED`, sorted, once.
2. A sign-in replaces a record only if it is the one it saw, or the same login with the same scopes, held before and after, in a **later**
   generation.
3. Opening a cache store that already has `auto_vacuum=FULL` starts no write before `BEGIN IMMEDIATE`. A store without it
   is still changed as before.
4. An allocator given through a test seam is the one that every later request of that procedure uses. Without a seam nothing changes.
5. Stage names in a workboard store are random unless a test sets the source. No command sets it.
6. Two flag values compare equal only if the access mode and each of `O_NONBLOCK`, `O_APPEND`, `O_ASYNC`, `O_SYNC` and `O_DSYNC` agree.
7. No assertion is removed, no accepted set is widened, no case is skipped and no limit is raised.

## 4. Package boundaries and API

One new test-support package. Only tests import it.

```odin
// odin/testfd/testfd_darwin.odin
package testfd
// The access mode and the F_SETFL flags of fd, without bits that only the kernel sets. -1 when the read fails.
status_flags :: proc(fd: posix.FD) -> c.int
```

It is separate from `odin/testdir`, which makes private directories. The settable bits are `0x4 | 0x8 | 0x40 | 0x80 | 0x400000`
(`sys/fcntl.h`, the F names) and the access mode is `0x3`.

One new field in `odin/workboard/store.Store`, beside the existing test controls `cut` and `readback_fault`:

```odin
// Test control: the numbers of the next stage names, so a test can plant every
// name one write will try. nil draws them from the system.
stage_number: proc "contextless" () -> u64,
```

No other public name, no signature and no import of a product package changes. The two corrected rules in `mise.toml` name the
exact set that is reachable, so they are as strict as before for everything that they were written for.

## 5. Ownership and failure paths

* 18 and 19 choose the allocator in a local variable and assign `context.allocator` in the scope of the procedure. The arena
  still owns everything and is destroyed by the same `defer`.
* 17: a failed read of `PRAGMA auto_vacuum` ends the open with the error that the write would have given.
* 22: `stage_number` holds a procedure and no data, so there is no lifetime to manage. The 16 tries and `.Busy` stay.
* 8: a deferred call uses the context that was current at its `defer` statement. `fixture_destroy` therefore sets the
  fixture's own arena before it removes the tree and destroys that arena afterwards.
* There are no new threads, handles or foreign callbacks. The shared safety check reports 0 findings on the prototype.

## 6. Lean and Quint

* `odin/connectors/google/signin.qnt`: `mayReplace` gets `now.gen > seen.gen` in the clause for a rewritten record. The replay
  compares it with `may_replace`, and the existing invariants (`lost`, `revived`) must still hold.
* The other model and proof edits rename bound names or use the new name of the same lemma. No statement, state variable or
  trace field changes.
* No new proof. The slice adds no arithmetic.

## 7. Files

Product: `odin/cmd/noko/service_serve.odin`, `odin/cache/admission_darwin.odin`, `odin/connectors/google/flow.odin`,
`odin/nodecatalog/local/load_darwin.odin`, `odin/pluginexec/local/config_darwin.odin`,
`odin/workboard/store/store_darwin.odin`.

New: `odin/testfd/testfd_darwin.odin`, `odin/testfd/testfd_darwin_test.odin`.

Tests, models and proofs: every file named in section 1. Tasks: `mise.toml` (`verify:http-models`, `verify:package-github`,
`verify:storage-soko`). Documents: `noko-http-models.md`, `noko-package-github.md`.

## 8. Acceptance

| Check | Expected | Where the expectation comes from |
| --- | --- | --- |
| `service_reserved_covers_every_shipped_top_level_command`, `service_reservations_join_every_shipped_route` | unchanged | scan of `main.odin` |
| largest payload that is read back | unchanged assertions, limit passed as `max_nodes` | signature in `odin/eventsserve/json.odin:286` |
| failed leaf copy | acquired 0, released 0, equal open descriptors | `fstat` over the descriptor table, not the observer |
| old catalog row | the first reading without exactly `activationState` and `originId` | help text of `catalog serve` |
| linked branch file | `workspace`, branch still at P | `noko-git-finalize.md:33` |
| hook source that collides | no name in `sqlite_master` matches `hook_*` | the SQLite schema itself |
| `replace_rule` in google | unchanged | the table in the test |
| `refused_commit` in cache | unchanged: refused at COMMIT with at least 2 changes, `.Busy` | SQLite's own counters |
| stage names, counted source: 0, 3, 15 planted | published after 1, 4 and 16 names | 16 tries |
| 16 planted, counted source | `.Busy` after 16 names, old image unchanged | 16 tries |
| 16 planted, system source | published, all 16 planted stages kept | the names are 64 random bits |
| `testfd`, written pipe end | raw flags gain `0x10000`, `status_flags` stays 1 | `O_WRONLY` is 1 |
| `testfd`, flags `0x4`, `0x8`, `0xc`, `0` | `1` with exactly that value added | `sys/fcntl.h` |
| `pdf validate` of a merge of 3 and 2 blank pages | exactly `{"schema":"noko.pdf.validate/1","valid":true,"findings":[],"pageCount":5}` | 3 + 2 |
| `pdf validate` of a text page and of the merged text pages | exit 4, empty output, `unsupported-content` | `odin/pdfinspect` takes no fonts |
| refused reply frames | unchanged: 2 frames, `unknown-mutation` | one buffer for one frame |

Mutation controls. Each must make the named test fail:

1. Drop `now.generation > seen.generation &&`: google `replace_rule`. **Run, caught.**
2. `status_flags` returns the raw flags: `testfd`. **Run, caught.**
3. Leave `O_NONBLOCK` out of the compared flags: `testfd`. **Run, caught.**
4. Put `"PRAGMA auto_vacuum=FULL"` back into `settings`: cache consumer `refused_commit`. This is the base state. **Seen failing.**
5. Move either allocator choice (18, 19) back into its block. This is the base state. **Seen failing.**
6. Remove `"notion"`. This is the base state. **Seen failing.**
7. The existing mutants of every task keep running and must each be killed by their own test.

### Results of the prototype

Complete tasks, run with `--skip-deps` after their builds, exit 0: google-auth, terminal-input, tui-list,
cache-maintenance, git-finalize, apple-read, apple-write, plugin-catalog, node-catalog, storage-soko, hook-intake, http-models,
package-github, pdf-write, service-manifest, packages.

Not complete:

* **catalog-admission**: the task ran up to row 4 and failed there. The acceptance script was then repaired and passed on the same binary. The
  whole task was not repeated.
* **work-handover**: consumer, mutants, `publication` and `processes` passed. The `model` suite did not finish in 20 minutes and was stopped;
  its models and mutant type checks passed, and the replay was running. Its limit is 7200 s. No failure was seen.
* **verify:safety** needs the `origin` remote, which the scratch copy lacks. The shared `odin-safety/check.py` passed.
* The new `testfd` step and the two exact import rules in `mise.toml` were run as commands, not inside their tasks.
* The mutation suites of tui-topics, instance-agents, research-mesh and git-steps were not run. All packages they
  test-build now compile in such a tree.
* The six renamed models outside http-models only passed `quint typecheck`. Their tasks were not run.

## 9. The task `verify:service-manifest`

It exists at `mise.toml:1515-1597` and is already in `[tasks.test]` `depends`. This slice adds no test to it, so it must stay exactly as it is,
with the counts 34, 7, 19 and 8 and `service_reserved_covers_every_shipped_top_level_command` in `cmd_names`:

```toml
[tasks."verify:service-manifest"]
description = "Verify the read-only service catalog: package boundaries, Lean eligibility proof with axiom audit, Quint model and production replay, exact-count native tests of servicemanifest, manifestlocal, serviceapi and the noko service host with fatal bad memory, external consumer, and the real debug and speed noko service CLI and loopback process checks"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
. scripts/check-modes.sh
deps=.agents/skills/odin-package-design/scripts/deps.py
gate=tests/service_manifest/gate.py
work="$RAVEN_RUN_DIR"
# Every child sees one private temporary directory below the run directory.
tmp=$(mktemp -d "$work/tmp.XXXXXXXX")
chmod 700 "$tmp"
export TMPDIR="$tmp" TMP="$tmp" TEMP="$tmp"
# The decision owner imports only the connector catalog. Transport, storage and the CLI stay outside it.
python -B "$deps" odin/servicemanifest --require odin/connectors/catalog --forbid odin/flowapi --forbid odin/runhost --forbid odin/runstore --forbid odin/cmd --forbid odin/aicli --forbid odin/adapter --forbid odin/documentcli --forbid vendor
python -B "$deps" odin/servicemanifest/local --require odin/servicemanifest --forbid odin/flowapi --forbid odin/runhost --forbid odin/runstore --forbid odin/cmd --forbid vendor/odin-graphql
python -B "$deps" odin/serviceapi --require odin/servicemanifest --require vendor/odin-graphql --forbid odin/flowapi --forbid odin/runhost --forbid odin/runstore --forbid odin/cmd
python -B "$deps" tests/service_manifest/consumer --require odin/servicemanifest --forbid odin/flowapi --forbid odin/runhost --forbid vendor
python -B "$deps" odin/cmd/noko --require odin/servicemanifest --require odin/serviceapi --require odin/servicemanifest/local
# Lean proof with an axiom audit against the pinned lean.
lean_root=$(mise where github:leanprover/lean4)
lean=""
for candidate in "$lean_root/.mise-bins/lean" "$lean_root/bin/lean"; do
  if [ -x "$candidate" ]; then
    lean="$candidate"
    break
  fi
done
if [ -z "$lean" ]; then
  echo "pinned lean from github:leanprover/lean4 is not installed or not executable under $lean_root" >&2
  exit 1
fi
.raven/raven lean prove odin/servicemanifest/proofs/ServiceManifest.lean
python -I -B "$gate" axioms "$lean" "$(mktemp -d "$work/service-axioms.XXXXXXXX")"
# Quint model, witnesses, production replay and mutants.
python -B tests/service_manifest/model_check.py
# Native tests, each with an exact nonzero count so a renamed or filtered test cannot pass silently.
cmd_names=main.service_serve_parse_accepts_each_order_and_profile,main.service_serve_parse_refuses_malformed_argv,main.service_discover_root_spelling_is_absolute_and_clean,main.service_discover_root_argv_is_usage_before_any_io,main.service_serve_reserved_names_have_no_repeats,main.service_serve_identify_needs_bearer_host_and_origin,main.service_serve_load_refuses_bad_roots_with_fixed_codes,main.service_reserved_covers_every_shipped_top_level_command
native() {
  label=$1; count=$2; shift 2
  log="$work/native-$label.log"
  odin test "$@" -vet -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$work/native-$label" > "$log" 2>&1 || { cat "$log"; exit 1; }
  cat "$log"
  python -I -B "$gate" count "$log" "$label" "$count"
}
for mode in $check_modes; do
  native "servicemanifest-$mode" 34 odin/servicemanifest -o:"$mode"
  native "manifestlocal-$mode" 7 odin/servicemanifest/local -o:"$mode"
  native "serviceapi-$mode" 19 odin/serviceapi -o:"$mode"
  native "nokoservice-$mode" 8 odin/cmd/noko -vet-packages:main -o:"$mode" -define:ODIN_TEST_NAMES="$cmd_names"
  odin build tests/service_manifest/consumer -vet -vet-packages:main -o:"$mode" -out:"$work/service-consumer-$mode"
  "$work/service-consumer-$mode"
  mkdir "$work/cli-$mode"
  python -IB scripts/noko_artifact.py build -- odin build odin/cmd/noko -vet -vet-packages:main,servicemanifest,manifestlocal,serviceapi -o:"$mode" -out:"$work/cli-$mode/noko"
done
# Real executables over real private fixtures and ephemeral loopback sockets: the checked and optimized builds.
python -B tests/service_manifest/check.py "$work/cli-none/noko" ${check_release:+"$work/cli-speed/noko"}
python -B tests/service_manifest/process_check.py "$work/cli-none/noko" ${check_release:+"$work/cli-speed/noko"}
'''
```

## 10. Implementation instructions

Line numbers are those of the base commit. The prototype patch contains each step, except the
comment of `may_replace` in step 7 and the two documents in step 21.
Apply it, or write the steps by hand, and read every hunk against this list either way.

1. `odin/cmd/noko/service_serve.odin:30`: insert `"notion", ` between `"node", ` and `"package"`.
2. `odin/cmd/noko/events_emit_serve_darwin_test.odin:490`: pass `max_nodes = evs.MAX_RECEIPT_NODES` by name.
3. `odin/cmd/noko/documents_host_darwin_test.odin:1524-1532`: take `held := open_descriptors()` before the `leaf` run and expect the
   same after it; expect `acquired` 0 and `released` 0. Keep `expect_stopped`, the source count and the two `saw` checks.
   Say in the comment that the walk closes its own directory. Leave the product guard at the top of `discover_leaf`.
4. `tests/catalog_admission/acceptance/inputs.py:59`: first assert that `first` has `activationState` `ACTIVE` and an
   `originId` that ends in `/typed`. Then compare the old row with `first` without exactly these two keys.
5. `odin/cache/admission_darwin.odin:842`: remove `"PRAGMA auto_vacuum=FULL"` from `settings`. After the loop and before `BEGIN IMMEDIATE`:
   ```odin
   // The mode is stored in the file, and setting it is a write even when it does
   // not change. A store that already has it opens beside a reader.
   if (query_int(conn.db, "PRAGMA auto_vacuum") or_return) != AUTO_VACUUM_FULL {
   	_ = execute(conn.db, "PRAGMA auto_vacuum=FULL") or_return
   }
   ```
   with a private `AUTO_VACUUM_FULL :: 1`. Do not touch the seed or the test.
6. `odin/pluginexec/local/config_darwin.odin:105` and `odin/nodecatalog/local/load_darwin.odin:43-47`: choose the allocator in
   a local `memory`, then assign `context.allocator = memory` in the scope of the procedure. In `nodecatalog` also
   `context.temp_allocator = memory`.
7. `odin/connectors/google/flow.odin:341`: add `now.generation > seen.generation &&`. In `signin.qnt` add
   `now.gen > seen.gen` to the clause with `held(seen), held(now)`. Extend the comment of `may_replace`: a rewrite is always in a later generation.
8. `odin/connectors/gmailwrite/receipt_darwin_test.odin:312`:
   `context.allocator = row.refuse > 0 ? {flat_refusal, &scan} : context.allocator`.
   `odin/providertransport/launch_darwin_test.odin:1245` and `:1433`:
   `context.allocator = refuse_thread == i + 1 ? REFUSING : old`.
9. Create `odin/testfd` with the procedure of section 4 and two tests: one on a real pipe with the rows of section 8, which must
   first see the raw flags gain `0x10000`, and one that expects -1 for descriptor -1.
10. `odin/connectors/apple/output_darwin_test.odin:100`: use `testfd.status_flags(fd)` for the first element only.
    `odin/storagecli/sys_darwin_test.odin`: use it at all six reads (`187, 215, 229, 236, 272, 288`).
11. `odin/cmd/noko-storage/mapping_test.odin`, `refusing_frames_proc`: count every allocating request as a frame and refuse while
    `s.frames <= s.refuse`. The worker uses this allocator for reply frames only. Correct the comment.
12. `tests/storage_soko/s3/check.sh`: before the build run
    `python3 -B vendor/soko/vendor/odin-http-client/scripts/prepare_tls.py`. It writes only the ignored `.raven` of that client. Correct the usage comment.
13. `odin/workboard/store/store_darwin.odin`: add `stage_number` and use it in `publish` when it is set, else `crypto.rand_bytes`.
    `tests/workhandover/publication/main.odin`, `case_stages`: rows `(planted, counted, want, names asked)` =
    `(0, yes, None, 1)`, `(3, yes, None, 4)`, `(15, yes, None, 16)`, `(16, yes, Busy, 16)`, `(16, no, None, 0)`.
    Set the source only around the one `handover_apply`. Keep every assertion on the image and on the planted names.
14. `tests/git_finalize/check.py:632`: `"workspace"`.
15. `tests/hook_intake/process/check.py:1006`: `SELECT name FROM sqlite_master WHERE name GLOB 'hook_*'` is `[]`.
16. `odin/pkgstore/local/faults_darwin_test.odin`, `fixture_destroy`: set both context allocators to the fixture's arena first.
17. `tests/terminal_input/check.py`: replace the loop by one comparison of `{file: sorted imports}` with
    `{"desk.odin": [], "terminalinput.odin": ["core:unicode", "core:unicode/utf8"]}`.
18. Mutant trees: link `examples` in `tests/tui_list/check.py`, `tests/tui_topics/check.py`, `tests/research_mesh/mutations.py`
    and `tests/git_steps/mutations.py`. In `tests/instance_agents/mutations.py` link `examples` and **copy** `tests`; a link would
    resolve the fixtures' imports to the checkout's `odin/`.
19. Models: rename the bound names `next` in `tests/http_models/Gate.qnt`, `git_step.qnt`, `voice/model.qnt`, `drafts.qnt` and `matrix.qnt`, `to` in
    `matrix.qnt`, the parameter `item` of `input` in `dynamic_wave.qnt`, and the action `select` in `ask.qnt`. Record fields keep their names.
    Proofs: `if_pos` to `ite_eq_left` and `if_neg` to `ite_eq_right` in `Write.lean`, `gmailwrite/proofs/Upload.lean` and
    `workflowconvert/proofs/Report.lean`; in `Write.lean` also "admit work" to "allow work" at 51 and `h` to `_h` at 69. Keep the `grep` in the task.
20. `odin/pdfwrite/tests/oracle.py`: `document(..., blank=False)`; `blank` leaves out the font, the contents and the resources.
    `odin/pdfwrite/tests/check.py:399`: the two refusals and the exact success line of section 8.
21. `mise.toml`:
    * `verify:http-models`, line 2354: `--forbid odin/planhost/cli` in place of `--forbid odin/planhost`, then
      ```sh
      test "$(python -B "$deps" odin/workflowhttp | grep '^odin/planhost')" = odin/planhost
      if grep -nE '^import .*planhost' odin/workflowhttp/*.odin; then exit 1; fi
      ```
    * `verify:package-github`, line 2381: forbid `odin/connectors/github`, `registry` and `auth` in place of `odin/connectors`, then
      ```sh
      test "$(python -B "$deps" odin/pkgstore/local | grep '^odin/connectors' | tr '\n' ' ')" = "odin/connectors/secret odin/connectors/transport "
      if grep -nE '^import .*connectors' odin/pkgstore/local/*.odin; then exit 1; fi
      ```
    * `verify:storage-soko`: after the `storagecli` tests, test `odin/testfd` with the same flags and require `Finished 2 tests`.
    * Change no other task. Update `docs/migration/noko-http-models.md:503` and `docs/migration/noko-package-github.md:94,97,274`: the store
      still imports no connector, but it now reaches the HTTPS transport through plugin steps.
22. Run each task of the gate and report each result as it is: `verify:catalog-admission`, `http-models`, `package-github`, `terminal-input`,
    `apple-read`, `apple-write`, `git-finalize`, `cache-maintenance`, `plugin-catalog`, `tui-list`, `node-catalog`, `google-auth`,
    `storage-soko`, `work-handover`, `hook-intake`, `safety`, `packages`, `service-manifest`; also `verify:pdf-write`. In the
    prototype most tasks took 1.5 to 6 minutes, `package-github` 11 and `work-handover` more than 20. Then run the packages of step 8 and
    the shared safety check with `--base 56b927ccec2d0e3d469f1a8b02c65494cda612bb`.
23. Do not edit `vendor/`, submodule pins or Rust files. Delete no tracked file and no task. No commits.

## 11. Left open

These were found by parsing every model and checking every proof. They are other faults than the ones above and belong to other tasks.

* **Proofs that fail with the pinned Lean**: `odin/connectors/googledocs/proofs/Upload.lean`, `odin/connectors/notion/proofs/Publish.lean`,
  `odin/instancepatch/proofs/Resolve.lean`, `odin/appshell/decide/proofs/Rows.lean`, `odin/eventsserve/proofs/EventsAgents.lean`,
  `odin/flowrun/proofs/DynamicWave.lean`, `odin/stepgrant/proofs/StepGrant.lean`. Whether the statement or only the proof script is wrong was not examined.
* **Models that do not parse**: `odin/appshell/decide/confirm.qnt` uses the keyword `run` and `odin/workflowcall/calls.qnt` the keyword `action` as a name,
  and `odin/webdevice/session.qnt` has a state variable `enabled`. Renaming them changes the trace fields and the replay.
* `odin/pkgstore/local` tests take more than 5 minutes, probably because of the device flush that `noko-p3-units` measured in `runhost`.
* The compiler warning at `odin/cmd/noko/workflow_convert_darwin.odin:704` belongs to `noko-p3-units`.
* Moved paths, help text and counts belong to `noko-p3-harness`.
* **Gekko gaps**: none. **Duplicated between Emaki and Bukko**: none. The slice has no drawing or platform code.
