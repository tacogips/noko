# Native desktop interface

The shell composes one borrowed `appmodel.Desktop_Runtime` in
`appmodel.Env.desktop`. `Env.desktop_hub` is assigned by `hub_create`.
Both outlive Sources and the shell. A missing desktop runtime disables
these local actions. The existing Source and hub APIs still apply.

- **Catalog and Instance** observe with `appmodel.desktop_observe` and
  construct a `Desktop_Key` from the stamp, screen generation, verb,
  exact source key and expected revision. Use `hub_post_desktop` for
  up to 32 inline bytes and an optional single owned input of at most
  524288 bytes. `Source.desktop_act` handles the ticket. Take the input
  once with `hub_take_desktop` and always release it with
  `hub_release_desktop`. The hub stamps results with the original key
  and ticket. Consumer screens also check their own current generation.
- **Admission** is a Source decision. Use `Desktop_Runtime.selection`
  with the observed stamp for a short checked local commit. Fresh
  store authority and the exact frozen target, digest, input and grant
  checks remain with their owners. The selected instance has an explicit
  presence bit, birth digests, row revision and selected revision/digests.
  Its next session and up to three ordered active sessions are in
  `Desktop_Choice`. Catalog choice carries both pinned roots, authority,
  ID, sequence and digests. Arguments in `Desktop_Admission` are the
  exact public tail, borrowed during the calls. The producer consumes
  affirmative approval once before calling Process.
- **Process** supplies `Desktop_Runtime.jobs`, `launch` and `stop`.
  A launch that takes custody copies retained arguments and duplicates
  retained descriptors before returning. Catalog config and store
  descriptors are borrowed by the call. UI return states distinguish
  pending, requested, committed, settled and indeterminate. A job
  report alone cannot establish a durable winner or attach an instance
  session. Keep the private incarnation and child protocol at the owner
  boundary. The display stamp's owner identifier cannot authenticate Open.
- **Timeline** receives a tagged `Run_Reference` with either
  `Default_Run.number` or `Instance_Run.binding` and `session`.
  The latter carries the exact pinned key and admitted digests. Reopen
  against authoritative history. Never translate an instance session to
  a numeric default run. Legacy status-menu opens still use the numeric
  key. The view handoff uses the existing Open_Key event.

The 16-entry hub accounting includes queued, running and undelivered
actions, including desktop actions. A present desktop input is wiped
when rejected during handling, abandoned, consumed and released, or
discarded at shutdown.

## Native composition

Call `appservice.desktop_owner_open(home, allocator)` before opening logs or
starting services. `.Attached` already received acknowledgement. Only
`.Elected` returns an owner. Compose the runtime with
`desktop_owner_observe`, `desktop_owner_select` and
`desktop_owner_change_raw`, bind it with `appshell.shell_bind_owner`, and
start `desktop_owner_service` with the supervisor. The shell makes readiness
eligible after Desk attaches. Process obtains the private incarnation and a
borrowed parent run-directory descriptor with `desktop_owner_launch`.
The child checks the exact stamp and private incarnation with
`desktop_child_owner_live` as well as its own process and slot checks.
Keep the directory descriptor in the parent. A checked selection callback
may take short store locks in the specified order. It cannot reenter the
profile observer or wait for UI, spawn completion or a child barrier.

Compose Settings with `settings_screen.native_desktop_source`. Its store
wrapper serializes profile writes with local admission and detaches any
old connections job on a generation change. Feed uses the wrapper's
selection-change hook to force a read under a fresh reader fence while
retaining the result of a synchronous profile write. Typed outcomes from
a retired selection do not enter screen handlers. The ordinary action
result still settles its original ticket. APFS metadata and the catalog
revision protect the owner across a change away from and back to the
same profile name.

For Catalog and Instance UI, `appshell.view_choose_file` takes
`.Definition` or `.Agent_Executable`. Its returned path is allocator
owned. The helper copies and bounds the input and refuses an obsolete
presentation when the panel returns. For Timeline, call
`appshell.view_open_run(view, stamp, ref)` from a presented view. Timeline
receives `Event.run` on `.Open_Key`. An ordinary menu Open still fills
`Event.open`.

`desktoplaunch.choices_read` and `choices_release` read the configured
local model groups. A `Grant_Selection` contains the explicitly chosen
mode, model groups, workspace, executables and private homes.
`grant_preview` checks the shared argv grammar and pins every path.
`grant_args` borrows the reviewed data and emits the exact public flags.
`grant_current` repeats the metadata and path checks. Keep the whole
`Grant_Review` through confirmation, and attest all its fields in the
private Process admission. `access_review` copies the effective compiled
agent nodes. Render each level using `agentaccess.name` and source using
`agentaccess.source_name`. Catalog and Instance must also call their
plan-specific preflight for the selected plan and actual store. The final
runhost grant commitment belongs to those preflight commands. Metadata
and the preview vector confer no authorization.

On quit, stop the elected owner and refuse queued actions, then join the
services and connection jobs before freeing the model, hub, runtime or
HOME. Release the owner lock last. On an unconfirmed join the host retains
the owners through process exit.

## Using the desktop

Open `noko-app` on macOS. A second invocation under the same HOME asks the
resident app to open or focus its window. The menu bar's **Open Noko** works
after closing the window, and **Quit Noko** ends the resident app. Commands
`noko-app --help` and invalid arguments leave HOME untouched. An activation
that cannot be confirmed within five seconds exits with an error. The
request is sent once. Retry from a fresh invocation after resolving the
reported failure.

The app keeps ownership under `~/.noko/nokoapp/run` across profile switches.
Use the Settings profile list to switch. Review prompts and any outstanding
connection passkey interaction belong to the selection that displayed them.
Reopen and review the action after switching. Independent HOME directories
have independent owners. The desktop rendezvous is local to this app and
does not change the running `noko serve` listener or worker configuration.

For a reviewed workflow that uses agents, choose the configured model, the
actual executable, a workspace and a private home before confirming. Review
every agent access row. **Danger full access** lets an agent act with the
permissions of your account. Review the plan and executable before giving
one-time approval. See [native execution composition](desktop-runtime.md)
for the workflow and instance launch requirements.
