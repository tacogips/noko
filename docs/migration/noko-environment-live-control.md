# Live instance environment control

First design against integration head `25db1a45`. Design review approved
this contract. Both incoming drafts still await release verification. The
implementation has not been compiled or run by its author. See the
integration notes at the end.

## Observable contract

At Rust `a5e62e1`, the catalog and `tests/integration/cli_environment.rs`
cover two paths, help, a real ephemeral server, redaction, unsigned generation,
one increment, absent app and usage refusals. The instance control handler
looks up the definition before consulting its process cache. Its ordered map
supplies the keys. The client uses a private authenticated Unix socket.
The following checks strengthen that baseline.

* Keep the existing `environment` dispatch to `local_main`. Select live
  status and reload there before local locator resolution. Preserve the
  `--profile-dir` forms and session unchanged. Reject mixed authorities.
  Extend offline help for the group and both verbs. Keep every original
  main line in order. Apply both pending additions together, including the
  webcli import and exact `serve` after search and `instance` after work.
  Preserve workerhost, all workflow modes and the operator discovery table.
* Accept `noko environment status --instance alpha --output json` and
  the same form with `reload`. Require one instances.public_id identity.
  Accept `--profile` with the serving profile rules and default `default`.
  Validate store profiles with instances too. Accept separate or attached
  values. Support text by default and explicit text or json. Exit 0 with
  only `instance`, `names` and numeric u64 `generation`. Emit a single JSON
  object and newline in JSON mode. Names are unique in ascending byte
  order, case sensitive. Empty metadata yields an empty array.
* Exit 2 before I/O on bad names, duplicate, missing, unknown or extra
  arguments and invalid formats. Show all five historical options in help.
  Reject non-loopback `--server` with `invalid server URL` on stderr even
  without an identity. Explicitly reject remote mode including loopback
  URLs and `--auth-token-file` with usage exit 2. Never open a token file,
  resolve DNS, follow redirects or contact a provider.
* Missing host or dead endpoint gives `app_not_running` and exit 1 for
  either verb. Other operational refusals give distinct bounded fixed
  reasons and exit 1. No partial success, echoed input or raw peer errors.
  The client never starts serve, repairs discovery, creates directories,
  opens an instance store or retries a reload.

## Authority and ownership

Extend `odin/webcli` host mode with paired `--store ROOT --scope user|project`.
Pass one absolute private root, profile and scope to `odin/webhost` for
the lifetime of `serve --port 0`. Use the same target as instance authoring.
Reject partial selectors and probe overrides. Preserve plain serve and its
health behavior. Without a configured store refuse instance reads explicitly
as unconfigured. Never infer a database from HOME or cwd. HOME locates
private web state only. No request can select a root, scope or definition.

Keep the real HTTP owner, signals, publication and shutdown in webhost.
Add private Darwin control files there and a narrow typed client entry.
Use a separate 0700 directory under the existing private `$HOME/.noko`
state, partitioned by exact profile. Keep it outside the nokoapp inventory
scan so an empty overview stays empty. Bind `control.sock` before readiness.
Use checked directory handles, current uid, no links, restrictive socket
access and exclusive ownership. Check peer uid both ways and match the
serving peer PID to live web publication. Refuse stale or replaced
publication before dispatch. Never signal a published PID. Use a short
relative socket name from the verified directory on Darwin with isolated
thread-local directory selection and guaranteed restoration. Never change
process cwd, truncate paths or create alias roots. Fail closed if unsupported.

Serve one versioned, length-delimited request per connection. Admit only
verb, profile and identity. Require an exact frame and end of request.
Bound each direction to 4 KiB, use a five second absolute deadline and
bounded nonblocking slots alongside HTTP. Reject malformed, oversized,
trailing, partial and foreign frames. Validate reply shape, identity,
names and integer range before rendering. No request bytes go to logs.
Close on failure. On shutdown cancel pending work and release slots within
the existing drain bound. On every unwind unlink only the socket this
owner bound after checking directory and socket device and inode under
the owner lock. Preserve replacements. Refuse preexisting ambiguous entries.

Keep source access in `odin/instances`. Use the existing Hako SQLite
snapshot and Show validation. Return a bounded names-only projection with
key, immutable binding and row revision for internal checks. Iterate
validated env entries, copy keys only and release the owned result once.
No second store, SQL in webhost, Turso, process environment lookup,
file expansion, source command or workflow execution. Wipe sensitive
scratch before release. Borrow argv and frames through the call only.
Check allocations, lengths and narrowing. Subtract in int before size_t.
Free replaced snapshots and all host storage on exit.

## One transition

Put a pure bounded cache transition in `odin/envlive`. Webhost and an
independent replay consumer import it without sharing transport code.
It imports no host, CLI, database, platform adapter or provider. Keep
slots private. Key by fixed target and exact identity. Keep seen revision
separate from published names and generation. No eviction or global counter.

Serialize lookup through commit in the serving owner. Use the instance
writer exclusion for a consistent current read through the swap. Keep
the lock private to instances with a synchronous scoped projection callback.
Stage storage and reply capacity before mutation. Admit only a live,
validated row matching target, key and pinned binding, with positive
revision at least the highest observed for that key. Equal revision must
agree with previously observed metadata. Check authority and cancellation
again before commit. Refuse changed bindings. Bound slots by store capacity.

| Admitted request | Published names | Generation |
| --- | --- | --- |
| First status | Current sorted keys | 0 |
| Later status | Prior snapshot even after a valid edit | Unchanged |
| First reload | Current sorted keys | 1 |
| Later reload below u64 maximum | Current sorted keys even if identical | Prior plus one |
| Reload at maximum or any refusal | No publication | Unchanged |

Advance the internal observation watermark on valid reads only. Swap one
complete slot at a single commit point. All other slots stay identical.
Missing, tombstoned, stale, corrupt, unsafe, unsupported, busy, cancelled
or resource failures return no names and preserve state. Status still works
at maximum. A lost reply after commit has unknown delivery. Do not roll
back or replay it. Restart clears all slots. Store revision never supplies
generation. The current snapshot cannot prove an unseen delete and recreate
with identical binding or detect rollback before first observation. Treat
the same identity and binding as one process key. No durable incarnation,
cross-restart freshness or exactly-once delivery claim.

## Acceptance before release

1. Compile a warning-free Lean 4.36 theorem beside the decision with no
   holes or added axioms. Use the same key equality, binding, revision,
   equal-revision consistency, validity and strict u64 bound comparisons.
   Prove refusal preserves the map, status stability, exact checked reload
   and preservation at every other key. Run examples at zero, maximum
   minus one and maximum. This covers decisions only.
2. Model two keys, absent and live rows, edits, removal, restoration,
   authority loss, stale reads, status, reload, overflow and restart in
   Quint. Record operation and inputs from init onward. Parenthesize
   action predicates and avoid reserved identifiers. Require deterministic
   witnesses including refusal then recovery. Replay initial and every
   post-state through the public production transition using only inputs.
   Compare decisions, replies, both snapshots and watermarks. Kill mutants
   for refresh on status, missed or double increment, wrap, stale acceptance,
   mutation on denial and key aliasing. Fail on missing witnesses or a
   surviving mutant. Retain seed and minimize real failing ITF regressions.
3. Check compiler imports with the package dependency helper and independent
   positive consumers plus negative private access probes. Check production
   linkage and reject fixture-specific answers. Exercise allocation failure,
   release, cancellation, malformed data, capacity and numeric boundaries
   under checked memory ownership. Keep test drivers outside production.
4. Run the pinned real noko in debug and `-o:speed`. Seed synthetic workflows
   and alpha and beta through existing authoring. Use the real historical
   instance GraphQL input for environmentVariables patches. Start an owned
   serve child with the same target and port zero. Wait for readiness with
   a deadline. Use fresh CLI processes for every observation. Assert exact
   fields and sorted mixed-case keys from shuffled input. Observe zero twice,
   edit alpha, observe old names, reload to one, observe new names, reload
   unchanged to two and verify beta stays zero. Race two reloads and require
   consecutive results. Check reload first, empty names, named profile
   isolation, different identities and restart at zero.
5. Check both missing-host exits before and after shutdown, invalid profile
   including instance list, server refusal, offline help and mixed local
   flags. Probe removed rows, older fixture images, corruption, wrong scope,
   foreign profile and unsafe paths. Restore owned fixtures and check the
   next generation. Test long roots, partial frames, competing ownership,
   failed startup, replacement and cleanup. Check health during stalled
   control. Scan results, stderr, control replies and host logs for synthetic
   value canaries on success and failure. Never print canaries on failure.
   Socket fixtures can test refusal only. Require real serve for success.
6. Preserve both incoming task sets and all original dependencies in order.
   Add only `verify:environment-live` once to `test` in mise.toml. Use
   pinned Raven and existing ODIN flags. Keep Sonnet 5.6 and gitlinks intact.
   Verification owns diff, vet, combined input and proof checks and the
   serial scoped run with web-bootstrap, instance-console, console-observation,
   workflow-instances and service-generation. Preserve health, overview,
   bootstrap, local config, instance CRUD, console roots and `--console`.
   The coordinator owns integrated `mise run test`. Record exact final
   statuses and complete log paths. Missing prerequisites or incomplete
   evidence leave acceptance open.

Resolve the build root with `python3 -B scripts/odin_paths.py` before HOME
changes. Use a private run per repository rules for TMPDIR, TMP and TEMP.
Separate Raven build, trace and fixture directories. Keep synthetic HOME,
XDG, cwd, databases and socket paths inside the private Raven fixture run.
Use only owned children and local Unix or numeric loopback endpoints.
Bound waits, reap children and remove only fixture-created objects. No
real accounts, credentials, workspaces, UI or external services.

Residual differences from Rust include explicit store selection, no merged
scope or active-profile fallback, a private peer-checked socket layout
instead of operator token files, and no remote GraphQL control, dynamic
resolution, jsonl or table output. Reject unsupported requests explicitly.
This slice covers named CLI observations only.

## Integration notes

Code lives in `odin/envlive`, `odin/instances/project_darwin.odin`, the
`odin/webhost/control_*` files and
`odin/cmd/noko/environment_live_darwin.odin`. `odin/cmd/noko/main.odin` now
carries both pending routes, `serve` and `instance`. The gate is
`verify:environment-live`. The web and instance gates list the new test names.

Further limits of this implementation follow.

* A killed server leaves `control.sock` behind. The client reports
  `app_not_running`. A later `serve --store` refuses to start until the
  operator removes the entry under `~/.noko/serve-control/PROFILE/`.
* Plain `serve` keeps serving HTTP when it cannot own the control socket.
* `HOME` holds one publication. Only the latest server answers control.
  Older owners of other profiles report `publication_stale`.
* A busy instance writer can delay the serving thread for up to two seconds.
* Owned read buffers are wiped. SQLite internal pages are not.
* The generation ceiling is a parameter of the pure cache for replay. The
  host always uses the u64 maximum.
