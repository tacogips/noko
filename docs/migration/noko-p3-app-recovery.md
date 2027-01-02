# Preserve supervisor records and cancel a held catalog run

Design for `19c5292016a07fa149ddd601e1698d48c60cb8c2`. Both failures are product defects. Preserve the shell expectations. The two changes have disjoint files and can be implemented in parallel. Review and verify their combined commit.

## Integrated evidence before repair

Both round-1 inputs under `parallel/noko-p3-writers` and `parallel/noko-p3-cancel` say prepared and unaccepted. The two supplied locations have identical designs and patches. Both patches pass `git apply --check`. Relative to their base `471104f963ab6a441abf29dcee32dec512e83dd5`, appservice, runhost and runstore are unchanged. The shell check and its controls now read `runId` for Quint confirmation records. Keep that repair and the separate driver JSON field `run`. No local review findings were present. No dependency changes are needed.

Complete logs are relative to this checkout's `.raven`, resolved as `/Volumes/NVME 4TB/builds/raven/r1-noko-p3-app-recovery-6dc5105389299466`.

| Baseline operation | Final exit | Complete evidence |
| --- | --- | --- |
| Shared builds including verify:packages | 0 | `.raven/checks.i58wc34i/builds.log` |
| `mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/design-shell.json verify:app-shell` | 1, runner and task | `.raven/checks.i58wc34i/verify-app-shell.log` and `.raven/completion/design-shell.json` |
| Single focused `odin test` probe of appservice.two_writers in a temporary copy, default check mode, vet, fatal bad memory, one runner thread | 1 | `.raven/completion/design-writers.log` |

The shell run passed all 18 appservice tests once. Its runs part printed completed daily, running ask, code 3, completed daily, running ask and exited 1 after the 30-second wait. Both private host bindings under `.raven/run.9c12e2b8a62673e6/none/run/runs/home/.noko/nokoapp/runs` begin with `NOKOCAT1`. Neither host has a cancel marker. The driver reports a numeric result. The internal refusal below follows from the code. The shell stopped before the final mutant command.

To expose the intermittent failure independently, the scratch probe repeated the cold writer phase 500 times with per-trial cleanup and fresh directories. On a non-EINTR lock-open error it saved errno, tried the same descriptor-relative open without CREAT, closed the probe and kept the original failure. It ran the held-lock tail on every failure and every hundredth trial. Zero-based trials 75, 117, 200 and 308 each showed ENOENT for started, successful existing-only open and close, one charged failure and 63 whole lines on both reads. This is diagnostic evidence only. The permanent test must always run its entire tail.

## A. Concurrent cold opens

[Shell log contract](noko-app-shell.md) lines 229–240 and 837–839 require two independent supervisors to deliver 64 whole lines without a failure on a fresh directory, while real lock contention stays bounded.

At `odin/appservice/appservice_test.odin:1096–1125` each rig starts 16 Never services. Workers attempt started and exited before publishing completion (`appservice.odin:230–277`). The per-supervisor mutex at `log_darwin.odin:78–82` cannot serialize the two first opens. At lines 84–89 a losing create can report ENOENT even though the lock is immediately openable. Only EINTR retries. The event therefore fails before flock or data IO and lines 39–42 count it once. The held-lock control prevents any later append. This explains both short counts without assuming a particular kernel cause.

### Changes and invariant

* In `odin/appservice/log_darwin.odin` adopt the writers patch's bounded loop in append_event. Use Log_Files.open with s.logs, LOCK_NAME, 0600 and the existing flags. Capture errno immediately on failure. EINTR consumes an attempt with flags unchanged. On ENOENT while CREAT is set remove only CREAT for all remaining attempts. Stop on success, another ENOENT, any other error or exhaustion of the same eight attempts. Preserve RDWR, NOFOLLOW, NONBLOCK, CLOEXEC, the original start time and both lock deadlines. Leave data opens, rotation and rollback alone.
* Cooperating writers keep the lock name stable. Before each retry this caller owns no lock descriptor and has written nothing. It can only join an existing lock after the first ENOENT. After successful open there is no event retry. Only exclusive flock permits one write_line. Unlock once if held, close once even on failure and release the local mutex on every acquired path. Any failed event charges exactly once, including a release error following a successful write. A genuinely absent lock after the failed create or a held lock still fails closed.
* In `odin/appservice/appservice_test.odin:808–847,923ff` reuse the preliminary Faults and refused_releases helper. Recognize LOCK_NAME by content before counting data opens. Record lock flags, descriptors and releases separately and forward unscripted calls natively. Keep scripts local to synchronous calls. Keep all 18 top-level tests, independent opens, full worker groups, zero failures, both Whole and 64 assertions, contention and stuck-worker controls. Never prime two_writers. Keep probes alive through both settles, including partial startup. Join before directory close, owner destruction or erase.

With the seam and old EINTR-only branch, simulated ENOENT against an independently created and closed lock loses the line. Require exactly two attempts, one exact started JSON line, no failures, one unlock, data then lock close and a successful native exited append. Surround ENOENT with EINTR and verify all four flag sets. With no existing lock require two attempts and no file, data open or release. Check EMFILE once and persistent EINTR eight times. Inject recovered unlock and lock-close errors separately, each leaving one line, both closes and one failure. Restore the old branch in scratch to show the positive control fails.

## B. Busy cancellation of an ordinary catalog run

[Shell I5](noko-app-shell.md) lines 138–140 binds one confirmed cancel to the named run. The [catalog reopen invariant](noko-catalog-durable.md) lines 30–36 requires frozen evidence before a marker. A busy reader may signal that run idempotently. Only an owner may append, repair or settle. No current catalog lookup, input reconstruction, launch or new execution authority follows from a stop request. The owner samples the marker at `odin/runhost/coordinator.odin:82–89`. Preserve the stop and late-result rules in `model.qnt:477ff`. The model does not establish filesystem dispatch.

The real test at `tests/app_shell/check.py:446–484` and `driver/main.odin:398–413` calls `odin/appscreens/runs/store_darwin.odin:71–84`. In `odin/runhost/instance_darwin.odin:179–205` pinned_cancel supplies a run number without a selected Plan_Pin. While ask owns the store, `execute.odin:1146–1151,1775–1794,1830–1837` reads its binding and calls verify_binding_any. Its non-derived branch (`rerun_derive_darwin.odin:395–398`, `admit_pin_darwin.odin:43–48`) reaches the deliberately disjoint classifier at `binding_plan.odin:124–151,208–213`. Catalog magic yields Corrupt at Validate before marker placement, mapped to Failed (3). Owned reopen already dispatches catalog bindings separately at `execute.odin:1266–1282`. Thus listing succeeds while cancellation fails. Extending the wait would leave the missing signal unresolved.

### Changes and invariant

All paths below are under `odin/runhost`. Reuse the cancel patch with checked releases for the new reads.

1. In `catalog_reopen_darwin.odin:31–58` extract read_catalog_binding with a caller-owned snapshot array. Return verified Binding_Info, instance by value, used length and reason, empty outputs on failure. Share the exact V1 envelope, checksum, unmonitored, private pin and snapshot checks and catalog_binding_policy_rule (`catalog_binding.odin:97–118,172–193`). This binds kind, coordinate including authority and sequence, definition, instance and route policy. Only the owned wrapper publishes is_catalog and copies the snapshot on success. Busy evidence is local and cannot survive into reacquisition.
2. In `execute.odin:1830–1882` dispatch by catalog_binding_kind in the existing non-window branch. Ordinary uses the shared reader. Invalid goes to the unchanged derived/plain verifier. Refuse catalog Model and Profile before marking as today, since their sealed manifests require separate verification. Never fall through after a catalog refusal. Leave selected_binding_ok, review, prompt, window, run ID, typed HTTP, profile, progress and mode checks in place. Keep checked plan selection at `instance_darwin.odin:51–63` disjoint even for matching digest bytes.
3. For ordinary catalog only, after those checks call verify_catalog_cancel_target in `catalog_reopen_darwin.odin`. Use read-only st.committed(root_fd, requested ID) with its checked closes and stable image validation (`odin/runstore/committed_darwin.odin:20–34,74–112`). Propagate store reason and phase. Require full header equality, identical summary identity and V1 contract or return Identity_Mismatch/Validate. Allocate fr.MAX_INPUT_BYTES with s.a, refuse allocation with Limit/Validate, hash only the bounded private source bytes against identity.definition as at `execute.odin:1372–1389`. Zero the entire local buffer and delete with s.a on all allocated exits. Recheck binding, instance and snapshot byte for byte, including lengths, and host_dir_ok against the pinned host before signaling. Reject changed bytes as corrupt and lost directory ownership as Ownership_Lost. Assume cooperating writers and immutable frozen files as in the durable contract.
4. The preliminary patch uses read_private_file, which discards close errors (`fs_darwin.odin:641–647,726–730`). For the new target reads use a private checked reader over open_private_file and release_fd in `catalog_reopen_darwin.odin`. Consume each successful descriptor once before publishing bytes, preserve earlier errors and return IO on failed close. Use this for source and the final binding, pin and snapshot reads. Pass the session release probe so each close can fail independently. Keep existing shared reader semantics and legacy probe ordering. Do not collapse IO into a byte mismatch. Account for the four new closes in the preliminary catalog fault test, including the subsequent journal probe.
5. Reuse cancel_mark_and_wait (`execute.odin:1886–1922`) and place_cancel_marker (`result.odin:127–170`). The journal directory probe must close before placement. Use the verified host fd and accept only the valid private empty marker. After 50 waits of 20 ms a busy owner gives Pending_Cancel/Requested. Acquisition closes the busy host and rereads under ownership (`execute.odin:1150–1194,1266–1441`), including full frozen admission. No cached validation or marker transfer to a replacement. Only a terminal view maps to Settled. Preserve session cleanup reporting.

### Regression and negative controls

In `catalog_execution_join_test.odin` use the patch's two native tests beside lines 128–228. Reuse join_start with release_ok false, verify catalog_release and a committed nonterminal identity, then hold the actual store owner. Use synchronous wait hooks, stable callback storage, one release per acquired owner and checked fixture closes. No extra workers or timing sleeps.

* Before repair the unselected Cancel fails corrupt_validate without a marker. Require Pending_Cancel twice while held, 50 waits each, the same private empty marker inode, unchanged journal and zero dispatch. Release and resume without another cancel. Require Cancelled and a matching receipt, revision and chain on fresh status. Separately release on wait one and require settlement. Damage the binding before that release in another case and require fresh refusal with no append or receipt. The existing marker stays in its original host.
* In fresh stores vary run ID, selected revision and pin, missing/short/checksum-damaged binding, snapshot sequence and authority, missing or changed instance, changed source, a coherent foreign same-number host against the original journal, missing journal, allocation failure and unsupported catalog modes. Assert the specific stage and reason from the patch, zero waits and dispatch and unchanged trees after arranging damage. Inject each of the four target close failures (IO/Validate) and journal probe failure (IO/Read), require subsequent cleanup of host and root exactly once. Restore valid inputs and require success. Keep legacy, derived, profile, checked plan, prompt, window and disjoint-magic controls. Scratch reversions of dispatch, policy verification and journal pairing must each fail their respective controls.
* Preserve all five offscreen records, code 0 or 1, held exit 130, fresh cancelled ask and completed daily, unchanged daily files except owner.lock and configured offline launch selection. Pending alone cannot satisfy this test.

## Verification after implementation

Use private HOME and private TMPDIR, TMP and TEMP for every program probe. Resolve `root=$(python3 -B scripts/odin_paths.py)` and the mise tool paths first, create `mktemp -d "$root/run.XXXXXXXX"`, and clean only that run. Keep binaries, traces and complete logs under .raven. Use offline fixtures and offscreen operation only. Leave ODIN_CHECK_RELEASE unset. Resolve mode with `PYTHONPATH=scripts python3 -B -c 'import check_modes; print(check_modes.tool())'`. Use the resolved Odin executable and that mode in the following focused probes.

```sh
for pkg in odin/appservice odin/runhost; do
  "$odin" check "$pkg" -no-entry-point "$mode" -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access
done
"$odin" test odin/appservice "$mode" -vet -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_NAMES=appservice.two_writers,appservice.refused_releases -keep-executable -out:"$binary"
"$binary" -tests:appservice.two_writers,appservice.refused_releases
```

Repeat the retained binary serially at least 30 times with fresh directories, recording every exit and requiring all to pass. Also repeat the 500 cold starts with the new branch and require zero failed records. Run address and thread sanitizer probes separately for both packages, including the new cases. Use scratch package copies preserving relative imports and prepared dependencies, adapting the package declaration of `.agents/odin-safety/examples/asan_darwin.odin` for Darwin ASan only. Set ASAN_OPTIONS=detect_stack_use_after_return=1. For each package and sanitizer use a unique output under .raven and check both link and execution.

```sh
"$odin" test "$package" "$mode" -debug -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access -sanitize:"$sanitizer" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$output"
```

Run all six slice gates and the catalog gate on the combined commit through the shared runner. Keep proofs, replays, harness controls, mutants and the coordinator's full suite intact.

```sh
mise exec -- python -B scripts/migration/run_checks.py verify:app-shell verify:app-instances test:runhost verify:safety verify:check-modes verify:packages verify:catalog-durable
```

Record final exits and complete log paths. A failed link, timeout or incomplete log leaves the check open. Implementation, post-change evidence and independent reviews remain pending. No shell harness, proof, event summary, model configuration, durable format or submodule edit is planned.
