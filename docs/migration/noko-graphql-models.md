# R6 sealed session models

First design only. Require explicit approval from independent read-only
design review before implementation. Scope this increment to one Darwin
runtime under [R6](runtime.md) and the [events host](noko-graphql-events.md).

## Historical boundary

At Rust revision `a5e62e1aa6e2420f1a24de437dcba95ebf516340`,
`noko-graphql/src/providers.rs` delegated to a host ProvidersProvider.
Read covered modelCatalog with an optional providerInstanceId, providers
and provider by instanceId. Operate covered refreshProviders. Admin covered
saveProviderInstance and removeProviderInstance. The host supplied instance
metadata, models and origin. Missing identity and insufficient scope failed
before delegation. Provider errors became generic PROVIDER_ERROR responses.
The integration mock checked scope, trusted principal forwarding and origin.
It established no discovery behavior. The workflow registry handled bundles.
Session views forwarded viewer scope to separate sources.

Odin can report choices sealed for one run. An adapter identifies a route.
It implies no installed instance, availability, account, authentication,
remote origin or global catalog. Leave registry operations and control open.
Never probe a provider, discover cloud models, invoke a shell or start a child.

## Launch and public fields

Accept exactly `noko workflow serve --runtime N --store ROOT --once --models`.
Freeze the canonical positive u64 and absolute private root at launch.
Reject mixed profiles, repeats, extra grants and wrong order with exit 2
before stdin, bind or store access. Preserve status by default and the
exclusive events mount. Keep file, catalog and work behavior unchanged.
Update offline help, discovery and their exact expectations together.

```graphql
type Query { sessionModels: SessionModels! }
type SessionModels {
  sessionId: String!
  journalRevision: String!
  modelRevision: String!
  terminal: Boolean!
  mode: String!
  default: ModelChoice!
  choices: [ModelChoice!]!
  steps: [StepModel!]!
}
type ModelChoice {
  adapter: String!
  model: String!
  profile: String
  effort: String
}
type StepModel {
  step: String!
  desired: ModelChoice!
  lastDispatched: ModelChoice
  dispatches: String!
}
```

Use inspect's id, journal_revision, model_revision and terminal. Keep IDs,
revisions and counts as decimal strings. Model revision counts accepted
history rows independently of the journal head.

* For binding v2 use mode `models`. Map base then alternate to choices.
  Base is default. Map the validated ROUTE_CLAUDE to `claude_code`.
  Profile and effort are null. These labels normalize the legacy CLI shape.
* For v3 use mode `profiles`. Preserve inspect's profiles order and default
  member even when it comes later. Reuse the exact profile, adapter, model
  and effort tuple including `unset`. Include only sealed members.
* Emit each agent step in plan order. Use modelswitch.desired and the
  dispatch count from inspect. Map last_dispatched to null exactly at
  zero dispatches. Otherwise use modelswitch.choose at the last dispatch
  revision D. Only matching requests anchored strictly before D apply.
  A later set can change desired without changing the dispatched choice.
  Every non-null choice must belong to this snapshot. Never infer a live
  process, a running override or an explicit request from equality.

Allow only these public identifiers and fields. Exclude journal digests,
fingerprints, request history, raw manifests, source, prompts, results,
arguments, executable and directory paths, environment, credentials and
other runs from data, errors and logs. Treat public names as identifiers
supplied for disclosure. Do not derive them from private strings.

## One read and absorbing outcomes

1. Reuse Oneshot, oneshot_identify and pinned serve_one_with_executor.
   Keep non-tty stdin with 64 lowercase hex bytes, LF and EOF. Announce
   only the ephemeral IPv4 loopback URL. Reserve the sole attempt before
   transport. Require exactly one matching Host and bearer. Return 401
   on identity failure. Denial and disconnect consume the attempt.
2. Mount only the schema above with gql.mount and gql.execute_json.
   Keep runtime_limits including 32 KiB body, 8 KiB document, one root
   and 64 KiB output. Use pinned parsing, operationName selection, whole
   document planning, fragment expansion, variable and directive coercion,
   validation and authorization before resolution. Require the exact
   non-null host principal, Query, underlying sessionModels and no arguments.
   Never authorize by alias or read in preflight. No request selects a
   run, store, profile, provider or revision. Preserve all engine checks
   on skipped and unselected paths.
3. Recheck admission in the resolver. Require runtimesession identification,
   check and first successful rs_dispatch on the live borrow. Count just
   before calling the injected inspect reader once with frozen ROOT and N.
   Refuse reentry. No status read, receipt fallback, cache or redispatch.
4. Share runhost's model_operation inspect path. Preserve private traversal,
   binding identity and policy digest, v2 or v3 manifest commitment, source
   digest, durable plan and agent mask. Retain the bounded short models.lock
   and resync_named of models.hist under lock. These existing durability
   operations are part of inspect. Never acquire run ownership, create,
   replace, repair or change stored content. Decode the identity-bound
   history against the correct mask and catalog. Require runstore.committed
   in inspect mode, matching header and identity, bounded dispatch collection
   and every anchor matched by revision and digest. Ignore staging files.
   Use this committed prefix even while the owner waits. Assume cooperating
   writers and private storage. Claim no coordinated rollback detection.
5. Settle once. Only a successful read and complete checked projection
   may yield a resolver value. Missing, unsealed, busy, unsafe, corrupt,
   mismatched, sync or projection failure gives Failed, RESOLVER and null
   data without details. Preserve engine errors for planning, allocation
   and output limits. Never truncate or deliver partial inventory. Interrupt
   outstanding grants as unavailable before finish. Denial, skip, failure
   and settlement permanently close further reads for this attempt.
   A late callback cannot revive a failed read or replace a settled result.
   Serialization or transport failure can suppress delivery after settlement.

## Code and lifetime boundaries

Keep schema, reader injection and projection in new runtime_models Darwin
files in odin/cmd/noko. Limit shared edits to dispatch, options, help and
gate wiring where possible. Keep diff and control independent. Put pure
admission and settlement decisions in odin/modelquery for native replay
without Darwin or GraphQL. Reuse runtimesession for lifecycle transitions.

Add a narrow typed inspect entry in odin/runhost with no set inputs.
Factor the validated snapshot and public choice and step accessors out of
model_host_darwin.odin for both renderers. Preserve CLI JSON, refusals and
set durability. Keep policy tables in modelswitch and codecs in runhost.
Never parse CLI JSON in production or duplicate a loader or parser.

Borrow plan and model storage only during synchronous projection. Copy
needed strings and lists into the checked request arena before return.
Check sizes and allocation errors. Release plan, wipe temporary source and
context, unlock and close descriptors on every path. Keep launch, schema
and principal alive through execution. Transport owns response and socket.
End the borrow before listener then service release. Wipe the token on
orderly exit. Keep handled exchange exit 0, setup or IO failure 1, deadline
124 at 60 seconds and hard alarm at 61 with kernel cleanup.

## Acceptance after approval

* Build fresh debug and `-o:speed` binaries. For each run real authenticated
  JSON POSTs to fresh listeners with disposable tokens. Use synthetic
  private stores with two distinct runs. At each quiescent barrier compare
  HTTP 200 data without errors against a separate
  `noko workflow model inspect --store ROOT --run-id N` process. Independently
  normalize the two shapes above. Compare exact keys, values, types, nulls,
  counts and order. Reopen after each change and after owner restart.
* Use scripted fake adapters and rendezvous files. Hold agent a in flight
  with b undispatched. Set a and b at revision zero to alternate. Expect
  revision one, both desired alternate, a last base and b last null.
  Release and check b's actual launch. Repeat a worker across dispatches.
  Check equal-anchor stability, supersession, untouched steps, exact retry,
  stale conflicting set, future revision, no change, non-agent, unauthorized
  model or profile, wrong mode and terminal refusal. Compare unchanged
  inventory after refusals. Exercise v3 with a non-first default, different
  adapters and a subset catalog. Verify launch records independently.
  Check restart around history rename and agreement with the selected image.
* Through the production executor count reads with a reader that changes
  on repeat. Require one for a root alias, nested aliases, merged nested
  fragments and inline fragments. Require empty data and zero for a skipped
  sole root. Exercise named selection, absent and unknown names, Boolean
  directive variables with defaults, missing required, null and wrong types.
  Reject cycles, incompatible selections, invalid skipped fields, extra
  arguments, mutations, subscriptions and foreign principals before reads.
  Check reciprocal isolation across status, events and models. Reject work,
  registry and private fields even under aliases. Check mixed valid and
  invalid selections in both orders. Two valid raw roots cost two before
  merging, including repeats, fragments and two operations with operationName.
  Expect RESOURCE_LIMIT for root_fields and zero reads. Assert exact pinned
  errors and counts for malformed JSON, depth, selection, body and document
  boundaries and amplified output after one read.
* Check wrong and duplicate Host and bearer, malformed stdin and framing,
  disconnect, slow client, timeout and second connection refusal. Exercise
  absent store, symlinks, unsafe modes, lock contention, swapped bindings,
  damaged manifest, source, history and journal, and a validly encoded bad
  old anchor. Require inspect refusal too. Compare stable names, bytes,
  modes, inodes and mtimes before and after reads. Assert zero additional
  launches and no private canaries on any channel. Track allocations, inject
  failures, check descriptor balance and lock release and reap all children.
* Run pinned deps.py before and after for existing owners and after creation
  for modelquery and replay. Check direct imports and compiler closure.
  Exclude host, store, command, provider, flowapi and GraphQL from pure
  decisions and replay. Keep GraphQL out of runhost and runhost out of
  flowapi. Compile external consumers of public decisions and inspect.
  Require private helper probes to fail for visibility alone.

## Proof and integration handoff

Run a Lean induction over request traces. Prove reads never exceed one.
Prove publication requires completed authorized preflight, one live grant
for the launch identity and a successful projection of that grant's
confirmed snapshot. Prove absorbing refusal and failed settlement exclude
later publication. Run boundary vectors against production decisions.
No admits or new axioms. Assume engine planning and inspect correctness.
The native checks cover those assumptions separately.

Model reservation, identification, preflight, skip, dispatch, read result,
projection, interruption, settlement and finish in Quint. Record init and
every action input. Run seeded Rust simulator traces and deterministic
witnesses for success, late denial, skip, foreign identity, failed read,
projection failure, interruption and repeated dispatch or settlement.
Replay decoded inputs through production modelquery and runtimesession
from a separate package. Compare acceptance, borrow, identity selection,
read count, settlement and publication at init and every step. Require
clean replay, targeted divergence for ignored identity, second read,
publication after failure and revival after interruption, then clean replay
again. Build failures never count. Retain seeds and minimize genuine failing
ITF regressions under tests.

Add `verify:graphql-models` to mise.toml and the test aggregate following
the graphql-events Raven wrapper. Include all scoped checks above. Preserve
existing gates, proofs, dependencies and gitlinks. Fail closed on missing
pinned tools or fixtures. Resolve `root=$(python3 -B scripts/odin_paths.py)`
before changing HOME. Use `mktemp -d "$root/run.XXXXXXXX"` with private
HOME, TMPDIR, TMP, TEMP and fixture paths. Separate builds, traces, mutants
and logs under .raven. Clean only owned scratch. Run foreground checks with
synthetic data and test loopback only. No live providers, real credentials,
user workspaces, UI or external services.

## Implementation map

* `odin/modelquery` holds the pure decisions, the Quint model, the Lean
  proof, the production replay and the replay mutant script.
* `odin/runhost/model_inspect_darwin.odin` holds the typed inspect entry and
  the snapshot accessors. `model_operation` takes an optional sink and the CLI
  renderer shares the adapter and effort spellings with it.
* `odin/cmd/noko/runtime_models_darwin.odin` holds the schema, the reader
  injection, the projection and the serve entry. Shared edits are the
  `--models` option, the dispatch line and the help text.
* `tests/graphql_models` holds the loopback acceptance, the external consumer
  and the public import probes. The gate reuses the model and launch-profile
  fixtures.

The verification node owns `git diff --check HEAD` and
`mise run --jobs 1 verify:graphql-models`. Record final exit status and
complete log path for each. The coordinator runs `mise run test` on integrated
sources. Acceptance remains open pending evidence and independent review.
