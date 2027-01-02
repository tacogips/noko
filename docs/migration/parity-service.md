# P6 service and plugin audit design

Audit base `9fd6b7f1fb1f1855d4aa98b3ad05332b5261a1af`. Only this report changes.
No review file or previous design was present. No failed service task was supplied.
The failure under investigation is missing evidence of equivalence. The only
runtime reproduction here is the focused gate below. Other tests are source
observations. Proposed probes are specifications, never passing results.

## Authority and partition

Use `git show a5e62e1:<path> | nl -ba` at
`a5e62e1aa6e2420f1a24de437dcba95ebf516340`. S and P below mean
`impl-plans/active/p6-server-http-graphql.md` and
`impl-plans/active/p6-plugin-host-catalog.md`. Numbers are physical lines,
including blanks. Read through the subsequent sessions, including checked
paragraphs and indented dispositions. S969–971 explicitly warns that citations
“do not assert a current-tree pass”. P1221–1223 says “The mappings do not
establish that the underlying security or parity gaps are resolved.”

* At the pin, `design-docs/specs/decisions.md:22` D25 gives new specifications
  precedence. `impl-plans/completed/p11-riela-e2e-parity.md:33,57–63,78,90`
  still requires retired route absence and replacement outcomes, and records
  mismatches even after closeout. `impl-plans/active/p6-closeout-ledger.md:26–34,38–40,77–81`
  assigns external fanout D2 and chat D3 to IMPL-07, ownership/change tracking
  and store residuals to IMPL-11, independent review to IMPL-09. “OwnerRoot is
  per authenticated owner” overrides shared layout assumptions (P1208–14).
  Preserve ownerless refusal and workflow isolation. Never auto-import shared data.
* Current [service policy](service.md#records) lines 3–15,17–116 governs
  replacement. In particular “A stale writer cannot recreate a deleted
  entry” and “Count actual worker starts and outgoing messages.” Apply
  [README](README.md#cross-checks-for-the-next-integration-gates) 209–235,270–300
  and [assignments](assignments.md) 3–9,35,39. Join assignments.tsv by source
  and key where journey=service (12 capabilities and cli-differences
  `noko gql execute`, one). Preserve typed field/error, HTTP and principal
  checks for these, plus store, handover, worker, ask, catalog, provider,
  connector and observe overlaps by the same join. No additional service keys.
  At the pin see `testdata/audit/traceability/vemna-cli.toml:91–94,248–254`
  (principal and batch), `vemna-core-services.toml:812,1052,1112,1632,1802`
  (handover, execution, preflight and providers) and
  `subsystem-units.toml:147–166,704–710` in that directory. These comments
  identify witnesses to inspect, never authorize an operation.

Reproduce the partition in memory from the checkout root. The second split
below uses closed intervals **within** each path and gate. Singleton exceptions
take only the named lines. Check exactly one subgroup per key, no remainder.
Later citations outside a predicate are evidence only.

```python
from collections import Counter
from pathlib import Path
from subprocess import check_output
import csv
S,P = ['impl-plans/active/p6-'+x+'.md' for x in
       ('server-http-graphql','plugin-host-catalog')]
with Path('docs/migration/service.tsv').open() as f:
    rows = [(r['path'],int(r['line']),r['gate']) for r in csv.DictReader(f,delimiter='\t')]
keys = {(p,n) for p,n,g in rows}
assert len(rows)==len(keys)==110
assert keys == {(p,n) for p in (S,P) for n,s in enumerate(
    check_output(['git','show','a5e62e1:'+p],text=True).splitlines(),1)
    if s.startswith('- [ ]')}
for p,counts in [(S,[0,21,18,16,0,6,1]),(P,[27,2,4,0,14,0,1])]:
    gates = 'records dispatch build replay provider entry catalog'.split()
    assert Counter(g for x,n,g in rows if x==p)==Counter(dict(zip(gates,counts)))
```

Totals S62 P48. Intersections across gates are empty by key uniqueness.
In particular S535 and P535 have different causes. All current paths below
are relative to this base. A test range includes its named procedure's
assertions. Cross-references retain the other gate's expectations.

## Records (P27)

**Private owner and revisions.** P392,400,405,411,416 (5) separate cache
revision/Unicode vectors, privileged maintenance of reserved cache IDs and
admission drift. P416 supersedes the proposed mandatory VFS. P427–473 (4)
cover durable record API, regex, unbounded CAS/reopen and work before LIMIT.
P490 (1) adds actual dispatch and rendering. Use service.md:32–48's bounded
scan and monotone durable fence. Neither Swift bytes nor arbitrary regex
compatibility is an oracle. P751 (1) is a separate cache exchange race.

The actual process path is `odin/cmd/noko/main.odin` main:278,297–298 →
`records_cli_darwin.odin` records_cli_main:1096 and private
`records_owner_darwin.odin` records_owner_main:720 in that directory.
In `odin/records/owner/ops_darwin.odin` call:14, authorize:48, admit:89,
read_stream:215, mutate:552–615 bind a channel, scope and kind, check
the head inside the write transaction, require one change, commit then
reply. `odin/records/records.odin` reserved/admit_key:86–103 and decide:121ff
separate invalid keys from conflicts. `odin/records/proofs/ServiceRecords.lean`
accepted_advances_exactly_one:156, refusal_changes_nothing:165, stale_refused:170
and exhausted_refused:177 concern pure state only.

Process references in this section are `tests/service_records/process_check.py`
(start:562, stop:570, scenarios:1842–44, run_mode:1870). expect:535 compares
normalized replies. refused:539–544 accepts several statuses. Do not infer
a specific reason from that helper.

* sc_core:775–819,837–875 distinguishes stored null, defaults, typed templates,
  no write after failed rendering, Invalid envelope, 1024-byte acceptance and
  Reserved_Key for page and gateway. Blank/oversize there are generic refusals.
  `odin/records/records_test.odin` admission_rejects_reserved_blank_and_long_keys:110–137
  supplies the pure distinction. sc_scopes:941–1016,1037 checks ungranted,
  shadowed or forged authority, query rights and reopen under another principal.
* **deleted_revision_stale_write** already has a direct process witness.
  sc_core:820–836,877–890 sets d at 0, deletes at 1, hides the tombstone,
  restarts with a different PID, reads a miss at 2, refuses expectations 0
  and 1 with Conflict(2), accepts 2 at 3. sc_races:1051–1098 pipelines slots
  in both orders, asserts the winner, loser revision, delete/write inversion
  and page and KV reopen. This is ordered framing. Independent simultaneous
  writers across the cache boundary remain open under P751.
* sc_pages:1134–1169,1172–1216 renders typed state, rejects stale zero,
  checks no revision change for malformed updates, distinguishes duplicate
  expectations, records then acknowledges a checkpoint, hides internal rows,
  reopens both at 2, refuses stale 1 and records a new version at 3.
  See `odin/records/client/workflow/workflow.odin` pinned:328, node_set:423–433,
  node_delete:454–457, page_update:570–581, node_checkpoint:779–812.
* sc_unicode:1219–1280 separates decoded spellings from normalization, checks
  Japanese substring vs anchor, astral restart, escaping and decomposed keys.
  sc_query:1302–1362 compares ordered projections including multiline anchors,
  alternation, repetition, empty granted vs Denied and malformed Invalid.
  sc_exhaustion:1389–1449 distinguishes incomplete empty hits, row cap,
  scan-byte edges, retained hits and Too_Large on write. In ops_darwin
  query_rows:386–499 scans ordered live rows, polls and passes a matcher budget.
  `odin/records/query.odin` constants:7–10, halt:62 and query:73ff distinguish
  4096 rows, 8,000,000 scanned bytes, 16,000,000 transitions and interruption.
  `odin/records/owner/owner_test.odin` interrupted_query_is_incomplete_and_the_next_call_succeeds:610–642
  and query_caps_report_incomplete_with_a_reason:643–681 supplement the process.
  Keep `query_reply_budget` open for many long escaped keys below scan limits.
  Bound serialized output independently, check exact complete/incomplete
  reason, cancel during matching and require the same channel usable again.

**File custody.** P479,489,502,513,518 (5) cover admission across dispatch,
WAL, rollback substitution and remaining pathname use. P530–563 (7) split
main/SHM creation and lock compatibility (530,535,542,548), integration,
registration leaks and lease cleanup (553,558,563). P576,580,581 (3) keep
platform, same-process close of an alias, journal refusal and fair release.
P625 (1) retains the exact sync/handoff cut after P583–585,619–624. P1208–14
does not establish that the cache LEAK was fixed. Sum 5+4+1+1+5+7+3+1=27.

`odin/records/owner/open_darwin.odin` open:164, pin_directory:256,
verify_directory:287, take_lock:300, check_sibling/check_file:339–390,
open_database:407–465 checks identities around a pathname open. These
checks alone cannot witness every sidecar interleaving. In owner_test.odin
precommit_and_postcommit_faults_report_unknown_outcome_and_reconcile:715–757,
hot_journal_recovers_to_the_old_state_before_validation:796–837 and
check_held_identity_pin_rejects_a_wrong_target_before_any_write:854–932
separate known journal recovery from wrong target refusal.

* sc_contention:1655–1687 asserts competing open/create fail, original PID
  and value persist, clean reacquisition and no database on missing open.
  Lines 1688–1712 distinguish private handshake failures. sc_core:892–898
  checks file modes and clean journal disposal.
* sc_faults:1719–1753 distinguishes lost readiness, committed lost reply and
  truncated input. Lines 1754–1806 distinguish No_Reply from Unknown_Outcome,
  permit either for explicit zero, check the original key and parent death.
  They do not prove the fate of k2. sc_stalls:1815–1838 bounds idle and
  partial frames, exit 1 with no reply, whole values after reopen.
* Open `sync_alias_reopen` at sync and handoff with competing owners, aliases,
  substituted sibling and interrupted close. Require untouched foreign bytes,
  no second owner, old or fully committed pair, released handles and eventual
  reacquisition. Keep destructive faults confined to synthetic private stores.
  For cache, `odin/statestep/host/cache_darwin.odin` run_cache:52ff and
  cache_reason:11–19, `odin/cachepolicy/policy.odin:177` and
  `cachepolicy_test.odin:114–117` distinguish maintenance authority from
  a normal write. `tests/state_steps/check.py` case_cache:276–289 observes
  put/get, wrong digest conflict and denied then allowed maintenance on c.
  `tests/cache_maintenance/cli_check.py` grammar:135–179 includes x-gateway-c.
  Open `cache_exchange_restart` for two processes with the same valid digest,
  one winner, lost reply, exact persisted value and independent durable KV
  after cache rebuild. Exercise privileged reserved maintenance separately.

**PS-R1, workflow isolation gap (P467,489,490,580).** The workflow reaches
`odin/statestep/host/records_darwin.odin` records_open:102–146, records_close:148,
node_call:156 and run_kv:162. It binds local authority (line 20), opens the
owner in process at 116 and starts a server thread at 128. This differs from
the dedicated process required by service.md:34. A thread join does not
isolate descriptors. Reproduce with `tests/state_steps/check.py` case_kv:209–229
(template count 3, later run, list, repeat delete), case_scope:232–247 and
case_page:248–262. Add `workflow_owner_pid` to that journey in follow-up.
Observe the database holder during the step, require a different owned PID,
channel-derived grants, identical typed output and joined cleanup on loss.
Route workflow calls through the dedicated owner protocol, preserving
records_refusal:95–98's uncertain write treatment. No change to the existing
process test. Its success would not discharge this finding.

## Catalog (S830 and P853) and entry (S6)

S830's mutable-root restriction changed at S841–845. Package inheritance
and mixed parent/shared-node references gained sealed lifetimes. Sleep and
monitored factory requirements remain separate dispatch questions. P853
WO-5 is documentation and grant parity after implementation. P1218–23
credits synthetic WO-1–4 and leaves WO-0/5 open. Document reachable
operation ID, input, result, source pins, scopes, unavailability and actual
invocation together after `shared_child_launch` below.

* `odin/cmd/noko/main.odin` main:718 → `service_main.odin` service_main:12,
  service_discover_root:127. `odin/servicemanifest/compile.odin` build:21,
  visit:117, reserved_name:228 and add_external:241 compile the graph.
  `decide.odin` discover:22, decide:69–76, select:86 and recheck:103
  bind grants and content. Missing scope precedes stale commitment or
  trust, then external handler and platform availability. In that package
  `servicemanifest_test.odin` make_fixture:31–40,
  selection_goes_stale_when_shared_child_changes:151–183 checks a **builtin**
  selected on the catalog revision, repinned same-size child, revoked read
  and changed platform. external_selection_is_never_eligible:186–204
  limits what this demonstrates.
* `tests/service_manifest/process_check.py` parity_suite:907–939 compares
  expected visible and executable rows, CLI bytes and GraphQL projection.
  selection_suite:942–969 tests scope variables. edit_suite:1190–1216
  rejects old pins at compile, then requires both parent digests and the
  shared child to move on repin, with shipped rows stable. source_cases:1510–13
  via run_source_cases:1648ff covers reserved and duplicate workflows.
  `odin/cataloggraphql/execute.odin` decode_register:257, decode_update:272,
  resolve:367 → `tests/graphql_catalog_roots/check.py` scenario:115–168
  verifies ACTIVE, duplicate, invalid origin, update to /2 and stale
  REGISTRY_CONFLICT. These mutations are distinct from manifest selection.
  Open `shared_child_launch` through an executable catalog consumer. Edit
  only the common child between inspect and invoke. Require exact approved
  bytes or stale before any start, denied on grant loss even with drift,
  successful repinned invocation, recorded origin and unchanged unrelated
  rows after restart. Keep external rows inspection-only without a handler.

Entry split by S key within entry:

1. S395,463,469 (3). S516 and S941–958 correct incomplete profile mounting
   and retire legacy Ask, flat bots, pairing, remote and polling routes.
   Preserve negative route and trusted principal tests plus S424 below.
   `odin/cmd/noko/main.odin` main:517–542 separates file view, catalog,
   runtime and explicit write modes. In that directory
   `generation_serve_darwin.odin` gen_identify:287, gen_execute:315,
   gen_read:331, generation_serve_run:529 serve read-only status.
   `tests/service_generation/check.py` reader_and_credentials:475–524
   compares CLI state, no queue on refused credentials and unchanged tree,
   control_lines:534–568 and restart:679–711 distinguish stale controls
   and fresh bearer. `tests/service_manifest/process_check.py` channel_suite:973ff
   checks channel framing and duplicated authorization/Host (1003–10).
   Open `profile_scope_restart` for forged identity, cross-origin write,
   valid wrong scope, expired generation, stale revision and excessive work
   separately. Compare CLI and loopback typed errors, zero dispatch and
   unchanged state, then valid launch under the authorized profile. Fail
   config update and reopen with last valid readiness, no credential output.
2. S412 (1) requires actual cancellation delivery outside the transaction
   and trusted acknowledgement. S588–594,618–619,931–933 correct the pending
   settlement and clock evidence. `odin/cmd/noko/control_server_darwin.odin`
   control_probe_resolve:174 and control_dispatch:296 →
   `tests/graphql_control/check.py` run_suite:366–382 checks stale retry,
   terminal cancellation, matching revision and unchanged launch count.
   A confirmed terminal alone cannot prove signal delivery. Use the
   contested delivery probe below.
3. S631 (1) follows S627–630's host-only expired-owner reconciliation.
   S891 (1) follows S886–890's native catalog serving, confirmed stop,
   retained uncertain custody and direct-driver binding. Keep owner-loss
   orchestration and first Start as distinct tests. A public caller cannot
   supply placement or mint the lease. No general HTTP authority follows
   from either. Cross-check S872–903 below.

## Dispatch (S21 P2)

The common invariant is durable admission before effect and matching live
attempt, generation, owner, route and output contract again at settlement.
Count starts, deliveries and accepted receipts separately.

* S428,473,474,500,541 (5). S498–501,519–523,538–541,598 correct the
  validated graph binding, selected label, resume witness, owner snapshot
  and rerun prefix. Keep monitored and ordinary staging, same-destination
  labels, expression errors and unsupported placement. `odin/cmd/noko/launch_serve_darwin.odin`
  launch_serve_main:263, launch_server_execute_proc:209–218 and
  launch_resolve:187–206 dispatch and settle. `tests/graphql_launch/check.py`
  main:318–324,394–419,425–438 checks one pure run, missing grant,
  executable vs definition drift and competing CLI/HTTP launch. An absent
  run directory is weaker than a zero-start counter. Open
  `selected_route_reopen` for mismatched output, altered labels and missing
  witness, then one committed message and cursor under the selected label
  across reopen. Include malformed fanout through both adapters with the
  same failing step/reason and no calls (README GAP-FANOUT-01/02).
* S384,448,486 (3) require a durable suspended candidate before report and
  actual acknowledgement, corrected by S482–485,858–870. S588,589,594,649,660
  (5) add committed cancellation, terminal-write conflict, delivery vs
  expiry and proof of lock contention. See S603–619,657–664 and S933.
  `odin/runhost/task_handover_darwin.odin` task_bind:276, task_request:381,
  task_verify_sealed:429, task_seal:451 and task_lookup:556 feed
  `odin/cmd/noko/task_server_darwin.odin` task_take:413, task_heartbeat:449,
  task_report:516, mounted at 557–559. `odin/runhost/task_claim_darwin.odin`
  task_claim_once:93, task_beat:226, task_replay:256 and task_settle:282
  cover the successor. `tests/task_handover_packets/check.py` claim_cases:1006–39
  separates unauthorized traits from changed digest conflict and asserts
  one fenced successor. settlement_cases:1138–71 checks expired vs restored
  lease and identical report replay. crash_cases:1187–1216 distinguishes
  precommit from lost reply. `odin/answergraphql/answergraphql.odin`
  decode:80, resolve:127 → `tests/graphql_answer_task/check.py`
  delivery_cases:297–321 and refusal_cases:324–332 assert one answer,
  one dispatch of parked key, ordered sink, unchanged sealed packet,
  retry conflict and spoof rejection.
  Open `cancel_expiry_contested` (also S412,631,702). With a shared
  fixture clock observe a waiter at the actual attempt gate in both
  orders, release storage before signaling, commit cancellation between
  completion and terminal write, cut either side of handoff, reopen with
  question intact. Count signals and settlement acknowledgements. No
  acknowledgement for an absent runtime or pending delivery. Reconcile
  without duplicate effects. Reject external origin elevation
  (GAP-STATE-05, GAP-P6C16B-01) and verify unchanged rows.
* S424 (1) belongs to the former Ask provider, S420–424. D25 removes
  those roots. Preserve [assignments.md:39](assignments.md) via
  `proposal_claim_once` on the replacement confirmation interface. Bind
  owner, payload digest, target revision and expiry. Race CLI and service,
  require one effect, refuse changed arguments, expiry and replay after
  restart. The boolean answer above is insufficient evidence.
* S812,814,825,838 (4) distinguish unfenced raw writes, typed route
  provenance, monitoring and actual disposition. S877–882,888–890,894ff
  repair historical fixtures without granting a retry after uncertain
  shutdown. P325 (1) is an unclassified close failure. The synthetic
  timeout is a different observation. Open `close_disposition` with
  captured close status, late worker output, retained admission on timeout,
  recovery evidence before replacement, eventual join and zero late writes.
* S872,873,903 (3) require trusted queue, launch credentials and shutdown.
  **S903** is the earlier missing ingress. **S905–915** adds bounded
  trusted reservation before generation-one admission, draining and join,
  retaining custody on publisher uncertainty. **S969–971** corrects older
  citations only. At the pin under
  `crates/services/noko-server/tests/integration/phase6_domains_http/inline_builtin/`,
  `work_lifecycle_test.rs` graphql_request_during_step:103,443,604–647,
  663–685,726–745 checks join while active, suspension, stale claim denial,
  reopen, report, takeover and continuation with one original start.
  human_repeat_uses_catalog_serving:99 and 467–585 add a separate decision
  path. Do not infer automatic repeat permission.
* P1162 (1) retains mixed-route recovery even after fresh local success.
  P1166–74 adds settled replacement and same-generation lineage.
  P1218,1221–23 reconcile gates only. In the same pinned directory
  `array_gather_test.rs` graphql_catalog_gather_reopens_settled_child:100,
  graphql_catalog_gather_denies_uncertain_child_stop:105 → run_catalog_gather:128,
  410–448,540–608,613–657 distinguishes tail resume, zero source on
  missing grant, one work call on uncertainty, three calls for two
  receipts after replacement, two normally, durable ordered result.
  Current `odin/flowplan/dynamic.odin` check_dynamic:82–101 checks a
  worker at the edge destination. `odin/runhost/window_driver.odin`
  window_drive_dispatch_one:387–411 checks authority before commit,
  window_drive_settle:317–350 joins and verifies the captured job.
  `tests/dynamic_fanout/check.py` case_values:123–128, case_order:174–180,
  case_gather:183–193, case_agent_grant:269–272, case_crash:290–296,
  case_crash_command:310–317 and case_cancel:321–338 cover local order,
  receipts, denial, recovery, ambiguous single start and reap separately.

### Required integrated probes still open

**first_start_takeover_join**. Enter through the trusted host with a full
queue control, wrong placement and missing credential controls (zero claim
and starts), then reserve and admit one actual worker. Block after start,
request shutdown and observe admission closed while join is pending.
Park, persist the packet, interrupt before/after publication and reopen.
Report and take over at the next step. Deliver old completion after expiry,
require zero old messages or cursor movement, one successor effect and
receipt, unchanged original start count, drained queue and every worker
joined. Repeat with uncertain stop retaining custody. The work mutation
grant in `odin/workcontrol/workcontrol.odin:18–27,79` and
`tests/graphql_work_control/check.py` race:591–633 proves at most a board
winner in source. No Start queue is exposed by that action set. Trace
trusted composition separately before declaring a global missing operation.

**mixed_grant_gather_restart**. Use one local and one externally authorized
index with distinct grants. Remove each in turn before launch and observe
no source effect. With both, invert completions, restart after one acceptance,
retain the accepted sibling, replace only the provably stopped attempt.
Log starts by index and generation (one each plus one for replacement),
two accepted receipts, two unique index deliveries, one ordered gather,
no late publication from the superseded attempt, durable lineage on second
reopen and joined shutdown. Unknown stop must retain custody without a
replacement. The single worker plan and denial above cannot establish this
mixed contract. Keep external route availability and grant composition
open under D2 pending an end-to-end witness.

## Replay (S16)

* S506,527,528 (3) separate loop extraction, immediate source CAS and
  transitive mutation/prune. S538–541 and 598 add the read set and caller
  (dispatch S541). S567,580,635,639,654 (5) require source-wide accepted
  findings, including review ancestors outside a preserved prefix, exact
  definition, variables and unfinished-source checks. S655 (1) is the wire
  question. S678–682 explicitly retained the four-field GraphQL input.
* S644,671,676,686 (4) require publisher-owned receipts through ordinary,
  wrapped and recovery stores. S698–706 correct the default publisher
  assumption. S714,721,727 (3) are the implicit context and subsequent
  identity and overlay corrections. S717–731,740–752 replace thread-local
  state with explicit transaction authority. Keep disjoint saves, forged
  keys and cancellation during publication (S702).
* At the pin `crates/core/noko-runner/tests/integration/rerun_review_findings.rs`
  accepted_review_replays_filtered_findings_and_rejects_tampering:14,
  306–333,390–434 checks receipt loss and dispatch counts.
  preserved_replay_fences_review_ancestor_and_survives_reopen:509,645–650,
  694–703 checks committed executions and reopened ancestor and children.

Current `odin/runhost/rerun_cli_darwin.odin` rerun_main:347 and
`odin/cmd/noko/rerun_server_darwin.odin` rerun_server_execute_proc:302,
rerun_dispatch:334, rerun_run_native:246 lead to
`odin/runhost/rerun_derive_darwin.odin` rerun_derive_with:202,
derive_run:244–362 (select, reread parent, seal and publish).
In that package `rerun_selection_darwin.odin` select_ancestors:244–278
checks depth, cycles, terminal chain, definition and pinned derived
manifest. select_run:385 and selection_deliveries:79 handle selection and
slot provenance. `rerun_selection_darwin_test.odin`
selection_refuses_unknown_missing_blob_and_dead_owner_without_effects:224–250
distinguishes invalid, unknown step, lost owner and missing result.
`review.odin` review_settle_job:492 and review_execute:1146 have a separate
review path. `review_host_test.odin` review_host_wrong_source_is_refused_before_work:346–366
and review_host_wrong_receipt_fails_closed_without_overwrite:367–389
do not demonstrate importing those decisions.

`tests/graphql_rerun/check.py` case_derive_and_reopen:425–489 compares
CLI/GraphQL calls for end, each, derived end and start (0,2,0,2), exact
lineage bytes, two ordered imports and unchanged source. case_refusals:500–557
checks stale revision, foreign parent and changed grant with unchanged
launches and no names. both_refuse:631–650 and case_blocked:652–683
distinguish a private latest_failed tuple from a redacted denial and a
published failed child from admission refusal. case_damage:684–696 damages
the immediate binding before admission.

**PS-H1, verified history gap (S567,580,635,655,671).**
[Compatibility design](noko-execute-and-rerun-compatibility.md) 165–172,
276–279 explicitly distinguishes verified prefix import from a seeded
child. `odin/cmd/noko/rerun_session_darwin.odin` session_rerun_facts:154–165
feeds `odin/typedrun/typedrun.odin` decide_rerun:110–115. True returns
Unsupported. `tests/graphql_operations/check.py` main:142–174 expects
UNSUPPORTED and unchanged storage, RESOLVER for stale revision modulo
owner.lock, then success for false. That expectation correctly guards
today's capability. The gap is the positive verified reuse path, not the
refusal. Preserve unsupported inputs until the shared derive can import
an authenticated prefix and reviewed variables atomically. The old flag
spelling is optional under D25.

**forged_ancestor_zero_dispatch**. Create an accepted review outside the
selected prefix and derive twice. At a barrier after validation change
or prune the grandparent, separately omit publisher receipt, forge a
variable overlay, change attempt, expire lease before publication and
substitute an unfinished source. Require the appropriate internal evidence,
ownership or revision failure, redacted public response, unchanged source,
zero starts, outgoing messages and child publications across reopen.
Then with intact receipts require exact filtered variables, provenance,
ordered imports and only invalidated steps started, readable from CLI and
GraphQL after restart. Run a genuinely fresh control through the same
handler with no inherited findings. Keep this open even if the seeded
end case succeeds.

## Provider (P14)

Use [connectors.md](connectors.md) 35–68 and the owner's first-connector
order in the handover. Deferred priority changes scheduling only. For all
probes use configured names, synthetic credentials, a recorded loopback
transport, request counts and redaction of output, durable diagnostics
and traces. No live issuance, hosted scrape, posting or transcription.
The live targets, consent and budget remain owner choices (P719,722,724).

**Operation gaps at the shipped connector boundary.** Reproduce statically
by enumerating registrations in `odin/connectors/registry/family_*.odin`,
following `registry.odin` table_find/find:146–159 and table_all/all:161–179
and comparing `odin/cmd/noko/main.odin` main:697–718. The assertions in
`registry_test.odin` shipped_table_is_valid:7–26 prove only known Gmail,
Matrix, ordering and absent lookup. The following missing registrations
are scoped to this interface. No assertion here rules out third-party
plugins. For each, add the indicated operation and consumer only in a
separate repair, exercising a successful fixture before negative cases.

| ID and predicate | Expected consumer result, present limitation and follow-up |
| --- | --- |
| PS-C1 P196 (1) | Runtime chat reply. `family_matrix.odin` register_matrix:9–23 has sync/send, no transaction coupling a trusted event to its session. P1182–90 replaces a permanent preclaim with atomic session creation. P1195–1206 retain uncertainty and harden pruning. `chat_receipt_restart` must roll back a failed creation, permit retry, race duplicates to one delivery, preserve uncertain custody, isolate origin and workflow and prune only eligible terminal rows. At the pin `crates/services/noko-server/tests/integration/builtin_host/chat_reply.rs` uncertain_delivery_cannot_be_replayed:29 and scenario:364–416,483–493,526ff count messages and duplicate refusal. |
| PS-X1 P331,342 (2) | No X family for list follow/unfollow/pin/unpin, hide reply and DM blocking. `x_mutation_contract` compares verb, path, grant and projection per mutation, nonnumeric list IDs, unsupported OpenAPI/GraphQL shapes and zero requests on invalid IDs. |
| PS-X2 P336,354 (2) | No X input boundary to reject equivalent object keys before lossy map conversion. `x_duplicate_preflight` reverses raw, escaped and canonically equivalent duplicates in nested input, bounds comparison work, requires duplicate vs work-limit errors and zero sends. Retire Swift winner order. Keep byte-distinct record keys separate. |
| PS-X3 P360 (1) | No stream rule operation. P379–381 added it historically. `x_rule_once` checks app credential choice, flags, nested projection, dot-segment rejection and one submission despite a lost reply. |
| PS-X4 P370 (1) | No chunked writer. P725 covers real synthetic multipart transport. `x_upload_resume` requires trusted read roots, duplicate preflight before any request, byte-exact ordered append, bounded processing polls and no repeated final post after a partial failure. Pinned `bins/noko-x-writer/tests/attachments.rs` real_multipart_chunks_preserve_all_bytes_indices_and_order:505,565–621 and processing_status_respects_dm_delay_and_post_ceiling:626,703–710. |
| PS-X5 P387 (1) | No article writer. Keep grammar and attachment checks from P331,342,360,370 plus independent review. `x_article_retry` checks draft and rich projection, escaped publish ID, no blind retry and zero sends on invalid input. Pinned `bins/noko-x-writer/tests/articles.rs` article_draft_plain_and_rich_use_exact_requests_and_projection:18,50–60, publish_escapes_id_projects_post_id_and_never_retries:65,83–91, invalid_article_input_rejected_before_network:96–108. |
| PS-I1 P724 (1) | `family_web.odin` register_web:5–18 supplies public fetch/feed. P720,723 distinguish discovery and synthetic traversal. Missing hosted index collection through this family. `index_public_collect` verifies traversal, redirect and byte limits, no credential forwarding, durable results and refusal of an invalid destination before send. Account metadata alone fails. |
| PS-A1/A2/A3 P722 (1) | Missing pricing, generation and transcription operations in this registry. `odin/cmd/noko/model_cli_darwin.odin` model_parse:41–45 lists or shows configuration. P721's loopback coverage predates Odin. Test `pricing_lookup` for configured identity and units, `generation_once` for a bounded response and one authorized POST, `transcription_once` for exact synthetic audio and result. Each needs invalid input, transport failure and no unintended retry. Test decision POST separately before inferring its policy from generation. |

**Existing consumers and remaining probes** (P719,728,741,742, four).

* P719. `odin/connectors/google/google.odin` refresh_grant:616, lease:744,
  refresh:783. `tests/google_auth/check.py` one_refresh:695–705 asserts
  six expired leases, one request and one token digest. refresh_refused:946–962
  requires AUTH_REQUIRED, zero requests and replacement bytes retained.
  `expiry_choice_reopen` cuts at expiry and at durable replacement, then
  starts a fresh client and verifies the persisted winning credential by
  digest. P718's other credential exchanges need their own scopes.
* P728. `odin/cmd/noko/gmail_darwin.odin` gmail_main:99,158–191 actually
  selects read or write. `tests/gmail_write/check.py` send_plain:400–411
  asserts POST and exact body, refusals_are_certain:533–550 distinguishes
  HTTP, rate and scope, echoed_receipt:954–981 counts one mutation and
  suppresses literal and escaped token echoes. `gmail_error_process`
  must inject a non-2xx canary through the production caller, require
  sanitized diagnostics and no resend after process restart. PS-IG1,
  also P728, has no Instagram registry family. Keep later
  `instagram_subscription_publish` separate under connectors.md, testing
  subscription authority, webhook rejection and upload/publish counts.
* P741. `odin/cmd/noko/notion_darwin.odin` notion_main:308 and
  notion_execute:321,388–404 use registry host and cli_run.
  `tests/notion_write/cases.py` publish:53–57,452–470 checks fake page,
  path and tree. `notion_process_wire` must observe actual shipped-process
  outbound path, body and write grant, denied read-only token and no
  duplicate append after a dropped reply.
* P742. P1032–35 explicitly used a fixture executable.
  `tests/gmail_read/check.py` not_signed_in:393–415 observes zero requests,
  reads:418–460 checks driver projections and request count. noko_cli:793–825
  checks real help, denied profile and uncollected digest. Keep
  `gmail_reader_process` open for the built reader's synthetic successful
  API call, failed status, oversize response and clean exit on each supported
  platform. Driver evidence alone cannot establish that matrix.

## Build and evidence (S18 P4)

Apply service.md:110ff. Cargo lock repair, Rust formatting, Clippy, Swift
and direct porting of the VFS experiments have no current deliverable.
Keep the behavior, proof linkage, adverse controls and review obligations.

* S158,162 and P138–140 (5) are aggregate S1–6 and P6-1–4, supported
  platforms, telemetry/hooks, proof mapping and integration. P138's pending
  allocation is superseded by the closeout ledger:31–34,79–81. Its owner
  assignment cannot close a feature. Open `hook_trace_restart` for launch,
  failed dispatch, resumed settlement and exactly one redacted terminal
  observation. Keep platform and theorem coverage explicit.
* S385,438,443,601 (4) cover import, producer lint and the manager repair
  after the previous aggregate. S956–961 replaces the earlier checkpoint.
  S491,535 (2) add missing route module, handover conflicts, changing
  fixtures and rerun history failures. Retain dispatch and replay probes
  even after S877–882. S733 (1) was disk exhaustion before S735–737's
  selected rerun. S831 (1) was command-result lint beside S830. Retain
  catalog drift, no inference from compilation. P1221–23 reconciles
  workspace-only failures, not cross-platform evidence.
* S454,625,665,702,709,715,738,743 (8) and P258 (1) require independent
  integrity and integration review. S625 retains local reconciliation,
  S702 needs host cancellation during publication rather than just store
  settlement, S715 and 738 require isolated evidence. P258 retains X,
  trusted launch, memory, cache/WAL, search, write intent, workflow review
  and both publication cuts. Link to the corresponding sections above.

For a disjoint remainder check, restrict the TSV first by exact path and
gate, then count matches to the following predicates on integer line n.
Colon denotes an inclusive interval here. Each space separates subgroups,
comma means union. Assert the sum of membership indicators is one per
key and the columns total the counts in the opening snippet. This also
prevents a correction heading or an overlapping triage row becoming a key.

```text
P records   392:416 427:473 490 751 479,489,502:518 530:563 576:581 625   (5 4 1 1 5 7 3 1)
S dispatch  428,473:474,500,541 384,448,486 588:594,649,660 424 812:838 872:903 (5 3 5 1 4 3)
P dispatch  325 1162 (1 1)
S build     158:162 385,438:443,601 491,535 733 831 454,625,665,702:715,738:743 (2 4 2 1 1 8)
P build     138:140 258 (3 1)
S replay    506:528 567:639,654 655 644,671:686 714:727 (3 5 1 4 3)
P provider  196 331,342 336,354 360 370 387 724 722 719 728 741 742 (1 2 2 1 1 1 1 1 1 1 1 1)
S entry     395,463:469 412 631 891 (3 1 1 1)
S catalog   830 (1)
P catalog   853 (1)
```

### Focused evidence on the clean base

The one authorized foreground run used the checkout root from
`python3 -B scripts/odin_paths.py`, private run scratch, runner-created
private HOME and unset ODIN_CHECK_RELEASE. No provider or GUI run.
Reproduce only for changed inputs or the required candidate gate.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/parity-service-check.json verify:service-records
```

Report `.raven/completion/parity-service-check.json` records clean commit
`9fd6b7f1fb1f1855d4aa98b3ad05332b5261a1af`, finished true, runner and shell
exit 0. Recover the exact top-level dependency revisions with
`git ls-tree 9fd6b7f1fb1f1855d4aa98b3ad05332b5261a1af vendor/`.
Hako was `f25e9017e31ef8892084f839de420dc1a1463111`, Raven
`db4f666cceb11ca151bf5494740b80effaa226cd`. No dependency fault identified.

* Shared builds including verify:packages exited 0 in 26 seconds.
  Complete log `/Volumes/NVME 4TB/builds/raven/r1-parity-service-46845923fca40a5c/checks.mjbf0puo/builds.log`.
* verify:service-records exited 0 in 76 seconds.
  Complete log `/Volumes/NVME 4TB/builds/raven/r1-parity-service-46845923fca40a5c/checks.mjbf0puo/verify-service-records.log`.
  `mise.toml:4886–4997` runs dependency controls, native tests, Lean,
  model replay and the checked CLI. Log 374,390–395 records the axiom audit
  (67 theorems), 23 clean traces and rejection of all five replay mutants.
  Lines 461–476 record the limitations and 2,066 passing process checks,
  zero failures, 19 scenarios, 186 sessions, 111/111 children reaped,
  one mode and final integrity checks.

Observed in that process log, beyond generic refusal assertions, were
Bad_Key for blank, empty and 1025-byte keys, Bad_Scope for empty scope,
Unavailable for another principal, Bad_Page for the invalid limits and
offsets of sc_list:1118–1130, Bad_Value for invalid templates and array
state, Too_Large for the long page field and No_Reply for lost owner at
explicit zero. Preserve these distinctions in `record_reason_matrix`
with readback after each rejected mutation. Exact step count, overflow,
transition and interrupt exhaustion at the CLI, renderer/frame edges,
valid CONFIG plus extra descriptor, short I/O, separate-process races,
sync cuts and unbound workflow calls remain outside this process witness.
Package assertions only cover their own layer.

No check failure was reproduced. No fixtures were added because this gate
does not invoke a separate migration parity directory. The smallest change
here is the audit report. All follow-up probes and repairs require their own
consumer evidence. No full suite, repeated phase 4 controls, platform matrix
or independent review is claimed. The report postdates the checked base.
Keep independent design and implementation review by Antigravity Gemini
4 Neon and the final gate on the exact candidate revision open. No migration
acceptance follows from this audit.

### Implementation audit evidence

Reproduced the 110-key inventory from the two pinned journals and checked
each remainder predicate against the TSV. Every key matched exactly one
subgroup with the counts above. The approved design revision was
`f9695bee06a9fcf74b03aef24db22717ce672f8c`.

On that clean revision, the foreground runner exited 0 with
`ODIN_CHECK_RELEASE` unset and a private HOME for the records check.
The finished runner report is `.raven/completion/checks.json`. Complete logs:

* Shared builds and `verify:packages` exited 0 in 7 seconds.
  `/Volumes/NVME 4TB/builds/raven/r1-parity-service-46845923fca40a5c/checks.j3vw8z_a/builds.log`
* `verify:service-records` exited 0 in 83 seconds.
  `/Volumes/NVME 4TB/builds/raven/r1-parity-service-46845923fca40a5c/checks.j3vw8z_a/verify-service-records.log`

The records log confirms the 67-theorem axiom audit at line 374, 23
accepted production replays and five rejected replay mutants at lines
390–395, and 2,066 passing process assertions in a single checked mode
with all 111 owner children reaped at line 473. Lines 474–476 confirm
binary and fixture integrity and gate completion.

The existing `deleted_revision_stale_write` witness covers the dedicated
records CLI path. PS-R1 remains open at the workflow records caller.
PS-H1 remains open for verified selective reuse. PS-C1, PS-X1 through
PS-X5, PS-I1, PS-A1 through PS-A3, and PS-IG1 remain open at the shipped
connector boundary. `first_start_takeover_join`,
`mixed_grant_gather_restart`, and `forged_ancestor_zero_dispatch` remain
open as integrated probes. Each keeps the consumer and acceptance
observations in its section above. The final gate and independent
implementation review apply to the revision that includes this evidence.
