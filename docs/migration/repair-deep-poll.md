# Observe the three nested bindings during receipt publication

## Baseline and verdict

The check races the writer. Use the recorded reproduction on clean
`82e4017d45025a4bc17c198ad8b7617e1f681f37`, also the HEAD of this slice.
The task row in
`/Users/taco/noko-recovery-20261227-0838.1rUWluyB/project/.raven/completion/round-2/integration.7lk53bl3/report.json`
records **verify:step-combinations exit 1**. Its complete log is
`/Users/taco/noko-recovery-20261227-0838.1rUWluyB/project/.raven/checks.gr85k4t5/verify-step-combinations.log`.
The integration report itself has `finished=false` and no runner exit.
The task reached process checks (2,599 checks, one failure) after pure and
records reported zero failures. No rerun or passing result is claimed here.

In `tests/step_combinations/check.py:454–474`, the only live call to
`bindings` (467) asks for the entire store before filtering at 273–274.
The traceback ends in `tests/command_steps/check.py:458–460`. The file
`h-0000000000000007/t-0000f10100000000` passed `is_file()` and was gone at
`read_bytes()`. The truncated stack names `bindings` and the failing case
is deep. Its later snapshot at 479 does not call `bindings`.

In `odin/runhost/receipt_darwin.odin:48–63,244–300`, the writer creates
`t-` plus 16 lowercase hex digits (PID in the high half, attempt in the
low half, here 0xf101 and zero), writes, syncs and verifies it, then renames
it in the host directory to `receipt`. Deferred cleanup can also unlink an
unmoved staging inode. Either removes that name. The log cannot distinguish
the two. Neither removes a binding. The actual receipt begins with
`NKORCP01` (408–438) and would fail the NOKO filter if read successfully.
The exception occurs before that filter. A synthetic binding-shaped decoy
below separately tests that only the correct keys can signal readiness.

## Invariant and implementation

Change only `tests/step_combinations/check.py` besides this document.
A ready sample contains exactly the root, middle and leaf binding keys
with complete, distinct path identities. Equal grant values are allowed.
A staged receipt never contributes. A completed immutable binding cannot
disappear or change across samples or at the cut. Readiness is a timing
signal only. The stopped store and actual resume remain authoritative.

* Add a private live reader next to `bindings`. Start from the private
  store and enumerate names with `Path.iterdir()` at each relevant level.
  Allow an initially absent store. Descend only through the exact
  `RUN_DIR` and its `calls/c-<32 lowercase hex>/h-<16 lowercase hex>`
  hosts. Both children are peers below the root's calls directory
  (`odin/runhost/call_tree_darwin.odin:385–412`,
  `call_host_darwin.odin:204–235,339–353`,
  `odin/workflowcall/name.odin:44–65`, `odin/runhost/execute.odin:797–801`).
  Select only the literal direct child `binding` of each host before any
  file read. Require real directories and regular files without following
  symlinks. Ignore unrelated names in this live projection only. Do not
  recurse over the store, stat a temporary receipt, or use a glob that
  suppresses scan errors. Propagate errors opening listed entries, including
  ENOENT. An unlisted new path can still be pending.
* Return relative key to full bytes. Unlike the receipt, `binding` is
  created exclusively **at its final name** before the write
  (`execute.odin:1001–1023`, `fs_darwin.odin:614–641`). A first short
  read is pending. Never count a short record. Reject oversize, wrong
  NOKO prefix, mismatched host ID (little-endian bytes 20–27), or bad
  trailing SHA-256 of the first 200 bytes. See `runhost/types.odin:81–91`,
  `runhost/pure.odin:182–195,261–279` and `runstore/codec.odin:74–81`
  under `odin/`. Compare each fresh sample to the previous complete entries.
  Fail on loss, truncation or replacement, never accumulate votes from
  different samples. Reject extra hosts/bindings or duplicate child roots.
  Require one root and two different child stores with one binding each.
* At 465–473 sample while the child is alive and before the original
  600-second monotonic deadline. Break for readiness only on that exact
  sample within the deadline. Record failure explicitly on timeout or early
  exit even if files appear later. Keep the 0.05-second polling interval,
  existing one-second settling interval and sleeping-child assertion on
  readiness, 8000 ms fixture sleep, and unconditional finally kill and
  communicate with TIMEOUT. No new delay or retry. Keep the original
  case diagnostics reachable for mutation controls even on a failed
  readiness assertion (`expect` collects failures).
* After reaping, validate the existing full `stored = env.snapshot()` in
  **both** callers (479 and 490) before any refusal or plugin modification.
  Pass the ready map out of `deep_tree` for comparison. Require exactly
  three literal binding paths and exactly the same three keys under the
  original 232-byte/NOKO filter over **all** snapshot entries. Compare full
  binding bytes by key to the ready sample. Reject missing, malformed,
  extra or substituted evidence. Keep the snapshot itself unfiltered for
  all no-write comparisons.
* Check the root callees seal at [8:40] against
  `V.seal(need, env.values())` for plugin and container. Root and mid
  each call another plan and must hold SHA-256 of that entire callees file
  at [168:200]. The leaf must hold the independent seal there. Identify
  mid and leaf by the corresponding `calls/r-<32 hex>` reservation parent
  (zero then mid name) and match its run ID to the host
  (`odin/workflowcall/record.odin:23–32`). This follows
  `odin/runhost/execute.odin:732–748,828–841`,
  `call_tree_darwin.odin:299–309` and the independent oracle in
  `tests/step_combinations/check.py:277–289,431–451`. Use collecting
  expectations for these comparisons so original authority cases still run.

Keep shared snapshot, bindings, check_seal, nested, admission, recovery,
stop, siblings, modes, question and records unchanged. Their snapshots
follow synchronous calls or cuts. Keep deep's other-endpoint denial,
byte equality, successful resume and exactly-once effects, and changed's
plugin substitution denial, byte equality, restoration and resume
(477–496). Preserve cleanup, case summaries and mutation witnesses including
U5, U7 and U14 (`tests/step_combinations/mutations.py:92–121`).

## Deterministic regression and acceptance

Add scratch-only cases to `pure(scratch)` (662), outside concurrent jobs.
Use real temporary directories and synthetic binding bytes with matching
IDs and checksums. In a scoped test hook rename the logged temporary name
to receipt just after a successful file test and before open. Demonstrate
the old path with `cs.Home.snapshot` on the fixture and require the exact
missing temporary filename. Restore the hook. For the live reader force
the same rename immediately after listing host names, before consuming
the captured list. Assert the rename occurred, no temporary read, and
only two bindings. Also leave a binding-shaped temporary file in place
and a short third binding. The old content count can reach three here.
Require pending until the third real binding completes, then exactly three
correct keys despite receipt replacement.

Remove a listed binding before open and require its error to propagate.
Delete a previously complete binding between polls, truncate or corrupt
one, supply an extra key, and change a seal with a recomputed checksum.
Require loss or corruption to fail at the corresponding live or stopped
check, including when a decoy preserves the count. Exercise validation
through predicates or specific exceptions without adding expected
failures to the global collector. Check deadline and child exit with
incomplete evidence cannot signal readiness. No scheduling-dependent
tests, global patches during worker execution or suite retries.

On the sealed commit run once in the foreground with inherited recovery
roots, ODIN_CHECK_RELEASE unset, private scratch and private product HOMEs.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/deep-poll-checks.json verify:step-combinations verify:check-modes verify:migration-ledger
```

Retain runner exit and each task's final exit and complete log path.
Require all gates including package checks, unit tests, Lean, Quint,
production replay, records, process, CLI and mutations (mise.toml:7360–7406).
Report any stale ledger digest for central reconciliation without editing
the ledger. No product, dependency, proof or mode changes. The coordinator
owns the full integration run.
