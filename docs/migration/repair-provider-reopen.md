# Guarded provider publication and reopen (CLI D59, P2, P5)

Design for independent review at `b90de3330c71f20015470e0c7ffcc9d608b88ca7`.
Only extend `tests/providers/check.py` and
`odin/providers/store/store_darwin_test.odin` after approval. The gaps are
in the checks. No change to product behavior, grammar, drivers, endpoint,
privileges, schema, dependencies, tasks or existing expectations. Report a
contradiction on clean product separately and leave it open.

## Basis and limits

Apply [partial saves](noko-model-list-and-show.md#L34-L49) lines 34–49 and
[provider operations](noko-providers-graphql.md#L85-L90) lines 50–90.
An admitted write changes only the selected namespace and advances its
checked head once, including an equal save. A refusal changes nothing.
A supplied list replaces declarations in first-occurrence order. Omission
retains each field. Only an effective change evicts the selected observation.
Delivery can fail after publication. Reopen before deciding what happened.

`odin/providers/proofs/Providers.lean:99–106,161–193,216` proves stable
membership, uniqueness and order, rejection and read preservation, admission
guards and namespace isolation in the abstract model. The bounded update
in `odin/providers/model.qnt:74–87` distinguishes replacement, omission
and equal reports. Neither establishes CLI decoding, SQL durability or
descriptor delivery. Keep those process and store witnesses separate.

## Replacement and driver changes

At `tests/providers/check.py:173–187` the old singleton occurs first in
the update. Appending and deduplicating gives the same answer as replacement.
Lines 218–235 refresh without the subsequent change. Lines 459–474 test
typed partial updates but the CLI follows a clear, and 491–524 race writers.
None forces a CLI driver switch on a populated, observed row. Keep these,
the typed refusal table at 525–546 and the independent default-profile
witness in `tests/default_root/cli_check.py:183–201` intact.

Add one isolated scenario per binary beside the loop at 681–689, using a
new Env label to avoid changing the revision script or legacy schema.
Use the existing private models.conf in Env (49–57). Read three distinct
nonempty user IDs from its three routes and verify the corresponding
built-in projections. Assign them A, B, C so B sorts after C. These letters
stand for configured values throughout. Use save/send, private_row and
untouched (400–428) with their existing local ID `typed`.

* Seed a local codex sibling with its own declaration and an `other` actor
  registration with the same ID as the target and distinct content. Refresh
  both under their own heads. Use typed add for local `typed`, openai,
  a nonempty label, KEY_NAME and [A,B]. Check the returned identity, label,
  declarations and next revision. Refresh this ID from a private mode 0600
  provider-observations file as configured. Include matching sibling and
  foreign lines for their own refreshes. Assert real observation rows for all
  three before relying on preservation. Use only the offline Env.
* At the observed head submit an explicit CLI update with the same driver,
  symbolic name and [A,B]. Require the identical stored observation including
  driver, state and time, and the identical public report. Only revision
  changes. At the new head try CLI driver codex alone (inherited name is
  incompatible, exit 2 bad_value) and typed update to anthropic alone
  (compatible name, forbidden driver change, exact FAILED). Keep the
  observation through both. This isolates `keep_driver` at
  `odin/cmd/noko/providers_serve_darwin.odin:415` from effective environment
  validation in `odin/providers/transition.odin:53–66`.
* Send repeated CLI --custom-model values [B,C,C] alone. Require exactly
  [B,C], with A absent and no report. This fails on append, sorting or
  retaining the obsolete report. Refresh the target again. From the new
  read at revision r form the **complete** stable union of [B,C] with
  [C,A] in the caller. Submit [B,C,A] with --expected-revision r. Require
  exactly [B,C,A] and eviction. Submit a competing union based on the
  same old snapshot (e.g. [B,C] union [B]) at r. Require exit 3
  stale_revision and unchanged [B,C,A]. Never rebase automatically.
* Refresh the target again and update with only --driver anthropic and
  the current guard. Require the new driver, original label, KEY_NAME,
  [B,C,A] and no observation. For the delivery case below refresh under
  the new driver using an updated matching source line.

The local revision sequence is sibling add 1, sibling refresh 2, typed
add 3, refresh 4, equal update 5, replacement 6, refresh 7, union 8,
refresh 9, driver change 10, refresh 11 and lost-result removal 12.
The foreign head stays at 2 after its own add and refresh. Refusals consume
no revision. Track expected heads independently from zero per actor. Require exit 0 and empty stderr for CLI success, empty stdout
for add/update. Check each surviving target immediately with separate fresh JSON
show and list processes (entry alone calls list). Require identical revision
strings at old + 1, one exact matching non-built-in provider, ordered
custom_models and the full effective models. API-key drivers have no profile
default (`odin/providers/catalog.odin:50–54,75–82,131–145`). Expect custom
sources only with empty reasoning_efforts. Check the sibling's configured
default first with its trusted effort and a distinct custom entry after it.
Keep built-ins and all other public rows fixed. Check availability, failures
and probed_at against the private report, or null, [], null after eviction.
The CLI omits label and environment by design
(`odin/cmd/noko/providers_cli_darwin.odin:295–338,364–380`).

Independently reopen SQLite after each step. Use private_row for driver,
environment and label, ordered (position, model) starting at zero, exact
observation rows and local head revision and all three counts reconciled
to the rows (`odin/providers/store/store_darwin.odin:68–71,290–372`).
Close connections in finally. Compare untouched against the populated
baseline and re-list the foreign actor including its head. For every refusal
check exact diagnostic or typed response, identical database bytes, rows
and views. Extend channel checks at 74–79, 107–124 and 400–407 to cover
KEY_NAME, NOKO_OTHER_NAME and OPENAI_API_KEY as well as SECRET and TOKEN on public output, including
the listener announcement and direct subprocess below. Never echo sensitive
channels on failure. Allow the symbolic name only in private configuration
and requests. Check that key material never reaches the database.

## Transaction boundary

`odin/providers/store/store_darwin_test.odin:193–217` injects only on add.
A rollback that loses an existing report or a committed update that leaves
the old row would escape. Extend the same FAULTS test after revision 2,
keeping every add assertion and the disabled-fault failure. Check the
existing snapshot allocation error before use and free the local once.
Use refresh(2) with the existing synchronous counted source and fixed time
as at 170–190. Require revision 3 and populated reports on one and two.
Capture the two by-value registrations and active reports from load in
bounded local values, including built-ins. Use relabel(3) targeting one.
No new model literal, allocation owner, callback or thread is needed.

1. Inject Before_Commit. Expect IO and empty output (zero revision and
   counts). Load must still show 3, both original registrations with all
   declarations, and every original report.
2. Inject After_Commit on that same guarded update. Expect Uncertain and
   empty output. Load must show 4, exactly the label from the command on
   one, unchanged two and exactly the previous reports minus one's.
   Compare active entries by ID, including time, and exact counts. Replay
   the revision-3 command without injection, expect Stale, empty output
   and the same revision-4 image after load.

The locked write at `odin/providers/store/store_darwin.odin:528–566`
clears failed output. Lines 478–482 bracket COMMIT. Only this injected
postcommit fault is known to occur after success. General uncertainty
does not guarantee a write. The expected delta follows
`odin/providers/transition.odin:135–157`.

## Lost result versus refusal

`tests/providers/check.py:208–215,596–615` checks delivered removal and
writer death without forcing a failed response write. In
`odin/cmd/noko/providers_cli_darwin.odin:424–443` mutation precedes
rendering and write_all. Returning stale on failed delivery would tell
the caller that a committed write was refused.

Use the populated final target above. First run remove with an old guard
through Env.refused, expecting 3 stale_revision and complete preservation.
Then run the same remove at current head h with JSON output through
subprocess.run using Env.bin, loc, env, cwd, timeout and captured stderr.
Pass a context-managed file opened rb on os.devnull as stdout. A write
must fail deterministically without a pipe race. Require exit 1 and exactly
`noko: error: writing the result failed\n` on stderr. A signal, stale
diagnostic or successful exit fails. Continue checking state even if the
diagnostic assertion fails. Reopen list at h+1 equal to the prior list
minus only the target, show missing (1), and verify no target registration,
declarations or report, exact head counts and unchanged unrelated rows
and foreign view. Retry with normal stdout and the original h. Require
3 stale_revision before missing-target lookup (transition.odin:32–38),
empty stdout and unchanged reopened bytes, heads, rows and views.

## Verification and review

Run in the foreground from the applicable checkout. Keep release unset
and use the task's existing compile modes, private HOME and scratch.
The three reports below correspond to base, isolated wrong implementation
with extended tests, and restored clean implementation respectively.

```sh
unset ODIN_CHECK_RELEASE
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/repair-provider-reopen-before.json verify:providers verify:safety
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/repair-provider-reopen-new-mutant.json verify:providers verify:safety
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/repair-provider-reopen-checks.json verify:providers verify:safety
```

For the old-gate control use the same second command with report basename
`repair-provider-reopen-old-mutant-retry.json` and the original tests.
For the discriminator, change only the failed stdout branch at
`odin/cmd/noko/providers_cli_darwin.odin:440–443` in a private scratch
copy. Replace the diagnostic and return 1 with
`return provider_fail(.Stale)`. This preserves the real commit but
misreports its outcome. The exact diff is in
`.raven/completion/lost-result.diff`. Resolve
`root=$(python3 -B scripts/odin_paths.py)` first, use
`run=$(mktemp -d "$root/run.XXXXXXXX")`, set TMPDIR, TMP and TEMP to it,
and isolate output under this checkout's .raven with RAVEN_BUILD_ROOT.
Exclude generated Raven and Apalache links when copying. Preserve reports
and logs outside the disposable copy. Clean up only that run on exit.
Require the extended check to fail specifically on lost-result status and
diagnostic while the reopened state shows the commit. A build error,
timeout or unrelated failure gives no discrimination. Keep the minimal
sequence in tests/providers/check.py. No mutant in the product tree.

Keep native counts 7/7/4, private import probes, Providers Lean audit,
Quint check, all directed and seeded replay, eight named mutant rejections
and clean replay before and after. Keep all existing process assertions
and safety checks. Record exact commit, dirty state, runner and build exits,
each task exit and complete log paths. Require finished reports. Independent
design review precedes implementation and independent implementation review
must cover the clean checked commit. No acceptance inferred from this design.

### Design-stage evidence

All paths below are relative to this checkout's .raven, resolved here as
`/Volumes/NVME 4TB/builds/raven/r1-repair-provider-reopen-2a961d5533598814`.
All design runs use the base commit above. For each completed run the
three files in its listed directory are `builds.log`,
`verify-providers.log` and `verify-safety.log`, respectively.
Reports are under `completion/`.

* First scratch attempt, `repair-provider-reopen-old-mutant.json`,
  dirty only for the described mutation. Runner 1, shared build 1,
  neither check ran. Full log
  `completion/mutant-builds/probe-188dbaabb6b3439c/checks.2p36h6z0/builds.log`.
  The copied Hako output link still pointed to the source checkout.
  Excluding copied output links fixes scratch setup without dependency edits.
* Clean baseline, `repair-provider-reopen-before.json`, logs
  `checks.bwesxxxh/`. Shared builds including packages 0, providers 0
  (1611 checks, zero failures), safety 0, runner 0.
* Isolated false-stale mutation, `repair-provider-reopen-old-mutant-retry.json`,
  logs `completion/mutant-builds/probe-def6763e6279109e/checks.58d8sv5h/`.
  Only the CLI branch differed. Shared builds including packages 0,
  providers 0 (1615 checks, zero failures), safety 0, runner 0.
  Both completed provider runs replayed 47 traces and rejected all eight
  existing mutants. The extra wrong implementation survived the old gate.
  Rejection by the proposed process assertion and the restored pass remain
  implementation evidence to collect.
