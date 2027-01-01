# CLI selection acceptance counts

## Decision and scope

Source baseline `16666d314d454f2c1745037aa6d6eae65e670318`. This is the
separate count decision requested by [CLI production test selection](cli-test-selection.md).
It authorizes no change to that design's file partitions, tags, worker split,
browser graphs or digest. The extra declarations already exist at this
revision. Adding a test directive must not change the test roster.

## One log per existing invocation

At this baseline (P) there are no separate runs of the old roster or
the additions. Keep the producer sequence below once per existing mode.
Use each producer's complete combined stdout and stderr and actual exit
status for every predicate on that row. Read and write are separate
commands with distinct prerequisites and downstream checks. Neither may
borrow the other's results.

| Task in mise.toml | Existing row | Required Darwin evidence from that row |
|---|---|---|
| verify:help-guides, lines 361–387 | full guides 8 | full 9 with exactly the original 8 and the additional 1 |
| same task | selected main 5 | exactly the same five qualified names |
| verify:gdocs-read, lines 2334–2370 | full googledocs 26 then full registry 2 | full 28 with exactly the original 26 and the additional 2, then exactly both registry names |
| verify:gdocs-write, lines 2372–2409 | same two full rows | same obligations independently |

Keep full package commands unfiltered. Never add a selector, partition
run, binary rerun, build or second mode loop to establish a count.
The old and added groups are disjoint assertions on one observed roster.
A missing original cannot be offset by another success. Keep expectations
literal and independent of the binary, source scan and observed count.

Only the guides and two Docs full totals change. This separate count
decision supersedes the literal `count 8 odin/guides` in
`google-service.md:80` solely as the full total. Require all eight by
name in the nine and keep Service tests under `tests/google_service`.
The older recipes in `noko-help.md`, `noko-gdocs-read.md` and
`noko-gdocs-write.md` describe earlier inventories (including 10 and 17).
Do not propagate those totals or rewrite historical designs. The 26 read
routes in `tests/google_docs/check.py` and 30 write commands are product
contracts, independent of the number of tests.

## Frozen selections

Each line below gives the local name of an `@(test)` declaration of type
`proc(t: ^testing.T)`. Prefix every line with the indicated package and
a dot. Keep the existing main selector order. Execution order among
names is immaterial. Helpers taking the same argument do not establish runner entries.

**guides** in `odin/guides/guides_test.odin` (8)

```
table_is_sorted_and_unique
every_body_has_the_form
bodies_name_no_machine_or_model
help_words_route
skill_is_exact
render_writes_front_matter
render_refuses_one_byte_short
root_lists_every_command_once_and_fits
```

Add `guides.productivity_help_preserves_exact_families_and_suffixes`
from `connector_productivity_test.odin`.

**main** in `odin/cmd/noko/help_main_test.odin` (5 selected)

```
guides_match_the_dispatch
guides_name_every_registered_operation
guide_branch_precedes_the_model_defaults
model_help_selects_its_text
model_help_names_every_route_and_source
```

Five is an explicit selection. Preserve the declaration and independent
drift coverage of `main.desktop_child_public_guide_drift_is_detected`
in that file. It is outside this selector. Keep
`main.productivity_help_requires_a_registered_family_handler` in
`connector_productivity_help_darwin_test.odin` and its existing distinct
five-case `RUNHOST_DRIVER=true` selection in
`tests/native_completion/productivity.sh:118`. Preserve the native
`units` verdict through `productivity/run.py` and `native_tests.main`,
the Docs contracts, discovery and journey verdicts. Retain the named
recipes and flags in `tests/productivitynative/consumer/README.md:30–31`
under their owner. A recipe alone proves no execution. Do not add
one-case runs here, widen main, run the unconfigured CLI suite or claim
that five proves coverage of other declarations.

**connector_googledocs** in `odin/connectors/googledocs`. Original
26 in file order within each block, first `googledocs_test.odin` (17),
then `read_darwin_test.odin` (1), then `write_test.odin` (8)

```
routes
arguments
numbers
unknown_commands
family_matches_the_commands
scan_values
scan_finds_the_token
reasons
scan_without_memory
scan_wipes_what_it_decodes
messages
provider_cursor_rules
no_request_without_the_starting_cursor
page_envelope_keeps_every_byte
unsynced_download_is_named
pages_build_each_url_once
large_pages_are_held_once

an_early_end_is_not_a_whole_upload

write_routes
write_arguments
guards
documents
batch_requests
a_document_is_walked_once
upload_steps
write_messages
```

Add both from `sheets_saved_test.odin` in the same package.

```
sheets_saved_rows_match_direct_and_registry
sheets_saved_batch_formula_mode_and_receipt
```

`check_receipt_room`, `check_failed_setups` and `files_folder` are helpers.
The early-end test has an explicit Darwin constraint. Do not infer a
portable 28, lower a target's gate or remove its guard. A different
selection requires separate target evidence and review.

**connector_registry** in `odin/connectors/registry/registry_test.odin`
has exactly `shipped_table_is_valid` and `bad_tables_grant_nothing`.
They call `shipped_social_inventory_and_selectors` and
`social_registration_rejects_drift_and_selector_collisions` respectively.
Both callees in `social_registry_test.odin` are private helpers. Preserve
both calls and the two-name social witness in
`tests/native_completion/social/shared.sh` and `social/matrix.json`.
No registry count change anywhere. Separately, the file allowlist in
`tests/connector_base/check.py:713–716` cannot admit `social.odin`,
`social_contract.odin` or `social_registry_test.odin`. Report that
independent conflict to its owner, without widening the allowlist here.

## Minimal implementation contract for review

Limit the count fix to the three task bodies, a test-local adapter
`tests/cli_selection_counts.py`, independent coverage in
`tests/test_completion/check.py` and the previously specified verdicts
inside `tests/help_guides/check.py:controls`. Keep shared readers, scheduling and
validation tools unchanged. No Odin API, package edge, ownership,
allocation or callback changes. No change to guide bodies, rendering,
compatibility, dispatch, goldens, wording or source witnesses. A failure
of `guides.every_body_has_the_form` or a CLI comparison remains a failure
for its owner, separately from inventory drift. Keep the Web and Gmail
guide decisions separate.

### Tasks and ownership

* Keep each `odin test` argv, adding only
  `-define:ODIN_TEST_LOG_STATE_CHANGES=true` to the four kinds of rows
  above. Preserve paths, prepared dependencies, vet and package scope,
  fatal bad memory, one thread and the mode helpers (default `-o:none`,
  speed only under `ODIN_CHECK_RELEASE=1`). No `ODIN_TEST_NAMES` or
  `-tests:` on full rows. Keep main's literal five-name define.
* In both Docs loops use `googledocs:28 registry:2`, in order. Preserve
  the private fixture cwd and TMPDIR per row, absolute package paths,
  private HOME and distinct output paths. In help use `count 9 odin/guides`
  then the existing `count 5 odin/cmd/noko` with their original options.
  Derive the adapter key from the package argument before shifting it.
  Keep the help `Finished $want tests` grep predicate on the file.
* Follow the Docs capture pattern for help too. The task owns a fresh
  `$RAVEN_RUN_DIR/unit.XXXXXXXX` per row. Redirect directly to it with
  `>"$log" 2>&1`, save the actual producer status immediately, display
  the entire file and invoke the existing
  `python3 -B "$reader" "$count" "$status" <"$log"`
  (`scripts/test_completion.py`) even on producer failure. No command
  substitution for bytes, pipes that mask status or synthetic summaries.
  Require zero producer and reader statuses independently and the help
  predicate where applicable. Then invoke the adapter once on the same
  untouched file. Require zero from it too. Fail closed on any I/O or
  verdict error, report the complete log path where available and stop
  before any later row or downstream work. Retain logs with the owning
  run. Readers borrow stdin and own no fixture, executable or child.

### Typed reader boundary

`python3 -B "$root/tests/cli_selection_counts.py" KEY COUNT STATUS <"$log"`
calls `main(argv: list[str]) -> int` with the three arguments only.
Accept keys `guides`, `main`, `googledocs`, `registry` with literal totals
9, 5, 28, 2 respectively. Require canonical decimal count and shell
status (0–255). Return 2 for usage errors, 1 with a diagnostic for
rejection including count mismatch or read failure, 0 only on success.
Read stdin once as bytes. Use explicit checks that survive Python
optimization. No names query, test invocation or source discovery.

* Store each frozen group as a `tuple[str, ...]` of qualified names.
  Validate original and additional lengths separately (8 + 1, 26 + 2)
  and single groups (5, 2). Use `native_tests.selection` on the
  concatenation to reject malformed names, duplicates and overlap.
  Preserve package prefixes, including `connector_googledocs` and
  `connector_registry`. Require each group's exact membership with
  multiplicity one and an empty remainder. Exact equality of the
  validated union with all observed names proves both partitions.
* Reuse `native_tests.clean(names, status, output)` on the complete
  decoded log. It calls `exact` and checks one successful summary,
  exact terminal multiset, zero status and no unknown-name diagnostic.
  Keep the independent completion reader's memory, failed-row,
  contradiction and report checks. Neither `complete` nor grep suffices.
  Never call the native command interface here because it executes a
  binary with a selector.
* The only extra parsing needed is for complete transition evidence.
  `native_tests.results` matches terminal substrings and discards IDs.
  Follow `tests/inboxproof/history.py:ordered_runner` for full lines
  and paired IDs. That helper assumes one Inbox case and its payload.
  Use a local `check_transitions(names: tuple[str, ...], output: str) -> None`
  raising `native_tests.Rejected` on mismatch. Require complete UTF-8,
  final newline and no NUL. For matching allow CRLF and ANSI SGR as
  in the completion reader. Inspect every line containing a runner
  marker (`Test #` or `changed state to`), including after the summary.
  Require the pinned runner's whole INFO record
  `[INFO ] --- [timestamp] Test #N package.name changed state to STATE.`
  with decimal ID. Reject quoted, partial, malformed or unknown events.
  Each expected name must have exactly one Running followed by exactly
  one Successful with the same ID before the single summary. IDs and
  names correspond one to one. Reject any other name, reused ID,
  missing, repeated, reversed, failed, skipped, unfinished or late
  transition. Allow unrelated output and arbitrary order among names.
  Confirm the record grammar against intact pinned logs. An unexplained
  format difference leaves acceptance open.

### Existing independent controls

Keep every invocation in `tests/help_guides/check.py:controls`, including its clean
four-name run, mutant builds, kept executables, timeouts, counts, name
checks and seeded selections. For `skill_anywhere`, `help_words_route`
passes and `skill_is_exact` fails. For `publish_short`,
`render_writes_front_matter` passes and `render_refuses_one_byte_short`
fails. Retain the prior design's stronger verdicts on these same runs.
Enable state logging on the existing builds, capture stderr with stdout
in order and keep the original assertions. Use `native_tests.clean`
for the four and each survivor (exit 0), `failed_only` for each intended
sole failure (exit 1) and the corresponding `clean_controls` and
`failed_controls` on synthetic data. Require the same ID and name pairing
for seeded transitions with Failed replacing Successful only for the
intended failure. Reuse the local transition check with a keyword-only
`terminal: Literal["Successful", "Failed"] = "Successful"` parameter.
Import locally inside controls to preserve the pinned provider-help
witness at line 70 used by `scripts/migration/audit_ledger.py`.
Preserve hidden-child and dispatch mutations, source, GC and
offline CLI checks and the independent flowgraph command without adding
a count to it. Keep all existing native harness controls and verdicts
including clean and intended-failure checks where used. No full log
substitutes for an existing seeded, named or fixture-specific command.

## Independent shell evidence

In `tests/test_completion/check.py` change only the two Docs entries in
`SHELL_SELECTIONS` to `(("googledocs", 28), ("registry", 2))`. Preserve
the standalone reader matrix for 26 as a historical control alongside
28 and 2, outside the producer list. Keep every other task's cases.
Extend `task_selections` and frozen `Selection` only as needed for
the added flag and independent literal expectations. Exercise the real
help body in a focused analogous case with its exact five-name argv,
full guides, flowgraph and downstream calls. Do not route flowgraph
through the new reader.

Stage the adapter and native helper with the real completion reader in
the private tree. Generate paired states from independently authored
fixture groups, never from adapter constants. Extend `SHELL_DOUBLE`
only for exact expected invocations. Journal the adapter separately and
forward the identical bytes to the real verdict. Preserve producer and
completion-reader alternation and assert the full order including
exactly one adapter per eligible row, no extra producer or selector,
and no later call after rejection. Retain argv, path, fixture, mode,
environment, interleaved streams, trailing newlines, retained file,
diagnostics, exit and terminal assertions. Keep all standalone, shell
and forced-acceptance variants including producer exit 37 with a reader
forced to zero. Independently force adapter rejection on a clean row.

Use synthetic logs for new controls. Exercise `native_tests.controls`
and `clean_controls` per distinct roster. Include clean permutations,
old full totals, equal-count substitution in each group, a duplicate
replacing a member across groups, an unlisted start alone, missing or
extra events, wrong ID, reversed order, unknown state or name,
post-summary events, malformed records and failed terminals. Include
a filtered full argv as a negative for the independent command witness.
Keep peers clean and prove each negative reaches the intended predicate.
No additional native execution for these cases.

### Existing write traversal discrepancy

Source evidence at P, also present at `8bf270fa9`. In `mise.toml:2385–2389`
the proof scan precedes this existing command and the vectors build follows it.

```text
python -B scripts/migration/formal.py .raven/raven lean prove odin/connectors/googledocs/proofs/Upload.lean
```

In `tests/test_completion/check.py:402–427`, `PYTHON_CHECKS` includes
`tests/google_docs/write_check.py` for proofs and run, but omits
`scripts/migration/formal.py`. The Python branch at 518–556 takes
`args[1]` as the script and reaches `unexpected()` (513–515, 551–553)
before the first package row. The inner tuple at 478 is recognized
only by the separate Raven branch at 579–582. This is a source-based
prediction, with no observed exit or execution log claimed.

In the offline double only, recognize exactly the displayed command
for `gdocs-write` only, require the existing inner tuple and assert
one event between scan and vectors. Reject a missing, duplicate, direct
replacement, reordered or altered call, including another interpreter,
prefix, path, task or trailing argument. Do not add the wrapper to
the general allowlist. Never execute it in the double or count the
event as proof. Keep the real proof scan, command, vectors and proof
comparison unchanged. Unrelated wrapper drift remains separately open.

## Coordinator acceptance, still open

1. Use the same-log comparison precedent in `registry-search-count.md`.
   Reuse intact evidence for identical inputs. Never schedule an
   identical check again to obtain a second verdict or for another
   report. Record P's declarations and original predicates separately
   from actual runner evidence. On each applicable full log compare
   the old help predicate or Docs reader expectation with the new one
   using the same actual status. Require a count-only explanation for
   an old rejection on otherwise clean output. A candidate log cannot
   establish a historical run. Use existing matching parent evidence
   for comparisons or mark missing baseline evidence open. Keep any
   independently required parent/candidate selection evidence under
   its owner. A blocked dependency, body failure or missing transition
   proves no count mismatch.
2. Require the real shell witness and both callers `verify:storage-soko`
   and `verify:specialist-serve`, all three real tasks and dependencies,
   package and check-mode checks, artifact inventory, relevant productivity
   and social controls, safety and final integration under coordinator
   ownership. Keep both Docs driver and wrapped CLI recipes checked by
   `tests/noko_artifact/check.py`, read and write loopback suites and both
   terminal mutant scripts. Keep the production Docs prohibition on
   registry and reverse read-task exclusions. Both the old Docs tests
   and Sheets tests import registry. The untagged Sheets edge belongs
   to the separate selection repair. No dependency waiver here.
3. Use isolated offline fixtures only. Record exact revision, commands,
   selected files, flags, names, actual statuses, complete log and report
   paths per run. Missing inputs, unprepared dependencies, unexpected
   double calls, skips, timeouts and partial logs remain open. Preserve
   existing proofs, bounds, controls and replays. Add no formal wrapper
   calls. These fixed roster comparisons need ordinary tests only.
   Only a genuinely new state machine would require a new Quint invariant,
   simulation, model check and replay, or a new exact algorithm a Lean
   theorem and proof before implementation. Neither is introduced here.

This revision records local source inspection only. Implementation,
runtime evidence, independent review and final acceptance remain open.
