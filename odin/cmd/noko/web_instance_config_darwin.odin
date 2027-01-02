#+build darwin
package main

// The launch grant, configuration decoding and catalog admission of the
// historical instance roots on the public profile
// (docs/migration/noko-instance-public-compatibility.md). Without the catalog
// grant none of this applies and the single definition file contract stays.

import "core:encoding/json"
import "core:mem"
import "core:os"
import catalog "../../catalog"
import ins "../../instances"
import d "../../instances/decision"
import "../../webdispatch"
import gql "../../../vendor/odin-graphql/graphql"

WEB_CATALOG_PROFILE_ENV :: "NOKO_WEB_INSTANCE_CATALOG_PROFILE"
WEB_CATALOG_SCOPE_ENV :: "NOKO_WEB_INSTANCE_CATALOG_SCOPE"
WEB_EXTRA_SCOPE_ENV :: "NOKO_WEB_INSTANCE_EXTRA_SCOPE"

// The Rust resolver message for a name outside ASCII identifiers.
WEB_ENVIRONMENT_NAME_REPLY :: `{"data":null,"errors":[{"message":"invalid environment name","extensions":{"code":"RESOLVER","reason":"InvalidInput"}}]}`

// Identities frozen at launch. Paths and descriptors are never retained.
Web_Instance_Catalog :: struct {
	store:    ins.Root_Pin,
	identity: [4]u64,
}

@(private = "file")
web_scope :: proc(text: string) -> (ins.Scope, bool) {
	switch text {
	case "user": return .User, true
	case "project": return .Project, true
	}
	return .User, false
}

// Partial, conflicting or mismatched grants refuse the launch. Catalog paths
// alone grant nothing.
web_instance_grant :: proc(profile, scope, extra: Maybe(string), mounted: string, launch: ins.Scope) -> (grant: d.Grant, ok: bool) {
	grant.launch = launch
	named, has_profile := profile.?
	workflow, has_scope := scope.?
	other, has_extra := extra.?
	if !has_profile && !has_scope && !has_extra { return grant, true }
	if !has_profile || !has_scope || named != mounted { return {}, false }
	switch workflow {
	case "user": grant.workflow_scope = .User
	case "project": grant.workflow_scope = .Project
	case: return {}, false
	}
	if has_extra {
		partition, known := web_scope(other)
		if !known || partition == launch { return {}, false }
		grant.extra = true
	}
	grant.catalog = true
	return grant, true
}

@(private = "file")
web_catalog_identity :: proc(root: catalog.Verified_Root) -> [4]u64 {
	return {root.device, root.inode, root.config_device, root.config_inode}
}

// Read the environment grant once and verify both roots. Every temporary
// descriptor closes before return.
web_instance_grant_load :: proc(out: ^Web_Instance_Catalog, target: ins.Target) -> (grant: d.Grant, ok: bool) {
	profile, has_profile := os.lookup_env_alloc(WEB_CATALOG_PROFILE_ENV, context.allocator)
	defer delete(profile)
	scope, has_scope := os.lookup_env_alloc(WEB_CATALOG_SCOPE_ENV, context.allocator)
	defer delete(scope)
	extra, has_extra := os.lookup_env_alloc(WEB_EXTRA_SCOPE_ENV, context.allocator)
	defer delete(extra)
	named, workflow, other: Maybe(string)
	if has_profile { named = profile }
	if has_scope { workflow = scope }
	if has_extra { other = extra }
	grant = web_instance_grant(named, workflow, other, target.profile, target.scope) or_return
	if !grant.catalog { return grant, true }
	pin, why := ins.root_identity(target.root)
	if why != .None { return {}, false }
	root := catalog_read_root() or_return
	defer catalog_close_root(root)
	owner, opened := catalog.open(root, .Existing, context.allocator)
	if opened != .None || catalog.close(&owner) != .None { return {}, false }
	out^ = {store = pin, identity = web_catalog_identity(root)}
	return grant, true
}

// The resources of one admission. They stay held until publication ends.
Web_Admission :: struct {
	frozen:    ^Web_Instance_Catalog,
	grant:     d.Grant,
	root:      catalog.Verified_Root,
	owner:     catalog.Owner,
	selection: catalog.Selection,
	has_root:  bool,
	opened:    bool,
	selected:  bool,
}

web_admission_release :: proc(a: ^Web_Admission) {
	if a.selected { _ = catalog.finish(&a.selection) }
	if a.opened { _ = catalog.close(&a.owner) }
	if a.has_root { catalog_close_root(a.root) }
	a^ = {}
}

@(private = "file")
web_admission_error :: proc(err: catalog.Error) -> ins.Error {
	#partial switch err {
	case .None: return .None
	case .Busy: return .Busy
	case .Corrupt, .Damaged_Snapshot: return .Corrupt
	case .Out_Of_Memory: return .Resource
	}
	return .Definition_Denied
}

// Resolve one exact ID in the granted catalog, require its live active head and
// apply the Compute-only admission to the pinned source.
web_instance_admit :: proc(ctx: rawptr, workflow: string, selector: ins.Workflow_Scope) -> (ins.Binding, ins.Error) {
	a := cast(^Web_Admission)ctx
	if a == nil || a.has_root || !d.selector_granted(a.grant, selector) || !catalog.valid_id(workflow) {
		return {}, .Definition_Denied
	}
	root, found := catalog_read_root()
	if !found { return {}, .Unsafe }
	a.root, a.has_root = root, true
	if web_catalog_identity(root) != a.frozen.identity { return {}, .Unsafe }
	owner, opened := catalog.open(root, .Existing, context.allocator)
	if opened != .None { return {}, web_admission_error(opened) }
	a.owner, a.opened = owner, true
	caller := catalog.Caller{principal = "local", read = true, source = true}
	detail, read := catalog.detail(&a.owner, caller, workflow, {}, true, context.allocator)
	if read != .None { return {}, web_admission_error(read) }
	defer catalog.release_detail(&detail)
	head := catalog.Snapshot{authority = detail.authority, id = workflow, sequence = detail.sequence}
	selection, selected := catalog.select_plan(&a.owner, caller, head, detail.revision, detail.instance, context.allocator)
	if selected != .None { return {}, web_admission_error(selected) }
	a.selection, a.selected = selection, true
	binding, why := ins.admit_source(detail.bytes, workflow)
	if why != .None { return {}, why }
	if binding.revision != detail.revision || binding.instance != detail.instance { return {}, .Definition_Denied }
	return binding, .None
}

// One coerced value as owned-by-request JSON. Repeated members fail.
@(private = "file")
web_instance_json :: proc(v: gql.Value, depth: int, arena: mem.Allocator) -> (json.Value, bool) {
	if depth > ins.CONFIGURATION_DEPTH { return nil, false }
	#partial switch v.kind {
	case .Null: return json.Null(nil), true
	case .Bool: return json.Boolean(v.b), true
	case .Int: return json.Integer(v.i), true
	case .Float: return json.Float(v.f), true
	case .String: return json.String(v.s), true
	case .List:
		if len(v.items) > ins.CONFIGURATION_ITEMS { return nil, false }
		out, err := make([dynamic]json.Value, len(v.items), arena)
		if err != nil { return nil, false }
		for item, i in v.items {
			value, ok := web_instance_json(item, depth + 1, arena)
			if !ok { return nil, false }
			out[i] = value
		}
		return json.Array(out), true
	case .Object:
		if len(v.fields) > ins.CONFIGURATION_ITEMS { return nil, false }
		out := make(map[string]json.Value, allocator = arena)
		for field in v.fields {
			if field.name in out { return nil, false }
			value, ok := web_instance_json(field.value, depth + 1, arena)
			if !ok { return nil, false }
			out[field.name] = value
		}
		return json.Object(out), true
	}
	return nil, false
}

// The whole historical configuration. environmentVariables goes to the
// environment patch, every other member to the typed document patch.
web_instance_configuration :: proc(op: ^ins.Operation, value: gql.Value, arena: mem.Allocator) -> bool {
	if value.kind != .Object { return false }
	rest := make(map[string]json.Value, allocator = arena)
	for field, i in value.fields {
		for other in value.fields[:i] {
			if other.name == field.name { return false }
		}
		if field.value.kind == .Null || field.value.kind == .Absent { continue }
		if field.name != "environmentVariables" {
			member, ok := web_instance_json(field.value, 1, arena)
			if !ok { return false }
			rest[field.name] = member
			continue
		}
		if field.value.kind != .Object { return false }
		vars, err := make([]ins.Env_Var, len(field.value.fields), arena)
		if err != nil { return false }
		for entry, k in field.value.fields {
			if entry.value.kind != .String { return false }
			vars[k] = {entry.name, entry.value.s}
		}
		op.env = vars
	}
	if len(rest) == 0 { return true }
	patch := json.Value(json.Object(rest))
	if !ins.configuration_patch_ok(&patch) { return false }
	op.configuration = patch
	return true
}

@(private = "file")
web_member :: proc(v: gql.Value, name: string) -> (gql.Value, bool) {
	if v.kind != .Object { return {}, false }
	for field in v.fields {
		if field.name == name { return field.value, true }
	}
	return {}, false
}

// Report the pinned Rust diagnostic when a refused input carries a bad name.
web_instance_environment_name_fail :: proc(principal: rawptr, args: gql.Value) -> bool {
	input := web_member(args, "input") or_return
	configuration := web_member(input, "configuration") or_return
	variables := web_member(configuration, "environmentVariables") or_return
	if variables.kind != .Object { return false }
	for entry in variables.fields {
		if d.env_name_ok(entry.name) { continue }
		reply: string = WEB_ENVIRONMENT_NAME_REPLY
		body, err := make([]u8, len(reply), webdispatch.failure_allocator(principal))
		if err != nil { return false }
		copy(body, reply)
		webdispatch.fail(principal, {body = body, outcome = .Failed, code = .Resolver})
		return true
	}
	return false
}
