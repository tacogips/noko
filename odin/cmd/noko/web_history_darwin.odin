#+build darwin
package main

// workflowDefinitionHistory of `noko serve --graphql-public`. It reads one
// separately granted catalog through the same hooks as the dedicated listener.
// See docs/migration/noko-definition-history-query.md.

import "core:mem"
import "core:strings"
import "core:sys/posix"
import catalog "../../catalog"
import dg "../../definitiongraphql"
import "../../webdispatch"
import "../../webhost"
import gql "../../../vendor/odin-graphql/graphql"

WEB_HISTORY_DOMAIN :: "workflowDefinitionHistory"
// The bearer holder of the loopback listener, as on the dedicated listener.
@(private = "file")
WEB_HISTORY_PRINCIPAL :: "local"

// Keep at a stable address while mounted. open is true while the two root
// descriptors are owned.
Web_History :: struct {
	open:    bool,
	root:    catalog.Verified_Root,
	host:    Definition_Host,
	schema:  dg.History_Storage,
	queries: [1]webdispatch.Root,
	// Borrowed from the launch, empty without a grant.
	catalog_config: string,
}

// An absolute directory opened one component at a time without following links.
@(private = "file")
web_history_open_dir :: proc(path: string) -> (fd: i32, ok: bool) {
	if len(path) < 2 || path[0] != '/' {return -1, false}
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
	return fd, fd >= 0
}

// A private directory of the serving user.
@(private = "file")
web_history_identity :: proc(fd: i32) -> (device, inode: u64, ok: bool) {
	info: posix.stat_t
	if posix.fstat(posix.FD(fd), &info) != .OK {return}
	if !posix.S_ISDIR(info.st_mode) || info.st_uid != posix.geteuid() || transmute(u16)info.st_mode & 0o7777 != 0o700 {return}
	return u64(info.st_dev), u64(info.st_ino), true
}

// Neither catalog directory may contain, or lie inside, another granted root.
@(private = "file")
web_history_disjoint :: proc(config: ^webhost.Graphql_Config) -> bool {
	for path in ([2]string{config.services.roots[.Catalog], config.catalog_config}) {
		for other, service in config.services.roots {
			if service == .Catalog || other == "" {continue}
			if web_within(path, other) || web_within(other, path) {return false}
		}
		if config.store.root != "" && (web_within(path, config.store.root) || web_within(config.store.root, path)) {return false}
	}
	return true
}

web_history_close :: proc(h: ^Web_History) {
	if !h.open {return}
	definition_host_destroy(&h.host)
	_ = posix.close(posix.FD(h.root.store_fd))
	_ = posix.close(posix.FD(h.root.config_fd))
	h.open = false
}

@(private = "file")
web_history_pin :: proc(config: ^webhost.Graphql_Config) -> (root: catalog.Verified_Root, ok: bool) {
	store_fd := web_history_open_dir(config.services.roots[.Catalog]) or_return
	config_fd, config_ok := web_history_open_dir(config.catalog_config)
	if !config_ok {
		_ = posix.close(posix.FD(store_fd))
		return {}, false
	}
	root = {store_fd = store_fd, config_fd = config_fd}
	store_ok, directory_ok: bool
	root.device, root.inode, store_ok = web_history_identity(store_fd)
	root.config_device, root.config_inode, directory_ok = web_history_identity(config_fd)
	if !store_ok || !directory_ok {
		_ = posix.close(posix.FD(store_fd))
		_ = posix.close(posix.FD(config_fd))
		return {}, false
	}
	return root, true
}

@(private = "file")
web_history_granted :: proc(ctx: rawptr) -> bool {
	return (cast(^Web_History)ctx).open
}

@(private = "file")
web_history_resolve :: proc(ctx, principal: rawptr, _: gql.Op_Kind, _: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	h := cast(^Web_History)ctx
	if !webdispatch.enter(principal) {return {}, .Failed}
	request := dg.Request{api = &h.host.api}
	value, failure := dg.history_query(&request, args, arena)
	if failure == .None {return value, .None}
	response, err := dg.domain_response(failure, webdispatch.failure_allocator(principal))
	if err == .None {webdispatch.fail(principal, response)}
	return {}, .Failed
}

// Pin the granted catalog and register the read only history field. policy
// redacts or refuses labels for the reader, nil keeps them.
web_history_register :: proc(h: ^Web_History, dispatcher: ^webdispatch.Dispatcher, config: ^webhost.Graphql_Config, allocator: mem.Allocator, policy: Definition_Audit_Policy = nil, policy_ctx: rawptr = nil) -> bool {
	if config.services.roots[.Catalog] == "" || config.catalog_config == "" || !web_history_disjoint(config) {return false}
	root := web_history_pin(config) or_return
	h.root, h.open, h.catalog_config = root, true, config.catalog_config
	definition_host_init(&h.host, root, {principal = WEB_HISTORY_PRINCIPAL, read = true}, false, allocator, policy, policy_ctx)
	registration := dg.register_history(&h.schema, web_history_resolve)
	h.queries[0] = {root = registration.queries[0], scope = .Read, granted = web_history_granted}
	return webdispatch.register(dispatcher, {
		key = WEB_HISTORY_DOMAIN, ctx = h, limits = dg.limits(), types = registration.types, queries = h.queries[:],
	}) == .None
}
