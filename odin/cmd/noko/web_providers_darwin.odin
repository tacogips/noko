#+build darwin
package main

// The provider and model family of `noko serve --graphql-public`. Queries read
// one checked provider sample that configuration shares. A mutation runs the
// typed provider operation once, after its worst reply has been sized. See
// docs/migration/noko-public-configuration-and-models.md.

import "core:mem"
import vmem "core:mem/virtual"
import lc "../../localconfig"
import lw "../../localweb"
import pv "../../providers"
import rs "../../runtimesession"
import "../../webdispatch"
import "../../webhost"
import gql "../../../vendor/odin-graphql/graphql"

Web_Provider_Grant :: struct {
	op:       pv.Op,
	expected: u64,
}

Web_Providers :: struct {
	owner:       ^Web_Owner,
	schema:      Noko_Schema,
	grants:      [webhost.PROVIDER_GRANTS_MAX]Web_Provider_Grant,
	count:       int,
	actor:       string, // borrows argv
	queries:     [3]webdispatch.Root,
	mutations:   [1]webdispatch.Root,
	// The sample of another actor than the configuration one, per request.
	models:      ^Runtime_Models,
}

// Check the launch grants with the grammar of `provider serve`. Every grant
// names the same actor, one operation is granted once and at most one writes.
web_providers_grants :: proc(p: ^Web_Providers, grants: []webhost.Launch_Grant) -> bool {
	seen: pv.Grant
	writes := 0
	for &grant in grants {
		args: [8 + webhost.LAUNCH_OPERANDS_MAX]string
		head := [8]string{"serve", "--once", "--operation", grant.name, "--profile-dir", p.owner.root, "--profile", p.owner.profile}
		n := copy(args[:], head[:])
		n += copy(args[n:], grant.operands[:grant.count])
		a, ok := provider_parse(args[:n])
		if !ok || a.root != p.owner.root || a.name != p.owner.profile || a.operation in seen { return false }
		if _, reason := provider_resolve(a.root, a.name, a.actor); reason != .None { return false }
		if p.count > 0 && a.actor != p.actor { return false }
		entry := Web_Provider_Grant{op = a.operation}
		if .Expected in a.seen {
			entry.expected, ok = pv.parse_revision(a.expected)
			if !ok { return false }
		}
		if pv.is_write(a.operation) { writes += 1 }
		if writes > 1 || p.count == len(p.grants) { return false }
		seen += {a.operation}
		p.actor = a.actor
		p.grants[p.count] = entry
		p.count += 1
	}
	return true
}

// The granted operation behind one root. Add and update share one mutation.
@(private = "file")
web_providers_grant :: proc(p: ^Web_Providers, kind: gql.Op_Kind, field: string) -> (Web_Provider_Grant, bool) {
	for grant in p.grants[:p.count] {
		// modelCatalog is part of the list grant.
		if provider_root_allowed(grant.op, kind, field) { return grant, true }
	}
	return {}, false
}

@(private = "file")
web_providers_refuse :: proc(principal: rawptr) -> (gql.Value, gql.Resolver_Error) {
	return web_owner_refuse(principal, "provider operation failed", "PROVIDER_ERROR")
}

@(private = "file")
web_providers_sample :: proc(p: ^Web_Providers) -> (^Runtime_Models, bool) {
	o := p.owner
	sample, outcome := web_owner_sample(o)
	if outcome != .Admit { return nil, false }
	models := sample.models
	if p.actor != PROVIDER_DEFAULT_ACTOR {
		if p.models == nil {
			p.models, outcome = runtime_models_load(o.root, o.profile, o.generation, vmem.arena_allocator(&o.memory), p.actor)
			if outcome != .Admit { return nil, false }
		}
		models = p.models
	}
	// The owner lock was released for the load. The fence must still hold.
	server := web_owner_server(o, {field = .Read, allow = CONFIG_READ_FIELD})
	if server == nil { return nil, false }
	defer web_owner_release(o, server)
	if lc.owner_begin(o.root, &server.txn, o.allocator) != .Admit { return nil, false }
	if !web_owner_holds(o, server.txn.state) || !config_unified_sample_holds(server, sample) { return nil, false }
	return models, true
}

@(private = "file")
web_providers_read :: proc(p: ^Web_Providers, principal: rawptr, grant: Web_Provider_Grant, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	if !webdispatch.enter(principal) { return {}, .Failed }
	_, shown, decoded := provider_decode(grant.op, field, args)
	if !decoded { return web_providers_refuse(principal) }
	models, sampled := web_providers_sample(p)
	if !sampled { return web_providers_refuse(principal) }
	builder := Builder_Arena{arena = arena, ok = true, observed = p.owner.observed, historical_models = true}
	value, ok := gql_payload(&builder, &models.snapshot, shown, grant.op == .Show)
	if !ok { return web_providers_refuse(principal) }
	return value, .None
}

// The widest reply of one provider mutation. Nothing is read.
@(private = "file")
web_providers_sizing :: proc(one: bool, arena: mem.Allocator) -> (out: gql.Value, ok: bool) {
	texts := web_sizing_texts(1, pv.MAX_MODEL, arena) or_return
	long := texts.items[0]
	sources := web_sizing_texts(2, len("default"), arena) or_return
	origin := config_admin_object(arena,
		config_admin_field("remote", long),
		config_admin_field("serverId", long),
		config_admin_field("serverName", long),
		config_admin_field("verified", gql.v_bool(false)),
		config_admin_field("connection", long),
		config_admin_field("observedAt", long))
	model := config_admin_object(arena,
		config_admin_field("id", long),
		config_admin_field("label", long),
		config_admin_field("sources", sources),
		config_admin_field("reasoningEfforts", texts),
		config_admin_field("serviceTiers", gql.v_list(nil)),
		config_admin_field("modes", gql.v_list(nil)),
		config_admin_field("observedAt", long),
		config_admin_field("origin", origin))
	models, models_err := make([]gql.Value, pv.MAX_VIEW_MODELS, arena)
	if models_err != nil { return {}, false }
	for &item in models { item = model }
	instance := config_admin_object(arena,
		config_admin_field("instanceId", long),
		config_admin_field("driver", long),
		config_admin_field("builtIn", gql.v_bool(false)),
		config_admin_field("availability", long),
		config_admin_field("failures", texts),
		config_admin_field("probedAt", long),
		config_admin_field("label", long),
		config_admin_field("account", long),
		config_admin_field("authentication", long),
		config_admin_field("version", long),
		config_admin_field("models", gql.v_list(models)),
		config_admin_field("origin", origin))
	body: gql.Field_Value
	if one {
		body = config_admin_field("provider", instance)
	} else {
		instances, err := make([]gql.Value, pv.MAX_VIEW, arena)
		if err != nil { return {}, false }
		for &item in instances { item = instance }
		body = config_admin_field("providers", gql.v_list(instances))
	}
	return config_admin_object(arena, body,
		config_admin_field("revision", long),
		config_admin_field("origin", origin)), true
}

@(private = "file")
web_providers_write :: proc(p: ^Web_Providers, principal: rawptr, grant: Web_Provider_Grant, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	o := p.owner
	// An unsupported operand is refused before the write decision is spent.
	if _, _, decoded := provider_decode(grant.op, field, args); !decoded { return web_providers_refuse(principal) }
	if webdispatch.sizing(principal) {
		value, ok := web_providers_sizing(grant.op == .Add || grant.op == .Update, arena)
		return value, .None if ok else .Failed
	}
	if !webdispatch.enter(principal) { return {}, .Failed }
	{
		server := web_owner_server(o, {field = .Read, allow = CONFIG_READ_FIELD})
		if server == nil { return web_providers_refuse(principal) }
		defer web_owner_release(o, server)
		if lc.owner_begin(o.root, &server.txn, o.allocator) != .Admit || !web_owner_holds(o, server.txn.state) {
			return web_providers_refuse(principal)
		}
	}
	loc, reason := provider_resolve(o.root, o.profile, p.actor)
	if reason != .None { return web_providers_refuse(principal) }
	server, err := new(Provider_Server, o.allocator)
	if err != nil { return web_providers_refuse(principal) }
	defer free(server, o.allocator)
	server.scope = Provider_Scope{loc = loc, actor = p.actor, grant = {grant.op}, expected = grant.expected}
	server.operation = grant.op
	server.historical_models = true
	rs.rs_init(&server.session)
	value, ok := provider_answer(server, field, args, arena)
	if !ok {
		// Without a store reason the change may already be committed. A bare
		// failure lets the dispatcher report the spent write as indeterminate.
		if server.reason == .None { return {}, .Failed }
		return web_providers_refuse(principal)
	}
	return value, .None
}

@(private = "file")
web_providers_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	p := cast(^Web_Providers)host
	grant, found := web_providers_grant(p, kind, field)
	if !found { return {}, .Failed }
	if kind == .Query { return web_providers_read(p, principal, grant, field, args, arena) }
	return web_providers_write(p, principal, grant, field, args, arena)
}

@(private = "file")
web_providers_granted :: proc(ctx: rawptr) -> bool {
	return (cast(^Web_Providers)ctx).count > 0
}

// Refreshing needs Operate. Changing registrations needs Admin.
@(private = "file")
web_providers_scope :: proc(op: pv.Op) -> lw.Graphql_Scope {
	#partial switch op {
	case .List, .Show: return .Read
	case .Refresh: return .Operate
	}
	return .Admin
}

// Build the roots of exactly the granted operations.
web_providers_domain :: proc(p: ^Web_Providers) -> (domain: webdispatch.Domain, ok: bool) {
	roots: Noko_Roots
	for grant in p.grants[:p.count] {
		switch grant.op {
		case .List: roots += {.Providers, .Model_Catalog}
		case .Show: roots += {.Provider}
		case .Refresh: roots += {.Refresh_Providers}
		case .Add, .Update: roots += {.Save_Provider}
		case .Remove: roots += {.Remove_Provider}
		}
	}
	noko_register(&p.schema, roots, web_providers_resolve)
	queries, mutations := 0, 0
	lists := [gql.Op_Kind][]gql.Root{.Query = p.schema.schema.queries, .Mutation = p.schema.schema.mutations}
	for list, kind in lists {
		write := kind == .Mutation
		for root in list {
			grant, found := web_providers_grant(p, kind, root.name)
			if !found { return {}, false }
			need := web_providers_scope(grant.op)
			entry := webdispatch.Root{
				root      = root,
				scope     = need,
				granted   = web_providers_granted,
				authority = lw.Graphql_Authority{field = root.name, scope = need, write = write},
			}
			if write {
				p.mutations[mutations] = entry
				mutations += 1
			} else {
				p.queries[queries] = entry
				queries += 1
			}
		}
	}
	return {
		key = "providers", ctx = p, limits = web_owner_limits(), types = p.schema.schema.types,
		queries = p.queries[:queries], mutations = p.mutations[:mutations],
	}, true
}
