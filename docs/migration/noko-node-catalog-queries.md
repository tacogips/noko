> Installed stores, unpacked registries and HTTPS catalogs: see `noko-plugin-catalog.md`, which replaces the limits below.

# Offline node list and search

First design. Implementation waits for explicit approval from read-only design review. This plan covers only `Cli.node.list` and `Cli.node.search`. All checks below are pending.

## Command contract

The baseline is Rust revision `a5e62e1aa6e2420f1a24de437dcba95ebf516340`. Use `src/commands/node.rs` for parsing and output, `plugin.rs` for store detection and `noko-pkg` registries and search for selection. The integration test `cli_node_package_contract.rs` covers install only. It rejects an absolute package path, a relative path and an explicit source with exit 2 and guidance to use `noko package install <path>`. Keep those tails outside this hook. They give no evidence of query coverage.

Insert one guarded call in `odin/cmd/noko/main.odin` for exact argv words `node` then `list` or `search`. Pass the action and remaining arguments. Preserve every existing line in order, including root help, top-level search and fallback. Leave install, run, near misses, operator tables, plugincli and pkgcli alone.

* Accept zero or one positional query among options. Omitted and empty match all. Preserve case, whitespace and punctuation. Use literal UTF-8 substring membership on the ID alone.
* Accept once each `--scope auto|user|project`, `--registry ID`, bare `--refresh` and `--output text|table|json`. Defaults are auto, no registry, no refresh and text. Allow separate values and nonempty attached values with equals. Reject duplicates across forms, missing values, valued refresh, unknown options including `--source`, invalid enums and extra operands.
* Exact `-h` or `--help` anywhere after a recognized action wins before validation. Print `Usage: noko node <action> [arguments]` then `Options: --scope --registry --refresh --output` with the actual action and LF after each line. Help and success exit 0 with empty stderr. Usage exits 2 before discovery. Operational errors exit 1. Use stable single-line stderr without payloads or paths. Buffer before writing. No stdout on refusal. Check short writes and broken pipes. Already written bytes cannot be recalled.
* Emit each distinct ID once in ascending unsigned UTF-8 byte order. Text writes one ID and LF per row. Table left-aligns `ACTION ID` and each ID to at least 40 Unicode scalar positions without truncation, then one space and `TYPE` or `action` and LF. JSON writes one compact escaped object such as `{"nodes":["agent","pass"]}` and LF. Empty success gives zero text bytes, header alone or `{"nodes":[]}` and LF.

## Sources and invariants

Resolve the full selected snapshot before filtering. Any selected source failure invalidates the whole answer even for a miss. Unselected roots cannot affect it. Never retain a previous answer across requests.

1. Both actions include executable kinds. Project the public `flowplan.Node_Kind` exhaustively to the schema spellings `literal`, `pass`, `fail` and `agent`. Check against `flowplan/graph.odin`, `schema.odin` and the local `flowrun.Node_Kind` execution cases. Iterate typed kinds. A new or unmapped kind must break the coverage check. Agent support implies no configured provider. Routes, old aliases and Rust inventory constants confer no execution capability.
2. Rust list reads enabled admitted action workflow IDs from selected plugin stores. Search instead includes retained external descriptor workflow IDs and ignores stores. Preserve that separation. For list inspect `.noko/plugins` under HOME for user and cwd for project. Auto visits both in that order. Either `.registry.lock` or `registry.json` signals a store. Only genuine absence is empty. Propagate inspection, read, lock, stale record and admission errors. Skip disabled records only after valid decoding. Never infer enabled state from loose files. This checkout lacks the durable Rust store reader and admission lifecycle. Until a compatible public reader exists, refuse any detected store explicitly, including disabled-only stores. Do not invent a store schema or claim successful installed enumeration. Exercise enabled and disabled decisions separately at the typed boundary.
3. As an Odin extension, enumerate current local workflow declarations for both actions under the same selected HOME and cwd roots. Use direct child bundles of `.noko/workflows` and `.riela/workflows` with `workflow.json`. Read `nodes[].id` as metadata, retaining workflow identity and scope internally. Support inline nodes and the checked-in bundle shape with matching `nodes/node-<id>.json`. Enumerate the fixed nodes directory independently. Never resolve an arbitrary `nodeFile`, import, prompt, command or inheritance path. Reject missing or mismatched references and duplicate declarations within one workflow. Ignore unreferenced files. Exclude explicitly disabled declarations. Search uses available metadata in place of a copied historical descriptor list. No promise of legacy inventory parity.
4. Registry contributions are additive and independent of plugin scope. Neither action reads registry config by default. Explicit refresh requires a different network backend. Return an unsupported error even with a warm cache or no selector. Never honor transport overrides, fetch, install or rewrite caches.
5. For `--registry` read cwd `.noko/workflow-packages/registries.json` then the same path under `.riela` only on absence. Limit config to 1 MiB. Validate the whole `registries` array, unique IDs, GitHub repository URLs, defaultBranch (default main) and optional nonempty localPath. IDs start with ASCII alphanumeric and contain only ASCII alphanumerics, dot, underscore or hyphen up to 80 bytes. Select exactly one configured ID. Reject unknown IDs and invalid config.
6. Visit distinct configured localPath relative to cwd or absolute, sibling cwd with `-packages` appended and HOME `.noko/registries/<id>` in order. Read all present roots. Prefer `registry-index.json` over `packages/` within a root. Support the index `packages` array with name, directory and workflowIds. Infer only an absent or empty ID list from the final component of `workflow.directory`. Validate the wire subset against a real format specimen before accepting it. The supplied discovery code omits the full index decoder and unpacked package reader. Refuse unsupported layouts including unpacked-only roots pending that reader. Never treat a malformed index as absent. Rust List discovery permits no present root. Tighten this to explicit unavailable for a requested registry without a readable source. A valid empty index succeeds.
7. First package wins by registry ID, package name and directory before filtering. Both commands use registry **List** discovery. A nonempty query must equal the package name and occur in the workflow ID. Never match tags or descriptions. Union eligible IDs across sources. Merge provenance on equal IDs. Only an independent built-in witness grants executable support for that kind. An identically named declaration remains metadata. The public CLI shows IDs only. The table label `action` makes no installation claim.

## Ownership and isolation

Keep `odin/nodecatalog` pure. Export typed request, source decisions, candidates, comparison and result projection for the host and independent replay. Allow core and the public plan type boundary only. Keep representation helpers private. Put bounded filesystem decoding in `odin/nodecatalog/local` and argv, formatting and checked writes in the CLI host. Pass explicit roots. No dependency from the core to local IO, transport, tests, providers, execution hosts or the unrelated session catalog.

Borrow input only for the call. Keep decoded bytes alive through projection. Return caller-allocator owned rows and ID copies with one release operation. Roll back partial results on allocation failure. Bound files, entries, depth, aggregate bytes and rendered output before allocation. Document numeric limits and test each boundary and one over. Compute length differences in signed int before conversion. Require valid UTF-8, unambiguous keys and nonempty line-safe IDs. Pin directories, reject traversal, links, special files and identity changes during reads. Refuse unsafe or unsupported state without mutation. Never load code, activate plugins, invoke subprocesses or contact a provider.

## Acceptance before merge

* Build the actual pinned CLI in debug and `-o:speed` with existing ODIN flags. Compare exact status and both streams for each action, help precedence, mixed flag forms, bad arguments, every scope and format, repeated calls and empty results. Test `ass` against `pass`, `Pass` as a miss, literal metacharacters, escaped and multibyte IDs and widths 39, 40 and 41. Confirm prior routes and line order against the integration baseline.
* Generate distinct user and project bundles, a shared ID and a collision with `agent`. Change IDs on disk and reverse enumeration. Check provenance through an external importer. Poison only the other scope, then select both. Exercise disabled, stale, malformed, oversized and inaccessible data, a lock-only store, store refusal on list and search independence. Restore each fixture and require the original result. Check unchanged bytes and directory contents after success and failure.
* Use a configured index with package `mail` and ID `tools/mail`. Query `mail` includes it, `ail` excludes it and a different package named `post` cannot contribute it for `mail`. Cover conflicting later copies, directory inference, legacy config precedence, missing roots, invalid registry, refresh with and without cache and no registry reads without flags. Require evidence for the real wire shape. Keep unsupported backend cases visible in reports.
* Compile an independent public consumer. Check private access fails for the intended reason. Run the package dependency helper for core, adapter and host and inspect transitive imports. Check allocator tracking, forced failures and cleanup. Reject answer tables, fixture IDs, hardcoded rendered rows and disconnected dispatch with structural checks and changed-input probes.
* Prove in package-local Lean that the same byte comparisons, exact package guard and contiguous query predicate select exactly the eligible set. Prove ordered insertion yields strict order, preserves membership and collapses equal IDs. Prove metadata alone cannot grant execution. Run concrete boundary vectors shared with Odin. Require warning-free pinned Lean with no placeholders or added axioms. Filesystem and CLI behavior require separate tests.
* Model initialization, selection, source reads, disabled skips, package precedence, merge, refusal, completion and reset in Quint. Record operation and inputs after each step. Parenthesize action predicates and avoid reserved identifiers. Require deterministic witnesses for each branch including failure after partial accumulation and recovery. Replay decoded inputs through public production decisions. Compare phase, scopes, seen keys, sorted IDs, support and error after every step including init. Reject targeted mutants for scope leakage, skipped errors, refresh fallback, substring package matches, reversed order, duplicate emission and metadata promotion. Restore and rerun clean controls. Retain seed and trace on divergence. Check in only minimized regressions under tests.

## Implementation notes

The numeric limits are fixed.

| Bound | Limit |
| --- | --- |
| One file | 1 MiB |
| All files in one request | 16 MiB |
| Entries in one directory | 1024 |
| Nodes in one workflow | 1024 |
| JSON nesting | 64 |
| ID length | 256 bytes |
| Distinct rows | 4096 |
| Distinct registry packages | 4096 |

The row and ID limits keep rendered output below 4 MiB.

These behaviors still need a different backend.

* Installed plugin stores are refused by `list`.
* Unpacked registry roots are refused.
* Registry refresh is refused.

No real `registry-index.json` specimen was available. The index reader follows the field names in this plan. Its wire shape is not yet validated against a real file. This item stays open.

A selected HOME or project root can hold a local bundle in another layout. The whole query then fails closed.

## Integration handoff

Add exactly one `verify:node-catalog` task to `mise.toml` and append it once to `tasks.test` dependencies. Preserve prior tasks, gates, proofs, gitlinks, Sonnet 5.6 and SQLite through Hako without Turso. Fail closed on missing pinned tools, missing witnesses or incomplete logs.

Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Use `mktemp -d "$root/run.XXXXXXXX"` for tool scratch and set TMPDIR, TMP and TEMP together. Use separate private checkout Raven run paths for builds, traces and synthetic CLI fixtures including cwd, HOME, XDG, state, databases and child temp paths. Clear inherited environment. No symlink roots, broad globs, permission changes, live services, real accounts, UI or external requests. Clean only owned run artifacts. Keep complete evidence separately.

Verification owns these foreground checks after implementation. Record final status and complete log path for each. The coordinator owns integrated `mise run test`.

```sh
git diff --check HEAD
mise exec -- odin check odin/cmd/noko -thread-count:1 -no-entry-point -vet
mise exec -- odin check odin/nodecatalog -thread-count:1 -no-entry-point -vet
mise run --jobs 1 verify:node-catalog
```
