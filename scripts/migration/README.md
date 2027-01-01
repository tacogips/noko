# Riela migration queue

Run the recovery kernel, durable journal and CLI integration in order.
Start with a fresh checkout, pinned submodules and full history.
Set RIELA_SOURCE to a local clone of Riela if it is outside ../riela.
Run from the repository root.

```sh
sh scripts/migration/start.sh
```

All agent steps use medium reasoning effort and one provider argument vector.
The first design only is gpt-6.3-astra on codex-agent. design-review and the
independent final review use claude-opus-5-6 on claude-code-agent and block only
on P0/P1 defects. design-revision and its design proof repairs use the same
model with workspace-write. A separate review judges the revision. The
implement and test steps and all other edits use claude-sonnet-5-6 on
claude-code-agent. A reviewer never edits or self-authorizes, and an unavailable
reviewer leaves the job open. No silent fallback exists.
`python3 -B scripts/check-workflow-roles.py` checks the seven migration bundles,
two completion bundles and ten generated jobs offline.

The queue holds a checkout lock and records one JSONL log per session
under .raven/durable. Existing designs and rejected drafts go to the
Opus `design-revision` before a separate fresh Opus review. A session
retry cannot return to first design. Failed implementations are revised by
claude-sonnet-5-6 and the resulting code gets a fresh Opus review.
Only a completed session with a positive acceptance result advances.
The queue gives each session its own scratch directory under the
checkout-hashed run directory. Keep probes in TMPDIR and persistent evidence
in Raven. The queue owns scratch cleanup. A failed Codex session whose final
events identify a refused temporary-run cleanup trap gets fresh scratch on each retry. The replacement session never executes the
refused command. Design revision revisits the design and each approval and verification
gate runs again. Repeated refusals back off from 15 seconds to five minutes. Other
adapter failures and unrelated paths do not qualify for that shortcut.

An explicitly failed run_result is retried after a minute. On a missing
result or truncated final record, the queue checks the local Riela session
and its execution lock. It waits while the lock is held, a status query
fails or input is suspended. After a crash it confirms an unowned running
session twice before restarting. A new attempt starts at design revision
or design review, with increasing delays from 15 seconds to five minutes.
Cancellation stops the queue. A missing session ID is recoverable only
after the queue has reaped its own child. An identity mismatch requires
inspection. A completed status alone never counts as acceptance.
Check the log and live process before any restart. There is no automatic
commit, merge or deployment. The coordinator verifies each candidate
against the current migration branch and integrates it separately.

## Independent lanes

Use separate checkouts so each proof gate, log, generated plan and command
has a single writer. The default is `durable`. Launch the other two with
`NOKO_LANE=authoring sh scripts/migration/start.sh` and
`NOKO_LANE=providers sh scripts/migration/start.sh`. Each advances through
three reviewed packages. Merge the pure contracts first. When combining host
changes, rerun the complete CLI and loopback regression matrix on the merged
tree. A green branch does not cover a competing change to the same adapter.

## Reference coverage

Each invocation exports separate Noko and Riela trees below .raven/durable
after taking the lock. The log gives both commit IDs, document counts and
paths. The launch fails on any missing or changed document listed in
[references.tsv](../../docs/migration/references.tsv) or
[riela.tsv](../../docs/migration/riela.tsv). Run
`mise exec -- python -B scripts/migration/test_evidence.py` to exercise
corruption, missing files and restoration on disposable exports.

For each package use [the plan](../../docs/migration/README.md) to select
operator journeys. Link the historical requirement, proposed replacement,
actual caller, fixture and result. Preserve the user outcome when replacing
old wire formats, commands or storage layouts. Keep unsupported journeys
open across lane approvals. The four queues cover recovery, authoring and
agent routing and subscription windows. Connectors, remote workers and operator surfaces have separate
acceptance criteria.

Use `NOKO_LANE=quota sh scripts/migration/start.sh` in a fourth checkout
for agentquota. Its public fixture consumer can run independently of the
per-turn ledger. Keep this checkout off the CLI and service files until
the [consumer checks](../../docs/migration/implementation-order.md#agentquota)
can run on the combined branch.

When a finished step is followed by an explicit session wall-clock failure,
the next Riela session resumes design if necessary. For all later steps it
repeats design review and the proof gate to bind the current sources to
the new session before implementation or verification. An interrupted coordinator can
recover the same four terminal records from the newest package log after
taking the checkout lock. A timeout while reading a live process does not
qualify. Test with `python3 -B scripts/migration/test_expiration.py`.

## Verification inputs

Each command in the verification step must finish with the same package
files, modes and SHA-256 digests as at entry. This includes untracked tests
and fixtures. The first line of the check log identifies the input manifest.
Keep generated reports under `.raven`. A mutation control must restore its
inputs within its command. Changes made and reverted inside one command
are invisible to this check. Compare the manifest again before integrating
a reviewed result if the checkout has since changed.
Run `python3 -B scripts/migration/test_verify.py` for the offline controls.

Generated verification reports proof audit failures separately from package failures. A proof handoff retains its diagnostic log and starts a fresh design revision and independent review before another proof record.

## Concurrent feature workflows

`features.py` materializes one independent job per feature from the queue
bundle, role table and review policy. The jobs are graphql-runtime,
quota-operator, standalone-profiles and workflow-usage. Their contracts and
tasks are described in docs/migration/concurrent-features.md. Use one checkout
per feature and never launch more than one feature in a checkout.

```sh
python3 -B scripts/migration/features.py --validate
python3 -B scripts/migration/features.py --generate graphql-runtime
python3 -B scripts/migration/features.py --run graphql-runtime
```

`--validate` writes all definitions below `.raven/features`, applies the role
checks and runs `riela workflow validate` without a model. `--run` takes a
nonblocking per-checkout lock, uses a private session store, artifact root,
logs, and a private mode 0700 scratch directory made fresh in the resolved
checkout-hashed build directory from `scripts/odin_paths.py`. TMPDIR, TMP and TEMP
get that same physical path and only that scratch is removed on exit. It runs in the foreground with the default loop guard
disabled and finite step and loop limits. An existing contract enters at
`design-review` and is never redrafted. A missing contract enters at `design`.

Reviewers run read-only and return a verdict only. Each proof gate first runs the
pinned `mise run noko:raven` task. The coordinator accepts only a zero exit whose
`run_result` session executions match the ordered step events, with
`claude-opus-5-6` reviewer records from the `claude-code` provider approving the
final design and review, passing proof and verification receipts with intact
logs, and unchanged contract and source
digests. A rejected review or failed verification may retry before acceptance. A failed, cancelled or incomplete run is
kept under its run directory and is never retried. Missing future `verify:*`
tasks fail verification until implemented. The tool makes no commit, merge or
index change. Test with
`python3 -B -m unittest discover -s scripts/migration -p test_features.py -v`.

## Parallel feature runs

`parallel.py` prepares one private checkout per named feature at a single
committed local HEAD and runs `features.py --run` in each with a bounded pool.
The design is in [parallel-run.md](../../docs/migration/parallel-run.md).

```sh
python3 -B scripts/migration/parallel.py --jobs 2 graphql-runtime quota-operator
python3 -B scripts/migration/parallel.py --prepare-only graphql-runtime quota-operator
```

Run it from the system `python3` or from the pinned interpreter. The Raven
tooling in each candidate needs `tomllib`. When the launching interpreter lacks
it, `parallel.py` runs every prepare and run child as
`mise exec -- python3 -B` in that candidate, so the checkout's pin decides the
version. The same argv, process group, signal and cancellation handling apply.
The launcher needs `mise` on PATH and fails that job closed otherwise. It
installs nothing and uses no network. The pinned direct form for one feature
is below.

```sh
mise exec -- python3 -B scripts/migration/features.py --run graphql-runtime
```

Jobs default to 2 and `--jobs 1` serializes. Add `--load-limit N` for a
positive decimal of at most 32 characters, in the units of the operating system
five-minute load average (`os.getloadavg()[1]`). Without it load is never read.
`--jobs` stays the ceiling. While the average is at most N, new workers are
admitted up to the ceiling. Above N, one fewer than the ceiling may run
at once, never below one, so a lone job always advances. The reading is taken at
each admission decision and rechecked every 0.2 seconds while workers run, so
capacity returns once load clears. Running workers are never stopped and
requests start in the order given. When the average is unavailable or invalid,
one worker runs at a time and one warning is printed. `--prepare-only` ignores
the limit and never reads load. The design is in
[parallel-load.md](../../docs/migration/parallel-load.md).

```sh
python3 -B scripts/migration/parallel.py --jobs 3 --load-limit 4.5 graphql-runtime quota-operator workflow-usage
```
 Duplicate or unknown names and
invalid jobs are rejected before anything is created. Candidates live under the
`odin_paths.py` build directory and pinned submodules are cloned from the local
source checkouts without a network. `--prepare-only` validates the real
definitions with Riela and never starts a model. A failed job never retries or
affects siblings. The batch record `batch.json` lists each state, workspace,
bundle, run directory and log. Accepted jobs still await separate integration
and every workspace is kept. Test with
`python3 -B -m unittest discover -s scripts/migration -p test_parallel.py -v`.

## Evidence for scoped checks

Follow the four stages in AGENTS.md. From the checkout root, use the same
arguments and limits for design, implementation and review. For example,

```sh
mise exec -- python -B scripts/migration/formal.py raven quint verify specs/counter.qnt --invariant safe
mise exec -- python -B scripts/migration/formal.py raven quint refute odin/connectors/host/model.qnt neverConfirmed --step admitted
mise exec -- python -B scripts/migration/formal.py .raven/raven lean prove odin/operator/proofs/Operator.lean
```

Each invocation prints a digest and log path. Read the adjacent result.json
for input files, options, Raven revision and executable digest, result and
duration timestamps. Keep the same shared NOKO_CHECK_SLOTS directory across
checkouts. Its evidence directory holds the index and logs. Pass extra input
files with repeated `--input PATH` before the command. For an approved longer
search specify `--seconds N --reason TEXT` there as well. An unchanged timeout
remains inconclusive. Missing logs invalidate successful evidence. Replay
checks still build and exercise the current Odin consumer when the simulator
restores an archived ITF set.

A local preview of Raven can be bound to just one checkout. Its private
Git directory may contain `noko-formal.json` with the absolute `checkout`
of a separately built Raven, its full `revision`, the `sha256` of bin/raven
and the Noko vendor/raven gitlink it `replaces`. The binding expires when
that gitlink changes. A preview supplies individual checks only. Final
integration requires the reviewed project pin with Veil ready.

Use `readyForFinal: true` on a plan with no gaps or slices and
`complete: false`. The coordinator runs the dependency graph including the
additional Noko gates, then the test body with dependencies already satisfied.
Review the suite and testBody logs for the same commit before declaring the
plan complete. An interrupted attempt requires inspection before recovery.
