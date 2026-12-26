# Process ownership audit

Design against clean HEAD `6464b7eb7f679cdbd606b4e54cd6f1f2a7847a1f` (all locations and observations below unless explicitly marked). Original claims come from `docs/migration/noko-open-findings.md:22–26`. All three concern Python check ownership. No service or Odin behavior, pinned dependency, expectation, proof, build configuration or count changes. The controls below are additions. Design and implementation require separate independent reviews. No finding is closed here.

## SVC-D163 · confirmed in the shared check

The concurrent drain keeps all output. In `tests/owned.py:270–333`, line 298 bounds a read, but 300 appends every successful read, including during the second pump. Line 328 copies both buffers and 331 caches them. A deadline limits time, not bytes.

**Contract and cost.** The only call is `tests/one_shot.py:409–431`. Its URL has already been consumed with a separate 4096-byte line bound. Its HTTP reply has a separate 16 MiB socket limit (28,120,157). Neither occupies these pipes. The rerun race (`tests/graphql_rerun/check.py:699–732`) has three hosts and needs clean status, complete HTTP results and no exchange failure. There is no large pipe payload required there. Match the full 1 MiB diagnostic flood of `tests/one_shot_test.py:14–29,73–79` as an inclusive **1,048,576 bytes per stream per pending child**, independent for stdout and stderr. This gives at most 6 MiB of logical captured data for three hosts, plus a bounded read, allocation overhead and at most another 6 MiB while freezing to bytes. This is a harness budget, not a bound on Python RSS, HTTP buffers or prior single-child results.

**Patch in tests/owned.py.** Name the constant beside READ_BYTES. Inside settle_all track overflow separately for each (index, stream) across both pumps. On a nonempty read append only if it fits in the remaining budget. At first excess record one fixed, payload-free error naming that stream and limit, clear that buffer and latch discard for that stream. Consume all subsequent bytes through EOF or the existing deadlines, retaining nothing further for that stream. Keep reading the other stream independently to detect both errors. No early return, unregister on overflow, extra wait or per-chunk error. Preserve the deadline, kill, final pump, wait, close, ordering and cache paths. A non-overflow stream is exact until the bound. An overflow is irreversible, even after exit zero.

When either stream overflowed, publish both streams empty for that child before constructing and caching Ended. A cut could expose part of a bearer that Host._screen (one_shot.py:232–241) could no longer match. No partial diagnostic may be shown later through finish, evidence or a repeated collection. Keep exit, timeout and all errors. The existing race turns errors into failure on an otherwise clean exchange and retains an earlier failure or ECHOED. one_winner rejects any failure. Leave settle, reap, already collected entries and the HTTP code alone.

**Controls.** Add real pipe children under the existing fallback owner in `tests/verdicts_test.py`. Pair an exact-limit writer with independent stdout-only, stderr-only and simultaneous excess, varying the last write by one byte and by several reads. Require byte equality at the boundary, exactly one error per offending stream, no payload in either cached stream on overflow, successful peer output and original order. Repeat collection and check closed descriptors and actual child statuses. Synchronize a held writer after excess with a ready marker or pipe handshake, drain alongside a finite peer, require the shared timeout to kill and reap only the late child and keep its overflow error once. Use bounded fallback cleanup even on assertion failure.

Extend `tests/one_shot_test.py` using require and the local SERVE protocol. Race three real loopback hosts with valid 200 responses and zero exits. Put the flood before the response, test equality and excess on each pipe, split a synthetic bearer at the cut and check both the displayed Trip and cached result. Require a failure only for the offending host, successful peers, closed listeners, reaps and repeat-safe close. Keep existing echo tests. Reject removing the bound, accepting truncation silently, treating equality as excess, leaking a prefix or ceasing to drain. Exercise through `verify:configuration-admin` (both Python modes at `tests/graphql_admin_configuration/gate.py:103–107`) and retain the real rerun race.

## SYS-B51 · confirmed in the sandbox harness

The outer timeout can leave another process group alive. `tests/sandbox_run/check.py:85–116` starts a new session per wrapper, then only kills its group when poll says it is live. A wrapper already reaped is skipped. The plugin path at 340–345 also registers a session. The command intentionally leads another group (`odin/sandbox/run_darwin.odin:128–154`). Killing the wrapper bypasses its waitid, TERM, KILL and reap loop (326–408). The direct fallback kills at check.py:55–59,236,248,300 trust printed numbers after exit. Neither that nor a snapshot followed by killpg proves ownership at signal time.

**Invariant.** Apply the ownership rationale of `docs/migration/noko-sandbox.md:378–397` (I5 and I6) to the check. Never send a signal to a released numeric identity. Preserve the product verdict before cleanup. Reap direct children and independently require disappearance of descendants. A harness cannot waitpid a reparented grandchild.

**Change only tests/sandbox_run/check.py.**

1. Give each case its own fresh session by running the body of run_cases.one in a private invocation of the same script with start_new_session=True. Keep the three parent workers, case selection, names, inputs and failure mapping including plugin_caller. Dispatch by fixed CASES name, no recursive suite. Require worker PID = SID = PGID. Keep this worker alive until cleanup completes. Start each wrapper (also plugin_caller) with process_group=0 in that session, keeping existing streams, launcher, arguments, cwd, environment and direct Popen handle. Register immediately. No preexec_fn or fork from worker threads. Only this case can create groups in this session.
2. Retain the real command timeouts and verdicts. Bound both blocking PID reads (241,294) with a monotonic deadline, finite line length and unbuffered reads. Keep PID observations for assertions only. Remove kill_leftover calls in favor of unconditional session cleanup. Keep the INT and HUP probes on unreaped direct wrappers. Run close on every exit including failed setup after spawn. Preserve the first exception and append cleanup errors, or fail the named case for cleanup errors alone. Keep folder permission repair independent.
3. On exceptional exit request TERM of still-owned live direct wrappers first so their normal stop loop can run. Use one monotonic grace budget (5 s), then a shared 5 s forced cleanup budget, never another PROCESS_LIMIT per child. Close pending stdin and keep draining or close abandoned readers. Poll and reap all wrappers, including ones with no pipes. On every close, even with all wrappers reaped, enumerate numeric PID and PGID rows with bounded /bin/ps -axo pid=,pgid= and filter by getsid(pid) == worker PID. Ignore vanished rows, reject unexpected observation errors. Exclude the worker, its own group and IDs <= 1. Do not inspect command lines, environments or marker files for authority. Unexpected survivors after normal completion fail the case even if cleanup succeeds.
4. For remaining groups use a short synchronous helper spawned by this worker with process_group=candidate, null streams, close_fds and a bounded wait. The kernel must admit it to that existing group in this session. Have it verify the actual group and session and signal **its own** group with os.kill(0, sig) while a member. Ignore TERM in the helper before sending TERM. Expect the KILL helper itself to die by KILL. Reap every helper. A vanished or foreign group cannot be joined, and no stale numeric kill follows a failed join. Even if a helper creates a group at its own newly assigned PID it cannot affect a foreign session. Rescan on races and through escalation, including groups whose leader exited. Require a final empty session apart from the worker and no outstanding direct child. Treat failed enumeration, unexpected helper failure or deadline expiry as a failed check. Bound every subprocess and wait by remaining time. Keep the outer worker wait longer than the case's existing cumulative operation bounds plus cleanup. This covers the sandbox's SETPGROUP contract, not a command escaping into another session.
5. Add a focused control under run mode before normal cases, leaving the mutant matrix and case set untouched. Use the same case worker, a synthetic wrapper and a TERM-ignoring separate group holding a pipe. Synchronize after handler installation and group creation. Force a short communicate timeout with wrapper live and again after wrapper wait returned zero. Require the original timeout, TERM survival, forced escalation, eventual absence, closed pipes, collected direct statuses and a bounded elapsed time. Repeat with a group member still holding the pipe after its leader exits. Keep a release channel and finite self-expiry as independent rescue. Observe failure before rescue. Inject stale and foreign candidates with a protected sibling in a different session, confirm no signal or change to the sibling, and reap it independently. A wrapper-only or poll-gated cleanup must fail. Keep background_child and cancelled assertions ahead of rescue so leader_only still fails exactly background_child.

## SVC-D154 · owner fix present, descendant cleanup still defective

The original P1 was an exceptional Models v3 exit bypassing owner collection. At `56b927ccec2d0e3d469f1a8b02c65494cda612bb`, tests/graphql_models/check.py:330–331 only called mc.cleanup. Commit `541cb3786c33440d6aa7cef185f3b79efa9d12e6` added the nested finally now at 330–336. Keep that order. Current v3_cases starts owners at 208 and 230. The first is deliberately held, the second is normally collected immediately. In `tests/launch_profiles/check.py:88–92,1009–1024` spawn registers a session leader, drain kills that group, communicates and clears the registry. Its outlived count measures owners only. A completed first owner can remain registered after communicate at 224, so an unconditional later killpg can also address a released number.

A held fake is in another group in **both** observations. The protocol fixture waits at `tests/launch_profiles/fake_provider.py:62–76,177,223` for up to 40 seconds. Waiting for natural expiry would mask the defect. Separate provider groups are intentional (see `vendor/miko` at `8eaa64a17a0db8cdfc6244ceead06682bd7b374b`, process/sys_darwin.odin:282–288). The Models harness owns its offline fixture lifetime. No pin repair is implicated.

**Patch only tests/graphql_models/check.py.** Mirror the reviewed Launches invariant in `tests/owned.py:500–533,559–571`. Publish permanent stop before owner drain, then prove all started fakes released their shared lock. A late starter takes the lock and observes stop before executing any protocol. Keep this signal outside provider HOME. In the freshly loaded private lp module prepend owned.FIXTURE_PRELUDE to its FAKE before creating any Case, binding the prelude's single HOME lookup to repr(str(lp.WORK)) with an exact one-occurrence guard. Leave provider environment, generated protocol body, grants and model sources intact. Each invocation has a unique WORK. Do not edit the launch-profile gate or shared prelude.

On exit touch lp.WORK/closed, retire successfully communicated handles from lp.procs before handing unreaped owners to lp.drain (no poll-then-signal and no signal to a reaped PID). Keep a snapshot of registered handles to verify status and close remaining pipes. If an exception occurred between reap and stream close, close those streams too. Always attempt drain, bounded owned.wait_unlocked(lp.WORK, 5), and mc.cleanup independently in that order, including on stop publication or drain error. Continue reporting nonzero outlived through the existing check. Preserve the primary exception by attaching secondary errors as notes and recording cleanup failures as gate failures. A clean body with cleanup errors must fail. Never target a PID from a launch record.

**Controls.** Exercise the same protected body and finally as run_binary with fresh imported modules per fault. Use a local spawn wrapper or callback with the case and role at both actual call sites. Hold the second default as well for fault 2. At each selected start prove registration, wait boundedly for a complete launch marker, verify the held fake is live and the shared lock excludes an exclusive observer, then raise a unique sentinel. In fault 2 complete the first workflow normally. Assert the same exception object, exactly one drain before mc.cleanup, empty registry, actual owner statuses, closed streams, lock available and disappearance of every recorded fake within the cleanup budget. Check presence before and absence after by observation only. Do not accept a stop file or empty list alone. Maintain independent bounded fallback release and collection after assertions. Include a late-start control, a drain-error control proving mc still runs and a negative control disabling fixture stop with the owner still drained. The latter must detect the held fake before emergency release. Run in addition to all ordinary comparisons and leak checks, without clearing their failures. Use the configured role grants, no new model literals.

## Handoff

SVC-S32 at `tests/hook_intake/process/check.py:76,98,283` concerns references to completed subprocesses and sockets across the hook matrix. Independent follow-up must demonstrate retirement through that matrix and failure paths. No hook change, verification or closure here. The one-shot HTTP routes, launch profile implementation and central ledger remain read-only.

## Reproduction evidence

Scratch copies of the above HEAD used the same shared runner and private homes. An extra diagnostic import in the copied verdicts entry point ran before the intact tests. The Models probes used the baseline .raven/check/noko, actual run_binary and real offline scripted launches. No scratch source is proposed for acceptance. Complete logs are retained at these checkout-relative paths under `.raven/completion/`. Each report.json is in its process-probe directory. The command for each was `mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report "$dest/report.json" verify:verdicts` with dest the respective absolute process-probe directory.

| Attempt | Runner exit | Full log paths relative to .raven/completion/ | Interpretation |
|---|---:|---|---|
| 1 | 1 | `process-probe/checks.gxt8vuvt/builds.log` | Copied Raven output was a directory where the configured link was required. No task ran. |
| 2 | 1 | `process-probe2/probe-3780851986059b5f/checks.7dzg_gbx/builds.log` | Scratch build-root override conflicted with the existing Hako output link. No task ran. Used normal placement thereafter. |
| 3 | 1 | `process-probe3/checks.7uigsl4t/builds.log`, `process-probe3/checks.7uigsl4t/verify-verdicts.log` | Original drain and wrapper faults observed. Linked runhost correctly rejected another checkout's Raven run. Copied runhost for subsequent probes. |
| 4 | 1 | `process-probe4/checks.0exj_dsr/builds.log`, `process-probe4/checks.0exj_dsr/verify-verdicts.log` | Original Models fault observed, experimental drain and group helper exercised. Seam guard failed because the scratch copy lacked odin/cmd/noko. Restored that source path without changing the guard. |
| 5 | 0 | `process-probe5/checks.07_aghw5/builds.log`, `process-probe5/checks.07_aghw5/verify-verdicts.log` | Experimental fixture stop, drain and group helper. Also 44 + 87 + 87 existing controls passed. |

* **D154, attempts 4 → 5.** Wrap the selected lp.spawn to wait for the held default's launch marker and throw immediately after successful registration. Instrument drain and mc.cleanup without replacing their work. In both runs each held PID was outside the owner's group. Both faults propagated the same sentinel object, drain reported zero survivors, registry length zero, then mc cleanup ran. Owner codes were [-9] and [0, -9]. At HEAD both held PIDs still existed after a 3 s observation window, then fallback published releases. With the private lock prelude, stop publication, filtering collected owners and waiting for unlock, both disappeared within that window before fallback. This isolates the missing descendant stop from the historical owner fix.
* **D163, attempts 3 → 5.** Write N bytes to each pipe alongside a 17-byte-per-pipe peer. HEAD returned both full lengths with no error for N = 1048576, 1048577 and 2097152. The scratch latch retained both at equality and returned empty streams plus exactly one stdout and one stderr error at each excess. Peer lengths stayed 17, all exits zero, no timeout. The prototype bounded accumulation and suppressed results at publication. The proposed immediate clear further releases storage.
* **B51, attempts 3 → 5.** A private Python wrapper started a TERM-ignoring group leader inheriting the pipes. After readiness, communicate timed out at 0.2 s. HEAD close left it alive with wrapper status -9 and again with wrapper already waited at 0. Independent release confirmed both gone. The scratch session worker used wrapper process_group=0, then after the old close selected the known held member from ps by PID and session, joined its group from a helper and signalled group zero. In both runs the child survived TERM (helper 0), disappeared after KILL (helper -9) before release, and stayed gone. This demonstrates the signalling primitive only. The final scan must cover all case groups without needing a known PID.

These are observations from diagnostic probes, not passing gates for the proposed code. Still open until implementation are the complete negative controls, selective overflow and timeout, bearer and cache assertions, late fixture and cleanup errors, broad session enumeration, leader loss, foreign/recycled group rejection and both reviews.

## Baseline and implementation verification

Clean baseline command (foreground, release mode unset, private per-task HOME, offline fixtures, one worker):

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/process-baseline.json verify:verdicts verify:graphql-rerun verify:configuration-admin verify:graphql-models verify:sandbox-run
```

The runner exited 0, finished true, at `6464b7eb7f679cdbd606b4e54cd6f1f2a7847a1f`. Complete report in `.raven/completion/process-baseline.json`. Full logs relative to the checkout:

| Task | Exit | Log |
|---|---:|---|
| Shared builds including verify:packages | 0 | `.raven/checks.6qjgns28/builds.log` |
| verify:verdicts | 0 | `.raven/checks.6qjgns28/verify-verdicts.log` |
| verify:graphql-rerun | 0 | `.raven/checks.6qjgns28/verify-graphql-rerun.log` |
| verify:configuration-admin | 0 | `.raven/checks.6qjgns28/verify-configuration-admin.log` |
| verify:graphql-models | 0 | `.raven/checks.6qjgns28/verify-graphql-models.log` |
| verify:sandbox-run | 0 | `.raven/checks.6qjgns28/verify-sandbox-run.log` |

Baseline totals include 44 + 87 + 87 verdict controls, 909 rerun checks, 405 configuration checks over 8 fixtures with both one-shot controls exiting 0, and 308 Models conditions. Both sandbox replay mutants diverged, all nine driver mutants failed only their assigned case, including leader_only → background_child, and the final clean run passed.

The implementation is checked as a working-tree patch on reviewed HEAD
`6280ed7594b7649fc224391a1147fc99b5c2e4c3`. The completion gate owns the
implementation commit and its subsequent checks and review.

The focused command was `mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/process-sandbox.json verify:sandbox-run`.
The runner finished with exit 0. Shared builds including `verify:packages`
exited 0 in `.raven/checks.lx9thguh/builds.log`, and `verify:sandbox-run`
exited 0 in `.raven/checks.lx9thguh/verify-sandbox-run.log`.

**SYS-B51 implementation witness.** Both the driver and CLI runs preserved the
communicate timeout with a live wrapper, a collected wrapper, and a group
whose leader had exited. Every wrapper was collected. The held member recorded TERM and
disappeared during forced cleanup before independent release. The helper
rejected a released group and a protected group in another session. The 30
traces replayed, both stop-order replay mutants diverged, and the nine driver
mutants failed only their assigned case, including `leader_only` in
`background_child`. The final clean run passed.

The first full attempt used the baseline task list with
`--report .raven/completion/process-implementation.json` and exited 1. Its
`verify:verdicts` task exited 1 in `.raven/checks.tr630v3p/verify-verdicts.log`.
The 46 shared verdict controls passed. Five existing adapter subcases raised
`AttributeError` because Models setup tried to initialize launch-profile
files on the drain-only double returned by their loader. The repair prepares
the private module during its real import and keeps the existing drain and
cleanup contract that the adapter controls exercise at the protected call site.
The standalone retry
`mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/process-verdicts-retry.json verify:verdicts`
finished with runner and task exit 0. The complete logs are
`.raven/checks.c42ub1j7/builds.log` and
`.raven/checks.c42ub1j7/verify-verdicts.log`. The retry passed 46 shared
controls and both 87-test adapter suites.

**SVC-D163 implementation witness.** The shared controls exercised exact
capture, excess on either pipe and both pipes, and an overflowing child
that hit the common deadline while its peer exited zero. They checked
collected statuses, closed pipes, and the cached result. Configuration
Admin ran the one-shot controls in both Python modes. Three real loopback
replies returned 200 from hosts that exited zero. The exact pair of streams
survived and the two overflowing hosts failed with their corresponding
stream error. Their displayed and cached output was empty, including the
bearer prefix at the cut, and the listeners closed. The real rerun race
passed as part of 909 checks. Configuration Admin passed 405 conditions over
8 fixtures.

**SVC-D154 implementation witness.** The two v3 faults retained their
original exception and observed owner exits `[-9]` and `[0, -9]`. Both
verified the separate held provider group before the fault and the empty
owner registry, reaped owners, closed pipes, released lock, and absent fakes
after cleanup. The injected drain error was recorded and model-check cleanup
ran. Suppressing the stop was rejected while the fake was still held, before
the independent release. A fixture started after closure exited 143 with
empty output and no launch record. The Models gate passed 338 conditions
with zero failures, including the original comparisons and the new controls.

### Final slice verification

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/process-verified.json verify:verdicts verify:graphql-rerun verify:configuration-admin verify:graphql-models verify:sandbox-run
```

The runner exited 0 and marked the report finished. It checked
`6280ed7594b7649fc224391a1147fc99b5c2e4c3` with the local implementation
patch. The SHA-256 of the binary diff for the five Python files was
`be400644e5f1613dc64b6cc8f93ecfc881611d384bdc947129bd66edb4e68523`.

| Task | Exit | Complete log relative to the checkout |
|---|---:|---|
| Shared builds including verify:packages | 0 | `.raven/checks.2qnf249j/builds.log` |
| verify:verdicts | 0 | `.raven/checks.2qnf249j/verify-verdicts.log` |
| verify:graphql-rerun | 0 | `.raven/checks.2qnf249j/verify-graphql-rerun.log` |
| verify:configuration-admin | 0 | `.raven/checks.2qnf249j/verify-configuration-admin.log` |
| verify:graphql-models | 0 | `.raven/checks.2qnf249j/verify-graphql-models.log` |
| verify:sandbox-run | 0 | `.raven/checks.2qnf249j/verify-sandbox-run.log` |
