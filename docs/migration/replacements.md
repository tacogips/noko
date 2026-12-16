# Reassessing historical exclusions

[Assignments](replacements.tsv) gives every historical exclusion outside
[Phase 8](deferred.md) one primary review gate. Treat each row as open.
A gate is a minimum scenario. A mixed reference also needs tests from
the other affected gates. Keep a link to the exact ID in the review,
the new operation and its consuming interface, the passing fixture and
the reviewer decision. A retired implementation detail needs a reason and
evidence that its observable obligations are covered elsewhere.

## Decisions from the design and plan review

* D25 lets Noko supersede Riela interfaces. D38 limits each instance to
  one human-facing MainBot. Map multiple bots to topics and delegated
  work under that bot. A topic has a stable ID and its own timeline,
  grants and retrieval scope. A board entry is a projection. Moving a
  card must never transfer authority or restart a job.
* Riela's completed ask-02-store-tools and ask-03-turn-engine plans use
  conditional decisions, runner heartbeats and cancellation. Replace
  process-local task ownership with a durable attempt and lease from R2.
  Commit approval against the exact proposal, input digest, target revision
  and grant. After a crash with an unknown external effect, require
  reconciliation before retry. A read-only tool descriptor cannot approve
  a write. Apply this to editor proposals from ask-06-workflow-authoring.
* bots-08-pairing-server and bots-18-pairing-surfaces separate enrollment
  from use. Separate human profiles, service credentials and short-lived
  worker leases. A profile switch invalidates the previous view generation.
  A paired client gains no worker privileges. See the device, passkey and
  remote journeys for the interactive sequence.
* D39 makes a stored revision the execution input. One compiler serves
  editor preview, local execution and service submission. Keep immutable
  operation receipts separate from rebuildable projections. Discard
  Swift shims, prior database layouts, CLI aliases and browser bridges.
  Preserve the operation even when its old transport disappears.

## Acceptance gates

| Gate | Prerequisite | Minimum end-to-end check |
|---|---|---|
| storage | R2 | Reopen after a torn transaction. Read the last committed revision. Reject invalid XML and over-limit input before changing stored state. |
| workflow | R1–R3 | Edit, validate, publish and launch a fanout fixture from the catalog. Reload during execution. Old and new runs retain distinct pinned inputs. Check voice handover and retention against the same run IDs. |
| provider | R4 | Discover available models and cost metadata through Miko. Reject an unavailable choice. Stream a recorded turn, cancel and account once. |
| topic | R2, R5 | Create, rename, reorder, pin, pause, resume, snooze, settle and archive two topics. Reopen with one MainBot and isolated histories. A paused topic cannot launch new work. |
| activity | topic | Disconnect during a permission request. Replay from a cursor, answer once and reject duplicate, late and cross-topic answers. |
| turn | provider, activity | Ask about a run with cited evidence through CLI and a tool client. List, inspect, cancel and remove a conversation. Race confirm with dismiss and reject a changed target. Preserve committed receipts after removal. |
| memory | topic | Edit, diff, export and undo a revision. A stale undo fails. Rebuild search and verify the reverted content disappears in the correct topic only. |
| knowledge | memory | Configure, test, select, change and revoke a named knowledge source. Route handover through a scoped sink. Verify Japanese retrieval and refusal after revocation without an implicit default. |
| schedule | activity, memory | Advance a fake clock across downtime. Inspect due jobs, trigger one manually, give feedback and accept or dismiss a suggestion. Restart without duplicate delivery. |
| service | R6 | Exercise the same operation through CLI and GraphQL. Compare typed errors, redaction and pagination. Verify a disconnected slow consumer can resume from its last receipt. |
| secrets | service | Create, list masked metadata, rotate and revoke a test key. Reject the old key. Check logs, events and projections for leaked values. |
| remote | service, secrets | List and redeem a single-use grant. Reject replay and expiry. Switch endpoints mid-request, revoke the first and discard its delayed response. |
| worker | remote, R7 | Inspect a worker, schedule a remote-only run and lose the lease. Reject stale completion and local fallback. |
| connector | R4, service | Discover marketing, document and web operations. Exercise recorded auth expiry, mailbox drafts and reply failure. Read access cannot send or delete. |
| shell | service, topic | Open a native window, restore bounds on another display, inspect a live run and render Markdown. Test keyboard, IME, redaction and shutdown. Apply the same domain checks to browser views. |
| evidence | before each affected gate | Inspect the referenced plans, dependency and test notes. Extract each behavioral case into the owning gate with a fixture or record why a platform, tooling or document-only entry has no runtime effect. No bulk waiver. |

Build R1–R4 first. Topic, activity and memory can then be tested locally
while the service grows read-only projections. Enable mutations after
the corresponding local gate passes. Introduce remote routing after
revocation works locally. Run shell and connector fixtures against the
same operations before distribution. All external effects use recorded
or local fixtures during review.
