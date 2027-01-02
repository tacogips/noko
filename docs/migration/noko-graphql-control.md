# R6 confirmed local workflow control

First design. Implementation waits for explicit approval from independent
read-only design review. This slice covers one existing local run. Keep
the [runtime read contract](graphql-runtime.md) and [durable question
contract](noko-run-wait.md) intact.

## Operator contract

On Darwin add one leading mode after the existing catalog interception.

```text
noko workflow serve --control ID --store ROOT --once --allow cancel --if-revision R
noko workflow serve --control ID --store ROOT --once --allow resume --if-revision R [GRANT]
noko workflow serve --control ID --store ROOT --once --allow continue --if-revision R --question-id Q GRANT
```

Accept only these orders and standalone mode help. Reuse runhost parsing
for canonical positive u64 ID, absolute private root spelling, positive
u32 R through MAX_REVISION, 224 lowercase hex bytes Q and the complete
resume grant grammar. Reject mixed modes, repeats, absent write scope,
invalid tails and extra operands with exit 2 before stdin or bind.
GRANT is separate launch consent. Honor existing model and profile
bindings only through that launcher contract. Never infer consent from
the bearer, environment, stored settings or write scope.

| Sole mutation | Required arguments | Local scope |
| --- | --- | --- |
| `workflowCancel` | `ifRevision: String!` | cancel |
| `workflowResume` | `ifRevision: String!` | resume |
| `workflowContinue` | `ifRevision: String!, questionId: String!, answer: Boolean!` | continue |

Return one non-null String containing the confirmed decimal revision.
Both Boolean values continue. Compare R and Q exactly with launch operands.
Expose no other inputs or outputs. In particular the client cannot choose
a run, path, workspace, executable, provider, credential or grant.
Keep file, status, events, work, catalog and diff dispatch unchanged.
Even an authorized catalog mutation conveys no runtime right.

## Checked contract

For each launch generation require
`0 <= success replies <= confirmed settlements <= owner admissions <= dispatches <= reserved attempts <= 1`.
Count one runhost invocation as a dispatch. It may commit several normal
workflow steps. A parked redisplay may confirm the same revision.
An admitted write requires a live matching generation, authenticated
principal, one compiled operation in scope, reserved output and exact
owner head. A refusal before dispatch cannot open the store. An owner
refusal cannot change durable data, repair a receipt, place a marker,
consume a question or launch work. A failed delivery never restores a right.

* Put the small value transitions in `odin/controlsession` without IO or
  host imports. Record the bound operation, generation, attempt, dispatch,
  owner admission, retirement and settlement. Reject invalid enum values,
  zero or stale generations, repeated transitions and overflow without
  changing state. Retirement is monotone. Allow outstanding cleanup after
  retirement. Suppress late success. Keep the transport borrow separate
  from write authority.
* Compose in focused `odin/cmd/noko` files. Use the runtime one-shot host,
  its session checks and `serve_one_with_executor`. Require non-tty stdin
  with 64 lowercase hex bytes, LF and EOF. Bind verified IPv4 loopback
  on an ephemeral port. Print only the existing URL line. Require one
  exact Host and one matching bearer with the existing full comparison.
  Reserve before transport. Even malformed framing, 401 and disconnect
  spend the attempt. No queue or second client. Keep the 60 second
  lifetime from startup and 61 second hard limit. Bind a fresh principal
  to this host and immutable launch tuple. Check pointer identity and
  generation at callbacks. Expiry, stop or release retires this grant.
* Follow flowapi catalog admission with a side-effect-free typed probe.
  Mount only the granted mutation and a required query placeholder that
  always denies. Use pinned `gql.execute_single_json` and service limits
  with one root across the document, 32 KiB body, 8 KiB document and
  64 KiB response. Require successful planning and authorization of all
  roots, exactly one occurrence and one included root after expansion,
  no alias and exactly one probe call. Reject mixed operations, skipped
  siblings, merged duplicates and repeated spreads. Enforce compiler
  variable, default, directive, fragment and argument checks. Validate
  coerced values against scope. Copy only bounded typed inputs before
  arena teardown. Never dispatch inside the probe.
* Have the probe produce a ten-digit placeholder. Require a successful
  owned response with the exact expected single scalar envelope. Reserve
  the fixed redacted error response too. Check both lengths against the
  budget with checked arithmetic before dispatch. Fill the reserved slot
  with quoted canonical digits and trailing JSON whitespace outside the
  quotes, preserving total length. No second execution, allocation or
  fallible projection after commit. Never send placeholder bytes.
  Transfer only the selected response to transport. Destroy the other
  and all rejected responses once with their original allocator.

## Owner and settlement

Add a narrow synchronous typed entry beside runhost `execute`. Pass an
optional control guard through the existing validated reopen path.
Keep CLI callers unguarded. No subprocess or second coordinator.

1. Spend dispatch immediately before entering runhost. Require an
   existing private store and existing bound owner lock. Use an
   open-existing variant of acquisition if needed since ordinary
   acquisition can create `owner.lock`. On busy return unavailable.
   Bypass `cancel_busy` for guarded calls since it writes before rebuild.
2. Under the same exclusive token verify root and run identity, binding,
   policy, manifests, sealed source, inspected summary and rebuilt head
   and stamp. Require the matching confirmed session receipt and chain
   at this head using the session reader checks. Compare identity, digest
   and R under ownership before terminal receipt repair, forced cancel,
   recovery or any write. Refuse already terminal heads. Continue must
   match the full current pending key and revision via `question_matches`.
   Reject absent, consumed or foreign questions. Never authorize from a
   prior unlocked status read.
3. Preserve the existing grant checks and single safety sample. Wrong
   supplied consent always fails. Require matching consent for continue
   and any launch. Preserve grant-free parked redisplay and safety-only
   resume. Recheck live scope, deadline, cancellation, token and stamp at
   the owner admission point after validation and before the first effect.
   Gate redisplay too. Keep every successor fenced by normal owner checks.
4. Let runhost force cancel, recover, answer once and drive as appropriate.
   Preserve cancellation precedence, boot and budget fences, answer carry,
   uncertain dispatch and ordered joins. A winning stop can prevent
   consumption. Never reconstruct a spent launch right. Share the host
   signal state with the platform cancellation callback. Avoid competing
   signal handlers. On stop request cancellation, drain and join workers
   before releasing ownership. Keep existing mandatory safety settlement
   after admission. Start no new work under retired authority.
5. Confirm the final view against the published receipt and committed
   head while still owned. Report its revision even for confirmed
   cancellation. Success describes durable state only. Settle once,
   recheck liveness before handing off success and release all borrows.
   Unknown commit uses existing metadata resolution only. Unconfirmed
   results, lost authority, failed cleanup or publication yield no success.
   Return fixed GraphQL denial or resolver failure with no useful data.
   Preserve one-shot startup and IO exit 1, timeout 124 and normal served
   exit 0. Never echo tokens, questions, answers, paths or driver text.
   A lost reply or hard exit can leave committed work. Reopen to inspect.
   Never retry automatically or promise rollback.

Borrow argv, schema, principal and callback context only through synchronous
settlement. Keep worker inputs owned through drain. Close descriptors,
listener and owner, restore signals, wipe tokens and release allocations
on every orderly path. Treat hard termination as process loss.

## Acceptance and integration

Add `verify:graphql-control` in mise and append it to the test aggregate.
Retain all other gates, proofs and gitlinks. Require pinned tools and
Darwin prerequisites. Fail on missing inputs, skipped cases or incomplete
logs. Use separate build and trace directories under `.raven`. Resolve
`root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Create
one private `mktemp -d "$root/run.XXXXXXXX"` per run. Isolate HOME, TMPDIR,
TMP and TEMP there. Clean only that run on exit.

* Run checked allocator and failure injection tests plus real fresh debug
  and `-o:speed` CLI processes. Use only private synthetic stores, fake
  grants, offline counting driver wrappers and actual loopback sockets.
  No user data, live credentials, providers, external services or UI.
  Bound waits and reap all children. Check leaked allocations, workers,
  descriptors, redaction and a refused second connection.
* Park the serial fanout fixture through the CLI. Record Q, revision,
  receipts and driver count. Resume without consent to redisplay with no
  change. Continue separate fixtures with true and false through typed
  variables and fragments. Verify exact driver input and one invocation
  for the answered item. Exercise granted resume of an interrupted
  unissued reservation and cancellation of a parked run with zero new
  launches. Compare every returned revision and resulting wait or
  terminal state with fresh `workflow status` and
  `session status ID --store ROOT --output json` processes.
* Try stale retry on a new listener, wrong Q from another run, changed
  revision between probe and ownership, wrong or missing launch consent,
  busy cancel, missing lock, corrupt receipt and retired generation.
  Compare durable bytes, marker absence and driver counts against the
  state after any deliberate competing write. Inject lost publication,
  unknown commit, stop during work and disconnect after commit. Check
  reopened outcomes and zero replay.
* Exercise wire refusal for bad Host or bearer, malformed and oversized
  bodies, slow clients, query-only mode crossover, mixed and duplicate
  roots, aliases, cyclic and skipped spreads, wrong variable and directive
  types, nulls and extra scope arguments. Instrument actual dispatch and
  store entry. Require zero on preflight failure including one byte short
  and allocation failure. Check exact fit and decimal width boundaries.
* Prove in runnable Lean that the guarded transitions preserve the count
  inequality and owner admission implies exact live scope and revision.
  Prove the u32 decimal slot bound. Check without admits or new axioms.
  Model retirement, competing revision, stop, settlement and lost delivery
  in Quint. Run deterministic witnesses and seeded traces. Replay init
  and every step from inputs alone through the public production decisions
  used at dispatch and owner entry. Compare decisions and all observables.
  Require passing originals, targeted divergence for bypassed revision,
  ignored retirement, duplicate dispatch and rearming after IO failure,
  then passing restored originals. Keep minimized real regressions under
  tests. Proofs cover decisions. Native tests establish wiring and IO.
* Compile an external consumer and check direct and transitive imports
  with the package helper. Forbid host, store, cmd and vendor dependencies
  in controlsession. Keep GraphQL out of runhost and runstore and host
  dependencies out of flowapi.

Verification owns `git diff --check HEAD` and
`mise run --jobs 1 verify:graphql-control ::: verify:run-wait ::: verify:graphql-runtime`.
Record final exit status and complete log path for each. The coordinator
runs `mise run test` on integration. Keep new runs, subscriptions, manager
control, key lifecycle and other modes in separate lanes.
