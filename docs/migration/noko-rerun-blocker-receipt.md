# RC6 rerun blocker receipt

First design at `0d990b7`. Implementation waits for explicit approval by
read-only design review. Keep the contracts in `noko-rerun-evidence.md`,
`noko-durable-plan.md` and `noko-run-progress.md`.

## Findings

* A settled failure reaches `diagnose_unreached` or the required slot
  decision in `select_resolve`. Both return a structured `Select_Status`.
  `derive_run` saves it in `Derive_Outcome.select`. `report_select` keeps
  only the code. Unpublished `rerun_main` calls `write_error_line`.
  The exact generic line is frozen in `tests/rerun_evidence/processes.py`.
* Printing the saved status directly would bypass checks. `select_run`
  returns on resolution failure before ancestry and final head checks.
  `derive_parent_read`, ordinary kind enforcement and grant matching come
  later on the success path. Selection alone grants no disclosure right.
* `fold_issue` rejects `Replace_Reserve`. This invalidates the fold.
  It cannot silently select an older success. `NOKOHST4` is monitored.
  Its normal reopen checks journal and progress entries together through
  `Progress_Ctx`. Ordinary committed replay lacks that joint check.
  Runstate replaces only a dispatched active key with an absent receipt.
  It retains the ticket and raises the attempt. An accepted success
  cannot precede that operation on the same ticket. A failed replacement
  can exist there but this CLI cannot derive from that binding.
* Keep monitored sessions unsupported even without a replacement.
  Keep model, profile, question and unknown bindings out. Add no binding,
  journal tag, fallback reader or new recovery transition. Preserve
  ordinary `Recover` fencing of open attempts. Keep the stronger ordered
  history regression below independent of journal reachability.

## Checked contract

Only change an authorized, unpublished `workflow rerun` blocker.
Exit 1 with empty stdout and one ASCII stderr line ending in LF.
For a failed second item the wire form is

```text
noko: workflow rerun: rerun_blocked step=1 wave=1 item=1 reason=latest_failed
```

Use the existing `rerunevidence.Instance` and lineage decimal spelling.
Use unsigned u32 values without padding. Zero is valid for step and item.
Check the admitted step index, ticket and wave bounds before indexing.
Ordinary instances have wave and item zero. Workers require a verified
wave and the matching worker and declared item index. Bound the line
to 128 bytes including LF. Allow only `latest_failed` and `latest_revoked`
for witnessed failure and unlaunched fenced work respectively. Never
interpolate names, argv, paths, prompts, payloads, hashes, grants or
raw errors. This is an ephemeral diagnostic. Write no receipt file.

1. Use the existing confirmed terminal and full replay under one live
   owner and token. Require exact source, policy, header, revision, chain,
   receipt and terminal agreement. Keep the admitted plan pin, derived
   seed, manifest, depth and ancestor checks. Reject ambiguous or
   uncertain work before diagnosis. Never infer a blocker from a blob.
2. For each required instance choose the last authorized attempt in
   committed revision and issue index order before testing success.
   Require strictly increasing attempts per instance. Reject overflow,
   disorder, duplicate slots and mismatched closes. Only latest success
   can supply an origin. A later failure shadows every earlier success.
   Open, revoked, missing and uncertain evidence also prevent carry.
   Return no usable prefix on refusal.
3. Preserve the first failing required slot in declaration order.
   For an unreached target use the existing committed ticket candidates
   and plan reachability. Prefer failure over a fenced sibling and keep
   the first serial on ties. Require the exact winning instance and
   latest disposition. Never name an unissued item or guess from static
   edges alone. Selecting the producer uses its own prerequisites.
4. In the derive path validate disclosure while the parent remains
   pinned. Share the success path's ordinary kind, source admission,
   pin and current grant checks. Allow only already supported ordinary
   legacy, ordinary plan and verified derived parents. Require exact
   agent grant presence and sealed fingerprint, owner and read visibility.
   Recheck derived ancestry, named pins, owner and selected revision and
   digest before releasing the decision. Never create a child to do this.
   On any failed check suppress detail and retain the prior generic
   refusal for that path. Never upgrade a storage error to a blocker.
5. Keep a separate zero-default disclosure value in the derive outcome.
   Only the checked branch can set it. Require matching unpublished
   blocked status at rendering. Build the entire line before one write.
   A failed write stays exit 1 with no retry or publication. Preserve
   every other byte and exit including usage, unknown, unreached,
   unsupported, denied, corrupt, stale and published child outcomes.
   Keep status, events, diff, lineage and root result read-only and
   unchanged. GraphQL and catalog integration remain separate.

## Ownership

Keep the pure reason and instance projection beside `decide` in
`odin/rerunevidence`. Use a small public value decision shared by
production and external replay. Keep its core-only import boundary.
`odin/runhost` owns plan and ticket validation, native authority checks
and private rerun formatting. Do not change shared error formatting.
Borrow views only under their pins. Copy only scalar receipt fields.
Use fixed builder storage. Keep caller allocator cleanup, zeroing,
selection release and descriptor closure on all exits. Refusal returns
nil selection. Do not retain trace slices or grant material.

## Offline acceptance

Run real `odin/cmd/noko` processes in `-debug -o:none` and `-o:speed`.
Use private synthetic stores and the existing local fixture driver.
Count physical calls independently of committed dispatches. For every
pre-create denial snapshot the store and require unchanged source,
both fresh destination names absent, zero child records, receipts and
launches. Preserve existing names on collision. Check exact streams,
exit, bounds and absence of fixture markers.

* Strengthen the exact generic assertion for `fail_wave.json` to the
  exact extended line for item zero. Keep the producer rerun that
  publishes a fresh wave and fails again. Cover a linear failure,
  renamed steps, a fenced sibling, the join and a further descendant.
  Check unrelated branches and unknown targets retain their old errors.
* For a recoverable fixture use the real history approach in
  `selection_names_the_failed_producer_and_regenerates_from_it`.
  Commit and confirm a supported agent wave with item one settled
  failed using normal prepare, append and receipt APIs and a matching
  synthetic grant. Verify reopen through the real CLI. A dead agent
  maps to Lost and must stay uncertain. Never relabel it as failed.
  Refuse downstream with the exact item. Restore the synthetic worker
  and rerun the producer from that same parent under a fresh ID.
  Require two new calls, fresh keys and changed results, then one join.
  Reopen and rerun the join from the repaired child. Require two ordered
  origins from that child, exact Refs, distinct new deliveries, identical
  joined bytes and zero producer calls. Recheck the original refusal.
  Also use a CLI-created successful source with reverse completion.
* Independently delete either artifact, change bytes at equal length,
  swap keys, revoke access, omit or change the grant and substitute
  source, plan pin, receipt, manifest or ancestor. Repeat authority
  denials on a blocked source. Race head or owner loss before disclosure.
  Require no detail on failed validation. Keep malformed records,
  stale replies, unsupported bindings, magic swaps, legacy replacement
  tags and broken output regressions. Exercise genuine monitored
  replacement failure through the existing joint path and require
  rerun refusal without ordinary fallback.
* Retain `selection_fold_lets_a_newer_failed_attempt_shadow_an_older_success`.
  Feed ordered success then higher failed attempt through production
  resolution and receipt projection. Require the same instance,
  `latest_failed` and zero carry. Never forge a second terminal.
  Test zero, maxima, overflow, invalid reasons and short buffers.
  Track allocations with bad memory fatal in both modes. Sweep allocation
  failures and verify cleanup and no stale detail on reuse.

## Proof and integration

Extend the runnable Lean list specification beside rerunevidence.
For well ordered bounded history and distinct slots with a successful
prefix, append a newer failure for the next required instance. Prove
zero carry and exact blocker regardless of prior success. Prove the
authorized projection preserves that instance and reason and a false
visibility guard yields no detail. Check boundary vectors against Odin.
Audit axioms and forbid placeholders. Verified inputs and authority
are assumptions. Native replay, IO and memory need separate checks.

Model issue, settle, replace, revoke, select, restore and reopen in Quint.
Record operation and inputs from init. Require deterministic witnesses
for shadowing, sibling priority, hidden detail, producer repair and
ordered two-slot reuse plus seeded ITF runs. Replay decoded inputs only
from an external Odin package through production decisions. Compare
admission, count, ordered origins, visibility, tuple and reason at init
and each step. Require passing baseline, specific mismatches for stale
fallback, swapped item, erased reason and ignored authority mutants,
then restored pass. Keep seed and minimized failing regression under
tests. Check external public imports and run the existing dependency
helper before and after with all rerunevidence exclusions intact.

After approval add `verify:rerun-blocker` beside `verify:rerun-evidence`
in `mise.toml` and the test aggregate. Use pinned mise tools and Raven
builds run. Separate binaries by mode, traces and complete logs under
the owned `.raven` run. Resolve `root=$(python3 -B scripts/odin_paths.py)`
before changing HOME. Use `mktemp -d "$root/run.XXXXXXXX"` for isolated
HOME, TMPDIR, TMP, TEMP and fixtures. Clean only that private run.
No live providers, secrets, user data, network, services or UI.
Fail closed on missing tools, skipped cases or incomplete logs.

Verification owns one foreground run of each command.

```sh
git diff --check HEAD
mise run --jobs 1 verify:rerun-blocker ::: verify:rerun-evidence
```

Record final exits and complete log paths. The coordinator runs
`mise run test` on integrated sources. Preserve dependency pins,
existing proofs, independent gates and final review. No checks claimed
at design time.
