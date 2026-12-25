# Local model list and show

Typed registration amendment on `062a912`. Independent read-only design
review must explicitly approve this plan before coding. Acceptance is open.
This amendment supersedes the provider freeze and the no-update rule in
`noko-providers-graphql.md` only for the changes below. Preserve the
integrated dispatch, CLI behavior, catalog comparisons and earlier gates.

## Typed registration contract

At `a5e62e1`, `providers/types.rs` defines nullable save fields.
`tests/integration/providers_graphql.rs` checks all six signatures,
principal forwarding, scope, trusted origin and opaque failure using a mock.
Its ID-only save establishes input shape. It proves no persistence.
`src/composition/providers.rs` rejects non-null label, account, provider
name and proxy. Public registration labels are a proposed extension.

* Admit `serve --once --operation update` through parsing, initialization,
  root authorization, decoding and single-provider projection. Only Admin
  add and update grant the mutation `saveProviderInstance`. Add requires a
  free nonreserved ID and known driver. Update requires an existing owned
  registration. Never switch operations on absence or conflict.
* Authenticate the one-shot bearer and exact session principal. Bind it to
  the admitted profile, actor, operation and mandatory canonical launch
  `--expected-revision` for writes. Recheck principal, kind and underlying
  field at resolution. Reject client authority, remote and revision overrides.
  The historical input has no revision. Compare the frozen value to the
  actor's actual head inside the transaction before merging. Reject stale
  and exhausted heads. Never substitute a fresh head or retry.
* Require `input: SaveProviderInstanceInput!` with `instanceId: String!`.
  Accept nullable strings `driver`, `label`, `account`, `providerName`,
  `providerProxy`, `apiKeyEnvironment` and nullable `customModels: [String!]`.
  Omitted and null optional values preserve prior data. On creation they
  supply no value. Reject non-null account, providerName and providerProxy
  even if empty. Never silently discard them. Keep CLI option refusals.
* For typed updates preserve owner, ID, built-in status and driver.
  A supplied driver must match. Keep existing direct CLI driver semantics.
  Overlay only supplied mutable values on the checked row. Allow a public
  nonblank UTF-8 label of at most 128 bytes without controls. Validate the
  symbolic environment name against the effective driver. Never resolve or
  expose it. Validate every model and raw count before stable deduplication.
  A list replaces all custom declarations. Only an empty list clears them.
  Reject invalid values even beside valid changes. Revalidate the full row.
* Preserve reports on identical saves including ID-only updates. Drop the
  target report on effective configuration change. Advance the head exactly
  once per accepted save, including identical saves. Preserve siblings,
  foreign owners, defaults and bindings. Return only the committed target
  and new revision when selected. Roll back every precommit failure.
  Require reopen after uncertain commit or lost delivery.

`odin/providers` owns bounded registration values and pure patch validation.
`odin/providers/store` owns lossless label storage and snapshot checks in
the existing Hako transaction. Preserve old unlabeled rows as absent labels
and retain labels across CLI writes. Recognize exact old and new schemas.
Use the new schema for fresh stores. Keep old stores on their existing
schema. Reject a label write there before mutation. Test both formats and
reject mixed schemas. No automatic migration. Keep handles private.
`odin/cmd/noko` owns the typed adapter, grant and response. Copy borrowed
inputs before retention. Release owned plans and buffers on every exit.
Keep GraphQL and storage out of pure decisions. Reuse the same catalog.

## Request and response checks

Enforce one raw root inside `provider_execute_proc` even with wider caller
limits. Keep stricter limits. Use the pinned schema planner before dispatch.
Validate the entire JSON envelope, operation selection, variables, defaults,
literal inputs, duplicate keys, aliases, fragments, directives and nested
output types including skipped branches. Check field arguments, required
subselections, scalar leaves, conflicts and bounds before `provider_apply`.
Use the same checked plan and coerced values for execution. No speculative
resolver writes. Skip and denial perform no store access. State-dependent
checks may read under lock. Decide and validate the prospective projection
before writing. Commit by exact affected counts and head compare-and-swap.

| Root and minimum scope | Non-null result |
| --- | --- |
| Read `modelCatalog(providerInstanceId: String)` | `ModelCatalogPayload!` |
| Read `providers` | `ProviderListPayload!` |
| Read `provider(instanceId: String!)` | `ProviderPayload!` |
| Operate `refreshProviders(input: RefreshProvidersInput!)` | `ProviderListPayload!` |
| Admin `saveProviderInstance(input: SaveProviderInstanceInput!)` | `ProviderPayload!` |
| Admin `removeProviderInstance(input: RemoveProviderInstanceInput!)` | `ProviderListPayload!` |

Keep exact launch grants within these scopes. Refresh accepts optional
`instanceId`. Remove requires it. Project selected aliases only under
`data`. List envelopes contain `providers: [ProviderInstance!]!` and single
envelopes contain `provider: ProviderInstance!`. Keep decimal `revision: String!`
and nullable envelope `origin`, populated locally even on empty results.

* `BotOrigin` requires remote, verified, connection and observedAt.
  Use one trusted host timestamp in RFC 3339 and authenticated local
  connection facts throughout the response. Keep serverId and serverName
  nullable. Never treat response time as probe evidence.
* `ProviderInstance` requires instanceId, driver, builtIn, failures, models
  and origin. Return the stored public label and evidenced availability
  and probedAt. Keep account, authentication and version null without
  disclosable evidence. Never infer them from configuration or revision.
* `CatalogModel` requires id and non-null string lists with non-null items
  for sources, reasoningEfforts, serviceTiers and modes. Use empty arrays
  for undeclared capabilities. Support nullable label, observedAt and
  origin from trusted model evidence only. Keep CLI entry fields unchanged.

Keep HTTP 401 for missing or invalid identity, executor `UNAUTHENTICATED`,
`FORBIDDEN` with `scope_insufficient`, pinned validation errors and opaque
`PROVIDER_ERROR` with `provider operation failed` for domain failures.
No partial success, echoed private values, input dumps or backend details.

## Amendment acceptance

1. Extend existing provider native cases, `tests/providers/check.py` and
   `tests/model_list` in place. Check all six schema signatures and nested
   types. Run real one-shot HTTP fixtures in both binary modes. Compare
   inline saves with named operations using whole input and field variables.
   Assert exact envelopes, aliases, nulls, lists, timestamp consistency,
   trusted actor and one dispatch. Check canaries across all streams and logs.
2. Add an API registration with label, symbolic name and duplicate models.
   Refresh, save ID alone, change label alone, change environment alone,
   replace models without driver, then clear with an empty list. Include
   explicit nulls and matching driver. Reopen independently after each
   step. Compare full private state, reports and head with expected values,
   fresh provider and catalog queries, provider CLI and model list/show.
   Include CLI update, two owners, siblings and removal. On an old schema
   verify unlabeled reads, ordinary updates and atomic label refusal.
3. Send malformed JSON, duplicate and unknown fields, wrong variable types,
   missing required values, null list elements, invalid final models,
   unsupported metadata, forged identity, wrong grants and invalid late
   selections through the same fixtures. Include fragments and skipped
   fields. Require zero applies for preflight failures. Separately call
   the real executor with a wider root limit and two individually valid
   aliased saves at a valid head. Require root rejection and zero applies.
   Show each succeeds alone on an equivalent fresh fixture.
4. Test duplicate add, missing update, immutable mismatch, reserved ID,
   stale and exhausted heads, stale replay after recreation and concurrent
   CLI and HTTP updates at one head. Require one race winner. For refusals
   check zero writes and samples, absent files stay absent, existing bytes
   and reopened state match the baseline or sole winner. Check rollback,
   allocation failure and cleanup. Distinguish checked attempts from commits.
5. Extend the existing model-list gate without changing provider test counts
   or prior proof obligations. Prove in Lean that overlay preserves every
   omitted and immutable field, replaces only supplied fields and preserves
   other rows. Prove the head and rejection laws above. Compare executable
   vectors with public Odin decisions. Extend Quint and production replay
   with presence, authority, plan validity, conflicts, reports and reopen.
   Require deterministic witnesses killing reset-on-omission, add overwrite,
   stale acceptance and write-before-validation mutants at their actual
   production boundaries. Test transport and durability directly. Keep
   formal evidence separate from process observations.

### Implementation notes

A label change is a configuration change and drops the target report.
Fresh stores use `user_version` 2 with a label column. Earlier stores keep
version 1 and answer a label write with the reason `unsupported`.
A write is refused before it starts when a caller lowers an output budget
below the host limits. The host budgets grew for the added payload fields.
The overlay and head theorems are in `ModelCatalog.lean`. The `typed_run`
witness covers presence, authority, conflicts, reports and reopen. Lean
vectors and native Odin tests are separate evidence with no generated link.
Allocation failure is not injected into the typed host path.

## Public contract

Rust `a5e62e1` supplies the parser and renderer in `src/commands/catalog.rs`.
The surface inventory lists four options for `Cli.model.list`. The command
implements two. Show is a paired parser action with no separate inventory row.

* Accept `noko model list [--provider NAME] [--output text|json]` and
  `noko model show ID [--output text|json]`. Require the action first.
  Allow either option order and output before or after the show operand.
  Default to text. Compare values exactly. Show takes one positional ID.
* Support local reads only. Reject inventory-only `--scope` and
  `--all-remotes`, even with a local value. Reject host selectors, save
  options, `--id`, provider on show, extra operands, unknown actions,
  duplicate flags, missing values and invalid formats before any IO.
  An explicit empty provider is invalid. Preserve presence separately.
* As a local extension accept the provider pair `--profile-dir ROOT` and
  `--profile NAME` once together on either action. Neither selects the
  default profile under `HOME/.noko/nokoapp`, read through the same List
  admission and creating nothing (see `noko-default-root.md`, which replaces
  the earlier rule against inferring a profile from HOME). Only an unset or
  empty HOME means built-ins with zero store access. Partial or invalid
  selectors fail. Never downgrade a failed private read.
* As a second local extension accept `--actor ACTOR` at most once on either
  action. It requires the profile pair. It defaults to `local` when omitted,
  like `noko provider`. Validate it with `localconfig.valid_name`. An actor
  without the pair, a duplicate, a missing or empty value or an invalid name
  exits 2 before any IO. The actor selects the owner namespace read from
  `providers.db`. It grants no other authority.
* Success exits 0 with empty stderr. Usage exits 2. Invalid provider syntax
  gives `provider_instance_invalid`. A valid absent instance gives
  `provider_unknown` and an unmatched show operand gives `model_unknown`,
  both exit 1. Admission, storage, allocation and delivery failures exit 1.
  Emit one safe diagnostic and no stdout on pre-delivery failure. Buffer
  the checked result before writing. A broken pipe cannot retract bytes.

List JSON is one compact object with only `models`, always an array.
Sort object keys recursively. Show JSON is one bare entry in declaration
order. End each with LF. Require exactly these fields in declaration order.

| Field | Type and value |
| --- | --- |
| `id`, `label` | Strings. Use the exact ID for both in the supported store. |
| `backend` | ExecutionBackend wire string. Map `openai`, `openrouter`, `typesafe` to `open-ai`, `open-router`, `type-safe`. Keep `opencode-acp` and other canonical driver IDs unchanged. |
| `reasoning_efforts` | Array of declared strings after the merge rules below |
| `options` | String to string object. Empty for current declarations. |
| `sources` | Ordered array of distinct source names with historical capitalization |

Render text from bare entries. Print sorted keys as `id: value` lines.
Print container headings such as `sources:` even when empty. Indent children
two spaces and print array strings one per line. Append a blank line after
each list object only. An empty list prints zero text bytes.

## Selection and precedence

Put the new pure merge, filter, show selection and legacy rendering in a new
package `odin/modelcatalog`. It imports `odin/providers` and takes a checked
snapshot as input. Limit provider edits to the amendment above. Add no
`@(test)` procedure to it or to `odin/providers/store`. The frozen
`verify:providers` gate counts their tests. Both consumers use `view_at`,
`instance_models` and the same validated snapshot. Use `driver_default`
through `modelswitch.profile_spec` including active Claude Sonnet 5.6.
No second model table, old Rust defaults or invented explicit-model IDs.
The 13 reserved backend names imply neither 13 models nor execution rights.
Keep immutable Miko bindings, workflow choices and sessionModels separate.

1. In the CLI resolve a recognized backend first, then a valid exact
   registration to its driver. Use only evidenced vendor mappings from
   `src/composition/providers.rs`. Never infer Cursor ACP from Cursor API.
   No filter selects all drivers. A known driver with no rows succeeds.
   As in `registry.rs`, include all visible siblings of the selected driver.
2. Group by canonical backend ID and exact model ID. Sort keys ascending
   by UTF-8 bytes in that order, before wire renaming. Show returns the
   first matching ID across that order. Never collapse across backends.
3. Follow `merge.rs`. Union tags in `Default`, `Manifest`, `Reported`,
   `Custom` order. Later sources win the row. Within a source the greatest
   compact serialized input in Rust field order wins after byte comparison.
   Reported label and options override even Custom. Keep efforts only for
   Codex, OpenAI and Antigravity. A custom winner contributes no efforts.
   Map current profile defaults to Default and registrations to Custom.
   Equal-rank duplicates today have identical public data. Manifest and
   reported model payloads lack durable support. Reject attempts to supply
   them. Test the general precedence separately from reachable store cases.
4. Preserve the provider projection for GraphQL `modelCatalog`. Omission
   selects all visible instances. A supplied ID selects exactly that
   instance, unknown yields an empty collection and empty string fails.
   Keep descriptor then registration order and stable unique defaults
   followed by own custom declarations. Built-ins exclude custom-only IDs.
   No sibling tags leak. Preserve lowercase tags and trusted declared
   effort on overlap. This capability describes the default even when
   the legacy CLI custom winner has empty efforts. Compare the CLI with
   the normalized union of these views, never a single sibling response.

## Package ownership

| Path | Contents |
| --- | --- |
| `odin/modelcatalog/*.odin` | Pure candidates, merge, filter, order, show match, text and JSON |
| `odin/modelcatalog/modelcatalog_test.odin` | Native unit tests including allocation failure |
| `odin/modelcatalog/proofs/ModelCatalog.lean` | Selection and precedence theorems |
| `odin/modelcatalog/model.qnt` | State, reads, writes and refusals |
| `odin/modelcatalog/replay/main.odin` | Replay through public `modelcatalog` and `providers` procedures |
| `tests/model_list/check.py` | Real executables, loopback GraphQL and public store consumer |
| `tests/model_list/replay_check.py` | Trace replay and targeted mutants |
| `tests/model_list/probe_ok`, `probe_private` | Public import boundary |

`odin/cmd/noko` only parses argv, reads the store and writes the result.
Add no `@(test)` procedure there. Cover the command through process tests.
The existing `providers` model, proof and replay keep their paths and content.
`verify:model-list` runs `odin test odin/modelcatalog`, its Lean proof, Quint
spec and replay, then both executable modes. Check that `odin/modelcatalog`
imports no storage, command, GraphQL or Miko package. Check that
`odin/providers` does not import `odin/modelcatalog`.

## Authority and lifetime

Compose in `odin/cmd/noko`. Add one exact `model` branch beside the incoming
`provider` branch before fallback. Preserve every prior line in order,
root help, workflow model behavior, all 115 operator entries and discovery
bounds. Reuse provider List admission and one revision through
`odin/providers/store` and pinned Hako SQLite. No Turso or store migration.
Only an absent database under valid admission means revision zero.
Reads never create, mutate, repair, refresh or sample. Refuse unsafe files,
wrong owners, corrupt data and mismatched reports. Preserve one-shot
GraphQL read grants, authenticated principal, local origin and opaque errors.

Keep declarations visible during unavailability. Only persisted evidence
for this owner, instance and driver supplies observation state and time.
Preserve null, unknown, configured, unavailable and failed distinctly.
Configured proves no liveness. Invalidate obsolete observations on change.
Do not present stale data as current. Independent disabled flags, expiry
policy and live reports are unsupported. Reject unsupported inputs explicitly.
Never equate unavailable with disabled. No status fields in legacy JSON.

Borrow argv and snapshot strings through synchronous rendering only.
Keep SQLite handles private. Copy GraphQL values into the request arena.
Bound candidate counts before allocation. Check lengths in Odin int before
conversion. Release caller-owned buffers on every path. Fail on truncation.

## Acceptance after approval

* Reproduce `tests/integration/cli_catalog.rs` with real pinned debug and
  `-o:speed` executables. Check nonempty anonymous JSON with string IDs,
  readable text, repeated output refusal and unknown-fixture-model failure.
  Add byte goldens for both actions, escaping, empty collections and every
  malformed case above. Reject duplicate JSON keys, extra keys, nulls,
  wrong types and private canaries on every channel.
* In each mode compare executable reads, authenticated loopback
  `modelCatalog` and a separate public store consumer reopening the same
  private profile at every step. Compute expectations independently.
  Start absent. Add Codex fixture with z, a, z and a default collision.
  Add a sibling and another driver sharing an ID. Compare built-in and
  instance filters, first show match, reversed insertion order and restart.
  Replace custom models by supported revision-guarded update. Remove and
  re-add. Require restored defaults, surviving siblings and no old report.
  Check exact heads and unchanged data after reads and rejected writes.
* Cover two owners with `--actor` on the CLI, `noko provider serve --actor`
  for `modelCatalog` and the same actor in the store consumer. Require the
  omitted actor to equal `local` and no rows to cross owners. Cover every
  actor refusal above.
* Cover foreign profiles, unavailable observations, unsupported
  disable requests, stale revisions, malformed rows, denial, anonymous HTTP,
  allocation failure and broken output. Assert zero unintended dispatches,
  leaks or handle imbalance. Use synthetic PATH traps and instrument file,
  launch, environment and connection attempts. Permit only fixture loopback.
  No probes, shell execution by the product, keys, user data or endpoints.
* Run pinned package `deps.py` before and after. Require public imports and
  visibility-specific negative checks. Keep storage, host, GraphQL and Miko
  out of pure decisions and replay. Check linked binaries and guard against
  duplicate model literals or bypassing profile policy.
* Run warning-free Lean proofs in `odin/modelcatalog/proofs` without
  placeholders or new axioms. Prove by induction on candidates that each key retains the
  maximum source and byte tie-break, union of tags and maximal report
  override. Prove exact driver restriction, unique sorted keys, least
  matching show key or absence, and no foreign custom-only instance row.
  Compare executable Lean and Odin vectors including prefix ties and
  non-ASCII bytes. Serialization, IO and allocation remain native checks.
* Model two owners, siblings, collisions, revisions, observations, reopen,
  reads, writes and refusals independently in Quint. Record init and every
  input. Require seeded traces and deterministic witnesses for each branch.
  Replay inputs only through public production decisions. Compare state,
  reason, effects, head, selected rows, order, tags and efforts after each
  step. Require specific mismatches for reversed precedence, wrong sort,
  last match, sibling leakage, empty-as-absent, stale acceptance and
  capability promotion. Require clean replay before and after mutants.
  Compilation failure earns no coverage. Shrink and replay real failures
  before retaining minimized cases under tests.

## Support boundary and gaps

The inventory lists four options for `Cli.model.list`. `--provider` and
`--output` are implemented. `--scope` and `--all-remotes` are global inventory
fields and exit 2. No command count or discovery bound changes. Cross-host
listing, manifest models, reported models, custom model labels and options, disable
flags and expiry remain unsupported. Attached `--name=value` forms are
accepted as in the pinned scanner. `noko model --help` and the help of each
verb are described in [command help and agent guides](noko-help.md). That slice
is written but not yet built or tested.

The process tests trap PATH executables and proxy connections and check the
synthetic HOME for writes. They do not trace file opens, environment reads or
direct connections. Allocation failure is covered natively in the pure package
only. The tests under `tests/model_list` also build a `consumer` package.

## Integration handoff

Add only `verify:model-list` once to the mise test aggregate. Keep all
incoming tasks, provider gate, pins, flags, proofs and gitlinks intact.
Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
Use `mktemp -d "$root/run.XXXXXXXX"` for private TMPDIR, TMP and TEMP.
Separate owned Raven run directories under `.raven` for builds, traces,
synthetic HOME, XDG, databases, scratch and logs. Clean only owned scratch.
Run foreground and reap children. Missing prerequisites fail closed.

Verification owns the supplied diff, Odin vet and joint input checks and
`mise run --jobs 1 verify:model-list ::: verify:providers ::: verify:graphql-models`.
Record final exits and complete log paths. Incomplete evidence leaves
acceptance open. The coordinator runs `mise run test` after integration.
