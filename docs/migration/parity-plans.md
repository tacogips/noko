# Plan containers and documentary evidence

Design and independent audit on db49c1a4f108165d43e1195853cc0f9528de9a8a.
Only this report changes. No acceptance, new commands, changes to expectations or ledger updates.
Historical paths below use `git show a5e62e1:<path> | nl -ba` at
a5e62e1aa6e2420f1a24de437dcba95ebf516340. D denotes its
`impl-plans/records/p7-decisions.md`, T its `testdata/audit/traceability/`,
P its `crates/plugins/`. Current policy paths are relative to docs/migration.

## Decision and failure criterion

D:806–807 says “A row that names behaviour (a command, API, policy, store or runtime rule) is a feature”.
D:812–818 says “Each vemna-plan:* row names a whole Vemna implementation-plan file”.
D:773,818 requires content comparison for references. D:842 limits the comparison to
“375 of 1,076 H1-H3 headings” inventoried and identifies three Swift exceptions.
D:831–835 describes subsystem-level historical evidence only. The later reconciliation
D:1658–1661 and repairs :1669 supersede earlier defect status. D:1654–55 also distinguishes
the interrupted run from its rerun. None is an Odin test result.

Apply pinned design-docs/specs/decisions.md:9,12,16,22,36–37 (D15/D19 native representation,
D25 specific new design prevails, D38 one MainBot per instance, D39 stored workflow revision).
README.md:3–8,205–235,272–291, assignments.md:3–9,25–45,60–69 and replacements.md:3–34,43–60
now require the operator result through a chosen consumer, including authority, refusal reason,
cancellation and recovery. The final owner section of handover-2026-12-26.md
orders the first connectors ahead of ads, analytics, Instagram and TikTok. Later delivery leaves
those obligations open. Retain the runtime and connector requirements in runtime.md:18–53
and connectors.md:39–65. No dependency change identified.

Invariant for each effect extracted from a row or cited dependency: retain its exact source,
consumer, granted transition, discriminating refusal(s), durable observation and replay condition,
or the precise decision withdrawing that effect. A plan can link to many such effects. Multiple
plans can link to one. Keep process evidence in parallel. A missing link stays unknown.
Only declare a whole scope absent after checking alternate routes and the entire delivered scope.
A case proves only its assertions. This corrects an audit inference. No failing native assertion
is presumed. For example T/vemna-plans.toml's p7-cli4-validate-catalog citation resolves to
tests/integration/cli_workflow.rs workflow_inspect_reads_local_definition:30,46–48, which
checks a successful inspect and ID. It cannot establish validation or stale-revision denial.

## Reproduce ownership and joins

Read headered TSV with literal tab delimiters in file order, no sorting or case folding.
Use C = capabilities.tsv keyed by legacy_id. Assert unique keys before indexing.
Use R = replacements.tsv and A = assignments.tsv restricted to source=capabilities, keyed by key.

* L = C where ledger == traceability/vemna-plans.toml and rust_disposition != excluded.
  Exactly 347 (332 replaced, 15 ported, independently 283 active and 64 completed).
  The 387-row fragment leaves 40 excluded, including 17 references below. Other 23 stay outside L.
* E1…117 = R where gate == evidence, numbered after filtering. Require an exact one-to-one C
  join, excluded, superseded_d25 except E88 kaiba. In order by ledger suffix after vemna-,
  cli 36, core-services 14, delta-app-infra 41, gateways 1, inventory-reconcile 8, plans 17.
  E98–100 are in reconcile. L and E IDs intersect in zero. Assert 464 unique C IDs and
  117 distinct R keys, 581 (source,key) pairs by symmetric difference against the predicates.
  All E ranges below include both endpoints. Count an E case once across both ledgers.
* Split routes on comma and require **all** routes (105 mixed L, 4 mixed E). For routes=triage
  require exactly one A match and none otherwise. L has plan/handover/release 4 each, observe 3,
  provider 2, store/catalog/connector 1 each. E has release 41, plan 10, provider 5,
  connector 3, shell/handover/service 1 each. These 82 reviews overlay the effects below.
  The other 382 use their routes plus the semantic links.
* For each C open `testdata/audit/` + ledger at the pin, parse TOML row with exact id,
  assert disposition and lengths of rust_targets/test_evidence against C, retain comments
  from its [[row]] block on either side of id. For L split id at the first two colons,
  strip final .md and take the token before the first hyphen. Prefix histogram (literal
  trailing hyphen required): p0 9, p1 10, p2 9, p3 70, p4 24, p5 11, p6 18, p7 51,
  p7b 8, p8 2, p9 4, p10 1, px 11, w0 15, run00 7, run04 8, run05 9, run06a 9,
  run09 27, run10 9, run11 13, run12 11, run13 11. Reject unknown prefixes.
* Refine each prefix by exact plan_ref and ordered rust_targets tuple, then cited test and effect.
  Across prefixes 73 distinct refs, 135 distinct (ref,targets) pairs, 361 test citations.
  All refs and target files or directory descendants exist in `git ls-tree -r --name-only a5e62e1`.
  For an exact locator for **any** citation take its last space-delimited token, then final ::
  component N. Run `git grep -n -F "fn $N(" a5e62e1 -- '*.rs'` and read through the matching
  closing brace with numbered git show, following helpers to assertions. 217 distinct N found.
  Only typed_and_raw_commands_reach_local_mock is ambiguous. Select bins/noko-google-calendar-reader/tests/capabilities.rs:40–56
  by the cited reader crate, never the writer. Follow call:1–38 and reader_denies_raw_post_to_free_busy:72ff.
  This checks typed free-busy, raw GET and GraphQL versus prohibited raw POST. Finding a
  function establishes a source locator only. No nextest execution inferred.
* F = all vemna-feature: rows with nonempty rust_targets in the six fragments above (510).
  For each L take every exact F.id where a target on each side is equal or one is a directory
  ancestor of the other after stripping trailing slash (compare path components). 310 L have
  candidates, 37 have none. Intersect candidates with the scope below, inspect cited modules,
  and add semantic siblings even without a path match. A broad src/ hit, shared test or matching
  basename is insufficient. Retain unresolved links as such. Recompute each partition with
  multiplicity one and require empty missing and excess sets, including after splitting exceptions.

## Family map

The second disjoint partition uses plan_ref basename, retaining its actual active/completed
directory and target from the join. Codes like 3a-04 mean prefix p3a-04- in that basename.
A feature stem below denotes matching vemna-feature:<stem>.md: keys narrowed by the named
operation. Keep each cited test attached to its original key only. These are candidate
destinations and source evidence, with only the witnessed subset below exercised.

| Ref family and count | Source prefixes, delivered scope and consumer |
|---|---|
| p0- 13 | p0-foundation-, p0-release-tooling, w0-, run00-. 08 scaffolds 2 and 16 release units 3 go to infra build/release. 09 SQLite 2 and workspace 1 → runtime-libs storage. 10 process → agent-gateway child ownership. 12 routine → cli-3 K5. cron-cliargs → cli-2/3 parsing and schedule. fs-flock and http-retry → storage locking and transport bounds, one each. |
| p1- 10 | p1-acp- 4 → agent-gateway lifecycle, gatewaykit 3 → gateways-a schema, googleauth 2 → gateways-a/b token storage, oauth 1 → callback and environment isolation. |
| p2- 11 | p2-aiagents- plus w0-aiagents-. Core/drivers 3, agent-cli-embed 3, 05 in-process 1, 06 CLI 1, 07 HTTP 2, 09 session 1 → agent-gateway, services adapters, cli-3 P1 and delta-agy. Separate capability, transport, scoped child environment, tool approval and usage. |
| p3a- 88 | p3-, run09 except parity-closeout, run10, run11 and run12-ocr. 04 Gmail 34 and 05 analytics 17 and 06 documents 7 → gateways-b. 07 calendar 8 and 08 marketing 8 → gateways-c. 09 service 4 → gateways-a. 10 OCR 4 → gateways-c. 11 YouTube 1, 12 Notion 1, 13 Wrike 4 → gateways-a. Include CLI add-ons cli-2 C15, cli-3 A3/D3 where applicable. |
| p3b- 53 | p3-, remaining run12, run13 and w0-s3-. 03 X 3 → gateways-a, cli-3 A1/2. 04 Instagram 5, 05 Meta 9, 06 TikTok 4, 07 Resend 7, 08 Thread 4, 09 web 5 → gateways-c and applicable collection keys. 10 WebHooky 2 → gateways-b C1 WebHooky client library, C2 webhooky CLI and cli-1 C21. 11/11b/11d S3 2/1/1 → gateways-c core/backend/server separately. 12 AnyDoc 2 → gateways-b conversion. 13/13a/b/c/d/e Apple 1/1/2/2/1/1 → gateways-b permission, CLI, calendar, phone, Notes/Mail and notification keys. |
| p4- 48 | p4-core-, p4-memory-, run04/05/06a, p6-server-distributed and w0 distributed/sessionstore. Distributed 7 → core-a and services worker fencing. Loop 2, stall 4, runner-core 11, nested-fanout 7 → core-a execution, core-b 15, cli-3 S2/S6. Session-store 6 → core-b 2–6, cli-3 S5–7. Memory-history 2 → runtime-libs. Specialist-surface-observe 5 → core-b 18–25, cli-3 D1–4. Workflow-model-validate 4 → core-b 7–11. |
| p4a- 6 | 03 memory 4 includes p0-foundation-json and w0-memory-refusal alongside p4-memory store/cache → runtime-libs revision and isolation. 04 session 2 → p4-core contracts, core-a/b and services. |
| p5- 16 | p4-core-schedule-retention 1, p7-cli4-dirtxn- 2 → cli-4 A/B and runtime-libs crash-safe maintenance. p5-, p6-addon-package, px-registry-packages → pkg-registry 9 (cli-4 B/C, core-b registry), work-runtime 4 (cli-3 E, runtime-libs work). |
| p6- 37 | p6-, p7-cli1/2/3/4-, p8-app-webapi. ACP adapter 1 and media 1 → services and cli-3 D5. Plugin host 21 → services add-ons, cli-3 P1, cli-4 E, include git/server targets. Sandbox 2 → cli-3 B2–4 and A4. HTTP/GraphQL 12 → services, app-web and delta-53f3a229. Separate schema, passkey, telemetry, viewer and mutation authority. |
| p7- 38 | p7b- and w0-bots-closure → orchestration 8 and memory 1, delta-53f3a229 topic/board, see parity-topics.md. CLI root 29 → cli-1 through cli-4 by matching command, including p8-app-control and p6-events-contracts (services event validation). |
| p9- 5, p10- 14, p11- 8 | p9-conformance-, run09-parity-closeout, run04-formal-models → differential/oracle. p10-, px- except registry, p9-containers-docs, p7-cli1-review, w0-handover-finalize → cutover, docs and audit. p0-foundation-golden, run00 except release-check and w0-provenance-references → captured evidence and replay. Link infra and E82/83/91/96/97. |

### Exceptions and evidence behind the joins

Of the 37 empty path joins, 25 are all p9/p11 and the 12 p10 audit targets.
The other two p10 release-unit targets (px-docs, p9-containers-docs) have path hits
but still require documentation checks. The remaining 12 empty joins split as follows.
Rust tests throughout are inspected source, never executions. Numeric ranges starting
at a function declaration identify that test and the subsequent assertions.

* w0-env-archtest/sites → crates/tooling/noko-archtest/tests/boundaries.rs
  unused_forbidden_environment_imports_are_rejected:546,564,578. Keep environment boundaries.
  run09-binaries-conformance/release → bins/noko-gmail-reader/tests/support/cli_end_to_end.rs
  denied_tier_is_checked_before_credentials:46,55–56 (exit 5). run11-cmd-packaging → calendar
  reader above :28,32–36,77–82 (no connection on forbidden POST). Packaging also needs release evidence.
* p0-foundation-fs → crates/foundation/noko-fsafe/tests/fsafe_ops.rs
  stat_lock_mutation_and_symlink_safety:78,86–87 (object identity). p0-foundation-seams →
  crates/foundation/noko-httpx/tests/httpx_conformance.rs bounded_body_examples:182–189
  (cap). p1-oauth → crates/sdk/noko-oauth/tests/oauth_listener_token.rs
  browser_uses_explicit_environment:435,470,481 (zero calls versus explicit environment).
  w0-routine-refusal → crates/foundation/noko-routine/tests/routine.rs state_invariants:112,125–126
  (promotion and active state). Open probes lock_replacement, body_cap_plus_one,
  explicit_child_env and routine_refused_unchanged must compare success with changed path,
  oversized input, absent grant and invalid transition respectively, reopening state after refusal.
* p3-meta-marketing-journal-broker → P/meta-marketing/journal/src/brokered.rs
  empty_head_is_denied_before_connecting:393–395 (G05 below). p3-webhooky and
  run12-webhooky-blocked → G14–15. No path overlap does not establish missing historical behavior.

For process cases trace crates/tooling/noko-audit/tests/audit_success.rs
audit_detects_removed_voice_and_host_rows_in_synthetic_ledger:35,73–81 (remove either ID,
readiness fails with that ID), same tests/theorem_correspondence.rs theorem_manifest_matches_lean:20,65,78
(manifest equality), crates/tooling/noko-release-units/tests/px_docs.rs detects_missing_and_extra_pages:26,52–53,
crates/tooling/noko-parity/tests/ledger_parse.rs ledgers_parse_and_have_unique_ids_and_decisions:170,173–174.
Keep coverage, theorem correspondence, packaging, provenance, replay and the ability to catch
omissions. None proves a particular live, performance, supply chain or security gate. Open
release_missing_case must remove one case, archive page or theorem in isolation and fail
with the correct identity, then succeed on restoration. Do not replay historical dispatch files.

**All 15 ported exceptions** use active stems below. Keep their narrower evidence even
where a replaced sibling points to the same ref. Additional probes are open.

* p2-aiagents-codex → crates/ai-agents/noko-ai-agents/tests/codex_driver/session.rs
  handshake_prompt_and_close:375,385,394,407 and session_dispatches_approval_and_none_never_accepts:263,280–295.
  p2-aiagents-antigravity → same tests/integration/cli_drivers.rs parses_claude_and_antigravity_events:207,242–245
  and antigravity_tool_status_and_kind_matrix:362,405. provider_session_matrix must bind
  configured protocol, session ID, usage and tool kind, deny absent approval, ignore duplicate terminals.
* p7b-bots-memory → crates/services/noko-bot/tests/memory.rs memory_roundtrip_and_audit:25,39–54
  and memory_entry_and_total_limits:76–84. topic_memory_limits must reopen redacted notes with
  user attribution and reject both entry and aggregate overflow without crossing topics.
* p8-app-control → src/composition/serve/control_tests.rs retains_partial_pipelined_request_when_first_finishes:323,370,377
  and tests/integration/cli_instance.rs instance_run_wait_via_control_socket:329,336–337.
  p8-app-webapi → tests/integration/cli_serve_graphql_views.rs served_views_match_cli_and_execute_over_loopback:112,155–158
  and crates/services/noko-graphql/tests/integration/inventory.rs published_inventory_matches_the_current_catalog_with_planned_differences:119,151–178.
  shared_app_control must preserve two ordered responses, completed session ID, CLI/view equality
  and reject stale or unscoped control. T/vemna-plans.toml:3–51 pairing and desktop exclusions
  do not dispose of shared control or current pairing requirements.
* p3-apple-phone → G16. p3-apple-native-calendar → P/apple/calendar/src/lib.rs
  writes_once_and_annotate:483,494–500. Also D:1659,1669 GAP-BATCH20261203-19 →
  P/apple/native/src/platform/calendar.rs source_filter_matches_calendar_source_title:197–221.
  Source Work owns calendar Home. Unknown source returns empty, omitted source includes orphans.
  Current odin/connectors/apple/input.odin parse_arguments:190,226 and write_input:438–439 →
  scripts.odin chosen:56–57 compares source title. tests/apple_read/check.py calendar:116–136,
  calendar_denied:139–149 separates sorted IDs c,a,b from unfiltered c,x,a,b and denial from empty.
  Open reminder_source_collision for null source, same-name calendar, unavailable permission and
  uncertain write with no replay. This later correction prevents inheriting an old bug.
* p3-google-calendar-service → P/google-calendar/read/tests/support/api_contract.rs
  calendar_list_sends_bearer_and_query_to_loopback:54,70–74 and write/src/wire_tests.rs
  ambiguous_and_non_rate_limit_failures_are_redacted_and_never_replayed:142,171–178.
  calendar_uncertain_write must separate ambiguous delivery from known status, redact and count
  requests after restart. p3-google-analytics-core → G01.
* Under P/gmail/, p3-gmail-transport → core/src/lib.rs retry_requires_positive_evidence_and_safe_cause:221,228–262
  and core/src/context_tests.rs retries_rate_limits_and_respects_retry_after_cap:123,163–165.
  p3-gmail-auth → crates/sdk/noko-oauth/tests/oauth_units.rs secret_and_pkce_vector:24,26–40 and
  P/gmail/core/src/token_provider_tests.rs refresh_crashes_recover_and_cleanup:87,97,108–110.
  gmail_reopen_refresh must recover one token, remove staging, deny conflicting grants and distinguish
  capped throttling from unknown send. p3-gmail-core-config → core/src/config.rs
  subset_accepts_values_and_rejects_unsupported_or_duplicate_syntax:115,118–145 and
  environment_aliases_prefer_canonical_and_reject_conflicts:150,153–157. gmail_alias_conflict
  must fail before credentials on duplicate syntax or divergent aliases.
* p3-gmail-provider → P/gmail/draft/src/lib.rs mime_payload_and_catalog:411,413–420 and
  send/tests/http_contract.rs send_message_and_draft_post_json_once:62,76–93.
  p3-gmail-service-files → read/src/lib.rs preview_large_current_text_and_materialized_text:252,263–278.
  p3-gmail-graphql-cli → cli/src/lib.rs doctor_and_config_validation_need_no_credentials:427,430–454
  plus reader denial above. gmail_scoped_draft must compare MIME/thread, bounded preview versus
  materialized content, credential-free diagnosis, bad arguments versus denied tier and exact POST
  counts. A draft grant cannot send. CLI tests alone leave GraphQL unverified.

## Documentary predicates and dependencies

Use E ranges in the exact filtered order above. E1–87 and E89–92 have DOCSECTION comments.
E88 T/vemna-delta-app-infra.toml:1222–1228 specifically excludes Kaiba. E93–100 are
sibling classifications in T/vemna-inventory-reconcile.toml. The 17 reference IDs carry
no per-section proof. The original Vemna Markdown bodies and historical counts/gaps comparison
tables were not located in the pinned tree, and README's Riela commit is unavailable as a
local Git object. Do not claim line-by-line coverage of those originals. Preserve that
source limitation for every indirect link below. No outside checkout was used.

E1 cross-cutting risks and E35–36 order/packages are review context. For E2–34 match
cli-3 Group letter exactly and link to **all** cli-3.md:<letter><digits>. feature siblings,
including excluded ones. Go notes describe implementation, exclusions need adjudication,
external and internal dependencies need boundary tests, test lists need their assertions.
A/B/D/E/S each have these five categories in that order, K/P lack Go notes.
Below, V = pinned crates/services/ and I = pinned tests/integration/. These are individual
examples of required behavior, not evidence for all siblings.

| E and siblings | Historical anchor and additional offline comparison |
|---|---|
| 2–6 A1–9 | V/noko-publicweb/src/transport/tests.rs redirects_are_readmitted_and_pinned:211,221–241. redirect_second_hop compares one call on denial with two pinned requests and empty 304. Also collection G06/G08, retention lock and app control. |
| 7–11 B1–7 | V/noko-sandbox/src/worker/tests.rs argv_stdin_to_guest_private_credential_and_sanitized_result_round_trip:288,311–335. private_guest_result requires scoped file, sanitized output and refusal on crossed owner. Check runtime channel, hooks, event and console separately. |
| 12–16 D1–7 | I/cli_specialist_tracker.rs create_and_update_use_writer_and_persist_mapping:109,120–131,146. See G17. Keep classifier, monitoring, voice and maintenance separate. |
| 17–21 E1–7 | I/cli_work_task.rs task_takeover_token_from_env_only:74,87–88,101. takeover_origin must reject argument disclosure and absent token, then accept scoped takeover once and fence old owner. E7 Kaiba overlaps E88 only. |
| 22–25 K1–6 | V/noko-adapter/tests/integration/builtin_progress_tracker.rs authorized_complete_chains:107,111–127 asserts continuation, literal payload and limit. bounded_turn_order must also compare actual scheduling and exhaustion. Dispatcher, editor and routine remain separate. |
| 26–29 P1 | V/noko-plugin/tests/catalog_resolution_contract.rs official_metadata_matches_all_shipped_manifests_and_all_retained_aliases_pin:305,319–331. alias_scope_drift compares executable, action and declared scopes and refuses changed target before launch. |
| 30–34 S1–11 | I/cli_session_loop.rs session_paths_match_catalog:11,25,76–101 tests command/help consistency. orphan_reopen must separately exercise lock loss, reconcile twice, deny late publication and compare retained snapshots. Include container setup and GraphQL control. |

* E37–38 inventory format and scope, E39–42 agent documentation, risk, surprises and pin drift,
  E46 Swift removal, E47 package order are documentary. Check authority against D25/D38/D39
  and provider_session_matrix before discarding adapter notes. E43/48,44/49,45/50 are risk/detail
  pairs for core-b 18–25,2–6,7–11 respectively. Link the numbered features and external Detail:
  headings. Preserve event validation (crates/services/noko-events/tests/validate.rs
  accepts_distinct_ids_after_encoding:21,29, probe encoded_id_collision), store revision
  (quoted_revision below) and typed workflow validation (V1 below).
* E51–55 app design, questions, order, packages and risk → shared_app_control and shell,
  with native choices still open. E56–60 impact/planning/coverage, E61–64 removals/moves,
  E65–68 totals/additions, E72 manifest and E73–75 infrastructure layout/products/targets
  describe changes. Require release_missing_case and trace any removed action to the current
  domain. D25 permits interface replacement only. E69/79 core, E70/77 adapter, E71/78 CLI
  pair changed files and tests → topic_memory_limits, provider_session_matrix and V1 respectively.
  E76/80 guide changes and E82–83 vectors/examples → release_missing_case plus shipped example
  validation. E81/94 delta-agy → protocol selection and tool matrix. E84/93 surface and smaller
  changes stay mixed, including control, pairing, topics and runtime. No blanket deletion.
* E85 pins, E86 specs, E87 guides, E91 fixture reuse, E92 package manifests, E96 CI and E97 mise
  → release and dependency correspondence. E88 withdraws the command namespace under pinned
  decisions.md:9, not task handover. E89 file/env/SQLite/CLI/MCP/ACP crosses storage, provider
  and surface authority. Probe isolated_environment_reopen with two owners, no inherited token
  and identical reopened revision. E90 web/tests/examples → shared_app_control and V1.
  E95 C4: T/vemna-inventory-reconcile.toml:555 and D:849 leave the standalone server and other
  clients historically uncovered. Current connectors.md:60 requires verification and relay.
  Whether to ship separate clients/server remains an owner question. Keep G14–15.
* E98 active px-swift-relocation, E99 active w0-swiftstring-debugquote and E100 completed
  run00-relocate-emitters at reconcile:675,685,695 are three distinct historical whole-plan gaps.
  D:842 specifically says “Vemna-only Swift emitter tooling with no Rust equivalent needed”.
  No relocation job, Swift debug spelling contract or emitter move is required. Keep portable
  escaping, identity and capture semantics. T/vemna-plans.toml:4086 p0-foundation-json →
  crates/core/noko-memory/tests/cache.rs revision_matches_swift_json_encoder_golden:528–538
  uses accented text, slash, quote, newline, control character and offset time. quoted_revision
  must round-trip, reopen, distinguish changed data and reject stale writes under native encoding.
  Do not copy the old digest as an Odin requirement.
* E101–117 strip vemna-reference: and join **all** C with prefix vemna-feature:<same filename>:.
  E101 README → migration README scope, 102 agent-gateway → runtime providers, 103 app-web →
  surfaces, 104–107 cli-1…4 → surfaces and runtime, 108–109 core-a/b → runtime,
  110–111 deltas → replacements and parity-topics, 112–114 gateways-a…c → connectors,
  115 infra → assignments release, 116 runtime-libs → runtime and handover, 117 services →
  service.md. These are review destinations. A missing sibling or missing source section stays open.

Scan every [[row]] containing D-P10-VEMNA-DOCSECTION in the six fragments, including comments
after id. Of 147 blocks, 91 owned above and 56 outside E. Keep those 56 with R.gate:
cli 5 (cli-4 Parts A–E), core-services 27 (Detail, agent tests, services dependency/test
sections, runtime libraries and platform notes), delta-app-infra 17 (app shape, 3.x/4.x,
tests, bots guide and slice summaries), gateways 7 (C13–15, manifests, credential names,
platform). Gate totals service 22, workflow 8, provider 6, topic 5, connector 4, storage 4,
shell 4, memory 2, remote 1. Follow CLI Part D and core-b validation into V1,
C14/15 into Gmail refresh/send, service tests into scoped control, memory M7/M0 into
topic_memory_limits. Do not count these links again.

## V1. Witnessed file operations and their limits

T/vemna-plans.toml:2008,2019,2767, p4-core-validate-raw/semantic, core-b 7/8/15 and
cli-4 Part D share parts of these paths. The historical cli_run_instance.rs
(I/cli_run_instance.rs default_identity_and_invalid_scope:288,291–296)
also distinguishes invalid scope. No instance-scope result follows from file execution.

Current odin/cmd/noko/main.odin main:578–600 routes store, review and HTTP separately.
For ordinary files odin/planhost/cli/host_darwin.odin run_main/validate_main:143–158 →
cli.odin run_body:165,213–232, open_for:237–242, admitted_body:254ff and
validate_body:309–347. Snapshot and admission precede execution. The grant checks at
:223–230 are source evidence only. Under tests/native_parity/, contract.py:16–27 and
run.py:26–27 bind these two cases.

* Cli.workflow.run, cli_cases.py workflow_run:27–37. Re-serialize examples/workflows/fanout.json
  containing literal/pass nodes. Exact success 0, compact ["left","right"] plus newline.
  With --max-steps 3 expect 1 step_limit. With a single opening brace expect 1 invalid_json.
  Missing entry ID gives 1 invalid_plan. The three refusals have distinct stderr and empty stdout.
* Cli.workflow.validate, cli_cases.py missing_entry:17–24, digests/workflow_validate:40–56,
  durable.py sha/instance_of:25–34. With --file and original bytes expect 0, revision SHA-256,
  derived instance and maxIssues 256. Broken JSON gives 1 Syntax Invalid_Json at member 0
  offset 1. Missing flag gives 2 usage. Changed entry gives 1 Graph Missing_Entry at the
  computed entryStepId offset. The valid run and validation inputs need not be byte-identical.
* harness.py Journey.cli/act/exact:81–99 compares status and both streams. verify.py
  unique_keys/check_record:19–45 and verify:48–65 enforce identity, mode, backend, passed,
  exit, ordered actions, typed codes, matching outcomes, action log and exact file multiplicity.
  The verifier compares supplied outcomes. The case supplies the oracle. gate.py passing:48–53,
  mutants:66–125 and main:167–193 exercise combined and individual cases, negative controls
  and standalone validation. No launch counter, restart, side-effect snapshot, GraphQL admission
  equivalence or protected write in those eight actions.

**Missing probes.** Pinned impl-plans/active/p4-workflow-model-validate.md:40–51 →
crates/core/noko-workflow/tests/validate_upstream_keys.rs
defaults_only_settings_are_unknown_on_typed_steps:235–260 expects unknownKey at the step
for either a valid integer or invalid string supplied as defaults-only timeout/loop settings.
typed_step_scope must distinguish wrong location from wrong value, compare CLI and service
diagnostics and measure zero dispatch. Pinned impl-plans/active/p4-runner-nested-fanout.md:18–24,36–38
→ crates/core/noko-runner/tests/integration/fanout_external.rs
completed_fanout_child_can_be_resumed:490–548 checks the loaded terminal child and unchanged
driver count. terminal_child_reopen must replay after process loss under a fresh authorized
owner, compare receipt and launch count, deny the old owner and refuse a changed revision.

## Open production findings

These are source reproductions and proposed discriminating tests. No product edits in this
slice. Each ID below requires separate repair and review by the owning consumer. There is
no evidence of a bad check. Keep valid refusals intact.

**G18 dependency waves.** run06a-fanout, p4-core-runner-nested, core-b 15.
Pinned crates/core/noko-runner/tests/integration/fanout_deps_reopen.rs publish_step:95,112–125,
run_scenario:308,368–390,417–466 and tests:469–485 require a and dependent b to complete
across reopen. On failure b is skipped with blockedBy a. Independent c is cancelled under
fail-fast and completes under collect policies. Partial collection retains failed branch IDs.
Odin odin/flowplan/schema.odin fields:60–78, schema_edge:204,221–237 and dynamic.odin
schema_dynamic:48–59 admit no per-item dependency declaration. Static ID checks in
schema.odin dependencies:124–135 cannot derive parents from item payloads. Start with
dynamic_test.odin dynamic_source:9–16 and items_from_is_a_plan_two_member:24–46.
Add branch ID and parent pointers /id and /deps under dependencies to a valid itemsFrom
declaration. The field falls outside the allowed set. No equivalent workflow branch route
located. dependency_wave_reopen must admit acyclic data, reject duplicate IDs and cycles
before launch, preserve original indices, retry only the failed middle branch and fence late
results. Compare reducer acceptance to raw child exit per README.md:283–288.

**G19 change evidence.** p4-core-validate-semantic, run06a-fanout, core-b 15.
Pinned crates/core/noko-workflow/tests/fanout_write_ownership.rs
change_tracking_inline_limit_accepts_only_inclusive_bounds:49–58 uses shared-workspace
and changeTracking with pathsFrom /paths and observationInlineLimit 0,1,10000 versus 10001.
At the same Odin schema sites even the valid declaration has no admitted change-tracking
field. Preserve bounded observation via an equivalent native input. change_observation_bounds
must accept in-range values, refuse excess before any worker, and compare the retained
change evidence after reopen. Exact wire spelling may change.

### Whole connector scopes with no shipped implementation located

For each row use L matching the ref code above and the corresponding named feature siblings,
plus the indicated E links. Reproduce statically by tracing odin/cmd/noko/main.odin main:696–719,
google_darwin.odin google_main:103–119 → odin/connectors/google/cli.odin cli_parse:77–90
(auth verbs), and odin/connectors/host/cli_darwin.odin process_main:353ff →
dispatch_darwin.odin run_handler:41–57 (detect, convert, PDF info). Search
`git grep -in -F <family> -- odin` and repeat for service identifiers and the named
operation. Inspect odin/connectors and odin/pluginexec/release.odin RESERVED_IDS and
reserved_id:25–44. Reservation limits publishers, supplies no handlers and the official
key list is described as empty. Generic plugin execution alone provides no shipped provider
semantics. No dedicated first-party operation located for the following journeys. This is
bounded to this tree, with external deployments unknown. Each row specifies the missing
consumer outcome, a historical discriminant and a named offline follow-up. Use recorded
responses, grant and deny separately, count effects, reopen after uncertain writes and
require reconciliation before retry. Old unit assertions cover only the cited part.

| ID and ref | Historical source under P and required connector probe |
|---|---|
| G01 3a-05 | google-analytics/core/tests/catalog_profiles.rs registry_contains_the_privileged_reference_names:7–18. analytics_tiers should page a report, reject malformed dimensions, distinguish writer-only mutations from admin queries and deny elevation. |
| G02 3a-08 | google-marketing/cli/src/auth.rs product_and_role_profiles_are_isolated:331–336, rejects_scope_override_before_oauth_or_storage:339–350. ads_preview_binding should separate product accounts, reject path escape and changed budget, commit only the approved campaign. |
| G03 3a-09 | google-service/read/src/service_state/tests.rs reads_synthetic_service_state_over_loopback:51–59 and returns_service_usage_rate_limit_with_no_retry:63–79. service_poll must distinguish disabled from throttled, poll enabled status and deny unauthorized billing changes. |
| G04 3a-10 | google-document-ocr/core/src/catalog.rs catalog_methods_and_classification:240–265. ocr_method_grants should resolve aliases, distinguish list from batch delete, return page spans and refuse duplicate input or unauthorized upload. |
| G05 3b-05 | Broker test above and meta-marketing/read/src/collect.rs rejects_embedded_credential_in_cursor:88–91. meta_head_reopen should reject credential cursors and missing/stale heads, commit a matching change once and reconcile interrupted delivery. |
| G06 3a-11 E2–6 | youtube/core/src/models.rs resource_roundtrip_preserves_provider_fields:59–69. video_private_upload should preserve metadata, bound cursors, distinguish denied reading and refuse implicit public upload. |
| G07 3a-13 E12–16 | wrike/core/src/auth/file_store.rs private_store_round_trip_and_host_isolation:105–125. wrike_scoped_task should reopen a scoped token, deny another host and require confirmation for edits. Separate tracker delivery G17. |
| G08 3b-03 E2–6 | x/cli/src/lib.rs collect_shares_stdin_reader_flags_without_claiming_other_commands:502–521. x_collect_stream should collect split frames, reject invalid retry and duplicate options, distinguish unrelated commands and uncertain upload completion. |
| G09 3b-04 | instagram/core/src/config.rs strict_config:171–184. instagram_subscription should permit scoped media reads, reject literal credential and duplicate profile, deny reader subscription changes and reject altered notifications. |
| G10 3b-08 | thread/read/src/lib.rs endpoint_paths_and_constraints:281–310. thread_cursor should route posts and replies, reject limit 101 and conflicting cursors, prevent double publication. |
| G11 3b-06 | tiktok-business/read/src/lib.rs reports_are_bounded:48–69. advertiser_window should accept Jan 1–31 at the fixture clock, reject longer and future windows, permit only scoped status changes. |
| G12 3b-07 | resend/cli/tests/runner.rs domains_list_sends_authorized_bounded_request:127,161–166. mail_batch_order should return verified domain and pagination, preserve batch order and deny repeat after uncertain send. D:849 DELETE remains a separate scope question. |

### Partial scopes and additional consumers

* G13, p3-apple-notifications-clock and Apple 13e. P/apple/notifications/tests/notifications.rs
  protocol_operations_and_gate:36–65. odin/connectors/apple/input.odin operation table:59–96
  exposes notification post only. notification_read_dismiss must list and inspect settings,
  deny dismissal without separate authority, dismiss a selected fixture once and reopen.
* G14, 3b-10 E92/95. P/webhooky/verify/src/lib.rs check_order_and_no_store_touch:211–237
  and durable_replay_expiry_saturation_and_retention:240–269. Source configuration exists in
  odin/eventschedulefile/decode.odin decode_webhooky:177–185 and odin/eventschedules/validate.odin
  webhooky_ok:61–87, validate:120–139. schedules_test.odin test_validation_messages:208–225
  tests malformed configuration. No corresponding WebHooky verification and replay operation
  located. verified_delivery_reopen must separate framing, skew and invalid signature before
  store creation, accept once, reject replay after restart and distinguish saturation.
* G15, same keys. P/webhooky/stream/tests/stream.rs policy_close_is_terminal_even_with_reconnect:62–66,
  normal_close_and_raw_payload:69–76, oversize_frame_is_rejected_before_allocation:79–83,
  fragmented_record_is_reassembled:175–185 and cancellation_is_clean:189–203.
  Pinned impl-plans/active/p3b-10-plugin-webhooky.md:5–18 separates client and verifier.
  Config decoding above supplies neither stream nor checkpoint. See noko-legacy-events-emit-serve.md:198.
  stream_checkpoint must preserve large numbers and fragments, resume once, handle pressure,
  stop on policy close and prevent post-cancel dispatch.
* G16, p3-apple-phone. Pinned impl-plans/active/p3b-13c-apple-permissions-calendar-phone.md:13–16,42ff
  separates native domain and helper. P/apple/phone/tests/phone.rs disabled_and_single_attempt_actions:26–71,
  accessibility_requires_role_and_title:74–89 and uri_and_speech_transitions:98–110.
  odin/cmd/noko/apple.odin apple_main:16ff → odin/connectors/apple/input.odin
  parse_arguments:190ff and table:59–96 have no phone/audio actions. phone_fake_once must
  show zero disabled calls, reject bad URI or wrong role/title, require separate audio permission
  and count one ambiguous attempt with retry unsafe. Use fakes only.
* G17, E12–16 D3 and G07. Input a non-null wrike transport in specialist serve --once.
  odin/cmd/noko/specialist_exec_darwin.odin spec_transport_reason:612–617 refuses it.
  tests/matrix/check.py cli_refusals:617–643 asserts exit 1 and no database. Keep that refusal
  for unsupported configuration. The separate historical writer mapping above needs
  tracker_reopen_mapping to create, persist remote identity, update that same task after restart,
  and reconcile unknown replies. No equivalent authorized path located.

**Cross-fragment control.** T/vemna-cli.toml cli-1 C21 explicitly connects the stream
to the event host. V/noko-events/tests/webhooky_hooks.rs webhooky_canonical_dedupe:46–69
counts one dispatch, webhooky_read_only_no_dispatch:73–96 counts zero. In the same directory
webhooky_stream_supervisor.rs fatal_exit_codes_do_not_restart:118–131, burst_is_drained_in_order_before_next_run:135–152
and deadline_restarts_and_cancellation_stops:155–171 distinguish a single terminal attempt,
100 ordered events and two attempts around a deadline. Include these in G15. In contrast,
gateways-b C5 Runtime refers to P/google-documents/read/src/lib.rs
read_post_and_paths_are_bounded_to_fixed_hosts:427–445. A read-only spreadsheet filter
uses POST to a fixed host. File IDs with traversal or embedded slash fail. Probe
docs_read_post_vs_write must keep this valid read while denying a Drive mutation under
the Docs grant. Never join by component number alone.

For remaining scopes a missing probe or incomplete feature join cannot establish wholesale
absence. Especially keep S3 backend selection, Gmail read versus send, Docs versus Drive
grants, Calendar cache pruning, web retry and app authority open. D:849 lists historical
partials. connectors.md:61 makes additional SMB/upstream adapters optional. Do not turn
that into a waiver of server overwrite, transfer interruption or restart checks.

## Counterexamples and verification evidence

* plan_family_unmapped_effect combines run06a-fanout with core-b 15. Remove just the
  dependency/reopen assertion while retaining the same prefix, ref, runner target, valid
  child-resume citation and passing V1. A family-only audit still passes. Require a missing
  G18 report, separately detect missing G19, and clear each only when its own positive,
  negative and reopen evidence returns. Removing the entire scoped implementation must
  instead raise a whole-scope finding. Keep a process-only control such as run00-release-check.
* documentation_with_runtime_rule uses E45/E50 and the external core-b Detail 7–11.
  Retain the documentary comment but drop the defaults-only bad-key assertion or accept
  an excessive observation limit. Require the specific V1 probe gap or G19 even when
  malformed JSON still fails. Restore the behavioral link to clear that omission. E46
  bookkeeping and E98–100 relocation/format tooling alone must produce no runtime command.
  Repeat with E95 and the cli-1 C21 event dependency to detect an overbroad server exclusion.
* Both are proposed audit controls. The focused contract has no such cases. No disconnected
  fixtures, no red/green claim. Implementation should append any further evidence here only.
  Preserve all checks. Independent design and implementation reviews remain required against
  the checked revision, with fresh evidence for any changed inputs. No prior review files
  were present. No migration acceptance.

Foreground verification on clean db49c1a4f108165d43e1195853cc0f9528de9a8a before report edits,
ODIN_CHECK_RELEASE unset, scripts/check_modes.py default, private run directory from
scripts/odin_paths.py, runner-managed private HOME. Only the following check ran.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/parity-plans-check.json verify:native-journeys
```

Report finished=true, dirty=false, failed=[], runner exit 0, task exit 0 (17 seconds).
11 debug cases together and individually, 19 evidence mutants rejected, standalone validation,
final native-journeys: ok. Shared build succeeded before task dispatch. Both complete logs are retained below.

- `/Volumes/NVME 4TB/builds/raven/r1-parity-plans-5822d7a734e681b6/checks.2jevv4b0/builds.log`
- `/Volumes/NVME 4TB/builds/raven/r1-parity-plans-5822d7a734e681b6/checks.2jevv4b0/verify-native-journeys.log`

### Implementation-stage evidence

Recomputed ownership against the current TSVs and pinned TOML at a5e62e1. The
347 plan rows and 117 evidence replacements have 464 distinct capability keys
and 581 source/key pairs. The 13 reference families partition the plan rows
exactly. The path predicate gives 310 candidate joins and 37 empty joins.
The triage join gives 82 assignments. The DOCSECTION scan gives 91 owned
blocks and 56 with other owners. The 361 Rust test citations name 217 distinct
functions. E88 joins through the exact key
`vemna-feature:infra.md:Excluded command family`. Its Kaiba decision comes
from the pinned row comment.

The same foreground command ran on clean 6edf69a6d0c5f9c1c64df9b435c1e657dc308fd3,
the independently approved design commit. At 07:21:15 JST on 2026-12-27,
`.raven/completion/parity-plans-check.json` recorded `finished: true`,
`runnerExit: 0` and an empty failure list. The complete logs are:

- Shared builds, exit 0.
  `/Volumes/NVME 4TB/builds/raven/r1-parity-plans-5822d7a734e681b6/checks.m7hcz62f/builds.log`
- `verify:native-journeys`, exit 0 in 23 seconds.
  `/Volumes/NVME 4TB/builds/raven/r1-parity-plans-5822d7a734e681b6/checks.m7hcz62f/verify-native-journeys.log`

The log verifies all 11 debug journeys together and separately, including both
V1 cases. It records rejection of all 19 evidence mutants, standalone validation
and the `native-journeys: ok` completion marker. The V1 cases exercise the file
run and validation successes and refusals described above. The proposed
`plan_family_unmapped_effect` and `documentation_with_runtime_rule` controls
remain open. The whole scopes G01–G12, partial scopes G13–G17, workflow gaps
G18–G19 and unverified feature links remain open for their owning consumers.
The gate must check the candidate revision for independent implementation review.
