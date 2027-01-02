package main

// `noko provider serve --once`: one authenticated loopback GraphQL request
// with the authority fixed by the operator command. At most one root is
// planned and it is dispatched at most once through the runtime session
// wrapper. Scope denial and domain failure carry fixed public messages.

import "core:mem"
import "core:strings"
import "core:time"
import flowapi "../../flowapi"
import lc "../../localconfig"
import pv "../../providers"
import rs "../../runtimesession"
import gql "../../../vendor/odin-graphql/graphql"

PROVIDER_FORBIDDEN_BODY :: `{"errors":[{"message":"scope_insufficient","extensions":{"code":"FORBIDDEN"}}]}`
PROVIDER_ERROR_BODY :: `{"data":null,"errors":[{"message":"provider operation failed","extensions":{"code":"PROVIDER_ERROR"}}]}`

// Keep this storage at a stable address until the mounted server is unused.
Provider_Schema :: struct {
	model_fields:    [8]gql.Field_Def,
	origin_fields:   [6]gql.Field_Def,
	instance_fields: [12]gql.Field_Def,
	list_fields:     [3]gql.Field_Def,
	payload_fields:  [3]gql.Field_Def,
	refresh_inputs:  [1]gql.Input_Field,
	save_inputs:     [8]gql.Input_Field,
	remove_inputs:   [1]gql.Input_Field,
	types:           [9]gql.Type_Def,
	show_args:       [1]gql.Input_Field,
	catalog_args:    [1]gql.Input_Field,
	refresh_args:    [1]gql.Input_Field,
	save_args:       [1]gql.Input_Field,
	remove_args:     [1]gql.Input_Field,
	queries:         [3]gql.Root,
	mutations:       [3]gql.Root,
	schema:          gql.Schema,
}

Provider_Server :: struct {
	session:   rs.Runtime_Session,
	schema:    Provider_Schema,
	principal: u8, // its address is the one principal of this host
	scope:     Provider_Scope,
	operation: pv.Op,
	applies:   int, // checked operations started
	// A registering host opts into the historical model fields, the custom
	// declaration label and the local model origin. The serve mount keeps null.
	historical_models: bool,
	narrow:    bool, // the request has less output budget than the host's
	reason:    pv.Reason, // private diagnostic, never projected
}

provider_principal :: proc(server: ^Provider_Server) -> rawptr {
	return rawptr(&server.principal)
}

provider_limits :: proc() -> gql.Limits {
	limits := flowapi.service_limits()
	limits.root_fields = 1
	// Bounded so that no accepted mutation can exceed the response budget.
	limits.aliases = 8
	limits.result_nodes = 1 << 18
	limits.projected_nodes = 1 << 19
	limits.response_bytes = 16 << 20
	return limits
}

provider_root_allowed :: proc "contextless" (op: pv.Op, kind: gql.Op_Kind, field: string) -> bool {
	switch op {
	case .List: return kind == .Query && (field == "providers" || field == "modelCatalog")
	case .Show: return kind == .Query && field == "provider"
	case .Refresh: return kind == .Mutation && field == "refreshProviders"
	case .Add, .Update: return kind == .Mutation && field == "saveProviderInstance"
	case .Remove: return kind == .Mutation && field == "removeProviderInstance"
	}
	return false
}

// The one definition of the provider types and roots. noko_register reuses it.
provider_schema_init :: proc(s: ^Provider_Schema) {
	s^ = {}
	s.model_fields = {
		{name = "id", type = gql.ty_nn("String")},
		{name = "label", type = gql.ty("String")},
		{name = "sources", type = gql.ty_nn_list_nn_items("String")},
		{name = "reasoningEfforts", type = gql.ty_nn_list_nn_items("String")},
		{name = "serviceTiers", type = gql.ty_nn_list_nn_items("String")},
		{name = "modes", type = gql.ty_nn_list_nn_items("String")},
		{name = "observedAt", type = gql.ty("String")},
		{name = "origin", type = gql.ty("BotOrigin")},
	}
	s.origin_fields = {
		{name = "remote", type = gql.ty_nn("String")},
		{name = "serverId", type = gql.ty("String")},
		{name = "serverName", type = gql.ty("String")},
		{name = "verified", type = gql.ty_nn("Boolean")},
		{name = "connection", type = gql.ty_nn("String")},
		{name = "observedAt", type = gql.ty_nn("String")},
	}
	s.instance_fields = {
		{name = "instanceId", type = gql.ty_nn("String")},
		{name = "driver", type = gql.ty_nn("String")},
		{name = "builtIn", type = gql.ty_nn("Boolean")},
		{name = "availability", type = gql.ty("String")},
		{name = "failures", type = gql.ty_nn_list_nn_items("String")},
		{name = "probedAt", type = gql.ty("String")},
		{name = "label", type = gql.ty("String")},
		{name = "account", type = gql.ty("String")},
		{name = "authentication", type = gql.ty("String")},
		{name = "version", type = gql.ty("String")},
		{name = "models", type = gql.ty_nn_list_nn_items("CatalogModel")},
		{name = "origin", type = gql.ty_nn("BotOrigin")},
	}
	s.list_fields = {
		{name = "providers", type = gql.ty_nn_list_nn_items("ProviderInstance")},
		{name = "revision", type = gql.ty_nn("String")},
		{name = "origin", type = gql.ty("BotOrigin")},
	}
	s.payload_fields = {
		{name = "provider", type = gql.ty_nn("ProviderInstance")},
		{name = "revision", type = gql.ty_nn("String")},
		{name = "origin", type = gql.ty("BotOrigin")},
	}
	s.refresh_inputs = {{name = "instanceId", type = gql.ty("String")}}
	s.save_inputs = {
		{name = "instanceId", type = gql.ty_nn("String")},
		{name = "driver", type = gql.ty("String")},
		{name = "label", type = gql.ty("String")},
		{name = "account", type = gql.ty("String")},
		{name = "providerName", type = gql.ty("String")},
		{name = "providerProxy", type = gql.ty("String")},
		{name = "customModels", type = gql.ty_list_nn_items("String")},
		{name = "apiKeyEnvironment", type = gql.ty("String")},
	}
	s.remove_inputs = {{name = "instanceId", type = gql.ty_nn("String")}}
	s.types = {
		{name = "CatalogModel", kind = .Object, fields = s.model_fields[:]},
		{name = "BotOrigin", kind = .Object, fields = s.origin_fields[:]},
		{name = "ProviderInstance", kind = .Object, fields = s.instance_fields[:]},
		{name = "ModelCatalogPayload", kind = .Object, fields = s.list_fields[:]},
		{name = "ProviderListPayload", kind = .Object, fields = s.list_fields[:]},
		{name = "ProviderPayload", kind = .Object, fields = s.payload_fields[:]},
		{name = "RefreshProvidersInput", kind = .Input_Object, inputs = s.refresh_inputs[:]},
		{name = "SaveProviderInstanceInput", kind = .Input_Object, inputs = s.save_inputs[:]},
		{name = "RemoveProviderInstanceInput", kind = .Input_Object, inputs = s.remove_inputs[:]},
	}
	s.show_args = {{name = "instanceId", type = gql.ty_nn("String")}}
	s.catalog_args = {{name = "providerInstanceId", type = gql.ty("String")}}
	s.refresh_args = {{name = "input", type = gql.ty_nn("RefreshProvidersInput")}}
	s.save_args = {{name = "input", type = gql.ty_nn("SaveProviderInstanceInput")}}
	s.remove_args = {{name = "input", type = gql.ty_nn("RemoveProviderInstanceInput")}}
	s.queries = {
		{name = "providers", result = gql.ty_nn("ProviderListPayload"), resolve = provider_gql_resolve},
		{name = "provider", args = s.show_args[:], result = gql.ty_nn("ProviderPayload"), resolve = provider_gql_resolve},
		{name = "modelCatalog", args = s.catalog_args[:], result = gql.ty_nn("ModelCatalogPayload"), resolve = provider_gql_resolve},
	}
	s.mutations = {
		{name = "refreshProviders", args = s.refresh_args[:], result = gql.ty_nn("ProviderListPayload"), resolve = provider_gql_resolve},
		{name = "saveProviderInstance", args = s.save_args[:], result = gql.ty_nn("ProviderPayload"), resolve = provider_gql_resolve},
		{name = "removeProviderInstance", args = s.remove_args[:], result = gql.ty_nn("ProviderListPayload"), resolve = provider_gql_resolve},
	}
	s.schema = {types = s.types[:], queries = s.queries[:], mutations = s.mutations[:]}
}

// Prepare the server in place. The grant is exactly the launch operation.
provider_server_init :: proc(server: ^Provider_Server, loc: lc.Locator, actor: string, operation: pv.Op, expected: u64) -> bool {
	if server == nil || !loc.valid || !lc.valid_name(actor) {return false}
	server^ = {}
	server.scope = Provider_Scope{loc = loc, actor = actor, grant = {operation}, expected = expected}
	server.operation = operation
	rs.rs_init(&server.session)
	provider_schema_init(&server.schema)
	return true
}

provider_server_mount_ok :: proc(server: ^Provider_Server) -> bool {
	_, err := gql.mount(server.schema.schema, provider_authorize, rawptr(server), provider_limits())
	return err == .None
}

@(private = "file")
provider_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	server := cast(^Provider_Server)host
	if server == nil {return .Deny}
	if principal == nil || principal != provider_principal(server) || !provider_root_allowed(server.operation, kind, field) {
		_ = rs.rs_check(&server.session, false)
		return .Deny
	}
	if server.session.base.admitted {return .Allow}
	return .Allow if rs.rs_check(&server.session, true) else .Deny
}

// Request values copied into the request arena. A failed allocation clears ok
// and the whole answer is refused.
Builder_Arena :: struct {
	arena:    mem.Allocator,
	ok:       bool,
	observed: string, // one host timestamp for every origin of a response
	historical_models: bool,
}

@(private = "file")
gql_text :: proc(b: ^Builder_Arena, s: string) -> gql.Value {
	copied, err := strings.clone(s, b.arena)
	if err != nil {b.ok = false}
	return gql.v_str(copied)
}

@(private = "file")
gql_list :: proc(b: ^Builder_Arena, n: int) -> []gql.Value {
	items, err := make([]gql.Value, n, b.arena)
	if err != nil {
		b.ok = false
		return nil
	}
	return items
}

@(private = "file")
gql_object :: proc(b: ^Builder_Arena, fields: ..gql.Field_Value) -> gql.Value {
	out, err := make([]gql.Field_Value, len(fields), b.arena)
	if err != nil {
		b.ok = false
		return gql.v_null()
	}
	copy(out, fields)
	return gql.v_obj(out)
}

@(private = "file")
gql_origin :: proc(b: ^Builder_Arena) -> gql.Value {
	return gql_object(
		b,
		{name = "remote", value = gql.v_str("local")},
		{name = "serverId", value = gql.v_null()},
		{name = "serverName", value = gql.v_null()},
		{name = "verified", value = gql.v_bool(true)},
		{name = "connection", value = gql.v_str("local")},
		{name = "observedAt", value = gql.v_str(b.observed)},
	)
}

@(private = "file")
decimal_field :: proc "contextless" (dst: []u8, v: int) {
	x := v
	for i := len(dst) - 1; i >= 0; i -= 1 {
		dst[i] = u8('0' + x % 10)
		x /= 10
	}
}

// RFC 3339 in UTC at whole seconds.
rfc3339_utc :: proc(at: time.Time, arena: mem.Allocator) -> (string, bool) {
	year, month, day := time.date(at)
	hour, minute, second := time.clock_from_time(at)
	text, err := make([]u8, 20, arena)
	if err != nil {return "", false}
	copy(text, "0000-00-00T00:00:00Z")
	decimal_field(text[0:4], year)
	decimal_field(text[5:7], int(month))
	decimal_field(text[8:10], day)
	decimal_field(text[11:13], hour)
	decimal_field(text[14:16], minute)
	decimal_field(text[17:19], second)
	return string(text), true
}

@(private = "file")
gql_instance :: proc(b: ^Builder_Arena, v: pv.Instance) -> gql.Value {
	models: [pv.MAX_VIEW_MODELS]pv.Model_View
	n := pv.instance_models(v, &models)
	out := gql_list(b, n)
	if !b.ok {return gql.v_null()}
	for i in 0 ..< n {
		m := &models[i]
		count := (.Default in m.sources ? 1 : 0) + (.Custom in m.sources ? 1 : 0)
		sources := gql_list(b, count)
		efforts := gql_list(b, m.effort != "" ? 1 : 0)
		if !b.ok {return gql.v_null()}
		k := 0
		if .Default in m.sources {
			sources[k] = gql.v_str("default")
			k += 1
		}
		if .Custom in m.sources {sources[k] = gql.v_str("custom")}
		if m.effort != "" {efforts[0] = gql_text(b, m.effort)}
		out[i] = gql_object(
			b,
			{name = "id", value = gql_text(b, m.id)},
			{name = "label", value = b.historical_models && .Custom in m.sources ? gql_text(b, m.id) : gql.v_null()},
			{name = "sources", value = gql.v_list(sources)},
			{name = "reasoningEfforts", value = gql.v_list(efforts)},
			{name = "serviceTiers", value = gql.v_list(nil)},
			{name = "modes", value = gql.v_list(nil)},
			{name = "observedAt", value = gql.v_null()},
			{name = "origin", value = b.historical_models ? gql_origin(b) : gql.v_null()},
		)
	}
	availability, probed := gql.v_null(), gql.v_null()
	failure := ""
	if v.obs != nil {
		availability = gql.v_str(pv.availability_text(v.obs.state))
		failure = pv.failure_text(v.obs.state)
		digits, ok := runtime_decimal(u64(v.obs.at), b.arena)
		if !ok {b.ok = false}
		probed = gql.v_str(digits)
	}
	failures := gql_list(b, failure != "" ? 1 : 0)
	if !b.ok {return gql.v_null()}
	if failure != "" {failures[0] = gql.v_str(failure)}
	label := gql.v_null()
	if v.reg != nil && v.reg.label.n > 0 {label = gql_text(b, pv.text_of(&v.reg.label))}
	return gql_object(
		b,
		{name = "instanceId", value = gql_text(b, v.id)},
		{name = "driver", value = gql.v_str(pv.driver_id(v.driver))},
		{name = "builtIn", value = gql.v_bool(v.built_in)},
		{name = "availability", value = availability},
		{name = "failures", value = gql.v_list(failures)},
		{name = "probedAt", value = probed},
		{name = "label", value = label},
		{name = "account", value = gql.v_null()},
		{name = "authentication", value = gql.v_null()},
		{name = "version", value = gql.v_null()},
		{name = "models", value = gql.v_list(out)},
		{name = "origin", value = gql_origin(b)},
	)
}

gql_payload :: proc(b: ^Builder_Arena, snap: ^pv.Snapshot, id: string, one: bool) -> (gql.Value, bool) {
	selected: [pv.MAX_VIEW]pv.Instance
	n := pv.selection(snap, id, &selected)
	revision, ok := runtime_decimal(snap.revision, b.arena)
	if !ok {return {}, false}
	body: gql.Field_Value
	if one {
		if n != 1 {return {}, false}
		body = {name = "provider", value = gql_instance(b, selected[0])}
	} else {
		items := gql_list(b, n)
		if !b.ok {return {}, false}
		for i in 0 ..< n {items[i] = gql_instance(b, selected[i])}
		body = {name = "providers", value = gql.v_list(items)}
	}
	value := gql_object(b, body, {name = "revision", value = gql.v_str(revision)}, {name = "origin", value = gql_origin(b)})
	return value, b.ok
}

// An absent or null optional string is empty. present distinguishes an
// explicitly empty one, which is invalid.
@(private = "file")
optional_string :: proc(v: gql.Value, name: string) -> (s: string, present: bool) {
	f, found := gql.value_get(v, name)
	if !found || f.kind != .String {return "", false}
	return f.s, true
}

// Decode the coerced arguments of one admitted root into a checked command.
// Omitted and null optional values are absent and preserve prior data.
provider_decode :: proc(op: pv.Op, field: string, args: gql.Value) -> (cmd: pv.Command, shown: string, ok: bool) {
	id, driver, env, label: string
	has_id, has_driver, has_env, has_label, has_models: bool
	models: [pv.MAX_CUSTOM]string
	count := 0
	input := args
	#partial switch op {
	case .List:
		if field == "modelCatalog" {id, has_id = optional_string(args, "providerInstanceId")}
	case .Show:
		id, has_id = optional_string(args, "instanceId")
	case .Add, .Update, .Remove, .Refresh:
		found: bool
		input, found = gql.value_get(args, "input")
		if !found || input.kind != .Object {return}
		id, has_id = optional_string(input, "instanceId")
	}
	if has_id && !pv.valid_id(id) {return}
	if op == .Add || op == .Update {
		// Metadata this host cannot keep is refused, never discarded.
		for name in ([]string{"account", "providerName", "providerProxy"}) {
			if _, present := optional_string(input, name); present {return}
		}
		driver, has_driver = optional_string(input, "driver")
		if (has_driver && driver == "") || (op == .Add && !has_driver) {return}
		env, has_env = optional_string(input, "apiKeyEnvironment")
		if has_env && env == "" {return}
		label, has_label = optional_string(input, "label")
		if has_label && !pv.valid_label(label) {return}
		if list, found := gql.value_get(input, "customModels"); found && list.kind == .List {
			// The raw count is bounded before deduplication.
			if len(list.items) > pv.MAX_CUSTOM {return}
			has_models = true
			for item in list.items {
				if item.kind != .String || !pv.valid_custom_model_input(item.s) {return}
				known := false
				for m in models[:count] {
					if m == item.s {known = true}
				}
				if known {continue}
				models[count] = item.s
				count += 1
			}
		}
	}
	// A query filter that names nothing is a selection, not a command operand.
	operand := id
	if op == .List {operand = ""}
	cmd, ok = provider_command(op, operand, driver, env, models[:count], has_models)
	if ok && has_label {
		cmd.label, ok = pv.text_make(label)
		cmd.has_label = true
	}
	cmd.keep_driver = op == .Update
	return cmd, id, ok
}

provider_gql_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	server := cast(^Provider_Server)host
	if server == nil || principal == nil || principal != provider_principal(server) || !provider_root_allowed(server.operation, kind, field) {
		return {}, .Failed
	}
	if !rs.rs_dispatch(&server.session) {return {}, .Failed}
	value, ok := provider_answer(server, field, args, arena)
	if !rs.rs_settle(&server.session, ok) || !ok {return {}, .Failed}
	return value, .None
}

provider_answer :: proc(server: ^Provider_Server, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, bool) {
	cmd, id, ok := provider_decode(server.operation, field, args)
	if !ok {
		server.reason = .Bad_Value
		return {}, false
	}
	// A write is refused before it starts when its result might not fit.
	if pv.is_write(server.operation) && server.narrow {return {}, false}
	// Allocated before the operation so that a commit is never followed by
	// these allocations failing.
	snap, err := new(pv.Snapshot, arena)
	if err != nil {return {}, false}
	observed, stamped := rfc3339_utc(time.now(), arena)
	if !stamped {return {}, false}
	// A generated member has no registration owner. Opening ROOT/NAME for it
	// could read or write a stale directory of the same name.
	generation, known := member_generation(lc.locator_root(&server.scope.loc), lc.locator_name(&server.scope.loc))
	if !known || generation != 0 {
		server.reason = .Unsupported
		return {}, false
	}
	server.applies += 1
	server.reason = provider_apply(&server.scope, &cmd, snap)
	if server.reason != .None {return {}, false}
	// An unusable models file shows no default.
	_ = snapshot_load_defaults(snap, process_home())
	b := Builder_Arena{arena = arena, ok = true, observed = observed, historical_models = server.historical_models}
	shown := id
	if server.operation == .Remove {shown = ""}
	// A catalog filter that matches nothing yields an empty list.
	one := server.operation == .Show || server.operation == .Add || server.operation == .Update
	return gql_payload(&b, snap, shown, one)
}

// Production transport callback. ctx must be the Provider_Server and
// principal its own principal.
provider_execute_proc :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	server := cast(^Provider_Server)ctx
	if server == nil || principal == nil || principal != provider_principal(server) {
		return gql.error_response(.Unauthenticated, allocator = allocator), .None
	}
	// One raw root whatever the caller allows. Stricter limits stay. The
	// planner validates the whole document before the resolver runs.
	bounded := limits
	bounded.root_fields = min(bounded.root_fields, 1)
	full := provider_limits()
	server.narrow = bounded.result_nodes < full.result_nodes || bounded.projected_nodes < full.projected_nodes || bounded.response_bytes < full.response_bytes
	mounted, err := gql.mount(server.schema.schema, provider_authorize, rawptr(server), bounded)
	if err != .None {return gql.error_response(.Internal, allocator = allocator), .None}
	response, xerr := gql.execute_json(&mounted, principal, body, bounded, allocator)
	if xerr != .None {return response, xerr}
	replacement := ""
	#partial switch response.code {
	case .Forbidden: replacement = PROVIDER_FORBIDDEN_BODY
	case .Resolver: replacement = PROVIDER_ERROR_BODY
	}
	if replacement == "" {return response, .None}
	bytes, aerr := make([]byte, len(replacement), allocator)
	if aerr != nil {
		gql.destroy_response(&response, allocator)
		return {}, .Out_Of_Memory
	}
	copy(bytes, replacement)
	delete(response.body, allocator)
	response.body = bytes
	return response, .None
}

@(private = "file")
provider_mount_proc :: proc(ctx: rawptr) -> bool {
	return provider_server_mount_ok(cast(^Provider_Server)ctx)
}

@(private = "file")
Provider_Serve :: struct {
	server:     Provider_Server,
	using shot: Oneshot,
}

provider_serve_main :: proc(loc: lc.Locator, actor: string, operation: pv.Op, expected: u64) -> int {
	start := time.tick_now()
	if !catalog_serve_signals() {return catalog_serve_fail("signal", 1)}
	catalog_serve_arm_backstop()
	serve, err := new(Provider_Serve)
	if err != nil {return catalog_serve_fail("memory", 1)}
	defer {
		mem.zero_explicit(serve, size_of(Provider_Serve))
		free(serve)
	}
	if !provider_server_init(&serve.server, loc, actor, operation, expected) {return catalog_serve_fail("operands", 1)}
	defer oneshot_close(&serve.shot, &serve.server.session)
	serve.session = &serve.server.session
	serve.principal = provider_principal(&serve.server)
	return oneshot_run(
		&serve.shot, &serve.server.session, provider_mount_proc, rawptr(&serve.server),
		provider_execute_proc, rawptr(&serve.server), oneshot_identify, rawptr(&serve.shot),
		provider_limits(), start,
	)
}
