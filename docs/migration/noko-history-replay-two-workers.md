# Launch-profile history replay scheduling

Proposed for independent Neon review at `354375f`. Implementation waits for approval.
Only the random history batch changes. The supplied 384-trace runs took
8.691, 5.713, 6.022 and 8.217 seconds with 1, 2, 2 and 1 workers respectively.
That supports testing a cap of two. It gives no release timing or load cutoff.
All real CLI calls, synchronization, binding checks and readbacks remain required.

## Entry and invariant

Keep `tests/cli_verification/launch_profiles.sh` and its offline gates intact.
In `tests/launch_profiles/history_replay_check.py` scope the runner selection
to the existing invocation
`.raven/raven quint test odin/runhost/profile_history.qnt safe 1000 60 12345`.
Raven builds the package named by `RAVEN_RUNNER`. Select a tiny test-only Odin
adapter under `history_replay/` that execs a fixed colocated Python scheduler
using pinned Python with isolated imports and bytecode disabled. Require explicit
check-owned work context. Derive the already built `history-replay` binary and
pristine tree from that private directory. Use fixed argv without a shell,
command overrides or trace-derived programs. Clear scheduling settings in children.
Leave the original runner, direct usage and serial witness, empty and mutant calls unchanged.

Raven still generates, inventories, orders and retains the traces. Accept exactly
1,000 distinct existing ITF paths in the supplied order for this entry. Never
rediscover, rewrite, sort or rename them. For argv A of length n, use [A] or
the two slices A[:k], A[k:] with k = n // 2. The half-open index ranges meet
at k and cover [0,n) once, so concatenation equals A even for odd n. Reject
empty input and keep a singleton serial. Each worker executes one whole slice
in order through the original `q.run_cli(driver)`. Completion order is immaterial.
Success requires every position exactly once. Never retry, resample or reduce work.

Sample one-minute load once at dispatch. Use two workers only for at least
two available CPUs and finite nonnegative load at or below half the CPU count.
Use the process CPU count where supported, respecting affinity, otherwise the
host count where unrestricted. Unknown capacity, unavailable metrics, errors
or higher load select one. Half capacity leaves roughly half the CPUs free
for replay and other work on a shared host. This is a conservative heuristic.

## Isolation and failure boundary

* For each dispatch create new private worker directories and copy all nine
  fixtures directly from pristine with symlinks preserved. Set separate
  `HISTORY_FIXTURES` roots including writable stores, locks and capture files.
  Never seed from a used copy. Separate processes isolate stdout redirection.
  Every status, resume and cancel still calls `runhost.process_main` with the
  same grants, snapshots, log observations, output comparisons and real refusals.
* The fixture `log` files name external records used by sealed providers.
  Keep those paths. Before starting any worker snapshot every distinct target
  from pristine, including absence, file identity, modification metadata and
  exact bytes. Compare again after **all** children are reaped, including on
  failure, before returning to Raven. Fail on observation errors, creation,
  removal, replacement or change. An append between per-action checks must fail.
* Use foreground subprocesses with separate file-backed stdout and stderr.
  Track each successful spawn immediately. Enforce a common monotonic deadline
  within the existing 5,400-second outer timeout, reserving cleanup time.
  On spawn error, failure, cancellation or timeout terminate outstanding siblings,
  escalate to kill after bounded grace and wait for every child in finally.
  Cover the entire owned Raven process group on outer interruption or timeout
  and reap Raven. No detached work, fallback or surviving workers.
* Require one completed result per slice, zero exit and stdout exactly
  `Replayed N traces (profile-history) leaks=0 bad_frees=0` plus one newline,
  with N equal to that slice length. Check the sum against n.
* A passing worker may write to stderr. The unchanged `invoke` redirects only
  stdout, so expected refusals from `runhost.process_main` write lines there.
  The whole stderr byte stream must full-match
  `(?:noko: workflow (?:status|resume|cancel): [a-z_]+\n)*`. Empty is valid.
  Anything else rejects the batch, including usage, memory, leak or replay
  failure reports, stray text, an unterminated line or a line with a suffix.
  Trace comparison still judges every refusal.
* Reject signals, mismatches, bad memory, absent, partial, extra or malformed
  output even if another worker passes. Relay accepted and rejected diagnostics
  unchanged, with original filenames, in slice order. Return failure inside the
  runner so Raven retains its evidence. Require Raven success and a single
  validated batch report in the check. Report actual counts, load, capacity,
  worker choice and elapsed time.

## Acceptance

Run fast checks from the existing Python gate. Exhaust sizes 0 through 1,000
with indexed paths for both choices, checking rejection, nonempty slices,
balance, order, disjointness and coverage. Exercise threshold equality and
both sides, missing and invalid metrics, one CPU and large capacity. Inject
measurements only in local tests. Run the real binary on the same small odd
set of directed traces through both schedules even on busy hosts. Include
refused steps and require both schedules to pass with their real refusal lines
on stderr. Check actual argv, results and isolated roots. Dirty a disposable copy and verify its sibling,
pristine and next dispatch remain clean.

Reject wrong counts, compensating counts, missing and duplicate results,
stray bytes, leaks and bad frees. Accept empty stderr and valid refusal lines.
Reject other stderr, alone or mixed with valid lines, including runner
diagnostics, another verb and an unterminated line. Exercise a real failing trace,
signal, timeout and second-spawn failure with a live sibling. Verify bounded
cleanup, no retry and ordered errors. Change a disposable shared log between
observations and test absent-to-present and unreadable cases. Test controls
cannot override the normal command or certify a real replay.

Keep `probes`, `publish`, `build_fixtures`, legacy writer generation, public
and private access probes, Lean and Quint checks, all eight witnesses,
missing-fixture `ACTION_REJECTED`, five targeted step-one `STATE_MISMATCH`
mutants and their current-run controls. No production, vendor, model, tool,
dependency or proof changes. Any new nontrivial algorithm or state machine
requires separate reviewed Lean or Quint coverage before proceeding.

Neon reviews hardcodes, clarity, process ownership, scheduling soundness and
equivalence. The verification node owns `git diff --check HEAD`, the supplied
scope and structural guard and `mise run --jobs 1 build:hako-sqlite ::: test:launch-profiles`
including the real 1,000 traces. Follow AGENTS scratch isolation and keep
generated Raven material under `.raven`. Record measured counts, worker choice,
elapsed time, final exit statuses and complete log paths. Incomplete evidence
leaves the gate open. The coordinator owns integration via `mise run test`.

## Private worker fixtures (approved)

The scheduler above is in place. Change only where its disposable fixtures
live and who removes them. In `noko-history-private-io-abba` the same binary
replayed all eight directed witnesses 16 times each (128 traces per run).
Fresh copies of the same pristine store took 13.786 s on the checkout,
2.038 s and 1.701 s on native private temp, then 11.089 s on the checkout.
Only copy placement varied. These observations give no release time or speed guarantee.

### Ownership and placement

The outer Python check owns one fresh run per random batch, outside the
Raven process group. Use the same owner around direct scheduler tests.
Install cancellation handling before allocation and keep it through cleanup.
Follow the `mise.toml` pattern with fixed foreground argv, checking each exit
and single path result. Before any HOME change, resolve
`getconf DARWIN_USER_TEMP_DIR` to an existing absolute physical directory
owned by the current user and private to that user. Reject empty, relative,
root, shared or unsafe paths. Check ancestors for untrusted write access.
Reject links or foreign directories below the resolved base before use.
Use the equivalent of

```sh
root=$(ODIN_BUILD_ROOT="$user_tmp/odin" python3 -B scripts/odin_paths.py)
private=$(mktemp -d "$root/run.XXXXXXXX")
```

Here `user_tmp` is the validated physical path. Require the helper's real
checkout directory directly under that `odin`, then a new user-owned 0700
run directly under it. Record its identity immediately. Fail closed on setup
errors. Never fall back to ambient temp or accept a cleanup path from a child.

Pass the run location only in the check-owned batch context. Validate it
before copying and strip that setting from worker environments. In
`scheduler.run_batch` keep the dispatch and stdout/stderr files under owned
`.raven` work. Give each worker a fresh private directory under the run.
Set its TMPDIR, TMP and TEMP there and HISTORY_FIXTURES to its fixtures
subdirectory. Copy each pristine `fx*/store` there preserving symlinks.
Keep `capture` local to that fixture. Expose rid, grant, log and expected
through read-only use of links to the original pristine files in `.raven`.
Never redirect a launch record. Keep pristine, binaries, build scratch,
proofs, logs and all traces including failures under the existing work.
Leave the observer and both log checks intact. No change to scheduling,
serial calls, reads, syncs, faults, counts or failure rules. No cache or retry.

On every exit, including partial setup, stop and reap workers as above.
The parent must finish group shutdown, reap the leader and confirm the group
is gone even if Raven exits early or the scheduler is killed. Only then
remove the exact recorded run in outer cleanup, without following links.
Never sweep siblings or remove either parent directory. Fail loudly on
surviving processes, changed identity or cleanup error. Never delete through
a replacement path. A child's finally block cannot be the only cleanup.

### Acceptance additions

Keep every check above. In both forced real schedules inspect live paths,
ownership, mode, worker environment, fresh independent stores, actual capture,
unchanged log bindings and retained work files. Verify removal after return.
Reject bad discovery, unsafe ancestors, escaping links and invalid helper
results before replay. Use disposable sentinels outside the run to detect
over-deletion and link traversal.

Check cleanup after copy and spawn errors, mismatch, timeout, parent
interruption during setup and replay, early leader exit and forced kill of
a scheduler with a live worker. Include a child that ignores TERM. Assert
no surviving group or run, no reuse, intact sentinels and retained failure
evidence. Cleanup errors must fail the gate. Neon should review containment,
signal windows and equivalence before edits. The verification node keeps
the commands and evidence requirements above. The coordinator owns integration.
