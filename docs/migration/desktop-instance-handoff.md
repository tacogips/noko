# Native instance execution handoff

## Shell composition

Register the existing `instances_screen.SCREEN` and give its Source the elected
owner's `appmodel.Desktop_Runtime` via `appmodel.Env.desktop`. After
`appshell.shell_create`, call `instances_screen.bind_desktop` with three main
thread callbacks. Their context lives through shell destruction.

- `choose_definition` uses the Definition file picker. Return one absolute
  path allocated with the supplied allocator. Cancel returns false.
- `choose_grant` uses the shared configured provider and model editor and Desk
  file and folder pickers. Return one allocator-owned byte slice containing
  the exact prospective grant operands, each terminated by NUL. Include an
  explicit model, including for the legacy Claude form. The buffer moves
  through the stamped input slot and is wiped on release. Preview parses
  this spelling as data. The later authorization button emits argv to the
  launcher.
- `open_timeline` activates Timeline and delivers the tagged
  `appmodel.Run_Reference` via the shell's Open_Key handoff. Keep the complete
  reference in follow, refresh and cache state.

The Source checks the app root, scope, profile, birth, row revision and
selection before preview. It reopens the paths and rechecks configured model
revisions and effective access at confirmation. The instance adapter refuses
an ambiguous model and route in the public argv.

## Process adapter

`instance_desktop_execute(target, args, &invocation)` is the private
foreground handoff in `cmd/noko`. It uses `instance_execution_parse` for the
existing public operands. Pass the complete public tail (first token
`instance`) and the frozen `Desktop_Choice`. Provide the checked invocation
HOME and a synchronous `alive` callback that validates the original owner,
cancellation and deadline. The optional `models_current` callback applies
additional shared configured choice checks.

- `prepare(user, record)` runs under the instance writer after the exact
  selected bytes have been copied and checked. Send Prepare, service only
  the private transport, and require PreparedAck before allowing Reserve.
- `reserved(user, record)` runs after the Reserve transaction returns
  successfully, before any session directory or Start. Send Reserved and
  require StartAck. A false return after successful publication retains the
  reservation with an indeterminate outcome.
- Reload rebuilds preview under the writer and reads the selection back
  after publication. Its result carries no run ownership.

`instance_local.argv_digest` hashes ordered NUL-terminated tokens. Process
must validate the target and private entitlement and preserve the preview
and grant commitments supplied by the Source. Reuse the installed companion
and the foreground lifecycle. The compute adapter checks authority before
Start and before calling the pinned engine. Process owns the cooperative
stop hook and the private transport through the engine's create and
dispatch cuts.

## Session observation

Use `instance_local.observe_session(instance_root, instance_ref, reader,
user, allocator)`. The callback borrows the pinned `run-S` descriptor and a
verified receipt for one synchronous call. Timeline can fold the journal and
check files relative to that descriptor. Keep staged view data only on
`Ready`, and compare the fold's header and head with the supplied receipt.
A missing journal during a matching active reservation returns `Pending`.
A wrong scope, profile, birth, retired row or altered digest is fenced.

`stop_session` requests cancellation of an exact journaled reference.
`reconcile_session` settles from confirmed terminal evidence under the
instance writer. `recover_session` can also release a definitively
unjournaled reservation. Its callback proves the exact durable Confirmed
record and exited incarnation while holding the lifetime lock. A
Prepared-only record supplies insufficient evidence.

## Offline checks

The coordinator runs the existing Instance and app gates and the new focused
tests in `odin/cmd/noko/instance_execution_darwin_test.odin` and
`odin/appscreens/instances/instances_test.odin` with a private TMPDIR. The
offscreen Source test exercises the hub, picker binding and reload visitor
with an in-process fixture launcher. The command tests drive the shared
foreground adapter and persistent stores, including both offline agent grant
spellings. Exercise the real installed companion, socket barriers, Timeline
view and owner restart in the integrated offline journey.
