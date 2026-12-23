# Local package archives and registry indexes

First design for candidate `8560d038`. Implementation waits for explicit Neon approval. All acceptance evidence is open.

## Sources and boundary

At `a5e62e1a` the CLI contract comes from `crates/core/noko-surface/src/catalog_rows.rs`, `src/commands/work/package.rs` and its `local.rs` and `support.rs`. Follow `crates/core/noko-pkg/src` for the archive writer, reader, ZIP64, archive filesystem, integrity, manifest, registries, index and search rules. The consumers are staged inspection, local registry acquisition, archive entry selection and materialization. A search hit confers no installation, execution or trust authority.

Extend the existing `pkgcli.claims` route in `odin/cmd/noko` through pkgcli alone. Preserve [local package contracts](noko-local-package-contracts.md) and [workflow manifest validation](noko-workflow-manifest-validation.md). Leave `odin/pkgcli/manifest.odin`, the existing CLI fixture `tests/local_package_contracts/cli.py` and the earlier package contract untouched.

Keep typed paths, descriptors, JSON, capture, staging and output in pkgcli. Extend its existing discovery reader to retain complete typed entries before projecting list and status records. Reuse pkgview names, matching and digest framing. Keep pure commit decisions there. Isolate ZIP streams in pkgarchive so index readers need no compressor. Keep typed projection and ordering in pkgindex and registry selection in pkgregistry where independently consumed. No imports back into pkgcli, host, provider, database or transport from pure decisions. Use shipped codecs and helpers, named limits and typed modes. Keep representation helpers private. Borrow inputs for one call, clone retained data with the caller allocator and release owned results once. Defer handle and scratch cleanup on every exit.

## Commands

Use `noko package` with the following grammar. Keep existing help and option parsing rules, including attached values, duplicate singleton rejection and text or JSON only. Reject syntax errors with exit 2 before I/O. Missing or unknown registry actions show registry usage. Operational errors exit 1 with bounded `package: ERROR` on stderr and no success output. Success exits 0. Pack, add and index are silent. JSON reports use compact recursively sorted keys and one LF.

* `pack DIR [--destination FILE] [--overwrite]` takes exactly one source. Replace the last extension with `.nokopkg` by default. An existing destination fails with `destination exists; use --overwrite` unless overwrite was requested. Support real replacement for pack only under the write rules below.
* Registry add, list and index accept `--destination`, `--registry`, `--registry-url` and boolean `--check`. For add and list the destination is the config base directory, default cwd. Reuse the 1 MiB config reader, current before legacy, with no fallback on error. Validate all entries, unique IDs, GitHub repository URLs and branches even for filtered reads. A URL is inert metadata.
* `registry add [ID [URL]]` takes ID from the registry flag or first positional slot and URL from the URL flag or second slot. Preserve flag precedence. Refuse excess operands. Report `expected registry ID` or `expected registry URL` when missing. Append once and validate the proposed configuration even on check. Write only `.noko/workflow-packages/registries.json` under the base. Preserve prior typed rows in order including legacy input. Pretty print two spaces without final LF. Use a registries array with fields in order id, url, defaultBranch, localPath, registeredAt, updatedAt. Omit absent options. New rows have branch main, absent localPath and identical UTC RFC3339 timestamps to seconds ending in Z. Check creates nothing.
* `registry list [--output text|json]` takes no operand. Check still renders. Intersect exact ID and exact URL filters in config order. Emit ID, one space, URL and LF per row or a registries object with complete typed rows. Empty text has zero bytes.
* `registry index ROOT` generates from ROOT with ID defaulting to local and optional validated URL. Destination here is a file. Check compares exact bytes without staging or writing. Missing default or unequal bytes give `registry index is stale`. Missing explicit files give a read error.
* `search [QUERY]` takes the list flags including repeated tags and backends, registry, scope, all, limit and output. Refuse refresh before reads. Excess queries give `expected at most one query`. Search reads discovery directly without requiring an installed store.

## Archive contract

Inspect the full authored directory before exclusions. Preserve the previous typed path rule through the last parent component. Refuse links, special files, unsafe components, duplicate NFC paths including implicit parents, file versus directory conflicts and destination volume aliases. Bound UTF-8 names to 4096 bytes and 128 components, raw plus normalized path storage to 64 MiB, entries to 100000, each file to 1 GiB and total expanded bytes to 4 GiB. Check arithmetic before narrowing or allocating. Stream content.

Follow `archive_writer.rs` package distribution mode. Walk sorted children depth first. Omit any component named .git, .hg or .svn only after checking it. Include the authored manifest, empty directories, .DS_Store and __MACOSX. Use original relative UTF-8 spelling with slash separators and directory suffix slash. Write ZIP with UTF-8 flag, DOS epoch, Unix type and low nine permission bits, DOS directory bit, stored directories and raw level 6 Deflate files including empty files. Record actual CRC32 and sizes in matching local and central headers. Use ZIP64 offsets, counts and end records at classic sentinels. No shell archiver or private envelope.

Reopen the staged archive. Check header agreement, physical bounds, exact expansion, CRC, names, types, modes and contents against capture. Verify even ignored bytes. For inspection skip only top level Apple metadata trees as in `archive_fs.rs`. Prefer a direct marker, otherwise require one directory containing a marker. Keep wrapper names in ZIP. Require the same validated Noko workflow and recomputed v1 digest from the staged contents and source. Reuse package validation including actual definitions and dependency checks. Reject legacy checksums for new Noko output, bare digests, Riela payloads, plugin and combined packages and unsupported pins. Refuse top level plugins or addons even empty. Preserve supported workflow references, nested data and independent workflow manifest acceptance. Never scan for forbidden words.

## Registry data

Follow `index.rs` gather_packages. Require packages under ROOT. Skip hidden children and regular noncandidate files. Inspect direct markers or a workflow child, failing on both. Descend one more level under an unmarked @scope. Accept encoded keys too. Refuse unsafe entries and ambiguous or invalid packages. Verify every selected tree before writing. Sort by name then actual safe relative directory including packages and any wrapper. Preserve distinct directories. Cap input and output at 16 MiB per index and 100000 rows. Bound aggregate reads, inventory, queries and rendered bytes with checked counters. Reject truncation, duplicate JSON keys and malformed known fields.

Generate schemaVersion 1, registry with id and optional url, then packages. Use this typed field order for explicit destinations.

    name directory archiveURL archiveSHA256 version kind title description
    tags backends workflow workflowIds requiredEnvironment dependencies
    checksum checksumAlgorithm integrity plugins addons

Omit absent options. Emit workflow kind and all default arrays. Use manifest title and description with singular workflow details as fallback. Preserve tags and top level backends. Append newly seen detail backends ignoring case from workflow then workflows. Include workflow with optional directory from workflowDirectory. Take IDs from checked definitions in normalized file order. Keep required environment names and required detail objects, typed dependencies and v1 integrity with sha256 algorithm, format, normalized digest and optional signatures. No invented checksum or signature verification.

With a registry URL and safe version, look under `releases/download/VERSION/KEY-VKEY.nokopkg` using the historical filesystem key for name and version. If absent omit both archive fields. Otherwise stream a pinned regular file up to 5 GiB. Set archiveSHA256 to `sha256:` plus lowercase SHA-256 of the exact ZIP bytes. Build the GitHub release URL from owner and repo with version as one URL segment and the asset key encoded once. Keep package integrity separate. Never fetch that URL.

Both index formats use two space pretty JSON and one final LF. Default `ROOT/registry-index.json` recursively sorts all keys and skips identical writes. Explicit destination preserves typed field order and recursively sorts embedded JSON values as in sort_registry_values. Reopen with read_subset semantics, including external rows with optional schema, legacy checksum objects, node-addon mapped to plugin, optional archive fields and display-only plugin data. Ignore unknown fields. Keep the existing stricter package admission boundary.

## Offline search

Accept `--scope project|user`, `--all`, `--registry ID_OR_URL`, repeated `--tag` and `--backend`, `--limit N` and `--output text|json`. Use the existing unsupported option error for `--refresh`. Reject an explicitly empty localPath during search. Validate every selected row before filtering, even at limit zero.

Use the earlier config selection and ordered distinct localPath, sibling and managed roots. An index wins over packages. For search alone allow a packages-only tree through the checked local summary path without writing an index or adding release fields. Preserve the existing list and status refusal there. No usable primary root gives a no-roots error without historical auto-refresh. A valid empty index succeeds.

Infer absent or empty workflowIds from the final workflow.directory filename when available for discovery only. First occurrence wins per registry ID, name and directory. Apply the existing lowercase and ANY within each filter group, AND across groups. An absent or empty query matches all. Otherwise require a lowercase substring in name, title, description, tags, backends, workflow IDs or plugin or addon names or execution kinds. Stable sort by name and directory then truncate to the checked unsigned limit including zero.

Preserve `local.rs` two passes for all. Start with the selected scope, project by default. Append unfiltered list discovery from the other root, allowing it to be empty. Reapply search sorting, filters and limit, then stable sort and deduplicate by name, registry ID and root path. JSON contains only the typed packages array under packages. Text joins name, workflow IDs, registry ID, tags and description falling back to title with two spaces. Join lists with comma and space. Replace control characters with spaces and blank cells with a dash. Append `Next: noko workflow package` only for nonempty results. Always end with LF, even for no matches.

## Commit invariant and acceptance

Treat check as read-only for all three registry actions. Add checks the proposed config, list checks the existing config and index checks generated bytes. Distinguish a completed check, an unchanged index, a committed replacement and a failed operation in the decision and replay. Create new private folders with mode 0700 and staging files with mode 0600. Never change existing directory permissions.

Only pack, add and index write mode can commit. Require valid inputs, explicit destination authority, complete staged evidence, unchanged captured roots, membership, bytes and destination generation, no cancellation and successful flush. Reads and checks never write. Recheck all selected evidence before emission. Reject aliases into source trees, links, unsafe parents and unowned or multiply linked replacement files. Use pinned parents, private owned directories and exclusive same-filesystem staging. Serialize cooperating writers through commit. Use atomic no-replace for creation and atomic rename for authorized replacement. Refuse unsupported guarantees. Precommit failure preserves prior bytes and removes only owned staging. Flush the parent and reopen after commit. Report postcommit uncertainty without destructive rollback.

1. Prove in Lean that the pure decision permits commit exactly under the above predicates. Compare actual typed operation, original and rechecked identities, pins and prior state. Prove by induction that reads, checks, stale captures and interrupted precommit steps preserve the last accepted value. No admits or new axioms. Native evidence covers I/O, compression and hashing.
2. Model capture, stage, mutate, cancel, check, commit and retry in Quint with initial op init and every action input recorded. Run pinned checks, seeded simulation and deterministic success and refusal witnesses. Replay ITF from a separate importer through the production Odin decision using only inputs. Compare reason, writes, prior and current value and result initially and after every step. Require a compiled stale-generation bypass mutant to fail at the intended comparison. Reject unrelated failures. Retain seed and minimize real divergences.
3. Extend `verify:local-package-contracts` under the existing mise test aggregate. Preserve all gates, counts, mutants, private probes, dependency guards and `verify:workflow-manifest`. Check actual imports before and after, external consumers, fixture hardcoding, allocation failure and cleanup. Run vetted checked and speed native tests and real CLI processes with one test thread and bad memory fatal.
4. Port local cases from `cli_work_package.rs`, `cli_package_registry.rs`, `cli_package_typed_paths.rs`, `archive_contract.rs`, `archive_package.rs` and `registry_index.rs`. Assert exact streams and exit codes. Init, validate and pack varied direct and wrapped workflows. Independently decode ZIP headers and payloads with Python zipfile and raw checks, recompute v1 from extracted bytes and validate the tree in another process. Exercise empty and multichunk files, executable modes, omitted unsafe entries, ZIP64 boundaries, corrupt CRC, stale pins, overwrite and retry. Use restamped workflows for overwrite since the Rust fixture was plugin-only.
5. Add then list in fresh processes. Pack a scoped release into a synthetic sibling registry, generate both byte layouts, check, reopen independently and resolve directory and asset from the row. Pin `%40example%2Fanalysis-1.0.0.nokopkg` and independently hash the bytes. Query again through search and filtered installed reads. Change a source, restamp, require stale check, regenerate and observe the new result. Test independent external indexes, each query field, duplicate priorities, cross-scope limits, no roots, malformed winners, duplicate IDs, parent paths, links, overflows, cancellation, competing writers, failed flush and unchanged inventories on refusal.

Use only isolated synthetic fixtures under the AGENTS build root resolved before HOME changes. Keep generated evidence under .raven. Verification owns scope and overlay checks and the two named mise gates with final statuses and full log paths. The coordinator owns the full suite.

## Implemented operations

Local `pack`, `registry add`, `registry list`, `registry index` and `search` are implemented. The gate is `tests/local_package_contracts/gate.sh`. Acceptance evidence comes only from the verification run.

These residuals are open for review.

* Existing `list` and `status` keep their earlier record checks. Only `search` uses the full typed row.
* Destinations of `pack` and `registry index` need an existing parent folder.
* Written files keep mode 0600.
* Compression uses the system zlib, so compressed bytes may differ from the historical writer while the layout and level match.

## Excluded operations

Registry removal and general archive validation remain outside this increment. Explicitly refuse unsupported modes. No remote index refresh or cache fill, archive download, Git clone or sync, registry push, release upload, PR creation, publishing even locally, install, CI acquisition, update, checkout, package execution or SQLite reconciliation. Keep Hako SQLite and odin-graphql pins unchanged. No Turso. Neon reviews hardcoding, readability, behavior, proof and test integrity and reports remaining gaps separately.
