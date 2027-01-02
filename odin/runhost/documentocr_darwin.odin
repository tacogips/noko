package runhost

import "core:crypto/sha2"
import "core:mem"
import "core:time"
import fpl "../flowplan"
import fr "../flowrun"
import spec "../connectors/documentocr/spec"

import gcs "../connectors/gcsreader/spec"

// Preview and launch require the same exact secondary rights. Preview has no
// approval ID yet. The parser leaves input_read empty in both cases.
documentocr_rights :: proc(view: fpl.DocumentOCR_View, grant: ^DocumentOCR_Grant) -> bool {
	s := view.selection
	row := spec.get(s.id)
	if grant == nil || row.id == .Invalid || spec.resolve(s.version, row.operation).id != s.id ||
	   !spec.account_valid(s.account) || s.intent != "" || s.confirmation != "" || grant.account != s.account ||
	   grant.operation != s.id || grant.version != s.version {return false}
	if grant.reader_account != s.reader_account || grant.storage_account != s.storage_account {return false}
	if s.reader_account == "" {
		if grant.reader_grant != "" {return false}
	} else if (!spec.is_batch(s.id) && s.id != .Documents_Delete) ||
	          !spec.account_valid(s.reader_account) || s.reader_account == s.account ||
	          grant.reader_grant != spec.OPERATION_GET {return false}
	if spec.is_batch(s.id) {
		storage := [3]string{gcs.NAMES[.Bucket], gcs.NAMES[.Object], gcs.NAMES[.List]}
		if !spec.account_valid(s.storage_account) || s.reader_account == "" ||
		   s.storage_account == s.account || s.storage_account == s.reader_account ||
		   grant.storage_grants != storage {return false}
	} else if s.storage_account != "" || grant.storage_grants != {} {return false}
	if grant.input_read != "" && (!spec.is_process(s.id) || grant.input_read != s.file) {return false}
	return grant.paid == (row.role == .Writer) && s.mode == (.Read if row.role == .Reader else .Plan)
}

documentocr_grant :: proc(view: fpl.DocumentOCR_View, grant: ^DocumentOCR_Grant) -> bool {
	if !documentocr_rights(view, grant) {return false}
	if spec.get(view.selection.id).role == .Reader {return grant.apply == "" && grant.confirmation == ""}
	return spec.hex_id(grant.apply, 32) && spec.hex_id(grant.confirmation, 64)
}

DocumentOCR_Work :: struct {
	view: fpl.DocumentOCR_View,
	grant: ^DocumentOCR_Grant,
	dispatch: ^Native_Dispatch,
	preview, ticket: [32]u8,
}

DocumentOCR_Boundary :: struct {
	ctx: rawptr,
	invoke: proc(rawptr, ^DocumentOCR_Work, []u8, mem.Allocator) -> (int, Native_Result),
}

documentocr_preview_digest :: proc(p: Native_Connector_Preview) -> ([32]u8, bool) {
	if !catalog_coord_valid(p.snapshot) || !catalog_id_valid(p.step) || p.source == {} || p.instance == {} {
		return {}, false
	}
	h: sha2.Context_256
	sha2.init_256(&h)
	ocr_frame(&h, "noko/document-ocr/workflow-preview/v1")
	ocr_frame(&h, NATIVE_CATALOG_OWNER)
	ocr_frame(&h, p.snapshot.id)
	ocr_frame(&h, p.step)
	authority, source, instance := p.snapshot.authority, p.source, p.instance
	sha2.update(&h, authority[:])
	sha2.update(&h, source[:])
	sha2.update(&h, instance[:])
	ocr_number(&h, u64(p.snapshot.sequence))
	identity: [32]u8
	sha2.final(&h, identity[:])
	return identity, true
}

@(private)
ocr_number :: proc(h: ^sha2.Context_256, n: u64) {
	framed := u64be(n)
	sha2.update(h, (cast(^[8]u8)&framed)[:])
}

@(private)
ocr_frame :: proc(h: ^sha2.Context_256, s: string) {
	ocr_number(h, u64(len(s)))
	sha2.update(h, transmute([]u8)s)
}

@(private)
documentocr_ticket :: proc(d: Native_Connector_Dispatch, preview: [32]u8) -> ([32]u8, bool) {
	t := d.ticket
	if d.inode == 0 || t.run_id == 0 || t.serial == 0 ||
	   t.wave != 0 || t.item != 0 || d.policy == {} {return {}, false}
	h: sha2.Context_256
	sha2.init_256(&h)
	ocr_frame(&h, "noko/document-ocr/workflow-dispatch/v1")
	p, seal := preview, d.policy
	sha2.update(&h, p[:])
	sha2.update(&h, seal[:])
	for value in ([5]u64{d.device, d.inode, t.run_id, u64(t.step), u64(t.serial)}) {ocr_number(&h, value)}
	result: [32]u8
	sha2.final(&h, result[:])
	return result, true
}

// Invokes the production connector synchronously after the integration host
// has selected this family and issued its current native dispatch.
documentocr_work :: proc(owner: DocumentOCR_Boundary, view: fpl.DocumentOCR_View, grant: ^DocumentOCR_Grant,
                         dispatch: ^Native_Dispatch, output: []u8, allocator: mem.Allocator) -> (int, Native_Result) {
	if owner.invoke == nil || grant == nil || len(output) == 0 || !native_service_dispatch_valid(dispatch) ||
	   dispatch.op != .DocumentOCR {return 0, .Refused}
	selected, typed := dispatch.view.(fpl.DocumentOCR_View)
	authorized, granted := dispatch.grant.service.(DocumentOCR_Grant)
	if !typed || !granted || selected != view || authorized != grant^ ||
	   !documentocr_grant(view, grant) {return 0, .Refused}
	if !dispatch.active(dispatch.live_ctx) || !dispatch.live(dispatch.live_ctx) ||
	   time.tick_diff(time.tick_now(), dispatch.deadline) <= 0 {return 0, .Stopped}
	preview, valid := documentocr_preview_digest(dispatch.connector.preview)
	if !valid {return 0, .Refused}
	ticket, issued := documentocr_ticket(dispatch.connector, preview)
	if !issued {return 0, .Refused}
	work := DocumentOCR_Work{view, grant, dispatch, preview, ticket}
	bounded := output[:min(len(output), fr.MAX_RESULT_BYTES)]
	n, status := owner.invoke(owner.ctx, &work, bounded, allocator)
	live := dispatch.active(dispatch.live_ctx) && dispatch.live(dispatch.live_ctx) &&
	        time.tick_diff(time.tick_now(), dispatch.deadline) > 0
	if live && status == .Ok && n > 0 && n <= len(bounded) {return n, .Ok}
	mem.zero_explicit(raw_data(output), len(output))
	if status == .Lost || status == .Ok && spec.get(view.selection.id).role != .Reader {return 0, .Lost}
	if !live {return 0, .Stopped}
	return 0, .Failed if status == .Ok else status
}
