# Rejoin the reviewed public workflow

## Baseline and decision

H is 771dab176d7b599e099922d73a8ef29181a63d4c. P is c1f0fc2c7293744b1db3946e17750b60a1bc5282. Git reports their common base as 48738602d5a56bf45b636e5bc152a8b6ea83f1d0. T below denotes the simulated tree, including markers. Line references use the indicated revision. No earlier local design, review findings or early evidence were present. Preserve P's [reviewed design](public-workflow.md), including its negative cases and proof obligations. No dependency pin changes.

The reproduced failure is a source integration conflict. Git correctly refused all seven automatic resolutions. No product suite was run against a partially merged tree. The complete foreground probe log is embedded in `docs/migration/rejoin-public-workflow.md#baseline-and-decision`.

```text
$ git merge-tree --write-tree --name-only HEAD c1f0fc2c7293744b1db3946e17750b60a1bc5282
5611971011da9e4f5b53962d759b60c7645eeae8
mise.toml
odin/connectors/transport/transport.odin
odin/connectors/web/fetch.odin
odin/connectors/web/url.odin
odin/flowrun/pool_test.odin
tests/connector_base/server.py
tests/web_fetch/collection_verify.py

Auto-merging mise.toml
CONFLICT (content): Merge conflict in mise.toml
Auto-merging odin/cmd/noko/main.odin
Auto-merging odin/connectors/transport/transport.odin
CONFLICT (content): Merge conflict in odin/connectors/transport/transport.odin
Auto-merging odin/connectors/web/fetch.odin
CONFLICT (content): Merge conflict in odin/connectors/web/fetch.odin
Auto-merging odin/connectors/web/url.odin
CONFLICT (content): Merge conflict in odin/connectors/web/url.odin
Auto-merging odin/flowplan/plan.odin
Auto-merging odin/flowrun/pool_test.odin
CONFLICT (content): Merge conflict in odin/flowrun/pool_test.odin
Auto-merging odin/noderun/plan.odin
Auto-merging odin/planhost/planhost.odin
Auto-merging tests/connector_base/server.py
CONFLICT (content): Merge conflict in tests/connector_base/server.py
Auto-merging tests/web_fetch/collection_verify.py
CONFLICT (content): Merge conflict in tests/web_fetch/collection_verify.py
exit=1
```

Only implementation may begin the merge. Check ancestry and MERGE_HEAD first. If P is already an ancestor, inspect the existing result. If MERGE_HEAD equals P, continue in place. Stop on a different pending merge. Otherwise run `git merge --no-ff --no-commit c1f0fc2c7293744b1db3946e17750b60a1bc5282`. Expect conflict status 1 on H. Compare base, H and P for each path. Preserve the two parents and leave staging and commit to automated verification. Do not replay the historical merge-tree command as a green test on the unchanged pair. Its postcondition is a resolved working tree, then a sealed merge containing both parents.

## Resolution and regression witnesses

All rows share the red probe above. The following behavioral checks distinguish a correct resolution from a one-sided edit. They are required outcomes, not observed test failures.

1. **Gate registration** — `mise.toml:54` on both sides. Each parent added one different task to a single long array. Reading the parent TOML gave 284 entries each, H alone adding `verify:apple-effects` relative to P and P alone adding `verify:public-workflow` relative to H. Preserve H's order and insert the latter immediately after `verify:web-fetch`. Require 285 unique entries equal to the union, one definition per task, with P's entire block at P:2424ff and H's Apple effects block at H:2779ff. Keep all other H changes including routine probes, exact counts, negative checks, check-only conversions, release dependencies and scripts. A missing gate is a harness regression. Parse TOML and compare sets and multiplicities against both parents. Both additions must remain discoverable by integration.

2. **Transport** — `odin/connectors/transport/transport.odin` H:555 and P:554–555 independently extend Hop_Ctx initialization. Dropping either field is a product defect. Keep `ctx.gzip, ctx.whole = r.gzip, r.whole` followed by `ctx.admission = r.admission`. Retain H:433's whole-response framing predicate for the registry requests at `odin/connectors/github/registry.odin:72,94`. Preserve P's optional Live_Admission on Request and Hop_Ctx, entry, retry and hop clock checks and pre-DNS dial check in `dial_darwin.odin:139`. Nil callbacks preserve existing traffic. Borrow the callback only through synchronous perform. A revoked request cannot continue and a partial response cannot be published as a whole artifact. Keep `tests/package_github/registry_checks.py:160` (Content-Range refusal at integration), connector-base download and public revoke, revoke_between_effects and stop_stalled cases. Keep the revocation mutant's exact wire failure oracle.

3. **Reader arguments and redirects** — `odin/connectors/web/fetch.odin` H:73–75,131–141,309 and P:109–113,173,344. Both parents used the fifth private argument for a different restriction. T:6,9 also imports core:mem twice outside the markers. Keep one mem import and unicode. Make the private tail `cancel: ^transport.Cancel, origin := "", guard := Hop_Guard{}`. Preserve the positional origin in `strategy.odin:135`. Keep P's public fetch signature with fifth argument guard for `publicworkflow/page.odin:38–40`, and forward as `request(client, url, o, cancel, "", guard)`. Keep all four-argument callers valid. Use admit_hop on first and joined URLs. For nonempty origin first reject a joined non-explicit HTTPS target before normalization, then reject a different normalized origin. Delete joined/current strings exactly once on each exit. With a guard require explicit public HTTPS, normalize a single terminal DNS dot, apply allow before every perform, carry guard.live into transport and use the shared absolute deadline. Continue to refuse guarded raw/feed results. Both restrictions apply if supplied together. Preserve DNS pinning, all-answer checks, TLS, limits and manual redirect handling. A global same-origin rule would break explicitly granted redirects. Removing origin checks would expand strategy authority. Require `tests/web_fetch/strategies.py:121,244` to see no foreign request and `tests/public_workflow/check.py:298–348` to follow relative and granted absolute redirects only, refuse downgrade, private/mixed answers and blocked hosts, and bound loops.

4. **Allocation and URL encoding** — `fetch.odin` H:153–158,166–168 and P:187–189,197–199 independently check the same allocations. Use P's checked local content-type clone and checked body make/copy, retain answer_destroy on failure and P's checked URL and excerpt clones in read_answer. Return .Memory with no partial publication. In `odin/connectors/web/url.odin` H:99–123 and P:99–126 replace the same normalization with two equivalent bounded encoders. Keep H's single Writer_Buf and checked put calls with overflow refusal. Preserve P's explicit empty result on failed final clone using the supplied allocator. Both lower ASCII host, supply slash, strip fragment, escape each non-ASCII byte and malformed percent, and preserve valid escapes. Each input byte contributes at most three bytes plus fixed prefix and slash, within H's 3 * MAX_URL + 16. Leave authority validation and the separate guarded HTTPS wrapper intact. Preserve `web_test.odin:24–90,233`, collection allocation failures, strategy memory cases and public network_limits. A lost check could publish partial data or alter canonical host identity.

5. **Worker publication fixture** — `odin/flowrun/pool_test.odin` H:192–229 and P:192,211–218. A child exiting before the writer finishes can cause EPIPE. H drains stdin on both paths and formats both model fields from grant.model. P checks the exact prompt line on success but uses fixed model text. Keep H's failure drain before marker and exit 7. In H's formatted success script use P's `IFS= read -r request` and exact JSON comparison with exits 8/9, then drain the remainder with `/bin/cat >/dev/null || exit 8` before either output line. Interpolate grant.model in init and modelUsage. Preserve all callback, status, usage payload, marker, join and allocator checks in worker_thread_publishes_failure_after_dispatch. Require one failed empty publication and one successful callback with the exact bytes, no live handles or bad frees. Keep P's separate atomic done reset, stop callbacks, prior-stop latch and pool ownership test in production. Never relax publication to mask a fixture race.

6. **TLS fixture** — `tests/connector_base/server.py` H:146–150 and P:146–151 both fix sendall timing out across a whole large payload. Keep H's context-managed memoryview and consecutive 65,536-byte slices, equivalent to P's 64 KiB writes with deterministic release. Keep chunked and failure branches, unwrap, deadlines and size assertions. Require `tests/connector_base/check.py:268–295` to verify full, failed and retried downloads. No product timeout change.

7. **Collection proof harness** — `tests/web_fetch/collection_verify.py` H:66–67 and P:66–68 differ only in commentary. Keep one comment explaining the shared solver budget and one unchanged verify_quint call for safe at depth 8. Retain the 65-line vector comparison, four cases, all named seeded traces, replay and mutants. A restored local timeout or shallower search would invalidate the evidence. Require check_collection under verify:web-fetch to finish with terminal proof and witness results.

## Clean merges that still need review

Keep P's 59-path delta from the common base subject to the resolutions above. The exact implementation inventory is `git diff --name-only 48738602d5a56bf45b636e5bc152a8b6ea83f1d0 c1f0fc2c7293744b1db3946e17750b60a1bc5282`, also enumerated below. Equivalent fixes may leave no net diff from H.

- `docs/migration/public-workflow.md`
- `mise.toml`
- `odin/cmd/noko/catalog_run_darwin.odin`
- `odin/cmd/noko/main.odin`
- `odin/cmd/noko/public_workflow_darwin.odin`
- `odin/cmd/noko/web_console_darwin.odin`
- `odin/connectors/publicworkflow/destination.odin`
- `odin/connectors/publicworkflow/output.odin`
- `odin/connectors/publicworkflow/page.odin`
- `odin/connectors/publicworkflow/providers.odin`
- `odin/connectors/publicworkflow/public_workflow_test.odin`
- `odin/connectors/publicworkflow/search.odin`
- `odin/connectors/registry/family_publicworkflow.odin`
- `odin/connectors/transport/dial_darwin.odin`
- `odin/connectors/transport/transport.odin`
- `odin/connectors/web/fetch.odin`
- `odin/connectors/web/url.odin`
- `odin/flowplan/graph.odin`
- `odin/flowplan/inspect.odin`
- `odin/flowplan/kinds.odin`
- `odin/flowplan/local/view.odin`
- `odin/flowplan/native.odin`
- `odin/flowplan/native_public.odin`
- `odin/flowplan/native_test.odin`
- `odin/flowplan/plan.odin`
- `odin/flowrun/command.odin`
- `odin/flowrun/pool_darwin.odin`
- `odin/flowrun/pool_test.odin`
- `odin/flowrun/run.odin`
- `odin/nodecatalog/catalog.odin`
- `odin/noderun/plan.odin`
- `odin/planhost/cli/cli.odin`
- `odin/planhost/cli/kind_views.odin`
- `odin/planhost/planhost.odin`
- `odin/runhost/admit.odin`
- `odin/runhost/catalog_binding.odin`
- `odin/runhost/catalog_host_darwin_test.odin`
- `odin/runhost/catalog_reopen_darwin.odin`
- `odin/runhost/coordinator.odin`
- `odin/runhost/execute.odin`
- `odin/runhost/launch_catalog_darwin.odin`
- `odin/runhost/main_darwin.odin`
- `odin/runhost/native_grant.odin`
- `odin/runhost/native_grant_test.odin`
- `odin/runhost/native_host_darwin.odin`
- `odin/runhost/native_public_grant.odin`
- `odin/runhost/native_stop_darwin_test.odin`
- `odin/runhost/parse.odin`
- `odin/runhost/step_authority_darwin.odin`
- `odin/runhost/step_host_darwin.odin`
- `odin/runhost/types.odin`
- `tests/connector_base/server.py`
- `tests/plugin_steps/check.py`
- `tests/public_workflow/Authority.lean`
- `tests/public_workflow/authority.qnt`
- `tests/public_workflow/check.py`
- `tests/public_workflow/fixture_darwin.odin`
- `tests/public_workflow/unit.py`
- `tests/web_fetch/collection_verify.py`

Check the four other paths changed on both sides against both parents.

* In `odin/cmd/noko/main.odin` keep H's registry grants, research reader, routine routing, effective validation and web_main. Change only the workflow lifecycle call at H:564 to P's wrapper, preserving state_route_link. The legacy --file validation exception at `workflowdescription/request.odin:82–85` must still reach typed stepKinds. Keep catalog publication and early abort/owner close around adapter setup in catalog_run_darwin.
* In `odin/flowplan/plan.odin` retain H's environment storage and both collection sites, add native records and run check_native_graph only after successful resolve_graph. Keep strict field validation, ordinary non-fanout shape, typed views and invalid-tag refusal. In `odin/noderun/plan.odin` retain checked timeout parsing and dispatch while naming Native and excluding it from builtin_of. In `odin/planhost/planhost.odin` retain bundle_definition_caps for inspection and P's definition, validation and stored-native capabilities. Do not add execution rights to generic, review or remote profiles.

Preserve P's authority invariant throughout. Only frozen catalog selection and matching explicit local selectors authorize a native operation. Validate the entire provider set before truncation and exact normalized host grants before access. Keep catalog magic NOKONAT1 bound to policy, snapshot, instance, configuration identity and fresh resume grants. The shared Plugin journal slot grants no installed action. Preserve typed lookup, ticket, owner, attempt, start consumption and identity recheck through settlement. Hold slot and configuration through physical join, synchronize cancellation and reject late output. Keep credential handles scoped to authenticated search, configured model selection, anonymous page reads and bounded untrusted output. Use page_and_reopen, uncertain, providers, same-name markers in both stores and local/remote denial tests. No replay of committed or uncertain sends.

Keep Authority.lean's page_does_not_read_credentials, search_does_not_authorize_page, revoked_does_not_send, stopped_does_not_publish and bounded_write. Theorems cover the predicates. Quint safe and directed traces cover modeled decisions. The CLI, offline wire counts, mutation, allocation checks and sanitizers must separately establish actual wiring. Keep the P task's dependency checks, fatal-memory runs, address and thread sanitizers, seed 12345, 1,000 samples and 24 steps. A compile error or timeout cannot kill the mutant. Require child exit 1 with the revoked-dispatch wire diagnostic and outer success.

## Evidence and handoff

Before handoff inspect both staged and unstaged content against H and P. Require no conflict markers in the actual files, inspect `git diff --check` and `git diff --cached --check` for whitespace or marker errors, and account for unresolved index entries pending automated staging. After sealing require an empty `git ls-files -u`, both parents and no out-of-scope changes. Leave the merge commit to the verify node.

Use the inherited internal roots, resolve `mise exec -- python -B scripts/odin_paths.py` before isolating HOME, use private run directories for HOME, TMPDIR, TMP and TEMP and keep Raven evidence under .raven. No live service, user state, GUI or real credentials. Leave ODIN_CHECK_RELEASE unset. Use scripts/check_modes.py and check-only vetting except for executed artifacts. No exploratory batch.

The current slice.json names 16 checks and omits the newly restored verify:public-workflow. Do not assume the sealed batch covers that gate. Preserve the original design's requirement on the same sealed SHA. Have the coordinator include it once with the scoped verification if supported, otherwise require its separate recorded result on that SHA before acceptance. Do not change slice metadata or add artificial task dependencies. The scheduled command is

```sh
mise exec -- python -B scripts/migration/run_checks.py verify:safety verify:check-modes verify:connector-base test:flowplan test:planhost test:flowrun test:runhost verify:plugin-steps verify:step-combinations verify:run-reconcile verify:plugin-owner-policy verify:web-fetch verify:workflow-usage verify:workflow-http verify:graphql-launch verify:plugin-exec-acquire
```

If absent from that batch, the additional required command is

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:public-workflow
```

Serialize runners in this checkout. Keep full log paths, input SHA, terminal statuses and mutation diagnostics. Missing or incomplete evidence stays open. Integration alone runs `mise exec -- python -B scripts/migration/run_checks.py --all`, including package registry, routines, Apple effects and ledger checks. Preserve all release gates. For independent ledger reconciliation supply H, P, merge SHA, the task union above, `docs/migration/capabilities.tsv:466–468` (A4–A6), corresponding source and proof paths and any exact audit row, expected/observed digest and log. No ledger failure was reproduced here. Do not update central ledgers or treat historical results as current passes.
