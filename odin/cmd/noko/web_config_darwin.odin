#+build darwin
package main

// The configuration family of `noko serve --graphql-public` and the owner state
// it shares with the provider family. Both act on one pinned configuration root
// and profile. Each included field spends its own dispatcher decision before it
// reads the owner. A mutation stages one candidate under the owner lock and
// publishes it only after the whole reply has been encoded. See
// docs/migration/noko-public-configuration-and-models.md.

import "core:mem"
import vmem "core:mem/virtual"
import "core:strings"
import "core:sys/posix"
import "core:time"
import ca "../../configadmin"
import lc "../../localconfig"
import lw "../../localweb"
import pv "../../providers"
import "../../webdispatch"
import "../../webhost"
import gql "../../../vendor/odin-graphql/graphql"

#assert(ca.MAX_CHOICE_MODEL == pv.MAX_MODEL)

// Filesystem identity of one directory.
Web_Identity :: struct {
	device, inode: u64,
}

// The owner lock and the request clock, replaced by failure tests.
Web_Owner_Begin :: #type proc(root: string, txn: ^lc.Owner_Txn, allocator: mem.Allocator) -> lc.Owner_Outcome
Web_Owner_Stamp :: #type proc(at: time.Time, arena: mem.Allocator) -> (string, bool)

// The pinned owner of both families. Keep at a stable address while mounted.
Web_Owner :: struct {
	root, profile: string, // borrow argv
	pinned:        Web_Identity,
	generation:    u64,
	begin:         Web_Owner_Begin, // locks the owner before a field acts on it
	// Facts of the request being answered.
	port:          u16,
	allocator:     mem.Allocator,
	memory:        vmem.Arena, // samples, released after the reply is encoded
	sampled:       bool,
	sample:        Config_Unified_Sample,
	observed:      string, // one observation time for the request
}

// One staged mutation, holding the owner lock until it is settled.
Web_Config_Pending :: struct {
	server: ^Config_Unified_Server,
	staged: bool,
}

Web_Config :: struct {
	owner:     ^Web_Owner,
	schema:    Noko_Schema,
	grants:    [webhost.CONFIG_GRANTS_MAX]Config_Unified_Options,
	count:     int,
	queries:   [1]webdispatch.Root,
	mutations: [1]webdispatch.Root,
	pending:   Web_Config_Pending,
}

web_identity :: proc(path: string) -> (Web_Identity, bool) {
	buffer: [lc.MAX_PATH_BYTES + 1]u8
	if len(path) == 0 || len(path) > lc.MAX_PATH_BYTES { return {}, false }
	copy(buffer[:], path)
	info: posix.stat_t
	if posix.stat(cstring(&buffer[0]), &info) != .OK { return {}, false }
	return {u64(u32(info.st_dev)), u64(info.st_ino)}, true
}

// Whether inner is outer or lies below it, by identity so that aliases count.
web_within :: proc(outer, inner: string) -> bool {
	want, found := web_identity(outer)
	if !found { return false }
	path := inner
	for {
		if have, ok := web_identity(path); ok && have == want { return true }
		slash := strings.last_index_byte(path, '/')
		if slash <= 0 { return false }
		path = path[:slash]
	}
}

// Whether the open transaction is still the pinned active member.
web_owner_holds :: proc(o: ^Web_Owner, state: ^lc.Shared) -> bool {
	current, found := web_identity(o.root)
	if !found || current != o.pinned || lc.name_string(&state.active) != o.profile { return false }
	index, member := lc.shared_find(state, o.profile)
	return member && state.members[index].generation == o.generation
}

// Pin the adopted root and its active profile at launch.
web_owner_open :: proc(o: ^Web_Owner, root, profile: string, allocator: mem.Allocator) -> bool {
	o^ = {root = root, profile = profile, begin = lc.owner_begin}
	pinned, found := web_identity(root)
	if !found { return false }
	txn: lc.Owner_Txn
	if lc.owner_begin(root, &txn, allocator) != .Admit { return false }
	defer lc.owner_end(&txn)
	index, member := lc.shared_find(txn.state, profile)
	if !txn.adopted || !member || lc.name_string(&txn.state.active) != profile { return false }
	o.pinned, o.generation = pinned, txn.state.members[index].generation
	return true
}

web_owner_begin_request :: proc(o: ^Web_Owner, port: u16, allocator: mem.Allocator, clock: Web_Owner_Stamp = rfc3339_utc) -> bool {
	o.port, o.allocator, o.sampled, o.sample, o.observed = port, allocator, false, {}, ""
	if vmem.arena_init_growing(&o.memory) != .None { return false }
	stamp, ok := clock(time.now(), vmem.arena_allocator(&o.memory))
	if !ok {
		// The caller returns early and never ends this request.
		web_owner_end_request(o)
		return false
	}
	o.observed = stamp
	return true
}

web_owner_end_request :: proc(o: ^Web_Owner) {
	vmem.arena_destroy(&o.memory)
	o.sampled, o.sample, o.observed, o.allocator = false, {}, "", {}
}

// Replace the whole reply with one typed refusal. Texts are fixed.
web_owner_refuse :: proc(principal: rawptr, message, code: string) -> (gql.Value, gql.Resolver_Error) {
	allocator := webdispatch.failure_allocator(principal)
	body, err := strings.concatenate({`{"data":null,"errors":[{"message":"`, message, `","extensions":{"code":"`, code, `"}}]}`}, allocator)
	if err == nil {
		webdispatch.fail(principal, {body = transmute([]u8)body, outcome = .Failed, code = .Resolver})
	}
	return {}, .Failed
}

web_config_refuse :: proc(principal: rawptr, outcome: ca.Outcome) -> (gql.Value, gql.Resolver_Error) {
	message, code := config_unified_error(outcome)
	return web_owner_refuse(principal, message, code)
}

// A temporary view of the configuration owner for the shared typed calls.
web_owner_server :: proc(o: ^Web_Owner, opts: Config_Unified_Options) -> ^Config_Unified_Server {
	server, err := new(Config_Unified_Server, o.allocator)
	if err != nil { return nil }
	server.field, server.name, server.root = opts.field, opts.allow, o.root
	server.admin.grant, server.admin.field = opts.grant, opts.allow
	server.admin.listener = o.port
	server.allocator = o.allocator
	server.txn.fd = -1 // a release before owner_begin closes nothing
	return server
}

web_owner_release :: proc(o: ^Web_Owner, server: ^Config_Unified_Server) {
	if server == nil { return }
	lc.owner_end(&server.txn)
	free(server, o.allocator)
}

// The one provider sample of the pinned member, taken once per request.
web_owner_sample :: proc(o: ^Web_Owner) -> (^Config_Unified_Sample, ca.Outcome) {
	if o.sampled { return &o.sample, .Admit }
	server := web_owner_server(o, {field = .Read, allow = CONFIG_READ_FIELD})
	if server == nil { return nil, .Io }
	defer free(server, o.allocator)
	sample, outcome := config_unified_sample(server, {}, vmem.arena_allocator(&o.memory))
	if outcome != .Admit { return nil, outcome }
	if lc.name_string(&sample.member) != o.profile || sample.generation != o.generation { return nil, .Conflict }
	o.sample, o.sampled = sample, true
	return &o.sample, .Admit
}

// Copy a result so that it no longer borrows owner storage.
web_value_clone :: proc(v: gql.Value, arena: mem.Allocator) -> (out: gql.Value, ok: bool) {
	out = v
	if v.s != "" {
		text, err := strings.clone(v.s, arena)
		if err != nil { return {}, false }
		out.s = text
	}
	if len(v.items) > 0 {
		items, err := make([]gql.Value, len(v.items), arena)
		if err != nil { return {}, false }
		for item, i in v.items { items[i] = web_value_clone(item, arena) or_return }
		out.items = items
	}
	if len(v.fields) > 0 {
		fields, err := make([]gql.Field_Value, len(v.fields), arena)
		if err != nil { return {}, false }
		for field, i in v.fields {
			name, name_err := strings.clone(field.name, arena)
			if name_err != nil { return {}, false }
			fields[i] = {name, web_value_clone(field.value, arena) or_return}
		}
		out.fields = fields
	}
	return out, true
}

// A list of count copies of one text of length bytes, for sizing only.
web_sizing_texts :: proc(count, length: int, arena: mem.Allocator) -> (gql.Value, bool) {
	text, text_err := make([]u8, length, arena)
	items, err := make([]gql.Value, count, arena)
	if text_err != nil || err != nil { return {}, false }
	for &b in text { b = 'x' }
	for &item in items { item = gql.v_str(string(text)) }
	return gql.v_list(items), true
}

@(private = "file")
SIZING_DIRECTORY_BYTES :: ca.MAX_RECORD_BYTES / ca.MAX_DIRECTORIES

// The widest result of one configuration mutation. Nothing is read.
@(private = "file")
web_config_sizing :: proc(revision_result: bool, arena: mem.Allocator) -> (out: gql.Value, ok: bool) {
	name := strings.repeat("x", lc.MAX_NAME, arena) or_else ""
	path := strings.repeat("x", lc.MAX_PATH_BYTES, arena) or_else ""
	text := strings.repeat("x", ca.MAX_RECORD_BYTES, arena) or_else ""
	if name == "" || path == "" || text == "" { return {}, false }
	number := gql.v_int(i64(max(i32)))
	if revision_result {
		return config_admin_object(arena,
			config_admin_field("profile", gql.v_str(name)),
			config_admin_field("revision", number)), true
	}
	models := web_sizing_texts(pv.MAX_VIEW_MODELS, pv.MAX_MODEL, arena) or_return
	options := web_sizing_texts(len(ca.COLOR_OPTIONS), lc.MAX_NAME, arena) or_return
	profiles := web_sizing_texts(lc.CATALOG_MAX_PROFILES, lc.MAX_NAME, arena) or_return
	directories := web_sizing_texts(ca.MAX_DIRECTORIES, SIZING_DIRECTORY_BYTES, arena) or_return
	catalogs, err := make([]gql.Value, pv.MAX_VIEW, arena)
	if err != nil { return {}, false }
	for &catalog in catalogs {
		catalog = config_admin_object(arena,
			config_admin_field("vendor", gql.v_str(path[:pv.MAX_MODEL])),
			config_admin_field("models", models))
	}
	return config_admin_object(arena,
		config_admin_field("profile", gql.v_str(name)),
		config_admin_field("revision", number),
		config_admin_field("assistant", config_admin_object(arena,
			config_admin_field("assistance", gql.v_str(text)),
			config_admin_field("vendor", gql.v_str(path[:pv.MAX_MODEL])),
			config_admin_field("model", gql.v_str(path[:pv.MAX_MODEL])),
			config_admin_field("modelCatalogs", gql.v_list(catalogs)))),
		config_admin_field("appearance", config_admin_object(arena,
			config_admin_field("colorScheme", gql.v_str(name)),
			config_admin_field("options", options))),
		config_admin_field("server", config_admin_object(arena,
			config_admin_field("isEnabled", gql.v_bool(false)),
			config_admin_field("configuredPort", number),
			config_admin_field("boundPort", number),
			config_admin_field("restartRequired", gql.v_bool(false)),
			config_admin_field("state", gql.v_str(name)))),
		config_admin_field("profiles", profiles),
		config_admin_field("workflowDirectories", directories),
		config_admin_field("workflowStorage", config_admin_object(arena,
			config_admin_field("directory", gql.v_str(path)),
			config_admin_field("defaultDirectory", gql.v_str(path)),
			config_admin_field("isDefault", gql.v_bool(false)),
			config_admin_field("cliWorkflowHome", gql.v_str(path))))), true
}

@(private = "file")
web_config_read :: proc(c: ^Web_Config, principal: rawptr, opts: Config_Unified_Options, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	o := c.owner
	if !webdispatch.enter(principal) { return {}, .Failed }
	sample, sampled := web_owner_sample(o)
	if sampled != .Admit { return web_config_refuse(principal, sampled) }
	server := web_owner_server(o, opts)
	if server == nil { return web_config_refuse(principal, .Io) }
	defer web_owner_release(o, server)
	if held := o.begin(o.root, &server.txn, o.allocator); held != .Admit {
		return web_config_refuse(principal, config_unified_outcome(held))
	}
	if !web_owner_holds(o, server.txn.state) || !config_unified_sample_holds(server, sample) {
		return web_config_refuse(principal, .Conflict)
	}
	view, projected := config_unified_project(server, sample.models, arena)
	if projected != .Admit { return web_config_refuse(principal, projected) }
	value, copied := web_value_clone(view, arena)
	if !copied { return web_config_refuse(principal, .Io) }
	return value, .None
}

// Stage one candidate. The owner stays locked until web_config_settle.
@(private = "file")
web_config_write :: proc(c: ^Web_Config, principal: rawptr, opts: Config_Unified_Options, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	o := c.owner
	admin := opts.field == .Admin
	revision_result := admin && revision_only(opts.grant.kind)
	// An operand outside the launch grant is refused before anything is read
	// and before the write decision is spent.
	if admin {
		grant := opts.grant
		storage: [lc.MAX_PATH_BYTES + 1]u8
		default_storage, fits := lc.join_path(storage[:], o.root, o.profile, CONFIG_ADMIN_STORAGE_LEAF)
		context.allocator = arena
		req := config_admin_request(grant.kind, args)
		if !fits || !ca.grant_covers(&grant, &req, default_storage) { return web_config_refuse(principal, .Denied) }
	}
	if webdispatch.sizing(principal) {
		value, ok := web_config_sizing(revision_result, arena)
		return value, .None if ok else .Failed
	}
	if c.pending.server != nil || !webdispatch.enter(principal) { return {}, .Failed }
	server := web_owner_server(o, opts)
	if server == nil { return web_config_refuse(principal, .Io) }
	c.pending = {server = server}
	sample, sampled := config_unified_sample(server, args, vmem.arena_allocator(&o.memory))
	if sampled != .Admit { return web_config_refuse(principal, sampled) }
	if held := o.begin(o.root, &server.txn, o.allocator); held != .Admit {
		return web_config_refuse(principal, config_unified_outcome(held))
	}
	if !web_owner_holds(o, server.txn.state) || (sample.taken && !config_unified_sample_holds(server, &sample)) {
		return web_config_refuse(principal, .Conflict)
	}
	if outcome := config_unified_change(server, args, sample.models, arena); outcome != .Admit {
		return web_config_refuse(principal, outcome)
	}
	view, projected := config_unified_project(server, sample.models, arena)
	if projected != .Admit { return web_config_refuse(principal, projected) }
	value, copied := web_value_clone(view, arena)
	if !copied { return web_config_refuse(principal, .Io) }
	c.pending.staged = true
	return value, .None
}

@(private = "file")
web_config_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	c := cast(^Web_Config)host
	for opts in c.grants[:c.count] {
		if opts.allow != field || (opts.field == .Read) != (kind == .Query) { continue }
		if kind == .Query { return web_config_read(c, principal, opts, arena) }
		return web_config_write(c, principal, opts, args, arena)
	}
	return {}, .Failed
}

@(private = "file")
web_config_granted :: proc(ctx: rawptr) -> bool {
	return (cast(^Web_Config)ctx).count > 0
}

// Publish a staged change after its reply was encoded, or discard it. The reply
// is replaced when publication does not succeed. False means the replacement
// could not be built, so no reply is left to send.
web_config_settle :: proc(c: ^Web_Config, request: ^webhost.Graphql_Request, response: ^gql.Response, allocator: mem.Allocator) -> bool {
	server := c.pending.server
	if server == nil { return true }
	staged := c.pending.staged
	c.pending = {}
	defer web_owner_release(c.owner, server)
	if !staged || response.outcome != .Data { return true }
	outcome: lc.Owner_Outcome = .Unavailable
	current, found := web_identity(c.owner.root)
	if request.live(request.live_ctx) && found && current == c.owner.pinned &&
	   lc.pins_unchanged(server.admin.pins[:server.admin.pin_count]) {
		outcome = lc.owner_commit(&server.txn)
	}
	if outcome == .Admit { return true }
	gql.destroy_response(response, allocator)
	body := webdispatch.INDETERMINATE_REPLY
	text: string
	err: mem.Allocator_Error
	if outcome == .Uncertain {
		text, err = strings.clone(body, allocator)
	} else {
		message, code := config_unified_error(config_unified_outcome(outcome))
		text, err = strings.concatenate({`{"data":null,"errors":[{"message":"`, message, `","extensions":{"code":"`, code, `"}}]}`}, allocator)
	}
	if err != nil { return false }
	response^ = {body = transmute([]u8)text, outcome = .Failed, code = .Resolver}
	return true
}

// The shared limits of both families, wide enough for one full view.
web_owner_limits :: proc() -> gql.Limits {
	limits := provider_limits()
	limits.root_fields = lw.GRAPHQL_READ_SLOTS
	limits.container_entries = max(limits.container_entries, gql.default_limits().container_entries)
	return limits
}

// Check the launch grants with the grammar of the one-shot mount. At most one
// read and one mutation, never twice the same field.
web_config_grants :: proc(c: ^Web_Config, grants: []webhost.Launch_Grant) -> bool {
	writes, reads := 0, 0
	for &grant in grants {
		tail: [7 + webhost.LAUNCH_OPERANDS_MAX]string
		head := [7]string{"--configuration", "--profiles", "--profile-dir", c.owner.root, "--allow", grant.name, "--once"}
		n := copy(tail[:], head[:])
		n += copy(tail[n:], grant.operands[:grant.count])
		opts, help, ok := config_unified_parse(tail[:n])
		if !ok || help { return false }
		if opts.field == .Read { reads += 1 } else { writes += 1 }
		if reads > 1 || writes > 1 || c.count == len(c.grants) { return false }
		// The parsed names borrow argv, the temporary tail does not escape.
		opts.root, opts.allow = c.owner.root, grant.name
		opts.grant.name = c.owner.profile
		c.grants[c.count] = opts
		c.count += 1
	}
	return true
}

// Build the roots of exactly the granted fields.
web_config_domain :: proc(c: ^Web_Config) -> (domain: webdispatch.Domain, ok: bool) {
	roots: Noko_Roots
	for opts in c.grants[:c.count] {
		found := false
		for root in Noko_Root {
			if noko_root_name(root) == opts.allow { roots += {root}; found = true }
		}
		if !found { return {}, false }
	}
	noko_register(&c.schema, roots, web_config_resolve)
	queries, mutations := 0, 0
	for opts in c.grants[:c.count] {
		write := opts.field != .Read
		list := c.schema.schema.mutations if write else c.schema.schema.queries
		need: lw.Graphql_Scope = .Admin if write else .Read
		for root in list {
			if root.name != opts.allow { continue }
			entry := webdispatch.Root{
				root      = root,
				scope     = need,
				granted   = web_config_granted,
				authority = lw.Graphql_Authority{field = root.name, scope = need, write = write},
			}
			if write {
				c.mutations[mutations] = entry
				mutations += 1
			} else {
				c.queries[queries] = entry
				queries += 1
			}
		}
	}
	if queries + mutations != c.count { return {}, false }
	return {
		key = "configuration", ctx = c, limits = web_owner_limits(), types = c.schema.schema.types,
		queries = c.queries[:queries], mutations = c.mutations[:mutations],
	}, true
}
