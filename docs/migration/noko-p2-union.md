# noko-p2-union: bring the phase 2 groups together

This slice merges four accepted group commits into `integration/noko-p2-union` and then closes the handoffs that
waited only for the other side. Nothing is built in this phase. Checks are type checks and source checks.

| Name | Commit | Role |
| --- | --- | --- |
| base | `a5c191f9db5646c6e07c6100a82a18a161b3fe42` | app, google, documents, engine |
| library | `97db375` | merge 1; it descends from an earlier System state, `b4f53a6` |
| system | `2f49684` | merge 2 |
| connect | `473bf6f` | merge 3 |
| services | `c896487` | merge 4 |

DESIGN performed all four merges in a private clone and type checked the result. The resolved files are in the notes
under `reference/`; `reference/README.md` explains them. Line numbers below are for the merged tree unless a commit is named.

## 1. Gap and outcome

### Verified gap

| Gap at the base | Where |
| --- | --- |
| The library, system, connect and services work is absent | `git merge-base --is-ancestor` fails for all four commits |
| A worker command can reach a host that replaced the one on screen | `odin/appscreens/settings/store_darwin.odin:72` calls `workers_send`; the comment above `change_workers` in `reader.odin` admits it |
| A color change can land in another catalog between the check and the write | `odin/appscreens/settings/reader.odin:245` to `:266`, `store_darwin.odin:60` |
| The app installs through `validate` and then reads the tree again | `odin/appscreens/flows/store_darwin.odin`, `install_package`: `Services` has no `snapshot` and no `verified` |
| The app installs the first registry match of a name, not the shown source | same procedure calls `pkglocal.run`; `Package` in `flows.odin:46` has no registry or root |
| Stop can cancel another run that reuses a session number | `odin/appscreens/instances/store_darwin.odin:240` and `odin/cmd/noko/instance_execution_darwin.odin:325` call `pinned_cancel` without pins |
| The package command opens GitHub through the entry with a test parameter | `odin/cmd/noko/package_store_darwin.odin:246` |

### User journey

1. A user copies or converts a workflow, serves events or runs the specialist. Every repair of every group is active in one binary.
2. In **Settings** the user presses Start for the workers. If the host was restarted since the buttons were drawn, nothing is sent. The note reads "The settings changed. Look again and repeat."
3. In **Settings** the user picks a web console color. If the active profile was replaced meanwhile, nothing is written and the same note appears.
4. In **Workflows** the user installs an offered package. The app installs from the registry and folder that were listed, or refuses with "package offer changed since it was shown".
5. In **Instances** the user stops a run. Only a run with the selected definition and instance is cancelled.

## 2. Invariants

* **U1.** Every hunk of each merged commit is present, or section 4 names its replacement.
* **U2.** No test, assertion or named control is lost. A test inventory is the union. A changed expectation is named in section 4.
* **U3.** Where two sides repaired one defect, the stricter repair stays and section 4 says which.
* **U4.** A worker command is sent at most once, and only to the host whose observation was on screen.
* **U5.** A color is written only to the profile generation, catalog revision and settings revision that were on screen.
* **U6.** An install commits only the offer whose registry, root, directory, kind, name and version were listed. The click never looks up a new one.
* **U7.** A cancel request names the selected revision and instance.
* **U8.** A refusal changes nothing: no command, no write, no lock file or tree change.

## 3. Package boundaries and public API

No package is added and no import direction changes. `appscreens/settings` already imports `webhost` and `localconfig`;
`appscreens/flows` already imports `pkgcli` and `pkgstore/local`.

One procedure is new, in `odin/pkgcli/offer_darwin.odin`. `find_offer` reads every root twice for one name, so calling it
for a listing of up to 2,048 names would cost thousands of index reads. The batch form costs two samples in total.

```odin
// Every distinct identity that the configured roots offer, in the order they are read. query.name "" means
// every name. Two samples must agree. .Missing: both samples read no usable root, or no match, and no offers.
// The offers are released with offers_destroy.
find_offers :: proc(query: Offer_Query, cwd, home: string, allocator := context.allocator) -> (offers: []Offer, status: Offer_Status)
offers_destroy :: proc(offers: []Offer, allocator := context.allocator)
```

`.Ambiguous` is never returned by `find_offers`: the caller sees both identities. `find_offer` keeps its signature and results,
`.Unreadable` without a usable root included. The two differ there on purpose: a listing without registries is empty, as `package search` in the screen is today.

Changed signatures inside the screens:

```odin
// odin/appscreens/settings, Store
color:   proc(user: rawptr, home: string, seen: lc.Observed_Selection, color: lc.Color) -> lc.Reason,
command: proc(user: rawptr, home: string, s: ^webhost.Workers_Session, c: webhost.Workers_Command, seen: webhost.Workers_Observation) -> webhost.Workers_Fault,

// odin/appscreens/flows, Store
offers:  proc(user: rawptr, a: mem.Allocator) -> (offers: []pkgcli.Offer, problem: string),
install: proc(user: rawptr, offer: pkgcli.Offer, a: mem.Allocator) -> (json, warning, problem: string, unknown: bool),
```

APIs of the merge that the handoffs use, all unchanged: `webhost.workers_observation`, `webhost.workers_send_bound`,
`localconfig.set_observed_appearance`, `pkgcli.snapshot`, `pkgcli.verified_scope`, `pkgstore_local.install_observed`,
`runhost.pinned_cancel_checked`, `connector_github.open_public`.

## 4. Conflicting hunks and their results

"Ours" is the branch before the merge, "theirs" the merged commit. Hunks are numbered in file order in
`reference/<merge>/remerge.diff`.

### 4.1 Merge 1, library (3 files)

These conflicts are documents against system, whose earlier batches library contains.

| File, hunk | Ours (documents) | Theirs (system) | Result |
| --- | --- | --- | --- |
| `mise.toml` `verify:workflow-copy` depends | adds `verify:documents-host` | adds the build prerequisites of the native test | Union: `["noko:raven", "verify:packages", "verify:documents-host", "build:hako-sqlite", "build:http-tls"]` |
| same task, run | three commands for `report.qnt` | loop over the modes that runs `main.workflow_copy_cleanup_failures_are_diagnosed_once` and requires `Finished 1 test` | Both, documents' first; `. scripts/check-modes.sh` stays before the loop |
| `workflow_convert_darwin.odin`, all hunks | publication moved to `workflow_convert_publish_darwin.odin`: `Convert_Io`, custody check, preallocated plan, identity checks | `publish()` stages in a private directory and reports what it left | Ours. **Same defect; documents is stricter**: it refuses a shared destination and proves the identity of what it publishes. Replacement of `publish`: `Convert_Io` and its publisher. `private_stage_darwin.odin` stays for transfer |
| `workflow_copy_darwin.odin`, all hunks | `Copy_Steps`, `copy_complete`: the owner closes before output | `Copy_Host` seam, `workflow_copy_run(word, args, host)`, three-state close, checked folder release | One implementation, see below. **Same defect; system's outcome is stricter** |

The copy command keeps documents' steps and system's outcome:

* `Copy_Steps.close: proc(ctx) -> catalog.Close_State`; `Copy_Steps.close_root: proc(ctx) -> bool`.
* `Copy_Outcome.unclean: bool` replaces `unfinished` and `unclosed`.
* A `.Retained` owner keeps both folders open and `copy_held` returns early.
* A published copy with unclean cleanup prints only `published X but catalog cleanup failed` to stderr, nothing to stdout, and ends 1. Every other result keeps its diagnosis and adds `catalog cleanup failed`.

This is the contract in `docs/migration/noko-workflow-new-and-checkout.md:74`.

Changed expectations in `documents_host_darwin_test.odin`, `documents_copy_closes_the_owner_before_output`:

| Row | New expectation |
| --- | --- |
| finish fails, close fails | stderr `published /dest/bundle but catalog cleanup failed\n`, stdout empty |
| retained owner | no folder is released: `held` 2, `root_closes` 0 |
| new: close unclean, folder release fails | the same diagnosis once |
| new: destination exists and release fails | `destination already exists; use --overwrite\ncatalog cleanup failed\n` |
| new: open fails and release fails | `catalog\ncatalog cleanup failed\n` |

System's `workflow_transfer_darwin_test.odin` is unchanged.

### 4.2 Merge 2, system

No textual conflict. Do not edit anything in this merge.

### 4.3 Merge 3, connect (`mise.toml`, 2 hunks)

Both hunks are the same package row list with a different count on each side. Result in both: `notion:27 registry:2 transport:7`.
The S3 count 12 to 15 merges by itself.

### 4.4 Merge 4, services (12 files)

| File, hunk | Ours (system, app) | Theirs (services) | Result |
| --- | --- | --- | --- |
| `mise.toml` `verify:specialist-serve` | completion source check and 11 named tests through `scripts/test_completion.py 11` | `seam_guard.py`, one binary per mode, rows `2:$preflight` and `11:$pass` through `private_fixture.py` | Both blocks, unchanged |
| `mise.toml` `verify:app-instances`, client list | `python -B tests/app_instances/webhost_client_test.py` | an inline list with a fifth client test | Ours. Replacement of the inline name: `workers_client_bound_send` in `NAMES` of `tests/app_instances/webhost_client.py`, and five tests in `webhost_client_test.py`; the missing-name case expects 4 |
| `mise.toml` same task, rows | `fence:6 instances:26 settings:21` through `harness.py first-run` | older rows | Ours; section 7 raises counts |
| `odin/localweb/check.py` | base inventory | adds `workers_client_bound_send` | Theirs, which is the union |
| `events_agents_darwin.odin`, 2 hunks | system's request writer | `evs.writer(allocator, evs.MAX_AGENT_REQUEST_BYTES)` and `if body.failed` | Theirs: bounded |
| `events_dispatch_darwin.odin` | returns `session` and `ran`; checks local session and room before the run | a later `local_id` block, two `ees_launch_room` calls | Ours. Replacements: `ees_local_session`, `ees_local_room`; `ees_launch` asks for room once |
| `events_schedule_darwin.odin` | passes the guard; list of settled results | `.Contended` | Both |
| `events_receipts_darwin.odin`, all hunks | allocation guard, faults, detailed `Ees_Done`, append recovery states, exact room | bounded lock wait, launch points and stop checks, `stand_in`, one reservation | Union, see below |
| `events_emit_serve_darwin.odin`, all hunks | `fault`, `ees_bind_config` in `events_config_darwin.odin` | `stand_in`, `ees_load_events`, `out.failed`, `.Contended`, close on load failure | Union. **Same defect in the loader; system's `ees_bind_config` is stricter** and replaces `ees_load_events`. The failure test is `out.failed \|\| guard.failures != failures` |
| `specialist_exec_darwin.odin`, all hunks | pass file, latched decode, `spec_serve_decide` | `Spec_Preflight`, fatal and refused kept apart, broken lease ends the pass | System's structure with services' semantics, see below |
| `specialist_exec_darwin_test.odin` | 11 tests | 2 tests | 13 tests, see below |
| `events_agents_darwin_test.odin`, `events_emit_serve_darwin_test.odin`, `events_schedule_darwin_test.odin` | 2, 7 and 3 tests | 12, 4 and 7 tests | 12, 10 and 7 tests by name union. `tests/events_agents/check.py` requires exactly 12 in the first |

**Event receipts.** `EES_MAX_LOG` is `evs.MAX_LOG_BYTES`. The exact signatures are in the reference file. Decisions:

* `ees_launch` runs in this order: stop check, room, reap and slot, number, `.Reserved`, stop check, render, `.Prepared`, stop check, write, `.Published`, spawn, correction.
* **Same defect, log overflow: system's exact room check is stricter** than services' `receipt_line_bound`. The bound stays in `odin/eventsserve/event.odin:296` with its test and is listed in `open-handoffs.md`.
* **Same defect, unreadable log: services' node allowance is stricter.** The guard limit is `evs.MAX_RECEIPT_NODES - EES_ROW_NODES`, where `EES_ROW_NODES` is `evs.ENVELOPE_NODES + evs.RECEIPT_NODES`, 4 + 8 = 12.
* A refused allocation while a line is rendered returns `.Memory`, not `.Log_Failed`, as long as no workflow ran.

**Specialist.**

* One collector, `spec_collect`, replaces `spec_collect_work`. It reserves the whole list before the first preflight. **Services is stricter**: system grew the list by eight.
* `spec_matrix_jobs` replaces `spec_matrix_pass`. A fatal preflight sends nothing. **Services is stricter**: system still delivered. `docs/migration/noko-matrix.md:618` must say so.
* `Spec_Live.broken` is set by a failed renewal or `end == .Broken`. `spec_queued_pass` returns `(reason, broken)`.
* The scenario keeps `spec_real_path` with the job probe, system's `spec_scenario_decode`, and services' refusal of an empty `cursor_key`.

**Replaced test expectations.** Every other assertion is unchanged.

| Test or helper | Was | Is, and why |
| --- | --- | --- |
| `queued_work_storage_failures…` | one granted block gives 8 rows | 0 grants: nothing compiled, fatal. 1 grant: all 12. One reservation |
| `queued_work_refusals…` | `complete` | `!fatal` |
| `strict_serve_dispatches_nothing…` | rows per growth step | `{0,"",0,1} {1,"i",9,1} {1,"",12,0}`; the ninth preflight fails after eight plans |
| refused allocations in the event tests | `.Log_Failed` | `.Memory` |
| full log | `.Log_Failed` | `.Full` |
| `ees_log_append` | `bool` | `.Ok` or `.Full` |
| `retained` in the log test | true possible | false; `failed_correction_keeps_the_dispatch` covers `.Uncorrected` |
| largest payload | 65,523 | 65,535, parsed with `evs.MAX_RECEIPT_NODES` |
| HTTP body one node too large | 413 | 400 `bad_request` and no new line, since the intake parser refuses it first. The code `payload_too_large` is asserted directly on `ees_done_reason(.Too_Large)` |
| helpers | two `Ees_Refusing` | one, services' superset; `at` is `fail_at`, `count` is `calls` |

### 4.5 Conflicts git cannot see

| Kind | Found | Result |
| --- | --- | --- |
| Changed procedure, new caller | `ees_log_open`, `ees_launch` and `ees_process` gained `guard`; services added callers | Callers pass the guard of their run |
| Changed procedure, new caller | `spec_prepare` has a third result | The mock pass ignores it by name |
| Changed declaration, new user | Engine put `runhost.standalone_after_execute` and `_ctx` under `when ODIN_TEST` and added `host.Hooks.after_execute`; System added cleanup and assertions on the globals in `tests/single_node_execution/native/host_test.odin`, which has no `#+test` tag | The native test passes `host.Hooks.after_execute` and is tagged `#+test`. System's assertions stay. The globals stay for Engine's own test |
| Two helpers for one purpose | config loader, work collector, matrix pass, refusing allocator, log room | One each, named above |
| Two helpers for one purpose | GitHub `open` and `open_public` | Production moves to `open_public`, section 5.6 |
| Inventory changed on both sides | web client tests, event tests, plugin tests | Union. `tests/plugin_catalog/check.py:715` names all 11 `pluginexec/local` tests |
| Count older than the tests | `verify:app-workflows` says `appscreens/flows:30`; the package declares 31, already at the base | Section 7 corrects it |
| Count held outside `mise.toml` | `pkgcli:7` in `tests/local_package_contracts/gate.sh:55` and `tests/package_lifecycle/gate.sh:32`; right after the merges, wrong after the new test of 5.4 | Section 7 sets both to 8 |
| Package copied by a check that imports a new one | none: no copied package gained an import | Nothing to do |
| Task dependencies edited on both sides | `verify:workflow-copy` | Union, section 4.1 |
| Files both sides touched that merged by themselves | `default_run_darwin.odin`, `odin/meshserve/serve_darwin.odin`, `odin/pluginexec/local/step_darwin.odin` and its test, `tests/events_emit_serve/check.py`, `noko-app-instances.md`, `noko-matrix.md`, `noko-workflow-convert.md`, `noko-workflow-new-and-checkout.md` | Read; both sides' changes are present |

Declared tests: base 6,251, library 5,892, system 5,913, connect 5,797, services 5,864, merged 6,569. No name is lost.

## 5. Handoffs

### 5.1 REQ-services-04: worker commands are bound to the shown host

* `Served` gains `observation: webhost.Workers_Observation`; `observe_served` fills it with `webhost.workers_observation(&r.session)`. A session is fetched again only when it is absent or stale, so an idle screen does not change its stamp.
* `send` passes `r.served.observation`, read before the call, and `store_darwin.odin` calls `workers_send_bound`.
* `.Refused` maps to `Code.Stale`, no longer `Not_Allowed`. `Not_Enabled` and `Read_Only` stay `Not_Allowed`. The command is never repeated; the next read gives a new stamp and the user clicks again.
* Rewrite the comment above `change_workers`: the host can no longer be replaced inside `send`.

### 5.2 REQ-system-02: a color names the observed profile

* `store_darwin.odin` `color` resolves `screenprofiles.root(home, buf[:])`, returns `.Unsafe` when that fails, and calls `lc.set_observed_appearance(root, seen, color)`.
* `change_color` keeps its key check, its fresh `observe` and all its comparisons. It then passes `{catalog_revision = r.last.catalog_revision, active = name, generation = r.target.generation, settings_revision = r.last.settings_revision}`. `active` borrows from `r.last` for the call.
* Results: `.None` Done; `.Stale`, `.Bad_Profile`, `.Missing` Stale; `.Busy` Busy; `.Uncertain` Uncertain; everything else, `.Unsafe` included, Failed.

### 5.3 REQ-system-01: one sample for validation and content

`install_package` sets `snapshot` and `verified` besides `validate` and `verify_scope`. They follow
`odin/cmd/noko/package_store_darwin.odin`, `package_snapshot_service` and `package_verified_service`:

* `snapshot_service` calls `pkgcli.snapshot(path, n.real)`. Before it returns it applies the `offer_matches` check of `validate_service`, with the same refusal text.
* `verified_service` calls `pkgcli.verified_scope(scope, n.real, n.real)`.
* Every refusal goes through `refused`, so an error never has an empty text. A refused `make` is "out of memory".
* `github` stays nil: the screen installs from local registries only.

### 5.4 REQ-system-03: the shown offer is the installed one

1. **Listing.** `read_listing(.Offered)` calls `Store.offers` right after `Store.packages`. A problem fails the part and keeps the old rows, as a failed listing does today.
2. **Production.** `offers` calls `pkgcli.find_offers({user_scope = true}, n.real, n.real, a)`. `.Missing` is an empty list. `.Memory` is `NO_MEMORY`. `.Unreadable` is `CANNOT_READ_PACKAGES`.
3. **Join.** `Listed` and `Package` gain `registry, root: string` and `typed: bool`. A listed row takes them when exactly one offer has its name, version, directory and kind. Compare full strings. Sort the offers by name in scratch and walk both sorted lists once; do not scan all offers per row.
4. **No match, or two.** The row has `typed = false`. In `merge_listings` an offered workflow without a typed offer is `.Ambiguous`, which cannot be installed. This is stricter than today for two roots with the same registry ID and folder.
5. **Identity.** `same_listed` compares the new fields through `!=`. `offer_of` also requires equal `registry` and `root`, so a changed source gives a new serial and an old click is `.Changed`.
6. **Ownership.** The texts live in the arena of the bundle; `publish` copies them like the other texts.
7. **Install.** `install` keeps the row check, the serial check and the `still_offered` recheck. It then passes `pkgcli.Offer{row.registry, row.root, row.directory, row.kind, row.name, row.offered}`. It never calls `Store.offers`.
8. **Production install.** `install_package` calls `pkglocal.install_observed(options, observed, env, services, a)` with the six texts. A refused offer arrives as an ordinary refusal and is shown as `Failed` with its text; both listings are read again.

The package pane shows one more line, **Registry**, with the registry ID and the root, so the user sees the source.

`find_offers` shares `offer_sample`, whose result must change first. Today it returns `ok = false` both for a problem and for a
configuration without a usable root, so a HOME without registries would be `.Unreadable` and the Offered list would fail:

```odin
// ok: every scope was read without a problem. usable: the primary scope has a root. evidence is "" when the configuration root is absent.
offer_sample :: proc(...) -> (watch: Offer_Watch, evidence: string, usable, ok: bool)
```

* A problem in either scope gives `ok = false`. No usable root in the primary scope gives `ok = true, usable = false` with the evidence read so far. The other scope is then not read, as in `search_once`.
* Both callers take a second sample when the first is ok, and decide in this order: a failed latch is `.Memory`; a sample that is not ok, or samples that differ in `usable` or evidence, is `.Unreadable`; then `usable`; then the matches.
* `find_offer` (`read_offer`) returns `.Unreadable` when `!usable`, as today. `find_offers` returns `.Missing` with no offers.
* `watch_row` skips the name filter when `name` is "" and `every` is set, and stores the name of the row, not `w.name`, which is empty then. `read_offer` keeps `.Missing` for an empty name.

`Offer_Watch` gains `every: ^[dynamic]Offer`. When it is set, `watch_row` appends each identity that is not yet
listed, through a set keyed by all six fields, and keeps `matches` as it is. It is bounded by `INDEX_ROWS`; one more is `.Unreadable`.
A refused append reaches the existing latch and gives `.Memory`. The result is copied only after both samples agree; a refused copy releases every copied offer.

### 5.5 REQ-engine-01 and REQ-engine-04: a cancel names its plan

* `odin/appscreens/instances/store_darwin.odin:240`: `runhost.pinned_cancel_checked(root, call.run.session, c.target.selected.revision, c.target.selected.instance, call.allocator)`.
* `odin/cmd/noko/instance_execution_darwin.odin:325`: `rh.pinned_cancel_checked(root, call.req.session, c.target.selected.revision, c.target.selected.instance, context.allocator)`.
* The handling of each result stays. `odin/appscreens/runs/store_darwin.odin:77` keeps `pinned_cancel`: it selected no plan.

### 5.6 REQ-connect-10 part B

`odin/cmd/noko/package_store_darwin.odin:246`: `connector_github.open_public(&host.client, runtime.heap_allocator())`. The heap comment stays.

## 6. Ownership and failure paths

| Object | Owner | Released |
| --- | --- | --- |
| Offers of `find_offers` | the caller's allocator | `offers_destroy`; in the screen, the scratch reset |
| Registry and root of a row | arena of the listing or merged bundle | `bundle_free` |
| `Observed_Offer` | borrowed from the merged row | not retained after `install_observed` |
| `Observed_Selection.active` | borrowed from `r.last` | not retained |
| `Request` of the install services | stack of `install_package` | the call is synchronous; keep its `// lifetime:` comment |
| Snapshot and scope evidence | arena of the install command | with the command |

| Failure | Visible result | Effect |
| --- | --- | --- |
| Host restarted before Start | Stale note | nothing sent |
| Host lost during the exchange | Uncertain | sent once, never again |
| Profile replaced before a color | Stale note | nothing written |
| Offer source changed after listing | Changed, or the refusal of the store | tree, lock file and database unchanged |
| No memory during `offers` | the part keeps its rows and shows the problem | none |
| Another run under the session number | "Unreachable" as today | the other run is untouched |

## 7. Files

| File | Change |
| --- | --- |
| files listed in `reference/*/hand-made.txt` | merge results |
| `odin/pkgcli/offer_darwin.odin`, `pkgcli_darwin_test.odin` | `find_offers`, `offers_destroy`, `usable` of `offer_sample`, one test |
| `tests/local_package_contracts/gate.sh:55`, `tests/package_lifecycle/gate.sh:32` | `pkgcli:7` becomes `pkgcli:8` in both; nothing else changes |
| `odin/appscreens/settings/{settings,reader,store_darwin}.odin`, `settings_test.odin` | 5.1, 5.2 |
| `odin/appscreens/flows/{flows,packages,reader,store_darwin,view}.odin`, `flows_test.odin` | 5.3, 5.4 |
| `odin/appscreens/instances/store_darwin.odin`, `tests/app_instances/gate.py` | 5.5 and its source rule |
| `odin/cmd/noko/instance_execution_darwin.odin`, `package_store_darwin.odin` | 5.5, 5.6 |
| `odin/workflowcopy/report.qnt` | section 8 |
| `tests/app_instances/mutants.py`, `tests/app_workflows/mutants.py` | new mutants |
| `tests/single_node_execution/native/host_test.odin` | `#+test`; the barrier goes through `host.Hooks.after_execute` (4.5) |
| `mise.toml` | rows `appscreens/settings:23` and `appscreens/flows:33`; `instances:26` stays; `python -B tests/app_instances/gate.py source` after `check.py source` in `verify:app-instances` |
| `docs/migration/noko-app-instances.md` 6.3, 6.5; `noko-app-workflows.md` 5, 6.2 to 6.4; `noko-matrix.md:618` | align the text |
| notes `open-handoffs.md` | finish the draft |

## 8. Lean and Quint

* No new Lean theorem. The handoffs compare identities and do no arithmetic. The node allowance is covered by `admitted_line_readable` in `odin/eventsserve/proofs/EventsAgents.lean`; keep it and `agents.qnt` as services wrote them.
* `odin/workflowcopy/report.qnt` still models a close that is clean or stuck. Refine it to the merged outcome: close is Closed, Cleanup_Failed or Retained; two folders are held; Retained releases neither. Invariants: output follows the close; a published copy with unclean cleanup has status 1 and an empty stdout; a retained owner keeps both folders. Keep the names of the existing runs and invariants, since `mise.toml` selects them.
* No model for 5.1: the existing stamp model covers the key, and the bound send is one comparison before one exchange.

Models are type checked only if the tool is available without a build. Otherwise report them as not run.

## 9. Acceptance tests

The expectations follow from the invariants, not from the code's output.

| Test | Setup | Expected |
| --- | --- | --- |
| `workers_send_names_the_shown_host` (settings, new) | read with observation 5; the fake then holds the same port and profile with observation 6; act with the old key | Stale, 0 commands |
| same | read again, act with the new key | Done, 1 command, `seen` = 6 |
| same | the fake answers `.Refused` | Stale, exactly 1 command |
| `color_names_the_shown_profile` (settings, new) | catalog revision 5, generation 3, settings revision 7, profile `default`, Light | `seen` is exactly `{5, "default", 3, 7}`, color Light |
| same | the store answers `.Stale`, `.Bad_Profile`, `.Missing`, `.Unsafe` | Stale, Stale, Stale, Failed; 1 call each |
| `color_sends_revision` (kept) | as today | settings revision and profile are asserted through `seen`; both assertions stay |
| `install_names_the_listed_source` (flows, new) | JSON unchanged; the typed root goes from `/a` to `/b`; act with the old offer | Changed, 0 installs |
| same | act with the new offer | Done; all six fields are those listed, root `/b` |
| same | two identities for one row; none for one row | offer 0, state Ambiguous, 0 installs |
| same | `Store.offers` calls during the install action | 0 |
| `native_install_refuses_a_swapped_source` (flows, new) | private home, two local roots with the same version and different content; list, then swap the configured root, then call the production `install` with the old offer | problem contains `package offer changed since it was shown`; lock file bytes and package tree unchanged |
| `find_offers_lists_every_identity` (pkgcli, new) | two roots with one package each, plus the same ID and folder in both | every distinct identity once; after a version filter only its rows; every refused allocation gives `.Memory` and no offers; a changed root between samples gives `.Unreadable` |
| same | name "" over roots with different names | each offer carries the name of its own row |
| same | fresh private HOME without any registry or package folder, `user_scope = true` | `find_offers` gives `.Missing` and no offers; `find_offer` for a name still gives `.Unreadable` |
| same | the same HOME with a malformed `registries.json` | `find_offers` gives `.Unreadable` and no offers, not `.Missing` |
| `gate.py source` (new mode in `tests/app_instances`) | source of the Instances store and of `instance_execution_darwin.odin` | each calls `pinned_cancel_checked(` once, with both `c.target.selected` pins, and never `pinned_cancel(`; the same rule must refuse a copy with one pin removed and a copy with the old call |
| existing suites of all groups | | the union of section 4 |

The cancel itself is covered by `a_checked_cancel_leaves_another_plan_untouched` in
`odin/runhost/instance_cancel_darwin_test.odin:103`. The Instances fixture has no engine journal, so its Stop ends before the
cancel. A test there would pass with the old call too. That is why the call is held by a source rule.

If the existing test helpers of flows cannot build a private home without a new fixture, use the temporary folder pattern of
`odin/pkgcli/pkgcli_darwin_test.odin:640`. Resolve the folder's real path first and set mode 0700.

Fakes: `fake_workers` sets `s.ready = true` and `s.observation` from the fake; `fake_offers` derives one offer per JSON row with
registry `r` and root `/registry` unless the test sets its own list, so the existing flows tests keep their meaning.

### Mutation controls

Each is a `when MUTANT == …` branch in the screen package and must fail exactly the named tests.

| Define | Value | Defect | Fails |
| --- | --- | --- | --- |
| `SETTINGS_SCREEN_MUTANT` | `unbound_worker` | `observe_served` leaves `observation` 0 and `send` takes the session's current one | `workers_send_names_the_shown_host` |
| `SETTINGS_SCREEN_MUTANT` | `unseen_color` | `change_color` passes catalog revision 0 and generation 0 | `color_names_the_shown_profile` |
| `FLOWS_SCREEN_MUTANT` | `source_blind` | `offer_of` ignores registry and root | `install_names_the_listed_source` |

The existing mutants, `blind_install` included, keep their named tests. They run in the build phase.

## 10. The mise task `verify:packages`

The task exists and stays in the `depends` of `[tasks.test]`. No package rule changes, so its exact content after the merge is:

```toml
[tasks."verify:packages"]
# deps.py compiles odin/runhost, which imports the vendored HTTP client and its prepared TLS package.
depends = ["builds:prepare", "build:http-tls"]
run = [
  "python .agents/skills/odin-package-design/scripts/deps.py vendor/miko/agent --forbid vendor/miko/claude --forbid vendor/miko/codex",
  "python .agents/skills/odin-package-design/scripts/deps.py odin/cliargs --forbid vendor/miko --forbid odin/adapter",
  "python .agents/skills/odin-package-design/scripts/deps.py odin/adapter --require vendor/miko/agent --forbid odin/cliargs",
  "python .agents/skills/odin-package-design/scripts/deps.py odin/storage --forbid vendor --forbid odin/cmd --forbid odin/adapter --forbid odin/runhost",
  "python .agents/skills/odin-package-design/scripts/deps.py odin/storagecli --require odin/storage --forbid vendor --forbid odin/cmd --forbid odin/adapter --forbid odin/runhost",
  "python .agents/skills/odin-package-design/scripts/deps.py odin/cmd/noko-storage --require odin/storage --require vendor/soko/odin/objectfs --forbid odin/storagecli --forbid odin/adapter --forbid odin/runhost",
  "python .agents/skills/odin-package-design/scripts/deps.py odin/httpgrant --require odin/agentpolicy --forbid vendor/raven --forbid-tests-under odin/httpgrant",
  "python .agents/skills/odin-package-design/scripts/deps.py odin/runhost --require odin/flowrun --forbid odin/cmd --forbid vendor/raven",
  "python .agents/skills/odin-package-design/scripts/deps.py odin/workflowdescription --require odin/flowplan --forbid vendor --forbid-tests-under odin",
  "python .agents/skills/odin-package-design/scripts/deps.py odin/cmd/noko --require odin/runhost --forbid vendor/raven",
  # These two packages are built by their own gate only. Compiling them here reports a broken replay early.
  "python .agents/skills/odin-package-design/scripts/deps.py odin/workplan/replay --require odin/workplan --require vendor/raven/quint-odin --forbid odin/workboard/store",
  "python .agents/skills/odin-package-design/scripts/deps.py tests/agent_usage_settlement/replay --require odin/agentusage --forbid odin/adapter --forbid odin/aicli --forbid odin/flowrun --forbid odin/flowusage",
  "python -B scripts/check-test-tags.py",
  "python .agents/skills/odin-package-design/scripts/deps.py odin/flowcore --require odin/flowgraph --forbid odin/flowrun --forbid odin/adapter --forbid odin/httpgrant --forbid odin/httpturns --forbid odin/agentpolicy --forbid odin/runstate --forbid vendor",
  "python .agents/skills/odin-package-design/scripts/deps.py odin/runstate --require odin/flowcore --forbid odin/flowrun --forbid odin/adapter --forbid odin/httpturns --forbid vendor",
  "python .agents/skills/odin-package-design/scripts/deps.py odin/runstore --require odin/flowcore --forbid odin/flowrun --forbid odin/adapter --forbid odin/httpturns --forbid vendor",
]
```

## 11. Gekko gaps

The merge adds no Metal or window code. These low-level pieces exist more than once in Noko and belong in a shared layer:

* Darwin spawn bindings: `events_agents_darwin.odin`, `sandbox/run_darwin.odin`, `tui/desk_child_darwin.odin`, `storagecli/child_darwin.odin`.
* `flock`, `renameatx_np`, full sync and descriptor transfer bindings.
* The resolver and socket layer used by the HTTP and mesh hosts.
* Terminal, signal and readiness handling.

Code duplicated between Emaki and Bukko: none is touched or found in this slice.

## 12. Left open

`open-handoffs.md` in the notes lists every larger handoff with its owner. No other finding is repaired here. Builds, native tests,
mutation controls, models, proofs and replays are left to the build phase.

## 13. What DESIGN checked

In the private clone, after all four merges and before any handoff:

| Check | Result |
| --- | --- |
| `odin check odin/cmd/noko -no-entry-point -vet` | no error; one existing-style warning in `workflow_convert_darwin.odin:439` |
| the operator's `typecheck.py` against the base | 85 changed packages, 1 failure: `tests/single_node_execution/native/host_test.odin` uses `standalone_after_execute`, declared under `when ODIN_TEST` in `odin/runhost/standalone_darwin.odin:92`. The services tree alone fails the same way. This is a merge conflict git cannot see (4.5), not a fault of the check script; section 14 step 18 repairs it |
| shared safety check | 391 files, 0 findings |
| `tests/app_instances/webhost_client_test.py` | 11 tests passed |
| declared tests | no name lost |

NOT RUN: builds, Odin tests, mutations, proofs, models and mise tasks. The handoffs of section 5 are specified but were not tried.

## 14. Instructions for the implementer

1. Read `AGENTS.md`, the shared `odin-safety/SKILL.md` and `reference/README.md`. Confirm `git status` is clean apart from this file and that `HEAD` is `a5c191f`. Commit this design first.
2. `git merge --no-ff --no-commit 97db375`. Expect exactly the three conflicted files of 4.1. If the set differs, stop and report.
3. Copy `reference/1-library/files/` over the checkout. Read every hunk of its `remerge.diff` against 4.1. Check that no `<<<<<<<` remains, then `git add` the four files and commit the merge.
4. `git merge --no-ff 2f49684`. It must commit without conflict.
5. `git merge --no-ff --no-commit 473bf6f`. Resolve `mise.toml` as in 4.3 from `reference/3-connect/files/` and commit.
6. `git merge --no-ff --no-commit c896487`. Expect the twelve files of 4.4. Copy `reference/4-services/files/`, which has 15 files because three more need glue. Review and commit.
7. After each merge run `odin check odin/cmd/noko -no-entry-point -vet -vet-packages:main`. After the last also run the operator's type check, the shared safety check against `a5c191f`, and `python3 -B tests/app_instances/webhost_client_test.py`.
8. Verify U1 with git. For each merge commit compare `git show --remerge-diff <commit>` with the saved `remerge.diff`; it must be the same apart from commit and blob names. `git log --first-parent` must show four merges with the second parents of the table at the top.
9. Implement 5.1 and 5.2 with their tests, fakes and mutants. Type check `odin/appscreens/settings`. Commit.
10. Split `usable` from `ok` in `offer_sample`, keep the results of `find_offer`, then implement `find_offers` and its test (5.4). In the same commit set `pkgcli:7` to `pkgcli:8` in `tests/local_package_contracts/gate.sh` and `tests/package_lifecycle/gate.sh`. Type check `odin/pkgcli`. Commit.
11. Implement 5.3 and 5.4 with tests, fakes and the mutant. Run the dependency line of `verify:app-workflows` for `odin/appscreens/flows`. Commit.
12. Implement 5.5 and 5.6 and the source rule, and run `python3 -B tests/app_instances/gate.py source`. Type check both screens and `odin/cmd/noko`. Commit.
13. Refine `report.qnt` as in section 8.
14. Set the two rows of `mise.toml` to the number of declared tests: settings 21 + 2 = 23, flows 31 + 2 = 33. Check that both `gate.sh` files of step 10 say `pkgcli:8` (7 + 1). Count all three packages again with `grep -c '^@(test)'`, for `pkgcli` in `odin/pkgcli/pkgcli_darwin_test.odin`, and use the real number if a test was split. Parse `mise.toml` with `tomllib` and confirm `verify:packages` is still a dependency of `test`.
15. Align the documents of section 7 and finish `open-handoffs.md`. Commit.
16. Run the final checks: `mise run verify:check-modes`, the operator's type check, the shared safety check, `git diff --check a5c191f`. Run `verify:packages` if the phase allows its prerequisites; otherwise report it as not run. Do not run builds or native tests.
17. Report each handoff as done or open, each check with its exit status and log path, and everything not run. Do not push or move other branches.
18. Move the barrier of `tests/single_node_execution/native/host_test.odin` to `host.Hooks.after_execute` and tag the file `#+test` (4.5). Keep every assertion and both tests. The operator's type check must then report 0 failures. Commit on top; do not amend the merges.
