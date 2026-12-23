# Typed resume and historical observation

First design for b9d749e on 227bcc6a8a4d. Implementation waits for Neon
approval. The incoming patch supplies the revision comparison. Its insertion
point precedes live validation and must move.

## Integration invariant

Only the existing unguarded workflow CLI status or resume route can observe
a historical catalog. Require a legacy profile binding, intact evidence,
terminal state and a valid receipt. Preserve the existing lock handling and
final-only `history_view` return. Never repair, recover, reuse a grant,
launch or resume historical work. Refuse unsupported records explicitly.

Keep three independent inputs to private `execute_with`. In
`library_darwin.odin` pass `guard = nil`, `observer = false` and
`expected = req.expected_revision` by name. Keep observation off by default
in `execute.odin`. Neither a revision match nor an absent guard conveys
authority. Preserve ordinary execute, CLI dispatch, GraphQL controls,
create and fenced derive. Keep current Sonnet 5.6 launch checks.

Under ownership, reconstruct and validate the committed head. Preserve the
historical exit, then the ordinary control owner check and `progress_verify`
in their existing order. Only then compare the optional library expectation
with the rebuilt stamp revision through `library_route`, before even a
terminal receipt repair, cancellation, recovery, write or launch. Invalid
evidence takes precedence over a mismatch. A present unequal value returns
`stale_revision` without effects. Absence or equality proceeds through all
ordinary checks, including fresh consent where required.

## Acceptance after approval

* In `tests/workflow_library/process.py` add the missing paired probe. Use
  the existing history fixture recipe on a fresh fixture-owned store.
  Require CLI status and resume to show the same completed historical view.
  On that very run require independent typed resume to refuse with absent
  and matching revisions, including a supplied fixture grant. Check the
  refusal report, no view, identical tree and zero worker starts. Repeat
  CLI observation afterward. A missing fixture or failed process is no pass.
* Retain all incoming read and write refusals, history and control cases.
  Check current matching resume, stale and future revisions, damaged evidence
  with a stale expectation, and stale refusal before repair. Preserve
  restoration probes, public consumer and package visibility checks.
* Keep existing Lean comparisons and Quint refusal and replay gates intact.
  They cover policy decisions. The paired production probe checks wiring.
  No API, format, dependency, dispatch or task edits. Preserve pinned Odin
  flags, Hako SQLite and the single incoming `verify:workflow-library`
  dependency in `test`.
* Coordinator alone runs the supplied manifest, diff and Odin checks,
  `verify:workflow-library` and `test:launch-profiles` serially with real
  pinned debug and speed binaries, then the integrated full suite. Use only
  private Raven fixtures, isolated HOME, XDG, temporary files and databases,
  and offline workers. Clean only fixture creations. Record each foreground
  exit status and complete log path. Missing evidence leaves acceptance open.
