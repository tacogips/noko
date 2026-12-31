# Noko on macOS

Install the matching `noko-app` and `noko` executables in the same
directory. Open `noko-app` to open or focus the window for your HOME.
Closing the window leaves the menu item resident. Use **Open Noko** to
reopen it or **Quit Noko** to shut down its local work. The app keeps a
single owner under `~/.noko/nokoapp/run` and acknowledges a second
invocation. HOME directories have independent owners. `noko-app --help`
prints the invocation syntax without opening the app.

Switch local profiles in **Settings**. Review prompts and launch choices
belong to the profile and selection that opened them. Review the action
again after switching profiles. **Local workflow** starts or stops a
foreground companion for the exact approved operation. **Serve workers**
controls the separate `noko serve` pool using its own profile, listener and
permission settings. Document classification uses the separate
`noko worker` commands.

## Workflows

Choose **Catalog actions** to preview a file or a stored catalog revision.
Confirm **Import** or **Replace** after checking the source, target and
revision. For an inactive workflow, review **Activate** separately. These
actions use the default local catalog. Use `noko workflow register`,
`noko workflow list`, `noko workflow activate` and
`noko workflow deactivate` to inspect or manage the same catalog from the
command line.

On an active revision, use **Edit inputs** to load the exact parameter
bindings and allowed dependencies if the workflow requires them. **Set
empty** supplies an explicit empty value. Use only nonsecret values because
they are passed as public process arguments. Select **Run**, review the
revision, inputs, limits and any agents, then choose **Authorize launch
once**. You can also open the pending review with **Start local workflow**
in Settings. Both buttons consume the same approval.

Choose **Configured agents** when the plan needs an agent. Select the
configured route and model, the actual executable, a workspace and its private
home. Review every agent access row and the default route. **Danger full
access** permits the agent to act with the permissions of your account.
Keep the program and its configuration under your control. Decline the
review if you do not want to give it those permissions. The installed
companion repeats the reviewed checks at admission. Its private entry is
outside command discovery and cannot grant local or provider permissions.

Use **Open Timeline** after the exact journal is recorded. Reopen a default
run independently with `noko session show N` or
`noko workflow status --store "$HOME/.noko/nokoapp/runs/N" --run-id N`.
Request cancellation in Runs or stop that exact local job in Settings.

## Instances

Choose an instance in the active profile and scope. To create a named
instance or inspect its current revisions from the command line, use
`noko instance create --help` and `noko instance show --help`. For desktop
instances the explicit store is `"$HOME/.noko/nokoapp/instances"`.

Use **Reload for future runs** to review and select a local definition.
**Run** requires the instance to be idle. **Run concurrently** requires
separate confirmation and can admit up to three sessions within the shared
three-child limit. Choose the agent variants for plans that require an
assistant. A reload changes the selected definition for future sessions.
Running sessions keep the row revision and both plan digests they started
with. Ordinary CLI and web admission keep their single-flight behavior.

Use **Newer** and **Older** to select a retained execution. **Stop this
session** and **Open Timeline** use that exact historical selection. To
reopen it from the command line, use `noko instance executions` with the
instance's profile, scope and identity and
`noko workflow status --store "$HOME/.noko/nokoapp/instances/run-S" --run-id S`.
Use `noko instance cancel --help` for the equivalent exact-session stop.

## Job state and recovery

**Pending admission** means the companion has not yet established a
committed run. **Stop requested** is provisional. A run that completed
first keeps its terminal result. Timeline reads the committed journal and
the exact run binding. The process wait status is separate evidence.

After interrupted admission, an original child can still hold the local
slot. The new owner waits for exit evidence and checks durable records.
A prepared Instance slot alone cannot prove who reserved the session, so it
stays indeterminate. A confirmed reservation can be released when its
owner is proven exited and the journal is definitively absent. Damaged
or ambiguous evidence can keep a slot blocked. Inspect the exact Catalog
run or Instance session before asking for another launch. Recovery never
automatically reruns a workflow.

On quit, the app withdraws readiness and refuses queued work. Its supervisor
requests stop, reaps its children and joins before releasing the owner lock.
If a clean join cannot be confirmed, the app exits with an error. A
replacement uses the same durable recovery rules.

## Build and offline exercise

For a development build on a prepared macOS checkout, use
`mise run build:noko build:noko-app` to put the matching executables in
`.raven/bin`. The offline commands below are for an operator with the
repository's prepared native link dependencies. They build into a private
run directory. Use the pinned Odin toolchain on PATH and resolve the build
root before creating any isolated HOME.

```sh
root=$(python3 -B scripts/odin_paths.py)
scratch=$(mktemp -d "$root/run.XXXXXXXX")
chmod 700 "$scratch"
export TMPDIR="$scratch" TMP="$scratch" TEMP="$scratch"

odin build odin/cmd/noko -debug -vet -o:none -out:"$scratch/noko"
odin build odin/cmd/noko-app -debug -vet -o:none -out:"$scratch/noko-app"
odin build odin/cmd/noko -debug -vet -o:none -define:DESKTOP_ADMISSION_FIXTURE=true -out:"$scratch/noko-admission-fixture"
odin build tests/app_shell/driver -debug -vet -o:none -out:"$scratch/shell-driver"
odin build tests/app_workflows/driver -debug -vet -o:none -out:"$scratch/workflows-driver"
odin build tests/app_instances/driver -debug -vet -o:none -out:"$scratch/instances-driver"
odin build tests/app_instances/desktop_job_driver -debug -vet -o:none -out:"$scratch/job-driver"
odin build tests/app_runs/driver -debug -vet -o:none -out:"$scratch/runs-driver"

python3 -B tests/app_shell/check.py desktop-owner "$scratch/shell-driver" "$scratch/owner"
python3 -B tests/web_settings/journey.py desktop-owner "$scratch/owner-serve" "$scratch/noko" "$scratch/shell-driver"
python3 -B tests/app_workflows/desktop.py "$scratch/workflows-driver" "$scratch/noko" "$scratch/catalog"
python3 -B tests/app_instances/desktop_jobs.py "$scratch/noko" "$scratch/job-driver" "$scratch"
python3 -B tests/app_instances/desktop_runtime.py "$scratch/noko" "$scratch/instances-driver" "$scratch" "$scratch/noko-admission-fixture"
python3 -B tests/app_runs/check.py instance "$scratch/runs-driver" "$scratch/noko" "$scratch/timeline"
```

The drivers use private HOME directories, offscreen input and offline
fixtures. They cover acknowledged ownership, the independent serve listener,
catalog inputs and copies, Settings approval, local process custody,
concurrent instance runs across reload, exact older-session cancellation,
Timeline and replacement recovery. The optional admission fixture build
records test-only child boundaries at Prepare, Reserve publication, StartAck,
directory creation, Start and terminal publication. The coordinator cuts the
observed child at those boundaries and checks its real wait status and
recovered store. Use the ordinary build for the offscreen sessions outside
that matrix. Preserve the fixture directories until the command exits and its
logs have been reviewed. These journeys do not
exercise signed installation, window focus on a physical desktop or live
provider accounts.
