# CLI outcome comparison for D48 and D57–59

Design and independent comparison record at Odin `f85d52008fa24ac6eb88e95b4a3caf3a0096fa8c`.
All Rust paths below refer to Git objects at `a5e62e1aa6e2420f1a24de437dcba95ebf516340`.
Rust assertions are source evidence only. The keys are physical lines of
`docs/migration/cli-differences.tsv`. Neither a spelling match nor a green
ledger proves a runtime outcome. Keep all ledger dispositions open.

The failures here are missing comparisons and one missing consumer sequence.
No existing expectation or product defect has been demonstrated. This file
supplies the four comparisons. After review change only
`tests/agenthook/check.py` and add observation evidence here. The outcomes
below specify what the named harnesses check. Only the evidence section
records executions. All CLI commands below start with `noko`.

## D48 · missing_catalog_paths · `noko workflow versions --before-snapshot`

The join fails because this is an option on `capabilities.tsv:189`,
`cli:workflow versions`. Catalog discovery and serve refusal answer different
questions. Rust `tests/integration/cli_workflow_versions.rs:39–115`,
`workflow_versions_paging_and_usage`, requires the second snapshot alone
after the newest with limit one, equal decoded text and JSON pages, empty
after oldest, all at 1000, missing at 2 with SNAPSHOT_NOT_FOUND, invalid at
1 with invalid snapshot cursor and bad limits/output at 2.
`src/commands/workflow/versions.rs:58–65,129–148` reverses history, locates
and excludes the cursor before limiting.

Odin `odin/cmd/noko/definition_cli_darwin.odin:96–114,582–609` resolves a
listed cursor before calling `odin/definitioncli/select.odin:86–106`.
Invariant — traverse listed rows of this owner newest first, skip through
the match, then take at most the limit. Absence of the option starts at
the newest. A missing ID cannot silently restart the page.

Reuse `tests/definition_cli/check.py:149–187,336–347` (reads and paging).
The private fixture passes config, store and project directory descriptors
through `NOKO_CATALOG_{CONFIG,STORE,PROJECT}_FD` (tests/workflow_fixture.py:25–33,
odin/catalog/fixture_fds.py:6–19). No write request is needed for versions.

* `workflow versions demo` returns 0 with pretty rows 3,2,1, only 3 current.
  JSON wraps them in snapshots. `workflow versions --limit 1 demo --before-snapshot 3 --output json`
  gives only 2, before 1 gives an empty array. The longer history tests
  1000, default 100 and 52 → 51,50. No history mutation is intended.
* Missing gives 2 and stderr containing SNAPSHOT_NOT_FOUND. Empty, ../bad
  and backslash-containing cursors give 1 and invalid snapshot cursor.
  Bad limits 0, 1001, bad and bad output give 2. Refusals require empty
  stdout and identical catalog state. Success stderr and state equality
  per successful page are unasserted. The text check covers full rows,
  not Rust's exact limited text invocation. Keep that evidence limit explicit.
  An inclusive implementation already fails the JSON cursor assertion.

## D57 · uncatalogued_live_leaves · `noko hook gemini`

Rust `tests/integration/cli_hook.rs:48–56`, `hook_four_vendors_parse`,
asserts success only for each vendor with recording off and --dry-run.
`src/commands/hook.rs:46–76,86–149` rejects a repeated flag, selects dry
run/file/stdin, captures through a reporting sink and emits a JSON result
or stderr failure. That test establishes neither a real append nor denial
durability. Local authority is `noko-agent-hook-events.md:47–73,109–115`.
Keep this receipt separate from hook intake and event delivery.

Odin `odin/hookcli/host_darwin.odin:32–45,117–160` checks argv before
input and calls record only on Append. `odin/agenthook/agenthook.odin:352–419`
validates JSON before controls, handles off before shape, and requires sink
confirmation for recorded success. Only the redacted projection may cross
the boundary. A parse failure, required shape failure or skip contributes
zero bytes. The admission proof cannot establish process output or reopen.

**Cause and change.** In tests/agenthook/check.py:19,146–166 the Gemini
line is checked in a mixed journal. Lines 169–184 and 202–218 exercise
duplicate flags and payload failures through codex. Lines 186–199 exercise
Gemini previews on an empty root. A Gemini-only append on a refused real
input could escape all three. Preserve the bytes and line numbers of
119–121, 157–158 and 188–198 pinned by scripts/migration/audit_ledger.py.
Leave VENDORS and all prior cases intact. Append one named helper before
main and include it in main's per-binary check tuple after broken_output.

Use one fresh Case.root(), Case.env(root) with synthetic workflow,
execution, node and node-execution context and NOKO_HOOK_APP_ROOT.
Check untouched initially. Each row is a fresh Case.expect or Case.refuse
child on that same root, with default redaction. Reopen hooks/captures.jsonl
via journal(root) immediately after **each** child. Require exact equality
to line("gemini", "PreToolUse") including its single LF, and modes(root)
0700/0600. Do not derive expected bytes from the first read. Case.run and
journal reject sentinel leakage. No raw inputs in evidence.

| Invocation and input | Exit | stdout | stderr | Durable result |
| --- | --- | --- | --- | --- |
| hook gemini, payload("pre-tool-use"), recording required | 0 | result("gemini","ok","PreToolUse") | empty | one normalized masked line |
| hook gemini, payload("pre-tool-use", session_id=""), required | 1 | empty | `hook error: InvalidPayload\n` | identical line |
| hook gemini --dry-run --dry-run, stdin held open with None | 2 | empty | `hook error: invalid hook arguments\n` | identical line |
| hook gemini, same valid payload as first, recording off | 0 | result("gemini","skipped") | empty | identical line |

Use NOKO_HOOK_RECORDING for required/off. The malformed case is valid JSON
with a bad required field so that required admission is actually exercised.
The result helper fixes target stdin, scope hook, command gemini and ordered
vendor, event and masked session records on success or [] on skip.
The new check must fail on an extra byte, missing line, unmasked field,
wrong exit or switched channels. Reopening here means independent file
reads across process exits. Refused children must never need sink access.
This covers process persistence only, without crash or retry guarantees.

## D58 · uncatalogued_live_leaves · `noko model show`

Rust `tests/integration/cli_catalog.rs:15–29,139–161` has
`model_list_json_shape` (nonempty string IDs, empty stderr),
`model_show_unknown_fails` (nonzero, empty stdout, diagnostic) and
`text_output_is_human_readable_and_duplicate_output_is_rejected` (readable
list and usage 2). None selects a collision. `src/commands/catalog.rs:195–219`
retains exact ID matches and prints the first or fails ModelUnknown.

Odin `odin/cmd/noko/model_cli_darwin.odin:125–170` reads the selected
namespace with provider List authority before projection.
`odin/modelcatalog/select.odin:215–220` chooses the first exact ID in
catalog order. Store errors must survive lookup. No refresh or write grant.
Reuse `tests/model_list/check.py:135–148,279–299,351–385,429–479`:

* `model show ID --output json` and `model show --output text ID` with
  `--profile-dir ROOT --profile dev` and optional `--actor ACTOR` return 0,
  empty stderr and compact first row or its exact text. compare checks
  database bytes. The shared custom ID selects antigravity in canonical
  order. An overlapping configured default has Default and Custom sources
  with empty reasoning efforts. Reverse insertion gives the same list.
  Use existing configuration and fixtures only. A last-match choice fails
  first-row equality even if list still passes.
* Unknown without profile arguments and foreign-only under profile second
  as local give 1, empty stdout, `noko: error: model: model_unknown\n`.
  A damaged second/providers.db with an otherwise known ID gives 1, empty
  stdout, `noko: error: model: invalid\n`. The harness restores the damaged
  file itself. No per-refusal byte comparison is implied. Repeated list
  output gives 2, empty stdout and nonempty stderr. List alone cannot
  witness show. No additional model test or GraphQL permission is needed.

## D59 · uncatalogued_live_leaves · `noko provider save`

Rust `tests/integration/cli_catalog.rs` anchors the following obligations.

* `provider_save_rejects_reserved_id` (31–39) expects 2, empty stdout and
  a diagnostic. `provider_refresh_is_passive` (44–85) saves successfully,
  checks availability output and restricts the stub to --version.
* `provider_remove_roundtrip` (89–121) saves, finds the ID in list JSON,
  checks show text for identity and models, removes and gets show exit 1.
  `provider_add_and_update_persist_supported_options` (165–210) changes
  key name and label, explicitly clears then supplies models, sees the new
  values without the old model and gets usage 2 for a bare update.

Rust `src/commands/catalog.rs:95–139,247–295` builds a new instance on
save/add. Update reads the old row, optionally clears declarations, then
appends unseen IDs. `crates/services/noko-modelcatalog/src/registry.rs:55–68`
validates, inserts over the ID under lock and drops the report on driver
change. The tests above do not independently prove overwrite behavior.

**Current decision.** Apply [the reopen design](repair-provider-reopen.md),
`noko-providers-graphql.md:50–90,102–116` and the typed amendment
`noko-model-list-and-show.md:17–49`. Odin
`odin/cmd/noko/providers_cli_darwin.odin:94–139,181–195,398–447` has no
save verb. It binds one operation, actor, profile and expected head.
`odin/providers/transition.odin:117–160` advances that namespace once on
admission including equality, overlays supplied fields and drops an
observation on effective change. Refusal leaves state unchanged. See
`odin/providers/proofs/Providers.lean:99–106,161–193,216` for abstract
ordering, preservation and admission and `odin/providers/model.qnt:74–87`
for bounded updates. Delivery and disk persistence need separate evidence.

Reuse `tests/providers/check.py:76–126,183–233,417–431,453–624,625–669,883`.
For CLI below use `provider` plus the verb, `--profile-dir ROOT --profile dev`,
local actor unless --actor other, and `--expected-revision N` on each
write at its indicated starting head. CLI add/update success means 0 and
both streams empty. Named refusals require empty stdout and stderr
`noko: error: provider: REASON\n`. Fresh list/show --output json require
0, empty stderr and the expected revision and projection. A, B, C denote
the three IDs read from private models.conf at 455–463.

| Witness | Outcome and effect required on reopen |
| --- | --- |
| contract, separate fixture | list at 0 creates nothing. Stale add at 4 fails 3 stale_revision without a DB. add --id fixture --driver codex with repeated --custom-model at 0 creates once. Update at 1 deduplicates. Duplicate add at 3 fails 3 exists, reserved ID fails **1 reserved**, a difference from Rust. Unsupported account/name/proxy flags give 2 and a diagnostic. |
| publication_and_reopen, setup | Sibling and foreign actor each add and refresh independently. Typed add of local typed at 2 returns revision 3 with openai, label and [A,B]. CLI refresh typed at 3 gives 0, empty stderr and a configured observation at 4. Refresh stdout is unconstrained here. |
| Equal and denied changes | update typed --driver openai --api-key-env NAME with [A,B] at 4 advances to 5 retaining the exact timestamp and report. Switching to codex with incompatible inherited name gives 2 bad_value. Typed driver switch gives PROVIDER_ERROR. Both preserve head 5 and bytes. |
| Replacement | update typed with repeated --custom-model B,C,C at 5 stores [B,C] at 6, drops A and the report. Automatic append fails this assertion. Refresh at 6 restores an observation at 7. |
| Explicit union and stale loser | Read declarations and head together, submit the full stable union [B,C,A] at 7. Reopen at 8 with report gone. Competing [B,C] at 7 gives 3 stale_revision and byte-identical head 8 state. No automatic retry. |
| Driver | Refresh at 8, then update typed --driver anthropic at 9 keeps declarations, key name and label, drops report at 10. Fresh synthetic refresh at 10 yields observed head 11. |
| Lost delivery | remove typed --output json at 10 fails 3 stale_revision before commit. At 11 with unwritable stdout, no result is delivered, exit 1, stderr `noko: error: writing the result failed\n`. Reopen at 12 with target, models and observation gone, show fails 1 missing. Retry at 11 fails 3 stale_revision, bytes unchanged. This witnesses removal delivery only. |

Reopen at 525–563 checks SQLite rows, positions, counts, observations and
fresh CLI views, preserving sibling and foreign data. Keep the typed path
separate. `provider serve --once --operation add` or `update` with the same
explicit profile and expected revision grants one authenticated Admin
saveProviderInstance request on loopback. The operator supplies the bearer
on stdin. The client sends it with the POST. Stdout announces the URL.
send/save checks redacted decoded data or opaque errors, without asserting
HTTP status or process exit there. typed checks revision +1, CLI and catalog
readback. Omitted/null preserves, label and symbolic key can change, supplied
nonempty list replaces and [] clears. CLI omission preserves, with no empty
list operand. CLI does not expose private key names in show.

**Residual differences.** Whole-row reset on an occupied ID has no equivalent
under guarded creation and partial update. Do not alias save, append
implicitly or remove and re-add. Separately, Rust
`src/composition/providers.rs:58–97` checks kind against the driver and
permits a base URL for API-key providers. Odin has no operator endpoint or
kind override here. Unsupported proxy checks do not demonstrate a runtime
base-url refusal. Leave these differences explicit without extending authority.
Passive local observation does not prove execution of the Rust version stub.

## Evidence and acceptance

Clean design baseline at the Odin SHA above, ODIN_CHECK_RELEASE unset.
The coverage inventory in `.raven/design-coverage.log` used
`git grep -nE 'gemini|VENDORS|InvalidPayload|--dry-run.*--dry-run' HEAD -- tests/agenthook/check.py`
(exit 0) and `git grep -nF '["gemini", "--dry-run", "--dry-run"]' HEAD -- tests/agenthook/check.py`
(exit 1). Source review of the generated argument loops confirms the
missing case. The literal search is diagnostic only.

`mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/design-hook.json verify:agent-hook-events`
finished with runner exit 0. Complete output `.raven/design-hook.log`,
report `.raven/design-hook.json`, shared builds including verify:packages
exit 0 in `.raven/checks.bcixe740/builds.log`, verify:agent-hook-events
exit 0 in `.raven/checks.bcixe740/verify-agent-hook-events.log`,
CLI exit 0 in `.raven/agenthook-check.g_r_n_g9/cli.log`.
The private noko-none sources assertion observed Gemini stdin success 0,
exact redacted PreToolUse result, empty stderr and the expected mixed
journal. previews observed off dry-run 0, skipped with empty records,
empty stderr and untouched root. The old suite passed without executing
the proposed four-child sequence.

For a focused before/after coverage check, search the completed gate's
cli.log with `grep -Fx 'ok noko-none gemini_receipt' FILE` for the helper
named gemini_receipt. With FILE set to the baseline CLI log above this
returned 1 (no match, recorded in `.raven/design-coverage.log`). Expect 0
after implementation. Require the actual assertions and complete passing
gate as well. D48, D58, D59 and the new D57 sequence have no runtime
verdict from this design run. After review record actual per-key outcomes,
streams, state, checked HEAD, final exits and complete log paths here for
focused probes. Preserve any blocker or unobserved field explicitly.
No synthetic success, duplicate provider scenario or second precommit suite.

### Focused implementation run

At HEAD `d2c184af0d0cb1b897a2cedf90b1b4173b2dea7f` with the harness edit
in the worktree and ODIN_CHECK_RELEASE unset, the focused command was
`mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/compare-cli-implement.json verify:agent-hook-events`.
The finished report records runner exit 0, with complete runner output in
`.raven/compare-cli-implement.log`. The outer logging shell exited 1 when
its post-run assignment used zsh's read-only `status` variable. The runner
report records `finished: true` and both task exits. Shared builds including
verify:packages exited 0 in `.raven/checks.lwe9mjo1/builds.log`.
verify:agent-hook-events exited 0 in
`.raven/checks.lwe9mjo1/verify-agent-hook-events.log`, which records the
existing Lean, Quint, replay and mutation controls and the real CLI check.
The CLI check exited 0 with complete output in
`.raven/agenthook-check.30hxjd7l/cli.log`.

D57 was observed in the offline checked executable. Required capture
exited 0 with the exact masked PreToolUse JSON on stdout and empty stderr.
The first reopen gave one normalized redacted LF-terminated line.
Required capture with the empty session ID exited 1 with empty stdout and
`hook error: InvalidPayload\n` on stderr. The duplicate flag with stdin
held open exited 2 with empty stdout and
`hook error: invalid hook arguments\n` on stderr. Disabled capture exited 0
with skipped JSON and empty stderr. Each subsequent reopen yielded the same
exact line. Every reopen checked directory mode 0700 and file mode 0600.
The exact helper marker search exited 0 in `.raven/compare-cli-coverage.log`.
The three pinned spans matched HEAD byte for byte (exit 0,
`.raven/compare-cli-witnesses.log`). This focused run covered D57.

### Sealed verification

On the sealed commit the verify stage runs the following batch once.
Keep its external report tied to that SHA without amending the checked
commit. Require finished status and every task exit 0. Preserve existing
proofs, mutation controls, dependencies, line witnesses and digests.
Use inherited internal roots, runner scratch and private homes, synthetic
offline inputs only, no visible clients, and unset ODIN_CHECK_RELEASE.
Full integration belongs to the coordinator.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/compare-cli-sealed.json \
  verify:workflow-definition-cli verify:agent-hook-events verify:model-list \
  verify:providers verify:check-modes verify:migration-ledger
```

### First sealed run

The finished report `.raven/completion/checks-run.json` records runner exit
1 on clean commit `7ca041e514f14251c56b5872a9025581ee5dcb00`. Complete task
logs are under `.raven/checks.fl1lefuw/`.

| Key and gate | Exit and complete log | Observed in the named harness |
| --- | --- | --- |
| D48 · verify:workflow-definition-cli | 0 · `verify-workflow-definition-cli.log` | Exclusive JSON page 3 → 2, oldest empty, missing exit 2 with SNAPSHOT_NOT_FOUND and invalid exit 1 with the cursor diagnostic. Refusals kept stdout empty and catalog state equal. |
| D57 · verify:agent-hook-events | 0 · `verify-agent-hook-events.log` | The four exact process results and journal checks in the focused run also passed on the sealed commit. CLI exit 0 in `.raven/agenthook-check.l7f7gafq/cli.log`. |
| D58 · verify:model-list | 0 · `verify-model-list.log` | Exact first configured match in JSON and text with empty stderr and unchanged database bytes. Unknown and foreign-only IDs gave `model_unknown`, and the damaged store gave `invalid`, each with exit 1 and empty stdout. |
| D59 · verify:providers | 0 · `verify-providers.log` | Guarded add, equal update retaining observation, replacement and explicit union, stale refusal preserving bytes, driver change clearing observation, and committed removal after output failure all passed the stream and reopen assertions above. |
| verify:check-modes | 0 · `verify-check-modes.log` | Mode checks and negative controls passed. |
| verify:migration-ledger | 1 · `verify-migration-ledger.log` | The positive report comparison in `test_missing_stale_and_omitted_report` failed with `report.stale: report differs in groups: inputs`. |

Shared builds including verify:packages exited 0 in `builds.log`. The
runtime observations have the field and scenario limits stated in each
comparison above.

The approved design's requirement to append `gemini_receipt` while keeping
the reviewed input digest is incompatible with `audit_ledger.py`'s
whole-file hashing of `tests/agenthook/check.py` in `inputs.checkout`. The
diagnostic in `.raven/compare-cli-ledger-cause.log` exited 0. It matched the
three pinned spans byte for byte, reproduced the `inputs` mismatch, and
recovered the reviewed group hash by substituting only the pre-append file
hash in memory. That identifies the digest dependency. The actual ledger
gate remains failed. Updating the reviewed central digest requires separate
authorization from this slice.
