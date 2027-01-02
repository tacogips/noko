#+build darwin
package main

// The composite JSON profile of `noko serve --graphql-public`. The context is
// built once before publication, mounts one schema of the granted domains and
// answers every admitted request on it. See
// docs/migration/noko-graphql-public-dispatch.md.

import "core:mem"
import ins "../../instances"
import "../../webdispatch"
import wg "../../webgraphql"
import "../../webhost"
import gql "../../../vendor/odin-graphql/graphql"

// The native entries, replaced by tests.
Web_Public_Reads :: struct {
	instance: Instance_Execute_Proc,
	sessions: Web_Session_Reads,
}

// Keep at a stable address while mounted.
Web_Public :: struct {
	dispatcher: webdispatch.Dispatcher,
	profile:    string,
	store:      webhost.Store,
	services:   webhost.Graphql_Services,
	instance:   Instance_Execute_Proc,
	instances:  Web_Instances,
	sessions:   Web_Sessions,
	probe:      Web_Probe_Schema,
	probe_root: [1]webdispatch.Root,
	port:       u16, // the served port, the same for every request
	// The separately granted owner families, unused without a grant.
	owner:         Web_Owner,
	configuration: Web_Config,
	providers:     Web_Providers,
	history:       Web_History,
	catalog:       Web_Catalog,
	console:       Web_Console, // the separately granted console roots
}

// Mount the configuration and provider fields named by the launch. The owner
// root must be adopted, active under the launch profile and apart from every
// other granted root.
@(private = "file")
web_public_owner_open :: proc(w: ^Web_Public, config: ^webhost.Graphql_Config, allocator: mem.Allocator) -> bool {
	grants := &config.grants
	if grants.config_count == 0 && grants.provider_count == 0 { return true }
	root := config.services.roots[.Config]
	if root == "" || !web_owner_open(&w.owner, root, config.profile, allocator) { return false }
	for other, service in config.services.roots {
		if service == .Config || other == "" { continue }
		if web_within(root, other) || web_within(other, root) { return false }
	}
	// The catalog configuration and the instance store are roots too.
	for other in ([2]string{config.catalog_config, config.store.root}) {
		if other != "" && (web_within(root, other) || web_within(other, root)) { return false }
	}
	if grants.config_count > 0 {
		w.configuration.owner = &w.owner
		if !web_config_grants(&w.configuration, grants.config[:grants.config_count]) { return false }
		domain, built := web_config_domain(&w.configuration)
		if !built || webdispatch.register(&w.dispatcher, domain) != .None { return false }
	}
	if grants.provider_count > 0 {
		w.providers.owner = &w.owner
		if !web_providers_grants(&w.providers, grants.provider[:grants.provider_count]) { return false }
		domain, built := web_providers_domain(&w.providers)
		if !built || webdispatch.register(&w.dispatcher, domain) != .None { return false }
	}
	return true
}

@(private = "file")
web_public_probe_granted :: proc(ctx: rawptr) -> bool {
	return true // the sample itself needs no store
}

// The first instance in service order, null without a store.
@(private = "file")
web_public_probe :: proc(ctx, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	w := cast(^Web_Public)ctx
	if w.store.root == "" {
		value, ok := web_probe_value(w.port, false, nil, arena)
		return value, .None if ok else .Failed
	}
	if !webdispatch.enter(principal) { return {}, .Failed }
	result := w.instance(w.instances.decoder.target, web_probe_operation(), context.allocator)
	defer ins.result_release(&result)
	if result.error != .None || len(result.items) > wg.SAMPLE_LIMIT {
		web_instance_fail(principal, result.error if result.error != .None else .Corrupt, 0)
		return {}, .Failed
	}
	rows, ok := web_probe_rows(result.items, arena)
	value: gql.Value
	if ok { value, ok = web_probe_value(w.port, true, rows, arena) }
	if !ok {
		web_instance_fail(principal, .Resource, 0)
		return {}, .Failed
	}
	return value, .None
}

// Register the granted domains and mount once. Writes need both the grant and
// the writer's admitted definition.
web_public_open_with :: proc(config: ^webhost.Graphql_Config, reads: Web_Public_Reads, allocator: mem.Allocator) -> (^Web_Public, bool) {
	w, err := new(Web_Public, allocator)
	if err != nil { return nil, false }
	w.profile, w.store, w.services, w.instance = config.profile, config.store, config.services, reads.instance
	web_probe_schema_init(&w.probe)
	w.probe_root[0] = {
		root    = {name = wg.PROBE_ROOT, result = gql.ty_nn(WEB_PROBE_TYPE), resolve = web_public_probe},
		scope   = .Read,
		granted = web_public_probe_granted,
	}
	ok := webdispatch.register(&w.dispatcher, {
		key = "webProbe", ctx = w, limits = instance_limits(), types = w.probe.types[:], queries = w.probe_root[:],
	}) == .None
	if ok && config.store.root != "" {
		target := ins.Target{root = config.store.root, profile = config.profile, scope = config.store.scope}
		definition := config.services.roots[.Definitions] if config.grants.write else ""
		ok = web_instances_init(&w.instances, target, definition, reads.instance) &&
			webdispatch.register(&w.dispatcher, web_instances_domain(&w.instances)) == .None
	}
	if runs := config.services.roots[.Runs]; ok && runs != "" {
		ok = web_sessions_init(&w.sessions, runs, reads.sessions) &&
			webdispatch.register(&w.dispatcher, web_sessions_domain(&w.sessions)) == .None
	}
	if ok { ok = web_public_owner_open(w, config, allocator) }
	// Either half of the pair enters registration, which refuses an unpaired one.
	if ok && (config.services.roots[.Catalog] != "" || config.catalog_config != "") {
		ok = web_history_register(&w.history, &w.dispatcher, config, allocator)
	}
	if ok && web_catalog_selected(config.grants.catalog) {
		ok = web_catalog_register(&w.catalog, &w.dispatcher, &w.history, config)
	}
	if ok && config.grants.console {
		ok = web_console_register(&w.console, &w.dispatcher, config, reads.instance)
	}
	if ok { ok = webdispatch.mount(&w.dispatcher) == .None }
	if !ok {
		web_public_close(w, allocator)
		return nil, false
	}
	return w, true
}

web_public_open :: proc(config: ^webhost.Graphql_Config, allocator: mem.Allocator) -> (rawptr, bool) {
	if !config.grants.public { return nil, true }
	reads := Web_Public_Reads{instance = instance_execute_native, sessions = web_session_reads_native()}
	w, ok := web_public_open_with(config, reads, allocator)
	return w, ok
}

web_public_close :: proc(ctx: rawptr, allocator: mem.Allocator) {
	w := cast(^Web_Public)ctx
	if w == nil { return }
	web_catalog_close(&w.catalog)
	web_history_close(&w.history)
	web_console_close(&w.console)
	mem.zero_explicit(w, size_of(Web_Public))
	free(w, allocator)
}

// One dispatched request on the mounted context. The resources of the request
// must still be the ones the context was built for.
web_public_answer :: proc(request: ^webhost.Graphql_Request, allocator: mem.Allocator) -> (body: []u8, ok: bool) {
	if request == nil || request.ctx == nil || request.attempt == nil || request.attempt.phase != .Dispatched ||
	   request.services == nil || request.live == nil {
		return nil, false
	}
	w := cast(^Web_Public)request.ctx
	if request.profile != w.profile || request.store.root != w.store.root || request.store.scope != w.store.scope ||
	   request.services.roots != w.services.roots || request.catalog_config != w.history.catalog_config {
		return nil, false
	}
	if web_catalog_selected(request.grants.catalog) != w.catalog.open { return nil, false }
	if request.grants.console != w.console.open || (w.console.open && !web_console_bound(&w.console, request.console)) {
		return nil, false
	}
	w.port = request.port
	admission := webdispatch.Admission {
		attempt     = request.attempt,
		scope       = request.grants.scope,
		write_grant = request.grants.write,
		live        = request.live,
		live_ctx    = request.live_ctx,
	}
	owned := w.configuration.count > 0 || w.providers.count > 0
	if owned && !web_owner_begin_request(&w.owner, request.port, allocator) { return nil, false }
	response, answered := webdispatch.execute(&w.dispatcher, admission, request.body, allocator)
	if owned {
		// Publish or discard the staged change before its samples are released.
		if !answered { response.outcome = .Failed }
		if !web_config_settle(&w.configuration, request, &response, allocator) { answered = false }
		w.providers.models = nil
		web_owner_end_request(&w.owner)
	}
	if !answered {
		gql.destroy_response(&response, allocator)
		return nil, false
	}
	return response.body, true
}
