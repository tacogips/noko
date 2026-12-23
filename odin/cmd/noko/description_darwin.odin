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
description_refuse :: proc(refusal: description.Refusal) -> int {
	text := "unavailable"
	switch refusal {
	case .None: return 0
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
	case .Too_Large: text = "report is too large"
	case .Out_Of_Memory: text = "out of memory"
	}
	_ = pdfcli.write_all(.Err, "noko: workflow description: ")
	_ = pdfcli.write_all(.Err, text)
	_ = pdfcli.write_all(.Err, "\n")
	return 2 if refusal == .Invalid_Patch else 1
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
		return description_refuse(.Out_Of_Memory)
	case .Ok:
	}
	root, valid := catalog_read_root()
	if !valid {
		_ = pdfcli.write_all(.Err, "noko: workflow description: catalog unavailable\n")
		return 1
	}
	defer catalog_close_root(root)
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
	report, refusal := description.describe(request, {read = caller.read, source = caller.source}, {
		found = read_error == .None,
		current = detail.current,
		active = detail.active,
		authority = detail.authority,
		bound_authority = owner.root.authority,
		id = string(detail.id[:detail.id_len]),
		sequence = detail.sequence,
		digest = detail.revision,
		source = detail.bytes,
	}, context.allocator)
	defer description.release(&report)
	// An absent head has no authority to compare. It stays one masked result.
	quarantined := owner.quarantined
	if catalog.close(&owner) != .None || quarantined {
		_ = pdfcli.write_all(.Err, "noko: workflow description: catalog close failed\n")
		return 1
	}
	if report.warning == .Host_Unavailable {
		if !pdfcli.write_all(.Err, "warning: host inventory unavailable\n") { return 1 }
	}
	if refusal != .None { return description_refuse(refusal) }
	if !pdfcli.write_all(.Out, string(report.bytes[:])) {
		_ = pdfcli.write_all(.Err, "noko: workflow description: writing the result failed\n")
		return 1
	}
	return 0
}
