#+build darwin
package main

import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import http "../../../vendor/odin-http-client/odin/http"
import office "../../connectors/googledocs"
import spec "../../connectors/googledocs/spec"
import review "../../connectors/productivityreview"
import fp "../../flowplan"
import flowrun "../../flowrun"
import pdfcli "../../pdfcli"
import rh "../../runhost"

@(private)
SHEETS_USAGE :: `noko connector sheets --help --operations
noko connector sheets OP --help --operation
noko connector sheets OP --account A --grant OP --plan --snapshot TOKEN --step STEP
noko connector sheets OP --account A --grant OP --status ID
Use --connector-read-grant ABS for a plan that reads an input-file.
`

@(private)
Sheets_CLI_Mode :: enum u8 {Invalid, Plan, Status}

@(private)
Sheets_CLI_Selection :: struct {
	mode: Sheets_CLI_Mode,
	operation: spec.ID,
	account, snapshot, step, status_id, read_path: string,
}

@(private)
sheets_cli_parse :: proc(args: []string) -> (Sheets_CLI_Selection, bool) {
	if len(args) < 7 || len(args) > 12 {return {}, false}
	id := spec.sheets_resolve(args[0])
	if spec.identity(id).effect != .Change {return {}, false}
	s := Sheets_CLI_Selection{operation = id}
	grant: string
	for i := 1; i < len(args); i += 1 {
		key := args[i]
		if key == "--plan" {
			if s.mode != .Invalid {return {}, false}
			s.mode = .Plan
			continue
		}
		if i + 1 >= len(args) || args[i + 1] == "" {return {}, false}
		value := args[i + 1]
		i += 1
		field: ^string
		switch key {
		case "--account": field = &s.account
		case "--grant": field = &grant
		case "--snapshot": field = &s.snapshot
		case "--step": field = &s.step
		case "--connector-read-grant": field = &s.read_path
		case "--status":
			if s.mode != .Invalid {return {}, false}
			s.mode = .Status
			field = &s.status_id
		case: return {}, false
		}
		if field^ != "" {return {}, false}
		field^ = value
	}
	if grant != args[0] || !spec.sheets_account(s.account) {return {}, false}
	switch s.mode {
	case .Invalid: return {}, false
	case .Status:
		if s.snapshot != "" || s.step != "" || s.read_path != "" || !spec.sheets_hex(s.status_id, 32) {return {}, false}
	case .Plan:
		if s.snapshot == "" || s.step == "" || !spec.sheets_input_allowed(spec.sheets_row(id), s.read_path) {return {}, false}
	}
	return s, true
}

@(private)
sheets_cli_denied :: proc() -> int {
	return service_error("noko: sheets: saved authority or input refused\n", 3)
}

@(private)
sheets_write_json :: proc(value: any) -> int {
	bytes, err := json.marshal(value)
	if err != nil {return 1}
	defer delete(bytes)
	if !pdfcli.write_all(.Out, string(bytes)) || !pdfcli.write_all(.Out, "\n") {return 1}
	return 0
}

@(private)
Sheets_Preview_Reply :: struct {
	id, confirmation, account, operation, role, step, method: string,
	spreadsheet, destination, range, title, sheet: string,
	value_input: string `json:"valueInputOption"`,
	input_sha256: string `json:"inputSha256"`,
	digest: string `json:"requestSha256"`,
	body_bytes: int `json:"bodyBytes"`,
	expires: i64 `json:"expiresAt"`,
}

@(private)
sheets_cli_preview :: proc(ctx: rawptr, preview: rh.Native_Connector_Preview, op: fp.Native_Op, raw: fp.Native_View) -> int {
	selection := (^Sheets_CLI_Selection)(ctx)
	view, typed := raw.(fp.Sheets_View)
	change := spec.identity(view.operation).effect == .Change
	if op != .Sheets || !typed || !change || !sheets_preview_valid(preview) ||
	   view.operation != selection.operation || view.account != selection.account ||
	   view.options[.Input_File] != selection.read_path || !fp.sheets_view_valid(view) {return sheets_cli_denied()}
	a := context.allocator
	home, found := sheets_home(a)
	defer delete(home, a)
	if !found {return sheets_cli_denied()}
	account, opened := sheets_account_open(home, view.account, view.operation)
	if !opened {return sheets_cli_denied()}
	defer if account.store.app_open {_ = gmail_workflow_store_close(&account.store)}
	input: office.Saved_Input
	defer if input.open {_ = office.saved_input_close(&input)}
	prepared, status := sheets_prepare(view, selection.read_path, {}, &input, a)
	if status != .Ok {return sheets_cli_denied()}
	defer office.prepared_destroy(&prepared)
	headers: [4]http.Field
	scratch: [80]u8
	request, projected := office.saved_request(&prepared, &headers, &scratch)
	if !projected {return sheets_cli_denied()}
	subject, valid := sheets_subject(&account, view, selection.read_path, preview, request)
	if !valid || !sheets_account_live(&account) || input.open && !office.saved_input_live(&input, {nil, office_input_active}) {return sheets_cli_denied()}
	reviews, ready := review.open_at(account.store.app, true)
	if !ready {return sheets_cli_denied()}
	approval, saved := review.save(&reviews, subject, {request.body, request.upload}, sheets_now(nil))
	bound := sheets_account_live(&account)
	review_closed := review.close(&reviews)
	account_closed := gmail_workflow_store_close(&account.store)
	input_closed := office.saved_input_close(&input)
	if !saved || !bound || !review_closed || !account_closed || !input_closed {return sheets_cli_denied()}
	id, id_error := hex.encode(approval.id[:], a)
	if id_error != nil {return 1}
	defer delete(id, a)
	confirmation, confirmation_error := hex.encode(approval.confirmation[:], a)
	if confirmation_error != nil {return 1}
	defer delete(confirmation, a)
	digest, digest_error := hex.encode(subject.request[:], a)
	if digest_error != nil {return 1}
	defer delete(digest, a)
	mode, checked := office.sheets_saved_value_input(view.operation, request.body, view.options[.Value_Input])
	if !checked {return sheets_cli_denied()}
	reply := Sheets_Preview_Reply{
		id = string(id), confirmation = string(confirmation), account = view.account, operation = request.identity.suffix,
		role = "writer", step = preview.step, method = "PUT" if request.method == .PUT else "POST",
		spreadsheet = view.options[.Spreadsheet_Id], destination = view.options[.Destination], range = view.options[.Range],
		title = view.options[.Title], sheet = view.options[.Sheet_Id], value_input = mode,
		input_sha256 = view.input_sha256, digest = string(digest), body_bytes = len(request.body), expires = approval.expires,
	}
	return sheets_write_json(reply)
}

@(private)
sheets_state_text :: proc(state: review.State) -> string {
	switch state {
	case .Unavailable: return ""
	case .Ready: return "ready"
	case .Expired: return "expired"
	case .Unknown: return "unknown"
	case .Rejected: return "rejected"
	case .Accepted_Unread: return "accepted_unread"
	case .Pending: return "pending"
	case .Partial: return "partial"
	case .Applied: return "applied"
	case .Not_Sent: return "not_sent"
	}
	return ""
}

@(private)
sheets_cli_status :: proc(selection: Sheets_CLI_Selection) -> int {
	a := context.allocator
	home, found := sheets_home(a)
	defer delete(home, a)
	id: review.ID
	_, decoded := hex.decode_into_buffer(transmute([]u8)selection.status_id, id[:])
	if !found || !decoded || id == {} {return sheets_cli_denied()}
	account, opened := sheets_account_open(home, selection.account, selection.operation)
	if !opened {return sheets_cli_denied()}
	defer if account.store.app_open {_ = gmail_workflow_store_close(&account.store)}
	reviews, ready := review.open_at(account.store.app, false)
	if !ready {return sheets_cli_denied()}
	row := spec.identity(selection.operation)
	receipt, state := review.status(&reviews, id, {.Sheets, row.qualified, account.seal}, sheets_now(nil))
	bound := sheets_account_live(&account)
	review_closed := review.close(&reviews)
	account_closed := gmail_workflow_store_close(&account.store)
	label := sheets_state_text(state)
	if label == "" || !bound || !review_closed || !account_closed {return sheets_cli_denied()}
	n := 0
	for n < len(receipt.id) && receipt.id[n] != 0 {n += 1}
	return sheets_write_json(struct{id, account, operation, state, resource: string, bytes, count: u64}{
		selection.status_id, selection.account, row.suffix, label, string(receipt.id[:n]),
		u64(receipt.bytes), u64(receipt.count),
	})
}

@(private)
sheets_workflow_run_cli :: proc(args: []string) -> (int, bool) {
	if len(args) == 0 || args[0] != "sheets" {return 0, false}
	s, valid := sheets_cli_parse(args[1:])
	if !valid {return service_error("noko: sheets: invalid saved operation arguments\n", 2), true}
	flowrun.native_ignore_sigpipe()
	switch s.mode {
	case .Plan: return with_service_step(s.snapshot, s.step, &s, sheets_cli_preview), true
	case .Status: return sheets_cli_status(s), true
	case .Invalid: return 2, true
	}
	return 2, true
}

@(private)
sheets_workflow_help :: proc(args: []string) -> (int, bool) {
	if len(args) == 0 || args[0] != "sheets" {return 0, false}
	if len(args) == 2 && args[1] == "--help" {return help_write(SHEETS_USAGE), true}
	if len(args) == 3 && args[1] == "--help" && args[2] == "--operations" {
		flowrun.native_ignore_sigpipe()
		for id in spec.ID {
			row := spec.sheets_row(id)
			if row.id == .Invalid {continue}
			if !pdfcli.write_all(.Out, spec.identity(id).qualified) || !pdfcli.write_all(.Out, "\n") {return 1, true}
		}
		return 0, true
	}
	if len(args) != 4 || args[2] != "--help" || args[3] != "--operation" {return 0, false}
	id := spec.sheets_resolve(args[1])
	row := spec.sheets_row(id)
	if row.id == .Invalid {return service_error("noko: sheets: unknown saved operation\n", 2), true}
	identity := spec.identity(id)
	a := context.allocator
	description := fmt.aprintf("%s\nRole %s, effect %s\nRun grant --connector-grant %s@ACCOUNT\n",
		identity.qualified, "writer" if identity.role == .Writer else "reader",
		"change" if identity.effect == .Change else "read", identity.qualified, allocator = a)
	if description == "" {return 1, true}
	defer delete(description, a)
	flowrun.native_ignore_sigpipe()
	if !pdfcli.write_all(.Out, description) {return 1, true}
	for option in spec.Option {
		if option not_in (row.required + row.optional + row.one_of) {continue}
		label := "required" if option in row.required else "one of" if option in row.one_of else "optional"
		if !pdfcli.write_all(.Out, label) || !pdfcli.write_all(.Out, " ") ||
		   !pdfcli.write_all(.Out, spec.SHEETS_NAMES[option]) || !pdfcli.write_all(.Out, "\n") {return 1, true}
	}
	if .Input_File in (row.required + row.one_of) &&
	   !pdfcli.write_all(.Out, "An input-file requires inputSha256 and --connector-read-grant ABS.\n") {return 1, true}
	if identity.effect == .Change &&
	   !pdfcli.write_all(.Out, "Preview must issue --connector-apply ID and --connector-confirm DIGEST before run.\n") {return 1, true}
	example := fmt.aprintf("Loopback fixture example\nnoko workflow run --store /absolute/test-runs --run-id 11 --catalog-snapshot TOKEN --authorize-launch --connector-grant %s@fixture-sheets",
		identity.qualified, allocator = a)
	if example == "" {return 1, true}
	defer delete(example, a)
	if !pdfcli.write_all(.Out, example) {return 1, true}
	if .Input_File in row.required && !pdfcli.write_all(.Out, " --connector-read-grant /absolute/input.json") {return 1, true}
	if identity.effect == .Change && !pdfcli.write_all(.Out, " --connector-apply ID --connector-confirm DIGEST") {return 1, true}
	return help_write("\nSee docs/migration/sheets-saved-workflows.md for the fixture definition.\n"), true
}
