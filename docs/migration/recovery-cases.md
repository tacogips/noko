# Recovery cases for the Odin coordinator

These are pending acceptance tests for [R1–R7](runtime.md). Use Noko
`a5e62e1` and Riela `627cecc` from the archived trees in each Riela job.
Noko plan filenames below live in `impl-plans/active/`, Riela filenames in
`impl-plans/completed/` unless qualified. The case IDs identify expected
outcomes across packages. Record each contributing test separately and
leave the end-to-end case open until the operator path is exercised.

## RC1. New work with damaged history

Compare Noko `p4-session-store.md` and `d39-13b-tests-session-task-gc-services.md`
with Riela `impl-plans/fresh-run-identity-hydration.md` and
`ssg2-02-fragment-hydration.md` lines 51–52 and 86.

* **runstore, catalog**. Separate identity reservations from bulk payloads.
  A validated high-water mark or collision-checked unique identity must
  survive pruning. Do not require the old SQLite layout or fragmentation.
* **runhost**. Seed two runs and one deleted identity. Damage an unrelated
  payload while preserving its reservation. Launch a third run and count
  payload reads. Require zero prior payload reads and no identity reuse.
  Repeat with a damaged reservation index. Refuse allocation until rebuilt
  or verified independently. Resume the damaged run and require a precise
  error before any dispatch. No partial history may appear as complete.

## RC2. Waiting for an answer across process loss

Compare Noko `p4-runner-nested-fanout.md` and `d39-10-cli-run-session-task-commands.md`
with Riela `wh-02-runner-suspend.md` lines 137–139.

* **flowplan, planhost**. Give a question a typed response contract. If
  unsupported, reject before running the parent. Pin the response contract
  to the revision used when the question was asked.
* **runstate, runstore**. Keep the waiting child, question ID and attempt
  fence together. Commit answer consumption and eligibility to continue
  together. Preserve a completed sibling through the wait.
* **runhost, later service**. Kill just before and after that commit.
  Resume empty, with an answer for a superseded question, then twice with
  the same valid answer from CLI and service. Empty resume redisplays the
  question with zero launches. Reject stale authority. Require one consumed
  answer, one continuation claim and one ordered join. An uncertain effect
  after claim requires reconciliation before another launch.

## RC3. Prompt overflow during stall recovery

Read Noko `design-docs/specs/design-node-stall-recovery.md` and
`p4-node-stall-recovery.md` with Riela
`design-docs/specs/design-agent-prompt-overflow-guard.md` and
`prompt-overflow-guard-04-failure-kind-consumers.md` lines 94–111.

* **agentpolicy, codexturn**. Distinguish a rejected prompt, elapsed
  inactivity, exhausted workflow steps and an uncertain provider effect.
  Check the final prompt after assembling a redacted handover. Count
  provider launches for an oversized local request separately from an
  explicit provider rejection. Never persist the secret-bearing original.
* **runstate, runhost**. Drive heartbeat-only traffic, a late completion
  from a fenced attempt and restart with depleted allowance. No heartbeat
  replenishes the budget. No automatic retry of an unchanged oversized
  input. Explicit retry with a smaller input and renewed authorization
  keeps both attempts visible. A step limit still requires an authorized
  budget change. A duplicate retry request cannot start a third attempt.
* **agentusage**. Replay terminal events in reverse order and twice.
  Charge each reported attempt once. Distinguish unreported cost from
  confirmed zero cost. Verify no user prompt leaks into diagnostics.

## RC4. Timer fires during ownership transfer

Compare Noko `p0-11-noko-cron.md` and `p4-session-store.md` with Riela
`instance-control-05-child-admission-gate.md` lines 65–68 and
`instance-control-06-parent-admission-runtime.md`.

* **runstate, runstore**. Fence admission where the dispatch claim is
  committed. Serialize transfer with claims. A parent snapshot of zero
  running sessions cannot authorize replacement by itself.
* **catalog, later scheduler and remote workers**. Pause an old timer
  between enqueue and claim, replace the revision and fire the same
  occurrence under the successor. Release the old timer after transfer.
  Require a visible skipped or superseded receipt for the loser and at
  most one effect for the occurrence. Repeat with a lost acknowledgement,
  an expired lease and an already committed claim. Preserve the original
  revision for existing work. Never fall back to local execution for a
  remote-only grant.

## Evidence and order

Model RC2–RC4 interleavings in Quint with the Rust backend. Replay the
same inputs against production Odin. Use Lean for monotonic reservations,
single consumption, attempt budget bounds and disjoint claim ownership.
Check an original proof, a targeted failing mutation and the restored
proof. Exercise actual file and process boundaries independently. Record
revision, claim, observed launch count, event order and effect certainty
in synthetic fixtures. A model cannot establish crash durability.

Land the individual contracts first. Join RC1 before restart tests, RC2
before concurrent responses, RC3 before unattended provider retries and
RC4 before enabling recurring or remote launch. Keep a phase explicitly
pending when a consumer is outside the current package.
