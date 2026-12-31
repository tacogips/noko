package runhost

import "core:crypto/sha2"
import "core:mem"
import "core:time"
import fpl "../flowplan"
import spec "../connectors/documentocr/spec"

// The integration adapter borrows a sealed selector and a typed view until
// physical return. Those two values can only narrow the private account policy.
DocumentOCR_Grant :: struct {
	operation: spec.ID,
	version: spec.Version,
	account, apply, confirmation: string,
	paid: bool,
}

documentocr_grant :: proc(view: fpl.DocumentOCR_View, grant: ^DocumentOCR_Grant) -> bool {
	s := view.selection
	if grant == nil || s.id == .Invalid || s.version == .Invalid || grant.account != s.account ||
	   grant.operation != s.id || grant.version != s.version {return false}
	role := spec.get(s.id).role
	if role == .Reader {
		return !grant.paid && grant.apply == "" && grant.confirmation == "" && s.mode == .Read
	}
	return grant.paid == (role == .Writer) && s.mode == .Plan &&
	       spec.hex_id(grant.apply, 32) && spec.hex_id(grant.confirmation, 64)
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
	if owner.invoke == nil || dispatch == nil || dispatch.live == nil || dispatch.cancel == nil ||
	   !documentocr_grant(view, grant) || len(output) == 0 {return 0, .Refused}
	if !dispatch.live(dispatch.live_ctx) || time.tick_diff(time.tick_now(), dispatch.deadline) <= 0 {return 0, .Stopped}
	work := DocumentOCR_Work{view = view, grant = grant, dispatch = dispatch}
	if spec.get(view.selection.id).role != .Reader {
		preview, valid := documentocr_preview_digest(dispatch.connector.preview)
		if !valid {return 0, .Refused}
		ticket, issued := documentocr_ticket(dispatch.connector, preview)
		if !issued {return 0, .Refused}
		work.preview, work.ticket = preview, ticket
	}
	n, status := owner.invoke(owner.ctx, &work, output, allocator)
	live := dispatch.live(dispatch.live_ctx) && time.tick_diff(time.tick_now(), dispatch.deadline) > 0
	if live && status == .Ok && n > 0 && n <= len(output) {return n, .Ok}
	mem.zero_explicit(raw_data(output), len(output))
	if status == .Lost || status == .Ok && work.ticket != {} {return 0, .Lost}
	if !live {return 0, .Stopped}
	return 0, .Failed if status == .Ok else status
}
