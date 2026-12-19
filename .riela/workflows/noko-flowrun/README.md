# Odin port review loop

Run from the repository root with the reference tree and pinned toolchain prepared.

```sh
sh .riela/workflows/noko-flowrun/prepare.sh
riela workflow run noko-flowrun --workflow-definition-dir .riela/workflows --output jsonl
python3 -B .riela/workflows/noko-flowrun/routes.py
```

The last command checks the happy path, rejection at each review, failed
verification, both proof failures and exhaustion without acceptance.
Run one writer at a time. To reuse a design in a new session, start at
`--entry-step design-review` to authorize a new proof snapshot. A direct
verification in a fresh session has no approval and will fail.
When proof rechecking fails, return to design review and the proof gate.
Implementation cannot issue a missing approval. An existing snapshot is
immutable. If approved files changed, restore them or start a new session
at design review to assess the new inputs.

Astra 6.3 drafts the initial design. Sol 6.2 reviews the design and writes the proof. The
record and recheck commands in `scripts/verify-design.sh` bind approval to
the reviewed files for this session. Inspect the record and recheck logs in
`.raven` on failure. Run `sh scripts/watch-proof.sh flowrun` in a separate
terminal when the reviewer needs compiler diagnostics.
Sol 6.2 revises rejected designs and submits them for a fresh review. Terra 6.1 implements,
tests, and handles failed checks or review findings. The command node saves
the latest result in `.raven/noko-flowrun-check.log`. Sol 6.2 inspects the evidence
and the source. Only explicit approval reaches the terminal step. Require
both a completed run and `rootOutput.accepted == true`. The default execution
budget is 22 steps including retries with an eight-hour wall clock limit. On exhaustion, inspect the last log and
review before resuming. Infrastructure failures require separate diagnosis.

The workflow does not publish changes or launch the GUI.
