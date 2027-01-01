#+build darwin
package main

// The direct `noko workflow list|show|update|delete|import|export` commands. Parsing and every
// decision live in workflowcli. This host only reads, publishes and writes. See
// docs/migration/noko-legacy-workflowcli-compatibility.md.

import "core:crypto"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:slice"
import "core:sys/posix"
import catalog "../../catalog"
import fr "../../flowrun"
import pdfcli "../../pdfcli"
import pkglocal "../../pkgstore/local"
import workflowcli "../../workflowcli"

@(private = "file")
PRINCIPAL :: "local"
@(private = "file")
ACTOR :: "cli"
@(private = "file")
UPDATE_OPERATION :: "update"
@(private = "file")
UPDATE_REASON :: "CLI workflow update"
@(private = "file")
DELETE_REASON :: "CLI workflow delete"
@(private = "file")
STDIN_PATH :: "-"
@(private = "file")
DIAGNOSTIC_LIMIT :: 512

// The least rights each command needs.
workflow_cli_caller :: proc(request: workflowcli.Request) -> catalog.Caller {
	caller := catalog.Caller{principal = PRINCIPAL, read = true}
	switch request.verb {
	case .List:
		caller.source = request.has_description
	case .Show:
		caller.source = true
	case .Update:
		caller.source, caller.author = true, true
	case .Delete:
		caller.delete = true
	case .Import:
		caller.read, caller.author = false, true
	case .Export:
		caller.source = true
	}
	return caller
}

@(private = "file")
context_of :: proc(caller: catalog.Caller) -> workflowcli.Caller_Context {
	return {read = caller.read, source = caller.source, author = caller.author, delete = caller.delete}
}

workflow_cli_refusal_message :: proc(refusal: workflowcli.Refusal, id, authored: string, a: mem.Allocator) -> string {
	switch refusal {
	case .Id_Mismatch:
		return strings.concatenate({"replacement workflow id '", authored, "' does not match target '", id, "'"}, a)
	case .Missing:
		return strings.concatenate({"unknown workflow '", id, "'"}, a)
	case .Ownership:
		return strings.concatenate({"ownership conflict: workflow '", id, "' is not user-owned"}, a)
	case .Stale_Revision:
		return "definition revision conflict"
	case .Forbidden:
		return "Unauthorized"
	case .None, .Removed_Flag, .Usage:
	}
	return "invalid workflow command"
}

// The refusal a storage error stands for. None keeps the catalog diagnostic.
workflow_cli_storage_refusal :: proc(err: catalog.Error) -> workflowcli.Refusal {
	#partial switch err {
	case .Missing:
		return .Missing
	case .Reserved:
		return .Ownership
	case .Conflict:
		return .Stale_Revision
	}
	return .None
}

@(private)
workflow_cli_say :: proc(message: string) -> int {
	line := message[:min(len(message), DIAGNOSTIC_LIMIT)]
	_ = pdfcli.write_all(.Err, line)
	_ = pdfcli.write_all(.Err, "\n")
	return 1
}

@(private = "file")
refuse :: proc(refusal: workflowcli.Refusal, id, authored: string, a: mem.Allocator) -> int {
	return workflow_cli_say(workflow_cli_refusal_message(refusal, id, authored, a))
}

@(private = "file")
storage_refuse :: proc(err: catalog.Error, id: string, a: mem.Allocator) -> int {
	refusal := workflow_cli_storage_refusal(err)
	if refusal == .None {
		return catalog_exit(err)
	}
	return refuse(refusal, id, "", a)
}

// Everything up to the limit of one catalog item. A longer stream is refused.
workflow_cli_read_bounded :: proc(fd: posix.FD, limit: int, a: mem.Allocator) -> (data: []u8, ok: bool) {
	buffer, err := make([]u8, limit + 1, a)
	if err != nil {
		return nil, false
	}
	used := 0
	for used < len(buffer) {
		// A typed local keeps len from taking the unsigned type of the argument.
		remaining := len(buffer) - used
		n := posix.read(fd, raw_data(buffer[used:]), uint(remaining))
		if n < 0 {
			return nil, false
		}
		if n == 0 {
			break
		}
		used += int(n)
	}
	if used > limit {
		return nil, false
	}
	return buffer[:used], true
}

// `-` is stdin. A path is a bounded regular file with no link on its way.
workflow_cli_load :: proc(path: string, a: mem.Allocator) -> (data: []u8, ok: bool) {
	limit := catalog.default_limits().max_item_bytes
	if path == STDIN_PATH {
		return workflow_cli_read_bounded(posix.FD(0), limit, a)
	}
	cwd: [CATALOG_PATH_MAX]u8
	if posix.getcwd(raw_data(cwd[:]), len(cwd)) == nil {
		return nil, false
	}
	full := definition_cli_path(string(cstring(raw_data(cwd[:]))), path, a) or_return
	top := i32(posix.open("/", {.DIRECTORY, .CLOEXEC}, {}))
	if top < 0 {
		return nil, false
	}
	defer _ = posix.close(posix.FD(top))
	bytes, err := catalog.read_input_file(top, full[1:], nil, a)
	return bytes, err == .None
}

@(private)
workflow_cli_digest_text :: proc(digest: catalog.Digest, a: mem.Allocator) -> string {
	buffer: [64]u8
	return strings.clone(hex_digest(buffer[:], digest), a)
}

@(private = "file")
record_of :: proc(id: string, head: catalog.Registry_Head) -> workflowcli.Record_Meta {
	return {
		id = id, present = true, live = true, own_authority = true, source_kind = .User,
		user_owned = true, claimed = head.claimed, active = head.active, revision = head.sequence,
	}
}

// The stored facts of one workflow. An absent or deleted one is not present. A
// live row the registry does not serve is not user-owned.
@(private = "file")
current_record :: proc(owner: ^catalog.Owner, caller: catalog.Caller, id: string, a: mem.Allocator) -> (record: workflowcli.Record_Meta, err: catalog.Error) {
	found, registry_error := catalog.registry_detail(owner, caller, id, false, a)
	if registry_error == .None {
		return record_of(id, found.head), .None
	}
	if registry_error != .Missing {
		return {}, registry_error
	}
	if !catalog.valid_id(id) {
		return {}, .None
	}
	detail, detail_error := catalog.detail_inputs(owner, caller, id, {}, false, {}, a)
	catalog.release_detail(&detail)
	#partial switch detail_error {
	case .Missing:
		return {}, .None
	case .None, .Conflict:
		return {id = id, present = true, live = true, own_authority = true, source_kind = .Package}, .None
	}
	return {}, detail_error
}

@(private)
Visible_List_Item :: struct {
	record: workflowcli.Record_Meta,
	revision: catalog.Digest,
	source: []u8,
	package_row: ^pkglocal.Visible_Workflow,
}

@(private)
Visible_List_Use :: proc(user: rawptr, rows: []Visible_List_Item, host: ^Visible_Workflow_Host) -> string

@(private)
with_visible_list :: proc(owner: ^catalog.Owner, caller: catalog.Caller, host: ^Visible_Workflow_Host, request: workflowcli.Request, a: mem.Allocator, user: rawptr, use: Visible_List_Use) -> (string, catalog.Error) {
	observed: pkglocal.Visible_Read
	defer pkglocal.visible_read_destroy(&observed)
	if problem := visible_package_read(host, &observed, "", false); problem != "" {return problem, .None}
	summaries: []catalog.Registry_Summary
	defer catalog.release_registry_summaries(summaries, a)
	if owner != nil && request.scope == .Auto {
		err: catalog.Error
		summaries, err = catalog.registry_summaries(owner, caller, request.has_description, a)
		if err != .None {return "", err}
	}
	rows, failed := make([dynamic]Visible_List_Item, 0, len(summaries) + len(observed.rows), a)
	if failed != nil {return "Out_Of_Memory", .None}
	defer delete(rows)
	for summary in summaries {
		record := record_of(summary.head.id, summary.head)
		if workflowcli.is_visible(record, request.scope, host.caller) {
			if _, err := append(&rows, Visible_List_Item{record = record, revision = summary.revision, source = summary.bytes}); err != nil {
				return "Out_Of_Memory", .None
			}
		}
	}
	for &p in observed.rows {
		record := package_workflow_record(p)
		if workflowcli.is_visible(record, request.scope, host.caller) {
			if _, err := append(&rows, Visible_List_Item{record = record, revision = p.revision, source = p.source, package_row = &p}); err != nil {
				return "Out_Of_Memory", .None
			}
		}
	}
	slice.sort_by(rows[:], proc(a, b: Visible_List_Item) -> bool {return a.record.id < b.record.id})
	for row, i in rows {
		if i > 0 && rows[i - 1].record.id == row.record.id {return VISIBLE_CONFLICT, .None}
	}
	return use(user, rows[:], host), .None
}

@(private = "file")
Visible_List_Output :: struct {
	request: workflowcli.Request,
	a: mem.Allocator,
	text: string,
}

@(private = "file")
format_visible_list :: proc(user: rawptr, rows: []Visible_List_Item, host: ^Visible_Workflow_Host) -> string {
	out := (^Visible_List_Output)(user)
	request, a := out.request, out.a
	items, items_err := make([dynamic]workflowcli.Item, 0, len(rows), a)
	if items_err != nil {return "Out_Of_Memory"}
	for row in rows {
		record := row.record
		if request.has_description {
			_, description, has_description, ok := workflowcli.definition_facts(string(row.source), a)
			if !ok {return "cannot read workflow description"}
			record.description, record.has_description = description, has_description
		}
		if workflowcli.matches_list_filter(record, request, host.caller) {
			digest := workflow_cli_digest_text(row.revision, a)
			if len(digest) != 64 {return "Out_Of_Memory"}
			if _, err := append(&items, workflowcli.Item{meta = record, digest = digest}); err != nil {
				return "Out_Of_Memory"
			}
		}
	}
	formatted, ok := workflowcli.format_list_checked(items[:], request.output, a)
	out.text = formatted
	return "" if ok else "cannot format workflow list"
}

@(private = "file")
run_list :: proc(owner: ^catalog.Owner, caller: catalog.Caller, host: ^Visible_Workflow_Host, request: workflowcli.Request, a: mem.Allocator) -> (output: string, code: int) {
	result := Visible_List_Output{request = request, a = a}
	problem, storage := with_visible_list(owner, caller, host, request, a, &result, format_visible_list)
	if storage != .None {return "", catalog_exit(storage)}
	if problem != "" {return "", workflow_cli_say(problem)}
	return result.text, 0
}

@(private = "file")
run_show :: proc(owner: ^catalog.Owner, caller: catalog.Caller, host: ^Visible_Workflow_Host, request: workflowcli.Request, a: mem.Allocator) -> (output: string, code: int) {
	found: catalog.Registry_Detail
	user_present := false
	if owner != nil && request.scope == .Auto {
		err: catalog.Error
		found, err = catalog.registry_detail(owner, caller, request.id, true, a)
		if err != .None && err != .Missing {return "", catalog_exit(err)}
		user_present = err == .None
	}
	observed: pkglocal.Visible_Read
	defer pkglocal.visible_read_destroy(&observed)
	p, problem := visible_package_lookup(host, &observed, request.scope, request.id, user_present)
	if problem != "" {return "", workflow_cli_say(problem)}
	record: workflowcli.Record_Meta
	revision, source := found.revision, found.bytes
	if p != nil {
		record, revision, source = package_workflow_record(p^), p.revision, p.source
	} else if user_present {
		record = record_of(request.id, found.head)
	} else if owner == nil {
		return "", workflow_cli_say("noko: workflow: " + NO_WORKFLOW_TEXT)
	}
	if refusal := workflowcli.decide_show(record, request.scope, host.caller); refusal != .None {
		return "", refuse(refusal, request.id, "", a)
	}
	digest := workflow_cli_digest_text(revision, a)
	if len(digest) != 64 {return "", workflow_cli_say("Out_Of_Memory")}
	result, ok := workflowcli.format_show({meta = record, digest = digest}, string(source), request.output, request.compact, a, a)
	if !ok {return "", workflow_cli_say("unsupported definition source")}
	return result, 0
}

@(private = "file")
run_update :: proc(owner: ^catalog.Owner, caller: catalog.Caller, request: workflowcli.Request, source: []u8, authored: string, a: mem.Allocator, reply: mem.Allocator) -> (output: string, code: int) {
	record, err := current_record(owner, caller, request.id, a)
	if err != .None {
		return "", storage_refuse(err, request.id, a)
	}
	if refusal := workflowcli.decide_update(record, request, authored, context_of(caller)); refusal != .None {
		return "", refuse(refusal, request.id, authored, a)
	}
	history, history_error := catalog.definition_cli_history(owner, caller, request.id, a)
	if history_error != .None {
		return "", storage_refuse(history_error, request.id, a)
	}
	defer catalog.release_definition_cli_history(&history)
	publication := catalog.Publish_Request{
		id = request.id, operation = UPDATE_OPERATION, bytes = source,
		version = history.cursor, revision = history.revision,
		reason = UPDATE_REASON, actor = ACTOR,
	}
	// The named fence is checked again inside the publication transaction.
	if request.has_expected_revision {
		publication.revision, publication.named_revision = request.expected_revision, true
	}
	crypto.rand_bytes(publication.request[:])
	result, publish_error := catalog.publish_definition_cli(owner, caller, publication, a)
	if publish_error != .None {
		return "", storage_refuse(publish_error, request.id, a)
	}
	record.revision = result.revision
	item := workflowcli.Item{meta = record}
	digest_buffer: [64]u8
	if request.output == .Json {
		item.digest = hex_digest(digest_buffer[:], result.digest)
	}
	text, ok := workflowcli.format_updated_checked(item, request.output, reply)
	if !ok || text == "" {
		return "", workflow_cli_say("workflow update committed but reply unavailable. Check noko workflow show before retrying.")
	}
	return text, 0
}

@(private = "file")
run_delete :: proc(owner: ^catalog.Owner, caller: catalog.Caller, request: workflowcli.Request, a: mem.Allocator, reply: mem.Allocator) -> (output: string, code: int) {
	record, err := current_record(owner, caller, request.id, a)
	if err != .None {
		return "", storage_refuse(err, request.id, a)
	}
	if refusal := workflowcli.decide_delete(record, context_of(caller)); refusal != .None {
		return "", refuse(refusal, request.id, "", a)
	}
	key: catalog.Request_ID
	crypto.rand_bytes(key[:])
	expected := catalog.Snapshot{authority = owner.root.authority, id = request.id, sequence = record.revision}
	items := [1]catalog.Change_Item{{id = request.id, expected = expected}}
	receipt, apply_error := catalog.apply(owner, caller, key, {intent = .Delete, items = items[:], reason = DELETE_REASON}, a)
	if apply_error != .None {
		return "", storage_refuse(apply_error, request.id, a)
	}
	catalog.release_receipt(&receipt)
	text, ok := workflowcli.format_deleted_checked(request.id, request.output, reply)
	if !ok || text == "" {
		return "", workflow_cli_say("workflow delete committed but reply unavailable. Check noko workflow list before retrying.")
	}
	return text, 0
}

// args starts at the verb and passed workflowcli.claims.
workflow_cli_main :: proc(args: []string) -> int {
	return workflow_cli_main_with_reply(args, nil)
}

// The override's backing arena and allocator state live through command return.
@(private)
workflow_cli_main_with_reply :: proc(args: []string, override_allocator: Maybe(mem.Allocator)) -> int {
	fr.native_ignore_sigpipe()
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		return workflow_cli_say("Out_Of_Memory")
	}
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	reply := override_allocator.? or_else a

	request, refusal, diagnostic := workflowcli.parse(args, a)
	if refusal != .None {
		_ = workflow_cli_say(diagnostic)
		return 2
	}
	#partial switch request.verb {
	case .Import:
		return workflow_import_run(request, a)
	case .Export:
		return workflow_export_run(request, a)
	}
	// Input is read and checked before any storage is opened.
	source: []u8
	authored: string
	if request.verb == .Update {
		loaded, ok := workflow_cli_load(request.path, a)
		if !ok {
			return workflow_cli_say("cannot read input file")
		}
		id, _, _, parsed := workflowcli.definition_facts(string(loaded), a)
		if !parsed {
			return workflow_cli_say("invalid workflow definition")
		}
		source, authored = loaded, id
	}

	access, found := visible_catalog_root()
	if found == .Refused {return 1 if access.fallback else workflow_cli_say("catalog root unavailable")}
	root_open := found == .Ready
	defer if root_open {catalog_close_root(access.root)}
	owner: catalog.Owner
	owner_open := false
	if root_open {
		open_error: catalog.Error
		owner, open_error = visible_catalog_open(access)
		if open_error != .None && !(open_error == .Missing && access.fallback) {return catalog_exit(open_error)}
		owner_open = open_error == .None
	}
	defer if owner_open {_ = catalog.close(&owner)}
	current := &owner if owner_open else nil
	caller := workflow_cli_caller(request)
	host: Visible_Workflow_Host
	if !visible_workflow_init(&host, caller, request.scope) {return workflow_cli_say(VISIBLE_UNAVAILABLE)}

	output: string
	code: int
	switch request.verb {
	case .List:
		output, code = run_list(current, caller, &host, request, a)
	case .Show:
		output, code = run_show(current, caller, &host, request, a)
	case .Update, .Delete:
		user_present := false
		if current != nil {
			record, err := current_record(current, caller, request.id, a)
			if err != .None {return storage_refuse(err, request.id, a)}
			user_present = record.user_owned
		}
		observed: pkglocal.Visible_Read
		defer pkglocal.visible_read_destroy(&observed)
		p, problem := visible_package_lookup(&host, &observed, .Auto, request.id, user_present)
		if problem != "" {return workflow_cli_say(problem)}
		if p != nil {return refuse(.Ownership, request.id, authored, a)}
		if current == nil {return workflow_cli_say("noko: workflow: " + NO_WORKFLOW_TEXT)}
		if request.verb == .Update {
			output, code = run_update(current, caller, request, source, authored, a, reply)
		} else {
			output, code = run_delete(current, caller, request, a, reply)
		}
	case .Import, .Export:
	}
	if code != 0 {return code}
	if owner_open {
		quarantined := owner.quarantined
		close_state, close_error := catalog.close_checked(&owner)
		owner_open = close_state == .Retained
		if close_error != .None || quarantined {return workflow_cli_say("catalog did not close cleanly")}
	}
	if root_open {
		root_open = false
		if !catalog_close_root_checked(access.root) {return workflow_cli_say("catalog did not close cleanly")}
	}
	return 0 if pdfcli.write_all(.Out, output) else 1
}
