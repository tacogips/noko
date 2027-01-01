# One retained exit for workflow run

## Decision and evidence

Preserve every dispatch decision and give the final workflow run guard one
exit. Change only the arrangement of the two existing calls in
`odin/cmd/noko/main.odin` and the placement of their comment. Reconcile the
reviewed ledger report separately after inspecting the resulting projection.
This document proposes those edits. It does not approve them.

Use three distinct trees throughout the comparison.

* A is `d04e7a5cc67f185375970ca8972b179d167885de`. The incoming
  `wlconfirm140.log` identifies the prior audit by SHA-256
  `27baf601a456856204c3723dd68bd89d5b27f96275652585ae8c31346a7bde6b`
  and its projection by `f5e5851ee5ebc72cb696f677f4c276665a3e92e890104894eb288bcbd8397bef`.
  Its 996 checkout inputs are a comparison population, never a quota.
* B is `3cee27ee01f097afaf4a1402b1674fd50dd66cb9`. The prediction in
  `.riela/incoming/gap-native-integration158.json` is now an observed
  refusal. `.riela/incoming/nledger158.log` names B and reports
  `migration ledger: registry.dispatch: service root order or uniqueness changed`.
  It supplies no numeric exit status or completed audit artifact.
  `check_appended_dispatch` checks service before S3. The displaced S3
  positions follow from source inspection. Neither finding demonstrates
  runtime misrouting. The separate inventory mismatch in `ngraph158.log`
  cannot supply ledger evidence.
* C is the proposed production tree. Bind it to actual bytes and commit
  before reconciliation. The graph owner will use final bytes for both
  architectures. No lock, checking tool, scheduling, test expectation,
  historical source, handler or other route changes here.

## Exact edit and ownership

Move B lines 609–610 verbatim immediately after 576, before the durable
verb guard. They explain what happens after the priority routes. Leave
the workflow run guard at B 611 intact. Replace B 612–615 by the two
body lines below, preserving the surrounding braces and final LF.

```odin
	if len(args) >= 3 && args[1] == "workflow" && args[2] == "run" {
		os.exit(run_retention_exit(direct_named_alias_main(args[3:], &completed) or_else
			phcli.run_main(args[3:], &completed), &completed))
	}
```

The line budget matters. Moving the two lines restores A's 579–581
public workflow witness, including exit 97. Removing two body lines
restores validation at 616–618 and all later positions. Keep the
single expression even if the pinned compiler requires a different
line break, for example immediately after `run_retention_exit(` with
the entire first argument and closing arguments on the second line.
Require the same token sequence and rederive the byte spans. Stop for
review if typing or lazy evaluation cannot be established.

The existing Darwin interfaces are sufficient.

```odin
direct_named_alias_main :: proc(args: []string, completed: ^bool) -> (int, bool)
phcli.run_main :: proc(tail: []string, completed: ^bool = nil) -> int
run_retention_exit :: proc(code: int, completed: ^bool) -> int
```

The first procedure in `direct_run_darwin.odin:234–242` supplies the
value and success flag for Odin's optional expression. Here success of
selection means **claimed**, independent of the integer. The right
operand has the same value type, int. Evaluate the left once. On true
keep its code, including 0, 1, 2, 124 or 130, without evaluating the
right operand. Only the false return (0, false) runs
`odin/planhost/cli/host_darwin.odin:145` once on the original argv slice.
No exit-code test, eager fallback, second parse by the alias, wrapper,
local result hiding a call, or retry after failure.

Keep leading store media, durable verbs, child, rerun, model, snapshot
scan and ordinary store, review-run and HTTP claims in their present
order. Only the residual tail reaches this expression.
`directrun.parse_named_alias(args: []string) -> (Run_Options, Refusal, bool)`
claims Output seen at a scanned option boundary, including subsequent
refusals. Only .Named with .Named_JSON and no refusal executes. Preserve
the existing direct diagnostic and exit 2 on a claimed syntax or route
error. Decline leaves argv and completion untouched. Preserve top-level
run including submit precedence, workflow-call and platform boundaries.

Main owns one zero-initialized bool. Both handlers borrow its address and
argv synchronously. The bounded delegated tail still belongs to
`direct_named_run`. No allocation, pointer escape, new owner, cleanup,
thread or import is needed. After the chosen handler returns, including
delivery, trace close, completion publication and releases, consume the
same bit exactly once in `run_retention_exit`. False returns the code
unchanged. True clears the bit before signal, arm and arena checks and
permits at most one automatic finish, preserving the code on every path.
Keep the joined standalone decision and runhost's fresh terminal rules
in `completion.odin`. A fresh succeeded, failed or step-limit commit
can qualify even when delivery fails. Never infer completion from the
exit code or publish it for help, refusal or a reopened terminal.

## Independent keyed comparison

Before amending any digest, reconstruct A from its authenticated artifact
and Git blobs, B from source up to its refusal, and C from the complete
tracked source set. Do not suppress a guard to serialize B. Independently
enumerate lexical exits inside main, including nested exits, tracking
ordered active predicates and cases, balanced arguments and literal
prefix alternatives. Match the audit's token spacing and span from the
outermost predicate (otherwise os) through the closing exit parenthesis.
For every reference compare path, inclusive lines and first 16 hex digits
of SHA-256 over full lines including terminators. Retain full raw hashes.

| A order | B order | C order | Required comparison |
| --- | --- | --- | --- |
| 1–96 | 1–96 | 1–96 | Identical, including private Darwin 3/4, serve 37, worker 51 and media 96 |
| 97–104 | 97–104 | 97–104 | B lines two earlier, C restores A exactly through HTTP at 609 |
| 105 | 105 and 106 | 105 | A standalone 612–613, B claimed 611–613 and standalone 611–615, C combined 611–613 with os at 612 |
| 106–152 | 107–153 | 106–152 | B lines two later, C restores A through sole unguarded aicli fallback at 789 |

Key dispatch by one-based order. Compare line, source, conditions, exit,
ordered prefixes with discovery and historical flags, and optional
hook_path. Require A equality outside 105. At 105 keep A's sole outer
predicate and `noko workflow run` prefix. Replace only line, source and
exit with the projection above. B's inner claimed condition becomes
the optional expression's true arm. Preserve its false continuation.
Require nine retained exits, validation 106/107, web 136, connector
139/140 and subscription 142. Require unique S3 serve 127 (length at
least 4, storage/s3/serve, tail 4) before S3 128 (at least 3, storage/s3,
tail 3), and unique service 141 (at least 2, service, tail 2), with
A's exact handlers, predicates and spans. B has 128/129 and 142.
Keep all package guards 24–29 and their reverse links. No offset waiver.

For each mapped route resolve calls from predicates **and** exit tokens
using the existing import aliases and production definitions, then their
immediate calls only. C 105 must equal the union of B 105 and 106 at
that depth, retaining A's standalone and retention paths. Include
`direct_named_alias_main`, `phcli.run_main` and `run_retention_exit` as
roots. Check, among others, parse_named_alias, fail_direct, refusal_text,
direct_named_run, ignore_sigpipe, darwin_host, execute_run_windows and
gc_auto_finish. A dispatcher helper would push direct callees beyond the
audit horizon. Compare every B frontier against C, also inventory the
earlier A→B changes separately (including top-level direct_run_main's
move from named_run_main to direct_named_run). Distinguish procedure
reachability from actual literal matches. For every historical command
retain the ordered, deduplicated selector candidates by command, path,
symbol, comparison or case kind, literal and exact source reference.
Map moved lines by verified bytes. Reject lost candidates, missing inputs
or witnesses, even at equal counts. Keep literal and family branch
references separate. In particular substitute C 105 once for A 105 in
`cli:workflow run` (capabilities.tsv:186) and every dependent reference.
Recompute all consumers, including scenario copies. A candidate grants
no positive or refusal evidence.

## Manual report amendment

Use the reversible comparison in the supplied workflow ledger notes and
`wlproj139.py` as precedent. Do not assume its one-cell result. Require
the coordinator to retain an independent expected C projection and
compare it in both directions with the unmodified audit's reconstruction.

1. Verify A's report, findings, six audit input hashes and every checkout
   and pinned Rust input against its revision. Enumerate C reads afresh,
   including whole packages scanned for definitions. Record every added,
   changed or removed path, mode, blob, size, SHA-256 and reason against
   A and B. Inspect named reply, directrun, catalog, plan and runhost
   changes where read. Never substitute the browser graph's file set or
   assume tests are selector inputs. Require no lost reads. Only main
   changes in the production repair. Retain mise.toml in the artifact.
2. Compare all 2,315 rows by ledger and full key, original line, values,
   evidence and open status. Keep 1,692 capabilities, 394 replacements
   and 61 deferred by legacy ID, 110 service by (path, numeric line),
   58 CLI differences by (rust_gap, command). Preserve 46 exact, one
   parent-only and 11 absent joins, all current statuses open and all
   missing checks. Preserve both ordered occurrence relations and their
   pinned digests in the report, including 1,514 scenarios (912 distinct
   references) by include, capability, index and verbatim reference,
   and 1,585 targets. Keep reverse multiplicities, all eight parity
   partitions, obligations by ledger/gate and members, operator ordinals
   and IDs, reverse commands by spelling, triage, frozen sets, counts,
   task witnesses and every previous assertion and negative control.
3. Record each differing field with old and new bytes or references and
   source justification. Predict dispatch, capabilities and inputs
   changes. Investigate every group independently. Require exact equality
   elsewhere unless a specific derived difference is independently
   reconciled and reviewed. Reverse the enumerated changes to recover A
   byte for byte. Missing evidence or unexplained drift keeps the gate open.
4. In `docs/migration/noko-p3-ledger-discrepancies.md` manually replace
   only individually justified SHA-256 cells after that review. Preserve
   the accurate 152-exit findings prose and its digest, table order and
   all other bytes. For each of the five ledger arrays and ten other
   baseline groups use sorted-key compact UTF-8 JSON, unescaped Unicode,
   one final LF, excluding only checkout mise.toml from the inputs group
   as in baseline(). Findings hash the exact prefix before the table
   delimiter. Compare the complete proposed document and its inverse.
   No automatic refresh, copying a stale-group list, or historical closure.
   Recheck final audit metadata separately, including commit and all six
   audit_inputs. Require deterministic independent reads and full keyed
   artifact equality to the prediction before acceptance.

## Coordinator acceptance, still open

* Require pinned unoptimized Odin check and vet on the command and
  affected tests, then offline process evidence on the actual checked
  CLI in fresh private homes with synthetic fixtures. Keep
  `verify:direct-run` (named_routes, named_refusals, named_inputs,
  named_write_failure and submit controls), `verify:run-defaults` A–P
  including case_a and reopen_named_json, and `verify:cli-matrix`.
  Compare split and attached JSON before and after the ID, both spellings,
  one start and journal, matching string IDs, typed 42 and nested values
  versus quoted JSON-looking text, exact diagnostics and reopened sink.
  Keep closed and partial stdout exit 1, one write_failed and no relaunch.
* With a colliding extensionless file require the claimed path alone on
  success and failure. Missing/empty, duplicate, jsonl, text, JSON,
  extra operand, unknown after output, invalid ID, file and remote alias
  must retain their precise usage 2 diagnostics and empty stdout. Keep
  remote conflict precedence and unread stdin. Preserve missing grant,
  relative path, nonexistent absolute path, surplus, inactive and stale
  user/package controls with existing 2 versus 1 distinctions, unchanged
  pre-reservation tree, ordinal and zero children. Retain genuine spent
  reservations. Compare unknown before output, embedded option text and
  --output-file with legacy usage. Check byte-exact standalone help,
  absent file despite matching ID (1), bare file, flags before FILE,
  ./plain and plain.json (standalone file plus LF, no named state).
  Keep store, media, snapshot, HTTP, review, default run and workflow-call
  successes or refusals on their original consumers.
* Keep `verify:gc-sweep` and the separate offline driver and native
  suites in `noko-automatic-retention.md`, including
  `tests/automatic_retention/check.py` routes and trigger_and_policy.
  Additionally observe both sides of this expression with armed due
  retention in separate fixtures. Require one finish on eligible fresh
  completion, including a delivery failure with the bit set, none on
  decline followed by help, refusal or already-terminal resume. Check
  marker, deletion effects, unchanged output and status, signal and fault
  paths. Do not count a default named run as explicit alias coverage.
* Require the unchanged `verify:migration-ledger` pair
  `scripts/migration/test_audit_ledger.py` and `scripts/migration/audit_ledger.py`,
  including appended and integrated misrouting, exact spans, reverse
  links, validate candidates, stale report, substitutions and false-pass
  controls. Retain `verify:catalog-durable`, `verify:package-store-sync`,
  `verify:public-workflow`, `verify:workflow-http`, `verify:completion-journeys`
  (S3 mount and Gather), service consumers, packages, safety, check modes,
  importer checks, existing proof, replay, mutation and final suite gates.
  No new state machine or exact algorithm arises from this expression.
  Any such extension requires its own reviewed model or theorem first.

Independent review applies to the actual dispatch and ledger amendment.
No prior approval transfers. Record revision, executable identities where
applicable, final exit status, complete log path and artifact digest per
check. No verification was run for this design. All implementation,
reconciliation, review and final acceptance remain open.
