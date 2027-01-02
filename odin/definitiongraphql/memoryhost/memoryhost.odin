// Package memoryhost is a synthetic, in-memory implementation of the public
// definitiongraphql.Host_Hooks. It keeps durable audit and retention facts that
// the local catalog adapter cannot expose, and takes every cursor move from the
// production definitionedit and definitionretention decisions. It performs no
// file, network or database IO.
package memoryhost

import "core:mem"
import "core:strings"
import de "../../definitionedit"
import dr "../../definitionretention"
import dg ".."

SAFE :: "safe"
OTHER :: "other"
INITIAL_SAFE :: `{"name":"one","prompt":"first","secret":"private-sentinel"}`
INITIAL_OTHER :: `{"name":"other","prompt":"other","secret":"other-sentinel"}`

Flow :: struct {
	name:       string,
	exists:     bool,
	branch:     [dynamic]i64,
	index:      int,
	revision:   i64,
	docs:       map[i64]string, // head sequence to published document
	source:     string,
	has_source: bool,
	audit:      [dynamic]dg.Audit_Row, // oldest first
}

Receipt :: struct {
	fingerprint:       string,
	version, revision: i64,
}

// Every value lives in allocator, which the caller destroys as a whole.
Host :: struct {
	flows:          [2]Flow,
	receipts:       map[string]Receipt,
	publications:   int,
	resolutions:    int,
	audit_id:       i64,
	last_retention: int,
	refuse_project: bool,
	allow_export:   bool,
	exported:       string,
	allocator:      mem.Allocator,
}

init :: proc(host: ^Host, allocator: mem.Allocator, start: i64 = 1) {
	host^ = {allocator = allocator, last_retention = -1}
	host.receipts = make(map[string]Receipt, allocator)
	for name, i in ([2]string{SAFE, OTHER}) {
		flow := &host.flows[i]
		flow.name = name
		flow.branch = make([dynamic]i64, allocator)
		flow.docs = make(map[i64]string, allocator)
		flow.audit = make([dynamic]dg.Audit_Row, allocator)
	}
	seed(host, &host.flows[0], INITIAL_SAFE, start)
	seed(host, &host.flows[1], INITIAL_OTHER, 1)
}

@(private)
seed :: proc(host: ^Host, flow: ^Flow, document: string, sequence: i64) {
	flow.exists = true
	clear(&flow.branch)
	append(&flow.branch, sequence)
	flow.index, flow.revision = 0, sequence
	flow.docs[sequence] = strings.clone(document, host.allocator)
}

// Forget one workflow so that an import can seed it.
remove :: proc(host: ^Host, workflow: string) {
	flow := find(host, workflow)
	flow.exists = false
	clear(&flow.branch)
	clear(&flow.docs)
}

find :: proc(host: ^Host, workflow: string) -> ^Flow {
	for &flow in host.flows {
		if flow.name == workflow {return &flow}
	}
	return nil
}

set_source :: proc(host: ^Host, workflow, document: string) {
	flow := find(host, workflow)
	flow.source, flow.has_source = strings.clone(document, host.allocator), true
}

// Newest audit rows for one workflow.
record :: proc(host: ^Host, flow: ^Flow, operation, actor, reason: string) {
	host.audit_id += 1
	append(&flow.audit, dg.Audit_Row {
		audit_id = host.audit_id,
		version_id = flow.branch[flow.index],
		operation = strings.clone(operation, host.allocator),
		actor = strings.clone(actor, host.allocator),
		reason = strings.clone(reason, host.allocator),
		created_at = "2026-01-01T00:00:00Z",
		has_created_at = true,
		retained = true,
	})
}

// Host-side cleanup of branch membership by the production retention decision.
prune :: proc(host: ^Host, workflow: string, version, revision: i64, keep: int) -> dr.Status {
	flow := find(host, workflow)
	decision := dr.decide(flow.branch[:], flow.index, flow.revision, {version, revision}, nil, keep, host.allocator)
	defer dr.release(&decision)
	if decision.status != .Applied {return decision.status}
	document := flow.docs[flow.revision]
	clear(&flow.branch)
	append(&flow.branch, ..decision.survivors)
	flow.index, flow.revision = decision.index, decision.revision
	flow.docs[flow.revision] = document
	host.publications += 1
	return .Applied
}

hooks :: proc(host: ^Host) -> dg.Host_Hooks {
	return {
		ctx = host,
		supports_retention = true,
		resolve_workflow = resolve_workflow,
		current = current,
		version = version,
		history = history,
		publish = publish,
		project_document = project_document,
		project_audit = project_audit,
		load_source = load_source,
		export_source = export_source,
	}
}

@(private)
resolve_workflow :: proc(ctx: rawptr, _: dg.Principal, name: string) -> (string, bool) {
	host := cast(^Host)ctx
	host.resolutions += 1
	switch name {
	case SAFE: return SAFE, true
	case OTHER: return OTHER, true
	}
	return "", false
}

@(private)
copy_for :: proc(who: dg.Principal, document: string, a: mem.Allocator) -> []u8 {
	if .Source not_in who.grants {return nil}
	return transmute([]u8)strings.clone(document, a)
}

@(private)
current :: proc(ctx: rawptr, who: dg.Principal, workflow: string, a: mem.Allocator) -> (dg.Version_Info, bool, dg.Domain_Error) {
	host := cast(^Host)ctx
	flow := find(host, workflow)
	if !flow.exists {return {}, false, .None}
	return {flow.branch[flow.index], flow.revision, copy_for(who, flow.docs[flow.revision], a)}, true, .None
}

@(private)
version :: proc(ctx: rawptr, who: dg.Principal, workflow: string, sequence: i64, a: mem.Allocator) -> ([]u8, dg.Domain_Error) {
	host := cast(^Host)ctx
	document, found := find(host, workflow).docs[sequence]
	if !found {return nil, .Definition_Unavailable}
	return copy_for(who, document, a), .None
}

@(private)
history :: proc(ctx: rawptr, _: dg.Principal, workflow: string, limit: int, a: mem.Allocator) -> ([]dg.Audit_Row, dg.Domain_Error) {
	host := cast(^Host)ctx
	flow := find(host, workflow)
	count := min(limit, len(flow.audit))
	rows, err := make([]dg.Audit_Row, count, a)
	if err != nil {return nil, .Definition_Unavailable}
	for i in 0 ..< count {rows[i] = flow.audit[len(flow.audit) - 1 - i]}
	return rows, .None
}

@(private)
with_prompt :: proc(document, text: string, a: mem.Allocator) -> (string, bool) {
	tree, ok := dg.json_parse(document, a)
	if !ok || tree.kind != .Object {return "", false}
	for &member in tree.members {
		if member.key == "prompt" {
			member.value = {kind = .String, text = text}
			document_json := dg.json_write(tree, a)
			return document_json, document_json != ""
		}
	}
	return "", false
}

@(private)
named :: proc(document: string, a: mem.Allocator) -> bool {
	tree, ok := dg.json_parse(document, a)
	if !ok || tree.kind != .Object {return false}
	for member in tree.members {
		if member.key == "name" {return member.value.kind == .String}
	}
	return false
}

@(private)
publish :: proc(ctx: rawptr, who: dg.Principal, publication: dg.Publication, a: mem.Allocator) -> (dg.Version_Info, dg.Domain_Error) {
	host := cast(^Host)ctx
	flow := find(host, publication.workflow)
	CONFLICT :: dg.Domain_Error.Definition_Conflict_Or_Invalid
	fingerprint := ""
	if publication.request_id != "" {
		parts := strings.builder_make(a)
		for part in ([5]string{publication.workflow, publication.node, publication.text, string(publication.document), publication.reason}) {
			strings.write_int(&parts, len(part))
			strings.write_byte(&parts, ':')
			strings.write_string(&parts, part)
		}
		for number in ([4]i64{i64(publication.kind), publication.version, publication.revision, publication.target}) {
			strings.write_byte(&parts, ',')
			strings.write_i64(&parts, number)
		}
		fingerprint = strings.to_string(parts)
		if receipt, known := host.receipts[publication.request_id]; known {
			if receipt.fingerprint != fingerprint {return {}, CONFLICT}
			return {receipt.version, receipt.revision, copy_for(who, flow.docs[receipt.revision], a)}, .None
		}
	}

	info: dg.Version_Info
	candidate: string
	operation: string
	if publication.kind == .Seed {
		if flow.exists || !named(string(publication.document), a) {return {}, CONFLICT}
		candidate = string(publication.document)
		if failure := publication.admit(publication.gate, transmute([]u8)candidate); failure != .None {return {}, failure}
		seed(host, flow, candidate, 1)
		info, operation = {version = 1, revision = 1}, "import"
	} else {
		if !flow.exists {return {}, CONFLICT}
		action: de.Action
		switch publication.kind {
		case .Document, .Force: action, operation = .Update, "update"
		case .Prompt: action, operation = .Update, "prompt"
		case .Restore: action, operation = .Update, "restore"
		case .Undo: action, operation = .Undo, "undo"
		case .Redo: action, operation = .Redo, "redo"
		case .Seed: return {}, CONFLICT
		}
		decision := de.decide(flow.branch[:], flow.index, flow.revision, action, {publication.version, publication.revision})
		if decision.status != .Applied {return {}, CONFLICT}
		found := true
		#partial switch publication.kind {
		case .Document, .Force:
			candidate = string(publication.document)
			if !named(candidate, a) {return {}, CONFLICT}
		case .Restore: candidate, found = flow.docs[publication.target]
		case .Prompt: candidate, found = with_prompt(flow.docs[flow.revision], publication.text, a)
		case: candidate, found = flow.docs[decision.version]
		}
		if !found {return {}, CONFLICT}
		if failure := publication.admit(publication.gate, transmute([]u8)candidate); failure != .None {return {}, failure}
		if action == .Update {
			resize(&flow.branch, decision.count)
			flow.branch[decision.index] = decision.version
		}
		flow.index, flow.revision = decision.index, decision.revision
		flow.docs[flow.revision] = strings.clone(candidate, host.allocator)
		info = {version = decision.version, revision = decision.revision}
	}
	if publication.has_retention {host.last_retention = publication.retention}
	record(host, flow, operation, who.id, publication.reason)
	host.publications += 1
	if publication.request_id != "" {
		host.receipts[strings.clone(publication.request_id, host.allocator)] = {strings.clone(fingerprint, host.allocator), info.version, info.revision}
	}
	info.document = copy_for(who, flow.docs[info.revision], a)
	return info, .None
}

// Removes the "secret" member, as a host redaction would.
@(private)
project_document :: proc(ctx: rawptr, _: dg.Principal, raw: []u8, a: mem.Allocator) -> ([]u8, bool) {
	host := cast(^Host)ctx
	if host.refuse_project {return nil, false}
	tree, ok := dg.json_parse(string(raw), a)
	if !ok {return nil, false}
	if tree.kind == .Object {
		for member, i in tree.members {
			if member.key == "secret" {
				ordered_remove(&tree.members, i)
				break
			}
		}
	}
	text := dg.json_write(tree, a)
	return transmute([]u8)text, text != ""
}

@(private)
project_audit :: proc(ctx: rawptr, _: dg.Principal, _, _: string, _: mem.Allocator) -> (string, string, bool) {
	host := cast(^Host)ctx
	if host.refuse_project {return "", "", false}
	return "redacted-actor", "redacted-reason", true
}

@(private)
load_source :: proc(ctx: rawptr, _: dg.Principal, workflow: string, a: mem.Allocator) -> ([]u8, bool) {
	host := cast(^Host)ctx
	flow := find(host, workflow)
	if !flow.has_source || !named(flow.source, a) {return nil, false}
	return transmute([]u8)strings.clone(flow.source, a), true
}

@(private)
export_source :: proc(ctx: rawptr, _: dg.Principal, workflow: string, bytes: []u8) -> bool {
	host := cast(^Host)ctx
	flow := find(host, workflow)
	if !host.allow_export || !flow.has_source {return false}
	host.exported = strings.clone(string(bytes), host.allocator)
	flow.source = host.exported
	return true
}
