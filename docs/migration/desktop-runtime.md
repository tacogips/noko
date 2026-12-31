# Native desktop ownership and execution

Design for a81a4364349b421965072b913e37dd20fdb3fc13. Source inspection only.
The four names below index the client scan at c7d5f3c6. They are hypotheses.
The parent of removal a7ad603a is a5e62e1aa6e2420f1a24de437dcba95ebf516340
(R below). Paths without R refer to the present tree.

## Decisions and evidence

Use [the migration contract](README.md), [deferred journeys](deferred.md)
and all control, catalog, lifecycle and supervision rows of deferred.tsv.
[Assignments](assignments.md) adds shell and worker isolation.
[Replacements](replacements.md) retains the action when a transport disappears
(D25), stored revision authority (D39), separate human and worker authority
and the workflow reload test. [Surfaces](surfaces.md) lines 305–323
requires a real native launch, cancellation and reopened timeline. The later
[owner rules](handover-2026-12-26.md#rules-of-the-owner),
[access decision](noko-full-access.md), [model decision](noko-model-discovery.md)
and [native composition](native-completion.md) apply throughout. Use Emaki and
its Gekko, the existing seven screens and optional local handles. Use configured
model choices, including custom names, with no compiled names even in fixtures.
An unspecified new agent level resolves to full access. Show the effective
level before consent, retain explicit restrictions and historical locked
records, and refuse a route unable to enforce the level. This default grants
no launch right.

* **profile-owner · C1.** R crates/desktop/noko-desktop/src/lib.rs:1–20
  creates a visual prototype. R crates/app/noko-app-core/src/paths.rs names
  socket and secret paths. R design-docs/specs/design-gpui-desktop.md:95–126
  describes ownership before presentation and profile/revision checks.
  Today odin/cmd/noko-app/main_darwin.odin allocates logs, supervisor, Work,
  Connections, hub and desk on each launch. appscreens/profiles/profiles_darwin.odin
  observes selection. Neither elects an owner. webhost/control_server_darwin.odin
  control_open, control_authority and control_dispatch own the optional serve
  environment channel and refuse an existing entry. They cannot activate a
  local window. Missing are election, acknowledged second open, recovery
  and invalidation of an old session. Keep independent CLI store locks.
* **desktop-catalog-launch · K1.** R src/commands/workflow/register.rs
  registers a user definition and src/commands/run/execute.rs consumes
  AdmittedDbSnapshot. The old window did neither. Today
  odin/appscreens/flows/store_darwin.odin reads detail_inputs and active heads,
  installs package offers and routes authoring. reader.odin and
  author_darwin.odin have no registration-to-run operation. The CLI already
  implements registration, activation and durable pinned launch. Missing
  are native preview and publication of the selected definition, explicit
  launch of that selection and navigation by the returned identity. Preserve
  package installation, draft/copy editing and the existing graph.
* **overlapping-instance-reload · L1/L2.** R src/commands/services/instance.rs:180,255
  restricts allow-overlap to run. R src/composition/instances/control.rs:445–452,
  576–584,614–645 gates concurrent admission, cancels by instance and session,
  and validates reload with optional interrupt or wait. The stronger future-only
  publication and durable winner come from deferred.md. Today
  odin/webactions/transition.odin:148–170 and instanceexecution/decision.odin:121–139
  deliberately return Busy. cmd/noko/instance_execution_darwin.odin stores
  a selection, reserves a session and runs copied bytes outside the writer.
  appscreens/instances/store_darwin.odin already stops an exact session.
  Missing are opt-in overlap on **one actual instance**, guarded reload during
  it and inspection of that session in Timeline. Two unrelated catalog runs
  do not exercise that binding.
* **worker-supervision · S1.** R crates/core/noko-surface/src/catalog_rows.rs:195–198
  lists four bindings, but R crates/services/noko-server/tests/integration/listener.rs:413
  explicitly expects workers GET to return 404. R crates/app/noko-app-core/src/supervisor.rs
  supervises futures. There was no demonstrated settings-to-workflow daemon.
  The agreed [worker settings](noko-worker-settings.md) and
  [Settings client](noko-app-instances.md) already supply read,
  configure, start, stop and join for the opted-in serve pool. Follow
  appscreens/settings/store_darwin.odin:107–113 through webhost/workers_client_darwin.odin,
  workers_darwin.odin and webworkers/{transition,pool}.odin. A generation
  runs one self-check. Changing Start to execute a definition would silently
  widen authority. The remaining child guarantee is physical supervision
  across loss of the workflow parent, including a stale report. Expose the
  same foreground launch and stop in Settings for a reviewed pending choice.
  No second pool, general job service, automatic restart or daemon.

## One local owner and the interface shared by screens

Keep `noko-app`, `noko-app --help` and the invalid-argument exit unchanged.
Help and parse errors do no IO. In odin/cmd/noko-app/main_darwin.odin call
new odin/appservice/owner_darwin.odin before logs, services or presentation.
Use approot to pin the private App directory for this HOME. It contains one
active profile catalog, so serialize its selection with one persistent
`run/app.lock` across switches. This also prevents two shells while A becomes B.
Independent roots remain independent. Require owner UID, 0700 private run
directory, singly linked 0600 regular files, descriptor-relative no-follow
opens, close-on-exec and entry/descriptor device and inode agreement.
Take nonblocking exclusive flock and never unlink or replace the lock.
Recheck the chain after locking. Ambiguous, unsafe or exhausted means a
redacted nonzero refusal before any window. Preserve the optional log failure
path after ownership.

Use a bounded **Open** rendezvous only. No second settings API or socket.
In that directory use one private fixed-size request slot and one reply slot,
serialized between contenders by a separate client flock. Publish a private
ready record atomically after the hub and shell can accept Open. It contains
the root pin, fresh random 256-bit incarnation, validated active profile,
catalog revision, member generation, fresh selection generation and a
single-use Open challenge. Treat the private incarnation
as a capability. Never log it. Use fixed version, exact widths, bounded
profile spelling and no trailing data. Write complete temporary records,
sync, rename within the pinned directory and sync the directory. Check
short writes, errors and close. Only replace verified private entries.
No app activation through a web credential, URL, PID or plugin channel.

A loser waits up to five seconds on a monotonic deadline for readiness
and the client lock. Recheck ownership contention and ready identity, post
Open with that stamp, challenge, expiry and fresh nonce and wait for a
matching acknowledgement.
The owner polls off the UI thread through appservice, checks the live stamp
and consumes the request once by atomic rename to a fixed processing slot.
Rotate the challenge before delivery. Deliver the existing Open Noko action
on the shell thread, including when hidden. Acknowledge only after acceptance
there. Match replies by incarnation, selection and request nonce. Expired,
duplicate, stale, malformed or
wrong-profile messages never enqueue another action. Require a live matching
ready record at reply. Exit 0 on acknowledged attachment. On uncertainty
report failure without resending. During startup or owner death before
submission retry election within the same deadline. Only the exclusive winner
can retire stale owned ready, processing and reply records and publish a fresh
incarnation. A queued old request is rejected even if the profile name repeats.
Do not touch serve sockets, including stale or substituted ones. This design
leaves the competing-listener refusal in tests/web_settings/journey.py intact.

In odin/appmodel/{appmodel,hub,feed}.odin add an optional borrowed runtime
handle to Env, owned by main through shutdown, and one bounded typed handoff.
Keep the existing Source.read/act, appscreens/fence and hub_post_value.
The shared contract for other sections is as follows.

1. Observe an immutable local stamp (opaque owner handle, profile identity
   and revision, selection generation) and issue a key for section generation,
   verb and exact target with expected revision. Never expose the activation
   capability. A missing handle disables only dependent actions.
2. Post the key and bounded value. Keep MAX_ACTIONS=16 including undelivered
   results and ACTION_VALUE_MAX=32. Larger inputs use a checked, one-use
   owned slot like appmodel/authoring_input.odin, tied to ticket and stamp.
   Wipe on failure, cancellation, abandonment or consumption.
3. Source consumes once, reobserves the profile and target and checks the
   operation's own permission under its existing owner before commitment.
   Serialize local selection changes with admission. An external change is
   detected by a fresh catalog observation at admission. A committed action
   stays with the original target. Never retarget or automatically retry.
4. Return ticket, stamp, typed outcome and optional exact run reference.
   Publish only to the matching generation. Switch, removal, recreation,
   revocation or lost root immediately invalidates pending confirmations,
   cached detail and late callbacks, including A→B→A. Rotate readiness on
   switch. Keep custody of previously admitted jobs until drained. Saved
   remote selections never authorize a local fallback.

Only Source or its owned jobs do IO. Only appshell/desk_darwin.odin presents
native controls through Desk. Use appshell/{screen,shell}.odin to transfer a
validated run reference into the existing Open_Key flow. Keep ordinary numeric
menu opens. Instance references need a separate tagged slot, never a cast to
a default run number. No new generic request language or remote mount.

## Inputs and consent shared by both Run screens

**Desk and Source.** Extend Desk in appshell/shell.odin with optional
`choose_file(user, purpose, allocator) -> (string, bool)` for Definition
and Agent executable. Bind in native_desk like author_folder, with
NSOpenPanel files only, one local URL, no creation, alias resolution or
package traversal. Use Definition for Workflows preview and Instances future
reload. Use separate folder choices through author_folder for workspace WD
and private agent home H. Add view wrappers like appshell/authoring.odin
checking view_presented. Reuse author_panel for single text fields and
final confirmation, and screen rows for choices. Cancel or missing callback
never posts acceptance. Copy absolute paths under the existing 1024-byte
picker bound before pool drain. Transfer checked allocator-owned copies
through the stamped input slot, then release panel results. Only Source
opens, checks type and pins files and directories without following links.
Compare named and opened identity, ownership, mode, timestamps and file
size and hash before and after reads. Reopen and compare at commit.
Discard a result if the displayed key changed while a panel was open.

**Catalog inputs.** Offer Edit inputs from the selected list row even when
flows/store_darwin.odin read_detail with empty inputs fails (lines 87–91,
473–475). Allow ordered Add parameter (separate name and value), Add allowed
dependency (one ID per explicit approval), remove and review before loading
detail. Start empty. Provide an explicit Set empty action since author_panel
rejects zero-length edits. Preserve empty values and embedded equals, distinguish
omission, reject invalid UTF-8, NUL, duplicate entries and malformed names.
Use planhost/inputs.odin Input_Set, input_add_binding, input_add_dependency
and input_view with stable owned backing (64 bindings, 64 IDs, 270336
binding bytes, existing compiler field limits). Check actual argv capacity
including environment before spawn. Never truncate. Explain that values
are public process arguments and accept only nonsecret inputs. Keep values
out of logs, shared snapshots and slot records. Review exact values in the
private editor. Send each pair as one K=V operand and each approved ID
as one operand in the corresponding repeated options below.

Add a separate input-bearing Store read calling catalog.detail_inputs with
Read, Source, exact key and that view. Preserve rollback, quarantine and
release handling. Reuse the same inputs for compilation, Change_Item.inputs
on supported import/update, readback, then independently reviewed Run and
select_durable. Keep ordinary register restrictions. Require a matching
stored revision **and resolved instance** (catalog/snapshot_darwin.odin
load_snapshot and durable_darwin_test.odin:229–256). Missing, surplus,
denied or differently bound inputs cannot launch. Never infer permissions
from requires. A new edit invalidates the preview and grant. Instances
accept neither option.

**Agent choices.** In a shared local adapter odin/desktoplaunch, follow
appscreens/flows/author_config_darwin.odin author_providers for metadata
only. Use the stamped active local profile, approot.locate with .Profiles
as in appscreens/profiles.root, and
localconfig.catalog_locator, providers/store.load for actor `local`,
providers.find_view and modelcatalog.observation_selectable. For each
selectable local driver use providers.descriptor.profile, modelswitch.profile_spec
and modelconfig.route_parse of providers.driver_id. Load modelconfig/store
for this HOME (Ready or Absent only), supply valid resolved defaults as in
author_providers and use modelcatalog.runtime_catalog with the same vendor
names. Select an exact instance, driver, vendor and model from that group,
including custom choices. Require runtime_lookup to return that group,
modelconfig.model_ok and actual grant parser acceptance. Reject missing,
ambiguous, stale, nonlocal or unmapped choices. Bind provider and model
revisions, presence and selection. Repeat the reads bracketed by matching
profile observations at confirmation and in the child before admission.
No fetch, credential lookup, PATH lookup or model substitution.
workflow-authoring.conf binds a read-only authoring agent. It supplies
neither executable nor authority here.

The operator picks EXE, WD and H for this invocation. Require a reviewed
runnable regular executable, owned workspace and owner-only private
directory with the existing route path checks. Use the following exact
alternatives for GRANT, after the catalog inputs or instance --wait.
Offer the first only for the explicit legacy Claude choice, the second
for a launch profile with D equal to the descriptor's profile spelling.
M is the selected concrete model. Never mix forms or infer another route.
For a set, explicitly add each profile triple with its own --grant-model,
EXE and private root, keeping one shared WD and one selected default
member. Enforce the existing one-to-three and token bounds. Review and
pin every member, including those initially unused.

    --authorize-launch --claude EXE --workdir WD --home H --model M
    --authorize-launch --workdir WD --default-profile D --profile D EXE H --grant-model M

**Preview before authorization.** Parse a prospective vector as data only
through runhost.parse and, for instance tails, the shared instance_launch_parse
(27-token ceiling). Keep both grant forms and limits of the public parsers.
Factor read-only checks from runhost/launch_catalog_darwin.odin
catalog_launch_admit and launch_darwin.odin launch_grant_commit so preview
requires no real run number or store creation. Use exact detail bytes with
planhost.open_inputs and runtime_caps, verify both digests, apply the create
access rule and retain version, stepgrant, profile_preflight and every
grant_access_check. Keep unsupported durable shapes including tag 2 refused.

For Instances leave instances.read_view name-only. Add a Store preview using
execution_transact(write=false) with Root_Pin and a no-change visitor.
Share instance_compile, instance_apply_settings, launch parsing, fit and
their helpers from cmd/noko/instance_agents_darwin.odin in a Darwin adapter
odin/instanceexecution/local imported by both hosts. Keep execution and
printing in cmd. Within the borrowed Key_View repeat visit_run's decision,
reapplication, selected digest and unchanged-byte checks, instance_launch_fit
including patch.resolve, working directory, backend, model, effort and
access checks for all profiles. For reload apply the candidate as in
visit_reload and show its resulting access without issuing a grant.
Wipe decoded configuration and release plans and applied bytes locally.
Never project source, environment values or configuration values into
the screen. Neither adapter imports cmd, appscreens or webhost.

For both plans iterate flowplan.summary.nodes and flowplan.node on the
effective compiled bytes. Copy every agent ID, agentaccess.name(level)
and source_name(source) into bounded review rows. Require complete coverage,
show default full access prominently and preserve stated and inherited
levels. Keep legacy reopen locked. Reject an unsupported level before
reservation, directory creation or child spawn. A compute-only plan takes
no grant. Show the exact target and mode, all rows, approved dependencies,
effective limits, route, model, effort, executable path and digest, WD and H
before a separate **Authorize launch once** action. Bind all reviewed
fields, input order, path pins and runhost grant commitment to the ticket.
Settings must present the same review. Only affirmative consumption emits
the authorized vector. Repeat fit and compare commitments before spawn,
inside child admission and at the existing create and dispatch guards.
Fail closed on drift, including a different resolved model or executable
at the same path. No silent refresh of consent.

## Workflows to a durable run

In odin/appscreens/flows/{view,reader,store_darwin}.odin and new
registration_darwin.odin add **Preview file**, **Preview catalog revision**,
**Import** or **Replace**, **Activate**, **Run** and **Open Timeline**.
Use a single file choice through Desk, or pick an exact version from the
catalog. Cancel discards the preview. Use the default folders already read
by this screen. Never infer a different catalog from inherited variables.

* Share the non-printing register_candidate and register_facts from
  odin/cmd/noko/workflow_register_darwin.odin in new
  odin/workflowregister/local/prepare_darwin.odin for both hosts. This adapter
  imports workflowregister, workflowcopy and catalog. Keep the parent package
  free of catalog, runhost, cmd and vendor. Use catalog.read_change_source, the same ID rewrite,
  bundle root and digest rules, compiler, diagnostics and limits. For a
  catalog source require Read and Source, obtain exact complete bytes and
  assets through the existing snapshot reader and pin the source authority,
  key and digests. Import as an explicitly named user copy or use an
  already current head directly. Never overwrite package content. Reject
  incomplete bundles, unsupported dependencies, ambiguous origins or a
  changed source. Preview shows origin, target, old and proposed revisions,
  steps, required inputs and capabilities. No write, activation or dispatch.
* On separate confirmation recheck pinned file identity and bytes or catalog
  revision, destination absence or exact old head and active state. Use
  default catalog initialization only on authorized first import.
  Reuse workflowregister decisions, register_request_id and catalog.apply
  with Author, Import or Update and the original expected snapshot. Do not
  reconstruct overwrite intent from a later read. Reopen the receipt's exact
  key and compare content before changing selection. Preserve the previous
  runnable head on precommit failure. Resolve uncertain publication by
  request receipt and readback, block resubmission while unknown. Activation
  separately uses catalog.set_activation with its specific right and a
  checked current head, as in cmd/noko/catalog_activation_darwin.odin.
  Always set has_origin, has_expected and has_expected_active on this path.
* Run requires current active authority/ID/sequence, compiled revision,
  plan instance, exact parameters, dependency choices and grant. Recheck
  active even at equal sequence. Read and Source do not authorize agents.
  Confirm executable identity, workspace, private home, configured route,
  access, limits and launch once. Refuse missing, excess or unsupported
  grants before dispatch. No credential in argv. Use runhome.reserve and
  runhome.root for N and ROOT after preflight. Hand this **exact** command
  to the foreground owner below, with paired NOKO_CATALOG_CONFIG_FD and
  NOKO_CATALOG_STORE_FD for the pinned default directories.

      noko workflow run --store ROOT --run-id N --catalog-snapshot AUTHORITY/ID/SEQ [--param K=V ...] [--allow-dependency ID ...] [GRANT]

  Use only supported public, nonsecret operands. Preserve the grammar in
  runhost/parse_catalog.odin and parse.odin, including selector exclusions.
  cmd/noko/catalog_run_darwin.odin supplies begin, revalidate and release to
  runhost/catalog_host.odin. Hold catalog then runstore through creation,
  release once before execution. Keep checked close and quarantine. Neither
  name lookup via `noko run ID` nor `noko workflow catalog run` substitutes
  for this command. Never reuse a reserved number on a failed start.
* On the first matching committed journal offer Open Timeline for N. Retain
  Runs cancellation and Timeline's read-only committed fold. Reopen with
  `noko session show N` and `noko workflow status --store ROOT --run-id N`.
  Validate binding and receipts independently of output text or process
  status. A lost response after creation links back to N without another run.

## Instances with more than one execution

Use the existing app store under the pinned App directory, child
`instances`. Keep user and project scope distinct. These are the public
foreground and inspection controls, with I the actual identity, P the
selected profile, R the row revision and S the admission session.

    noko instance reload --store DIR --profile P --scope user --identity I --if-revision R --definition FILE
    noko instance run --store DIR --profile P --scope user --identity I --if-revision R --wait
    noko instance executions --store DIR --profile P --scope user --identity I --limit 100
    noko instance cancel --store DIR --profile P --scope user --identity I --if-revision R --session S
    noko workflow status --store DIR/run-S --run-id S

Keep these commands, ordinary Run and Reload, and web actions single-flight
for admission. The existing agent form appends the grant in INSTANCE_HELP_RUN.
No new public flag. Add **Run**, separately confirmed **Run concurrently**,
**Reload for future runs**, **Stop this session** and **Open Timeline** to
odin/appscreens/instances/{view,reader,store_darwin}.odin. Show the workflow,
scope, row revision, current plan digests, session and pinned version. The
new admission modes are local invocation choices in the foreground adapter
below. They neither edit a web plan nor change the existing Busy projection.

In odin/instanceexecution/decision.odin retain decide as the default. Factor
its common checks into a private rule with a policy parameter. Add a separate
checked entry in overlap.odin for the two explicit modes only. Populate
facts from the entire locked Key_View, never by clearing held. Use
odin/instances/execution_darwin.odin execution_transact and its existing
selection, history, global next session and compacted image. No second
execution ledger. In odin/cmd/noko/instance_execution_darwin.odin extend
decision_context, visit_reload, visit_run and visit_owned for the guarded
caller. Keep ordinary callers on their current decision.

* Bind root device/inode, profile, scope, identity, live birth, expected row,
  selected revision and both digests, including explicit absence. Row
  revision alone does not change on reload. For concurrent Run also compare
  the observed active session set and next session under the writer. Refuse
  retired, inconsistent, stale, exhausted or full projections. A concurrent
  request must explicitly acknowledge the other executions. Cap this path at
  three active sessions per binding to admit the two original runs
  plus the post-reload run. Keep all smaller applicable resource bounds.
  Plain admission still refuses **any** held reservation.
* Reload reads a private candidate using instances.read_selection. Pin
  exact bytes at preview and recheck at commit. Apply instance_agents_darwin.odin
  instance_apply_settings under the writer. Preserve first-selection birth
  equality, workflow identity, configuration and access checks. Reject
  unsupported settings by name. Validate the expected old selection before
  Select. Wait for no Starting reservation by returning Busy and requiring
  refresh while one exists. This preserves Start's current selection check.
  Running and Cancelling rows stay bound to their original copies. Replace
  only the selection atomically. Equal applied content is a no-op. A later
  run consumes the new plan revision and instance digest at the same R.
* Reserve under the same writer after reapplication, grant fit and a checked
  copy of selected bytes. Pin the expected next S before launch. Use the
  existing mkdir, Start, pinned_execute or instance_launch_execute, and
  Settle path. Keep the lock free during work. A race losing next S must
  never acquire the winner's stop right. Require confirmation of ownership
  from this child's successful reservation before associating S with the
  pending ticket. On failure before Start abandon only the caller's proven
  unjournaled reservation. Keep the monotone counter. Never release a
  possibly journaled session on timeout. Refuse destructive rebind across
  active rows. Preserve retirement handling, 4096 history bound and 100
  settled rows. Keep the five newest summary and add bounded history
  selection for older retained rows.
* Replace the new path's implicit runs[0] choice in reader.odin:399–415
  with a fenced reference per displayed execution. Compute removal safety
  across all active rows under the writer, even outside the visible page.
  Use visit_stop and pinned_cancel_checked with the original row revision,
  session and both selected digests. Refuse foreign, retired or unjournaled
  targets. Coalesce repeated desktop clicks while pending. Retain the CLI
  Signal repair of an accepted marker, first reason and Settled refusal.
  Explicit desktop Stop acknowledges a checked marker while the run owner
  holds the journal lock. Requested is provisional. On reconnect compare
  pinned_observe and the committed terminal receipt under the same target
  before settling an active projection. A completed winner remains completed. Keep unknown results
  indeterminate. A process that died before journal creation may leave a
  reservation. Release only with exclusive proof of its exited owner,
  exact reservation and definitive journal absence, otherwise retain and
  diagnose. Do not infer death from an unlocked journal alone.
* Extend odin/appscreens/timeline/{reader,store_darwin,view}.odin. The
  default branch still opens runs/N. For an instance, re-resolve the full
  nonretired key and session through the pinned instance view, open
  run-S relative to that store and verify the binding against the row.
  Reuse runstore.committed, the trace fold and output checks without taking
  the run owner lock. Include the tag and complete identity in cache keys,
  refreshes and follow state. Never fall through to the latest or same-number
  default run on failure. Cancellation remains with the issuing screen.

## Foreground child custody

The existing process paths have distinct powers.

| Path under odin | Retained responsibility |
| --- | --- |
| appservice/appservice.odin and webworkers/pool.odin | Joined app services and the separate serve self-check threads. Neither reaps a process. |
| workerhost/{cli,controller,child,sys}_darwin.odin and placementstore | `noko worker classify --root DIR --allow-native`, `inspect --root DIR`, `cancel --root DIR` and `resume --root DIR --allow-native` under the same command prefix. Real header jobs, controller lock, inherited lifetime lock, HELLO, durable go, acknowledged result, stop_and_reap and recover. Keep the existing retry policy confined to these jobs. |
| workerhost/lease_{cli,controller,peer}_darwin.odin | Enrolled remote-only placement, distinct bootstrap and operate grants, expiry and verified stop. Never use a saved service, app profile or CSRF token as a lease. |
| runhost/command_host_darwin.odin → commandrun/{run,guard}_darwin.odin | Authorized command steps use the existing process launcher, group guard, parent loss detection and waitpid. Keep `noko workflow run --store ROOT --run-id N --commands WD --authorize-launch FILE` separate. parse.odin selector_modes_ok rejects combining this selector with a catalog snapshot. |
| runhost/{execute,coordinator,launch_darwin}.odin | Journal claim, one-use dispatch, driver cancellation, join and confirmed receipts for actual durable workflows. Keep provider protocols in the existing adapter. |

Use **one bounded foreground invocation per admitted run**. This isolates
runhost's process-wide signal handling and keeps the hub available for Stop.
In odin/appscreens/settings/{reader,view,store_darwin}.odin distinguish
**Serve workers** (unchanged) from **Local workflow**. Workflows or Instances
can offer the exact reviewed pending choice to Settings using the same
one-use slot. Show target, limits, consent, state and run link. **Start local
workflow** consumes exactly the same confirmation as Run. **Stop** targets
only that job. No hidden queue, automatic consumption on pool start or new
persistent preference. Closing a prompt invalidates it. A pending choice
cannot be launched in both places.

In odin/cmd/noko-app/jobs_darwin.odin compose a bounded job table with
the owner and one appservice service with policy Never that polls all slots.
Put the production table and service constructor in odin/desktopjobs
so the offscreen hosts can use them without importing main. Keep the
same trusted sibling resolution and owner checks in every host.
Reuse its slots across jobs without consuming another service. Use one
stable slot per admitted child, at most three at once. Refuse excess before
reservation. Reuse the checked
image, inherited lock and exact wait primitives of workerhost/sys_darwin.odin
by factoring only the needed low-level operations into
odin/workerhost/process_darwin.odin. Preserve the classifier's empty
environment, fd layout and limits. Resolve only the trusted installed
sibling noko, verify its pinned file identity and installation ownership
before launch, refuse missing, writable by others, replaced or incompatible
images. No PATH search, shell, user-supplied worker image or detached work.

Use the normal command vectors above. In odin/cmd/noko/main.odin and new
desktop_job_darwin.odin add one private parent adapter, entered only by
`noko __desktop-job` followed by the exact tail after `noko` shown above.
Allow only catalog run and instance run/reload. This separation is needed
because normal instance argv cannot carry a reviewed selection or authorize
overlap, and concurrent native signal handlers cannot share the UI process.
Reuse workerhost's bounded framing. Send Launch once. Catalog Run and
Reload have one admission reply. Instance Run in either mode uses the
two barriers below. EOF requests stop. Later observations come from stores.
Parse with the original
parsers, reject trailing or conflicting inputs before opening a target.
Pass a fixed, versioned, bounded launch record over an inherited private
socket pair on fd 3, with the slot lock on 4 and catalog FDs on 5 and 6
only for catalog Run. Keep the launch record off disk. It carries owner and
ticket generation, random one-use nonce, operation/mode, pinned target facts
above, digest of the ordered argv and grant, deadline and slot identity.
Require exact framing, peer UID and parent identity, pinned app root, current
ready incarnation and matching inherited slot lock. A manual invocation,
truncation, mismatched argv or absent descriptor fails closed. This adapter
can only narrow the normal local caller's rights. It does not mint grants.
Use an allowlist of descriptors, HOME and required explicit configuration.
Close inherited ends on further exec. Keep private data off stdout and
drain bounded child output concurrently, discarding raw diagnostics.

1. Acquire the private slot lifetime flock before spawn and pass its open
   description to the child as in workerhost/controller_darwin.odin. Parent
   drops its duplicate after handoff without unlocking. Pin the slot file
   across generations. Before releasing the child to work persist a bounded
   Intent in a separate atomically replaced slot record. Include generation,
   ticket, target, expected N or S where relevant and operation digest.
   Exclude grants and payloads. Only the elected parent's job service
   writes this record. Serialize transitions per slot in that service,
   including cancellation and retirement. Pollers and UI only submit
   events. The child never opens the record or inherits a directory for it.
   For every transition verify the expected previous phase and generation,
   encode the entire successor retaining prior binding fields, write a
   fresh private temporary file relative to the pinned run directory,
   sync and check close, rename over the checked entry and sync the
   directory before acknowledging. A failed or uncertain operation blocks
   the slot. Never roll back by overwriting it with cached state.
   A single send of the launch record commits the local choice. No resend
   after interruption. The child checks owner and cancellation immediately
   before admission, including inside catalog revalidation and the instance
   transaction. In catalog_run_begin_as pass the preview Digest_Pair and
   bound callback, then repeat the owner check at revalidate. In visit_run
   check next S on both desktop modes. For reload confirm by
   reading back the selection, with no run reservation. No grant is
   inferred from a report.
2. **Instance Run barriers on fd 3.** Follow the durable go precedent in
   workerhost/controller_darwin.odin. Every frame checks direction, phase,
   incarnation, slot generation, ticket, nonce, operation digest and exact
   binding (root pin, profile, scope, identity, birth, R, selection revision,
   both digests and S). Each phase occurs once under the original monotonic
   deadline. No other reader consumes the socket during admission.

   * Child → Prepare → parent → PreparedAck → child. At the end of
     visit_run with the instance writer held, after all checks and the
     source copy, send the proposed Reserve record. Parent compares with
     Intent, persists Prepared and only then sends PreparedAck. This
     handler uses only the slot and cached intent, never waits for a
     store, hub, profile observer or another job. Use bounded nonblocking
     socket IO and continue servicing other slots. Recheck liveness and
     cancellation before returning Reserve. On failure set a refusal and
     return no change. This is before db_apply, compaction and publish_db
     (instances/execution_darwin.odin:153–190). Prepared proves no ownership.
   * Child → Reserved → parent → StartAck → child. Only after a real
     Reserve and successful return of the writing transact in run_instance
     (cmd/noko/instance_execution_darwin.odin:411–425), with writer
     released, send Reserved for that record and **wait before mkdir**.
     Parent accepts only the matching Prepared successor, persists Confirmed
     from this child's report, then checks still live and uncancelled
     before sending StartAck. On acknowledged confirmation recheck live
     authority before mkdir and again inside visit_owned before Start.
     Preserve the existing ownership and selection checks. Neither public
     CLI execution nor reload enters these barriers.
   * EOF, timeout, stale or unexpected frame, failed sync, lost ack or
     cancellation closes the exchange without advancing past that barrier.
     Never retry a frame. After possible publication and before StartAck
     exit without Start, abandonment or signal. Only durable Confirmed
     plus matching store facts can authorize automatic recovery. A parent
     that receives Reserved after cancellation may record it for recovery
     but must withhold StartAck. After StartAck the child's existing
     pre-journal failure path still requires definite absence. For a dead
     child also require proven exit and exclusive lifetime lock before
     reconciling under the instance writer. Match the entire reservation
     and journal, preserving any committed winner. A Prepared-only cut
     can match another writer's identical S even after successful readback.
     Leave it indeterminate with ordinary exact-session inspection only.
     Likewise never infer ownership from N on a failed catalog create.

   Treat a torn or missing required record as blocked. Keep unconfirmed
   targets fenced across restarts. At startup scan all three slots before
   accepting launches. Match unresolved intents by target across slots,
   including when the new selection generation differs. Clear by exact
   reconciliation only. A successor must acquire the lifetime lock before
   writing, validate the complete record and re-sync the file and directory
   before relying on a rename that might have preceded a crash. Never
   promote Prepared from an observation or delayed frame.
   Do not free a slot until both the exit and record disposition are known.
3. Poll cancellation, EOF and deadlines through the existing runhost Platform
   stop hooks and launch guard. Before admission this refuses. Afterwards
   request cooperative stop, drain drivers and publish the actual journal
   winner. On explicit Stop use the existing exact cancellation path once
   journaled. Never signal a number read from storage. Grace, termination
   and final bounded reap apply only to an owned, still unreaped child.
   The slot owner waits for the exact PID and validates exit status. Ignore
   reports with a mismatched owner, slot generation, nonce, target or phase.
   A child exit alone cannot complete a workflow.
4. After parent death EOF closes admission in the child. It drains and exits
   within the imposed execution and cleanup bounds. A replacement checks
   each inherited lifetime lock before reuse. A held lock blocks takeover
   of that work. Once released, reconcile intent with the existing journal,
   receipt and instance history. Never restart an unconfirmed invocation,
   accept its late message or synthesize success. Report interrupted or
   ambiguous effects for existing explicit recovery. A replacement cannot
   waitpid an orphan. Check OS-observed exit separately from lifetime release
   and parent-owned reaps. Never claim an orphan was reaped by the successor.
5. On quit unpublish readiness, refuse new work, abandon queued clicks with
   feedback, signal and wake owners, drain, reap and join before freeing.
   Use checked poly-data startup, immediate nil checks, a mutex for multi-field
   state, checked allocation before transfer, one allocator per owner and
   explicit lifetimes through thread.destroy. Unwind partial starts. Restore
   callback context and retain foreign data through the last call. Do not
   hold the hub or store mutex while waiting for shutdown or a join.
   The bounded PreparedAck exchange above is the only admission wait
   under the instance writer. Preserve STOP_MS and the current
   nonzero, retain-on-unconfirmed-join path, including owner lock until exit.
   Release matching records and lock last on clean shutdown.

## Parallel ownership and integration order

Freeze the stamp, typed job choice, tagged run reference, admission and
terminal outcomes first. Paths here and above are proposed implementation
sites, not changes made in this design.

| Owner | Exclusive edits and handoff |
| --- | --- |
| Shell | cmd/noko-app/main_darwin.odin, appservice/owner_darwin.odin, appmodel, appshell including Desk, desktoplaunch and profile switch invalidation in appscreens/settings/store_darwin.odin. Own activation, shared choice metadata and the borrowed Env interface. |
| Catalog | appscreens/flows, workflowregister/local, cmd/noko/workflow_register_darwin.odin and catalog_run_darwin.odin. Supply frozen choice, checked selection and readback. |
| Instance | instanceexecution including local, instances, cmd/noko/instance_{execution,agents}_darwin.odin and appscreens/instances. Supply guarded visitors, read-only fit, both barrier call sites and exact session observations. |
| Process | cmd/noko-app/jobs_darwin.odin, cmd/noko/{main,desktop_job_darwin}.odin, workerhost process primitives and new appscreens/settings/local_job_darwin.odin plus reader and view. Own the only child launcher and any necessary runhost stop-hook plumbing. Settings store calls this through the shell owner's single wiring edit. |
| Observation | appscreens/timeline and runs. Reuse the shell reference and instance observation. Keep Timeline read-only. |
| Integration | Compose the above through main with the shell owner. Own cross-screen fixtures and public text. Do not modify workflow, scheduling or validation tools. |

Process owns desktopjobs, the runhost preflight extraction, slot writer and barrier
protocol. Keep the private launch record codec and slot checks shared in
odin/workerhost/desktop_job_darwin.odin. No screen, appmodel, CLI parser or
vendor dependency enters the pure policies. Do not import one executable
from another. Use the existing app registrations. Exercise absent handles
before joining the independent branches, then join catalog and instance
against the same process owner before the combined tests.

Update README.md and ODIN-MIGRATION.md with the actual window actions,
required companion installation, profile and default HOME scope, local
versus served workers, full-access warning, exact cancellation, pending
versus settled states and recovery limits. Correct the stale literal-only
description in odin/guides/text/instance.md. Cross-link run.md, workflow.md
and worker.md in that directory to the public commands above. Explain that
the private adapter grants nothing and is outside discovery. Keep existing
CLI help, examples, operation IDs, disabled routes and source inventories.
Document boundaries and shutdown order in ODIN-PACKAGES.md.

## Offline acceptance, still open

Extend existing offscreen drivers through their production Source, Desk,
hub and supervisor seams. Keep real coordinator-built app composition and
CLI child paths. Use private 0700 HOME, configuration, stores, synthetic
grants, configured fixture values, offline executables and loopback only.
Resolve scratch before HOME isolation per AGENTS.md. No real profile,
provider, visible desktop or production bypass. Synchronize on observed
events and bounded barriers. Count fixture starts, dispatch commits,
terminal receipts, process exits and joins independently.

For the new cases extend tests/app_workflows/driver/main.odin and
tests/app_instances/driver/main.odin with a live offscreen mode. Use
app_shell/kit.session_run with production sources, runtime and a single
shell model consumer. Follow the shell_create pattern in the instance
driver's profile_create.odin and the Workflows click helper. Drive
shell_turn and presentation through the offscreen frame before each
pointer action. Supply a driver-owned Desk.user script of expected
choose_file purposes, folder calls and panel requests, returning owned
answers or cancellation. Fail on missing, extra or reordered prompts.
Inspect review rows and panel content before responding. Never inject an
approved ticket, synthetic access projection or store result. The existing
Workflows pixels mode has no live worker and cannot demonstrate launch.

1. **tests/app_shell/check.py and tests/web_settings/journey.py.** Race two
   no-argument launches at lock and publication. Observe one supervisor,
   one desk and one acknowledged activation of a hidden window. Kill only
   the fixture owner and race two replacements. Exactly one recovers.
   Deliver an old captured Open and held mutation, then a fresh Open.
   Require zero stale effects and one fresh activation. Repeat through
   switch, deletion and recreation with colliding IDs, occupied HTTP port,
   unsafe paths, symlink, substituted lock, damaged message, expiry and
   shutdown during acknowledgement. Check no unintended deletion, window,
   secret or late paint. Retain independent serve conflict and environment
   client cases.
2. **tests/app_workflows/check.py and tests/app_runs.** Seed a source with
   `noko workflow register FILE` and verify `noko workflow list`. In the
   window preview a different local file and a stored revision, import each,
   reopen and compare list, graph, detail and bytes. Launch from the selected
   copy, inspect the actual journal and Timeline, cancel a held run and
   reopen independently. Compare with direct explicit-snapshot launch in a
   separate store. Include a supported fanout plan. Change source, asset,
   parameter, grant, head or root between preview and commit. Deactivate
   with `noko workflow deactivate ID` at unchanged sequence. Require stale
   refusal, no dispatch and no losing write. Reactivate with
   `noko workflow activate ID`. Reject damaged replacement and launch the
   prior version again. Cut before commit, after publication and at release,
   lose the reply and check exactly one receipt or a visible unresolved state.
   Seed a parameterized head through catalog.apply with Change_Item.inputs
   as in catalog/durable_darwin_test.odin. Start from failed empty detail,
   resupply the exact binding and dependency through Desk and compare the
   pinned run against direct argv. Cover omission, explicit empty, embedded
   equals, duplicate, different value, surplus permission and each input
   bound and its successor. Cancel both definition pickers and substitute
   a link or changed bytes after selection. Require no unauthorized write.
3. **tests/app_instances/gate.py, tests/instance_execution/check.py,
   tests/instance_agents and tests/web_actions/http.py.** Create with
   `noko instance create --store DIR --profile P --scope user --identity I --workflow W --definition FILE --display-name Nightly --if-revision 0`.
   Select the birth definition. Hold A and B on the same I at digest d
   using isolated fixture workspaces. Check ordinary Busy and web 409 on
   their respective active paths. Reject stale reload, then publish e
   while both run. Confirm C uses e. Select A after C is newest, stop A
   twice, drain, complete B and C, restart and compare executions, status
   and Timeline. Require one terminal per session with A cancelled and B
   complete on d. Test foreign same-number default and profile, wrong
   revision, exhausted capacity, concurrent reload, Starting, removed birth
   and damaged receipt. Verify neighbour bytes. In separate delayed trials
   commit completion before Stop and accept Stop before last work settles.
   Delay the reply through reconnect. Compare the displayed winner to
   durable evidence and ensure no newer process was signalled.
   Across cases 2 and 3 use private provider and model stores with generated
   custom names and the offline executables of tests/instance_agents.
   Exercise both grant forms and both instance modes. Compare displayed
   default, stated and patched agentAccess rows to the compiled plan and
   observed fixture arguments. Check legacy reopen separately. Withhold
   consent, remove a Desk callback, change profile, model revision, WD,
   H or EXE after review, conflict with a node setting, and include an
   unsupported level on a nondefault route. For preflight refusals assert
   unchanged counters, no new directory, child, journal or fixture start.
4. **tests/local_web/workers.py, tests/app_instances/gate.py and
   tests/worker_placement/check.py.** For `noko serve --port 0 --profile team`
   set NOKO_WORKERS_PROFILE and NOKO_WORKERS_WRITE_PROFILE to team.
   Exercise Settings read, enable three, start, repeat, live edit refusal,
   stop to zero and restart. Keep result 6, disabled, read-only, stale
   publication, CSRF, timeout and wrong-profile cases. Separately run the
   existing header commands with one synthetic header, missing native
   consent, held lifetime lock, takeover, cancel and stale result. Keep
   leased peer loss and no local fallback. These do not count as a
   supervised workflow.
5. **New tests/app_instances/desktop_jobs.py through the same offscreen
   driver.** Offer one reviewed workflow, start it from Settings, race Run
   against Start, observe one real child and one fixture effect. Stop,
   confirm exact wait status, lifetime release and journal. Deny absent
   consent, forged private entry, swapped image, changed selection and
   duplicate ticket. Kill only the app parent before release, between
   Reserve and confirmation, after dispatch and after terminal publication.
   Hold the real child across replacement, then release it. Require blocked
   slot reuse while alive, independent exit observation, reconciliation
   without another dispatch and rejection of delayed prior-generation
   reports after fresh admission. Cover broken pipe, full output, failed
   spawn, allocation, sync, close, deadline, partial startup and uncertain
   join. No self-check sum, fake winning receipt or whole-group kill
   substitutes for parent loss.
   Use test-build observation barriers at Prepare, both sides of each
   record sync and ack, return from publish_db, mkdir and Start. Stall
   the parent independently at each ack while polling and requesting
   Stop. Inspect the private slot and reopened instance image. Require
   only parent writes, no Reserve before durable Prepared and no mkdir,
   Start or dispatch before durable Confirmed and matching StartAck.
   Cut either process at each boundary, inject wrong-phase frames and
   lose each ack. After Prepared but before Reserve kill the child and
   let an independent ordinary CLI writer win identical S. Recovery
   must leave its row and journal untouched. Contrast confirmed exit
   before mkdir with definitive absence against ambiguous journal IO.
   Observe the former's exact abandonment and the latter's retained row.

Retain all existing gates including verify:app-shell, verify:app-workflows,
verify:app-instances, verify:app-runs, verify:app-topics,
verify:workflow-register, verify:catalog-durable, verify:run-defaults,
verify:workflow-instances, verify:instance-agents, verify:web-instance-actions,
verify:web-settings, verify:environment-live, verify:worker-settings,
verify:worker-placement, verify:command-steps and verify:completion-journeys.
Keep package isolation, safety, mode, discovery, guide, mutation, negative
control, proof, replay and full integration gates. Do not edit existing
expectations to accept a new path. Coordinator evidence must identify
the exact reviewed commit, executable hashes and modes, case, synthetic
inputs, command or UI event order, pre/post and reopened state, refusals,
redacted output, complete log path and final exit per process including
expected signals. Partial logs, timeouts or missing exits are open.
Installed-client, focus and physical clean-machine evidence stays separate.

## Formal handoff

Before implementation the formal owner should model election, activation
and stale generation rejection through crash and switch, the opt-in
multi-session decision with three sessions and two selections, and child
handoff, stop, lifetime and recovery cuts. Require unique owner, no action
on denied or expired authority, immutable admitted bytes, no cross-session
cancel, one terminal winner, no second issue on lost acknowledgement and
no reuse before proven stop. Include exhaustion, late report and broken
publication witnesses and negative controls. Model the sole slot writer,
Prepared before Reserve, Confirmed before StartAck and Start, competing
identical S and loss of either ack. Require consent for the exact compiled
access rows, inputs and grant, with zero issues on any mismatch. Include
mutations skipping each persistence barrier and substituting a reviewed
route or level. Replay through the production
decisions. Retain the existing single-flight decision and its witnesses.
Reuse existing fence, register, activation, runhome, catalog durable,
runstate, placement and webworker contracts within their actual scopes.
Prove any new counter, slot, capacity or identity arithmetic and the
noninterference of replacing one selection with respect to admitted rows.
OS locks, physical process exit and installed behavior still need operation
evidence. No proof, model, compilation, test, release or acceptance result
is asserted here.
