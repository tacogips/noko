# R4-F5 standalone Cursor

First design. Independent read-only design review must explicitly approve
this contract before implementation. Verification remains open.

Use Miko `2c8298b1edbabb71442b69990149316380347e60`. The supplied worktree
has that revision. Noko HEAD and index record `1f89f1efc215c82adf4510ee47b235f4b7484d7f`.
The coordinator owns pin integration. Leave vendor and gitlinks untouched.
See [runtime](runtime.md) and [the driver contract](../../vendor/miko/cursor/design.md).

## One explicit turn

```text
noko ai run --authorize-launch --cursor ABS --trusted-profile
  --workdir ABS --home ABS --tmp-dir ABS --model ID --grant-model ID
  [--deadline-ms N] [--usage] (--prompt-stdin | -- PROMPT)
```

The operator grants the exact executable with `--cursor` and approves all
three directories for this turn. Require both flags for consent and trust.
The operator controls stable ancestors and a reviewed offline launcher.
It must enforce no tools, hooks, network, credentials or spending. Path
checks cannot confine arbitrary code. Even stdin text reaches child argv.
Warn in help to use only non-sensitive input.

Append `.Cursor` after `.Muse_Acp` at 9. Freeze values 0 through 8.
`--protocol cursor-acp` still selects 5 and Miko `.CursorAcp` over ACP.
Keep all five profile names and mappings. Never infer a route from a
basename, model or prompt. Reject mixed selectors in either order, stray
route options, duplicates, aliases and unknowns. Allow only the form above.
No effort, grant-launcher, scratch-root, resume or passthrough. Help and
syntax errors cause no stdin read or dispatch. The literal tail is opaque.

## Ownership and admission

* Keep the existing `odin/cmd/noko` handoff to `aicli.process_main`.
  Change entry registration only if required. Append option indices and
  resize storage in `odin/aicli`. Use `cliargs`, the existing host, signal
  handlers and reporting machine. Decode and validate static authority
  before reading stdin. Freeze the grant independently of the request.
* In `odin/adapter` add a Cursor grant and Darwin runner beside Codex and
  Antigravity. Bind identity, route, Deny_All, executable, workdir, home,
  temp and granted model. Own string copies with the caller allocator.
  Roll back partial copies to Spent. Free once after reporting. Reject
  foreign grants in both directions. Generic and injected driver paths
  cannot launch Cursor. Compare all requested values byte for byte.
* Reserve Fresh as In_Flight before any adapter callback. Only the
  reserving call may proceed. Spend it even on rejection. Reentry and
  reuse leave the original state intact and start nothing. Admit only
  valid identity, exact grant, trusted profile, Deny_All, NoTools, empty
  environment, no extra features, unset effort and no system prompt.
  Recheck paths at dispatch after stdin and in direct adapter use.
* Reuse `reviewed_executable` and `private_empty_dir`. Require clean
  canonical absolute paths under 1024 bytes each. Reject symlink components
  and aliases. Require an owner-held regular executable outside the three
  trees with no group or other write access. Require empty, searchable,
  owner-private directories with distinct identities and no nesting.
  The owner provides and removes them. Never change permissions.
* Require 1 to 128 ASCII model bytes. Start alphanumeric and allow only
  alphanumerics and `._-` thereafter. Require one nonblank UTF-8 prompt
  without NUL. Keep the 1 MiB input cap and bounded stdin overflow probe.
  Miko must also admit the complete request before spawn within 128 KiB
  and 256 entries including environment, pointers and terminators. Never clip.

## Execution and publication

Only adapter imports `vendor/miko/cursor` in production. Compose
`cursor.driver(&options)` through `run_step_core` and `agent.run_turn`.
Use `agent.default_config(.Cursor)`, matching authorized paths and model,
permissions None, NoTools, no reuse and one attempt. Keep options, input,
clock and callbacks alive and immutable through synchronous close. Miko
alone launches, frames, redacts and joins. No shell or second decoder.
Expect only HOME and TMPDIR, stdin EOF and this exact child argument tail.

```text
--print --output-format stream-json --model ID -- PROMPT
```

Use one monotonic deadline from before stdin. Keep the CLI default of
300000 ms and range 1 to 86399000. Use saturating absolute time and pass
only positive remaining time to Options at open. Poll cancellation and
expiry through admission, spawn, streaming and settlement. Zero remaining
forbids launch. Preserve the first cause. Map Cursor Transport code
`-1001` to timeout. Other transport errors retain their kind. Miko owns
one shutdown per spawn including TERM grace of 250 ms and 1000 ms reap
budget after KILL. Retain ownership through join or reported loss.
Overrun fails. Cleanup may outlast the turn budget.

Keep Miko caps of 16 MiB stdout, 1 MiB per line and 4096 records plus
adapter byte and event limits. Borrow events only during emit. Deltas,
snapshots and tool warnings are provisional. Never dispatch a tool.
Require one valid nonblank terminal result, no later record, EOF, normal
zero exit and joined shutdown from Miko. Require all adapter evidence,
completed stop, successful close, no uncertainty, cancellation or expired
budget at commit and valid canonical usage. Move only verified result
storage from the agent outcome. Free the remainder once and always call
`free_step_outcome` with the same allocator. Wipe owned prompt buffers.

| Observation | Public decision |
| --- | --- |
| Invalid request or policy denial | Existing exits 2 or 3 respectively. Zero child launches. |
| Stdin failure, spawn failure, invalid stream, failed exit, allocation or cleanup failure | Exit 1. Suppress answer and usage. Preserve primary and cleanup errors separately. |
| Deadline or signal cancellation | Exit 124 or 130 respectively. Suppress uncommitted output. |
| Verified completion | Publish final text plus one LF once through the bounded Codex writer. Exit 0 only on full publication. |
| Broken, stalled or partial stdout | Exit 1. Record failed or partial publication from accepted bytes. Never resend a prefix. |

Keep execution and publication distinct. Late suppression cannot undo a
settled turn. Preserve Miko uncertainty on ambiguous failure. Never retry,
switch or fall through. Use a fixed Cursor stderr status after dispatch
with stop, turn, reason, kind, signed code, uncertainty, cleanup state and
error, and publication. Never invent a child exit or successful cleanup.
Use static preflight errors. Exclude paths, model, prompt, IDs, raw frames,
child stderr and provider messages from diagnostics.

Use `agentusage.canonical_sample` even without `--usage`. Fail closed on
invalid conversion or overflow. With the flag report one Cursor stderr
line after verified settlement. Preserve presence for input, output,
cached, total, reasoning, context used, window and USD cost. Show missing
as `?` and explicit zero numerically. Never derive totals, price or quota,
or use another provider's ledger key. Keep diagnostic writes best effort.

## Required evidence after approval

Add `verify:local-cursor` to `mise.toml` and the existing test aggregate.
Follow `verify:protocol-routes` with Raven and package prerequisites.
Require the supplied Miko revision, pinned tools and every witness.
Fail on missing prerequisites or skipped cases. Keep all existing matrices.

1. Under `tests/local_cursor` build the real `odin/cmd/noko`, an importing
   adapter consumer and a compiled synthetic child in debug and
   `-o:speed`. Use compiler source lists via `deps.py` plus direct import
   checks. Require host to aicli to adapter to cursor. Keep adapter and
   consumer free of CLI imports, cliargs free of Miko and adapter, and
   Miko agent free of providers. Forbid direct driver imports in the host,
   aicli and consumer. Preserve ACP and neutral gates.
2. Record actual launches, argv, cwd, env, stdin EOF and child identities
   outside the empty directories. Check both prompt forms with literal
   flags, metacharacters and Unicode. Exercise Cursor ACP separately with
   its protocol fixture. Assert exact old route IDs and no cross-launch.
   Reject missing consent, trust, model, mismatched grants, mixed routes,
   invalid paths, nonempty or related directories, path changes during
   stdin, invalid text, bad limits and oversized requests with zero starts.
   Check exact bounds and one over. Hold stdin open on static rejection.
3. Split UTF-8 and CRLF across writes. Coalesce records and omit final LF.
   Verify ordered progress and final replacement. Test absent, partial,
   zero and invalid usage. Reject delta-only EOF, blank, truncated,
   duplicate-key, duplicate or late results, error plus success, oversized
   streams and nonzero exit after result. Assert exact output, typed status,
   exit, launch count and absence of synthetic diagnostic markers.
4. Exercise real stdin errors, closed and full stdout pipes, silent and
   flooding children, EOF before exit, cancellation before and after spawn,
   TERM resistance and group cleanup. Observe release and no late writes.
   Use deterministic host faults for partial writes, sink refusal and
   cleanup uncertainty. Distinguish simulated evidence. Track allocations,
   fail successive allocations, mutate source buffers after grant creation,
   test reentry and fresh runs. Require no leaks, stale state or double free.
5. Run Raven Lean on `tests/local_cursor/Route.lean`. Prove by induction
   over reachable host transitions that each grant dispatches at most once,
   dispatch implies exact admitted Cursor authority, and publication implies
   that dispatch and verified clean settlement. Rejection and ambiguous
   failure cannot lead to another dispatch on that grant. No holes or
   added axioms. Treat driver evidence as inputs. This proves host decisions
   only. Native tests establish process behavior.
6. Check `Route.qnt` independently. Generate deterministic ITF witnesses
   for success, ACP separation, grant mismatch, duplicate dispatch,
   cancellation, expiry, ambiguous failure, failed close and partial write.
   Record operation and inputs from init onward. Replay from an external
   Odin package through production decode, admission, route selection and
   settlement decisions. Compare state, route, grant, counts, reasons,
   uncertainty and publication at each step. Never feed expected outputs
   into decisions. Require targeted mutants that confuse ACP, ignore model
   mismatch, retry ambiguity or publish after failed close to diverge at
   the intended step. Replay pristine traces again. Keep minimized genuine
   regressions under tests.

Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
Use `mktemp -d "$root/run.XXXXXXXX"` for each isolated harness. Set TMPDIR,
TMP and TEMP there. Isolate HOME. Separate scratch from Raven build and
trace directories under `.raven`. Clean only the owned run. Use synthetic
data and local processes only. No live account, real Cursor, network,
user workspace, UI or service. Workflow profiles and transports stay out.

The verification node owns these foreground commands once after edits.
Record each final exit status and complete log path. Incomplete logs fail.

```sh
git diff --check HEAD
mise run --jobs 1 verify:local-cursor ::: test:adapter ::: test:adapter-consumer ::: test:aicli
```

The coordinator integrates the pin and additive task changes and runs
`mise run test` on integrated sources. No execution evidence is claimed.

## Implementation notes

Written after design approval. Nothing here is verification evidence.

* `odin/adapter` gains route `.Cursor` at 9, `Cursor_Grant`, `authorize_cursor`,
  `free_cursor_authorization`, `cursor_model_valid`, `cursor_paths_clean`,
  `validate_cursor_paths` and `run_cursor_step` in `cursor_darwin.odin`. That file
  is the only production import of `vendor/miko/cursor`. `Launch` gains `home`
  and `tmp_dir`. Every other route refuses them as unsupported.
* Transport code -1001 from Cursor maps to the adapter timeout in `run.odin`.
* `odin/aicli` gains `--cursor` and `--tmp-dir` at option indices 16 and 17,
  `RUN_ITEMS` 18, five appended usage stops and `render_cursor_usage`. The host
  filesystem refusal reuses `Protocol_Host_Invalid`.
* The Cursor answer uses the bounded Codex publisher. The status line is
  `noko cursor status`. A usage line is `noko cursor usage` with eight fields.
* The gate lives in `tests/local_cursor` and runs as `verify:local-cursor`.
  It is part of the `test` aggregate.
* No minimized regression trace exists yet. Add one under
  `tests/local_cursor/regressions` when a genuine replay divergence appears.
  The replay script already replays every file there.
