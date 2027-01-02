# R4-F4 workflow usage

First design against `24cd7bf`. Await explicit approval from read-only design review before implementation. Verification remains open.

## Ownership and integration

The shipped standalone route is `cmd/noko → planhost/cli.execute_run → flowplan/local.execute → flowrun.run`. Its Darwin bridge calls `agent_job_run` and clears the worker record at join. The durable effect pool calls `agent_job`. Both currently free the adapter outcome after publishing only status and text.

Keep `odin/flowrun` free of `odin/agentusage`. The recovery gate in `odin/recovery/check.py` forbids that edge and the isolated replay tree built by `odin/planhost/check.py` copies only planhost, flowplan, flowrun, flowgraph and adapter. Flowrun keeps only the dependency free pieces. These are the value snapshot, the checked copy API and a bounded per run collector of accepted attempt snapshots. Flowrun already imports `vendor/miko/agent`, so the snapshot uses `agent.Usage` directly.

Add a small package `odin/flowusage`. It imports `odin/flowrun` and `odin/agentusage`. It owns the ledger fold, the checked conversion and the summary rendering. Put argv handling in `odin/planhost/cli`, which imports `odin/flowusage`. Keep arithmetic in `odin/agentusage`. Leave scheduler policy, projections, admission, grants, provider arguments, routing, dependencies and reviewed contracts unchanged. No edits to runhost or storage.

One hook outside flowrun is needed. `odin/flowplan/local/execute.odin` completes a successful recovery substitution with `fr.job_complete(slot.job, .Ok, recovery_text)` and no adapter capture. Add a `recovery` bool on `flowrun.Job`, set by `local.complete` on that path only, and no other behavior change. Flowrun uses it to exclude the substitution from collection. A missing capture on an accepted agent job without that flag stays `.Internal`. The two cases are then distinct. Today `odin/planhost/cli/host_darwin.odin` never maps a status to `.Recoverable`, so the flag is inert on the shipped route and tested with a synthetic local run.

* Give each stable `Job` a value snapshot with the issued ticket, grant route and Miko `agent.Usage`, plus a validity bit distinct from field presence. Retain no references to the adapter, grant, prompt, result or worker record. Clear evidence on every begin including reuse, refused starts and early exits.
* Both workers use the same checked capture before completion and `free_step_outcome`. Require `map_outcome` success with full evidence and clean teardown. Capture the projected effect's matching ticket. Write before the callback or release store. Keep existing callback signatures and text ownership. The callback can publish through `local.complete` without losing the snapshot. No worker mutates shared totals.
* Expose a checked value copy from flowrun after physical join and before job reuse. Require a joined matching attempt, verified bounded success and valid text. Reject unjoined, mismatched, revoked or drained results. A ready poll alone gives no authority. Keep the original route even where the ledger lacks a provider mapping. Never relabel Antigravity.
* Future runhost integration belongs at `coordinator.odin` after `effect_pool_join` in the captured envelope branch. Copy before freeing the slot. Bind the copy to the existing durable run, generation, dispatch identity and route. Stage it with the verified receipt for the same accepted commit. Reject stale owners and lost results. Reconcile unknown commits by that identity before counting again. A worker snapshot alone proves no durable acceptance. This lane delivers the public handoff only.

## Checked settlement

One fresh invocation owns one optional bounded collector of accepted attempt snapshots through all joins. The collector lives in `odin/flowrun` and holds plain values only. Pass it through the existing run configuration. The ledger fold below runs in `odin/flowusage` after the run returns success. Allocate with the caller allocator before dispatch only when requested. On allocation failure return out of memory with no launch. Wipe and free on every exit. Disabled runs incur no ledger allocation or accounting failure.

The invariant is one row per accepted successful agent attempt and no other rows. Index by ticket serial 1 through 256 within the run. Check the entire issued ticket including step, wave and item against the live owner and check the route. A repeated step with a new issued serial is distinct. Never synthesize retries. Ignore exact redelivery without mutation. Reject conflicting reuse, invalid dimensions and foreign tickets without overwriting evidence.

Record after physical join at the successful scheduler acceptance in both ordinary and wave paths, including the final sink. The boolean from `settle` also accepts failures. Require actual success after validation. Exclude local work, recovery substitutions marked by the `recovery` flag, refused starts, invalid text, unknown outcomes, failed attempts and cleanup joins. Preserve cancellation and deadline precedence. Drain all started workers. Never publish a failed or cancelled run, even after earlier successes.

For a successful run `odin/flowusage` folds collected rows in ascending serial order, skipping nonagent gaps. Use a private fresh ledger. Check `init`, `reserve`, `finish` and `summary(.All)`. Use ticket dimensions directly, generation 1 and route ID 1 for the single standalone Claude grant, Claude stream transport and one Success/Replace receipt at sequence and epoch 1. Require zero pending and exactly the accepted count sealed. Discard incomplete settlement on any error. Missing capture on an accepted agent, unsupported mapping, conflict, invalid presence, conversion range, overflow or formatting failure yields `.Internal` before answer delivery. Latch accounting errors separately so existing execution failures win. Never wrap, clamp or publish a prefix of the ledger.

## Standalone contract

Recognize one bare `--usage` only in the standalone option region before the final operand or after the leading `--file FILE` pair. Remove it in bounded local storage before existing normalization and `fr.decide`. Preserve all 13 existing option tokens. Reject duplicates, equals forms, displaced operands, missing values and mixed help before IO. Keep exact existing help and default bytes. Leave shared parsing, store, review and AI routes untouched.

After successful execution and disarm, write one complete ASCII line with LF to stderr before any stdout. Use at most 512 bytes including LF and check capacity before writing. For two successful replies from the existing Claude fixture the exact line is

```
noko: workflow usage attempts=2 input=24 output=4 cached=10 total=? reasoning=? cost_usd=1.000000000
```

Use unsigned decimal sums only for fields complete across every accepted row. Empty usage still counts as one attempt. Missing or partial fields print `?`. Explicit zero prints `0`. Show complete cost in USD with nine fractional digits from checked nanodollars. Never derive total, add cache twice, sum context gauges or count stream events. Zero agent attempts prints the same line with count zero and every measure unknown.

Use the existing all-bytes writer. A failed summary write returns `.Write_Failed` and suppresses stdout. A later answer or newline failure returns the same error without replaying the summary. Bytes already written cannot be recalled. Keep fixed diagnostics and release the result on every path. Never include raw frames, identifiers, prompts, paths or provider errors in reporting.

## Acceptance plan

Add `tests/workflow_usage` and a pinned `verify:workflow-usage` task in `mise.toml` with the existing test aggregate dependency. Fail on missing tools, skipped cases, leaks, incomplete logs or unexpected mutant results.

1. Build real `odin/cmd/noko` in debug and `-o:speed`. Exercise both forms with the unchanged offline Claude fixture. Assert exact exit, streams, launch count and unchanged argv for default, single, repeated and reversed fanout completions. Check the two-reply line above against independent constants. Cover local-only, maximal options, malformed flags, denied admission, malformed frames, timeout, cancellation and late siblings. Check sentinel absence. Inject ordered writer failures and test closed pipes.
2. Run native tracking-allocator tests through both workers and the real bridge. Include allocation refusal, callback and direct publication, outcome wipe, slot reuse, repeated reads, cancellation after readiness and drain. An independent importing Odin consumer must drive the public durable pool through begin, ready, join and reuse with the offline fixture. Also feed synthetic `Step_Outcome` values through the same public production capture decision. Check evidence loss, cleanup failure, unknown reason, wrong ticket and route, stale copy isolation and every presence bit. No test-only settlement implementation.
3. Check missing versus zero, partial rows, invalid cost, absent garbage, rounding boundaries, maximum serial, step and item, duplicate and conflicting attempts, short buffers and two maximum u64 inputs summing to 36893488147419103230. Exercise checked range failure. Valid 256-row single-interval sums are below 2^72. Do not manufacture reachable u128 overflow.
4. Prove in runnable Lean with pinned Raven that inserting a fresh accepted serial adds exactly one contribution and one known count iff present for each field. Prove replay and rejection preserve the fold, distinct inserts commute and the bounded sum fits u128. No admits or new axioms. This covers normalized rows, leaving conversion, worker synchronization and IO to existing proofs and native checks.
5. Check Quint with deterministic witnesses for issue, ready, join, accept, retry, duplicate, conflict, reverse order, missing, zero, cancel, drain and publication. Record operation and inputs from init onward. Replay decoded inputs through public production decisions from a separate importer. Compare status, identities, counts, sums, completeness and publication after init and every step. Require specific mismatches for mutants that count on ready, merge by step, double count, treat missing as zero or publish after cancellation. Compilation failures do not count as kills.
6. Check compiler import lists with the package design `deps.py` helper before and after. Require flowrun and agentusage from `odin/flowusage` and from `odin/planhost/cli`. Require flowrun from the external consumer. Forbid `odin/agentusage` in `odin/flowrun`, runhost, runstore and CLI dependencies in flowrun and flowusage, and provider drivers in agentusage. Confirm that `verify:recovery` and `test:planhost` stay unchanged and green, including the isolated replay tree copy list. Add a synthetic local run test where a `.Recoverable` substitution is excluded and a missing capture on an agent job fails `.Internal`. Verify the public copy survives reuse without private field access.

Use synthetic data only. Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Create `mktemp -d "$root/run.XXXXXXXX"` for private HOME, workdir and TMPDIR, TMP and TEMP. Use a minimal fixture environment. Keep unique build and trace directories separate under `.raven`. Clean only owned scratch and build paths. Retain full logs, seeds and failing traces. Minimize confirmed regressions under tests. No live providers, credentials, user data, GUI or external services.

The verification node runs these foreground commands once and records each exit status and complete log path. The coordinator owns integrated `mise run test`.

```sh
git diff --check HEAD
mise run --jobs 1 verify:workflow-usage ::: test:flowrun ::: test:usage-route ::: test:agentusage
```

## Implementation notes

Flowrun adds `usage.odin` with `Usage_Snapshot`, `Usage_Collector`, `usage_collect` and `job_usage_copy`. The Darwin hosts call the public `usage_capture` before publishing. `flowusage` holds `fold`, `settle`, `render` and `summary_line`. `planhost/cli/decide.odin` holds `strip_usage`. `execute_admitted` writes the line to stderr when `Run_Config.usage` is set.

Integration for a later durable lane. After `effect_pool_join` call `job_usage_copy(job, ticket)` before the slot is begun again. Bind the copy to the durable identity and persist it with the verified receipt. Runhost, its schema and other CLI routes are untouched.

`job_usage_copy` also rejects a job whose owner has a stop requested, and `effect_pool_drain` clears every slot usage. `MAX_USAGE_TAIL` is 16 so the maximal strict form is accepted.

Replay and mutants. `verify:workflow-usage` writes ITF traces with `quint test --out-itf`. `native/itf_test.odin` replays each trace from init through `usage_collect` and `settle` and compares the model variables after every state. `native/durable_test.odin` drives `Effect_Pool` against the offline Claude fixture prepared by `prepare.py`. `mutants.py` builds five single edit mutants of flowrun and flowusage in a scratch copy and requires each to fail the native suite. The hand written witness tables stay as a second check.

Open items. Nothing here is verified until the gate runs.
