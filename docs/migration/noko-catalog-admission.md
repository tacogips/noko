# R1-F2 catalog admission

First design. Implementation waits for explicit approval from independent read-only design review. Retain the reviewed flowplan, planhost, review gate and catalog contracts except for the scoped admission changes below.

## Checked finding

* In `odin/catalog/candidate.odin`, production `candidate_caps` returns `host.local_caps(false)`. Only the probe can change the agent bit. Both `prepare_darwin.odin:93` and `snapshot_darwin.odin:73` use this path. The latter also serves detail, inspect, compare, restore and head selection. CLI and catalog GraphQL share these operations.
* In `odin/planhost/planhost.odin`, even the true profile admits only Compute and Assistant with no dependencies. In `cli/review_cli_darwin.odin:53` this denies Reviewer before shape checking. Both review and candidate compilation pass nil bindings. Ordinary file admission does too.
* Flowplan already resolves typed text and checks effective roles, dependencies then agent permission. It permits surplus capability IDs. Its agent bit alone cannot authorize a process. Production `odin/cmd/noko/catalog_darwin.odin` has no agent launch grant. The synthetic fanout branch is test-only.

## Invariants and ownership

1. Check existing verb, principal and field grants first. Definition admission means successful bounded compilation, exact catalog ID, supported projection and all required dependency permissions. Permit Compute, Assistant and Reviewer and agent syntax here. Keep this profile private to definition checking. It supplies no executable, driver, grant, ticket or dispatch callback. Remove probe and environment selection from candidate policy. Reads never mutate catalog state. Only authorized mutations can commit.
2. Run selection checks live expected head, immutable bytes and both digests. Re-admit the same plan with independent runtime caps before issue. Require the validated launch grant and driver for any effective agent, even off the taken branch. Preserve ordinary local roles, nonagent runs, pin lifetime through joins and owner close before dispatch. Production catalog agent runs stay denied without a grant. Add no server run field or new launcher. Preserve the separately gated probe tests.
3. Only review-run extends the execution profile with Reviewer. Use that same profile for open and review_begin. Require the existing complete launch tuple, four distinct assigned agent steps, five-step bounded shape, lease and NRW1 verdict protocol. A role annotation cannot assign a gate step or approve work. Keep existing Assistant fixtures valid.
4. Keep planhost headless with core and flowplan only. It owns shared bounded input conversion and profile construction. Pass real `[]fp.Binding` and explicit `caps.dependencies` to `planhost.open`. Keep resolution and hashing in flowplan. Use a minimal read-only effective dependency membership query there if needed to reject surplus IDs at this boundary. Preserve general `fp.admit` semantics. No second source parser.
5. Catalog owns validation, transactions, receipts and selections. Keep SQLite behind the existing Hako boundary. Keep clispec pure. Flowapi owns catalog schema, coercion and budgets. Compose adapters in cmd/noko and review parsing in planhost/cli. Update only affected help and discovery descriptors. Leave ordinary file routes, durable runhost, R6 handlers, dependency pins and unrelated operations unchanged.

## Explicit inputs

* Accept repeated `--param K=V` and `--allow-dependency ID` on catalog import, update, restore, show, inspect, validate, export, run and file review-run. Split once at the first equals. Preserve subsequent equals and exact UTF-8. Consume pairs before forwarding review flags to the existing bounded run parser. Keep final file and obsolete flag rejection. Reject these options on unrelated verbs.
* Use optional GraphQL lists `params` of non-null input objects with required String fields `name` and `value`, and `dependencies` of non-null String IDs. Put them on each import CatalogInput and on corresponding single-item fields. Omission means empty. Reject explicit null, wrong shapes and implicit scalar coercion. Check literals and variables before effects. For CLI batch import attach each pair to the preceding ID/file pair. Allow leading options for one item only. For compare use independent left and right inputs with `--left-param`, `--right-param` and corresponding prefixed dependency flags, or GraphQL `leftParams`, `rightParams`, `leftDependencies`, `rightDependencies`. Restore validates against its target.
* Limit each set to 64 bindings and 64 permissions. Enforce flowplan IDs of 1–128 bytes, nonblank NUL-free text of 1–4096 bytes and 270336 total name and value bytes. Check counts and remaining capacity before copying. Preserve tighter request, batch, arena and response limits. Support only declared `text`, including inherited parameters and authored defaults. Reject unknown types, duplicate or unknown names, missing required values and invalid text. Never substitute into IDs or permissions.
* CLI permissions are explicit local assertions. For serve accept repeated `--allow-dependency ID` as the operator ceiling only. Each GraphQL request must supply its own subset. Reject duplicate, invalid, unapproved and surplus request IDs. Require every effective workflow and node dependency, including inherited requirements and untaken branches. Replaced nodes contribute no permissions. Never derive a grant from source, prior requests, environment or stored history. No dependency resolution or external access.

## Identity and failure

Store exact source and the existing digest pair. Resupply inputs on every content admission, including reopen. Metadata listing and receipts need none. Revision hashes source bytes. Instance uses flowplan's `noko-instance-1` encoding of revision and effective name/value pairs in declaration order. Input order and permissions change neither digest. A changed effective value requires an update to register a different instance of the same revision. Keep old rows readable. Never persist supplied values or grants as ambient settings.

Extend the mutation fingerprint for nonempty inputs with a versioned, length-framed per-item encoding of explicit pairs sorted by name and permission IDs sorted by bytes. Keep the original empty-input fingerprint. Check request authority and bounded syntax before receipt lookup. Exact retries return the old receipt. Changed inputs under the same request key conflict. Preserve CAS, atomic batch rollback and existing retry precedence.

Reject invalid CLI structure as usage. Preserve flowplan diagnostic order and safe locations. Check surplus IDs in input order after successful admission. Preserve fixed internal and allocation errors. On reload check stored framing, size and source hash before binding. Report caller binding errors or dependency denial separately from damage. Reject a different resolved instance as conflict. A mismatched instance digest alone cannot distinguish corruption from different inputs. Fail closed in either case and retain damaged-snapshot handling for independently proven corruption. Never return a partial plan, write a receipt, advance a head or start work on rejection.

Borrow argv and decoded inputs for one operation. Keep permission storage alive through execution. Release denied plans inside planhost and transfer each successful owner exactly once. Wipe owned input buffers, release plans, roll back transactions and close statements, pins and leases on all exits including cancellation and allocation failure. Keep values out of telemetry, diagnostics, projections and receipts. Preserve exact authorized source export.

## Acceptance gates

1. Build real Darwin noko binaries in checked debug and `-o:speed` without NOKO_CATALOG_PROBE. Use private Hako SQLite and real loopback `workflow serve --catalog`. Adapt `odin/planhost/tests/review_cli.py` to a noko-plan-1 gate with Reviewer on judge, a required text parameter in the entry literal and explicit maxIssues. Add a variant with inherited and node requirements. Run import, show, inspect, validate, export and expected-head update through CLI and GraphQL. Reopen between clients. Compare show digest pairs against independent flowplan-format goldens for each receipt snapshot. Verify unchanged validate output and recompute both digests from exact exported bytes and supplied bindings. Check GraphQL base64 and CLI raw bytes. Exercise compare, restore, stale heads and retries.
2. Reorder inputs, include multibyte text and embedded equals, override defaults and update only a value. Assert revision stability and instance change. Tamper with stored bytes and digests. Check missing, duplicate, unknown, malformed, obsolete, unsupported and over-limit inputs, exact limits, denied dependencies, unauthorized fields, mixed invalid batches and cross-request isolation. Check stable redacted errors. Compare database contents and write counters around reads and refusals. Instrument child starts and issue counts. Require zero launches during registration, reads and denied run. Test grant denial separately with an Assistant agent so role denial cannot mask it.
3. Complete authorized offline review-run with the existing synthetic controller. Check bound payload, ordered roles, rejection, repair, fresh verification and acceptance. Deny missing grant, invalid shape, wrong verdict and ordinary Reviewer execution. Run external consumer tests with bad-memory failure enabled, allocation fault injection and borrowed-buffer mutation. Check public imports with the repository dependency helper and existing link checks. Keep providers, SQLite, CLI and transport out of planhost and execution adapters out of catalog policy.
4. Add a runnable Lean proof beside the owner. For every operation and input prove that agent issue implies an execution route, successful runtime admission and valid grant. Prove definition operations never issue and Reviewer execution implies the guarded review route. Include positive witnesses. Audit axioms and reject placeholders. This proves the decision rule only.
5. Model register, reopen, validate, update, run and review in Quint. Record op and inputs from init onward. Check no issue on definition actions, no state change on refusal and no grant carryover. Require deterministic witnesses for positive admission, changed instance, denied dependency, denied launch and accepted review. Replay through public production decisions from a separate Odin package. Compare status, head, identity, writes and issues at init and every step. Require targeted mutants to diverge for leaked launch permission, inferred dependency, dropped binding, ignored instance mismatch and missing Reviewer. Retain seed and minimize real failures under tests.

## Integration

After approval add `verify:catalog-admission` to mise.toml and the test aggregate. Retain existing proof, replay, discovery and test gates. Use pinned mise tools only. Fail on missing prerequisites or incomplete evidence. Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Use `mktemp -d "$root/run.XXXXXXXX"` for isolated HOME, TMPDIR, TMP, TEMP, fixtures and loopback data. Separate binaries and traces under .raven. Clean only owned scratch. Use synthetic data and bounded foreground processes only. No live providers, secrets, user workspaces, UI or external services.

The verification node records complete log paths and final exits for these commands.

```sh
git diff --check HEAD
mise run --jobs 1 verify:catalog-admission ::: test:catalog ::: test:review-gate ::: verify:discovery
```

The coordinator runs `mise run test` after integration. All implementation and verification remain open. Ordinary file bindings outside review-run, additional parameter types and a production catalog agent launcher remain outside R1-F2.

## Existing private fanout negative check

`odin/catalog/check_private_fanout.py` runs an ordinary non-probe binary with `NOKO_CATALOG_TEST_DRIVER=private-fanout-v1`. It asserts that import and export of an agent fixture fail. That assertion encodes the old coupling and conflicts with Invariant 1. Implementation updates it for the decoupled contract. Its purpose stays the same. It proves the environment variable cannot enable agent execution in ordinary builds.

The updated check asserts these points in order.

1. `catalog init` succeeds.
2. `catalog import` of `agent.json` succeeds with zero launches.
3. `catalog export` returns the imported bytes with zero launches.
4. `catalog run` against that imported snapshot fails closed with zero launches. The environment variable is still set and no grant exists in the ordinary build.

This strengthens the check. It adds the run denial assertion and zero launch counting. `mise run test:catalog` stays a required gate. Probe tests keep their current assertions.
