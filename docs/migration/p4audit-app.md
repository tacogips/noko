# Screen observations and the search response used by Install

Design for independent review at `b9ae98de202716dfc51c36b243124bbdc256a4cc`. All nine findings remain open. Row numbers below refer to [noko-open-findings.md](noko-open-findings.md) on this base. Screen paths are relative to `odin/appscreens/`. No design, review JSON or parallel early design was present locally. The December 26 handover describes earlier repairs. Its task failures and the prototypes provide no baseline for this commit.

## Evidence and scope

The following are focused **old** observations. No repaired gate, full task or approval is claimed. Log names below resolve under `.raven/completion/` in this checkout. The design is the only tracked edit. Temporary copies used the root returned by `mise exec -- python -B scripts/odin_paths.py`, a private `run.XXXXXXXX` with its own HOME and temporary directories, and local dependencies. The probes were sequential, offline and offscreen. The native command in each log is the argument vector for a single scratch invocation of `odin test COPY -o:none -define:ODIN_TEST_NAMES=SELECTION -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:FILE` through mise, with one test thread except the initial two-selection probe. Modes came from `scripts/check-modes.sh` with ODIN_CHECK_RELEASE unset. Scratch copies retained the original package layout and linked unchanged dependencies, examples and fixtures from this tree. Use the specified fault in isolation for each implementation comparison.

* Initial Flows compilation exited 1 on missing generated TLS input (console only). `mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/app-probe-deps.json build:http-tls build:hako-sqlite` exited 0, complete log `.raven/checks.j_1a7t2c/builds.log`. This prepared dependencies and ran zero checks. Missing scratch examples caused exit 1 in `app-flows.log`. An attempted call to file-private packages caused exit 1 in `old-size.log`. The successful probes restored the examples and used the actual Store callback. None of these setup failures counts as a detection.
* `old-predicates.log` is the complete output of a private `mise exec -- env HOME="$d/home" python -B -` data probe, exit 0. Load `tests/app_shell/checks_test.py` with runpy.run_path, use the inputs in 60 and 63 and call workflows.source() on the current tree. Native logs below include existing compiler lifetime warnings where emitted. Exit 0 on a mutant means the old selection missed it. The logs do not establish survival against unrelated selections.
* The fixed suites in `mise.toml:6571–6596,6643–6699`, the app harness, `tests/local_package_contracts/gate.sh:55` and `tests/package_lifecycle/gate.sh:32` stay intact. Use subcases in the named existing tests. No new test count, dependency, workflow, central table, operation probe, shared verdict code, pin or audit edit. REQ-app-17 supplies APP-REVIEW-68 within this slice. 62, 65, 68 and 69 share flows_test.odin, 60 and 63 share checks_test.py. The older APP-REVIEW-41 guide inventory issue is separate from 70. Shared gates with storage, services and verdicts imply rerunning affected checks on changed inputs, with no known file collision in this partition. Freeze any actual collision for replanning. Do not consult paused external work.

## APP-REVIEW-60 · row 31 · counting moves

**Check defect.** `tests/app_instances/gate.py:92–134` reposts_answered_key budgets only one choose. `tests/app_shell/checks_test.py:135–138,155–180` tests OTHER_DETAIL with one move, skipping the decisive two. In old-predicates.log, overlay OTHER_DETAIL and big(n) moves on DEFECTS["ask"]'s good final state and pass [quiet(state), state]. Results for 1, 2, 3 were false, true, true. Required results are false, false, true.

In `fence/ask.qnt:45–55,89–132`, init selects nothing. Every nonzero identity in selected, seen.detail and read came from a choose via post, successful answer, load and possibly take. Count distinct nonzero identities D. Each needs a separate choose, even if the displayed detail predates the current stamp. Only take and answer advance the seen stamp, each by at most one **move** regardless of the jump. Each stale flight needs an advance after posting and by its answer, possibly already taken. Single flight makes those intervals disjoint. Thus require
`moves >= D + max(refusals, int(stamp > 1))`.
Keep every other condition including the upper bound, successful-answer restrictions, quiet predecessor, ticket arithmetic and safe. This is necessary history evidence, not complete reachability. Production `fence/fence.odin:51–60` ask_step still suppresses repeated needs.

Change the predicate and its explanation. Add the two-move negative through shell.violated with matching predecessor, plus a read-only second identity with shown zero. Retain the three-move witness (choose 1, need/post/answer, load, change/take, choose 2, need/post/answer, mutant need), the same-stamp two-choice case, a 1→3 jump and one/two refusals at their minima. Keep `checks_test.py:451–519` and the real seeded violation and replay (`gate.py:model`, `tests/app_instances/mutants.py:36–44`). No model or replay semantics change. Restore the old bound alone to make the new seeded-defect rejection fail. Gates are verify:app-shell and verify:app-instances.

## APP-REVIEW-62 · row 32 · owned diagnosis

**Check defect.** The old line range now describes graph tests. In `flows/flows_test.odin:1151–1229` install_reply_publication sets deny_reply only for lost text. `fake_install:259` therefore never denies the owned copy in `flows/store_darwin.odin:687–716` install_reply → refusal_of. Static lost stderr returns before clone. Replacing the recovery return with "wrong" survived alongside the endpoint omission in app-flows2.log (exit 0, two tests). The independently wrong partial return survived in old-flows.log (exit 0). Repeat recovery alone for the differential.

Keep the existing cases. Add independent deny-copy and lost flags. Start with code 1, lost false and tracked, successfully cloned nonempty "package: missing dependency: lib\n". Route only conversion through a counting refusal allocator, assert one failed allocation of the trimmed length and intact original ownership. With recovery only, committed only, both, neither expect respectively the existing literal recovery message, partial message, recovery message and "The package command failed." With memory even both flags preserve "missing dependency: lib". Keep static and empty-unknown paths, exact Failed publication, serial, key, relists, one install and zero outstanding allocations. No freeing literals. This preserves recovery priority when the explanation cannot be copied.

In store_darwin.odin use separate existing FLOWS_SCREEN_MUTANT branches for losing recovery, losing partial and reversing priority only on both, confined to the failed clone. Register each in `tests/app_workflows/mutants.py` expecting only install_reply_publication, with clean runs bracketing them. Also exercise generic substitution and dropping the intact copy in scratch, recording any existing rejection. verify:app-workflows owns the publication assertion, verify:package-store-sync preserves the producer contract.

## APP-REVIEW-63 · row 33 · echo shape

**Consumer check defect.** `tests/app_shell/checks_test.py:727–733,776–790` require_echo compares iteration keys only. old-predicates.log accepted null, {"contextWindow":false}, {"contextWindow":-1} and {} as the value under the unchanged configured shell.FIXTURE_MODEL, with a matching system/init and single result. Only the last should pass.

Follow `vendor/miko/claude/frames.odin:725–737` context_window and `vendor/miko/wire/json.odin:195–210,468–477` json_count at `8eaa64a17a0db8cdfc6244ceead06682bd7b374b`. No dependency defect or pin change. Preserve strict parsing and independent init and ledger requirements. The fake must echo exactly one selected key, so require one result, a dict modelUsage with exactly that key and a dict entry. A missing or null window is absent. Otherwise require a plain unsigned decimal integer in u64 range. Reject bool, negative, decimal, exponent, string, container, overflow and negative zero. Python converts -0 to 0, so after strict_object validates the same bytes, use a local parse_int hook preserving negative-zero as an invalid sentinel for this field. Do not relax duplicate or nonfinite rejection or reject unrelated fields.

Extend Selection.test_the_fake_echoes_the_selection from its actual output, changing only the usage value per fault. Include a one-element list containing the key instead of the map, invalid entry types, missing map, the above windows and valid {}, null window, zero and max u64. Require the specific shape assertion, never a KeyError or accidental exception. Preserve wrong-name cases and permission mode. verify:app-shell selects checks_test.py, test:miko and test:adapter retain independent coverage.

## APP-REVIEW-65 · row 34 · committed endpoint

**Check defect.** arrow_at_an_end_redraws in `flows/flows_test.odin:4508–4541`, `runs/runs_test.odin:1111–1141` and `settings/settings_test.odin:2156–2189` stops at dirty, selected value, offset and another key. Suppressing only frame_target at index 99 in Flows and Runs or 63 in Settings left the selected tests green (app-flows2.log, old-runs.log, old-settings.log, all exit 0). The Flows probe had the additional recovery mutation described above.

Extend index_follows_rows in Flows and Runs and visible_rows_only in Settings. After each successful draw inspect `ui.window_commands(&r.sh.scene)` as in settings_test.odin:1783–1806. Decode .Target IDs via `odin/appshell/frame.odin:169–185`. Require the requested endpoint absent at far, then exactly one matching kind and key at near. Check actual selection against the fixture. Flows uses KIND_WORKFLOW and KIND_PACKAGE with keys 1/100, labels flow0001/flow0100 and pkg0000/pkg0099. Runs uses KIND_ROW numbers 100/1. Settings uses KIND_ROW, the published stamp and index 0/63 via key_make and names p000/p063. Confirm the corresponding row label at that row's baseline in the drawn frame, distinct from detail text.

Use the rig viewport and list bounds (`flows/view.odin:130–144,387–419`, `runs/view.odin:136–139,156–169`, `settings/view.odin:289–293,411–420`). Independently compute expected y as list top plus index times row height minus expected offset in points. List heights are 776, 720, 508 and row heights 44, 44, 36 respectively. Require nonempty clip and intersection of command rect, command.clip.b and list equal to the full expected endpoint rectangle, flush with the proper edge. Keep the redundant arrow clean check. In isolated copies omit, substitute an unused key or clip one pixel of the selected target with offset unchanged, separately per end and list. Require failure at identity or geometry, never a duplicate-ID frame failure. No production view edits. Gates are verify:app-workflows, verify:app-runs and verify:app-instances respectively.

## APP-REVIEW-66 · row 35 · equal probes

**Check defect.** `instances/instances_test.odin:527–570` images_restored_between_probes selects index 1, the team row renamed team-b, and changes history. In `instances/reader.odin:258,307–320` reader_read needs whole ordered slice equality for a detail-only read. In old-instances.log (exit 0), substituting equal length, found and in-range selection and equality only at view.selected survived read_across_images_is_refused.

Keep that fixture. Add a fresh pair inside the same test with stamp 1 and index 0 alpha requested, identical profile, root, probes, history, selected fields and order. Derive B from A changing only team.name. Assert fixture equality at alpha and inequality only at team. Use b_once on the non-full read. Require one view, Failed with CHANGED_WHILE_READ, nil data, no detail or stop and unchanged stamp and kept rows. Recover on A. Independently run A/A with the same request and require Published with correct alpha detail and runs. This distinguishes both selected-only and unconditional refusal. Repeat the scratch mutation at the first equality only, retaining full-refresh checks. verify:app-instances owns this test. The production reader is outside edit scope.

## REQ-app-17 · row 85 · measure the confirmed selection

**Product API gap.** `odin/pkgcli/offer_darwin.odin:222–229,287–341` Listed_Offer, find_listing and read_listing retain projected metadata. `odin/pkgcli/search_darwin.odin:113–139,270–281,348–401` typed_row, search_roots, search_sample and search_once encode complete selected Values, including default arrays, nested fields and one final LF. The input limit applies to each raw index and the aggregate limit differs. Projection length cannot decide encoded fit. The native old-size2.log case under 68 demonstrates this on the same user scope and 2049 selection, exit 0.

Add a scalar search_json_bytes to Listed_Offer for the whole nonempty result, identical on every row. Compute once on the first confirmed sample after existing latch, agreement, overflow and Missing checks and before allocating published rows. In search_darwin.odin count compact JSON bytes over sample.rows[m.ref] in sample.selected order. Use checked addition before each increment, fail closed as Unreadable on arithmetic overflow and retain Memory on latch failure. No extra read, output-sized allocation or owner. Count the empty wrapper `{"packages":[]}` plus LF, inter-row commas and recursively every Value. Mirror `odin/pkgcli/json.odin:257–336` write_string/write_value with quoted keys, colons, delimiters, separators, literal or numeric spelling, two bytes for short escapes including quote and backslash, six for other controls below 0x20, otherwise original UTF-8 bytes. Key order does not affect size. Never include unselected refs, never omit selected rows hidden later by the app. Leave CLI encoding, ordering, authority, latch, destruction and all limits intact.

Exercise the public API in **merge_states** in flows_test.odin via the private native fixture at 840–878. Compare every row's reported size to actual len(pkgcli.run(...).out) for the identical stable user query, successful code and trailing LF. Include quotes, slash and backslash, short and long control escapes, multibyte text, nested integrity, several rows, a small limit cutting a large tail and a 2049th selected row omitted by display. Preserve exact CLI bytes on hand-sized examples and old changed-sample, ambiguity and allocation cases. Scratch controls subtract one LF byte, ignore escapes and omit the last selected row independently. The base has no size field, so demonstrate the old observable undercount by computing the faulty estimate beside the unchanged selection and comparing it with independent stdout. Repeat against the new assertion with that same estimator. A missing symbol or compilation failure proves nothing.

verify:app-workflows executes this comparison. verify:local-package-contracts and verify:package-lifecycle each require exactly nine pkgcli tests, verify:cli-package retains CLI compatibility. The existing caller `odin/pkgcli/pkgcli_darwin_test.odin:707,860,922` is outside scope. Do not introduce an uncalled helper or tenth test in offer_limit_darwin_test.odin. Independent pkgcli-only selection is an open scope gap if required. The selected Flows subcase exercises both real public paths.

## APP-REVIEW-68 · row 36 · authorize only a readable reread

**Product defect.** In `flows/store_darwin.odin:525–533,648–658` packages searches user scope with limit 2049 and offered_rows obtains the paired sample. `flows/packages.odin:16–18,125–131,211–237,295–308` listing_rows rejects over 16 MiB, yet offered_listing and merge_listings admit a unique indexed workflow based on its projection. `flows/reader.odin:317–354,362–414,642–666` issues the token before the independent read. In old-size2.log, merge_states exited 0 with indexless_is_browse_only's second index extended by a description of 16,777,100 ASCII x bytes. Input 16,777,191 bytes, output 16,777,319, state Offered, token 4294967297. The unchanged click returned 3, "The package list cannot be read." The existing positive-token assertion accepted precisely the bad offer. Retain its original small-input expectation.

Extend I3 and I6 of noko-app-workflows.md:113–123. A nonzero token implies a confirmed whole search response of 1 through MAX_JSON bytes inclusive, plus every existing eligibility condition. Fit alone grants nothing. Do not throw a part failure on confirmed oversize, since that retains old enabled rows. Keep browsing, source and installation state truthful.

* Use REQ-app-17's measurement. In store_darwin.odin derive the search limit argument from MAX_ROWS_PER_LISTING using a fixed local decimal buffer for the synchronous call. Keep both scope and output unchanged. In packages.odin add a private predicate checking positive equal whole-response byte counts across **all** found rows before sorting, clipping or dropping a final name. Empty or inconsistent evidence grants no install.
* In reader.odin add a zero-default search_fits bit to Bundle. Set it for the offered part and compare it in the unchanged fast path alongside cut_off and same_listed. Carry the bit from last_offered to the merged bundle on either part's refresh. Pass it explicitly through identify and key_missing into offer_of. Return zero before reuse or allocation if false. Going fit → oversized → fit must issue a new serial even for identical displayed fields. Never resurrect an old token on a key retry. In install reject a zero row token or ineligible merged bundle before calling either Store operation, using the existing Changed result for an otherwise Offered row. Preserve Gone for missing/non-Offered rows, normal finish_install publication and relists. Never widen listing_rows or bypass still_offered, the displayed-text comparison, six-field install_observed check, or blind_install and source_blind controls.
* `flows/view.odin:346–356,506–510` already requires a nonzero token for target and post. Its generic unavailable text recommends restart, which cannot fix a large index. Distinct explanatory copy would require out-of-scope view edits. Record this limitation. Keep the actual disabled behavior observable.
* In flows_test.odin copy the scalar in fake_row, derive it from the supplied JSON for fake_listed, and supply matching explicit sizes for paired fixtures including paired_reading_never_mixes. Use actual search output for the native comparison. For oversize use native or explicitly paired rows, because fake_listed itself calls still_offered before producing rows. Do not change its malformed-input contract.

In merge_states build the native index above, measure an initial small response and adjust unescaped padding by the byte difference to 16,777,215, 16,777,216 and 16,777,217. Check input limits and verify actual stdout size each time. Hold visible prefixes constant. Require nonzero token and one Install target at the first two sizes, zero and none at the third. In install_checks_offer use the paired fake with corresponding independent JSON. Show one correct install for each fitting control. Change **only** independent output after a valid frame to cap+1 and require Failed with CANNOT_READ_PACKAGES before Store.install. Also publish oversized rows before clicking the saved token, verify Changed, no synchronous search, install, queue or store mutation, then shrink and reject the old token again. Exercise installed-only remerge and key recovery while oversized. Track calls before subsequent relists. Check no package tree, lock or database delta on refused native clicks.

Repeat with fit bypassed, strict less-than at the cap, cached fit ignored on unchanged rows, and missing fresh reread separately. Expect the old excess-token observation to fail specifically at the disabled assertion, the strict comparison to refuse exactly the fitting boundary and the corrected logic to admit it. Use existing blind_install in its original named selection. Preserve source swaps, ambiguity, indexless, truncated-name and changed-text controls. verify:app-workflows is primary, with verify:package-store-sync, verify:package-lifecycle, verify:local-package-contracts and verify:cli-package for the boundary.

## APP-REVIEW-69 · row 37 · temporary array failure

**Fixture defect.** In `flows/flows_test.odin:176–219,223–245`, fake_listed checks the row allocation but strings_of discards the make error before indexing tags and workflowIds. old-temp.log (exit 0) is a diagnostic scratch probe only. Substitute no_memory at that make on one app row with ["a"] and ["b"]. An observation guard immediately before indexing logged requested 1, available 0 twice and returned nil locally. The caller then exposed one row without a problem. The guard prevented an actual panic. This establishes the unsafe precondition and why returning nil from the inner helper alone is insufficient. It does not prove original gate survival or an observed crash.

Use the safety guide §§2–6. Give the three conversion makes an explicit allocator defaulting to context.temp_allocator, separate from parsing. Return (slice, ok) from strings_of, check error and length before access, distinguish absent/empty success, and obtain both arrays successfully before assigning a row. On any failure return nil, FAKE_NO_MEMORY from fake_listed, propagated by fake_offered before any copy. Keep temporary borrows until caller reset only. No individual release of temporary arena storage.

Extend fixtures_fail_loudly at 3212 using Failing/failing_proc at 2969–2990 backed by private scratch. With two complete rows containing nonempty lists deny allocations 1 through 5 separately (outer, tags, IDs, next tags, next IDs), verify the intended failure fired and no row, owned copy, pending source swap or install escaped. Then allow all five, verify exact ordered contents, omitted and empty list controls separately and release owned copies once. Isolate the no-error-propagation fault separately on tags and IDs with nil returned before indexing. Old fixture tests should miss each, strengthened cases must reject the exposed partial result. A panic alone cannot establish this differential. Gate is verify:app-workflows.

## APP-REVIEW-70 · row 38 · executable documentation comparison

**Documentation and gate defect.** `docs/migration/noko-app-workflows.md:219–226` declares typed bool and omits offer and offers. `flows/flows.odin:45–58` Package and `flows/reader.odin:317–331` offer_of define the live fields and token. `tests/app_workflows/check.py:45–56` source checks imports only. It accepted the tracked stale block in old-predicates.log, exit 0.

Align the complete example with production. Explain key versus offer (high 32 bits key, low 32 serial), zero forbids installation including unavailable fit or exhausted serials, offers counts entries of this name, and registry/root identify a unique installable source, blank without one. Preserve version, directory, kind, source and displayed-text invalidation. Update adjacent I3, click order and offered-row explanation for the size rule. A source or count alone never authorizes a click.

Extend source() under verify:app-workflows. Extract exactly one Package struct from Odin and one from fenced example code. Strip line comments and whitespace, expand grouped names with their type, reject malformed, missing or duplicate fields and compare ordered name/type sequences. Fail with the specific mismatch. In memory restore the original typed field and remove both new fields, then independently remove each required field, change a type and drop root. Each must produce the expected mismatch. The unmodified corrected text and harmless comment/spacing variants must pass against the actual source. Preserve import checks and avoid whole-document goldens.

## Execution and evidence after review

Planned edits are confined to the files explicitly assigned changes above. Under tests these are app_instances/gate.py, app_shell/checks_test.py and app_workflows/{check,mutants}.py. Under odin these are pkgcli/{offer_darwin,search_darwin}.odin, appscreens/flows/{packages,reader,store_darwin,flows_test}.odin and the three screen test files for instances, runs and settings. Documentation changes are this report and noko-app-workflows.md. View, instance reader, model, proof, replay and harness paths are references or temporary fault locations only.

For implementation, use the smallest relevant task subset once per changed input. Retain the minimized controls inside selected tests or their in-scope tests drivers. For source substitutions use disposable scratch copies with one exact anchor and preserve the diff and complete transcript. Never change a held workflow. First demonstrate old acceptance, then specific new rejection on identical faulty inputs, then corrected acceptance. For false refusals show the reverse on the valid case too. Record counterevidence if the old gate already fails. Do not accept unrelated failures, missing tests, timeouts, crashes, unfinished logs or unverified inferences. Append per ID the base and implementation commits, fixture bytes or generator and seed, command, selection, precise expected and observed outcome, complete log path and final exit for each stage. Keep all nine open until independent review.

The verify step runs the sealed slice once in foreground from the internal checkout with inherited recovery roots, private scratch and HOME, offline configured names, no UI, alerts, credentials or providers. Keep ODIN_CHECK_RELEASE unset, use check_modes.py modes, odin check alone for vetting, fatal bad memory for runtime tests and the existing safety gate. Preserve all Lean obligations including Key and Canvas, Quint invariants, witnesses, replay, negative controls and runtime inventories. No exploratory integration run.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 \
  --report .raven/completion/p4audit-app-checks.json \
  verify:safety verify:check-modes verify:app-shell verify:app-instances \
  verify:app-runs verify:app-workflows verify:app-topics \
  verify:local-package-contracts verify:package-store-sync \
  verify:package-lifecycle verify:cli-package test:miko test:adapter
```

Require matching commit, finished report, terminal runner and task exits and complete logs, including shared prerequisites. This command is pending. Integration belongs to the coordinator.

## Implementation evidence

The approved design was reviewed at `8140a08870ab3e315bb0ebf8f2fa7d76ded24081`.
The implementation is the working diff against that commit. The verification
gate owns the implementation commit. There was no earlier implementation-review
or checks JSON in this checkout. The existing design probe logs were retained.

The focused native commands, seeds and terminal exits are in
`.raven/completion/p4audit-*.log`. Scratch source substitutions have matching
`p4audit-*.diff` files in the same directory. The reproducer scripts there are
`p4audit_probe.py`, `p4audit_mutations.py`, `p4audit_old_observations.py`
and `p4audit_predicates.py`. Native probes use the pinned Odin in test mode with
`-o:none -vet -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true`.
The commands in the logs name each selected test. Each invocation has a private
HOME and temporary directory. No model, replay, Lean obligation or suite
inventory changed. Scoped production vetting uses `odin check -no-entry-point`
with the nil, uninitialized and atomic checks limited to the entry package.
The whole-dependency vet probe encountered existing atomic-vet errors in
unrelated packages and fixtures. Those exploratory failures are in
`p4audit-{flows,runs,settings,instances}-probe.log`; the corresponding scoped
vet logs exited 0.

### APP-REVIEW-60

`tests/app_instances/gate.py:124` counts distinct nonzero identities before
adding the stamp/refusal minimum. The minimized pairs in
`tests/app_shell/checks_test.py:180` differ from the three-move fixture by
`moves = 2` and, for the loaded-only case, `seen.detail = 0`.
`p4audit-predicates.log` exited 0. It records the old predicate accepting both
two-move inputs, the new predicate rejecting them, and both predicates accepting
three moves. Restoring only the old predicate accepted the same synthetic ITF
in `shell.violated`. The new predicate refused it for missing seeded-defect
evidence. The clean Python suite in `p4audit-python-probe.log` exited 0, retaining
the same-stamp two-choice, jump and minimum-refusal controls.

### APP-REVIEW-62

`flows/flows_test.odin:1252` records the reply conversion's requested byte
count. The amended `install_reply_publication` clones the nonempty diagnostic,
routes only reply conversion through that allocator and checks original
ownership, fallback text, result key, serial and both relists. The focused
clean selection exited 0 in `p4audit-flows-normal.log`.
`p4audit-old-diag-{recovery,partial,priority,generic}.log` each exited 0 on the
original selection. The matching `p4audit-diag-*.log` each exited 1 in
`install_reply_publication` at the incorrect published text.
`p4audit-old-diag-intact.log` and `p4audit-diag-intact.log` both exited 1 when
the copied diagnosis was discarded. The intact-copy control already worked
before this change. The three independent failed-clone mutants in
`flows/store_darwin.odin` are registered in the existing Workflows harness.

### APP-REVIEW-63

`tests/app_shell/checks_test.py:732` applies strict parsing first, then
preserves the spelling of negative zero for the window check. The fake's
actual output provided the init and result records used by the probes.
`p4audit-predicates.log` exited 0 and records old acceptance of a null entry
and of false, negative and negative-zero window values under the unchanged
configured key. The strengthened predicate refused their shapes and accepted
empty and null-window entries. `p4audit-python-probe.log` exited 0 with the
full malformed and fitting shape subcases, wrong-name controls, permission
mode and independent ledger checks.

### APP-REVIEW-65

The endpoint assertions are in `flows/flows_test.odin:4822`,
`runs/runs_test.odin:1152` and `settings/settings_test.odin:2202`.
Their committed-frame observations use the selected fixture key, the
intersection with the scene clip and list bounds, and the row-label baseline.
The clean Flows and Runs `index_follows_rows` and Settings `visible_rows_only`
selections exited 0 in `p4audit-{flows,runs,settings}-normal.log`.

For each endpoint, the scratch diff omits its target, substitutes unused key
700000 or shortens the target by one point with the offset held fixed. Logs and
diffs use `p4audit-{old-,}{flows-kind_workflow,flows-kind_package,runs-kind_row,settings-kind_row}-INDEX-{omit,wrong,clip}`.
The indices are 0 and 99 for Flows and Runs, and 0 and 63 for Settings.
All 24 strengthened selections exited 1 at the target count or clipped
geometry assertion. Twenty-three old selections exited 0. The existing
Settings row-count assertion already caught omission of index 0
(`p4audit-old-settings-kind_row-0-omit.log`, exit 1, 14 rows instead of 15).
The first-row wrong-key and clipped-target variants both passed that old
selection. The aggregate geometry invocation exited 1 because its initial
comparison expected the old Settings omission to survive. The per-variant
logs distinguish that counterevidence from the newly detected faults.

### APP-REVIEW-66

`other_row_changed_between_probes` runs in the existing
`read_across_images_is_refused` selection. It holds alpha's request, stamp,
history and row fixed and changes only `team.name`. The scratch diff replaces
the detail-only equality test in `instances/reader.odin:307` with selected-row
equality and keeps the full-refresh equality. The old selection exited 0 in
`p4audit-old-selected-only.log`. The strengthened selection exited 1 in
`p4audit-selected-only.log`, where it observed Published instead of Failed.
The clean selection in `p4audit-instances-normal.log` exited 0 for the refusal,
subsequent recovery on A and separate A/A publication with alpha's run.

### APP-REVIEW-68

`flows/packages.odin:207` checks the entire measured selection before clipping.
`flows/reader.odin:318,381,412,656` uses the resulting bit to issue and retire
tokens on either part's refresh and to refuse invalid clicks before reading
or installing. The native fixture adjusts only ASCII description padding
to produce 16,777,215, 16,777,216 and 16,777,217 output bytes. It independently
measures stdout, inspects the Install target and compares the private home tree
before and after the refused stale click. The native configuration stamp tracks
registry configuration, so the fixture explicitly refreshes the Offered part
after an index-only write. The paired fake exercises accepted clicks at both
fitting sizes, one changed independent reread, relists, installed-only remerge,
key retry and fit recovery with a fresh serial. It compares Store calls before
the relists. Empty, zero and inconsistent size evidence are checked directly.

`old-size2.log` records the old positive token and failed reread (exit 0 for
the old selection). The isolated bypass and strict-comparison mutants exited 1
in `p4audit-fit-{bypass,strict}.log` at the size-specific availability assertions
for 16,777,217 and 16,777,216 respectively. The cached-bit mutation exited 1
in `p4audit-fit-cached.log` on an enabled token after the response became oversized
without changing projected rows. The scope leaves the existing generic
unavailable message in the view. It still advises restarting when the
underlying issue is response size.

### APP-REVIEW-69

`fake_listed` checks each temporary make before indexing, and
`fixture_listing_allocations` in `flows/flows_test.odin:3500` fails the outer
row array and each of the two arrays for each of two rows in isolation.
The one-shot allocator allows later allocations. The first probe refused
every allocation after the chosen failure, which accidentally masked the
ignored-tags fault when workflow IDs also failed. The corrected independent
probes explicitly observe failure without an owned copy or pending-source
swap. Success checks exact ordered contents and absent and empty lists.
The guarded old diagnostic probes in `p4audit-old-fake-{tags,ids}.log` both
exited 0 and observed two published rows with no problem after denying the
target conversion allocation. The guard kept the test from indexing a nil
slice while exposing the old caller's acceptance of partial rows. The same two
ignored-error mutations on the strengthened selection exited 1 specifically
because a failed allocation exposed a listing, in `p4audit-fake-{tags,ids}.log`.
`p4audit-mutant-retries.log` and `p4audit-old-observations.log` each exited 0.

### APP-REVIEW-70

`tests/app_workflows/check.py:46` compares the ordered name/type fields of the
single fenced example with the actual declaration. The implementation expands
grouped names and checks duplicates. The documentary example explains the
source, counts, token and whole-response fit. `p4audit-predicates.log` exited 0.
The old source check accepted the stale example, and the new comparison
reported its precise field mismatch. The clean gate and comment/spacing
control passed, while field removal and type substitutions were refused.

### REQ-app-17

`pkgcli/offer_darwin.odin:326` computes the scalar once from the agreed
sample, and `pkgcli/search_darwin.odin:387` counts the compact wrapper, LF, every
selected Value and separators using checked addition. The same `merge_states`
fixture compares every reported size to independent stdout. It also checks
exact bytes for a hand-written nested and escaped response, limit 1 with a
large tail, and the last selected row omitted by the 2048-row display.
Instrumenting the old selection without changing its stdout or assertions
produced `p4audit-old-estimates.log` (exit 0). The one-row case was 307 bytes,
against estimates of 306 without LF and 290 without escape widths. The
2049-row case was 397,619 bytes, against 397,425 when the last row was omitted.
The same missing-LF, missing-escape and hidden-row estimators in the new
producer each exited 1 at the size assertion in
`p4audit-size-{lf,escapes,hidden}.log`. The same nine-test pkgcli inventories
remain in their existing gates.

### Pre-gate results

The tracked implementation diff, excluding this evidence report, has Git blob
hash `862036ad48568d084a5bf62b4944df4512a00bc2` on the approved base.
The focused final Flows selection exited 0 in `p4audit-flows-final.log`.
Running that selection with `FLOWS_SCREEN_MUTANT=reread` also exited 0
(`p4audit-reread-slice-selection.log`), preserving which tests own that fault.
The existing `blind_install` selection exited 1 in `p4audit-blind-install.log`.
One of its errors was an actual install after the independent response exceeded
the cap. Production vetting of `pkgcli` exited 0 in `p4audit-pkgcli-scoped-vet.log`.

The foreground batch
`mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/p4audit-app-pre-gate.json verify:safety verify:check-modes verify:app-shell verify:app-workflows`
completed with runner exit 0. Each check exited 0, including the shared
`verify:packages` prerequisite. The complete logs are under
`.raven/checks.zukc586_/` in `builds.log`, `verify-safety.log`,
`verify-check-modes.log`, `verify-app-shell.log` and
`verify-app-workflows.log`. The Workflows gate audited 11 Canvas theorems,
ran the 10 canvas and 33 screen tests, passed the offline journeys and rejected
the three new fallback mutants only in `install_reply_publication`. Its clean
runs passed both before and after the mutation set. The report identifies an
uncommitted worktree. The sealed verification gate still owns all 13 slice
checks, including the Instances Key proof and `ask.qnt` production replay.

After the final Odin edits,
`mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/p4audit-app-final-safety.json verify:safety`
completed with runner and task exit 0. The complete build and check logs are
`.raven/checks.cxbibn0o/builds.log` and
`.raven/checks.cxbibn0o/verify-safety.log`.

### Sealed verification and external dependency

On `586a24af41968cbf4cf76c4f59de0cdda0fc9d29`, 12 of the 13 slice
checks passed. The shared `verify:packages` prerequisite also passed. The
authoritative result is `.raven/completion/checks.json`. The complete
`.raven/checks._qkp2eos/verify-app-shell.log` records task exit 1 after the
33 harness tests, the 104 Python checks and the shell model replay passed.

The failure was in `odin/appservice/appservice_test.odin:1203–1216`,
`appservice.two_writers`, with Odin test seed `61882068369834`. The run
recorded one log failure and found 63 of the expected 64 records both before
and after the contention step. The slice coordinator assigned this
intermittent failure to `repair-log-writers` in `.raven/completion/slice.json`.
The sealed commit has no changes under `odin/appservice`. Final integration
still depends on that repair and a passing `verify:app-shell`.
