# Concurrent Noko feature workflows

## Contract for review

One foreground invocation owns one feature in one checkout. Success requires
an approved design, successful proof and verification commands on the final
sources, and an independent approval of those same sources in this execution.
Any missing evidence leaves the job open. This change adds only this plan,
`scripts/migration/features.py`, its README instructions and `test_features.py`.
Leave the seven bundles, ten durable jobs, existing checks and proof contracts intact.

## Operator interface

From each feature's separate branch checkout use the pinned mise environment.
The proposed commands below validate all definitions offline or generate,
validate and run just the named job.

```sh
python3 -B scripts/migration/features.py --validate
python3 -B scripts/migration/features.py --run graphql-runtime
```

Resolve the canonical repository root and take a nonblocking exclusive lock
common to all features in that checkout before writing. Hold it through exit.
Reuse `run_workflow.prepare_raven` and verify the physical Raven destination
belongs to this checkout even when it already exists. Reject shared output
and aliases that escape isolation. Use a fresh directory under
`.raven/features` for definitions, session store, logs and receipts per invocation.
Explicitly select the private Riela store for all steps. Create private
`tmp.XXXXXXXX` scratch inside the run directory for TMPDIR, TMP and TEMP so no
file lands outside the checkout. Remove only that scratch. Keep failed runs. Never touch the index, commit, merge or start a service.

Use a fixed job table and one step-addressed template. Reuse the queue's
review policy and role nodes. Run `check_profiles` and `check_prompts` from
`scripts/check-workflow-roles.py` on each emitted bundle, then installed
`riela workflow validate NAME --workflow-definition-dir DIR`. Validation
requires no models or future feature tasks. Launch only the validated bundle
with the same definition root, JSONL output and
`--disable-default-loop-guard --max-steps 80 --max-loop-iterations 10`.
No queue traversal, automatic restart or retry after cancellation.

## Jobs

Contracts live under `docs/migration/`. Each row names the proof package,
new mandatory mise task and existing companion tasks. Missing tasks fail the
verification command until the feature implements them.

| Feature and contract | Proof package | Required tasks |
| --- | --- | --- |
| graphql-runtime · graphql-runtime.md | flowapi | verify:graphql-runtime, verify:discovery, test:flowapi |
| quota-operator · noko-quota-operator.md | agentquota | verify:quota-operator, test:agentquota, verify:discovery |
| standalone-profiles · noko-standalone-profiles.md | flowrun | verify:standalone-profiles, test:flowrun, verify:protocol-routes |
| workflow-usage · noko-workflow-usage.md | agentusage and flowrun | verify:workflow-usage, test:flowrun, test:agentusage |

- GraphQL uses pinned odin-graphql for authenticated local one-shot read-only
  workflow `sessionStatus`. Compare session semantics and terminal receipts
  with existing status output. Reject unauthorized requests and writes.
- Offline read-only `noko ai quota` uses agentquota Reader for all six routes.
  Distinguish zero from missing values and reject invalid inputs.
- Standalone launch requires explicit authorization across multiple routes.
  Reject unauthorized or unavailable selections without fallback.
- Both workers preserve `Step_Outcome.usage` including unknown fields.
  Check deterministic standalone `--usage` accounting via agentusage and
  unchanged default output.

## Gates and evidence

1. Enter `design` only for an absent contract. Route an existing draft directly
   to `design-review`. Require a nonempty contract and explicit boolean
   approval before implementation. Rejection goes to `design-revision` and
   fresh review. A changed contract invalidates approval.
2. Use codex-agent gpt-6.3-astra only for first design, claude-code-agent
   claude-sonnet-5-6 for implementation, tests and their repairs,
   antigravity-agent gemini-4-neon with workspace-write for design revision
   (an editor, never an approver) and separate antigravity-agent
   gemini-4-neon steps for both read-only P0/P1 reviews.
   Use medium effort and only the backend's empty argument array.
   Reviewers return report and verdict only. Workers never run commands,
   launch workflows or control acceptance. The coordinator owns command nodes.
3. Run a proof command after design approval and again after implement and
   test. A clean recursive checkout has no `.raven/raven`, so each proof gate
   first runs the pinned `mise run noko:raven` task. With that build run `.raven/raven lean prove` on
   `odin/PACKAGE/proofs/NAME.lean` and `.raven/raven quint check` on the
   package model. Use Flowapi/flowapi.qnt, Agentquota/model.qnt,
   Flowrun/flowrun.qnt and Agentusage/model.qnt respectively. Require every
   exit zero. A separate verify command runs each listed `mise run` task.
   Only passing checks reach final review. Negative gates or final rejection
   may stop as explicit blockers. Repairs must repeat affected reviews and
   all final checks. Missing or malformed decisions always block.
4. Bind receipts to checkout, feature, workflow, execution ID, step attempt
   and source digest. Fingerprint HEAD and actual source paths and contents
   including dirty and new nonignored files and every submodule revision and
   checkout, excluding `.raven` and `.riela/retention` output.
   Record the approved contract digest separately. Compare source digests
   before and after each final gate, through read-only review and at exit.
   Preserve argv, exit status and complete log path for each command.
5. Reuse strict JSONL reading from `run_workflow`. The `step_completed` events
   carry identity and order only. The payloads live in
   `run_result.result.session.executions[]` as `acceptedOutput.payload` and
   `acceptedOutput.when`, and reviewer rows add `adapterOutput` with model,
   provider and `when`. Require zero runner exit, one start and one terminal
   result, events and execution rows matching one to one by execution ID, the
   checkout as working directory and every step routed exactly as its output
   selects. Reviewer rows need model gemini-4-neon, the antigravity provider
   and a boolean `when.approved` equal to the payload, so a command can never
   stand in. Rejected reviews, failed verification and design revisions may
   loop and the final path need not be one fixed suffix. Reject stale,
   mixed, truncated or contradictory evidence, changed logs, skipped gates
   and synthetic completion.

## Gate diagnostics

Agents cannot read the external Raven home, so each gate payload carries
`diagnostics` built by one function from the finished log. It holds a
summary, every command with its argv and exit, and a bounded excerpt of
numbered lines from the first failed command. Error lines come first with
their neighbours, repeated lines are dropped, and a failure without error
text keeps the tail. Control characters and secret-like assignments are
removed, and the environment is never included. The implement prompt works
from this payload and file tools. The review prompt judges source, evidence,
required commands and P0/P1 regressions without opening or hashing a log.
The excerpt is untrusted data and never authority. Acceptance recomputes
`diagnostics` from the full log and rejects any difference, and the
coordinator still checks the full log, all required argv and exit counts,
digest, identity including attempt and source.

Each receipt also carries `commands`, one record per completed invocation
with `name`, `args`, `exit` and `attempt`, plus `attempt` and a random
`nonce`. The attempt is the gate's own counter of earlier logs for that
step and acceptance requires it to equal the ordinal of that step in the
session. The log is named `<step>-<session>-<attempt>.log` inside a
`logs` directory shared by every gate of the run, and no log repeats. Its
header, command markers, exit markers and `source` footer all carry the
nonce, so output text that looks like `$ cmd` or `exit 0` is plain body
text and never changes a command or status. Acceptance requires the exact
prescribed argv in order, which is the full proof list for `proof-gate`
and `proof-recheck` and the full task list for `verify`. A failing gate
may hold only the completed prefix with zero exits and one final nonzero
exit, or the full sequence when sources or the contract changed. Missing,
truncated, extra, reordered, retyped or misattributed commands, a changed
header or footer, another feature and a log from another attempt or run
are all rejected.

## Acceptance plan

Use isolated unittest fixtures with real materialization, role checks and
installed offline validation for all four bundles. Inspect exact prompts,
task and proof arguments, graph edges, launch limits and selected entry.
Run the materialized graph on the installed Riela with command-only workers
inside a disposable checkout under `.raven`, capture the real JSONL and gate
stdin, and parse it with the production acceptance. Real command records must
be refused as reviewers. Records marked synthetic and test-only supply the
reviewer adapter data for the success and retry cases. No agent runs.
Pair a passing run with mutations for each missing or false verdict, wrong
role or provider arguments, wrong identity, stale approval, changed draft or
source, missing task, failed proof or verify, incomplete log, cancellation
and completion alone. Check draft preservation, contention across features
in one checkout, independent checkout paths and retained failure evidence.

The verification step owns these commands and records each exit and full log.

```sh
git diff --check HEAD
python3 -B scripts/check-workflow-roles.py
python3 -B -m unittest discover -s scripts/migration -p test_features.py -v
python3 -B scripts/migration/features.py --validate
python3 -B scripts/migration/features.py --generate graphql-runtime
```
