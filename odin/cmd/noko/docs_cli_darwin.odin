#+build darwin
package main

import "core:encoding/json"
import "core:mem"
import "core:os"

import gd "../../connectors/googledocs"
import review "../../connectors/productivityreview"
import spec "../../connectors/googledocs/spec"
import fp "../../flowplan"
import rh "../../runhost"

@(private)
DOCS_HELP :: `Saved Google Docs operations
  noko connector docs --help --operations
  noko connector docs OP --help --operation

Run reads with --connector-grant docs.document_get@ACCOUNT.
Preview a change with --plan --snapshot TOKEN --step STEP before running it.
Use --status ID with the same operation, account and --grant to inspect a change.
`

@(private)
docs_workflow_help :: proc(args: []string) -> (int, bool) {
	if len(args) < 2 || args[0] != "docs" {return 0, false}
	if len(args) == 2 && args[1] == "--help" {return help_write(DOCS_HELP), true}
	if len(args) == 3 && args[1] == "--help" && args[2] == "--operations" {
		return help_write(DOCS_HELP + `
document_get     reader  read    Get one document.
document_create  writer  change  Create a document after private review.
document_update  writer  change  Apply an ordered batch after private review.
`), true
	}
	if len(args) != 4 || args[2] != "--help" || args[3] != "--operation" {return 0, false}
	#partial switch spec.docs_lookup(args[1], false) {
	case .Document_Get:
		return help_write(`docs.document_get (version 1)
Role docs:reader. Reads one document.
Required operand document-id. Optional include-tabs-content ("true" or "false")
and suggestions-view-mode (DEFAULT_FOR_CURRENT_ACCESS, SUGGESTIONS_INLINE,
PREVIEW_SUGGESTIONS_ACCEPTED or PREVIEW_WITHOUT_SUGGESTIONS).
Grant --connector-grant docs.document_get@ACCOUNT.
Offline operands example {"document-id":"D1","include-tabs-content":"true"}
`), true
	case .Document_Create:
		return help_write(`docs.document_create (version 1)
Role docs:writer. Creates one document.
Provide exactly one of title, json or json-file. For json-file include inputSha256
and use --connector-read-grant with the exact path at review, run and reopen.
Preview with noko connector docs document_create --account ACCOUNT --grant document_create --plan --snapshot TOKEN --step STEP.
Run with --connector-grant docs.document_create@ACCOUNT --connector-apply ID --connector-confirm DIGEST.
Offline operands example {"title":"Planning"}
`), true
	case .Document_Update:
		return help_write(`docs.document_update (version 1)
Role docs:writer. Applies a batch to one document.
Provide document-id and exactly one of text, json or json-file. Text inserts at
endOfSegmentLocation. JSON holds an ordered requests array. For json-file include
inputSha256 and use --connector-read-grant with the exact path at review, run and reopen.
Preview with noko connector docs document_update --account ACCOUNT --grant document_update --plan --snapshot TOKEN --step STEP.
Run with --connector-grant docs.document_update@ACCOUNT --connector-apply ID --connector-confirm DIGEST.
Offline operands example {"document-id":"D1","text":"Append this"}
`), true
	}
	return service_error("noko: docs: unknown operation\n", 2), true
}

@(private)
Docs_CLI :: struct {
	operation: spec.ID,
	account, snapshot, step, input, status: string,
}

@(private)
Docs_CLI_Key :: enum {Account, Grant, Plan, Snapshot, Step, Input, Status}

@(private)
docs_cli_parse :: proc(args: []string) -> (Docs_CLI, bool) {
	if len(args) < 2 || args[0] != "docs" {return {}, false}
	op := spec.docs_lookup(args[1], false)
	if spec.identity(op).effect != .Change {return {}, false}
	sel := Docs_CLI{operation = op}
	seen: bit_set[Docs_CLI_Key]
	grant: string
	for i := 2; i < len(args); i += 1 {
		key: Docs_CLI_Key
		switch args[i] {
		case "--account": key = .Account
		case "--grant": key = .Grant
		case "--plan": key = .Plan
		case "--snapshot": key = .Snapshot
		case "--step": key = .Step
		case "--connector-read-grant": key = .Input
		case "--status": key = .Status
		case: return {}, false
		}
		if key in seen {return {}, false}
		seen += {key}
		if key == .Plan {continue}
		i += 1
		if i == len(args) || args[i] == "" {return {}, false}
		switch key {
		case .Account: sel.account = args[i]
		case .Grant: grant = args[i]
		case .Snapshot: sel.snapshot = args[i]
		case .Step: sel.step = args[i]
		case .Input: sel.input = args[i]
		case .Status: sel.status = args[i]
		case .Plan: return {}, false
		}
	}
	if !spec.docs_account_valid(sel.account) || grant != spec.identity(op).suffix {return {}, false}
	if .Status in seen {
		return sel, seen == {.Account, .Grant, .Status} && spec.docs_hex_valid(sel.status, 32)
	}
	if !(seen >= {.Account, .Grant, .Plan, .Snapshot, .Step}) ||
	   .Input in seen && !spec.docs_input_path_valid(sel.input) {return {}, false}
	_, valid := rh.catalog_token_parse(sel.snapshot)
	return sel, valid && rh.catalog_id_valid(sel.step)
}

@(private)
docs_workflow_run_cli :: proc(args: []string) -> (int, bool) {
	if len(args) == 0 || args[0] != "docs" {return 0, false}
	if code, shown := docs_workflow_help(args); shown {return code, true}
	search, valid := docs_cli_parse(args)
	if !valid {return service_error("noko: docs: invalid review or status arguments\n", 2), true}
	if search.status != "" {return docs_workflow_status(search), true}
	return with_service_step(search.snapshot, search.step, &search, docs_preview_visit), true
}

@(private)
docs_preview_visit :: proc(raw: rawptr, preview: rh.Native_Connector_Preview, op: fp.Native_Op, typed: fp.Native_View) -> int {
	args := (^Docs_CLI)(raw)
	view, valid := typed.(fp.Docs_View)
	if !valid || op != .Docs || !fp.docs_view_valid(view) || view.operation != args.operation || view.account != args.account ||
	   spec.identity(view.operation).effect != .Change || spec.docs_value(fp.docs_selection(&view), .Json_File) != args.input {
		return service_error("noko: docs: snapshot step or read grant refused\n", 3)
	}
	pin, pinned := docs_preview_digest(preview)
	_, scope, known := docs_need(view.operation)
	home, present := os.lookup_env_alloc("HOME", context.allocator)
	defer if present {delete(home)}
	if !pinned || !known || !present || !docs_fixture_home(home) {return 3}
	store, opened := gmail_workflow_store_open(home)
	if !opened {return service_error("noko: docs: account unavailable\n", 3)}
	reply, ok := docs_save_preview(&store, home, view, args.input, pin, scope)
	defer delete(reply)
	closed := gmail_workflow_store_close(&store)
	if !ok || !closed {return service_error("noko: docs: review unavailable\n", 3)}
	return docs_cli_reply(reply)
}

@(private)
docs_save_preview :: proc(store: ^Gmail_Workflow_Store, home: string, view: fp.Docs_View, read_path: string,
                          pin: review.Digest, scope: string) -> ([]u8, bool) {
	view := view
	login, bound := docs_summary(store, home, view.account, scope)
	if !bound {return nil, false}
	a := context.allocator
	handle, input_status := office_open_input(read_path, view.input_sha256, spec.DOCS_BODY_LIMIT, {}, a)
	if input_status != .Ok {return nil, false}
	defer if handle.open {_ = gd.saved_input_close(&handle)}
	input := office_input_view(&handle)
	selection := fp.docs_selection(&view)
	prepared, status := gd.prepare_saved(selection, input, a)
	defer gd.prepared_destroy(&prepared)
	if status != .Ok {return nil, false}
	request, subject, projected := docs_request(&prepared, &view, input.input,
		docs_account_digest(store, view.operation, view.account, scope, login), pin)
	if !projected {return nil, false}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, block_allocator = a, array_allocator = a)
	defer mem.dynamic_arena_destroy(&arena)
	summary, described := docs_review_summary(request.body, selection, mem.dynamic_arena_allocator(&arena))
	if !described {return nil, false}
	reviews, opened := review.open_at(store.app, true)
	if !opened {return nil, false}
	current, live := docs_summary(store, home, view.account, scope)
	if !live || current != login || handle.open && !gd.saved_input_live(&handle, {nil, office_input_active}) {
		_ = review.close(&reviews)
		return nil, false
	}
	approval, saved := review.save(&reviews, subject, {request.body, request.upload}, docs_now(nil))
	closed := review.close(&reviews)
	input_closed := gd.saved_input_close(&handle)
	if !saved || !closed || !input_closed {return nil, false}
	id: [32]u8
	confirm, body_digest, request_digest: [64]u8
	digest := docs_hash(request.body)
	result, err := json.marshal(struct {
		operation, account, role, resource, change, apply, confirm, bodySha256, requestSha256: string,
		requests: []string,
		bodyBytes: int,
		issuedAt, expiresAt: i64,
	}{
		operation = subject.operation, account = view.account, role = "docs:writer",
		resource = spec.docs_value(selection, .Document_Id), change = summary.change, requests = summary.requests,
		apply = docs_hex(approval.id[:], id[:]), confirm = docs_hex(approval.confirmation[:], confirm[:]),
		bodySha256 = docs_hex(digest[:], body_digest[:]), requestSha256 = docs_hex(subject.request[:], request_digest[:]),
		bodyBytes = len(request.body), issuedAt = approval.issued, expiresAt = approval.expires,
	}, allocator = a)
	if err != nil {return nil, false}
	return result, true
}

@(private)
Docs_Review_Summary :: struct {
	change: string,
	requests: []string,
}

@(private)
docs_review_summary :: proc(body: []u8, selection: spec.Selection, a: mem.Allocator) -> (Docs_Review_Summary, bool) {
	if selection.operation == .Document_Create {return {"Create a document", nil}, true}
	root, err := json.parse(body, .JSON, true, a)
	if err != .None {return {}, false}
	object, ok := root.(json.Object)
	if !ok {return {}, false}
	requests, listed := object["requests"].(json.Array)
	if !listed || len(requests) > 16384 {return {}, false}
	names, allocated := make([]string, len(requests), a)
	if allocated != nil {return {}, false}
	for value, i in requests {
		item, valid := value.(json.Object)
		if !valid || len(item) != 1 {return {}, false}
		for key in item {names[i] = key}
	}
	change := "Insert text at endOfSegmentLocation" if spec.docs_value(selection, .Text) != "" else "Apply the listed requests in order"
	return {change, names}, true
}

@(private)
docs_workflow_status :: proc(args: Docs_CLI) -> int {
	row := spec.identity(args.operation)
	id: review.ID
	_, scope, known := docs_need(args.operation)
	if !known || row.effect != .Change || !docs_decode_hex(args.status, id[:]) {return 2}
	home, present := os.lookup_env_alloc("HOME", context.allocator)
	defer if present {delete(home)}
	if !present || !docs_fixture_home(home) {return 3}
	store, opened := gmail_workflow_store_open(home)
	if !opened {return service_error("noko: docs: status unavailable\n", 3)}
	receipt, state := docs_status_open(&store, home, row, args, id, scope)
	closed := gmail_workflow_store_close(&store)
	if !closed || state == .Unavailable {return service_error("noko: docs: status unavailable\n", 3)}
	leaf := receipt.id
	n := 0
	for n < len(leaf) && leaf[n] != 0 {n += 1}
	result, err := json.marshal(struct {
		operation, state, documentId: string,
		count, bytes: u64,
	}{
		row.qualified, docs_review_state(state), string(leaf[:n]), u64(receipt.count), u64(receipt.bytes),
	})
	if err != nil {return 1}
	defer delete(result)
	return docs_cli_reply(result)
}

@(private)
docs_status_open :: proc(store: ^Gmail_Workflow_Store, home: string, row: spec.Identity, args: Docs_CLI,
                         id: review.ID, scope: string) -> (review.Receipt, review.State) {
	login, bound := docs_summary(store, home, args.account, scope)
	if !bound {return {}, .Unavailable}
	reviews, opened := review.open_at(store.app, false)
	if !opened {return {}, .Unavailable}
	expected := review.Status_Subject{
		family = .Docs, operation = row.qualified,
		principal = docs_account_digest(store, args.operation, args.account, scope, login),
	}
	receipt, state := review.status(&reviews, id, expected, docs_now(nil))
	closed := review.close(&reviews)
	current, live := docs_summary(store, home, args.account, scope)
	if !closed || !live || current != login {return {}, .Unavailable}
	return receipt, state
}

@(private)
docs_review_state :: proc(state: review.State) -> string {
	switch state {
	case .Unavailable: return "unavailable"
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
	return "unavailable"
}

@(private)
docs_cli_reply :: proc(data: []u8) -> int {
	if code := help_write(string(data)); code != 0 {return code}
	return help_write("\n")
}
