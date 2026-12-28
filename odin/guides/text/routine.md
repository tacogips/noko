# noko routine

Keep a local registry of recurring work. Active means eligible for simulation: no schedule or
service is registered and no workflow is launched.

## Commands

```text
noko routine create --routine-store ROOT --name NAME --task TEXT --workflow ID --catalog-token SNAPSHOT --request-id R (--every Nm | --schedule "*/N * * * *") [--criteria TEXT] [--policy P] [--queue-cap N] [--concurrency-cap N]
noko routine inspect ID --routine-store ROOT [--active A --queued Q]
noko routine list --routine-store ROOT [--status active|disabled|completed] [--workflow ID] [--limit N]
noko routine disable ID --routine-store ROOT --request-id R --expected-revision N
noko routine set-status ID active|disabled --routine-store ROOT --request-id R --expected-revision N
noko routine set-overlap-policy ID --routine-store ROOT --request-id R --expected-revision N (--policy P [--queue-cap N | --concurrency-cap N] | --clear)
noko routine complete ID --routine-store ROOT --request-id R --expected-revision N [--note TEXT]
noko routine delete ID --routine-store ROOT --request-id R --expected-revision N
noko routine serve --routine-store ROOT --once --read
```

## Examples

```sh
noko routine list --routine-store "$ROOT"
noko routine inspect "$ID" --routine-store "$ROOT"
```

## Notes

ROOT is an absolute private (0700) directory. R is 32 lowercase hex and repeats an exact retry.
P is skip, cancelRunning, queue or concurrent. Completion is terminal. See `noko routine --help`
and `noko routine serve --help`. Exit 0 success, 1 failure, 2 usage.

## Private local completion with workflow deactivation

With an explicitly configured existing project catalog, add
`--deactivate-workflow-on-completion` to `routine create` to retain the intent.
Use separate, private, owned directories for `NOKO_CATALOG_PROJECT` (source),
`NOKO_CATALOG_CONFIG`, `NOKO_CATALOG_STORE`, and `--routine-store`. You can
also supply the three catalog directories through the corresponding `_FD`
variables. Use the same selection method for all three.

The project owner can inspect the routine and approve one completion for
that routine ID, routine revision, request ID, and exact catalog snapshot.
Creation and routine ownership convey no activation authority. The grant
applies only to the direct local command.

The example below runs as the project owner after that inspection. Replace
the public selectors with the approved values. Keep the snapshot supplied
at creation, even if the catalog head has changed. Use a fresh request ID
for each independently approved completion. Run the example with explicit
path configuration, using absolute paths.

```python
import fcntl
import os
from pathlib import Path
import secrets
import subprocess
import tempfile

routine_store = Path("/absolute/private/routine-store")
routine_id = "replace-with-the-32-digit-routine-id"
revision = "1"
snapshot = "replace-with-the-approved-catalog-token"

project = Path(os.environ["NOKO_CATALOG_PROJECT"])
config = Path(os.environ["NOKO_CATALOG_CONFIG"])
catalog = Path(os.environ["NOKO_CATALOG_STORE"])
request, grant_id = secrets.token_hex(16), secrets.token_hex(16)
secret = secrets.token_hex(32)

def identity(path):
    st = path.stat(follow_symlinks=False)
    return f"{st.st_dev},{st.st_ino}"

config_fd = os.open(config, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
lock_fd = None
try:
    lock_fd = os.open("routine-deactivation.lock",
                      os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600,
                      dir_fd=config_fd)
    fcntl.flock(lock_fd, fcntl.LOCK_EX)
    st = os.fstat(lock_fd)
    named = os.stat("routine-deactivation.lock", dir_fd=config_fd, follow_symlinks=False)
    if (st.st_mode & 0o177777 != 0o100600 or st.st_uid != os.geteuid()
            or st.st_nlink != 1 or (st.st_dev, st.st_ino) != (named.st_dev, named.st_ino)):
        raise RuntimeError("unsafe approval lock")
    line = " ".join((
        "v1", "complete-and-deactivate", "local", str(os.geteuid()),
        identity(project), identity(config), identity(catalog),
        identity(catalog / "catalog.sqlite"), identity(routine_store),
        identity(routine_store / "routines.db"), routine_id, revision,
        request, snapshot, "active", grant_id, secret,
    )) + "\n"
    with tempfile.NamedTemporaryFile(dir=config, delete=False) as staged:
        try:
            staged.write(line.encode("ascii"))
            staged.flush()
            os.fsync(staged.fileno())
            os.replace(staged.name, config / "routine-deactivation.grant")
            os.fsync(config_fd)
        finally:
            Path(staged.name).unlink(missing_ok=True)
finally:
    if lock_fd is not None:
        os.close(lock_fd)
    os.close(config_fd)

subprocess.run([
    "noko", "routine", "complete", routine_id, "--routine-store", str(routine_store),
    "--expected-revision", revision, "--request-id", request, "--bound-deactivation",
    "--grant-id", grant_id, "--catalog-token", snapshot,
], input=(secret + "\n").encode("ascii"), check=True)
```

The pipe carries exactly 64 lowercase hex digits followed by LF and EOF.
Keep the secret out of arguments, environment variables, logs, and routine
notes. The owner can cancel by acquiring the same exclusive lock, removing
`routine-deactivation.grant`, and syncing the config directory before
releasing the lock. Keep the lock file in place. Remove unused approvals
this way and issue approvals with fresh grant IDs and secrets.

A delivered completion reports `workflowDeactivation` separately as
`deactivated`, `failed`, or `unknown`. A failed deactivation leaves the
routine completed. Exact retries use the same arguments and report the
original completion with `replayed: true` and an unknown effect. They require
no pipe or grant file. If the process stops after the routine commit, inspect
the workflow separately before deciding whether to perform an independent
manual change.
