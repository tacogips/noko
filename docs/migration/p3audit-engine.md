# Partial construction in host and store fixtures

All eight verdicts below refer to clean HEAD `6464b7eb7f679cdbd606b4e54cd6f1f2a7847a1f` (the assigned base). Line numbers refer to that revision. Seven findings concern test setup. ENG-R141 concerns a previously repaired check. No production, dependency, recovery, CLI expectation, proof, workflow or gate change is justified. This is a design for independent review. The checkout contains no implementation from these experiments.

## Contract and test method

Apply the ownership rules in the Odin coding skill §§1–6, 10 and the safety guide §§1–5. At each acquisition, either retain exactly the successful prefix with one cleanup per resource or publish a complete fixture. On failure publish nothing, stop before the next operation and finish unwinding before returning. Stable addresses matter because the owner stores its own address (`odin/runstore/acquire_darwin.odin:17–54,73–100`). Its lock and duplicate root are separate from the caller's directory. A release error consumes the resource. Never retry close. Report cleanup errors independently of setup failure. Check cleanup before returning status, since a defer cannot revise a copied result.

Change only the test files named in the sections below, relative to `odin/`, and this design. Add rows inside existing tests, with private setup helpers shared by the fault and normal paths. Keep all test names, counts and selections. For expected refusals return a typed stage or false from an inner helper. The outer normal path must assert success, and an injected row must assert the precise failure. Do not rely on a logged expectation to stop execution.

* Use a per-row allocator over the test tracking allocator, scoped to fixture acquisitions. Record successful pointer, requested size and allocator in fixed storage outside the fault stream. Fail alloc or growing resize number 1 through the measured clean count, one at a time, then run one past the end. Preserve the old block on failed resize. Forward frees, check each live identity once and require empty tracking, zero bad frees and a hit at the requested index. The heap-backed counter at `runhost/runhost_test.odin:449–478` alone cannot detect mismatched identities. Keep test diagnostics, production execution and worker allocations outside the injection. Keep the allocator alive through every release.
* Check error **and** pointer or exact length before use. Arm cleanup immediately. For other acquisitions refuse each step in order via local inputs or a test-only operation seam. Record calls, successful owners, releases and the first forbidden downstream call. Require no survivors, then a fresh successful execution. On partial construction also call finish again on cleared state and prove the counts stay fixed. For negative controls restore each old omission in scratch and require the corresponding row to fail on its own observation, independently of any crash or timeout.
* Keep every native run on fatal bad memory, one test thread, private HOME, offline synthetic inputs and no UI. For model-bearing rows use a checked private test configuration as in `runhost/prompt_stress_test.odin:28–44`. Read a nonempty configured value once per fixture and reuse that value for creation, binding and resume, including the second root at `cleanup_release_darwin_test.odin:269`. Keep the existing paths, profile and route semantics. No literal model or provider call.

## ENG-R086 — session after host creation

**Confirmed fixture defect.** `runhost/prompt_issue_test.odin:60–78,100–105` stores through an unchecked session and arms two cleanups too late. `runhost/prompt_drive_darwin.odin:36–43,53–84` installs Prompt_Live before progress allocation, transfers the host only on attach and closes an attached host through prompt_release. `runhost/execute.odin:506–516` stores the pool before Runner allocation. Destruction tolerates a missing runner (`flowrun/pool_darwin.odin:115–157`).

In the existing journal-walk test, use an iteration-local owner for the newly created host. Require success and a nonnil host. Register checked close immediately while unattached. Check Session allocation before any field access, initialize its allocator and arm a single partial teardown before prompt_new. On attach clear the separate owning slot and keep h only as a borrow. On every exit destroy/join a nonnil pool, free its shell through s.a, clear it, release progress then prompt, assert no cleanup_failed, free the session with its original allocator and close any still-unattached host exactly once. Keep the world, grant, host and allocator valid through join. No direct release of borrowed plan or heads.

**Witness.** Probe 6 runhost stopped before the nil store at allocation 1. With the real prompt_new and make_pool and the original cleanup boundaries, failures 2–5 left 0, 1, 0, 1 blocks respectively. Probe 7 left zero throughout. That isolated sequence omitted host attachment. Probe 8 added real hosts and the configured grant value. It installed prompt_host_seam before setup and the same counter on the attach platform (see `runhost/prompt_host_darwin.odin:148–178`). All six rows released four descriptors, with zero outstanding blocks. Only rows 4–6 attached and only 6 built the pool. Set the release counter immediately before teardown if the row includes journal steps, so intervening releases cannot mask a missing close. In the permanent row create a fresh real host for each of Session, Prompt_Live, Progress_State, Effect_Pool and Runner refusal. Observe exactly one host close on the correct side of attach, no open descriptors under the root and no worker. Include a post-attach early return. Retain all four time/signal rows, one walk and only the one-millisecond positive issue.

## ENG-R093 — replay and singleton workspaces

**Confirmed fixture defect.** `runstore/committed_test.odin:60–90` allocates live, a and b together and can enter create before noticing a missing replay buffer. `runstore/family_disk_test.odin:191–198,634–645` passes an unchecked singleton workspace to create in both paths. These are mandatory test inputs.

Use a small test-only checked workspace constructor for one, two or three entries. Allocate sequentially, retain each pointer immediately and unwind the prefix in reverse on refusal. Return only the complete set. Register teardown before create and ensure the live owner is closed or detached from borrowed workspace state before storage is freed. Preserve existing plan, lock, journal and directory cleanup. Check plan pointer and code together.

**Witness.** Probe 6 runstore reached successful create with live and a present and b nil, and stopped at line 639 before singleton create. Probe 7 refused both. Probe 8 separately tested the three-entry allocation loop. Acquired and released counts matched at 0, 1, 2 and 3. Extend the replay close test and family snapshot test to deny each index including after one and two successes. Assert zero create/replay/rebuild calls on incomplete input and no workspace left. On success retain both ordered releases, every failure mask, empty publications, unchanged cursor, reason precedence, successful revision one, wrong generation and singleton Unsupported with two releases.

## ENG-R094 — partial family, review and V2 rigs

**Confirmed fixture defects.** `runstore/family_disk_test.odin:39–88` and `runstore/review_store_test.odin:66–117` dereference unchecked heap fixtures and can acquire an owner with half a pair. Review delays its plan check. `runstore/reconcile_test.odin:291–318` already owns a root and lock before plan and pair construction. Create uses only a and can publish a nil scratch.

* Build family and review at stable heap addresses. Check allocation, private directory creation, open, metadata, each plan (parent, child, wrong child or review), shape/header where applicable, each distinct workspace, and token plus acquisition status before publication. Arm directory removal only after creation and relative cleanup only after open. Use a local building pointer and a success flag. On failure close a live owner once, remove created entries, close the root, remove the directory, release each nonnil workspace and plan and free the fixture. Keep any intentionally failed owner close visible to its existing assertion. Do not copy an owner or free a named return.
* Initialize V2 in caller storage. Register v2_finish on unsuccessful start immediately after root transfer. Check plan, a, b and create in order. Head and scratch are aliases only. Clear bindings and aliases after owner close and release a, b and plan once. The explicit and deferred finishes at lines 382–669 must remain safe. Reuse the checked pair for the related V2 workspace sites at 44, 127, 185, 210 and ordinary review pair at `review_store_test.odin:500`.
* Exercise family create, review create and V2 creation with a fault at each listed stage, including a later compile after prior plans, failed owner acquisition and refusal after V2 ownership. Use the same allocator for compile and plan release per the plan API. Check directory disappearance, closed descriptors, inactive owner, zero live plans and workspaces, and no returned fixture. The clean rows must still create, swap, reopen and replay.

**Witness.** Probe 6 runstore observed live family and review owners with missing second workspaces and V2 success with b nil. Probe 7 rejected all three and passed fatal tracking. Probe 12 swept real plan and workspace allocations in instrumented constructor copies. Each plan owns its struct and pool (`flowcore/plan.odin:289–325`). The measured sequences were 9 family (fixture, three plan pairs, two workspaces), 5 review (fixture, plan pair, two workspaces) and 4 V2 (plan pair, two workspaces). Each failure stopped at its own index with no publication, each one-past case published, and all 21 rows finished with zero live allocations. Non-allocation prefix controls and independent descriptor counts remain for implementation.

## ENG-R095 — acquired descriptor zero

**Confirmed fixture defect.** `runstore/stage_coverage_test.odin:36–63` transfers any successful open including zero. On metadata/acquire refusal coverage_hold closes it itself. `runstore/reconcile_test.odin:293–316` infers ownership from root > 0 and closes even an uninitialized owner. A zero-valued rig has no capability.

Add root_held to V2_Rig, set only after coverage_root succeeds, independently of owner.live across reopen. Close the live owner with its current token first. Consume root_held before unlinking pending, journal, run directory and lock and closing that saved fd once. Allow absent entries on partial paths. Clear the rig after releasing all owned storage. Retain the generated root path in caller-owned storage via an optional coverage_root output for V2 so its empty private directory can be removed, including open and hold failure. Preserve coverage_hold's existing refusal ownership and counted controls.

**Witness.** In a separate single-test process with private stdin, probe 6 got root 0 twice. GETFL still succeeded after both finishes. Probe 7 observed closure on success and failed b, exactly one root cleanup per row and no repeat after restoring stdin. For the permanent test run the existing V2 creation selection in an isolated child by re-executing the current test binary with `-tests:runstore.v2_creation_binds_contract_and_version_one_stays_exact`, a child-only environment marker, private stdin and checked child status. Capture output privately to avoid extra records in the parent. Run the original V1 and V2 assertions in the parent even when isolation fails. Require the child to report all rows. Never redirect the suite's stdin. Verify untouched stdin for a fresh rig, then free slot zero immediately before real open, assert actual transfer of zero, count close attempts and require EBADF before reuse. Install a sentinel at zero and repeat finish. Check sentinel identity and zero additional closes. Include post-acquire plan and workspace refusal. Reverting to > 0 leaks, changing to >= 0 alone consumes the sentinel.

## ENG-R105 — unread pipe budget

**Confirmed fixture defect.** `runhost/gitfinal_proc_darwin_test.odin:72–91,266–301` spawns the nonreading child before allocating and filling its 1 MiB input. The spawn clock is already running while the elapsed assertion measures only gf_write. In the second half of an_expired_git_budget_sends_no_commit_byte, prepare exactly 1 << 20 bytes with a checked allocator, require nonnil storage and the full length, register deletion, fill every byte, then launch with the same 500 ms budget. Keep the child allocation guard, fallback kill/wait before free, the first zero-byte commit case, and the timer immediately around gf_write.

**Witness.** Probe 6 runhost saw a live child with zero bytes on OOM. Probe 4 showed an error-only guard still allowed a nil/no-error buffer and wrote 0 with success. Probes 5 and 7 stopped before launch for both forms. Count second-launch attempts explicitly. Require zero on refusal and fully prepared bytes at the launch boundary on success. Keep strict partial progress, false write result, under ten seconds, one kill, one reap, both pipes closed and no later signal or wait. A return to launch-first must fail even on a fast machine.

## ENG-R108 — idle reader alias

**Confirmed fixture defect.** `planhost/cli/cli_write_darwin_test.odin:117–146` duplicates a live writer after failed fill or block. The combined check exits before alias cleanup. The writer defer cannot release a distinct alias.

Give idle_reader a private setup path with injectable fill, block and dup operations. Immediately own both ends after pipe succeeds. Stop on failed fill, then on failed requested block. Only then dup, check fd >= 0 and register close before GETFL or thread creation. Require valid flags and the expected blocking mode. Retain read ownership until a nonnil watchdog handle transfers it to watch. On nil handle close all local descriptors. Otherwise signal done atomically, destroy/join once before done expires and collect the reader's close result after join. Keep successful alias and writer alive through the flag comparison. Preserve the closed and resumed reader tests.

**Witness.** Probe 3 cli forced false after fill and in place of block. GETFL on the captured alias succeeded after return both times. Probe 4's early returns left no alias. Probe 8 separately exercised a blocking setup prototype. Fill and block failures attempted zero dups, simulated dup refusal produced no alias, the pre-thread stop closed a real alias, and the positive path joined one watchdog with unchanged flags. In both existing idle tests require the exact call prefix, zero dup after either earlier failure, one refused dup with no alias close, and a post-dup thread refusal with exactly one alias close. Verify both endpoints closed once, no help or join without a reader, and one reader close and join on success. Retain 200 ms idle, code 1, write_failed, under four seconds and valid unchanged flags through the alias in both modes.

## ENG-R141 — standalone replay staging

**Previously repaired check. No edit.** At `56b927ccec2d0e3d469f1a8b02c65494cda612bb`, standalone output and stage were both replay-unarmed. Commit `541cb3786c33440d6aa7cef185f3b79efa9d12e6` changed the stage name. At the assigned HEAD, `runstore/check.py:173,249–259` permits binaries == evidence because replay-unarmed-tree and replay-unarmed are siblings. `runstore/replay_stage.py:17–35,44–52` copies runstore, links sibling packages and vendor, copies the fanout load and suppresses arming only in the unarmed copy. A broken copied link would invalidate staging evidence and would not justify changing production.

**Witness.** The standalone filesystem probe extracted each revision's two path expressions with binaries set to evidence, called HEAD replay_stage.stage with armed=False and tried exclusive file creation at the output path. Old layout collided with a directory. HEAD created a separate regular file, resolved vendor and runstate to checkout dependencies, and preserved the original arming assignment. This was a path probe only. The task's directed replay must accept all eight armed traces cleanly. Its unarmed executable must exit 1 on cleanup at step 3 and pending_cleanup at step 4, exactly lateFail / ACTION_REJECTED with matching replay footer. Keep replay_records.failed, malformed transcript controls and all mutations intact.

## ENG-R146 — setup versus late release

**Confirmed fixture defects.** The four files below are in `runhost/`. They assume test storage or input is available before a release fault is armed. A setup failure cannot establish a late release verdict. The invariant in `runstore/release_probe.odin:1–30` is a real release followed by at most one reported failure at the configured one-based count. Never include fixture teardown in this count.

* `cancel_release_darwin_test.odin:60–76,130–182,210–216`. Check both Bc_Ctx sites and both Reports. Arm bc_release before any hold and run it before freeing context, including failure after hold. Clear lose on all exits. Replace the dynamic argv and unchecked multi-appends with two complete fixed argument lists passed directly to parse_request (5 plain, 16 profile, final wf.json). Keep backing strings alive. Verify the full script write via write_all_fd and evaluate close separately even when write failed. Stop on either error. Check path construction and the barrier lock replacement operations, propagate barrier failure through the context and require the intended nonterminal receipt before proceeding. Preserve the deliberately interrupted create.
* `gitfinal_release_darwin_test.odin:37–42,67–126,151–179`. Check Gr_Ctx and Report. Reject incomplete pushes before allocating Gf_Child, since the combined test can lose a successful child allocation. Arm gf_child_free immediately. Check cloned results before child storage expires, including legitimate empty git output. Require full line capacity before copying or incrementing lines. Check path and plan formatting, revision, digest and saved clean row before reuse. Construct Gr_Repo locally and publish only on success.
* `monitor_release_darwin_test.odin:34–65,73–80,97–127`. Check Cap2 then Report in both setups and Release_Count before mr_read. A local zeroed count borrowed synchronously by pointer can remove each count allocation. Preserve the existing script write and close checks. In the local script at lines 16–30 emit the same configured model as the request in both init responses. Use the fixture configuration’s restricted alphanumeric value and validate substitution before writing. Check chmod, complete the one-byte corruption write with write_all_fd and check close independently before claiming Corrupt.
* `cleanup_release_darwin_test.odin:87–107,136–144,163–170,232–239,283–321`. Check every Cr_Ctx and Report sequentially, own each before the next allocation, and check each saved output clone and formatted revision before resetting capture or parsing. Preserve the context through render_report and all callbacks.

Use a scoped checked allocator for fixture-owned objects and saved bytes, with explicit release after the last borrow. Keep any temporary paths valid for the whole use, check C-string conversion before calls and use bounded formatting with verified length or checked concatenation. Do not return a slice into local storage. For cancel and monitor inject failed and incomplete writes and a reported close failure after a real close. Count exactly one close. Refuse each retained acquisition including the second after the first succeeds, path conversion, capture copy and report after owner hold. Require no affected downstream parse, execute, read or fault loop on refusal. Already completed setup may have run a clean command. Verify no armed probe, leaked owner, open descriptor, child or partial baseline row. For removed allocations prove both complete argv sequences and the synchronous count lifetime instead.

**Witness.** Probe 6 runhost denied argv storage. The incomplete list reached parse and produced Usage. Probe 7 stopped at the first incomplete append. Fixed lists eliminate that growth point. Probes 9 and 10 used a real one-byte script write in a copy of bc_create. The old expectation logged failure but continued to the parse boundary after one close. The guarded version closed once and stopped. Separate extracted expressions at 20 unchecked new sites returned nil under refusal and the checked forms detected all 20. That experiment models the missing branch and does not exercise the full constructors. Probe 9 also matched the already error-checked Gf_Child declaration and is not evidence against its new call. The separate combined-condition leak follows from line 74 when pushes fail. Full path, callback, capture, write, close and per-owner fault controls remain required. After valid setup, reset only the product release counter and require each requested index to be reached. Keep all existing checks, in particular the following.

| Existing cases | Required observations |
| --- | --- |
| Busy cancel and family handoff | Profile and journal refusal codes, exact calls and waits, no premature marker, retained marker after failed handoff, clean cancellation |
| Git status and finalize | Clean absent and done rows, each final four releases returns nonzero with the same required output, counts and reaps, ref at child, repeat does less work |
| Monitor | Public and clean totals agree, final four faults return Unavailable and zero totals, clean reread succeeds, Unsupported and Corrupt retain precedence |
| Cleanup | Candidate pin and final releases, parent walk k+1, first four versus all eight releases, unchanged output and revision, no leaked descriptors, snapshot keeps both borrows |

Do not change git-finalize CLI expectations. A missed release index, an early setup refusal accepted as a late fault, or a swallowed short write must fail its own row.

## Evidence and acceptance

All paths in this section are relative to the resolved checkout evidence directory
`/Volumes/NVME 4TB/builds/raven/r1-p3audit-engine-dea8e2c91e706932/`.
The assigned command at the revision above, launched before writing this file, was

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/engine-baseline.json test:runhost test:runstore test:planhost verify:safety
```

The runner assigns each task a private HOME and scratch directory. The release switch was unset. Rerun this command with a fresh report filename at the implementation commit. Require finished=true, runnerExit=0, the reviewed commit and complete logs for each task. Retain all dependency, native, proof, directed, sampled, refusal, mutation and design gates.

**Baseline result.** Runner exit 0, finished=true, five of five passed. The report is `completion/engine-baseline.json`. These results describe the original fixtures before fault injection.

| Task | Exit | Complete log |
| --- | --- | --- |
| test:planhost | 0 | `/Volumes/NVME 4TB/builds/raven/r1-p3audit-engine-dea8e2c91e706932/checks.boms_gsu/test-planhost.log` |
| test:runhost | 0 | `/Volumes/NVME 4TB/builds/raven/r1-p3audit-engine-dea8e2c91e706932/checks.boms_gsu/test-runhost.log` |
| test:runstore | 0 | `/Volumes/NVME 4TB/builds/raven/r1-p3audit-engine-dea8e2c91e706932/checks.boms_gsu/test-runstore.log` |
| verify:packages | 0 | `/Volumes/NVME 4TB/builds/raven/r1-p3audit-engine-dea8e2c91e706932/checks.boms_gsu/builds.log` |
| verify:safety | 0 | `/Volumes/NVME 4TB/builds/raven/r1-p3audit-engine-dea8e2c91e706932/checks.boms_gsu/verify-safety.log` |

**ENG-R141 evidence.** `engine-layout/layout.log` records the standalone comparison (exit 0, Python path probe with `mise exec -- python -B -`). Under `runstore-check.bl9dmr9x/`, `directed-none.log` recorded eight armed successes and zero leaks or bad frees (exit 0), `build-replay-unarmed.log` exit 0, `unarmed-cleanup.log` and `unarmed-pending_cleanup.log` the two exact refusals above (exit 1 each, enforced by the strict reader), and `mutation.log` exit 0. The execution used the runner's separate binary directory. Only the standalone layout was exercised separately.

**Exploratory logs.** Probe N for package P means the complete command, output and Odin exit in `engine-probeN/P.log`. Each scratch driver used `mise exec -- python -B -`, resolved `python3 -B scripts/odin_paths.py` before changing HOME, copied the package into a private run directory, linked dependencies and ran the following quick probe with an empty local .raven, private HOME and temporary directories. MODE came from check_modes.tool(). The literal absolute argv is the first line of each log.

```sh
odin test "$scratch_package" "$MODE" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 "-define:ODIN_TEST_NAMES=$P.audit" "-out:$evidence/$P"
```

| N | P and final Odin exit | Interpretation |
| --- | --- | --- |
| 1 | runstore 1 | Scratch syntax error, driver stopped on a staging collision with exit 1. No runtime evidence |
| 2 | runstore 1, runhost 1, cli 1 | Scratch file-private symbol errors. No runtime evidence |
| 3 | runstore 1, runhost 1, cli 1 | Baseline safety assertions rejected the observed bad states using nil storage and forced pipe failures |
| 4 | runstore 0, runhost 1, cli 0 | Partial prototype, error-only byte guard insufficient |
| 5 | runhost 0 | Also checked buffer length and storage |
| 6 | runstore 1, runhost 1 | Baseline controls with explicit Out_Of_Memory, including singleton |
| 7 | runstore 0, runhost 0 | Corresponding guarded samples |
| 8 | runstore 0, runhost 0, cli 0 | Workspace prefix, attached host and pipe prototypes |
| 9 | runhost 1 | Extracted allocation examples and partial script continuation |
| 10 | runhost 0 | Checked examples and script refusal |
| 11 | runstore 1 | Scratch rewrite passed an extra argument to rvs_free. No runtime evidence |
| 12 | runstore 0 | Constructor allocation sweeps |

Probes trapped unsafe continuations before dereference and reclaimed observed leftovers. The scratch driver collected child exits even when an assertion failed. Its own exit 0 for probes 2–12 does not override any child failure. No scratch change is a proposed source patch or a passing acceptance gate. The unexercised rows identified above, permanent regression and mutation controls, independent design review, implementation, fresh checks and independent implementation review remain open.

## Implementation and regression evidence

The implementation is based on the approved design at
`61e3c289f8fcd82c3834a29be9541fb2805110b2`. Each test keeps its existing
selection name and uses private fixture paths. Allocation probes record live
identities and allocation sizes through the test allocator. Odin's unsized
`free(ptr)` supplies zero for the size, so the probes resolve the identity and
forward the recorded size for that call.

| Finding | Implementation and observation |
| --- | --- |
| ENG-R086 | The issue fixture immediately owns its host and transfers it once. The refusal rows sweep Session, Prompt_Live, Progress_State, Effect_Pool and Runner. A separate return immediately after attach exercises that teardown boundary. Each row checks four host releases, no open fixture descriptors, and empty allocation tracking. The existing one-millisecond issue row and the three stopped rows still run. |
| ENG-R093 | Replay and singleton create share checked workspace construction. Each refusal row reaches the requested allocation, unwinds its prefix, makes no create call, leaves the cursor and prior workspace unchanged, and finds no new run directory. The existing success and release-failure cases exercise the completed workspace sets. |
| ENG-R094 | Family, review and V2 refuse every allocation through their full clean counts of nine, five and four. The non-allocation rows cover directory creation, open, metadata, shape/header where applicable, owner acquisition and V2 create after acquisition. Published pairs use stable owner storage. Teardown checks the root, the owner descriptors when acquired, and directory removal. |
| ENG-R095 | The V2 creation test re-executes its own selection with private stdin. The child exercises clean create, plan refusal and second workspace refusal using a real acquired descriptor zero. It checks closure before reuse, a sentinel across repeated finish, and the original stdin identity across cleanup of a fresh rig. The parent runs the original V1 and V2 assertions and checks the child exit and all three completion records. |
| ENG-R105 | The separate unread-input buffer is filled and verified before the second child launch. Explicit OOM and nil-without-error reach zero launches. The original 500 ms partial write and one reap still run. |
| ENG-R108 | Both idle-reader modes exercise fill, dup, thread refusal and successful join. Blocking mode also exercises failure to restore the requested blocking mode. The cases check the operation prefix, valid unchanged flags on success, and exact close counts for both endpoints and the alias. |
| ENG-R141 | The previously repaired staging paths remain separate. The standalone comparison in `completion/engine-standalone-layout.log` exited 0 with both links and fanout input resolved, a separate executable path, and the original arming assignment intact. |
| ENG-R146 | Cancel and monitor run real private script refusal rows for failed write, one-byte prefix and reported close failure after a real close. The rows check the written length, one close and zero subsequent parse or execute calls. Cancel also exercises Report refusal while an owner is held. Git sweeps 13 allocations from path setup through saved revision and digest, including output copies and the child record, and refuses incomplete argv before allocation. Cleanup checks each saved output and exercises capture-copy refusal. The existing product release counts and verdict assertions run on clean fixtures. |

The approved V2 design's file list omitted two direct constructors of
`V2_Rig` in `odin/runstore/contract_matrix_test.odin`. The focused
`test:runstore` retry exposed 11 leaked workspaces across
`matrix_rows_round_trip_and_refuse_wrong_bindings` and
`matrix_unsupported_bindings_reserve_nothing` because both bypassed root and
allocator registration. Both callers now acquire through the same V2 helper and
allocate checked workspaces. The failure is in
`checks.7v7f501c/test-runstore.log` (exit 1). The next run passed all 291 native
tests, the Lean proof, Quint replay and controls in
`checks.7t_ukd_v/test-runstore.log` (exit 0). Production code, proof and model
sources, CLI expectations, and gate definitions retain the reviewed revision.

Scratch negative controls in `completion/engine-controls/` run one existing
selection each with a private HOME and fatal memory tracking. Their final
Odin exits are 1. The logs show the relevant assertion for skipped prompt
progress release, leaked workspace prefix, incomplete family/review/V2 pair,
skipped descriptor-zero release, an early second launch, an early dup,
swallowed cancel and monitor script write/close failures, incomplete Git argv,
and failed cleanup capture.

The final scratch control manifest is `completion/engine-controls/results.json`.
All 12 selected cases reached their expected assertion. AddressSanitizer and
ThreadSanitizer each passed six focused runhost cases, six focused runstore
cases, and both idle-reader cases. Their complete logs and individual exits are
in `completion/engine-host-store-sanitizers.json` and
`completion/engine-cli-sanitizers-retry.json`.

The focused package retries finished with runner exit 0. Runhost completed at
`checks.98lrb4p7/test-runhost.log` after the intermediate attempts at
`checks.d8ynxcx6/test-runhost.log` and `checks.bcnwuui6/test-runhost.log` (exit 1).
The first built while the V2 helper extraction was incomplete. The second
caught an untyped script constant in a byte-slice conversion. Both causes were
corrected before the successful retry. The checkout manifest
`completion/engine-implementation-inputs.json` records the modified Odin inputs
on the approved design commit for the combined run.

The Lean gates checked the approved Runhost, Runstore and Planhost contracts.
The Runhost and Runstore axiom audits covered 384 and 289 theorems respectively.
The fixture allocation and descriptor lifetimes are exercised by the native
tests and sanitizers.

Quint and the production replayers covered 1,000 runhost traces and eight
directed runstore traces with zero leaks and bad frees. Planhost replayed five
directed and 100 random traces and passed its 1,000-sample invariant check.
The combined run's runstore evidence in `runstore-check.evcclnbb/` includes
`directed-none.log` (exit 0), `unarmed-cleanup.log` (exit 1, step 3),
`unarmed-pending_cleanup.log` (exit 1, step 4), and `mutation.log` (exit 0).
The refusal reader verified both `lateFail / ACTION_REJECTED` footers.

### Combined verification

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/engine-implementation.json test:runhost test:runstore test:planhost verify:safety
```

The runner finished with exit 0 on `61e3c289f8fcd82c3834a29be9541fb2805110b2` with the local
fixture edits. The final Odin inputs match the recorded manifest. The
independent gate owns the implementation commit and its subsequent run.

| Check | Exit | Complete log |
| --- | --- | --- |
| `test:runhost` | 0 | `/Volumes/NVME 4TB/builds/raven/r1-p3audit-engine-dea8e2c91e706932/checks.43oligcg/test-runhost.log` |
| `test:runstore` | 0 | `/Volumes/NVME 4TB/builds/raven/r1-p3audit-engine-dea8e2c91e706932/checks.43oligcg/test-runstore.log` |
| `test:planhost` | 0 | `/Volumes/NVME 4TB/builds/raven/r1-p3audit-engine-dea8e2c91e706932/checks.43oligcg/test-planhost.log` |
| `verify:safety` | 0 | `/Volumes/NVME 4TB/builds/raven/r1-p3audit-engine-dea8e2c91e706932/checks.43oligcg/verify-safety.log` |
| `verify:packages` | 0 | `/Volumes/NVME 4TB/builds/raven/r1-p3audit-engine-dea8e2c91e706932/checks.43oligcg/builds.log` |

Runner report at `/Volumes/NVME 4TB/builds/raven/r1-p3audit-engine-dea8e2c91e706932/completion/engine-implementation.json`.
