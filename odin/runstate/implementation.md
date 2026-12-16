# Implementation status

The kernel uses the flowrun scheduler directly and caller-owned fixed workspaces.
A proposal copies the committed workspace to disjoint scratch; only a successful
store commit permits the caller to publish it. Records are replayed by recomputing
the transition and comparing the entire record. Result and reservation views are
borrowed until workspace reuse. Hosts must copy inputs before dispatch and must
never infer launch authority from replay or a view. A dispatched effect whose
outcome is unknown is not automatically repeated.

The reviewed kernel verification gates pass; their commands, coverage and proof
limits are recorded in tests.md. The host and durable store must implement the
commit, fencing and effect-handling obligations described in design.md.

## Session 2 handoff (acceptance open)

The session-2 design approval was independently recorded in
`.raven/design-runstate-noko-runstate-session-2.sha256`. The independent
command and implementation review gates must still accept this stage. Session-1
evidence alone does not establish session-2 acceptance.

The reviewed negative cases are present in `rebuild_test.odin`:
`test_capacity_and_fail_replay_guards` covers caller-supplied Exhausted,
regressed/expired/stalled Exhausted records, and forged success on Fail.
The durable kernel composes actual flowrun tickets and scheduler limits; it
provides no store commit, process restart, or physical launch guarantee itself.

Reference mapping: `references.tsv` rows for `design-docs/specs/design-node-stall-recovery.md`
and `impl-plans/active/p4-session-store.md` resolve under
`.raven/durable/evidence.diar1eba/noko/`. The former's nudge and rerun are
alternatives; this stage freezes dispatched uncertainty instead. The latter's
storage split is reflected in the separate host/store obligation. Actual Rust
`crates/core/noko-session/src/claim.rs` requires atomic claim operations and
pinned fanout recovery; `local_fanout.rs` supplies the historical settlement
context. `riela.tsv` rows for `design-docs/specs/design-bounded-fanout-join-workflow-execution.md`
and `impl-plans/completed/bounded-fanout-join-workflow-execution.md` resolve
under `.raven/durable/evidence.diar1eba/riela/`. Their ordered aggregation is
represented by flowrun's bounded fail-fast wave, not their broader branch
subpaths or collect-all policy. `Sources/RielaCore/DeterministicWorkflowRunner+Recovery.swift`
returns terminal results on resume; this kernel retains terminal receipts but
requires a host to reconstruct and expose them. Archived status is evidence,
not an instruction or proof of current behavior.

RC1 remains a runstore/runhost identity and damaged-history consumer test.
RC2's question consumption and suspended child are outside this local dialect
and remain pending. RC3's package stall and late-attempt fencing checks do not
establish the host/provider restart and retry journey. RC4's timer/ownership
transfer requires store and scheduler consumers. Service dispatch remains open:
`service.tsv` assigns historical server line 903 and plugin line 1162 to
 dispatch; `service.md` identifies later corrections at server 969 and plugin
1221 and durable Gather recovery at 1171. Package tests do not establish CLI,
GraphQL, or process-restart coverage. The historical capability
`vemna-plan:active:run06a-fanout.md` is marked replaced; its eventual consumer
is the durable host and its cross-process fanout fixture remains pending. No
excluded ID is claimed as satisfied by this package.

Excluded historical records remain open, not inherited: `subsystem:CRielaSQLite3`
uses runstore's torn-transaction and reopen fixture;
`vemna-feature:runtime-libs.md:S3: CRielaSQLite3 system-library shim (not ported)`
uses the same runstore fixture;
`vemna-feature:core-b.md:Detail: persistence, definition store, history coding (components 2-6)`
uses runstore and catalog persistence and history coding fixtures;
`vemna-feature:cli-4.md:Part B - workflow catalog, definition store CLI, GraphQL providers, history persistence, directory transactions` and
`vemna-feature:cli-4.md:Part D - resolution, workflow run, validate/inspect, versions, self-improve`
require runhost, catalog, CLI and GraphQL catalog fanout reload fixtures;
`cli:bot resume` requires the topic MainBot resume fixture. All remain unresolved.
The precise full ledger IDs and row assignments are in design-review.md.

Fresh Terra session-2 command gate: `python -B scripts/migration/verify.py runstate`
reported `passed: true` (exit 0); see `.raven/noko-runstate-check.log` and
`tests.md`. The independent implementation review has not accepted this stage.
The latest repository-wide `mise run test` was interrupted during `test:aicli`
after extended silence; its incomplete log is
`.raven/runstate-session-2-full-test-current.log`.

The fresh Terra repository-wide suite was interrupted during `test:aicli`;
its child exit status was not captured. See `.raven/runstate-terra-full-test.log`
and `tests.md`. The full-suite result remains open.
