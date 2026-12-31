package runhost

import "core:strings"
import ocr "../connectors/documentocr/spec"
import resend "../connectors/resend/spec"
import wrike "../connectors/wrike/spec"
import fpl "../flowplan"

// Values borrow argv through physical join. No field in a source document
// can stand in for a runtime right in this union.
Service_Grant :: union {Native_Wrike_Grant, Resend_Grant, DocumentOCR_Grant, Docs_Grant, Sheets_Grant, Drive_Grant, Calendar_Grant, Gmail_Action_Grant, X_Grant, YouTube_Grant, Thread_Grant, Instagram_Grant, TikTok_Business_Grant, Google_Marketing_Grant, Google_Analytics_Grant, Meta_Marketing_Grant}

Resend_Grant :: struct {
	operation: resend.ID,
	account, grant, read_grant, create_grant, headers_grant, body_grant: string,
	key, apply, confirm, state_account, state_grant: string,
	paid: bool,
}

DocumentOCR_Grant :: struct {
	operation: ocr.ID,
	version: ocr.Version,
	account, apply, confirmation: string,
	paid: bool,
	reader_account, reader_grant, storage_account, input_read: string,
	storage_grants: [3]string,
}

// Zero means that no Gmail allowance was requested.
Productivity_Allowance :: enum u8 {None, Send, Modify, Delete, Labels, Import, Insert}

Service_Selectors :: struct {
	version, read_grant, create_grant, headers_grant, body_grant: string,
	key, state_account, state_grant, reader_account, reader_grant: string,
	ocr_reader, ocr_reader_grant, storage_account: string,
	storage_grants: [3]string,
	paid_send, ocr_paid: bool,
	overwrite_grant, target: string,
	store_read: bool,
	allowance: Productivity_Allowance,
}

@(private, rodata)
OCR_STORAGE_GRANTS := [3]string{"buckets.get", "objects.get", "objects.list"}

@(private)
native_approval_fields :: proc(effect: bool, apply, confirm: string) -> bool {
	return connector_hex(apply, 32) && connector_hex(confirm, 64) if effect else apply == "" && confirm == ""
}

@(private)
native_service_selector :: proc(sel: Native_Selectors, name, account: string) -> (Service_Grant, bool) {
	if fpl.native_social_family(name) != .Invalid {
		if sel.services != {} {return nil, false}
		return social_select_grant(name, account, sel.social, {sel.apply, sel.confirm, sel.assertions}, false)
	}
	if sel.social != {} || sel.assertions != {} {return nil, false}
	rights := sel.services
	family, _, operation := strings.partition(name, ".")
	switch family {
	case wrike.FAMILY:
		grant, ok := native_wrike_selector(sel.connector, sel.apply, sel.confirm)
		if !ok {return nil, false}
		grant.create_grant, grant.reader_account, grant.reader_grant = rights.create_grant, rights.reader_account, rights.reader_grant
		rights.create_grant, rights.reader_account, rights.reader_grant = "", "", ""
		if rights != {} || !wrike_workflow_rights(grant) {return nil, false}
		return grant, true
	case resend.FAMILY:
		row := resend.get(fpl.resend_operation(name))
		grant := Resend_Grant{
			operation = row.id, account = account, grant = row.name, apply = sel.apply, confirm = sel.confirm,
			read_grant = rights.read_grant, create_grant = rights.create_grant,
			headers_grant = rights.headers_grant, body_grant = rights.body_grant,
			key = rights.key, state_account = rights.state_account, state_grant = rights.state_grant, paid = rights.paid_send,
		}
		rights.read_grant, rights.create_grant, rights.headers_grant, rights.body_grant = "", "", "", ""
		rights.key, rights.state_account, rights.state_grant, rights.paid_send = "", "", "", false
		if rights != {} || !resend_workflow_rights(grant) {return nil, false}
		return grant, true
	case ocr.FAMILY:
		version := ocr.Version.V1 if rights.version == "" else ocr.version_parse(rights.version)
		row := ocr.resolve(version, operation)
		if row.id == .Invalid || row.operation != operation {return nil, false}
		grant := DocumentOCR_Grant{
			operation = row.id, version = version, account = account, apply = sel.apply, confirmation = sel.confirm,
			paid = rights.ocr_paid, reader_account = rights.ocr_reader, reader_grant = rights.ocr_reader_grant,
			storage_account = rights.storage_account, storage_grants = rights.storage_grants,
		}
		rights.version, rights.ocr_paid, rights.ocr_reader, rights.ocr_reader_grant = "", false, "", ""
		rights.storage_account, rights.storage_grants = "", {}
		if rights != {} || !ocr_workflow_rights(grant) {return nil, false}
		return grant, true
	case "docs":
		id := fpl.docs_operation(name)
		if id == .Invalid {return nil, false}
		rights.read_grant = ""
		if rights != {} {return nil, false}
		grant, ok := docs_selector(sel.services, operation, account, sel.apply, sel.confirm)
		if !ok || grant.operation != id || grant.account != account ||
		   grant.apply != sel.apply || grant.confirm != sel.confirm ||
		   grant.read_grant != sel.services.read_grant || grant.has_read != (grant.read_grant != "") {
			return nil, false
		}
		return grant, true
	case "sheets":
		id := fpl.sheets_operation(name)
		if id == .Invalid {return nil, false}
		rights.read_grant = ""
		if rights != {} {return nil, false}
		grant, ok := sheets_selector(sel.services, operation, account, sel.apply, sel.confirm)
		if !ok || grant.operation != id || grant.account != account ||
		   grant.apply != sel.apply || grant.confirm != sel.confirm ||
		   grant.read_grant != sel.services.read_grant || grant.has_read != (grant.read_grant != "") {
			return nil, false
		}
		return grant, true
	case "drive":
		id := fpl.drive_operation(name)
		if id == .Invalid {return nil, false}
		rights.read_grant = ""
		rights.create_grant = ""
		rights.overwrite_grant = ""
		if rights != {} {return nil, false}
		grant, ok := drive_selector(sel.services, operation, account, sel.apply, sel.confirm)
		if !ok || grant.operation != id || grant.account != account ||
		   grant.apply != sel.apply || grant.confirm != sel.confirm ||
		   grant.read_grant != sel.services.read_grant || grant.has_read != (grant.read_grant != "") ||
		   grant.create_grant != sel.services.create_grant || grant.has_create != (grant.create_grant != "") ||
		   grant.overwrite_grant != sel.services.overwrite_grant || grant.has_overwrite != (grant.overwrite_grant != "") {
			return nil, false
		}
		return grant, true
	case "calendar":
		id := fpl.calendar_operation(name)
		if id == .Invalid {return nil, false}
		if rights != {} {return nil, false}
		grant, ok := calendar_selector(sel.services, operation, account, sel.apply, sel.confirm)
		if !ok || grant.operation != id || grant.account != account ||
		   grant.apply != sel.apply || grant.confirm != sel.confirm {
			return nil, false
		}
		return grant, true
	case "gmail":
		switch operation {
		case "collect", "resume", "draft_create", "send": return nil, false
		}
		id := fpl.gmail_action_operation(name)
		if id == .Invalid {return nil, false}
		rights.create_grant = ""
		rights.reader_grant = ""
		rights.target = ""
		rights.store_read = false
		rights.allowance = .None
		if rights != {} {return nil, false}
		grant, ok := gmail_action_selector(sel.services, operation, account, sel.apply, sel.confirm)
		if !ok || grant.operation != id || grant.account != account ||
		   grant.apply != sel.apply || grant.confirm != sel.confirm ||
		   grant.create_grant != sel.services.create_grant || grant.has_create != (grant.create_grant != "") ||
		   grant.reader_grant != sel.services.reader_grant || grant.has_reader != (grant.reader_grant != "") ||
		   grant.target != sel.services.target || grant.has_target != (grant.target != "") ||
		   grant.store_read != sel.services.store_read || grant.allowance != sel.services.allowance {
			return nil, false
		}
		return grant, true
	}
	return nil, false
}

@(private)
wrike_workflow_rights :: proc(g: Native_Wrike_Grant) -> bool {
	row := wrike.get(g.operation)
	if row.id == .Invalid || !wrike.account_name(g.account) ||
	   !native_approval_fields(row.role != .Reader, g.apply, g.confirm) {return false}
	if g.operation == .Attachments_Download {
		if !root_spelling_ok(g.create_grant) || g.create_grant == "/" || !wrike.text(g.create_grant, 1000) {return false}
		path := g.create_grant[1:]
		for component in strings.split_iterator(&path, "/") {
			if len(component) > 255 {return false}
		}
	} else if g.create_grant != "" {return false}
	if g.reader_account == "" {return g.reader_grant == ""}
	if !wrike.account_name(g.reader_account) || g.reader_account == g.account {return false}
	#partial switch g.operation {
	case .Tasks_Create: return g.reader_grant == "tasks.list"
	case .Tasks_Update: return g.reader_grant == "tasks.get"
	case .Folders_Create: return g.reader_grant == "folders.list"
	case .Folders_Update: return g.reader_grant == "folders.get"
	}
	return false
}

@(private)
resend_workflow_rights :: proc(g: Resend_Grant) -> bool {
	row := resend.get(g.operation)
	if row.id == .Invalid || g.grant != row.name || !resend.alias(g.account) ||
	   !native_approval_fields(row.role == .Writer, g.apply, g.confirm) {return false}
	if row.role == .Writer {
		if !resend.file_path(g.read_grant) || g.create_grant != "" || g.headers_grant != "" || g.body_grant != "" ||
		   g.key != "" && !resend.visible(g.key, 256) {return false}
		if row.kind == .Update {
			return !g.paid && resend.alias(g.state_account) && g.state_account != g.account && g.state_grant == "emails.get"
		}
		return g.paid && g.state_account == "" && g.state_grant == ""
	}
	if g.paid || g.key != "" || g.state_account != "" || g.state_grant != "" {return false}
	if row.kind == .Verify {
		return resend.file_path(g.headers_grant) && resend.file_path(g.body_grant) && g.headers_grant != g.body_grant &&
		       g.read_grant == "" && g.create_grant == ""
	}
	if g.headers_grant != "" || g.body_grant != "" {return false}
	if row.kind == .Download {
		return g.read_grant == resend.get(resend.attachment_metadata(row.id)).name && resend.file_path(g.create_grant)
	}
	return g.read_grant == "" && g.create_grant == ""
}

@(private)
ocr_workflow_rights :: proc(g: DocumentOCR_Grant) -> bool {
	row := ocr.get(g.operation)
	if row.id == .Invalid || ocr.resolve(g.version, row.operation).id != row.id || !ocr.account_valid(g.account) ||
	   !native_approval_fields(row.role != .Reader, g.apply, g.confirmation) ||
	   g.paid != (row.role == .Writer) || g.input_read != "" {return false}
	if ocr.is_batch(g.operation) {
		return ocr.account_valid(g.reader_account) && g.reader_account != g.account &&
		       g.reader_grant == ocr.OPERATION_GET && ocr.account_valid(g.storage_account) &&
		       g.storage_account != g.account && g.storage_account != g.reader_account && g.storage_grants == OCR_STORAGE_GRANTS
	}
	if g.storage_account != "" || g.storage_grants != {} {return false}
	if g.operation == .Documents_Delete && g.reader_account != "" {
		return ocr.account_valid(g.reader_account) && g.reader_account != g.account && g.reader_grant == ocr.OPERATION_GET
	}
	return g.reader_account == "" && g.reader_grant == ""
}

// Validate the exact rights against the selected operands before invoking
// any adapter, even for an already typed grant.
native_service_grant_matches :: proc(g: ^Service_Grant, op: fpl.Native_Op, view: fpl.Native_View) -> bool {
	if g == nil {return false}
	if fpl.native_social_operation(op) {return native_social_grant_matches(g, op, view, false)}
	#partial switch grant in g^ {
	case Native_Wrike_Grant:
		v, ok := view.(fpl.Wrike_View)
		if !ok || op != .Wrike || !wrike_workflow_rights(grant) || grant.operation != v.operation ||
		   grant.account != v.account {return false}
		selection, valid := fpl.wrike_selection(v)
		return valid && grant.create_grant == selection.options[.Destination] && grant.create_grant == selection.options[.Sink_Grant] &&
		       grant.reader_account == selection.options[.Reader] && grant.reader_grant == selection.options[.Reader_Grant]
	case Resend_Grant:
		v, ok := view.(fpl.Resend_View)
		if !ok || op != .Resend || !resend_workflow_rights(grant) || !fpl.resend_view_valid(v) ||
		   v.operation != grant.operation || v.account != grant.account {return false}
		return v.output == grant.create_grant && v.headers == grant.headers_grant && v.body == grant.body_grant &&
		       (v.input == grant.read_grant || resend.get(v.operation).kind == .Download)
	case DocumentOCR_Grant:
		v, ok := view.(fpl.DocumentOCR_View)
		if !ok || op != .DocumentOCR || !ocr_workflow_rights(grant) {return false}
		s := v.selection
		row := ocr.get(s.id)
		return s.id == grant.operation && s.account == grant.account && s.version == grant.version &&
		       s.mode == (.Read if row.role == .Reader else .Plan) && s.intent == "" && s.confirmation == "" &&
		       s.reader_account == grant.reader_account && s.storage_account == grant.storage_account
	case Docs_Grant:
		v, ok := view.(fpl.Docs_View)
		return ok && op == .Docs && grant.operation != .Invalid &&
		       grant.has_read == (grant.read_grant != "") &&
		       fpl.docs_view_valid(v) && docs_matches(&g^.(Docs_Grant), v)
	case Sheets_Grant:
		v, ok := view.(fpl.Sheets_View)
		return ok && op == .Sheets && grant.operation != .Invalid &&
		       grant.has_read == (grant.read_grant != "") &&
		       fpl.sheets_view_valid(v) && sheets_matches(&g^.(Sheets_Grant), v)
	case Drive_Grant:
		v, ok := view.(fpl.Drive_View)
		return ok && op == .Drive && grant.operation != .Invalid &&
		       grant.has_read == (grant.read_grant != "") &&
		       grant.has_create == (grant.create_grant != "") &&
		       grant.has_overwrite == (grant.overwrite_grant != "") &&
		       fpl.drive_view_valid(v) && drive_matches(&g^.(Drive_Grant), v)
	case Calendar_Grant:
		v, ok := view.(fpl.Calendar_View)
		return ok && op == .Calendar && grant.operation != .Invalid &&
		       fpl.calendar_view_valid(v) && calendar_matches(&g^.(Calendar_Grant), v)
	case Gmail_Action_Grant:
		v, ok := view.(fpl.Gmail_Action_View)
		return ok && op == .Gmail_Action && grant.operation != .Invalid &&
		       grant.has_create == (grant.create_grant != "") &&
		       grant.has_reader == (grant.reader_grant != "") &&
		       grant.has_target == (grant.target != "") && grant.allowance <= .Insert &&
		       fpl.gmail_action_view_valid(v) && gmail_action_matches(&g^.(Gmail_Action_Grant), v)
	}
	return false
}


@(private)
native_service_only :: proc(g: ^Native_Grant) -> bool {
	if g == nil || g.service == nil {return false}
	legacy := g^
	legacy.service = nil
	return legacy == {}
}

// Reassert the worker boundary even when a typed caller bypasses argv.
native_service_dispatch_valid :: proc(d: ^Native_Dispatch) -> bool {
	if d == nil || !native_service_only(d.grant) || d.active == nil || d.live == nil || d.cancel == nil ||
	   d.started == {} || d.deadline == {} ||
	   (fpl.native_productivity_operation(d.op) && d.service_binding == {}) || !native_service_grant_matches(&d.grant.service, d.op, d.view) {
		return false
	}
	pinned := d.connector.preview
	ticket := d.connector.ticket
	return catalog_coord_valid(pinned.snapshot) && catalog_id_valid(pinned.step) && pinned.source != {} &&
	       pinned.instance != {} && d.connector.policy != {} && d.connector.inode != 0 &&
	       ticket.run_id != 0 && ticket.serial != 0 && ticket.wave == 0 && ticket.item == 0 &&
	       (!fpl.native_social_operation(d.op) || d.binding != {} && pinned.operands != {} && d.connector.device != 0 && d.live_ctx != nil &&
	        ticket.step == pinned.step_index && (d.service_binding == {} || d.service_binding == d.binding))
}
