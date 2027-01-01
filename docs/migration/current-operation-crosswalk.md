# Current operation crosswalk

Status on 2027-01-01 at integration checkpoint `c5fb2978e486b308ba04022595b0c5e913a2ae16`.
Historical references use the pre-removal Rust tree
`a5e62e1aa6e2420f1a24de437dcba95ebf516340`. The migration [README's operator
surface and gaps](README.md#operator-surface-at-the-historical-checkpoint)
describe `14d2441`. All **2,315 historical comparisons remain open**.
The tests below define the intended acceptance. See the [scoped integration
observations](native-integration-observations.md#named-dispatch-and-darwin-test-isolation-2027-01-01)
for results already recorded.

## Local Work and the catalog listener

[Service row 63](service.tsv#L63) tracks the original listener composition
in `impl-plans/active/p6-server-http-graphql.md:903`. The current local
successor is **Topics → Local Work** in the Darwin app. An eligible local
owner can Start, answer a suspension, then **Request successor** and approve
the pinned continuation once. The app mounts its own composed Work host.
Ordinary catalog serving still passes a nil Work host. The literal listener
comparison stays open, and HTTP dispatch has no Work ingress authority.
[Historical listener comparison](parity-service.md#L315)
· [App composition](../../odin/cmd/noko-app/main_darwin.odin#L180)
· [Work owner](../../odin/appscreens/topics/work_owner_darwin.odin#L187)
· [Listener](../../odin/cmd/noko/catalog_serve_darwin.odin#L352)

Acceptance uses the offscreen Local Work journey to reopen the suspension,
race approvals, verify one successor and one result, refuse takeover while
stop is unproven, and reject late predecessor output. Keep the separate
human rerun control and joined shutdown.
[Work consumer](../../tests/catalog_lifecycle/native_work.py#L233)

## Mixed Gather through workflow serve

[Service row 111](service.tsv#L111) tracks
`impl-plans/active/p6-plugin-host-catalog.md:1162`, which separates fresh
Gather from separately authorized mixed-route recovery. The bounded
loopback successor accepts an explicit file plan, a repeatable local
command and a pinned child workflow with a nonrepeatable JSON plugin.
The fixture supplies both grants and sends the bearer-bound
`launchWorkflow` mutation once.

```sh
noko workflow serve --launch N --store ROOT --once --mixed-gather --commands WORK --plugins WORK --workflows DEFS --authorize-launch FILE
```

Inspect a lost reply with `noko workflow status --store ROOT --run-id N`.
The local owner can use
`noko workflow resume --store ROOT --run-id N --commands WORK --plugins WORK --authorize-launch`
to resume eligible work using the saved child definition. The scope is this
mixed route. Broader external fanout remains open.
[Historical recovery comparison](parity-service.md#L326)
· [Launch grammar and preparation](../../odin/cmd/noko/launch_serve_darwin.odin#L70)

Acceptance keeps ordinary completion in both orders, missing-grant refusal
and stop separate from driver interruption. After the driver loses the
reply, preserve the accepted child, retry only the settled local command,
reject stale delivery, and verify one ordered Gather on reopen. Uncertain
stop must preserve custody and prevent replacement.
[Gather consumer](../../tests/gather_service/check.py#L331)
· [Ordinary and driver cases](../../tests/gather_service/check.py#L509)

## Inbound filesystem S3

The historical S3 pipeline in
`crates/plugins/s3/app/tests/pipeline.rs:195–243` receives signed inbound
requests. The Darwin counterpart is
`noko storage s3 serve --dir-fd D --grant-fd G --signing-fd S`.
The launcher supplies three distinct inherited descriptors for the private
directory, live grant and signing pipe. The listener serves scoped signed
PUT, GET, HEAD, DELETE and paged listing on ephemeral loopback. Outbound
`noko storage s3` has its own dispatcher and evidence. Upstream forwarding
and SMB remain outside the filesystem mount.
[Historical I17](parity-integrations.md#L167)
· [Serve dispatch](../../odin/cmd/noko/main.odin#L702)
· [Descriptor and listener boundary](../../odin/cmd/noko/storage_s3_serve_darwin.odin#L21)

Acceptance uses the ordinary CLI and sibling storage worker for signed CRUD,
pagination, denial and reopen. Check stale mount access, scope, tampering,
escape and limits. In separate observed-worker cuts, revoke or interrupt at
publication and require exact old or new bytes on reopen, no late success
and joined workers. Keep outbound client checks independent.
[Mount consumer](../../tests/storage_s3_mount/run.py#L298)

## Native Workflows authoring and Settings connections

[Deferred rows 49–50](deferred.tsv#L49) track S9 editor generation and
desktop model selection. The pinned
`testdata/audit/traceability/vemna-inventory-reconcile.toml:104` and
`testdata/audit/traceability/web-desktop.toml:95` record them as deferred.
In **Workflows → Author**, select and approve a
configured model, generate a draft, then edit and save a new source or a
guarded revision of an editable copy. This bounded native operation
preserves the model-selection and revision outcomes. Acceptance checks one
selected fixture model, exact saved bytes, a stale save preserving the
winner, and zero further starts on revoked selection. The publication-cut
test separately checks uncertain copy creation and inspection.
[Historical A1–A2](parity-clients.md#L81)
· [Authoring source](../../odin/appscreens/flows/author_darwin.odin#L203)
· [Authoring journey](../../tests/native_authoring/journey.py#L208)
· [Publication cut](../../tests/native_authoring/journey.py#L312)

[Deferred rows 53–59](deferred.tsv#L53) cover device start, poll and cancel,
passkey login, and direct and saved remote-peer management and selection.
The pinned `testdata/audit/traceability/web-desktop.toml:25–55,125–145`
records the Phase 8 deferrals.
Use the native **Settings** connections screen. The app mounts Device and
Passkey enrollment alongside direct status, save, list, show, use, selected
status and removal. Acceptance uses mounted Settings with two fixture
peers and a simulated authenticator. Check late device approval after
cancel, retired passkey callbacks, selected peer identity despite colliding
run IDs, and refusal without replacing the prior binding. Physical
authentication and installed interaction need separate evidence.
[Historical F1–F3 and R1](parity-clients.md#L117)
· [App mount](../../odin/cmd/noko-app/main_darwin.odin#L215)
· [Connections source](../../odin/appscreens/settings/connections_darwin.odin#L290)
· [Mounted Settings gate](../../tests/native_completion/check.sh#L45)

The separate browser login-options request containing `deviceID` still
returns 503. Keep the exact `device_passkey_binding` comparison open.
[Browser refusal](../../tests/web_auth_accounts/e2e.py#L193)

## Provider registration spelling

[CLI difference row 59](cli-differences.tsv#L59) retains the old
`noko provider save ID --driver DRIVER [options]` from `src/cli/mod.rs:409`.
The Rust handler built and saved a whole row
(`src/commands/catalog.rs:247–257`). The historical discrepancy table
points to add and update, and its later dispatch note also records replace.
Use `add` to create, `update` to patch supplied fields, and `replace`
to rewrite an existing private registration at the expected revision.

```sh
noko provider add --id ID --driver DRIVER --expected-revision N
noko provider update ID --custom-model MODEL --expected-revision N
noko provider replace ID --driver DRIVER --expected-revision N
```

Replace clears omitted custom models, environment reference and label.
The literal `save` leaf remains unsupported with exit 2 and
`noko: error: usage (see noko provider --help)`. GraphQL save is a
separate interface. Historical kind and endpoint overrides have no
equivalent in this replacement. Acceptance compares patch and replacement
after reopen, checks a stale writer and unchanged sibling and other actor,
and requires byte-identical storage after refusal.
[Historical spelling and dispatch note](noko-p3-ledger-discrepancies.md#L37)
· [Provider CLI](../../odin/cmd/noko/providers_cli_darwin.odin#L21)
· [Replacement consumer](../../tests/providers/replace.py#L146)

## Google Service discovery and operations

The historical I19–I21 audit separates project and API reads, quota and
enablement, and admin operations. The pinned Google Service plugin includes
a loopback read witness in
`crates/plugins/google-service/read/src/service_state/tests.rs:51–60`
and a single-send and replay witness in
`crates/plugins/google-service/admin/src/http.rs:174–214`.
The audit's missing-handler observation predates
the registered Google Service Connector. Use
`noko connector google-service --help` for discovery. A scoped read uses
`noko connector google-service projects.list --account ACCOUNT --grant projects.list`.
`services.list` takes the numeric project operand and returns enabled
services. A change uses an exact operation grant and scoped account, then
the reviewed intent for apply or status. Sign-in and live account access
need separate authorization and evidence.
[Historical I19–I21](parity-integrations.md#L180)
· [Registered handler](../../odin/cmd/noko/connector_routes_darwin.odin#L56)
· [Read and mutation dispatch](../../odin/cmd/noko/connector_routes_darwin.odin#L207)

Acceptance compares the exact 22-operation help inventory, project and
enabled-service paging, and the fixture transcripts for the distinct read,
write, delete/restore and billing rights, including IAM testing and key
lifecycle. Require wrong-grant and missing-account refusals, one confirmed
change and explicit outcome reconciliation after a lost reply. The local
fixtures require no live account.
[Google Service consumer](../../tests/google_service/check.py#L35)
· [Discovery and paging](../../tests/google_service/check.py#L250)
· [Scoped calls](../../tests/google_service/check.py#L300)
· [Public help and refusal checks](../../tests/google_service/check.py#L400)

## Named workflow run repairs

**Explicit JSON.** The historical workflow alias delegated to run, whose
JSON envelope carried two string session IDs, status, `rootOutput` and
`output` (`src/commands/workflow.rs:24–26`,
`src/commands/run/execute.rs:706–723`). Its canonical plugin test expected
an object with numeric 42. Use `noko run ID --output json` or
`noko workflow run ID --output json` for a local user or installed package
workflow. The alias and lazy standalone fallback share one retention exit
after the priority routes. The reply follows terminal receipt confirmation.
The supported sinks are an authored final literal (string) and the exact
two-step authored literal-to-pass object. A confirmed failure, cancellation
or timeout returns null output. Bare named run keeps its default reply.
The historical arbitrary accepted-output traversal and linked custom
plugin case still need separate evidence.
[Dispatch](../../odin/cmd/noko/main.odin#L596)
· [Reply confirmation](../../odin/runhost/named_confirmation_darwin.odin#L69)

Acceptance registers the same `fixture` in two fresh homes and compares
both spellings. Require one start and journal per run, matching string IDs,
`completed` status and identical typed objects with numeric 42 and nested
booleans and null. A JSON-looking literal must stay text. Closed stdout
must return exit 1 without relaunch. Reopen with
`noko session list --output json`, `noko session latest --output json`,
`noko session show 1 --output json` and
`noko workflow status --store STORE --run-id 1` using the returned store.
Compare terminal state and the original sink size and digest without
disclosing payload in metadata. `noko session resume 1` must preserve the
same terminal run.
[Named reply fixtures](../../tests/run_defaults/cli_check.py#L205)
· [Direct-run acceptance](../../tests/direct_run/acceptance.py#L879)

**Grant refusal before reservation.** Earlier Odin named runs consumed
numbers on invalid grant paths. Current user and package paths refuse a
missing required grant, a malformed relative work directory, a denied
absolute path, and a surplus grant on an agent-free workflow before
reservation. The fixture uses
`noko run ID --authorize-launch --claude EXECUTABLE --workdir WORK --home AGENT_HOME`.
Use the matching flags with the explicit JSON alias. A valid grant still
requires the pinned selection to match after reopening. Late denial after
a real reservation may leave `not_recorded`, with that number retained.
[Historical and focused results](native-integration-observations.md#named-launch-grant-preflight)
· [User preflight](../../odin/cmd/noko/default_run_darwin.odin#L206)
· [Package checks and reservation](../../odin/cmd/noko/default_run_darwin.odin#L338)

Acceptance uses both spellings and origins. Require exit 2 for malformed
arguments, exit 1 for missing or denied permission, no starting notice,
no child and unchanged ordinal and history on early refusal. A valid first
launch must use number 1. Keep reopen races, genuine interruptions and
late-denial cases separate.
[Grant fixture and cases](../../tests/run_defaults/cli_check.py#L1425)
· [Interrupted reservations](../../tests/run_defaults/cli_check.py#L536)

## Pending acceptance

The coordinator owns the private offline `verify:operation-check`,
`verify:completion-journeys` and the four ordinary completion scopes
(desktop, productivity, social and services), final browser source
inventory, and remaining integration, formal, replay, mutation and review
gates. Desktop custody, installed delivery, Wrike and formal readiness have
separate evidence. Physical authentication, live providers, visible UI
and optimized release verification are outside offline acceptance. Keep
the checked revision, executable identities, final exit status and
complete log for each run.
