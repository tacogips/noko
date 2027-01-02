# Rejoin the reviewed Web REST and strategy slice

## Reproduction

H is cf847754f3110cf85b8a46cd2db41c02bc112acb. R is
3e7c21638cde9efff3da567d4f2d9da996cf16fb (refs/noko-slices/r7-web-rest-strategies).
Their merge base is 8a053a7ef93752748f28b6c9a82fff1f8cf99969.
I compared both pool test diffs from that base, the resulting tree against
each parent, and R's docs/migration/web-rest-strategies.md against the
implementation. There was no local design, early review or open review file.

Complete focused probe logs are embedded here at
`docs/migration/rejoin-web-rest-strategies.md#reproduction`. Both commands
ran before any worktree edit. The first exited 1 and the second exited 2.

```text
$ git merge-tree --write-tree --name-only HEAD 3e7c21638cde9efff3da567d4f2d9da996cf16fb
f2127b13953fed0f06da48e0198a9a9e05d9e46e
odin/flowrun/pool_test.odin

Auto-merging odin/cmd/noko/main.odin
Auto-merging odin/flowrun/pool_test.odin
CONFLICT (content): Merge conflict in odin/flowrun/pool_test.odin
$ git diff --check HEAD f2127b13
odin/flowrun/pool_test.odin:212: leftover conflict marker
odin/flowrun/pool_test.odin:219: leftover conflict marker
odin/flowrun/pool_test.odin:227: leftover conflict marker
```

These are two observations of one integration failure. The preview tree
is deliberately unbuildable. No runtime failure or passing gate is inferred.
The original Web usage failures and their remedies are documented at R.
They need no second implementation.

## Resolve the worker fixture

The test setup needs repair. The product and the assertions are correct.
In odin/flowrun/pool_test.odin the base success script at 211–214 was
replaced twice. H:211–216 adds a successful input drain but still emits
a fixed model unrelated to the grant at 201. R:212–218 constructs both
records from grant.model and also drains stdin. The failure script at
H:192 can exit before submission. R:192–193 independently fixes it and
that part already merged cleanly. A whole-file choice of H loses both fixes.

The reason for ordering is visible at vendor/miko/claude/session.odin:231–260,
335–340. The parent can read before writing, can observe a broken pipe,
and normally closes input on complete submission. The fake must wait for
EOF so an early exit or terminal answer cannot race a pending write.
Keep H's vendor/miko pin b7e7cebe7f197f13efba92b4f289feca96e9c570.
There is no dependency defect or pin change.

In implementation only, inspect `git merge-base --is-ancestor R HEAD`
(substitute the full SHA) and `git rev-parse -q --verify MERGE_HEAD`.
If R is already integrated, inspect the result without merging again.
Resume a matching merge. Stop for a different pending merge. Otherwise run

```sh
git merge --no-ff --no-commit 3e7c21638cde9efff3da567d4f2d9da996cf16fb
```

Confirm the conflict inventory before editing. Keep R's failure script
with exactly one `/bin/cat >/dev/null || exit 8` before the launched
marker and exit 7. Replace the entire marked block with H's success
comment and R's five-part fmt.tprintf construction. Keep one identical
drain before either printf. Use H's single-line shell `printf '%s\n'`
format in both raw string segments, with grant.model inserted as the init
model and the modelUsage key. Only the outer five %s slots are Odin format
directives. Keep the test's controlled grant, session, usage, result bytes
and termination fields. Do not interpolate arbitrary user configuration
into a shell. No new model name, sleep, retry or relaxed status.

The invariant at odin/flowrun/host_darwin.odin:618–666,678–696 is one
publication per started worker before freeing the outcome, then exactly
one physical join before reuse. Preserve the synchronous copy at H:177–183,
the first join, nil handle, one Failed with zero bytes and marker content
at 205–210, then reset publication and retain the tracking allocator,
second join, nil handle, one Ok with exact callback bytes and zero leaks
or bad frees at 218–226. The regression is
`worker_thread_publishes_failure_after_dispatch` in test:flowrun.
The marked version cannot compile. After resolution require both branches
in the same test. Inspect both drains and both model substitutions as well,
since a single passing schedule cannot prove input ordering.

## Preserve the automatic merge

The only other overlapping edit is odin/cmd/noko/main.odin. Relative to H
remove the Web import at 21 and route the exact web tail to web_main at
preview line 707. Keep both package grant branches at 363/368, research
with research_read_run at 381 and effective validation at 600. Taking R's
whole main would silently lose these. Keep web_model_darwin.odin:22–34
with direct old-command delegation, cancellation, signal restoration and
synchronous owner destruction. Keep the other-platform default. Preserve
web/cli.odin:64–69,140–194 and collect.odin's run_collection_fixture with
default-denied Host for old callers. Only test code injects fixture TLS.

The following is the full remaining R file inventory, grouped by directory.
Names under odin end in .odin unless explicitly suffixed. Retain R's
reviewed design unmodified alongside this document.

* docs/migration/web-rest-strategies.md and odin/guides/text/web.md
* odin/cmd/noko/web_model_{darwin,other} and webmodel/{binding_darwin,turn_darwin,turn_other} under that command
* odin/connectors/registry/{family_web,registry_test}
* odin/connectors/web/{cli,collect,feed,fetch,host,html,model,output,rest,strategy,strategy_extract,strategy_memory_test,strategy_output,url,web,web_test}
* odin/connectors/webcollect/{approval,approval_darwin,approval_other,store_darwin,strategy,strategy_darwin,strategy_other}
* tests/web_fetch/{check.py,driver/main.odin,fixturetls/client.odin,fixturetls/host.fixture,mutants.py,strategies.py}

Retain the following consumer evidence for parity-integrations.md:145–147.
Registry family_web:5–8 keeps all three original reads and six added
operations. Metadata alone grants no permission.

* I06, C1149. web/rest:127–189 binds mutation intent and approval before
  one transport attempt. No redirect replay or resend on uncertain delivery.
  Require web_rest_bound (strategies.py:53) to observe actual verb, bytes,
  limits and refusal with zero traffic.
* I07, C1147/1160/1161/1118/1128. web/strategy:107–163 pins the source
  and revision. webcollect/strategy_darwin:113–182 rechecks under lock,
  syncs and replaces atomically. Require web_strategy_reopen at 141 to
  distinguish corrected fields after reopen, preserve rejected revisions
  and allow one concurrent winner.
* I08, C1140. webmodel/turn_darwin:74–154 checks scope, resolves configuration,
  reserves approval and rechecks it before one bounded turn. Require
  web_model_grant at 297 and shipped_strategies at 420 to observe zero
  unauthorized launches, one configured launch per granted action and
  validated output. Keep the exact single scratch replacement at 377–402,
  shipped negative controls and generated fixture configuration.

Keep check.py:444–451 and mutants.py:37–39,90 including rest_ignore_grant,
strategy_ignore_field and model_ignore_grant with their distinct wire,
item and launch observations. Preserve all earlier collection, memory,
sanitizer, proof, replay, mutation and release gates. Existing address and
traversal proofs do not establish worker scheduling or grant consumption.

## Independent ledger handoff

No ledger edit or ledger result here. scripts/migration/audit_ledger.py:432–446,
783–808,885–895 reads whole sources, parses exit targets and discovers
production definitions. Check both the changed Web dispatch target and
the line shift from removing the import, plus the expanded registry and
selector inputs. Git blob prefixes for main change from da62341e2a9b to
fb6d63c37494, family_web from ceb2d94c8fea to 932b78fb8477 and web/cli
from ab7f9acda60b to 495516bc05c4. Reproduce all 28 production candidates
(11 modified, 17 added) with the following inventory against the sealed
commit, comparing to the preview above. The only conflict is test-only.

```sh
git diff --raw --no-abbrev cf847754f3110cf85b8a46cd2db41c02bc112acb HEAD -- odin/cmd/noko odin/connectors | grep -v _test
```

Intersect with the actual checkout map, recompute content and span hashes
separately and compare routes, witnesses and all report groups before any
independent reconciliation. Git IDs are for attribution only. Do not
assume a mismatch is confined to inputs or change an expectation here.

## Verification

Before handoff inspect `git status --short`, compare the resolved working
files with both parents, and require no markers via
`git grep -nE '^(<<<<<<<|=======|>>>>>>>)' -- odin/flowrun/pool_test.odin`
(exit 1 with no matches). Leave staging and commit to automated verification.
On the sealed result require `git diff --check cf847754f3110cf85b8a46cd2db41c02bc112acb HEAD`
to exit 0, `git ls-files -u` empty and R an ancestor. Repeating merge-tree
on the original two parents would still reproduce the original conflict.

Use inherited internal roots, resolve the build root before changing HOME,
private HOME and scratch TMPDIR/TMP/TEMP, offline fixtures only, no UI,
live accounts or providers. Leave ODIN_CHECK_RELEASE unset and take modes
from scripts/check_modes.py. No duplicate development batch. The automatic
sealed verifier runs once for this slice.

```sh
mise exec -- python -B scripts/migration/run_checks.py verify:safety verify:packages verify:check-modes verify:web-fetch verify:connector-base verify:connector-host verify:research-mesh verify:cli-matrix verify:discovery test:flowrun
```

Record the sealed SHA, complete log paths and terminal statuses for runner
and tasks. Missing or incomplete evidence leaves the gate open. Only the
integration coordinator runs --all.
