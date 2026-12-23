#+build darwin
package main

// The public workflow registry of `noko serve --graphql-public`. It reuses the
// catalog pinned for definition history, mounts only the granted roots and
// calls odin/publiccatalog/store for every read and write.
// See docs/migration/noko-legacy-graphql-public-catalog.md.

import "core:crypto"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import catalog "../../catalog"
import cg "../../cataloggraphql"
import lw "../../localweb"
import pc "../../publiccatalog"
import store "../../publiccatalog/store"
import "../../webdispatch"
import "../../webhost"
import gql "../../../vendor/odin-graphql/graphql"

WEB_CATALOG_DOMAIN :: "publicWorkflowCatalog"
@(private = "file")
WEB_CATALOG_PRINCIPAL :: "local"
@(private = "file")
WEB_CATALOG_SECRET_BYTES :: 32
@(private = "file")
WEB_CATALOG_RESPONSE_BYTES :: 8 * 1024 * 1024

// Keep at a stable address while mounted.
Web_Catalog :: struct {
	open, has_project, uncertain: bool,
	root:             ^catalog.Verified_Root, // owned by Web_History
	project:          catalog.Verified_Root,
	filesystem, local: i32, // "/" for managed files and the local bundle root
	local_root:       string,
	caller:           catalog.Caller,
	limits:           pc.Source_Limits,
	bundles:          [webhost.CATALOG_BUNDLES_MAX]pc.Managed_Bundle,
	bundle_count:     int,
	secret:           [WEB_CATALOG_SECRET_BYTES]u8,
	schema:           cg.Public_Storage,
	queries:          [2]webdispatch.Root,
	mutations:        [6]webdispatch.Root,
}

// An absolute private directory opened one component at a time without
// following links.
@(private = "file")
web_catalog_dir :: proc(path: string) -> (fd: i32, device, inode: u64, ok: bool) {
	if len(path) < 2 || path[0] != '/' { return -1, 0, 0, false }
	fd = i32(posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	rest := path[1:]
	for fd >= 0 && len(rest) > 0 {
		end := strings.index_byte(rest, '/')
		part := rest if end < 0 else rest[:end]
		rest = "" if end < 0 else rest[end + 1:]
		name, err := strings.clone_to_cstring(part, context.temp_allocator)
		next := i32(-1)
		if err == nil && part != "" && part != "." && part != ".." {
			next = i32(posix.openat(posix.FD(fd), name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))
		}
		_ = posix.close(posix.FD(fd))
		fd = next
	}
	if fd < 0 { return -1, 0, 0, false }
	info: posix.stat_t
	if posix.fstat(posix.FD(fd), &info) != .OK || info.st_uid != posix.geteuid() || transmute(u16)info.st_mode & 0o7777 != 0o700 {
		_ = posix.close(posix.FD(fd))
		return -1, 0, 0, false
	}
	return fd, u64(info.st_dev), u64(info.st_ino), true
}

// No added root may contain, or lie inside, any other granted root.
@(private = "file")
web_catalog_disjoint :: proc(config: ^webhost.Graphql_Config) -> bool {
	launch := &config.grants.catalog
	added := [3]string{launch.project, launch.project_config, launch.local_root}
	for path, i in added {
		if path == "" { continue }
		for other in config.services.roots {
			if other != "" && (web_within(path, other) || web_within(other, path)) { return false }
		}
		for other in ([2]string{config.catalog_config, config.store.root}) {
			if other != "" && (web_within(path, other) || web_within(other, path)) { return false }
		}
		for j in 0 ..< i {
			other := added[j]
			if other != "" && (web_within(path, other) || web_within(other, path)) { return false }
		}
	}
	return true
}

web_catalog_close :: proc(w: ^Web_Catalog) {
	if !w.open { return }
	if w.has_project {
		_ = posix.close(posix.FD(w.project.store_fd))
		_ = posix.close(posix.FD(w.project.config_fd))
	}
	if w.filesystem >= 0 { _ = posix.close(posix.FD(w.filesystem)) }
	if w.local >= 0 { _ = posix.close(posix.FD(w.local)) }
	mem.zero_explicit(&w.secret, size_of(w.secret))
	w.open = false
}

@(private = "file")
web_catalog_pin :: proc(w: ^Web_Catalog, config: ^webhost.Graphql_Config) -> bool {
	launch := &config.grants.catalog
	for i in 0 ..< launch.bundle_count {
		text := launch.bundles[i]
		at := strings.index_byte(text, '=')
		if at <= 0 || at + 1 >= len(text) || text[at + 1] != '/' { return false }
		handle := text[:at]
		if _, code := pc.managed_bundle(w.bundles[:w.bundle_count], handle); code == .None { return false }
		w.bundles[w.bundle_count] = {handle, text[at + 1:]}
		w.bundle_count += 1
	}
	w.filesystem = i32(posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if w.filesystem < 0 { return false }
	if launch.local_root != "" {
		fd, _, _, ok := web_catalog_dir(launch.local_root)
		if !ok { return false }
		w.local, w.local_root = fd, launch.local_root
	}
	if launch.project != "" {
		store_fd, device, inode, ok := web_catalog_dir(launch.project)
		if !ok { return false }
		config_fd, config_device, config_inode, directory := web_catalog_dir(launch.project_config)
		if !directory {
			_ = posix.close(posix.FD(store_fd))
			return false
		}
		w.project = {store_fd = store_fd, config_fd = config_fd, device = device, inode = inode, config_device = config_device, config_inode = config_inode}
		w.has_project = true
	}
	return true
}

@(private = "file")
web_catalog_granted :: proc(ctx: rawptr) -> bool {
	return (cast(^Web_Catalog)ctx).open
}

@(private = "file")
web_catalog_read :: proc(w: ^Web_Catalog, request: ^cg.Public_Request, arena: mem.Allocator) -> (bytes: []u8, code: pc.Code) {
	fd := w.filesystem
	path := ""
	switch request.bundle_kind {
	case .Managed_Reference:
		file, refused := pc.managed_bundle(w.bundles[:w.bundle_count], request.bundle_value)
		if refused != .None { return nil, refused }
		path = file[1:]
	case .Local_Path:
		relative, refused := pc.local_bundle_path(w.local_root, request.bundle_value, w.local >= 0)
		if refused != .None { return nil, refused }
		fd, path = w.local, relative
	}
	read, err := catalog.read_input_file(fd, path, nil, arena)
	if err != .None { return nil, .Unsupported_Bundle_Reference }
	if len(read) > cg.DEFINITION_MAX_BYTES { return nil, .Invalid_Workflow }
	return read, .None
}

@(private = "file")
web_catalog_document_id :: proc(value: gql.Value) -> (string, pc.Code) {
	id, found := gql.value_get(value, cg.ID_MEMBER)
	if !found || id.kind != .String { return "", .Invalid_Workflow }
	return id.s, .None
}

// The bytes to publish and the ID they declare. current is the live workflow a
// submission may borrow retained text from.
@(private = "file")
web_catalog_source :: proc(w: ^Web_Catalog, request: ^cg.Public_Request, current: store.Entry, arena: mem.Allocator) -> (bytes: []u8, id: string, code: pc.Code) {
	if request.has_bundle {
		bytes, code = web_catalog_read(w, request, arena)
		if code != .None { return nil, "", code }
		value, ok := cg.decode_definition(bytes, arena)
		if !ok { return nil, "", .Invalid_Workflow }
		id, code = web_catalog_document_id(value)
		return
	}
	stored := gql.v_null()
	if current.definition != nil {
		value, ok := cg.decode_definition(current.definition, arena)
		if !ok { return nil, "", .Registry_Io_Failure }
		stored = value
	}
	ctx := pc.Retain_Context{secret = w.secret[:], principal = w.caller.principal, origin_id = current.facts.origin_id}
	expanded, refused := cg.expand_definition(request.definition, stored, ctx, "", arena)
	if refused != .None { return nil, "", refused }
	encoded, ok := cg.encode_definition(expanded, arena)
	if !ok { return nil, "", .Invalid_Workflow }
	id, code = web_catalog_document_id(expanded)
	return encoded, id, code
}

@(private = "file")
web_catalog_projection :: proc(w: ^Web_Catalog, entry: store.Entry, arena: mem.Allocator) -> (cg.Public_Entry, bool) {
	out := cg.Public_Entry{facts = entry.facts, revision = entry.revision}
	if entry.definition != nil && w.caller.source {
		ctx := pc.Retain_Context{secret = w.secret[:], principal = w.caller.principal, origin_id = entry.facts.origin_id}
		value, ok := cg.protect_definition(entry.definition, ctx, arena)
		if !ok { return {}, false }
		out.definition, out.has_definition = value, true
	}
	return out, true
}

@(private = "file")
web_catalog_target :: proc(t: cg.Public_Target) -> store.Target {
	return {workflow_id = t.workflow_id, origin_id = t.origin_id, scope = t.scope, has_origin = t.has_origin}
}

// One admitted operation over owners opened for this call only.
@(private = "file")
web_catalog_apply :: proc(w: ^Web_Catalog, c: ^store.Catalog, request: ^cg.Public_Request, arena: mem.Allocator) -> (result: cg.Public_Result) {
	entry: store.Entry
	target := web_catalog_target(request.target)
	expected := store.Expectation{revision = request.revision, has_revision = request.has_revision}
	switch request.root {
	case .Workflows:
		entries, code := store.list(c, request.filter, arena)
		if code != .None { return {code = code} }
		out, err := make([]cg.Public_Entry, len(entries), arena)
		if err != nil { return {code = .Registry_Io_Failure} }
		for item, i in entries { out[i] = {facts = item.facts} }
		return {entries = out}
	case .Workflow:
		entry, result.code = store.detail(c, target, w.caller.source, arena)
	case .Register:
		current: store.Entry
		if request.has_definition && w.caller.source {
			if declared, code := web_catalog_document_id(request.definition); code == .None {
				found, missing := store.detail(c, {workflow_id = declared, scope = .User}, true, arena)
				if missing == .None { current = found }
			}
		}
		bytes, id, code := web_catalog_source(w, request, current, arena)
		if code != .None { return {code = code} }
		entry, result.overwritten, result.code = store.register(c, id, bytes, request.active, request.has_active, request.overwrite, arena)
	case .Update:
		current, found := store.detail(c, target, w.caller.source, arena)
		if found != .None { return {code = found} }
		bytes, id, code := web_catalog_source(w, request, current, arena)
		if code != .None { return {code = code} }
		if id != target.workflow_id { return {code = .Invalid_Workflow} }
		// An omitted expectation still binds to the head the text came from.
		if !expected.has_revision { expected = {revision = current.revision, has_revision = true} }
		entry, result.code = store.update(c, target, expected, bytes, arena)
	case .Delete:
		return {code = store.remove(c, target, expected, arena)}
	case .Activate, .Deactivate:
		entry, result.code = store.set_active(c, target, expected, request.root == .Activate, request.expected_active, request.has_expected_active, arena)
		if result.code == .None && w.caller.source {
			// A committed change stays accepted if the source cannot be read back.
			found, code := store.detail(c, {workflow_id = target.workflow_id, scope = .User}, true, arena)
			if code == .None { entry.definition = found.definition }
		}
	case .Consolidate:
		bytes, id, code := web_catalog_source(w, request, {}, arena)
		if code != .None { return {code = code} }
		targets, err := make([]store.Target, len(request.sources), arena)
		if err != nil { return {code = .Registry_Io_Failure} }
		for source, i in request.sources { targets[i] = web_catalog_target(source) }
		replacement, retired, refused := store.consolidate(c, w.limits, request.mode, targets, id, bytes, request.activate, arena)
		if refused != .None { return {code = refused} }
		out, oe := make([]cg.Public_Entry, len(retired), arena)
		if oe != nil { return {code = .Uncertain} }
		for item, i in retired { out[i] = {facts = item.facts} }
		entry, result.entries = replacement, out
	}
	if result.code != .None { return {code = result.code} }
	projected, ok := web_catalog_projection(w, entry, arena)
	// A failed projection after a write is never a domain refusal.
	if !ok { return {code = .Registry_Io_Failure if request.root == .Workflow else .Uncertain} }
	result.entry, result.has_entry = projected, true
	return
}

@(private = "file")
web_catalog_perform :: proc(w: ^Web_Catalog, request: ^cg.Public_Request, arena: mem.Allocator) -> cg.Public_Result {
	if w.uncertain && !cg.public_is_query(request.root) { return {code = .Workflow_Registry_Unavailable} }
	user, err := catalog.open(w.root^, .Existing, context.allocator)
	if err != .None { return {code = .Workflow_Registry_Unavailable if err == .Busy else .Registry_Io_Failure} }
	defer _ = catalog.close(&user)
	c := store.Catalog{user = &user, caller = w.caller}
	project: catalog.Owner
	if w.has_project {
		opened: catalog.Error
		project, opened = catalog.open(w.project, .Existing, context.allocator)
		if opened != .None { return {code = .Workflow_Registry_Unavailable if opened == .Busy else .Registry_Io_Failure} }
		c.project = &project
	}
	result := web_catalog_apply(w, &c, request, arena)
	if c.project != nil { _ = catalog.close(&project) }
	return result
}

@(private = "file")
web_catalog_resolve :: proc(ctx, principal: rawptr, _: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	w := cast(^Web_Catalog)ctx
	root, found := cg.public_root(field)
	if !found { return {}, .Failed }
	if webdispatch.sizing(principal) {
		value, ok := cg.public_probe(root, args, w.caller.source, arena)
		return value, .None if ok else .Failed
	}
	request, code := cg.public_decode(root, args, arena)
	result := cg.Public_Result{code = code}
	if code == .None {
		if !webdispatch.enter(principal) { return {}, .Failed }
		result = web_catalog_perform(w, &request, arena)
	}
	if result.code == .Uncertain {
		w.uncertain = true
		return {}, .Failed
	}
	value, ok := cg.public_payload(root, result, arena)
	return value, .None if ok else .Failed
}

// Whether the launch named any registry flag.
web_catalog_selected :: proc(launch: webhost.Catalog_Launch) -> bool {
	return launch != webhost.Catalog_Launch{}
}

// Register the granted roots over the catalog history already pinned.
web_catalog_register :: proc(w: ^Web_Catalog, dispatcher: ^webdispatch.Dispatcher, history: ^Web_History, config: ^webhost.Graphql_Config) -> bool {
	launch := &config.grants.catalog
	if !history.open || !web_catalog_disjoint(config) { return false }
	w.open, w.root, w.filesystem, w.local = true, &history.root, -1, -1
	w.limits = pc.DEFAULT_SOURCE_LIMITS
	if launch.consolidate_min != 0 { w.limits.min = launch.consolidate_min }
	if launch.consolidate_max != 0 { w.limits.max = launch.consolidate_max }
	if !pc.source_limits_valid(w.limits) || !web_catalog_pin(w, config) { return false }
	w.caller = {
		principal = WEB_CATALOG_PRINCIPAL, read = true, source = launch.source, author = launch.author,
		delete = launch.delete, activate = launch.activate, deactivate = launch.deactivate, consolidate = launch.consolidate,
	}
	crypto.rand_bytes(w.secret[:])
	cg.public_schema_init(&w.schema, web_catalog_resolve)
	granted := [cg.Public_Root]bool{
		.Workflows = launch.registry, .Workflow = launch.registry,
		.Register = launch.author, .Update = launch.author, .Delete = launch.author && launch.delete,
		.Activate = launch.activate, .Deactivate = launch.deactivate,
		.Consolidate = launch.author && launch.consolidate,
	}
	queries, mutations := 0, 0
	for root in cg.Public_Root {
		if !granted[root] { continue }
		write := !cg.public_is_query(root)
		scope: lw.Graphql_Scope = .Operate if write else .Read
		entry := webdispatch.Root{
			root = w.schema.roots[root], scope = scope, granted = web_catalog_granted,
			authority = lw.Graphql_Authority{field = cg.PUBLIC_NAMES[root], scope = scope, write = write},
		}
		if write {
			w.mutations[mutations] = entry
			mutations += 1
		} else {
			w.queries[queries] = entry
			queries += 1
		}
	}
	limits := gql.default_limits()
	limits.response_bytes = max(limits.response_bytes, WEB_CATALOG_RESPONSE_BYTES)
	return webdispatch.register(dispatcher, {
		key = WEB_CATALOG_DOMAIN, ctx = w, limits = limits, types = w.schema.types[:w.schema.type_count],
		queries = w.queries[:queries], mutations = w.mutations[:mutations],
	}) == .None
}
