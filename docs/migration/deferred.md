# Recover the postponed application work

[Assignments](deferred.tsv) cover every deferred_phase8 ID from the Rust
ledger. Each row names a primary acceptance journey. All journeys are open.
A package, binary, renderer or route name in that ledger identifies the old
evidence. The unit of delivery is a successful operator action plus a failure
case through the installed client. Preserve the evidence with the tested
revision, fixture, process exit and resulting durable state.

Use one profile owner and one typed service in Noko. CLI and Emaki clients
consume snapshots and submit commands carrying the expected revision. A
local client needs no HTTP listener. The optional GraphQL host adapts the
same command policy to authorized remote callers. Generate discovery and
schema data from that operation table. Retire Swift source generation,
parallel control servers and the separate web view shell.

| Journey | Depends on | Acceptance test |
| --- | --- | --- |
| profile | R2 | Bootstrap a clean profile, change settings and reopen. Snapshot permitted environment inputs per launch. An invalid profile or stale write leaves the previous selection intact. |
| control | profile | Race two launches for a profile. The second CLI or window attaches to one owner. Kill that owner, recover once and reject a command from its old session. |
| catalog | control, R1 | Discover, preview and install a pinned workflow from local and catalog fixtures. A failed import leaves the previous revision runnable. Compare list and detail after restart. |
| lifecycle | catalog, R2–R3 | Reload while two executions overlap. Cancel one by its exact identity. Drain it, reopen the timeline and show the other finished on its original revision. Repeated cancellation has no new effect. |
| supervision | lifecycle | Read and change worker settings, start, stop and reap a worker. Simulate parent loss and a stale child report. Prove there is one owner and no duplicate dispatch. |
| service | control, R6 | Start an explicit loopback listener, open the console, enumerate operations and compare local and GraphQL results. A denied action and port conflict leave local control usable. |
| authoring | catalog, R4 | Select a permitted model, generate a draft, validate it and save a revision. Reject an unavailable provider and a conflicting edit before any launch. |
| bots | R5 | List real bot tasks, select a bot and follow a task to its receipt. Removing access during refresh clears the previous detail. |
| operations | lifecycle, R6 | Inspect available operations, execute a fixture and page its logs after reconnect. A duplicate request has one receipt. Redacted secrets stay absent from all pages. |
| device | service | Start a simulated device challenge, poll, cancel and deliver late approval. Only a new, unexpired challenge can establish the session. |
| passkey | service | Use a test authenticator to sign in. Reject a repeated challenge and a mismatched origin. Cancellation leaves the prior profile unchanged. |
| remote | device, passkey, R7 | Connect directly and through a saved selection. Switch between two servers with overlapping IDs. Revoke one, discard its pending responses and verify no local execution fallback. |
| shell | control, lifecycle | Activate from the macOS menu, inspect and cancel a real run, close and reopen the window, then quit. Verify focus, Japanese input, display changes and drained resources. |
| bundle | all preceding journeys | Install on a clean Mac, exercise CLI, menu and optional browser independently, then restore a previous build against an isolated profile. Verify launch without developer tools. |

The authoring journey stays open.
[Workflow drafts](noko-workflow-draft.md) adds describe, check, edit and save
over HTTP, refuses an existing source before any launch and lets a request name
a model. A model catalog in the client, saving a revision of an existing source
and evidence from an installed client are missing. Its checks have not run yet.

Riela's design-instance-reload-run-cli.md and design-instance-cancel.md
separate instance discovery from selection of a running execution. Keep
that distinction. A profile selects a service, an instance selects a
workflow binding, and a run ID selects an execution. A reload publishes
a new revision for future runs. Neither a profile change nor a reload
implicitly redirects cancellation to the latest run. Test the busy
terminal case from qa-instance-cancel-post-merge.md with a delayed driver
and a completion racing cancellation. The durable terminal decision wins
and the UI must display it after reconnect.
