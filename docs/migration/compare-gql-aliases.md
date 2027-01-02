# Eight local gql commands, D49–D56

Comparison base `f85d52008fa24ac6eb88e95b4a3caf3a0096fa8c`. Each row retains
the exact key of `docs/migration/cli-differences.tsv`, class
`uncatalogued_live_leaves`. D50 routes from triage to service
(`assignments.tsv`). The long spelling is a control. It cannot close a
short-spelling row. This record changes no ledger disposition.

## Source evidence

R and T below mean `src/commands/services/graphql.rs` and
`tests/integration/cli_graphql.rs` at Rust
`a5e62e1aa6e2420f1a24de437dcba95ebf516340`, read with `git show`.
These are historical assertions. Rust was not executed. R23–60 selects
the action, R73–137 checks operands and R149–214 routes the call.
T242–314 `graphql_session_queries_read_local_store` (S below) runs a mock
workflow, takes the listed session ID and for each named long-form action
requires success with that ID in JSON, one JSONL line and quoted text
with colon-separated lines, then exit 1 with stdout error code
`SESSION_NOT_FOUND` for `missing-session`. S does not run the short prefix.

|Key|Rust handler and independent assertion|Current decision and consumer|
|---|---|---|
|D49 `noko gql document`|R87–104,124–127,196–211. T163–209 `graphql_execute_rejects_two_sources_exit_2` includes document, requiring 2 for zero or two sources and array, null or invalid variables.|Read a granted document. Use document matrix below in `tests/graphql_document/check.py`.|
|D50 `noko gql execute`|R87–104,196–211. T115–127 `gql_alias_matches_graphql` requires equal exit and streams and success for `__typename`. T132–159 `graphql_execute_query_file_with_variables` selects Find and returns String. T163–209 includes execute. T213–218 `graphql_execute_errors_exit_1` requires nonempty errors on stdout. T222–238 `graphql_execute_rejects_blank_bot_id` requires 1 and INVALID_EXECUTION. T413–450 `graphql_execute_runs_catalog_workflow` requires a string sessionId, completed and exitCode 0.|Use the execute matrix in the same harness. Explicit profiles replace ambient introspection and mutation. Catalog launch is a separate operation below.|
|D51 `noko gql inspect-session`|R105–116,128–133,186–194. S268,273–314 checks inspect-session formats and missing ID.|One confirmed snapshot. Exercise inspect-session in the snapshot matrix.|
|D52 `noko gql schema`|R50,127,207–211. T115–127 `gql_alias_matches_graphql` compares both streams and successful status for schema.|Static file or runtime SDL. Exercise schema in the document harness.|
|D53 `noko gql session`|R105–116,186–194. S267,273–314 checks session formats and missing ID. T389–403 `gql_help_uses_invoked_alias` requires Usage with the short prefix.|Use the session snapshot matrix with explicit root and shared snapshot help.|
|D54 `noko gql session-health`|R105–116,186–194. S270,273–314 checks health formats and missing ID.|Single-run Health grant. Exercise nested progress and backendActivity in the activity matrix.|
|D55 `noko gql session-progress`|R78–80,105–116,186–194. S271,273–314 checks progress formats and missing ID. T315–331 also requires successful --include-children.|Single-run Progress grant. Exercise bare progress and child refusal in the activity matrix.|
|D56 `noko gql workflow-session`|R105–116,128–133,186–194. S269,273–314 checks workflow-session formats and missing ID.|Keep the existing workflow-session refusal control and require unchanged or absent storage for each mode.|

R139–184 and T389–410 select invoked-alias help including manager help.
Odin `odin/cmd/noko/graphql_darwin.odin:19–34,57–66` advertises gql in
common graphql help. Keep `tests/graphql_document/check.py:438–484`,
including both-prefix identical help and manager checks. Snapshot and
report help name both prefixes. Preserve discovery, including a check
after line 659 that common help mentions `noko gql`. No historical case
licenses an implicit store, broader schema or different help golden.

## Reproduction and invariant

`odin/cmd/noko/main.odin:300–303,415–421` selects snapshots before
activity before generic documents. Changing prefix preserves the selected
operation, required grant, error class, output and durable effects for
fixed inputs and clock. Activity samples may differ only as the clock
and the derived class allow. A syntax refusal precedes access. A read
cannot create, recover, launch or inherit authority. Enforce independent
expected tuples, even when the two prefixes agree.

The failures are holes in consumer coverage. No product defect was
observed in the sampled cases. Reproduce on the base by enumerating the
loops below against the required rows. The pre-change failure is a missing
invocation or assertion. The counterexamples below specify which wrong
outputs would escape today and must fail after the change. Compare the
required case list with actual calls before and after. Exercise real
binaries and stores throughout. No simulated responses qualify.

### Document and schema

`tests/graphql_document/check.py:438–455` mostly exercises execute
grammar, :486–529 sends file failures only to graphql execute and
:406–435 allows some unspecified errors. Success at :647–659 cannot
detect a gql document denial that opens a file, a gql execute mutation
that returns a different error, or schema accepting a positional operand.
The oracle follows `odin/graphdoc/graphdoc.odin:60ff` and
`odin/cmd/noko/graphql_darwin.odin:57–122,124–204`.

Keep both prefixes × document and execute × `--query`, `--document`,
`--query-file`, `--document-file` with TWO, `--operation-name B --file W`.
Keep PAGE variables, external consumer, loopback and confirmed runtime
checks. Keep literal FILE_SDL and RUNTIME_SDL equality for `schema` and
`schema --runtime`, and closed stdout :532–543. Append a helper before
the entrypoint and call after :659 before the trap closes. Use
`product(..., env=ambient)`, both prefixes and verbs and the existing
W, run 7 and private store R. Snapshot new input fixtures before reads.
Keep :665–674 guarding against dials, store or workdir changes, extra
launches and HOME writes. Use independent literals for the following results. Q denotes `{ metadata { nodeCount } }`.

* One source and exactly one of `--file W` or `--runtime 7 --store R`.
  Exercise no grant, no source, duplicate query, query plus document or
  query-file, both grants, and `--variables` with each of `[]`, `null`,
  `invalid`, using otherwise valid inputs. Also try schema with a bare
  extra operand, duplicate --runtime and stray --query Q. Each gives
  `(2, "", USAGE)` where USAGE is `usage: noko graphql <execute|document|schema>\n`.
* With a valid file grant try absent and 32,769-byte query files.
  With valid query try absent and 1,048,577-byte workflow files. Expect
  1, empty stdout and exactly `noko: graphql: input_unavailable\n` or
  `noko: graphql: input_limit\n` respectively. Reuse local_failures
  fixtures after :662. Keep 8,192 accepted and 9,000/32,768 document
  RESOURCE_LIMIT envelopes distinct from source IO.
* For `{ noSuchField }` and `mutation { executeWorkflow(input: {workflowName: "fixture"}) { status } }`
  on file and `mutation { sessionStatus { sessionId } }` on runtime
  require 1, empty stderr and exactly
  `{"errors":[{"message":"Unknown field","extensions":{"code":"UNKNOWN_FIELD"}}]}\n`.
  Neither profile exposes a mutation root. Do not accept any error,
  a null data member or an INVALID_EXECUTION fallback. For STATUS
  with run 99 and with truncated run 7 receipt in the existing copies
  (:626–642), expect 1, one stdout RESOLVER error and empty stderr for
  both. Check each copy unchanged. This interface collapses those causes.
  A fault changing only gql document input_limit to input_unavailable,
  only gql execute's mutation code or only gql schema extra to success
  must now be caught.

### Snapshots

`odin/sessionsnapshot/sessionsnapshot.odin:25–36` and
`odin/cmd/noko/snapshot_cli_darwin.odin:29–30,40–74,93–156` require
`N --store ROOT [--output json|jsonl|text]` with canonical positive ID
and absolute root. Only an observed missing run in a valid store is
Missing. Use `tests/graphql_session_snapshot/check.py:37–50,107–138,273–282,294–322`
for exact success bytes, tree, help and usage. Retain
`tests/graphql_session_manager/e2e.py:505–523` for parked 7, six spellings
and default missing 99 versus missing root.

At :285–292 refused uses SPELLINGS[-1] and skips the absent tree.
Extend that loop over SPELLINGS × MODES, retaining its last spelling,
all existing damage and assertions. For each invocation compare tree
before and after, or assert `not os.path.lexists(root)` before and after
and unchanged parent tree for absent root. Keep the original baseline
across calls. Include spelling and mode in diagnostics. At :395–403
require torn fbind and frcpt on family 8 and absent root with ID 7
to give STORE_ERROR, valid singleton with 99 NOT_FOUND. Every default,
json, jsonl and text refusal is 1, empty stderr and stdout exactly
`{"data":null,"errors":[{"message":"workflowSession failed","extensions":{"code":"C"}}]}\n`
with C equal to SESSION_STORE_ERROR or SESSION_NOT_FOUND. Perturb only
gql inspect-session text on torn frcpt or gql session jsonl on missing
root, or leave an empty directory on missing root for gql workflow-session.
Each was invisible to the original corresponding assertion.

### Activity

`tests/session_activity/check.py:71–97,262–315` uses COMMANDS without
gql for grammar and refusals. :134–161 covers default JSON but omits
gql health text and samples only two text fields. A missing monitor,
a stray manifest and a damaged timed entry do not exercise a present
but short manifest. `odin/runstore/monitor.odin:203–209` requires exact
length and commitment. `odin/cmd/noko/activity_cli_darwin.odin:42–53,71–88,123–168,204–275`
parses `N --store ROOT [--output json|text]`, chooses one fixed grant
and distinguishes absence before mapping store errors. Preserve the
separate one-shot `workflow serve --session-activity N --store ROOT --once --allow health|progress`
bearer and wire assertions. CLI progress errors are not HTTP view codes.

Append helpers after :315 before main runs. Call from suite after parity
and from refused for existing damage fixtures after :267. Keep COMMANDS,
grammar, default comparisons, leak checks, failed output and loopback
intact. Use report for per-call tree equality with both graphql and gql,
both verbs and explicit json and text. Include gql default failures.
Use a separate copy in refusals, truncate exactly one final byte from
`h-%016x/monitor` for mid and run the CLI helper there too.

* Require 0 and empty stderr for monitored 9. Compare compact one-line
  JSON, ordered keys, stable progress against parity and the reopened
  status via check_progress. For text require the complete ordered
  dotted lines with trailing LF, plain ID, null unavailable fields and
  nested engine members. Prefix progress fields with `progress.` only
  under health and check top-level ID and backendActivity there.
  Read start just before each call. Require an integer age within
  `[max(0, start-ended-5), now_ms()-started+5]` using the monitored
  fixture bounds, and activity_of that sample (active through 30,000 ms,
  quiet through 180,000, then stalled-suspect). Never pin elapsed time.
* Require 1 and empty stdout. Exact stderr including one LF is
  `SESSION_NOT_FOUND\n` for 99 in a sound store, or
  `SESSION_STORE_ERROR DETAIL\n` with UNMONITORED for ordinary 7,
  MISSING for deleted monitor and CORRUPT for the short monitor.
  Keep existing allowed sets for other damaged entries. Forbid paths,
  prompt, secrets and additional diagnostics.
* For `09`, unsupported jsonl and `--include-children` on otherwise
  valid operands require `(2, "", "INVALID_SESSION_ID\n" + usage_of(verb))`.
  Keep `docs/migration/noko-session-activity.md:70–71`. A changed gql
  health text age or a gql progress short-monitor MISSING response
  previously escaped and must fail these assertions.

## Separate authorities and remaining differences

Rust `src/commands/services/graphql/schema.rs:16–45` opens a local
owner schema. For D50 the authorized catalog equivalent is
`noko workflow serve --launch N --store RUNS --once --read --source --catalog-snapshot KEY --max-steps 5 --deadline-ms 20000`
with private catalog config, store and project, active imported snapshot
and one authenticated loopback `launchWorkflow(runId: "N")` selecting
sessionId, revision, waiting and cause. See `tests/graphql_launch/check.py:216–217,452–454`
and `catalog_cases.py:39–66,99–134,198–227,331–403,564–600`.
Compare independent `workflow run --store RUNS --run-id 1 --catalog-snapshot KEY`
with the same limits and HTTP ID 2. Each gets its own durable run.
Require clean host exit 0, empty stderr, only endpoint on stdout,
confirmed ID and revision, waiting false, succeeded, matching reopened
journal and receipts. No agent for literal. Driver dropped reply commits
one claim, journal and one synthetic start. Preflight syntax 2 or denied
authority 1 announces nothing. Rejected token, injected grant, wrong ID,
inactive head or drift add zero launches and no new durable state.
Preserve the rival's state. Precommit loss differs from late failure
after a claim. Keep the active-head mutant. This evidence tests a
bounded launch, leaving historical ambient execution, schema discovery
of that mutation, bot validation and identical status fields unmatched.

Rust `src/commands/services/graphql/session.rs:28–71,115–127,170–185`
uses local IDs, stdout GraphQL errors and owned child rollup. Current
helpers require canonical decimal IDs. Use 99 for absence, since
`missing-session` is now usage. Reports have compact JSON but no jsonl
flag, plain text strings and sanitized stderr on failure. Snapshots
retain jsonl and stdout envelopes. For D55 only the separate authenticated
`noko serve --graphql-public --graphql-runs ROOT` surface here reads
`sessionProgress(sessionId: "P", includeChildren: true)` across runs.
`tests/graphql_public_sessions/cli.py:130–165,222–226,242–263` verifies
child and grandchild without truncation, refuses broken or cyclic
lineage, and keeps the cycle out of the parent tree. See
`odin/cmd/noko/web_sessions_darwin.odin:462–505` and
`odin/publicsessions/publicsessions.odin:342` for the consistent read
and 1,000 limit. Foreign-owner filtering, truncation at scale and
restart remain separate evidence needs. Inline run-child family 8
can yield a snapshot but lacks a separately followable child ID.
Keep its tree refusal (`web_dispatch_darwin_test.odin:214–216`) open
as an independent visibility difference. Neither positive tree nor
cycle coverage establishes inline support.

## Offline observations

On the comparison base, the runner built `.raven/check/noko` with
`-o:none`. A foreground `mise exec -- .raven/raven builds run -- python -B -`
observation using the three harnesses' existing fixtures and snapshot
cli under private HOME exited 0. Complete transcript
`.raven/design-streams.log` records each tuple and tree comparison.
This sampled the real short prefix, without injecting errors. All
compared trees were unchanged. No assertion of network or process
isolation is inferred from a tree comparison.

|Key and transcript lines|Observed status and streams|
|---|---|
|D49 1–9|File TWO B gave 0, `{"data":{"metadata":{"stepCount":3}}}\n`, empty stderr. Duplicate, mixed and invalid variables gave 2 usage. Oversized and absent query files gave 1 input_limit and input_unavailable. File and runtime mutations gave 1 UNKNOWN_FIELD exactly as above.|
|D50 10–18|Execute independently returned the same nine tuples, including denied executeWorkflow. No new run.|
|D51 22–25|inspect-session text 7 gave 0, null parent, quoted root and session 7, completed. 99, short frcpt 8 and absent root returned 1 with NOT_FOUND, STORE_ERROR, STORE_ERROR bodies respectively. Empty stderr throughout.|
|D52 19–21|0 with file metadata SDL or runtime sessionStatus SDL and empty stderr. Extra operand gave 2, empty stdout, USAGE.|
|D53 26–29|session text returned the same completed 7 and three exact stdout refusals as D51, exits 0/1/1/1, empty stderr. No root created.|
|D54 34–57|health JSON/text gave 0, active, ages 136/150 ms and empty stderr. Ordinary, absent, deleted and short monitor gave 1 with the four exact stderr categories above. 09 gave 2 usage. All failures had empty stdout.|
|D55 36–59|progress JSON/text gave 0, bare succeeded progress, ages 162/173 ms and empty stderr. Same four refusals and 09 usage on stderr with empty stdout.|
|D56 30–33|workflow-session text gave 0 completed 7 and 1 for each of absent run, torn family and absent root with the D51 bodies, empty stderr. No repair or creation.|

A second observation with the same command and fresh fixtures exited 0
(complete log `.raven/design-grants.log`). Lines 1–6 and 11–12 show D49
and D50 returning 1 with the exact UNKNOWN_FIELD envelope for noSuchField
and the historical blank-bot mutation. Both absent 99 and truncated
receipt 7 gave 1, empty stderr and exactly
`{"data":null,"errors":[{"message":"Resolver failed","path":["sessionStatus"],"extensions":{"code":"RESOLVER"}}]}\n`.
Use that literal for STATUS. Lines 7–10 show D54 and D55 rejecting both
jsonl and child selection with 2, empty stdout and the verb-specific
usage error. All compared trees remained unchanged.

The samples do not establish the window, every mode, hostile environment,
authorized launch or public tree. Use the gates for those obligations.

## Change boundary and verification

Only this design now. After review add consumer assertions only to
`tests/graphql_document/check.py`, `tests/graphql_session_snapshot/check.py`
and `tests/session_activity/check.py`. Preserve every existing assertion
and `scripts/migration/audit_ledger.py:1029–1050` LineWitness byte and
line number. Insert nothing before document :659 or activity :161.
No product, submodule, authority, check definition, proof, mutation,
central report, ledger or digest change. If a case is unreachable,
record the actual failure and keep it open.

Keep ODIN_CHECK_RELEASE unset, inherited internal roots and shared slots,
private HOME, configured fixture IDs and offline inputs. Use the following
single sealed verification batch. No duplicate full precommit run.
Integration belongs to the coordinator.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/compare-gql-sealed.json \
  verify:graphql-document verify:graphql-session-snapshot verify:graphql-session-manager-cli \
  verify:session-activity verify:graphql-public-sessions verify:graphql-launch \
  verify:check-modes verify:migration-ledger
```

Record sealed SHA, final process status, finished report and complete
per-task logs under .raven. No partial report establishes passage.

### Focused baseline evidence

At `f85d52008fa24ac6eb88e95b4a3caf3a0096fa8c` the foreground command

```sh
unset ODIN_CHECK_RELEASE
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/design-baseline.json verify:graphql-session-snapshot verify:session-activity verify:graphql-document > .raven/design-baseline.log 2>&1
```

exited 0. The report has finished true, four passes including the shared
dependency and no failures. Complete runner output is in
`.raven/design-baseline.log`.

|Existing baseline task|Exit|Complete task log|
|---|---|---|
|Shared builds including verify:packages|0|`.raven/checks.an_aqh0k/builds.log`|
|verify:graphql-session-snapshot (819 checks)|0|`.raven/checks.an_aqh0k/verify-graphql-session-snapshot.log`|
|verify:session-activity (370 checks)|0|`.raven/checks.an_aqh0k/verify-session-activity.log`|
|verify:graphql-document (786 checks)|0|`.raven/checks.an_aqh0k/verify-graphql-document.log`|

These results establish the original assertions only. Manager, catalog
launch and public sessions above are source comparisons pending sealed
verification, as are the proposed additions.
