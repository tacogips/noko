# Shared Miko usage settlement

First design. Explicit approval by independent read-only design review is required before implementation. Verification is open.

## Scope and ownership

Extend the [approved ledger](../../odin/agentusage/design.md). Preserve its status order, streaming operations, filters, receipt rules and bounds. Keep the [workflow handoff](noko-workflow-usage.md), [Cursor](noko-local-cursor.md) and [HTTP](noko-http-turns.md) contracts. This change starts at accepted value copies of `agent.Usage` and ends at borrowed output bytes.

Leave `odin/agentusage/design.md`, `odin/agentusage/design-review.md`, `odin/agentusage/proofs/Agentusage.lean` and the `APPROVED` digests in `odin/agentusage/check.py` unchanged. This document and the new proof carry the extension.

* `odin/agentusage` owns provider validation, settlement, sums, completeness and decimal rendering. Keep one pure package over base, core and Miko agent. Keep helpers private. No driver, adapter, host, IO or reverse consumer import.
* `odin/aicli/run.odin` maps the admitted adapter route in `settle`. Remove the direct sample branch. Keep machine authority, consent, framing and writes here.
* `odin/flowusage/flowusage.odin` maps the accepted grant route in `fold`. Remove `Own_Rows`, `own_key_ok`, `fold_own` and the split merge. Keep public totals and error signatures as thin projections. Keep flowrun independent of both packages.

No new route admission. Leave adapter, modelswitch, runhost, recovery, launch policy, credentials, grants, storage, profiles, journal, wire formats, quotas, private data, dependencies and gitlinks unchanged. The snapshot has no durable grant identity or restart baseline. This fold cannot reconcile across runs.

## Checked identity

Use one checked descriptor in agentusage keyed by `agent.Vendor`. Append provider tags to preserve the existing public names, ordinals and invalid zero. Vendor zero means ClaudeCode. Never cast between enums or accept a failed lookup's default. Convert explicitly in each consumer. Validate the reverse provider and transport pair on every key. Check descriptor coverage against `agent.vendor_all()`. Catalog capability flags do not override present evidence.

| Miko vendor | Required transport | Public label | Consumer |
| --- | --- | --- | --- |
| ClaudeCode | Claude stream | claude | both |
| Codex | Codex app server | codex | both |
| Antigravity | ACP | antigravity | workflow |
| PiRpc | Pi RPC | pi-rpc | both |
| CursorAcp, KiroAcp, OpenCodeAcp, MuseAcp | ACP | cursor-acp, kiro-acp, opencode-acp, muse-acp respectively | both |
| Cursor | Cursor CLI | cursor | AI |
| CursorApi, OpenAi, Anthropic, Gemini, OpenRouter | HTTP | cursor-api, openai, anthropic, gemini, openrouter respectively | AI |

Keep the full provider tag even on shared transports. Reject unknown tags, unspecified routes, invalid combinations and unsupported consumer mappings. Retain the AI run, generation and serial of one and zero step, wave and item. Preserve Claude and Codex route IDs 1 and 2. Use distinct fixed nonzero IDs for other AI bindings. Workflow copies the actual ticket and uses generation one with a stable nonzero invocation-local route binding per issued attempt. Never derive ownership from a label or completion order.

### Filter contract

Keep `Invalid=0`, `All=1`, `Claude_Code=2` and `Codex=3` in `Filter`. Append twelve tags in the order below as ordinals 4 through 15.

`Antigravity`, `Pi_Rpc`, `Cursor_Acp`, `Kiro_Acp`, `Open_Code_Acp`, `Muse_Acp`, `Cursor`, `Cursor_Api`, `Open_Ai`, `Anthropic`, `Gemini`, `Open_Router`

Append the same names to `Provider` in the same order as ordinals 3 through 14.

* `filter_matches(.All, p)` is true for all fourteen valid providers. It is false for `Invalid` and every out of range `u8`.
* A provider filter is true only for the provider with the same name.
* `filter_matches` with an `Invalid` or out of range filter is false.
* `summary` accepts `All` and all fourteen provider filters. It returns `Invalid_Argument` with a zero `Summary` for an `Invalid` or out of range filter. Pending and sealed rows use the same match rule.

Keep the line `if !filter_matches(filter, slot.key.provider) {` literally in `ledger.odin`. The existing vector control edits it.

## Settlement invariant

Each eligible serial contributes exactly one sealed row, even for an empty mask. Both callers use the same checked reserve and finish path with Success, Replace, epoch and sequence one. Check every status. Each refused transition leaves its prior state intact. Discard a failed private fold including any open reservation. Never publish a prefix. Preserve duplicate, conflict, stale, gap, wrong owner, wrong run and closed distinctions. A retry needs a fresh issued serial.

AI accepts only the first running single launch after `machine_outcome` confirms completion. Validate even without `--usage`. Failed, late, cancelled or unverified outcomes cannot publish. Settlement or requested render failure sets Unverified and clears stdout. No redispatch. Keep progress separation and one best-effort stderr attempt before the answer. A failed answer write cannot repeat settlement.

Workflow folds only on requested successful runs after join and scheduler acceptance. Keep exact redelivery idempotent at collection. Reject failed collectors, foreign runs, serial outside 1 through 256, occupied index unequal to serial minus one, invalid ticket dimensions, duplicate slots or count mismatch. Skip empty slots. Exclude local work, substitutions and cleanup. Require `summary(.All)` with zero pending and sealed successes equal to the collector count. Accounting defects return Internal with zero totals. Preserve Out_Of_Memory, earlier execution errors and Write_Failed on failed summary delivery before stdout.

For each additive field sum only present intervals in u128. Count known and total intervals separately. Complete requires positive coverage of every interval and no pending row. Keep partial evidence internally. Never derive total, add cache or reasoning twice, or infer a rate. Keep both gauges from the current interval only. Ignore absent storage. Reject unknown masks. Convert present binary64 USD once per sample to u64 nanodollars using exact scaling and nearest ties to even. Canonicalize signed zero. Reject negative, nonfinite, out of range and positive rounded to zero. Guard all additions. Never clamp or wrap.

## Projection and lifetime

Derive a closed row style from the checked descriptor. Only sealed successes render. Use one bounded writer for rows and workflow totals. Keep the old Cursor and protocol sample helpers as compatibility wrappers for direct tests. They delegate formatting and grant no publication authority.

* Serial style emits `noko: LABEL usage serial=N` then input, output, cached, total, reasoning, window and cost_usd. AI uses `serial=1` even for protocols and HTTP.
* Standalone Cursor omits serial and inserts context_used immediately before window. Cursor ACP and Cursor API retain serial style. Preserve context_used in the ledger even where the wire omits it.
* Workflow emits `noko: workflow usage attempts=N` then the same five counters and cost_usd. Never aggregate gauges. Zero attempts means all measures unknown.

Use single spaces and `name=value`. Print `?` for absent or partial, decimal zero for reported zero and nine fractional digits for known USD. Stage before copying. Short buffers leave destination unchanged. Borrow until reuse. Keep 512 bytes per row plus AI framing in 514 bytes, 512 including LF for workflow and 131072 ledger payload bytes maximum.

Keep 256 slots of at most 1024 bytes, ledger at most 257 KiB and scratch at most 4 KiB per operation. No hot path allocations, retained strings or live ledger copies. Reuse AI local storage. Wipe and free workflow ledger with its allocating allocator on every exit. Release each outcome exactly once after use.

## Acceptance after approval

1. Drive the public API from a separate importing package in debug and `-o:speed`. Check all vendors against independent expected tags, transport cross-products, labels, filters and styles. Exercise serial 0, 1, 256 and 257, swapped slots, foreign tickets, reversed joins, same-step retries, stale and conflicting receipts, discard, reset, partial masks, poisoned absent fields and explicit zero. Compare full state after refusal. Test maximum counters, checked overflow, invalid costs and the 1/1024 and 3/1024 USD ties yielding 976562 and 2929688 nanos. Check exact and one-short buffers, allocation failure, memory limits, cleanup and import boundaries with the existing deps helper.
2. Run real debug and speed Noko binaries against the independent fixtures in `tests/{usage_route,workflow_usage,protocol_routes,local_cursor,http_turns}`. Preserve literal goldens. Strengthen prefix and presence checks with independent full lines for each route. Check Codex correction to input 7 with cached 0 and total 42, Claude input 9 and USD 0.250000000, Cursor reasoning 0 with context_used 9 and window 200000, protocol input 7 versus missing, and two workflow replies totaling input 24 and USD 1.000000000. Cover mixed workflow providers through synthetic collectors. Compare exit, stdout, stderr, order and dispatch counts including no flag, denial, malformed completion, cancellation and write failure.
3. Add executable Quint in `tests/agent_usage_settlement/Settlement.qnt` with independent history and deterministic witnesses for each mapping, each filter, `All` over mixed providers, mixed coverage, duplicate, stale, wrong pair, invalid filter and limit refusals. Record operation and all inputs. A separate importing package in `tests/agent_usage_settlement/replay` replays nonempty complete ITF from init through every step using only decoded inputs against production binding, settlement, summary and projection. Compare statuses, keys, phases, masks, sums, coverage, gauges and style. `tests/agent_usage_settlement/check.py` rejects compiling mutants in private copies for relabeling, bypass, double count, missing as zero, `All` limited to two providers and wrong Cursor style at the intended mismatch. Require clean and restored passes. Retarget moved literal edits in `tests/workflow_usage/mutants.py` including merge_by_step and missing_as_zero. Preserve every existing control.
4. Add a runnable theorem in the new file `tests/agent_usage_settlement/Settlement.lean` over independent normalized histories with fourteen providers. Prove by induction that each accepted distinct serial adds its present values and coverage once, refusal preserves both and order does not matter. Prove filter matching, the complete predicate and the width bound. At most 256 × (2^24 + 1) intervals give sums below 2^97. No admits or new axioms. Native checks cover binary64 decoding, bytes and ownership.
5. Keep the existing `odin/agentusage` gate intact. Its nine Quint runs, `want_names`, pass count, seeded replay, approved digests and production mutants stay. Make one scoped edit to `odin/agentusage/check.py`. The render-reversed control anchors on `"claude" if row.key.provider == .Claude_Code else "codex"`, which the descriptor removes. Put the descriptor in `odin/agentusage/provider.odin` with each of `label = "claude"` and `label = "codex"` occurring exactly once. Add that file to the control's saved originals. Require both anchors and swap the two labels. Keep the test `agentusage.render_exact_and_short_buffer` with its pristine pass, named mutant failure and restored pass. A missing anchor still fails closed. Keep the other literal anchors in `ledger.odin` and `convert.odin` unchanged, or retarget one only with the same mutation and the same expected step, field and values.

Wire the new work into `test:agentusage` in `mise.toml`. Keep `python odin/agentusage/check.py`, then run `.raven/raven lean prove tests/agent_usage_settlement/Settlement.lean` and `python -B tests/agent_usage_settlement/check.py` under `set -eu`. The second script runs Quint check, the directed runs, a seeded run, replay in debug and `-o:speed`, and the mutants. Add the `verify:packages` dependency to that task. It is already in the test aggregate.

Use pinned mise only. Fail closed on missing prerequisites. Wire additions through the existing scoped tasks in `mise.toml` and the test aggregate. Use synthetic data, disposable homes and workdirs, local fixture children and isolated loopback only. No live providers, secrets, personal paths, UI or external calls. Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Use `mktemp -d "$root/run.XXXXXXXX"` for TMPDIR, TMP and TEMP. Clean only that run. Separate build, trace and evidence directories under `.raven`. Retain seeds and shrink failing replay cases for regression.

The verification node owns one foreground run of each command below. Record final exits and complete log paths. Incomplete evidence leaves the gate open. The coordinator owns integrated `mise run test`.

```sh
git diff --check HEAD
mise run --jobs 1 test:agentusage ::: test:usage-route ::: verify:workflow-usage ::: test:aicli ::: verify:protocol-routes ::: verify:local-cursor ::: verify:http-turns
```
