# `noko gc`: deletion of expired results, messages and logs (N12)

Status: implemented on base `a7b0d28b`, **not built, not run and not proved**. The code passes
`odin check -vet` and the structure rules only. All unit and native tests, the Quint model, the
Lean proof, the mutants, the CLI acceptance and `verify:gc-delete` are open. The text below is
the design as approved; section 16 lists where the code differs.
Rust reference: `git show 3c7ee38:<path>`. This design continues
[noko-gc-sweep.md](noko-gc-sweep.md), which delivered the report without deletion.

Owner decision: **the report stays the default; deletion requires `--yes`.**

## 1. Verified current gap

| Fact | Evidence |
| --- | --- |
| The command deletes nothing in any mode | `odin/cmd/noko/gc_darwin.odin:5-6` |
| There is no `--yes`. No flag means mode `Apply`, `--dry-run` means `Preview`. The zero value of `Mode` is `Apply` | `gc_darwin.odin:60`, `odin/gcsweep/decide.odin:229-232` |
| Selected and removed counters are literal zeros | `gc_darwin.odin:259` and the lines around it, `:278`, `:359` |
| A present database is never opened. It gives `sessionStoreUnsupported` and exit 1 | `gc_darwin.odin:466,540`, `odin/gcsweep/report.odin:129-141` |
| A present `config.toml` gives `configurationUnsupported` | `gc_darwin.odin:465`, `report.odin:134` |
| Every expired log is reported as `ownershipUnverified` and never selected | `report.odin:153` passes `verified = false` |
| `keepWorkflowIds` is validated, but only a flag is kept. The ids are lost | `odin/gcsweep/policy.odin:35,144` |
| The family planner is not used by the command. It has no stored root id, no workflow id, and scans all members for each member | `decide.odin:342-460` |
| A gate forbids writes and SQLite in the reader package | `odin/gcsweep/check.py:71-75` |

The old design gave two reasons for not deleting: no runtime configuration reader and no store
exclusion. Both exist now: `odin/configtoml` (`resolve_config_path`, `admit_config`),
`runstore.acquire` / `owner_bound`, and the session lock files of
`odin/runhost/session_recovery_darwin.odin:162-182`. The reader of session history already
understands the retirement tables (`odin/runhost/session_history_store_darwin.odin:203-210`),
but nothing in Odin writes them.

## 2. User journey

```
$ noko gc                         # report. Changes nothing
$ noko gc --output text
gc (dry run)
  ...
  nothing was deleted; add --yes to delete
$ noko gc --yes                   # deletes what a fresh check still allows
$ noko gc --yes --logs-max-age-days 7 --scope project
$ noko gc --dry-run               # as before. Also wins over --yes
```

1. The user runs `noko gc` and reads what would be selected, with byte counts and the reason
   for every protected family.
2. The user runs the same command with `--yes`. The report has the same fields, `dryRun` is
   false, and `removedCount` / `removedBytes` say what was deleted.
3. `noko session resume ID` of a deleted session is refused as retired by the existing reader.
4. A run that was interrupted is finished by the next `--yes` run.

Flags, bounds, scopes, policy sources, field names and field order stay as they are. Exit codes
stay: 0 complete, 1 failed target or runtime, 2 usage or policy.

## 3. What is never deleted

This list is the contract of the slice. Each item names the check that holds it.

| Id | Never deleted | Held by | Test |
| --- | --- | --- | --- |
| N1 | Anything without `--yes`, and anything when `--dry-run` is given | no writer is opened in `Preview`; `admit_family` and `commit` return `Preview` | C1, P5 |
| N2 | A session that is created, running or suspended, or whose status is unknown, **and its whole family** | `family_plan` | P1, S2 |
| N3 | A family with an unreleased claim | hazard `Concurrency_Lease` | P1, S2 |
| N4 | A family with an unfinished attempt, **or an attempt of a task that is not finished** | hazard `Active_Task` | S2 |
| N5 | A family with a pending handover, a definition pin or a loop baseline | hazards | S2 |
| N6 | A family joined by a nested invocation to a session outside the family | `links` | P2, S2 |
| N7 | A family of a workflow in any `keepWorkflowIds` that was read | `kept` | P1, C5 |
| N8 | A family with a missing parent or root, a cycle, two roots, an unsafe id, or a header that disagrees with its columns | `Unresolved_Lineage` | P1, S2 |
| N9 | A family with a missing, unreadable or future time | `Unknown_Or_Future_Timestamp` | P1 |
| N10 | A family whose session lock another process holds | non-blocking `flock` of every member | S4 |
| N11 | A family that changed in any fact after planning | re-read inside the transaction | S3 |
| N12 | Tasks, intents, decisions, evidence, findings, handovers, definitions, workflows, baselines, pins, inbound receipts | no statement names them; the statement list of section 6.4 is closed. The schema only clears `session_id` in rows that pointed to a deleted attempt | S1 |
| N13 | Memory databases, `runs/<N>` of the Odin runner, `profiles`, `containers`, `events`, `workflow-history` | no path to them exists in the new package | C2 |
| N14 | An artifact directory whose marker names another store, is unreadable, or is missing outside the default layout | `artifact_owner` | A1 |
| N15 | The target of a symbolic link, and anything on another device or of another user | descriptor-relative calls, `NOFOLLOW`, checks per entry | A2, L2 |
| N16 | A log that is a link, a directory, a special file, hidden, hard linked, not owned, younger than one day, locked with `flock`, or changed since it was listed | `select_logs`, `commit` | L1, L2 |
| N17 | Anything of a store with an unknown schema | `admit_schema` | S5 |
| N18 | Anything at all when the runtime configuration or any retention policy is invalid | checked before the first deletion | C4 |
| N19 | Lock files | gc never unlinks one, see D5 | S1 |

Remaining limit, stated openly: POSIX has no "unlink this inode". Between the last check of a
log or artifact entry and `unlinkat`, a process of the same user can replace the name. The
directory is owned and private (0700), so no other user can.

## 4. Differences from Rust

| Id | Difference | Reason |
| --- | --- | --- |
| D1 | Report by default, `--yes` deletes | owner decision |
| D2 | `--dry-run` wins over `--yes` | a script that adds `--dry-run` must stay safe |
| D3 | An attempt of an unfinished task protects its family | Rust deletes the attempt row, after which `task decide` has no attempt to decide on |
| D4 | Generated entries (`events/receipts`, `workflow-history/**/snapshots`) are still only listed in `skipped` | not part of this slice; a snapshot can be referenced by a kept definition |
| D5 | Orphan lock files are not swept; `orphanLocks` stays zero | `lock_session` in `runhost` does not compare the file with the name after `flock`. Removing the file would allow two owners. `runhost` belongs to another slice |
| D6 | Kept workflow ids are the union of the home, project and environment settings | the store is shared; Rust ignores a project setting when the user target owns the store |
| D7 | An unmarked artifact directory is removed only when the database and the artifact root are both the default paths | Rust trusts any configured root, which two stores may share |
| D8 | One unreadable session header protects its family | Rust fails the whole run |
| D9 | A nested invocation out of the family is shown as `pinned` in the report | Rust shows it as selected and then refuses it |
| D10 | Header bytes are counted as bytes | Rust counts characters |
| D11 | When neither results nor messages is active, the database is not opened and `skippedArtifacts` is absent | no work is requested |
| D12 | The owner marker is removed last in a directory | an interrupted removal keeps its proof of ownership |
| D13 | Text output has one more line in report mode | the user must learn about `--yes` |

## 5. Packages

```
odin/gcsweep            pure decisions, policy, report          (changed)
odin/gcsweep/local      read-only observation                   (changed, stays read-only)
odin/gcsweep/remove     NEW. The only package that deletes
odin/cmd/noko           arguments, configuration, rendering     (changed)
```

`remove` imports `gcsweep`, `gcsweep/local`, `runstore`, `taskreconcile` (time only),
`sessioncli` (`session_id_ok` only) and core packages. It must not import `cmd`, `runhost`,
`memory`, `adapter` or a provider. `local` and the pure package must not import `remove`.
Files stay below 1,000 lines.

### 5.1 `odin/gcsweep`, changed

`decide.odin`:

```odin
Mode :: enum u8 { Preview, Apply }   // order changed: the zero value must be harmless

Candidate :: struct { ...existing fields..., index: int }        // last field
Log_Entry :: struct { ...existing fields...,                     // last fields
	dev, ino: u64, ctime_ns: i128, owner, permissions: u32, links: u64 }

// The selected positions in `entries`, oldest first. The caller owns `selected`.
select_logs :: proc(entries: []Log_Entry, limits: Limits, now_ns: i128, work_limit: int,
	allocator := context.allocator) -> (selected: []int, result: Plan, ok: bool)
```

`plan_logs` keeps its signature and results. Both use one private helper that builds the
candidates, so the rules exist once. A regular entry with `links > 1` is excluded as
`Not_Regular_File`. Zero means "not observed" and is admitted by the planner only, because the
replay and older tests do not set it. `commit` always compares real values.

Remove `Member`, `Byte_Kind`, `index_of`, `root_of`, `member_bytes`, `member_reason` and
`family_candidates` from `decide.odin`. New file `family.odin` replaces them:

```odin
Byte_Kind :: enum u8 { Results, Messages }

Session :: struct {               // every string is borrowed
	id, root, parent, workflow:  string, // an empty parent means a root session
	status:                      Status,
	consistent:                  bool,   // header and columns agree and the id is safe
	has_time:                    bool,
	updated_s:                   i64,
	result_bytes, message_bytes: u64,
	hazards:                     bit_set[Hazard],
	orphan:                      bool,   // only messages are left of a retired session
}
Link :: struct { parent, child: string }        // one nested invocation

Family :: struct {
	root:                 string, // borrowed
	first, count:         int,    // range in Family_Plan.order
	updated_s:            i64,
	bytes, message_bytes: u64,
	protection:           Reason,
	selected:             bool,
}
Family_Plan :: struct {
	order:      []int,        // positions of sessions, grouped by family, id order inside
	families:   []Family,     // eligible oldest first, then protected by root id
	totals:     Plan,
	allocator:  mem.Allocator,
}
Family_Rules :: struct {
	limits: Limits, kind: Byte_Kind,
	kept:   []string,         // ignored for Messages, as in Rust
	now_s:  i64,
}

family_plan :: proc(sessions: []Session, links: []Link, rules: Family_Rules, work_limit: int,
	allocator := context.allocator) -> (plan: Family_Plan, ok: bool)
family_plan_destroy :: proc(plan: ^Family_Plan)

Family_Request :: struct {
	mode:           Mode,
	locked:         bool,      // every member lock and the store owner are held
	planned, fresh: []Session, // both in id order
	links:          []Link,    // read together with `fresh`
	rules:          Family_Rules,
	remaining:      u64,       // bytes of the category that are still stored
}
admit_family :: proc(r: Family_Request, allocator := context.allocator) -> Verdict
```

Rules of `family_plan`, taken from `noko-retention/src/family.rs`:

1. Sort positions by id. Two equal ids fail the call. Look up ids by binary search. No map and
   no nested scan: the cost is `O((n + links) log n)`.
2. Join sessions through `root` and `parent` with union-find (path halving). `links` do
   **not** join families.
3. A family is resolved only when exactly one member has `root == id` and an empty parent,
   every member names that root, every parent is a member, every member reaches the root
   without a cycle, and every member is `consistent`. Walk each parent chain with a
   `verified` mark per member, so a long chain is walked once.
4. A link whose two ends are not in the same family adds `Live_Reference` to the family of
   each end that exists.
5. One bad member protects the family. Precedence: `Kept_Workflow`, `Unresolved_Lineage`,
   `Nonterminal_Or_Conflicting_Status`, `Unknown_Or_Future_Timestamp`, `Concurrency_Lease`,
   `External_Runtime_Ownership`, `Pending_Handover`, `Pinned`, `Execution_Locked`. Keep the
   existing `REASON_RANK` table; move it to `family.odin`.
6. Family bytes and the category total must fit `MAX_FAMILY_BYTES`. Otherwise the call fails.
7. Protected families count in `before`. An eligible family with zero message bytes is left out
   of a `Messages` plan completely.
8. Selection reuses `plan` with `name = root`, `order_ns = updated_s` in nanoseconds,
   `age_ns = (now_s - updated_s)` in nanoseconds and `index` = family position. Compute with
   `i128`. Only eligible and protected families are passed, so no second selection rule exists.

`admit_family`, in this order:

1. `mode != .Apply` gives `Preview`.
2. `!locked` gives `Execution_Locked`.
3. Different lengths, or any pair that differs in any field of `Session`, gives
   `Changed_During_Admission`. Write `same_session` field by field.
4. `family_plan(fresh, links, rules, 1)` must succeed with exactly one family and protection
   `None`. Otherwise `Changed_During_Admission`.
5. The state must be `Active` and `age_reached` or `cap_exceeded(limits, remaining)` must hold.
   Otherwise `Changed_During_Admission`. A message family of zero bytes is refused here too.
6. `Committed`.

Mutants, both false by default, only for section 9:

```odin
RECHECK_MUTANT :: #config(GCSWEEP_MUTANT_RECHECK, false) // step 3 to 5 return Committed
MEMBER_MUTANT  :: #config(GCSWEEP_MUTANT_MEMBER, false)  // only the root member protects
```

`policy.odin`: add one procedure. `Config` and its tests stay as they are.

```odin
// Every results.keepWorkflowIds entry of one source, cloned into `into`. The document must
// already have been admitted by decode_file or decode_env.
collect_kept :: proc(data: []u8, file: bool, into: ^[dynamic]string,
	allocator := context.allocator) -> bool
```

`report.odin`:

```odin
Protected_Family :: struct { root: string, reason: Reason }
Skipped_Artifact :: struct { session, path, reason: string }

Category_Run :: struct {
	examined:                       bool,
	totals:                         Plan,         // the plan before any deletion
	removed_count, removed_bytes:   u64,
	remaining, pending, orphans:    u64,
	work_limit_reached:             bool,
	families:                       []Protected_Family, // sorted by root, at most 50
	protected_families:             u64,          // planned protections only, as in Rust
	locked, changed:                u64,          // refused at admission
}
Reclamation :: struct {
	present: bool, action, auto_vacuum: string,
	before, after, reclaimed, reusable: u64,
}
Store_State :: enum u8 { Not_Run, Absent, Done, Unsupported, Busy, Failed }
Store_Run :: struct {
	state:             Store_State,
	results, messages: Category_Run,
	followed_bytes:    u64,           // message bytes removed with results
	reclamation:       Reclamation,
	skipped:           []Skipped_Artifact,
}
Log_Removal :: struct { count, bytes, changed, locked: u64 }
```

- `Store` loses `database` and gets `run: Store_Run`. `Database` is removed.
- `Target_Input` gets `removal: Log_Removal`.
- `Category_Report` gets `selected_count, removed_count, selected_bytes, removed_bytes,
  pending, orphans: u64` and `families: []Protected_Family`.
- `Target_Report` gets `reclamation: Reclamation` and `skipped: []Skipped_Artifact`.
- `Summary` gets the counters of the Rust `legacy` object and `examined: bool`.
- `Warning` gets, after `Session_Store_Unsupported`: `Session_Store_Busy` (`sessionStoreBusy`)
  and `Session_Store_Failed` (`sessionStoreFailed`).
- `evaluate_logs` calls `plan_logs` with `verified = true`. In `Preview` `remaining` is the
  planned value. In `Apply` it is `before - removal.bytes`; refuse `removal.bytes > before` as
  `Logs_Unavailable`. Add `changed` and `locked` to `protected`.

`capAchieved` of results is `remaining <= cap && pending == 0`. The summary flag without a cap
is `pending == 0`. A failed store keeps `capAchieved: false` as today. When messages follow
results and the mode is `Apply`, `messages.removedCount` is the number of removed result
families and `messages.removedBytes` is `followed_bytes`; messages still has no `policy`.

### 5.2 `odin/gcsweep/local`, changed

- `Stat` gets `links`. `observe_logs` fills the new `Log_Entry` fields.
- Remove `@(private)` from `Stat`, `kind_of`, `stat_at`, `stat_fd`, `close_fd`, `open_checked`,
  `open_private`, `acl_free_of_grants`, `Cname`, `cname`, `list_names` and `free_names`.
- `config_entry_absent` has no caller left in production. Remove it, its test lines, and nothing
  else.
- No write enters this package. Its gate stays as strict as it is.

`list_names` returns a partly filled list on failure, so the caller frees it on every path, as
the existing callers do.

### 5.3 `odin/gcsweep/remove`, new (package `gcsweep_remove`)

| File | Content |
| --- | --- |
| `types.odin` | request types, limits, fault points |
| `sqlite_darwin.odin` | private bindings to `vendor/hako/.raven/libhako_sqlite.a`, `Db`, `prepare`, `run`, scalar reads |
| `facts_darwin.odin` | schema admission, sessions, links, orphans |
| `locks_darwin.odin` | session locks |
| `store_darwin.odin` | writer, tombstones, family and message deletion, resume, `run_store` |
| `artifacts_darwin.odin` | owner marker and bounded tree removal |
| `logs_darwin.odin` | `remove_logs` |

Exact public API:

```odin
Store_Request :: struct {
	database, artifact_root: string, // absolute, borrowed for the call
	default_layout:          bool,   // both paths are the built-in defaults
	mode:                    gs.Mode,
	results, messages:       gs.Limits,
	independent:             bool,
	kept:                    []string,
	now:                     tr.Instant,
}
// `out` strings belong to `allocator`, which must be an arena. Never returns early without a
// state. `Preview` opens the database read-only and creates no file.
run_store :: proc(r: Store_Request, allocator: mem.Allocator) -> gs.Store_Run

Logs_Request :: struct {
	base:     string,
	parts:    []string,
	kind:     gs.Kind,
	entries:  []gs.Log_Entry, // from observe_logs
	limits:   gs.Limits,
	now_ns:   i128,
	mode:     gs.Mode,
}
remove_logs :: proc(r: Logs_Request, allocator: mem.Allocator) -> (removal: gs.Log_Removal, ok: bool)
```

`FAULTS :: #config(GCDELETE_FAULTS, false)` adds `fault_hook: proc(point: Fault_Point,
name: string) -> bool` with the points `Before_Locks`, `Before_Begin`, `Before_Commit`,
`After_Commit`, `Before_Unlink`. `Before_Unlink` is called for a selected log before it is opened;
`Before_Begin` after the locks are held and before `BEGIN IMMEDIATE`. A hook that returns false stops `run_store` at that point as if
the process had died: no later cleanup statement runs, only handles are closed. Without the
define the call compiles to `true`.

## 6. Store algorithm

### 6.1 Admission of the database

1. Split the path at the last `/`. Open the directory with `DIRECTORY|NOFOLLOW|CLOEXEC`; it
   must be owned and have no group or other bits. A missing directory or file is `Absent`.
2. The file must be regular, owned, single link, without group or other write. Remember
   device and inode. Any other shape is `Unsupported`.
3. Open: `Preview` uses read-only, with `immutable=1` when neither `-wal` nor `-journal`
   exists. `Apply` uses `READWRITE|NOFOLLOW`. Never pass `CREATE`. Copy the pattern of
   `odin/taskreconcile/local/sqlite_darwin.odin:255-353`; do not export it.
4. Pragmas for the writer: `busy_timeout=5000`, `foreign_keys=ON`, `trusted_schema=OFF`,
   `synchronous=FULL`, `fullfsync=ON`, `secure_delete=ON`.
5. `admit_schema`: `user_version` 13 to 15; `workflow_runtime_snapshots` has `session_id`,
   `root_session_id`, `parent_session_id`, `header_json` and has no `workflow_execution_id`;
   `workflow_runtime_executions` and `workflow_runtime_payloads` have the columns used below.
   For each optional table that exists, the columns used by section 6.2 must exist. Otherwise
   `Unsupported`. An absent optional table has no rows; it is not an error.

Optional tables: `workflow_session_claims(session_id, phase)`,
`work_cancellations(session_id, pending_handover)`, `definition_pins(session_id)`,
`workflow_loop_baselines(session_id)`, `workflow_nested_invocations(invocation_key,
parent_session_id, child_session_id)`, `workflow_nested_invocation_refs(invocation_key,
root_session_id, payload_sha256)`, `workflow_runtime_payload_refs`,
`workflow_messages(workflow_execution_id, payload_json, artifact_refs_json, created_at)`,
`workflow_message_payload_index(workflow_execution_id)`, `work_attempts(session_id)`.

### 6.2 Facts

One statement reads all sessions, a second form reads one family. Both use the same column list,
so the planned and fresh values are built by one procedure `read_session`:

- `session_id`, `root_session_id`, `COALESCE(parent_session_id,'')`,
  `length(CAST(header_json AS BLOB))`;
- from the header, only when `typeof(header_json)='text' AND json_valid(header_json)`:
  `$.sessionId`, `$.rootSessionId`, `$.parentSessionId`, `$.workflowId`, `$.status`,
  `$.updatedAt`. Guard with `CASE WHEN`, because `json_extract` fails the statement on bad JSON.
- `consistent` is true when the header is valid, its three ids equal the columns (a null parent
  equals a null column) and `sc.session_id_ok(id)` holds.
- `status`: `completed`, `failed`, `cancelled` map to themselves; `created` and `running` to
  `Running`; `suspended` to `Paused`; anything else to `Conflicting`.
- `updatedAt` through `tr.parse_rfc3339`; `updated_s` is its `seconds`. A parse failure clears
  `has_time`.
- payload bytes: `SELECT COALESCE(sum(length(CAST(p.payload AS BLOB))),0) FROM
  workflow_runtime_executions e JOIN workflow_runtime_payloads p ON
  p.root_session_id=e.root_session_id AND p.sha256=e.payload_sha256 WHERE e.session_id=?1`.
  `result_bytes` is header plus payload bytes. A negative or overflowing value is `Unsupported`.
- message bytes: `sum(length(CAST(payload_json AS BLOB)) +
  length(CAST(artifact_refs_json AS BLOB)))`.
- `Concurrency_Lease`: a claim with `phase <> 'released'` or a null phase.
- `Pending_Handover`: `pending_handover <> 0`.
- `Pinned`: a row in `definition_pins` or `workflow_loop_baselines`.
- `Active_Task`: when `work_attempts` has `state` and `task_id` and `work_tasks` exists:

  ```sql
  SELECT count(*) FROM work_attempts a LEFT JOIN work_tasks t ON t.id=a.task_id
  WHERE a.session_id=?1 AND (a.state IS NULL OR a.state NOT IN ('terminal','reconciled')
    OR t.state IS NULL OR t.state NOT IN ('succeeded','failed','cancelled','superseded'))
  ```

  Otherwise any row for the session protects it.

Links: all rows of `workflow_nested_invocations` (whole store), or the rows naming a member.

Orphans, only for the independent messages plan: sessions in `session_retention_tombstones`
without a snapshot that still have messages. `root = id`, no parent, `Completed`, `consistent`,
`orphan`, `updated_s = max(CAST(strftime('%s', created_at) AS INTEGER))`, null meaning no time.

Prepare each statement once per pass, then reset and rebind it for each session. Preparing it
again for every session would dominate a large store. Limit: 1,000,000 sessions per store; more
is `Unsupported`.

### 6.3 Order of one `--yes` run

```
acquire owner.lock of the database directory (runstore)      busy -> Busy, stop
                                                             other refusal -> Unsupported, stop
open, admit schema, set pragmas
raise the soft descriptor limit to min(hard, 10240)          failure is ignored
A. resume: up to 500 tombstones with cleanup_pending=1
B. results, if active:  read facts, family_plan, delete each selected family
C. messages, if independent and active: read facts, family_plan, delete each selection
D. if B ran and auto_vacuum=2: PRAGMA incremental_vacuum(64)
   PRAGMA wal_checkpoint(PASSIVE)
E. count pending tombstones, measure the file, list kept artifact directories
close database, release owner.lock, close the directory
```

`Preview` does only the reads of B, C and E on one read transaction (`BEGIN`), takes no lock and
creates nothing. In C it sees the messages that B would leave.

The facts of B and C are read in one short read transaction each. It ends, with every statement
finalized, before the first family is locked.

The budget of B is 500 minus the number of cleanups attempted in A, as in Rust. Cleanups that
are kept on purpose do not count. Families beyond it set `work_limit_reached`.

### 6.4 Deletion of one family

1. Lock every member in id order: `<database dir>/.noko/session-locks/<id>.lock`, same modes and
   `flock(LOCK_EX|LOCK_NB)` as `lock_session`. After `flock`, compare `fstat` with `fstatat` of
   the name. Contention, too many descriptors or a changed name: release what was taken, count
   `Execution_Locked`, go to the next family.
2. `BEGIN IMMEDIATE`. On the first family of the run also create the tombstone tables and write
   fences (6.5). A later rollback undoes them; remember them only after a commit.
3. Re-read the family: every session where `session_id`, `root_session_id` or
   `parent_session_id` equals a member id, without duplicates, sorted by id; and the links that
   name a member. Each table is read in one pass with the member ids as one bound set, so an
   invocation inside the family is one link against `MAX_LINKS`. An outsider that joined makes
   the set larger and is refused.
4. `gs.admit_family` with the bytes still stored. Anything but `Committed`: roll back, count
   `Changed_During_Admission` or `Execution_Locked`, continue.
5. Insert one row per member into `session_retention_tombstones` with
   `cleanup_pending=1`, `payload_bytes` = result bytes, `artifact_root`, `memory_root=''`,
   `pruned_at` in RFC 3339.
6. Delete per member, in this order. The statements are the closed list of N12. Skip absent
   tables.

   | Table | Condition |
   | --- | --- |
   | `workflow_nested_invocation_refs` | `invocation_key` of a nested invocation naming the member |
   | `workflow_nested_invocations` | parent or child is the member |
   | `workflow_runtime_executions` | `session_id` |
   | `work_cancellations`, `work_attempts` | `session_id` |
   | `workflow_runtime_snapshots` | `session_id`, exactly one row changed |
   | `workflow_session_claims`, `workflow_claim_protocol`, `workflow_attempt_proofs`, `workflow_execution_routes`, `workflow_execution_admissions`, `workflow_execution_owners`, `workflow_review_receipts`, `workflow_review_stages` | `session_id`; the schema triggers normally did this already |
   | `workflow_message_payload_index`, `workflow_messages` | `workflow_execution_id`, only when messages follow results |

7. When no snapshot names a member as root any more, release its payloads with the two
   statements of `noko-store-sqlite/src/payload.rs` (`release_scope`), repeated until no
   payload row is deleted.
8. Before `COMMIT`: `st.owner_bound` and the same-file check. Failure: roll back, state `Failed`,
   stop the store.
9. `COMMIT`. Only now add to `removed_count`, `removed_bytes`, `followed_bytes` and subtract from
   the stored bytes.
10. Remove the artifact directory of each member (6.6). On success set `cleanup_pending=0,
    payload_bytes=0` in one short transaction. On failure leave it pending.
11. Release the locks. The lock files stay.

A constraint error (primary code 19), for example `unsettled fenced apply` or a foreign key,
is a veto of the schema: roll back, count `Changed_During_Admission`, continue. Every other
SQLite error rolls back, sets `Failed` and stops the store. Families committed before stay
committed and are reported.

One transaction per family is deliberate: a veto or crash loses one family of work, and other
writers wait only for one family.

Messages alone: the same steps 1 to 4 with kind `Messages`, then for each member insert into
`session_message_retention_tombstones(session_id, workflow_id, pruned_at, message_bytes)` with
`ON CONFLICT(session_id) DO NOTHING` and delete the two message tables. An orphan needs no new
tombstone; in step 3 re-read it with the orphan query for that one id and require that the
session tombstone still exists and no snapshot does. Count it in `orphans`.

### 6.5 Tombstones and write fences

Create both tables and the triggers exactly as `noko-retention/src/triggers.rs` does: same table
columns, same trigger names `noko_retention_{session|message}_{table}_{insert|update}`, same
messages, `BEFORE INSERT` and `BEFORE UPDATE`. They stop a late writer from bringing a deleted
session back. Take the table and column list from that file. The `workflow_execution_id`,
`reservation_json` and `cli_workflow_sessions` branches are not needed, because 6.1 refuses the
old layout; keep `workflow_execution_id` for the two message tables. Table names come from a
constant list, never from the database.

### 6.6 Artifact directories

`<artifact root>/<session id>`, for ids that pass `session_id_ok`.

- The root must be an owned directory without group or other write. A missing root or entry
  means "already clean".
- An entry that is not a directory is kept with `artifactOwnerUnreadable`.
- Marker `.noko-artifact-owner.json`: regular, owned, at most 64 KiB, a JSON object with
  `version` 1, `sessionId` equal to the id and `sessionStore` equal to the canonical directory
  of the database. Another store: `artifactOwnedByAnotherStore`. Not readable or not valid:
  `artifactOwnerUnreadable`. No marker: removed only with `default_layout`, else
  `artifactRootNotBoundToStore`.
- Removal goes through descriptors: at most 100,000 entries and 128 levels, all on the device of
  the root and owned by the user. Open a child directory with `open_checked`, set mode 0700 with
  `fchmod` when it is sealed, remove its children, then `unlinkat(REMOVEDIR)`. Everything that
  is not a directory, links included, is unlinked by name and never opened. The marker is removed
  after all other entries. Free each name list when its level ends.
- Without `default_layout` the marker is the only proof inside the directory, and the record
  `<artifact root>/.noko-cleanup.<session id>` carries it past the marker. The default layout
  never reads, writes or removes that name.
  - Content, byte for byte: `noko-cleanup 2`, the device and inode of the held artifact root, the
    device and inode of the session directory, the session id and the canonical store, separated
    by newlines, the store last. A record is valid only when it is a regular file of the user with
    one link and no group or other access, the file that was stat'ed is the one that was opened
    and still has the name, and the whole content matches.
  - Preview, work accounting, removal and resume classify alike. An occupant of the name that is
    not this store's valid record of this directory is never replaced or removed: the directory is
    kept with `artifactOwnerUnreadable` before anything in it goes, also when the directory is
    absent. A record never overrides a foreign or unreadable marker.
  - Publication: after the tree is emptied, write, check and sync `.noko-cleanup.stage` (0600)
    inside the still marked directory. Just before the exclusive rename to the record name the stage
    name must still be the written file (same device and inode, owner, one link, 0600, exact
    length); anything else stays where it is. A record installed now is read back as that very file,
    an existing valid record of the same directory is reused. The root is synced before the marker
    goes. A leftover stage goes with the next emptying. The family locks, not the check, keep other
    removals out between the check and the rename.
  - Before the marker is removed and again before `REMOVEDIR`, the name must still be the held
    directory; before the marker also its marker and the record must still match. An unmarked
    directory with a matching record is finished with `REMOVEDIR` alone, so nothing inside it can
    be lost. Any other unmarked directory is kept.
  - After the directory is gone the root is synced, the record is validated again and unlinked,
    and the root is synced again. A failure leaves the cleanup pending with its payload charge.
  - The one exception to "a missing entry is clean": a missing entry with a valid record drops the
    record first, and a missing entry with any other occupant of the name stays pending.
- The first refusal or error stops this directory: it stays pending with the reason
  `artifactRemovalIncomplete`.
- `skipped` lists kept directories of pending tombstones, sorted by path. In `Preview` it also
  lists those of the selected families. Resume uses only tombstones whose `artifact_root` equals
  the current root; the others stay pending.

## 7. Log algorithm

`remove_logs` with mode `Preview` returns zero. In `Apply`:

1. `open_private(base, parts)`; `Absent` or `Unsafe` returns `ok = false`.
2. `gs.select_logs(entries, limits, now_ns, LOG_WORK_LIMIT)`.
3. For each selected entry, oldest first: open it with `openat(RDONLY|NOFOLLOW|NONBLOCK|
   CLOEXEC)`, `flock(LOCK_EX|LOCK_NB)`. `EWOULDBLOCK` counts `locked`. A failed open counts
   `changed`.
4. Build `planned` evidence from the listed entry and `fresh` evidence from `fstat`, both with
   the same helper and the same directory identity. Require `links == 1` and the current user.
   Then `gs.commit` with `Verified{closed = true, exclusion_held = true}` for the fresh identity,
   `remaining` = bytes still stored, `min_age = LOG_GRACE_NANOS`. `closed` means here that the
   grace period has passed and no process holds a lock on the file.
5. `fstatat` of the name must still give the same device and inode. Then `unlinkat`. `ENOENT` or a
   difference counts `changed`. Another error returns `ok = false`, with the counts so far.
6. Close the descriptor on every path, before the next entry.

`committed` for `gs.commit` is nil: each selected index is visited once.

`ok = false` gives the target `logsUnavailable` and exit 1. The counts of files already removed
are still reported. Other targets continue.

## 8. Command

`gc_run`, new order. Steps 1 to 5 delete nothing.

1. Parse. `--yes` sets a flag, `--dry-run` sets another; `mode = .Apply` only for `yes && !dry`.
2. Read and decode all retention sources; collect kept ids from each admitted source.
3. Resolve the runtime configuration once: `ct.resolve_config_path(xdg, home)` and
   `ct.admit_config`. The state `Invalid` means `bound = false`, warning
   `configurationUnsupported`, and **mode is forced to `Preview` for every target**. The report
   then has `dryRun: true`. Never print the configuration text.
4. Choose targets, resolve every policy and override, as today. `database_present` becomes
   "the resolved database exists" (`lstat` is not `ENOENT`).
5. Observe logs and generated entries of all targets.
6. If a target exists, its first one has no unsafe root, the binding is good and
   `pruning_requested`: call `run_store` with the policy of the first target. Otherwise
   `Not_Run`.
7. In `Apply`, call `remove_logs` for each target whose logs were listed.
8. `gs.build`, render, write, warnings to standard error, exit code.

A write failure on standard output after a deletion exits 1; the deletion stays.

Rendering keeps bytewise key order. New or now real fields:

- category: `orphanSessionCount`, `pendingCleanupCount`, `protectedFamilies`
  (`{"reason":...,"rootId":...}`), `removedBytes`, `removedCount`, `selectedBytes`,
  `selectedCount`;
- target: `reclamation` from `Reclamation` (only in `Apply`), and `skippedArtifacts`
  (objects with `path`, `reason`, `sessionId`), after `root` and before `status`; absent when
  empty;
- `results` and `messages` at the top level, when a store was examined: `beforeBytes`,
  `capAchieved`, `changedDuringAdmission`, `deletedFamilies`, `executionLocked`,
  `pendingCleanup`, `protectedFamilies`, `remainingBytes`, `selectedFamilies`, `state`,
  `workLimitReached`. When none was examined: exactly today's fields;
- `logs`: `removed` and `selected`;
- `removed` and `would_delete` stay empty lists. In Rust they hold generated entries (D4).

Text: the counters above. After `capAchieved`, add ` pendingCleanup=N` and
` executionLocked=N` only when nonzero. In report mode end with
`  nothing was deleted; add --yes to delete`.

Usage line: `noko gc [--scope user|project|all] [--working-dir PATH] [--yes] [--dry-run] ...`.

## 9. Ownership and failure paths

- One arena per invocation, created by `gc_main`, owns every string and list of the report.
  `run_store` uses a second growing arena for the facts and plans of a pass and destroys it
  before it returns, so nothing in `Store_Run` may point into it: clone root ids, paths and
  session ids into the caller's allocator. Per family use a third arena that is reset with
  `virtual.arena_free_all` after each family.
- `Writer` holds the directory descriptor, `st.Owner`, token, database handle and flags. It
  stays at one address (`st.Owner` stores its own address), is never copied, and `writer_end`
  accepts every partly opened state. Register `defer writer_end(&w)` before the first acquire.
- No threads and no foreign callbacks are used.
- Finalize every statement before `COMMIT`, `ROLLBACK` and `close`. Take the result of
  `COMMIT` before returning; a `defer` must not report it. If `COMMIT` fails, roll back and
  report `Failed`.
- Check the error of every `append`, `clone`, `make` and `reserve`. In the facts pass a failed
  allocation is `Failed`, never a shorter list: a missing session could hide a live member.
- Transient binding (`SQLITE_TRANSIENT`) for every text argument.

| Failure | Result |
| --- | --- |
| Crash before `COMMIT` | nothing of this family is deleted; SQLite rolls back |
| Crash after `COMMIT`, before artifact removal | rows gone, tombstone pending, next `--yes` finishes |
| Crash inside artifact removal | the marker is still there; next run continues |
| Owner lock busy | `sessionStoreBusy`, exit 1, store untouched, logs still processed |
| Session lock busy | that family stays, exit 0, `executionLocked` counted |
| Database replaced during the run | roll back, `sessionStoreFailed`, exit 1 |
| Disk full in the transaction | roll back, `sessionStoreFailed`, exit 1 |

## 10. Quint and Lean

Quint, `odin/gcsweep/remove/model.qnt`. State per family: `stored`, `live`, `tombstone`,
`pending`, `artifact`, `resurrected`; run state `idle | planned | locked | inTx | committed`;
`mode`. Actions: plan, take or fail the lock, begin, competitor starts a session (only when it
gets the lock), competitor adds a claim before `begin`, competitor writes a retired id, recheck
and commit, abort, crash at every state, remove the artifact, finish, new run.

Invariants, joined in `safe`:

1. `mode == "preview"` implies that nothing changed since `init`.
2. A family that was live at commit time is never deleted.
3. Rows are absent exactly when a tombstone exists.
4. An artifact is absent only when a tombstone exists.
5. `pending == false` with a tombstone implies that the artifact is absent.
6. A retired family is never stored again.

Witnesses: `report_run`, `delete_run`, `late_claim_run`, `busy_run`, `crash_before_commit_run`,
`crash_after_commit_run`, `resume_run`, `resurrect_run`. Two negative controls are copies of
the commit action behind a `pure val`, changed by `check.py` through text replacement into the
run directory: `RECHECK = false` must violate invariant 2, `FENCE = false` invariant 6.

Lean, `odin/gcsweep/remove/proofs/GcDelete.lean`, core only, no `sorry`, `axiom` or `admit`:

- `family_protected`: if a member is protected, the family is not admitted.
- `member_deleted_sound`: every deleted member belongs to an admitted family, and all members of
  this family are unprotected.
- `preview_deletes_nothing`.
- `changed_refused`: planned and fresh lists that differ are not admitted.
- `whole_family`: for each family either all or none of its members are deleted.

The byte arithmetic is covered by `subtract_conserves` in the existing proof. Do not repeat it.
The two existing models and proofs stay unchanged.

The native tests S3, S4, S6 and S7 play the witnesses `late_claim_run`, `busy_run`,
`crash_before_commit_run`, `crash_after_commit_run` and `resume_run` against real SQLite. An ITF
replay driver is left open (section 13).

## 11. Acceptance tests

Expected values come from the table in the test, never from the code under test.

### Pure, `odin/gcsweep/family_test.odin` (5 tests) and the changed `gcsweep_test.odin`

`NOW_S = 1000 * 86400`, `old = NOW_S - 40 * 86400`, limits: age 30 days.

- **P1 `families_protect_as_a_whole`**. Rewrite the case table of the present
  `families_group_and_protect_as_a_whole` with `Session`, and delete the old test. Sessions
  `done` (5 bytes) with child `child` (2 bytes): one eligible family, 7 bytes. `run` completed
  with running child `live`: 2 bytes, `Nonterminal`. `orphan` with missing parent, a two-member
  cycle, a two-root family, an inconsistent header: `Unresolved_Lineage`. Kept workflow on a
  child only: `Kept_Workflow`. Time `NOW_S + 1`: future.
- **P2 `links_out_of_a_family_protect_both_sides`**. A link inside a family changes nothing. A
  link between two eligible families protects both as `Pinned`. A link to an unknown id protects
  the known side.
- **P3 `selection_is_oldest_first_and_bounded`**. Families of 10, 20 and 30 bytes with ages 9, 8
  and 7 days, cap 35: 60 > 35 removes 10, 50 > 35 removes 20, 30 fits. Selected 2, remaining
  30. With work limit 1: selected 1, remaining 50, limit reached. Equal ages: smaller root id
  first. Age exactly 30 days is selected; one second less is not.
- **P4 `bad_accounting_fails`**. Duplicate id, byte sum above `max(i64)`: `ok == false`. A
  message plan leaves out an eligible zero-byte family and keeps a protected one in the counts.
- **P5 `admission_refuses_every_difference`**. A baseline request is `Committed`. `Preview` and
  `locked = false` are refused. Then change each field of one fresh session in turn, drop a
  member, add a member, add an outside link: all refused.

`gcsweep_test.odin`: `report_maps_store_and_target_states` uses `Store_Run`. Add
`collect_kept` to the policy test: `{"results":{"keepWorkflowIds":["a","b"]}}` gives exactly
`a`, `b`. Extend the log test: `select_logs` on its first table returns only the position of
`edge` (0), and an entry with `links = 2` is `Not_Regular_File`. The number of pure tests
becomes 9 - 1 + 5 = **13**.

### Native, `odin/gcsweep/remove/*_darwin_test.odin` (12 tests)

Fixtures are private directories made with `mkdtemp` below `.raven`, as in
`local/observe_test.odin`. Rows are inserted with literal SQL. The schema is a text constant
taken from the Rust sources named in section 6, delete triggers included.

- **S1 `an_expired_family_is_deleted_and_nothing_else`**. Family `old` + child `old-c`, one
  fresh completed session `new`, one running `run`, a finished task with an attempt, evidence,
  a decision, a definition. After `Apply`: `old` and `old-c` have no row in any table of 6.4;
  two tombstones with `cleanup_pending = 0`; row counts of `work_tasks`, `work_evidence`,
  `work_decisions`, `definition_versions` and all rows of `new` and `run` are the same as before.
  `removed_bytes` equals the sum of the literal header and payload lengths. Lock files exist.
- **S2 `every_protection_keeps_all_rows`**. Table test: for each of N2 to N6 and N8, one expired
  family where only the **child** has the hazard. A full dump of all tables is equal before and
  after, and the reason code is the expected one.
- **S3 `a_change_after_planning_is_refused`**. The hook at `Before_Begin` uses a second
  connection to: insert a claim, set the child running, insert a new child session, change the
  header, add a pin. Each gives `changed == 1` and keeps the rows.
- **S4 `a_held_session_lock_keeps_the_family`**. Hold the lock of the child through a separate
  descriptor. `locked == 1`, rows kept. A second expired family in the same run is deleted.
- **S5 `unknown_stores_are_refused`**. `user_version` 12 and 16, a `workflow_execution_id`
  column, a claims table without `phase`, a file that is not a database, a linked database, a
  database with a second hard link: `Unsupported`, same bytes, same inode. A held owner lock:
  `Busy`.
- **S6 `a_crash_before_commit_deletes_nothing`**: stop at `Before_Commit`; the dump is equal, no
  tombstone; the next run deletes.
- **S7 `a_crash_after_commit_is_finished_by_the_next_run`**: stop at `After_Commit`; the
  artifact directory is there and `cleanup_pending = 1`; the next run removes it, clears the
  flag and reports `pending == 0`.
- **S8 `a_retired_session_cannot_be_written_again`**: after deletion an `INSERT` of the same id
  into snapshots fails with the Rust message.
- **S9 `independent_messages_are_retired_alone`**: results kept forever, messages 1 day. The
  session stays, its messages and index rows go, one message tombstone. Then results with
  independent messages: the messages stay and become an orphan, which the next message pass
  removes with `orphans == 1`.
- **A1 `artifact_ownership_decides`**: own marker removed; foreign, malformed and oversized
  markers kept; unmarked removed only with `default_layout`. Reasons and paths are exact.
- **A2 `artifact_removal_never_leaves_its_tree`**: a link to an outside file and to an outside
  directory, a sealed 0500 directory, nested levels. The directory is gone, the outside files
  have the same bytes and link count.
- **L1/L2 `logs_are_removed_only_when_unchanged`**: files of 7 (40 days), 11 (2 days) and 13
  bytes (now), limit 30 days: only the first goes, `bytes == 7`. With the hook at
  `Before_Unlink`: append a byte, replace the file, add a hard link, and in a further case hold
  `flock`: all kept, `changed` or `locked` is 1. A symbolic link and its target stay.

### Command, `tests/gcsweep/check.py`

- `both()` becomes `report()`: run without a flag and with `--dry-run`; both leave the tree
  unchanged and are equal, `dryRun` true. **C1** also runs `--yes --dry-run` with the same result.
- **C2 `check_delete`**: a real store made with Python `sqlite3`, `user_version` 15, plus user and
  project logs, a memory file, `nokoapp/runs/1/`, receipts and history. The report shows the
  selection. `--yes` then removes exactly the expected files and rows. The script computes the
  expected bytes from its own literals and compares a tree snapshot: every other path has the
  same inode, bytes and mode. Allowed new paths: `owner.lock`, `.noko/session-locks/*`, SQLite
  side files.
- **C3** a second `--yes` removes nothing and reports zero.
- **C4** an invalid `config.toml` with `--yes`: exit 1, `configurationUnsupported`, no log and no
  row removed. An invalid project policy with `--yes`: exit 2, nothing removed.
- **C5** a project `keepWorkflowIds` protects a session when the user target owns the store.
- **C6** `config.toml` with another database and artifact root is honoured; the default store
  is untouched.
- **C7** two processes with `--yes` at the same time: together they remove each family and log
  once; each exits 0, or 1 with
  only `sessionStoreBusy` or `logsUnavailable` (the directory changed while it was listed).
- Existing expectations change: `ownershipUnverified` counts become `selectedCount`;
  a valid configuration no longer fails; `not a database` still gives `sessionStoreUnsupported`.
- `usage_and_help`: add `--yes=1` to the refused forms.

### Mutation controls

`check.py` of the new package builds each mutant and requires that the named test fails, that the
exit status is not zero, and that the failure text names this test:

| Mutant | Must fail |
| --- | --- |
| `-define:GCSWEEP_MUTANT_RECHECK=true` | S3 |
| `-define:GCSWEEP_MUTANT_MEMBER=true` | P1 and S2 |
| `-define:GC_MUTANT_DEFAULT_APPLY=true` (command: `mode` starts as `Apply`) | C1 |

A mutant whose build fails is a failed control, not a success.

## 12. The task `verify:gc-delete`

Add to `mise.toml` directly after the block of `verify:gc-sweep`, and add
`"verify:gc-delete", ` directly after `"verify:gc-sweep", ` in the `depends` list of
`[tasks.test]`:

```toml
[tasks."verify:gc-delete"]
description = "Verify noko gc deletion: package boundaries, Lean, Quint with two negative controls, native store, artifact and log tests, three mutants, and the real CLI over synthetic stores"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:noko-check"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
python -B odin/gcsweep/remove/check.py
'''
```

`odin/gcsweep/remove/check.py` follows `odin/gcsweep/check.py`: same `run` helper with one log per
command, `check_modes` for every compile mode, private run directory. Stages in order:

1. `deps.py`: `remove` requires `odin/gcsweep` and `odin/gcsweep/local`, forbids `odin/cmd`,
   `odin/runhost`, `odin/memory`, `odin/adapter`, `vendor/miko`; `odin/gcsweep` and
   `odin/gcsweep/local` forbid `odin/gcsweep/remove`; `odin/cmd/noko` requires `remove`.
2. Statement rule: the SQL of every string literal in the production files of `remove` is read
   (Odin escapes decoded, unknown ones refused, SQL comments blank). The tables written must be
   exactly the closed set of the gate; any other write or schema change fails it (N12). The
   generated fences must stay as written. Controls in the gate use a synthetic inventory.
3. Lean proof, with the check for `sorry`, `axiom` and `admit`.
4. Quint check, exact witness set, invariant run, both negative controls.
5. Pure tests, exactly 13. Native tests with `GCDELETE_FAULTS=true`, exactly 12.
6. The mutants.
7. The CLI build and `tests/gcsweep/check.py`.

Both gc gates and the harness own their processes through `scripts/noko_children.py`: a harness
run has one budget, every real child is started only while its whole 1800 s allowance and a
cleanup margin are left, and a timeout stops the process group and is written to the log.
SIGTERM and SIGINT are only recorded while children are owned, and raised after cleanup. A group
is signalled at most once and only while its leader is known to be unreaped. A failed concurrent
run prints each child's status and streams, marked incomplete where they are.

A child started in its own session cannot be reached by stopping its parent's group, so only the
two gates, which nothing supervises, start one. Each gate runs the supervision controls once, as
its own statement ahead of the harness, and owns the real timeout fixture directly. The harness
runs none of them and every child it starts stays in its group. `require_gate_controls` reads both
gates and the harness and refuses a moved or missing control. A log that cannot be written is
reported on the error stream with its path and cause and marked incomplete. It does not replace a
failure or request that is already leaving; a run with no other failure fails with it.

## 13. Scope and open items

In this slice: sections 5 to 12. Left open on purpose:

- deletion of generated receipts and history snapshots (D4);
- sweep of orphan lock files (D5). It needs the identity check after `flock` in
  `runhost.lock_session` first;
- automatic runs (`retention.automatic`, `minIntervalMinutes`) and `definitions.keepVersions`:
  the values are still only validated;
- an ITF replay of the new model against Odin;
- the legacy layouts (generation 13 with `workflow_execution_id`, `cli_workflow_sessions`): these
  stores are refused.

## 14. Files

Add: `odin/gcsweep/family.odin`, `odin/gcsweep/family_test.odin`; in `odin/gcsweep/remove/`:
the seven files of 5.3, `store_darwin_test.odin`, `files_darwin_test.odin`, `model.qnt`,
`proofs/GcDelete.lean`, `check.py`.

Change: `odin/gcsweep/decide.odin`, `policy.odin`, `report.odin`, `gcsweep_test.odin`,
`check.py`; `odin/gcsweep/local/fs_darwin.odin`, `observe_test.odin`;
`odin/cmd/noko/gc_darwin.odin`; `tests/gcsweep/check.py`, `tests/gcsweep/consumer/main.odin`;
`docs/migration/noko-gc-sweep.md` (one line that points here); `mise.toml`.

Do not change: `odin/cmd/noko/main.odin` (the dispatch is right), `flowplan`, `flowrun`,
`runhost`, `runstore`, `planhost`, `vendor`. Delete no tracked file.

## 15. Implementation instructions

1. Read `odin-safety/SKILL.md`, then `GUIDE.md` sections 2, 3, 5 and 6. Read
   `odin/taskreconcile/local/sqlite_darwin.odin` and `tasks_darwin.odin` (the `Writer`).
2. `decide.odin`: reorder `Mode`; read every `Commit_Request` literal and every `gs.build` call
   and make sure each names its mode. Add the fields of 5.1. Move the candidate building of
   `plan_logs` to a private helper; add `select_logs`. Remove the old family code.
3. Write `family.odin` with the rules of 5.1, the rank table and the two mutants. Import only
   `core:slice` and `core:mem`. Update the rank comment and the `Hazard` comment.
4. `policy.odin`: add `collect_kept`. It parses again with the same token admission as `decode`,
   clones each id, and on a failed append frees the clone and returns false.
5. `report.odin`: apply 5.1. `evaluate_store` maps `Store_State`: `Unsupported`, `Busy` and
   `Failed` to their warnings, `Absent` to today's zero reclamation entry in `Apply` and to
   `has_orphans`, `Done` to the counters. Sum with overflow checks as `build` does now.
6. Rewrite the family test and adapt the report test. Add `family_test.odin`. Set
   `PURE_TESTS = 13` in `odin/gcsweep/check.py`.
7. `local/fs_darwin.odin`: apply 5.2. Add to `logs_are_listed_...` an expectation for `links`,
   `ino` and `owner`. The number of reader tests stays 4.
8. `remove/types.odin` and `remove/sqlite_darwin.odin`. Give every foreign declaration
   `@(private)`. Add `sqlite3_reset`, `sqlite3_extended_errcode` and `sqlite3_get_autocommit` to
   the bindings of the pattern; check in the vendored header that they exist. A helper
   `veto(db) -> bool` is true for primary code 19.
9. `facts_darwin.odin`: `admit_schema`, `read_session`, `read_all`, `read_family`, `read_links`,
   `read_orphans`. Every optional table is looked up once per connection and kept in a
   `bit_set`.
10. `locks_darwin.odin`: `lock_family(directory, ids) -> (Locks, Lock_State)` and
    `unlock_family`. On partial failure close what was opened. Do not unlink.
11. `artifacts_darwin.odin`: `artifact_owner`, `remove_artifact`. Parse the marker with
    `core:encoding/json`; refuse duplicate keys as `session_maintenance_darwin.odin:947` does.
12. `store_darwin.odin`: `writer_begin`, `writer_end`, `ensure_fences`, `delete_family`,
    `delete_messages`, `resume_pending`, `reclaim`, `run_store`, in the order of 6.3. Put the
    fault points where 5.3 says.
13. `logs_darwin.odin`: section 7. The `Verified` value and both `Evidence` values come from one
    helper; `generation` is 1 and `store` is the inode of the directory for all three.
14. `gc_darwin.odin`: section 8. Add `ct "../../configtoml"` and
    `gsr "../../gcsweep/remove"`. Replace the hardcoded zeros. Add
    `GC_DEFAULT_APPLY :: #config(GC_MUTANT_DEFAULT_APPLY, false)`. Change the header comment and
    `GC_USAGE`. If the file passes 700 lines, move rendering to `gc_render_darwin.odin`.
15. Native tests, then `tests/gcsweep/check.py`, then the consumer (`gs.Mode` and `Store`
    changed). `merged_admission_test.odin` compares with `GC_USAGE`, so it needs no change.
    `tests/memory_retention/cli_check.py` tests the unrelated `noko memory gc`; leave it.
16. Quint model, Lean proof, `remove/check.py`, the `mise.toml` task and the dependency entry.
17. In this phase run only: `odin check` with `-vet` for `odin/gcsweep`, `odin/gcsweep/local`,
    `odin/gcsweep/remove` (`-no-entry-point`), `odin/cmd/noko`, `tests/gcsweep/consumer` and
    `odin/gcsweep/replay`; the safety checker with `--base a7b0d28b`; and the whole
    `typecheck.py`. List every test, proof, model and mutant as NOT RUN in
    `notes/implementation.md`.

Look at these first in the build phase: the `#config` mutants against `-vet`, the SQLite
behaviour of `immutable=1` with a database that was left in WAL mode, foreign keys from
`work_decisions` and `work_evidence` to `work_attempts` in S1 (use the Rust schema with
`ON DELETE`, not `tests/task_command/schema.sql`), and `flock` on descriptors of the same
process in S4 (two separate `open` calls do conflict).

## 16. Where the implementation differs

- The tombstone tables and write fences have their own file, `remove/fences_darwin.odin`.
- The command's JSON and text output moved to `odin/cmd/noko/gc_render_darwin.odin`.
- `Family_Plan` has a field `storage`, the whole allocation behind `families`.
- `Target_Input` has `removal_failed`, so that a stopped log pass still reports what it removed.
- The store pass refuses a database whose directory path is not canonical before it takes the
  owner lock.
- The native tests and `check.py` run on one thread, because the fault hook is one global.
- The second negative control of the model checks `retiredStays`, the first `liveKept`.
