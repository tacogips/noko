# Native run-end retention

The `noko gc` guide covers operator usage. The automatic path reuses the manual
session store and log removal packages and applies to the existing SQLite
session population. Native journal completion is the trigger.

## Ownership

The outer CLI supplies an initially false completion bit to synchronous file,
catalog, effective, media, named and resume or continue entry points.
`runhost` publishes it after a confirmed terminal append and successful release.
Standalone and HTTP execution publish it from the joined scheduler result. The
outer CLI consumes it once after the handler returns. Workflow engines and
service endpoints have no dependency on GC.

A user binding owns the database and artifact roots from the admitted runtime
configuration and the user logs. A project binding owns only that project's logs.
The all-scope selection happens before due checks, so an unavailable user scope
cannot transfer ownership of the database. The project comes from the CLI
process's current directory. Workflow values and the agent's working directory
and HOME carry no retention authority.

The shared-store lock is keyed by database leaf in its canonical parent. A
project's lock is in its private `.noko`. The versioned record binds to the
lock inode, scope directory identity and normalized policy. Policy files are
reopened under the lock and must be owned, single-link regular files in private
configuration directories. A private HOME locator identifies the user scope's database lock even if
the runtime configuration becomes invalid, so disarm can still revoke consent.
Re-arming for a different database clears the old consent under its own lock
before granting the new binding. Manual GC continues to use its own existing
store and session locks. A reservation is written and synced
before cleanup starts. Both the record and the lock are private. Removal
continues for up to the existing work budgets and rechecks live family and log
evidence. Stop before commit rolls back the open transaction. Stop after commit
leaves unfinished cleanup pending for the next eligible attempt.

## Offline verification

Use the native test packages `odin/gcsweep`, `odin/gcsweep/remove` and
`odin/workflowhttp`. Run the removal suite with `GCDELETE_FAULTS=true` and one
test thread for its scoped fault hooks. Set `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`
for all three suites.

Build the coordinator's offline CLI fixture with
`GC_AUTOMATIC_DRIVER=true`, `GCDELETE_FAULTS=true` and `RUNHOST_DRIVER=true`.
Then run `python3 -B tests/automatic_retention/check.py "$NOKO"` with a private
`TMPDIR` and an absolute executable path. The fixture uses its own clock and
barriers. It registers the workflow in the synthetic HOME's user catalog. The
explicit durable snapshot start inherits that catalog's verified config and
store directory descriptors. Named and standalone catalog commands use the
user catalog directly, and the durable resume reads the journal's frozen
snapshot with neither descriptor. The HTTP test injects a local worker into
the actual HTTP execution path, including admission, scheduling and join. The
public fixture never contacts a provider.
