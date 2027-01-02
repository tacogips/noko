# R6 service manifest and read-only entry

First design only. Implementation waits for explicit approval from independent read-only design review. Keep this gate open until then.

## Checked baseline

* In `odin/connectors/catalog/catalog.odin`, version 1 ships Darwin detect and convert. Both read a private directory. Their results are Classification and Markdown respectively. `odin/operator.project` reads descriptors by position. `odin/documentcli.parse` parses their options before host access. Keep these paths authoritative.
* In `odin/cmd/noko/main.odin`, root help renders the operator registry. Workflow serve already separates catalog, runtime, session diff and file views. Add an exact `service` branch before fallback. Leave those routes, root output and existing discovery unchanged.
* At Rust a5e62e1 the indexed `plugin_catalog.rs` checks release against archive, file identity, bytes, digest, ID and version. Carry the integrity checks to already supplied local material. Omit acquisition and release authentication. The design index covers strict manifest decoding, action binding and per-surface availability. Rust CLI implementation status grants no Odin capability.

## Ownership and input

Use `odin/servicemanifest` for bounded decoding, compilation, selection, recheck and one typed Discover handler. Keep decisions pure over supplied bytes, descriptors and channel authority. Import core and connectors/catalog with its existing anydoc dependency. Keep private indexes and constructors hidden. Use `odin/serviceapi` for the pinned odin-graphql adapter. Compose local file reads, CLI parsing, JSON rendering, channel setup and cleanup in cmd/noko. Pass reserved operator names from the host. Neither owner imports flowapi, runtime stores, provider drivers or document execution. Add no gitlinks.

Use a versioned strict JSON index in an explicitly selected private directory. Reject duplicate and unknown keys at every depth. Two root references select package and local parents. Each indexed source has an editable key, kind, relative directory, expected ID and version, ordered child keys and operation contracts keyed by kind and name. Package entries also require an independently supplied host pin for ID, version and content digest. Never accept a pin or origin assertion from the plugin or query. Resolve only indexed local bytes. Require one exact input and output type ID per operation. Reject missing and surplus contracts. No implicit defaults from a name.

Read the action and command subset of `noko-plugin.toml` from each source. Follow the indexed Rust field types and validation for this subset. Reject unsupported sections explicitly. Preserve optional presence, SemVer, distinct names per kind, safe relative executable references, fixed NUL-free argv, ordered workflow IDs, scopes, timeout and flag metadata. Never resolve through PATH. Require packaged entrypoint bytes even for shipped names. Treat them as inert data. Preserve absent flags versus explicit empty flags. A sole empty flag table means empty. Reject mixed empty tables, duplicate names, missing takes_value and invalid repeatable types. Omitted repeatable means false.

Bound the index and each manifest to 64 KiB, the graph to 32 sources, 64 edges and depth 8, and the combined catalog to 128 operations. Limit each argument, alias or grant list to 64 entries. Cap total source bytes including entrypoints at 4 MiB. Check counts and remaining bytes before allocation. Reject missing edges, cycles, unreachable entries and conflicting definitions. Visit the same shared child once. Keep both edges. Reject distinct keys aliasing one directory. Open below the supplied root by handle without following links. Reject escapes, nonregular files, multiple links, group or world writable material and identity, size or metadata changes across reads.

## Identity and admission

1. Compile all sources before filtering. Keep the authoring graph separate from the owned snapshot. Hash a versioned length-framed encoding with SHA-256. Include source kind, identity, exact manifest and entrypoint bytes, typed contracts and ordered child identities and digests. Check package pins against the resolved content. Bind the root revision to both roots, their reference mapping and the complete connector projection. Bind each selection to this revision, its origin digest, canonical ID, kind, version, contract pair, argument schema, required grants and approving profile with its exact grant set. Keep credentials out. Never reopen a mutable name as authority.
2. Enumerate connectors with count and at. Validate the table and round-trip lookup by exact ID and version. Derive built-in origin from the versioned descriptor contents. Preserve request, result, delivery, limits, effects, scopes and platforms. Project typed option names, value kinds, choices, bounds, requiredness and repetition. Check against the real parser and resolver. Never parse help as a schema.
3. Give external rows qualified IDs of the form `package/action/name` or `package/command/name` with the actual package ID. Index action short names, package/name, workflow IDs and command spellings in their applicable namespaces. Use exact bytes. Enforce Rust name and reserved prefix rules including unavailable kaiba and restricted workflow slugs. Reserve built-in IDs, verbs, operator paths and their workflow spellings before registration. Reject duplicate registrations and alias collisions even across parents or hidden rows. No shadowing exception for `noko/web-collect`. Rust filtered enabled candidates by exact version and integrity before deciding ambiguity. R6 rejects ambiguous registration earlier. A mismatched commitment never falls back to another target.
4. Require channel discovery permission. Use a closed scope vocabulary with `discover` and `read` for this slice. Map read to Read_Private_Directory for connector eligibility only. Reject unknown or repeated scopes in configuration, manifests and filters. A request can only narrow the authenticated ceiling. Omission uses that ceiling. A known but ungranted request fails. Filter declarations to rows whose entire required set is covered. Direct selection of a denied row fails. No caller, source or prior request can mint grants.
5. Return stable ID order. Each row carries identity, origin kind and digest, revision, required scopes, input, output, argument contract and availability with reason. Expose fixed argument count and commitment only. Never echo values or paths. Executable membership requires a visible shipped connector with matching platform and route. Report unsupported platform or external_handler_missing for unavailable rows. Even a fully granted external command remains declaration only. Discovery never supplies directory authority or invokes a handler for a listed operation.
6. Allow inspection pins for visible declarations. Recompile from fresh material at the public preflight boundary. Reject changed, missing or unreadable selected material as stale_selection. Compare profile and grants again. Return eligible only for an exact executable match. Never dispatch. Keep validation, conflict, denied, stale, unavailable, budget, cancellation and internal failures distinct and redacted. Refuse atomically with no partial catalog, selection or operation effects.

Borrow inputs for one call. Copy retained bytes and grants into caller-allocator storage. Return an empty owner on failure. Release partial allocations in reverse order. Borrow views only until owner close. Release pins, handles, request arenas and listener on all exits including disconnect and allocation failure.

## Read surfaces

Use `noko service discover --root DIR --profile PROFILE [--scope S ...] [--id ID] [--executable-only]` for JSON and `noko service serve --once --root DIR --profile PROFILE` for one loopback request. Profiles are trusted local ceilings fixed by the launcher. Supply package pins through separate host configuration under the private root. Reject malformed argv before opening or binding. Use exit 2 for usage and 1 for refusal. Never fall through to agent routing.

Define local profiles `inspect` with discover and `reader` with discover and read. Reject other profiles. The host pin map also fixes each allowed source key, kind and directory. Reject foreign or substituted origins before reading referenced material. Keep this map outside the editable graph.

Bind only ephemeral IPv4 loopback. Use a fresh launcher-supplied synthetic channel token on stdin and exact bearer authentication. Require the bound Host. Allow absent Origin or the exact bound HTTP origin only. Reject duplicate channel headers before decoding. Accept only JSON POST with one query and one `serviceManifest` root. Map scopes, id and executableOnly to the same Discover input. Reject identity, profile, path or grant overrides, mutations, batches, duplicate selections, aliases, fragments and directives. Validate literals and variables before resolution. Bound body to 16 KiB, depth to 5, selected fields to 64, response to 256 KiB and request lifetime to five seconds. Apply parser work and memory limits before expansion. Reject overflow without truncation. Use transport refusal for bad channels and stable error codes without partial data for query failures.

## Acceptance after approval

* Build actual checked debug and `-o:speed` noko binaries. Run both surfaces against a package parent and local parent sharing one child. Compare exact ordered CLI JSON and GraphQL projections with independent expected rows and the public compiled view. Cover discovery alone, read enabled, narrowed scopes, exact ID and executable-only. Require both document IDs with read on Darwin. Check authorize-read, directory, repeated file, policy, max-input-kib and output against accepted and rejected documentcli argv. Keep existing discovery goldens and runtime views passing.
* Port the Rust fixture list command with fixed argument, read, timeout 120 and repeatable valueless verbose. Check absent, empty and mixed flag tables, unknown nested keys, malformed versions, unsafe executables and missing files. Exercise duplicate aliases across parents, reserved detect and web-collect, wrong package digest, conflicting version and integrity, unknown scope and absent grant. Assert specific failures with otherwise valid inputs.
* Select then replace the shared child with same-size changed bytes. Also change only entrypoint, contract, edge, origin or grants. Require stale or denied before eligibility. Include unchanged positive preflight and external refusal. Test exact and one-over budgets, bad authentication, foreign origin, forged principal, invalid variable types, cancellation and disconnect. Count zero operation launches, provider calls and persistent writes. Compare fixture trees before and after reads.
* From an external Odin package exercise production compile, discover, select, recheck and close. Overwrite borrowed buffers and inject failure at each allocation. Require checked bad-memory and leak detection. Check public imports and private symbol rejection. Use the pinned package dependency helper to require connectors/catalog and forbid flowapi, GraphQL, CLI and store dependencies from the decision owner. Require pinned GraphQL in the adapter.
* Run Lean beside the owner. Define eligibility independently over selected and current tuples. Prove eligibility implies exact commitment equality, current grant coverage, trusted origin and a shipped supported connector. Prove external and stale selections cannot qualify. Include a positive witness and audit axioms. Reject placeholders. The theorem covers decisions only. Native tests cover decoding, hashing, ownership and transport.
* Check a bounded Quint model with init, register, share, select, edit, revoke, discover and recheck. Record op and all inputs. Assert unique registration, no partial publication, no grant escalation and no stale or external eligibility. Require deterministic witnesses for successful selection, shared edit, collision, revoked read and external denial. Replay ITF from init through every action in a separate importing Odin runner using production decisions and decoded inputs only. Compare status, visible and executable IDs, reasons, contracts, revision changes and selected state. Require specific divergences for ignored child digest, accepted alias, dropped scope, swapped output and external promotion. A crash or build failure cannot count. Retain seed and shrink confirmed failures into tests.

## Integration

After approval add `verify:service-manifest` to mise.toml and the test aggregate using the existing Raven shell and pinned tools. Preserve all independent gates. Fail closed on missing prerequisites, witnesses or evidence. Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Use `mktemp -d "$root/run.XXXXXXXX"` for private HOME, TMPDIR, TMP, TEMP and synthetic fixtures. Separate build and trace directories under .raven per run. Clean only owned scratch. Keep complete logs and final exits. Run bounded foreground children through exit.

The verification node owns these commands once.

```sh
git diff --check HEAD
mise run --jobs 1 verify:service-manifest ::: verify:discovery
```

The coordinator runs `mise run test` on integrated sources. Review, implementation and checks remain open. Exclude persistent records, writes, dispatch, plugin execution, fetches, external authentication, live providers, source secrets, user data and UI. Keep dependency pins and other migration lanes unchanged.

## Verification handoff

`verify:service-manifest` in `mise.toml` is wired and is part of the `test` aggregate. The implement step has not run it. No integration or review result is claimed here.

The task runs these checks in order inside one Raven run directory, with TMPDIR, TMP and TEMP pointing at a private `0700` directory below it.

* Package boundaries through the pinned dependency helper for servicemanifest, manifestlocal, serviceapi, the external consumer and `odin/cmd/noko`. The decision owner forbids vendor. serviceapi requires `vendor/odin-graphql`.
* `raven lean prove` of `ServiceManifest.lean`, then `tests/service_manifest/gate.py axioms` against the pinned Lean. It rejects holes and requires every theorem to use only propext, Classical.choice and Quot.sound.
* `tests/service_manifest/model_check.py` for the Quint model, witnesses, replay and mutants.
* Native tests in debug and `-o:speed` with fatal bad memory and one thread. `gate.py count` requires the exact counts servicemanifest 34, manifestlocal 7, serviceapi 19 and the seven named `main.service_*` tests of `odin/cmd/noko`. Any other count, failure or memory report fails the gate.
* The external consumer in both modes.
* Real `noko` builds in both modes, then `check.py` and `process_check.py` on both binaries.

Update the counts in `mise.toml` together with any added or removed test.

Unsupported here. The manifestlocal and noko service host tests run only on Darwin. Other platforms have no local reader. The process check binds loopback sockets only. Nothing else uses the network.
