# Offline event rule validation

First design only. Independent read-only design review must explicitly approve this contract before implementation. All gates remain open.

## Checked route

At Rust revision `a5e62e1aa6e2420f1a24de437dcba95ebf516340`, `src/commands/services/events.rs` scans options and renders the result. Its `operations.rs` validates the entire file before opening the session store. It calls `resolve_db_workflow` once per rule with ephemeral lookup disabled. The resolver checks visibility and active state. It does not dispatch or validate a run. The current Odin target uses the local durable catalog.

Keep the sole `main.odin` events hook. Insert one exact validate branch in Darwin `events_main` before ledger parsing. Preserve every old line in order, including occurrence and any integrated schedules, list or replies routes. Never claim another verb because its argument says validate. Leave discovery tables, spellings, dependencies and schedule writes alone.

* Recognize validate as the sole positional operation. Respect the archived scanner order, including known options before or after the verb and nonempty attached or separate values. Consume option values before identifying the verb. Leave unrelated tails with their original parser. Help prints events usage and exits 0 without input access.
* Accept one `--scope` of user, project, auto or all. Omission, auto and all give the same unfiltered lookup within admitted authority. Accept one `--output` of json, jsonl, text or table. Preserve inert shared flags `--dry-run` and `--read-only` and shared values `--event-file`, `--file`, `--mock-scenario`, `--runtime-environment-channel`, `--limit` and `--status`. Check limit 1 through 1000 and status dispatched, skipped or failed. Never dereference those values. Reject duplicate value options, unknown or removed flags including `--event-root`, invalid scope or format, missing values and extra operands with specific stderr usage, empty stdout and exit 2 before reads.
* Every output mode including default emits one compact JSON object and newline on stdout. The sole field is an ordered array of diagnostic strings. Success is exactly `{"diagnostics":[]}` and exit 0. Nonempty reports exit 1 with empty stderr. Escape subjects as JSON. Buffer before publication. Root admission, catalog infrastructure, allocation, cleanup or output failure exits 1 with bounded stderr. Never publish a partial decision or signal success on a short write.

## Owners and read order

1. The CLI host owns argv, paths, grants, file identity, scope and output. Resolve the historical config from absolute nonempty `XDG_CONFIG_HOME/noko/config.toml` or `HOME/.config/noko/config.toml`. Reject invalid explicit locations. Use the default `HOME/.noko/nokoapp/events` on absent configuration or omitted override. Admit a private bounded TOML config and honor absolute `[paths]` key `event_root`. Fail closed on malformed, conflicting or unsupported settings. Never follow other configured resources. Current `localconfig` profile settings are a separate format.
2. Read only `events.json` beneath that root. Ignore the embedded root for selection. Walk descriptors without following links. Require safe ancestors, private caller-owned directories and readable single-link regular files. Use provider metadata predicates. Bound both files to 1 MiB each. Reject special files without blocking, identity changes, growth and short reads. Missing or unsafe event files yield `cannot read event configuration`. Bad JSON, shape or bounds yield `invalid event configuration`. Both stop before catalog access.
3. Import `eventschedulefile` and `eventschedules`. Reach the private decoder and predicates only through the two provider boundary files specified below. Never copy the parser. The seven provisional files stay frozen and untracked here.
4. Allocate the event bytes with one allocator and pass both to `visit_bytes`. Ownership always transfers to that call. Inside the visitor call `each_diagnostic` with the selected root. Copy each message and subject into owned output before the callback returns. If the config is clean, copy each rule `id` and `workflow` pair in rule order. Catalog lookup starts only after `visit_bytes` returns `.Ok`. An allocation failure, a stopped emission or any other visit status discards all pending results. `.Invalid` yields `invalid event configuration`. `.Out_Of_Memory` is an infrastructure failure.
5. A clean empty rule list succeeds without opening a store. This narrows the historical unconditional open to avoid unrequested reads. Otherwise use `catalog_read_root` with the current matched `NOKO_CATALOG_CONFIG` and `NOKO_CATALOG_STORE` paths or descriptor pair. Verify authority, directory and database identities. Use read permission only. Scope must be established independently of argv. For explicit project require the authority config directory to match the admitted current project's `.noko` by device and inode. For user require the admitted personal config directory containing the selected config. Reject ambiguous or mismatched bindings before lookup. This is a proposed single-authority mapping. The catalog binds directories and has no historical package scope column. Never infer scope from `user_owned`, a project variable alone or a workflow name. No cross-store search. Mixed package visibility, package guards, historical assets and overlays require another backend. Refuse requests requiring those states.
6. Catalog owns a narrow batch read over existing local Hako SQLite. Keep SQL and handles private. Current `catalog.open(.Existing)` acquires writer fences and `sql_open_private` uses create-capable open and `BEGIN IMMEDIATE`. Add an independent read path with existing-only read fences, read-only SQLite open, verified read-only mode and one consistent read transaction. Retain authority, schema, defensive settings, disabled extensions, identity and snapshot checks. Refuse busy, recovery or sidecar-dependent states unless safe read-only access is guaranteed. Never initialize, migrate, create locks or journals, repair or use Turso.
7. Resolve exact IDs against live heads in file order, including repeated references and paused sources. Reuse catalog snapshot admission and digest checks with empty inputs and no source export. Refuse unavailable bindings or grants. Never derive permissions. Distinguish absent from tombstoned and invalid definitions. Emit `rule <id>: unknown workflow`, `rule <id>: workflow is deactivated` or a stable rule-specific admission diagnostic. Collect all ordinary misses. A missing database, authority failure, damaged snapshot, query or close failure invalidates the whole batch. Discard pending results and report catalog failure on stderr. Release statements, plans, transactions, handles, descriptors and owned buffers on every exit. Check integer bounds before conversions and copies.

## Provider boundaries

This design approves exactly two new files in the provider packages. They are the only exceptions to keeping new code in its own package. Both are additive. Neither changes the seven frozen files or their behavior. Neither reads paths, opens handles or writes. This lane owns and tracks both files. The schedule owner must be told about them at integration.

### Decoded config visitor

The file is `odin/eventschedulefile/visit.odin`.

```odin
Visit_Status :: enum u8 {
	Ok,
	Invalid,
	Out_Of_Memory,
}

Visitor :: #type proc(config: ^es.Config, user: rawptr)

visit_bytes :: proc(data: []u8, visitor: Visitor, user: rawptr, allocator := context.allocator) -> Visit_Status
```

* `data` must come from `allocator`. The call owns it and releases it on every status.
* Input longer than `MAX_DOCUMENT` is released and returns `.Invalid` without decoding.
* The call passes `data` to `load_bytes` and defers `loaded_destroy`. It maps `Decode_Result` one to one.
* The visitor runs exactly once on `.Ok` and never otherwise. It does not run `eventschedules.validate`.
* The config and every slice and string reachable from it are borrowed. They are valid only until the visitor returns. The visitor must not modify them or keep references to them.

### Per diagnostic emission

The file is `odin/eventschedules/each_diagnostic.odin`.

```odin
Diagnostic :: struct {
	message: string,
	subject: string,
}

Emit :: #type proc(diagnostic: Diagnostic, user: rawptr) -> bool

each_diagnostic :: proc(cfg: ^Config, root: string, emit: Emit, user: rawptr) -> (complete: bool)
```

* One `emit` call corresponds to one `diagnose` call in `validate`. The printed array element is `message` followed by `subject`.
* Order, conditions and message text match `validate`. The root check comes first. Sources follow, then rules with their templates, then environment names.
* The file calls the existing `parse`, `env_name_ok`, `webhooky_ok` and `reference_ok`. It restates only the `validate` loops and the template reference scan because those write into `Report`.
* `message` is static. `subject` borrows from `cfg` or is empty. Both must be copied before `emit` returns.
* `emit` returning false stops the walk and returns `complete` false. The procedure allocates nothing and has no size limit of its own. It never truncates.

The restated loops can drift from `validate`. A parity test in the gate guards this. For each fixture it calls both procedures. The emitted count must equal `Report.count`. The elements joined with `"; "` must equal `report_text` with a buffer large enough to avoid truncation. Zero emissions must match a true result from `validate`. Fixtures must trigger every `diagnose` call and include several errors at once. Separate assertions compare the exact element array for source IDs, rule IDs, template keys and environment names that contain `"; "`.

## Decision and evidence

Keep `odin/eventvalidation` pure. Import only core and needed schedule value types. Pass plain host facts and ordered outcomes. No paths, handles, transport, provider calls or test tables. The public transition requests lookup only after successful configuration and authority admission with remaining rules. Each outcome consumes exactly one expected ordinal. Reject missing, surplus or reordered outcomes. A successful validation requires clean config, and either zero rules or an admitted, successfully closed read with exactly one live result per rule. Terminal failure cannot become success. A new invocation starts empty. No transition authorizes writes or launches.

* Prove the same ordinal comparisons, lookup guard and success equivalence by induction over outcomes in runnable pinned Lean beside the owner. Include empty, last, excess and failed-close witnesses. Audit axioms and reject warnings and placeholders. The theorem assumes host facts. It proves no filesystem or SQLite behavior.
* Model init, parse, load, reject, authorize, open, resolve, close, publish and reset in Quint. Record operation and inputs in post-state. Track remaining count, ordered diagnostics, read requests, exit, writes and launches. Require deterministic success, mixed misses, denied scope, bad config, late failure and restored success traces. Replay typed inputs through public production decisions from an independent Odin consumer. Compare every observable at init and each step. Require divergence for inverted authority, early lookup, skipped last rule, miss as live, failure as miss, ignored close and stale diagnostics. Retain seeds and minimize real failing traces under tests.

## Native acceptance

* Run ordinary pinned debug and `-o:speed` CLI binaries on fresh synthetic private fixtures. Reproduce Rust `cli_events.rs` cron success with no rules and chat-sdk exit 1. Check exact streams, exits, help, option ordering, bad arguments, ignored path traps and all modes. Compare old route order and behavior. Change files and IDs between invocations to expose canned answers.
* Exercise defaults, XDG and override precedence, missing, malformed, duplicate decoded keys, wrong types, missing `input_template`, unsafe links, oversized and exact-limit files. Cover duplicate source and rule IDs, distinct `a/b` and `a%2Fb`, unknown source, invalid cron even when paused, both overlap spellings on non-cron, custom, legacy gateway aliases, missing or malformed webhooky UUID, bad slugs, duplicate or excessive webhooky env names and lowercase global names. Check nested allowed event, source and binding references, unresolved and unclosed references, delimiter-bearing IDs and multiple errors. Rules define no recursive edges. Check cycles and duplicate nodes at real workflow admission and confirm rejected imports leave no live head.
* Seed actual private catalogs through catalog CLI init and import outside validation. Reopen, update, delete and restore between reads. Exercise both scope bindings, wrong owner or project, repeated IDs, live and absent mixtures, damaged bytes, wrong authority, missing store and failed close. Restore fixtures and require clean success. Independently inspect typed file data and SQLite rows. Compare bytes, metadata, directory entries, heads and receipts before and after. Instrument attempted opens, writes, process starts and network calls. Require zero forbidden attempts even for named actions, plugin fields, agent definitions and paths in templates. Never read env values named by sources, payload files, receipts or credentials.
* Exercise independent public imports, private symbol rejection, allocation faults, bad-memory detection and cleanup. Check transitive imports with the package dependency helper and actual native links. Keep the decision consumer free of CLI, storage and launch dependencies. Exercise `visit_bytes` and `each_diagnostic` from an independent consumer. Cover every visit status, the single visitor call, early emit stop, allocation faults and release of the input bytes on every status. Preserve Hako, existing Odin flags, Sonnet 5.6 and all prior proof and verification gates.

## Implementation notes and gaps

* The pure decisions are `odin/eventvalidation`. The host is `odin/eventvalidationcli`. The catalog batch read is `odin/catalog/resolve_darwin.odin`. The gate is `odin/eventvalidation/check.py`.
* The TOML reader accepts a strict subset. It refuses inline tables, dotted keys, quoted keys, multi line strings and other value types. A valid historical file that uses them is refused.
* The plugin catalog URL check is narrower than the historical check for IPv6 hosts. Only `[::1]` is accepted.
* The catalog stores no package scope. Explicit scope binds the single authority directory. Mixed package visibility, package guards, historical assets and overlays need another backend.
* The reader refuses a store with a journal, WAL or shared memory file. A catalog command must recover it first.
* File trees and launch shims are checked. Attempted opens and network calls are not traced at the system call level. That instrumentation is still open.
* A failed close is exercised in the catalog package test with a real unfinished statement. The CLI fixtures do not inject it.
* Parity tests for `each_diagnostic` live in `tests/event_validation_provider` so the provider packages gain only the two approved files.

## Integration

After approval add only `verify:event-validation` to `mise.toml` and append it once to the test aggregate. Add the two provider boundary files. They do not compile without the schedule provider. Integrate the reviewed provider before shipping and before building this route from a clean checkout. If the schedule owner changes `load_bytes`, `loaded_destroy` or `validate`, update the boundary files and rerun the parity tests. Verify the seven supplied hashes and untracked status in this checkout. Keep gitlinks unchanged. Use pinned mise tools in the foreground. Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Use `mktemp -d "$root/run.XXXXXXXX"` for TMPDIR, TMP and TEMP. Separate private Raven run paths for builds, traces and fixture scratch including HOME, XDG, cwd and databases. Clean only owned artifacts. No live accounts, services, UI, providers or user data.

The verification node owns the supplied provider check, `git diff --check HEAD`, `mise exec -- odin check odin/cmd/noko -thread-count:1 -no-entry-point -vet` and `mise run --jobs 1 verify:event-validation ::: verify:catalog-admission`. Record each final exit and complete log path. Missing prerequisites or incomplete evidence leave the gate open. The coordinator runs `mise run test` on integrated sources.
