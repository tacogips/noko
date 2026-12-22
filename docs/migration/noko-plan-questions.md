# RC2 Boolean questions on pinned plans

First design only. Implementation waits for explicit approval from independent read-only design review. Extend [durable admission](noko-durable-plan.md) and [run wait](noko-run-wait.md). Keep their proofs and the [RC2](recovery-cases.md) recovery rules.

## Checked gap and proposed wire contract

Today flowplan rejects question in schema. Runhost's `admit_or_question` retries any `invalid_plan` with `fr.plan_compile_durable`. A question then selects an unpinned binding and bypasses agent projection in `coordinator.dispatch_one`. The legacy fixture in `runhost/plan_reads_darwin_test.odin` and the durable-plan process suite require that old local form to keep working. A compact error cannot identify that form.

For `noko-plan-1` accept exactly this shape inside a fanout target.

```json
{"fanoutDecl":{"items":["left","right"],"concurrency":1,
 "question":{"id":"publish","item":1,"prompt":"Publish result?",
             "response":"boolean","required":true}}}
```

* Question may be absent. When present require all five decoded members exactly once. Use flowplan's ID grammar. Use run-wait's visible printable ASCII prompt of 1 through 128 bytes and unsigned canonical integer item in range, starting at zero. Require the literal string `boolean` and JSON true for required. Reject null, defaults, optional answers, coercions, extra fields and escaped duplicates. No substitution in question fields.
* Allow one declaration across the entire definition including embedded bases. Validate every layer. An inherited question must survive on its original edge with the same worker, join and item. Reject removal, replacement, masking or weakening. Check effective ownership and serial width one, agent worker and ordinary bounded items. Exclude windowed execution. Require incoming input on the questioned worker so projection delivers the committed bytes unchanged. Preserve other steps' projections. Check untaken arms too.
* The authored ID names the declaration. The existing pending ID Q names one occurrence. Keep Q as the canonical full key plus park revision in hex. The key commits the run, definition, policy, serial, step, wave, item and attempt. The definition pins the ID and shape. Keep N as the park revision. Never substitute the authored ID, current file hash or head counter for Q or N. No new command, option, output field or event tag.

## One decision per captured source

Select by verified binding on reopen and positive source form on create. Never select by error, substring, file presence or a successful second parse.

| Input | Required decision |
| --- | --- |
| Typed file create | One strict planhost open with actual capabilities. Publish only Plan_1 with the instance pin. |
| Plan_1 reopen | Strict open only. Require verified policy, source and both digests. Reject even an otherwise valid old local question. |
| Exact old local wait | Only the closed `noko-local-v1` finite grammar with the original three fields item, prompt and response may use the existing durable wait compiler on create or compatible Legacy reopen. Preserve NOKOHST1 and old policy checks. |
| Legacy with typed question | Reject even with valid outer checksum. No unpinned typed execution. |
| No question | Preserve existing admission, versions, consent and diagnostics including monitored runs and old unpinned reads. |

Use the bounded validated JSON structure to select the local exception before compilation. Require the unique decoded local format and exact old member set at the real transition target. The finite compiler must then validate the entire old grammar and produce a question. Fail closed on ambiguity or failure. An ID or required member cannot enter this path. Keep ordinary local reads unchanged. No stripping fields, preview retry or retry on allocation failure. Preserve syntax, schema, resolution, graph, policy and admission order and original locations. Preserve compact error mapping. Check agent consent even on the old path.

## Owners and enforcement

1. Flowplan owns closed decoding, resolution and one bounded immutable question record with source edge, resolved worker, join, item, ID, prompt, type and required state. Expose checked borrowed access. Distinguish absence from invalid metadata. Keep the existing exact source revision and canonical instance algorithm. The instance already includes the revision. Pin the whole embedded definition without a self-referential hash field.
2. Planhost opens and admits once per snapshot. Validate, executable inspect and numeric projection agree on the same rows and digests. Validate the question against those rows before publishing a view. Preserve redaction. Check all roles, dependencies and agent permissions before deployment. Keep limits, unsupported advisory refusal, profiles, model restrictions and grant checks. A pin grants nothing.
3. Flowplan/local lowers the checked record into the owned flowrun view for durable use. Round-trip source, worker, item and prompt through the actual question accessors. Never mark a partial view admitted. Guard local execute and direct flowrun run before scheduling. Reject unsupported standalone, seeded child, monitored and rerun paths before parent issue, child creation or reservation. Catalog must refuse candidates, imports, restore and stored selection before mutation, fence acquisition or reservation. Check both candidate and stored admission paths. No test driver exception.
4. Runhost shares the version-aware decision across create, hydration, model lookup, root result, Git finalization and rerun selection and derivation. Replace checks based solely on a nonnil legacy plan with actual question checks. Keep session, receipt and busy control readers on verified binding policy within their existing access limits. Metadata never permits execution. Preserve the private file checks, lock and publication order. Sync frozen source and 32-byte instance before journal creation. Verify selected identity and policy commitment, exact source hash, compiled revision and instance before rebuild. Recheck named material after hydration, before consumption and at launch. Missing, corrupt or substituted material stops execution without repair, append or new right.
5. Keep compiler and state free of hosts, stores, drivers and UI. No new parser package or scheduler. The session owns the fp handle and local owner through physical join. Copy pool spans with checked remaining capacity. Keep job input stable through drain. Wipe scratch, release the view before the handle and release old finite plans only with their own destructor. Unwind partial owners and handles on every failure.

## Answer invariant

Only the existing authorized operator Continue operation can supply true or false. Keep the shared control checks. Under exclusive ownership match the verified contract and source edge to the live ticket, exact pending key, Q and N. Require fresh matching launch authority and all existing safety checks. Status and empty resume may redisplay a live wait without grant, append or launch. Invalid answer syntax exits 2. Stale, foreign or spent questions return `stale_question` and exit 1 after verified open. Preserve busy, grant and safety errors. No rejected answer advances work.

Block dispatch before Park and while pending. Runstate prepare and rebuild must reject fabricated events. Runstore commits AnswerTrue or AnswerFalse and eligibility together on the same reservation. Install only the acknowledged successor. On definite failure retain the predecessor. On uncertainty stop and resolve under lock. No side cache or second charge. Recover an unissued answer only along the existing takeover chain for the same ticket. Reject displaced keys. Project the stored lowercase token once. Preserve completed siblings and join once in item order. Keep cancellation, deadlines and uncertainty dominant. Never retry an ambiguous dispatch or replay a confirmed effect. A new wave needs a new fence.

## Offline acceptance

Run real linked debug and `-o:speed` CLI binaries in separate processes. Use synthetic private homes, grants, files, stores and a counted scripted launcher. Reap every process. No credentials, user workspace, UI, network, live provider or external service. Keep any loopback fixture isolated. CLI to GraphQL crash coverage runs separately.

* Validate and inspect the example with agent permission. Compare independent digest vectors, run JSON, binding magic, policy and private pin. Include an inherited case and a projected agent elsewhere. Deny missing permission and forbidden requirements on an untaken arm. Test both public projection and recompile consumers against the same positive and negative vectors.
* Complete left once and park right. Stop the process, edit then remove FILE and reopen twice. Require identical Q, N, prompt, type, pins and left receipt with no extra launch. Reject a string answer, wrong case, wrong revision, foreign run, sibling, expired attempt, prior wave and missing grant. Check streams, exits and journal deltas. Deliver each Boolean in separate runs. Cut immediately before and after answer commit and resume in a fresh process. Require pending or committed input respectively. Count one consume, one right dispatch, exact stdin, distinct results and one ordered join. Repeat identical and opposite answers after consume and completion. Race two writers. Require one winner and no repeated effect.
* Exercise missing ID, false or absent required, wrong response, duplicate escaped keys, prompt and item boundaries, fractions, multiple questions, inherited downgrade, wrong placement, parallel width and nonagent worker. Include malformed local lookalikes and a valid legacy question under a pinned binding. Independently replace source, instance, magic and policy including recomputed checksums. Check refusal before effects and unchanged store bytes. Count zero reservations, writes and parent or child launches on rejected create or unsupported deployment. Reopen genuine old NOKOHST1 waits through continuation. Retain local goldens and existing negative tests.
* Inject allocation failure at each acquisition in both modes. Check leaks, double release, rollback and cleanup after cancellation. Exercise public APIs from an external importing package. Check transitive imports with the package helper and private access failures individually. Keep existing package gates.

## Proof and integration

Prove in runnable Lean over explicit source forms, versions, admission results and pin values that an accepted typed question implies strict success, required Boolean shape, permission, Plan_1 and equality of both committed digests. Prove strict refusal cannot select Legacy and changing either pin alone disables reopen. Include reachable typed and old successes. Require a failing fallback mutation and restored proof. No admits, new axioms or changes to existing theorems. This proves decision logic only.

Use Rust-backed Quint with fixed seeds and deterministic ITF witnesses for create, denial, reopen, substitution, park, stale answer, consume and restart. Record init and every operation and input. Replay decoded inputs only from a separate consumer through production admission, pin and wait decisions. Compare mode, error, contract, pins, fence, eligibility and effect counts at every step. Require targeted mutants allowing fallback, skipping permission, dropping required, ignoring either digest or accepting a stale branch to diverge at the intended observation. Require clean baseline and restored runs. Keep minimized reproduced regressions under tests. Native process evidence covers persistence and memory separately.

After approval land compiler and projection first, then host enforcement and readers, then fixtures and gates. Add `verify:plan-questions` and its component tasks in `mise.toml` using existing conventions. Include the gate in the test aggregate. Preserve other lanes, gitlinks and checks. Use pinned mise tools only. Missing tools, witnesses or incomplete logs fail the gate.

Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Use `mktemp -d "$root/run.XXXXXXXX"` for private scratch with TMPDIR, TMP and TEMP there. Separate build, trace and log paths under checkout-local `.raven`. Clean only owned run paths. The verification node runs each command once in the foreground.

```sh
git diff --check HEAD
mise run --jobs 1 verify:plan-questions ::: test:flowplan ::: test:planhost ::: verify:durable-plan ::: verify:run-wait
```

Record final exits, complete log paths, seeds, pins, event order and launch counts. The coordinator runs `mise run test` on integrated sources. Independent final review remains required.
