# Standalone companion publication obligations

| Model obligation | Observation |
| --- | --- |
| `exclusive` | No two attempts move a tree to the same final name. A rename records the actual entry at that name before the move. |
| `completeAtPublish` | The tree observed at rename is complete, independently verified in scratch and still under current parent, source and scratch custody. |
| `preservePrior` | The separate installed A prefix, foreign entry and any published winner retain their identities. |
| `successRequiresDurability` | Installed requires a move, parent sync, exact authenticated reopen, checked close and delivery of the complete receipt. |
| `outcomes` | Barrier observations remain ordered. A move cannot be reported as a prepublication refusal, interruption or conflict. Uncertainty lacks a successful receipt. |
| `recoveryRequiresAbsence` | Interruption or uncertainty blocks fresh admission pending independent inspection with all writers stopped. An absence observation is invalidated when a foreign entry appears. |
| `cleanupPreservesUnowned` | Removal requires current custody and a proven owned scratch tree. |
| `safe` | Conjunction of the seven obligations above. |

Builds A and B and attempt slots 1 and 2 are distinct domains. The destination
can be absent, occupied by any foreign entry including a dangling link, or
hold the object installed by either slot. Copy and verification faults
summarize lower-level native IO and tree checks. The final binding input
represents the observation at the descriptor-relative rename boundary.
A process crash can strand the tree and omit its receipt. A matching
inspection observes contents independently and cannot certify the earlier
sync or delivery. Power-loss durability, adoption, signing, launch and
concrete system calls have separate acceptance obligations.

The ITF consumer takes the initial namespace from `event.input` at init.
For subsequent states decode `event.op`, `event.who` and the applicable
inputs below. Compare `first`, `second`, `disk`, `recovery` and each event
observation from the real adapter after each operation. In particular,
derive rename occupancy and tree facts from independent observations.

| Operation | Inputs and observations |
| --- | --- |
| `begin` | `build` and source authentication result in `input`. A slot is a fresh attempt. |
| `copy`, `verify` | `input` gives the copy or independent staged inspection observation. |
| `occupy` | Fixture creates the foreign entry. |
| `rename` | `binding` gives the final custody observation. `input` gives the syscall result when custody permits the call. A blocked rename with current custody must reach the exclusive syscall and observe conflict. |
| `sync`, `reopen`, `close`, `receipt` | `input` gives the parent sync, exact reopen, checked close or output result. |
| `crash` | Stop the current attempt at this boundary. |
| `cleanup` | `binding` gives custody. `input` records the pre-cleanup scratch observation for comparison, not an input to the cleanup decision. |
| `inspect` | `build` is the selected independent pin and `input` is the inspection availability under custody. |
| `retransmit` | Repeat the attempt identity. Compare the historical outcome and absence of new filesystem effects or a new receipt. |

| Directed witnesses | Boundary |
| --- | --- |
| `install_b_run`, `concurrent_conflict_run`, `foreign_conflict_run` | Both build identities, preservation of the old prefix, same-name contention and foreign occupancy. |
| `crash_before_rename_run`, `crash_after_rename_run` | Both sides of the move and independent inspection. |
| `fresh_retry_run`, `recovery_absence_race_run`, `lost_rename_reply_run` | Both ambiguous rename results, fencing and retransmission, same-build fresh scratch and stale proof of absence. |
| `uncertain_reopen_run`, `receipt_loss_run`, `sync_failure_run`, `close_failure_run` | Post-rename failure stages and committed tree preservation. |
| `parent_and_source_drift_run`, `scratch_drift_run`, `verification_refusal_run` | Independent custody and authenticity failures and protection of unowned scratch. |

## Coordinator commands

Run from the checkout root through the formal evidence wrapper. Its searches
include the Veil readiness prerequisite. Use separate fresh trace directories
and stop on a failed command. The Rust simulation limits below do not bound
the Veil reachable-state verification. Each refutation requires an actual
counterexample to its named property.

```sh
model=odin/companion/publication.qnt
mkdir -p .raven
traces=$(mktemp -d .raven/publication.XXXXXXXX)
mkdir "$traces/random" "$traces/directed"

python3 -B scripts/migration/formal.py raven quint check "$model"
python3 -B scripts/migration/formal.py quint run "$model" --backend rust --invariant safe --seed 12345 --max-samples 1000 --max-steps 60 --n-traces 1000 --out-itf "$traces/random/{seq}.itf.json"
python3 -B scripts/migration/formal.py quint test "$model" --backend rust --match '_run$' --seed 12345 --out-itf "$traces/directed/{test}.itf.json"
python3 -B scripts/migration/formal.py --seconds 180 raven quint verify "$model" --invariants safe exclusive completeAtPublish preservePrior successRequiresDurability outcomes recoveryRequiresAbsence cleanupPreservesUnowned
python3 -B scripts/migration/formal.py --seconds 180 raven quint refute "$model" exclusive --step stepReplace --seed 42 --sim-samples 20000 --sim-steps 60
python3 -B scripts/migration/formal.py --seconds 180 raven quint refute "$model" successRequiresDurability --step stepEarlySuccess --seed 42 --sim-samples 20000 --sim-steps 60
python3 -B scripts/migration/formal.py --seconds 180 raven quint refute "$model" completeAtPublish --step stepSkipVerification --seed 42 --sim-samples 20000 --sim-steps 60
python3 -B scripts/migration/formal.py --seconds 180 raven quint refute "$model" completeAtPublish --step stepIgnoreBinding --seed 42 --sim-samples 20000 --sim-steps 60
```
