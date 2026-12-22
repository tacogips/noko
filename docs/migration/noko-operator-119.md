# Worker discovery at 119 operations

First design only. Independent approval is pending. Keep implementation closed until approval.

## Invariant and exact order

For every index 0 through 114, selection, exact ID lookup and the rendered block must agree with 227bcc6a. Preserve every address, ordinal, group and title, grant, effect, syntax, example, flag, result, limit, telemetry and authorization rule. Preserve document delegation, all eight handover mappings, handover source and project unchanged. The 78–81 positions in 4629ff6 were relative to a historical prefix. Memory stays at 78.

Append Worker after Delegation and exactly these Json entries after Drone. Use the complete group title and entry text from handoff 2 and the independent display rows from handoff 4.

| Index | Operation | Public ID | Grant | Exact effects |
| --- | --- | --- | --- | --- |
| 115 | Worker_Classify | noko.worker.classify | Store_Launch | Reads_Local, Writes_Store, Launches |
| 116 | Worker_Resume | noko.worker.resume | Store_Launch | Reads_Store, Writes_Store, Launches |
| 117 | Worker_Cancel | noko.worker.cancel | Store_Write | Reads_Store, Writes_Store |
| 118 | Worker_Inspect | noko.worker.inspect | None | Reads_Store |

Require 119 unique IDs in that order. Every hit round-trips. Invalid indices and inexact keys return empty misses. Discovery never executes a verb.

## Test amendments before integration

1. Adapt handoffs 3 and 5 to the live Odin references and external operator consumer. Snapshot the independent 115-row prefix in Python before extending ROWS. Keep every intermediate assertion. Derive WORKER_BASE from DELEGATION_BASE plus its reference length and separately pin 115. Use each segment's own base and length for old end checks in operator, rerun and serve tests. Retain explicit checks for documents 68–69, quota 72, diff 75, Git finalization 76–77, handover 83–90, rerun/lineage 96–97, topic through occurrence 98–100, serve through continue 101–107, managed 108–112 and specialist/drone 113–114. Check both totals, every worker field above, inspect last and exact rendered output at 118. Replace the old 115 miss with a hit.
2. Extend discovery.qnt IDs, COUNT, projections, invariants and named traces. Require both lookup and select for each full worker row with concrete bounds from the limit text, no wildcards. Keep 114 and earlier witnesses. Require misses at -1, 119 and 120 plus near spellings and private child keys. In quint_check.py require these independent witnesses. In replay/main.odin check production count and boundaries and compare init and each decoded action through public lookup/at against all observed fields, including effect order and bounds. Preserve malformed trace and mutant controls. Require an altered worker observation to diverge and the restored trace to pass. Use descriptive Quint parameters and parenthesized action predicates.
3. In tests/check.py compare the entire ordered root and each block byte for byte. Keep deletion, duplication, reorder, stale disclosure, canary and restoration probes. Exercise worker --help and -h against the four public forms, with no child listing. Check missing/unknown verbs, extra help arguments, repeated or unknown options, missing native consent and forbidden launch flags on cancel/inspect. Require exit 2 and one v1 rejected JSON object on stdout with the expected op and exact reason, no secret echo, unchanged scratch tree and absent launch sentinel. Follow the frozen CLI. Otherwise well-formed `classify --root DIR` and `resume --root DIR` without `--allow-native` give reason `missing-native-authorization` with op classify or resume. Missing or unknown verbs and extra help arguments after `worker` give reason `usage` with op worker. Repeated or unknown options, including any `--allow-native` on cancel or inspect and other forbidden launch flags there, give reason `usage` with the verb as op. Argument parsing is checked before consent, so a malformed classify or resume also gives `usage`. Check bare child refusal separately. Preserve every prior smoke and fixture.
4. Measure root_size and all four operation lengths. Keep ROOT_BUF_CAP at 131072 if it fits. Require exact caller storage to succeed and one byte short to return false and empty, without partial output. Subtract in int before size_t conversion. Report overflow for review without truncation.

## Production boundary after approval

Reconcile the four conflicts in operator.odin, operator_test.odin, operator/tests/check.py and tests/operator_consumer/main.odin. Handoff 1 already routes exactly worker once to workerhost.process_main with the remaining arguments. Preserve work and all other scopes. Keep __child controller-only. Update live counts in the allowed migration documents while retaining the 115 baseline history. Freeze other prepared sources, pins and mise.toml. Verify that verify:worker-placement alone was added to test with prior tasks intact.

Keep placement pure, placementstore responsible for private Hako SQLite transactions, and workerhost responsible for parsing, process control and cleanup. No Turso, provider, transport or test dependency in the kernel. All verbs require --root DIR. Only classify and resume require --allow-native. Classify admits a fresh private absolute root and 1–16 validated headers (4096 decoded bytes each, 96 KiB stdin). Run two isolated copies of the pinned executable with empty environments, two attempts per item, five seconds per attempt and 60 seconds per run. Resume fences the old controller, requires matching image and proven stop, retains charges and uses committed inputs. Cancel preserves first intent without launch. Inspect never creates or repairs. Unsupported durable session or remote execution remains a documented refusal.

## Coordinator acceptance

Run the supplied foreground checks once after integration, retaining final status and complete log path for each. Require clean diff and receipt checks, pinned CLI vet, size probe, operator and clispec tests, independent consumer, Python syntax and the joint worker-placement and discovery gates. Preserve ODIN flags and Sonnet 5.6. Use private checkout Raven runs for binaries, traces, HOME, XDG, temp and fixture databases. Clean only owned fixtures.

Require debug and speed native CLI evidence for ordered classification, admission failures, interruption and recovery, cancellation races, read-only inspection and resource restoration. Preserve warning-free Lean proofs of single publication, terminal stability and receipt uniqueness under the reviewed transition guards. Require placement Quint and real replay to compare decisions, bindings, charges, stop evidence and receipts through refusal and retry, including stale generation, double charge, late publish, timeout and receipt mutants. OS behavior needs native evidence. Outbox capacity remains store-tested and held-slot recovery has host-unit coverage. Missing evidence or incomplete logs leave acceptance open.
