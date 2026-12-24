# Local provider catalog

First design only. Implementation requires explicit approval from independent
read-only design review. All checks below are planned. Acceptance stays open.

## Historical evidence and scope

Rust at `a5e62e1aa6e2420f1a24de437dcba95ebf516340` supplies separate evidence.
`tests/integration/cli_provider_contract.rs` checks repeated models, silent
writes, remaining providers on removal, an availability heading and rejected
options. It establishes no successful authentication. The GraphQL integration
mock checks scope, principal forwarding, origin and opaque errors.
`src/composition/providers.rs` lists registrations and filters custom models.
`noko-modelcatalog` reserves backend IDs, keys reports by instance and checks
the driver. Its sorted backend merge combines sources. File save can replace
an instance and file removal tolerates absence.

This lane uses explicit creation, guarded updates and exact deletion. It
exposes built-ins separately by ownership in the same view. It preserves
declaration order. Leave Rust file import, process discovery, remote registry,
remote model reports, account checks, pairing and network backends open.
No provider launch, shell, PATH search, environment lookup for keys, credential
handling or automatic refresh. Catalog membership grants no execution rights.

## One catalog and one owner per value

* `odin/providers` owns pure validation, built-in descriptors, ordered views
  and transition decisions. Use one descriptor table for driver, kind,
  reserved ID and model source across both transports and storage validation.
  Map Claude Code, Codex, Antigravity and explicit protocol adapters through
  `modelswitch.profile_spec`. Use `modelswitch.CLAUDE_PROFILE_MODEL` through
  that authority. Explicit-model routes contribute no invented default.
  Keep API and decision descriptors metadata-only. Reserve all 13 historical
  backend IDs, including unsupported ones. Reject unknown drivers and kind
  mismatches. Never infer Cursor ACP from Cursor API.
* `odin/localconfig` owns profile settings, revision and private admission.
  Its run and artifact leaves do not own registrations. Use a separate
  `odin/providers/store` adapter with pinned Hako SQLite. Its package name is
  `providerstore` because `store` already belongs to `odin/workboard/store` and
  package names must be unique in the combined CLI. Keep handles, SQL,
  migration and locks private. No change to settings or their revision.
* `odin/cmd/noko` composes the operator grant, provider CLI, passive source
  and one-request GraphQL host in provider-specific files. Both paths call
  the same checked operation. Keep GraphQL out of storage and all IO out of
  decisions. Keep workflow catalog, sessionModels and runhost independent.
  Preserve old model evidence verbatim. Never rewrite profiles, historical
  choices, immutable grants, provider wiring or Riela models. No fallback.

For each instance let D be its driver's current declared model IDs and C its
own custom declarations. Store C once in first-occurrence order. Project
`stableUnique(D ++ C)` by exact ID. A collision keeps the first position,
trusted capabilities and both source tags. Custom-only entries gain no
capabilities. Never union siblings by driver. Recompute from a single snapshot
on every open. Never persist a flattened built-in list. Order built-ins by
descriptor order then registrations by bytewise ID. A filtered view selects
only the exact instance. Removal cannot erase a shared declaration.

## Authority and transitions

Require explicit `--profile-dir ROOT --profile NAME` on the served form.
The CLI verbs may omit the pair as a unit and then use the default profile
(see `noko-default-root.md`).
Use existing private profile admission. Pin the absolute root, profile
identity, actor, read grant, permitted operation and expected catalog revision
before dispatch. Bind each actor to its operator-selected private namespace.
Never accept these values from HTTP. Validate owner, modes, ACLs, links,
directory identity, database and sidecars before use. Use fixed private
names and bound values. IDs never become paths. Reject swapped identities,
foreign schemas, corrupt rows and incomplete state. Reads never initialize,
repair or refresh. A genuinely absent database in a valid profile means
built-ins only at revision zero.

Use a per-namespace head, unique registration IDs, ordered child rows and
scoped observations bound to instance and driver. Require canonical decimal
`--expected-revision N` for writes. Hold bounded exclusive admission through
first creation and commit. In one write transaction reread identity, head and
targets, apply the production decision and compare-and-swap the head. Require
exact affected counts. Advance once per accepted mutation, including batch
refresh. Never wrap or reset after last removal. Reject exhaustion, stale
heads and duplicates. Roll back all precommit failures. Never retry a stale
write against a newer head. On uncertain commit or lost delivery report no
confirmed result and require reopen before another decision.

| Operation | Guard and observable result |
| --- | --- |
| `list`, `show ID` | Read only. Return snapshot and revision or one visible instance. Hidden and absent IDs fail identically on show. |
| `add --id ID --driver DRIVER` | Require a free nonreserved ID. Create one registration with no observation. CLI stdout stays empty. |
| `update ID` | Require a registration. Preserve omitted fields. Replace supplied model declarations after stable deduplication. Revalidate the full result and invalidate obsolete observations on configuration change. CLI stdout stays empty. |
| `refresh [ID]` | Require explicit observation authority. Select one visible ID or all visible entries. Return exactly the selected reports. Never edit descriptors or registrations. |
| `remove ID` | Delete exactly one registration with its models and report. Return the complete remaining list from that commit. Reject absent, repeated or built-in deletion. |

Only refresh may sample the trusted operator configuration. Use an injected
bounded lookup by namespace, ID and driver. Built-in observations are private
overlays. An explicit positive declaration means locally configured only.
Distinguish explicit unavailable, unknown and failed observation. No report
before refresh, missing evidence yields Unknown, and neither implies Available.
Retain safe failure codes and observation time across reopen. Reject mismatched
reports and source read failures atomically. Never infer authentication or
version from availability. Keep revision distinct from provider version.

## Public boundary

Use `noko provider` with the six verbs above. Support repeated
`--custom-model ID` and list JSON under `providers` with `id` and ordered
`custom_models[].id`. Include revision as a decimal string. Text removal
prints remaining `id:` rows. Refresh prints ID and `availability:`.
Success has empty stderr. Validate IDs against `[a-z0-9][a-z0-9/_-]{0,63}`.
Reject blank, control-bearing or reserved `default` model IDs. Bound bytes,
counts and arithmetic before allocation. Reject duplicate scalar options,
unknown fields, account, provider-name, proxy, label, endpoint and executable
overrides. For compatible API metadata accept only a symbolic
`--api-key-env` name matching `[A-Z_][A-Z0-9_]*`. Never dereference or
project it. Reject literal keys. Use exit 2 for usage, 3 for exists or stale,
1 for other failures. Emit one stable reason on stderr and empty stdout.
Reuse localconfig reason spellings where shared. Preserve distinct missing,
reserved, invalid, busy, exhausted, IO and uncertain outcomes internally.

Use an exclusive `noko provider serve --once` mount with the same profile
arguments and exactly one `--operation list|show|refresh|add|remove`.
Bind the authenticated caller to the launch actor. Grant only the required reads
and at most that mutation with its frozen revision. No configurable listener.
Reuse pinned odin-graphql one-shot transport, strict stdin token framing,
ephemeral IPv4 loopback, exact Host and bearer, deadlines and single attempt.
Consume denial and disconnect. Keep all other mounts unchanged.

| Grant | Underlying field | Payload |
| --- | --- | --- |
| Read list | `providers`, `modelCatalog(providerInstanceId: String)` | providers, revision, origin |
| Read show | `provider(instanceId: String!)` | provider, revision, origin |
| Operate refresh | `refreshProviders(input: RefreshProvidersInput!)` | selected list |
| Admin add | `saveProviderInstance(input: SaveProviderInstanceInput!)` | created provider |
| Admin remove | `removeProviderInstance(input: RemoveProviderInstanceInput!)` | remaining list |

Use optional instanceId only for refresh among mutations. Add requires
instanceId and driver and accepts customModels and symbolic apiKeyEnvironment.
Remove takes only instanceId. No GraphQL update or upsert. Require exact
principal, root kind and field at preflight and resolution. Use pinned
mount and execute_json with existing limits and one raw root. Plan the whole
document before IO. Validate operationName, aliases, fragments, directives,
variables, inputs and skipped selections. Dispatch at most once. No reads
on skip or denial. Reject malformed or ambiguous requests before effects.

Allow only instanceId, driver, builtIn, availability, failures, probedAt,
models and host-derived local origin on provider objects. Keep unsupported
account, authentication, label and version null if exposed. Models disclose
only public ID, source tags and declared capabilities. Keep local origin on
empty lists. Use transport 401 for invalid identity. Preserve pinned planning
errors. Map scope denial to `FORBIDDEN` with `scope_insufficient` and domain
failure to `PROVIDER_ERROR` with `provider operation failed`. No partial data.
Keep safe diagnostic reasons in private verification evidence. Never echo
raw inputs, backend errors, paths, actor, profile, environment names, tokens
or SQL in results, errors or logs.

## Acceptance after approval

* In both fresh debug and `-o:speed` binaries exercise real CLI processes and
  authenticated HTTP POSTs to fresh listeners. Cross-read after each write
  and restart. Assert exact keys, types, order, nulls, reasons, exits and
  streams against independent fixtures. Add `fixture` with two identical
  `--custom-model model-one` flags. Update with model-one and model-two twice.
  Expect exactly `[model-one, model-two]`. Also test z, a, z,
  overlap with D, replacement, same-driver siblings, a remaining registration,
  exact removal and re-add without stale reports. Check changed declarations
  after reopen with an injected catalog. Check production profile values
  against their authority. Reproduce the OpenAI symbolic-name refresh with
  no key lookup and the three unsupported CLI options with exit 2.
* Use two actors and two profiles with identical IDs and distinct canaries.
  Compare exact allowlists on every channel. Exercise positive, negative,
  missing and failed observations. Count actual reads, samples and commits.
  Check that all denied mutations leave zero changes including head, reports
  and absent files. Race CLI and HTTP writers at one head with a barrier.
  Require one winner, stale refusal after reopen and no lost rows. Test
  duplicate add, reserved IDs, stale remove after recreation, overflow,
  lock contention, unsafe paths, malformed rows, interrupted commits and
  durable recovery. Preserve failures with full sanitized diagnostics.
* Exercise production validation with aliased queries and mutations, nested
  fragments, skipped roots, invalid later fields, cycles, multiple operations,
  wrong variables, duplicate inputs, invalid JSON, malformed documents and
  boundary sizes. Check wrong and duplicate Host and bearer, foreign principal,
  wrong grant, forged authority, proxy injection, second connection and
  disconnect. Assert exact pinned errors and zero unintended dispatches.
* Borrow argv and request data only through synchronous dispatch. Copy SQLite
  values before stepping or finalizing. Use checked caller-owned allocation
  for snapshots and request-owned projections. Inject allocation and IO
  failures. Check rollback, cleanup, descriptor balance, listener shutdown,
  token wiping and leak-free release on every exit. Run pinned deps.py before
  and after for existing consumers and on new packages. Compile external
  public consumers and negative private imports. Require visibility-specific
  failures. Exclude store, command, GraphQL and Miko from pure code and replay.

## Proof and integration

Run a pinned Lean theorem by list induction for arbitrary D and C. Prove
exact membership, uniqueness and order by first index in the concatenation.
Prove by trace induction that rejection preserves state, successful writes
require matching authority, ownership, revision and operation guards, advance
once without overflow and preserve unrelated namespaces. Reads preserve state.
Check boundary vectors against Odin. No admits or new axioms. Storage,
transport and allocation remain native test obligations.

Model two namespaces, shared drivers, ordered declarations, reports and
bounded heads independently in Quint. Record init and all action inputs.
Require seeded traces and deterministic witnesses for every transition,
denial, stale race, exhaustion, removal, unknown refresh and reopen. Replay
decoded inputs only through public production decisions from a separate
package. Compare reason, state, revision, effects and ordered views at init
and each step. Require clean replay, then specific witness mismatches for
sorting, dropping declarations, leaking siblings, ignoring scope or revision,
overwriting duplicates, deleting built-ins and promoting Unknown. Require
clean replay again. Compilation failures never kill mutants. Retain seeds
and shrink genuine failures into replayed regressions under tests.

Localize dispatch and help changes. Append operator tags at integration
against the merged u8 tail. Check unique IDs, ordinal alignment, capacity,
discovery examples and index size. Preserve other lanes and test inventories.
Add `verify:providers` to mise.toml and the test aggregate with Raven setup,
Hako build, both binaries and every scoped check above. Keep pins, gitlinks,
existing proofs and gates intact. Fail closed on missing prerequisites.

Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
Use `mktemp -d "$root/run.XXXXXXXX"` for private synthetic HOME, TMPDIR,
TMP, TEMP and fixtures. Separate builds, traces, mutants and complete logs
under .raven. Clean only owned scratch. Run foreground only. Reap children.
Use test loopback only. No user data, services, GUI or live providers.
Verification owns `git diff --check HEAD` and `mise run --jobs 1 verify:providers`.
Record each final exit and complete log path. Incomplete logs leave the gate
open. The coordinator runs `mise run test` on integrated sources.
