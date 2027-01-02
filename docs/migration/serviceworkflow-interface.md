# Saved service workflow interface

This fixes slice A's join with the Wrike, Resend and Document OCR adapters in
[the reviewed design](serviceworkflow.md). Existing family operations and
standalone interfaces keep their names and behavior.

- `odin/cmd/noko/service_workflow_darwin.odin` owns
  `with_service_step(snapshot, step: string, ctx: rawptr, visit: proc(rawptr, rh.Native_Connector_Preview, fp.Native_Op, fp.Native_View) -> int) -> int`.
  The visitor borrows the checked plan, preview and typed view synchronously.
- The CLI service router calls `wrike_workflow_bind`, `resend_workflow_bind`
  and `ocr_workflow_bind` with `(view: fp.S_View, grant: ^rh.S_Grant, preview: rh.Native_Connector_Preview, fresh: bool) -> ([32]u8, bool)`.
  The concrete prefixes for view/grant are `Wrike_View/Native_Wrike_Grant`,
  `Resend_View/Resend_Grant`, and `DocumentOCR_View/DocumentOCR_Grant`.
  The corresponding `wrike_workflow_run`, `resend_workflow_run` and
  `ocr_workflow_run` accept `(dispatch: ^rh.Native_Dispatch, out: []u8, allocator: mem.Allocator) -> (int, rh.Native_Result)`.
- The run callback receives the grant at `dispatch.grant.service` and the
  pinned host ticket at `dispatch.connector`. It checks both union arms and
  the operation tag. `dispatch.live(dispatch.live_ctx)` can inspect current
  bindings. `dispatch.active(dispatch.live_ctx)` checks only token,
  cancellation and time, for use with a family credential lock. Use the
  deadline and cancellation state in the dispatch and cap them at stricter
  family limits. Binding must not invoke dispatch liveness.
- `odin/runhost/native_service_grant.odin` owns the platform-neutral
  `Service_Grant` union and the existing `Resend_Grant` and
  `DocumentOCR_Grant` declarations moved from family runhost files. Wrike
  retains `Native_Wrike_Grant` in `wrike_grant.odin`. A owns the declaration
  moves and new fields. Wrike adds `create_grant, reader_account, reader_grant: string`.
  Resend keeps its existing fields. OCR adds
  `reader_account, reader_grant, storage_account, input_read: string` and
  `storage_grants: [3]string` in buckets.get, objects.get, objects.list order.
  The parser does not populate `input_read`. After checking the current
  owner policy, the OCR adapter may fill it on a local grant copy with the
  exact authorized file path. Never derive this right from source alone.
- OCR run/resume uses `--connector-version`, `--connector-paid-send` is
  Resend only, and OCR uses `--allow-paid`, `--ocr-reader`,
  `--reader-grant`, `--storage-account` and repeated `--storage-grant`
  with unique exact values, as on OCR snapshot preview. Wrike and Resend
  run/resume use the connector-prefixed secondary options in the design.
- `odin/runhost/native_connector.odin` owns
  `native_service_preview(^fp.Plan, Catalog_Coord, fp.Step_Index) -> (Native_Connector_Preview, fp.Native_Op, fp.Native_View, bool)`.
  `native_connector_preview` remains Google Service only.
- A installs a closed typed switch in `public_workflow_adapter`. The
  family bindings return only nonzero commitments. Fresh binding requires
  unused approval for effects. Identity-only binding permits an existing
  consumed approval and cannot authorize a new launch. Dispatch-bound
  family evidence remains family-owned. Run recovery uses committed host
  results and does not recover a missing result from family status.
