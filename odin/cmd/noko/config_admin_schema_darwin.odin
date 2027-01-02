#+build darwin
package main

// The GraphQL side of `--configuration-admin`: the one granted mutation root
// and a `configuration` query anchor that always denies. The resolver only
// stages a candidate and projects it. The executor publishes it after the whole
// bounded response has been encoded without errors.

import "core:mem"
import "core:strconv"
import "core:strings"
import "core:time"
import ca "../../configadmin"
import flowapi "../../flowapi"
import lc "../../localconfig"
import rs "../../runtimesession"
import gql "../../../vendor/odin-graphql/graphql"

CONFIG_ADMIN_STORAGE_LEAF :: ".workflow-storage"
CONFIG_ADMIN_CLI_LEAF :: ".workflow-home"

// One launch generation. Strings in grant borrow argv for the whole run.
Config_Admin_Server :: struct {
	session:        rs.Runtime_Session,
	principal:      u8, // its address is the one principal of this generation
	grant:          ca.Grant,
	field:          string,
	loc:            lc.Locator,
	schema:         Noko_Schema,
	listener:       Maybe(u16), // a managed listener observation, absent here
	start:          time.Tick,
	default_buf:    [lc.MAX_PATH_BYTES + 1]u8,
	cli_buf:        [lc.MAX_PATH_BYTES + 1]u8,
	child_buf:      [2][lc.MAX_PATH_BYTES + 1]u8,
	default_storage: string,
	cli_home:       string,
	// The staged candidate of the current request.
	base:           lc.Admin_Base,
	staged:         [ca.MAX_RECORD_BYTES]u8,
	staged_n:       int,
	staged_ready:   bool,
	pins:           [3]lc.Dir_Pin,
	pin_count:      int,
	refusal:        ca.Outcome,
	authorizations: int,
	resolutions:    int,
}

config_admin_principal :: proc(server: ^Config_Admin_Server) -> rawptr {
	return rawptr(&server.principal)
}

config_admin_limits :: proc() -> gql.Limits {
	limits := flowapi.service_limits()
	limits.root_fields = 1
	return limits
}

// Prepare the server in place. Nothing is opened.
config_admin_server_init :: proc(server: ^Config_Admin_Server, opts: Config_Admin_Options) -> bool {
	if server == nil {return false}
	server^ = {}
	loc, reason := lc.resolve(opts.root, opts.name)
	if reason != .None || opts.grant.kind == .None || opts.grant.name != opts.name {return false}
	server.loc = loc
	server.grant = opts.grant
	server.field = ca.field_name(opts.grant.kind)
	default_ok, cli_ok: bool
	server.default_storage, default_ok = lc.join_path(server.default_buf[:], opts.root, opts.name, CONFIG_ADMIN_STORAGE_LEAF)
	server.cli_home, cli_ok = lc.join_path(server.cli_buf[:], opts.root, opts.name, CONFIG_ADMIN_CLI_LEAF)
	if !default_ok || !cli_ok {return false}
	server.start = time.tick_now()
	rs.rs_init(&server.session)
	root, granted := noko_admin_root(server.grant.kind)
	if !granted {return false}
	noko_register(&server.schema, {root}, config_admin_resolve)
	return true
}

config_admin_mount_ok :: proc(server: ^Config_Admin_Server) -> bool {
	_, err := gql.mount(server.schema.schema, config_admin_authorize, rawptr(server), config_admin_limits())
	return err == .None
}

// Canonical JSON text of a coerced value. Depth is bounded.
@(private = "file")
config_admin_json :: proc(b: ^Builder, v: gql.Value, depth: int) -> bool {
	switch v.kind {
	case .Absent, .Null: b_put(b, "null")
	case .Bool: b_put(b, v.b ? "true" : "false")
	case .Int:
		buf: [32]u8
		b_put(b, strconv.write_int(buf[:], v.i, 10))
	case .Float:
		buf: [64]u8
		text := strconv.write_float(buf[:], v.f, 'g', -1, 64)
		if len(text) > 0 && text[0] == '+' {text = text[1:]}
		b_put(b, text)
	case .String, .Enum: b_json(b, v.s)
	case .List:
		if depth > ca.MAX_DEPTH {return false}
		b_put(b, "[")
		for item, i in v.items {
			if i > 0 {b_put(b, ",")}
			if !config_admin_json(b, item, depth + 1) {return false}
		}
		b_put(b, "]")
	case .Object:
		if depth > ca.MAX_DEPTH {return false}
		b_put(b, "{")
		for member, i in v.fields {
			for k in 0 ..< i {
				if v.fields[k].name == member.name {return false}
			}
			if i > 0 {b_put(b, ",")}
			b_json(b, member.name)
			b_put(b, ":")
			if !config_admin_json(b, member.value, depth + 1) {return false}
		}
		b_put(b, "}")
	}
	return !b.overflow
}

@(private = "file")
config_admin_string :: proc(req: ^ca.Request, v: gql.Value) -> string {
	if v.kind != .String {
		req.malformed = true
		return ""
	}
	return v.s
}

@(private = "file")
config_admin_tri :: proc(req: ^ca.Request, v: gql.Value) -> ca.Tri {
	#partial switch v.kind {
	case .Null: return .Unset
	case .Bool: return .True if v.b else .False
	}
	req.malformed = true
	return .Unset
}

// The inert cron source. Every other field is an unsupported feature.
@(private = "file")
config_admin_source :: proc(req: ^ca.Request, v: gql.Value) {
	if v.kind != .Object {
		req.malformed = true
		return
	}
	for member in v.fields {
		switch member.name {
		case "id": req.event.source_id = config_admin_string(req, member.value)
		case "kind": req.event.kind = config_admin_string(req, member.value)
		case "schedule": req.event.schedule = config_admin_string(req, member.value)
		case "enabled": req.event.source_enabled = config_admin_tri(req, member.value)
		case: req.unsupported = true
		}
	}
	switch req.event.kind {
	case "telegram-gateway", "discord-gateway", "slack-gateway", "matrix", "webhooky", "file-change":
		req.unsupported = true
	}
}

@(private = "file")
config_admin_mapping :: proc(req: ^ca.Request, v: gql.Value) {
	if v.kind == .Null {return}
	if v.kind != .Object {
		req.malformed = true
		return
	}
	mode := ""
	for member in v.fields {
		switch member.name {
		case "mode": mode = config_admin_string(req, member.value)
		case "mirrorToHumanInput": req.event.mirror = config_admin_tri(req, member.value)
		case: req.unsupported = true
		}
	}
	switch mode {
	case "event-input": req.event.mapped = true
	case "template": req.unsupported = true
	case: req.malformed = true
	}
}

@(private = "file")
config_admin_binding :: proc(req: ^ca.Request, v: gql.Value) {
	if v.kind != .Object {
		req.malformed = true
		return
	}
	for member in v.fields {
		switch member.name {
		case "id": req.event.binding_id = config_admin_string(req, member.value)
		case "sourceId": req.binding_source = config_admin_string(req, member.value)
		case "workflowName": req.binding_workflow = config_admin_string(req, member.value)
		case "enabled": req.event.binding_enabled = config_admin_tri(req, member.value)
		case "inputMapping": config_admin_mapping(req, member.value)
		case: req.unsupported = true
		}
	}
}

// The typed request of the coerced arguments. Omission and null are the same
// absence. Strings borrow the request arena.
config_admin_request :: proc(kind: ca.Kind, args: gql.Value) -> (req: ca.Request) {
	req.kind = kind
	input, found := gql.value_get(args, "input")
	if !found || input.kind != .Object {
		req.malformed = true
		return
	}
	for member in input.fields {
		v := member.value
		if v.kind == .Null || v.kind == .Absent {continue}
		switch member.name {
		case "expectedRevision": req.expected_revision = v.i
		case "expectedProfile": req.expected_profile = v.s
		case "assistance": req.assistance = v.s
		case "vendor": req.vendor = v.s
		case "model": req.model = v.s
		case "configuredPort": req.port = v.i
		case "isEnabled": req.enabled = v.b
		case "path": req.path = v.s
		case "directory":
			if strings.trim_space(v.s) != "" {req.directory = v.s}
		case "identity": req.identity = v.s
		case "workingDirectory": req.workdir = v.s
		case "environmentFilePath", "environmentVariableUpdates", "environmentVariablesToClear",
		     "environmentResolution", "clearEnvironmentResolution":
			req.unsupported = true
		case "workflowVariables":
			b: Builder
			if v.kind != .Object || !config_admin_json(&b, v, 1) {
				req.malformed = true
			} else {
				text, err := strings.clone(b_str(&b))
				if err != nil {req.malformed = true} else {req.variables = text}
			}
		case "source": config_admin_source(&req, v)
		case "binding": config_admin_binding(&req, v)
		case: req.malformed = true
		}
	}
	return
}

// Only this generation's principal, the mutation kind, the granted root and
// arguments inside the grant. Nothing is opened before this admits.
@(private = "file")
config_admin_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	server := cast(^Config_Admin_Server)host
	if server == nil {return .Deny}
	allowed := principal != nil && principal == config_admin_principal(server) && kind == .Mutation && field == server.field
	if allowed {
		req := config_admin_request(server.grant.kind, args)
		allowed = ca.grant_covers(&server.grant, &req, server.default_storage)
	}
	if !allowed {
		_ = rs.rs_check(&server.session, false)
		return .Deny
	}
	if !server.session.base.admitted && !rs.rs_check(&server.session, true) {return .Deny}
	server.authorizations += 1
	return .Allow
}

@(private = "file")
config_admin_under :: proc(path, base: string) -> bool {
	return path == base || (len(path) > len(base) && path[:len(base)] == base && path[len(base)] == '/')
}

@(private = "file")
config_admin_overlaps_root :: proc(server: ^Config_Admin_Server, path: string) -> bool {
	root := lc.locator_root(&server.loc)
	return config_admin_under(path, root) || config_admin_under(root, path)
}

// Pin one directory. path must stay valid until publication.
@(private = "file")
config_admin_pin :: proc(server: ^Config_Admin_Server, path: string) -> ca.Outcome {
	if server.pin_count >= len(server.pins) {return .Io}
	pin, reason := lc.pin_dir(path)
	#partial switch reason {
	case .None:
	case .Missing: return .Unavailable
	case .Unsafe, .Bad_Locator: return .Invalid
	case: return .Io
	}
	server.pins[server.pin_count] = pin
	server.pin_count += 1
	return .Admit
}

// Filesystem facts of the granted paths. The request already passed the grant,
// so every probed path is an operator operand or derived from one.
config_admin_probe :: proc(server: ^Config_Admin_Server, req: ^ca.Request) -> ca.Outcome {
	if req.malformed || req.unsupported {return .Admit} // refused by apply
	#partial switch req.kind {
	case .Add_Directory:
		if !ca.valid_path(req.path) || config_admin_overlaps_root(server, req.path) {return .Invalid}
		return config_admin_pin(server, server.grant.directory)
	case .Storage:
		target := server.grant.storage
		if !ca.valid_path(target) {return .Invalid}
		if target != server.default_storage && config_admin_overlaps_root(server, target) {return .Invalid}
		if outcome := config_admin_pin(server, target); outcome != .Admit {return outcome}
		for leaf, i in ([]string{"/workflows", "/packages"}) {
			if len(target) + len(leaf) > lc.MAX_PATH_BYTES {return .Invalid}
			n := copy(server.child_buf[i][:], target)
			n += copy(server.child_buf[i][n:], leaf)
			if outcome := config_admin_pin(server, string(server.child_buf[i][:n])); outcome != .Admit {return outcome}
		}
	case .Instance:
		if dir, present := req.workdir.?; present && strings.trim_space(dir) != "" {
			if !ca.valid_path(dir) || config_admin_overlaps_root(server, dir) {return .Invalid}
			return config_admin_pin(server, server.grant.workdir)
		}
	}
	return .Admit
}

config_admin_object :: proc(arena: mem.Allocator, members: ..gql.Field_Value) -> gql.Value {
	fields := make([]gql.Field_Value, len(members), arena)
	copy(fields, members)
	return gql.v_obj(fields)
}

config_admin_strings :: proc(arena: mem.Allocator, values: []string) -> gql.Value {
	items := make([]gql.Value, len(values), arena)
	for value, i in values {
		if i < len(items) {items[i] = gql.v_str(value)}
	}
	return gql.v_list(items)
}

config_admin_field :: proc(name: string, value: gql.Value) -> gql.Field_Value {
	return gql.Field_Value{name, value}
}

// Project the candidate and the trusted defaults. No stored path is opened.
@(private = "file")
config_admin_project :: proc(server: ^Config_Admin_Server, rec: ^ca.Record, revision: u64, models: ^Runtime_Models, arena: mem.Allocator) -> (gql.Value, ca.Outcome) {
	name := lc.locator_name(&server.loc)
	if revision_only(server.grant.kind) {
		return config_admin_object(arena,
			config_admin_field("profile", gql.v_str(name)),
			config_admin_field("revision", gql.v_int(i64(revision)))), .Admit
	}
	names := [1]string{name}
	return config_view_value({
		name = name,
		revision = i64(revision),
		record = rec,
		color = server.base.settings.color,
		enabled = rec.enabled == .True,
		port = rec.port,
		listener = server.listener,
		profiles = names[:],
		default_storage = server.default_storage,
		cli_home = server.cli_home,
		models = models,
	}, arena)
}

// The runtime choices of the named member. Revision-only results need none.
@(private = "file")
config_admin_sample :: proc(server: ^Config_Admin_Server, arena: mem.Allocator) -> (models: ^Runtime_Models, choices: []ca.Choice, outcome: ca.Outcome) {
	if revision_only(server.grant.kind) {return nil, nil, .Admit}
	root, name := lc.locator_root(&server.loc), lc.locator_name(&server.loc)
	generation, known := member_generation(root, name)
	if !known {return nil, nil, .Io}
	models, outcome = runtime_models_load(root, name, generation, arena)
	if outcome != .Admit {return nil, nil, outcome}
	listed: bool
	choices, listed = noko_choices(&models.catalog, arena)
	if !listed {return nil, nil, .Io}
	return models, choices, .Admit
}

@(private = "file")
config_admin_refuse :: proc(server: ^Config_Admin_Server, outcome: ca.Outcome) -> (gql.Value, gql.Resolver_Error) {
	server.refusal = outcome
	return {}, .Failed
}

// Stage one candidate. Nothing is written here.
@(private = "file")
config_admin_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	server := cast(^Config_Admin_Server)host
	if server == nil || principal != config_admin_principal(server) || kind != .Mutation || field != server.field {return {}, .Failed}
	if server.resolutions != 0 {return {}, .Failed}
	server.resolutions += 1
	if !rs.rs_dispatch(&server.session) {return config_admin_refuse(server, .Io)}
	base, reason := lc.admin_snapshot(&server.loc)
	if reason != .None {return config_admin_refuse(server, ca.Outcome.Unavailable if reason == .Missing else ca.Outcome.Io)}
	server.base = base
	req := config_admin_request(server.grant.kind, args)
	probe := config_admin_probe(server, &req)
	rec: ca.Record
	if !ca.decode(lc.admin_string(&server.base.settings.admin), &rec) {return config_admin_refuse(server, .Io)}
	models, choices, sampled := config_admin_sample(server, arena)
	if sampled != .Admit {return config_admin_refuse(server, sampled)}
	outcome, next := ca.decide(&rec, &req, &server.grant, server.default_storage, choices, ca.Facts{
		principal = true,
		base = true,
		name = lc.locator_name(&server.loc),
		stored = server.base.settings.revision,
		probe = probe,
	})
	if outcome != .Admit {return config_admin_refuse(server, outcome)}
	n, fits := ca.encode(&rec, server.staged[:])
	if !fits {return config_admin_refuse(server, .Unavailable)}
	// Project from the server-owned image so nothing borrows the request.
	view: ca.Record
	if !ca.decode(string(server.staged[:n]), &view) {return config_admin_refuse(server, .Invalid)}
	value, projected := config_admin_project(server, &view, next, models, arena)
	if projected != .Admit {return config_admin_refuse(server, projected)}
	server.staged_n = n
	server.staged_ready = true
	return value, .None
}

// Fixed redacted refusals. No path or value is ever included.
config_admin_refusal_text :: proc(outcome: ca.Outcome) -> string {
	switch outcome {
	case .Conflict:
		return `{"data":null,"errors":[{"message":"configuration revision or profile changed","extensions":{"code":"CONFIGURATION_CONFLICT"}}]}`
	case .Invalid:
		return `{"data":null,"errors":[{"message":"invalid configuration","extensions":{"code":"INVALID_CONFIGURATION"}}]}`
	case .Unavailable, .Exhausted:
		return `{"data":null,"errors":[{"message":"configuration action unavailable","extensions":{"code":"CONFIGURATION_UNAVAILABLE"}}]}`
	case .Io, .Admit, .Denied:
	}
	return `{"data":null,"errors":[{"message":"configuration operation failed","extensions":{"code":"CONFIGURATION_IO_FAILURE"}}]}`
}

@(private = "file")
config_admin_refusal :: proc(outcome: ca.Outcome, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	text := config_admin_refusal_text(outcome)
	body, err := make([]byte, len(text), allocator)
	if err != nil {return {}, .Out_Of_Memory}
	copy(body, text)
	return gql.Response{body = body, outcome = .Failed, code = .Resolver}, .None
}

config_admin_expired :: proc(server: ^Config_Admin_Server) -> bool {
	return catalog_serve_stopped() != 0 || time.tick_diff(server.start, time.tick_now()) >= time.Duration(CATALOG_SERVE_RUN_NS)
}

// Publish the staged candidate. Returns .Admit only after durable publication.
@(private = "file")
config_admin_publish :: proc(server: ^Config_Admin_Server) -> ca.Outcome {
	if config_admin_expired(server) {return .Unavailable}
	_, reason := lc.admin_publish(&server.loc, &server.base, string(server.staged[:server.staged_n]), server.pins[:server.pin_count])
	#partial switch reason {
	case .None: return .Admit
	case .Stale: return .Conflict
	case .Exhausted: return .Exhausted
	}
	return .Io
}

// Production transport callback.
config_admin_execute_proc :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	server := cast(^Config_Admin_Server)ctx
	if server == nil || principal == nil || principal != config_admin_principal(server) {
		return gql.error_response(.Unauthenticated, allocator = allocator), .None
	}
	lim := limits
	lim.root_fields = 1
	mounted, err := gql.mount(server.schema.schema, config_admin_authorize, rawptr(server), lim)
	if err != .None {return gql.error_response(.Internal, allocator = allocator), .None}
	server.authorizations, server.resolutions, server.pin_count, server.staged_n = 0, 0, 0, 0
	server.staged_ready, server.refusal = false, .Admit
	response, exec_err := gql.execute_json(&mounted, principal, body, lim, allocator)
	if exec_err != .None {
		_ = rs.rs_settle(&server.session, false)
		return gql.error_response(.Internal, allocator = allocator), .None
	}
	outcome := server.refusal
	eligible := outcome == .Admit && response.outcome == .Data && server.authorizations == 1 && server.resolutions == 1 && server.staged_ready
	if eligible {outcome = config_admin_publish(server)}
	_ = rs.rs_settle(&server.session, eligible && outcome == .Admit)
	if outcome != .Admit {
		gql.destroy_response(&response, allocator)
		return config_admin_refusal(outcome, allocator)
	}
	if !eligible && response.outcome == .Data {
		// A skipped root selects nothing and publishes nothing.
		gql.destroy_response(&response, allocator)
		return gql.error_response(.Validation, allocator = allocator), .None
	}
	return response, .None
}
