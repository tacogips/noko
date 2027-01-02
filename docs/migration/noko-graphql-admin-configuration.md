# Administrative configuration mutations

The independent read-only design reviewer approved this plan. The implementation
notes at the end record what was built. Check results belong to the verification
node and are not claimed here.

## Authority and dispatch

Add one branch in the Darwin `odin/cmd/noko/main.odin` workflow serve dispatch.
Keep catalog precedence. Catch misplaced admin flags before fallback. Accept
only standalone `--configuration-admin --help` or the following ordered form.

```text
noko workflow serve --configuration-admin NAME --root ROOT --once --allow FIELD [GRANTS]
```

FIELD is one literal mutation below. Directory addition requires `--directory DIR`.
Storage requires `--storage DIR` for the exact target including a reset target.
Instance and event require `--instance ID --workflow W --source-identity S`.
Only instance may append `--workdir DIR` for a nonempty working directory.
These operator assertions supply one trusted inventory entry for NAME.
Reject missing, mixed, duplicate, reordered or surplus operands and flag values
in operand slots before stdin, bind or file access. Help exits 0 and misuse 2.
Keep `--profiles`, `--configuration`, query `configuration`, appearance and
profile lifecycle outside this mount. Preserve operator tables and old routes.

Reuse the [one-shot host](graphql-runtime.md) and control transport. Require
the existing non-tty token framing, deadlines, ephemeral IPv4 loopback URL,
exact Host and bearer and one spent attempt even on disconnect. Bind a fresh
subject to the live reservation, admin scope, locator, field and all grants.
Check identity with `oneshot_identify` before execution. Reject bad transport
identity with 401. Deny absent, foreign, retired or insufficient principals
and mismatched grants before opening settings or probing supplied paths.
Never derive authority from input, aliases or persisted paths.

Mount pinned `vendor/odin-graphql` input objects and JSON through its public
schema, authorization, coercion, execution and response APIs. Use the real
query name if a schema anchor is required and always deny it here. Require
one effective mutation root. Reject batches and multiple root aliases before
publication. Validate the whole document, operation choice, variables and
nested selections. Resolve to a staged candidate only. Finish bounded response
encoding and check for errors and exactly one authorized decision before
commit. Release success only after durable publication. Destroy both response
and request storage on every exit. Never parse by substring or echo input.

## Wire contract and checked effects

Use Rust `a5e62e1aa6e2420f1a24de437dcba95ebf516340` surface `catalog_rows.rs`,
GraphQL `configuration.rs` and server `configuration/{provider,workflow_paths,instance_events}.rs`.
Each root takes one non-null `input` of the named type. All require
`expectedRevision Int!`. All except HTTP also require `expectedProfile String!`.
HTTP has no profile argument. Strings are the default type below. A question
mark means nullable. Omission and null leave patch fields unchanged unless
specified. Preserve explicit false, zero, empty strings and empty objects
through validation. Reject unknown keys, duplicate keys and empty patches.

| Mutation | Input type and additional fields | Result |
| --- | --- | --- |
| updateAssistantConfiguration | UpdateAssistantConfigurationInput · assistance? vendor? model? | Configuration |
| updateHTTPServerConfiguration | UpdateHTTPServerConfigurationInput · configuredPort Int? isEnabled Boolean? | Configuration |
| addWorkflowDirectoryConfiguration | WorkflowDirectoryConfigurationInput · path | ConfigurationRevision |
| updateWorkflowStorageConfiguration | UpdateWorkflowStorageConfigurationInput · directory? | Configuration |
| updateWorkflowInstanceConfiguration | WorkflowInstanceConfigurationInput · identity workingDirectory? environmentFilePath? environmentVariableUpdates JSON? environmentVariablesToClear [String!]? environmentResolution JSON? clearEnvironmentResolution Boolean? workflowVariables JSON? | ConfigurationRevision |
| registerEventSourceConfiguration | EventSourceConfigurationInput · identity source JSON! binding JSON! | ConfigurationRevision |

* Require nonblank control-free assistance up to 256 UTF-8 bytes. Validate the
  resulting vendor and model together against the offline host catalog. Retain
  current Sonnet 5.6. Never launch an assistant or alter launch policy.
* Accept ports 1 through 65535 before narrowing. Store desired HTTP settings
  for this locator only. Rust shared them globally. Never inspect or change a
  live listener. The one-shot socket is unrelated. Use null boundPort, stopped
  state and restartRequired equal to desired isEnabled.
* Insert an existing granted directory in sorted unique order up to 128.
  A duplicate succeeds once per accepted request and advances revision.
  Storage omission, null or trimmed empty resets to the profile default.
  Require an existing prepared storage tree with safe workflows and packages
  children. Missing trees are unavailable. Exclude Rust automatic provisioning,
  home expansion and cleanup of partial trees.
* Match identity, workflow and source identity against the grant and any saved
  tuple. Reject rebinding. Require trimmed nonempty control-free identifiers
  up to 256 bytes. Blank workingDirectory clears it. Otherwise require exact
  workdir authority. Replace workflowVariables with a bounded JSON object.
  An empty object clears it. Keep variables private and inert. Refuse every
  non-null environmentFilePath, environmentVariableUpdates,
  environmentVariablesToClear, environmentResolution and clearEnvironmentResolution
  including empty values and false. No environment reads, commands or expansion.
* Persist an inert cron source with id, kind, schedule and optional Boolean
  enabled. Require a nonblank schedule. Require binding id, matching sourceId
  and workflowName equal to W. Allow optional Boolean enabled and inputMapping
  with mode `event-input` and optional Boolean mirrorToHumanInput. Upsert by
  binding id within the instance. Refresh the source on every matching source
  id there. Reject malformed objects and mismatches. Refuse template mapping,
  gateway kinds, matrix, webhooky, file-change and all other extension fields
  including secret references, execution, routing and output destinations.
  Never dispatch, schedule or contact providers.

Use absolute canonical paths only. Check spelling and grant equality before
lookup. Walk owner-private descriptors without following links. Recheck
identity before publication. Reject traversal, aliases, replacements, overlap
with CLI workflow home, settings or other profiles. Reserve a distinct
profile storage subtree for the default. Propose `ROOT/NAME/.workflow-storage`
and `ROOT/NAME/.workflow-home` as default and CLI exclusion respectively.
Neither spelling can collide with a localconfig data leaf. Agree these paths
with the read lane before implementation. Require custom targets outside
ROOT. Stored references confer no access. Project only paths authorized for
this locator. Never open them to render a response.

ConfigurationRevision exposes only profile and revision. Configuration adds
assistant { assistance vendor model modelCatalogs { vendor models } },
appearance { colorScheme options }, server { isEnabled configuredPort boundPort
restartRequired state }, profiles, workflowDirectories and nullable
workflowStorage { directory defaultDirectory isDefault cliWorkflowHome }.
Project selected fields from the committed candidate and trusted defaults.
Limit profiles to the granted name. Share appearance and default interpretation
with the read lane. Never enumerate siblings or return private instance data.
Refuse unavailable projections before publication. These local restrictions
and empty patch rejection narrow Rust behavior.

## Ownership and publication invariant

Keep pure typed decisions and bounded extension validation in
`odin/configadmin` without filesystem, transport, provider or CLI imports.
Keep locator admission, descriptor checks, locking and publication private
to `odin/localconfig`. Let it import the pure contract. Expose a checked
snapshot and conditional update API. Compose in separate serve and schema
files beside `local_main.odin`. Keep tests separate. Borrow inputs only for
the call. Copy retained data into owned bounded storage. Pair each allocation
with caller-visible cleanup and defer handle closure. Check lengths in int
before size_t conversion. Fail closed on allocation or bound errors.

Extend the single ROOT/NAME/settings generation with one optional versioned
canonical record inside the existing 4096 byte limit. Preserve old files and
strict rejection of unknown, duplicate, malformed or oversized data. Bound
JSON depth to eight and reject any unrepresentable candidate without truncation.
No independent sidecar or second revision. Coordinate the record namespace
with appearance before merge. Include extensions in reload equality and
ordinary set serialization. Preserve run_store, artifact_root, appearance,
other instances and every untouched setting. Require existing admitted settings.

Under the same profile lock reread the whole generation and compare it to
the staged base including identity and bytes. Require the granted locator,
matching expected profile where present and exact positive revision equality.
Require stored u64 revision below 2147483647 for a GraphQL increment.
Never narrow first. Ordinary CLI u64 rules stay intact. Publish exactly one
validated replacement at revision plus one using existing private staging,
file sync, atomic rename and directory sync. At most one competing writer
can publish from a generation. No retry with refreshed expectations.

Before rename any refusal leaves bytes, inode and revision unchanged.
Remove only owned staging files. After rename a sync failure is uncertain.
Report failure and require fresh readback. Never roll back over a winner.
Lost delivery after commit cannot undo it. Map stale comparisons to
`CONFIGURATION_CONFLICT`, bad values to `INVALID_CONFIGURATION`, unsupported
features, missing inventory or exhaustion to `CONFIGURATION_UNAVAILABLE`
and corrupt state or publication faults to `CONFIGURATION_IO_FAILURE`.
Keep authorization denial distinct. Use bounded fixed errors without values
or paths. Handled exchanges exit 0 and setup or transport failures exit 1.

## Acceptance and integration

1. Add only `verify:configuration-admin` to mise and the test aggregate.
   Preserve pinned ODIN flags, Hako SQLite without Turso, dependency pins,
   proofs and all existing gates. Fail on missing prerequisites or bad args.
   Check imports and compile independent public consumers including a negative
   private access probe. Check the single dispatch hook and reject canned
   responses with varied inputs and independent disk decoding.
2. In debug and `-o:speed` run checked allocator tests and the actual noko
   binary with a synthetic authenticated loopback client. Exercise every row
   with literals and variables, aliases, fragments, partial selections and
   changed values. Reopen after each write through a separate public reader
   and ordinary local commands. Interleave ordinary set and reload. Compare
   exact selected data, revision, bytes, unrelated fields and redaction.
3. Probe invalid argv with blocked stdin, wrong Host or bearer, retired or
   swapped bindings, wrong scope, root and kind, malformed selections, multiple
   roots, coercion failures and response overflow. Assert zero unintended
   opens and writes. Cover each stale fence separately, HTTP without profile,
   zero, maximum and overflow, false, absent, null, empty and invalid patches,
   model mismatch, duplicate directories, capacity, unsafe links and races.
   Race independent CLI writers including ordinary set. Inject lock, staging,
   sync and rename faults. Verify preservation, uncertainty and safe recovery.
4. Adapt server `tests/integration/configuration.rs` regressions. Start with
   legacy revision 7 and dark appearance. Reopen after directory addition,
   storage selection and reset. Preserve a blocking packages file and marker,
   restore the fixture and retry. Reject stale and escaping paths without
   creation. Save numeric workflow variables and cron schedule, reopen and
   check enabled and mapping. Reject wrong sourceId, workflow, string booleans,
   missing template, changed inventory and unsupported environment inputs.
   Probe shared-source replacement and absence of private sentinels in output.
5. Prove in warning-free runnable Lean that the production conjunction of
   principal and grant equality, optional profile fence, exact revision,
   capacity, base equality and validation admits exactly eligible transitions.
   Prove strict bounded successor, refusal identity and stale second writer.
   Exercise boundary vectors against Odin. No placeholders or new axioms.
   Treat filesystem facts as inputs. Model in Quint the reservation, grants,
   profile, revision, six payload effects, unrelated data, competing write,
   refusal, publication and uncertainty. Record operation and inputs from init.
   Use deterministic witnesses for each branch. Replay inputs through real
   production decisions and compare every observable after each step. Require
   mutants dropping either fence, binding, presence, preservation or single
   increment to fail. Restore and replay cleanly. Retain seed and minimized
   regression. The models cannot certify transport or disk durability.

Resolve the build root with `python3 -B scripts/odin_paths.py` before HOME
changes. Follow AGENTS private run isolation. Separate scratch, builds and
traces in the private Raven run. Confine HOME, XDG, temporary paths, synthetic
stores and databases there. Use only fixture processes and loopback. No live
services, credentials, user data or UI. Clean only owned artifacts.

Merge the shared settings codec and dispatch branch with sibling lanes once.
The verification node owns `git diff --check HEAD` and
`mise run --jobs 1 verify:configuration-admin`. Record deterministic reports,
terminal status and complete log paths. Incomplete evidence leaves the gate
open. The coordinator runs `mise run test` after integration.

## Implementation notes

`odin/configadmin` holds the gate, the six patches and the record codec.
`odin/localconfig/admin_darwin.odin` holds the snapshot, directory pins and
conditional publication. The host lives in the three
`odin/cmd/noko/config_admin_*.odin` files. `main.odin` has one hook. The gate
script is `tests/graphql_admin_configuration/gate.py`.

The record is one `admin=` line of netstrings, at most 3840 bytes. It holds at
most 128 directories, 8 instances and 16 events per instance. The byte limit
is usually reached first. An older `noko` rejects a settings file that has this
line.

Trusted defaults are assistance `on`, vendor `anthropic`, model
`claude-sonnet-5-6`, color scheme `system`, a disabled server and port 8080.
The offline catalog also pairs `openai` with `gpt-6.3-astra` and `google` with
`gemini-4-neon`. Since 2026-12-24 these three names are not built in: each is
the configured default of its route, or none, as described in
[model discovery](noko-model-discovery.md). Agree these values and `.workflow-storage` with the read and
appearance lanes before merge.

### Unsupported legacy options

* `environmentFilePath`, `environmentVariableUpdates`,
  `environmentVariablesToClear`, `environmentResolution` and
  `clearEnvironmentResolution`
* Event kinds other than `cron`, template mapping and every other source or
  binding extension field
* Storage provisioning, home expansion and shared HTTP settings

### Acceptance gaps

* Appearance is not stored by this lane. The legacy regression starts at
  revision 7 without a dark color scheme.
* The lock refusal is tested with a lock held elsewhere. No fault is injected
  into the lock call itself.
* Refusals compare bytes and inode but do not trace file opens. In-process tests
  show that foreign principals and ungranted arguments never reach resolution.
* Replay runs the production reservation, decision and codec. It emulates
  publication. Native tests cover publication.
