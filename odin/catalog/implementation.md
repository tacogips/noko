# D39 implementation status

## Disabled durability probe build fix

The durability probe imports are marked required because their references are
conditional on `NOKO_CATALOG_DURABILITY_PROBE`. This fixes the unused-import
failure in `.raven/noko-catalog-check.log` when the probe is disabled. Focused
`odin check odin/catalog -no-entry-point -vet` exited 0; complete log
`$TMPDIR/catalog-build-check.SHxIK6ET`. Focused `odin test odin/catalog -vet
-o:none -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1`
exited 0 with 37 tests; complete log `$TMPDIR/catalog-test.ezDbpn0X`.
These package checks do not establish the coordinator's replay, CLI, GraphQL,
crash, restart or full-suite gates. RC1/RC5 and RC4/RC6 remain open, as do
the P6 and replacement outcomes described below. Acceptance remains false.

Acceptance: false. `decision.odin` starts the reviewed pure head transition:
creation reserves an ordinal, edits check ownership and exact expected snapshot,
delete requires an exclusive fence, restore requires retained content, and
sequence arithmetic refuses exhaustion. The caller must establish the facts;
no durable writer or public consumer exists yet. The Lean model is a design
boundary and has not been connected to this implementation by replay.

Remaining: implement verified root and authority reservation, SQLite single
writer and schema, atomic batches and receipts, recovery and integrity checks,
compiler admission, owned queries and selection fences, CLI and GraphQL
integration, crash boundary fixtures and independent review. Fixture A/B must
cover conflict, exact bytes and malformed fanout with zero dispatch; C must
cover pinned execution and RC4/RC6; D must cover RC1/RC5 reservation and
restart. Existing planhost and flowapi package checks do not establish those
consumer outcomes. P6 discovery and ingress remain pending, including the
historical p6-server-http-graphql.md:830 and corrections 841–845, 853–856,
903–905 and 969–971 recorded in design.md. The source and replacement ledger
in design.md remains open; no historical exclusion is accepted here.

Focused check: `MISE_OFFLINE=1 mise exec -- odin check odin/catalog
-no-entry-point` exited 0. Complete log `$TMPDIR/catalog-focused.5xYEZGRi`.
The coordinator owns the aggregate, package, CLI and final review gates.

## Types and admission increment

Added shared root, receipt and selection data contracts, limits and batch
shape validation. The pure head transition now rejects ordinals above 4096.
Focused `odin test odin/catalog` exited 0 (two tests); complete log
`$TMPDIR/catalog-focused.hkcC3xQp`. This is package-level evidence only.
The fingerprint, complete scope validation, remaining public contracts and
storage lifetimes are not implemented. CLI, GraphQL and restart checks remain
pending. The approved design ledger retains the source alternatives, exact
replacement IDs and P6 corrections; no journey is closed. RC1/RC5 remain
with D and RC4/RC6 with A/C.

## SQLite primitives increment

Private Darwin system SQLite bindings now prepare fixed statements, copy bounded
blob bindings and columns, finalize, roll back and close; the schema declares
metadata, heads, history, content and ordered receipts. The in-memory focused
fixture creates each table and exercises rollback and blob copying. Focused
`MISE_OFFLINE=1 mise exec -- odin test odin/catalog` exited 0 (three tests);
complete log `$TMPDIR/catalog-sqlite-check.mSOKdgh9`. This is package-only
coverage, not the pending CLI, GraphQL or restart tests. RC1/RC5 remain with D;
RC4/RC6 remain with A/C. The source alternatives, replacement IDs and P6
historical lines and corrections remain recorded in the design ledger; none
is closed by this increment.

The SQLite owner and strict application identity validation, settings,
reopen integrity checks, production schema invocation, immutable-history
 enforcement and crash tests remain incomplete. The fixture does not establish
production durability or authority. Independent proof and aggregate gates
remain pending.

## Filesystem primitive increment

Added Darwin descriptor-based nonblocking exclusive flock and fsync helpers,
with a focused test on a unique file under the queue's private TMPDIR. Focused
`MISE_OFFLINE=1 mise exec -- odin test odin/catalog` exited 0 (four tests);
complete log `$TMPDIR/catalog-identity-final.y8iiAySE`. These helpers are not
yet connected to a production owner. Root verification, lock error classification,
authority reservation, candidate and sidecar validation, durable publication,
recovery and contention coverage remain open. RC1/RC5 and the pending consumer
and P6 gates remain as recorded above; this increment does not close them.

## Transactional authority check increment

Added a private SQLite metadata authority check and an in-memory wrong-authority
fixture. The caller must hold an active transaction; no production caller exists
 yet. This does not implement public open or close, a fresh-process reopen,
trusted host reservation, filesystem identity, path or sidecar rechecks, schema
validation, or durability. RC1 and RC5 and the CLI, GraphQL and restart gates
remain open. The source alternatives, replacement IDs and P6 corrections in the
design ledger remain pending; no journey is closed.

Focused `MISE_OFFLINE=1 mise exec -- odin check odin/catalog -no-entry-point`
exited 0, complete log `$TMPDIR/catalog-open-check.IucBBmLF`. Focused
`MISE_OFFLINE=1 mise exec -- odin test odin/catalog` exited 0, five tests;
complete log `$TMPDIR/catalog-open-test.GgcyroBL`. A preceding check failed
on an array literal and was corrected; complete log
`$TMPDIR/catalog-open-check.L4Wp89Ge`. These are package checks only.

## Private reopen fixture increment

A private SQLite file fixture commits metadata, closes and reopens the file,
then checks the matching and wrong authority in a read transaction. This
exercises SQLite persistence only: public open and close, trusted reservation,
OS identity, schema validation and fail-closed path rechecks remain missing.
The fixture does not satisfy RC1/RC5 crash or restart consumer coverage; CLI,
GraphQL and P6 gates remain pending as recorded above. No journey is closed.
Focused `odin test odin/catalog` exited 0 (six tests), complete log
`$TMPDIR/catalog-open-focused.RcJjgpu4`. Focused `odin check odin/catalog
-no-entry-point` exited 0, complete log `$TMPDIR/catalog-open-check.BAKRXPUo`.

## Authority publication increment

The private Darwin helper generates a fresh 16-byte authority and publishes its
encoded binding through a random private temporary leaf, complete writes, file
sync, exclusive rename and directory sync. A failed attempt removes its temporary
leaf; an existing binding is preserved. The caller must provide the independently
verified configuration descriptor and stop before schema initialization on any
failure, including an uncertain directory sync. Public initialization and crash
injection remain pending. The focused Darwin fixture reads the published record
and confirms a retry leaves it unchanged. `MISE_OFFLINE=1 mise exec -- odin test
odin/catalog` exited 0 (10 tests), complete log `$TMPDIR/catalog-publish-test2.log`.
This is package evidence only. RC1/RC5, CLI, GraphQL, restart and P6 consumer
gates remain open as documented above; no replacement or journey is accepted.

## Private schema open work in progress

A private candidate-based SQLite open now attempts transactional schema creation,
metadata binding, settings and Existing checks. This increment is incomplete:
the direct Init fixture fails and the cause is not yet established. Existing
checks do not yet verify exact schema definitions, full history invariants or
sidecars. The public owner and lock integration remain pending. Do not accept
this stage. RC1/RC5 and CLI, GraphQL, restart and P6 consumer gates remain open;
the source and replacement decisions remain in the design ledger.

Focused `MISE_OFFLINE=1 mise exec -- odin test odin/catalog` exited 1, with
10 tests passing and the new private Init test failing. Complete log
`$TMPDIR/catalog-private-open-test4.log`. This does not establish initialization.

## Candidate compiler increment

`compile_candidate` invokes planhost once with host-supplied capabilities,
preserves compiler diagnostics, checks the compiled workflow ID and releases
rejected plans. The focused candidate test passed (exit 0); complete log
`$TMPDIR/catalog-candidate-focused.XEWszf4F`. A catalog test run exited 1:
`private_schema_open_revalidates_authority` still fails at initialization;
complete log `$TMPDIR/catalog-candidate.n0a9sVa6`.

This is an intermediate boundary, not integrated validate or inspect. Caller
identity, owned authored bytes, fingerprints, transactional candidate admission
and consumers remain open. RC1/RC5 and RC4/RC6 and CLI, GraphQL and restart
coverage remain pending. The historical P6 line and later corrections and the
source and replacement ledger remain recorded in the design; no journey is
closed and this stage is not accepted.

## Catalog run integration increment (open)

The CLI selects the exact expected head, closes the SQLite owner, executes the
borrowed plan through planhost's synchronous runner, and finishes the selection
after that runner returns. The existing digest-checking selection API remains
unchanged. This increment supports the ungranted local execution profile only;
launch grant parsing and the synthetic-driver CLI fixture remain pending. Durable
catalog start remains unsupported. RC4/RC6 and CLI, GraphQL and restart consumer
gates remain open; the historical P6 lines and replacement ledger above remain
unchanged. No journey is closed or accepted.

Focused `MISE_OFFLINE=1 mise exec -- odin check odin/cmd/noko` exited 0;
complete log `$TMPDIR/catalog-cli-check.q6BuSxUA`. The linked CLI build exited 1
because the sandbox refused the Raven output destination; complete log
`$TMPDIR/catalog-cli-build.REJi4m6K`. These are not consumer execution evidence.

Acceptance E remains open. Added pure decision boundary cases for ordinal and
sequence limits, and connected the catalog check directly to the public CLI
fixture. The focused Odin test could not start: the sandbox denied creation of
`.raven/catalog-focused-test.log` (shell exit 1); no complete log or passing
result was produced. Allocation failure sweeps, capability coverage, compiler
consumer, Lean differential and pristine-mutated-restored semantic controls
remain outstanding. The external gate must run after those are implemented.

Added a catalog candidate test that admits the same agent-bearing source with
the agent capability and requires the exact denial without it. This test has
not been executed. A focused `odin check odin/catalog -vet` exited 1 because
the package has no main entry point and the non-probe build reports an unused
`core:os` import; its complete log is
`$TMPDIR/catalog-focused.eFIFOPPc/odin-check.log`. Python source compilation
exited 0; complete log `$TMPDIR/catalog-python.4aGABbMT/python-check.log`.
Acceptance E and the differential and mutation controls remain open.

The public CLI fixture now checks an original request replay, a changed-reason
request with the same key requiring `Request_Conflict` and unchanged database,
and the restored original replay. This is a request mutation control, not the
required source-mutant controls. It has not been run: `.raven` is not writable
in this sandbox, so the required build and evidence location is unavailable.
Allocation sweeps, Lean differential, source-mutant controls and acceptance E
remain open; the external focused and aggregate gates have not been run here.

## Acceptance E focused follow-up (open)

The CLI stale-run fixture now requires exit 1 and the `Conflict` diagnostic,
while retaining its unchanged-database assertion. This assertion has not been
executed against the CLI. Python catalog sources passed AST parsing (exit 0);
complete log `$TMPDIR/catalog-gate.zNFWa0k6/python.log`. Creating the required
`.raven/catalog-gate-owned` evidence directory failed with `Operation not
permitted` (exit 1), so no Odin build or runtime test was run. Allocation
failure sweeps, the external compiler consumer, Lean differential and source
mutation controls remain outstanding. Acceptance E remains open.

## Replay authority mismatch follow-up

The coordinator's `.raven/noko-catalog-check.log` reports a replay mismatch at
`.raven/traces.7355246952/109.itf.json`, step 21: an identical receipt retry
with foreign authority was accepted by the model but rejected by the adapter's
authority guard. The model now requires the current authority on receipt replay;
a directed stale-authority retry case checks rejection and unchanged commit
count. The reviewed design and proof remain unchanged; independent review must
confirm this model correction and the coordinator must rerun replay and gates.
The focused check and eleven directed Quint tests printed success in
`$TMPDIR/catalog-model-retry-74191.log`; the enclosing shell exited 1 because
zsh reserves the variable `status`, so this is not a passing command gate.
RC1/RC5, RC4/RC6, CLI, GraphQL and restart coverage and acceptance E remain
open. No journey or replacement is closed.

A fresh foreground retry of the same focused model check and directed tests
exited 0, with eleven tests passing. Complete log:
`$TMPDIR/catalog-model-confirm-74640.log`. This does not rerun the failing
random trace or establish the package or review gates.

## Restore replay mapping follow-up

The latest coordinator replay failed at step 42 of
`.raven/traces.5955094347/240.itf.json`: a restore receipt retry was rejected
after another revision acquired the same content. The replay adapter now picks
the lowest matching historical sequence across all pages, so the symbolic
content identifies the same target on retry. Production fingerprints continue
to distinguish actual revision targets. The focused command `MISE_OFFLINE=1
mise exec -- odin check odin/catalog/replay -no-entry-point` exited 0; its
complete log is `$TMPDIR/catalog-replay-check.uwRNvGR1`. The failing trace and
package gate have not been rerun; independent review and acceptance remain open.
RC1/RC5, RC4/RC6 and the CLI, GraphQL, restart and P6 consumer gates remain
pending. No journey or replacement is closed.
