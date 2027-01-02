#+build darwin
package main

// The unified configuration mount. One launch grants one root field. The
// resolver opens the shared owner, applies the fence and stages one candidate
// in memory. The executor publishes it after the whole bounded response has
// been encoded, while the owner lock is still held.

import "core:encoding/json"
import "core:mem"
import vmem "core:mem/virtual"
import "core:strconv"
import "core:time"
import ca "../../configadmin"
import lc "../../localconfig"
import mc "../../modelcatalog"
import pdfcli "../../pdfcli"
import rs "../../runtimesession"
import gql "../../../vendor/odin-graphql/graphql"
import "../../../vendor/odin-graphql/graphql/transport"

// Keep this at a stable address while a mounted server is in use.
Config_Unified_Server :: struct {
	session:        rs.Runtime_Session,
	principal:      u8, // its address is the one principal of this launch
	field:          Config_Unified_Field,
	name:           string, // the granted root field, borrowed from argv
	root:           string, // borrowed from argv
	// Schema storage, grant, path buffers and directory pins.
	admin:          Config_Admin_Server,
	txn:            lc.Owner_Txn,
	open:           bool,
	staged:         bool,
	view:           lc.Settings, // the active member as it will be published
	profiles:       [lc.CATALOG_MAX_PROFILES]string, // borrow txn.state
	record:         [ca.MAX_RECORD_BYTES]u8,
	allocator:      mem.Allocator,
	start:          time.Tick,
	refusal:        ca.Outcome,
	authorizations: int,
	resolutions:    int,
}

config_unified_principal :: proc(server: ^Config_Unified_Server) -> rawptr {
	return rawptr(&server.principal)
}

// The one root of this launch. The registration adds the denying anchor query
// under a mutation grant.
@(private = "file")
config_unified_root :: proc(server: ^Config_Unified_Server) -> (Noko_Root, bool) {
	switch server.field {
	case .Read: return .Configuration, true
	case .Appearance: return .Update_Appearance, true
	case .Create: return .Create_Profile, true
	case .Switch: return .Switch_Profile, true
	case .Remove: return .Remove_Profile, true
	case .Admin: return noko_admin_root(server.admin.grant.kind)
	case .None:
	}
	return .Configuration, false
}

config_unified_server_init :: proc(server: ^Config_Unified_Server, opts: Config_Unified_Options) -> bool {
	if server == nil || opts.field == .None {return false}
	// An administrative field needs the grant of the same field.
	if opts.field == .Admin && (opts.grant.kind == .None || opts.grant.kind != ca.kind_of(opts.allow)) {return false}
	server^ = {}
	server.field, server.name, server.root = opts.field, opts.allow, opts.root
	server.admin.grant = opts.grant
	server.admin.field = opts.allow
	server.allocator = context.allocator
	server.start = time.tick_now()
	rs.rs_init(&server.session)
	root, granted := config_unified_root(server)
	if !granted {return false}
	noko_register(&server.admin.schema, {root}, config_unified_resolve)
	return true
}

@(private = "file")
config_unified_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	server := cast(^Config_Unified_Server)host
	if server == nil {return .Deny}
	want := gql.Op_Kind.Query if server.field == .Read else gql.Op_Kind.Mutation
	if principal == nil || principal != config_unified_principal(server) || kind != want || field != server.name {
		_ = rs.rs_check(&server.session, false)
		return .Deny
	}
	if !server.session.base.admitted && !rs.rs_check(&server.session, true) {return .Deny}
	server.authorizations += 1
	return .Allow
}

// Also names the owner refusals of the public mount.
config_unified_outcome :: proc(o: lc.Owner_Outcome) -> ca.Outcome {
	switch o {
	case .Admit: return .Admit
	case .Denied: return .Denied
	case .Conflict: return .Conflict
	case .Exhausted, .Invalid: return .Invalid
	case .Unavailable: return .Unavailable
	case .Io, .Uncertain: return .Io
	}
	return .Io
}

// The raw string member, or a value that can never match a stored one.
@(private = "file")
config_unified_text :: proc(input: gql.Value, key: string) -> string {
	v, found := gql.value_get(input, key)
	return v.s if found && v.kind == .String else ""
}

// Point the reused admin host facts at the active member.
@(private = "file")
config_unified_bind :: proc(server: ^Config_Unified_Server, name: string) -> bool {
	a := &server.admin
	loc, reason := lc.resolve(server.root, name)
	if reason != .None {return false}
	a.loc = loc
	default_ok, cli_ok: bool
	a.default_storage, default_ok = lc.join_path(a.default_buf[:], server.root, name, CONFIG_ADMIN_STORAGE_LEAF)
	a.cli_home, cli_ok = lc.join_path(a.cli_buf[:], server.root, name, CONFIG_ADMIN_CLI_LEAF)
	return default_ok && cli_ok
}

@(private = "file")
config_unified_admin :: proc(server: ^Config_Unified_Server, args: gql.Value, models: ^Runtime_Models, arena: mem.Allocator) -> ca.Outcome {
	a := &server.admin
	state := server.txn.state
	if !config_unified_bind(server, lc.name_string(&state.active)) {return .Io}
	context.allocator = arena // the request owns its decoded text
	req := config_admin_request(a.grant.kind, args)
	if !ca.grant_covers(&a.grant, &req, a.default_storage) {return .Denied}
	probe := config_admin_probe(a, &req)
	if probe != .Admit {return probe}
	index, found := lc.shared_find(state, lc.name_string(&state.active))
	if !found {return .Io}
	settings, ok := lc.shared_project(state, index)
	if !ok {return .Io}
	source := settings.admin
	record: ca.Record
	if !ca.decode(lc.admin_string(&source), &record) {return .Io}
	choices: []ca.Choice
	if models != nil {
		listed: bool
		choices, listed = noko_choices(&models.catalog, arena)
		if !listed {return .Io}
	}
	applied := ca.apply(&record, &req, &a.grant, a.default_storage, choices)
	if applied != .Admit {return applied}
	n, fits := ca.encode(&record, server.record[:])
	if !fits || !lc.set_admin(&settings.admin, string(server.record[:n])) {return .Unavailable}
	return config_unified_outcome(lc.shared_store(state, index, &settings))
}

// A new member is generated, so the copied selection must be one of the
// built-in descriptor choices. Provider data is never copied.
@(private = "file")
config_unified_copy_allowed :: proc(server: ^Config_Unified_Server, arena: mem.Allocator) -> ca.Outcome {
	state := server.txn.state
	index, found := lc.shared_find(state, lc.name_string(&state.active))
	if !found {return .Io}
	source := state.members[index].settings.admin
	record: ca.Record
	if !ca.decode(lc.admin_string(&source), &record) {return .Io}
	descriptors, ok := runtime_models_descriptors(arena)
	if !ok {return .Io}
	_, _, _, selection := mc.runtime_select(&descriptors.catalog, NOKO_VENDORS, record.vendor, record.model)
	return selection != .Missing ? .Admit : .Unavailable
}

// The fence, then the one typed change.
config_unified_change :: proc(server: ^Config_Unified_Server, args: gql.Value, models: ^Runtime_Models, arena: mem.Allocator) -> ca.Outcome {
	input, found := gql.value_get(args, "input")
	if !found || input.kind != .Object {return .Invalid}
	revision, has_revision := gql.value_get(input, "expectedRevision")
	if !has_revision || revision.kind != .Int {return .Invalid}
	state := server.txn.state
	with_profile := !(server.field == .Admin && server.admin.grant.kind == .Http)
	fence := lc.owner_fence(state.revision, lc.name_string(&state.active), revision.i, config_unified_text(input, "expectedProfile"), with_profile)
	if fence != .Admit {return config_unified_outcome(fence)}
	switch server.field {
	case .Appearance:
		color: lc.Color
		switch config_unified_text(input, "colorScheme") {
		case "light": color = .Light
		case "dark": color = .Dark
		case "system": color = .System
		case: return .Invalid
		}
		index, active := lc.shared_find(state, lc.name_string(&state.active))
		if !active {return .Io}
		settings, ok := lc.shared_project(state, index)
		if !ok {return .Io}
		settings.color = color
		return config_unified_outcome(lc.shared_store(state, index, &settings))
	case .Create:
		if copied := config_unified_copy_allowed(server, arena); copied != .Admit {return copied}
		return config_unified_outcome(lc.owner_create(&server.txn, config_unified_text(input, "name")))
	case .Switch:
		return config_unified_outcome(lc.shared_switch(state, config_unified_text(input, "name")))
	case .Remove:
		return config_unified_outcome(lc.shared_remove(state, config_unified_text(input, "name")))
	case .Admin:
		return config_unified_admin(server, args, models, arena)
	case .None, .Read:
	}
	return .Invalid
}

// Project the candidate and the trusted defaults. No stored path is opened.
config_unified_project :: proc(server: ^Config_Unified_Server, models: ^Runtime_Models, arena: mem.Allocator) -> (gql.Value, ca.Outcome) {
	a := &server.admin
	state := server.txn.state
	name := lc.name_string(&state.active)
	index, found := lc.shared_find(state, name)
	if !found || !config_unified_bind(server, name) {return {}, .Io}
	ok: bool
	server.view, ok = lc.shared_project(state, index)
	if !ok {return {}, .Io}
	if revision_only(a.grant.kind) {
		return config_admin_object(arena,
			config_admin_field("profile", gql.v_str(name)),
			config_admin_field("revision", gql.v_int(state.revision))), .Admit
	}
	record: ca.Record
	if !ca.decode(lc.admin_string(&server.view.admin), &record) {return {}, .Io}
	for i in 0 ..< state.count {
		server.profiles[i] = lc.name_string(&state.members[i].name)
	}
	return config_view_value({
		name = name,
		revision = state.revision,
		record = &record,
		color = server.view.color,
		enabled = state.enabled == .True,
		port = state.port,
		listener = a.listener,
		profiles = server.profiles[:state.count],
		default_storage = a.default_storage,
		cli_home = a.cli_home,
		models = models,
	}, arena)
}

// One provider sample with the owner state it belongs to.
Config_Unified_Sample :: struct {
	models:         ^Runtime_Models,
	taken:          bool,
	revision:       i64,
	active, member: lc.Profile_Name,
	generation:     u64,
}

// Name the member that the full result will describe: the target of a switch,
// otherwise the active one. The owner lock is released before the provider
// load, because profile inspection takes it again.
config_unified_sample :: proc(server: ^Config_Unified_Server, args: gql.Value, arena: mem.Allocator) -> (sample: Config_Unified_Sample, outcome: ca.Outcome) {
	if server.field == .Admin && revision_only(server.admin.grant.kind) {return sample, .Admit}
	{
		txn: lc.Owner_Txn
		if o := lc.owner_begin(server.root, &txn, server.allocator); o != .Admit {
			return sample, config_unified_outcome(o)
		}
		defer lc.owner_end(&txn)
		state := txn.state
		sample.revision, sample.active, sample.member = state.revision, state.active, state.active
		if server.field == .Switch {
			input, has_input := gql.value_get(args, "input")
			if has_input && input.kind == .Object {
				if target, found := lc.shared_find(state, config_unified_text(input, "name")); found {
					sample.member = state.members[target].name
				}
			}
		}
		index, found := lc.shared_find(state, lc.name_string(&sample.member))
		if !found {return sample, .Io}
		sample.generation = state.members[index].generation
		if server.field == .Admin {
			// An operand outside the grant is refused later without any sample.
			if !config_unified_bind(server, lc.name_string(&sample.member)) {return sample, .Io}
			context.allocator = arena
			req := config_admin_request(server.admin.grant.kind, args)
			if !ca.grant_covers(&server.admin.grant, &req, server.admin.default_storage) {return sample, .Admit}
		}
	}
	sample.models, outcome = runtime_models_load(server.root, lc.name_string(&sample.member), sample.generation, arena)
	sample.taken = outcome == .Admit
	return sample, outcome
}

// The member, selection and revision are still the sampled ones.
config_unified_sample_holds :: proc(server: ^Config_Unified_Server, sample: ^Config_Unified_Sample) -> bool {
	state := server.txn.state
	if state.revision != sample.revision || lc.name_string(&state.active) != lc.name_string(&sample.active) {return false}
	index, found := lc.shared_find(state, lc.name_string(&sample.member))
	return found && state.members[index].generation == sample.generation
}

@(private = "file")
config_unified_refuse :: proc(server: ^Config_Unified_Server, outcome: ca.Outcome) -> (gql.Value, gql.Resolver_Error) {
	server.refusal = outcome
	return {}, .Failed
}

config_unified_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	server := cast(^Config_Unified_Server)host
	if server == nil || principal != config_unified_principal(server) || field != server.name {return {}, .Failed}
	if (kind == .Query) != (server.field == .Read) || server.resolutions != 0 {return {}, .Failed}
	server.resolutions += 1
	if !rs.rs_dispatch(&server.session) {return config_unified_refuse(server, .Io)}
	sample, sampled := config_unified_sample(server, args, arena)
	if sampled != .Admit {return config_unified_refuse(server, sampled)}
	if o := lc.owner_begin(server.root, &server.txn, server.allocator); o != .Admit {
		return config_unified_refuse(server, config_unified_outcome(o))
	}
	server.open = true
	if sample.taken && !config_unified_sample_holds(server, &sample) {
		return config_unified_refuse(server, .Conflict)
	}
	if server.field != .Read {
		if outcome := config_unified_change(server, args, sample.models, arena); outcome != .Admit {
			return config_unified_refuse(server, outcome)
		}
		server.staged = true
	}
	view, projected := config_unified_project(server, sample.models, arena)
	if projected != .Admit {return config_unified_refuse(server, projected)}
	return view, .None
}

// The message and code of one typed refusal.
config_unified_error :: proc(outcome: ca.Outcome) -> (message, code: string) {
	switch outcome {
	case .Invalid, .Exhausted: return "invalid configuration", "INVALID_CONFIGURATION"
	case .Conflict: return "configuration revision or profile changed", "CONFIGURATION_CONFLICT"
	case .Unavailable: return "configuration action unavailable", "CONFIGURATION_UNAVAILABLE"
	case .Denied: return "configuration action forbidden", "FORBIDDEN"
	case .Admit, .Io:
	}
	return "configuration operation failed", "CONFIGURATION_IO_FAILURE"
}

// Replace only the generic resolver message and code of the engine response.
// Paths, including aliases, are kept.
config_unified_map_error :: proc(body: []byte, outcome: ca.Outcome, allocator: mem.Allocator) -> ([]byte, bool) {
	// A growing arena honors map alignment.
	arena: vmem.Arena
	if vmem.arena_init_growing(&arena) != .None {return nil, false}
	defer vmem.arena_destroy(&arena)
	scratch := vmem.arena_allocator(&arena)
	context.allocator = scratch
	parsed, err := json.parse(body, .JSON, true, scratch)
	if err != .None {return nil, false}
	envelope, is_object := parsed.(json.Object)
	if !is_object {return nil, false}
	errors, is_list := envelope["errors"].(json.Array)
	if !is_list || len(errors) != 1 {return nil, false}
	first, is_error := errors[0].(json.Object)
	if !is_error {return nil, false}
	message, code := config_unified_error(outcome)
	b: Builder
	b_put(&b, `{"data":null,"errors":[{"message":`)
	b_json(&b, message)
	if path, has_path := first["path"].(json.Array); has_path {
		b_put(&b, `,"path":[`)
		for part, i in path {
			if i > 0 {b_put(&b, ",")}
			#partial switch v in part {
			case json.String: b_json(&b, string(v))
			case json.Integer:
				digits: [32]u8
				b_put(&b, strconv.write_int(digits[:], i64(v), 10))
			case: return nil, false
			}
		}
		b_put(&b, "]")
	}
	b_put(&b, `,"extensions":{"code":`)
	b_json(&b, code)
	b_put(&b, `}}]}`)
	if b.overflow {return nil, false}
	out, alloc_err := make([]byte, b.n, allocator)
	if alloc_err != nil {return nil, false}
	copy(out, b.buf[:b.n])
	return out, true
}

@(private = "file")
config_unified_expired :: proc(server: ^Config_Unified_Server) -> bool {
	return catalog_serve_stopped() != 0 || time.tick_diff(server.start, time.tick_now()) >= time.Duration(CATALOG_SERVE_RUN_NS)
}

@(private = "file")
config_unified_publish :: proc(server: ^Config_Unified_Server) -> ca.Outcome {
	a := &server.admin
	if config_unified_expired(server) {return .Unavailable}
	if !lc.pins_unchanged(a.pins[:a.pin_count]) {return .Io}
	return config_unified_outcome(lc.owner_commit(&server.txn))
}

// Production transport callback.
config_unified_execute_proc :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	server := cast(^Config_Unified_Server)ctx
	if server == nil || principal == nil || principal != config_unified_principal(server) {
		return gql.error_response(.Unauthenticated, allocator = allocator), .None
	}
	lim := limits
	lim.root_fields = 1
	mounted, err := gql.mount(server.admin.schema.schema, config_unified_authorize, rawptr(server), lim)
	if err != .None {return gql.error_response(.Internal, allocator = allocator), .None}
	server.authorizations, server.resolutions, server.admin.pin_count = 0, 0, 0
	server.staged, server.open, server.refusal = false, false, .Admit
	defer if server.open {
		lc.owner_end(&server.txn)
		server.open = false
	}
	response, exec_err := gql.execute_json(&mounted, principal, body, lim, allocator)
	if exec_err != .None {
		_ = rs.rs_settle(&server.session, false)
		return gql.error_response(.Internal, allocator = allocator), .None
	}
	complete := response.outcome == .Data && server.authorizations == 1 && server.resolutions == 1
	outcome := server.refusal
	if outcome == .Admit && complete && server.staged {outcome = config_unified_publish(server)}
	_ = rs.rs_settle(&server.session, complete && outcome == .Admit)
	if server.refusal != .Admit {
		mapped, ok := config_unified_map_error(response.body, outcome, allocator)
		gql.destroy_response(&response, allocator)
		if !ok {return gql.error_response(.Internal, allocator = allocator), .None}
		return gql.Response{body = mapped, outcome = .Failed, code = .Resolver}, .None
	}
	if outcome != .Admit {
		// Publication failed after a complete response was encoded.
		gql.destroy_response(&response, allocator)
		message, code := config_unified_error(outcome)
		b: Builder
		b_put(&b, `{"data":null,"errors":[{"message":`)
		b_json(&b, message)
		b_put(&b, `,"extensions":{"code":`)
		b_json(&b, code)
		b_put(&b, `}}]}`)
		failed, alloc_err := make([]byte, b.n, allocator)
		if alloc_err != nil {return {}, .Out_Of_Memory}
		copy(failed, b.buf[:b.n])
		return gql.Response{body = failed, outcome = .Failed, code = .Resolver}, .None
	}
	if response.outcome == .Data && !complete {
		// A skipped root selects nothing and publishes nothing.
		gql.destroy_response(&response, allocator)
		return gql.error_response(.Validation, allocator = allocator), .None
	}
	return response, .None
}

Config_Unified_Serve :: struct {
	server:     Config_Unified_Server,
	using shot: Oneshot,
}

@(private = "file")
config_unified_identify :: proc(ctx: rawptr, headers: []transport.Header, arena: mem.Allocator) -> (rawptr, bool) {
	serve := cast(^Config_Unified_Serve)ctx
	if serve == nil || serve.shot.authority_len == 0 {return nil, false}
	if !service_origin_ok(headers, string(serve.shot.authority[:serve.shot.authority_len])) {return nil, false}
	serve.session = &serve.server.session
	serve.principal = config_unified_principal(&serve.server)
	return oneshot_identify(&serve.shot, headers, arena)
}

@(private = "file")
config_unified_mount_proc :: proc(ctx: rawptr) -> bool {
	server := cast(^Config_Unified_Server)ctx
	limits := config_admin_limits()
	_, err := gql.mount(server.admin.schema.schema, config_unified_authorize, ctx, limits)
	return err == .None
}

@(private = "file")
config_unified_run :: proc(opts: Config_Unified_Options, start: time.Tick) -> int {
	serve := new(Config_Unified_Serve)
	if serve == nil {return catalog_serve_fail("memory", 1)}
	defer {
		mem.zero_explicit(serve, size_of(Config_Unified_Serve))
		free(serve)
	}
	if !config_unified_server_init(&serve.server, opts) {return catalog_serve_fail("operands", 1)}
	serve.server.start = start
	defer oneshot_close(&serve.shot, &serve.server.session)
	serve.session = &serve.server.session
	serve.principal = config_unified_principal(&serve.server)
	return oneshot_run(
		&serve.shot, &serve.server.session, config_unified_mount_proc, rawptr(&serve.server),
		config_unified_execute_proc, rawptr(&serve.server), config_unified_identify, rawptr(serve),
		config_admin_limits(), start,
	)
}

// Entry for argv after `workflow serve` that names the unified or a mixed form.
config_unified_serve_main :: proc(tail: []string) -> int {
	opts, help, ok := config_unified_parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, CONFIG_UNIFIED_USAGE)
		return 2
	}
	if help {return 0 if pdfcli.write_all(.Out, CONFIG_UNIFIED_HELP) else 1}
	start := time.tick_now()
	if !catalog_serve_signals_cooperative() {return catalog_serve_fail("signal", 1)}
	catalog_serve_arm_backstop()
	code := config_unified_run(opts, start)
	catalog_serve_signals_restore()
	if sig := catalog_serve_stopped(); sig != 0 {return 128 + int(sig)}
	return code
}
