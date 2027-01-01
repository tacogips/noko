# Current ledger witnesses before D55

## Decision and evidence boundary

Use three separate trees.

* A is `b266b29db3415919c98c4030669cabe4809c1fe3`, the last approved reconstruction (supplied ldbase124).
* B is `483c829eac065eacf11881d90890f2f69a392d75`. The supplied stop at cursor-entry occurs inside special_cli during reconciliation, before report comparison. It says nothing about later checks.
* C is `b34a2dedbfe7b1716328b313cfcda3a8740de2ec`, parent B. Treat its three production files below as the prospective prod.diff, separately from later test and CLI work. Do not land it as part of a ledger fix.

This is a static comparison of tracked Git objects, declarations and line bytes. The supplied outcomes are premises. No audit execution, new gate verdict or independently inspected run log is claimed. Reconcile B first. Review a second delta only on composition with C. A report refresh has no authority to accept a product change.

A and B share these 100644 blobs under scripts/migration and docs/migration respectively. C preserves them too.

| File | Git blob |
| --- | --- |
| audit_ledger.py | `16cd6a7a8263bc9ad6ddc7344424586c4f094f5e` |
| test_audit_ledger.py | `60a7d6137afa39a18ecf1f338cc9e492a56fac37` |
| noko-p3-ledger-discrepancies.md | `98d2797a47248d5cc12ad682c29644f85cb38524` |

The invariant is equality of the complete prior reconstruction after exactly the independently reviewed substitutions below. Invert those substitutions and recover the prior bytes. Require unique paths, declarations, keys and replacements. A stale location with a freshly computed digest is still wrong. Use the same separation of raw files, citations and report groups as [the dispatch reconciliation](reconcile-dispatch-inputs.md) and [registry review](registry-ledger-review.md).

## B repair

Keep the frozen Python record `LineWitness(path: str, first: int, last: int, sha: str, claim: str)`. Sources owns the complete UTF-8 text per path. `Sources.span(path, first, last) -> str` uses one-based inclusive splitlines with endings retained and the first 16 hex digits of SHA-256. `witness(sources, spec) -> str` requires the pinned suffix and returns the same claim plus location. Never strip tabs, final LF or blank lines. Keep the independent test literal, without deriving it from the declaration.

In odin/webcli/webcli_darwin.odin the following are the actual byte projections.

| Subject | Lines | Bytes | SHA-256 |
| --- | --- | ---: | --- |
| A and B cursor-serve | 173–187 | 670 | `6bae7dff183bda88b71a47e430b75eb24aa7e1085c72c63178a05ce35c3383c9` |
| A cursor-entry | 703–711 | 390 | `1fe7540b8f2401cdd3e9476481cea1c92bf259362f7acbf04d4ff4d640b00cc1` |
| B at stale coordinates | 703–711 | 330 | `97a42b857b8a0e43c04dc4e09234b4d60bef27138e98f7eef1438f3dc140c939` |
| B cursor-entry | 712–724 | 581 | `b122d72e19332a9cf147ac0b6cba94277f9ed9760bad31440a9c88a481e9de7b` |

The old location now covers probe errors through the entry comment. The browser_document helper adds eight lines and the browser argument adds one. A 703–709 = B 712–718 and A 710–711 = B 723–724 byte for byte. The 191 bytes at B 719–722 (`ebc6033a6608a645`) are substantive. A uniform +9 would end inside this branch and lose the ordinary refusal. Concatenation with the insertion removed reproduces A only as a cross-check. Cite the entire contiguous B block.

main.odin:414–415 dispatches serve to `process_main :: proc(tail: []string) -> int` after removing the root. It ignores SIGPIPE, checks the client selector first, then the new --account-console selector. Each excludes quota requests and checks the full tail before slicing or calling client_main or account_main. Otherwise `parse :: proc(tail: []string) -> (request: Request, message: string)` checks quota first, then `client_before_snapshot :: proc(tail: []string) -> bool` before ordinary help, probe or host. It detects the exact token and the 18-byte equals prefix anywhere. report at 494–499 attempts the diagnostic on stderr and returns 2 here. Preserve quota_darwin.odin:29–85 and its distinct help and errors. Do not generalize the diagnostic to quota. Account options borrow argv through synchronous serve, browser bytes are immutable compiled storage. No new execution, allocation or owner belongs to the audit.

Only these evidence edits are justified on B before the report cells.

1. At audit_ledger.py:1249 substitute `712, 724, 'b122d72e19332a9c'` for `703, 711, '1fe7540b8f2401cd'` once. Keep the path, claim, key, ordering and cursor-serve.
2. At test_audit_ledger.py:621 replace only the suffix `703–711 #1fe7540b8f2401cd` with `712–724 #b122d72e19332a9c`. Keep the two ordered handler assertions, empty task candidates and open results.
3. At :583–585 the old mutation needle now matches **twice**, B 716 and 720. edited_sources at :265–272 correctly requires exactly one. Preserve the client mutant and add a separate account subcase in that same tuple loop. Use the following two exact old strings (Python escapes), each with its own new string identical except for replacing `if client_before_snapshot(tail)` by `if false`. Keep the existing claim and stale-witness exception for each.

```text
if client_before_snapshot(tail) {return report(BEFORE_SNAPSHOT_ERROR, 2)}\n\t\treturn client_main(tail[1:])
if client_before_snapshot(tail) {return report(BEFORE_SNAPSHOT_ERROR, 2)}\n\t\treturn account_main(tail[1:])
```

   Require one changed guard per fresh override, other guard and both exits intact. Keep the unique equals-form deletion at 178 and usage 2→1 at 724. A setup count error cannot count as rejection. No global replacement, occurrence index, relaxed helper, duplicate witness, product reordering or audit algorithm change.

The primary D48 route remains main:640–641 before 667, lifecycle selection and dispatch, direct definition parsing and run_versions. It rejects empty, slash, backslash or double-dot cursors, resolves Listed, reports SNAPSHOT_NOT_FOUND with 2 on miss and pages exclusively. tests/definition_cli/check.py:180–184 covers limit one after 3, empty after 1 and missing/malformed refusals. Preserve catalog separation. Only the flagged difference uses both serve witnesses. Its parent cli:workflow versions at line 189 uses CURSOR_SOURCES alone.

## Full witness inventory

A locations and SHA-256 prefixes below are also the B and C requirements except cursor-entry as replaced above. All 48 declarations cover 28 paths. Only webcli_darwin.odin and tests/help_guides/check.py change between A and B among these paths. The latter changes controls from 305 onward, preserving the provider add/update expectation at 70. It adds exact clean, survivor and seeded failure state checks alongside counts. Keep it in whole-file inputs.

| Path | Key, lines and prefix |
| --- | --- |
| odin/cmd/noko/snapshot_cli_darwin.odin | snapshot-host 136–152 `45634e08fa6a1d25` |
| tests/model_list/check.py | model-ok 279–284 `34b59aef511f3528` |
| odin/guides/text/model.md | model-guide 9–11 `d582f59694a65998` |
| odin/guides/text/hook.md | hook-guide 7–13 `f07be41a65a923eb` |
| tests/agenthook/check.py | hook-refuse 188–198 `bc8f94e2dba7d8c7`, hook-ok 157–158 `1f3350f1a202dec6`, hook-expect 119–121 `ccaed8a7dcb199f3` |
| tests/data_steps/check.py | gather-case 245–258 `45da07c10de47662` |
| odin/datastep/gather_test.odin | gather-unit 33–60 `70007bcf5f20253d` |
| tests/worker_settings/worker_settings_test.odin | worker-drain 251–276 `c53ff2ac41c7a1dd` |
| odin/cmd/noko/lifecycle_darwin.odin | cursor-selected 27–38 `bebce0298c928679`, cursor-dispatch 42–50 `b076dd2c0e002517` |
| odin/definitioncli/parse.odin | cursor-option 109–124 `c7f04eb2f0a26e1f`, cursor-token 68–71 `7e57a0daaf1f9b5a` |
| odin/cmd/noko/definition_cli_darwin.odin | cursor-parse 989–997 `c1b08b80d7caf7d4`, cursor-run 595–621 `eb67ddc3129dd595` |
| odin/webcli/webcli_darwin.odin | cursor-serve 173–187 `6bae7dff183bda88`, cursor-entry 703–711 `1fe7540b8f2401cd` |
| tests/definition_cli/check.py | cursor-page 180–181 `3da5673cd74a1707`, cursor-refuse 182–184 `d8ca21b388b918b2` |
| odin/cmd/noko/graphql_darwin.odin | graph-select 57–70 `491017239667a251`, graph-run 151–174 `503c33d8244bdf7d` |
| tests/graphql_document/check.py | graph-ok 647–654 `8b503c26b9b042ef`, graph-refuse 438–455 `77b350071f6561d9`, schema-ok 656–659 `59e0224253ddf042`, schema-output 532–543 `ad1cbbb656e7123b`, snapshot-argv 458–470 `f75edd8a60207f2a` |
| odin/sessionsnapshot/sessionsnapshot.odin | snapshot-select 25–31 `237555b6955ba55e` |
| tests/graphql_session_manager/e2e.py | snapshot-ok 505–515 `1150a518706c93e3`, snapshot-refuse 516–523 `faa7211fed2b86d4` |
| tests/session_activity/check.py | health-ok 134–145 `4ea1c99729945e81`, progress-ok 146–154 `8f709867f163ce17`, report-text 156–161 `23d915ab87b1214f` |
| odin/cmd/noko/activity_cli_darwin.odin | report-run 204–218 `7027075b2c030892`, report-handler 220–247 `2847500484cee3ed` |
| odin/hookcli/host_darwin.odin | hook-run 117–122 `73f96645dfc0844c` |
| odin/hookcli/hookcli.odin | hook-parse 30–43 `9ea6b381bba2aae0` |
| odin/agenthook/agenthook.odin | hook-vendor 155–167 `3fd40efab982c24d` |
| odin/cmd/noko/model_cli_darwin.odin | model-parse 41–46 `0b976f97eada4e83`, model-main 104–112 `af7e56c99c94e2e5`, model-show 152–168 `ccfbc3c6420d3755` |
| tests/default_root/cli_check.py | model-refuse 143–143 `66f99931d62f3976` |
| odin/cmd/noko/providers_cli_darwin.odin | provider-parse 101–113 `4dd7b3d925cdfcfc`, provider-main 397–403 `f83884f2988114d1` |
| tests/help_guides/check.py | provider-help 70–70 `11174efc7f099330` |
| tests/providers/check.py | provider-state 183–200 `f7b434961d78d9a3`, provider-race 685–716 `34ec46537cd887ac` |
| odin/workerhost/cli_darwin.odin | worker-parse 425–439 `3ca70bfc86b1738b` |

Keep graphql/gql snapshot selection before health/progress before generic document handling (main:312,428,432). The malformed execute tests do not supply a document-specific refusal. Keep intake before vendor hook (386,388), provider and model roots (406,411), distinct show success and unknown-ID failure, worker inspect distinct from bare/status usage and both service candidate sets. Provider save remains absent with alternatives only. No hook, worker, provider, model or GraphQL spelling is inferred from discovery alone.

## Other fixed inputs and selector reach

The following 38 literal span guards are identical across A, B and C. These include the eight managed descriptors and the scoped procedure bodies selected by check_procedure. Retain their exact contracts and unique token matches.

| Path | Inclusive lines and prefix |
| --- | --- |
| odin/operator/operator.odin | 1363–1369 `eb9bc3bd0003ce53`, 1370–1377 `e377927c4c804f6e`, 1378–1385 `8de45433f12288a2`, 1386–1393 `37fc7f7d5d4f1a58`, 1394–1401 `843888d331a5c708`, 1402–1409 `db76f451eeb9457c`, 1410–1417 `19aecc6d2e24f2a0`, 1418–1425 `213f0bbffc6b2fe6`, 1436–1451 `5a0c88d759d1d324`, 1430–1430 `384093ef9a8a1954`, 1467–1471 `1ec49dff8f9446bc`, 1477–1503 `9db1d70871a4f7a1` |
| odin/connectors/googleservice/spec/spec.odin | 85–86 `9311d34ca7ce1d20` |
| odin/operator/family_googleservice.odin | 165–208 `badaa14a80750546`, 123–130 `5d6430039928d7d2`, 137–148 `8208958da10686fc` |
| odin/operator/connector_routes.odin | 7–7 `e425b6257303a4ec`, 12–15 `0bfa8e23a20afca9` |
| odin/connectors/catalog/catalog.odin | 116–117 `0f0e4dd04971e7fb` |
| odin/cmd/noko/service_main.odin | 13–91 `1f239d68c4cd9f0c` |
| odin/cmd/noko/service_child_darwin.odin | 27–36 `2772e3c79a24eec7` |
| odin/cmd/noko/storage_s3_serve_darwin.odin | 21–43 `8ea30e42388964e3` |
| odin/cmd/noko/service_key_darwin.odin | 129–155 `4ae948f6da6b0928`, 223–269 `6e574b11c73a69ba` |
| odin/cmd/noko/service_key_inventory_darwin.odin | 72–90 `1aea906c819df347`, 94–98 `1451c24248e26351` |
| odin/webcli/client_darwin.odin | 41–78 `5cb813a78f84a608` |
| odin/serviceclient/selection.odin | 150–189 `e4d9d489fac0214e` |
| odin/serviceclient/client_darwin.odin | 153–208 `73785b6db7a8fa2a`, 332–391 `8953616a68a6fb81`, 395–412 `6c5cf75ad9d9fbc6`, 511–536 `c5de77d6d4f8e838` |
| odin/workerhost/lease_cli_darwin.odin | 53–58 `24f1b367e912b4e5`, 436–451 `6c3bcda346c6a6eb`, 456–457 `2181f6f7e77203cb`, 462–463 `97e4350a73cae7fb`, 468–469 `468644d772019f95`, 474–475 `031086d9140c0a30` |

Keep the 151-entry prefix digest, syntax overlays, ordinal projections, named rows, effects, permissions, JSON and grant checks. production_registry_join_test.odin still binds 119 plus 40 rows ending at 158, then the independent 22 Google entries give 181 unique operations. Preserve all 152 ordered exits in odin/cmd/noko/main.odin (blob `334b5d526290870b6107732cf66dd548da1599dd`), private desktop/supervisor 3/4, serve 37, worker 51, S3 listener before ordinary 127/128 and service 141. The webdispatch registry below has a different owner.

For selector reach, compare the historical CLI keys and both difference classes against strict route-prefix-plus-space matches. Follow predicates and exit calls through local and in-tree imports, entry procedure and its direct calls only. Compare matching final-word comparisons and case labels by symbol, file, line, raw line hash and stable order. definitions scans all immediate *.odin siblings except stems ending _test or _replay, regardless of build tags. It does not recurse into every import or loaded asset. Static projection gives 38 relevant exits, 50 package directories and 942 sibling paths at B. Including explicit sources, 21 bound documents and mise.toml predicts 994→996 raw checkout entries. Treat these as predictions pending the full map comparison.

* The changed cmd/noko siblings and runhost/x contribute bytes through package enumeration, with no selected literal change. Check both old and new declarations against the call set, including new helper names. In particular the connector family additions do not create main routes. The test-tagged events_reply_fixture_darwin still counts by filename.
* Voice listen/devices reach prepare_process (70→71), emit_error (81→82), emit_output (76→77) and run_platform (778→829) in the changed helper. None selects either leaf. The helper argv literal is outside those bodies.
* Serve reaches account_main as a new direct call. No historical leaf matches it or the new --account-console comparison. parse_account and browser_document are beyond the second hop here. Preserve parse 191–194 status, health, overview and graphql, client_main 50 list (`e241262ac383859e`) and 54 status. Pairing list stays a candidate only, with no mint/revoke inference. No shifted probe or host line carries a matching candidate.
* No change to bound ledgers, plans, assignments, eight parity partitions or service.md:3–9. Keep DESIGN_BASE, Rust PIN, all pinned difference_refs, source-qualified targets, test resolution, service 903/1162 and separate subsequent notes 905/969 and 1171/1221. The design itself is outside the enumerated sources.

## A to B whole-file delta

Predicted raw delta is 14 modifications including mise.toml and two additions, no removals. The baseline omits only mise.toml from checkout, retaining it in the artifact and audit_inputs. Keep ordered test/verify literal candidates, aggregate membership and dependencies. The 16 nonempty witness lists include the five gather-unit tasks. Both cursor handler task lists remain empty. No task binding change is predicted.

The nonempty lists use the following verify tasks, all aggregate members. Keep the remaining 32 lists empty. A literal candidate records no run result.

| Witness keys | Task suffixes in order |
| --- | --- |
| cursor-page, cursor-refuse | workflow-definition-cli |
| gather-case | data-steps |
| gather-unit | data-steps, dynamic-fanout, git-steps, plugin-steps, workflow-calls |
| graph-ok, graph-refuse, schema-ok, schema-output, snapshot-argv | graphql-document |
| health-ok, progress-ok, report-text | session-activity |
| model-ok | model-list |
| provider-help | help-guides |
| provider-state, provider-race | providers |

| Files under odin unless indicated | Meaning of changed bytes |
| --- | --- |
| cmd/noko/calendar_workflow and sheets_workflow | Synchronous injected opener, dispatcher-owned stationary token and API clients, production host lists retained. |
| cmd/noko/connector_documentocr and docs_workflow | Dedicated single and paired fixture peers, checked setup and cleanup, regular client opens outside fixtures. |
| cmd/noko/connector_googlemarketing | Adds offline prepare-login packet check/create and help, separate from login. |
| cmd/noko/connector_tiktokbusiness and tiktokbusiness_workflow | Separate login from preview provisioning. Require an active writer before preview journal/key creation and pass the preview account. |
| cmd/noko/events_reply_fixture and events_reply_worker | Test tag and relocation of conditional TLS fixture setup to the worker with test cuts. |
| runhost/x | Paired preview/launch commitment checks and escaped JSON summary braces. |
| voice/helper | Stop and close handling, helper identity publication after checks, process ownership and output probes. |
| webcli/account, browser_asset and webcli | Account grammar, compiled CSP constants and document, plus the entry change above. HTML and _test siblings are outside this scan. |
| tests/help_guides/check.py and mise.toml | Stronger named test controls, changed task graph and account test selection. Recheck bindings independently of raw-byte exclusion. |

Each pair below gives the old and new 100644 Git blob, byte length and complete SHA-256. Absence is from tree membership. Require exact paths and modes even in a sparse checkout.

```text
odin/cmd/noko/calendar_workflow_darwin.odin
  - 1f0c0ec3ca0a7602ea5c7c0fd0072937501f4700 16217 5111ac66136266aa9ec5b563c0093b658ba0fff95585da937aed5de34ca65e13
  + 4fc877f1bf2b93e5fca32856c08042f574260b62 16640 3e91c42556c1abfeea3fd1159dfbb0c9906d7bd586b51cd380c5e25263835c57
odin/cmd/noko/connector_documentocr_darwin.odin
  - e93eab055a1236be3e0ad70462f957b6e00062bd 30609 4d6add89940472d99e50e7f7ac50d9d924d967b3a0918b32cbc74d1f8fde9f50
  + 1ef821d81bd230ac18320bb77c6b83c1803d3cd4 31100 52799b2210d3c17e89a32f6af57a7902d07d73787dfb4d2c80a9a6b5dd2fd586
odin/cmd/noko/connector_googlemarketing_darwin.odin
  - 754e3eb72f7b72d28597cf74f03b3c97dd7f7251 6085 bcb6f6dd73ccdf3e1a059cc910ac0fe7a73dc9f4f1fa4e33ddbbd4a4d8d43c46
  + 605813d835c02f44c65c016e9d445644bb96ae89 9041 e2e48c3cd2ddfbad6eb3a109185cea286592487e4df8fe7a5611d6386e26da4a
odin/cmd/noko/connector_tiktokbusiness_darwin.odin
  - de4d95d2dc3087839fa503ae780268f6b49c1b5c 11865 2153291d6657097e8e6473bc2e22527ee72aa85363f6224803a5ffdf566319df
  + 1350f265ca7701a9261bf71db251a7de130f8e14 12282 040d4d1f910ef2711ed7a195d70d36a0961899adac8efc83ecd72a7ad2c66b4e
odin/cmd/noko/docs_workflow_darwin.odin
  - 43eb917c241762f7bbd632749e2fa36361d46ae2 15302 1038e98f4caeac6f9074a1524bf7a1a3e927db0903ed60800a911b9f6ecf8e45
  + f343572e611c372d37dae5f3eafcdf3f4cef61f8 15902 594e17edd40cdcd0f4dc0166fd7cb676ae4b872639bf7ea2035fc84c0b43b271
odin/cmd/noko/events_reply_fixture_darwin.odin
  - 786be7a9c4c4a6b153add167f8bac60184cf547c 3670 32272b54dadd51e961527f96d947a720f997eaf84e1a513d869ba55327e07d1f
  + 1cba7cefd6c1457ce098cfc7b2c850a46839fb26 2742 14d56f4db9dec108b7e76ad6fbb88812070f123ff7991c48e59574fd55f3e110
odin/cmd/noko/events_reply_worker_darwin.odin
  - 3e1630868a762ee5da18ba004f0f613d0a851e5f 8683 5ec80e989a16a0592e13f496739a89a1247894c2337ba8e9ddcc438dbdc48411
  + af03e411df2b26d450592f38f2b00f455ac6fe74 9803 4090daf683dd19dfc8f15f05d90d051aafbd3bf64fc0c567427ab01bcec24664
odin/cmd/noko/sheets_workflow_darwin.odin
  - 4b9e90d2fdd3559ef8771f8e47a8a777ee0f8a22 11344 60c89ffe5b4a58fbc0e38d672941c502f52e5f421c4e0a915626d635124a1d5c
  + c920a4189b9a5209ec654f327be643d392a30d2b 11418 c3f187b915fd24dff6cb76c24ea3ea3e5f5529dc900e104213a4e4924f91aa52
odin/cmd/noko/tiktokbusiness_workflow_darwin.odin
  - bf9a64724183b0fdc4814b5c4c4c862f5ef99a61 6645 823b93e88f81e5f6d92bbf884c9f008fda9af57829f34edb2e29efe1eb947ada
  + ee3c01272fa65f72cc5939f51eaa5c968782091f 6721 14f29bd644fa78ded0d461697eef1fe9c0f18d075a2de86b06ee1500e220dc4b
odin/runhost/x_darwin.odin
  - 9f357f38b041fd187dbcfc416aca505a6034df1b 10598 3ea065b7fa934b028716c0e60e8f7bbe663005864326d15830e28f2191241454
  + 9075f072a961b708549b13af556e5cb5dca9f8a3 11177 f866e39595f3ab831e86b292543882faa2bab646adf09b1e1132a26aa5cf7b17
odin/voice/helper_darwin.odin
  - 4d4f0151c8e55d132f344d7e2047dc467c3540d3 25824 9aa4e926c7dc478acb391b580316a4d7aad3b84829d4105d1f9cd6a263803aeb
  + 745d9da075f0484e920c2567e53038ff67a93058 27860 16e277634883f44ec94af2fd2542f7db6484b85c80f75e0c2f5f56dd88dbe52b
odin/webcli/account_darwin.odin
  - absent
  + fc878f207e264cb9a4085b5e83e26cc4b5b08ed6 2231 04c05ab3a78c0d5db7cffb18f6083a858ccac1adab6d3c358762670dc31e9297
odin/webcli/browser_asset_darwin.odin
  - absent
  + 9d14de0772c8efeae782ae02ae24592364d35a09 548 c01e86f3238defd5d558a717e1aa1a106037a2753d8483fe47e72f13826e60ce
odin/webcli/webcli_darwin.odin
  - 670d91a19f10f0cba36e48b42ae14130190727f6 31365 3a1a60bf93ed56bea34e54cf691816b8240f445594dcfd9feab22261a31c3aac
  + de26cbcb126271486c5053f7bc8cb62e8dddafb0 31910 7abe43cb84b81213cf00e3ca22f7fdcb05e55fdcb5799afc5fb7efad2f0aa82f
tests/help_guides/check.py
  - b095ef8a294ea55832ff9fb608f0b7f4e43c1bac 21220 a7ff472ca1c5a8b89b493ca9e02279c8aadf2f2d2092eaa66dad6213bb00eeb2
  + 096ed6cf27458089bbff7d7b7e393d0194ffc33a 22465 bda31db95b4e9c893bd27477982ab12631925523f2e95c2e07dfe7dd76c4e412
mise.toml
  - 21775f1a79ddb60ae7eca384a2937cf07e84e90d 519575 750816846aeac136f43e42dcf531b4875056efd09569cd00d4187a4de8e9ee9d
  + 0569c9360ff0f56ee5b7e5a46e83ef84426707d5 522021 4667b1ed7a535b9cc6ed2fcf8b5466f5de3cf2dc97e6d0512a253ad6ca63fd77
```

## C and later composition

C changes exactly these three files against B. Keep the provider gitlink at the independently reviewed F revision `5d798bf55b7e1a75a92e1d21e7cb6690c3e83d3f` for this comparison. Do not repeat provider adoption.

```text
odin/webdispatch/registry.odin
  - 5bb8692f7ea1a2bb9e07d40523a9db60a9945649 7378 c0f2a872d3c31a3fea93b14eb09d2a19187a7c61a5553b8b4aad548ea71e428f
  + a3bb0d3ac420d9cdcb9ce63f7ad102b3caad6261 7894 7b097692fb777563c12c7e6111a238dfd116863f60b4f22dea98a8567036a0e8
odin/webdispatch/dispatch.odin
  - feede9f164563eb89fb327ca4b2bf6dd50543f5a 9386 092d09ec9c6a2fd7d2481a9f52a8ff84b2fcca41e2b0b4757f53faa734ef1e06
  + 4f858453fa617a9f365c8f3a405a2c421f16cccd 9424 a3b0e93d21196a30454aae333092bfb8f44b066763a00e3ac892bb670fb319e9
odin/cmd/noko/web_sessions_darwin.odin
  - 477687a5982cf83edd91fcbf97cac5c2400fb879 20741 aa87ca79a337e747f2085c68eeac6128268bba1826d2ab8c77a155fd95f3b55f
  + b52c6b2ce47233611880f41bd4b13a30f705292e 21194 3715d739cbf64e756dbe6e4de34e11d0c75fa72cd3ebd478b40c64081b048eb8
```

At audit_ledger.py:2048–2051, capability_consumer constructs live spans without a LineWitness suffix check. A syntactically valid range can silently cite the wrong handler. The table uses paths under odin/webdispatch.

| Citation | Lines | Bytes | SHA-256 prefix |
| --- | --- | ---: | --- |
| registry.odin A/B | 198–229 | 1200 | `d2a9914fba8be3ee` |
| registry.odin C stale, reject | 198–229 | 1177 | `ebc144e66c4163b8` |
| registry.odin C corresponding | 205–241 | 1379 | `d65b8de478e58ded` |
| dispatch.odin all | 168–192 | 1162 | `0a3fac3cb5a25ed7` |
| dispatch_test.odin positive all | 122–137 | 697 | `eb665c7717e3e430` |
| dispatch_test.odin refusal all | 162–180 | 1024 | `8dd9db3863ad221d` |

Only when C is present change the first handler's two integers to **205, 241**. Seven earlier lines come from Root, Register_Error, Dispatcher and check. B 198–215 equals C 205–222, B 216–229 equals C 228–241. Removing C 223–227 recovers the exact prior span. These five lines copy optional rules into the dispatcher. The stale window begins in widest and misses the schema. Preserve register through the mutations schema row. Do not shorten to 205–236 or expand to the mount call at 243, which replaces B 231 outside the old evidence.

dispatch_authorize and the opening of dispatch_resolve still check live ownership, canonical field, grants, admission and mutation count. Both changed engine calls at 230 and 240 lie outside that range. Keep the positive alias/skip three-read assertion and the original refusal **cases**. The actual no-spend assertions at 185–195 are outside that citation. Preserve them in execution. No gratuitous range expansion.

Keep [wire policy](descendant-wire-policy.md) and [provider revision](descendant-provider-revision.md) in full. `register :: proc(d: ^Dispatcher, domain: Domain) -> Register_Error` checks the enclosing Query and canonical name before committing `Root.result_depth: Maybe(gql.Root_Result_Depth)`. At most one per query fits the fixed 48 entries. `mount :: proc(d: ^Dispatcher) -> gql.Config_Error` mounts the used slice via mount_with_result_depths and publishes the Result_Depth_Server only on success. `execute :: proc(d: ^Dispatcher, admission: Admission, body: []u8, allocator: mem.Allocator) -> (response: gql.Response, ok: bool)` uses execute_json_with_result_depths for sizing and writing. Preserve active request cleanup, discard sizing output before writing and return caller-owned replies with original allocator. Keep the host stationary, schema, rule strings and callbacks valid until close, synchronous borrowed body and principal, no extra rule owner.

Only web_sessions_init in cmd/noko/web_sessions_darwin.odin supplies the sessionProgress/includeChildren rule. Keep JSON!, Boolean! default false, coerced true only, raw field depth max(ordinary, 2 × 64 + 3), ordinary 12, hard 256, unchanged input and shared budgets, grants and one slot for confirmed session plus tree at 1000. No direct CLI grammar change. D55's report-run and report-handler select a separate one-shot confirmed query. progress-ok and report-text check both JSON aliases and the cited text subset, snapshot-argv remains the bad-operand candidate. These cannot attest the descendant HTTP result.

### Subsequent test and process inputs

* Already present at B are publicsessions_test.odin `6cb672aa366d599df5b19eeecf1fa02ead2841a5`, runhost/session_views_darwin_test.odin `fc1ee831565e7e12e4a5b9bab1dae17ba9e51248` and tests/graphql_public_sessions/check.py `f3feb4e1109ce12cf3d7cfb356621aba3f3b5dd2`. Do not reapply either lower vector.
* Preserve the complete 215-line, 8699-byte dispatch_test.odin blob `261e0e5f2fd61b9a5f314904600bc6316a785891` as prefix (SHA-256 `34cb762a056ce85c5817c3109d3e36cc397c7a44d4460dae62d142337a3f27ef`). Append webdispatch_result_depth_is_field_local once. This explicitly read test changes inputs despite the selector exclusion. No citation or capability change from the append.
* Preserve the 234-line, 7868-byte cmd/noko/web_sessions_darwin_test.odin blob `b9255f7e763205d2bdc7d995dae0a236b39e82b9` as prefix. Append web_sessions_descendant_wire_policy once. It is excluded. Under separate custody retain literal public sessions 7/4/5/4→7/4/5/5 and dispatch 5/1/1/5→6/1/1/5 (tests/graphql_dispatch/check.py starts at `2ff80d7b88b784300d41e1ba0d06119a6f228bd8`). Neither inventory is a ledger input.
* tests/graphql_public_sessions/cli.py is still the 282-line policy preimage `795126913ff7e33d655fbaf6d5dd57ad52b9f53f042c70e46c9c5ac1c22b0178` (SHA-256). The separately held 1056-line candidate is specified as `8bc9971bf94d57d662355260099265b36fa45dec7ff338cb8542482e9f1fc2fa`. Require independent comparison and release of the hold before use. Neither this file nor tests/graphql_dispatch/cli.py supplies progress-ok. No ledger edit for them. Future append bytes and combined digests remain unresolved until presented and reviewed.

## Report projection and acceptance

| Stage | Permitted difference from preceding reviewed report |
| --- | --- |
| A→B with cursor repair | inputs as inventoried, witnesses only cursor-entry first/last/sha256_prefix, cli-differences only D48 current.handlers final citation |
| Repaired B→C with registry repair | inputs for three production files, capabilities only subsystem:RielaGraphQL current.handlers[0] |
| Reviewed test appends and process changes after C | inputs for dispatch_test.odin only, subject to exact prefix and complete source comparison |

No scenario copies handler strings. Preserve ordered assertion candidates, links, missing lists and next checks. Require equality for counts, deferred, dispatch, frozen, obligations, operator, parity, replacements, reverse, service, triage and findings throughout. The report prefix before the table must still hash to `f57e83d3b507d4b870f34424b690b1a4805f5fbd7d601dcad2bed9042fbd63cd`. Preserve every byte outside the specifically approved digest values.

A's inputs start at `b21b86283adf5f9f4a251a05319d3cdfcb941feb5972ee9de45eb22340b0ffbd`, cli-differences at `b80b56b8f866707196474d6eaafc712b3ea77c67370578edee1a71ed172bbed3`, capabilities at `4b7ac67432a8e94a64f5e1b68745390127c2bd90b2d133185b523415815d29ea`. Independent projection of the 48 literal witness records with ordered task candidates, compact sorted UTF-8 JSON and one final LF gives A `d46548a552bb365be78efc0f3a125c4ffd1f8f1c5264a463b59d4bc8db6dfe0e` and B `31e4bdc64bf09a2ba8e1c3cf684f918bb429723bbe184bc62fe7ec060e371826`. Other after-digests require the complete keyed data. Do not learn them from a failing comparison.

1. Coordinator and independent reviewer bind the complete A artifact, successful terminal status and log to A. Compare full clean trees, physical bytes and index against the intended stage, including sparse paths. Reject missing preimages, ambiguous matches, unexpected changes or partial artifacts. From A project only the named raw map substitutions (full content SHA-256), ordered fields and spans above. Recompute each group independently including unchanged Rust inputs and exclusion of mise.toml only from baseline checkout. Compare forward and inverse with the exact candidate before approving any cell. Check commit and six audit_inputs separately, including the changed declaration, test and report bytes. Reject duplicate rows, reordered groups, changed prose, synthetic data or any unexplained difference. Stop for new review if inputs drift. Never regenerate the table wholesale.
2. Keep verify:migration-ledger unchanged. Require all 31 existing methods, both targeted guard mutations, positive copy and all refusal controls including stale/omitted findings, aliases, suffixes, route priority, false pass, wrong join and reverse substitutions. Require exact round trip, validate_results, compare_report, repeat-equal independent reads and atomic commit-bound audit.json with path and SHA-256. Require the original stale location and any partial replacement to fail. No weakening of tests, audit, scheduling, validation or historical data.
3. Coordinator retains verify:operation-check, verify:check-modes, verify:workflow-definition-cli, local web and account refusals, verify:browser-launch, verify:help-guides and affected consumer gates. Keep verify:session-activity, verify:graphql-document, verify:graphql-public-dispatch and verify:graphql-public-sessions, all importer, package, build reuse, safety, browser and installed checks from both designs. Retain all proofs, refutations, native replay, allocation, mutation, bounds and failure controls. In particular keep 4/5 and 64/65 edges, direct 164/165, 256/257 scan and recovery, exact framing, restart, both modes as prescribed and isolated synthetic fixtures. Keep final integration, full suite and release gates separate. Record exact checked commit, tool and mode, complete foreground log paths and final exits. Missing, timed-out or partial evidence leaves acceptance open.
4. No new machine or exact algorithm is introduced. Only a genuinely new machine needs an additional reviewed Quint invariant, simulation, model check and production replay. Only a new exact algorithm needs an additional reviewed Lean theorem, proof and controls.

Freshness leaves all 2,315 records open (1,692 capabilities, 394 replacements, 61 deferred, 110 service, 58 differences), including 301 CLI identities, 46 exact joins, one parent and 11 absent. Preserve the original scenario and target relations, D48, D55 and Q1, provider spelling, ask races, installed lifecycle and input, server custody and Gather recovery. Neither a matching artifact nor a mounted result closes migration parity.
