# Local mesh administration

The independent read-only design review approved this contract. The
implementation follows it. Its checks have not run yet. The verification step
runs `verify:mesh-local`.

## Boundary

The baseline is a5e62e1aa6e2420f1a24de437dcba95ebf516340.
Use the parser and queries in `src/commands/mesh.rs`, the mesh database,
identity and telemetry modules and `tests/integration/cli_mesh.rs`.
The parser accepts output selection for peer list even though the catalog omits it.

Add one exact `mesh` hook in `odin/cmd/noko/main.odin` before the final
AI fallback. Preserve every existing line in order. Keep `serve` separate.
Leave it explicitly unavailable with exit 1 where no live host exists.
Never fall through to a worker. Leave operator tables and other routes alone.

* `odin/meshcli` borrows argv, validates syntax, admits the root, samples
  wall time once per report and renders complete typed results.
* `odin/meshstore` owns private path checks, Hako SQLite, transactions,
  typed decoding and public config, peer, policy and telemetry readers.
  Keep statements and native handles private. No Turso.
* `odin/meshrules` owns domain types, canonical roles, bounds, tags,
  identity comparisons, transition decisions and public age and health functions.
  Import no storage, CLI, clock, process or network code. The host checks
  ownership, scope and actual rows. Pass only plain facts to decisions.
  Use the same decisions for writes and replay.

No sockets, discovery, identity lookup, authentication, credential issuance,
provider, agent, plugin, UI or service start. Store the socket path as text.
Live enrollment, delivery, sampling and serving need another backend.

## Invocation

After `noko mesh` accept exactly these forms. ROLE is `main` or `sub`.
FORMAT defaults to `text` and also accepts `json`.

```text
init --env-id ID --role ROLE [--listen IP:PORT] --tailscale-socket PATH [--reset]
peer add ENV --peer-id ID --role ROLE [--addr IP:PORT]
peer remove ENV
peer list [--output FORMAT]
delegate-policy set NODE --allow-tags TAGS
delegate-policy show NODE
nodes [--output FORMAT]
telemetry [NODE] [--output FORMAT]
```

Require the action first. Collect positionals in order. Allow options anywhere
after the action, even before the second verb. Split at the first equals or
consume one following value. Reject empty values, values starting with `--`,
duplicates across forms, unknown or misplaced options and wrong arity.
Only init accepts one bare `--reset`. Invalid syntax or values exit 2 before
storage. Report a specific usage error on stderr. Operational failures exit 1.
Success exits 0. Writes are silent. Never print raw invalid data or partial
results on validation failure. Detect failed output writes.

Require an absolute socket path. Sub requires listen. Parse literal IPv4 or
bracketed IPv6 with decimal u16 port. Reject names and trailing bytes.
Canonicalize mapped IPv4 for listen membership in `100.64.0.0/10` or
`fd7a:115c:a1e0::/48`. Peer addresses only need socket syntax.
Split tags on commas without trimming or deduplication. Require 1 to 64
entries of 1 to 64 bytes matching `[a-z0-9:._-]+`.

The reference lacks the ID parsers and enrollment body. Proposed local
subset for review uses nonempty ASCII letters, digits, dot, underscore and
hyphen for environment names and also colon for peer IDs. Reject dot paths,
empty colon components, whitespace, controls and separators used in paths.
Match whole IDs case sensitively. Accept `nodekey:abc` and `peer-test`.
Apply environment validation to NODE too. Do not claim full wire parity.

## Durable invariant

Proposed explicit host input is `NOKO_MESH_ROOT`, an absolute private app
root supplied by the caller. Append only `mesh/mesh.sqlite`. No implicit
home or cwd lookup. Superseded for an unset variable only by
`noko-default-root.md`: the CLI then uses `HOME/.noko/nokoapp`, and only
`init` creates it. Reject an empty or relative value, traversal, links, wrong owner,
public access, nonregular or multiply linked files and unsafe sidecars, including
a sidecar whose inspection fails for another reason than its absence.
Walk without following links. Pin directory identity through open and
check the opened file. Refuse unsupported platforms or unsafe replacement.
Create private directories at 0700 and files at 0600. Never repair permissions.

Enable and verify foreign keys per connection. Bound busy waits to five
seconds. Bind values. Under a write lock check version, schema, constraints
and integrity before changes. Use an identified local schema with ordered
transactional migrations from empty through local v1. Reopen matching stores
without rebuilding. Reject unknown populated layouts, incomplete migrations,
future versions and broken keys even on reset. Rust versions 1 through 8
include backend tables whose full DDL is absent. Never label a partial
schema Rust v8 or silently convert it. Require independently verified schema
support before opening such stores. Preserve unrelated tables and rows.

| Relation | Required local keys and values |
| --- | --- |
| mesh_config | singleton primary key checked equal to 1, env_id, role, nullable listen, tailscale_socket |
| peers | env_id primary key, unique peer_id, role opposite local |
| mesh_peer_addrs | env_id primary key referencing peers with delete cascade, nullable addr |
| peer_bindings | keyed by peer environment with a peer foreign key, preserve existing binding data |
| delegate_policy | env primary key, allow_tags JSON string array |
| telemetry_cache | env primary key, snapshot JSON text, received_at signed i64 milliseconds |
| outbox and dead_letters | distinct durable message keys, target_env and retained payload, independent of peer lifetime |

Require nonnull keys and required fields. Keep cache and policy independently
keyed as in the original DDL. Read one consistent snapshot. For mutations
begin immediate before reading decision facts. Commit once after all effects
and integrity checks. Roll back on refusal or failure. In particular combine
reset with config replacement and enrollment with address upsert. Report
uncertain commit errors explicitly and reopen to establish durable state.

* Init inserts or updates the singleton. Same identity can replace listen
  and socket without losing peers. Check role then env change. Either requires
  `--reset`. That flag alone confirms deletion even for unchanged identity.
  Clear exactly addresses, bindings, peers, cache, policy, outbox and dead
  letters. Never delete the database.
* A reset is refused beside a running server of the same directory and while a
  task is active. `serve` holds a shared lock on the directory and a reset takes
  it exclusively. A reset retires the task and run history into numbered
  `sub_tasks_reset_N` and `sub_runs_reset_N` tables.
* Add requires initialization, a different environment and opposite role.
  Main needs a sub address. Reject conflicting identities for one environment,
  reused peer IDs and conflicting bindings. Repeat enrollment preserves
  bindings and updates only the address, including absent to NULL.
* Remove deletes bindings, address, cache, policy and peer for that exact
  environment. Missing is success. Preserve queues and every other target.
* Set requires an enrolled peer. Replace its ordered JSON array. Show joins
  with commas and appends LF. Missing policy prints just LF.

Borrow input only during calls. Copy SQLite columns before step or finalize.
Return owned results with caller allocator and one documented destroy
operation. Unwind partial allocations, statements, transactions and handles
in reverse order on every exit. Keep failed opens inert. Reject stale or
closed handles. No returned slice depends on an open database.

## Reports

Order by binary environment name. Text prints one compact JSON object per
line. JSON prints one LF-terminated object with array key `peers`, `nodes`
or `telemetry`. Sort object keys recursively and escape strings. Empty
means zero lines or an empty array.

Peer list and nodes start from peers. Left join address and cache. Return
`env_id`, `peer_id`, `role`, `addr`, `health`, `telemetry_age_ms`,
`active_drones` and `dead_letters`. Count actual dead letters by target,
including zero. Missing address is null. Missing cache gives unknown health
and null age and drones. Keep measured zero distinct.

For present cache compute `min(INT64_MAX, max(0, now_ms - received_at))`
in mathematical integers. Use signed saturating subtraction. Below 25000
is online. Below 35000 thereafter is suspected. Otherwise offline.
Cache staleness strictly above 45000 is separate and never hides a row.

Telemetry scans cache independently. Apply the optional exact environment
filter before snapshot decoding. Emit `node`, `received_at_ms` and typed
`telemetry`. Require matching node_id, valid role consistent with any peer,
finite cpu_utilization, unsigned memory_free_mib, disk_free_mib, active_drones,
max_drones and epoch, string workflow_catalog_digest, string arrays toolchains,
delegatable_tags and capability_tags, and arrays ai_quotas and active_tasks.
Validate both tag lists with a combined limit of 64 and allow empty lists.
Reject malformed, duplicate, missing, overflowing or unexpected fields.
Never echo opaque JSON. Nonempty nested quota or task records require
verified field contracts absent here. Fail explicitly until supported.

## Acceptance after approval

1. Run independent table-driven argv and value cases through both real
   pinned CLI builds in debug and `-o:speed`. Assert exit, stderr, exact
   stdout and disk effects. Cover all forms, option permutations, duplicate
   reset, bad roles, IDs, ports, relative socket, missing listen, wildcard,
   loopback, both sides of each prefix, mapped addresses, empty tags,
   uppercase, equals and 64 versus 65 bytes and entries. Guard prior dispatch
   order and exact spellings. Never execute a live route.
2. Reproduce role and env change refusal with peers intact, confirmed reset,
   add/list/remove, missing enrollment and `rust,auth:cursor` round trip.
   Check both role directions, conflicting adds, repeated operations and
   removal cleanup. Seed independent Hako rows including bindings, queue
   sentinels, multiple targets and unrelated data. Compare every affected
   table after reopen. Race separate connections on distinct and identical
   keys. Require serial outcomes. Force failure after first writes during
   add, remove, reset and migration. Compare full prior state, remove only
   fixture faults and retry. Probe lock timeout, foreign key violations,
   bad versions, unsafe paths, malformed policy and corrupt snapshots.
3. Independently decode both output modes. Vary names, counts and snapshots
   to catch canned results. Include cache-only rows, absent filters, nulls,
   zero drones, multiple dead letters and a synthetic excluded marker.
   Exercise wall-clock ages near 0, 26000 and 36000 with elapsed-time checks.
   Call the public pure API at future times, signed extremes and just below,
   at and above 25000, 35000 and 45000. No clock override in the CLI.
4. Compile external consumers of rules and typed readers. Test lifetime
   after close, allocation failures, repeated cleanup and checked leaks.
   Verify private access fails for the intended reason. Inspect actual
   transitive imports with the package dependency helper and linked binaries.
   Keep Hako out of rules and test, transport and provider imports out of
   the local production chain. Reject fixture literals and answer tables.
5. Run warning-free pinned Lean with no placeholders or added axioms.
   Prove the bounded signed age implementation equals the mathematical
   clamp and each health comparison iff its interval. Prove changed identity
   without reset refuses, refusal preserves state and repeated successful
   replacement is idempotent. Check executable examples against production
   decisions. SQLite atomicity needs separate native evidence.
6. Model config, peers, addresses, bindings, policies, cache, queues,
   time, staged writes, commit and rollback in Quint. Check uniqueness,
   scoped deletion, repeat stability, read purity and unchanged durable
   state on every refusal. Record inputs and outcomes. Require deterministic
   witnesses for each operation, conflict, threshold and injected failure.
   Replay typed ITF from initialization through public production decisions.
   Derive actual state only from inputs. Compare all observables each step.
   Require targeted mutants for reset bypass, alias acceptance, extra deletion,
   partial commit and inclusive thresholds to diverge. Restore and rerun.
   Retain seeds and minimized replayable regressions under tests.

## Implementation notes

* No public handle exists. Every public call opens, runs one transaction and
  closes. A stale or closed handle cannot be presented.
* The root must already exist at 0700. Only `mesh/` and `mesh.sqlite` are
  created, and only by `init`. Reads of a missing store print empty results.
  `peer remove` succeeds. `peer add` and `delegate-policy set` refuse.
* Local schema v1 has application ID 1313557843. Triggers, added indexes and
  outside foreign keys on its tables are refused. Other tables are preserved.
* `peer_bindings` holds env_id, peer_id and opaque binding data. Nothing in
  this scope writes it. A disagreeing row refuses enrollment.
* Names and peer IDs are at most 128 bytes. The socket path is valid UTF-8
  without control bytes and at most 1024 bytes. The root is at most 900 bytes.
* `cpu_utilization` prints the stored JSON number text. Snapshot roles are
  `main` or `sub`.

Gaps that need another backend are `serve`, live enrollment, handshake,
delivery, sampling, nested quota and task records and stores written by the
Rust versions 1 through 8. Each fails explicitly.

## Integration

The one shared source edit is the `mesh` hook and its import in
`odin/cmd/noko/main.odin`. The operator help registry does not list `mesh`.
Changing it belongs to the discovery contract.

Append only `verify:mesh-local` to the existing `tasks.test` dependencies
in mise.toml. Use existing Raven, package and Hako prerequisites and Odin
flags. Keep Sonnet 5.6, gitlinks, proofs and all other tasks intact.
Fail on missing tools, empty coverage, skipped witnesses or incomplete logs.
Resolve the AGENTS build root before HOME changes. Separate private build
scratch from checkout Raven traces and binaries. Put synthetic HOME, XDG,
cwd, databases and fixture temp paths inside a unique private `.raven` run.
Use no live inputs or network. Clean only owned scratch by exact path.

Verification owns these foreground commands. Record each final exit status
and complete retained log path. The coordinator runs integrated `mise run test`.

```sh
git diff --check HEAD
mise exec -- odin check odin/cmd/noko -thread-count:1 -no-entry-point -vet
mise run --jobs 1 verify:mesh-local
```
