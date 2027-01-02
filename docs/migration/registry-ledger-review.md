# Registry and ledger after managed inventory, client selection and worker leases

Design for independent review on `8080cf338a8dcce8a632a846679f6bb5ece101c1`.
Compare with integrated `5a8e54a491668b6a0b6e6ed09ca9d9baa56eb1a9`.
No prior design, early review or outstanding local findings were present.
The three round-5 JSON reports under
`/Users/taco/noko-recovery-20261227-0838.1rUWluyB/project/.raven/completion/round-5/`
record accepted merges of managed-key-inventory (31dcd196), saved-service-selection
(a6167cdc) and worker-lease-placement (a3f6d8a0). Each records only
`verify:migration-ledger` still failing. The integrated audit must pass.
No historical runtime comparison closes here.

## Reproduction and diagnosis

* `mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:migration-ledger`
  exited 1 on the design base. Complete log
  `/Users/taco/noko-recovery-20261227-0838.1rUWluyB/raven/r5-registry-ledger-review-7994343335457b5a/checks.mnrkifgp/verify-migration-ledger.log`.
  AuditControls.setUpClass at scripts/migration/test_audit_ledger.py:27
  calls reconcile at scripts/migration/audit_ledger.py:1652. Line 644
  rejects the ordinal population. Zero tests ran. No audit artifact was produced.
* Offline source comparisons with `mise exec -- python -B -` each exited 0.
  Complete logs relative to this checkout are
  `.raven/completion/ledger-populations.log` (both ordered populations),
  `.raven/completion/ledger-delta.log` (historical baseline, stale span,
  record and raw input differences), and `.raven/completion/ledger-routes.log`
  (procedure spans, suffix rows and the two extra parser/handler inputs).
  These are design calculations. No modified checker has passed a gate.
* Reproduce the comparison by reading the modified files at 5a8e54a4 via
  local Git objects into Sources overrides and excluding HEAD additions
  from the old package glob in the comparison process only. There are no
  deleted sources. The old reconcile and validate_results agree with
  compare_report on the checked-in report. Separately enumerate the enum
  by removing line comments and splitting its body on commas, and collect
  keyed TABLE assignments independently of the audit lexer. Compare both
  revisions with their own independently authored ROWS in
  odin/operator/tests/check.py (data definitions through the line before
  def block). Compare every ordinal, symbol, ID and effective syntax with
  the extracted entries. Neither population has a mismatch.
* The check is stale. The accepted append contracts in
  managed-key-inventory.md:123–163 and saved-service-selection.md:307–372
  explain all eight new rows. worker-lease-placement.md:279–289 explicitly
  preserves its four IDs. The old count also survives at
  test_audit_ledger.py:236. A count-only repair then hits a second stale
  check at audit_ledger.py:1019–1020 via :939–940,978–981,1092.
  The old serve cursor lines now introduce a helper and loop. The refusal
  still exists on both paths. Finally the positive report copy at
  test_audit_ledger.py:290 and compare_report at audit_ledger.py:1842–1852
  would reject the changed evidence below. That rejection is correct.
  The latter failures are identified by direct span and group comparison,
  not additional runner failures. No product or dependency repair follows.

## Exact registry contract

Change scripts/migration/audit_ledger.py:563–696. Keep the historical
149 ordinary entries and both projections as a checked prefix. Require
157 distinct ordinary keys, 159 distinct enum members and IDs, 0 through
158 contiguous, no extra keys. There are 132 then 140 inline rows and
the same 17 named rows at 83–90 and 139–147. Retain all constant resolution,
named references, window/catalog overlays, grouped expansion bounds,
duplicate checks and source citations. Preserve diagnostic priority for
the existing duplicate-ID and shortened-projection mutants.

After resolution check the first 151 against the old ordered relation.
For each entry use the JSON array [ordinal, symbol, identifier, group,
effective syntax]. SHA-256 of audit.encode of that list is
`5a7051db1094e10fe9b1b3ebcdedb9bac98a8cdaad8d243ee40ab32dde3f94dc`.
The independent comparison including each original prefixes array as
a sixth field gives
`152ba401820ff438bf4fd1b2ef3062af7ec1c99b303310ea1694c5c3eaa293d9`
on both revisions. Keep raw references in the artifact. Freeze JOIN_FIRST
at 119 and require exactly 40 ordered ID/group rows at
odin/cmd/noko/production_registry_join_test.odin:26–54, including the old
32 through Workflow_Reconcile 148, Service_Discover 149 and Service_Serve
150. Keep its lookup, bounds, near miss and root buffer tests.

Search 67, Document_Detect 68, Document_Convert 69, Serve_Runtime 70
remain adjacent. Require that exact projected sequence outside TABLE.
At odin/operator/operator.odin:1430–1490 the guarded index subtracts
Document_Detect, catalog.at returns TABLE[0] then TABLE[1] with bounds
checks (odin/connectors/catalog/catalog.odin:80–117), project propagates
a miss and project_descriptor copies the matching ID and syntax. Only
Reads_Local and Read_Private_Directory are accepted, yielding Document,
Read_Directory and Json. Keep all existing checks and bind the complete
scoped bodies of at, project, project_descriptor and catalog.at to the
reviewed token spans below so a dead matching fragment cannot mask a
changed return or scope. Reject any shadow, offset, reversal or widening.

Use a literal ordered suffix expectation independent of JOIN_ROWS and
TABLE. Check the keyed row and its op, exact ID, Managed group, syntax,
effect set, grant, Json result and one literal prefix. Check the full
row span too, including label, example, effect text, condition, offline
help and limit. At operator.odin:204–211 and 1357–1419 the exact rows are
as follows. R and W mean Reads_Profile and Writes_Profile, N means Network.
Every client command begins with `noko serve client VERB --profile-dir P`.
D expands to `--endpoint U --instance I --generation G --ref R --run-id N`.
The literal client ID is `noko.serve.client.VERB` with the lowercase verb shown.

| Index | Symbol | Verb and remaining syntax | Effects / grant | Row and SHA-256 prefix |
|---|---|---|---|---|
|151|Service_Key_List|`noko service key list --keys DIR`, ID `noko.service.key.list`|Reads_Store, Writes_Store / Store_Write|1357–1363 eb9bc3bd0003ce53|
|152|Serve_Client_Enroll|`enroll` D `--pid PID --auth-origin A --auth-pid APID --user USER`|R W N / Profile_Write|1364–1371 e377927c4c804f6e|
|153|Serve_Client_Save|`save` NAME D|R W / Profile_Write|1372–1379 8de45433f12288a2|
|154|Serve_Client_List|`list` only|R / None|1380–1387 37fc7f7d5d4f1a58|
|155|Serve_Client_Show|`show` NAME|R / None|1388–1395 843888d331a5c708|
|156|Serve_Client_Use|`use` NAME|R W / Profile_Write|1396–1403 db76f451eeb9457c|
|157|Serve_Client_Remove|`remove` NAME|R W / Profile_Write|1404–1411 19aecc6d2e24f2a0|
|158|Serve_Client_Status|`status` (D `\| --remote NAME \| --selected)`|R N / Loopback|1412–1419 213f0bbffc6b2fe6|

The independent examples and conditions at operator/tests/check.py:1040–1090
and rights at operator/operator_test.odin:1570–1614 agree. No new launch
or listener. Inventory records time for up to 4096 grants. Enrollment
requires a fresh approved pair and two pinned listeners, at most 32
bindings and an 88-byte frame. Save names an unnamed binding (63-byte
name limit). List shows at most 32, show and remove address one, use
selects one. Status requires both current grants across four exchanges.
Network bounds are five seconds per exchange and 64 KiB responses.
Operator.lean:297–393 in odin/operator/proofs supplies key_list_at_151,
client_append_nodup, client_keeps_prefix, client_positions,
client_append_miss and client_registry_size given the independently
checked freshness and lengths. Keep discovery.qnt, replay, lookup misses,
rights mutants, independent consumer and built help expectations intact.
Those proofs establish append properties only.

## Dispatch and refusal evidence

Add a focused validation called unconditionally from reconcile after
dispatch(sources) at :1653. Use the same Sources, lex, scope_after,
token_ref and require. Assert the unique root predicates, order, exact
exit expressions and slices below. Check scoped verb-to-action mappings
and calls in their actual order, including the default failure. Bind
the reviewed complete procedure bodies by first/last token line and
16-digit span digest as for existing witnesses. Fail by procedure name
before report comparison. These structural checks need no simulated
main branches, extra historical records or deeper general selector scan.

* main.odin:717–718 order 130 takes exactly the service root with len(args)
  >= 2 to service_main(args[2:]). In odin/cmd/noko/service_main.odin:12–16
  key precedes discover fallback. service_key_darwin.odin:128–133,222–269
  routes list help separately, requires exactly list --keys and a valid
  path, returns 2 on usage, and maps .List to key_list(cmd.keys, opts).
  service_key_inventory_darwin.odin:71–99 calls keylocal.list, renders
  public metadata and requires complete output for 0. Store or output
  failure returns 1. servicekeys/local/inventory_darwin.odin:16–45
  samples time, orders IDs and commits before success. Compare
  tests/service_keys/check.py:169–241,583ff,680ff for exact inspect
  equality, omission/leak controls, broken pipe, rotation and corruption.
* main.odin:402–403 order 32 sends serve to webcli.process_main(args[2:]).
  Only leading client enters client_main(tail[1:]). In
  odin/webcli/client_darwin.odin:40–79 require the seven literal cases
  in table order mapping to like-named Verb values, exact help before
  parse, client.parse(verb, args[1:]) before client.execute(request).
  odin/serviceclient/selection.odin:149–190 checks explicit private path
  grammar, names, direct tuple and exclusive status forms. In
  serviceclient/client_darwin.odin:261–354 enroll checks the approved
  pair and both authorities before installation. Save names without
  selecting, list publishes ordered public entries, show reads one,
  use updates selected, remove retires the binding and clears its selection.
  Status at :147–177 rechecks both authorities and the current view before
  publishing equal confirmed facts. Require success 0, malformed usage 2,
  operational denial, conflict, stale state and output failure 1.
  Compare tests/local_web/selection.py:241–340,437ff,568ff for distinct
  runtime oracles, concurrent enrollment/save, named versus selected,
  removal, restart, revocation and withheld late replies. Keep the
  help and malformed-argv checks in operator/tests/check.py:1830–1900.
* main.odin:452–453 order 46 sends worker to workerhost.process_main(args[2:]).
  Preserve worker-parse at cli_darwin.odin:425–439 #3ca70bfc86b1738b.
  Bare worker and status still reject usage. Inspect remains distinct.
  At workerhost/lease_cli_darwin.odin:38–106,435–476 lease options
  select the corresponding lease_command before each local handler.
  Classify submits only to the named peer, resume starts controller/peer
  or retries after verified stop, cancel vetoes or withdraws, inspect
  needs a separate read grant. A refusal never retries locally. Preserve
  tests/worker_placement/lease.py:260–339,531–591,592–803 for scoped
  reads, blocked loss, no second launch, stop proof and crash recovery.

Reviewed body spans for the structural checks (paths as above, decimal
lines inclusive, SHA-256 prefixes of original bytes including newlines).
Keep these checks separate from the task candidate inventory.

| File | Procedure spans |
|---|---|
|operator/operator.odin|at 1431–1438 e6dd424d7a008fa1, project 1454–1458 1ec49dff8f9446bc, project_descriptor 1464–1490 9db1d70871a4f7a1|
|connectors/catalog/catalog.odin|at 116–117 0f0e4dd04971e7fb|
|cmd/noko/service_main.odin|service_main 13–85 d53ec91eb9b2e4ff|
|cmd/noko/service_key_darwin.odin|service_key_parse 129–155 4ae948f6da6b0928, service_key_main 223–269 6e574b11c73a69ba|
|cmd/noko/service_key_inventory_darwin.odin|key_list_buffer 72–90 1aea906c819df347, key_list 94–98 1451c24248e26351|
|webcli/client_darwin.odin|client_main 41–78 5cb813a78f84a608|
|serviceclient/selection.odin|parse 150–189 e4d9d489fac0214e|
|serviceclient/client_darwin.odin|execute 344–353 7c8ee546156dfe7b, manage 295–340 c755172ace340543|
|workerhost/lease_cli_darwin.odin|lease_selected 53–58 24f1b367e912b4e5, lease_command 436–451 6c3bcda346c6a6eb, classify_command 456–457 2181f6f7e77203cb, resume_command 462–463 97e4350a73cae7fb, cancel_command 468–469 468644d772019f95, inspect_command 474–475 031086d9140c0a30|

## Cursor and historical candidates

At audit_ledger.py:1019 preserve cursor-serve's claim and path, replacing
175–176 #f549ac4672e17f96 with 172–185 #77e4a1601db41c90. This binds
BEFORE_SNAPSHOT_ERROR, the entire scan for both exact and equals forms,
and parse's early return. Add cursor-entry on the same file at 695–703
#5452026f4e2e2d51 with claim `serve client and ordinary serve report cursor usage before execution`.
Append its key immediately after cursor-serve only in the CURSOR tuple
at :1092. The client arm reports 2 before client_main and ordinary serve
reports 2 on the parse message. Keep these as handler context for D48.
Direct exclusive paging and refusal remain tests/definition_cli/check.py:180–184,
separate from catalog and serve. See tests/local_web/cli.py:232–238.
All other 46 old spans match, including provider-help line 70 despite
the change at 79–80. Preserve all previous task candidates and claims.
Both cursor spans have empty literal task candidate lists and remain open.

Selectors at :773–873 collects leaf matches over two hops. The new list
case at client_darwin.odin:50 enters cli:serve pairing list and D43 only
as a selector candidate. The leading client guard excludes pairing.
Similarly :54 adds a candidate for cli:serve status while ordinary status
remains at webcli_darwin.odin:189. Do not promote either to a branch,
positive assertion or equivalence. The ordinary status, health, overview,
graphql cases moved 182–185 to 189–192 with identical line hashes.

## Report changes and independent reconstruction

Change only seven cells of docs/migration/noko-p3-ledger-discrepancies.md:68–83
after review. Keep prose and findings bytes. Reconstruct each delta by
key against 5a8e54a4, then require full equality to the new report,
including the unchanged fields. Use audit.encode with its trailing newline.
Stop on any unexplained value. Do not write a table from baseline output.

1. In operator, the first 151 differ only in citations. Of the shifted
   operator.odin citations, 159 move by eight lines with identical hashes,
   three move by 71 (eight enum lines plus 63 table lines) with identical
   hashes, and four move by eight with changed bytes. For 115–118 only
   effect_in and condition in the rows changed to describe the lease forms.
   Old row hashes 22580086df24085e, 8f84b3ebfa996c48, 522f6b3a0d544e8d,
   4822dea3f8dc2750 become dc2d77cb01bac586, 2cc8da2d7349de45,
   762d78f783e1c869, b5bfe6a1d4d25945 at 1141–1168. The independent
   ROWS diff changes only group title, effect text and condition there.
   The Network comment describes bounded exchanges. No enum right changed.
   Append exactly the eight descriptors above. In counts only operator_table
   changes from 149 to 157.
2. All 140 main exits, conditions and order match. Each new prefix has
   historical=false and literal_branch=false. Reverse commands grow from
   532 to 540 by sorted insertion of the eight exact spellings with their
   singleton registry ID, empty original and dispatch arrays, status open.
   No other reverse edge changes.
3. In capabilities only current.discovery citations move for 24 keys
   (cli: prefix understood) — config init/path/set/show/validate, doctor,
   environment reload/status, events replay, memory history/update,
   routine complete/create/delete/disable/inspect/list/set-overlap-policy,
   session status, version, workflow inspect/run/status/validate. The five
   serve selector changes above complete the 29 changed capabilities.
   In cli-differences only D43 selector_candidates and D48 handlers change.
   In witnesses only cursor-serve and cursor-entry differ, 47 to 48.
4. Compare full SHA-256 per path, including unreferenced siblings read
   by Selectors.definitions. Raw checkout grows 753 to 760 before explicit
   client dispatch validation. Nine modified paths include mise.toml.
   In odin/cmd/noko the join test adds eight rows, service_key_darwin.odin
   adds list grammar/help/dispatch and new service_key_inventory_darwin.odin
   buffers output. operator/operator.odin is described above. In webcli,
   webcli_darwin.odin factors refusal and routes to new client_darwin.odin.
   In workerhost, cli_darwin.odin adds help and local names, child_darwin.odin
   checks slot ownership and deadlines, controller_darwin.odin shares
   identity verification. New lease_cli_darwin.odin, lease_controller_darwin.odin,
   lease_io_darwin.odin, lease_peer_darwin.odin and lease_wire.odin add role
   selection, custody, bounded transport, peer execution and framing.
   tests/help_guides/check.py adds client and list words. The task file adds
   native path checks, uses configured private roots and selects the fifth
   key test. Keep its full raw hash and existing baseline projection at
   :1832–1839 unchanged. This intermediate inputs digest is
   `219f1ff82b34ee530b8c0388679af174c63d960acc6a168efd14881ec987f570`.
5. Read the actual parser and executor through Sources for the new
   structural checks, bringing the final raw count to 762. Add precisely
   odin/serviceclient/selection.odin
   `8ab9a03a4477cc50b902791bc09e0112733b29627c769abea8236f8f4dc8a612`
   and odin/serviceclient/client_darwin.odin
   `18f61a8026dbf808522b95a8de2600e16beb7661bbdf367ce1874f500715e49d`.
   These prevent a valid front end masking an execution swap. All 4187
   Rust inputs match. No removals. The remaining changes among 108 paths,
   including native path and replay harness changes, guides, proofs,
   placement/store packages, client transport, key storage and independent
   tests, do not enter the original input map. Retain the audit_inputs
   hashes of the edited scripts and report in the final artifact.

| Group | Expected SHA-256 after the above checks |
|---|---|
|capabilities|4bc7b15a6bdb8bb6385549b1530d8cb511317da86a0a184192b1fdd4bd148671|
|cli-differences|f54961de59c0b0223d4987b3f5ba8e95e4843174ff2c1df313ac8618a3cb46de|
|counts|7a5425103d524b46bf7a95ef18cd9d47a829c3f2a3e9d93d6b7f4fade2d4ac72|
|inputs|a5ff16103b1201363aba8d36512629a90515721020b68301a94b8462301a0dfa|
|operator|ad6703a2f54f6fc1985066672bf1b279650d06373560e8fac59256471b3fb094|
|reverse|f2a211dd657a69bdabb14696b09c217fbdef5ce04847c81122c398395febbf1c|
|witnesses|685d64809ded9a7adf4cf0f029461816263a487d2af35494f650e112097f9aee|

Keep all 2315 records open (1692 capabilities, 394 replacements, 61
deferred, 110 service and 58 CLI differences), 1375 frozen IDs, 292
frozen CLI and 301 historical CLI identities. Preserve 46 exact, one
parent and 11 absent joins, 1514 scenario occurrences over 912 references,
1585 targets and both canonical relations. Keep obligations, eight parity
partitions, triage, frozen, dispatch, service, deferred, replacements
and findings identical. Preserve the provider save gap, ask race,
installed client, shutdown and Gather obligations.

## Regression controls and acceptance

Only the two Python files and discrepancy report above need implementation
edits. Leave this design as the review record. In
scripts/migration/test_audit_ledger.py:232–246 retain the old literal
scan bound and named/projected checks, assert 140 literal rows, the
151/149 prefix and 159/157 total. Independently assert the exact suffix,
projected ordinals and 119 + 40 join. Retain every existing test including
the report positive copy and negative mutations. Use fresh in-memory
Sources overrides with one verified edit per case. Require clean success
first, then a specific structural or witness failure before compare_report.

* Remove an appended row, remove its enum and join as well in a separate
  coordinated deletion, insert a fresh keyed operation, and truncate the
  join or advance JOIN_FIRST while dropping its first row. Require exact
  population or join failures. Swap two old enum members before 119 and
  separately swap client members with matching JOIN_ROWS. Require prefix
  or suffix failure even at constant size. Change a suffix symbol and its
  op/key together without changing ID. Reject it.
* Reverse catalog rows, change the projection offset, widen private scope,
  drop inventory Writes_Store, drop status Network, grant list Profile_Write
  or change one syntax operand. Require projection or named descriptor
  failure. Keep the original duplicate-ID diagnostic.
* Redirect a root exit or change its argv slice, route key list to inspect,
  swap each client case to a different Verb, redirect execute's status
  to enroll, change the selected-name assignment and force a remote
  wrapper into its local path. Require failure at the affected route.
  A mutation leaving the right literal in help or a comment must fail.
  Check both worker usage spellings retain no success and no status alias.
* Remove the equals-form cursor check, change ordinary parse refusal and
  bypass client refusal separately. Require stale cursor-serve or
  cursor-entry. Assert D43's candidate has no successful branch or positive
  evidence, D48 retains the original direct assertions and both serve
  spans, and all eight new reverse entries remain unmatched and open.
  These tests expose cases where the old extractor permits wrong content
  or only a later generic digest comparison notices it.

On the sealed implementation commit run once in the foreground with
inherited internal roots, ODIN_CHECK_RELEASE unset, runner-private HOME
and no live credentials, providers or UI.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:migration-ledger verify:discovery verify:cli-matrix verify:operation-check verify:check-modes
```

Require all five exits zero with complete logs and no skipped tasks.
Inspect the keyed audit.json, commit, raw inputs, repeat read, mutation
results and printed artifact hash against this review. No exploratory
full suite. The coordinator owns --all at integration. The current
vendor/raven pin is 15dfed5a8bc4a1f932357a1de2b3c5ca445a7133.
If the parallel e76cd54 pin lands, coordinate a fresh integrated input
comparison including mise.toml, task bindings and all changed evidence.
Any further drift requires review before updating a cell. No pin, setup,
shared catalog, product, fixture, proof or gate changes in this slice.
