# Load-aware parallel feature runs

## Contract for independent review

This extends [Parallel feature runs](parallel-run.md) only at live admission.
Keep its snapshot, isolation, validation, authorization, child arguments,
result checks, evidence and cleanup rules. Implementation awaits approval.

Accept one optional `--load-limit N` or `--load-limit=N`. Before allocation,
limit N to 32 characters, require a full match of `[0-9]+(?:\.[0-9]+)?`
and require a finite positive float. Keep exact options, duplicate rejection,
feature checks and the existing one to four digit jobs rule. Help has no
effects. Prepare-only validates syntax and runs the existing preparation
and validation steps without sampling load or starting live workers.

## Admission invariant

Let C be the smaller of the requested jobs count (default two) and the
feature count. Without the option, use C throughout and never probe load.
With the option, read `os.getloadavg()[1]` once per refill decision after
isolation, while work remains pending and a slot below C is free. Compare
the raw five-minute average directly with N.

| Sample | Admission limit |
| --- | --- |
| Finite, nonnegative and at most N | C |
| Finite and above N | `max(1, C - 1)` |
| API absent, read fails, value missing, nonnumeric, negative or nonfinite | 1 |

Warn once per batch on measurement failure. Retry on the next decision.
A bad sample alone does not fail a feature or the batch.

Keep the unsubmitted suffix in request order. Count each submitted future
until completion. Remove completed futures before refilling. Submit from
the head only while the count is below the current limit. Never queue
excess work in the executor. A lower limit blocks refills until enough
workers finish. Load never interrupts a worker. Every limit permits one
start from idle and each feature gets at most one attempt.

Wait on active futures for first completion or a 0.2 second timeout so
capacity can recover even while workers block. Never spin on an empty or
completed set. Drain the last futures even after the pending list empties.
Failure leaves siblings and pending work eligible and makes the batch fail.

Check cancellation before sampling, immediately before each submission
and again in the worker before child launch. Cover submission and waiting
with the interrupt handler. On cancellation stop admissions, terminate and
reap owned child groups, join workers before cleanup and mark unfinished
requests cancelled. Preserve completed outcomes, logs and nonzero status
for incomplete batches.

## Acceptance plan

After approval change only `scripts/migration/parallel.py`, `test_parallel.py`
and the adjacent README. Document usage, units, fallback and recovery.
Keep Python 3.9 entry wrappers, standard library dependencies and all tests.
Use isolated offline fixtures, injected samples and event-controlled workers
with bounded waits. Observe submissions separately from completion order.

- Accept both spellings and boundary lengths. Reject missing, repeated,
  abbreviated, unknown, signed, zero, overlong, malformed, exponent, NaN
  and infinity inputs before allocation. Assert no probe on help, omission
  or prepare-only and no live submission during preparation.
- With C equal to three and extra requests, fill three at equality. Raise
  load and release one worker. Check that two remain and no refill occurs.
  Clear load with both blocked and require the next request on timeout.
  Verify the five-minute field using conflicting one and fifteen minute values.
- Start high, hold pressure through multiple completions and check FIFO
  submissions, peak two and eventual drain. Repeat with one job and peak
  one. Inject each measurement failure, check serial progress, one warning
  and recovery. Assert bounded waiting while blocked.
- Cancel during sampling, during refill and while blocked with pending work.
  Check no subsequent submission or launch, terminal records, retained logs
  and reaped children. Fail one worker and verify remaining requests finish
  once, including the last blocked sibling, with nonzero batch status.

Only the verification stage runs these gates. Record each final exit status
and complete log path. Missing or truncated evidence leaves the gate open.

```sh
git diff --check HEAD
python3 -B scripts/check-workflow-roles.py
python3 -B -m unittest discover -s scripts/migration -p test_parallel.py -v
python3 -B scripts/migration/parallel.py --help
```
