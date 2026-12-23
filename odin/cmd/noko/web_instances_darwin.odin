#+build darwin
package main

// The workflow instance roots of the public profile. Arguments, decoding, the
// native operation and the redacted projections are those of
// instance_serve_darwin.odin. Every store entry passes webdispatch.enter.

import "core:mem"
import ins "../../instances"
import "../../webdispatch"
import gql "../../../vendor/odin-graphql/graphql"

// Keep at a stable address while registered.
Web_Instances :: struct {
	// Historical argument shapes and decoding. It never runs a session and no
	// request changes it.
	decoder:   Instance_Server,
	writable:  bool,
	catalog:   Web_Instance_Catalog, // identities frozen with decoder.grant
	queries:   [2]webdispatch.Root,
	mutations: [3]webdispatch.Root,
}

@(private = "file")
web_instances_readable :: proc(ctx: rawptr) -> bool {
	return (cast(^Web_Instances)ctx).decoder.target.root != ""
}

@(private = "file")
web_instances_writable :: proc(ctx: rawptr) -> bool {
	return (cast(^Web_Instances)ctx).writable
}

// An empty definition leaves every mutation registered and refused.
web_instances_init :: proc(w: ^Web_Instances, target: ins.Target, definition: string, run: Instance_Execute_Proc) -> bool {
	w^ = {}
	mode := Instance_Mode.Write if definition != "" else Instance_Mode.Read
	if !instance_server_init(&w.decoder, target, mode, definition, run, true) { return false }
	grant, granted := web_instance_grant_load(&w.catalog, target)
	if !granted { return false }
	w.decoder.grant = grant
	w.writable = definition != ""
	for root, i in w.decoder.schema.queries {
		w.queries[i] = {root = root, scope = .Read, granted = web_instances_readable}
		w.queries[i].root.resolve = web_instance_resolve
	}
	for root, i in w.decoder.schema.mutations {
		w.mutations[i] = {root = root, scope = .Operate, granted = web_instances_writable}
		w.mutations[i].root.resolve = web_instance_resolve
	}
	return true
}

web_instances_domain :: proc(w: ^Web_Instances) -> webdispatch.Domain {
	return {key = "workflowInstances", ctx = w, limits = instance_limits(), queries = w.queries[:], mutations = w.mutations[:]}
}

// A domain failure with its stable reason and no data.
web_instance_fail :: proc(principal: rawptr, why: ins.Error, revision: u64) {
	allocator := webdispatch.failure_allocator(principal)
	webdispatch.fail(principal, instance_error_response(why, revision, allocator))
}

// Historical clients name the workflow `workflow` inside input. Naming both
// spellings becomes a repeated member, which the decoder refuses.
@(private = "file")
web_instance_args :: proc(args: gql.Value, arena: mem.Allocator) -> (gql.Value, bool) {
	if args.kind != .Object { return args, true }
	out, err := make([]gql.Field_Value, len(args.fields), arena)
	if err != nil { return {}, false }
	for field, i in args.fields {
		out[i] = field
		if field.name != "input" || field.value.kind != .Object { continue }
		inner, inner_err := make([]gql.Field_Value, len(field.value.fields), arena)
		if inner_err != nil { return {}, false }
		for member, k in field.value.fields {
			inner[k] = member
			if member.name == "workflow" { inner[k].name = "workflowId" }
		}
		out[i].value = gql.v_obj(inner)
	}
	return gql.v_obj(out), true
}

@(private = "file")
web_instance_removal :: proc(identity: string, arena: mem.Allocator) -> (gql.Value, bool) {
	fields, err := make([]gql.Field_Value, 2, arena)
	name, name_ok := instance_copy(identity, arena)
	if err != nil || !name_ok { return {}, false }
	fields[0] = {name = "identity", value = name}
	fields[1] = {name = "removed", value = gql.v_bool(true)}
	return gql.v_obj(fields), true
}

@(private = "file")
web_instance_value :: proc(verb: ins.Verb, result: ^ins.Result, maps: bool, arena: mem.Allocator) -> (gql.Value, bool) {
	switch verb {
	case .Create, .Show, .Update:
		if len(result.items) != 1 { return {}, false }
		return historical_value(&result.items[0], arena, &result.keys[0] if result.keys != nil else nil, maps)
	case .List:
		// A list is complete or it fails.
		if result.has_more { return {}, false }
		return historical_list(result.items, arena, result.keys, maps)
	case .Remove:
		return web_instance_removal(ins.text_string(&result.identity), arena)
	}
	return {}, false
}

@(private = "file")
web_instance_resolve :: proc(ctx, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	w := cast(^Web_Instances)ctx
	op: ins.Operation
	target := w.decoder.target
	normalized, decoded := web_instance_args(args, arena)
	if decoded { op, decoded = instance_decode(&w.decoder, field, normalized, arena, &target.scope) }
	if !decoded {
		if !w.decoder.grant.catalog || !web_instance_environment_name_fail(principal, args) {
			web_instance_fail(principal, .Invalid_Input, 0)
		}
		return {}, .Failed
	}
	if webdispatch.sizing(principal) {
		value, ok := instance_probe_value(&w.decoder, op, arena)
		return value, .None if ok else .Failed
	}
	if !webdispatch.enter(principal) { return {}, .Failed }
	// Declared first so the selected source outlives publication.
	admission := Web_Admission{frozen = &w.catalog, grant = w.decoder.grant}
	defer web_admission_release(&admission)
	if w.decoder.grant.catalog {
		op.pin = &w.catalog.store
		if op.verb == .Create || op.verb == .Update { op.admit, op.admit_ctx = web_instance_admit, &admission }
	}
	result := w.decoder.run(target, op, context.allocator)
	defer ins.result_release(&result)
	if result.error != .None {
		web_instance_fail(principal, result.error, result.revision)
		return {}, .Failed
	}
	value, projected := web_instance_value(op.verb, &result, w.decoder.grant.catalog, arena)
	if !projected {
		// The store already holds the change if this was a mutation.
		why := ins.Error.Indeterminate
		if kind == .Query { why = .Limit if result.has_more else .Resource }
		web_instance_fail(principal, why, 0)
		return {}, .Failed
	}
	return value, .None
}
