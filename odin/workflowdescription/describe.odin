package workflowdescription

import "core:fmt"
import "core:mem"
import "../agentaccess"
import fp "../flowplan"

Rights :: struct {read, source: bool}

// One observation of a catalog head. id and source are borrowed for the call.
Subject :: struct {
	found, current, active: bool,
	authority, bound_authority: [16]u8,
	id: string,
	sequence: i64,
	digest: [32]u8,
	source: []u8,
}

Refusal :: enum u8 {
	None, Unauthorized, Hidden, Inactive, Invalid, Invalid_Patch, Unknown_Node, Frozen_Model,
	Unsupported_Sandbox, Unsupported_Executable, Not_Executable, Host_Unavailable, Too_Large, Out_Of_Memory,
}

Warning :: enum u8 {None, Host_Unavailable}

// bytes is owned until release. It is empty after any refusal.
Report :: struct {
	bytes: [dynamic]u8,
	warning: Warning,
}

release :: proc(report: ^Report) {
	delete(report.bytes)
	report^ = {}
}

describe :: proc(request: Request, rights: Rights, subject: Subject, a: mem.Allocator) -> (report: Report, refusal: Refusal) {
	access := decide({
		read = rights.read, source = rights.source, found = subject.found,
		same_authority = subject.authority == subject.bound_authority,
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

	// Flowplan owns the admitted grammar, references included.
	plan, diagnostic := fp.compile_checked(subject.source, nil, a)
	if diagnostic.code != .None {
		return {}, .Out_Of_Memory if diagnostic.code == .Out_Of_Memory else .Invalid
	}
	defer fp.release(&plan)
	doc, json_error := parse_document(string(subject.source), a)
	if json_error != .None {
		return {}, .Out_Of_Memory if json_error == .Out_Of_Memory else .Invalid
	}
	defer destroy_document(&doc)
	if doc.root.kind != .Object {return {}, .Invalid}
	id := member_index(doc.root, "id")
	if id < 0 || doc.root.items[id].kind != .String || doc.root.items[id].text != request.id {return {}, .Invalid}

	payloads := new_value(.Object, a)
	defer {
		for &payload in payloads.items {release_arrays(&payload)}
		release_arrays(&payloads)
	}
	if problem := collect_payloads(&payloads, doc.root, a); problem != .None {return {}, problem}
	if problem := normalize(&doc.root, a); problem != .None {return {}, problem}

	patch: Document
	defer destroy_document(&patch)
	if request.has_patch && request.verb != .Status {
		patch, json_error = parse_document(request.patch, a)
		if json_error != .None {
			return {}, .Out_Of_Memory if json_error == .Out_Of_Memory else .Invalid_Patch
		}
		if !decode_patch(patch.root) {return {}, .Invalid_Patch}
		if problem := apply_patch(&payloads, patch.root); problem != .None {return {}, problem}
	}
	if problem := fill_access(&doc.root, &payloads, &plan); problem != .None {return {}, problem}

	// Admitted sources declare no environment names, so a local inventory
	// always passes. No other host has an inventory and none is contacted.
	if request.has_host && request.host != "local" && request.host != "localhost" {
		if request.strict_host {return {}, .Host_Unavailable}
		report.warning = .Host_Unavailable
	}
	if request.executable {
		for entry in patch.root.items {
			if len(entry.items) > 0 {return report, .Unsupported_Executable}
		}
		// This offline reader has no agent driver to validate against.
		caps := fp.Capabilities{roles = {.Compute, .Assistant, .Reviewer}, agent = false}
		if fp.admit(&plan, caps).code != .None {return report, .Not_Executable}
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
		complete = set_member(&out, "id", {kind = .String, text = subject.id}) &&
			set_member(&out, "name", {kind = .String, text = subject.id}) &&
			set_member(&out, "active", {kind = .True if subject.active else .False}) &&
			set_member(&out, "revision", {kind = .Number, text = revision}) &&
			set_member(&out, "digest", {kind = .String, text = string(digest[:])}) &&
			set_member(&out, "sourceKind", {kind = .String, text = "user"}) &&
			set_member(&out, "sourceScope", {kind = .Null}) &&
			set_member(&out, "sourcePackage", {kind = .Null})
		if complete {encode(&w, out, pretty, 0)}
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
	if !ok {fmt.eprintln("DBG summary"); return .Invalid}
	nodes := member_index(root^, "nodes")
	for i in 0 ..< s.nodes {
		n, found := fp.node(plan, fp.Node_Index(i))
		if !found {fmt.eprintln("DBG node", i, s.nodes); return .Invalid}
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
