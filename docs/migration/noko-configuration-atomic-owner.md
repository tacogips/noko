# One configuration transaction

First design for Noko `062a912`. Implementation requires explicit approval
from independent read-only design review. No check result is claimed here.

Use Rust `a5e62e1aa6e2420f1a24de437dcba95ebf516340` as the reference.
Follow the GraphQL configuration types, profile schema and authorization,
the server configuration store, provider, workflow paths and instance events,
and the server integration tests. Configuration belongs to Browser and App
in that schema. This local mount grants no other surface.

Combine [appearance](noko-configuration-graphql.md),
[profiles](noko-configuration-profiles.md) and
[administration](noko-graphql-admin-configuration.md).
Keep their independent gates, limits and refusal cases. This contract replaces
their competing writers, separate counters, per-profile HTTP state and
restricted selections on the new mount.

## Entry and authority

Insert one hook in the existing Darwin workflow serve dispatch in
`odin/cmd/noko/main.odin`. Keep every old line in order, all 115 entries,
managed and catalog behavior and the fallback. Inspect the whole serve tail
for configuration selectors before another handler can consume a mixed form.
Return to existing dispatch unchanged for unrelated arguments.

Proposed unified form

```text
noko workflow serve --configuration --profiles --profile-dir ROOT --allow FIELD --once [GRANTS]
```

Here `--profiles` selects the shared catalog within this grammar only.
FIELD is exactly one schema root below. Keep the old ordered tails
`--configuration --profile-dir ROOT --profile NAME --allow read|update-appearance --once`,
`--configuration-profiles --profile-dir ROOT --allow read|create-profile|switch-profile|remove-profile --once`
and `--configuration-admin NAME --root ROOT --once --allow FIELD [GRANTS]`.
Preserve their help, limited selections, grants and negative tests.
Only the old appearance form uses canonical positive decimal String revisions
and its existing ASCII color folding. Range check before conversion.
No document can select a compatibility mode. Reject misplaced, repeated,
missing, mixed or extra arguments with exit 2 before stdin, files or bind.
Standalone help exits 0 offline.

Reuse the one-shot host and its token framing, exact Host, Bearer and Origin
checks, deadlines, body limits and single spent attempt. Bind a fresh principal
to the live reservation, root, mode, grant and any fixed profile. Authenticate
before domain access. Require Read for configuration and Admin for mutations.
Operate cannot write. Scope alone never substitutes for the exact field grant.
Apply the admin draft's exact directory, storage, instance, workflow, source
identity and optional workdir operands only to their respective fields.
Check grant presence and kind before access. Compare dependent values after
the fence and before probing paths. A saved path or request is never authority.

Use public `gql.mount` and `gql.execute_json` from odin-graphql `081c612`.
Do not use `gql.execute_single_json` on the unified mount because that pinned
entry point rejects every alias. Old forms keep their current entry points.
Set `root_fields` to 1 at both mount and execution. The pin counts each root
field occurrence across all operations, including fragment expansions and
skipped selections. It therefore refuses a second root, a repeated root even
when it could merge, and an extra operation that selects a root. These fail
with the engine resource limit error before authorization or resolution.
Unknown roots and batches also fail before effects. Authorize the original
field name, never the alias. Accept valid root and nested aliases, named and
inline fragments, variables, defaults and concrete nested selections.

The limit does not prove that the one root is included. The host counts
authorizations and resolutions for each request. A write is eligible only
when both counts are one, the engine outcome is data without errors and one
candidate is staged. A query must also resolve once. Refuse a skipped root
with a validation error and publish nothing. Validate and coerce the entire
request before effects. Stage at most one decision. Complete execution and
bounded response allocation before publication. No secondary tokenizer,
query rewriting or hand-built response. The pin emits generic
`RESOLVER` errors. Carry the typed owner failure separately and map only
the matching error code and message through a bounded JSON codec on the
engine response. Use the Rust messages `invalid configuration`,
`configuration revision or profile changed`, `configuration action unavailable`
and `configuration operation failed` for invalid, conflict, unavailable
and I/O respectively. Preserve paths, aliases, null data and engine errors.
Reject encoding failure before commit. Test the actual wire bytes.

## Schema and effects

Query `configuration` takes no arguments. Each mutation takes one required
`input` of the named type. Each requires `expectedRevision Int!`.
All except HTTP require `expectedProfile String!`. HTTP rejects that key.
Unmarked fields below are required Strings. A question mark means nullable.
All roots return non-null Configuration except the three marked R which
return non-null ConfigurationRevision.

| Root | Input type | Other fields | Effect |
| --- | --- | --- | --- |
| updateAppearanceConfiguration | UpdateAppearanceConfigurationInput | colorScheme | Exact option membership |
| createProfileConfiguration | ProfileConfigurationInput | name | Copy active settings into a fresh member |
| switchProfileConfiguration | ProfileConfigurationInput | name | Select an existing member |
| removeProfileConfiguration | ProfileConfigurationInput | name | Unlink an inactive member from the catalog |
| updateAssistantConfiguration | UpdateAssistantConfigurationInput | assistance? vendor? model? | Validate the resulting catalog pair |
| updateHTTPServerConfiguration | UpdateHTTPServerConfigurationInput | configuredPort Int? isEnabled Boolean? | Patch global desired state |
| addWorkflowDirectoryConfiguration | WorkflowDirectoryConfigurationInput | path | R · Sorted unique insertion |
| updateWorkflowStorageConfiguration | UpdateWorkflowStorageConfigurationInput | directory? | Select storage or reset |
| updateWorkflowInstanceConfiguration | WorkflowInstanceConfigurationInput | identity workingDirectory? environmentFilePath? environmentVariableUpdates JSON? environmentVariablesToClear [String!]? environmentResolution JSON? clearEnvironmentResolution Boolean? workflowVariables JSON? | R · Patch the bound instance |
| registerEventSourceConfiguration | EventSourceConfigurationInput | identity source JSON! binding JSON! | R · Upsert by binding id |

Both result types expose `profile String!` and `revision Int!`.
Configuration also exposes the following exact fields. All children are
non-null except boundPort and workflowStorage. Lists have non-null items.
Use Strings unless indicated.

* profiles and workflowDirectories are String lists.
* assistant is AssistantConfiguration with assistance, vendor, model and
  modelCatalogs, a ConfigurationModelCatalog list with vendor and models
  as a String list.
* appearance is AppearanceConfiguration with colorScheme and options
  as a String list.
* server is HTTPServerConfiguration with Boolean isEnabled and restartRequired,
  Int configuredPort and boundPort, and state.
* workflowStorage is WorkflowStorageConfiguration with directory,
  defaultDirectory, Boolean isDefault and cliWorkflowHome.

Project one snapshot. Keep one trusted defaults table including current
Sonnet 5.6. Absent color reads as system. Accept only exact light, dark or
system on the unified mount. Reject padding and case variants. Validate
assistance as nonempty control-free text up to 256 bytes. Ports are 1 to
65535 before narrowing. With no managed listener report stopped, null
boundPort and restartRequired equal to isEnabled. Never use the transport port.
Null and omission leave optional patches unchanged except storage where
both reset, as does trimmed empty text. Preserve false, zero and empty
objects through coercion. A valid unchanged Rust patch advances once.
Keep legacy empty-patch refusals on their original forms.

Keep the admin draft's private absolute path checks and prepared storage
trees. Require workflows and packages. Exclude CLI home and unrelated roots.
No home expansion or automatic provisioning. Blank workingDirectory clears.
Replace workflowVariables with a bounded object. Enforce the saved inventory
tuple. Persist inert cron and event-input mapping as specified in the admin
contract. Refresh matching source ids within the instance. Reject non-null
environment fields including false clear flags, other event kinds, template,
secret, execution, routing and unrecognized payload fields. No silent drops.
These are local limits. Never project instance data or environment values.

## One durable owner

`odin/localconfig` owns the snapshot, codec, pure transition and Darwin
transaction. Reconcile `types.odin` and `pure.odin` once with both color
and admin data. Retain pure checks in configgraph, configprofiles and
configadmin without cycles or transport imports. The command host owns
GraphQL values and transport. Borrow inputs for one call. Copy retained
bytes into bounded owned storage. Release responses, scratch, pins and locks
on every exit. Keep filesystem helpers private.

Use one versioned, length-delimited root image at `ROOT/.profiles` for
an adopted catalog. Include the signed revision, active name, global HTTP,
sorted unique members, stable generation identities and complete settings
per member. Keep run_store, artifact_root, explicit defaults and unrelated
extensions. Preserve opaque extension bytes exactly. Never reuse a removed
generation or delete its data. Creation copies assistant and appearance.
Reset workflow paths and instance events as Rust does. Keep local data
leaves at fresh defaults and copy no files. Enforce local name syntax,
256 members and existing record budgets. Reject duplicate, missing,
active removal, malformed or over-budget targets as applicable.

Before adoption read the existing format=1 settings under the same root
lock. A standalone initialized NAME can continue using its single settings
image until catalog adoption. Shared bootstrap requires initialized default.
Use its revision, including a legacy 7, across all mounts. The draft's
synthetic catalog zero cannot override initialized settings. Rust starts
absent state at zero.
Local init stays at 1. Never synthesize a missing store. Read a valid
old index with all referenced members under ordered locks. For independent
old counters use one checked successor above their maximum on conversion
to invalidate old tokens. Expose that baseline on read without writing.
Reject conflicting global values, unrepresentable revisions, ambiguous
ownership and unknown legacy syntax without changing bytes. Preserve the
old strict decoder. Never infer membership by scanning directories.

For an existing index route every writer through conversion. For a single
default adopt on the first shared write. Once adopted, all
interfaces including config get/set, catalog locators and existing settings
readers resolve indexed members through that image. Old member files are
frozen inputs. Prevent direct generation paths from bypassing the owner.
Fail closed on missing or damaged adopted authority. Require a durable
adoption witness before allowing legacy fallback after migration, with
recovery bound to exact old and proposed identities. Sync a pending marker
before replacement. Under lock resume only from an exact old image or
finish sync for the exact candidate. Seal the marker before success.
A sealed marker forbids fallback. It carries no settings or independent
counter. Ambiguous evidence blocks writes. Test interruption on both
sides of that transition. No dual write
or automatic restore from a stale member.

## Decision and publication order

1. Deny unauthenticated or forbidden requests with the existing transport
   status and UNAUTHENTICATED or FORBIDDEN as applicable. Missing required
   inventory or path policy yields CONFIGURATION_UNAVAILABLE before mutation.
2. Pin the private root. Take the existing exclusive root lock then required
   profile locks in stable order. Verify named and held identities after
   locking and before publication. Retain owner, mode, ACL, device, link,
   no-follow and bounded read checks. Reload and validate the complete state.
   Storage faults and invalid persisted state give CONFIGURATION_IO_FAILURE.
3. Check the signed successor before the fence. At 2147483647 return
   INVALID_CONFIGURATION even for stale input. Otherwise compare raw
   expectedRevision and, when supplied, raw expectedProfile against active.
   Wrong or padded identity and stale or negative revision give
   CONFIGURATION_CONFLICT before target validation. Never trim, fold or
   resolve a request profile as a path. Recheck any bound member generation.
4. Validate targets and budgets. Return INVALID_CONFIGURATION for bad values
   and CONFIGURATION_UNAVAILABLE for unsupported resources. Build and
   project the candidate at exactly old revision plus one, even for R.
   Refusal publishes nothing. Reads never repair, initialize or rewrite.
5. Stage exclusively on the same filesystem. Write fully, sync and verify
   the private file. Recheck the old image, lock, root, member and granted
   directory identities. Publish by one atomic replacement with guarded
   creation for absence. Sync the parent under lock before releasing success.
   Preserve old bytes and inode on pre-publication failure. Clean only
   proven owned staging. After a late error reread under lock. Retry sync
   only for the exact proposed generation. Report success only on confirmed
   durability. Otherwise report IO failure with uncertain outcome and require
   reread. Never roll back over a winner or retry the mutation automatically.
   A lost response cannot undo a commit.

## Acceptance before integration

* Run real pinned debug and `-o:speed` binaries on fresh synthetic stores.
  Query, write dark, create other, switch, patch assistant and HTTP, switch
  back and remove other. Check copied color, independent assistant, global
  HTTP, sorted membership, fresh generations and untouched leaves after
  every reopen through GraphQL and the non-GraphQL reader. Reject a stale
  write through another mode. Race two processes at one revision including
  config set. Require exactly one durable increment and one loser. Reopen
  after interruption before rename, after rename and during sync. Compare
  process status, wire outcome, disk and retry behavior independently.
* Port the Rust revision 7 dark fixture. Insert z, a and duplicate a through
  10, select storage at 11, create and switch to other, switch back and reset
  at 15. Use granted absolute paths. Test missing children and replacement
  sentinels without provisioning. Refuse the original instance patch with
  synthetic environment updates intact. Then omit those updates and test
  the granted working directory and opaque instance variables with
  number 3 and cron event and binding with enabled and mirrorToHumanInput.
  Verify reopened private values, stale replay, wrong workflow, sourceId,
  malformed enabled, revoked inventory and public redaction.
* Exercise all eleven roots with exact response selections, aliases, fragments,
  literal and variable Int boundaries, nulls, duplicate keys, wrong types,
  hidden roots and invalid child fields. Through the real binary prove that
  aliased roots and nested fields succeed and keep alias keys in data and
  error paths. Require refusal with unchanged bytes for two aliased roots, a
  repeated root, a second operation and a skipped root. Cross stale and wrong
  identity with bad targets and exhaustion. Retain every legacy denial. Replace obsolete
  separate-counter assertions with stronger shared revision and preservation
  checks. Keep original fixtures and independent gates.
* Probe missing and mixed grants, foreign principals, lock contention and
  replacement, unsafe permissions, symlinks, hardlinks, corruption, truncation,
  unknown extensions, allocation failure, short writes and response overflow.
  Check restoration and untouched sentinels. Use independent public importers,
  private import failures, transitive dependency checks and tracking allocators.
  Review duplicated defaults, hardcoded results and long dispatch branches.
* Extend existing proofs. Run warning-free Lean on the actual ordered
  comparisons. Prove bounded successor, refusal identity, exact frame of each
  patch and impossibility of two successes from one revision across modes.
  Exercise zero, maximum and stale cases. Model the same state in Quint with
  grant, operation, inputs, lock owner, generation, budgets, staged, visible
  and durable images, interruption and recovery. Require deterministic
  witnesses for each branch. Replay decoded inputs through public production
  decisions from a separate package. Compare all observables after init and
  each step. Kill mutants for fence order, case folding, split counters,
  generation reuse, lost fields, double increment and premature success.
  Proof and replay do not establish native filesystem durability.

Keep all processes, HOME, XDG, databases and temporary paths in isolated
private Raven runs per AGENTS.md. Separate build, trace, scratch and cleanup.
Use only fixture children and ephemeral IPv4 loopback. No real credentials,
providers, user files, external services, UI, workflow execution or publication
outside the fixture. Fail closed on missing pinned tools or incomplete logs.

After approval add only `verify:configuration-owner` to the incoming tasks
and include each once in `test`. Preserve prior order, definitions, flags,
Miko `7d9eb47`, Hako SQLite and all gitlinks. No Turso. Verification owns
the supplied diff, vet, receipt and preview checks and the serial owner,
graphql-configuration, configuration-profiles, configuration-admin and
localconfig gates. Record complete log paths and exit statuses. The
coordinator runs `mise run test` on integrated sources. Leave failed or
unverified requirements open for independent review.

## First implementation increment

An earlier verification run passed the six owner store tests and four of the
five host tests in the checked build. It stopped at the fifth. That test sent
an HTTP mutation without its HTTP grant. The fixture now supplies the grant
and server setup refuses an administrative field without it. The owner replay
runner now releases its state, which its leak check requires. The model input
field `val` is now `value` because `val` is a Quint keyword. These corrections
have not been compiled or run. The later steps of the owner gate and the four
other scoped gates still need a run.

Integration notes

* `odin/localconfig/owner.odin` holds the pure image and transitions.
  `owner_darwin.odin` holds the lock, the adoption witness and publication.
* A ROOT is adopted by its first successful unified mutation. Older readers
  and writers then go through the same image.
* `main.odin` has one unified hook before the older configuration hooks.

Compatibility changes after adoption

* The older profile mount now copies color and assistant into a new member.
* Every older writer compares against the one shared revision.
* A generation directory is no longer accepted as a public locator.

Open requirements

* An older writer on an existing index does not yet convert it. Its separate
  counters remain until the first unified mutation. This differs from the
  approved routing rule. The older separate-counter tests are unchanged.
* The real CLI gate ports the Rust revision 7 fixture. It differs in four
  ways. Paths are absolute. Storage trees must already exist. Environment
  fields are refused. A template mapping is unavailable rather than invalid.
* The Quint model and replay cover the fence, transitions and interruption.
  They do not cover grants, lock ownership, generations or budgets.
* The owner gate has an outside importer and a private import probe. Its
  negative cases cover grants and authentication but not the full matrix
  in the plan above.
* Interruption is tested with package fault injection. The real CLI test only
  stops a launch before its request.
* Converting a very large older index can exceed the file descriptor limit.
  It then fails without writing.
