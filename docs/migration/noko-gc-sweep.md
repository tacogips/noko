# Local storage sweep

Design for `Cli.gc.sweep` on `8560d038`, approved by Neon design review. `odin/gcsweep` and `noko gc` implement it. Verification is owned by `verify:gc-sweep` and is not claimed here.

Deletion with `--yes` was added later and changes the command described below: the default is now the report. See [noko-gc.md](noko-gc.md).

One rule was added during implementation and needs final review. A linked or non-directory `.noko` is never read for configuration. It is admitted only when its own target is selected, which then fails with `storeRootUnsafe`. Otherwise the policy is invalid and the command exits 2.

The reference is `a5e62e1a`, especially `src/commands/maintenance/gc.rs`, its targets, runtime and adapter modules, `crates/core/noko-retention` and the retention, ownership and envelope tests under `tests/integration/cli_gc_*`. Preserve their observable rules wherever the local store supplies the required evidence. The safety restrictions below take precedence over historical path-based removal.

## Command and policy

Add one exact `gc` branch beside `events` and `session` in `odin/cmd/noko/main.odin` before fallback. Reserve `gc` in the service discovery word list in `service_serve.odin`. No service binding, operator renumbering, alias or positional `sweep`. Preserve root help and every prior route.

```text
noko gc [--scope user|project|all] [--working-dir PATH] [--dry-run] [--output text|json]
        [--results-max-age-days N] [--results-max-total-bytes N]
        [--messages-max-age-days N] [--messages-max-total-bytes N]
        [--logs-max-age-days N] [--logs-max-total-bytes N]
```

Default to all, cwd, apply and JSON. Help exits 0 without observation. Parse separate and attached values, using the last value per option. Reject unknowns, operands, missing or empty values, invalid enums and every `--session-store`, even empty or with all. Check unsigned decimal days from 1 through 36500 and bytes from 1 through 2^50 inclusive even without targets. Usage and invalid policy exit 2 with bounded stderr, empty stdout and no mutation.

Require absolute HOME and resolve the project from cwd without changing it. Reject escape outside cwd by component, including prefix lookalikes. Validate both home and project `.noko/config.json` before any target is evaluated, even for user scope. Read `retention` with strict camelCase fields. Reject removed `gc` and nonempty `NOKO_GC_RETENTION_DAYS`. Merge home, then project for project policy only, then nonempty `NOKO_RETENTION` JSON. Replace whole supplied categories. Validate `automatic` and its `NOKO_RETENTION_AUTOMATIC` override (true, false, 1, 0), `minIntervalMinutes` in 1 through 10080 and `definitions.keepVersions` in 0 through 10000. These do not schedule work.

Absent results and logs each default to 30 days. Empty categories have no limits. Only results allow nonempty `keepWorkflowIds`. Apply CLI limits last by field. Reject overriding `keepForever` on any selected target before touching any target. Without targets retain that policy and ignore the conflicting valid override. Messages follow results unless independently limited or kept forever. An independent policy preserves messages during result cleanup. Independent message retirement must preserve results and durably block resume.

## Targets and store binding

Visit existing user then project targets. Report `HOME/.noko` for user and use its `nokoapp` child for logs and generated data. Use `project/.noko` directly for project. Omit project when project equals home. Missing roots stay absent.

The runtime configuration path follows Rust `resolve_config_path`. A nonempty `XDG_CONFIG_HOME` selects `XDG_CONFIG_HOME/noko/config.toml`. A value that is not an admitted absolute path exits 2. Otherwise use `HOME/.config/noko/config.toml`. A present XDG base never falls back to the home file. Observe only this one entry without following links and never read its bytes, because this base has no TOML parser.

| Config entry | Session store binding |
| --- | --- |
| Absent | Database `HOME/.noko/nokoapp/sessions/runtime-message-log.sqlite` and artifact root `HOME/.noko/nokoapp/artifacts` |
| Present, linked, wrong kind or inaccessible | Unresolved. No default is substituted and no database path is observed |

The `[paths]` table is therefore never honoured by this command. Rust does not take the logs and generated roots from `config.toml`, so an unresolved binding does not stop them. Include the user target when `HOME/.noko`, its `nokoapp` child or the default database exists, or when the binding is unresolved. Include the project target when `project/.noko` exists.

The configured database and artifact root are one shared session store, as in Rust `targets.rs`. It is evaluated once. The owner is the first selected target in report order. User therefore owns it under all, and project owns it under project scope or when no user target exists. Pruning is requested when the results or independent messages policy of any selected target is active. The non-owner reports its own policy states with zero counters, no policy snapshot, no capAchieved, no orphanLocks, empty reclamation and no store warning.

## Authority and supported work

This base has no family executor, message retirement barrier or cleanup queue and no producer record for logs or generated files. The installed command therefore removes nothing in any category, in preview or apply. The adapter contains no unlink, rmdir, rename, write or SQLite call. It never opens the database or visits session artifacts. It does not read runstore, memory revisions, tombstones or delivery receipts. Doctor rows confer no deletion authority. A suffix, old timestamp, private mode or directory name proves no ownership. Do not add a test-only marker, invented backend or user-supplied manifest.

Protection means the observation succeeded and the known decision is to keep. It does not fail the target. Failure means a needed observation or capability is missing. It adds a warning, sets the target status to failed and leads to exit 1. Preview and apply give the same status, warnings, counters and exit for the same state.

### Session store categories

These rows apply to the owner target.

| Observation | Results and messages | Status and exit |
| --- | --- | --- |
| Binding resolved and database absent | Zero counters. Results keeps its active policy. Messages has no policy. No capAchieved | completed, 0 |
| Entry present at the database path or its absence cannot be established, pruning not requested | Policy states with zero counters. No capAchieved | completed, 0 |
| Same, pruning requested | Zero counters, no protected reasons, no capAchieved. Warning `sessionStoreUnsupported` | failed, 1 |
| Binding unresolved, pruning not requested | Policy states with zero counters | completed, 0 |
| Binding unresolved, pruning requested | Zero counters, no capAchieved. Warning `configurationUnsupported` | failed, 1 |

A database therefore makes a default run exit 1 in this base, since results default to 30 days. Preview fails the same way and never reports family counts. `orphanLocks` is present with zeros only for the absent row with pruning requested. That row in apply mode also carries the single Rust zero reclamation entry for the absent database. Every other row has no `orphanLocks` and empty reclamation. `skippedArtifacts` is always omitted because no pending cleanup is read.

### Logs

Observe immediate entries of the selected logs directory only when the logs policy is active. Use Rust `plan_logs` exclusions and counts for `symlink`, `notRegularFile`, `hidden` and `withinGraceWindow`. Include visible regular bytes in `beforeBytes`. An entry that Rust would select by age or cap is counted as protected with the new reason `ownershipUnverified`. This is a declared difference from Rust, which would remove it. Selected and removed counts and bytes stay zero, `remainingBytes` equals `beforeBytes` and `workLimitReached` is false. `capAchieved` is present for a configured cap and is true only when the measured bytes fit it. The target stays completed with no warning and exits 0.

A missing logs directory keeps the policy state with zero counters and completed status. An unsafe, inaccessible, changed or over-bound directory gives zero counters, no capAchieved, warning `logsUnavailable`, failed status and exit 1.

### Generated entries

Candidates are direct children of `events/receipts` or of `snapshots` below `workflow-history`. A candidate whose whole tree is strictly older than 30 days is listed by relative path in `skipped` because its ownership is unverified. It never enters `would_delete` or `removed`. `removedEntryCount` and `removedBytes` stay zero. Younger candidates and candidates containing links, special files or unreadable nodes are not listed, as in Rust. None of this fails the target. Sort receipt paths and then history paths bytewise within each target. An unsafe or inaccessible generated root, a change during the walk or an exceeded entry or depth bound gives warning `generatedUnavailable`, no paths from that target, failed status and exit 1.

### Path safety

Follow the descriptor walk in `doctorstorage/local`. Inspect components before normalization and distinguish missing from inaccessible. A target root or category directory is unsafe when it has a link component below its trusted base, the wrong kind, a foreign owner, an unsafe ACL, a mode other than 0700 or a device change. An unsafe target root adds warning `storeRootUnsafe`, fails the whole target and observes none of its children. A link on the way to the database counts as absence not established in the store table. Never follow legacy roots or open special files. Log leaves are only statted. Name the entry and depth bounds as constants.

## Plan and commit invariant

Keep typed Scope, Mode, Policy, Binding, Authority, Observation, Plan, Decision, Reason and Report in pure `odin/gcsweep`. A Darwin local adapter imports it and owns descriptors. The command host owns argv, environment, rendering and exits. Replay imports the pure decisions without storage, CLI or provider dependencies. Borrow inputs for one call. Copy retained names and evidence into caller-owned bounded storage. Release partial plans and handles on every exit. Fail the affected category on incomplete enumeration, allocation failure, invalid sizes or checked arithmetic overflow.

Authority is `Unverified` or `Verified` with a typed record binding store, object identity, generation, closed lifecycle and held exclusion. The production adapter can only produce `Unverified`. `Verified` inputs exist only for the pure decisions, proofs and replay. A successful removal through the installed command is not claimed. Before it can be, a real producer and its exclusion protocol need a new Neon design review.

1. Freeze one clock and all effective policies. Use 86400 seconds per day and widened signed timestamp comparisons. The pure family decision groups sessions by root with one acyclic connected lineage and unique members. It protects the entire family on kept workflow, unresolved lineage, conflicting or nonterminal status, missing or future time, lease, active task, pending handover, pin, live reference or busy execution lock. Unknown evidence never means idle. It sums category bytes including protected families within signed 64-bit range. Use snapshot header and referenced payload lengths for results and payload plus artifact reference byte lengths for messages. Skip zero-byte message families. Order by latest member update then root ID.
2. The pure log decision protects ages below one day even under size pressure and orders by nanosecond mtime then name. For logs and families with verified authority it selects eligible entries when age meets or exceeds the limit **or** projected remaining bytes exceed the cap. Subtract each selection once. Admit at most 1000 logs or 500 families per target and category. Set workLimitReached on a further match. Generated entries require every node strictly older than 30 days, independent of overrides.
3. Preview and apply share selection. Preview commits nothing. The pure commit decision requires apply mode, a unique selected entry, verified authority and held exclusion. It compares fresh policy, scope, root and parent bindings, device, inode, type, owner, permissions, link count, size, nanosecond times, generation, membership, references, pins and inactivity, and recomputes eligibility against current accounting. It refuses changes as `changedDuringAdmission` and busy entries as `executionLocked`. It never substitutes another candidate.

## Output

Render one deterministic report. Use Rust `report.rs` and `gc/runtime.rs` field names, optional omissions and reason codes. JSON ends with newline and includes equal `dry_run` and `dryRun`, manual trigger, generated relative path lists `removed`, `would_delete`, `skipped`, legacy results, messages and logs totals and ordered targets. Text follows `text_summary` with dry run or complete heading, three list counts, category fields in reference order and target roots.

Each target carries kind, root, completed or failed status, three categories, generated, optional orphanLocks, reclamation, optional skippedArtifacts and warnings. Preserve active, keepForever and notConfigured states, default, configured and override sources and active limits. Legacy summaries use inactive and followsResults where applicable and prefer project policy then first target then scope defaults. Legacy results and messages counters stay zero. Sum log bytes across targets. Legacy results and messages `capAchieved` is false when any session store failed. The logs value is false when any target missed its cap or could not observe its logs. These failure values differ from Rust so unknown data never claims success.

Exit 0 when every target completed, including protections and known absence. Continue other targets after a failure. Emit the report, write each bounded warning code to stderr and exit 1. Runtime and output failures also exit 1. Never print payloads or raw configuration.

## Acceptance after Neon approval

* Prove in owner-local Lean that committed identities form a duplicate-free subset of selected eligible identities with matching fresh evidence, verified authority and apply mode. Derive empty commits for preview and for unverified authority, exclusion of stale or protected entries and conservation of bytes under checked subtraction. No admits, new axioms or placeholders. Native identity, exclusion and IO remain separate obligations.
* Model observe, plan, change, busy, pin, preview, commit and retry independently in Quint. Record operation and inputs from init onward. Replay deterministic boundary, stale, protected and successful witnesses from decoded inputs through public production Odin decisions. Compare every observable at init and each step. Run a mutant dropping fresh identity equality, require the intended stale replacement mismatch and confirm clean replay. Retain seed and minimized failing ITF for regression.
* Drive the installed CLI in checked and optimized modes with bad memory fatal. Use independent fixtures and expected reports, varied names, sizes and order, exact streams and exits, help, neighboring routes and reserved service word. Cover every row of the store, logs and generated outcomes above in both preview and apply. Cover both config locations, XDG precedence, shared-store ownership under all three scopes and differing user and project policies. Cover every flag bound, replacement precedence, malformed config, no targets, mixed failures, equal ages and caps, grace both sides, strict descendant cutoff and two 60-byte log targets under separate 100-byte caps. Two successive applies give byte-identical reports and leave the tree unchanged.
* Check removal, idempotence after removal, ties, overflow, work limits, completed versus running families and follows versus independent messages at the pure decision boundary with verified typed evidence. For stale plans change identity, size, times, permissions, link count, generation, membership, references, pins and busy state in the fresh input and require refusal. These are decision checks and do not prove native removal or exclusion.
* Inject root, parent and leaf swaps, permission changes and metadata faults during adapter observation through compile-time hooks excluded from release inputs. Require the listed unavailable outcome. Compare full trees, identities, modes, contents, timestamps and sidecars before and after every preview, apply and refusal. Check descriptor and allocator cleanup and no transient creation. Guard imports with compiler dependency checks and an external consumer.
* Add `verify:gc-sweep` once to the normal mise test aggregate, preserving existing tasks, package guards, witnesses, mutants, counts and pins. Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Use `mktemp -d "$root/run.XXXXXXXX"` for TMPDIR, TMP and TEMP. Use private synthetic HOME, cwd, XDG, stores and generated fixtures only. Keep generated binaries and traces under `.raven`. Clean only the owned run. No real stores, services or network.

The verification node owns the foreground commands below and records complete log paths and final statuses. The coordinator owns full integration. Neon reviews hardcoding, readability, product behavior, proof and test integrity and reports remaining gaps separately. Keep unverified obligations open.

```sh
git diff --check HEAD
mise run --jobs 1 --continue-on-error verify:gc-sweep ::: verify:service-manifest ::: verify:packages ::: verify:discovery
```
