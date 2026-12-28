#+build darwin
package main

// Caller-visible definition reads: inspect, usage and status over the private
// configured catalog. Nothing here writes, initializes or repairs a store.

import catalog "../../catalog"
import description "../../workflowdescription"
import fr "../../flowrun"
import pdfcli "../../pdfcli"

DESCRIPTION_USAGE :: "usage: noko workflow (inspect|usage|status) ID [--scope auto|user|project] [--working-dir DIR] [--host HOST] [--strict-host] [--output text|json|jsonl] [--structure] [--executable] [--node-patch JSON]\n"

@(private="file")
description_message :: proc(refusal: description.Refusal) -> string {
	text := "unavailable"
	switch refusal {
	case .None: return ""
	// Hidden, wrong scope and missing targets share one result.
	case .Hidden: text = "not found"
	case .Unauthorized: text = "not authorized"
	case .Inactive: text = "inactive"
	case .Invalid: text = "invalid definition"
	case .Invalid_Patch: text = "invalid node patch"
	case .Unknown_Node: text = "unknown node in patch"
	case .Frozen_Model: text = "model is frozen"
	case .Unsupported_Sandbox: text = "sandbox patches are unsupported"
	case .Unsupported_Executable: text = "executable validation of a patch is unsupported"
	case .Not_Executable: text = "definition is not executable offline"
	case .Host_Unavailable: text = "host inventory unavailable"
	case .Host_Missing: text = "required environment is missing"
	case .Too_Large: text = "report is too large"
	case .Out_Of_Memory: text = "out of memory"
	}
	return text
}

@(private)
publish_description :: proc(request: description.Request, report: description.Report, refusal: description.Refusal) -> int {
	if report.warning == .Host_Unavailable {
		if !pdfcli.write_all(.Err, "warning: host inventory unavailable\n") {return 1}
	}
	if len(report.warning_bytes) != 0 {
		if !pdfcli.write_all(.Err, string(report.warning_bytes[:])) {return 1}
	}
	if refusal != .None {
		if request.verb == .Validate {return publish_validation_issue(request.format, refusal)}
		for part in ([]string{"noko: workflow description: ", description_message(refusal), "\n"}) {
			if !pdfcli.write_all(.Err, part) {return 1}
		}
		return 2 if refusal == .Invalid_Patch else 1
	}
	if !pdfcli.write_all(.Out, string(report.bytes[:])) {
		_ = pdfcli.write_all(.Err, "noko: workflow description: writing the result failed\n")
		return 1
	}
	return 0
}

@(private = "file")
publish_validation_issue :: proc(format: description.Format, refusal: description.Refusal) -> int {
	path, code := "/", "invalidDefinition"
	switch refusal {
	case .Invalid:
	case .Unknown_Node, .Frozen_Model, .Unsupported_Sandbox, .Unsupported_Executable:
		path, code = "/nodePatch", "invalidPatch"
	case .Not_Executable: code = "notExecutable"
	case .Host_Unavailable, .Host_Missing: path, code = "/requiredEnvironment", "hostCompatibility"
	case .Invalid_Patch:
		_ = pdfcli.write_all(.Err, VALIDATION_USAGE)
		return 2
	case .None, .Unauthorized, .Hidden, .Inactive, .Too_Large, .Out_Of_Memory:
		for part in ([]string{"noko: workflow validate: ", description_message(refusal), "\n"}) {
			if !pdfcli.write_all(.Err, part) {return 1}
		}
		return 1
	}
	// All parts are fixed vocabulary. Stage the complete record for one write.
	buffer: [512]u8
	n := 0
	parts: []string
	switch format {
	case .Text:
		parts = {path, ": ", description_message(refusal), " (", code, ")\n"}
	case .Json:
		parts = {`{"diagnostics":[{"code":"`, code, `","message":"`, description_message(refusal), `","path":"`, path, `"}],"valid":false}`, "\n"}
	case .Jsonl:
		parts = {`{"code":"`, code, `","message":"`, description_message(refusal), `","path":"`, path, `"}`, "\n"}
	}
	for part in parts {
		if len(part) > len(buffer) - n {return 1}
		n += copy(buffer[n:], part)
	}
	if !pdfcli.write_all(.Err if format == .Text else .Out, string(buffer[:n])) {return 1}
	return 1
}

// The report is complete and the owner is closed before anything is published.
description_main :: proc(args: []string) -> int {
	fr.native_ignore_sigpipe()
	request, parsed := description.parse(args, context.allocator)
	switch parsed {
	case .Usage:
		_ = pdfcli.write_all(.Err, DESCRIPTION_USAGE)
		return 2
	case .Out_Of_Memory:
		return publish_description(request, {}, .Out_Of_Memory)
	case .Ok:
	}
	return registered_description(request)
}

@(private)
registered_description :: proc(request: description.Request) -> int {
	root, valid := catalog_read_root()
	if !valid {
		_ = pdfcli.write_all(.Err, "noko: workflow description: catalog unavailable\n")
		return 1
	}
	root_closed := false
	defer if !root_closed {catalog_close_root(root)}
	owner, open_error := catalog.open(root, .Existing, context.allocator)
	if open_error != .None { return catalog_exit(open_error) }

	// The host binds the trusted local owner. No request field grants rights.
	caller := catalog.Caller{principal = "local", read = true, source = true}
	detail, read_error := catalog.detail_inputs(&owner, caller, request.id, {}, true, {}, context.allocator)
	defer catalog.release_detail(&detail)
	if read_error != .None && read_error != .Missing {
		_ = catalog.close(&owner)
		return catalog_exit(read_error)
	}
	report, refusal := checked_description(request, {read = caller.read, source = caller.source}, {
		found = read_error == .None,
		current = detail.current,
		active = detail.active,
		authority = detail.authority,
		bound_authority = owner.root.authority,
		id = string(detail.id[:detail.id_len]),
		sequence = detail.sequence,
		digest = detail.revision,
		source = detail.bytes,
	})
	defer description.release(&report)
	// An absent head has no authority to compare. It stays one masked result.
	quarantined := owner.quarantined
	owner_error := catalog.close(&owner)
	root_closed = true
	if !catalog_close_root_checked(root) || owner_error != .None || quarantined {
		_ = pdfcli.write_all(.Err, "noko: workflow description: catalog close failed\n")
		return 1
	}
	return publish_description(request, report, refusal)
}
