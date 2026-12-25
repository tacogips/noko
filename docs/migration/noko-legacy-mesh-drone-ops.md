# Legacy drone approval and local sub-node mesh serving

This design specifies the migration of `Cli.drone.approve` and `Cli.mesh.serve`
from historical Rust commit `a5e62e1a` onto the current Odin baseline at
`87cbcbec` with Hako SQLite and pinned dependencies. Implementation waits for
independent design review approval. The verification step owns
`verify:mesh-drone-ops`, `verify:mesh-local`, `verify:topic-delegation`, and
`verify:packages`.

## Historical and current anchors

Historical Rust anchors at `a5e62e1a` define the command names, flags, and
state transitions.

* `crates/core/noko-surface/src/catalog_rows.rs` registers `drone.approve` with
  CLI path `noko drone approve` and option `--reject`, and `mesh.serve` with
  CLI path `noko mesh serve` and no options.
* `src/commands/drone.rs` parses `noko drone approve <proposal-id> [--reject]`
  and dispatches to `DeterministicControl::approve`.
* `crates/services/noko-orchestrator/src/control.rs` and `approval.rs` resolve
  a pending proposal at most once inside an immediate SQLite transaction, expire
  stale proposals after 24 hours, issue a human approval token and submit
  `InboxCommand::ContinueApproved` with idempotency key
  `continue-approved:<proposal-id>` only on approval, and refuse unknown or
  already-resolved proposals.
* `src/commands/mesh.rs` parses `noko mesh serve` with zero positional
  arguments and zero options and dispatches to `composition::mesh::serve_sub`.
* `src/composition/mesh.rs` checks that `mesh_config` exists, enforces
  `role == Sub`, requires a valid listen bind address, opens `mesh/mesh.sqlite`
  for sub-task and outbox storage, wires a local drone launcher, and serves the
  sub-node host.

Current Odin anchors at `87cbcbec` constrain routing and package boundaries.

* `odin/cmd/noko/main.odin` already routes `drone` to `workcli.delegation_main`
  and `mesh` to `meshcli.process_main`. This file stays unchanged.
* `odin/workboard/delegation.odin` defines `Route` without `Approve`, and
  `odin/workcli/delegation.odin` defines `VERBS` without `drone approve`.
  `odin/workboard/handover.odin` checks `route[0] > u8(Route.Reopen)` for
  signed `NKWHREQ2` envelopes, so placing `Approve` after `Reopen` keeps all
  existing signed handover parsing and `topicdelegation` behavior intact.
* `odin/meshcli/parse.odin` already parses `Action.Serve` and rejects any
  arguments or options with exit 2. This file stays unchanged.
* `odin/meshcli/run_darwin.odin` currently returns `SERVE_ERROR` unconditionally
  on `.Serve` and skips the `NOKO_MESH_ROOT` check for `.Serve`.
* `tests/meshlocal/check.py` forbids `core:net` and `core:os` in
  `odin/meshrules`, `odin/meshstore`, and `odin/meshcli`, and forbids
  `vendor/miko`, `odin/adapter`, `odin/cmd`, and other host packages in the
  transitive dependency closure of `odin/meshcli`.
* `tests/meshlocal/cli_check.py` asserts the old stub refusal message on an
  uninitialized root and on a `Main`-role root.

## Allowed file scope

Changes stay strictly within these paths.

* `docs/migration/noko-legacy-mesh-drone-ops.md`
* `odin/workboard/delegation.odin` and `odin/workboard/delegation_test.odin`
* `odin/workboard/store/delegation_darwin.odin` and
  `odin/workboard/store/delegation_darwin_test.odin`
* `odin/workcli/delegation.odin`, `odin/workcli/delegation_test.odin`,
  `odin/workcli/delegation_darwin.odin`, and
  `odin/workcli/delegation_darwin_test.odin`
* `odin/meshcli/run_darwin.odin` and `odin/meshcli/run_darwin_test.odin`
* `odin/meshserve/` including `odin/meshserve/proofs/MeshServe.lean` and
  `odin/meshserve/model.qnt`
* `tests/meshlocal/cli_check.py` for the two `mesh serve` refusal assertions
* `tests/mesh_drone_ops/` including `tests/mesh_drone_ops/check.py`
* `mise.toml` for `verify:mesh-drone-ops` and its inclusion in `tasks.test`

All unrelated commands, existing test names, package guards, and vendor pins
remain untouched.

## Package boundaries and ownership

Every package keeps a single clear responsibility and respects existing
`deps.py` guards in `verify:topic-delegation`, `verify:mesh-local`, and
`verify:packages`.

* `odin/workboard` stays pure with no storage, OS, network, clock, or vendor
  imports. It owns `Route.Approve`, proposal value types, proposal ID
  validation, and the pure single-resolution transition `proposal_decide`.
  Existing private symbols listed by `tests/topicdelegation/gate.py` stay
  private.
* `odin/workboard/store` owns durable proposal resolution in Hako SQLite
  (`vendor/hako/.raven/libhako_sqlite.a`) under `<root>/bot/orchestrator.sqlite`.
  SQLite handles and prepared statements stay private to the package. No Turso
  dependency is used.
* `odin/workcli` owns CLI parsing, help text, and Darwin host dispatch for
  `noko drone approve`. It imports `odin/workboard` and `odin/workboard/store`
  and never imports `odin/cmd`, `odin/adapter`, `odin/flowrun`, or `vendor/miko`.
* `odin/meshcli` stays free of `core:net`, `core:os`, and `vendor/miko`. Its
  Darwin host `odin/meshcli/run_darwin.odin` delegates `Action.Serve` to
  `odin/meshserve`.
* `odin/meshserve` owns Sub-role serve admission, local loopback socket
  serving, Hako SQLite sub-task and outbox persistence over `<root>/mesh/mesh.sqlite`
  alongside `odin/meshstore` public readers, and a typed `Drone_Launcher`
  callback contract. Keeping agent execution behind the `Drone_Launcher`
  callback preserves Miko as the sole agent boundary without importing
  `vendor/miko` into `odin/meshcli`'s transitive dependency closure.
  `odin/meshserve` imports only `odin/meshrules`, `odin/meshstore`, Hako SQLite,
  and standard library packages needed for loopback sockets and bounded JSON.

## Operation 1 `Cli.drone.approve`

### CLI contract

`noko drone approve` keeps the historical path and options while supporting
explicit private root selection for offline and test execution.

```text
noko drone approve <proposal-id> [--reject] [--store DIR] [--json]
```

* `<proposal-id>` is one required positional argument. It must be 1 to 128
  bytes of ASCII letters, digits, `-`, `_`, `.`, or `:`. Reject empty strings,
  whitespace, control bytes, NUL, path separators, or leading `--`.
* `--reject` is an optional boolean flag. Duplicate `--reject` exits 2.
* `--store DIR` optionally supplies the private absolute app root directory.
  When omitted, `odin/workcli/delegation_darwin.odin` reads `NOKO_DRONE_ROOT`.
  If neither is set, the command exits 1 with a fixed refusal and touches no
  files, never falling back to `$HOME` or `$PWD`.
* `--json` optionally emits a single canonical JSON object on stdout.
* Missing `<proposal-id>`, extra positionals, unknown flags, duplicate flags,
  or malformed `<proposal-id>` exit 2 before any filesystem or SQLite IO. Error
  messages use fixed text and never echo raw invalid caller input.
* `noko drone approve --help` and `noko drone --help` document the command
  without opening any store.
* All existing `noko drone list`, `status`, `monitor`, `answer`, and `cancel`
  grammars, exit codes, and outputs stay unchanged.

### Pure transition in `odin/workboard/delegation.odin`

Add `Approve` at the end of `Route` after `Reopen` so `Route` ordinals
`None..Reopen` never shift and `route_action(.Approve)` returns `.None`.

Define these pure types and procedures.

* `PROPOSAL_EXPIRY_SECONDS :: i64(24 * 60 * 60)`
* `Proposal_Status :: enum u8 { Pending, Approved, Rejected, Expired }`
* `Proposal_Decision :: enum u8 { Approve, Reject }`
* `Proposal_Error :: enum u8 { None, Not_Found, Already_Decided, Expired, Invalid_Proposal, Busy, Corrupt, Unsafe_Store, IO, Out_Of_Memory }`
* `Proposal_Record :: struct { status: Proposal_Status, created_at: i64, decided_at: i64, has_decided_at: bool }`
* `Proposal_Outcome :: struct { err: Proposal_Error, next_status: Proposal_Status, enqueue_continuation: bool, issue_token: bool, decided_at: i64 }`
* `proposal_id_valid :: proc(id: string) -> bool`
* `proposal_decide :: proc(found: bool, record: Proposal_Record, decision: Proposal_Decision, now_sec: i64) -> Proposal_Outcome`

Transition rules for `proposal_decide` are total and deterministic.

1. When `found` is false, return `err = .Not_Found` with
   `enqueue_continuation = false` and `issue_token = false`.
2. When `record.status != .Pending`, return `err = .Already_Decided`,
   `next_status = record.status`, `enqueue_continuation = false`, and
   `issue_token = false`.
3. When `now_sec >= record.created_at` and
   `now_sec - record.created_at >= PROPOSAL_EXPIRY_SECONDS`, return
   `err = .Expired`, `next_status = .Expired`, `decided_at = now_sec`,
   `enqueue_continuation = false`, and `issue_token = false`.
4. When `decision == .Approve`, return `err = .None`, `next_status = .Approved`,
   `decided_at = now_sec`, `enqueue_continuation = true`, and
   `issue_token = true`.
5. When `decision == .Reject`, return `err = .None`, `next_status = .Rejected`,
   `decided_at = now_sec`, `enqueue_continuation = false`, and
   `issue_token = false`.

### Durable Hako SQLite store in `odin/workboard/store/delegation_darwin.odin`

Proposal persistence lives in `<root>/bot/orchestrator.sqlite` using Hako
SQLite (`../../../vendor/hako/.raven/libhako_sqlite.a`). All handles and
prepared statements remain `@(private)`.

Security and durability checks match `odin/meshstore`.

* `<root>` must be an absolute path with no `.` or `..` components, walked
  with `O_NOFOLLOW`, owned by `geteuid()`, and mode `0700`.
* `<root>/bot` must be mode `0700` and owned by `geteuid()`.
* `<root>/bot/orchestrator.sqlite` must be a regular file with `st_nlink == 1`,
  mode `0600`, owned by `geteuid()`, opened with `SQLITE_OPEN_NOFOLLOW`,
  `PRAGMA busy_timeout = 5000`, `PRAGMA foreign_keys = ON`, and
  `PRAGMA synchronous = FULL`.
* If `<root>/bot` or `orchestrator.sqlite` does not exist during
  `proposal_decide_store`, return `.Not_Found` without creating any directory
  or file.

Schema tables match historical `approval.rs` and `inbox.rs`.

```sql
CREATE TABLE IF NOT EXISTS proposals (
    proposal_id TEXT PRIMARY KEY,
    drone_id TEXT NOT NULL,
    digest TEXT NOT NULL,
    preview_json TEXT NOT NULL,
    status TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    decided_at INTEGER,
    origin TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS approval_tokens (
    grant_id TEXT PRIMARY KEY,
    digest TEXT NOT NULL,
    issuer TEXT NOT NULL,
    origin TEXT NOT NULL,
    revoked INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS inbox_commands (
    idempotency_key TEXT PRIMARY KEY,
    command_kind TEXT NOT NULL,
    proposal_id TEXT NOT NULL,
    created_at INTEGER NOT NULL
);
```

`proposal_decide_store(root, proposal_id, decision, now_sec)` runs one
`BEGIN IMMEDIATE` transaction.

1. Validate `proposal_id` via `wb.proposal_id_valid` and verify private root
   and database permissions.
2. Read `digest`, `status`, `created_at`, `decided_at`, `origin` from
   `proposals` where `proposal_id = ?1`.
3. Call `wb.proposal_decide(found, record, decision, now_sec)`.
4. If `outcome.err` is `.Not_Found` or `.Already_Decided`, roll back and return
   the error without writing any row.
5. If `outcome.err == .Expired`, update `proposals` setting `status = 'Expired'`
   and `decided_at = ?2` where `proposal_id = ?1 AND status = 'Pending'`,
   commit, and return `.Expired`.
6. If `outcome.err == .None`, update `proposals` setting `status` to
   `'Approved'` or `'Rejected'` and `decided_at = ?3` where
   `proposal_id = ?1 AND status = 'Pending'`. Verify `sqlite3_changes == 1`,
   rolling back with `.Already_Decided` otherwise.
7. Only when `outcome.issue_token` is true, generate a 16-byte random hex
   `grant_id` with `core:crypto` and insert into `approval_tokens` with
   `issuer = 'Human'` and `revoked = 0`.
8. Only when `outcome.enqueue_continuation` is true, insert into
   `inbox_commands` with `idempotency_key = "continue-approved:" + proposal_id`
   and `command_kind = "ContinueApproved"`.
9. Commit the transaction. Any SQLite error mid-transaction rolls back and maps
   to `.Busy`, `.Corrupt`, `.Out_Of_Memory`, or `.IO`.

Provide `proposal_seed_store` for unit and integration fixtures under private
roots. Rejections never touch `approval_tokens` or `inbox_commands`. Duplicate
approve or reject attempts on an already-resolved proposal fail with exit 1 and
leave all tables unchanged.

## Operation 2 `Cli.mesh.serve` and `odin/meshserve`

### CLI contract

`noko mesh serve` keeps its exact zero-argument, zero-option CLI grammar in
`odin/meshcli/parse.odin`.

* `odin/meshcli/run_darwin.odin` removes the `.Serve` exemption from the
  `NOKO_MESH_ROOT` check so an empty or relative `NOKO_MESH_ROOT` exits 1 with
  `ROOT_ERROR`.
* On `Action.Serve`, `odin/meshcli/run_darwin.odin` calls `meshserve.serve_cli`
  passing `root`, output streams, and optional environment configuration.
* `NOKO_MESH_LOCAL_BIND` is an optional environment variable for owned local
  loopback serving in tests and local sub-node operation. When present, it must
  parse as a literal IPv4 or IPv6 loopback socket address (`127.0.0.1:PORT` or
  `[::1]:PORT`). Any non-loopback address is refused with exit 1.
* `NOKO_MESH_SERVE_MAX_REQUESTS` is an optional positive integer bound so
  foreground tests can exercise bounded request counts and deterministic clean
  exit without leaving orphan processes.

### Pure admission decision in `odin/meshserve`

`admit_serve` is a pure, side-effect-free decision shared by production serving,
unit tests, Lean proofs, and Quint replay.

```odin
Serve_Refusal :: enum u8 {
    None,
    Not_Configured,
    Role_Not_Sub,
    Missing_Listen,
    Invalid_Listen,
    Invalid_Socket,
    Invalid_Local_Bind,
    Tailscale_Unavailable,
}

Serve_Facts :: struct {
    configured:           bool,
    role:                 rules.Role,
    has_listen:           bool,
    listen_valid_tailnet: bool,
    socket_valid:         bool,
    has_local_bind:       bool,
    local_bind_loopback:  bool,
    tailscale_live:       bool,
}
```

Evaluation order in `admit_serve(f: Serve_Facts) -> Serve_Refusal` matches
historical `serve_sub` in `a5e62e1a:src/composition/mesh.rs`.

1. If `!f.configured`, return `.Not_Configured` with message
   `mesh is not configured`.
2. If `f.role != .Sub`, return `.Role_Not_Sub` with message
   `mesh serve requires the Sub role`.
3. If `!f.has_listen`, return `.Missing_Listen` with message
   `Sub requires a listen address`.
4. If `!f.listen_valid_tailnet`, return `.Invalid_Listen` with message
   `invalid mesh listen address`.
5. If `!f.socket_valid`, return `.Invalid_Socket` with message
   `tailscale socket path must be absolute`.
6. If `f.has_local_bind` and `!f.local_bind_loopback`, return
   `.Invalid_Local_Bind` with message `local bind address must be loopback`.
7. If `!f.has_local_bind` and `!f.tailscale_live`, return
   `.Tailscale_Unavailable` with message
   `live Tailscale peer federation is unavailable`.
8. Otherwise return `.None`.

### Updates to `tests/meshlocal/cli_check.py`

Update only the two stub refusal assertions for `mesh serve`.

* In `check_admission` on an uninitialized private root, assert refusal
  `mesh is not configured` and verify `list(root.iterdir()) == []`.
* In `check_lifecycle` on a `Main`-role store, assert refusal
  `mesh serve requires the Sub role` and verify `dump(root) == before`.

All other assertions, counts, witnesses, and mutants in `tests/meshlocal` stay
unchanged.

### Local loopback Sub-node transport and storage in `odin/meshserve`

When `admit_serve` returns `.None` with a valid loopback `NOKO_MESH_LOCAL_BIND`,
`odin/meshserve` serves a bounded local HTTP/1.1 JSON control endpoint over
`127.0.0.1` or `[::1]` using `core:net` inside `odin/meshserve`.

* Before accepting connections, `odin/meshserve` reads `mesh_config` via
  `meshstore.read_config` and verifies private store ownership and schema
  version (`APPLICATION_ID` and `SCHEMA_VERSION`).
* After `bind` and `listen`, it emits one readiness line on stdout
  `listening <host>:<port>\n` and flushes it. Using port `0` assigns an
  ephemeral loopback port with no collisions.
* Requests are bounded to 64 KiB with read timeouts and zero-progress / short
  IO guards. Signed indices are bounds-checked before unsigned conversion and
  lengths and offsets use matching types.
* `sub_tasks` is created with `CREATE TABLE IF NOT EXISTS sub_tasks` inside
  `<root>/mesh/mesh.sqlite` and paired with the existing `outbox` table inside
  one `BEGIN IMMEDIATE` transaction so task admission and outbox enqueue commit
  atomically.

```sql
CREATE TABLE IF NOT EXISTS sub_tasks (
    task_id TEXT PRIMARY KEY,
    topic TEXT NOT NULL,
    payload TEXT NOT NULL,
    status TEXT NOT NULL,
    created_at INTEGER NOT NULL
);
```

Supported local loopback routes are strictly bounded.

* `GET /health` returns `200 OK` JSON with `env_id`, `role` (`"sub"`),
  `listen`, and `tailscale_federation` (`"unavailable"`).
* `GET /status` returns `200 OK` JSON with `env_id`, `role`, `peer_count` from
  `meshstore.read_peers`, `sub_task_count`, and `outbox_count`.
* `POST /sub/task` validates JSON fields `task_id`, `topic`, and `payload`
  (non-empty bounded strings), inserts the task into `sub_tasks` and enqueues
  an outbox record with `message_key = "sub-task:" + task_id` in one immediate
  transaction, returning `201 Created` on first insert and `409 Conflict` on
  duplicate `task_id` without mutating rows.
* `POST /sub/launch` invokes the injected `Drone_Launcher` callback when one is
  supplied (keeping agent execution behind Miko). When `launcher == nil` in the
  offline CLI build, it returns `503 Service Unavailable` with
  `{"error":"local drone launcher unavailable"}` without fabricating execution.
* `POST /federation/dial` always returns `503 Service Unavailable` with
  `{"error":"live Tailscale peer federation is unavailable"}` without opening
  any outbound network connection.
* Unknown routes return `404 Not Found`, malformed requests return
  `400 Bad Request`, and oversized bodies return `413 Payload Too Large`.
* `SIGTERM` or `SIGINT`, or reaching `NOKO_MESH_SERVE_MAX_REQUESTS`, closes the
  listening socket and exits 0 cleanly.

## Formal verification

### Lean proof in `odin/meshserve/proofs/MeshServe.lean`

Use no `sorry`, `admit`, `axiom`, or `native_decide`. Model `ProposalStatus`,
`ProposalDecision`, `ProposalError`, `proposalDecide`, `NodeRole`,
`ServeRefusal`, `ServeFacts`, and `admitServe` directly matching production
Odin. Prove these named theorems.

* `proposal_unknown_refused` — missing proposal always returns `.NotFound` with
  no token and no continuation.
* `proposal_already_decided_refused` — any non-pending proposal (`Approved`,
  `Rejected`, `Expired`) returns `.AlreadyDecided` with no token and no
  continuation, covering double approval and approve-after-reject.
* `proposal_expired_refused` — pending proposal at or past 24 hours returns
  `.Expired` with no token and no continuation.
* `continuation_only_on_approval` — `enqueueContinuation = true` if and only if
  the proposal was found, pending, not expired, and decided with `.Approve`.
* `reject_never_enqueues` — deciding `.Reject` never sets
  `enqueueContinuation = true` or `issueToken = true`.
* `serve_uninitialized_refused` — `configured = false` always returns
  `.NotConfigured`.
* `serve_main_role_refused` — configured `Main` node always returns
  `.RoleNotSub`.
* `serve_admitted_implies_sub` — `admitServe f = .None` implies
  `f.configured = true`, `f.role = .Sub`, `f.hasListen = true`,
  `f.listenValidTailnet = true`, `f.socketValid = true`, and either a valid
  loopback local bind or live Tailscale availability.

### Quint model in `odin/meshserve/model.qnt`

Avoid `head`, `next`, and `item` as identifiers and avoid `val` bindings after
effects. Model both the proposal resolution state machine and Sub-role serve
admission in one clean module with safety invariants.

* `proposalFinalityInv` — once a proposal leaves `Pending`, its status never
  changes again and at most one continuation entry exists per proposal.
* `continuationSoundnessInv` — a continuation exists for a proposal only if its
  status is `Approved`.
* `serveAdmissionInv` — `serveAdmitted` is true only when `configured`,
  `role == "sub"`, `hasListen`, `listenValidTailnet`, `socketValid`, and
  `(localBindLoopback or tailscaleLive)` hold.

Provide deterministic named witnesses replayed through the production Odin
functions `workboard.proposal_decide` and `meshserve.admit_serve`.

* `approveOnceTest` — pending proposal approves once, issues token, enqueues
  continuation.
* `doubleApproveFailTest` — second approval on an approved proposal is refused
  with `Already_Decided` and leaves continuation count at 1.
* `rejectNoContinuationTest` — pending proposal rejects cleanly with zero
  continuation, and a subsequent approve is refused.
* `unknownAndExpiredTest` — unknown proposal returns `Not_Found` and expired
  proposal transitions to `Expired` with zero continuation.
* `serveUninitializedAndMainFailTest` — uninitialized root returns
  `Not_Configured` and `Main` role returns `Role_Not_Sub`.
* `serveSubLoopbackAndTailscaleTest` — valid `Sub` with loopback bind admits,
  valid `Sub` without local bind and without live Tailscale refuses with
  `Tailscale_Unavailable`.

Include real failure-control mutants replayed in an isolated staging copy.

* `double-approval` — bypasses the `record.status != .Pending` guard in
  `proposal_decide`, caught by `doubleApproveFailTest`.
* `reject-continuation` — sets `enqueue_continuation = true` on `.Reject`,
  caught by `rejectNoContinuationTest`.
* `main-role-serve` — removes the `f.role != .Sub` guard in `admit_serve`,
  caught by `serveUninitializedAndMainFailTest`.

## Verification gate `verify:mesh-drone-ops`

Add `tests/mesh_drone_ops/check.py` and register `verify:mesh-drone-ops` in
`mise.toml` (depending on `noko:raven`, `verify:packages`, `build:hako-sqlite`)
and in `tasks.test.depends`. All scratch runs use isolated temporary
directories under `RAVEN_RUN_DIR` with `.raven` for evidence logs.

`tests/mesh_drone_ops/check.py` checks these layers in order.

1. Package boundaries via `.agents/skills/odin-package-design/scripts/deps.py`
   confirming `odin/workboard` purity, `odin/workboard/store` and `odin/workcli`
   isolation, `odin/meshcli` isolation (no `core:net`, `core:os`, or
   `vendor/miko`), and `odin/meshserve` isolation (no `odin/cmd`, `odin/adapter`,
   or `vendor/miko`).
2. Lean proof check of `odin/meshserve/proofs/MeshServe.lean` via
   `.raven/raven lean prove` with hole and axiom scan and required theorem
   checks.
3. Native unit tests in both checked (`-o:none`) and optimized (`-o:speed`)
   modes with `-vet`, `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, and
   `-define:ODIN_TEST_THREADS=1` for `odin/workboard`, `odin/workboard/store`,
   `odin/workcli`, `odin/meshcli`, and `odin/meshserve`.
4. Quint check, deterministic named witnesses, seeded invariant traces,
   production replay in debug and speed modes, and the three failure-control
   mutants in an isolated copy.
5. Real debug and speed `noko` CLI checks over private synthetic directories.
   * `noko drone approve <id>` approves once, persists `Approved`, writes one
     human `approval_tokens` row and one `ContinueApproved` `inbox_commands`
     row, and refuses a second `approve` or `approve --reject` without mutating
     rows.
   * `noko drone approve <id> --reject` persists `Rejected` with zero
     `approval_tokens` and zero `inbox_commands`, and refuses subsequent
     attempts.
   * Unknown proposal ID, expired proposal, malformed ID (exit 2), missing
     store root, and unsafe directory mode refuse cleanly without creating or
     corrupting files.
   * `noko mesh serve` refuses uninitialized root (`mesh is not configured`),
     `Main` role (`mesh serve requires the Sub role`), non-loopback
     `NOKO_MESH_LOCAL_BIND`, and missing live Tailscale daemon
     (`live Tailscale peer federation is unavailable`).
   * `noko mesh serve` on a `Sub`-role store with `NOKO_MESH_LOCAL_BIND=127.0.0.1:0`
     binds a real loopback socket, serves `GET /health`, `GET /status`,
     `POST /sub/task` (including duplicate `409 Conflict` and persistence
     across server restart), `POST /sub/launch` (`503` when no Miko launcher is
     wired), and `POST /federation/dial` (`503` honest Tailscale refusal), then
     shuts down cleanly.
   * A direct consumer test in `odin/meshserve` exercises `POST /sub/launch`
     with a synthetic injected `Drone_Launcher` callback to verify the Miko
     adapter boundary without invoking any external agent or network.

## Honest gaps and non-goals

This migration delivers full local CLI and Hako SQLite parity for
`Cli.drone.approve` and Sub-role admission plus owned loopback serving for
`Cli.mesh.serve`. It does not claim parity for capabilities whose external
dependencies do not exist in this offline build.

* Live Tailscale `tailscaled` Unix socket peer identity resolution and live
  Tailnet peer dialing are unavailable and are explicitly refused.
* Live remote Main-to-Sub federation and live external AI agent execution
  through `noko mesh serve` are not started in the offline CLI build. Agent
  execution remains gated behind the `Drone_Launcher` Miko callback interface.
  Later: [noko-research-mesh](noko-research-mesh.md) replaces that callback with
  an agent host, written but not yet built or run.
* No Turso client, external endpoints, credentials, host configuration, or GUI
  controls are added.
