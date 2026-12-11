# Parity decisions

## D-P11-OR-CONTRACT

Agent permission requests are denied unless workflow policy allows them. An ACP
turn that stops for any reason other than `end_turn` fails with error class
`permission-refused` or `refusal`. Cursor and Kiro forward permission requests
in Ask mode and cancel them in other modes.

Workflow run JSON includes `rootOutput` in Riela's shape and keeps `output` as
an alias. The parity comparator projects `rootOutput`. OpenRouter decisions
failures for insufficient credits and refusal reach JSON stderr with error
classes `insufficient-credits` and `refusal`, respectively. Loopback HTTP
overrides are scoped to the OpenRouter decisions client.

## D-P11-XWF-R5-ACCEPT: interrupted fanout branch

Riela 1ef4e014 re-runs a branch step that was running when its process stopped.
Noko does not repeat a step whose effect is unknown. `session resume` refuses
with `INTERRUPTED_STEP_UNKNOWN_EFFECT`, names each interrupted step, and offers
two ways out:

- `noko session resume <root> --acknowledge-interrupted <execution-id>`
  (GraphQL `resumeSession` `options.acknowledgeInterruptedExecutions`) runs the
  named steps again. The old execution is kept as cancelled, with the operator
  and time, and the resume lineage names it.
- `noko session resume <root> --cancel-interrupted` (GraphQL `stopSession`)
  ends the run and every branch as cancelled.

There is no `differences/*.toml` row: the coverage gate rejects a difference
without a mapped, executed parity case, and no case can stop a process inside a
branch. Noko contract coverage is
`src/composition/execution/tests/cross_workflow/kill/local.rs`.
