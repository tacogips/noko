# Local workflow process custody

A desktop local workflow uses the `noko` executable installed beside
`noko-app`. Keep the two from the same installation. A missing, incompatible
or changed executable prevents local launch. The desktop uses the active local
profile and the app folders under its HOME.

**Local workflow** in Settings opens the review offered by Workflows or
Instances. **Start local workflow** and **Run** consume the same pending
review. Review the target, inputs, limits and agent access before authorizing.
An agent row marked `danger-full-access` permits that agent to run with full
access. **Serve workers** still controls the separate `noko serve` worker pool.

**Stop** requests cancellation of the selected local job. **Stop requested**
is provisional. Completion can win while the stop is in flight. **Open
Timeline** is available after reading the committed journal for the exact run.
The process exit is useful diagnostic evidence. Completion comes from the
durable receipt and journal.

After interruption, an inherited lifetime lock can still be held by the
original `noko` child. An indeterminate job stays fenced while the app checks
what was saved. Inspect Workflows status or the selected instance's execution
history before submitting another invocation. A prepared instance reservation
can match an independently issued CLI run, so the process owner leaves that
history intact.

## Shell and Source integration

- The elected shell calls `desktop_jobs_start` in `cmd/noko-app/jobs_darwin.odin`
  with the pinned `run` directory, locked `app.lock`, private incarnation,
  supervisor and borrowed runtime. Offscreen hosts call `desktopjobs.open`,
  `service` and `bind` directly. `desktopjobs.ready` becomes true after all
  three slots are scanned. Pass the owner-observed stamp and a checked
  `Authority.verify` that repeats the Source's admitted target, grant and
  configured selection checks. Return the reviewed deadline for Instance
  Run and the effective replacement digests for Instance Reload. Wire
  `Authority.cancel` to the Source's exact journaled cancellation.
- The Source uses `desktopjobs.desktop_operation` on the exact public tail.
  For Catalog, use `runhost.catalog_launch_preflight`,
  `desktop_catalog_preview` and `desktop_grant_commit`. Supply the paired
  catalog descriptors and consume consent before calling `runtime.launch`.
  Use `desktopjobs.snapshot` with the current stamp. Only hand a validated
  `Run_Reference` to Timeline.
- The Source can call `offer_publish` with the redacted summary and its
  review callback. Run and Settings use `offer_take` with the same serial
  and key. On edit, switch or close use `offer_invalidate`. The callback
  retains the full Source review and takes the Settings action's new hub
  ticket. The shell's Settings store calls `reader_attach_local` at open and
  forwards its action signal to `reader_act`. After a local open outcome it
  takes `screen_take_local_open` and checks the stamp on the main thread.
- On quit withdraw owner readiness, call `desktopjobs.drain`, stop the
  supervisor and join it physically before calling `desktopjobs.destroy`.
  Retain the owner and all callback storage if the join is uncertain.

## Instance adapter integration

The private CLI entry parses the public argv and authenticates the parent
channel before opening the instance store. Register the Instance owner's
guarded adapter with `desktop_instance_entry` in the CLI package. It receives
the parsed request and the borrowed `desktopjobs.Child`. Its locked visitor
must compare the full frozen subject, selection, ordered active sessions
where applicable, next session and grant. Within the writing visitor, call
`child_prepare(child, session, revision, digests)` after validation and
copying the source. Return no change if it refuses. After the writing
transaction succeeds, call `child_start` with the same actual record and
wait for its result before creating the session directory. Refusal after a
possible Reserve leaves the row for exact recovery.

Call `child_live` at the instance create, Start and dispatch guards. Pass it
to `runhost.Pinned_Run.live` for compute or `runhost.launch_execute` for
agents. For Reload send `Admitted` with `child_notice` after independent
selection readback. For a definite refusal before any write, send `Refused`.
The sole slot writer runs in the app service. The private entry is outside
public discovery and carries only the authority of the reviewed local
invocation.

## Coordinator fixtures

Run `odin test odin/workerhost -vet -o:none -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true`
with private TMPDIR. The four named process tests exercise the actual slot
writer, socket framing and lifetime locks. Run
`odin test odin/runhost -vet -o:none -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true`
for `desktop_catalog_review_has_no_run_number_or_store_dependency`.

Build `tests/app_instances/desktop_job_driver` and `odin/cmd/noko` in the
same checked mode. Run
`python3 -B tests/app_instances/desktop_jobs.py NOKO DRIVER PRIVATE_SCRATCH`.
The fixture uses the real public register, list and status commands and
the production custody service without opening a window. It covers a
completed job, duplicate or absent consent, bare entry, sibling replacement
and a cut after durable Intent while the app-owned child remains alive.

The cross-Screen acceptance gate still needs the offscreen shell composition,
real guarded Instance reserve and start visitors, full consent review and
independent fixtures for all remaining cuts named in the approved design.
