# RC6 derived child Git finalization

First design only. Implementation requires explicit approval from independent read-only design review. Verification and final review remain open.

Extend [local Git finalization](noko-git-finalize.md) to a confirmed child from [workflow rerun](noko-rerun-evidence.md). Keep [RC6](recovery-cases.md) selection and carry rules intact. Only an explicit child request may advance one existing private local ref from P to C once.

## Failure confirmed by source inspection

`session_read` accepts a valid `NOKODRV1` pair through `session_pair_verified`. In `odin/runhost/gitfinal_darwin.odin`, `gf_rebuild` then calls `verify_binding`. Its ordinary binding classes and policy check cannot validate the derived policy. The caller reports `missing_evidence` before intent. Changing that call alone still leaves `st.rebuild` starting at ordinary entry without the child seed. Later `gf_guards` compares binding bytes and calls `recheck_plan_material`. That checks source and plan pins but cannot detect a changed lineage or origin. The same guard protects commit and Done.

## Checked contract

1. Keep the existing parser, explicit repository approval and confirmed receipt read. Under the exclusive store owner, match the requested child ID, revision and chain to the selected head and reread receipt. Compare exact binding bytes across both reads. Use `verify_binding_any` in `gf_rebuild`. Dispatch on verified binding magic because the derived helper returns ordinary legacy metadata. Keep ordinary admission, model, profile, instance pin and replay paths unchanged. Never downgrade a failed derived check.
2. Recompile the sealed child source and match its definition. For a derived child use `derived_rebuild` with the inspected summary and existing result reader. Require the pinned manifest, exact boot, limits, times, grant fingerprint, seed commitment and serial offset. Recompute `rs.derived_policy` through the shared hook. Require exact equality with the persisted child policy in the header, journal, terminal, receipt binding and any intent. Never substitute the parent policy or a default.
3. Review the source under the same owner before child replay. Use the existing read-only `rerun_select` on the manifest parent and admitted step ID. Compare the reconstructed `selection_lineage` with the entire canonical manifest using the child's sealed fields. Check parent binding, policy, source pin, confirmed settled receipt, revision and chain even for empty carry. Follow derived ancestors within the existing 32 hop bound. Reject cycles and stale or ambiguous attempts. Require ordered accepted origin Keys, exact sizes, digests and reconstructed input. A committed parent head alone cannot establish these facts. Use the shared derived-aware pair check for every source reopen. Never send a derived source through the plain pin path.
4. Require the child's own unique accepted decisive Key and attempt. Match the full rebuilt terminal to the receipt, including identity, success, zero uncertainty and sink Ref. Parse the exact production result as `noko-git-v1 W REF P C`. Require `gf.select` to match the request and pinned workspace. Check both commit objects and require C's sole parent to be P. Imported bytes may feed a fresh child step. No import, parent receipt, step name or matching tip grants publication.
5. Require every approval demanded by the child policy for this exact generation. The existing explicit local repository authorization covers only the requested workspace and update. Verify the sealed no-agent fingerprint for local plans. For agent plans require the exact persisted rerun grant commitment matching the verified source commitment. It proves no live capability. Never launch work. Refuse missing or mismatched grants. If a policy needs fresh authority or review evidence this route cannot verify, refuse with `unsupported_policy`. Never synthesize approval from success. Keep monitored runs, separate review journals and unsupported question children ineligible.
6. Repeat derived evidence checks before intent or adoption, inside `gf_guards` after prepare and again before settlement including recovery at C. Reopen and compare source, binding, lineage, artifacts, approvals and receipt against the same generation. Use independent scratch for source review. Preserve the live child cursor and stamp and validate them after any replay. Check owner, root, host, workspace, direct tip, exact intent and epoch, then revocation and cancellation last. Leave no callback or unlocked gap before commit. Audit every later binding read in source review and final authority. Test changes at each boundary.

## Failure and recovery

Keep exit 2 for usage, 1 for refusal, uncertainty or output failure and 0 for confirmed completion or valid status. Preserve ordinary diagnostics. Use fixed redacted reasons. Distinguish missing or unconfirmed evidence (`missing_evidence`), generation mismatch (`identity`), invalid provenance or Git ancestry (`lineage`), unsupported sink (`sink`) and denied derived grant (`grant`) where observable. Keep existing guard errors. Never expose raw bytes, paths or grants. Status only reads durable history.

Before admission write nothing. Keep the existing exclusive intent, adoption epoch, conflict, revoke and Done files. Only absent at P may start. Abort and reap on prepared denial. Never break a lock. After possible commit, lost authority or uncertain persistence, stop and reopen. Never undo Git or promote scratch. An identical authorized Pending request at P needs fresh adoption and locked CAS. At C it may settle without another update. Any other tip fences retry. C without intent cannot prove success. Done at C returns the same result. Report drift elsewhere. The operation receipt is Done. Never rewrite the workflow receipt or journal.

## Ownership and checks

Keep native composition private in `odin/runhost/gitfinal*.odin`. Reuse runstore and rerun readers without changing selection. Extend `odin/gitfinalize` only for a bounded public pure decision comparing expected and observed child evidence and authority. Call it from production and external replay. Keep IO and allocation in the host. Borrow argv, result and trace views for one call. Copy retained values. Check bounds and allocation before use. Wipe and release seeds, selections and scratch with their owning allocator. Close all pins and join processes on every exit.

Run the package design `deps.py` helper before and after changes. Require gitfinalize from runhost and external replay and runhost and operator from the CLI. Forbid runhost, runstore, flowrun, CLI, adapter and provider imports from pure decisions and replay. Inspect direct imports and linked dependencies. Exercise public access from a separate Odin package.

## Offline acceptance

Use `tests/derived_finalize` and reuse the synthetic repository setup in `tests/git_finalize/check.py`. Run each case in separate processes with real `odin/cmd/noko` binaries in `-debug -o:none` and `-o:speed`. Keep the existing private repository restrictions, clean Git environment, bounded process handling and cooperative local writer assumption. Use only disposable local objects and a non-checked-out allowed branch. No tracked commits, real repositories, remotes, services, network, credentials, providers or UI.

* Run a literal canonical sink parent. Rerun its entry under a fresh ID. Read child session status and finalize with its revision and digest. Repeat with a carried literal feeding a renamed pass sink and a second generation. Check child dispatch and origin counts, exact output, reopened Done and one actual P to C update across duplicate and racing requests. Include ordinary legacy and pinned plan controls.
* Independently change lineage, parent ID, parent revision, pin, ancestor receipt, child revision or chain, policy, origin bytes and child artifact. Remove required grants and approvals. Swap a parent receipt or intent. Try a named Git step with invalid output, a failed or uncertain child, wrong workspace, sibling commit, wrong predecessor and C without intent. Check precise exits and streams and zero unauthorized updates. Use real persisted fixtures where reachable. Exercise otherwise unreachable combinations through production decisions and label them separately.
* Use existing driver-only cuts at intent, prepared, cas and done. Add minimal test-only barriers for substitution, revocation and failed sync. Kill and join before commit and after CAS before Done. Reopen in a fresh process. Check P permits one fresh retry and C permits settlement only. Interrupt adoption, lose output after Done and move the tip to a third commit. Assert durable phase, epoch, stale claim denial and transaction count independently of CLI text.
* Snapshot HEAD, index including absence, worktree bytes and modes, config, unrelated refs, parent and child evidence before and after every case. Allow only fixture injections, expected operation files and the authorized ref transaction. Check tracking allocator failures, allocation refusal sweeps, cleanup and no leaked handles in both modes.

## Proof and integration

Add a runnable Lean theorem beside the existing gitfinalize proof. Over structured expected and observed generations, lineage and approval facts, prove derived commit implies exact child evidence, policy, approval, live claim and tip P. Prove denial preserves refs and reconciliation at C cannot publish. Run positive and single-field negative vectors against Odin. Audit axioms and reject placeholders. Assume authenticated observations. Native replay, locking and persistence need process evidence.

Extend Quint coverage independently with deterministic witnesses for admit, source substitution, approval loss after prepare, crash on either side of commit, adoption, reconciliation and duplicate Done. Include seeded traces. Record operation and inputs from init onward. Replay decoded inputs through public production decisions. Compare identity, eligibility, reason, action, phase, epoch, tip and update count initially and after each step. Require a passing baseline and specific divergences for compiled mutants accepting parent authority, ignoring lineage or policy, skipping the final check and retrying at C. Require restored replay to pass. Build failures do not count. Retain seeds and minimize reproducible regressions under tests.

After approval add `verify:derived-finalize` beside `verify:git-finalize` in `mise.toml` with the same pinned Raven setup and aggregate registration. Keep all existing gates and proofs. Leave dependency gitlinks, discovery, GraphQL and unrelated operations unchanged.

Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Use `mktemp -d "$root/run.XXXXXXXX"` for private HOME, TMPDIR, TMP, TEMP and fixtures. Separate scoped builds, traces and complete evidence logs under `.raven`. Clean only owned scratch and disposable builds. Fail closed on missing prerequisites, skips or incomplete evidence.

The verification node runs each foreground command once and records its final exit and complete log path.

```sh
git diff --check HEAD
mise run --jobs 1 verify:derived-finalize ::: verify:git-finalize
```

The coordinator merges additive gate wiring and runs `mise run test` on integrated sources. Keep independent final review open for that revision.

## Implementation notes

Verification and final review remain open.

* The pure decisions are `derived_eligible` and `derived_publish_allowed` in `odin/gitfinalize`. Host evidence is in `odin/runhost/gitfinal_derived_darwin.odin`.
* The independent Quint model and its production replay live in `tests/derived_finalize`. The ordinary model is unchanged.
* A changed origin fails both the source review and the child replay. The host reports `lineage` for it.
* Rerun refuses to carry a literal. The carried cases therefore take their bytes from the scripted offline agent into a pass sink.
* A missing grant cannot be persisted through the CLI without breaking the child binding. The production decisions cover it through unit vectors, Lean and Quint.
