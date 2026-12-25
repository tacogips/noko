#+build darwin
package main

// The direct `noko workflow list|show|update|delete|import|export` commands. Parsing and every
// decision live in workflowcli. This host only reads, publishes and writes. See
// docs/migration/noko-legacy-workflowcli-compatibility.md.

import "core:crypto"
import "core:crypto/sha2"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:sys/posix"
import catalog "../../catalog"
import fr "../../flowrun"
import pdfcli "../../pdfcli"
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

@(private = "file")
run_list :: proc(owner: ^catalog.Owner, caller: catalog.Caller, request: workflowcli.Request, a: mem.Allocator) -> (output: string, code: int) {
	summaries, err := catalog.registry_summaries(owner, caller, request.has_description, a)
	if err != .None {
		return "", catalog_exit(err)
	}
	items := make([dynamic]workflowcli.Item, a)
	for summary in summaries {
		record := record_of(summary.head.id, summary.head)
		if request.has_description {
			_, description, has_description, ok := workflowcli.definition_facts(string(summary.bytes), a)
			record.description, record.has_description = description, ok && has_description
		}
		if workflowcli.matches_list_filter(record, request, context_of(caller)) {
			append(&items, workflowcli.Item{meta = record, digest = workflow_cli_digest_text(summary.revision, a)})
		}
	}
	return workflowcli.format_list(items[:], request.output, a), 0
}

@(private = "file")
run_show :: proc(owner: ^catalog.Owner, caller: catalog.Caller, request: workflowcli.Request, a: mem.Allocator) -> (output: string, code: int) {
	found, err := catalog.registry_detail(owner, caller, request.id, true, a)
	if err != .None && err != .Missing {
		return "", catalog_exit(err)
	}
	record: workflowcli.Record_Meta
	if err == .None {
		record = record_of(request.id, found.head)
	}
	if refusal := workflowcli.decide_show(record, request.scope, context_of(caller)); refusal != .None {
		return "", refuse(refusal, request.id, "", a)
	}
	// The revision digest is the hash of the source that the read verified.
	digest: catalog.Digest
	hash: sha2.Context_256
	sha2.init_256(&hash)
	sha2.update(&hash, found.bytes)
	sha2.final(&hash, digest[:])
	item := workflowcli.Item{meta = record, digest = workflow_cli_digest_text(digest, a)}
	result, ok := workflowcli.format_show(item, string(found.bytes), request.output, request.compact, a, a)
	if !ok {
		return "", workflow_cli_say("unsupported definition source")
	}
	return result, 0
}

@(private = "file")
run_update :: proc(owner: ^catalog.Owner, caller: catalog.Caller, request: workflowcli.Request, source: []u8, authored: string, a: mem.Allocator) -> (output: string, code: int) {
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
	item := workflowcli.Item{meta = record, digest = workflow_cli_digest_text(result.digest, a)}
	return workflowcli.format_updated(item, request.output, a), 0
}

@(private = "file")
run_delete :: proc(owner: ^catalog.Owner, caller: catalog.Caller, request: workflowcli.Request, a: mem.Allocator) -> (output: string, code: int) {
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
	return workflowcli.format_deleted(request.id, request.output, a), 0
}

// args starts at the verb and passed workflowcli.claims.
workflow_cli_main :: proc(args: []string) -> int {
	fr.native_ignore_sigpipe()
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		return workflow_cli_say("Out_Of_Memory")
	}
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)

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

	access, found := catalog_cli_root(.Read)
	if found == .Absent && request.verb == .List {
		// An absent default catalog lists like an empty one.
		return 0 if pdfcli.write_all(.Out, workflowcli.format_list(nil, request.output, a)) else 1
	}
	if found != .Ready {
		if found == .Absent {return workflow_cli_say("noko: workflow: " + NO_WORKFLOW_TEXT)}
		return 1 if access.fallback else workflow_cli_say("catalog root unavailable")
	}
	root := access.root
	defer catalog_close_root(root)
	owner, open_error := catalog_cli_open(access, .Read)
	if open_error == .Missing && access.fallback {
		if request.verb == .List {
			return 0 if pdfcli.write_all(.Out, workflowcli.format_list(nil, request.output, a)) else 1
		}
		return workflow_cli_say("noko: workflow: " + NO_WORKFLOW_TEXT)
	}
	if open_error != .None {
		return catalog_exit(open_error)
	}
	defer _ = catalog.close(&owner)
	caller := workflow_cli_caller(request)

	output: string
	code: int
	switch request.verb {
	case .List:
		output, code = run_list(&owner, caller, request, a)
	case .Show:
		output, code = run_show(&owner, caller, request, a)
	case .Update:
		output, code = run_update(&owner, caller, request, source, authored, a)
	case .Delete:
		output, code = run_delete(&owner, caller, request, a)
	case .Import, .Export:
		// Routed to workflow_transfer_darwin.odin above.
	}
	if code != 0 {
		return code
	}
	// Nothing is printed for a store that did not close cleanly.
	if owner.quarantined || catalog.close(&owner) != .None {
		return workflow_cli_say("catalog did not close cleanly")
	}
	return 0 if pdfcli.write_all(.Out, output) else 1
}
