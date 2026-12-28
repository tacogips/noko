# Pin Miko's image input API without expanding Noko authority

## Decision and reproducer

At Noko `8a053a7ef93752748f28b6c9a82fff1f8cf99969`, the mode-160000 entry
`vendor/miko` (path declared in `.gitmodules:1–3`) selects
`0eb088d98e0a5f8bd3921345e5ffad4d6bf1dc92`. This is a dependency version
gap in the product. There is no evidence of a broken Noko assertion.
The old `vendor/miko/agent/types.odin:81–86` already carries images, but
`:185–191` has no driver image callbacks. At that revision
`agent/session.odin:462–473` checks presence of fields, and
`claude/request.odin:96`, `pi_rpc/options.odin:292` and
`acp/options.odin:122` reject image input. The old task list at
`vendor/miko/mise.toml:42` lacks the upstream image suite.
Noko's `mise.toml:165–183` exercises process and stream behavior and
cannot establish the new API by itself.

Design probes on the local objects, with complete logs relative to this checkout:

* `.raven/completion/miko-design.log` — exact target comparison exited 1.
  The recorded and checked-out old pin agree. The fetched local
  `origin/main` is `aba971423e23d4a69f88638491c5846391d8acf9`.
  Ancestry exited 0. Both trees have exactly one nested gitlink,
  `vendor/miko/vendor/raven` at `fbc2ff1d6ed7b239a770a9d003f6f9ade0c85839`,
  also checked out. Only the target has `agent/images.odin` and the task.
* `.raven/completion/miko-consumer-design.log` — initial invocation exited 1
  on each tree because this compiler rejects `-o:none` for `odin check`.
  Discard this invocation as compatibility evidence.
* `.raven/completion/miko-consumer-check.log` — in two fresh private scratch
  directories extract `git -C vendor/miko archive REV agent process wire acp
  claude codex cursor pi_rpc httpturn` and overlay only
  `git -C vendor/miko archive aba9714 tests/image_input/consumer` in each.
  Run `odin check tests/image_input/consumer -vet` at each extracted root.
  Old exit 1, target exit 0. The same consumer requires `agent.Image_Answer`
  at `main.odin:89,96`, `acp.Options.image_seen` at 130 and
  `agent.image_support` at 171. This tests source compatibility of the new
  API. Runtime behavior and the Noko gates remain unverified here.

## Reviewed change and invariants

Advance the gitlink by the single published commit above. Keep this design
and change only the parent entry `vendor/miko`. No edits to the dependency,
nested repository, Noko sources, tests, manifests, policies or proofs.
The revision includes a tracked `scripts/__pycache__/check_modes.cpython-313.pyc`.
Preserve its blob exactly. Use `-B`, `PYTHONDONTWRITEBYTECODE=1` and a
private `PYTHONPYCACHEPREFIX` to keep imports away from that cache.

* Capability belongs to the selected driver. At the target,
  `agent/types.odin:191–192` adds optional callbacks and
  `agent/session.odin:462–487` uses them for nonempty images. Nil callbacks
  retain legacy validation. Unknown confers no grant. The shared validator
  in `agent/images.odin` bounds count, MIME type, encoded lengths and total
  before checking base64 data. Claude and Pi encode ordered image blocks,
  ACP waits for negotiated support before sending, Codex bounds its frame
  and alone admits workspace-constrained paths, HTTP applies vendor limits,
  and Cursor CLI and API refuse. Check exact payloads, refusal before writes,
  cancellation, failed allocation and echo suppression with the upstream
  consumer and unit tests. Codex and Pi use `wire.Elide` for echoed fields.
* The upstream Claude and Pi test changes follow the new wire contract.
  Valid images must reach the synthetic peer in order. Malformed Pi data
  now fails as invalid input. Unsupported combinations still fail.
  The former Codex and HTTP helper cases are covered by
  `agent/images_test.odin:26–49`, including bytewise alphabet tests.
  HTTP decisions at `httpturn/decisions.odin:399–405` retain the reference,
  key and format checks and call the shared base64 predicate. The Cursor
  consumer at `tests/cursor/consumer/main.odin:466` increases a fixture
  timeout to 60 seconds while retaining outcome and exit-code assertions.
  No Noko expectation changes.
* Noko must continue to pass only authorized text. See
  `odin/adapter/design.md:305`, `plan.odin:722–723` and
  `run.odin:360–365`. The keyed wrapper intentionally leaves new callbacks
  nil. HTTP constructs the same step at `odin/httpturns/run.odin:120–128`.
  The separate worker uses only the prompt at
  `odin/agentpolicy/worker/execute.odin:198`. ACP options use named fields
  at `odin/adapter/protocol_darwin.odin:75` and `antigravity_darwin.odin:41`.
  Leave the optional caller-owned negotiation pointer nil. Keep the driver
  context alive through close and introduce no image buffer, cache, new
  permission, model default or path access. Preserve prompt-only assertions
  at `odin/adapter/admission_test.odin:400` and `run_test.odin:85`.
  Keep provider imports behind the adapter and the agent package neutral.
  No change to a Noko transition or theorem is proposed.

## Implementation and acceptance

With clean dependency worktrees, run from the parent, stopping on mismatch.
Use the immutable object even if the remote branch later moves.

```sh
set -eu
unset ODIN_CHECK_RELEASE
export PYTHONDONTWRITEBYTECODE=1
old=0eb088d98e0a5f8bd3921345e5ffad4d6bf1dc92
new=aba971423e23d4a69f88638491c5846391d8acf9
nested=fbc2ff1d6ed7b239a770a9d003f6f9ade0c85839
test "$(git rev-parse HEAD:vendor/miko)" = "$old"
test "$(git -C vendor/miko rev-parse HEAD)" = "$old"
test -z "$(git -C vendor/miko status --porcelain --ignore-submodules=none)"
git -C vendor/miko merge-base --is-ancestor "$old" "$new"
git -C vendor/miko diff --stat "$old" "$new"
for rev in "$old" "$new"; do
  test "$(git -C vendor/miko ls-tree -r "$rev" | awk '$1 == 160000 {print $3, $4}')" = "$nested vendor/raven"
done
test "$(git -C vendor/miko/vendor/raven rev-parse HEAD)" = "$nested"
git -C vendor/miko checkout --detach "$new"
git add -- vendor/miko
test "$(git rev-parse :vendor/miko)" = "$new"
test "$(git -C vendor/miko rev-parse HEAD)" = "$new"
git -C vendor/miko submodule status --recursive
git diff --cached --submodule=short -- vendor/miko
```

Run the dependency task once during implementation. It exists only in
Miko's manifest. Use a foreground `mise exec -- python -B` wrapper importing
`scripts.migration.run_checks` as `rc`. Resolve
`mise exec -- python -B scripts/odin_paths.py` before changing HOME.
Create a private `run.XXXXXXXX` there, use `rc.private_environment` for HOME,
XDG and all three temp variables, retain inherited internal tool, build and
slot roots, exclude credentials, set offline mode and the cache variables
above. Within `rc.pool.Control()` hold `rc.take_slot(control)` until the
child exits. Run `mise run --jobs 1 verify:image-input` with cwd
`vendor/miko` and the private environment, including its Raven prerequisites.
Use only the local fixture executables and injected HTTP peer. Keep upstream
internal workers intact. If nested mise configuration cannot run offline,
record the blocker and diagnose with the exact task body
`python -B tests/image_input/verify.py "$RAVEN_RUN_DIR"` in fresh private
Raven scratch under the same slot. Report task and diagnostic separately.
Require all eight package selections, consumer, unmutated control and all
eight designated mutant failures (capability, unknown_yes, order, base64,
count, cursor_no, echo, reserve). Save full stdout/stderr and final status
under `.raven/completion`, release the slot and clean only private scratch.
Recheck clean recursive dependency status including the tracked bytecode.
After sealing require `git rev-parse HEAD:vendor/miko` to equal the exact target.

The automatic sealed node runs the Noko batch once with the inherited
recovery environment and release variable unset:

```sh
mise exec -- python -B scripts/migration/run_checks.py test:miko verify:packages verify:check-modes verify:providers verify:http-models verify:agent-hook-events verify:migration-ledger verify:custom-models verify:provider-transport
```

Keep all automatic safety and prerequisite gates, proofs, mutation controls,
full log paths, commit IDs and final exit statuses. An incomplete log leaves
the gate open. If a consumer fails, report the exact diagnostic and call site
and compare the same case on the old pin before requesting any scope change.
At integration recheck the merged typed provider decisions consumers against
this pin, including valid and invalid assets, and retain the coordinator's
`mise exec -- python -B scripts/migration/run_checks.py --all` on the combined
commit. No exploratory full batch.
