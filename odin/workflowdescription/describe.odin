package workflowdescription

import "core:fmt"
import "core:mem"
import "../agentaccess"
import fp "../flowplan"

Rights :: struct {read, source: bool}

Package_Provenance :: struct {scope, name: string}

// One observation of a registered snapshot. Strings, source and provenance are borrowed for the call.
Subject :: struct {
	found, current, active: bool,
	origin: Origin,
	authority, bound_authority: [16]u8,
	id: string,
	sequence: i64,
	digest: [32]u8,
	source: []u8,
	provenance: ^Package_Provenance,
}

Refusal :: enum u8 {
	None, Unauthorized, Hidden, Inactive, Invalid, Invalid_Patch, Unknown_Node, Frozen_Model,
	Unsupported_Sandbox, Unsupported_Executable, Not_Executable, Host_Unavailable, Host_Missing, Too_Large, Out_Of_Memory,
}

Warning :: enum u8 {None, Host_Unavailable, Missing_Environment}

// bytes is owned until release. It is empty after any refusal.
Report :: struct {
	bytes, warning_bytes: [dynamic]u8,
	warning: Warning,
}

release :: proc(report: ^Report) {
	delete(report.bytes)
	delete(report.warning_bytes)
	report^ = {}
}

describe :: proc(request: Request, rights: Rights, subject: Subject, a: mem.Allocator) -> (report: Report, refusal: Refusal) {
	return describe_impl(request, rights, subject, {}, {}, true, a)
}

@(private)
describe_impl :: proc(request: Request, rights: Rights, subject: Subject, supplied: Inventory,
                      source: Inventory_Source, offline: bool, a: mem.Allocator) -> (report: Report, refusal: Refusal) {
	file := request.file != ""
	if file {
		if !rights.read || !rights.source {return {}, .Unauthorized}
		if offline || request.verb != .Validate || subject.origin != .File || subject.sequence != 0 ||
		   subject.authority != {} || subject.bound_authority != {} || subject.id != "" ||
		   request.id != "" || request.scope != .Auto {return {}, .Hidden}
	} else {
		access := decide({
			read = rights.read, source = rights.source, found = subject.found,
			same_authority = subject.origin == .Registered && subject.authority == subject.bound_authority,
			same_id = subject.id == request.id, current = subject.current, active = subject.active,
			scope = request.scope, verb = request.verb,
		})
		switch access {
		case .Unauthorized: return {}, .Unauthorized
		case .Hidden: return {}, .Hidden
		case .Inactive: return {}, .Inactive
		case .Allow:
		}
		if subject.sequence < 1 {return {}, .Invalid}
	}

	// Flowplan owns the admitted grammar, references included.
	plan, diagnostic := fp.compile_checked(subject.source, nil, a)
	if diagnostic.code != .None {
		return {}, .Out_Of_Memory if diagnostic.code == .Out_Of_Memory else .Invalid
	}
	defer fp.release(&plan)
	info, summarized := fp.summary(&plan)
	if !summarized || !valid_workflow_id(info.id) || !file && info.id != request.id {return {}, .Invalid}
	if !offline && !file && info.revision != subject.digest {return {}, .Hidden}
	key := Snapshot_Key{subject.origin, subject.authority, info.id, subject.sequence, info.revision}
	doc, json_error := parse_document(string(subject.source), a)
	if json_error != .None {
		return {}, .Out_Of_Memory if json_error == .Out_Of_Memory else .Invalid
	}
	defer destroy_document(&doc)
	if doc.root.kind != .Object {return {}, .Invalid}
	id := member_index(doc.root, "id")
	if id < 0 || doc.root.items[id].kind != .String || doc.root.items[id].text != info.id {return {}, .Invalid}

	payloads := new_value(.Object, a)
	defer {
		for &payload in payloads.items {release_arrays(&payload)}
		release_arrays(&payloads)
	}
	if problem := collect_payloads(&payloads, doc.root, a); problem != .None {return {}, problem}

	patch: Document
	defer destroy_document(&patch)
	if request.has_patch && request.verb != .Status {
		patch, json_error = parse_document(request.patch, a)
		if json_error != .None {
			return {}, .Out_Of_Memory if json_error == .Out_Of_Memory else .Invalid_Patch
		}
		if !decode_patch(patch.root) {return {}, .Invalid_Patch}
		if problem := apply_patch(&payloads, patch.root, a); problem != .None {return {}, problem}
	}
	overlay: fp.Plan
	effective := &plan
	defer fp.release(&overlay)
	if request.executable {
		if offline {
			for entry in patch.root.items {
				if len(entry.items) > 0 {return {}, .Unsupported_Executable}
			}
		} else {
			variant, problem := compile_overlay(subject.source, &plan, patch.root, a)
			if problem != .None {return {}, problem}
			overlay = variant
			if overlay != nil {effective = &overlay}
		}
	}

	local_host := (request.has_host || request.strict_host) &&
		(!request.has_host || request.host == "local" || request.host == "localhost")
	host_storage: [fp.MAX_ENVIRONMENT_NAMES]string
	required: []string
	if local_host {required = required_names(effective, host_storage[:])}
	inventory := supplied
	if offline {
		inventory = {available = true, key = key, caps = {roles = {.Compute, .Assistant, .Reviewer}}, host = {available = true}}
	}
	if source.read != nil && (request.executable || local_host) {
		provided, problem := source.read(source.ctx, key, request.executable, info.agents != 0, local_host, required)
		if problem != .None {return {}, problem}
		inventory = provided
	}
	if (request.executable && inventory.available || local_host && inventory.host.available) && inventory.key != key {
		return {}, .Hidden
	}
	if request.executable {
		if problem := execute_check(effective, info, payloads, inventory); problem != .None {return {}, problem}
	}
	if request.has_host || request.strict_host {
		warning, message, problem := check_host(required, inventory.host if local_host else Host_Names{}, request.strict_host, a)
		if problem != .None {
			if problem == .Host_Missing {return {warning = warning, warning_bytes = message}, problem}
			return {}, problem
		}
		report.warning, report.warning_bytes = warning, message
	}

	if request.verb != .Validate {
		if problem := normalize(&doc.root, a); problem != .None {
			delete(report.warning_bytes)
			return {}, problem
		}
		if problem := fill_access(&doc.root, &payloads, &plan); problem != .None {
			delete(report.warning_bytes)
			return {}, problem
		}
	}

	w: Writer
	w.bytes.allocator = a
	pretty := request.format == .Text
	complete := true
	if request.verb == .Status {
		hex := "0123456789abcdef"
		digest: [64]u8
		for b, i in subject.digest {
			digest[i * 2], digest[i * 2 + 1] = hex[b >> 4], hex[b & 15]
		}
		number: [32]u8
		revision := fmt.bprintf(number[:], "%d", subject.sequence)
		out := new_value(.Object, a)
		defer release_arrays(&out)
		kind := "user"
		scope, package_name := Value{kind = .Null}, Value{kind = .Null}
		if subject.provenance != nil {
			kind = "package"
			scope = {kind = .String, text = subject.provenance.scope}
			package_name = {kind = .String, text = subject.provenance.name}
		}
		complete = set_member(&out, "id", {kind = .String, text = subject.id}) &&
			set_member(&out, "name", {kind = .String, text = subject.id}) &&
			set_member(&out, "active", {kind = .True if subject.active else .False}) &&
			set_member(&out, "revision", {kind = .Number, text = revision}) &&
			set_member(&out, "digest", {kind = .String, text = string(digest[:])}) &&
			set_member(&out, "sourceKind", {kind = .String, text = kind}) &&
			set_member(&out, "sourceScope", scope) &&
			set_member(&out, "sourcePackage", package_name)
		if complete {encode(&w, out, pretty, 0)}
	} else if request.verb == .Validate {
		put(&w, "workflow is valid" if request.format == .Text else `{"valid":true,"diagnostics":[]}`)
	} else if request.structure {
		out := new_value(.Object, a)
		defer release_arrays(&out)
		nodes := member_index(doc.root, "nodes")
		steps := member_index(doc.root, "steps")
		complete = set_member(&out, "id", doc.root.items[id]) &&
			set_member(&out, "nodes", doc.root.items[nodes]) &&
			set_member(&out, "steps", doc.root.items[steps] if steps >= 0 else Value{kind = .Null})
		if complete {encode(&w, out, pretty, 0)}
	} else if request.has_patch {
		out := new_value(.Object, a)
		defer release_arrays(&out)
		complete = set_member(&out, "workflow", doc.root) && set_member(&out, "nodePayloads", payloads)
		if complete {encode(&w, out, pretty, 0)}
	} else {
		encode(&w, doc.root, pretty, 0)
	}
	put(&w, "\n")
	if !complete || w.out_of_memory || w.too_large {
		delete(w.bytes)
		delete(report.warning_bytes)
		return {}, .Too_Large if w.too_large else .Out_Of_Memory
	}
	report.bytes = w.bytes
	return report, .None
}

// Show the effective level of every agent node that does not spell it out, as
// compiled, so an inherited statement is correct. A payload patched to a backend
// without tools gets none, because the field would be an error there.
@(private)
fill_access :: proc(root, payloads: ^Value, plan: ^fp.Plan) -> Refusal {
	s, ok := fp.summary(plan)
	if !ok {return .Invalid}
	nodes := member_index(root^, "nodes")
	for i in 0 ..< s.nodes {
		n, found := fp.node(plan, fp.Node_Index(i))
		if !found {return .Invalid}
		if n.kind != .Agent {continue}
		level := Value{kind = .String, text = agentaccess.name(n.access.level)}
		if nodes >= 0 {
			for &node in root.items[nodes].items {
				id := member_index(node, "id")
				if id < 0 || node.items[id].text != n.id || member_index(node, agentaccess.KEY) >= 0 {continue}
				if !set_member(&node, agentaccess.KEY, level) {return .Out_Of_Memory}
			}
		}
		at := member_index(payloads^, n.id)
		if at < 0 {continue}
		payload := &payloads.items[at]
		if member_index(payload^, agentaccess.KEY) >= 0 {continue}
		if b := member_index(payload^, "executionBackend"); b >= 0 {
			if backend, known := find_backend(payload.items[b].text); !known || !backend.cli {continue}
		}
		if !set_member(payload, agentaccess.KEY, level) {return .Out_Of_Memory}
	}
	return .None
}

// Index each authored inline node by its decoded ID, without the identity.
@(private)
collect_payloads :: proc(payloads: ^Value, root: Value, a: mem.Allocator) -> Refusal {
	at := member_index(root, "nodes")
	if at < 0 {return .None}
	nodes := root.items[at]
	if nodes.kind != .Array {return .Invalid}
	for node in nodes.items {
		if node.kind != .Object {return .Invalid}
		i := member_index(node, "id")
		if i < 0 || node.items[i].kind != .String || !valid_workflow_id(node.items[i].text) {return .Invalid}
		if member_index(payloads^, node.items[i].text) >= 0 {return .Invalid}
		payload := new_value(.Object, a)
		for key, k in node.keys {
			if key != "id" && !set_member(&payload, key, node.items[k]) {
				release_arrays(&payload)
				return .Out_Of_Memory
			}
		}
		if _, e := append(&payloads.items, payload); e != nil {
			release_arrays(&payload)
			return .Out_Of_Memory
		}
		if _, e := append(&payloads.keys, node.items[i].text); e != nil {return .Out_Of_Memory}
	}
	return .None
}

// The authored serialization of the historical model: node roles are not
// retained, and defaults, nodes and transitions are always present.
@(private)
normalize :: proc(root: ^Value, a: mem.Allocator) -> Refusal {
	if at := member_index(root^, "nodes"); at >= 0 {
		for &node in root.items[at].items {
			if i := member_index(node, "role"); i >= 0 {
				destroy_value(&node.items[i])
				remove_member(&node, "role")
			}
		}
	}
	for name in ([]string{"defaults", "nodes", "transitions"}) {
		if member_index(root^, name) >= 0 {continue}
		if !set_member(root, name, new_value(.Object if name == "defaults" else .Array, a)) {return .Out_Of_Memory}
	}
	return .None
}
