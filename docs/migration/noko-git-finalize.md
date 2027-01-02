# R3-F3 durable local Git finalization

First design only. Implementation waits for explicit approval from read-only design review. All checks remain open.

## Scope and authority

One confirmed successful workflow generation may advance one existing local branch once. The operator must request it explicitly. Run, resume, cancel, status and receipt repair never invoke Git. Keep their formats and behavior intact. No plugin route, provider, remote publication, commit creation or checkout change belongs here.

Use R3 in [runtime.md](runtime.md). The [historical index](../../ODIN-HANDOFF-refcommit-index.md) maps the five snippets in [the reference](../../ODIN-HANDOFF-refcommit-1.md). Carry forward exact request validation and ambiguous reentry from lines 1–157, unique predecessor evidence from 158–212, staged identity and capability drift cases from 213–913, private settlement from 914–1069 and claim fencing from 1070–1336. The local analogue of a unique delivery is the decisive successful sink in the selected journal. No Rust store or transport is required.

Add these forms to the shipped Darwin operator. Use the existing canonical root and positive decimal ID rules. Require each operand exactly once in order. Reject extra input before IO.

```
noko workflow git-finalize --store ROOT --run-id ID --revision N --digest D --authorize-local-repo PATH --ref REF --predecessor P --commit C
noko workflow git-finalize status --store ROOT --run-id ID --revision N --digest D
```

Obtain N and D from confirmed session status. D is the full lowercase journal digest. Compare the entire run identity including definition and policy, binding bytes, terminal, decisive key, sink reference, revision and chain digest. This tuple identifies the immutable generation across processes. Never use a process token as a durable generation.

Require a canonical successful sink of the form `noko-git-v1 W REF P C` with single ASCII spaces and no trailing bytes. W is the lowercase SHA-256 of the workspace encoding below. Check the sink length and hash, decisive ticket and attempt against the unique successful completion reconstructed by replay. Require an exact match to the operator selection. Treat the sink as evidence only. It cannot choose a path or authorize Git. Other workflows stay valid and ineligible. Never infer P from a later tip, a loose blob or a caller assertion. Require distinct nonzero lowercase 40-hex SHA-1 commit IDs. Verify both raw object types and require C to have exactly one parent P. Reject merges, tags and rewritten ancestry.

## Ownership

* Append discovery entries in `odin/operator` with accurate effects and stable existing ordinals. Route exact forms in `odin/cmd/noko/main.odin` before generic workflow dispatch. Keep help free of IO beyond output.
* Add `odin/gitfinalize` for bounded value types and public pure decisions for selection, claim adoption, observation, publication and settlement. Compare independent expected and observed fields. Return a typed reason and next action. Keep process, filesystem, store, scheduler, CLI and provider imports out.
* Compose in `odin/runhost`. Reuse the checked binding, manifest, source compilation, `st.rebuild`, `result_reader` and `rs.terminal_result` path from execute. Require the existing confirmed receipt and compare it with the rebuilt head. Bypass receipt repair, dispatch and scheduler mutation. Keep native Git and private record IO in operation-specific Darwin files. Use the existing runstore owner throughout. If needed expose a narrow checked cursor validation procedure in runstore around its private owner and cursor checks. Keep Git types out of storage.
* Borrow argv and replay text only within their call. Copy bounded identities before releasing the head or advancing a trace. The host owns plan, workspaces, descriptors, pipes and child until join. Check size arithmetic and allocation before launch. Wipe scratch, free with the originating allocator and close on every exit. No retained pointers in records.

## Private local boundary

Support only an explicitly named disposable, private, nonbare repository with a real contained .git directory. Require a canonical absolute path disjoint from store and application sources. Reject discovery from parents, URL syntax, aliases, traversal and symlinks. Walk by descriptor without following links. Check owner, private access including ACLs, name binding and device. Hold the workspace and .git descriptors. Encode version 1 as one byte, a u32 big-endian byte length and exact canonical path bytes, then workspace and .git device and inode pairs as big-endian u64 values in that order. Compare W before staging and persist the complete encoding. Recheck names against held descriptors and saved values on every entry and before publication. Never repin a replacement on recovery.

Allow only `refs/heads/noko-finalize/[a-z][a-z0-9-]{0,47}` with a direct existing loose ref. Reject symbolic refs, checked-out targets including unborn HEAD, linked worktrees, redirects, shared object stores, alternates, grafts, shallow or partial clones and replacement refs. Restrict fixtures to ordinary files backend repositories with bounded loose objects and no external links. Validate a strict minimal local config allowlist before any Git process. Reject includes, helpers, filters, remotes and extensions. Reject unsafe metadata paths and lock obstructions. Never break a lock.

Use a trusted fixed Git executable with explicit git directory and work tree, fixed argv and a clean environment. Disable system and global config, hooks including reference-transaction, replacement objects, lazy fetch, protocols, prompts, signing, maintenance and pagers. No shell, inherited Git settings, network, credentials or user config writes. Bound traversal, input, output and stderr, for example 4096 entries, 16 MiB total object data and 64 KiB per stream. Use a monotonic deadline of 10 seconds per command with bounded termination and reap. Reject unsupported tooling, malformed output, overflow and timeout. Never echo raw output.

Assume a trusted local operator, private stable filesystem and cooperative single writer. Exclude hostile same-user mutation, filesystem rollback and external ref ABA. Test observable replacement and competing branch movement. Git CAS protects the expected old value. It cannot atomically transact with a foreign writer in the run store.

## Durable operation and fence

The successful journal is frozen. Its receipt describes the run alone. Use one bounded versioned operation record in the existing private h-ID directory to survive the gap between intent and Git acknowledgement. No second event stream. Bind it to the full immutable generation, pinned store and host directories, workspace encoding, ref, P, C and policy version. Include phase, checked monotone adoption epoch and checksum over canonical bytes. Reject malformed, foreign, conflicting or exhausted state. Preserve the first intent through all transitions.

1. Acquire the existing exclusive store lock and rebuild under that owner. Require Succeeded, no uncertainty, exact confirmed evidence and no stop. Validate the local layout and read the direct ref. Only an absent record with tip P can start. Install Pending exclusively before invoking any mutating Git process. Use private same-directory staging, full write, file sync, guarded atomic install and directory sync. Reopen and compare exact bytes. For later changes revalidate the held old file and expected bytes under the same lock before atomic replacement. On uncertain persistence stop and resolve selected bytes after reopen. Never promote scratch.
2. The live claim comprises the exact Pending record and epoch plus current owner instance, PID, token, replay cursor and complete stamp. A new owner may adopt only identical pending lineage after fresh confirmation and observation. Persist the incremented epoch before granting a fresh claim. Never replay an old cursor or allow a different request to replace an intent. Status grants no claim and performs no Git write.
3. Use native `git update-ref --no-deref --stdin` with explicit start, update REF C P and prepare. Require exact protocol acknowledgements. Keep the prepared ref locked. Immediately before sending commit, validate the real owner and active cursor, re-inspect the selected head and terminal, recheck root and lock bindings, host, binding, receipt, workspace, direct ref and exact live on-disk claim. Check cancellation and revocation last. No deferred worker, callback gap or unlocked interval between approval and commit. Serialize revocation and commit permission under the same writer discipline. Abort on denial and join. A preflight boolean cannot confer authority.
4. Commit permission is the publication boundary. Hold ownership through child exit, actual ref readback and guarded settlement. EOF before commit must abort preparation. A transaction abandoned without a commit byte (denial, spent budget or a missing prepare answer) gets end of file first and two seconds of its own to release its lock before the child is killed. On parent death after permission, exclude an outstanding Git transaction before treating P as retryable. Require a fresh successful ref lock and old-value check at prepare. Never race past a busy lock. A late stop cannot undo an accepted update. Revalidate authority before writing Done. On lost authority leave reconciliation to the next owner. Never roll back or force a ref.

## Recovery and result

Observe the actual pinned direct ref before every repeated effect. Use the following decisions after identity checks. A single invocation may send commit at most once.

| Evidence | Decision |
| --- | --- |
| Missing run evidence, missing ref, unreadable observation or corrupt record | Deny or report unknown. Preserve evidence. Never infer success. |
| No intent and tip C or another tip besides P | Reject. An existing successor alone proves no operation. |
| Pending and tip P | Report unchanged. Only an explicit exact request with fresh authority may retry. |
| Pending and tip C | Reconcile Done under fresh authority without another update. |
| Pending and any other tip | Report divergence. Fence further retries by recording conflict under valid ownership. |
| Done and tip C | Return the same durable result without publication. |
| Done and any other tip, or recorded conflict | Report drift or conflict. Never repair the branch. |

Revoked, cancelled, stale and busy claims cannot publish or settle. A cancelled invocation loses its claim. A new invocation needs fresh explicit authority and must honor any durable revocation. Treat lost replies, timeout, failed readback and uncertain Done writes as unknown until reconciled. A child exit alone never proves completion.

Status reads the selected record under ownership without adoption or repair. Report absent, pending, conflict or done with ID, revision, digest and recorded ref, P and C when present. It reports durable history only. Require explicit repo authorization for live reconciliation. Emit bounded checked output with no paths, payloads or raw errors. Return 0 for confirmed completion or valid status, 2 for usage and 1 for refusal, uncertainty or output failure. A failed output write leaves settlement intact.

## Acceptance and handoff

Add `tests/git_finalize` and a pinned `verify:git-finalize` task in mise.toml. Include it in the test aggregate. Preserve discovery, existing proofs, package gates and dependency gitlinks.

1. Build the shipped operator in debug and `-o:speed`. In each mode create private local repositories with independent P, C and sibling commits. Produce the bound sink through a real offline workflow. Read session status, finalize, reopen status and repeat exactly. Check exit, streams, durable identity, actual ref and count of transaction commits. Compare HEAD, index, working files, unrelated refs, config, journal and run receipt before and after.
2. Exercise fresh refusal, failed and cancelled runs, wrong revision or digest, copied receipt, forged P even when the tip matches it, wrong parent, wrong C, missing blob, malformed sink, missing intent at C, mismatched epoch and foreign run adoption. Replace the workspace at the same path with an identical clone. Cover invalid namespaces, indirect refs, checked-out targets, config escapes, hooks, busy lock, oversized output and unavailable Git. Assert zero unauthorized publication.
3. Synchronize at durable intent, prepared transaction before permission, after CAS before Done and after Done before output. Use controlled test barriers outside normal CLI authority. Kill and join the process and reopen in another process. Prove P retries once and C settles without a second update. Move the branch before prepare and after interruption. Revoke the exact claim, cancel, invalidate ownership and substitute root or receipt at the final guard independently. Check old tip preservation, stale settlement rejection, contention, new owner adoption, divergence after Done and exact replay through the shipped CLI. Exercise short writes, failed sync, allocation refusal, cleanup and tracking allocator leak checks.
4. Run an independent Lean theorem over structured identities, epochs and observations. Prove a successful transition changing a ref requires exact live authority, matching intent and P, yields C and preserves all unrelated refs. Prove revoked or mismatched claims preserve the ref and reconciliation at C never issues CAS. Include executable positive and negative vectors. No admits or new axioms. Native locking, durability and Git behavior require the process cases.
5. Check an independent Quint model with init, stage, prepare, move, revoke, cancel, crash, adopt, commit, observe, settle and replay. Require deterministic witnesses for both crash cuts, missing evidence, forged lineage, stale owner, divergent tip and exact completion plus seeded traces. Record operation and inputs in each post-state. Replay only decoded inputs through public production decisions from a separate Odin importer. Compare phase, identity, epoch, claim, tip, action, reason and publication count at init and every step.
6. Require passing baseline, specific observable mismatches for compiled mutants and restored passing replay. Drop generation, workspace or final claim checks individually. Substitute observed tip for P, accept C without intent and retry at C. Reject build failures and unrelated mismatches as evidence. Run the package design deps.py checks before and after. Require the pure package from replay and runhost, and runhost and operator from the CLI. Forbid runhost, runstore, flowrun, adapter, CLI and provider dependencies in pure decisions and replay. Inspect direct imports and linked dependencies.

Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Use `mktemp -d "$root/run.XXXXXXXX"` for isolated HOME, TMPDIR, TMP, TEMP and all synthetic repositories and stores. Use no user workspaces, services, secrets, UI or live providers. Separate unique build, trace and evidence directories under .raven. Clean only owned scratch and disposable builds. Retain complete logs, source revisions, seeds and failing traces. Minimize reproduced regressions under tests. Missing prerequisites, skips and incomplete logs fail closed.

After approval and implementation the verification node runs each foreground command once and records final exit status and complete log path.

```sh
git diff --check HEAD
mise run --jobs 1 verify:git-finalize ::: verify:discovery
```

The coordinator reconciles additive registry ordinals, discovery fixtures, CLI dispatch and aggregate dependencies with parallel lanes. The coordinator runs `mise run test` on integrated sources. Keep independent review open until evidence covers the exact revision.

## Implementation notes

The first increment is written and unverified. Nothing here has been compiled or run by the implementer. The verification node owns the first real result.

* `odin/gitfinalize` holds the pure decisions and `MUTANT` seeds. `model.qnt`, `replay` and `proofs/Verified.lean` sit beside it.
* `odin/runhost/gitfinal_*_darwin.odin` holds the host. The record is one exclusive private file per phase in the h-ID directory. These are `gf-intent`, `gf-done`, `gf-conflict` and one `gf-a-EPOCH` marker per adoption. No file is ever rewritten.
* `gf-revoke` is the durable revocation marker. The existing `cancel` marker is honored at the last boundary.
* `odin/runstore/cursor_public.odin` exposes `cursor_current` as the narrow checked cursor validation.
* The registry gains ordinals 73 and 74 after quota. The operator unit test, `odin/operator/tests/check.py` and `tests/operator_consumer` are updated for the count of 75.
* Crash cuts compile only with `-define:GF_DRIVER=true` and read `GF_CRASH_POINT`. Release builds contain no switch.
* The fixed Git is `/usr/bin/git`. The update path needs Git with `update-ref --stdin` start, prepare and commit acknowledgements. Older Git fails closed by timeout.

Boundary rules added by review, all unverified until the build phase:

* Git starts through `vendor/miko/process.launch`. It inherits only stdin, stdout and a discarded stderr, whatever the parent holds, and runs in its own process group. Every write, including the commit line, obeys the command's monotonic deadline.
* Each acknowledgement is the whole output. A surplus byte at start or prepare stops before the next write. After commit anything but `commit: ok` up to end of file and a clean exit is unknown with the update possibly sent.
* HEAD must name another branch whose ref is direct or unborn. A symbolic ref, a link, the target under another spelling, or a branch name Git refuses (checked whole, also when its leaf or a parent is missing) is refused at entry and at both guards. At both guards the target ref file must be positively found and be a different file from a direct HEAD branch; a failed lookup is never read as absence. At entry a truly missing target is left to the tip observation.
* Adoption markers are read record by record: a private eight byte epoch matching its name, contiguous from 2. The last epoch is 4096. A malformed history is refused with `claim` and nothing is repaired. One scan reads at most 36,929 directory entries of any name (4,095 markers, the two dot entries and 32,832 other host files, which is eight per possible revision plus 64); the first entry past that refuses the whole scan with `claim`. An adoption adds one entry, so it is refused with `claim` before the marker is written when the scan already counted that many.
* The record decoder also rejects a nonzero ref tail, a workspace that is not lowercase hex and equal P and C.
* Status takes only an existing owner lock, checks that the owned store holds the confirmed binding and receipt, and reports a recorded phase only when its generation is that one.

Open items for the next attempt are the native allocation refusal and short write cases, the sibling commit and missing blob fixtures, and the hook, oversized output and unavailable Git fixtures.
