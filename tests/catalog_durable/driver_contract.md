# Catalog durable driver contract

For the next author of the real-process cut tests. Everything here exists only
in the driver, which is the same CLI built with `-define:RUNHOST_DRIVER=true`.
Release and speed binaries compile every hook out. They read none of these
variables and carry none of these names. Nothing here adds a lock, a network
call or a path to any output.

## Variables

| Variable | Meaning |
| --- | --- |
| `RH_CRASH_POINT=NAME` | Stop with exit 42 (`_exit`, no cleanup) when NAME is reached. |
| `RH_PAUSE_POINT=NAME` | Raise SIGSTOP at NAME. The parent waits with `WUNTRACED`, acts, then sends SIGCONT or SIGKILL. |
| `RH_COUNT_FD=N` | Inherited descriptor, N of 3 or higher. One line per event, no paths or data. |
| `RH_FAIL_PROBE=NAME` | Report an injected failure after the real operation has run. |

Existing points such as `after_receipt_commit:N` and `after_create` still work.

## Points

| NAME | Where | What exists on disk |
| --- | --- | --- |
| `catalog_begin_selected` (pause only) | adapter, right after `select_durable` | catalog held, no runstore file |
| `catalog_after_select` | `execute_run`, after `catalog_select` | catalog held, no runstore file |
| `catalog_before_snapshot` | before the `snapshot` file is staged | host dir has source, pin |
| `catalog_after_snapshot` | after `snapshot`, before `binding` | host dir has snapshot, no binding |
| `catalog_before_create` | after `revalidate`, before `st.create` | host dir complete, no journal |
| `create_before_select` | runstore create, candidate synced, before the rename | `pending` present, no `journal` |
| `create_after_select` | after the real rename, before acknowledgement | `journal` selected, catalog still held |
| `create_unknown_ack` (crash name only) | real rename, then an injected I/O result | `journal` selected, run reports unknown commit |
| `catalog_after_create` | after `st.create`, before the catalog release | committed, catalog still held |
| `before_initial_receipt` | after the release, before the first receipt | committed, catalog released |
| `after_create` | after the first receipt, before launch | committed, receipt, catalog released |

`create_unknown_ack` does not stop. The process finishes through the unknown
commit recovery path and the test checks the exit code and report.

## Probes and counters

`RH_FAIL_PROBE=release_fail` runs the real release (pin close, owner close,
wipe) and then returns failure. The run stays committed, is not launched and
reports `catalog_release`. `revalidate_fail` runs the real head check and then
reports a conflict before `st.create`, so no journal is published.

Counter events on `RH_COUNT_FD` are `owner_open`, `snapshot_read` and
`release`. A resume must write none of them. A refused start writes `release`
only if `snapshot_read` was written first.

## Allowed outcomes

Exit 42 is the only crash code. After any cut the test must check the store
by inventory, then resume or refuse with the release binary. Before
`create_before_select` no `journal` exists and a rerun may use the run ID.
From `create_after_select` on, the run is committed and resume must succeed
from the stored snapshot with no catalog access.

## What is not covered

The rename itself cannot be interrupted. `create_before_select` and
`create_after_select` bracket it and `create_unknown_ack` simulates a lost
acknowledgement after a real rename. Do not claim an interrupted rename.
Owner close and selection finish share one release in `durable_release`, so
one `release_fail` probe covers both and they cannot be failed apart.
A start failure that closes the owner before any selection (the
`select_durable` error path) has no probe, because production ignores that
close result and a probe would invent behavior.
