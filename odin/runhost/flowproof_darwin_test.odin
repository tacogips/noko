#+build darwin
#+test
package runhost

import "core:testing"
import "core:crypto/sha2"
import "core:strings"
import "core:fmt"
import "core:time"
import "core:mem"
import fp "../flowplan"
import gm "../connectors/gmail/spec"
import gs "../connectors/googleservice/spec"
import oc "../connectors/documentocr/spec"
import re "../connectors/resend/spec"
import wr "../connectors/wrike/spec"

@(private = "file")
FP_Case :: struct {
	selector, operands: string,
	grant: Native_Grant,
	defects: []string,
}

@(private)
FP_Input :: struct {
	op, saved, location, coordinate, selector, variant: string,
	sequence: int,
}

@(private)
FP_WR :: "wrike.tasks.create"
@(private)
FP_BATCH :: "resend.emails.batch"
@(private)
FP_UPDATE :: "resend.emails.update"
@(private)
FP_OCR :: "google-document-ocr.processors.batchProcess"
@(private = "file")
FP_OCR_CLI :: "google-document-ocr.projects.locations.processors.batchProcess"
@(private)
FP_DRAFT :: "gmail.draft_create"
@(private)
FP_SEND :: "gmail.send_message"
@(private)
FP_ID :: "123456789abcdef0123456789abcdef0"
@(private)
FP_CONFIRM :: FP_ID + FP_ID
@(private)
FP_CHANGED :: "a" + FP_CONFIRM[1:]
@(private)
FP_INPUT_PATH :: "/private/flowproof-input.json"

@(private = "file")
FP_COMMON :: "other_account duplicate_right extra_right"
@(private = "file")
FP_MUTATION :: FP_COMMON + " bad_id bad_confirmation missing_approval changed_confirmation mixed_legacy_service"

@(private = "file")
fp_cases := [?]FP_Case{
	{FP_WR, `{"op":"wrike.tasks.create","version":1,"account":"saved","operands":{"folderId":"F","title":"synthetic","correlation":"C","readerAccount":"reader","readerGrant":"tasks.list"}}`,
		{service = Native_Wrike_Grant{operation = .Tasks_Create, account = "saved", apply = FP_ID, confirm = FP_CONFIRM, reader_account = "reader", reader_grant = "tasks.list"}},
		{"omit_wrike_reader", "missing_reader", "missing_reader_right", "other_reader_account", "wrong_reader_right", "reader_alias"}},
	{FP_BATCH, `{"op":"resend.emails.batch","version":1,"account":"saved","input":"/private/flowproof-input.json","inputSha256":"` + FP_CONFIRM + `"}`,
		{service = Resend_Grant{operation = .Emails_Batch, grant = "emails.batch", account = "saved", apply = FP_ID, confirm = FP_CONFIRM, read_grant = FP_INPUT_PATH, paid = true}},
		{"missing_paid", "other_read_path", "missing_read_path"}},
	{FP_UPDATE, `{"op":"resend.emails.update","version":1,"account":"saved","id":"scheduled-id","input":"/private/flowproof-input.json","inputSha256":"` + FP_CONFIRM + `"}`,
		{service = Resend_Grant{operation = .Emails_Update, grant = "emails.update", account = "saved", apply = FP_ID, confirm = FP_CONFIRM, read_grant = FP_INPUT_PATH, state_account = "reader", state_grant = "emails.get"}},
		{"unexpected_paid", "wrong_reader_right", "other_reader_account", "reader_alias", "missing_reader", "other_read_path", "missing_read_path"}},
	{FP_OCR, `{"op":"` + FP_OCR_CLI + `","account":"saved","version":"v1","project":"demo","location":"us","processor":"scanner","allowPaid":true,"gcsInput":"gs://input-bucket/report.pdf","gcsOutput":"gs://output-bucket/result/","inputGeneration":"19","storageAccount":"storage","readerAccount":"reader"}`,
		{service = DocumentOCR_Grant{operation = .Batch, version = .V1, account = "saved", apply = FP_ID, confirmation = FP_CONFIRM, paid = true, reader_account = "reader", reader_grant = "projects.locations.operations.get", storage_account = "storage", storage_grants = {"buckets.get", "objects.get", "objects.list"}}},
		{"missing_paid", "missing_reader", "wrong_reader_right", "other_reader_account", "reader_alias", "storage_writer_alias", "storage_reader_alias", "missing_storage", "wrong_storage", "duplicate_storage"}},
	{FP_DRAFT, `{"op":"gmail.draft_create","account":"saved","mailSha256":"` + FP_CONFIRM + `"}`, {gmail = .Gmail_Draft_Create, account = "saved", apply = FP_ID, confirm = FP_CONFIRM}, {}},
	{FP_SEND, `{"op":"gmail.send_message","version":1,"account":"saved","operands":{"mailSha256":"` + FP_CONFIRM + `"}}`,
		{service = Gmail_Action_Grant{operation = .Send_Message, account = "saved", apply = FP_ID, confirm = FP_CONFIRM, allowance = .Send}},
		{"missing_send", "bare_gmail_send"}},
	{"gmail.collect", `{"op":"gmail.collect","account":"saved","q":"in:inbox","first":2}`, {gmail = .Gmail_Collect, account = "saved"}, {}},
	{"gmail.resume", `{"op":"gmail.resume","account":"saved","q":"in:inbox","first":2}`, {gmail = .Gmail_Resume, account = "saved"}, {}},
	{"google-service.projects.list", `{"op":"google-service.projects.list","account":"saved"}`, {connector = .Projects_List, account = "saved"}, {}},
	{"wrike.tasks.update", "", {service = Native_Wrike_Grant{operation = .Tasks_Update, account = "saved", apply = FP_ID, confirm = FP_CONFIRM, reader_account = "reader", reader_grant = "tasks.get"}}, {}},
}

@(private = "file")
fp_case :: proc(name: string) -> (^FP_Case, bool) {
	for &row in fp_cases {
		if row.selector == name {return &row, true}
	}
	return nil, false
}

@(private)
fp_source :: proc(saved, variant: string) -> (string, bool) {
	row, ok := fp_case(saved)
	if !ok || row.operands == "" {return "", false}
	operands := row.operands
	if variant == "changed_file" {
		changed, allocated := strings.replace_all(operands, FP_CONFIRM, FP_CHANGED, context.allocator)
		if !allocated {return "", false}
		defer delete(changed)
		return fp_plan_text(changed)
	}
	return fp_plan_text(operands)
}

@(private = "file")
fp_plan_text :: proc(operands: string) -> (string, bool) {
	source, err := strings.concatenate({
		`{"format":"noko-plan-2","id":"saved","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"provider","kind":"native","native":`,
		operands,
		`}],"steps":[{"id":"start","nodeId":"seed"},{"id":"native","nodeId":"provider"}],"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"native"}}]}`,
	}, context.allocator)
	return source, err == nil
}

@(private)
fp_source_identity :: proc(ad: ^Admitted, source: string) -> bool {
	revision := sha256(transmute([]u8)source)
	digest: sha2.Context_256
	sha2.init_256(&digest)
	sha2.update(&digest, transmute([]u8)string("noko-instance-1"))
	sha2.update(&digest, revision[:])
	// These fixtures have no parameters. The instance frames a zero count.
	zero_count: [4]u8
	sha2.update(&digest, zero_count[:])
	instance: [32]u8
	sha2.final(&digest, instance[:])
	return ad.revision == revision && ad.instance == instance
}

@(private)
FP_Argv :: struct {
	items: [40]string,
	count: int,
	connector: [128]u8,
}

@(private = "file")
fp_add :: proc(args: ^FP_Argv, items: ..string) {
	args.count += copy(args.items[args.count:], items)
}

@(private)
fp_args :: proc(args: ^FP_Argv, row, variant, store, snapshot: string, deadline := "") -> bool {
	if _, known := fp_case(row); !known {return false}
	args.count = 0
	fp_add(args, "--store", store, "--run-id", "98")
	if snapshot != "" {fp_add(args, "--catalog-snapshot", snapshot)}
	if deadline != "" {fp_add(args, "--deadline-ms", deadline)}
	account := "other" if variant == "other_account" else "saved"
	name := row
	switch {
	case row == FP_OCR: name = FP_OCR_CLI
	case variant == "bare_gmail_send": name = "gmail.send"
	}
	selector := fmt.bprintf(args.connector[:], "%s@%s", name, account)
	fp_add(args, "--authorize-launch", "--connector-grant", selector)
	switch row {
	case FP_WR, "wrike.tasks.update", FP_BATCH, FP_UPDATE, FP_OCR, FP_DRAFT, FP_SEND:
		apply := "bad" if variant == "bad_id" else FP_ID
		confirm := "bad" if variant == "bad_confirmation" else FP_CHANGED if variant == "changed_confirmation" else FP_CONFIRM
		if variant != "missing_approval" {fp_add(args, "--connector-apply", apply, "--connector-confirm", confirm)}
	}
	reader := "other-reader" if variant == "other_reader_account" else account if variant == "reader_alias" else "reader"
	path := "/private/flowproof-other.json" if variant == "other_read_path" else FP_INPUT_PATH
	switch row {
	case FP_WR, "wrike.tasks.update":
		if variant != "omit_wrike_reader" {
			if variant != "missing_reader" {fp_add(args, "--connector-reader-account", reader)}
			right := "tasks.get" if row != FP_WR || variant == "wrong_reader_right" else "tasks.list"
			if variant != "missing_reader_right" {fp_add(args, "--connector-reader-grant", right)}
		}
	case FP_BATCH, FP_UPDATE:
		if variant != "missing_read_path" {fp_add(args, "--connector-read-grant", path)}
		if row == FP_BATCH && variant != "missing_paid" || variant == "unexpected_paid" {fp_add(args, "--connector-paid-send")}
		if row == FP_UPDATE {
			if variant != "missing_reader" {fp_add(args, "--connector-state-account", reader)}
			fp_add(args, "--connector-state-grant", "tasks.get" if variant == "wrong_reader_right" else "emails.get")
		}
	case FP_OCR:
		if variant != "missing_paid" {fp_add(args, "--allow-paid")}
		if variant != "missing_reader" {fp_add(args, "--ocr-reader", reader)}
		fp_add(args, "--reader-grant", "tasks.get" if variant == "wrong_reader_right" else "projects.locations.operations.get")
		storage := account if variant == "storage_writer_alias" else reader if variant == "storage_reader_alias" else "storage"
		fp_add(args, "--storage-account", storage, "--storage-grant", "objects.list", "--storage-grant", "buckets.get")
		if variant != "missing_storage" {
			right := "buckets.get" if variant == "duplicate_storage" else "objects.create" if variant == "wrong_storage" else "objects.get"
			fp_add(args, "--storage-grant", right)
		}
	case FP_SEND:
		if variant != "missing_send" {fp_add(args, "--allow-send")}
	}
	switch variant {
	case "duplicate_right": fp_add(args, "--connector-grant", selector)
	case "extra_right": fp_add(args, "--connector-target", "extra")
	case "mixed_legacy_service": fp_add(args, "--public-page", "example.invalid", "--connector-overwrite-grant", FP_INPUT_PATH)
	}
	return true
}

// Construct the reference grant from an independent typed table. Compare the
// whole value as well as the model projection, including unmodeled rights.
@(private = "file")
fp_grant_reference :: proc(row: ^FP_Case, variant: string) -> (Native_Grant, bool) {
	expected := row.grant
	switch variant {
	case "exact", "changed_file", "foreign_run", "other_step", "not_fresh", "budget_one", "long_mail_budget":
	case "other_account", "changed_confirmation", "omit_wrike_reader", "other_reader_account", "other_read_path":
		#partial switch &g in expected.service {
		case Native_Wrike_Grant:
			switch variant {
			case "other_account": g.account = "other"
			case "changed_confirmation": g.confirm = FP_CHANGED
			case "omit_wrike_reader": g.reader_account, g.reader_grant = "", ""
			case "other_reader_account": g.reader_account = "other-reader"
			}
		case Resend_Grant:
			switch variant {
			case "other_account": g.account = "other"
			case "changed_confirmation": g.confirm = FP_CHANGED
			case "other_reader_account": g.state_account = "other-reader"
			case "other_read_path": g.read_grant = "/private/flowproof-other.json"
			}
		case DocumentOCR_Grant:
			switch variant {
			case "other_account": g.account = "other"
			case "changed_confirmation": g.confirmation = FP_CHANGED
			case "other_reader_account": g.reader_account = "other-reader"
			}
		case Gmail_Action_Grant:
			if variant == "other_account" {g.account = "other"} else {g.confirm = FP_CHANGED}
		case:
			if variant == "other_account" {expected.account = "other"} else {expected.confirm = FP_CHANGED}
		}
	case: return {}, false
	}
	return expected, true
}

@(private)
FP_Lowered :: struct {tag, arm, operation, account: string}
@(private)
FP_Preview :: struct {service, gmail, google: bool, stepId, source, instance: string, sequence: int}
@(private)
FP_Grant :: struct {
	arm, operation, account, readerAccount, readerRight, readPath, storageAccount,
	bucketRight, objectRight, listRight, payment, approvalId, confirmation: string,
}
@(private)
FP_Dispatch :: struct {
	serviceOnly, activePresent, livePresent, cancelPresent, startedPresent, deadlinePresent,
	previewValid, policyPresent: bool,
	inode, runId, serial, wave, item: int,
	productivityBound: bool,
}
@(private)
FP_Observed :: struct {
	parseKind: string,
	grant: FP_Grant,
	structural, binding, preparation, guardResult: string,
	dispatch: FP_Dispatch,
	remainingMs, budgetMs: int,
	anchoredBeforeSample: bool,
	workerEntries: int,
}
@(private)
FP_EMPTY_OBS :: FP_Observed{grant = {arm = "None"}}
@(private)
FP_EMPTY_LOWER :: FP_Lowered{tag = "Invalid", arm = "None"}

@(private)
fp_preview :: proc(ad: ^Admitted, coord: Catalog_Coord, index: fp.Step_Index) -> (FP_Lowered, FP_Preview, Native_Connector_Preview, fp.Native_Op, fp.Native_View, bool) {
	step, found := fp.step(&ad.handle, index)
	if !found {return {}, {}, {}, .Invalid, nil, false}
	op, view, typed := fp.native(&ad.handle, step.node)
	lower := FP_EMPTY_LOWER
	if typed {
		#partial switch v in view {
		case fp.Wrike_View: lower = {"Wrike", "Wrike_View", fmt.tprintf("wrike.%s", wr.get(v.operation).name), v.account}
		case fp.Resend_View: lower = {"Resend", "Resend_View", fmt.tprintf("resend.%s", re.get(v.operation).name), v.account}
		case fp.DocumentOCR_View: lower = {"DocumentOCR", "DocumentOCR_View", fp_ocr_name(v.selection.id), v.selection.account}
		case fp.Gmail_View: lower = {fmt.tprintf("%v", op), "Gmail_View", fp.native_op_name(v.operation), v.account}
		case fp.Gmail_Action_View: lower = {"Gmail_Action", "Gmail_Action_View", fp_gmail_action_name(v.operation), v.account}
		case fp.Google_Service_View: lower = {"Google_Service", "Google_Service_View", fmt.tprintf("google-service.%s", gs.get(v.operation).suffix), v.account}
		case: return {}, {}, {}, .Invalid, nil, false
		}
	}
	service, _, _, s_ok := native_service_preview(&ad.handle, coord, index)
	mail, _, m_ok := native_gmail_preview(&ad.handle, coord, index)
	google, g_ok := native_connector_preview(&ad.handle, coord, index)
	result := FP_Preview{service = s_ok, gmail = m_ok, google = g_ok}
	pin: Native_Connector_Preview
	if s_ok {pin = service}
	if m_ok {pin = mail}
	if g_ok {pin = google}
	if s_ok || m_ok || g_ok {
		result.stepId = pin.step
		if pin.source == ad.revision && pin.source != {} {result.source = "saved-revision"}
		if pin.instance == ad.instance && pin.instance != {} {result.instance = "compiled-instance"}
		if pin.snapshot != coord {return {}, {}, {}, .Invalid, nil, false}
		result.sequence = int(pin.snapshot.sequence)
	}
	return lower, result, pin, op, view, true
}

@(private = "file")
fp_ocr_name :: proc(op: oc.ID) -> string {
	return FP_OCR if oc.get(op).operation == "projects.locations.processors.batchProcess" else ""
}

@(private = "file")
fp_gmail_action_name :: proc(op: gm.ID) -> string {
	return FP_SEND if gm.get(op).name == "send_message" else ""
}

@(private = "file")
fp_token :: proc(s: string, a, b: string, a_label, b_label: string) -> string {
	switch s {
	case "": return ""
	case a: return a_label
	case b: return b_label
	}
	return s
}

@(private)
fp_project :: proc(grant: Native_Grant) -> FP_Grant {
	g := FP_Grant{arm = "None"}
	#partial switch v in grant.service {
	case Native_Wrike_Grant:
		g = {arm = "Wrike", operation = fmt.tprintf("wrike.%s", wr.get(v.operation).name), account = v.account, readerAccount = v.reader_account, readerRight = v.reader_grant, approvalId = v.apply, confirmation = v.confirm}
	case Resend_Grant:
		g = {arm = "Resend", operation = fmt.tprintf("resend.%s", re.get(v.operation).name), account = v.account, readerAccount = v.state_account, readerRight = v.state_grant,
			readPath = fp_token(v.read_grant, FP_INPUT_PATH, "/private/flowproof-other.json", "input", "other-input"), approvalId = v.apply, confirmation = v.confirm}
		if v.paid {g.payment = "paid-send"}
	case DocumentOCR_Grant:
		g = {arm = "DocumentOCR", operation = fp_ocr_name(v.operation), account = v.account, readerAccount = v.reader_account,
			readerRight = "operations.get" if v.reader_grant == "projects.locations.operations.get" else v.reader_grant, storageAccount = v.storage_account,
			bucketRight = v.storage_grants[0], objectRight = v.storage_grants[1], listRight = v.storage_grants[2], approvalId = v.apply, confirmation = v.confirmation}
		if v.paid {g.payment = "ocr-paid"}
	case Gmail_Action_Grant:
		g = {arm = "Gmail_Action", operation = fp_gmail_action_name(v.operation), account = v.account, approvalId = v.apply, confirmation = v.confirm}
		if v.allowance != .None {g.payment = fmt.tprintf("%v", v.allowance)}
	case:
		if grant.gmail != .Invalid {
			g = {arm = "Gmail", operation = fp.native_op_name(grant.gmail), account = grant.account, approvalId = grant.apply, confirmation = grant.confirm}
		} else if grant.connector != .Invalid {
			g = {arm = "Google_Service", operation = fmt.tprintf("google-service.%s", gs.get(grant.connector).suffix), account = grant.account, approvalId = grant.apply, confirmation = grant.confirm}
		}
	}
	g.approvalId = fp_token(g.approvalId, FP_ID, "unused", "approved", "unexpected")
	g.confirmation = fp_token(g.confirmation, FP_CONFIRM, FP_CHANGED, "approved", "changed")
	return g
}

@(private)
fp_selector :: proc(req: Request, parsed: Parse_Kind, plan: ^Admitted, op: fp.Native_Op, view: fp.Native_View, out: ^FP_Observed) -> bool {
	out^ = FP_EMPTY_OBS
	out.parseKind = fmt.tprintf("%v", parsed)
	if parsed == .Usage {return true}
	if parsed != .Ok {return false}
	grant, ok := native_selectors(req.native)
	if !ok {return false}
	out.grant = fp_project(grant)
	matched := false
	#partial switch v in view {
	case fp.Gmail_View: matched = native_gmail_grant(&grant, op, v)
	case fp.Google_Service_View:
		known: bool
		matched, known = fp_google_match(plan, &grant)
		if !known {return false}
	case: matched = native_service_grant_matches(&grant.service, op, view)
	}
	out.structural = "Matched" if matched else "Mismatch"
	return true
}

@(private = "file")
fp_google_match :: proc(plan: ^Admitted, grant: ^Native_Grant) -> (bool, bool) {
	s, err := new(Session, context.allocator)
	if err != nil {return false, false}
	defer free(s)
	// lifetime: native_config borrows the compiled plan for this synchronous call.
	s.admitted.handle, s.admitted.natives = plan.handle, plan.natives
	s.plan = admitted_plan(plan)
	s.platform.public_native = {
		version = fp.PUBLIC_NATIVE_VERSION,
		cancel = proc(_: rawptr, _: ^Native_Cancel) {},
		identity = proc(_: rawptr, _: fp.Native_Op, _: fp.Native_View) -> ([32]u8, bool) {return [32]u8{0 = 1}, true},
		run = proc(_: rawptr, _: ^Native_Dispatch, _: []u8, _: mem.Allocator) -> (int, Native_Result) {return 0, .Refused},
	}
	_, matched := native_config(s, grant)
	return matched, true
}

@(private)
fp_selector_variant :: proc(saved, selector, variant: string) -> bool {
	row, known := fp_case(selector)
	if !known {return false}
	if variant == "exact" {return true}
	if saved != selector {return false}
	common := FP_MUTATION if row.grant.service != nil || row.grant.gmail == .Gmail_Draft_Create else FP_COMMON
	for defect in strings.split_iterator(&common, " ") {
		if defect == variant {return true}
	}
	for defect in row.defects {
		if defect == variant {return true}
	}
	return false
}

@(private = "file")
FP_GUARD_CASES :: [?]string{"exact", "mixed_grant", "missing_active", "missing_live", "nil_cancel",
	"zero_start", "zero_deadline", "invalid_preview", "zero_policy", "zero_inode", "zero_run",
	"zero_serial", "nonzero_wave", "nonzero_item", "absent_productivity_binding"}

@(private)
fp_guard :: proc(inp: FP_Input, pin: Native_Connector_Preview, op: fp.Native_Op, view: fp.Native_View, out: ^FP_Observed) -> bool {
	row, ok := fp_case(inp.saved)
	if !ok || row.grant.service == nil {return false}
	grant := row.grant
	cancel: Native_Cancel
	now := time.tick_now()
	gate := proc(_: rawptr) -> bool {return true}
	d := Native_Dispatch{op = op, view = view, grant = &grant, active = gate, live = gate, cancel = &cancel,
		started = now, deadline = time.tick_add(now, time.Second),
		connector = {preview = pin, policy = {0 = 1}, inode = 1, ticket = {run_id = 1, serial = 1, step = 1}}}
	if op == .Gmail_Action {d.service_binding[0] = 1}
	out^ = FP_EMPTY_OBS
	out.grant = fp_project(grant)
	switch inp.variant {
	case "exact":
	case "mixed_grant": grant.gmail = .Gmail_Collect
	case "missing_active": d.active = nil
	case "missing_live": d.live = nil
	case "nil_cancel": d.cancel = nil
	case "zero_start": d.started = {}
	case "zero_deadline": d.deadline = {}
	case "invalid_preview": d.connector.preview.source = {}
	case "zero_policy": d.connector.policy = {}
	case "zero_inode": d.connector.inode = 0
	case "zero_run": d.connector.ticket.run_id = 0
	case "zero_serial": d.connector.ticket.serial = 0
	case "nonzero_wave": d.connector.ticket.wave = 1
	case "nonzero_item": d.connector.ticket.item = 1
	case "absent_productivity_binding":
		if op != .Gmail_Action {return false}
		d.service_binding = {}
	case: return false
	}
	p, ticket := d.connector.preview, d.connector.ticket
	out.dispatch = {
		serviceOnly = d.grant.service != nil && d.grant.gmail == .Invalid, activePresent = d.active != nil,
		livePresent = d.live != nil, cancelPresent = d.cancel != nil, startedPresent = d.started != {}, deadlinePresent = d.deadline != {},
		previewValid = catalog_coord_valid(p.snapshot) && p.step != "" && p.source != {} && p.instance != {},
		policyPresent = d.connector.policy != {}, inode = int(d.connector.inode), runId = int(ticket.run_id),
		serial = int(ticket.serial), wave = int(ticket.wave), item = int(ticket.item), productivityBound = d.service_binding != {},
	}
	out.guardResult = "Accepted" if native_service_dispatch_valid(&d) else "Refused"
	return true
}

@(test)
flowproof_selector_matrix :: proc(t: ^testing.T) {
	coord := Catalog_Coord{authority = {0 = 1}, id = "saved", sequence = 1}
	for saved in fp_cases {
		if saved.operands == "" {continue} // Selector-only same-family operation.
		source, allocated := fp_source(saved.selector, "exact")
		if !testing.expectf(t, allocated, "%s source", saved.selector) {return}
		defer delete(source)
		ad, diagnostic := admit_catalog_source(transmute([]u8)source, {}, false, true, context.allocator)
		defer admitted_release(&ad)
		if !testing.expectf(t, diagnostic == "" && fp_source_identity(&ad, source), "%s admission/identity %s", saved.selector, diagnostic) {return}
		_, preview, pin, op, view, ready := fp_preview(&ad, coord, 1)
		if !testing.expectf(t, ready && (preview.service || preview.gmail || preview.google), "%s preview", saved.selector) {return}
		for &selector in fp_cases {
			if !fp_matrix_row(t, saved.selector, &selector, "exact", &ad, op, view) {return}
		}
		common := FP_MUTATION if saved.grant.service != nil || saved.grant.gmail == .Gmail_Draft_Create else FP_COMMON
		for variant in strings.split_iterator(&common, " ") {
			selector, present := fp_case(saved.selector)
			if !testing.expectf(t, present, "%s matrix selector row", saved.selector) || !fp_matrix_row(t, saved.selector, selector, variant, &ad, op, view) {return}
		}
		for variant in saved.defects {
			selector, present := fp_case(saved.selector)
			if !testing.expectf(t, present, "%s matrix selector row", saved.selector) || !fp_matrix_row(t, saved.selector, selector, variant, &ad, op, view) {return}
		}
		if preview.service {
			for variant in FP_GUARD_CASES {
				if variant == "absent_productivity_binding" && op != .Gmail_Action {continue}
				seen: FP_Observed
				if !testing.expectf(t, fp_guard({saved = saved.selector, variant = variant}, pin, op, view, &seen),
					"%s %s guard input", saved.selector, variant) {return}
				if !testing.expectf(t, seen.guardResult == ("Accepted" if variant == "exact" else "Refused"),
					"%s %s guardResult = %s", saved.selector, variant, seen.guardResult) {return}
			}
		}
	}
}

@(private = "file")
fp_matrix_row :: proc(t: ^testing.T, saved: string, row: ^FP_Case, variant: string, plan: ^Admitted, op: fp.Native_Op, view: fp.Native_View) -> bool {
	args: FP_Argv
	if !testing.expect(t, fp_args(&args, row.selector, variant, "/private/flowproof-unused", "")) {return false}
	req, parsed := parse_request("resume", args.items[:args.count])
	expected, valid := fp_grant_reference(row, variant)
	want_parse := Parse_Kind.Ok if valid else .Usage
	if !testing.expectf(t, parsed == want_parse, "%s / %s / %s parseKind got %v want %v", saved, row.selector, variant, parsed, want_parse) {return false}
	if !valid {return true}
	grant, ok := native_selectors(req.native)
	if !testing.expectf(t, ok && grant == expected, "%s / %s / %s typed grant got %v want %v", saved, row.selector, variant, fp_project(grant), fp_project(expected)) {return false}
	out: FP_Observed
	if !testing.expectf(t, fp_selector(req, parsed, plan, op, view, &out), "%s / %s / %s structural probe", saved, row.selector, variant) {return false}
	matched := saved == row.selector && (variant == "exact" || variant == "changed_confirmation" ||
		(saved == FP_UPDATE && variant == "other_reader_account"))
	want := "Matched" if matched else "Mismatch"
	return testing.expectf(t, out.structural == want, "%s / %s / %s structural got %s want %s", saved, row.selector, variant, out.structural, want)
}
