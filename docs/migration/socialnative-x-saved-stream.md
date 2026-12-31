# Saved X sample stream admission

## Failure boundary

At integration revision `2f18076a`, `.riela/incoming/xdiag-oauth1.log` lines
18–22 show `saved Ok`, `saved Lost`, then `saved Refused` with one scripted
reply pending and no unexpected request, method or path. The first two
outcomes belong to the one-call OAuth1 write and its unpublished resume.
The last invocation uses a separate default X bearer reader. The JSON error
at integration `journeys.py:1001` (here `tests/socialnative/x/journeys.py:846`)
comes from decoding the refusal as the first selected event. The compact
OAuth1 separator has no role in this read.

In `saved_oauth_and_stream`, the version 1 literal for `xr` selects `id`
with `maxEvents=1` and `durationSeconds=5`. The saved coordinates are sequence
1, run 13, step index 1. The following distinctions locate a deterministic
blocker even though several early exits print the same refusal.

* The frontend in `odin/flowplan/native_social.odin` splits at the first dot.
  `native_x.odin` resolves the remaining `stream.sample`. The X spec
  (`inventory.odin`, `operands.odin`, `effect.odin`) makes this routable
  reader operation 16, effect Stream, with Stream_Arguments and its own
  primary right. Both numbers satisfy the inclusive bounds 1–1000 and
  1–86400. No write approval applies. The frontend decodes a supplied
  absolute literal output separately into X_View. Omission leaves it empty.
* `tests/socialnative/x/driver/saved.odin:run_saved` compiles, pins the
  preview and constructs X_Grant from account, primary and optional
  selectors or approval. The literal lacks `output` and the driver supplies
  zero create rights. In `odin/runhost/x_darwin.odin`, `x_workflow_command`
  calls `x_workflow_rights`. Its `x_workflow_files` check in `x.odin`
  requires an absolute output and exactly one matching create grant for
  every stream. Thus even successful compilation and preview cannot reach
  the stream branch. The driver prints `saved Refused` before launching.
  A finite saved `account_me` read legitimately has neither file field.
* The later branch installs a fixture callback and calls
  `reader_stream_saved` directly. Its numeric terminal line would identify
  a reader outcome. It bypasses the ordinary fixture's `bind_workflow`
  and `x_workflow_dispatch` path. Merely adding the literal cannot grant
  authority. Adding both fields alone still leaves this branch ignoring
  the named private file.

## Minimal correction in the offline fixture

Keep production admission and both independent observations. Split the
driver's two stream consumers explicitly. Never choose the callback because
native admission failed or a path was omitted.

1. Retain the historical event and duplicate-launch exercise in
   `saved_oauth_and_stream`. Give it an explicit fixture-only reader mode
   separate from native saved dispatch. Keep the original literal, exact
   account, right, coordinates, public compile and pinned view. Use the
   typed reader inputs from that view, with the fixture owning a private
   capture sink. Validate the exact sample operation, primary, account,
   selectors, bounded operands and current ticket before any callback.
   Reject file fields, unrelated rights and approvals in this mode. Bind
   the same nonzero launch to the pinned snapshot, ticket and fixed sink
   on both attempts. Use the existing snapshot/ticket commitment helpers
   for this reader-only test, never fake a successful native grant or
   loosen `x_saved_commitments`. Keep callback context alive through return,
   consume borrowed frames synchronously and propagate failed writes.
   Exercise the real `reader_stream_saved` twice. Do not synthesize a
   refusal from the mode string.
2. Keep the **original ungranted native invocation** as a mandatory
   zero-call negative. Add a distinct native positive with its own
   definition and run. Set `operands.output` to a previously absent leaf
   under a canonical private fixture directory. Pass its exact absolute
   path independently as a create grant, equivalent to
   `--connector-create-grant` in `docs/migration/x-integration.md`.
   Parse that explicit driver argument into `explicit.rights.create`
   before admission and sealing. Never derive the grant from the plan.
   Provision the synthetic reader with both the empty root for the main
   read and the exact sink directory for file binding. In the isolated
   stream fixture allow the required 1 GiB file ceiling. The current
   driver defaults to 512 MiB while `execute_darwin.odin` requests 1 GiB
   response capacity and `integration_media_darwin.odin:invocation_files_bind`
   requires at least that much file capacity for a stream. Keep the
   original policy as a denial control. Leave production limits unchanged.
3. For native fresh execution remove the callback shortcut from the saved
   path. Fall through to the existing commitments, `x.bind_workflow`,
   both binding fields and `rh.x_workflow_dispatch`. This exercises
   `saved_stream_binding` and `stream_saved_file` in
   `integration_stream_darwin.odin`. Only the file adapter strips the file
   fields for the inner reader after binding and gating the true sink.
   Preserve private directory and identity checks, exclusive creation,
   live authority, sync and close. The fixture dispatch alone cannot
   establish host publication or recovery. Exercise those through the
   public registered run/resume path required by
   `tests/socialproof/xstate/README.md`.

## Independent acceptance cases

* **Historical reader.** Script one LF-terminated data frame with ID
  `42`. Require exactly one empty-body GET to `/2/tweets/sample/stream`
  on the X audience, the selected object `{"id":"42"}` then
  `0 1 Exhausted`. The same launch must yield only `1 0 Refused` with
  no new dial, lease or emission. In `stream_darwin.odin` authorization
  precedes the durable create-once fence, which precedes the lease.
  Keep the independent saved filtered probe, foreground stream controls
  and preceding OAuth selector, wire and resume assertions intact.
* **Native saved stream.** Independently require the same single GET,
  only the selected JSON line plus LF in the private file and only the
  count/stop summary `{"count":1,"stop":"Exhausted"}` as successful
  host data. Check the actual file contents, mode and unchanged identity
  on resume. A committed result restores that summary. A cut after the
  start fence, even before the first GET, or missing host publication
  must leave execution lost with no restart, new dial or sink change.
  A reader fence refusal is neither a host receipt nor proof of recovery.
* **Denials.** Retain
  `x_saved_stream_requires_literal_output_and_exact_create_grant` in
  `odin/runhost/x_contract_darwin_test.odin`. Also exercise output alone,
  grant alone, relative path, wrong or extra grant, wrong account or
  operation, preview, missing policy root, insufficient file capacity,
  pre-existing or symlink leaf and stale ticket. Require rejection before
  provider traffic and no event or file mutation. Reject 0 and 1001
  events, 0 and 86401 seconds, retain both valid endpoints and the
  1 MiB frame limit. A closed sink after delivery must fail without
  publishing success.

The same ungranted native request cannot both pass and satisfy the exact
file contract. If the historical invocation must remain literally unchanged
as a native success, that requirement remains in conflict pending review.
Do not accept alternative output shapes in one assertion, convert the
positive into only a denial, or credit a fixture callback as native coverage.

This is source analysis only. Implementation, offline observations, safety,
formal and replay evidence, independent review and final integration remain
open with the coordinator.
