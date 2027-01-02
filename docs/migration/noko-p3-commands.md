# noko-p3-commands: repair the command checks after the first full build

## Integrated design revision

Base `19c5292016a07fa149ddd601e1698d48c60cb8c2` includes sessions and proofs.
The handover records approval of the original design at `56b927ccec2d0e3d469f1a8b02c65494cda612bb`.
No local review report was present. This revision reconciles the approved rows with the prepared
`noko-p3-commands` design, result and ten-file implementation patch against `54194458`.
None of those ten files changed between preparation base and integration. Reuse those changes after
inspection. The preliminary storage run stopped at nested TLS preparation. No preliminary run or
historical prototype result counts as acceptance here. No program or gate was run for this design update.

Section 1 numbers are original failure IDs. Section 10 numbers are implementation steps.
Implement **1–3, 5, 7, 9, 11–17 and 21** with the refinements below. Step 4 is already stronger.
Keep the merged code for 6, 8, 10 and 18–20. Leave all other mirror work with proofs and events.
Only the files in section 7 are edit targets. Do not apply either patch wholesale.

### Evidence and controls for the outstanding rows

* **Reservation and dispatch (1).** `odin/cmd/noko/main.odin:702` routes `args[1] == "notion"` to
  `notion_main(args[2:])`. The omission is at `service_serve.odin:29`. The service host passes the table at
  `service_serve_darwin.odin:86`. The existing test at `service_serve_test.odin:20–94` derives names from dispatch
  and registry independently, checks coverage in both directions with the explicit legacy exception and
  enforces strict order and budget. Require the literal route as well as membership exactly once. A deletion
  of both the route and reservation must still fail. The Darwin cases at `registration_join_test.odin:117–145`
  currently exercise other names only. Exercise the same real-root fixture with `notion` separately as command
  and alias (compile, Reserved_Alias via `odin/servicemanifest/compile.odin:228–258`) and workflow (source,
  Duplicate, no detail via `source_load.odin:465–483,565`). Require agreement of load, open and host status at
  their respective layers. Preserve the successful collect/gather/tidy control. Use a scratch copy to extend
  the existing named test for these probes since its file is outside the edit list. Keep both service test files outside the committed diff. Removing only the workflow reservation check must fail the workflow case.
* **Event and descriptor checks (2–3).** The parser checks the node budget at `odin/eventsserve/json.odin:212`.
  Argument three at :286 controls nesting. Keep default depth and check the entire largest receipt.
  `workflow_transfer_darwin.odin:131–136` closes the current descriptor on the final clone failure before
  returning -1. The observer never owns that directory. Keep the refusal at the clean trace's acquisition
  index, compare the entire GETFD bitmap at `documents_host_darwin_test.odin:1186`, including the existing
  high-descriptor control, and require no lookup. Omitting that close must fail even with balanced observer counts.
* **Refresh (20).** `odin/connectors/auth/decide.odin:92` checks known login or canonical absence only.
  At `flow.odin:338–341` keep that check first, require equal scopes before either success branch, then allow
  equal state and generation or strictly increasing generation with both states Active or Rejected.
  This closes both the state-change fallback and the unchanged-state shortcut for different scopes.
  No subtraction, no changed login, no rollback. `google.odin:241–246,559–584` reads owned scopes on conflict,
  compares to the original observation, releases the reread and returns Changed without publishing on refusal.
  Retain bounded retries against the fresh observation. `google_test.odin:396–426` already distinguishes
  same-generation state changes from later refresh. Probe same-state changed scopes and decreasing generation
  in the same table in scratch. Removing either guard must fail. `tests/google_auth/check.py:683` must still
  observe generation 2 after refresh and 3 with both grants after sign-in.
  The locked first put at `auth/store_darwin.odin:321–332` observes state, generation and login only.
  Legitimate writes advance generation. A scopes-only external edit preserving all three bypasses the conflict
  hook. Do not claim protection against arbitrary file replacement. Such protection would require a separate change to the locked
  auth observation and a held-sign-in fixture outside this scope. The supported refresh writer preserves
  scopes at `auth/store_darwin.odin:592–626`. A fresh sign-in creates a fresh login at :328–332.
* **Cache (17).** Preserve seed initialization at :328. At :842–846 query the existing connection once,
  propagate read or setting errors before BEGIN and issue the setting only for a non-FULL result. Keep the
  other pragmas, lock and transaction order. Check a fresh seed reads back 1, a FULL reopen beside a reader
  reaches COMMIT and a non-FULL fixture takes the setter path. Do not infer conversion of an existing populated
  NONE database from a successful pragma or add a VACUUM. `tests/cache_maintenance/consumer/retention.odin:354–384`
  requires an active refused commit after writes, empty result, two unchanged reopens and exactly one next sequence
  on retry. For a scratch control count executions of the setter specifically in open_conn,
  requiring zero on FULL and one on INCREMENTAL. Reinstating the unconditional write must fail at the commit probe.
* **Storage controls (13–14,22).** `odin/storage/wire.odin:239–246,345` counts then allocates once.
  `odin/cmd/noko-storage/effect_darwin.odin:119–120,141–148` uses the injected allocator for success and fallback
  replies. Count only the four allocating modes at `mapping_test.odin:193–201`, forward releases unchanged.
  Require one start, one mutation and two frame attempts at :417–420, the uncertainty frame after one refusal, only the slug after two, and the
  read and healthy controls at :432–483. Restoring the size filter must miss the injection and fail.
  `odin/workboard/store/store_darwin.odin:482–491` draws a fresh nonce per exclusive no-follow open.
  Keep 16 attempts, retry EEXIST only. Use separate fixture names for the two 16 rows and reset the counted
  source for each call. Bypassing it must fail the counts and exhaustion case. Keep old image, version,
  symlink and byte checks at `tests/workhandover/publication/main.odin:471–515`. Exercise the new testfd helper
  independently. Wire it into the storage task in step 21.

### Inherited fixes and integration work

* **Already present.** Step 4 at `tests/catalog_admission/acceptance/inputs.py:59–65` additionally checks
  both live heads share an origin. Keep all of it. Adding either head field to history or dropping any other
  field must fail. Step 10 is superseded by `odin/connectors/apple/output_darwin_test.odin:97–105` and
  `odin/storagecli/sys_darwin_test.odin:179–234,277–293`. They mask only the kernel write marker where needed
  and retain stricter comparisons elsewhere. Preserve signal and restoration assertions. Do not substitute
  the helper there. Verify inherited behavior through the Apple, storage and catalog tasks.
* **Prerequisites.** Do not take steps 6, 8, 18–20 from the patch. Sessions and proofs own the allocator,
  mirror, PDF, Lean and Quint repairs, including `tests/http_models/Gate.qnt:48,68,80,100` and
  `tests/tui_list/check.py:98–101`. Instance, Git step and research mirrors stay with proofs/events.
  Check actual fault hits at `odin/pluginexec/local/local_darwin_test.odin:201–213` through the healthy
  termination beyond eight allocations, zero launches and zero fetch on refusal. Require targeted hits at
  `odin/nodecatalog/local/local_darwin_test.odin:109,169,238`, OOM, no partial rows, descriptor restoration
  and healthy runs. Reverting each allocator scope separately must fail for its own missed injection.
* **Model integration.** Mirror both scope and generation guards in `signin.qnt:63–74`, including equal
  scopes for absence. Add fixed counterexamples to `safe` at :245 for changed state, changed scopes and
  rollback plus a true later held refresh. These pairs need not occur in reachable traces. Keep the store
  rule at :131, all witnesses, seeded traces, invariants, replay and blind-store violation required by
  `tests/google_auth/check.py:1215–1255`. Replay checks observable transitions. It cannot replace the
  native predicate table. Keep independent negative controls for each guard.
* **Remaining checks.** Complete steps 12, 14–17 and 21 here. At `tests/storage_soko/s3/check.sh:25–29`
  propagate preparation and build failures explicitly even in the logged shell group followed by `||`.
  The dependency pins are `vendor/soko@10d55f2f41fc92ea4d7319364c2d5d9b7e1368f5` and
  `vendor/soko/vendor/odin-http-client@e64095d87fb43f5642bc0607861406c34e67dc46`.
  The missing preparation belongs to Noko. No dependency edit or repin. Verify from absent generated TLS
  through nested client compilation and the loopback fixture. For step 15, `odin/eventstore/hook_darwin.odin:317–345`
  requires ownership before migration. Keep 409 and pending replay bytes at `check.py:998–1006`.
  Any hook schema object, even an empty table, fails. For step 16, `faults_darwin_test.odin:97` calls
  `source_darwin.odin:95` to remove owned stages before arena destruction. The cleanup path through `fs_darwin.odin:438–439,375–385`
  calls `list_dir` at :220. Its dynamic array and cloned names at :228–238 rely on arena release.
  With the test runner allocator those allocations leak. Preserve the final heap free of the fixture. Require fatal-memory tests to fail on reversal. Step 17 at
  `tests/terminal_input/check.py:90–91` must reject an extra file or import, including an import in desk.
  `odin/terminalinput/desk.odin:4` is self-contained. Only `terminalinput.odin:9–10` imports Unicode.
  Retain the transitive bans and both public and private probes.
* **Exact boundaries.** At `mise.toml:2351,2378` use step 21. The actual imports are
  `workflowhttp/decide.odin:7 → flowrun/core.odin:7 → flowcore/dynamic.odin:8 → flowgraph/read_view.odin:12 → planhost`
  and `pkgstore/local/run_darwin.odin:12 → runhost/plugin_host_darwin.odin:12 → pluginexec/local/https_darwin.odin:12 → connectors/transport/transport.odin:15 → connectors/secret`
  under `odin/`. Capture successful compiler dependency output before filtering. Compare complete sets by
  path component. Reject direct imports using resolved package paths including aliases, whitespace and
  relative spellings. A bare grep alone is insufficient. In private mirrored trees require the clean case,
  then compilable direct imports of planhost and transport to fail the direct rule, and indirect imports
  of planhost/cli and connectors/auth through an intermediate package to fail the transitive rule.
  Require matching forbidden paths and gate diagnostics, never count compile failure as detection.
  Keep all other bans, required packages and exact counts. Confine task changes to the three section 10
  tasks and update both named boundary documents.


### Integration details

* **Google (20).** Compare the original observation throughout retries. Use identical native scope strings
  and equality of the model's scope sets. In scratch extend the existing native table, without adding a test
  name. For a known active login at generation 3, accept unchanged and later held states at 4. Refuse
  rejection at 3, active at 2, different scopes at 3 or 4, changed identity and later revocation.
  Use those independent constants in the model as well. Mutate each guard separately in Odin and Quint.
  The changed-state row kills a non-strict comparison, the rollback row kills inequality alone, and
  same-state scope drift kills a scope check confined to refresh. Refusing all later writes must break
  the refresh witness. Keep all 13 witness files and 20 seed traces. Preserve a failing ITF and seed
  under `.raven` for replay and minimization if a trace diverges.
* **Git and hook ownership (16, 23).** The fixture at `tests/git_finalize/check.py:629–632` symlinks
  the target to main. With a born HEAD, `odin/runhost/gitfinal_repo_darwin.odin:305–322` requires
  a present direct target distinct from the checked-out file. Layout failure returns Workspace at
  `gitfinal_darwin.odin:630` before tip observation at :637. Keep exit 1, empty stdout, P and all checkout
  checks. Accepting the link or returning unknown here must fail. At `odin/eventstore/hook_darwin.odin:555–562`
  a collision returns before hook migration. Counting rows presupposes creation. An empty hook table
  planted after refusal must fail the new schema assertion even when replay still succeeds.
* **Merged controls (4, 6, 10–13, 18–19, 21).** `catalog_response.odin:174–181` guards both fields
  with `d.current`. Preserve the complete historical equality and export checks. Keep the procedure-level
  allocator assignments in `pluginexec/local/config_darwin.odin:106` and `nodecatalog/local/load_darwin.odin:43–46`.
  Keep the renamed Gate bindings, `tests/tui_list/check.py:101` examples link and all PDF proof audits.
  At `odin/pdfwrite/tests/check.py:398–413` both text inputs and the merge must refuse with the exact
  diagnostic. All three plain documents must validate with counts 3, 2 and 5. Preserve text extraction order.
* **Failure isolation.** Run each negative probe against a private copy with the same named runner task
  as its clean control. Change only the target condition. Demand a successful build and the intended
  assertion or boundary diagnostic. For the TLS steps separately force preparation and compilation to
  return distinct nonzero statuses with an old binary present. Neither failure may launch the fixture.
  For the helper require a successful raw GETFL without the marker before writing and its exact transition
  afterward. A failed GETFL cannot serve as a matching baseline. Keep the counted publication callback
  synchronous, single-threaded and cleared immediately after use. No production caller sets it.

## 1. Original verdicts (H marks a failure hidden by an earlier stop)

"Product" means the program was wrong and the named test stays as it is. "Check" means the test was wrong.

| # | Task | Where | Wrong side | Caused by |
| --- | --- | --- | --- | --- |
| 1 | service-manifest, catalog-admission | `odin/cmd/noko/service_serve.odin:29` does not reserve `notion` | **product** | `b305d63` added the command |
| 2 | catalog-admission | `odin/cmd/noko/events_emit_serve_darwin_test.odin:490` passes a node limit as the depth | check | `db4ef44` added `max_nodes` |
| 3 | catalog-admission | `odin/cmd/noko/documents_host_darwin_test.odin:1531` expects a parent that is never handed over | check | written in `abe802c`, behaviour changed in `d91ddef` |
| 4 H | catalog-admission | `tests/catalog_admission/acceptance/inputs.py:59` expects head-only fields on an old row | check | `e5290d0` test, `a89b738` fields |
| 5 | http-models | `mise.toml:2351` forbids the pure `odin/planhost` | check | rule `c74a1cd`, path since `3b43668`, `ef81a12` |
| 6 H | http-models | `tests/http_models/Gate.qnt` redefines the Quint built-in `next` | check | `c74a1cd` and later batches |
| 7 | package-github | `mise.toml:2378` forbids all of `odin/connectors` | check | path since `2ea4866`, `7b2e026`, `f70fc47` |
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

### Related cases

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
   still requests FULL before BEGIN.
4. An allocator given through a test seam is the one that every later request of that procedure uses. Without a seam nothing changes.
5. Stage names in a workboard store are random unless a test sets the source. No command sets it.
6. Two flag values compare equal only if the access mode and each of `O_NONBLOCK`, `O_APPEND`, `O_ASYNC`, `O_SYNC` and `O_DSYNC` agree.
7. No assertion is removed, no accepted set is widened, no case is skipped and no limit is raised.

## 4. Package boundaries and API

One new test-support package. Its own tests exercise it. The merged flag comparisons stay in place.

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

* 18 and 19 use conditional expressions to assign `context.allocator` in the scope of the procedure. The arena
  still owns everything and is destroyed by the same `defer`.
* 17: a failed read of `PRAGMA auto_vacuum` propagates its own error before any mode write or BEGIN.
* 22: `stage_number` holds a procedure and no data, so there is no lifetime to manage. The 16 tries and `.Busy` stay.
* 8: a deferred call uses the context that was current at its `defer` statement. `fixture_destroy` therefore sets the
  fixture's own arena before it removes the tree and destroys that arena afterwards.
* There are no new threads, handles or foreign callbacks. Retain the shared safety gate.

## 6. Lean and Quint

Only the Google predicate and fixed checks in `safe` change. Retain every trace field, action, witness,
invariant, replay, Lean theorem, audit and mutant. The bounded model checks decisions and transitions.
Native tests cover the store lock, actual file contents and credential ownership.

## 7. Files

This design is the sole design-stage edit. Implementation targets follow.

* `mise.toml`
* `odin/cache/admission_darwin.odin`
* `odin/cmd/noko-storage/mapping_test.odin`
* `odin/cmd/noko/documents_host_darwin_test.odin`
* `odin/cmd/noko/events_emit_serve_darwin_test.odin`
* `odin/cmd/noko/service_serve.odin`
* `odin/connectors/google/flow.odin`
* `odin/connectors/google/signin.qnt`
* `odin/pkgstore/local/faults_darwin_test.odin`
* `odin/testfd/testfd_darwin.odin`
* `odin/testfd/testfd_darwin_test.odin`
* `odin/workboard/store/store_darwin.odin`
* `tests/git_finalize/check.py`
* `tests/hook_intake/process/check.py`
* `tests/storage_soko/s3/check.sh`
* `tests/terminal_input/check.py`
* `tests/workhandover/publication/main.odin`
* `docs/migration/noko-http-models.md`
* `docs/migration/noko-package-github.md`

## 8. Acceptance

| Check | Expected | Where the expectation comes from |
| --- | --- | --- |
| `service_reserved_covers_every_shipped_top_level_command`, `service_reservations_join_every_shipped_route` | unchanged | scan of `main.odin` |
| largest payload that is read back | unchanged assertions, limit passed as `max_nodes` | signature in `odin/eventsserve/json.odin:286` |
| failed leaf copy | acquired 0, released 0, equal open descriptors | `F_GETFD` over the descriptor table, not the observer |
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

1. Remove the strict generation guard: google `replace_rule`.
2. `status_flags` returns the raw flags: `testfd`.
3. Leave `O_NONBLOCK` out of the compared flags: `testfd`.
4. Put `"PRAGMA auto_vacuum=FULL"` back into `settings`: cache consumer `refused_commit`.
5. Move either allocator choice (18, 19) back into its block.
6. Remove `"notion"`.
7. The existing mutants of every task keep running and must each be killed by their own test.

### Historical results from the original prototype only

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

## 9. Service manifest

Keep the current task unchanged, including the command selection and all exact counts. The named
coverage test at `odin/cmd/noko/service_serve_test.odin:88–93` calls the Darwin root cases.
Use that selection to exercise the three additional scratch cases above.

## 10. Implementation instructions

Line references use the integrated base. Preserve the numbered gaps for comparison with the original patch.

1. `odin/cmd/noko/service_serve.odin:29`: insert `"notion", ` between `"node", ` and `"package"`.
2. `odin/cmd/noko/events_emit_serve_darwin_test.odin:490`: pass `max_nodes = evs.MAX_RECEIPT_NODES` by name.
3. `odin/cmd/noko/documents_host_darwin_test.odin:1524-1532`: take `held := open_descriptors()` before the `leaf` run and expect the
   same after it; expect `acquired` 0 and `released` 0. Keep `expect_stopped`, the source count and the two `saw` checks.
   Say in the comment that the walk closes its own directory. Leave the product guard at the top of `discover_leaf`.
5. `odin/cache/admission_darwin.odin:842`: remove `"PRAGMA auto_vacuum=FULL"` from `settings`. After the loop and before `BEGIN IMMEDIATE`:
   ```odin
   // The mode is stored in the file, and setting it is a write even when it does
   // not change. A store that already has it opens beside a reader.
   if (query_int(conn.db, "PRAGMA auto_vacuum") or_return) != AUTO_VACUUM_FULL {
   	_ = execute(conn.db, "PRAGMA auto_vacuum=FULL") or_return
   }
   ```
   with a private `AUTO_VACUUM_FULL :: 1`. Do not touch the seed or the test.
7. At `odin/connectors/google/flow.odin:338–341` and `signin.qnt:63–74,245` implement the complete
   identity, scope and generation predicate and fixed checks above. Document the strict generation rule.
9. Create `odin/testfd` with the procedure of section 4 and two tests: one on a real pipe with the rows of section 8, which must
   first see the raw flags gain `0x10000`, and one that expects -1 for descriptor -1.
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
21. Limit `mise.toml` to these task bodies. Preserve all existing unrelated flags, requirements,
    proof and replay commands, negative controls and counts.

    * In `verify:http-models` at :2351 replace the broad ban with a ban on `odin/planhost/cli`.
      The entire planhost subtree in the exported package list must equal {`odin/planhost`}.
      No direct workflowhttp import into that subtree is permitted.
    * In `verify:package-github` at :2378 replace the broad store ban with bans on
      `odin/connectors/github`, `odin/connectors/registry` and `odin/connectors/auth`.
      Require the entire connector set to equal {`odin/connectors/secret`, `odin/connectors/transport`}.
      Forbid every direct store import into connectors. Keep the renameexcl requirement and all
      separate registry, archive and connector rules.
    * In both tasks save the existing deps.py invocation's stdout to a run-local file, print it on
      success or failure and propagate its exit before any filtering. Use inline Python for the exact
      sets and direct checks. Resolve imports relative to each source directory, scan all entry
      package Odin files, handle aliases and comments and fail closed on unparsed import syntax.
      Compare resolved paths with directory containment. Run the same logic on the positive and
      planted cases above. Include a missing required member and an extra descendant to test equality
      independently of the explicit bans. Update `docs/migration/noko-http-models.md:503` and
      `docs/migration/noko-package-github.md:94,97,274` with the paths and both rules.
    * In `verify:storage-soko` after :3104 test `odin/testfd` with the current mode, vet for testfd,
      fatal bad memory, one thread and its own output path. Feed complete output and actual status
      to `scripts/test_completion.py` with expected count 2. Keep the 23 CLI and 30 worker checks.
      For step 12 chain nested preparation, build and fixture with shell AND inside the logged group,
      capturing the first failure in the existing status handler. Preserve the complete inner log.

## 11. Verification on the implementation commit

Use the foreground runner for every gate, including scratch controls. For a single probe use the
same command below with a unique report path and just its owning task. Resolve
`root=$(python3 -B scripts/odin_paths.py)` before changing HOME, use `mktemp -d "$root/run.XXXXXXXX"`
for private TMPDIR, TMP and TEMP and clean only that run on exit. Keep binaries, traces and logs
under Raven placement. Use the runner's private homes, offline fixtures, no visible UI, no real
credentials and no release override. Take modes from the repository. Use Odin check for vetting
and type checking. Build only for execution, linking, artifacts or compiler dependency export.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/commands-integration.json \
  verify:apple-read verify:apple-write verify:cache-maintenance verify:catalog-admission \
  verify:catalog-lifecycle verify:documents-host verify:git-finalize verify:google-auth \
  verify:graphql-catalog-roots verify:hook-intake verify:http-models verify:node-catalog \
  verify:package-github verify:plugin-catalog verify:plugin-exec-acquire verify:plugin-steps \
  verify:service-manifest verify:storage-soko verify:terminal-input verify:tui-list \
  verify:work-handover verify:workflow-activation verify:workflow-consolidation verify:pdf-write \
  verify:discovery verify:events-emit-serve verify:safety verify:packages \
  verify:check-modes
```

Retain the finished JSON report with commit, dirty flag, runnerExit, and each task's numeric exit
and full log path, including builds.log for shared preparation. Archive the nested S3 log before
another run overwrites it. Record the terminal exit and mutation diagnostics with each report.
Use distinct report paths for probes. Blocked, timed out, incomplete or missing results remain open.
Require all 29 gates and independent implementation review on the same clean commit.
