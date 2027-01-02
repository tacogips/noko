# Wrike delivery for specialist jobs

Enroll one queued specialist task before it takes ownership. Wrike receives one
task for its ownership event. Later lifecycle events update that same remote
task. Every event has its own preview and confirmation. The normal specialist
outbox, including Matrix destinations and acknowledgements, stays independent.

## Set up the two Wrike profiles

Use the [Wrike connector policy and login commands](wrike.md) under the same
private Noko application root. Create separate reader and writer aliases on the
same Wrike host and tenant. Give the reader `tasks.list` for the exact folder.
Give the writer `tasks.create` and `tasks.update` for that same
`{"kind":"folder","id":"FolderID"}` target. The folder-scoped update grant works
only for an enrolled tracker's saved remote task. An ordinary Wrike update
requires its own exact task grant. Use appropriate provider scopes on the two
profiles. Read each alias's `login` ID from `noko connector wrike auth status
--account NAME`. Store no credentials in the files below.

Use the default sessions root at `~/.noko/nokoapp/sessions` or pass
`--state-root DIR` consistently to the specialist and tracker connector commands.
The root must already exist and be owned by the invoking user with mode 0700.
To inspect its UID, device and inode on macOS, use
`stat -f '%u %d %i' DIR`.

Save the following closed JSON object as `tracker.json` inside that root with
mode 0600. Replace the example identities and login IDs. A task submitted through
`specialist submit` has principal `cli`. For an already queued Matrix job,
select its recorded task ID and principal. The task ID starts with `matrix-`.
Read the pair from the private store with
`sqlite3 -readonly DIR/runtime-message-log.sqlite "SELECT task_id, principal FROM specialist_tasks WHERE state='queued' AND owner IS NULL"`.
Stop Matrix job execution before
enrolling, then let either ordinary specialist execution or Wrike serve run the
enrolled job. Matrix intake and delivery continue to use their own Matrix
configuration and token. Wrike serve accepts a Wrike-only transport file and
has no Matrix intake or provider cursor.

```json
{
  "version": 1,
  "revision": 1,
  "uid": 501,
  "jobRoot": {"device": 16777232, "inode": 903014},
  "taskId": "weekly-summary",
  "principal": "cli",
  "owner": "specialist-runner",
  "folderId": "FolderID",
  "statusByLifecycle": {
    "active": "Active",
    "succeeded": "Completed",
    "failed": "Deferred",
    "cancelled": "Cancelled"
  },
  "host": "www.wrike.com",
  "readerAccount": "tracker-reader",
  "readerLogin": "11111111111111111111111111111111",
  "writerAccount": "tracker-writer",
  "writerLogin": "22222222222222222222222222222222"
}
```

The status map can use Wrike's four built-in statuses or an exact Wrike custom
status ID. Supply the same folder and map in a separate transport config.

```json
{
  "wrike": {
    "folderId": "FolderID",
    "statusByLifecycle": {
      "active": "Active",
      "succeeded": "Completed",
      "failed": "Deferred",
      "cancelled": "Cancelled"
    }
  }
}
```

## Enroll, preview and approve

Read the queued task's version with `noko specialist status weekly-summary`, and
use that version when enrolling. Enrollment performs no Wrike requests and
exports no earlier rows. Launch the job using your existing workflow grants.
A serve pass with no approved event can run the selected queued job and leave
its tracker events waiting for approval.

```sh
noko specialist tracker enroll --task weekly-summary --expected-version 0 --tracker-policy tracker.json
noko specialist serve --once --transport-config transport.json --tracker-policy tracker.json
noko specialist tracker status --task weekly-summary --tracker-policy tracker.json
```

Use the first unresolved event ID in sequence. The ownership event uses
`tasks.create`. An event after ownership uses `tasks.update`. The preview shows
the frozen target and description and returns the plan ID, confirmation and
exclusive expiry. Apply the same event with the returned values. Apply records
approval and performs no provider call. Serve alone can consume it.
On success, apply exits 0 and writes a JSON object with `state: "approved"`,
`eventId` and `expires` to stdout. If two valid applies race for the same
pending event, one can record approval. The other exits 3 with a diagnostic
on stderr and empty stdout. A well-formed apply with an expired plan, incorrect
confirmation or ineligible event produces the same exit status and streams.

```sh
noko connector wrike tasks.create --account tracker-writer --grant tasks.create \
  --tracker-event EVENT --tracker-policy tracker.json --plan
noko connector wrike tasks.create --account tracker-writer --grant tasks.create \
  --tracker-event EVENT --tracker-policy tracker.json --apply PLAN_ID --confirm CONFIRMATION
noko specialist serve --once --transport-config transport.json --tracker-policy tracker.json
noko specialist tracker status --task weekly-summary --tracker-policy tracker.json
```

For continuous delivery, omit `--once`. Keep issuing a separate plan and
confirmation for each head event as it becomes eligible. The command uses the
independent reader for scoped preflight and reconciliation. You can explicitly
include `--reader-account tracker-reader --reader-grant tasks.list` in both
connector commands. Those arguments must match the selected policy and grant.

## Expiry, restart and uncertainty

An approval expires at plan issue time plus 300 seconds. A restart preserves
that deadline. If an unconsumed approval expires, it is retained as evidence
and the same event can get a fresh preview and confirmation. A proven pre-send
failure also needs a new confirmation. A request already launched can settle
after the deadline.

An uncertain event blocks later updates. On a later serve pass, the reader
scans the approved folder for exactly one matching marker and matching task
evidence through the end of the listing. A missing, conflicting or incomplete
result leaves the event uncertain. It cannot authorize another create or
update. Matrix acknowledgements and `specialist reconcile --event-id` do not
settle tracker events.

Keep the enrolled policy file in place. A replaced, edited or missing policy,
a changed login binding, a revoked grant, or a different state root stops
delivery. A policy revision cannot transfer an existing enrollment. Inspect
the event sequence, state, approval expiry and known receipt with
`specialist tracker status`.
