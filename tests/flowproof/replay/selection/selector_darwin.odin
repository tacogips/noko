package selection

import "core:fmt"
import "core:strings"
import fp "../../../../odin/flowplan"
import rh "../../../../odin/runhost"
import wrike "../../../../odin/connectors/wrike/spec"
import resend "../../../../odin/connectors/resend/spec"
import ocr "../../../../odin/connectors/documentocr/spec"
import gmail "../../../../odin/connectors/gmail/spec"
import google "../../../../odin/connectors/googleservice/spec"

@(private)
selector_variants :: proc(row: string) -> []string {
	switch row {
	case WRIKE: return wrike_variants[:]
	case BATCH: return batch_variants[:]
	case UPDATE: return update_variants[:]
	case OCR: return ocr_variants[:]
	case SEND: return send_variants[:]
	}
	return nil
}

@(private)
common_variants := [?]string{"other_account", "duplicate_right", "extra_right"}
@(private)
approval_variants := [?]string{"bad_id", "bad_confirmation", "missing_approval", "changed_confirmation", "mixed_legacy_service"}
@(private)
wrike_variants := [?]string{"omit_wrike_reader", "missing_reader", "missing_reader_right", "other_reader_account", "wrong_reader_right", "reader_alias"}
@(private)
batch_variants := [?]string{"missing_paid", "other_read_path", "missing_read_path"}
@(private)
update_variants := [?]string{"unexpected_paid", "wrong_reader_right", "other_reader_account", "reader_alias", "missing_reader", "other_read_path", "missing_read_path"}
@(private)
ocr_variants := [?]string{"missing_paid", "missing_reader", "wrong_reader_right", "other_reader_account",
	"reader_alias", "storage_writer_alias", "storage_reader_alias", "missing_storage", "wrong_storage", "duplicate_storage"}
@(private)
send_variants := [?]string{"missing_send", "bare_gmail_send"}

@(private)
contains :: proc(values: []string, value: string) -> bool {
	for candidate in values {if candidate == value {return true}}
	return false
}

@(private)
selector_args :: proc(row, variant: string, name: ^[128]byte, args: ^[48]string) -> int {
	account := "other" if variant == "other_account" else "saved"
	operation := OCR_QUALIFIED if row == OCR else row
	if variant == "bare_gmail_send" {operation = "gmail.send"}
	n := copy(args[:], []string{"--authorize-launch", "--connector-grant", fmt.bprintf(name[:], "%s@%s", operation, account)})
	if is_mutation(row) && variant != "missing_approval" {
		id := "bad" if variant == "bad_id" else APPROVAL
		confirm := CONFIRM
		switch variant {
		case "bad_confirmation": confirm = "bad"
		case "changed_confirmation": confirm = CHANGED
		}
		n += copy(args[n:], []string{"--connector-apply", id, "--connector-confirm", confirm})
	}
	reader := "reader"
	switch variant {
	case "other_reader_account": reader = "other-reader"
	case "reader_alias": reader = account
	}
	if row == WRIKE || row == WRIKE_UPDATE || row == UPDATE || row == OCR {
		account_flag, right_flag, right := "--connector-reader-account", "--connector-reader-grant", "tasks.list"
		switch row {
		case WRIKE_UPDATE: right = "tasks.get"
		case UPDATE: account_flag, right_flag, right = "--connector-state-account", "--connector-state-grant", "emails.get"
		case OCR: account_flag, right_flag, right = "--ocr-reader", "--reader-grant", ocr.OPERATION_GET
		}
		if variant == "wrong_reader_right" {right = "tasks.get" if row != WRIKE_UPDATE else "tasks.list"}
		if variant != "missing_reader" && variant != "omit_wrike_reader" {
			n += copy(args[n:], []string{account_flag, reader})
		}
		if variant != "missing_reader_right" && variant != "omit_wrike_reader" {
			n += copy(args[n:], []string{right_flag, right})
		}
	}
	if row == BATCH || row == UPDATE {
		if variant != "missing_read_path" {
			n += copy(args[n:], []string{"--connector-read-grant", OTHER_PATH if variant == "other_read_path" else INPUT_PATH})
		}
		if row == BATCH && variant != "missing_paid" || variant == "unexpected_paid" {
			args[n] = "--connector-paid-send"
			n += 1
		}
	}
	if row == OCR {
		if variant != "missing_paid" {args[n] = "--allow-paid"; n += 1}
		storage := "storage"
		switch variant {
		case "storage_writer_alias": storage = account
		case "storage_reader_alias": storage = reader
		}
		n += copy(args[n:], []string{"--storage-account", storage, "--storage-grant", "buckets.get", "--storage-grant", "objects.get"})
		if variant != "missing_storage" {
			right := "objects.list"
			switch variant {
			case "wrong_storage": right = "buckets.list"
			case "duplicate_storage": right = "objects.get"
			}
			n += copy(args[n:], []string{"--storage-grant", right})
		}
	}
	if row == SEND && variant != "missing_send" {args[n] = "--allow-send"; n += 1}
	switch variant {
	case "duplicate_right":
		n += copy(args[n:], args[1:3])
	case "extra_right":
		n += copy(args[n:], []string{"--connector-target", "unexpected"})
	case "mixed_legacy_service":
		if row == DRAFT {
			args[n] = "--allow-send"
			n += 1
		} else {
			n += copy(args[n:], []string{"--public-page", "example.invalid"})
		}
	}
	return n
}

// Public parse_request authenticates the grammar through native_selectors.
// Read its retained argv projection to construct an independent typed value
// for the public service matcher. The private package tests cover selector
// projection itself.
@(private)
typed_grant :: proc(sel: rh.Native_Selectors) -> rh.Native_Grant {
	op, _, account := strings.partition(sel.connector, "@")
	r := sel.services
	switch op {
	case WRIKE, WRIKE_UPDATE:
		return {service = rh.Native_Wrike_Grant{operation = fp.wrike_operation(op), account = account, apply = sel.apply,
			confirm = sel.confirm, reader_account = r.reader_account, reader_grant = r.reader_grant}}
	case BATCH, UPDATE:
		return {service = rh.Resend_Grant{operation = fp.resend_operation(op), account = account, grant = resend.get(fp.resend_operation(op)).name,
			apply = sel.apply, confirm = sel.confirm, read_grant = r.read_grant, state_account = r.state_account, state_grant = r.state_grant, paid = r.paid_send}}
	case OCR_QUALIFIED:
		return {service = rh.DocumentOCR_Grant{operation = fp.documentocr_operation(op, .V1).id, version = .V1, account = account,
			apply = sel.apply, confirmation = sel.confirm, paid = r.ocr_paid, reader_account = r.ocr_reader, reader_grant = r.ocr_reader_grant,
			storage_account = r.storage_account, storage_grants = r.storage_grants}}
	case SEND:
		return {service = rh.Gmail_Action_Grant{operation = fp.gmail_action_operation(op), account = account, apply = sel.apply,
			confirm = sel.confirm, allowance = r.allowance}}
	case DRAFT: return {gmail = .Gmail_Draft_Create, account = account, apply = sel.apply, confirm = sel.confirm}
	case COLLECT: return {gmail = .Gmail_Collect, account = account}
	case RESUME: return {gmail = .Gmail_Resume, account = account}
	case PROJECTS: return {connector = google.select(google.VERSION, "projects.list").id, account = account}
	}
	return {}
}

@(private)
approval_id :: proc(value: string) -> string {
	return "approved" if value == APPROVAL else value
}

@(private)
confirmation :: proc(value: string) -> string {
	switch value {
	case CONFIRM: return "approved"
	case CHANGED: return "changed"
	}
	return value
}

// The projection borrows the grant strings and the caller's two formatting buffers.
@(private)
project_grant :: proc(g: rh.Native_Grant, operation, payment: []byte) -> (out: Grant) {
	#partial switch typed in g.service {
	case rh.Native_Wrike_Grant:
		out = {arm = "Wrike", operation = qualified("wrike", wrike.get(typed.operation).name, operation), account = typed.account,
			readerAccount = typed.reader_account, readerRight = typed.reader_grant, approvalId = approval_id(typed.apply), confirmation = confirmation(typed.confirm)}
	case rh.Resend_Grant:
		out = {arm = "Resend", operation = qualified("resend", resend.get(typed.operation).name, operation), account = typed.account,
			readerAccount = typed.state_account, readerRight = typed.state_grant, approvalId = approval_id(typed.apply), confirmation = confirmation(typed.confirm)}
		out.readPath = typed.read_grant
		switch typed.read_grant {
		case INPUT_PATH: out.readPath = "input"
		case OTHER_PATH: out.readPath = "other-input"
		}
		if typed.paid {out.payment = "paid-send"}
	case rh.DocumentOCR_Grant:
		out = {arm = "DocumentOCR", account = typed.account, readerAccount = typed.reader_account,
			readerRight = typed.reader_grant, storageAccount = typed.storage_account, bucketRight = typed.storage_grants[0],
			objectRight = typed.storage_grants[1], listRight = typed.storage_grants[2], approvalId = approval_id(typed.apply), confirmation = confirmation(typed.confirmation)}
		if ocr.get(typed.operation).operation == "projects.locations.processors.batchProcess" {out.operation = OCR}
		if typed.reader_grant == ocr.OPERATION_GET {out.readerRight = "operations.get"}
		if typed.paid {out.payment = "ocr-paid"}
	case rh.Gmail_Action_Grant:
		out = {arm = "Gmail_Action", operation = qualified("gmail", gmail.get(typed.operation).name, operation), account = typed.account,
			approvalId = approval_id(typed.apply), confirmation = confirmation(typed.confirm)}
		if typed.allowance != .None {out.payment = fmt.bprintf(payment, "%v", typed.allowance)}
	case:
		if g.gmail != .Invalid {
			return {arm = "Gmail", operation = fp.native_op_name(g.gmail), account = g.account,
				approvalId = approval_id(g.apply), confirmation = confirmation(g.confirm)}
		}
		if g.connector != .Invalid {
			return {arm = "Google_Service", operation = qualified("google-service", google.get(g.connector).suffix, operation), account = g.account}
		}
		out.arm = "None"
	}
	return
}

// Keep the complete projection in the driver through the row comparison.
// The parsed request and typed grant may still borrow the probe's argv.
@(private)
observe_grant :: proc(c: Trace_Context, d: ^Driver, g: rh.Native_Grant) -> bool {
	operation: [128]byte
	payment: [32]byte
	projected := project_grant(g, operation[:], payment[:])
	remaining := d.grant_text[:]
	for field in ([?]^string{&projected.arm, &projected.operation, &projected.account,
		&projected.readerAccount, &projected.readerRight, &projected.readPath, &projected.storageAccount,
		&projected.bucketRight, &projected.objectRight, &projected.listRight, &projected.payment,
		&projected.approvalId, &projected.confirmation}) {
		size := len(field^)
		if size > len(remaining) {return failure(c, "observed.grant", "projection exceeds fixture storage")}
		if size == 0 {continue}
		copy(remaining[:size], field^)
		field^ = string(remaining[:size])
		remaining = remaining[size:]
	}
	d.state.observed.grant = projected
	return true
}

@(private)
matches :: proc(g: ^rh.Native_Grant, op: fp.Native_Op, view: fp.Native_View) -> bool {
	if g.service != nil {return rh.native_service_grant_matches(&g.service, op, view)}
	// The legacy match helpers are private. Compare the parsed typed
	// operation/account against the actual lowered view; the host probe
	// exercises the private Gmail admission through execute_catalog.
	#partial switch v in view {
	case fp.Gmail_View: return fp.gmail_view_valid(op, v) && g.gmail == op && g.account == v.account
	case fp.Google_Service_View: return g.connector == v.operation && g.account == v.account && v.version == google.VERSION
	}
	return false
}

@(private)
// The returned request and grant borrow args. A grammar refusal is itself
// an observation; false signals failure to record the observation.
parse_probe :: proc(c: Trace_Context, d: ^Driver, args: []string, verb: string) -> (rh.Request, rh.Native_Grant, bool) {
	req, kind := rh.parse_request(verb, args)
	out := &d.state.observed
	out.parseKind = fmt.bprintf(d.parse_kind[:], "%v", kind)
	if kind != .Ok {return req, {}, true}
	grant := typed_grant(req.native)
	out.structural = "Matched" if matches(&grant, d.op, d.view) else "Mismatch"
	return req, grant, observe_grant(c, d, grant)
}

@(private)
selector_probe :: proc(c: Trace_Context, d: ^Driver, input: Input) -> bool {
	row, variant := input.selector, input.variant
	if !(is_saved(row) || row == WRIKE_UPDATE) ||
	   variant != "exact" && (row != input.saved || !(contains(common_variants[:], variant) ||
	     is_mutation(row) && contains(approval_variants[:], variant) || contains(selector_variants(row), variant))) {
		return failure(c, "inp.variant", "invalid selector action %v", input)
	}
	selector_buf: [128]byte
	tail: [48]string
	args: [64]string
	n := copy(args[:], []string{"--store", "/private/flowproof/unused", "--run-id", "1"})
	count := selector_args(row, variant, &selector_buf, &tail)
	n += copy(args[n:], tail[:count])
	_, _, ok := parse_probe(c, d, args[:n], "resume")
	return ok
}
